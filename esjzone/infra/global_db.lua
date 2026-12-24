-- Global SQLite repository (<data>/esjzone/esjreader.sqlite3).
-- Holds preferences, the account registry, cover URLs, ZSTD-compressed BB8/RGB cover blobs with
-- LRU eviction, seen-update markers, and the anonymous (signed-out) search history and page cache.
local Db = require("esjzone.infra.db")
local JsonFast = require("esjzone.infra.json_fast")

local GlobalDB = {}
GlobalDB.__index = GlobalDB

GlobalDB.APP_ID = 0x45534A47 -- "ESJG"
GlobalDB.SCHEMA_VERSION = 1

-- Typed methods callable directly on the global SqlStore (see infra/sql_store.lua).
GlobalDB.STORE_METHODS = {
    getPreferences = true, setPreferences = true, getAllCoverUrls = true, setCoverUrls = true,
    getSeenUpdates = true, setSeenUpdate = true, getSearchHistory = true, setSearchHistory = true,
    getCacheEntry = true, putCacheEntry = true,
    putCoverBlob = true, getCoverBlob = true, listCoverKeys = true, touchCoverBlobs = true,
    evictCoversToBudget = true, deleteCoverBlob = true,
    storageStats = true, clearCoverBlobs = true, clearBrowseCache = true,
}

local SCHEMA_SQL = [[
CREATE TABLE IF NOT EXISTS schema_meta (
    key        TEXT PRIMARY KEY,
    value      TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS preferences (
    key        TEXT PRIMARY KEY,
    value_json TEXT NOT NULL,
    updated_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS accounts_registry (
    account_key  TEXT PRIMARY KEY,
    display_name TEXT,
    source_id    TEXT NOT NULL DEFAULT 'esj',
    updated_at   INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS cover_urls (
    book_id    TEXT PRIMARY KEY,
    cover_url  TEXT NOT NULL,
    updated_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS cover_blobs (
    cover_key     TEXT NOT NULL,
    variant       TEXT NOT NULL,
    w             INTEGER NOT NULL,
    h             INTEGER NOT NULL,
    bb_type       INTEGER NOT NULL,
    stride        INTEGER NOT NULL,
    decoded_bytes INTEGER NOT NULL,
    zstd_bytes    INTEGER NOT NULL,
    codec_version INTEGER NOT NULL DEFAULT 1,
    last_used_at  INTEGER NOT NULL,
    blob          BLOB NOT NULL,
    PRIMARY KEY (cover_key, variant)
);
CREATE INDEX IF NOT EXISTS idx_cover_blobs_lru ON cover_blobs(last_used_at);
CREATE TABLE IF NOT EXISTS seen_updates (
    book_id    TEXT PRIMARY KEY,
    value_json TEXT NOT NULL,
    updated_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS anon_search_history (
    ordinal    INTEGER PRIMARY KEY,
    query      TEXT NOT NULL UNIQUE,
    updated_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS anon_page_cache (
    cache_key  TEXT PRIMARY KEY,
    kind       TEXT NOT NULL,
    value_json TEXT NOT NULL,
    cached_at  INTEGER NOT NULL,
    byte_size  INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_anon_cache_time ON anon_page_cache(cached_at);
]]

function GlobalDB.open(path, opts)
    opts = opts or {}
    local db, err = Db.open(path, {
        mode = opts.mode,
        journal_mode = opts.journal_mode,
        synchronous = opts.synchronous or "FULL",
        busy_timeout_ms = opts.busy_timeout_ms or 250,
        application_id = GlobalDB.APP_ID,
        expected_version = GlobalDB.SCHEMA_VERSION,
    })
    if not db then return nil, err end

    local ok_uv, uv = pcall(db.userVersion, db)
    if not ok_uv then
        db:close()
        return Db._failSqlite("DB_READ_FAILED", uv)
    end
    if (opts.mode or "rwc") ~= "ro" then
        -- A file that was empty at the probe goes through the locked re-check even if another
        -- process has initialized it since, so its identity is always verified.
        if uv == 0 or db:isInitiallyEmpty() then
            if not db:isInitiallyEmpty() then
                db:close()
                return nil, {code = "DB_CORRUPT", message = "非空資料庫缺少 ESJReader 版本標記", retryable = false}
            end
            local ok, se = db:transaction(function(d)
                -- Another process may have initialized the file since the probe; the owner and
                -- schema checks below then apply to its result.
                local current = d:userVersion()
                if current == GlobalDB.SCHEMA_VERSION then
                    if d:applicationId() == GlobalDB.APP_ID then return true end
                    return nil, {code = "DB_CORRUPT", message = "database identity mismatch", retryable = false}
                end
                if current ~= 0 then
                    return nil, {code = "SCHEMA_UNSUPPORTED", message = "unsupported schema " .. tostring(current), retryable = false}
                end
                local ok_s, e_s = d:execRaw(SCHEMA_SQL)
                if not ok_s then return nil, e_s end
                d:setSchemaMeta(GlobalDB.APP_ID, GlobalDB.SCHEMA_VERSION)
                return true
            end)
            if not ok then
                db:close()
                return nil, se
            end
        elseif uv ~= GlobalDB.SCHEMA_VERSION then
            db:close()
            return nil, {code = "SCHEMA_UNSUPPORTED", message = "不支援的全域資料庫版本：" .. tostring(uv), retryable = false}
        end
    elseif uv ~= GlobalDB.SCHEMA_VERSION then
        db:close()
        return nil, {code = "SCHEMA_UNSUPPORTED", message = "唯讀開啟的全域資料庫版本不符：" .. tostring(uv), retryable = false}
    end

    return setmetatable({db = db, clock = opts.clock or os.time}, GlobalDB)
end

function GlobalDB:close()
    if self.db then self.db:close(); self.db = nil end
end

function GlobalDB:integrityCheck()
    return self.db:integrityCheck()
end

-- Preferences
function GlobalDB:getPreferences()
    local rows, err = self.db:queryAll("SELECT key, value_json FROM preferences;", {})
    if not rows then return nil, err end
    local out = {}
    for i = 1, #rows do
        local val, de = JsonFast.decode(rows[i][2])
        if de then return nil, de end
        out[rows[i][1]] = val
    end
    return out
end

function GlobalDB:setPreference(key, value)
    if value == nil then
        return self.db:run("DELETE FROM preferences WHERE key = ?;", tostring(key))
    end
    local raw, ee = JsonFast.encode(value)
    if not raw then return nil, ee end
    return self.db:run(
        "INSERT OR REPLACE INTO preferences(key, value_json, updated_at) VALUES (?, ?, ?);",
        tostring(key), raw, self.clock()
    )
end

function GlobalDB:setPreferences(map)
    return self.db:transaction(function()
        for k, v in pairs(map or {}) do
            local ok, err = self:setPreference(k, v)
            if not ok then return nil, err end
        end
        return true
    end)
end

-- Accounts registry
function GlobalDB:registerAccount(account_key, display_name, source_id)
    return self.db:run(
        "INSERT OR REPLACE INTO accounts_registry(account_key, display_name, source_id, updated_at) VALUES (?, ?, ?, ?);",
        tostring(account_key), display_name, source_id or "esj", self.clock()
    )
end

function GlobalDB:listAccounts()
    return self.db:queryAll("SELECT account_key, display_name, source_id, updated_at FROM accounts_registry ORDER BY account_key;", {})
end

-- Cover URLs
function GlobalDB:getCoverUrl(book_id)
    local row, err = self.db:queryOne("SELECT cover_url FROM cover_urls WHERE book_id = ?;", {tostring(book_id)})
    if err then return nil, err end
    return row and row[1] or nil
end

function GlobalDB:setCoverUrl(book_id, url)
    return self.db:run(
        "INSERT OR REPLACE INTO cover_urls(book_id, cover_url, updated_at) VALUES (?, ?, ?);",
        tostring(book_id), tostring(url), self.clock()
    )
end

-- book_id -> URL, or false when the book is known to have no cover (stored as "").
function GlobalDB:getAllCoverUrls()
    local rows, err = self.db:queryAll("SELECT book_id, cover_url FROM cover_urls;", {})
    if not rows then return nil, err end
    local out = {}
    for i = 1, #rows do
        local url = rows[i][2]
        out[rows[i][1]] = url ~= "" and url or false
    end
    return out
end

-- Write several cover URLs (false = no cover) in one transaction.
function GlobalDB:setCoverUrls(map)
    return self.db:transaction(function()
        for book_id, url in pairs(map or {}) do
            local ok, e = self:setCoverUrl(book_id, url or "")
            if not ok then return nil, e end
        end
        return true
    end)
end

-- Validate metadata BEFORE creating a one-shot BLOB, and derive authoritative
-- zstd_bytes directly from the bound payload length (never trusting understated counts).
function GlobalDB:putCoverBlob(meta, blob_param)
    if type(meta) ~= "table" or type(meta.cover_key) ~= "string" or #meta.cover_key == 0
        or type(meta.w) ~= "number" or type(meta.h) ~= "number"
        or type(meta.bb_type) ~= "number" or type(meta.stride) ~= "number"
        or type(meta.decoded_bytes) ~= "number" then
        return nil, {code = "INVALID_META", message = "封面快取中繼資料不完整", retryable = false}
    end
    local blob_val, actual_zstd_bytes, berr
    if type(blob_param) == "string" then
        if #blob_param == 0 then
            return nil, {code = "INVALID_BLOB", message = "封面壓縮資料不可為空", retryable = false}
        end
        actual_zstd_bytes = #blob_param
        blob_val, berr = Db.makeBlob(blob_param)
        if not blob_val then return nil, berr end
    elseif Db.isOneShotBlob(blob_param) then
        if blob_param.consumed or blob_param.ptr == nil or blob_param.len <= 0 then
            return nil, {code = "INVALID_BLOB", message = "無效或已消耗的封面 BLOB", retryable = false}
        end
        actual_zstd_bytes = blob_param.len
        blob_val = blob_param
    else
        return nil, {code = "INVALID_BLOB", message = "封面資料必須為字串或 Db one-shot BLOB", retryable = false}
    end
    return self.db:run(
        [[INSERT OR REPLACE INTO cover_blobs(
            cover_key, variant, w, h, bb_type, stride, decoded_bytes, zstd_bytes, codec_version, last_used_at, blob
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);]],
        tostring(meta.cover_key),
        tostring(meta.variant or "grid"),
        math.floor(meta.w),
        math.floor(meta.h),
        math.floor(meta.bb_type),
        math.floor(meta.stride),
        math.floor(meta.decoded_bytes),
        math.floor(actual_zstd_bytes),
        math.floor(meta.codec_version or 1),
        math.floor(meta.last_used_at or self.clock()),
        blob_val
    )
end

-- Reads cover blob metadata + raw compressed bytes (or passes live SQLite BLOB pointer to `decode_fn(meta, ptr, len)`).
function GlobalDB:getCoverBlob(cover_key, variant, decode_fn)
    return self.db:queryOne(
        [[SELECT w, h, bb_type, stride, decoded_bytes, zstd_bytes, codec_version, last_used_at, blob
          FROM cover_blobs WHERE cover_key = ? AND variant = ?;]],
        {tostring(cover_key), tostring(variant or "grid")},
        function(row)
            local meta = {
                cover_key = tostring(cover_key),
                variant = tostring(variant or "grid"),
                w = Db.toNumber(row[1]),
                h = Db.toNumber(row[2]),
                bb_type = Db.toNumber(row[3]),
                stride = Db.toNumber(row[4]),
                decoded_bytes = Db.toNumber(row[5]),
                zstd_bytes = Db.toNumber(row[6]),
                codec_version = Db.toNumber(row[7]),
                last_used_at = Db.toNumber(row[8]),
            }
            local cell = row[9]
            if decode_fn then
                return decode_fn(meta, cell[1], cell[2])
            end
            meta.bytes = Db.copyBlobToString(cell)
            return meta
        end
    )
end

function GlobalDB:touchCoverBlob(cover_key, variant)
    return self.db:run(
        "UPDATE cover_blobs SET last_used_at = ? WHERE cover_key = ? AND variant = ?;",
        self.clock(), tostring(cover_key), tostring(variant or "grid")
    )
end

-- Set of cover keys stored for a variant (a few KB even for a large library).
function GlobalDB:listCoverKeys(variant)
    local rows, err = self.db:queryAll("SELECT cover_key FROM cover_blobs WHERE variant = ?;", {tostring(variant or "grid")})
    if not rows then return nil, err end
    local out = {}
    for i = 1, #rows do out[rows[i][1]] = true end
    return out
end

-- Record recent use of several covers in one transaction (used before eviction, not per render).
function GlobalDB:touchCoverBlobs(keys, variant, at)
    at = math.floor(at or self.clock())
    return self.db:transaction(function()
        for key in pairs(keys or {}) do
            local ok, e = self.db:run("UPDATE cover_blobs SET last_used_at = ? WHERE cover_key = ? AND variant = ?;",
                at, tostring(key), tostring(variant or "grid"))
            if not ok then return nil, e end
        end
        return true
    end)
end

function GlobalDB:clearCoverBlobs()
    return self.db:run("DELETE FROM cover_blobs;")
end

function GlobalDB:deleteCoverBlob(cover_key, variant)
    return self.db:run("DELETE FROM cover_blobs WHERE cover_key = ? AND variant = ?;",
        tostring(cover_key), tostring(variant or "grid"))
end

-- Removes least recently used covers until the total fits; returns the count and the removed keys.
function GlobalDB:evictCoversToBudget(max_bytes, pinned_set)
    pinned_set = pinned_set or {}
    local row, err = self.db:queryOne("SELECT COALESCE(SUM(zstd_bytes), 0) FROM cover_blobs;", {})
    if err then return nil, err end
    local total = row and row[1] or 0
    if total <= max_bytes then return 0, {} end

    local victims, verr = self.db:queryAll(
        "SELECT cover_key, variant, zstd_bytes FROM cover_blobs ORDER BY last_used_at ASC;", {}
    )
    if not victims then return nil, verr end

    local removed, removed_keys = 0, {}
    local ok, terr = self.db:transaction(function()
        for i = 1, #victims do
            if total <= max_bytes then break end
            local ck, var, sz = victims[i][1], victims[i][2], victims[i][3]
            if not pinned_set[ck] and not pinned_set[ck .. ":" .. var] then
                local del_ok, de = self.db:run(
                    "DELETE FROM cover_blobs WHERE cover_key = ? AND variant = ?;", ck, var
                )
                if not del_ok then return nil, de end
                total = total - sz
                removed = removed + 1
                removed_keys[ck] = true
            end
        end
        return true
    end)
    if not ok then return nil, terr end
    return removed, removed_keys
end

-- Seen-update markers (book_id -> last seen update marker)
function GlobalDB:setSeenUpdate(book_id, value)
    local raw, ee = JsonFast.encode(value)
    if not raw then return nil, ee end
    return self.db:run(
        "INSERT OR REPLACE INTO seen_updates(book_id, value_json, updated_at) VALUES (?, ?, ?);",
        tostring(book_id), raw, self.clock()
    )
end

function GlobalDB:getSeenUpdates()
    local rows, err = self.db:queryAll("SELECT book_id, value_json FROM seen_updates;", {})
    if not rows then return nil, err end
    local out = {}
    for i = 1, #rows do
        local val, de = JsonFast.decode(rows[i][2])
        if de then return nil, de end
        out[rows[i][1]] = val
    end
    return out
end

-- Anonymous search history
function GlobalDB:setAnonSearchHistory(list)
    return self.db:transaction(function()
        local ok, de = self.db:run("DELETE FROM anon_search_history;")
        if not ok then return nil, de end
        local now = self.clock()
        local seen = {}
        local ord = 0
        for _, q in ipairs(list or {}) do
            if type(q) == "string" and #q > 0 and not seen[q] then
                seen[q] = true
                ord = ord + 1
                local iok, ie = self.db:run(
                    "INSERT INTO anon_search_history(ordinal, query, updated_at) VALUES (?, ?, ?);",
                    ord, q, now
                )
                if not iok then return nil, ie end
            end
        end
        return true
    end)
end

function GlobalDB:getAnonSearchHistory()
    local rows, err = self.db:queryAll("SELECT query FROM anon_search_history ORDER BY ordinal ASC;", {})
    if not rows then return nil, err end
    local out = {}
    for i = 1, #rows do out[i] = rows[i][1] end
    return out
end

-- Same names as AccountDB, so Screens/App use either store alike.
function GlobalDB:getSearchHistory() return self:getAnonSearchHistory() end
function GlobalDB:setSearchHistory(list) return self:setAnonSearchHistory(list) end
function GlobalDB:getCacheEntry(cache_key)
    local entry, err = self:getAnonCache(cache_key)
    if not entry then return nil, err end
    return {value = entry.value, fetched_at = entry.cached_at}
end
function GlobalDB:putCacheEntry(cache_key, kind, value, fetched_at)
    local ok, err = self:putAnonCache(cache_key, kind, value, fetched_at)
    if not ok or kind ~= "comments" then return ok, err end
    -- Same limit as in the account store: one entry per opened chapter, the 40 latest are kept.
    return self.db:run([[DELETE FROM anon_page_cache WHERE kind = 'comments' AND cache_key NOT IN (
        SELECT cache_key FROM anon_page_cache WHERE kind = 'comments' ORDER BY cached_at DESC, rowid DESC LIMIT 40);]])
end

-- Anonymous page cache
function GlobalDB:putAnonCache(cache_key, kind, value, cached_at)
    local raw, ee = JsonFast.encode(value)
    if not raw then return nil, ee end
    return self.db:run(
        "INSERT OR REPLACE INTO anon_page_cache(cache_key, kind, value_json, cached_at, byte_size) VALUES (?, ?, ?, ?, ?);",
        tostring(cache_key), tostring(kind), raw, math.floor(cached_at or self.clock()), #raw
    )
end

function GlobalDB:getAnonCache(cache_key)
    local row, err = self.db:queryOne(
        "SELECT value_json, cached_at FROM anon_page_cache WHERE cache_key = ?;",
        {tostring(cache_key)}
    )
    if err or not row then return nil, err end
    local val, de = JsonFast.decode(row[1])
    if de then return nil, de end
    return {value = val, cached_at = row[2]}
end

-- Browsing pages (shelves, discovery, category, search). Book details are kept: offline reading
-- resolves its catalog from them.
function GlobalDB:clearBrowseCache()
    return self.db:run("DELETE FROM anon_page_cache WHERE kind <> 'detail';")
end

function GlobalDB:storageStats()
    local c_row, e1 = self.db:queryOne("SELECT COUNT(*), COALESCE(SUM(zstd_bytes), 0) FROM cover_blobs;", {})
    if e1 then return nil, e1 end
    local p_row, e2 = self.db:queryOne(
        "SELECT COUNT(*), COALESCE(SUM(byte_size), 0) FROM anon_page_cache WHERE kind <> 'detail';", {})
    if e2 then return nil, e2 end
    return {
        cover_count = c_row and c_row[1] or 0,
        cover_bytes = c_row and c_row[2] or 0,
        anon_cache_count = p_row and p_row[1] or 0,
        anon_cache_bytes = p_row and p_row[2] or 0,
    }
end

return GlobalDB
