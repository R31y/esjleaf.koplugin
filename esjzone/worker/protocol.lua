-- Framed bidirectional IPC protocol for ESJReader's single persistent worker.
-- Format: 4-byte unsigned big-endian payload length + UTF-8 JSON payload.
-- Hard frame limit: 64 KiB; outbound queue caps prevent unbounded buffering.
local JsonFast = require("esjzone.infra.json_fast")

local Protocol = {}

Protocol.VERSION = 1
Protocol.MAX_FRAME_BYTES = 65536        -- 64 KiB hard cap per IPC frame
Protocol.MAX_PARENT_TX_BYTES = 262144   -- 256 KiB parent->worker queue cap
Protocol.MAX_WORKER_TX_BYTES = 524288   -- 512 KiB worker->parent queue cap

local VALID_KINDS = {
    hello = true,
    req = true,
    res = true,
    prog = true,
    cancel = true,
    ctl = true,
    bye = true,
}

local function fail(code, message)
    return nil, {code = code, message = message, retryable = false}
end

local function u32be(n)
    local b4 = n % 256; n = math.floor(n / 256)
    local b3 = n % 256; n = math.floor(n / 256)
    local b2 = n % 256; n = math.floor(n / 256)
    local b1 = n % 256
    return string.char(b1, b2, b3, b4)
end

local function read_u32be(s, offset)
    local b1, b2, b3, b4 = s:byte(offset, offset + 3)
    if not b4 then return nil end
    return ((b1 * 256 + b2) * 256 + b3) * 256 + b4
end

function Protocol.validateEnvelope(msg)
    if type(msg) ~= "table" then return fail("IPC_INVALID", "IPC envelope must be a table") end
    if msg.v ~= Protocol.VERSION then return fail("IPC_VERSION", "Unsupported IPC protocol version") end
    if type(msg.kind) ~= "string" or not VALID_KINDS[msg.kind] then
        return fail("IPC_INVALID", "Invalid IPC message kind")
    end
    if msg.epoch ~= nil and (type(msg.epoch) ~= "number" or msg.epoch % 1 ~= 0 or msg.epoch < 0) then
        return fail("IPC_INVALID", "Invalid worker_epoch")
    end
    if msg.gen ~= nil and (type(msg.gen) ~= "number" or msg.gen % 1 ~= 0 or msg.gen < 0) then
        return fail("IPC_INVALID", "Invalid session_generation")
    end
    if msg.job_id ~= nil and (type(msg.job_id) ~= "string" or #msg.job_id == 0 or #msg.job_id > 128) then
        return fail("IPC_INVALID", "Invalid job_id")
    end
    if msg.op ~= nil and (type(msg.op) ~= "string" or #msg.op == 0 or #msg.op > 64) then
        return fail("IPC_INVALID", "Invalid op")
    end
    if msg.payload ~= nil and type(msg.payload) ~= "table" then
        return fail("IPC_INVALID", "IPC payload must be a table")
    end
    -- Kind-specific required routing fields.
    if msg.kind == "req" then
        if not msg.job_id or not msg.op then return fail("IPC_INVALID", "req requires job_id and op") end
    elseif msg.kind == "res" or msg.kind == "prog" or msg.kind == "cancel" then
        if not msg.job_id then return fail("IPC_INVALID", msg.kind .. " requires job_id") end
    elseif msg.kind == "ctl" then
        if not msg.op then return fail("IPC_INVALID", "ctl requires op") end
    end
    return msg
end

function Protocol.encodeFrame(msg)
    local valid, ve = Protocol.validateEnvelope(msg)
    if not valid then return nil, ve end
    local raw, ee = JsonFast.encode(valid, {max_bytes = Protocol.MAX_FRAME_BYTES})
    if not raw then return nil, ee end
    if #raw == 0 or #raw > Protocol.MAX_FRAME_BYTES then
        return fail("IPC_FRAME_TOO_LARGE", "IPC frame exceeds 64 KiB cap")
    end
    return u32be(#raw) .. raw
end

function Protocol.decodePayload(raw)
    if type(raw) ~= "string" or #raw == 0 or #raw > Protocol.MAX_FRAME_BYTES then
        return fail("IPC_FRAME_TOO_LARGE", "IPC frame payload size out of bounds")
    end
    local msg, de = JsonFast.decode(raw, {max_bytes = Protocol.MAX_FRAME_BYTES})
    if not msg then return nil, de end
    return Protocol.validateEnvelope(msg)
end

-- Incremental non-blocking frame reader (handles partial reads, coalesced frames, strict caps).
local FrameReader = {}
FrameReader.__index = FrameReader

function Protocol.newReader(max_frame)
    return setmetatable({
        _buf = "",
        _max = max_frame or Protocol.MAX_FRAME_BYTES,
    }, FrameReader)
end

function FrameReader:push(chunk)
    if type(chunk) ~= "string" then return fail("IPC_IO", "Expected string chunk") end
    if #chunk == 0 then return {} end
    self._buf = self._buf .. chunk
    -- Guard buffer growth against stalled or oversized partial frames.
    if #self._buf > self._max + 4 + self._max then
        self._buf = ""
        return fail("IPC_FRAME_TOO_LARGE", "IPC read buffer exceeded cap")
    end
    local frames = {}
    local offset = 1
    local len = #self._buf
    while len - offset + 1 >= 4 do
        local frame_len = read_u32be(self._buf, offset)
        if frame_len == 0 or frame_len > self._max then
            self._buf = ""
            return fail("IPC_FRAME_TOO_LARGE", "IPC frame length out of bounds: " .. tostring(frame_len))
        end
        if len - offset + 1 < 4 + frame_len then break end
        local raw = self._buf:sub(offset + 4, offset + 3 + frame_len)
        local msg, err = Protocol.decodePayload(raw)
        if not msg then
            self._buf = ""
            return nil, err
        end
        frames[#frames + 1] = msg
        offset = offset + 4 + frame_len
    end
    if offset > 1 then
        self._buf = offset <= len and self._buf:sub(offset) or ""
    end
    return frames
end

function FrameReader:bufferedBytes()
    return #self._buf
end

-- Incremental non-blocking frame writer with strict outbound queue byte cap.
local FrameWriter = {}
FrameWriter.__index = FrameWriter

function Protocol.newWriter(max_queue_bytes)
    return setmetatable({
        _queue = {},
        _head = 1,
        _tail = 0,
        _offset = 1,
        _queued_bytes = 0,
        _max_bytes = max_queue_bytes or Protocol.MAX_PARENT_TX_BYTES,
    }, FrameWriter)
end

function FrameWriter:enqueue(msg)
    local frame, err = Protocol.encodeFrame(msg)
    if not frame then return nil, err end
    if self._queued_bytes + #frame > self._max_bytes then
        return fail("IPC_BACKPRESSURE", "IPC outbound queue limit reached")
    end
    self._tail = self._tail + 1
    self._queue[self._tail] = frame
    self._queued_bytes = self._queued_bytes + #frame
    return true
end

function FrameWriter:hasPending()
    return self._queued_bytes > 0
end

function FrameWriter:queuedBytes()
    return self._queued_bytes
end

-- Flush via a non-blocking write_fn(str) returning (written_bytes, err_code).
-- Uses explicit _head/_tail indices (never `#` on a sparse table!).
function FrameWriter:flush(write_fn)
    while self._head <= self._tail do
        local chunk = self._queue[self._head]
        local slice = self._offset == 1 and chunk or chunk:sub(self._offset)
        local written, err_code = write_fn(slice)
        if written == nil then
            if err_code == "EAGAIN" or err_code == "EINTR" then
                return "wouldblock"
            end
            return fail("IPC_BROKEN", "IPC write failed: " .. tostring(err_code))
        end
        if written == 0 then
            return "wouldblock"
        end
        self._queued_bytes = self._queued_bytes - written
        if self._offset + written > #chunk then
            self._queue[self._head] = nil
            self._head = self._head + 1
            self._offset = 1
        else
            self._offset = self._offset + written
        end
    end
    self._queue = {}
    self._head = 1
    self._tail = 0
    self._offset = 1
    self._queued_bytes = 0
    return "done"
end

return Protocol
