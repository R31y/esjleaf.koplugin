-- Standalone clean-exec persistent LuaJIT worker for ESJReader.
-- Launched via: luajit <plugin_root>/esjzone/worker/entry.lua <plugin_root> <koreader_root> <staging_dir> <idle_s> <rss_kb> <cover_slots>
-- Communicates exclusively on FD 3 (parent->worker) and FD 4 (worker->parent) using
-- 64 KiB length-prefixed JSON frames. Never opens SDL, UIManager, framebuffer, or writable SQLite.
local plugin_root = assert(arg[1], "plugin_root required")
local koreader_root = arg[2] or ""
local staging_dir = arg[3] or "/tmp"
local idle_timeout_s = tonumber(arg[4]) or 60
local rss_recycle_kb = tonumber(arg[5]) or (48 * 1024)
local max_cover_slots = math.max(1, math.min(tonumber(arg[6]) or 2, 4))

if koreader_root ~= "" then
    package.path = koreader_root .. "/?.lua;" .. koreader_root .. "/common/?.lua;" .. koreader_root .. "/common/?/init.lua;" .. package.path
    package.cpath = koreader_root .. "/common/?.so;" .. koreader_root .. "/libs/?.so;" .. package.cpath
    pcall(require, "setupkoenv")
end
package.path = plugin_root .. "/?.lua;" .. package.path

local bit = require("bit")
local PosixIpc = require("esjzone.worker.posix_ipc")
local Protocol = require("esjzone.worker.protocol")
local Http = require("esjzone.infra.http")
local Http11 = require("esjzone.infra.http11")
local Jar = require("esjzone.infra.cookiejar")
local Hash = require("esjzone.infra.hash")
local Telemetry = require("esjzone.infra.telemetry")

local FD_IN = 3
local FD_OUT = 4
local MAX_PENDING_JOBS = 32

PosixIpc.ignoreSigpipe()
if not PosixIpc.setNonBlocking(FD_IN) or not PosixIpc.setNonBlocking(FD_OUT) then
    os.exit(125)
end

local function clock_now()
    return Telemetry.monotonicNow() or Telemetry.now()
end

local function bool_opt(val, default)
    if val == nil then return default end
    return val == true
end

local reader = Protocol.newReader(Protocol.MAX_FRAME_BYTES)
local writer = Protocol.newWriter(Protocol.MAX_WORKER_TX_BYTES)

local worker_epoch = 0
local current_gen = 0
local pool = Http11.newPool{idle_ttl = 30, max_idle = max_cover_slots + 2, clock = clock_now}
local auth_jar = Jar.new()
local auth_origin = "https://www.esjzone.cc"
local auth_test_mode = false
local auth_cafile = nil
local auth_keep_alive = true
-- Anonymous cover lookups share one site rate limit (HTTP 429 Retry-After) across jobs.
local cover_pacing = {retry_until = 0}
local auth_allow_gzip = false
local auth_min_interval = 1.05
local auth_last_request = nil
local auth_retry_until = nil

-- Priority queues, active coroutine tasks, and retained terminal results awaiting TX space.
local LANE_PRIORITY = {interactive = 1, cover = 2, sync = 3, background = 4}
local pending_queue = {}
local active_tasks = {}
local active_count = 0
local pending_results = {}
local pr_head, pr_tail = 1, 0
local auth_lane_busy = false
local cover_lane_active = 0
local bg_lane_active = 0
local last_activity = clock_now()
local shutdown_requested = false
local shutdown_reason = nil
local stage_seq = 0
local wake_reasons = {zero = 0, timeout = 0, ipc = 0, task_fd = 0}

local function drain_pending_results()
    while pr_head <= pr_tail do
        local msg = pending_results[pr_head]
        local ok, err = writer:enqueue(msg)
        if ok then
            pending_results[pr_head] = nil
            pr_head = pr_head + 1
        elseif err and err.code == "IPC_BACKPRESSURE" then
            return true
        else
            -- Unencodable/oversized even after fallback: break IPC cleanly so parent sees EOF.
            shutdown_requested = true
            shutdown_reason = err and err.code or "ipc_encode_fatal"
            return false
        end
    end
    pending_results = {}
    pr_head, pr_tail = 1, 0
    return true
end

local function queue_frame(msg)
    msg.v = Protocol.VERSION
    msg.epoch = worker_epoch
    if pr_head <= pr_tail then
        pr_tail = pr_tail + 1
        pending_results[pr_tail] = msg
        return drain_pending_results()
    end
    local ok, err = writer:enqueue(msg)
    if ok then return true end
    if err and err.code == "IPC_BACKPRESSURE" then
        pr_tail = pr_tail + 1
        pending_results[pr_tail] = msg
        return true
    end
    return nil, err
end

local function flush_writer()
    drain_pending_results()
    if shutdown_requested then return false end
    if not writer:hasPending() then return true end
    local res, err = writer:flush(function(slice)
        return PosixIpc.writeNonBlocking(FD_OUT, slice)
    end)
    if not res then
        shutdown_requested = true
        shutdown_reason = err and err.code or "ipc_write_failed"
        return false
    end
    drain_pending_results()
    return not shutdown_requested
end

local function safe_stage_path(job_id)
    stage_seq = stage_seq + 1
    local clean_id = tostring(job_id):gsub("[^%w_-]", "_")
    return string.format("%s/esj-stage-%d-%d-%s.part", staging_dir, PosixIpc.getpid(), stage_seq, clean_id)
end

local function write_staged(job_id, bytes)
    local staged = safe_stage_path(job_id)
    local ok, err = PosixIpc.writeExclusiveFile(staged, bytes)
    if not ok then
        return nil, {code = "DISK_FULL", message = "寫入暫存檔案失敗：" .. tostring(err), retryable = false}
    end
    return staged
end

local function build_http(payload, task)
    local origin = payload.origin or auth_origin
    local test_mode = bool_opt(payload.test_mode, auth_test_mode)
    local keep_alive = bool_opt(payload.keep_alive, auth_keep_alive)
    local allow_gzip = bool_opt(payload.allow_gzip, auth_allow_gzip)
    local anonymous = payload.anonymous == true
    local h = Http.new{
        origin = origin,
        test_mode = test_mode,
        jar = anonymous and Jar.new() or auth_jar,
        cafile = payload.cafile or auth_cafile,
        min_interval = tonumber(payload.min_interval) or auth_min_interval,
        max_bytes = tonumber(payload.max_bytes) or (4 * 1024 * 1024),
        keep_alive = keep_alive,
        allow_gzip = allow_gzip,
        use_http11 = true, -- Always use cooperative transport + unified monotonic pacing clock.
        pool = pool,
        clock = clock_now,
        is_cancelled = function() return task.cancelled == true end,
        on_wait = function(sock, want_r, want_w, deadline)
            if task.cancelled then return nil, {code = "CANCELLED", message = "操作已取消", retryable = false} end
            local fd = sock and type(sock.getfd) == "function" and sock:getfd() or nil
            return coroutine.yield({
                fd = fd,
                want_r = want_r == true,
                want_w = want_w == true,
                wake_at = deadline,
            })
        end,
    }
    if not anonymous then
        h.last_request = auth_last_request
        h.retry_until = auth_retry_until
    end
    return h, anonymous
end

local function sync_back_auth_state(h, anonymous)
    if not anonymous then
        auth_last_request = h.last_request
        auth_retry_until = h.retry_until
    end
end

local function execute_job(task)
    local op = task.op
    local payload = task.payload or {}

    if op == "ping" then
        return {
            pong = true,
            pid = PosixIpc.getpid(),
            rss_kb = PosixIpc.readRssKb(),
            pool = pool:stats(),
            gen = current_gen,
            wake_reasons = {
                zero = wake_reasons.zero, timeout = wake_reasons.timeout,
                ipc = wake_reasons.ipc, task_fd = wake_reasons.task_fd,
            },
        }
    end

    if op == "http_request" then
        local h, anonymous = build_http(payload, task)
        local res, err = h:request{
            path = payload.path,
            method = payload.method or "GET",
            headers = payload.headers,
            body = payload.body,
            anonymous = anonymous,
        }
        sync_back_auth_state(h, anonymous)
        if not res then
            if not anonymous and auth_retry_until and type(err) == "table" and err.code == "RATE_LIMITED" then
                err.retry_until = auth_retry_until
            end
            return nil, err
        end
        local body = res.body or ""
        local out = {
            status = res.status,
            headers = res.headers,
            final_path = res.final_path,
            reused = res.reused == true,
            wire_bytes = res.wire_bytes,
            decoded_bytes = res.decoded_bytes,
            bytes = #body,
            body = body,
        }
        if not anonymous then
            out.cookies = h.jar:snapshot()
        end
        -- Check ACTUAL encoded IPC envelope size (accounting for JSON escaping, headers, cookies).
        local probe = {
            v = Protocol.VERSION,
            kind = "res",
            epoch = worker_epoch,
            job_id = task.job_id,
            gen = task.gen,
            payload = {ok = true, value = out},
        }
        local encoded_ok = Protocol.encodeFrame(probe)
        if not encoded_ok then
            -- Stage body exclusively on disk so the IPC envelope fits well under 64 KiB.
            local staged, se = write_staged(task.job_id, body)
            if not staged then return nil, se end
            out.body = nil
            out.body_path = staged
            out.body_sha256 = Hash.sha256(body)
        end
        return out
    end

    if op == "fetch_asset" then
        local h = build_http({
            origin = auth_origin,
            test_mode = auth_test_mode,
            cafile = payload.cafile or auth_cafile,
            keep_alive = bool_opt(payload.keep_alive, auth_keep_alive),
            allow_gzip = false,
            anonymous = true,
            max_bytes = payload.max_bytes or (8 * 1024 * 1024),
        }, task)
        local asset, err = h:fetchAsset(payload.url, {
            max_bytes = payload.max_bytes,
            allow_webp = payload.allow_webp == true,
        })
        if not asset then return nil, err end
        local staged, se = write_staged(task.job_id, asset.body)
        if not staged then return nil, se end
        return {
            path = staged,
            mime = asset.mime,
            bytes = #asset.body,
            sha256 = Hash.sha256(asset.body),
        }
    end

    if op == "fetch_cover" then
        -- Image downloads are always anonymous; an unknown-URL detail lookup uses the account session
        -- when signed in, else no cookies at all. Either way it is a request to the site: it takes
        -- the auth slot and shares the pacing of the other site requests.
        local h = build_http({
            origin = auth_origin,
            test_mode = auth_test_mode,
            cafile = payload.cafile or auth_cafile,
            keep_alive = bool_opt(payload.keep_alive, auth_keep_alive),
            allow_gzip = bool_opt(payload.allow_gzip, auth_allow_gzip),
            anonymous = true,
            max_bytes = 4 * 1024 * 1024,
        }, task)
        local lookup
        if task.uses_auth then
            lookup = build_http({
                origin = auth_origin, test_mode = auth_test_mode, cafile = payload.cafile or auth_cafile,
                keep_alive = bool_opt(payload.keep_alive, auth_keep_alive),
                allow_gzip = bool_opt(payload.allow_gzip, auth_allow_gzip),
                anonymous = #auth_jar.cookies == 0, max_bytes = 4 * 1024 * 1024,
            }, task)
            lookup.last_request, lookup.retry_until = auth_last_request, auth_retry_until
        end
        local receipt, rerr = require("esjzone.worker.cover_job").run(h, payload, function(bytes)
            return write_staged(task.job_id, bytes)
        end, cover_pacing, nil, lookup)
        if lookup then
            sync_back_auth_state(lookup, false)
            if not receipt and auth_retry_until and type(rerr) == "table" and rerr.code == "RATE_LIMITED" then
                rerr.retry_until = auth_retry_until
            end
        end
        return receipt, rerr
    end

    if op == "fetch_chapter" then
        -- Authenticated chapter fetch on the background lane (serialized on auth_lane_busy);
        -- illustrations fetch anonymously without touching account cookies.
        local auth_h = build_http({
            origin = payload.origin or auth_origin,
            test_mode = bool_opt(payload.test_mode, auth_test_mode),
            cafile = payload.cafile or auth_cafile,
            keep_alive = bool_opt(payload.keep_alive, auth_keep_alive),
            allow_gzip = bool_opt(payload.allow_gzip, auth_allow_gzip),
            anonymous = false,
            max_bytes = 4 * 1024 * 1024,
        }, task)
        local anon_h = build_http({
            origin = payload.origin or auth_origin,
            test_mode = bool_opt(payload.test_mode, auth_test_mode),
            cafile = payload.cafile or auth_cafile,
            keep_alive = bool_opt(payload.keep_alive, auth_keep_alive),
            allow_gzip = false,
            anonymous = true,
            max_bytes = 8 * 1024 * 1024,
        }, task)
        local out, err = require("esjzone.worker.chapter_job").run(auth_h, anon_h, payload, function(bytes)
            return write_staged(task.job_id, bytes)
        end)
        sync_back_auth_state(auth_h, false)
        if not out then
            if auth_retry_until and type(err) == "table" and err.code == "RATE_LIMITED" then
                err.retry_until = auth_retry_until
            end
            return nil, err
        end
        return out
    end

    return nil, {code = "UNKNOWN_OP", message = "不支援的 worker 操作：" .. tostring(op), retryable = false}
end

-- Serialize authentication by CREDENTIAL USE (not just priority label) so no two
-- authenticated requests can ever race auth_jar or pacing state.
local function needs_auth_slot(spec)
    if spec.op == "fetch_cover" then
        -- A detail lookup (unknown URL) goes to the site; a known URL is a third-party image host.
        return type(spec.payload) == "table" and spec.payload.url == nil
    end
    return (spec.op == "http_request" or spec.op == "fetch_chapter")
        and (spec.payload == nil or spec.payload.anonymous ~= true)
end

local function can_start_spec(spec)
    if needs_auth_slot(spec) and auth_lane_busy then return false end
    if spec.lane == "cover" then return cover_lane_active < max_cover_slots end
    if spec.lane == "background" then return bg_lane_active < 1 end
    return true
end

local function acquire_slots(task)
    if task.uses_auth then auth_lane_busy = true end
    if task.lane == "cover" then cover_lane_active = cover_lane_active + 1
    elseif task.lane == "background" then bg_lane_active = bg_lane_active + 1 end
end

local function release_slots(task)
    if task.uses_auth then auth_lane_busy = false end
    if task.lane == "cover" then cover_lane_active = math.max(0, cover_lane_active - 1)
    elseif task.lane == "background" then bg_lane_active = math.max(0, bg_lane_active - 1) end
end

local function deliver_terminal(job_id, gen, ok_flag, value_or_err)
    local msg = {
        kind = "res",
        job_id = job_id,
        gen = gen,
        payload = ok_flag and {ok = true, value = value_or_err} or {ok = false, error = value_or_err},
    }
    local queued, err = queue_frame(msg)
    if queued then return true end
    -- Clean up any staged file attached to an undeliverable response before emitting compact error.
    if ok_flag and type(value_or_err) == "table" then
        if type(value_or_err.body_path) == "string" then os.remove(value_or_err.body_path) end
        if type(value_or_err.path) == "string" then os.remove(value_or_err.path) end
        if type(value_or_err.xhtml_path) == "string" then os.remove(value_or_err.xhtml_path) end
        if type(value_or_err.staged_paths) == "table" then
            for _, sp in ipairs(value_or_err.staged_paths) do
                if type(sp) == "string" then os.remove(sp) end
            end
        end
    end
    local compact_err = {
        kind = "res",
        job_id = job_id,
        gen = gen,
        payload = {ok = false, error = {code = err and err.code or "IPC_FRAME_TOO_LARGE", message = "回應超過 IPC 上限", retryable = false}},
    }
    local q2 = queue_frame(compact_err)
    if not q2 then
        -- Even compact error cannot be queued: explicitly break channel so parent detects failure.
        shutdown_requested = true
        shutdown_reason = "ipc_delivery_failed"
        return false
    end
    return true
end

local function step_task(task, resume_ok, resume_err)
    local ok, yielded, err_res = coroutine.resume(task.co, resume_ok, resume_err)
    if not ok then
        release_slots(task)
        if active_tasks[task.job_id] then active_tasks[task.job_id] = nil; active_count = math.max(0, active_count - 1) end
        deliver_terminal(task.job_id, task.gen, false, {code = "WORKER_FAILED", message = tostring(yielded), retryable = false})
        last_activity = clock_now()
        return
    end
    if coroutine.status(task.co) == "dead" then
        release_slots(task)
        if active_tasks[task.job_id] then active_tasks[task.job_id] = nil; active_count = math.max(0, active_count - 1) end
        if yielded ~= nil then
            deliver_terminal(task.job_id, task.gen, true, yielded)
        else
            deliver_terminal(task.job_id, task.gen, false, err_res or {code = "WORKER_FAILED", message = "操作失敗", retryable = false})
        end
        last_activity = clock_now()
        return
    end
    if type(yielded) == "table" then
        task.wait_fd = yielded.fd
        task.wait_r = yielded.want_r == true
        task.wait_w = yielded.want_w == true
        task.wake_at = yielded.wake_at
    else
        task.wait_fd = nil
        task.wait_r = false
        task.wait_w = false
        task.wake_at = clock_now()
    end
end

local function dispatch_queued()
    if #pending_queue == 0 then return end
    table.sort(pending_queue, function(a, b)
        local pa = LANE_PRIORITY[a.lane] or 9
        local pb = LANE_PRIORITY[b.lane] or 9
        if pa ~= pb then return pa < pb end
        return a.seq < b.seq
    end)
    local i = 1
    while i <= #pending_queue do
        local spec = pending_queue[i]
        if can_start_spec(spec) then
            table.remove(pending_queue, i)
            local task = {
                job_id = spec.job_id,
                op = spec.op,
                lane = spec.lane,
                uses_auth = needs_auth_slot(spec),
                gen = spec.gen,
                payload = spec.payload,
                cancelled = false,
            }
            acquire_slots(task)
            task.co = coroutine.create(function() return execute_job(task) end)
            active_tasks[task.job_id] = task
            active_count = active_count + 1
            step_task(task, true)
        else
            i = i + 1
        end
    end
end

local function cancel_job_id(job_id, reason_code)
    for i = #pending_queue, 1, -1 do
        if pending_queue[i].job_id == job_id then
            local removed = table.remove(pending_queue, i)
            deliver_terminal(removed.job_id, removed.gen, false, {code = reason_code or "CANCELLED", message = "操作已取消", retryable = false, lifecycle = true})
            return
        end
    end
    local task = active_tasks[job_id]
    if task then
        task.cancelled = true
        step_task(task, nil, {code = reason_code or "CANCELLED", message = "操作已取消", retryable = false, lifecycle = true})
    end
end

local function cancel_all(predicate, reason_code)
    for i = #pending_queue, 1, -1 do
        local spec = pending_queue[i]
        if not predicate or predicate(spec) then
            table.remove(pending_queue, i)
            deliver_terminal(spec.job_id, spec.gen, false, {code = reason_code or "CANCELLED", message = "操作已取消", retryable = false, lifecycle = true})
        end
    end
    local to_cancel = {}
    for id, task in pairs(active_tasks) do
        if not predicate or predicate(task) then to_cancel[#to_cancel + 1] = id end
    end
    for _, id in ipairs(to_cancel) do
        local task = active_tasks[id]
        if task then
            task.cancelled = true
            step_task(task, nil, {code = reason_code or "CANCELLED", message = "操作已取消", retryable = false, lifecycle = true})
        end
    end
end

local req_seq = 0
local function handle_message(msg)
    last_activity = clock_now()
    if msg.kind == "ctl" then
        local op = msg.op
        local p = msg.payload or {}
        if op == "configure" then
            if msg.epoch ~= nil then worker_epoch = msg.epoch end
            if p.origin then auth_origin = p.origin end
            if p.test_mode ~= nil then auth_test_mode = p.test_mode == true end
            if p.cafile ~= nil then auth_cafile = p.cafile end
            if p.keep_alive ~= nil then auth_keep_alive = p.keep_alive == true end
            if p.allow_gzip ~= nil then auth_allow_gzip = p.allow_gzip == true end
            if p.min_interval ~= nil then auth_min_interval = tonumber(p.min_interval) or 1.05 end
            if p.retry_until ~= nil then
                local ru = tonumber(p.retry_until)
                if ru and ru > (auth_retry_until or 0) then auth_retry_until = ru end
            end
            if p.cover_retry_until ~= nil then
                local cu = tonumber(p.cover_retry_until)
                if cu and cu > (cover_pacing.retry_until or 0) then cover_pacing.retry_until = cu end
            end
            -- Install a fresh Jar instead of mutating in place so an in-flight request's
            -- Client:_expire() can never wipe cookies pushed by a newer same-gen renewal.
            if p.cookies then auth_jar = Jar.new(p.cookies) end
            if msg.gen ~= nil then current_gen = msg.gen end
        elseif op == "reset_session" then
            local new_gen = msg.gen or (current_gen + 1)
            current_gen = new_gen
            pool:closeLane("auth")
            auth_jar = Jar.new(p.cookies)
            auth_retry_until = nil
            cancel_all(function(item) return item.gen ~= new_gen end, "ACCOUNT_CHANGED")
        elseif op == "suspend" or op == "network_down" then
            cancel_all(nil, op == "suspend" and "SUSPENDED" or "NETWORK_OFFLINE")
            pool:closeAll()
        elseif op == "cancel_lane" then
            local target_lane = p.lane
            if target_lane then
                cancel_all(function(item) return item.lane == target_lane end, "CANCELLED")
            end
        elseif op == "shutdown" then
            cancel_all(nil, "CANCELLED")
            pool:closeAll()
            shutdown_requested = true
            shutdown_reason = "requested"
        end
    elseif msg.kind == "cancel" then
        if msg.job_id then cancel_job_id(msg.job_id, "CANCELLED") end
    elseif msg.kind == "req" then
        -- Require EXACT generation match so no request can execute under mismatched credentials.
        if msg.gen == nil or msg.gen ~= current_gen then
            deliver_terminal(msg.job_id, msg.gen, false, {code = "ACCOUNT_CHANGED", message = "帳號已切換", retryable = false})
            return
        end
        if (#pending_queue + active_count) >= MAX_PENDING_JOBS then
            deliver_terminal(msg.job_id, msg.gen, false, {code = "IPC_BACKPRESSURE", message = "背景佇列已滿，請稍候", retryable = true})
            return
        end
        req_seq = req_seq + 1
        local p = msg.payload or {}
        pending_queue[#pending_queue + 1] = {
            seq = req_seq,
            job_id = msg.job_id,
            op = msg.op,
            lane = p.lane or "interactive",
            gen = msg.gen,
            payload = p,
        }
        dispatch_queued()
    end
end

local function has_any_work()
    return #pending_queue > 0 or next(active_tasks) ~= nil or pr_head <= pr_tail
end

queue_frame({
    kind = "hello",
    payload = {pid = PosixIpc.getpid(), rss_kb = PosixIpc.readRssKb()},
})
flush_writer()

while not shutdown_requested do
    dispatch_queued()
    flush_writer()
    if shutdown_requested then break end

    local now = clock_now()
    pool:evictExpired(now)

    if not has_any_work() and not writer:hasPending() then
        local rss = PosixIpc.readRssKb()
        if rss and rss > rss_recycle_kb then
            queue_frame({kind = "bye", payload = {reason = "rss_recycle", rss_kb = rss}})
            flush_writer()
            break
        end
        if now - last_activity >= idle_timeout_s then
            queue_frame({kind = "bye", payload = {reason = "idle"}})
            flush_writer()
            break
        end
    end

    local poll_list = {
        {fd = FD_IN, events = PosixIpc.POLLIN},
    }
    local out_idx
    if writer:hasPending() or pr_head <= pr_tail then
        out_idx = #poll_list + 1
        poll_list[out_idx] = {fd = FD_OUT, events = PosixIpc.POLLOUT}
    end

    local task_poll_map = {}
    local min_wake_ms = has_any_work() and 1000 or math.max(50, math.floor((idle_timeout_s - (now - last_activity)) * 1000))
    for _, task in pairs(active_tasks) do
        if task.wake_at then
            local rem_ms = math.ceil((task.wake_at - now) * 1000)
            if rem_ms <= 0 then min_wake_ms = 0
            elseif rem_ms < min_wake_ms then min_wake_ms = rem_ms end
        end
        if task.wait_fd and task.wait_fd >= 0 then
            local ev = 0
            if task.wait_r then ev = bit.bor(ev, PosixIpc.POLLIN) end
            if task.wait_w then ev = bit.bor(ev, PosixIpc.POLLOUT) end
            if ev ~= 0 then
                local idx = #poll_list + 1
                poll_list[idx] = {fd = task.wait_fd, events = ev}
                task_poll_map[idx] = task
            end
        end
    end

    local rc = PosixIpc.poll(poll_list, math.min(min_wake_ms, 5000))
    if not rc then break end

    local in_rev = poll_list[1].revents
    if min_wake_ms == 0 then
        wake_reasons.zero = wake_reasons.zero + 1
    elseif rc == 0 then
        wake_reasons.timeout = wake_reasons.timeout + 1
    elseif in_rev ~= 0 or (out_idx and poll_list[out_idx].revents ~= 0) then
        wake_reasons.ipc = wake_reasons.ipc + 1
    else
        wake_reasons.task_fd = wake_reasons.task_fd + 1
    end

    if bit.band(in_rev, PosixIpc.POLLIN) ~= 0 then
        while true do
            local chunk, rerr = PosixIpc.readNonBlocking(FD_IN, 16384)
            if chunk == "" then
                shutdown_requested = true
                shutdown_reason = "parent_eof"
                break
            elseif chunk == nil then
                if rerr == "EAGAIN" or rerr == "EINTR" then break end
                shutdown_requested = true
                shutdown_reason = tostring(rerr)
                break
            else
                local frames, perr = reader:push(chunk)
                if not frames then
                    shutdown_requested = true
                    shutdown_reason = perr and perr.code or "ipc_protocol"
                    break
                end
                for i = 1, #frames do
                    handle_message(frames[i])
                    if shutdown_requested then break end
                end
            end
        end
    elseif bit.band(in_rev, bit.bor(PosixIpc.POLLHUP, PosixIpc.POLLERR)) ~= 0 then
        shutdown_requested = true
        shutdown_reason = "parent_hup"
    end
    if shutdown_requested then break end

    if out_idx and bit.band(poll_list[out_idx].revents, bit.bor(PosixIpc.POLLOUT, PosixIpc.POLLERR, PosixIpc.POLLHUP)) ~= 0 then
        flush_writer()
        if shutdown_requested then break end
    end

    local after_now = clock_now()
    local ready_tasks = {}
    local seen_ready = {}
    for idx, task in pairs(task_poll_map) do
        if poll_list[idx].revents ~= 0 and active_tasks[task.job_id] then
            seen_ready[task.job_id] = true
            ready_tasks[#ready_tasks + 1] = task
        end
    end
    for id, task in pairs(active_tasks) do
        if not seen_ready[id] and task.wake_at and after_now >= task.wake_at then
            ready_tasks[#ready_tasks + 1] = task
        end
    end
    for i = 1, #ready_tasks do
        local task = ready_tasks[i]
        if active_tasks[task.job_id] then
            step_task(task, true)
        end
    end
end

pool:closeAll()
if shutdown_reason == "requested" then
    queue_frame({kind = "bye", payload = {reason = "requested"}})
    flush_writer()
end
PosixIpc.close(FD_IN)
PosixIpc.close(FD_OUT)
