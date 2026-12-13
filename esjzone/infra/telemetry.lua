-- Local-only performance and resource diagnostics. Disabled by default; never transmits data.
local Telemetry = {}

local enabled = os.getenv("ESJ_BENCH") == "1"
local counters = {}
local timings = {}

local ok_time, ko_time = pcall(require, "ui/time")
local ok_socket, socket = pcall(require, "socket")
local ok_ffi, ffi = pcall(require, "ffi")

local ffi_monotonic
if ok_ffi and ffi and ffi.os == "Linux" then
    local ok_cdef = pcall(ffi.cdef, [[
        typedef long esj_time_t;
        struct esj_timespec { esj_time_t tv_sec; long tv_nsec; };
        int clock_gettime(int clk_id, struct esj_timespec *tp);
    ]])
    if ok_cdef then
        local ts = ffi.new("struct esj_timespec[1]")
        local CLOCK_MONOTONIC = 1
        local ok_call, rc = pcall(function() return ffi.C.clock_gettime(CLOCK_MONOTONIC, ts) end)
        if ok_call and rc == 0 then
            ffi_monotonic = function()
                if ffi.C.clock_gettime(CLOCK_MONOTONIC, ts) == 0 then
                    return tonumber(ts[0].tv_sec) + tonumber(ts[0].tv_nsec) * 1e-9
                end
                return nil
            end
        end
    end
end

function Telemetry.monotonicNow()
    if ok_time and ko_time and type(ko_time.monotonic) == "function" and type(ko_time.to_s) == "function" then
        return ko_time.to_s(ko_time.monotonic())
    end
    if ffi_monotonic then
        local t = ffi_monotonic()
        if t then return t end
    end
    return nil
end

function Telemetry.now()
    local m = Telemetry.monotonicNow()
    if m then return m end
    if ok_socket and socket and type(socket.gettime) == "function" then
        return socket.gettime()
    end
    return os.clock()
end

function Telemetry.enabled()
    return enabled
end

function Telemetry.setEnabled(flag)
    enabled = flag == true
end

function Telemetry.reset()
    counters = {}
    timings = {}
end

function Telemetry.count(metric, delta)
    if not enabled then return end
    counters[metric] = (counters[metric] or 0) + (delta or 1)
end

function Telemetry.observe(metric, ms)
    if not enabled or type(ms) ~= "number" then return end
    local slot = timings[metric]
    if not slot then
        slot = {count = 0, sum_ms = 0, min_ms = ms, max_ms = ms}
        timings[metric] = slot
    end
    slot.count = slot.count + 1
    slot.sum_ms = slot.sum_ms + ms
    if ms < slot.min_ms then slot.min_ms = ms end
    if ms > slot.max_ms then slot.max_ms = ms end
end

function Telemetry.span(metric, fn, ...)
    if not enabled then return fn(...) end
    local started = Telemetry.now()
    local results = {fn(...)}
    Telemetry.observe(metric, (Telemetry.now() - started) * 1000)
    return unpack(results)
end

local function read_proc_kb(path, field)
    local f = io.open(path, "rb")
    if not f then return nil end
    local text = f:read(65536)
    f:close()
    if not text then return nil end
    local value = text:match("\n" .. field .. ":%s*(%d+)%s*kB")
        or text:match("^" .. field .. ":%s*(%d+)%s*kB")
    return value and tonumber(value) or nil
end

function Telemetry.memorySnapshot()
    return {
        lua_kb = math.floor(collectgarbage("count") + 0.5),
        vm_rss_kb = read_proc_kb("/proc/self/status", "VmRSS"),
        vm_hwm_kb = read_proc_kb("/proc/self/status", "VmHWM"),
        pss_kb = read_proc_kb("/proc/self/smaps_rollup", "Pss"),
        private_dirty_kb = read_proc_kb("/proc/self/smaps_rollup", "Private_Dirty"),
    }
end

function Telemetry.snapshot()
    local c, t = {}, {}
    for k, v in pairs(counters) do c[k] = v end
    for k, v in pairs(timings) do
        t[k] = {
            count = v.count,
            sum_ms = v.sum_ms,
            avg_ms = v.count > 0 and (v.sum_ms / v.count) or 0,
            min_ms = v.min_ms,
            max_ms = v.max_ms,
        }
    end
    return {counters = c, timings = t, memory = Telemetry.memorySnapshot()}
end

return Telemetry
