-- Native libz CRC32 and ABI-safe, bounded streaming gzip/deflate decompression.
-- Never sizes allocations from Content-Length or gzip ISIZE; enforces separate
-- compressed-input, decompressed-output, and monotonic-deadline caps.
local Telemetry = require("esjzone.infra.telemetry")

local Zlib = {}
local floor = math.floor
local ok_bit, bit = pcall(require, "bit")
local ok_ffi, ffi = pcall(require, "ffi")

local function fail(code, message, retryable)
    return nil, {code = code, message = message, retryable = retryable or false}
end

-- Pure-Lua IEEE 802.3 CRC32 fallback (matches zlib crc32 bit-for-bit).
local function bxor(a, b)
    if ok_bit then return bit.bxor(a, b) % 4294967296 end
    local value, power = 0, 1
    for _ = 1, 32 do
        if a % 2 ~= b % 2 then value = value + power end
        a, b, power = floor(a / 2), floor(b / 2), power * 2
    end
    return value
end

local crc_table = {}
for i = 0, 255 do
    local c = i
    for _ = 1, 8 do c = c % 2 == 1 and bxor(floor(c / 2), 3988292384) or floor(c / 2) end
    crc_table[i] = c
end

local function lua_crc32(crc, bytes)
    crc = bxor(crc or 0, 4294967295)
    for i = 1, #bytes do
        crc = bxor(floor(crc / 256), crc_table[bxor(crc % 256, bytes:byte(i))])
    end
    return bxor(crc, 4294967295)
end

-- Load native libz.so.1 (KOReader runtime or system libz).
local libz, zlib_version_str
local Z_OK, Z_STREAM_END, Z_NEED_DICT, Z_BUF_ERROR = 0, 1, 2, -5
local Z_NO_FLUSH = 0
local CHUNK_OUT_SIZE = 32768
local MAX_UINT_SLICE = 1073741824 -- 1 GiB safe slice for 32-bit uInt

if ok_ffi and ffi then
    pcall(require, "ffi/zlib_h")
    pcall(ffi.cdef, [[
        typedef unsigned char Byte;
        typedef Byte Bytef;
        typedef unsigned long uLong;
        typedef uLong uLongf;
        typedef unsigned uInt;
        uLong crc32(uLong, const Bytef *, uInt);
    ]])
    -- ABI-safe un-packed z_stream using native uLong and native pointers.
    -- sizeof(z_stream) == 56 on Linux ARM armhf (ILP32), 112 on x86_64 (LP64).
    pcall(ffi.cdef, [[
        struct esj_zlib_internal_state;
        typedef struct esj_z_stream_s {
            const Bytef *next_in;
            uInt avail_in;
            uLong total_in;
            Bytef *next_out;
            uInt avail_out;
            uLong total_out;
            const char *msg;
            struct esj_zlib_internal_state *state;
            void *(*zalloc)(void *opaque, uInt items, uInt size);
            void (*zfree)(void *opaque, void *address);
            void *opaque;
            int data_type;
            uLong adler;
            uLong reserved;
        } esj_z_stream;
        const char *zlibVersion(void);
        int inflateInit2_(esj_z_stream *strm, int windowBits, const char *version, int stream_size);
        int inflate(esj_z_stream *strm, int flush);
        int inflateEnd(esj_z_stream *strm);
        int inflateReset2(esj_z_stream *strm, int windowBits);
        int deflateInit2_(esj_z_stream *strm, int level, int method, int windowBits, int memLevel, int strategy, const char *version, int stream_size);
        int deflate(esj_z_stream *strm, int flush);
        int deflateEnd(esj_z_stream *strm);
    ]])
    local loaded
    if type(ffi.loadlib) == "function" then
        local ok, handle = pcall(ffi.loadlib, "z", 1)
        if ok and handle then loaded = handle end
    end
    if not loaded then
        local ok, handle = pcall(ffi.load, "z")
        if ok and handle then loaded = handle end
    end
    if loaded then
        local ok_ver, vptr = pcall(function() return loaded.zlibVersion() end)
        if ok_ver and vptr ~= nil then
            libz = loaded
            zlib_version_str = ffi.string(vptr)
        end
    end
end

function Zlib.available()
    return libz ~= nil
end

function Zlib.version()
    return zlib_version_str
end

function Zlib.zstreamSize()
    if not ok_ffi or not ffi then return nil end
    local ok, sz = pcall(ffi.sizeof, "esj_z_stream")
    return ok and tonumber(sz) or nil
end

function Zlib.crc32(crc, bytes)
    crc = crc or 0
    if not bytes or #bytes == 0 then return crc end
    if not libz then return lua_crc32(crc, bytes) end
    local len = #bytes
    if len <= MAX_UINT_SLICE then
        return tonumber(libz.crc32(crc, bytes, len)) % 4294967296
    end
    local pos = 1
    while pos <= len do
        local last = math.min(len, pos + MAX_UINT_SLICE - 1)
        local slice = bytes:sub(pos, last)
        crc = tonumber(libz.crc32(crc, slice, #slice)) % 4294967296
        pos = last + 1
    end
    return crc
end

function Zlib.crc32Lua(crc, bytes)
    return lua_crc32(crc or 0, bytes or "")
end

local WINDOW_BITS = {
    gzip = 31,    -- 16 + 15: gzip wrapper only
    deflate = 15, -- 15: zlib-wrapped RFC 9110 HTTP deflate only
    auto = 47,    -- 32 + 15: auto-detect gzip or zlib (never raw deflate)
}

local Inflater = {}
Inflater.__index = Inflater

local function finite_pos_int(v)
    return type(v) == "number" and v == v and v ~= math.huge and v >= 1 and v % 1 == 0 and v <= 2147483647
end

function Zlib.newInflater(opts)
    if not libz then return fail("ZLIB_UNAVAILABLE", "Native libz is unavailable") end
    opts = opts or {}
    local encoding = (opts.encoding or "gzip"):lower()
    local window_bits = WINDOW_BITS[encoding]
    if not window_bits then
        return fail("UNSUPPORTED_ENCODING", "Unsupported content encoding: " .. tostring(opts.encoding))
    end
    local max_in = opts.max_in == nil and (4 * 1024 * 1024) or opts.max_in
    local max_out = opts.max_out == nil and (4 * 1024 * 1024) or opts.max_out
    if not finite_pos_int(max_in) or not finite_pos_int(max_out) then
        return fail("INVALID_LIMIT", "Invalid inflate budget")
    end
    local deadline = opts.deadline
    local clock = opts.clock
    if deadline ~= nil then
        if type(deadline) ~= "number" or deadline ~= deadline or deadline == math.huge or deadline == -math.huge then
            return fail("INVALID_LIMIT", "Invalid inflate deadline")
        end
        if clock == nil then
            if Telemetry.monotonicNow() == nil then
                return fail("CLOCK_UNAVAILABLE", "Monotonic clock required for decompression deadline")
            end
            clock = Telemetry.monotonicNow
        end
    end

    local strm_size = ffi.sizeof("esj_z_stream")
    local strm = ffi.new("esj_z_stream[1]")
    local init_rc = libz.inflateInit2_(strm, window_bits, libz.zlibVersion(), strm_size)
    if init_rc ~= Z_OK then
        return fail("ZLIB_INIT_FAILED", "inflateInit2_ failed with code " .. tostring(init_rc))
    end

    local state = {ended = false}
    ffi.gc(strm, function(s)
        if not state.ended then
            state.ended = true
            libz.inflateEnd(s)
        end
    end)

    return setmetatable({
        _strm = strm,
        _state = state,
        _scratch = ffi.new("uint8_t[?]", CHUNK_OUT_SIZE),
        _probe = ffi.new("uint8_t[1]"),
        _window_bits = window_bits,
        _max_in = max_in,
        _max_out = max_out,
        _deadline = deadline,
        _clock = clock,
        _allow_concatenated = opts.allow_concatenated == true,
        _total_in = 0,
        _total_out = 0,
        _stream_ended = false,
        _closed = false,
        _failed = nil,
    }, Inflater)
end

function Inflater:close()
    self._closed = true
    if not self._state.ended then
        self._state.ended = true
        libz.inflateEnd(self._strm)
    end
end

function Inflater:_abort(code, message, retryable)
    self:close()
    local _, e = fail(code, message, retryable)
    self._failed = e
    return nil, e
end

function Inflater:stats()
    return {total_in = self._total_in, total_out = self._total_out, ended = self._stream_ended}
end

function Inflater:push(chunk, sink)
    if self._failed then return nil, self._failed end
    if self._closed then return self:_abort("ZLIB_CLOSED", "Inflater already closed") end
    if type(chunk) ~= "string" then return self:_abort("ZLIB_INPUT", "Expected string chunk") end
    if #chunk == 0 then return true end
    if self._deadline and self._clock() > self._deadline then
        return self:_abort("TIMEOUT", "Decompression deadline exceeded", true)
    end
    self._total_in = self._total_in + #chunk
    if self._total_in > self._max_in then
        return self:_abort("RESPONSE_TOO_LARGE", "Compressed response exceeded input limit")
    end

    local strm = self._strm
    local input_ptr = ffi.cast("const Bytef *", chunk)
    local remaining_in = #chunk
    local offset = 0

    while remaining_in > 0 do
        if self._deadline and self._clock() > self._deadline then
            return self:_abort("TIMEOUT", "Decompression deadline exceeded", true)
        end
        if self._stream_ended then
            if not self._allow_concatenated then
                return self:_abort("ZLIB_TRAILING_DATA", "Unexpected trailing bytes after compressed stream")
            end
            local reset_rc = libz.inflateReset2(strm, self._window_bits)
            if reset_rc ~= Z_OK then
                return self:_abort("ZLIB_DATA_ERROR", "Failed to reset stream for concatenated member")
            end
            self._stream_ended = false
        end

        local feed = math.min(remaining_in, MAX_UINT_SLICE)
        strm[0].next_in = input_ptr + offset
        strm[0].avail_in = feed

        while strm[0].avail_in > 0 do
            if self._deadline and self._clock() > self._deadline then
                return self:_abort("TIMEOUT", "Decompression deadline exceeded", true)
            end
            local budget_left = self._max_out - self._total_out
            local probing = budget_left == 0
            local out_cap = probing and 1 or math.min(CHUNK_OUT_SIZE, budget_left)
            strm[0].next_out = probing and self._probe or self._scratch
            strm[0].avail_out = out_cap

            local before_in = tonumber(strm[0].avail_in)
            local rc = libz.inflate(strm, Z_NO_FLUSH)
            local after_in = tonumber(strm[0].avail_in)
            local produced = out_cap - tonumber(strm[0].avail_out)

            if probing and produced > 0 then
                -- Discard-only probe produced extra bytes beyond max_out: reject zip-bomb.
                return self:_abort("RESPONSE_TOO_LARGE", "Decompressed response exceeded output limit")
            end
            if produced > 0 then
                self._total_out = self._total_out + produced
                local out_str = ffi.string(self._scratch, produced)
                local ok_sink, sink_err = sink(out_str)
                if not ok_sink then
                    return self:_abort("SINK_FAILED", tostring(sink_err or "Output sink rejected chunk"))
                end
            end

            if rc == Z_STREAM_END then
                self._stream_ended = true
                break
            elseif rc == Z_NEED_DICT then
                return self:_abort("ZLIB_DATA_ERROR", "Preset zlib dictionary not allowed")
            elseif rc == Z_BUF_ERROR then
                if before_in == after_in and produced == 0 then
                    if after_in > 0 then
                        return self:_abort("ZLIB_DATA_ERROR", "Inflater stalled with unconsumed input")
                    end
                    break
                end
            elseif rc ~= Z_OK then
                return self:_abort("ZLIB_DATA_ERROR", "Corrupt compressed stream (rc=" .. tostring(rc) .. ")")
            elseif before_in == after_in and produced == 0 then
                return self:_abort("ZLIB_DATA_ERROR", "Inflater made no progress")
            end
        end

        local consumed = feed - tonumber(strm[0].avail_in)
        offset = offset + consumed
        remaining_in = remaining_in - consumed
    end
    -- Keep chunk anchored until all FFI reads complete.
    return #chunk >= 0
end

function Inflater:finish()
    if self._failed then return nil, self._failed end
    if self._closed then return self:_abort("ZLIB_CLOSED", "Inflater already closed") end
    local ended = self._stream_ended
    self:close()
    if not ended then
        return fail("ZLIB_TRUNCATED", "Compressed stream ended before trailer/checksum")
    end
    return true
end

function Zlib.decompress(data, opts)
    if type(data) ~= "string" then return fail("ZLIB_INPUT", "Expected string input") end
    local inf, err = Zlib.newInflater(opts)
    if not inf then return nil, err end
    local out = {}
    local function sink(s) out[#out + 1] = s; return true end
    local pos, len = 1, #data
    while pos <= len do
        local last = math.min(len, pos + CHUNK_OUT_SIZE - 1)
        local ok, pe = inf:push(data:sub(pos, last), sink)
        if not ok then return nil, pe end
        pos = last + 1
    end
    local ok, fe = inf:finish()
    if not ok then return nil, fe end
    return table.concat(out), nil, inf:stats()
end

-- Helper primarily for tests & optional local compression (gzip/deflate).
function Zlib.compress(data, encoding, level)
    if not libz then return fail("ZLIB_UNAVAILABLE", "Native libz is unavailable") end
    if type(data) ~= "string" then return fail("ZLIB_INPUT", "Expected string input") end
    local wb = (encoding or "gzip"):lower() == "deflate" and 15 or 31
    local strm = ffi.new("esj_z_stream[1]")
    local Z_DEFLATED, Z_FINISH = 8, 4
    local rc = libz.deflateInit2_(strm, level or 6, Z_DEFLATED, wb, 8, 0, libz.zlibVersion(), ffi.sizeof("esj_z_stream"))
    if rc ~= Z_OK then return fail("ZLIB_INIT_FAILED", "deflateInit2_ failed") end
    local ended = false
    ffi.gc(strm, function(s) if not ended then ended = true; libz.deflateEnd(s) end end)
    local scratch = ffi.new("uint8_t[?]", CHUNK_OUT_SIZE)
    strm[0].next_in = ffi.cast("const Bytef *", data)
    strm[0].avail_in = #data
    local out = {}
    repeat
        strm[0].next_out = scratch
        strm[0].avail_out = CHUNK_OUT_SIZE
        rc = libz.deflate(strm, Z_FINISH)
        local produced = CHUNK_OUT_SIZE - tonumber(strm[0].avail_out)
        if produced > 0 then out[#out + 1] = ffi.string(scratch, produced) end
        if rc ~= Z_OK and rc ~= Z_STREAM_END then
            ended = true; libz.deflateEnd(strm)
            return fail("ZLIB_COMPRESS_FAILED", "deflate failed (rc=" .. tostring(rc) .. ")")
        end
    until rc == Z_STREAM_END
    ended = true
    libz.deflateEnd(strm)
    return table.concat(out)
end

return Zlib
