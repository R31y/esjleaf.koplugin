-- In-memory stand-in for an account SqlStore in plain-LuaJIT unit tests (no SQLite there).
-- It mirrors AccountDB's typed methods, their column sets and their atomic semantics, plus the
-- generic get/put/remove/keys records that have not moved to dedicated tables yet.
local Util = require("esjzone.domain.util")

local PROGRESS_FIELDS = {"book_id", "chapter_key", "content_revision", "rend_id", "publication_revision", "xpointer",
    "paragraph_digest", "chapter_fraction", "spine_index", "source_url", "local_seq", "updated_at"}
local OUTBOX_FIELDS = {"book_id", "account_key", "event_id", "session_generation", "chapter_key", "source_url",
    "local_seq", "base_remote_fingerprint", "status", "attempts", "retry_at"}
local BASE_FIELDS = {"book_id", "fingerprint", "chapter_key", "precision", "confirmed_at"}

local function pick(value, fields)
    local out = {}
    for _, f in ipairs(fields) do out[f] = value[f] end
    return out
end

local M = {}
M.__index = M

function M.new(opts)
    opts = opts or {}
    return setmetatable({root = opts.root or "memory-root", account_key = opts.account_key, data = {},
        progress = {}, outbox = {}, base = {}, clock = opts.clock or os.time}, M)
end

-- Generic records
function M:get(key, default)
    local v = self.data[key]
    if v == nil then return default end
    return Util.copy(v)
end
function M:put(key, value) self.data[key] = Util.copy(value); return true end
function M:remove(key) self.data[key] = nil; return true end
function M:keys(prefix)
    local out = {}
    for key in pairs(self.data) do
        if key:sub(1, #prefix) == prefix then out[#out + 1] = key:sub(#prefix + 1) end
    end
    table.sort(out)
    return out
end

local function sorted_ids(map)
    local out = {}
    for id in pairs(map) do out[#out + 1] = id end
    table.sort(out)
    return out
end

-- Progress, outbox and sync base
function M:getProgress(book_id)
    local p = self.progress[tostring(book_id)]
    return p and Util.copy(p) or nil
end
function M:saveProgress(progress, outbox)
    if outbox then
        local ok, e = self:saveOutbox(outbox)
        if not ok then return nil, e end
    end
    local row = pick(progress, PROGRESS_FIELDS)
    row.book_id = tostring(progress.book_id)
    row.local_seq = math.floor(tonumber(progress.local_seq) or 0)
    row.updated_at = row.updated_at or self.clock()
    self.progress[row.book_id] = row
    return true
end
function M:listProgressBookIds() return sorted_ids(self.progress) end

function M:getOutbox(book_id)
    local o = self.outbox[tostring(book_id)]
    return o and Util.copy(o) or nil
end
function M:saveOutbox(item)
    if self.account_key and item.account_key and item.account_key ~= self.account_key then
        return nil, {code = "ACCOUNT_MISMATCH", message = "outbox account mismatch", retryable = false}
    end
    local row = pick(item, OUTBOX_FIELDS)
    row.book_id = tostring(item.book_id)
    row.account_key = item.account_key or self.account_key
    row.local_seq = math.floor(tonumber(item.local_seq) or 0)
    row.session_generation = math.floor(tonumber(item.session_generation) or 0)
    row.status = row.status or "pending"
    row.attempts = math.floor(tonumber(item.attempts) or 0)
    self.outbox[row.book_id] = row
    return true
end
function M:clearOutbox(book_id) self.outbox[tostring(book_id)] = nil; return true end
function M:listOutboxBookIds() return sorted_ids(self.outbox) end

function M:getSyncBase(book_id)
    local b = self.base[tostring(book_id)]
    return b and Util.copy(b) or nil
end
function M:saveSyncBase(base)
    local row = pick(base, BASE_FIELDS)
    row.book_id = tostring(base.book_id)
    row.precision = row.precision or "chapter"
    row.confirmed_at = row.confirmed_at or self.clock()
    self.base[row.book_id] = row
    return true
end

function M:recordReading(position, make_intent)
    local old = self:getProgress(position.book_id)
    local base = self:getSyncBase(position.book_id)
    local p = {}
    for k, v in pairs(position) do p[k] = v end
    p.local_seq = tonumber(position.local_seq) or ((old and tonumber(old.local_seq) or 0) + 1)
    local ok, e = self:saveProgress(p, make_intent and make_intent(p, base or {}) or nil)
    if not ok then return nil, e end
    return p
end
function M:confirmSync(book_id, base, expected)
    if expected then
        local cur = self:getOutbox(book_id)
        if not cur or cur.local_seq ~= expected.local_seq or cur.chapter_key ~= expected.chapter_key then return false end
    end
    local row = {book_id = book_id}
    for k, v in pairs(base) do row[k] = v end
    self:saveSyncBase(row)
    self:clearOutbox(book_id)
    return true
end
function M:saveSyncBaseIfIdle(base)
    if self:getOutbox(base.book_id) then return false end
    return self:saveSyncBase(base)
end

return M
