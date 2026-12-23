-- Shared non-blocking background download scheduler (UX_SPEC §3.7).
-- Drives queued download jobs chapter by chapter through the resident WorkerBus (lane="background")
-- without TrapWidget modals or per-chapter forks. Only the parent writes SQLite and the account
-- content directory; staged worker files are verified by SHA-256 and always unlinked.
local Epub = require("esjzone.infra.epub")
local Hash = require("esjzone.infra.hash")
local Messages = require("esjzone.ui.messages")

local Queue = {}
Queue.__index = Queue

Queue.MAX_AUTO_RETRIES = 5
Queue.MAX_STORAGE_RETRIES = 3
Queue.MAX_CACHE_SKIP_PER_TICK = 8

local function key_safe(value)
    return (tostring(value or ""):gsub("[^%w_-]", function(c) return string.format("_%02x", c:byte()) end))
end

local function read_file(path)
    if type(path) ~= "string" or path == "" then return nil, "missing path" end
    local f, err = io.open(path, "rb")
    if not f then return nil, err end
    local data = f:read("*a")
    f:close()
    if type(data) ~= "string" then return nil, "read failed" end
    return data
end

local function cleanup_staged(res)
    if type(res) ~= "table" then return end
    local seen = {}
    local function drop(p)
        if type(p) == "string" and p ~= "" and not seen[p] then seen[p] = true; pcall(os.remove, p) end
    end
    drop(res.xhtml_path)
    for _, p in ipairs(res.staged_paths or {}) do drop(p) end
    for _, a in ipairs(res.assets or {}) do drop(a and a.staged_path) end
end

local function count_map(map)
    local n = 0
    for _ in pairs(map or {}) do n = n + 1 end
    return n
end

local function is_runnable_state(state)
    return state == "QUEUED" or state == "FETCH_CHAPTERS" or state == "BUILD" or state == "RETRY_WAIT"
end

local function cookie_sig(jar)
    if type(jar) ~= "table" then return "" end
    local parts = {}
    for i = 1, #jar do
        local c = jar[i]
        if type(c) == "table" then
            parts[#parts + 1] = table.concat({
                tostring(c.name or ""),
                tostring(c.value or ""),
                tostring(c.domain or ""),
                tostring(c.path or ""),
                tostring(c.expires or ""),
                c.secure == false and "0" or "1",
                c.host_only == false and "0" or "1",
            }, "\31")
        end
    end
    table.sort(parts)
    return table.concat(parts, "\30")
end

local function secret_key(account_key, job_id, chapter_key)
    return tostring(account_key or "") .. "\0" .. tostring(job_id or "") .. "\0" .. tostring(chapter_key or "")
end

-- Human-readable status for task rows and the non-modal ProgressStrip (UX_SPEC §3.7).
function Queue.stateLabel(job, opts)
    opts = opts or {}
    local state = job and job.state or ""
    local offline = opts.offline == true
    local now = opts.now or os.time()
    if offline and is_runnable_state(state) then return "网络离线暂停" end
    if state == "READY" then return "已完成" end
    if state == "QUEUED" then return "等待中" end
    if state == "FETCH_CHAPTERS" then return "下载中" end
    if state == "BUILD" then return "打包中" end
    if state == "PAUSED" then return "已暂停" end
    if state == "WAITING_PASSWORD" then return "需章节密码" end
    if state == "CANCELLED_RESUMABLE" then return "已取消" end
    if state == "RETRY_WAIT" then
        local left = job.retry_at and math.max(0, math.floor(job.retry_at - now)) or 0
        return left > 0 and ("等待重试（" .. left .. "秒）") or "等待重试"
    end
    if state == "BLOCKED" then
        if job.last_error == "AUTH_REQUIRED" then return "需重新登录" end
        return "需处理"
    end
    if state == "FAILED" then
        local done = count_map(job.completed)
        if done > 0 and done < #(job.selected_chapters or {}) then return "部分失败" end
        return "失败"
    end
    return state
end

function Queue.new(opts)
    assert(opts and opts.bus and opts.context, "DownloadQueue needs bus and context provider")
    return setmetatable({
        bus = opts.bus,
        context = opts.context, -- function() -> {services, snapshot, capabilities, sync_cookies} | nil, err
        schedule = opts.schedule or function(delay, fn) require("ui/uimanager"):scheduleIn(delay, fn) end,
        unschedule = opts.unschedule or function(fn) require("ui/uimanager"):unschedule(fn) end,
        clock = opts.clock or os.time,
        is_online = opts.is_online or function() return not opts.bus:isNetworkDown() end,
        notify = opts.notify or function() end,
        on_change = opts.on_change or function() end,
        throttle_s = tonumber(opts.throttle_s) or 2,
        max_auto_retries = tonumber(opts.max_auto_retries) or Queue.MAX_AUTO_RETRIES,
        max_storage_retries = tonumber(opts.max_storage_retries) or Queue.MAX_STORAGE_RETRIES,
        _in_flight_bus_id = nil,
        _active_job_id = nil,
        _retry_timer = nil,
        _step_timer = nil,
        _throttle_timer = nil,
        _last_emit_at = 0,
        _last_summary_sig = nil,
        -- Per-(account, job, chapter) in-memory unlock secrets; never persisted, never shared across chapters.
        _secrets = {},
        _storage_failures = {},
        _synced_account = nil,
        _synced_gen = nil,
        _synced_cookie_sig = nil,
        _paused_offline = false,
        _suspended = false,
        _cached_summary = nil,
    }, Queue)
end

function Queue:_stopTimers()
    if self._retry_timer then self.unschedule(self._retry_timer); self._retry_timer = nil end
    if self._step_timer then self.unschedule(self._step_timer); self._step_timer = nil end
    if self._throttle_timer then self.unschedule(self._throttle_timer); self._throttle_timer = nil end
end

function Queue:hasActiveTimer()
    return self._retry_timer ~= nil or self._step_timer ~= nil or self._throttle_timer ~= nil
end

function Queue:isBusy()
    return self._in_flight_bus_id ~= nil
end

function Queue:_clearSecretsForJob(job_id)
    local needle = "\0" .. tostring(job_id or "") .. "\0"
    for k in pairs(self._secrets) do
        if k:find(needle, 1, true) then self._secrets[k] = nil end
    end
end

function Queue:_computeSummary(jobs)
    if type(jobs) ~= "table" or #jobs == 0 then return nil end
    local offline = self._paused_offline or not self.is_online()
    local now = self.clock()
    local active, waiting_pw, waiting_retry
    for _, job in ipairs(jobs) do
        if job.state == "FETCH_CHAPTERS" or job.state == "BUILD" or job.state == "QUEUED" then
            active = active or job
        elseif job.state == "WAITING_PASSWORD" then
            waiting_pw = waiting_pw or job
        elseif job.state == "RETRY_WAIT" then
            waiting_retry = waiting_retry or job
        end
    end
    local picked = active or waiting_pw or waiting_retry
    if not picked then return nil end
    local title = picked.book and picked.book.title or picked.book_id or "下载"
    local done, total = count_map(picked.completed), #(picked.selected_chapters or {})
    local label = Queue.stateLabel(picked, {offline = offline, now = now})
    local text
    if picked.state == "WAITING_PASSWORD" then
        text = label .. " · " .. title .. "（点击输入密码）"
    elseif total > 0 then
        text = label .. " · " .. title .. " " .. done .. "/" .. total .. " 章"
    else
        text = label .. " · " .. title
    end
    return {
        job_id = picked.job_id,
        state = picked.state,
        offline = offline,
        done = done,
        total = total,
        ratio = total > 0 and done / total or 0,
        text = text,
    }
end

function Queue:summary()
    return self._cached_summary
end

function Queue:_emit(force, jobs)
    local sum = self:_computeSummary(jobs)
    self._cached_summary = sum
    local sig = sum and (sum.job_id .. "|" .. sum.state .. "|" .. tostring(sum.offline) .. "|" .. sum.text) or ""
    if not force and sig == self._last_summary_sig then return end
    local now = self.clock()
    local kind_changed = not sum or not self._last_summary_sig
        or (sum.job_id .. "|" .. sum.state .. "|" .. tostring(sum.offline))
            ~= self._last_summary_sig:match("^([^|]+|[^|]+|[^|]+)")
    if not force and not kind_changed and (now - self._last_emit_at) < self.throttle_s then
        if not self._throttle_timer then
            local wait = math.max(0.1, self.throttle_s - (now - self._last_emit_at))
            self._throttle_timer = function()
                self._throttle_timer = nil
                self._last_emit_at = self.clock()
                self._last_summary_sig = self._cached_summary
                    and (self._cached_summary.job_id .. "|" .. self._cached_summary.state .. "|"
                        .. tostring(self._cached_summary.offline) .. "|" .. self._cached_summary.text)
                    or ""
                self.on_change(self._cached_summary)
            end
            self.schedule(wait, self._throttle_timer)
        end
        return
    end
    if self._throttle_timer then self.unschedule(self._throttle_timer); self._throttle_timer = nil end
    self._last_emit_at = now
    self._last_summary_sig = sig
    self.on_change(sum)
end

-- Refresh cached summary from the store without starting network work (e.g. after a deletion).
function Queue:refreshSummary()
    local ctx = self.context()
    if not ctx or not ctx.services then
        self:_emit(true, {})
        return nil
    end
    local jobs = ctx.services.download:list()
    self:_emit(true, jobs or {})
    return self._cached_summary
end

-- Persist worker-staged XHTML + assets into the account content directory and chapter_blobs_meta.
function Queue:_persistStagedChapter(services, job, entry, res)
    if type(res) ~= "table" or type(res.xhtml_path) ~= "string" then
        return nil, {code = "WORKER_FAILED", message = "章节结果无效", retryable = false}
    end
    local xhtml, xerr = read_file(res.xhtml_path)
    if not xhtml then return nil, {code = "STORAGE_WRITE", message = "读取暂存章节失败：" .. tostring(xerr), retryable = false} end
    if res.xhtml_sha256 and Hash.sha256(xhtml) ~= res.xhtml_sha256 then
        return nil, {code = "CACHE_CORRUPT", message = "章节校验不匹配", retryable = true}
    end
    local rev = Epub.digest(xhtml)
    if res.content_revision and rev ~= res.content_revision then
        return nil, {code = "CACHE_CORRUPT", message = "章节摘要不匹配", retryable = true}
    end
    local root = services.reading.root
    local persisted_assets = {}
    for _, asset in ipairs(res.assets or {}) do
        local bytes, aerr = read_file(asset.staged_path)
        if not bytes then
            return nil, {code = "STORAGE_WRITE", message = "读取暂存插图失败：" .. tostring(aerr), retryable = false}
        end
        if asset.sha256 and Hash.sha256(bytes) ~= asset.sha256 then
            return nil, {code = "CACHE_CORRUPT", message = "插图校验不匹配", retryable = true}
        end
        local dir = root .. "/content/assets"
        local made, me = Epub.mkdir(dir)
        if not made then return nil, me end
        local fname = asset.name and asset.name:match("[^/]+$")
        if not fname or fname == "" then
            return nil, {code = "INVALID_ASSET", message = "插图名称无效", retryable = false}
        end
        local dest = dir .. "/" .. fname
        local wrote, we = Epub.atomicWrite(dest, bytes)
        if not wrote then return nil, we end
        persisted_assets[#persisted_assets + 1] = {
            name = asset.name,
            path = dest,
            media_type = asset.media_type,
            content_revision = asset.content_revision or Epub.digest(bytes),
            width = asset.width,
            height = asset.height,
            bytes = #bytes,
        }
    end
    local ch_dir = root .. "/content/books/" .. key_safe(job.book_id) .. "/" .. key_safe(entry.chapter_key)
    local made, me = Epub.mkdir(ch_dir)
    if not made then return nil, me end
    local dest_xhtml = ch_dir .. "/" .. rev .. ".xhtml"
    local wrote, we = Epub.atomicWrite(dest_xhtml, xhtml)
    if not wrote then return nil, we end
    local row = {
        chapter_key = entry.chapter_key,
        source_url = entry.source_url,
        title = entry.title or res.title,
        book_id = tostring(job.book_id),
        path = dest_xhtml,
        xhtml_path = dest_xhtml,
        content_revision = rev,
        assets = persisted_assets,
        completeness = "complete",
    }
    local saved, se = services.store:upsertChapterBlob(row)
    if not saved then return nil, se end
    return row
end

function Queue:_scheduleStep(delay)
    if self._step_timer then return end
    self._step_timer = function()
        self._step_timer = nil
        self:_pump()
    end
    self.schedule(delay or 0, self._step_timer)
end

function Queue:_scheduleRetry(retry_at)
    if self._retry_timer then self.unschedule(self._retry_timer); self._retry_timer = nil end
    local wait = math.max(1, math.ceil((retry_at or self.clock()) - self.clock()))
    self._retry_timer = function()
        self._retry_timer = nil
        self:_pump()
    end
    self.schedule(wait, self._retry_timer)
end

-- Handle a storage/commit error without spinning at 0 delay or starving KOReader input.
function Queue:_handleStorageFailure(services, job, err)
    local code = type(err) == "table" and err.code or "STORAGE_WRITE"
    local retryable = type(err) == "table" and err.retryable == true and code ~= "DISK_FULL"
    local n = (self._storage_failures[job.job_id] or 0) + 1
    self._storage_failures[job.job_id] = n
    if retryable and n <= self.max_storage_retries then
        self:_scheduleRetry(self.clock() + math.min(30, 2 ^ n))
        return
    end
    self._storage_failures[job.job_id] = nil
    self:_clearSecretsForJob(job.job_id)
    -- Try to record terminal failure so the job stops being runnable; if storage itself cannot
    -- write, stop pumping instead of spinning.
    job.state = "FAILED"
    job.last_error = code
    job.publication, job.publications = nil, nil
    job._dirty = {}
    local saved = services.download:commitStep(job)
    self.notify("后台下载已停止：" .. Messages.text(err or {code = code}))
    local latest = services.download:list()
    if latest then self:_emit(true, latest) else self:_emit(true, {}) end
    if saved then self:_scheduleStep(0) end
end

-- Sync current account cookies into the resident worker:
-- * Account/generation change -> full reset_session (clears old credentials & Retry-After).
-- * Same-generation cookie refresh (e.g. silent foreground renewal) -> lightweight configure
--   that updates cookies without clearing learned Retry-After or closing the auth pool.
function Queue:_ensureWorkerSession(ctx)
    local snap = ctx.snapshot
    local key = snap and snap.account and snap.account.account_key
    local gen = snap and snap.generation or 0
    if type(self.bus.ensureSession) == "function" then
        -- The bus keeps one record of what the worker holds, shared with cover lookups.
        return self.bus:ensureSession(key, gen, snap and snap.jar or {})
    end
    local sig = cookie_sig(snap and snap.jar)
    if self._synced_account ~= key or self._synced_gen ~= gen then
        self.bus:onSessionChanged(gen, snap and snap.jar or {})
        self._synced_account = key
        self._synced_gen = gen
        self._synced_cookie_sig = sig
    elseif self._synced_cookie_sig ~= sig then
        if type(self.bus.updateCookies) == "function" then
            self.bus:updateCookies(snap and snap.jar or {})
        else
            self.bus:onSessionChanged(gen, snap and snap.jar or {})
        end
        self._synced_cookie_sig = sig
    end
    return sig
end

function Queue:_findJob(jobs, job_id)
    for _, j in ipairs(jobs or {}) do if j.job_id == job_id then return j end end
end

function Queue:_nextUnfinishedChapter(job)
    for _, entry in ipairs(job.selected_chapters or {}) do
        if not (job.completed and job.completed[entry.chapter_key]) then return entry end
    end
end

function Queue:_handleChapterResult(job_id, chapter_key, expected_account, expected_gen, submitted_sig, bus_id, res, err)
    if self._in_flight_bus_id == bus_id then
        self._in_flight_bus_id = nil
        self._active_job_id = nil
    end
    -- Always consume the chapter-bound secret on receipt so it can never spill to another chapter.
    local skey = secret_key(expected_account, job_id, chapter_key)
    self._secrets[skey] = nil

    local ctx = self.context()
    local snap = ctx and ctx.snapshot
    local acct = snap and snap.account and snap.account.account_key
    local gen = snap and snap.generation or 0
    if not ctx or not ctx.services or acct ~= expected_account or gen ~= expected_gen then
        cleanup_staged(res)
        self:_emit(true, {})
        return
    end
    local services = ctx.services
    -- Accept returned cookies only if the foreground session has not already moved to newer cookies.
    if res and type(res.cookies) == "table" and ctx.sync_cookies then
        if cookie_sig(snap.jar) == submitted_sig then
            ctx.sync_cookies(res.cookies)
            self._synced_cookie_sig = cookie_sig(res.cookies)
            if type(self.bus.updateCookies) == "function" then self.bus:updateCookies(res.cookies) end
        end
    end
    local jobs = services.download:list()
    if not jobs then
        cleanup_staged(res)
        return
    end
    local live = self:_findJob(jobs, job_id)
    if not live then
        cleanup_staged(res)
        self:_clearSecretsForJob(job_id)
        self:_emit(true, jobs)
        self:_scheduleStep(0)
        return
    end
    local user_stopped = live.state == "PAUSED" or live.state == "CANCELLED_RESUMABLE" or live.state == "READY"
    local entry
    for _, e in ipairs(live.selected_chapters or {}) do
        if e.chapter_key == chapter_key then entry = e; break end
    end
    if res and entry then
        local persisted, pe = self:_persistStagedChapter(services, live, entry, res)
        cleanup_staged(res)
        if persisted then
            if not user_stopped then
                live.completed = live.completed or {}
                live.completed[chapter_key] = persisted.content_revision
                live.failed = live.failed or {}
                live.failed[chapter_key] = nil
                live.retry_at = nil
                live.last_error = nil
                live.state = "FETCH_CHAPTERS"
                live._dirty = {[chapter_key] = true}
                local committed, ce = services.download:commitStep(live)
                if not committed then
                    self:_handleStorageFailure(services, live, ce)
                    return
                end
                -- Clear storage failure counter only after the progress commit itself succeeded.
                self._storage_failures[job_id] = nil
            end
        else
            err = pe
        end
    else
        cleanup_staged(res)
    end

    if err and not user_stopped then
        local code = type(err) == "table" and err.code or "DOWNLOAD_FAILED"
        if code == "SUSPENDED" or (code == "CANCELLED" and (self._paused_offline or self._suspended)) then
            self:_emit(true, services.download:list() or jobs)
            return
        end
        if code == "NETWORK_OFFLINE" and (self._paused_offline or not self.is_online()) then
            -- Confirmed device-offline transition: pause queue until reconnect event.
            self._paused_offline = true
            self:_emit(true, services.download:list() or jobs)
            return
        end
        if code == "CANCELLED" then
            self:_emit(true, services.download:list() or jobs)
            return
        end
        live.last_error = code
        live.failed = live.failed or {}
        live.failed[chapter_key] = code
        live._dirty = {[chapter_key] = true}
        if code == "PASSWORD_REQUIRED" or code == "PASSWORD_REJECTED" then
            live.state = "WAITING_PASSWORD"
            local committed, ce = services.download:commitStep(live)
            if not committed then self:_handleStorageFailure(services, live, ce); return end
            -- Never interrupt reading with a password modal; surface in task row & strip.
            local title = live.book and live.book.title or live.book_id or "作品"
            self.notify("需要章节密码：" .. title .. "（在下载任务中输入）")
        elseif code == "UNSAFE_DOWNLOAD" or code == "AUTH_REQUIRED" then
            live.state = "BLOCKED"
            local committed, ce = services.download:commitStep(live)
            if not committed then self:_handleStorageFailure(services, live, ce); return end
        elseif type(err) == "table" and err.retryable then
            live.attempts = live.attempts or {}
            local attempts = (live.attempts[chapter_key] or 0) + 1
            live.attempts[chapter_key] = attempts
            local server_wait = tonumber(err.retry_after)
                or (err.retry_until and math.max(0, math.ceil(err.retry_until - self.clock())))
                or (code == "RATE_LIMITED" and 60 or 0)
            if attempts > self.max_auto_retries then
                -- Finite automatic retry budget exhausted: mark FAILED, preserving any server Retry-After deadline.
                live.state = "FAILED"
                live.retry_at = server_wait > 0 and (self.clock() + server_wait) or nil
            else
                live.state = "RETRY_WAIT"
                local backoff = math.min(900, 2 ^ math.min(attempts, 9))
                live.retry_at = self.clock() + math.max(backoff, server_wait)
            end
            local committed, ce = services.download:commitStep(live)
            if not committed then self:_handleStorageFailure(services, live, ce); return end
        else
            live.state = "FAILED"
            local committed, ce = services.download:commitStep(live)
            if not committed then self:_handleStorageFailure(services, live, ce); return end
        end
    end

    local latest = services.download:list() or {}
    self:_emit(false, latest)
    self:_scheduleStep(0)
end

-- Build EPUBs once every chapter is cached (0 network I/O: skip_cover_fetch=true uses only
-- cached covers). Cleans up uncommitted EPUBs on failure and never spins at 0 delay.
function Queue:_buildJob(services, job)
    local updated, err = services.download:step(job, {skip_cover_fetch = true})
    if not updated then
        self:_handleStorageFailure(services, job, err)
        return nil, err
    end
    local ok, ce = services.download:commitStep(updated)
    if not ok then
        if services.download.cleanupUncommitted then services.download:cleanupUncommitted(updated) end
        if type(ce) == "table" and ce.code == "LIBRARY_CHANGED" then
            -- Download:commitStep already persisted FAILED/LIBRARY_CHANGED and cleaned up files.
            self._storage_failures[job.job_id] = nil
            self:_emit(true, services.download:list() or {})
            return updated
        end
        self:_handleStorageFailure(services, updated, ce)
        return nil, ce
    end
    self._storage_failures[job.job_id] = nil
    self:_clearSecretsForJob(job.job_id)
    if updated.state == "READY" then
        local title = updated.book and updated.book.title or updated.book_id or "作品"
        local archived = type(ce) == "table" and #(ce.archived_paths or {}) > 0
        if archived then
            self.notify("下载完成：" .. title .. "（旧版本含标注已归档保留）")
        elseif updated.sliced then
            self.notify("下载完成：" .. title .. "（已按容量自动分卷）")
        else
            self.notify("下载完成：" .. title)
        end
    end
    self:_emit(true, services.download:list() or {})
    return updated
end

function Queue:_pump()
    if self._suspended or self._in_flight_bus_id then return end
    local ctx = self.context()
    if not ctx or not ctx.services or not ctx.snapshot or not ctx.snapshot.account then
        self:_stopTimers()
        self:_emit(true, {})
        return
    end
    local services = ctx.services
    local jobs = services.download:list()
    if not jobs then return end
    if self._paused_offline or not self.is_online() then
        self:_emit(true, jobs)
        return
    end
    local now = self.clock()
    local next_job, earliest_retry
    for _, job in ipairs(jobs) do
        if job.state == "QUEUED" or job.state == "FETCH_CHAPTERS" or job.state == "BUILD" then
            next_job = job
            break
        elseif job.state == "RETRY_WAIT" then
            if not job.retry_at or now >= job.retry_at then
                next_job = job
                break
            else
                if not earliest_retry or job.retry_at < earliest_retry then earliest_retry = job.retry_at end
            end
        end
    end
    if not next_job then
        self:_emit(true, jobs)
        if earliest_retry then self:_scheduleRetry(earliest_retry) end
        return
    end

    -- Read-only staleness check before touching the network.
    if next_job.pub_kind == "offline_volume" or next_job.pub_kind == "offline_book" then
        local ok_fresh, fe = services.download:checkFresh(next_job)
        if not ok_fresh then
            if fe and (fe.code == "CATALOG_STALE" or fe.code == "LIBRARY_CHANGED") then
                self:_clearSecretsForJob(next_job.job_id)
                self:_emit(true, services.download:list() or {})
                self:_scheduleStep(0)
            else
                self:_handleStorageFailure(services, next_job, fe)
            end
            return
        end
    end

    local expected_account = ctx.snapshot.account.account_key
    local expected_gen = ctx.snapshot.generation or 0

    -- Skip a bounded number of already-cached chapters per UI tick so large pre-cached books
    -- yield between batches. Clear any chapter-bound secret if that chapter is skipped via cache.
    local entry = self:_nextUnfinishedChapter(next_job)
    local skipped = 0
    while entry and not next_job.refresh do
        local cached, ce = services.reading:cached(next_job.book_id, entry.chapter_key)
        if ce then
            self:_handleStorageFailure(services, next_job, ce)
            return
        end
        if not cached then break end
        self._secrets[secret_key(expected_account, next_job.job_id, entry.chapter_key)] = nil
        next_job.completed = next_job.completed or {}
        next_job.completed[entry.chapter_key] = cached.content_revision
        next_job.failed = next_job.failed or {}
        next_job.failed[entry.chapter_key] = nil
        next_job.state = "FETCH_CHAPTERS"
        next_job._dirty = {[entry.chapter_key] = true}
        local ok, commit_err = services.download:commitStep(next_job)
        if not ok then
            self:_handleStorageFailure(services, next_job, commit_err)
            return
        end
        skipped = skipped + 1
        entry = self:_nextUnfinishedChapter(next_job)
        if skipped >= Queue.MAX_CACHE_SKIP_PER_TICK and entry then
            -- Positive delay lets KOReader poll input before the next cache-verification batch.
            self:_emit(false, services.download:list() or jobs)
            self:_scheduleStep(0.05)
            return
        end
    end

    if not entry then
        local built = self:_buildJob(services, next_job)
        if built then self:_scheduleStep(0) end
        return
    end

    if entry.kind and entry.kind ~= "chapter" then
        self._secrets[secret_key(expected_account, next_job.job_id, entry.chapter_key)] = nil
        next_job.state = "FAILED"
        next_job.last_error = "EXTERNAL_SOURCE"
        next_job.failed = next_job.failed or {}
        next_job.failed[entry.chapter_key] = "EXTERNAL_SOURCE"
        next_job._dirty = {[entry.chapter_key] = true}
        local ok, commit_err = services.download:commitStep(next_job)
        if not ok then self:_handleStorageFailure(services, next_job, commit_err); return end
        self:_emit(true, services.download:list() or {})
        self:_scheduleStep(0)
        return
    end

    -- Submit one chapter fetch to the resident worker on the background lane.
    local submitted_sig = self:_ensureWorkerSession(ctx)
    local skey = secret_key(expected_account, next_job.job_id, entry.chapter_key)
    local pw = self._secrets[skey]
    local payload = {
        entry = {
            chapter_key = entry.chapter_key,
            source_url = entry.source_url,
            title = entry.title,
            kind = entry.kind,
        },
        password = pw,
        capabilities = ctx.capabilities,
    }
    if next_job.state ~= "FETCH_CHAPTERS" then
        next_job.state = "FETCH_CHAPTERS"
        next_job._dirty = {}
        local ok, commit_err = services.download:commitStep(next_job)
        if not ok then self:_handleStorageFailure(services, next_job, commit_err); return end
    end
    self:_emit(false, services.download:list() or jobs)
    self._active_job_id = next_job.job_id
    local bus_id
    local settled = false
    bus_id = self.bus:submit("fetch_chapter", payload, {lane = "background"}, function(res, err)
        settled = true
        self:_handleChapterResult(next_job.job_id, entry.chapter_key, expected_account, expected_gen, submitted_sig, bus_id, res, err)
    end)
    if bus_id and not settled then
        self._in_flight_bus_id = bus_id
    elseif not settled then
        self._active_job_id = nil
    end
end

function Queue:start()
    if self._suspended then return end
    self._paused_offline = not self.is_online()
    self:_scheduleStep(0)
end

function Queue:enqueueAndStart(job)
    self._paused_offline = not self.is_online()
    local total = #(job.selected_chapters or {})
    local title = job.book and job.book.title or ""
    if self._paused_offline then
        self.notify("已加入后台下载（" .. total .. " 章），联网后自动开始")
    else
        self.notify("已加入后台下载" .. (title ~= "" and ("：" .. title) or "") .. "（" .. total .. " 章）")
    end
    self:refreshSummary()
    self:_scheduleStep(0)
end

function Queue:pauseJob(job_id)
    if self._active_job_id == job_id and self._in_flight_bus_id then
        local bid = self._in_flight_bus_id
        self._in_flight_bus_id = nil
        self._active_job_id = nil
        self.bus:cancel(bid)
    end
    self:_clearSecretsForJob(job_id)
    self._storage_failures[job_id] = nil
    self:refreshSummary()
    self:_scheduleStep(0)
end

function Queue:cancelJob(job_id)
    self:pauseJob(job_id)
end

-- Unlock a WAITING_PASSWORD job after the user explicitly entered the password in jobDetail.
-- The secret is bound strictly to (account_key, job_id, chapter_key) so it can never be sent for
-- another chapter if the target chapter is skipped via cache.
function Queue:unlock(job_id, secret, chapter_key)
    local ctx = self.context()
    local acct = ctx and ctx.snapshot and ctx.snapshot.account and ctx.snapshot.account.account_key
    if acct and type(secret) == "string" and secret ~= "" then
        local target_ch = chapter_key
        if not target_ch and ctx.services then
            local live = self:_findJob(ctx.services.download:list(), job_id)
            if live then
                for _, e in ipairs(live.selected_chapters or {}) do
                    local fcode = live.failed and live.failed[e.chapter_key]
                    if fcode == "PASSWORD_REQUIRED" or fcode == "PASSWORD_REJECTED" then
                        target_ch = e.chapter_key; break
                    end
                end
                if not target_ch then
                    local next_e = self:_nextUnfinishedChapter(live)
                    target_ch = next_e and next_e.chapter_key
                end
            end
        end
        if target_ch then
            self._secrets[secret_key(acct, job_id, target_ch)] = secret
        end
    end
    self._paused_offline = not self.is_online()
    self:refreshSummary()
    self:_scheduleStep(0)
end

-- Prune in-memory secrets belonging to jobs removed by library removal, and refresh summary.
function Queue:pruneRemovedJobs()
    local ctx = self.context()
    local live_ids = {}
    local jobs = ctx and ctx.services and ctx.services.download:list() or {}
    for _, j in ipairs(jobs) do live_ids[tostring(j.job_id)] = true end
    for skey in pairs(self._secrets) do
        local jid = skey:match("^[^\0]*\0([^\0]*)\0")
        if jid and not live_ids[jid] then self._secrets[skey] = nil end
    end
    self:_emit(true, jobs)
end

function Queue:onAccountChanged()
    if self._in_flight_bus_id then
        self.bus:cancel(self._in_flight_bus_id)
        self._in_flight_bus_id = nil
        self._active_job_id = nil
    end
    self._secrets = {}
    self._storage_failures = {}
    self._synced_account = nil
    self._synced_gen = nil
    self._synced_cookie_sig = nil
    self:_stopTimers()
    self:_emit(true, {})
end

function Queue:onNetworkDisconnected()
    self._paused_offline = true
    if self._in_flight_bus_id then
        self.bus:cancel(self._in_flight_bus_id)
        self._in_flight_bus_id = nil
        self._active_job_id = nil
    end
    self:_stopTimers()
    self:refreshSummary()
end

function Queue:onNetworkConnected()
    self._paused_offline = false
    if not self._suspended then
        self:refreshSummary()
        self:_scheduleStep(0)
    end
end

function Queue:onSuspend()
    self._suspended = true
    if self._in_flight_bus_id then
        self.bus:cancel(self._in_flight_bus_id)
        self._in_flight_bus_id = nil
        self._active_job_id = nil
    end
    self:_stopTimers()
end

function Queue:onResume()
    self._suspended = false
    self._paused_offline = not self.is_online()
    if not self._paused_offline then
        self:_scheduleStep(0)
    else
        self:refreshSummary()
    end
end

return Queue
