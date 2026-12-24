-- Minimal POSIX/Linux FFI helpers for non-blocking pipe IPC, private exclusive staging,
-- and clean exec startup (ABI-safe across ARM armhf ILP32 and x86_64 LP64).
local bit = require("bit")
local ok_ffi, ffi = pcall(require, "ffi")

local PosixIpc = {}
local C, available = nil, false

if ok_ffi and ffi and ffi.os == "Linux" then
    pcall(require, "ffi/posix_h")
    -- Guard each supplemental cdef individually so an existing posix_h struct never blocks later typedefs.
    local defs = {
        "typedef int pid_t;",
        "typedef long ssize_t;",
        "typedef unsigned long nfds_t;",
        "typedef unsigned int mode_t;",
        "struct pollfd { int fd; short events; short revents; };",
        "int poll(struct pollfd *fds, nfds_t nfds, int timeout);",
        "ssize_t read(int fd, void *buf, size_t count);",
        "ssize_t write(int fd, const void *buf, size_t count);",
        "int open(const char *pathname, int flags, ...);",
        "int fsync(int fd);",
        "int mkdir(const char *pathname, mode_t mode);",
        "int chmod(const char *pathname, mode_t mode);",
        "int close(int fd);",
        "int dup(int oldfd);",
        "int dup2(int oldfd, int newfd);",
        "int fcntl(int fd, int cmd, ...);",
        "void _exit(int status);",
        "pid_t getpid(void);",
        "int execvp(const char *file, char *const argv[]);",
        "typedef void (*esj_sighandler_t)(int);",
        "esj_sighandler_t signal(int signum, esj_sighandler_t handler);",
        "int kill(pid_t pid, int sig);",
        "pid_t waitpid(pid_t pid, int *status, int options);",
        "long sysconf(int name);",
    }
    for i = 1, #defs do pcall(ffi.cdef, defs[i]) end
    C = ffi.C
    available = true
end

-- Standard Linux constants (identical on ARM armhf and x86_64, except O_NOFOLLOW).
local ECHILD = 10
local EAGAIN = 11
local EINTR = 4
local EPIPE = 32
local F_GETFD = 1
local F_SETFD = 2
local F_GETFL = 3
local F_SETFL = 4
local FD_CLOEXEC = 1
local O_WRONLY = 1
local O_CREAT = 64
local O_EXCL = 128
local O_NONBLOCK = 2048
-- Linux O_NOFOLLOW is 0100000 (32768) on ARM, 0400000 (131072) on x86_64/x86.
local O_NOFOLLOW = (ok_ffi and ffi and (ffi.arch == "arm" or ffi.arch == "arm64")) and 32768 or 131072
local SIGPIPE = 13
local WNOHANG = 1
local SC_OPEN_MAX = 4

PosixIpc.POLLIN = 1
PosixIpc.POLLOUT = 4
PosixIpc.POLLERR = 8
PosixIpc.POLLHUP = 16
PosixIpc.POLLNVAL = 32

function PosixIpc.available()
    return available
end

function PosixIpc.ignoreSigpipe()
    if not available then return false end
    local sig_ign = ffi.cast("esj_sighandler_t", 1)
    pcall(C.signal, SIGPIPE, sig_ign)
    return true
end

function PosixIpc.setNonBlocking(fd)
    if not available then return false end
    local flags = C.fcntl(fd, F_GETFL)
    if flags < 0 then return false end
    return C.fcntl(fd, F_SETFL, ffi.cast("int", bit.bor(flags, O_NONBLOCK))) == 0
end

function PosixIpc.setCloexec(fd, enable)
    if not available then return false end
    local flags = C.fcntl(fd, F_GETFD)
    if flags < 0 then return false end
    local next_flags = enable and bit.bor(flags, FD_CLOEXEC) or bit.band(flags, bit.bnot(FD_CLOEXEC))
    return C.fcntl(fd, F_SETFD, ffi.cast("int", next_flags)) == 0
end

function PosixIpc.close(fd)
    if available and type(fd) == "number" and fd >= 0 then
        C.close(fd)
    end
end

function PosixIpc.getpid()
    if available then return tonumber(C.getpid()) end
    -- Other fork-capable hosts (e.g. the macOS emulator) still need a real PID for fork ownership.
    if ok_ffi and ffi then
        pcall(ffi.cdef, "int getpid(void);")
        local ok, pid = pcall(function() return ffi.C.getpid() end)
        if ok and pid then return tonumber(pid) end
    end
    return 0
end

-- Create a brand-new private owner-only (0700) directory exclusively.
-- Returns true ONLY when mkdir created a fresh directory (never accepts EEXIST or chmods an existing dir).
function PosixIpc.mkdirPrivateExclusive(path)
    if not available then return false, "UNAVAILABLE" end
    if C.mkdir(path, 448) == 0 then -- 0700
        return true
    end
    return false, "MKDIR_ERRNO_" .. tostring(ffi.errno())
end

-- Open a brand-new owner-only (0600) file exclusively (O_CREAT|O_EXCL|O_NOFOLLOW).
function PosixIpc.openExclusiveWrite(path)
    if not available then return nil, "UNAVAILABLE" end
    local flags = bit.bor(O_WRONLY, O_CREAT, O_EXCL, O_NOFOLLOW)
    local fd = tonumber(C.open(path, flags, ffi.cast("int", 384))) -- 0600
    if fd < 0 then
        return nil, "OPEN_ERRNO_" .. tostring(ffi.errno())
    end
    return fd
end

function PosixIpc.writeFdAll(fd, bytes)
    if not available then return false, "UNAVAILABLE" end
    if #bytes == 0 then return true end
    local ptr = ffi.cast("const uint8_t *", bytes)
    local offset, remaining = 0, #bytes
    while remaining > 0 do
        local n = tonumber(C.write(fd, ptr + offset, remaining))
        if n > 0 then
            offset = offset + n
            remaining = remaining - n
        elseif n < 0 then
            local en = ffi.errno()
            if en ~= EINTR then return false, "WRITE_ERRNO_" .. tostring(en) end
        else
            return false, "WRITE_ZERO"
        end
    end
    return true
end

function PosixIpc.fsyncFd(fd)
    if not available then return false end
    return C.fsync(fd) == 0
end

-- Create a brand-new owner-only (0600) staging file with O_CREAT|O_EXCL|O_NOFOLLOW
-- and write all bytes atomically-or-unlink. Never follows symlinks or overwrites existing files.
function PosixIpc.writeExclusiveFile(path, bytes, do_fsync)
    local fd, oerr = PosixIpc.openExclusiveWrite(path)
    if not fd then return false, oerr end
    local w_ok, w_err = PosixIpc.writeFdAll(fd, bytes)
    if not w_ok then
        C.close(fd)
        os.remove(path)
        return false, w_err
    end
    if do_fsync and not PosixIpc.fsyncFd(fd) then
        C.close(fd)
        os.remove(path)
        return false, "FSYNC_FAILED"
    end
    if C.close(fd) ~= 0 then
        os.remove(path)
        return false, "CLOSE_FAILED"
    end
    return true
end

local read_buf
function PosixIpc.readNonBlocking(fd, max_bytes)
    if not available then return nil, "UNAVAILABLE" end
    local cap = math.min(max_bytes or 16384, 65536)
    if not read_buf or ffi.sizeof(read_buf) < cap then
        read_buf = ffi.new("uint8_t[?]", cap)
    end
    local n = tonumber(C.read(fd, read_buf, cap))
    if n > 0 then return ffi.string(read_buf, n) end
    if n == 0 then return "" end
    local en = ffi.errno()
    if en == EAGAIN then return nil, "EAGAIN" end
    if en == EINTR then return nil, "EINTR" end
    return nil, "ERRNO_" .. tostring(en)
end

function PosixIpc.writeNonBlocking(fd, data)
    if not available then return nil, "UNAVAILABLE" end
    if #data == 0 then return 0 end
    local n = tonumber(C.write(fd, data, #data))
    if n >= 0 then return n end
    local en = ffi.errno()
    if en == EAGAIN then return nil, "EAGAIN" end
    if en == EINTR then return nil, "EINTR" end
    if en == EPIPE then return nil, "EPIPE" end
    return nil, "ERRNO_" .. tostring(en)
end

-- Poll an array of {fd = int, events = int} with timeout_ms (>= 0).
-- Always initializes entry.revents = 0 so EINTR returns a safe zeroed revents set.
function PosixIpc.poll(entries, timeout_ms)
    if not available then return nil, "UNAVAILABLE" end
    local count = #entries
    for i = 1, count do entries[i].revents = 0 end
    local fds = count > 0 and ffi.new("struct pollfd[?]", count) or nil
    for i = 1, count do
        fds[i - 1].fd = entries[i].fd
        fds[i - 1].events = entries[i].events
        fds[i - 1].revents = 0
    end
    local rc = C.poll(fds, count, math.max(0, math.floor(timeout_ms or 0)))
    if rc < 0 then
        local en = ffi.errno()
        if en == EINTR then return 0 end
        return nil, "POLL_ERRNO_" .. tostring(en)
    end
    for i = 1, count do
        entries[i].revents = tonumber(fds[i - 1].revents)
    end
    return rc
end

-- Non-blocking reap check: returns true ONLY when child was collected or ECHILD (not on EINTR).
function PosixIpc.waitpidNoHang(pid)
    if not available or type(pid) ~= "number" or pid <= 0 then return true end
    local status = ffi.new("int[1]")
    while true do
        local ret = tonumber(C.waitpid(pid, status, WNOHANG))
        if ret == pid then return true end
        if ret == 0 then return false end
        local en = ffi.errno()
        if en == ECHILD then return true end
        if en ~= EINTR then return false end
    end
end

function PosixIpc.killProcessGroup(pid, sig)
    if not available or type(pid) ~= "number" or pid <= 0 then return false end
    return C.kill(-pid, sig or 15) == 0
end

function PosixIpc.selfExecutable()
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if not ok_lfs then ok_lfs, lfs = pcall(require, "lfs") end
    if ok_lfs and lfs and type(lfs.symlinkattributes) == "function" then
        local target = lfs.symlinkattributes("/proc/self/exe", "target")
        if type(target) == "string" and #target > 0 then return target end
    end
    return "/proc/self/exe"
end

-- Close EVERY inherited descriptor >= 5 before exec, enumerating /proc/self/fd
-- when available and falling back to sysconf(_SC_OPEN_MAX) (bounded cleanly).
local function close_inherited_fds()
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if not ok_lfs then ok_lfs, lfs = pcall(require, "lfs") end
    if ok_lfs and lfs and type(lfs.dir) == "function" then
        local to_close = {}
        local ok_scan = pcall(function()
            for name in lfs.dir("/proc/self/fd") do
                local fd = tonumber(name)
                if fd and fd >= 5 then to_close[#to_close + 1] = fd end
            end
        end)
        if ok_scan then
            for i = 1, #to_close do C.close(to_close[i]) end
            return
        end
    end
    local ok_sc, max_fd = pcall(function() return tonumber(C.sysconf(SC_OPEN_MAX)) end)
    local upper = (ok_sc and max_fd and max_fd > 5) and math.min(max_fd, 65536) or 4096
    for fd = 5, upper do C.close(fd) end
end

function PosixIpc.remapAndExec(read_fd, write_fd, argv_list)
    if not available then return false end
    local rfd, wfd = read_fd, write_fd
    if rfd == 4 then
        local tmp = C.dup(rfd)
        if tmp < 0 then C._exit(126) end
        rfd = tmp
    end
    if wfd == 3 then
        local tmp = C.dup(wfd)
        if tmp < 0 then C._exit(126) end
        wfd = tmp
    end
    if rfd ~= 3 then
        if C.dup2(rfd, 3) < 0 then C._exit(126) end
    end
    if wfd ~= 4 then
        if C.dup2(wfd, 4) < 0 then C._exit(126) end
    end
    PosixIpc.setCloexec(3, false)
    PosixIpc.setCloexec(4, false)
    close_inherited_fds()

    local n = #argv_list
    local argv = ffi.new("char *[?]", n + 1)
    local anchors = {}
    for i = 1, n do
        local s = tostring(argv_list[i])
        local cstr = ffi.new("char[?]", #s + 1, s)
        anchors[i] = cstr
        argv[i - 1] = cstr
    end
    argv[n] = nil
    C.execvp(anchors[1], argv)
    C._exit(127)
end

function PosixIpc.readRssKb()
    local f = io.open("/proc/self/status", "rb")
    if not f then return nil end
    local text = f:read(16384)
    f:close()
    if not text then return nil end
    local val = text:match("\nVmRSS:%s*(%d+)%s*kB") or text:match("^VmRSS:%s*(%d+)%s*kB")
    return val and tonumber(val) or nil
end

return PosixIpc
