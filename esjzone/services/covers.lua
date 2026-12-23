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
        store = opts.store, bus = opts.bus, http = opts.http, ensure_session = opts.ensure_session,
        -- schedule(delay_s, fn): one-shot timer, used only while rate limited or the bus is full.
        timer = opts.schedule, unschedule = opts.unschedule,
        clock = opts.clock or os.time,
        variant = opts.variant or CoverCodec.VARIANT,
        disk_budget = opts.disk_budget or 32 * 1024 * 1024,
        memory_budget = opts.memory_budget or 3 * 1024 * 1024,
        max_in_flight = math.max(1, math.min(tonumber(opts.max_in_flight) or 4, 8)),
        _known = nil, _urls = nil,
        _mem = {}, _mem_bytes = 0, _mem_seq = 0,
        _touched = {}, _corrupt = {},
        _jobs = {}, _job_seq = 0, _in_flight = 0, _failed = {}, _target = nil, _views = {}, _paused = false,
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
    -- "" = the site says there is no cover: neither an older saved URL nor a detail lookup.
    if type(book.cover_url) == "string" then return book.cover_url end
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

-- Delete every stored cover. Memory state is reset only after the delete succeeded, so a failed
-- delete leaves the index matching the database.
function Covers:clearAll()
    local ok, e = self.store:clearCoverBlobs()
    if not ok then return nil, e end
    self._mem, self._mem_bytes, self._touched, self._corrupt, self._failed = {}, 0, {}, {}, {}
    self._known = {}
    -- Receipts of fetches submitted before the clear are discarded (their staged file removed).
    self._clear_gen = (self._clear_gen or 0) + 1
    return true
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
-- Normal packaging removes its PNG at once (Reading:prepare releases it on every outcome). A task
-- killed by KOReader (SIGKILL) cannot; its PNG is removed by a later export once the PID is gone
-- (KOReader reaps killed tasks after a few seconds, so cleanup is eventual). Only our own names,
-- only regular files, only for dead PIDs.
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
-- One Covers instance is shared by every ESJReader screen (and host: FileManager, ReaderUI).
-- schedule(books, priorities, on_update, target, alive, owner, depth) registers the latest snapshot
-- of one view (owner). alive() is false once the view closed or left that page; depth() is the
-- view's position in KOReader's window stack, or 0 while a fullscreen window (another ESJReader
-- view, ReaderUI, FileManager) covers it. The active queue is the uncovered live snapshot on top;
-- covered snapshots are kept, not served. wake() re-evaluates this, so the view that becomes
-- visible again repaints covers stored meanwhile and continues its queue. It runs after an ESJ
-- window closes or appears and when a registered view is painted while it is not the active one
-- (KOReader paints only uncovered windows, and sends no event when e.g. History or the screensaver
-- uncovers a view). hold() suspends all of this while ReaderUI is being opened.
-- The active queue fetches missing covers, the lowest priority tier first (1 = visible), at most
-- max_in_flight at once, up to MAX_ATTEMPTS per book and cover URL; each stored cover repaints the
-- active view's slots that show it (several books may share one cover).
-- While the bus is suspended or offline, and for worker cancellations, the queue pauses without
-- using attempts; resume() continues it. One unreachable image host is an ordinary failure. A
-- site rate limit holds anonymous lookups until the latest Retry-After deadline, which the shared
-- bus keeps across worker replacement and suspend. Timers exist only while there is wanted work.
local LIFECYCLE = {SUSPENDED = true, NETWORK_OFFLINE = true, CANCELLED = true}
local MAX_TIMER = 300

local function alive(target)
    return target and (not target.alive or target.alive())
end

local function attempt_key(id, url) return tostring(id) .. "\n" .. tostring(url or "") end

local function visible(target)
    return alive(target) and (not target.depth or target.depth() > 0)
end

function Covers:schedule(books, priorities, on_update, target, is_alive, owner, depth)
    if not self.bus or self._disabled then return end -- only setEnabled(true) switches covers back on
    self._stopped = false
    self._snap_seq = (self._snap_seq or 0) + 1
    owner = owner or target
    self._views[owner] = {id = target, owner = owner, books = books, priorities = priorities or {},
        on_update = on_update, alive = is_alive, depth = depth, seq = self._snap_seq}
    self._stalled = false
    if not (self.bus.isPaused and self.bus:isPaused()) then self._paused = false end
    self:_pump()
end

-- The uncovered live snapshot on top. Dead snapshots are dropped; covered ones are kept.
function Covers:_top()
    local best, best_depth
    for owner, snap in pairs(self._views) do
        if not alive(snap) then
            self._views[owner] = nil
        else
            local d = snap.depth and snap.depth() or 1
            if d > 0 and (not best or d > best_depth or (d == best_depth and snap.seq > best.seq)) then
                best, best_depth = snap, d
            end
        end
    end
    return best
end

-- Make the top snapshot the target; a newly active view repaints its stored covers first, and so
-- does the same view after a cover was stored while it could not be repainted (covered or held).
function Covers:_syncTarget()
    local top = self:_top()
    if top ~= self._target then
        if not top or not self._target or top.id ~= self._target.id then self._failed = {} end
        self._target = top
        self._repaint_due = false
        if top then self:_repaint(top) end
    elseif top and self._repaint_due then
        self._repaint_due = false
        self:_repaint(top)
    end
    return top
end

-- Repaint a view's slots for stored covers (all of them, or those using one cover key); only
-- while the view is visible.
function Covers:_repaint(target, only_key)
    if not (visible(target) and target.on_update) then return end
    local ids
    for _, book in ipairs(target.books or {}) do
        local key = book.book_id and self:token(book) and self:key(book)
        if key and (not only_key or key == only_key) then ids = ids or {}; ids[book.book_id] = true end
    end
    if ids then target.on_update(ids) end
end

-- A window closed (or was uncovered): serve whichever view is on top now.
function Covers:wake()
    if self._stopped then return end
    self:_pump()
end

-- wake() on the next tick, once: lets a replacement window (a new root) appear first.
function Covers:wakeSoon()
    if self._stopped or self._wake_pending or self._held then return end
    if not self.timer then return self:wake() end
    self._wake_pending = true
    self.timer(0, function()
        self._wake_pending = false
        self:wake()
    end)
end

-- A registered view was painted: it is uncovered now. If it is not the one being served, wake.
-- (One table lookup per paint; nothing else runs from painting.)
function Covers:painted(owner)
    local snap = self._views[owner]
    if snap and snap ~= self._target then self:wakeSoon() end
end

-- While ReaderUI is being opened (ShowingReader until ReaderReady) nothing new starts: the views
-- exposed for a moment underneath are about to be covered. release() re-evaluates. A hold that is
-- never released (the document failed to open) ends after `timeout` seconds.
-- Without registered views there is nothing to hold (and no timer is armed).
function Covers:hold(timeout)
    if not next(self._views) then return end
    self._held = true
    self:_disarm("_rate_cb"); self:_disarm("_retry_cb"); self._stalled = false
    self:_disarm("_hold_cb")
    self:_arm("_hold_cb", timeout or 15, function() self:release() end)
end

function Covers:release()
    self:_disarm("_hold_cb")
    if not self._held then return end
    self._held = false
    -- A resume or reconnect may have arrived during the hold.
    if not (self.bus.isPaused and self.bus:isPaused()) then self._paused = false end
    self:wakeSoon()
end

function Covers:isEnabled() return not self._disabled end

-- Covers switched off: retained snapshots are dropped and nothing runs until a view registers
-- again (views register only while covers are on).
function Covers:setEnabled(on)
    if on then self._disabled = false; return end
    self._disabled, self._views, self._target = true, {}, nil
    self:_disarm("_rate_cb"); self:_disarm("_retry_cb"); self._stalled = false
end

function Covers:_deadline()
    local bus_until = self.bus.coverRetryUntil and self.bus:coverRetryUntil() or 0
    return math.max(self._rate_until or 0, bus_until or 0)
end

function Covers:_after(delay, fn)
    if self.timer then self.timer(delay, fn) end
end

-- Cancellable one-shot timers (field = "_rate_cb" or "_retry_cb"). A replaced or disarmed
-- callback that still fires does nothing.
function Covers:_arm(field, delay, fn)
    if self[field] then return end
    local cb
    cb = function()
        if self[field] ~= cb then return end
        self[field] = nil
        if self._stopped then return end
        fn()
    end
    self[field] = cb
    self:_after(delay, cb)
end

function Covers:_disarm(field)
    local cb = self[field]
    if not cb then return end
    self[field] = nil
    if self.unschedule then pcall(self.unschedule, cb) end
end

function Covers:_idle()
    self:_disarm("_rate_cb"); self:_disarm("_retry_cb")
    self._stalled = false -- its retry is gone; a later activation must be able to dispatch
end

function Covers:_pump()
    if self._stopped or self._disabled or self._held then return end
    local target = self:_syncTarget()
    if not target then return self:_idle() end
    if self._paused or self._pumping or self._stalled then return end
    local urls, known = self:urls(), self:_knownKeys()
    if not urls or not known then return end
    local priorities = target.priorities
    local function wanted(book)
        local id = book.book_id
        if not id or self._jobs[id] then return false end
        local url = self:urlFor(book)
        if (self._failed[attempt_key(id, url)] or 0) >= Covers.MAX_ATTEMPTS then return false end
        local key = url and CoverCodec.key(url)
        return (key and not known[key]) or (not url and urls[id] == nil)
    end
    local active, any_wanted
    for _, book in ipairs(target.books or {}) do
        local id = book.book_id
        local w = id and wanted(book)
        any_wanted = any_wanted or w
        if id and (self._jobs[id] or w) then active = math.min(active or math.huge, priorities[id] or 1) end
    end
    if not any_wanted then
        if self._in_flight == 0 then return self:_idle() end
        self:_disarm("_rate_cb")
        return
    end
    local left = self:_deadline() - self.clock()
    if left > 0 then
        return self:_arm("_rate_cb", math.min(math.max(1, left), MAX_TIMER), function() self:_pump() end)
    end
    self:_disarm("_rate_cb")
    self._pumping = true
    -- Re-checked per book: a submission can deliver older results synchronously.
    for _, book in ipairs(target.books or {}) do
        if self._in_flight >= self.max_in_flight or self._paused or self._stalled or self._target ~= target then break end
        if (priorities[book.book_id] or 1) == active and wanted(book) then self:_submit(book, target) end
    end
    self._pumping = false
    -- Nothing of ours running after refusals (full bus, worker start failure): retry shortly.
    if self._in_flight == 0 and self._refused then
        self._refused = false
        self:_arm("_retry_cb", 1, function() self._stalled = false; self:_pump() end)
    end
end

-- Covers of the active view's visible tier (priority 1) are never evicted while a cover is stored.
function Covers:_pinned()
    local pinned, target = {}, self._target
    for _, book in ipairs(target and target.books or {}) do
        local key = book.book_id and (target.priorities[book.book_id] or 1) == 1 and self:key(book)
        if key then pinned[key] = true end
    end
    return pinned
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
    local clear_gen = self._clear_gen or 0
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
        local committed_key, failed, stalled = nil, false, false
        if not result then
            local code = err and err.code
            if LIFECYCLE[code] and self.bus.isPaused and self.bus:isPaused() then
                self._paused = true
            elseif err and err.lifecycle or code == "SUSPENDED" or code == "CANCELLED" or code == "ACCOUNT_CHANGED" then
                failed = false -- lifecycle/session rollover cancellation: no attempt used
            elseif code == "IPC_BACKPRESSURE" then
                stalled = true
            elseif code == "RATE_LIMITED" then
                local deadline = tonumber(err.cover_retry_until)
                    or (self.clock() + math.max(1, tonumber(err.retry_after) or 60))
                self._rate_until = math.max(self._rate_until or 0, deadline)
                if self.bus.noteCoverRetryUntil then self.bus:noteCoverRetryUntil(deadline) end
            else
                failed = true
            end
        elseif result.missing then
            if not remember(false) then failed = true end
        else
            if result.cover_url ~= url and not remember(result.cover_url) then failed = true end
            if clear_gen ~= (self._clear_gen or 0) then
                if type(result.path) == "string" then os.remove(result.path) end
            elseif self:commit(result, self:_pinned()) then committed_key = result.cover_key else failed = true end
        end
        -- Attempts belong to the page and URL that asked.
        local current = self._target
        if failed and current and current.id == target.id then
            local k = attempt_key(id, url)
            self._failed[k] = (self._failed[k] or 0) + 1
        end
        if sync then
            if stalled then self._stalled = true end
            self._refused = true
            return
        end
        if committed_key then
            if visible(current) and not self._held then self:_repaint(current, committed_key)
            else self._repaint_due = true end
        end
        if stalled then
            self._stalled = true
            if self._in_flight == 0 then self:_arm("_retry_cb", 1, function() self._stalled = false; self:_pump() end) end
            return
        end
        self._stalled = false
        self:_pump()
    end
    -- A lookup reads the detail page with the session, so the worker gets the current one first.
    if url == nil and self.ensure_session then self.ensure_session() end
    local payload = {book_id = id, url = url, variant = self.variant, max_w = CoverCodec.MAX_W, max_h = CoverCodec.MAX_H}
    local job, e = self.bus:submit("fetch_cover", payload, {lane = "cover"}, finish)
    sync = false
    if not job then finish(nil, e) end
end

-- Continue after suspend or a lost connection. Timers are recomputed: KOReader's timer clock
-- stops during suspend, while a Retry-After deadline is wall-clock time.
function Covers:resume()
    if self._stopped then return end
    self._paused = false -- recorded during a hold too; only dispatch waits for release()
    self:_disarm("_rate_cb"); self:_disarm("_retry_cb")
    self._stalled = false
    self:_pump()
end

function Covers:inFlight() return self._in_flight end

-- Stop scheduling follow-up covers (e.g. on exit); results already in flight are still stored.
-- Nothing restarts the queue afterwards except a new schedule() call.
function Covers:stop()
    self._target, self._views, self._stopped = nil, {}, true
    self:_disarm("_rate_cb"); self:_disarm("_retry_cb"); self:_disarm("_hold_cb"); self._held = false
end

return Covers
