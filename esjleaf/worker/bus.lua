-- Parent-side single persistent on-demand worker bus with adaptive zero-idle-timer polling.
-- Spawns ONE clean exec'd LuaJIT worker lazily; polls ONLY while in_flight or acks remain;
-- settles decoded batches before callbacks, fences bye/res to exact worker epoch and session
-- generation, transfers staged-file ownership on delivery, and isolates per-bus 0700 staging.
local bit = require("bit")
local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
if not ok_lfs then lfs = require("lfs") end
local PosixIpc = require("esjleaf.worker.posix_ipc")
local Protocol = require("esjleaf.worker.protocol")
local Telemetry = require("esjleaf.infra.telemetry")

local Bus = {}
Bus.__index = Bus

local INTERACTIVE_STEPS = {0.10, 0.25, 0.50}
local BACKGROUND_STEPS = {0.50, 1.00}
local DEFAULT_MAX_IN_FLIGHT = 32
local bus_instance_seq = 0

local function ui_manager()
    return require("ui/uimanager")
end

local function fail(code, message, retryable)
    return nil, {code = code, message = message, retryable = retryable or false}
end

local function default_plugin_root()
    local info = debug.getinfo(1, "S")
    local src = info and info.source or ""
    local path = src:match("^@(.+)/esjleaf/worker/bus%.lua$")
    return path or "."
end

local function default_koreader_root()
    local env = os.getenv("KOREADER_DIR")
    if env and #env > 0 then return env end
    local exe = PosixIpc.selfExecutable()
    local dir = exe and exe:match("^(.+)/[^/]+$")
    return dir or ""
end

function Bus.new(opts)
    opts = opts or {}
    bus_instance_seq = bus_instance_seq + 1
    local base_stage = opts.staging_dir or "/tmp"
    local self = setmetatable({
        _plugin_root = opts.plugin_root or default_plugin_root(),
        _koreader_root = opts.koreader_root ~= nil and opts.koreader_root or default_koreader_root(),
        _staging_base = base_stage,
        _staging_dir = nil,
        _owns_staging_dir = false,
        _staging_attempt = 0,
        _delivered_staged = {}, -- basename -> true (caller-owned staged files; never swept on recycle)
        _idle_timeout_s = tonumber(opts.idle_timeout_s) or 60,
        _rss_recycle_kb = tonumber(opts.rss_recycle_kb) or (48 * 1024),
        _cover_slots = tonumber(opts.cover_slots) or 2,
        _max_in_flight = tonumber(opts.max_in_flight) or DEFAULT_MAX_IN_FLIGHT,
        _schedule = opts.schedule or function(delay, fn) ui_manager():scheduleIn(delay, fn) end,
        _unschedule = opts.unschedule or function(fn) ui_manager():unschedule(fn) end,
        _spawn_fn = opts.spawn_fn,
        _config = opts.config or {},

        _pid = nil,
        _read_fd = nil,
        _write_fd = nil,
        _reader = nil,
        _writer = nil,
        _epoch = 0,
        _session_gen = tonumber(opts.session_gen) or 0,
        _retry_until = nil,
        _retry_until_gen = nil,
        -- Anonymous cover rate limit (site-wide, not tied to the session): absolute wall-clock time.
        _cover_retry_until = 0,
        _job_seq = 0,
        _jobs = {},
        _in_flight = 0,
        _cancelled_acks = {}, -- job_id -> true (for current worker epoch only)
        _poll_timer = nil,
        _poll_due = nil,
        _poll_step = 1,
        _suspended = false,
        _network_down = false,
        _shutting_down = false,
        _shutdown_seq = 0,
        _reap_pids = {},
    }, Bus)
    return self
end

-- True while suspended or disconnected (lifecycle cancellations, not ordinary request failures).
-- Absolute time (os.time) until which anonymous cover lookups are rate limited (0 = none).
function Bus:coverRetryUntil() return self._cover_retry_until end

function Bus:noteCoverRetryUntil(t)
    t = tonumber(t)
    if t and t > self._cover_retry_until then self._cover_retry_until = t end
end

function Bus:isPaused()
    return self._suspended == true or self._network_down == true
end

function Bus:inFlightCount()
    return self._in_flight
end

function Bus:isRunning()
    return self._pid ~= nil and self._read_fd ~= nil and self._write_fd ~= nil
end

function Bus:hasActiveTimer()
    return self._poll_timer ~= nil
end

function Bus:epoch()
    return self._epoch
end

function Bus:stagingDir()
    return self._staging_dir
end

function Bus:_ownedStagedBasename(path)
    if not self._owns_staging_dir or not self._staging_dir or type(path) ~= "string" then return nil end
    local prefix = self._staging_dir .. "/"
    if path:sub(1, #prefix) ~= prefix then return nil end
    local base = path:sub(#prefix + 1)
    if base == "" or base == "." or base == ".." or base:find("[/%z\\]") then return nil end
    return base
end

function Bus:_unlinkOwnedStagedPayload(payload)
    if type(payload) ~= "table" or type(payload.value) ~= "table" then return end
    for _, key in ipairs({"body_path", "path", "xhtml_path"}) do
        local p = payload.value[key]
        if self:_ownedStagedBasename(p) then
            os.remove(p)
        end
    end
    if type(payload.value.staged_paths) == "table" then
        for _, p in ipairs(payload.value.staged_paths) do
            if self:_ownedStagedBasename(p) then os.remove(p) end
        end
    end
end

function Bus:_markDeliveredStaged(payload)
    if type(payload) ~= "table" or type(payload.value) ~= "table" then return end
    for _, key in ipairs({"body_path", "path", "xhtml_path"}) do
        local base = self:_ownedStagedBasename(payload.value[key])
        if base then self._delivered_staged[base] = true end
    end
    if type(payload.value.staged_paths) == "table" then
        for _, p in ipairs(payload.value.staged_paths) do
            local base = self:_ownedStagedBasename(p)
            if base then self._delivered_staged[base] = true end
        end
    end
end

function Bus:_reapZombies()
    for i = #self._reap_pids, 1, -1 do
        if PosixIpc.waitpidNoHang(self._reap_pids[i]) then
            table.remove(self._reap_pids, i)
        end
    end
end

function Bus:_stopTimer()
    if self._poll_timer then
        self._unschedule(self._poll_timer)
        self._poll_timer = nil
        self._poll_due = nil
    end
end

function Bus:_hasInteractiveInFlight()
    for _, job in pairs(self._jobs) do
        if job.lane == "interactive" then return true end
    end
    return false
end

function Bus:_needsPoll()
    return self._in_flight > 0
        or next(self._cancelled_acks) ~= nil
        or (self._writer ~= nil and self._writer:hasPending())
end

function Bus:_schedulePoll(reset_backoff)
    if self._suspended or self._shutting_down then
        self:_stopTimer()
        return
    end
    if not self:_needsPoll() then
        self:_stopTimer()
        return
    end
    if reset_backoff then self._poll_step = 1 end
    if self._poll_timer and not reset_backoff then return end

    local steps = self:_hasInteractiveInFlight() and INTERACTIVE_STEPS or BACKGROUND_STEPS
    local delay = steps[math.min(self._poll_step, #steps)]
    local due = Telemetry.now() + delay
    if self._poll_timer then
        if self._poll_due <= due then return end
        self:_stopTimer()
    end
    self._poll_due = due
    self._poll_timer = function()
        self._poll_timer = nil
        self._poll_due = nil
        self:_pollOnce()
    end
    self._schedule(delay, self._poll_timer)
end

-- Sweeps ONLY unclaimed files inside the private 0700 directory exclusively created by this bus.
-- Caller-owned delivered staged files are preserved across worker recycle.
function Bus:_cleanupStagingDir(remove_dir)
    if not self._owns_staging_dir or not self._staging_dir then return end
    if lfs.attributes(self._staging_dir, "mode") ~= "directory" then return end
    local present = {}
    for name in lfs.dir(self._staging_dir) do
        if name ~= "." and name ~= ".." then
            present[name] = true
            if remove_dir or not self._delivered_staged[name] then
                os.remove(self._staging_dir .. "/" .. name)
                self._delivered_staged[name] = nil
            end
        end
    end
    -- Prune tracking entries for delivered files the caller already consumed/removed.
    for base in pairs(self._delivered_staged) do
        if not present[base] then self._delivered_staged[base] = nil end
    end
    if remove_dir then
        pcall(lfs.rmdir, self._staging_dir)
        self._owns_staging_dir = false
        self._staging_dir = nil
        self._delivered_staged = {}
    end
end

-- A KOReader process that quit (or crashed) cannot remove its private staging directory; the next
-- process removes those whose owning PID no longer exists. Only our own naming pattern, only real
-- directories (never followed links), and only regular files inside them are removed.
function Bus:_sweepStaleStagingDirs()
    local base = self._staging_base
    if lfs.attributes(base, "mode") ~= "directory" then return end
    local me = PosixIpc.getpid()
    for name in lfs.dir(base) do
        local pid = tonumber(name:match("^esj%-bus%-(%d+)%-%d+%-%d+$"))
        local dir = base .. "/" .. name
        local attr = pid and pid ~= me and lfs.symlinkattributes(dir)
        if attr and attr.mode == "directory" and not lfs.attributes("/proc/" .. pid, "mode") then
            for file in lfs.dir(dir) do
                local fattr = file ~= "." and file ~= ".." and lfs.symlinkattributes(dir .. "/" .. file)
                if fattr and fattr.mode == "file" then os.remove(dir .. "/" .. file) end
            end
            pcall(lfs.rmdir, dir)
        end
    end
end

function Bus:_ensureStagingDir()
    if self._owns_staging_dir and self._staging_dir then return true end
    if lfs.attributes(self._staging_base, "mode") ~= "directory" then
        lfs.mkdir(self._staging_base)
    end
    if lfs.attributes(self._staging_base, "mode") ~= "directory" then
        return fail("WORKER_SPAWN_FAILED", "無法建立暫存根目錄")
    end
    self:_sweepStaleStagingDirs()
    for _ = 1, 16 do
        self._staging_attempt = self._staging_attempt + 1
        local candidate = string.format("%s/esj-bus-%d-%d-%d",
            self._staging_base, PosixIpc.getpid(), bus_instance_seq, self._staging_attempt)
        local ok = PosixIpc.mkdirPrivateExclusive(candidate)
        if ok then
            self._staging_dir = candidate
            self._owns_staging_dir = true
            return true
        end
    end
    return fail("WORKER_SPAWN_FAILED", "無法獨占建立私有暫存目錄")
end

-- Tear down worker state and return pending callbacks WITHOUT invoking them yet
-- (allowing callers to settle batch state or shutdown flags before callbacks run).
function Bus:_teardownDetached(fail_code, fail_msg, retryable, kill_child, remove_staging_dir)
    self:_stopTimer()
    if self._read_fd then PosixIpc.close(self._read_fd); self._read_fd = nil end
    if self._write_fd then PosixIpc.close(self._write_fd); self._write_fd = nil end
    if self._pid then
        local pid = self._pid
        self._pid = nil
        if kill_child then PosixIpc.killProcessGroup(pid, 15) end
        if not PosixIpc.waitpidNoHang(pid) then
            self._reap_pids[#self._reap_pids + 1] = pid
        end
    end
    self._reader = nil
    self._writer = nil
    self._cancelled_acks = {}
    self:_reapZombies()
    self:_cleanupStagingDir(remove_staging_dir == true)

    local pending = self._jobs
    self._jobs = {}
    self._in_flight = 0
    local callbacks = {}
    if fail_code then
        local err = {code = fail_code, message = fail_msg or "背景工作程序已重啟", retryable = retryable == true}
        for _, job in pairs(pending) do
            if job.on_done then
                callbacks[#callbacks + 1] = {
                    fn = job.on_done,
                    err = err,
                    gen = job.gen,
                    shutdown_seq = self._shutdown_seq,
                    check_gen = true,
                }
            end
        end
    end
    return callbacks
end

function Bus:_invokeCallbacks(list)
    for i = 1, #list do
        local item = list[i]
        if item.is_progress then
            local valid = (not item.check_gen)
                or ((not self._shutting_down)
                    and (item.shutdown_seq == nil or item.shutdown_seq == self._shutdown_seq)
                    and (item.gen == nil or item.gen == self._session_gen))
            if valid then
                pcall(item.fn, item.value)
            end
        else
            if item.check_gen and (self._shutting_down or (item.shutdown_seq ~= nil and item.shutdown_seq ~= self._shutdown_seq)) then
                self:_unlinkOwnedStagedPayload(item.raw_payload)
                pcall(item.fn, nil, {code = "CANCELLED", message = "工作程序已關閉", retryable = false})
            elseif item.check_gen and item.gen ~= nil and item.gen ~= self._session_gen then
                self:_unlinkOwnedStagedPayload(item.raw_payload)
                pcall(item.fn, nil, {code = "ACCOUNT_CHANGED", message = "帳號已切換", retryable = false})
            else
                pcall(item.fn, item.value, item.err)
            end
        end
    end
end

function Bus:_teardown(fail_code, fail_msg, retryable, kill_child, remove_staging_dir)
    local callbacks = self:_teardownDetached(fail_code, fail_msg, retryable, kill_child, remove_staging_dir)
    self:_invokeCallbacks(callbacks)
end

function Bus:_buildConfigPayload()
    local cfg = {}
    for k, v in pairs(self._config or {}) do cfg[k] = v end
    if self._retry_until and self._retry_until_gen == self._session_gen then
        cfg.retry_until = self._retry_until
    else
        cfg.retry_until = nil
    end
    if self._cover_retry_until > os.time() then cfg.cover_retry_until = self._cover_retry_until end
    return cfg
end

-- Drain ALL unread response frames BEFORE checking waitpidNoHang, fenced strictly to probe_epoch.
function Bus:_probeRunning()
    if not self:isRunning() then return false end
    local probe_epoch = self._epoch
    local p = {{fd = self._read_fd, events = PosixIpc.POLLIN}}
    local rc = PosixIpc.poll(p, 0)
    if rc and rc > 0 and bit.band(p[1].revents, PosixIpc.POLLIN) ~= 0 then
        self:_pollOnce()
        if not self:isRunning() or self._epoch ~= probe_epoch then return self:isRunning() end
    end
    if PosixIpc.waitpidNoHang(self._pid) then
        if self:isRunning() and self._epoch == probe_epoch then self:_pollOnce() end
        if self:isRunning() and self._epoch == probe_epoch then
            self._pid = nil
            self:_teardown("WORKER_RESTARTED", "背景工作程序已回收", true, false)
        end
        return self:isRunning()
    end
    if rc and rc > 0 and self._epoch == probe_epoch then
        local rev = p[1].revents
        if bit.band(rev, bit.bor(PosixIpc.POLLHUP, PosixIpc.POLLERR, PosixIpc.POLLNVAL)) ~= 0 then
            self:_teardown("WORKER_RESTARTED", "背景工作程序已結束", true, false)
            return self:isRunning()
        end
    end
    return self:isRunning()
end

function Bus:_ensureStarted()
    self:_reapZombies()
    if self:_probeRunning() then return true end
    if self:isRunning() then return true end
    if self._shutting_down then return fail("CANCELLED", "工作程序正在關閉") end
    if not PosixIpc.available() then
        return fail("WORKER_UNAVAILABLE", "POSIX worker IPC is unavailable on this host")
    end
    PosixIpc.ignoreSigpipe()

    local ok_dir, dir_err = self:_ensureStagingDir()
    if not ok_dir then return nil, dir_err end

    local pid, rfd, wfd
    if self._spawn_fn then
        pid, rfd, wfd = self._spawn_fn()
    else
        local ok_util, ffiutil = pcall(require, "ffi/util")
        if not ok_util or type(ffiutil.runInSubProcess) ~= "function" then
            return fail("WORKER_UNAVAILABLE", "KOReader ffi/util subprocess API unavailable")
        end
        local exe = PosixIpc.selfExecutable()
        local entry_script = self._plugin_root .. "/esjleaf/worker/entry.lua"
        local argv = {
            exe,
            entry_script,
            self._plugin_root,
            self._koreader_root,
            self._staging_dir,
            tostring(self._idle_timeout_s),
            tostring(self._rss_recycle_kb),
            tostring(self._cover_slots),
        }
        pid, rfd, wfd = ffiutil.runInSubProcess(function(_, child_write_fd, child_read_fd)
            PosixIpc.remapAndExec(child_read_fd, child_write_fd, argv)
        end, "bidi", false)
    end

    if not pid or pid == false or not rfd or not wfd then
        return fail("WORKER_SPAWN_FAILED", "無法啟動背景工作程序：" .. tostring(rfd))
    end

    if not PosixIpc.setNonBlocking(rfd) or not PosixIpc.setNonBlocking(wfd) then
        PosixIpc.close(rfd)
        PosixIpc.close(wfd)
        PosixIpc.killProcessGroup(pid, 15)
        if not PosixIpc.waitpidNoHang(pid) then self._reap_pids[#self._reap_pids + 1] = pid end
        return fail("WORKER_SPAWN_FAILED", "無法將工作程序管道設為非阻塞")
    end
    PosixIpc.setCloexec(rfd, true)
    PosixIpc.setCloexec(wfd, true)

    self._epoch = self._epoch + 1
    self._pid = pid
    self._read_fd = rfd
    self._write_fd = wfd
    self._reader = Protocol.newReader(Protocol.MAX_FRAME_BYTES)
    self._writer = Protocol.newWriter(Protocol.MAX_PARENT_TX_BYTES)
    self._cancelled_acks = {}
    Telemetry.count("worker_spawns")

    local spawn_epoch = self._epoch
    local cfg_ok, cfg_err, tore_down = self:_sendCtl("configure", self:_buildConfigPayload())
    if not cfg_ok then
        if not tore_down and self._epoch == spawn_epoch then
            self:_teardown(nil, nil, false, true)
        end
        return nil, cfg_err
    end
    return true
end

-- Returns: true | nil, err, tore_down_bool
function Bus:_send(msg)
    if not self:isRunning() then return nil, {code = "WORKER_NOT_RUNNING", message = "Worker not running", retryable = true}, false end
    local send_epoch = self._epoch
    msg.v = Protocol.VERSION
    msg.epoch = send_epoch
    local ok, err = self._writer:enqueue(msg)
    if not ok then return nil, err, false end
    Telemetry.count("ipc_frames_tx")
    local fres, ferr = self._writer:flush(function(slice)
        return PosixIpc.writeNonBlocking(self._write_fd, slice)
    end)
    if not fres then
        -- Drain any unread terminal results sitting in _read_fd BEFORE failing remaining jobs!
        local cbs = self:_drainAndTeardown(send_epoch, "WORKER_RESTARTED", "背景工作程序連線中斷，請重試", true, true)
        self:_invokeCallbacks(cbs)
        return nil, ferr, true
    end
    return true
end

function Bus:_sendCtl(op, payload)
    if not self:isRunning() then return true end
    return self:_send({kind = "ctl", op = op, gen = self._session_gen, payload = payload or {}})
end

function Bus:configure(cfg)
    self._config = cfg or {}
    self._synced_sig = Bus.cookieSignature(self._config.cookies)
    if self:isRunning() then
        local epoch = self._epoch
        local ok, err, tore_down = self:_sendCtl("configure", self:_buildConfigPayload())
        if not ok then
            if not tore_down and self._epoch == epoch then
                self:_teardown("WORKER_RESTARTED", "設定背景工作程序失敗", true, true)
            end
            return nil, err
        end
    end
    return true
end

function Bus:_checkAdmission(opts)
    if self._shutting_down then
        return fail("CANCELLED", "工作程序正在關閉")
    end
    if self._suspended then
        return fail("SUSPENDED", "裝置休眠中，已暫停網路操作", true)
    end
    if self._network_down and opts.requires_network ~= false then
        return fail("NETWORK_OFFLINE", "網路已斷線", true)
    end
    if self._in_flight >= self._max_in_flight then
        return fail("IPC_BACKPRESSURE", "背景任務已達上限，請稍候", true)
    end
    return true
end

function Bus:submit(op, payload, opts, on_done, on_progress)
    opts = opts or {}
    local adm_ok, adm_err = self:_checkAdmission(opts)
    if not adm_ok then
        if on_done then on_done(nil, adm_err) end
        return nil, adm_err
    end

    local started, se = self:_ensureStarted()
    if not started then
        if on_done then on_done(nil, se) end
        return nil, se
    end

    adm_ok, adm_err = self:_checkAdmission(opts)
    if not adm_ok then
        if on_done then on_done(nil, adm_err) end
        return nil, adm_err
    end

    self._job_seq = self._job_seq + 1
    local job_id = "j-" .. tostring(self._epoch) .. "-" .. tostring(self._job_seq)
    local lane = opts.lane or "interactive"
    local req_payload = {}
    for k, v in pairs(payload or {}) do req_payload[k] = v end
    req_payload.lane = lane

    local ok, err = self:_send({
        kind = "req",
        job_id = job_id,
        gen = self._session_gen,
        op = op,
        payload = req_payload,
    })
    if not ok then
        if on_done then on_done(nil, err) end
        return nil, err
    end

    self._jobs[job_id] = {
        lane = lane,
        gen = self._session_gen,
        epoch = self._epoch,
        on_done = on_done,
        on_progress = on_progress,
    }
    self._in_flight = self._in_flight + 1
    self:_schedulePoll(lane == "interactive")
    return job_id
end

function Bus:cancel(job_id)
    local job = self._jobs[job_id]
    if not job then return false end
    self._jobs[job_id] = nil
    self._in_flight = math.max(0, self._in_flight - 1)
    if self:isRunning() then
        local epoch = self._epoch
        self._cancelled_acks[job_id] = true
        local ok, _, tore_down = self:_send({kind = "cancel", job_id = job_id, gen = job.gen})
        if not ok then
            if not tore_down and self._epoch == epoch then
                self:_teardown("WORKER_RESTARTED", "取消控制送出失敗，已重設工作程序", true, true)
            end
            return true
        end
        self:_schedulePoll(false)
    end
    if not self:_needsPoll() then self:_stopTimer() end
    return true
end

function Bus:cancelLane(lane)
    local removed_ids = {}
    for id, job in pairs(self._jobs) do
        if job.lane == lane then
            self._jobs[id] = nil
            self._in_flight = math.max(0, self._in_flight - 1)
            removed_ids[#removed_ids + 1] = id
        end
    end
    if self:isRunning() and #removed_ids > 0 then
        local epoch = self._epoch
        for i = 1, #removed_ids do self._cancelled_acks[removed_ids[i]] = true end
        local ok, _, tore_down = self:_sendCtl("cancel_lane", {lane = lane})
        if not ok then
            if not tore_down and self._epoch == epoch then
                self:_teardown("WORKER_RESTARTED", "取消通道控制送出失敗，已重設工作程序", true, true)
            end
            return #removed_ids
        end
        self:_schedulePoll(false)
    end
    if not self:_needsPoll() then self:_stopTimer() end
    return #removed_ids
end

-- Canonical fingerprint of every field that affects Jar:header() matching.
function Bus.cookieSignature(jar)
    local parts = {}
    for _, c in ipairs(type(jar) == "table" and jar or {}) do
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

-- Refresh cookies for the SAME generation without clearing Retry-After or resetting the pool.
function Bus:updateCookies(cookies)
    self._config = self._config or {}
    self._config.cookies = cookies or {}
    self._synced_sig = Bus.cookieSignature(self._config.cookies)
    if self:isRunning() then
        local epoch = self._epoch
        local ok, err, tore_down = self:_sendCtl("configure", self:_buildConfigPayload())
        if not ok then
            if not tore_down and self._epoch == epoch then
                self:_teardown("WORKER_RESTARTED", "更新會話 Cookie 失敗", true, true)
            end
            return nil, err
        end
    end
    return true
end

-- Bring the worker session in line with the foreground session: another account or foreground
-- generation resets it (strictly advancing the worker generation so queued jobs are always fenced,
-- even if the foreground generation reused the same number); new cookies of the same session are
-- pushed without a reset; an unchanged session costs nothing.
function Bus:ensureSession(account_key, fg_gen, cookies)
    fg_gen = tonumber(fg_gen) or 0
    local sig = Bus.cookieSignature(cookies)
    if not self._session_synced or self._synced_account ~= account_key or self._synced_fg_gen ~= fg_gen then
        -- Publish synchronization state BEFORE onSessionChanged fires re-entrant callbacks.
        self._session_synced = true
        self._synced_account = account_key
        self._synced_fg_gen = fg_gen
        self._synced_sig = sig
        self:onSessionChanged(math.max(fg_gen, self._session_gen + 1), cookies or {}, true)
    elseif self._synced_sig ~= sig then
        self:updateCookies(cookies or {})
    end
    return sig
end

function Bus:onSessionChanged(new_gen, cookies, keep_sync_meta)
    if not keep_sync_meta then
        -- Direct reset invalidates ensureSession identity so a subsequent ensureSession re-syncs.
        self._session_synced = false
        self._synced_account = nil
        self._synced_fg_gen = nil
        self._synced_sig = Bus.cookieSignature(cookies)
    end
    local target_gen = tonumber(new_gen)
    if not target_gen or target_gen <= self._session_gen then
        target_gen = self._session_gen + 1
    end
    self._session_gen = target_gen
    self._config = self._config or {}
    self._config.cookies = cookies
    -- Scope learned Retry-After strictly to the session that received it.
    self._retry_until = nil
    self._retry_until_gen = nil

    local stale_callbacks = {}
    for id, job in pairs(self._jobs) do
        if job.gen ~= self._session_gen then
            self._jobs[id] = nil
            self._in_flight = math.max(0, self._in_flight - 1)
            self._cancelled_acks[id] = true
            if job.on_done then stale_callbacks[#stale_callbacks + 1] = {fn = job.on_done, err = {code = "ACCOUNT_CHANGED", message = "帳號已切換", retryable = false}} end
        end
    end

    if self:isRunning() then
        local epoch = self._epoch
        local ok, _, tore_down = self:_sendCtl("reset_session", {cookies = cookies})
        if not ok and not tore_down and self._epoch == epoch then
            local extra = self:_teardownDetached("ACCOUNT_CHANGED", "帳號已切換，背景工作程序已重設", false, true)
            for i = 1, #extra do stale_callbacks[#stale_callbacks + 1] = extra[i] end
        end
    end

    if self:_needsPoll() then self:_schedulePoll(false) else self:_stopTimer() end
    self:_invokeCallbacks(stale_callbacks)
end

function Bus:onSuspend()
    self._suspended = true
    self:_stopTimer()
    local callbacks = {}
    if self:isRunning() then
        local epoch = self._epoch
        local ok, _, tore_down = self:_sendCtl("suspend", {})
        if tore_down or self._epoch ~= epoch then
            -- Original epoch was already torn down (or replaced inside its teardown callback); do not touch replacement state!
            return
        end
        if not ok or (self._writer and self._writer:hasPending()) then
            -- Read finished results first (they keep e.g. a cover Retry-After deadline).
            callbacks = self:_drainAndTeardown(epoch, "SUSPENDED", "裝置進入休眠，已暫停操作", true, true)
            self:_invokeCallbacks(callbacks)
            return
        end
    end
    local pending = self._jobs
    self._jobs = {}
    self._in_flight = 0
    local err = {code = "SUSPENDED", message = "裝置進入休眠，已暫停操作", retryable = true}
    for id, job in pairs(pending) do
        self._cancelled_acks[id] = true
        if job.on_done then callbacks[#callbacks + 1] = {fn = job.on_done, err = err} end
    end
    self:_invokeCallbacks(callbacks)
end

function Bus:onResume()
    self._suspended = false
    self:_reapZombies()
    if self:isRunning() and self:_needsPoll() then
        self:_schedulePoll(true)
    end
end

function Bus:onNetworkDisconnecting()
    self._network_down = true
    if self:isRunning() then
        local epoch = self._epoch
        local ok, _, tore_down = self:_sendCtl("network_down", {})
        if (not ok or (self._writer and self._writer:hasPending())) and not tore_down and self._epoch == epoch then
            self:_invokeCallbacks(self:_drainAndTeardown(epoch, "NETWORK_OFFLINE", "網路已斷線", true, true))
        end
    end
end

function Bus:onNetworkDisconnected()
    self._network_down = true
    if self:isRunning() then
        local epoch = self._epoch
        local ok, _, tore_down = self:_sendCtl("network_down", {})
        if (not ok or (self._writer and self._writer:hasPending())) and not tore_down and self._epoch == epoch then
            self:_invokeCallbacks(self:_drainAndTeardown(epoch, "NETWORK_OFFLINE", "網路已斷線", true, true))
        end
    end
end

function Bus:onNetworkConnected()
    self._network_down = false
end

function Bus:isNetworkDown() return self._network_down == true end

-- A reconnect can be broadcast while no plugin host exists (e.g. a document is opening). A new
-- host calls this with KOReader's current state: a stale "offline" is cleared only when
-- is_connected() confirms the connection. Returns true when it was cleared.
function Bus:reconcileNetwork(is_connected)
    if not self._network_down or self._suspended then return false end
    local ok, connected = pcall(is_connected)
    if not (ok and connected) then return false end
    self:onNetworkConnected()
    return true
end

function Bus:shutdown()
    -- Nested shutdown is a strict no-op so outer _shutting_down cannot be cleared prematurely.
    if self._shutting_down then return end
    self._shutting_down = true
    self._shutdown_seq = self._shutdown_seq + 1
    if self:isRunning() then
        pcall(self._sendCtl, self, "shutdown", {})
    end
    local callbacks = self:_teardownDetached("CANCELLED", "工作程序已關閉", false, true, true)
    self:_invokeCallbacks(callbacks)
    self._shutting_down = false
end

-- Settle one decoded frame into bus state WITHOUT invoking user callbacks yet.
-- Appends deferred callback items into `out_cbs`; returns `saw_bye` boolean.
function Bus:_settleFrame(msg, poll_epoch, out_cbs)
    Telemetry.count("ipc_frames_rx")
    if msg.kind == "hello" then
        self._last_hello = msg.payload
        return false
    end
    if msg.kind == "bye" then
        -- Require exact worker epoch match on bye.
        return msg.epoch == poll_epoch
    end
    if msg.epoch ~= nil and msg.epoch ~= poll_epoch then
        if msg.kind == "res" then self:_unlinkOwnedStagedPayload(msg.payload) end
        return false
    end

    -- Retain the anonymous cover rate limit from any result, including cancelled acks.
    if msg.kind == "res" and type(msg.payload) == "table" and not msg.payload.ok
        and type(msg.payload.error) == "table" and tonumber(msg.payload.error.cover_retry_until) then
        self._cover_retry_until = math.max(self._cover_retry_until, tonumber(msg.payload.error.cover_retry_until))
    end

    -- Retain matching-generation server Retry-After BEFORE discarding cancelled acks.
    if msg.kind == "res" and msg.gen == self._session_gen
        and type(msg.payload) == "table" and not msg.payload.ok
        and type(msg.payload.error) == "table" and tonumber(msg.payload.error.retry_until) then
        local ru = tonumber(msg.payload.error.retry_until)
        if self._retry_until_gen ~= self._session_gen or ru > (self._retry_until or 0) then
            self._retry_until = ru
            self._retry_until_gen = self._session_gen
        end
    end

    -- Settle cancelled-job acks BEFORE generation fence so generation rollovers never leak acks!
    if msg.kind == "res" and msg.job_id and self._cancelled_acks[msg.job_id] then
        self._cancelled_acks[msg.job_id] = nil
        self:_unlinkOwnedStagedPayload(msg.payload)
        return false
    end

    if msg.gen ~= self._session_gen then
        if msg.kind == "res" then self:_unlinkOwnedStagedPayload(msg.payload) end
        return false
    end

    local job = msg.job_id and self._jobs[msg.job_id]
    if not job then
        if msg.kind == "res" then self:_unlinkOwnedStagedPayload(msg.payload) end
        return false
    end

    if msg.kind == "prog" then
        if job.on_progress then
            out_cbs[#out_cbs + 1] = {
                fn = job.on_progress,
                value = msg.payload,
                gen = msg.gen,
                shutdown_seq = self._shutdown_seq,
                check_gen = true,
                is_progress = true,
            }
        end
        return false
    end
    if msg.kind == "res" then
        self._jobs[msg.job_id] = nil
        self._in_flight = math.max(0, self._in_flight - 1)
        local p = msg.payload or {}
        if job.on_done then
            if p.ok then
                self:_markDeliveredStaged(p)
                out_cbs[#out_cbs + 1] = {
                    fn = job.on_done,
                    value = p.value,
                    err = nil,
                    gen = msg.gen,
                    shutdown_seq = self._shutdown_seq,
                    raw_payload = p,
                    check_gen = true,
                }
            else
                out_cbs[#out_cbs + 1] = {
                    fn = job.on_done,
                    value = nil,
                    err = p.error or {code = "WORKER_FAILED", message = "背景操作失敗", retryable = false},
                    gen = msg.gen,
                    shutdown_seq = self._shutdown_seq,
                    check_gen = true,
                }
            end
        else
            self:_unlinkOwnedStagedPayload(p)
        end
    end
    return false
end

-- Drain readable inbound frames from _read_fd without invoking callbacks yet.
-- Retries EINTR transparently; when drain_all == true (teardown drain), reads all
-- available non-blocking pipe bytes without an artificial read-count cap until EAGAIN/EOF/bye.
function Bus:_readAvailableFrames(poll_epoch, out_cbs, drain_all)
    local received_any = false
    local reads = 0
    while drain_all or reads < 32 do
        if not self:isRunning() or self._epoch ~= poll_epoch then break end
        local chunk, rerr = PosixIpc.readNonBlocking(self._read_fd, 16384)
        if chunk == "" then
            return received_any, "eof", false
        elseif chunk == nil then
            if rerr == "EAGAIN" then
                break
            elseif rerr ~= "EINTR" then
                return received_any, "read_err", true
            end
        else
            reads = reads + 1
            local frames, perr = self._reader:push(chunk)
            if not frames then
                return received_any, "protocol_err:" .. tostring(perr and perr.code), true
            end
            if #frames > 0 then received_any = true end
            for i = 1, #frames do
                local saw_bye = self:_settleFrame(frames[i], poll_epoch, out_cbs)
                if saw_bye then
                    return received_any, "bye", false
                end
            end
        end
    end
    return received_any, nil, false
end

function Bus:_drainAndTeardown(expected_epoch, fail_code, fail_msg, retryable, kill_child)
    local out_cbs = {}
    if self:isRunning() and self._epoch == expected_epoch then
        self:_readAvailableFrames(expected_epoch, out_cbs, true)
        local td_cbs = self:_teardownDetached(fail_code, fail_msg, retryable, kill_child)
        for i = 1, #td_cbs do out_cbs[#out_cbs + 1] = td_cbs[i] end
    end
    return out_cbs
end

-- Read inbound terminal frames FIRST, settle the entire batch, flush outbound writes,
-- tear down cleanly if EOF/bye/error occurred, and ONLY THEN invoke deferred callbacks!
function Bus:_pollOnce()
    Telemetry.count("ipc_polls")
    self:_reapZombies()
    if not self:isRunning() then
        self:_stopTimer()
        return false
    end

    local poll_epoch = self._epoch
    local deferred_cbs = {}

    -- 1. Drain readable frames BEFORE flushing writes so an unread result before exit/EPIPE is NEVER lost!
    local received_any, disconnect, kill_child = self:_readAvailableFrames(poll_epoch, deferred_cbs, false)

    -- 2. If still connected, flush any pending outbound writes.
    if not disconnect and self:isRunning() and self._epoch == poll_epoch and self._writer:hasPending() then
        local fres = self._writer:flush(function(slice)
            return PosixIpc.writeNonBlocking(self._write_fd, slice)
        end)
        if not fres then
            -- Drain completely (retrying EINTR, full drain budget) before declaring teardown!
            self:_readAvailableFrames(poll_epoch, deferred_cbs, true)
            disconnect = "write_err"
            kill_child = true
        end
    end

    -- 3. Settle teardown BEFORE invoking any callbacks so re-entrant submits see clean state.
    if disconnect and self._epoch == poll_epoch then
        local msg = disconnect == "bye" and "背景工作程序已回收" or "背景工作程序連線中斷，請重試"
        local td_cbs = self:_teardownDetached("WORKER_RESTARTED", msg, true, kill_child)
        for i = 1, #td_cbs do deferred_cbs[#deferred_cbs + 1] = td_cbs[i] end
    end

    -- 4. Update adaptive timer state before running callbacks.
    if self:isRunning() and self._epoch == poll_epoch then
        if self:_needsPoll() then
            self._poll_step = received_any and 1 or (self._poll_step + 1)
            self:_schedulePoll(false)
        else
            self:_stopTimer()
        end
    end

    -- 5. Invoke all settled callbacks safely (rechecking session generation & shutdown state at delivery).
    self:_invokeCallbacks(deferred_cbs)
    return received_any
end

return Bus
