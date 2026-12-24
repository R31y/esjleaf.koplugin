local Epub = require("esjleaf.infra.epub")
local Packaging = require("esjleaf.domain.packaging")
local Download = {}
Download.__index = Download
local function failure(code, message) return nil, {code=code,message=message,retryable=false} end

local function normalize_path(path)
    if type(path) ~= "string" or path == "" then return path end
    local p = path:gsub("\\", "/")
    if not p:match("^/") and not p:match("^%a:/") then
        local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
        if not ok_lfs then ok_lfs, lfs = pcall(require, "lfs") end
        local cwd = ok_lfs and type(lfs.currentdir) == "function" and lfs.currentdir() or nil
        if type(cwd) == "string" and cwd ~= "" then
            p = cwd:gsub("\\", "/"):gsub("/+$", "") .. "/" .. p
        end
    end
    local parts = {}
    local is_abs = p:sub(1, 1) == "/"
    local drive = p:match("^(%a:)/")
    local rest = drive and p:sub(4) or (is_abs and p:sub(2) or p)
    for seg in rest:gmatch("[^/]+") do
        if seg == ".." then
            if #parts > 0 and parts[#parts] ~= ".." then parts[#parts] = nil
            elseif not is_abs and not drive then parts[#parts + 1] = ".." end
        elseif seg ~= "." then
            parts[#parts + 1] = seg
        end
    end
    local joined = (drive and (drive .. "/") or (is_abs and "/" or "")) .. table.concat(parts, "/")
    local ok_util, ffi_util = pcall(require, "ffi/util")
    if ok_util and type(ffi_util) == "table" and type(ffi_util.realpath) == "function" then
        local ok_rp, real = pcall(ffi_util.realpath, joined)
        if ok_rp and type(real) == "string" and real ~= "" then return real end
    end
    return joined
end

-- Check whether `path` is a non-empty file. Distinguishes missing file (returns false) from I/O
-- or permission errors (raises so default_has_sidecar fails closed and preserves annotations).
local function probe_non_empty_file(path)
    if type(path) ~= "string" or path == "" then return false end
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if not ok_lfs then ok_lfs, lfs = pcall(require, "lfs") end
    if ok_lfs and type(lfs.attributes) == "function" then
        local attr, err, code = lfs.attributes(path)
        if not attr then
            -- ENOENT (2) or ENOTDIR (20) mean genuinely absent; any other error fails closed.
            if code == 2 or code == 20 or (type(err) == "string" and (err:find("No such file", 1, true)
                or err:find("Not a directory", 1, true))) then
                return false
            end
            error("sidecar stat failed: " .. tostring(err))
        end
        return attr.mode == "file" and (tonumber(attr.size) or 0) > 0
    end
    local f, err, code = io.open(path, "rb")
    if not f then
        if code == 2 or code == 20 or (type(err) == "string" and (err:find("No such file", 1, true)
            or err:find("Not a directory", 1, true))) then
            return false
        end
        error("sidecar open failed: " .. tostring(err))
    end
    local sz, serr = f:seek("end")
    f:close()
    if sz == nil then error("sidecar seek failed: " .. tostring(serr)) end
    return sz > 0
end

local function probe_sidecars_for(DocSettings, candidate_path)
    if type(DocSettings.hasSidecarFile) == "function" and DocSettings:hasSidecarFile(candidate_path) then
        return true
    end
    local fname = type(DocSettings.getSidecarFilename) == "function"
        and DocSettings.getSidecarFilename(candidate_path) or "metadata.epub.lua"
    local basename = candidate_path:match("([^/\\]+)$") or ""
    -- Detect unreadable existing EPUBs before DocSettings:getSidecarDir(..., "hash"), because
    -- util.partialMD5() silently returns nil on EACCES and getSidecarDir falls back to "doc".
    local f_doc, doc_err, doc_code = io.open(candidate_path, "rb")
    local doc_exists = false
    if f_doc then
        doc_exists = true
        f_doc:close()
    elseif doc_code ~= 2 and doc_code ~= 20 and not (type(doc_err) == "string"
        and (doc_err:find("No such file", 1, true) or doc_err:find("Not a directory", 1, true))) then
        error("cannot read document for sidecar hash check: " .. tostring(doc_err))
    end
    if type(DocSettings.getSidecarDir) == "function" then
        local doc_dir
        for _, loc in ipairs({"doc", "dir", "hash"}) do
            -- Do not swallow errors: let outer pcall fail closed if DocSettings throws.
            local dir = DocSettings:getSidecarDir(candidate_path, loc)
            if loc == "doc" then doc_dir = dir end
            if loc == "hash" and doc_exists and type(dir) == "string" and dir == doc_dir then
                -- partialMD5 silently fell back to doc_dir for an existing file: fail closed.
                return true
            end
            if type(dir) == "string" and dir ~= "" then
                if probe_non_empty_file(dir .. "/" .. fname)
                    or probe_non_empty_file(dir .. "/" .. fname .. ".old")
                    or (loc == "doc" and basename ~= "" and probe_non_empty_file(dir .. "/" .. basename .. ".lua"))
                    or (loc == "doc" and probe_non_empty_file(dir .. "/metadata.lua")) then
                    return true
                end
            end
        end
    end
    if type(DocSettings.getHistoryPath) == "function" then
        local hpath = DocSettings:getHistoryPath(candidate_path)
        if type(hpath) == "string" and hpath ~= "" then
            if probe_non_empty_file(hpath) or probe_non_empty_file(hpath .. ".old") then return true end
        end
    end
    if probe_non_empty_file(candidate_path .. ".kpdfview.lua") then return true end
    return false
end

-- Check KOReader's full recoverable metadata set for BOTH the supplied path (as opened in
-- document_metadata_folder="dir" when DataStorage returned ".") and its canonical absolute path.
-- Fails closed (returns true) if DocSettings is present and any lookup or stat probe raises.
local function default_has_sidecar(path)
    if type(path) ~= "string" or path == "" then return false end
    local ok_mod, DocSettings = pcall(require, "docsettings")
    if not ok_mod or type(DocSettings) ~= "table" then return false end
    local canonical = normalize_path(path)
    local paths = {path}
    if type(canonical) == "string" and canonical ~= "" and canonical ~= path then
        paths[2] = canonical
    end
    local ok, has = pcall(function()
        for _, candidate in ipairs(paths) do
            if probe_sidecars_for(DocSettings, candidate) then return true end
        end
        return false
    end)
    if not ok then return true end -- fail closed: keep potential annotations intact
    return has == true
end

local function default_active_doc_path()
    local ReaderUI = package.loaded["apps/reader/readerui"]
    local inst = type(ReaderUI) == "table" and ReaderUI.instance
    return inst and inst.document and inst.document.file or nil
end

local function revision_bytes(rev)
    return Epub.digestSize(rev) or 0
end

function Download.new(options)
    assert(options.store and options.reading, "Download needs store and reading service")
    local account_key=options.account_key or options.store.root and options.store.root:match("[/\\]([^/\\]+)$")
    return setmetatable({
        store=options.store,
        reading=options.reading,
        account_key=account_key,
        has_sidecar=options.has_sidecar or default_has_sidecar,
        active_doc_path=options.active_doc_path or default_active_doc_path,
        limits=options.limits or Packaging.limits(options.mem_mib),
    }, Download)
end

function Download:_shouldPreserve(path)
    if type(path) ~= "string" or path == "" then return false end
    local active = self.active_doc_path and self.active_doc_path() or nil
    if type(active) == "string" and active ~= "" and normalize_path(active) == normalize_path(path) then
        return true
    end
    if self.has_sidecar and self.has_sidecar(path) then return true end
    return false
end
function Download:_owned(job)
    if self.account_key and job.account_key~=self.account_key then
        return failure("ACCOUNT_CHANGED", "Download belongs to a different account")
    end
    return true
end
function Download:list() return self.store:listDownloadJobs() end
local function signature(value) return Epub.digest(require("esjleaf.infra.codec").encode(value)) end
local function selectedEntries(selection,id,entries)
    local selected=selection[tostring(id)] or {}
    local keep,affected={},false
    for _,entry in ipairs(entries or {}) do
        if selected[entry.chapter_key] then affected=true else keep[#keep+1]=entry end
    end
    return keep,affected
end
-- Build replacements in a cancellable worker before the parent removes anything.
-- A multi-chapter EPUB retains every unselected chapter strictly from its locked CAS revision
-- without network I/O; annotated or currently open old EPUBs are archived instead of deleted.
function Download:prepareRemoval(selection)
    local pubs,e=self.store:listPublications(); if not pubs then return nil,e end
    local jobs,je=self:list(); if not jobs then return nil,je end
    local plan={account_key=self.account_key,index_signature=signature(pubs),jobs_signature=signature(jobs),
        publications={},jobs={},paths={},archive_paths={},archived_list={}}
    local seen={}
    for _,pub in ipairs(pubs) do
        local entries,affected=selectedEntries(selection,pub.book_id,pub.entries)
        local retained=pub
        if affected then
            local prefix=self.reading.root.."/publications/"
            local path=pub.epub_path or ""
            if path:sub(1,#prefix)~=prefix or not path:sub(#prefix+1):match("^[%w_.%-]+%.epub$") then
                return failure("INVALID_PATH","下载文件不在本账号的出版物目录中")
            end
            if self:_shouldPreserve(path) then
                plan.archive_paths[path]=true
                plan.archived_list[#plan.archived_list+1]=path
            else
                plan.paths[#plan.paths+1]=path
            end
            retained=nil
            if #entries>0 then
                local pinned_revisions={}
                for _,entry in ipairs(entries) do
                    if type(entry.content_revision)=="string" and entry.content_revision~="" then
                        pinned_revisions[entry.chapter_key]=entry.content_revision
                    end
                end
                retained,e=self.reading:prepare({book_id=pub.book_id,title=pub.book_title or pub.title,
                    author=pub.author,canonical_url=pub.source_url},entries,
                    {offline=true,defer_commit=true,skip_cover_fetch=true,pinned_revisions=pinned_revisions,
                        pub_id=pub.pub_id,pub_kind=pub.kind,volume_key=pub.volume_key,pinned=pub.pinned})
                if not retained then return nil,e end
            end
        end
        if retained and not seen[retained.epub_path] then
            plan.publications[#plan.publications+1]=retained; seen[retained.epub_path]=true
        end
    end
    for _,job in ipairs(jobs) do
        local _,affected=selectedEntries(selection,job.book_id,job.selected_chapters)
        if not affected then plan.jobs[#plan.jobs+1]=job end
    end
    return plan
end
function Download:commitRemoval(plan)
    if plan.account_key~=self.account_key then return failure("ACCOUNT_CHANGED","账号已切换，未删除文件") end
    -- Library and jobs change in one transaction, and only if both are still what the plan saw.
    -- Re-check active/sidecar right before commit so a document opened or annotated during planning
    -- is archived rather than unlinked.
    local archive_paths={}
    local archived_list={}
    local seen_archived={}
    local function mark_archived(path)
        if not seen_archived[path] then
            seen_archived[path]=true
            archive_paths[path]=true
            archived_list[#archived_list+1]=path
        end
    end
    for path in pairs(plan.archive_paths or {}) do mark_archived(path) end
    local unlink_paths={}
    for _,path in ipairs(plan.paths or {}) do
        if self:_shouldPreserve(path) then mark_archived(path)
        else unlink_paths[#unlink_paths+1]=path end
    end
    local keep_jobs={}
    for _,job in ipairs(plan.jobs) do keep_jobs[job.job_id]=true end
    local applied,ae=self.store:applyLibraryRemoval(plan.publications,keep_jobs,function(pubs,jobs)
        return signature(pubs)==plan.index_signature and signature(jobs)==plan.jobs_signature
    end,archive_paths)
    if ae then return nil,ae end
    if not applied then return failure("LIBRARY_CHANGED","下载列表已变化，请重新选择") end
    local kept={}
    for _,pub in ipairs(plan.publications) do kept[pub.epub_path]=true end
    for _,path in ipairs(unlink_paths) do
        if not kept[path] and not archive_paths[path] and Epub.exists(path) and not os.remove(path) then
            return failure("STORAGE_WRITE","目录已更新，但部分旧 EPUB 文件未能删除")
        end
    end
    -- Native sidecars, exact progress, pending sync and reusable source caches remain.
    return true, {archived_paths=archived_list}
end
-- Keep only jobs for which keep(job) is true. A failed read is never written back as an empty list.
function Download:retain(keep)
    local jobs, e = self:list()
    if not jobs then return nil, e end
    local kept = {}
    for _, job in ipairs(jobs) do if keep(job) then kept[job.job_id] = true end end
    return self.store:retainDownloadJobs(kept)
end
-- dirty: set of chapter keys whose items changed ({} = job row only, nil = every item).
function Download:_save(job, dirty)
    local owned, oe=self:_owned(job)
    if not owned then return nil,oe end
    return self.store:saveDownloadJob(job, dirty)
end
local function active_family_rend_ids(store, book_id, pub_kind, volume_key)
    if type(store.listActiveFamilyRendIds) == "function" then
        return store:listActiveFamilyRendIds(book_id, pub_kind, volume_key)
    end
    local pubs, err = store:listPublications(book_id)
    if not pubs then return nil, err end
    local ids = {}
    for _, ap in ipairs(pubs) do
        if not ap.archived and ap.is_active ~= false and ap.kind == pub_kind
            and (pub_kind ~= "offline_volume" or ap.volume_key == volume_key) then
            ids[#ids + 1] = ap.rend_id
        end
    end
    table.sort(ids)
    return ids
end

-- Narrow scalar catalog revision check (0 JSON decoding, exact canonical book_id matching).
local function check_catalog_fresh(store, book_id, catalog_revision, pub_kind)
    if pub_kind ~= "offline_volume" and pub_kind ~= "offline_book" then return true end
    local latest_rev, ce
    if type(store.getCachedCatalogRevision) == "function" then
        latest_rev, ce = store:getCachedCatalogRevision(book_id)
        if ce then return nil, ce end
    elseif type(store.getCacheEntry) == "function" then
        local cached
        cached, ce = store:getCacheEntry("cache/detail/" .. tostring(book_id))
        if ce then return nil, ce end
        local latest = cached and cached.value
        if type(latest) == "table" and tostring(latest.book_id) == tostring(book_id)
            and type(latest.catalog_revision) == "string" and latest.catalog_revision ~= "" then
            latest_rev = latest.catalog_revision
        end
    end
    if type(latest_rev) == "string" and latest_rev ~= "" and catalog_revision ~= latest_rev then
        return failure("CATALOG_STALE", "目录已有更新，请刷新详情后再下载")
    end
    return true
end

local function family_generation(store, book_id, pub_kind, volume_key)
    if type(store.getFamilyGeneration) == "function" then
        return store:getFamilyGeneration(book_id, pub_kind, volume_key)
    end
    return 0
end

local function check_family_fresh(store, book_id, pub_kind, volume_key, expected_gen, expected_rend_ids)
    if pub_kind ~= "offline_volume" and pub_kind ~= "offline_book" then return true end
    if expected_gen ~= nil then
        local cur_gen, ge = family_generation(store, book_id, pub_kind, volume_key)
        if cur_gen == nil then return nil, ge end
        if cur_gen ~= expected_gen then
            return failure("LIBRARY_CHANGED", "离线书库已变化，请重新发起下载")
        end
    end
    if type(expected_rend_ids) == "table" then
        local cur_ids, cie = active_family_rend_ids(store, book_id, pub_kind, volume_key)
        if not cur_ids then return nil, cie end
        if #cur_ids ~= #expected_rend_ids then
            return failure("LIBRARY_CHANGED", "离线书库已变化，请重新发起下载")
        end
        for i = 1, #cur_ids do
            if cur_ids[i] ~= expected_rend_ids[i] then
                return failure("LIBRARY_CHANGED", "离线书库已变化，请重新发起下载")
            end
        end
    end
    return true
end

function Download:enqueue(selection, options)
    options = options or {}
    if not selection or not selection.book or not selection.entries or #selection.entries == 0 then
        return failure("INVALID_SELECTION", "Select chapters to download")
    end
    local catalog_revision=selection.catalog_revision or selection.book.catalog_revision
    local pub_kind=options.pub_kind or "custom_selection"
    local volume_key=options.volume_key
    local volume_title=options.volume_title
    -- Refuse enqueuing a stale catalog selection for replacement-capable kinds when the cached
    -- detail already holds a newer catalog_revision (e.g. a stale action menu left underneath).
    local fresh, fe = check_catalog_fresh(self.store, selection.book.book_id, catalog_revision, pub_kind)
    if not fresh then return nil, fe end
    local ids = {tostring(selection.book.book_id), tostring(selection.book.title),
        tostring(catalog_revision or "derived"), options.image_policy or "all"}
    if pub_kind ~= "custom_selection" or volume_key then
        ids[#ids + 1] = "kind:" .. tostring(pub_kind) .. ":" .. tostring(volume_key or "")
    end
    local entries, seen = {}, {}
    for _, entry in ipairs(selection.entries) do
        -- External/unsupported chapters remain selected and fail explicitly.
        -- Silently dropping one would falsely label a whole-book export complete.
        if entry.kind ~= "volume" then
            if type(entry.chapter_key) ~= "string" or entry.chapter_key=="" then
                return failure("INVALID_CHAPTER", "Chapter lacks stable identity")
            end
            if not seen[entry.chapter_key] then
                seen[entry.chapter_key] = true
                entries[#entries + 1] = entry
                ids[#ids + 1] = entry.chapter_key .. ":" .. tostring(entry.title) .. ":" .. tostring(entry.source_url)
            end
        end
    end
    if #entries == 0 then return failure("INVALID_SELECTION", "Selection contains no supported chapters") end
    local dedup_id = "job-" .. Epub.digest(table.concat(ids, "\n")) .. (options.refresh and "-refresh" or "")
    local job_id, refresh_generation = dedup_id, 0
    local jobs, je = self:list()
    if not jobs then return nil, je end
    local function ready_job_intact(existing_job)
        local list = (type(existing_job.publications) == "table" and #existing_job.publications > 0)
            and existing_job.publications or (existing_job.publication and {existing_job.publication} or nil)
        if not list or #list == 0 then return false end
        local active_pubs, pe = self.store:listPublications(existing_job.book_id)
        if not active_pubs then return false, pe end
        local active_paths = {}
        for _, ap in ipairs(active_pubs) do
            if ap.is_active ~= false then active_paths[ap.epub_path] = true end
        end
        for _, rp in ipairs(list) do
            if type(rp.epub_path) ~= "string" or not active_paths[rp.epub_path] or not Epub.exists(rp.epub_path) then
                return false
            end
        end
        return true
    end
    local stale_matches = 0
    for _, job in ipairs(jobs) do
        if job.job_id == dedup_id or job.dedup_id == dedup_id then
            if job.state == "FAILED" and (job.last_error == "LIBRARY_CHANGED" or job.last_error == "CATALOG_STALE") then
                -- Terminal stale job: never deduplicate onto it; start a fresh task.
                stale_matches = stale_matches + 1
                refresh_generation = math.max(refresh_generation, job.refresh_generation or 0)
            elseif not options.refresh and job.state == "READY" then
                local intact, ie = ready_job_intact(job)
                if ie then return nil, ie end
                if intact then
                    local owned, oe=self:_owned(job); if not owned then return nil,oe end
                    return job, nil, true
                end
                -- Result files were deleted or superseded: create a fresh job rather than returning stale READY.
                stale_matches = stale_matches + 1
                refresh_generation = math.max(refresh_generation, job.refresh_generation or 0)
            elseif not options.refresh or (job.state ~= "READY" and job.state ~= "FAILED" and job.state ~= "CANCELLED_RESUMABLE") then
                local owned, oe=self:_owned(job); if not owned then return nil,oe end
                return job, nil, true
            else
                refresh_generation=math.max(refresh_generation,job.refresh_generation or 0)
            end
        end
        if job.book_id == tostring(selection.book.book_id) and job.state ~= "READY"
            and job.state ~= "CANCELLED_RESUMABLE" and job.state ~= "FAILED" then
            return failure("BOOK_BUSY", "A task for this book is already active")
        end
    end
    if options.refresh or stale_matches > 0 then
        refresh_generation=refresh_generation+1
        job_id=dedup_id .. "-" .. refresh_generation
    end
    -- Snapshot BOTH the active family rend_ids AND the durable monotonic family generation at
    -- enqueue time so resuming an older FAILED job cannot overwrite a newer completed download
    -- (even one that reused identical immutable EPUB rendition IDs).
    local expected_family_rend_ids, expected_family_gen
    if pub_kind == "offline_volume" or pub_kind == "offline_book" then
        local epe, ge
        expected_family_rend_ids, epe = active_family_rend_ids(self.store, selection.book.book_id, pub_kind, volume_key)
        if not expected_family_rend_ids then return nil, epe end
        expected_family_gen, ge = family_generation(self.store, selection.book.book_id, pub_kind, volume_key)
        if expected_family_gen == nil then return nil, ge end
    end
    local job = {job_id=job_id, book_id=tostring(selection.book.book_id), book=selection.book,account_key=self.account_key,
        dedup_id=dedup_id,refresh_generation=refresh_generation,refresh=options.refresh==true,
        pub_kind=pub_kind,volume_key=volume_key,volume_title=volume_title,pinned=options.pinned ~= false,
        expected_family_rend_ids=expected_family_rend_ids,expected_family_gen=expected_family_gen,
        selected_chapters=entries, catalog_revision=catalog_revision or Epub.digest(table.concat(ids, "\n")),
        completed={}, failed={}, blocked={}, state="QUEUED", image_policy=options.image_policy or "all"}
    local saved, e = self:_save(job)
    if not saved then return nil, e end
    return job
end
local function locate(self, value)
    if type(value) == "table" then return value end
    local jobs, e = self:list()
    if not jobs then return nil, e end
    for _, job in ipairs(jobs) do if job.job_id == value then return job end end
end
function Download:pause(value)
    local job, e = locate(self, value)
    if not job then if e then return nil,e end; return failure("NOT_FOUND", "Download task was not found") end
    local owned, oe=self:_owned(job); if not owned then return nil,oe end
    if job.state ~= "READY" then job.state = "PAUSED" end
    return self:_save(job, {})
end
function Download:cancel(value)
    local job, e = locate(self, value)
    if not job then if e then return nil,e end; return failure("NOT_FOUND", "Download task was not found") end
    local owned, oe=self:_owned(job); if not owned then return nil,oe end
    if job.state ~= "READY" then job.state = "CANCELLED_RESUMABLE" end
    return self:_save(job, {})
end
-- Read-only staleness check for offline_volume / offline_book jobs; persists FAILED only when
-- the catalog or family actually became stale, without touching retry_at or state otherwise.
function Download:checkFresh(job)
    if job.pub_kind ~= "offline_volume" and job.pub_kind ~= "offline_book" then return true end
    local fresh, fe = check_catalog_fresh(self.store, job.book_id, job.catalog_revision, job.pub_kind)
    if not fresh then
        if fe and fe.code == "CATALOG_STALE" then
            job.state, job.last_error = "FAILED", "CATALOG_STALE"
            local saved, se = self:_save(job, {})
            if not saved then return nil, se end
        end
        return nil, fe
    end
    local fam_ok, fme = check_family_fresh(self.store, job.book_id, job.pub_kind, job.volume_key,
        job.expected_family_gen, job.expected_family_rend_ids)
    if not fam_ok then
        if fme and fme.code == "LIBRARY_CHANGED" then
            job.state, job.last_error = "FAILED", "LIBRARY_CHANGED"
            local saved, se = self:_save(job, {})
            if not saved then return nil, se end
        end
        return nil, fme
    end
    return true
end
function Download:resume(value)
    local job, e = locate(self, value)
    if not job then if e then return nil,e end; return failure("NOT_FOUND", "Download task was not found") end
    local owned, oe=self:_owned(job); if not owned then return nil,oe end
    local dirty = {}
    if job.state ~= "READY" then
        local fresh, fe = self:checkFresh(job)
        if not fresh then return nil, fe end
        -- Persist reset chapter attempt counts into download_job_items so manual retry gets a fresh budget.
        for ch_key in pairs(job.attempts or {}) do dirty[ch_key] = true end
        job.attempts = nil
        job.last_error = nil
        -- Preserve retry_at and stay in RETRY_WAIT when a server Retry-After deadline is still active.
        if job.retry_at and os.time() < job.retry_at then
            job.state = "RETRY_WAIT"
        else
            job.state = "QUEUED"
        end
    end
    return self:_save(job, dirty)
end
-- One bounded unit of work per invocation. Caller runs it in the cancellable
-- worker and calls commitStep in the parent. Chapter cache is durable already.
function Download:step(value, options)
    local job, lookup_error = locate(self, value)
    if not job then if lookup_error then return nil,lookup_error end; return failure("NOT_FOUND", "Download task was not found") end
    local owned, oe=self:_owned(job)
    if not owned then return nil,oe end
    -- Only the chapters this step touches are rewritten when the parent commits it.
    job._dirty = {}
    if job.state == "READY" or job.state == "PAUSED" or job.state == "CANCELLED_RESUMABLE" then return job end
    if job.retry_at and os.time() < job.retry_at then job.state="RETRY_WAIT"; return job end
    -- Preflight catalog & family staleness before doing network/build work so a resumed stale job
    -- fails cleanly without writing orphan EPUBs or staying active (BOOK_BUSY).
    if job.pub_kind == "offline_volume" or job.pub_kind == "offline_book" then
        local fresh, fe = check_catalog_fresh(self.store, job.book_id, job.catalog_revision, job.pub_kind)
        if not fresh then
            if fe and fe.code == "CATALOG_STALE" then
                job.state, job.last_error = "FAILED", "CATALOG_STALE"
                return job
            end
            return nil, fe
        end
        local fam_ok, fme = check_family_fresh(self.store, job.book_id, job.pub_kind, job.volume_key,
            job.expected_family_gen, job.expected_family_rend_ids)
        if not fam_ok then
            if fme and fme.code == "LIBRARY_CHANGED" then
                job.state, job.last_error = "FAILED", "LIBRARY_CHANGED"
                return job
            end
            return nil, fme
        end
    end
    -- Chapters already marked complete are skipped without touching their files (O(1) each);
    -- they are verified once, together, before the EPUB is built.
    for _, entry in ipairs(job.selected_chapters) do
        if not job.completed[entry.chapter_key] then
            job._dirty[entry.chapter_key] = true
            job.state = "FETCH_CHAPTERS"
            local fetch_options={}
            for k,v in pairs(options or {}) do fetch_options[k]=v end
            fetch_options.refresh=job.refresh==true
            local cached, e = self.reading:fetch(job.book, entry, fetch_options)
            if not cached then
                job.last_error = e and e.code or "DOWNLOAD_FAILED"
                if job.last_error == "PASSWORD_REQUIRED" or job.last_error == "PASSWORD_REJECTED" then
                    job.state = "WAITING_PASSWORD"
                elseif job.last_error == "UNSAFE_DOWNLOAD" or job.last_error == "AUTH_REQUIRED" then
                    job.state = "BLOCKED"
                else job.state = e and e.retryable and "RETRY_WAIT" or "FAILED" end
                if job.state=="RETRY_WAIT" then
                    job.attempts=job.attempts or {}
                    local attempts=(job.attempts[entry.chapter_key] or 0)+1
                    job.attempts[entry.chapter_key]=attempts
                    local backoff=math.min(900,2^math.min(attempts,9))
                    job.retry_at=os.time()+math.max(backoff,tonumber(e and e.retry_after) or (job.last_error=="RATE_LIMITED" and 60 or 0))
                end
                job.failed[entry.chapter_key] = job.last_error
                return job
            end
            job.completed[entry.chapter_key] = cached.content_revision
            if cached.fresh then job.last_network = entry.chapter_key end
            job.failed[entry.chapter_key] = nil
            job.retry_at=nil
            return job
        end
    end
    -- One verification pass over every chapter against the exact revision this job fetched;
    -- the build reuses these records.
    local missing, verified = false, {}
    for _, entry in ipairs(job.selected_chapters) do
        local pinned_rev = job.completed[entry.chapter_key]
        local cached, ce = self.reading:cached(job.book_id, entry.chapter_key,
            type(pinned_rev) == "string" and pinned_rev ~= "" and pinned_rev or nil)
        if ce then return nil, ce end
        verified[entry.chapter_key] = cached
        if not cached then
            job.completed[entry.chapter_key] = nil
            job._dirty[entry.chapter_key] = true
            missing = true
        end
    end
    if missing then job.state = "FETCH_CHAPTERS"; return job end
    job.state = "BUILD"
    local slice_items = {}
    for _, entry in ipairs(job.selected_chapters) do
        local rec = verified[entry.chapter_key]
        local assets = {}
        for _, asset in ipairs(rec and rec.assets or {}) do
            assets[#assets + 1] = {name = asset.name, bytes = tonumber(asset.bytes) or revision_bytes(asset.content_revision)}
        end
        slice_items[#slice_items + 1] = {
            entry = entry,
            xhtml_bytes = tonumber(rec and rec.bytes) or revision_bytes(rec and rec.content_revision),
            assets = assets,
        }
    end
    local slices = Packaging.slice(slice_items, self.limits)
    local pubs, created_files = {}, {}
    local pub_kind = job.pub_kind or "custom_selection"
    local pinned = job.pinned ~= false
    for idx, chunk in ipairs(slices) do
        local chunk_entries = {}
        for j, item in ipairs(chunk) do chunk_entries[j] = item.entry end
        local slice_key = #slices > 1 and ((job.volume_key or pub_kind) .. "#part-" .. idx) or nil
        local publication, e = self.reading:prepare(job.book, chunk_entries, {
            offline = true, defer_commit = true, verified = verified,
            skip_cover_fetch = options and options.skip_cover_fetch == true,
            pub_kind = pub_kind, volume_key = job.volume_key, volume_title = job.volume_title,
            pinned = pinned, slice_key = slice_key, slice_index = idx, slice_count = #slices,
        })
        if not publication then
            -- Clean up newly written unregistered earlier slices so retries do not leave duplicates.
            for _, p in ipairs(created_files) do os.remove(p) end
            job.state = "FAILED"; job.last_error = e and e.code; return job
        end
        if publication._newly_built then
            created_files[#created_files + 1] = publication.epub_path
            publication._newly_built = nil
        end
        pubs[#pubs + 1] = publication
    end
    job.publications = pubs
    job.publication = pubs[1]
    job.sliced = #pubs > 1
    job._created_files = created_files
    job.state = "READY"
    return job
end
function Download:commitStep(job)
    local owned, oe=self:_owned(job)
    if not owned then return nil,oe end
    -- Step saves are always partial (the job must still exist); on failure the touched keys stay
    -- on the job, so committing it again can never turn into a full save that recreates it.
    local dirty = job._dirty or {}
    local created = job._created_files
    job._dirty = nil
    job._created_files = nil
    local pubs = (type(job.publications) == "table" and #job.publications > 0) and job.publications or job.publication
    local replace_family = job.pub_kind == "offline_volume" or job.pub_kind == "offline_book"
    local commit_opts
    if pubs then
        local function opts_for(pub)
            return self.reading.commitOptions and self.reading:commitOptions(pub) or {}
        end
        if replace_family then
            local incoming_chapters = {}
            local list = pubs.epub_path and {pubs} or pubs
            for _, pub in ipairs(list) do
                for _, entry in ipairs(pub.entries or {}) do
                    incoming_chapters[entry.chapter_key] = true
                end
            end
            commit_opts = {
                opts_for = opts_for,
                reconcile_family = {
                    book_id = job.book_id,
                    kind = job.pub_kind,
                    volume_key = job.volume_key,
                    incoming_chapters = incoming_chapters,
                    expected_rend_ids = job.expected_family_rend_ids,
                    expected_gen = job.expected_family_gen,
                    keep_archived = function(old_path) return self:_shouldPreserve(old_path) end,
                },
            }
        else
            commit_opts = opts_for
        end
    end
    local ok, info = self.store:commitJobStep(job, dirty, pubs, commit_opts)
    if not ok then
        if type(info) == "table" and info.code == "LIBRARY_CHANGED" then
            -- Clean up newly written unregistered EPUBs from this rejected attempt and persist the
            -- terminal FAILED state so future downloads are not blocked by BOOK_BUSY.
            for _, p in ipairs(created or {}) do
                if not self:_shouldPreserve(p) and Epub.exists(p) then os.remove(p) end
            end
            job.state = "FAILED"
            job.last_error = "LIBRARY_CHANGED"
            job.publication, job.publications = nil, nil
            local saved, se = self.store:saveDownloadJob(job, {})
            if not saved then return nil, se end
            return nil, info
        end
        job._dirty = dirty
        job._created_files = created
        return nil, info
    end
    -- Unlink unannotated, closed superseded EPUBs only after the SQLite transaction succeeded.
    if type(info) == "table" and type(info.deleted_paths) == "table" then
        local active = {}
        local list = pubs and (pubs.epub_path and {pubs} or pubs) or {}
        for _, pub in ipairs(list) do if pub.epub_path then active[pub.epub_path] = true end end
        for _, old_path in ipairs(info.deleted_paths) do
            if not active[old_path] and not self:_shouldPreserve(old_path) and Epub.exists(old_path) then
                os.remove(old_path)
            end
        end
    end
    return true, type(info) == "table" and {archived_paths = info.archived_paths or {}} or nil
end
-- Remove newly built, unregistered EPUB files left over after a failed commitStep so
-- subsequent retries do not accumulate .recovered-N.epub copies.
function Download:cleanupUncommitted(job)
    if type(job) ~= "table" then return end
    for _, p in ipairs(job._created_files or {}) do
        if not self:_shouldPreserve(p) and Epub.exists(p) then os.remove(p) end
    end
    job._created_files = nil
end
return Download
