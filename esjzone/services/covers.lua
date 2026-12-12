-- Bookshelf covers: grayscale ZSTD thumbnails in GlobalDB.cover_blobs.
--
-- The resident worker downloads, decodes, scales and compresses each cover (`fetch_cover` on the
-- worker's "cover" lane, which keeps its HTTP connection alive between covers); the UI thread only
-- verifies the staged result and stores it. Rendering a cover decompresses its blob into a fresh
-- BB8 (about 0.1 ms) owned by the widget that shows it; a small memory LRU keeps recently shown
-- blobs so page turns read nothing from disk. Page turns never write: use is recorded in memory and
-- written in one batch right before the next eviction. Only the UI process writes cover_blobs (a
-- forked EPUB task reads, and encodes an uncached cover just for its own package).
local CoverCodec = require("esjzone.infra.cover_codec")
local Hash = require("esjzone.infra.hash")

local Covers = {}
Covers.__index = Covers
Covers.TOKEN_PREFIX = "esjcover:"
Covers.MAX_ATTEMPTS = 3

local function failure(code, retryable) return nil, {code = code, message = code, retryable = retryable or false} end

function Covers.new(opts)
    assert(type(opts) == "table" and opts.store, "Covers needs the global store")
    return setmetatable({
        store = opts.store, bus = opts.bus, http = opts.http,
        -- schedule(delay_s, fn): one-shot timer, used only while rate limited or the bus is full.
        timer = opts.schedule,
        clock = opts.clock or os.time,
        variant = opts.variant or CoverCodec.VARIANT,
        disk_budget = opts.disk_budget or 32 * 1024 * 1024,
        memory_budget = opts.memory_budget or 3 * 1024 * 1024,
        max_in_flight = math.max(1, math.min(tonumber(opts.max_in_flight) or 4, 8)),
        _known = nil, _urls = nil,
        _mem = {}, _mem_bytes = 0, _mem_seq = 0,
        _touched = {}, _corrupt = {},
        _jobs = {}, _job_seq = 0, _in_flight = 0, _failed = {}, _target = nil, _paused = false,
    }, Covers)
end

-- Cover URLs -------------------------------------------------------------------------------------
-- book_id -> URL, or false for a book known to have no cover. Loaded once; nil when unreadable
-- (callers must not treat that as "nothing known" and write it back).
function Covers:urls()
    if self._urls then return self._urls end
    local urls = self.store:getAllCoverUrls()
    if urls then self._urls = urls end
    return urls
end

-- Persist newly seen URLs (false = no cover). Skipped entirely while the cache is unreadable.
function Covers:rememberUrls(map)
    local urls = self:urls()
    if not urls then return nil end
    local changed
    for id, url in pairs(map or {}) do
        if urls[id] ~= url then changed = changed or {}; changed[id] = url end
    end
    if not changed then return true end
    -- Memory is updated either way, so a failed write cannot make the same lookup run again.
    for id, url in pairs(changed) do urls[id] = url end
    local ok, e = self.store:setCoverUrls(changed)
    if not ok then return nil, e end
    return true
end

function Covers:urlFor(book)
    if type(book) ~= "table" then return nil end
    if type(book.cover_url) == "string" and book.cover_url ~= "" then return book.cover_url end
    local urls = self:urls()
    local url = urls and book.book_id and urls[book.book_id]
    if type(url) == "string" and url ~= "" then return url end
end

-- Stored covers -----------------------------------------------------------------------------------
function Covers:_knownKeys()
    if self._known then return self._known end
    local known = self.store:listCoverKeys(self.variant)
    if known then self._known = known end
    return known
end

function Covers:key(book)
    local url = self:urlFor(book)
    return url and CoverCodec.key(url) or nil
end

-- Display token for a stored cover ("esjcover:<key>"), or nil. Reads memory only (after the
-- first call loads the key index).
function Covers:token(book)
    local key = self:key(book)
    local known = key and self:_knownKeys()
    if known and known[key] then return Covers.TOKEN_PREFIX .. key end
end

local function key_of(token)
    return type(token) == "string" and token:sub(1, #Covers.TOKEN_PREFIX) == Covers.TOKEN_PREFIX
        and token:sub(#Covers.TOKEN_PREFIX + 1) or nil
end

function Covers:_remember(key, meta, bytes)
    local old = self._mem[key]
    if old then self._mem_bytes = self._mem_bytes - old.size end
    self._mem_seq = self._mem_seq + 1
    self._mem[key] = {meta = meta, bytes = bytes, size = #bytes, seq = self._mem_seq}
    self._mem_bytes = self._mem_bytes + #bytes
    while self._mem_bytes > self.memory_budget do
        local oldest, seq
        for k, item in pairs(self._mem) do
            if k ~= key and (not seq or item.seq < seq) then oldest, seq = k, item.seq end
        end
        if not oldest then break end
        self._mem_bytes = self._mem_bytes - self._mem[oldest].size
        self._mem[oldest] = nil
    end
end

function Covers:_forget(key)
    local item = self._mem[key]
    if item then self._mem_bytes = self._mem_bytes - item.size; self._mem[key] = nil end
    if self._known then self._known[key] = nil end
end

-- A fresh BB8 for a display token, owned (and freed) by the caller; nil when unavailable.
function Covers:image(token)
    local key = key_of(token)
    if not key then return nil end
    local item = self._mem[key]
    if item then
        self._mem_seq = self._mem_seq + 1
        item.seq = self._mem_seq
        self._touched[key] = true
    else
        local meta, me = self.store:getCoverBlob(key, self.variant)
        if me then return nil end -- unreadable now; the cover stays known
        if type(meta) ~= "table" or type(meta.bytes) ~= "string" then
            self:_forget(key) -- evicted (e.g. by a forked task)
            return nil
        end
        local bytes = meta.bytes
        meta.bytes = nil
        self:_remember(key, meta, bytes)
        item = self._mem[key]
        self._touched[key] = true
    end
    local bb, de = CoverCodec.decode(item.meta, item.bytes)
    if not bb and de and de.corrupt then
        -- Bad stored data: forget it now; it is deleted (a write) with the next stored cover.
        self:_forget(key)
        self._corrupt[key] = true
    end
    return bb
end

-- Store an encoded cover and keep the cache within budget (pinned keys are never evicted).
function Covers:_store(key, encoded, pinned)
    local ok, e = self.store:putCoverBlob({cover_key = key, variant = self.variant, w = encoded.w, h = encoded.h,
        bb_type = encoded.bb_type, stride = encoded.stride, decoded_bytes = encoded.decoded_bytes,
        last_used_at = self.clock()}, encoded.bytes)
    if not ok then return nil, e end
    local known = self:_knownKeys()
    if known then known[key] = true end
    local cached = self._mem[key]
    if cached then self._mem_bytes = self._mem_bytes - cached.size; self._mem[key] = nil end
    self._corrupt[key] = nil
    for bad in pairs(self._corrupt) do
        if self.store:deleteCoverBlob(bad, self.variant) then self._corrupt[bad] = nil end
    end
    if next(self._touched) then
        if self.store:touchCoverBlobs(self._touched, self.variant, self.clock()) then self._touched = {} end
    end
    local protect = {[key] = true}
    for k in pairs(pinned or {}) do protect[k] = true end
    local evicted, removed = self.store:evictCoversToBudget(self.disk_budget, protect)
    if evicted then
        for k in pairs(removed or {}) do self:_forget(k) end
    end
    return true
end

-- Accept a worker receipt: the staged blob must match its size and digest. The staged file is
-- removed whatever happens.
function Covers:commit(receipt, pinned)
    if type(receipt) ~= "table" or type(receipt.path) ~= "string" then return failure("COVER_RECEIPT") end
    local f = io.open(receipt.path, "rb")
    local bytes = f and f:read(math.max(0, tonumber(receipt.zstd_bytes) or 0) + 1)
    if f then f:close() end
    os.remove(receipt.path)
    local key = CoverCodec.key(receipt.cover_url)
    if not bytes or #bytes ~= receipt.zstd_bytes or Hash.sha256(bytes) ~= receipt.sha256
        or key ~= receipt.cover_key then
        return failure("COVER_RECEIPT")
    end
    return self:_store(key, {w = receipt.w, h = receipt.h, bb_type = receipt.bb_type, stride = receipt.stride,
        decoded_bytes = receipt.decoded_bytes, bytes = bytes}, pinned)
end

-- A temporary PNG of the cover for EPUB packaging, and a function that removes it. Read-only: the
-- stored blob is used when present; otherwise (with opts.fetch) the cover is fetched and encoded
-- for this package only. Each call writes a new file, so a stale or damaged PNG is never reused.
local export_seq, swept = 0, {}
-- Temporary PNGs of a packaging task that was killed (KOReader cancels tasks with SIGKILL) are
-- removed by the next export: only our own names, only regular files, only for dead PIDs.
local function sweep_exports(directory, me)
    if swept[directory] then return end
    swept[directory] = true
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if not ok_lfs then return end
    if lfs.attributes(directory, "mode") ~= "directory" then return end
    for name in lfs.dir(directory) do
        local key, pid = name:match("^(%x+)%-(%d+)%-%d+%.png$")
        if key and #key == 64 and tonumber(pid) ~= me and not lfs.attributes("/proc/" .. pid, "mode") then
            local attr = lfs.symlinkattributes(directory .. "/" .. name)
            if attr and attr.mode == "file" then os.remove(directory .. "/" .. name) end
        end
    end
end
function Covers:exportPng(book, directory, opts)
    local url = self:urlFor(book)
    local key = url and CoverCodec.key(url)
    if not key then return nil end
    local token = self:token(book)
    local bb = token and self:image(token)
    if not bb and opts and opts.fetch and self.http and type(self.http.fetchAsset) == "function" then
        local asset = self.http:fetchAsset(url, {max_bytes = 16 * 1024 * 1024, allow_webp = true})
        local encoded = asset and CoverCodec.encode(asset.body, asset.mime)
        bb = encoded and CoverCodec.decode(encoded, encoded.bytes)
    end
    if not bb then return nil end
    export_seq = export_seq + 1
    local me = require("esjzone.worker.posix_ipc").getpid()
    sweep_exports(directory, me)
    local path = string.format("%s/%s-%d-%d.png", directory, key, me, export_seq)
    local made = require("esjzone.infra.epub").mkdir(directory)
    local ok = made and CoverCodec.writePng(bb, path)
    bb:free()
    if not ok then os.remove(path); return nil end
    return path, function() os.remove(path) end
end

-- Scheduling ---------------------------------------------------------------------------------------
-- schedule(books, priorities, on_update, target, alive): fetch missing covers through the worker,
-- the lowest priority tier first (1 = visible), at most max_in_flight at once, up to MAX_ATTEMPTS
-- per cover for the current target. on_update(ready_ids) runs after each completed cover. A new
-- target (another view or page) starts with fresh attempt counts. alive() false (e.g. the view
-- closed) ends the target: running covers are still stored, nothing new starts; the previous live
-- target (e.g. the shelf under a closed detail view) takes over again on wake(). While the bus is
-- suspended or offline the queue pauses without using attempts, and resume() continues it; a
-- single unreachable image host is an ordinary failure. A site rate limit pauses the queue until
-- its Retry-After has passed.
local LIFECYCLE = {SUSPENDED = true, NETWORK_OFFLINE = true, CANCELLED = true}

local function alive(target)
    return target and (not target.alive or target.alive())
end

function Covers:schedule(books, priorities, on_update, target, is_alive)
    if not self.bus then return end
    local current = self._target
    if not current or current.id ~= target then
        self._failed = {}
        if alive(current) then self._previous = current end
    end
    self._target = {id = target, books = books, priorities = priorities or {}, on_update = on_update, alive = is_alive}
    if not self._rate_limited then self._paused = false end
    self._stalled = false
    self:_pump()
end

local function contains(target, id)
    for _, book in ipairs(target and target.books or {}) do
        if book.book_id == id then return true end
    end
    return false
end

-- Make the newest live target current again (its view may have been covered meanwhile), refresh
-- its slots for covers stored in between, and continue its queue.
function Covers:wake()
    if alive(self._target) then return self:_pump() end
    local previous = self._previous
    self._target, self._previous = nil, nil
    if not alive(previous) then return end
    self._target, self._failed = previous, {}
    if previous.on_update then
        local ids = {}
        for _, book in ipairs(previous.books or {}) do if book.book_id then ids[book.book_id] = true end end
        previous.on_update(ids)
    end
    self:_pump()
end

function Covers:_pump()
    local target = self._target
    if not alive(target) then self._target = nil; return end
    if self._paused or self._pumping or self._stalled then return end
    local urls, known = self:urls(), self:_knownKeys()
    if not urls or not known then return end
    self._pumping = true
    local priorities = target.priorities
    local function wanted(book)
        local id = book.book_id
        if not id or self._jobs[id] or (self._failed[id] or 0) >= Covers.MAX_ATTEMPTS then return false end
        local url = self:urlFor(book)
        local key = url and CoverCodec.key(url)
        return (key and not known[key]) or (not url and urls[id] == nil)
    end
    local active
    for _, book in ipairs(target.books or {}) do
        local id = book.book_id
        if id and (self._jobs[id] or wanted(book)) then active = math.min(active or math.huge, priorities[id] or 1) end
    end
    -- Re-checked per book: a submission can deliver older results synchronously.
    for _, book in ipairs(target.books or {}) do
        if self._in_flight >= self.max_in_flight or self._paused or self._stalled or self._target ~= target then break end
        if (priorities[book.book_id] or 1) == active and wanted(book) then self:_submit(book, target) end
    end
    self._pumping = false
end

-- Covers of the visible tier (priority 1) are never evicted while a cover is stored.
function Covers:_pinned()
    local pinned, target = {}, self._target
    for _, book in ipairs(target and target.books or {}) do
        local key = book.book_id and (target.priorities[book.book_id] or 1) == 1 and self:key(book)
        if key then pinned[key] = true end
    end
    return pinned
end

function Covers:_after(delay, fn)
    if self.timer then self.timer(delay, fn) end
end

function Covers:_submit(book, target)
    local id = book.book_id
    local url = self:urlFor(book)
    local urls = self:urls() or {}
    local url_before = urls[id] -- a lookup result is only remembered if nothing newer arrived meanwhile
    self._job_seq = self._job_seq + 1
    local token = self._job_seq
    self._jobs[id] = token
    self._in_flight = self._in_flight + 1
    local sync, done = true, false
    local function remember(value)
        local now_urls = self:urls()
        if now_urls and now_urls[id] ~= url_before then return true end
        return self:rememberUrls({[id] = value})
    end
    local function finish(result, err)
        if done then return end
        done = true
        if self._jobs[id] == token then self._jobs[id] = nil end
        self._in_flight = math.max(0, self._in_flight - 1)
        local ready, failed, stalled = false, false, false
        if not result then
            local code = err and err.code
            local lifecycle_old = (code == "SUSPENDED" or code == "CANCELLED") -- from an earlier lifecycle event
            if LIFECYCLE[code] and self.bus.isPaused and self.bus:isPaused() then
                self._paused = true
            elseif lifecycle_old then
                failed = false
            elseif code == "IPC_BACKPRESSURE" then
                stalled = true
            elseif code == "RATE_LIMITED" then
                self._paused, self._rate_limited = true, true
                self:_after(math.max(1, math.min(tonumber(err.retry_after) or 60, 300)), function()
                    self._rate_limited = false
                    self:resume()
                end)
            else
                failed = true
            end
        elseif result.missing then
            if not remember(false) then failed = true end
        else
            if result.cover_url ~= url and not remember(result.cover_url) then failed = true end
            if self:commit(result, self:_pinned()) then ready = true else failed = true end
        end
        -- Attempts belong to the page that asked; a stored cover reaches whichever live page shows it.
        local current = self._target
        if failed and current and current.id == target.id then self._failed[id] = (self._failed[id] or 0) + 1 end
        if sync then
            if stalled then self._stalled = true end
            return
        end
        if ready and alive(current) and current.on_update and contains(current, id) then current.on_update({[id] = true}) end
        if stalled then
            self._stalled = true
            if self._in_flight == 0 then self:_after(1, function() self._stalled = false; self:_pump() end) end
            return
        end
        self._stalled = false
        self:_pump()
    end
    local payload = {book_id = id, url = url, variant = self.variant, max_w = CoverCodec.MAX_W, max_h = CoverCodec.MAX_H}
    local job, e = self.bus:submit("fetch_cover", payload, {lane = "cover"}, finish)
    sync = false
    if not job then
        finish(nil, e)
        -- A full bus with nothing of ours running would never wake the queue: retry shortly.
        if self._stalled and self._in_flight == 0 then
            self:_after(1, function() self._stalled = false; self:_pump() end)
        end
    end
end

-- Continue after suspend or a lost connection (a rate limit ends by its own timer).
function Covers:resume()
    if not self._paused or self._rate_limited then return end
    self._paused = false
    self:_pump()
end

function Covers:inFlight() return self._in_flight end

-- Stop scheduling follow-up covers (e.g. on exit); results already in flight are still stored.
function Covers:stop() self._target = nil end

return Covers
