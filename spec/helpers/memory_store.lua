-- In-memory stand-in for an account SqlStore in plain-LuaJIT unit tests (no SQLite there).
-- It mirrors AccountDB's typed methods, their column sets and their atomic semantics. Like the
-- real store, it has no generic keyed records.
local Util = require("esjzone.domain.util")
local Rendition = require("esjzone.domain.rendition")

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
    return setmetatable({root = opts.root or "memory-root", account_key = opts.account_key,
        progress = {}, outbox = {}, base = {}, clock = opts.clock or os.time}, M)
end

local function sorted_ids(map)
    local out = {}
    for id in pairs(map) do out[#out + 1] = id end
    table.sort(out)
    return out
end

-- Search history and page cache (same names on the global and account stores)
function M:getSearchHistory() return Util.copy(self.search or {}) end
function M:setSearchHistory(list) self.search = Util.copy(list or {}); return true end
function M:getCacheEntry(key)
    local entry = self.cache and self.cache[key]
    return entry and Util.copy(entry) or nil
end
function M:putCacheEntry(key, _, value, fetched_at)
    self.cache = self.cache or {}
    self.cache[key] = {value = Util.copy(value), fetched_at = fetched_at or self.clock()}
    return true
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

-- Chapter cache (chapter_blobs_meta)
local CHAPTER_FIELDS = {"book_id", "chapter_key", "content_revision", "title", "source_url", "xhtml_path", "assets",
    "completeness", "updated_at"}
function M:getChapterBlob(book_id, chapter_key)
    self.chapters = self.chapters or {}
    local row = self.chapters[tostring(book_id) .. "\0" .. tostring(chapter_key)]
    return row and Util.copy(row) or nil
end
function M:upsertChapterBlob(meta)
    self.chapters = self.chapters or {}
    local row = pick(meta, CHAPTER_FIELDS)
    row.book_id, row.chapter_key = tostring(meta.book_id), tostring(meta.chapter_key)
    row.assets = Util.copy(meta.assets or {})
    row.completeness = row.completeness or "complete"
    row.updated_at = row.updated_at or self.clock()
    self.chapters[row.book_id .. "\0" .. row.chapter_key] = row
    return true
end
function M:removeChapterBlob(book_id, chapter_key)
    if self.chapters then self.chapters[tostring(book_id) .. "\0" .. tostring(chapter_key)] = nil end
    return true
end

-- Publications: one record per EPUB file, newest first
local ENTRY_FIELDS = {"spine_index", "chapter_key", "title", "source_url", "href", "content_revision"}
local function publication_row(record)
    local row = {book_id = tostring(record.book_id), title = record.title, revision = record.revision,
        epub_path = record.epub_path, book_title = record.book_title, author = record.author,
        source_url = record.source_url, completeness = "complete", entries = {}}
    row.chapter_to_href, row.chapter_to_spine = {}, {}
    for i, entry in ipairs(record.entries or {}) do
        row.entries[i] = pick(entry, ENTRY_FIELDS)
        row.chapter_to_href[entry.chapter_key], row.chapter_to_spine[entry.chapter_key] = entry.href, entry.spine_index
    end
    return row
end
function M:listPublications(book_id)
    local out = {}
    for _, row in ipairs(self.publications or {}) do
        if book_id == nil or row.book_id == tostring(book_id) then out[#out + 1] = Util.copy(row) end
    end
    return out
end
function M:findPublicationByPath(path)
    for _, row in ipairs(self.publications or {}) do
        if row.epub_path == path then return Util.copy(row) end
    end
end
function M:listPublicationBookIds()
    local seen = {}
    for _, row in ipairs(self.publications or {}) do seen[row.book_id] = true end
    return sorted_ids(seen)
end
-- Same rules as AccountDB:commitPublication (Rendition.signature identity, observed-stale supersede).
local function check_repeat(old, row, opts)
    local have = Rendition.signature(old)
    if have == Rendition.signature(row) then return "same" end
    if opts and opts.supersede == have then return "replace" end
    return nil, {code = "RENDITION_CONFLICT", message = "conflicting rendition", retryable = false}
end
function M:commitPublication(record, opts)
    self.publications = self.publications or {}
    local row = publication_row(record)
    for i, old in ipairs(self.publications) do
        if old.epub_path == record.epub_path then
            local how, e = check_repeat(old, row, opts)
            if not how then return nil, e end
            if how == "same" then return true end
            table.remove(self.publications, i)
            break
        end
    end
    table.insert(self.publications, 1, row)
    return true
end
function M:replacePublications(records, check)
    if check and not check(self:listPublications()) then return false end
    local by_path = {}
    for _, old in ipairs(self.publications or {}) do by_path[old.epub_path] = old end
    local next_rows, seen = {}, {}
    for _, record in ipairs(records) do
        if not seen[record.epub_path] then
            local row = publication_row(record)
            if by_path[record.epub_path] then
                local how, e = check_repeat(by_path[record.epub_path], row)
                if not how then return nil, e end
                row = by_path[record.epub_path]
            end
            next_rows[#next_rows + 1] = row; seen[record.epub_path] = true
        end
    end
    self.publications = next_rows
    return true
end

-- Download jobs, newest first (job objects as the Download service uses them)
local function job_copy(job)
    local c = Util.copy(job)
    c._dirty = nil
    return c
end
-- Like AccountDB: a partial save (dirty set) needs an existing job and only changes the per-chapter
-- state of the dirty chapters; a full save (no dirty set) replaces or inserts the whole job.
local PER_CHAPTER = {"completed", "failed", "attempts"}
function M:saveDownloadJob(job, dirty)
    if self.account_key and job.account_key and job.account_key ~= self.account_key then
        return nil, {code = "ACCOUNT_MISMATCH", message = "download job belongs to another account", retryable = false}
    end
    self.jobs = self.jobs or {}
    for i, old in ipairs(self.jobs) do
        if old.job_id == job.job_id then
            local row = job_copy(job)
            if dirty then
                for _, field in ipairs(PER_CHAPTER) do
                    local merged = Util.copy(old[field] or {})
                    for key in pairs(dirty) do merged[key] = row[field] and row[field][key] or nil end
                    row[field] = (field ~= "attempts" or next(merged)) and merged or nil
                end
            end
            self.jobs[i] = row
            return true
        end
    end
    if dirty then return nil, {code = "NOT_FOUND", message = "download job was removed", retryable = false} end
    table.insert(self.jobs, 1, job_copy(job))
    return true
end
function M:listDownloadJobs()
    local out = {}
    for i, job in ipairs(self.jobs or {}) do out[i] = job_copy(job) end
    return out
end
function M:getDownloadJob(job_id)
    for _, job in ipairs(self.jobs or {}) do
        if job.job_id == job_id then return job_copy(job) end
    end
end
function M:retainDownloadJobs(keep_ids)
    local kept = {}
    for _, job in ipairs(self.jobs or {}) do
        if keep_ids[job.job_id] then kept[#kept + 1] = job end
    end
    self.jobs = kept
    return true
end
function M:applyLibraryRemoval(records, keep_job_ids, check)
    if check and not check(self:listPublications(), self:listDownloadJobs()) then return false end
    local before = Util.copy(self.publications or {})
    local ok, e = self:replacePublications(records)
    if not ok then self.publications = before; return nil, e end
    return self:retainDownloadJobs(keep_job_ids)
end
function M:commitJobStep(job, dirty, publication, opts)
    local jobs_before, pubs_before = Util.copy(self.jobs or {}), Util.copy(self.publications or {})
    local ok, e = self:saveDownloadJob(job, dirty or {})
    if ok and publication then ok, e = self:commitPublication(publication, opts) end
    if not ok then self.jobs, self.publications = jobs_before, pubs_before; return nil, e end
    return true
end

-- Global-store cover methods (same names and semantics as GlobalDB)
function M:getAllCoverUrls() return Util.copy(self.cover_urls or {}) end
function M:setCoverUrls(map)
    self.cover_urls = self.cover_urls or {}
    for id, url in pairs(map or {}) do self.cover_urls[id] = url or false end
    self.writes = (self.writes or 0) + 1
    return true
end
function M:listCoverKeys(variant)
    local out = {}
    for k, row in pairs(self.cover_blobs or {}) do if row.variant == (variant or "grid") then out[k] = true end end
    return out
end
function M:putCoverBlob(meta, bytes)
    self.cover_blobs = self.cover_blobs or {}
    local row = Util.copy(meta)
    row.variant = row.variant or "grid"
    row.bytes, row.zstd_bytes = bytes, #bytes
    row.seq = (self.cover_seq or 0) + 1; self.cover_seq = row.seq
    self.cover_blobs[meta.cover_key] = row
    self.writes = (self.writes or 0) + 1
    return true
end
function M:getCoverBlob(key)
    self.cover_reads = (self.cover_reads or 0) + 1
    local row = self.cover_blobs and self.cover_blobs[key]
    return row and Util.copy(row) or nil
end
function M:touchCoverBlobs(keys)
    for k in pairs(keys or {}) do
        local row = self.cover_blobs and self.cover_blobs[k]
        if row then row.seq = (self.cover_seq or 0) + 1; self.cover_seq = row.seq end
    end
    self.writes = (self.writes or 0) + 1
    return true
end
function M:deleteCoverBlob(key)
    if self.cover_blobs then self.cover_blobs[key] = nil end
    return true
end
function M:evictCoversToBudget(budget, pinned)
    local rows, total = {}, 0
    for k, row in pairs(self.cover_blobs or {}) do rows[#rows + 1] = {k, row}; total = total + row.zstd_bytes end
    table.sort(rows, function(a, b) return a[2].seq < b[2].seq end)
    local removed, keys = 0, {}
    for _, entry in ipairs(rows) do
        if total <= budget then break end
        if not (pinned or {})[entry[1]] then
            self.cover_blobs[entry[1]] = nil; total = total - entry[2].zstd_bytes
            removed = removed + 1; keys[entry[1]] = true
        end
    end
    return removed, keys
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
