-- Shared non-blocking background download scheduler (UX_SPEC §3.7).
-- Drives queued download jobs chapter by chapter through the resident WorkerBus (lane="background")
-- without TrapWidget modals or per-chapter forks. Only the parent writes SQLite and the account
-- content directory; staged worker files are verified by SHA-256 and always unlinked.
local Epub = require("esjzone.infra.epub")
local Hash = require("esjzone.infra.hash")

local Queue = {}
Queue.__index = Queue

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
        _in_flight_bus_id = nil,
        _active_job_id = nil,
        _retry_timer = nil,
        _step_timer = nil,
        _throttle_timer = nil,
        _last_emit_at = 0,
        _last_summary_sig = nil,
        _passwords = {},
        _synced_account = nil,
        _synced_gen = nil,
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

-- Sync current account cookies into the resident worker when the account, generation, or cookie
-- values changed (silent session renewal keeps the generation but replaces cookies).
local function cookie_sig(jar)
    if type(jar) ~= "table" then return "" end
    local parts = {}
    for i = 1, #jar do
        local c = jar[i]
        if type(c) == "table" then parts[#parts + 1] = tostring(c.name) .. "=" .. tostring(c.value) end
    end
    table.sort(parts)
    return table.concat(parts, ";")
end
function Queue:_ensureWorkerSession(ctx)
    local snap = ctx.snapshot
    local key = snap and snap.account and snap.account.account_key
    local gen = snap and snap.generation or 0
    local sig = cookie_sig(snap and snap.jar)
    if self._synced_account ~= key or self._synced_gen ~= gen or self._synced_cookie_sig ~= sig then
        self.bus:onSessionChanged(gen, snap and snap.jar or {})
        self._synced_account = key
        self._synced_gen = gen
        self._synced_cookie_sig = sig
    end
end

function Queue:_findJob(jobs, job_id)
    for _, j in ipairs(jobs or {}) do if j.job_id == job_id then return j end end
end

function Queue:_nextUnfinishedChapter(job)
    for _, entry in ipairs(job.selected_chapters or {}) do
        if not (job.completed and job.completed[entry.chapter_key]) then return entry end
    end
end

function Queue:_handleChapterResult(job_id, chapter_key, expected_account, expected_gen, bus_id, res, err)
    if self._in_flight_bus_id == bus_id then
        self._in_flight_bus_id = nil
        self._active_job_id = nil
    end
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
    if res and type(res.cookies) == "table" and ctx.sync_cookies then
        ctx.sync_cookies(res.cookies)
    end
    local jobs = services.download:list()
    if not jobs then
        cleanup_staged(res)
        return
    end
    local live = self:_findJob(jobs, job_id)
    if not live then
        cleanup_staged(res)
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
            self._passwords[job_id] = nil
            if not user_stopped then
                live.completed = live.completed or {}
                live.completed[chapter_key] = persisted.content_revision
                live.failed = live.failed or {}
                live.failed[chapter_key] = nil
                live.retry_at = nil
                live.last_error = nil
                live.state = "FETCH_CHAPTERS"
                live._dirty = {[chapter_key] = true}
                services.download:commitStep(live)
            end
        else
            err = pe
        end
    else
        cleanup_staged(res)
    end

    if err and not user_stopped then
        local code = type(err) == "table" and err.code or "DOWNLOAD_FAILED"
        if code == "NETWORK_OFFLINE" or code == "SUSPENDED" or (code == "CANCELLED" and (self._paused_offline or self._suspended)) then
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
            self._passwords[job_id] = nil
            live.state = "WAITING_PASSWORD"
            services.download:commitStep(live)
            -- Never interrupt reading with a password modal; surface in task row & strip.
            local title = live.book and live.book.title or live.book_id or "作品"
            self.notify("需要章节密码：" .. title .. "（在下载任务中输入）")
        elseif code == "UNSAFE_DOWNLOAD" or code == "AUTH_REQUIRED" then
            live.state = "BLOCKED"
            services.download:commitStep(live)
        elseif type(err) == "table" and err.retryable then
            live.state = "RETRY_WAIT"
            live.attempts = live.attempts or {}
            local attempts = (live.attempts[chapter_key] or 0) + 1
            live.attempts[chapter_key] = attempts
            local backoff = math.min(900, 2 ^ math.min(attempts, 9))
            local server_wait = tonumber(err.retry_after)
                or (err.retry_until and math.max(0, math.ceil(err.retry_until - self.clock())))
                or (code == "RATE_LIMITED" and 60 or 0)
            live.retry_at = self.clock() + math.max(backoff, server_wait)
            services.download:commitStep(live)
        else
            live.state = "FAILED"
            services.download:commitStep(live)
        end
    end

    local latest = services.download:list() or {}
    self:_emit(false, latest)
    self:_scheduleStep(0)
end

-- Build EPUBs once every chapter is cached (0 network I/O; runs on the parent in one tick).
function Queue:_buildJob(services, job)
    local updated, err = services.download:step(job, {})
    if not updated then
        self:_emit(true, services.download:list() or {})
        return nil, err
    end
    local ok, ce = services.download:commitStep(updated)
    if not ok then
        self:_emit(true, services.download:list() or {})
        return nil, ce
    end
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

    -- Check staleness before touching the network (reuses Download:step preflight semantics).
    if next_job.pub_kind == "offline_volume" or next_job.pub_kind == "offline_book" then
        local ok_fresh, fe = services.download:resume(next_job)
        if not ok_fresh then
            if fe and (fe.code == "CATALOG_STALE" or fe.code == "LIBRARY_CHANGED") then
                self:_emit(true, services.download:list() or {})
                self:_scheduleStep(0)
            end
            return
        end
    end

    -- Skip chapters already in cache without worker round-trips (unless job.refresh == true).
    local entry = self:_nextUnfinishedChapter(next_job)
    while entry do
        if not next_job.refresh then
            local cached, ce = services.reading:cached(next_job.book_id, entry.chapter_key)
            if ce then return end
            if cached then
                next_job.completed = next_job.completed or {}
                next_job.completed[entry.chapter_key] = cached.content_revision
                next_job.failed = next_job.failed or {}
                next_job.failed[entry.chapter_key] = nil
                next_job.state = "FETCH_CHAPTERS"
                next_job._dirty = {[entry.chapter_key] = true}
                local ok = services.download:commitStep(next_job)
                if not ok then return end
                entry = self:_nextUnfinishedChapter(next_job)
            else
                break
            end
        else
            break
        end
    end

    if not entry then
        self:_buildJob(services, next_job)
        self:_scheduleStep(0)
        return
    end

    if entry.kind and entry.kind ~= "chapter" then
        next_job.state = "FAILED"
        next_job.last_error = "EXTERNAL_SOURCE"
        next_job.failed = next_job.failed or {}
        next_job.failed[entry.chapter_key] = "EXTERNAL_SOURCE"
        next_job._dirty = {[entry.chapter_key] = true}
        services.download:commitStep(next_job)
        self:_emit(true, services.download:list() or {})
        self:_scheduleStep(0)
        return
    end

    -- Submit one chapter fetch to the resident worker on the background lane.
    self:_ensureWorkerSession(ctx)
    local expected_account = ctx.snapshot.account.account_key
    local expected_gen = ctx.snapshot.generation or 0
    local pw = self._passwords[next_job.job_id]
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
        services.download:commitStep(next_job)
    end
    self:_emit(false, services.download:list() or jobs)
    self._active_job_id = next_job.job_id
    local bus_id
    local settled = false
    bus_id = self.bus:submit("fetch_chapter", payload, {lane = "background"}, function(res, err)
        settled = true
        self:_handleChapterResult(next_job.job_id, entry.chapter_key, expected_account, expected_gen, bus_id, res, err)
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
    self._passwords[job_id] = nil
    self:refreshSummary()
    self:_scheduleStep(0)
end

function Queue:cancelJob(job_id)
    self:pauseJob(job_id)
end

-- Unlock a WAITING_PASSWORD job after the user explicitly entered the password in jobDetail.
function Queue:unlock(job_id, secret)
    if type(secret) == "string" and secret ~= "" then
        self._passwords[job_id] = secret
    end
    self._paused_offline = not self.is_online()
    self:refreshSummary()
    self:_scheduleStep(0)
end

function Queue:onAccountChanged()
    if self._in_flight_bus_id then
        self.bus:cancel(self._in_flight_bus_id)
        self._in_flight_bus_id = nil
        self._active_job_id = nil
    end
    self._passwords = {}
    self._synced_account = nil
    self._synced_gen = nil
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
