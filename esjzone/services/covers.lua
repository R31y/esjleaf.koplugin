-- Bookshelf covers: grayscale ZSTD thumbnails in GlobalDB.cover_blobs.
--
-- The resident worker downloads, decodes, scales and compresses each cover (`fetch_cover` on the
-- worker's "cover" lane, which keeps its HTTP connection alive between covers); the UI thread only
-- verifies the staged result and stores it. Rendering a cover decompresses its blob into a fresh
-- BB8 (about 0.1 ms) owned by the widget that shows it; a small memory LRU keeps recently shown
-- blobs so page turns read nothing from disk. Page turns never write: use is recorded in memory and
-- written in one batch right before the next eviction.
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
        clock = opts.clock or os.time,
        variant = opts.variant or CoverCodec.VARIANT,
        disk_budget = opts.disk_budget or 32 * 1024 * 1024,
        memory_budget = opts.memory_budget or 3 * 1024 * 1024,
        max_in_flight = math.max(1, math.min(tonumber(opts.max_in_flight) or 4, 8)),
        _known = nil, _urls = nil,
        _mem = {}, _mem_bytes = 0, _mem_seq = 0,
        _touched = {},
        _jobs = {}, _in_flight = 0, _failed = {}, _target = nil,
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
    local ok, e = self.store:setCoverUrls(changed)
    if not ok then self._urls = nil; return nil, e end
    for id, url in pairs(changed) do urls[id] = url end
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
    local bb = CoverCodec.decode(item.meta, item.bytes)
    if not bb then self:_forget(key); pcall(self.store.deleteCoverBlob, self.store, key, self.variant) end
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
    if next(self._touched) then
        if self.store:touchCoverBlobs(self._touched, self.variant, self.clock()) then self._touched = {} end
    end
    local protect = {[key] = true}
    for k in pairs(pinned or {}) do protect[k] = true end
    local _, removed = self.store:evictCoversToBudget(self.disk_budget, protect)
    for k in pairs(removed or {}) do self:_forget(k) end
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

-- In-process fetch (forked EPUB packaging task, or no worker): same format, same table.
function Covers:fetchNow(book)
    local url = self:urlFor(book)
    if not url then return failure("COVER_MISSING") end
    local key, ke = CoverCodec.key(url)
    if not key then return nil, ke end
    if not self.http or type(self.http.fetchAsset) ~= "function" then return failure("COVER_TRANSPORT") end
    local asset, e = self.http:fetchAsset(url, {max_bytes = 16 * 1024 * 1024, allow_webp = true})
    if not asset then return nil, e end
    local encoded, ee = CoverCodec.encode(asset.body, asset.mime)
    if not encoded then return nil, ee end
    return self:_store(key, encoded)
end

-- A PNG of the stored cover for EPUB packaging (fetched first when allowed), or nil.
function Covers:exportPng(book, directory, opts)
    local token = self:token(book)
    if not token and opts and opts.fetch then
        if self:fetchNow(book) then token = self:token(book) end
    end
    if not token then return nil end
    local path = directory .. "/" .. key_of(token) .. ".png"
    local existing = io.open(path, "rb")
    if existing then existing:close(); return path end
    local bb = self:image(token)
    if not bb then return nil end
    local ok = pcall(function()
        local Epub = require("esjzone.infra.epub")
        assert(Epub.mkdir(directory))
        bb:writePNG(path .. ".tmp")
        assert(os.rename(path .. ".tmp", path))
    end)
    bb:free()
    if not ok then os.remove(path .. ".tmp"); return nil end
    return path
end

-- Scheduling ---------------------------------------------------------------------------------------
-- schedule(books, priorities, on_update, target): fetch missing covers through the worker, the
-- lowest priority tier first (1 = visible), at most max_in_flight at once, up to MAX_ATTEMPTS per
-- cover for the current target. on_update(ready_ids) runs after each completed cover. A new target
-- (another view or page) starts with fresh attempt counts. With nothing in flight, no timer runs.
function Covers:schedule(books, priorities, on_update, target)
    if not self.bus then return end
    local urls = self:urls()
    local known = self:_knownKeys()
    if not urls or not known then return end
    if not self._target or self._target.id ~= target then self._failed = {} end
    priorities = priorities or {}
    self._target = {id = target, books = books, priorities = priorities, on_update = on_update}
    local needed, active = {}, nil
    for _, book in ipairs(books or {}) do
        local id = book.book_id
        if id then
            local url = self:urlFor(book)
            local key = url and CoverCodec.key(url)
            local missing = (key and not known[key]) or (not url and urls[id] == nil)
            needed[id] = (self._failed[id] or 0) < Covers.MAX_ATTEMPTS and missing and not self._jobs[id] and book or nil
            if needed[id] or self._jobs[id] then active = math.min(active or math.huge, priorities[id] or 1) end
        end
    end
    for _, book in ipairs(books or {}) do
        if self._in_flight >= self.max_in_flight then break end
        local id = book.book_id
        if id and needed[id] and (priorities[id] or 1) == active then
            needed[id] = nil
            self:_submit(book)
        end
    end
end

function Covers:_pinned()
    local pinned = {}
    for _, book in ipairs(self._target and self._target.books or {}) do
        local key = self:key(book)
        if key then pinned[key] = true end
    end
    return pinned
end

function Covers:_submit(book)
    local id = book.book_id
    local url = self:urlFor(book)
    self._jobs[id] = true
    self._in_flight = self._in_flight + 1
    local sync, done = true, false
    local function finish(result, err)
        if done then return end
        done = true
        self._jobs[id] = nil
        self._in_flight = math.max(0, self._in_flight - 1)
        local ready = false
        if not result then
            self._failed[id] = (self._failed[id] or 0) + 1
        elseif result.missing then
            self:rememberUrls({[id] = false})
        else
            if result.cover_url ~= url then self:rememberUrls({[id] = result.cover_url}) end
            if self:commit(result, self:_pinned()) then ready = true
            else self._failed[id] = (self._failed[id] or 0) + 1 end
        end
        local target = self._target
        if sync or not target then return end
        if ready and target.on_update then target.on_update({[id] = true}) end
        self:schedule(target.books, target.priorities, target.on_update, target.id)
        return err
    end
    local payload = {book_id = id, url = url, variant = self.variant, max_w = CoverCodec.MAX_W, max_h = CoverCodec.MAX_H}
    local job, e = self.bus:submit("fetch_cover", payload, {lane = "cover"}, finish)
    sync = false
    if not job then finish(nil, e) end
end

function Covers:inFlight() return self._in_flight end

-- Stop scheduling follow-up covers (e.g. on exit); results already in flight are still stored.
function Covers:stop() self._target = nil end

return Covers
