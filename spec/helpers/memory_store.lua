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
function M:putCacheEntry(key, kind, value, fetched_at)
    self.cache = self.cache or {}
    self.cache[key] = {value = Util.copy(value), fetched_at = fetched_at or self.clock(), kind = kind}
    if kind == "detail" and type(value) == "table" and value.book_id ~= nil then
        self.catalog_revisions = self.catalog_revisions or {}
        local rev = type(value.catalog_revision) == "string" and value.catalog_revision ~= "" and value.catalog_revision or nil
        self.catalog_revisions[tostring(value.book_id)] = rev
    end
    return true
end
function M:getCachedCatalogRevision(book_id)
    return self.catalog_revisions and self.catalog_revisions[tostring(book_id)] or nil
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
    self._save_order = (self._save_order or 0) + 1
    row._order = self._save_order
    self.progress[row.book_id] = row
    return true
end
function M:listProgressBookIds() return sorted_ids(self.progress) end
function M:listRecentProgress(limit)
    local local_chapters = {}
    for _, pub in ipairs(self.publications or {}) do
        if not pub.archived then
            for _, entry in ipairs(pub.entries or {}) do local_chapters[tostring(pub.book_id) .. "\0" .. entry.chapter_key] = true end
        end
    end
    local list = {}
    for id, p in pairs(self.progress) do if local_chapters[id .. "\0" .. tostring(p.chapter_key)] then list[#list+1] = p end end
    table.sort(list, function(a, b)
        if (a.updated_at or 0) ~= (b.updated_at or 0) then return (a.updated_at or 0) > (b.updated_at or 0) end
        return (a._order or 0) > (b._order or 0)
    end)
    local out = {}
    for i = 1, math.min(#list, limit or 1) do out[i] = list[i] end
    return out
end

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

-- Chapter cache (chapter_blobs_meta): keyed by (book_id, chapter_key, content_revision) so older
-- revisions remain addressable for CAS-pinned offline rebuilds after a later refresh.
local CHAPTER_FIELDS = {"book_id", "chapter_key", "content_revision", "title", "source_url", "xhtml_path", "assets",
    "completeness", "updated_at"}
function M:getChapterBlob(book_id, chapter_key, content_revision)
    self.chapters = self.chapters or {}
    local list = self.chapters[tostring(book_id) .. "\0" .. tostring(chapter_key)]
    if not list or #list == 0 then return nil end
    if type(content_revision) == "string" and content_revision ~= "" then
        for i = #list, 1, -1 do
            if list[i].content_revision == content_revision then return Util.copy(list[i]) end
        end
        return nil
    end
    return Util.copy(list[#list])
end
function M:upsertChapterBlob(meta)
    self.chapters = self.chapters or {}
    local row = pick(meta, CHAPTER_FIELDS)
    row.book_id, row.chapter_key = tostring(meta.book_id), tostring(meta.chapter_key)
    row.assets = Util.copy(meta.assets or {})
    row.completeness = row.completeness or "complete"
    row.updated_at = row.updated_at or self.clock()
    local k = row.book_id .. "\0" .. row.chapter_key
    local list = self.chapters[k]
    if not list then list = {}; self.chapters[k] = list end
    for i = #list, 1, -1 do
        if list[i].content_revision == row.content_revision then table.remove(list, i) end
    end
    list[#list + 1] = row
    return true
end
function M:removeChapterBlob(book_id, chapter_key, content_revision)
    if not self.chapters then return true end
    local k = tostring(book_id) .. "\0" .. tostring(chapter_key)
    if content_revision == nil then
        self.chapters[k] = nil
    else
        local list = self.chapters[k] or {}
        for i = #list, 1, -1 do
            if list[i].content_revision == content_revision then table.remove(list, i) end
        end
    end
    return true
end

-- Publications: one record per EPUB file, newest first
local ENTRY_FIELDS = {"spine_index", "chapter_key", "title", "source_url", "href", "content_revision"}
local Hash = require("esjzone.infra.hash")
local function short_id(value) return Hash.sha256(value):sub(1, 32) end
local function pub_identity(record)
    local kind = record.kind or "custom_selection"
    local volume_key = record.volume_key
    local pinned
    if record.pinned ~= nil then pinned = record.pinned == true
    else pinned = (kind == "offline_volume" or kind == "offline_book") end
    local pub_id = record.pub_id
    if type(pub_id) ~= "string" or pub_id == "" then
        local book_id = tostring(record.book_id)
        if kind == "online_chapter" and #(record.entries or {}) == 1 then
            pub_id = "ch:" .. book_id .. ":" .. short_id(tostring(record.entries[1].chapter_key))
        elseif kind == "offline_volume" then
            pub_id = "vol:" .. book_id .. ":" .. short_id(tostring(volume_key or "default"))
                .. (record.slice_key and (":" .. short_id(tostring(record.slice_key))) or "")
        elseif kind == "offline_book" then
            pub_id = "book:" .. book_id
                .. (record.slice_key and (":" .. short_id(tostring(record.slice_key))) or "")
        else
            local keys = {book_id}
            for i, entry in ipairs(record.entries or {}) do keys[i + 1] = tostring(entry.chapter_key) end
            pub_id = "sel:" .. book_id .. ":" .. short_id(table.concat(keys, "\n"))
        end
    end
    return pub_id, kind, volume_key, pinned
end
local function publication_row(record)
    local pub_id, kind, volume_key, pinned = pub_identity(record)
    local rend_id = record.rend_id or ("rend:" .. short_id(record.epub_path))
    local row = {rend_id = rend_id, pub_id = pub_id, book_id = tostring(record.book_id), title = record.title,
        revision = record.revision, epub_path = record.epub_path, book_title = record.book_title,
        author = record.author, source_url = record.source_url, kind = kind, volume_key = volume_key,
        pinned = pinned, is_active = true, archived = record.archived == true, completeness = "complete", entries = {}}
    row.chapter_to_href, row.chapter_to_spine = {}, {}
    for i, entry in ipairs(record.entries or {}) do
        row.entries[i] = pick(entry, ENTRY_FIELDS)
        row.chapter_to_href[entry.chapter_key], row.chapter_to_spine[entry.chapter_key] = entry.href, entry.spine_index
    end
    return row
end
function M:publicationGen() return self._pub_gen or 0 end
local function bump_pub_gen(self) self._pub_gen = (self._pub_gen or 0) + 1 end
local function sync_active_flags(self)
    local newest = {}
    for _, row in ipairs(self.publications or {}) do
        if not row.archived and not newest[row.pub_id] then newest[row.pub_id] = row.rend_id end
    end
    for _, row in ipairs(self.publications or {}) do
        row.is_active = (not row.archived) and (newest[row.pub_id] == row.rend_id)
    end
end
function M:listPublications(book_id)
    local out = {}
    for _, row in ipairs(self.publications or {}) do
        if not row.archived and (book_id == nil or row.book_id == tostring(book_id)) then
            out[#out + 1] = Util.copy(row)
        end
    end
    return out
end
function M:listArchivedPublications(book_id)
    local out = {}
    for _, row in ipairs(self.publications or {}) do
        if row.archived and (book_id == nil or row.book_id == tostring(book_id)) then
            out[#out + 1] = Util.copy(row)
        end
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
    for _, row in ipairs(self.publications or {}) do if not row.archived then seen[row.book_id] = true end end
    return sorted_ids(seen)
end
function M:listActiveFamilyRendIds(book_id, kind, volume_key)
    local out = {}
    for _, row in ipairs(self.publications or {}) do
        if not row.archived and row.is_active ~= false and row.book_id == tostring(book_id) and row.kind == kind
            and (kind ~= "offline_volume" or row.volume_key == volume_key) then
            out[#out + 1] = row.rend_id
        end
    end
    table.sort(out)
    return out
end
local function family_gen_key(book_id, kind, volume_key)
    if kind == "offline_volume" and type(volume_key) == "string" and volume_key ~= "" then
        return "vol:" .. tostring(book_id) .. ":" .. volume_key
    elseif kind == "offline_book" then
        return "book:" .. tostring(book_id)
    end
    return nil
end
function M:getFamilyGeneration(book_id, kind, volume_key)
    local fk = family_gen_key(book_id, kind, volume_key)
    if not fk then return 0 end
    return self.family_gens and self.family_gens[fk] or 0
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
    local inserted = false
    for i, old in ipairs(self.publications) do
        if old.epub_path == record.epub_path then
            local how, e = check_repeat(old, row, opts)
            if not how then return nil, e end
            if how == "same" then
                if old.archived then
                    old.archived = false
                    row = old
                    inserted = true
                    break
                elseif opts and opts.replace_active then
                    row = old
                    inserted = true
                    break
                end
                return true
            end
            table.remove(self.publications, i)
            break
        end
    end
    if not inserted then table.insert(self.publications, 1, row) end
    local info
    if opts and opts.replace_active then
        local deleted_paths, archived_paths = {}, {}
        for i = #self.publications, 1, -1 do
            local sib = self.publications[i]
            if sib.pub_id == row.pub_id and sib.rend_id ~= row.rend_id and not sib.archived then
                local archive = true
                if type(opts.keep_archived) == "function" then
                    archive = opts.keep_archived(sib.epub_path, sib.rend_id) ~= false
                end
                if archive then
                    sib.archived = true
                    archived_paths[#archived_paths + 1] = sib.epub_path
                else
                    deleted_paths[#deleted_paths + 1] = sib.epub_path
                    table.remove(self.publications, i)
                end
            end
        end
        info = {deleted_paths = deleted_paths, archived_paths = archived_paths}
    end
    sync_active_flags(self)
    bump_pub_gen(self)
    return true, info
end
function M:archiveRenditions(rend_ids)
    local set = {}
    for _, id in ipairs(rend_ids or {}) do set[tostring(id)] = true end
    for _, row in ipairs(self.publications or {}) do
        if set[row.rend_id] then row.archived = true end
    end
    sync_active_flags(self)
    bump_pub_gen(self)
    return true
end
function M:purgeArchivedRendition(rend_id)
    for i, row in ipairs(self.publications or {}) do
        if row.rend_id == tostring(rend_id) and row.archived then
            table.remove(self.publications, i)
            sync_active_flags(self)
            bump_pub_gen(self)
            return row.epub_path
        end
    end
    return false
end
function M:replacePublications(records, check, archive_paths)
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
                row.archived = false
            end
            next_rows[#next_rows + 1] = row; seen[record.epub_path] = true
        end
    end
    -- Preserve already-archived renditions plus any removed renditions explicitly marked archive_paths.
    for _, old in ipairs(self.publications or {}) do
        if not seen[old.epub_path] and (old.archived or (archive_paths and archive_paths[old.epub_path])) then
            old.archived = true
            next_rows[#next_rows + 1] = old
            seen[old.epub_path] = true
        end
    end
    self.publications = next_rows
    sync_active_flags(self)
    bump_pub_gen(self)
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
function M:applyLibraryRemoval(records, keep_job_ids, check, archive_paths)
    if check and not check(self:listPublications(), self:listDownloadJobs()) then return false end
    local before = Util.copy(self.publications or {})
    local ok, e = self:replacePublications(records, nil, archive_paths)
    if not ok then self.publications = before; return nil, e end
    return self:retainDownloadJobs(keep_job_ids)
end
function M:commitJobStep(job, dirty, publication, opts)
    local jobs_before, pubs_before = Util.copy(self.jobs or {}), Util.copy(self.publications or {})
    local gen_before = self._pub_gen or 0
    local fgens_before = Util.copy(self.family_gens or {})
    local list = publication and (publication.epub_path and {publication} or publication) or nil
    local family_spec = type(opts) == "table" and opts.reconcile_family or nil
    local preexisting_ids = {}
    local preexisting_count = 0
    local family_related = true
    local isolated_vkey
    if list and family_spec then
        if family_spec.expected_gen ~= nil then
            local cur_gen = self:getFamilyGeneration(family_spec.book_id, family_spec.kind, family_spec.volume_key)
            if cur_gen ~= family_spec.expected_gen then
                return nil, {code = "LIBRARY_CHANGED", retryable = false,
                    message = "离线书库已变化，请重新发起下载"}
            end
        end
        local incoming_ch = family_spec.incoming_chapters
        if family_spec.kind == "offline_volume" and type(incoming_ch) == "table" then
            family_related = false
        end
        for _, old in ipairs(self.publications or {}) do
            local in_family = not old.archived and old.is_active ~= false
                and old.book_id == tostring(family_spec.book_id) and old.kind == family_spec.kind
                and (family_spec.kind ~= "offline_volume" or old.volume_key == family_spec.volume_key)
            if in_family then
                preexisting_ids[old.rend_id] = true
                preexisting_count = preexisting_count + 1
                if not family_related then
                    for _, entry in ipairs(old.entries or {}) do
                        if incoming_ch[entry.chapter_key] then family_related = true; break end
                    end
                end
            end
        end
        if type(family_spec.expected_rend_ids) == "table" then
            local exp_n, seen = 0, {}
            for _, id in ipairs(family_spec.expected_rend_ids) do
                if not seen[id] then
                    if not preexisting_ids[id] then
                        return nil, {code = "LIBRARY_CHANGED", retryable = false,
                            message = "离线书库已变化，请重新发起下载"}
                    end
                    seen[id] = true
                    exp_n = exp_n + 1
                end
            end
            if exp_n ~= preexisting_count then
                return nil, {code = "LIBRARY_CHANGED", retryable = false,
                    message = "离线书库已变化，请重新发起下载"}
            end
        end
        if family_spec.kind == "offline_volume" and preexisting_count > 0 and not family_related then
            local ch_keys = {}
            for _, pub in ipairs(list) do
                for _, entry in ipairs(pub.entries or {}) do
                    ch_keys[#ch_keys + 1] = tostring(entry.chapter_key)
                end
            end
            isolated_vkey = tostring(family_spec.volume_key) .. ":sep:" .. short_id(table.concat(ch_keys, "\n"))
            preexisting_ids = {}
        end
    end
    local job_to_save = job
    local pubs_to_commit = list
    if isolated_vkey and list then
        pubs_to_commit = {}
        for i, pub in ipairs(list) do
            local cp = Util.copy(pub)
            cp.volume_key = isolated_vkey
            cp.pub_id = nil
            pubs_to_commit[i] = cp
        end
        job_to_save = Util.copy(job)
        job_to_save.volume_key = isolated_vkey
        if job.publications then job_to_save.publications = pubs_to_commit end
        if job.publication then job_to_save.publication = pubs_to_commit[1] end
    end
    local ok, e = self:saveDownloadJob(job_to_save, dirty or {})
    local info
    if ok and pubs_to_commit then
        local deleted_paths, archived_paths = {}, {}
        local incoming_rend_ids = {}
        for i, commit_pub in ipairs(pubs_to_commit) do
            local popts
            if type(opts) == "function" then popts = opts(commit_pub, i)
            elseif type(opts) == "table" and opts[i] ~= nil then popts = opts[i]
            elseif type(opts) == "table" and type(opts.opts_for) == "function" then popts = opts.opts_for(commit_pub, i)
            else popts = opts end
            local cok, cinfo = self:commitPublication(commit_pub, popts)
            if not cok then ok, e = nil, cinfo; break end
            incoming_rend_ids["rend:" .. short_id(commit_pub.epub_path)] = true
            if type(cinfo) == "table" then
                for _, p in ipairs(cinfo.deleted_paths or {}) do deleted_paths[#deleted_paths + 1] = p end
                for _, p in ipairs(cinfo.archived_paths or {}) do archived_paths[#archived_paths + 1] = p end
            end
        end
        if ok and family_spec and family_related then
            for i = #self.publications, 1, -1 do
                local old = self.publications[i]
                if preexisting_ids[old.rend_id] and not incoming_rend_ids[old.rend_id] and not old.archived then
                    local archive = true
                    if type(family_spec.keep_archived) == "function" then
                        archive = family_spec.keep_archived(old.epub_path, old.rend_id) ~= false
                    end
                    if archive then
                        old.archived = true
                        archived_paths[#archived_paths + 1] = old.epub_path
                    else
                        deleted_paths[#deleted_paths + 1] = old.epub_path
                        table.remove(self.publications, i)
                    end
                end
            end
            sync_active_flags(self)
            bump_pub_gen(self)
        end
        if ok and family_spec then
            local target_vkey = isolated_vkey or family_spec.volume_key
            local fk = family_gen_key(family_spec.book_id, family_spec.kind, target_vkey)
            if fk then
                self.family_gens = self.family_gens or {}
                self.family_gens[fk] = (self.family_gens[fk] or 0) + 1
            end
        end
        info = {deleted_paths = deleted_paths, archived_paths = archived_paths}
    end
    if not ok then
        self.jobs, self.publications, self._pub_gen, self.family_gens = jobs_before, pubs_before, gen_before, fgens_before
        return nil, e
    end
    return true, info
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
function M:clearCoverBlobs() self.cover_blobs = {}; return true end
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
