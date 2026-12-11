local Epub = require("esjzone.infra.epub")
local Download = {}
Download.__index = Download
local function failure(code, message) return nil, {code=code,message=message,retryable=false} end
function Download.new(options)
    assert(options.store and options.reading, "Download needs store and reading service")
    local account_key=options.account_key or options.store.root and options.store.root:match("[/\\]([^/\\]+)$")
    return setmetatable({store=options.store, reading=options.reading,account_key=account_key}, Download)
end
function Download:_owned(job)
    if self.account_key and job.account_key~=self.account_key then
        return failure("ACCOUNT_CHANGED", "Download belongs to a different account")
    end
    return true
end
function Download:list() return self.store:listDownloadJobs() end
local function signature(value) return Epub.digest(require("esjzone.infra.codec").encode(value)) end
local function selectedEntries(selection,id,entries)
    local selected=selection[tostring(id)] or {}
    local keep,affected={},false
    for _,entry in ipairs(entries or {}) do
        if selected[entry.chapter_key] then affected=true else keep[#keep+1]=entry end
    end
    return keep,affected
end
-- Build replacements in a cancellable worker before the parent removes anything.
-- A multi-chapter EPUB must retain every unselected chapter without network I/O.
function Download:prepareRemoval(selection)
    local pubs,e=self.store:listPublications(); if not pubs then return nil,e end
    local jobs,je=self:list(); if not jobs then return nil,je end
    local plan={account_key=self.account_key,index_signature=signature(pubs),jobs_signature=signature(jobs),
        publications={},jobs={},paths={}}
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
            plan.paths[#plan.paths+1]=path; retained=nil
            if #entries>0 then
                retained,e=self.reading:prepare({book_id=pub.book_id,title=pub.book_title or pub.title,
                    author=pub.author,canonical_url=pub.source_url},entries,
                    {offline=true,defer_commit=true,skip_cover_fetch=true})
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
    local keep_jobs={}
    for _,job in ipairs(plan.jobs) do keep_jobs[job.job_id]=true end
    local applied,ae=self.store:applyLibraryRemoval(plan.publications,keep_jobs,function(pubs,jobs)
        return signature(pubs)==plan.index_signature and signature(jobs)==plan.jobs_signature
    end)
    if ae then return nil,ae end
    if not applied then return failure("LIBRARY_CHANGED","下载列表已变化，请重新选择") end
    local kept={}
    for _,pub in ipairs(plan.publications) do kept[pub.epub_path]=true end
    for _,path in ipairs(plan.paths) do
        if not kept[path] and Epub.exists(path) and not os.remove(path) then
            return failure("STORAGE_WRITE","目录已更新，但部分旧 EPUB 文件未能删除")
        end
    end
    -- Native sidecars, exact progress, pending sync and reusable source caches remain.
    return true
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
function Download:enqueue(selection, options)
    options = options or {}
    if not selection or not selection.book or not selection.entries or #selection.entries == 0 then
        return failure("INVALID_SELECTION", "Select chapters to download")
    end
    local catalog_revision=selection.catalog_revision or selection.book.catalog_revision
    local ids = {tostring(selection.book.book_id), tostring(selection.book.title),
        tostring(catalog_revision or "derived"), options.image_policy or "all"}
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
    for _, job in ipairs(jobs) do
        if job.job_id == dedup_id or job.dedup_id == dedup_id then
            if not options.refresh or job.state ~= "READY" and job.state ~= "FAILED" and job.state ~= "CANCELLED_RESUMABLE" then
                local owned, oe=self:_owned(job); if not owned then return nil,oe end
                return job
            end
            refresh_generation=math.max(refresh_generation,job.refresh_generation or 0)
        end
        if job.book_id == tostring(selection.book.book_id) and job.state ~= "READY"
            and job.state ~= "CANCELLED_RESUMABLE" and job.state ~= "FAILED" then
            return failure("BOOK_BUSY", "A task for this book is already active")
        end
    end
    if options.refresh then refresh_generation=refresh_generation+1; job_id=dedup_id .. "-" .. refresh_generation end
    local job = {job_id=job_id, book_id=tostring(selection.book.book_id), book=selection.book,account_key=self.account_key,
        dedup_id=dedup_id,refresh_generation=refresh_generation,refresh=options.refresh==true,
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
function Download:resume(value)
    local job, e = locate(self, value)
    if not job then if e then return nil,e end; return failure("NOT_FOUND", "Download task was not found") end
    local owned, oe=self:_owned(job); if not owned then return nil,oe end
    if job.state ~= "READY" then job.state = "QUEUED"; job.last_error = nil end
    return self:_save(job, {})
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
    -- One verification pass over every chapter; the build reuses these records.
    local missing, verified = false, {}
    for _, entry in ipairs(job.selected_chapters) do
        local cached, ce = self.reading:cached(job.book_id, entry.chapter_key)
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
    local publication, e = self.reading:prepare(job.book, job.selected_chapters,
        {offline=true,defer_commit=true,verified=verified})
    if not publication then job.state = "FAILED"; job.last_error = e and e.code; return job end
    job.publication, job.state = publication, "READY"
    return job
end
function Download:commitStep(job)
    local owned, oe=self:_owned(job)
    if not owned then return nil,oe end
    -- Step saves are always partial (the job must still exist); on failure the touched keys stay
    -- on the job, so committing it again can never turn into a full save that recreates it.
    local dirty = job._dirty or {}
    job._dirty = nil
    local options = job.publication and self.reading.commitOptions and self.reading:commitOptions(job.publication) or nil
    local ok, e = self.store:commitJobStep(job, dirty, job.publication, options)
    if not ok then job._dirty = dirty; return nil, e end
    return true
end
return Download
