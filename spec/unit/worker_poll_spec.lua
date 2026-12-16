local Protocol = require("esjzone.worker.protocol")

local function load_worker(name, modules)
    local chunk = assert(loadfile("esjzone/worker/" .. name .. ".lua"))
    return setfenv(chunk, setmetatable({
        arg = {"."},
        package = {path = package.path},
        require = function(key) return modules[key] or require(key) end,
    }, {__index = _G}))()
end

return function(t)
    t.test("Worker entry polls for 1 ms when a task has 0.5 ms left", function()
        local frame = assert(Protocol.encodeFrame{
            v = Protocol.VERSION, kind = "req", job_id = "j1", gen = 0, op = "http_request",
        })
        local task_timeout
        local ipc = {
            POLLIN = 1,
            ignoreSigpipe = function() end,
            setNonBlocking = function() return true end,
            getpid = function() return 1 end,
            readRssKb = function() return 1 end,
            writeNonBlocking = function(_, data) return #data end,
            readNonBlocking = function()
                if not frame then return nil, "EAGAIN" end
                local data = frame
                frame = nil
                return data
            end,
            poll = function(entries, timeout)
                if frame then
                    entries[1].revents = 1
                    return 1
                end
                task_timeout = timeout
                return nil
            end,
            close = function() end,
        }
        load_worker("entry", {
            ["esjzone.worker.posix_ipc"] = ipc,
            ["esjzone.infra.telemetry"] = {monotonicNow = function() return 10 end},
            ["esjzone.infra.http"] = {new = function(opts)
                return {request = function() opts.on_wait(nil, false, false, 10.0005) end}
            end},
        })
        t.eq(task_timeout, 1)
    end)

    t.test("Bus interactive submit advances a late background poll but preserves an earlier one", function()
        local now = 0
        local Bus = load_worker("bus", {
            ["esjzone.infra.telemetry"] = {now = function() return now end},
        })
        local function submit_during_backoff(elapsed)
            local timer, delay
            local bus = Bus.new{
                schedule = function(seconds, fn)
                    t.eq(timer, nil)
                    timer, delay = fn, seconds
                end,
                unschedule = function(fn)
                    t.eq(fn, timer)
                    timer = nil
                end,
            }
            bus._ensureStarted = function() return true end
            bus._send = function() return true end
            bus._poll_step = 2
            assert(bus:submit("ping", {}, {lane = "background"}))
            t.eq(delay, 1)
            local original = timer
            now = now + elapsed
            assert(bus:submit("ping", {}, {lane = "interactive"}))
            t.ok(timer)
            return delay, timer == original
        end
        local delay, kept = submit_during_backoff(0.25)
        t.eq(delay, 0.10)
        t.eq(kept, false)
        local _, kept_earlier = submit_during_backoff(0.95)
        t.eq(kept_earlier, true)
    end)
end
