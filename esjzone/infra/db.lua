-- Single-writer SQLite3 wrapper over KOReader's bundled lua-ljsqlite3.
-- Enforces PID ownership (including on close), verifies identity/schema BEFORE
-- mutating journal mode, guarantees WAL/TRUNCATE mode, preserves extractor errors,
-- and provides leak-free one-shot BLOB transfer & copy-on-read BLOB extraction.
local ok_ffi, ffi = pcall(require, "ffi")
local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
if not ok_lfs then lfs = require("lfs") end
local ok_sq3, SQ3 = pcall(require, "lua-ljsqlite3/init")
if not (ok_sq3 and type(SQ3) == "table" and type(SQ3.open) == "function") then
    SQ3 = nil
end
local PosixIpc = require("esjzone.worker.posix_ipc")

if ok_ffi and ffi then
    pcall(ffi.cdef, "void *malloc(size_t size);")
    pcall(ffi.cdef, "void free(void *ptr);")
end

local Db = {}
Db.__index = Db
Db._inherited = {} -- strong refs to connections/statements inherited across fork (never finalized)

local MAX_SAFE_INT = 9007199254740992ULL -- 2^53
local ONE_SHOT_MT = {}

local function fail(code, message, retryable)
    return nil, {code = code, message = message, retryable = retryable or false}
end

-- lua-ljsqlite3 raises "ljsqlite3[<code>] <msg>". Lock contention that outlived busy_timeout is
-- transient (retryable); a full device keeps the DISK_FULL code callers already surface.
local function fail_sqlite(default_code, err)
    local msg = tostring(err)
    local scode = msg:match("ljsqlite3%[(%a+)%]")
    if scode == "busy" or scode == "locked" then return fail("DB_BUSY", msg, true) end
    if scode == "full" then return fail("DISK_FULL", msg) end
    return fail(default_code, msg)
end
Db._failSqlite = fail_sqlite

-- lua-ljsqlite3's conn:exec()/rowexec() skip stmt:close() when stepping raises (e.g. SQLITE_BUSY).
-- The leaked statement stays active, and every later COMMIT on the connection then fails with
-- "SQL statements in progress". Every statement run here is closed, whether it succeeds or not.
local function exec_each(conn, sql)
    for command in sql:gmatch("[^;]+") do
        local cmd = command:match("^%s*(.-)%s*$")
        if #cmd > 0 then
            local stmt = conn:prepare(cmd)
            local ok, err = pcall(stmt.step, stmt)
            pcall(stmt.close, stmt)
            if not ok then error(err, 0) end
        end
    end
end

local function row_value(conn, sql)
    local stmt = conn:prepare(sql)
    local ok, row = pcall(stmt.step, stmt)
    pcall(stmt.close, stmt)
    if not ok then error(row, 0) end
    return row and row[1]
end
Db._execEach, Db._rowValue = exec_each, row_value

-- Inside init probes, a transient SQLite error must not be mistaken for "mode unsupported".
local function rethrow_transient(e)
    local scode = tostring(e):match("ljsqlite3%[(%a+)%]")
    if scode == "busy" or scode == "locked" or scode == "full" then error(e, 0) end
end

local function mkdir_p(path)
    if not path or path == "" then return true end
    if lfs.attributes(path, "mode") == "directory" then return true end
    local parent = path:match("^(.*)[/\\][^/\\]+$")
    if parent and parent ~= path and parent ~= "" then
        local ok, e = mkdir_p(parent)
        if not ok then return nil, e end
    end
    local ok = lfs.mkdir(path)
    if not ok and lfs.attributes(path, "mode") ~= "directory" then
        return fail("DISK_FULL", "無法建立資料庫目錄：" .. tostring(path))
    end
    return true
end

local function detect_can_use_wal()
    local ok_dev, Device = pcall(require, "device")
    if ok_dev and Device and type(Device.canUseWAL) == "function" then
        local ok, res = pcall(Device.canUseWAL, Device)
        if ok then return res == true end
    end
    return true
end

function Db.available()
    return SQ3 ~= nil
end

-- Convert SQLite int64 cdata to Lua number ONLY when exact (|v| <= 2^53);
-- preserve cdata outside exact IEEE-754 integer range so adjacent 64-bit IDs never collide.
function Db.toNumber(v)
    if v == nil then return nil end
    if type(v) == "number" then return v end
    if type(v) == "cdata" and ok_ffi and ffi then
        local neg = v < 0
        local mag = neg and ffi.cast("uint64_t", -v) or ffi.cast("uint64_t", v)
        if mag <= MAX_SAFE_INT then
            return tonumber(v)
        end
        return v
    end
    return tonumber(v)
end

-- Create a GC-guarded one-shot BLOB wrapper from a Lua string.
-- Ownership transfers to lua-ljsqlite3 ONLY at the exact moment bind1() runs;
-- any error before bind1() frees the C buffer automatically via ffi.gc, and
-- attempting to reuse a consumed wrapper fails cleanly (zero leak, zero double-free).
function Db.makeBlob(bytes)
    if not SQ3 or not ok_ffi or not ffi then return fail("SQLITE_UNAVAILABLE", "SQLite3 unavailable") end
    if type(bytes) ~= "string" then return fail("INVALID_BLOB", "Blob bytes must be a string") end
    local len = #bytes
    local ptr = ffi.C.malloc(math.max(1, len))
    if ptr == nil then return fail("OOM", "Failed to allocate SQLite blob copy") end
    if len > 0 then ffi.copy(ptr, bytes, len) end
    ffi.gc(ptr, ffi.C.free)
    return setmetatable({ptr = ptr, len = len, consumed = false}, ONE_SHOT_MT)
end

-- Wrap an already malloc/calloc-owned C pointer as a GC-guarded one-shot BLOB.
function Db.makeOwnedBlob(ptr, len)
    if not SQ3 or not ok_ffi or not ffi then return fail("SQLITE_UNAVAILABLE", "SQLite3 unavailable") end
    if ptr == nil or type(len) ~= "number" or len < 0 or len % 1 ~= 0 then
        return fail("INVALID_BLOB", "Invalid C blob")
    end
    ffi.gc(ptr, ffi.C.free)
    return setmetatable({ptr = ptr, len = len, consumed = false}, ONE_SHOT_MT)
end

function Db.isOneShotBlob(v)
    return type(v) == "table" and getmetatable(v) == ONE_SHOT_MT
end

-- Copy a borrowed SQLite BLOB cell ({ptr, len}) into an immutable Lua string
-- BEFORE stepping/resetting the statement.
function Db.copyBlobToString(cell)
    if cell == nil then return nil end
    if type(cell) == "string" then return cell end
    if ok_ffi and ffi and type(cell) == "table" and type(cell[2]) == "number" then
        -- SQLite may return a NULL pointer for a zero-length BLOB: that is "", not SQL NULL.
        if cell[2] == 0 then return "" end
        if cell[1] == nil then return nil end
        return ffi.string(cell[1], cell[2])
    end
    return nil
end

-- Result rows only contain tables for BLOB cells ({ptr, len}); ptr may be NULL when len == 0.
local function is_sq3_blob_cell(v)
    return type(v) == "table" and type(v[2]) == "number"
end

function Db.open(path, opts)
    if not SQ3 then return fail("SQLITE_UNAVAILABLE", "lua-ljsqlite3 is unavailable") end
    if type(path) ~= "string" or #path == 0 then return fail("INVALID_PATH", "Database path required") end
    opts = opts or {}
    local mode = opts.mode or "rwc"
    if mode ~= "ro" then
        local parent = path:match("^(.*)/[^/]+$")
        if parent then
            local ok_dir, de = mkdir_p(parent)
            if not ok_dir then return nil, de end
        end
    end

    local ok_open, conn = pcall(SQ3.open, path, mode)
    if not ok_open or not conn then
        return fail_sqlite("DB_OPEN_FAILED", "無法開啟資料庫：" .. tostring(conn))
    end

    local self = setmetatable({
        path = path,
        mode = mode,
        _conn = conn,
        _owner_pid = PosixIpc.getpid(),
        _stmts = {},
        _tx_depth = 0,
        _closed = false,
        journal_mode = "unknown",
    }, Db)

    local ok_init, init_err = pcall(function()
        conn:set_busy_timeout(tonumber(opts.busy_timeout_ms) or 250)
        exec_each(conn, "PRAGMA foreign_keys = ON;")
        exec_each(conn, "PRAGMA temp_store = MEMORY;")

        -- Verify database identity & schema BEFORE making any writable journal_mode mutation!
        -- One read transaction, so a concurrent first initialization is seen all-or-nothing.
        exec_each(conn, "BEGIN;")
        local ok_probe, uv, app_id, obj_count = pcall(function()
            return tonumber(row_value(conn, "PRAGMA user_version;")) or 0,
                tonumber(row_value(conn, "PRAGMA application_id;")) or 0,
                tonumber(row_value(conn, "SELECT COUNT(*) FROM sqlite_master;")) or 0
        end)
        if not ok_probe then pcall(exec_each, conn, "ROLLBACK;"); error(uv, 0) end
        exec_each(conn, "COMMIT;")
        self._initial_empty = (uv == 0 and obj_count == 0 and app_id == 0)

        -- ALL rejection happens here, BEFORE any persistent journal_mode change:
        --  * foreign application_id on a non-empty / versioned DB,
        --  * any nonzero user_version other than the exact supported one (older OR newer),
        --  * a non-empty but unversioned DB (our schema + version are committed atomically).
        if opts.expected_version then
            -- Any nonzero foreign application_id is rejected even on an objectless database.
            if opts.application_id and (app_id ~= 0 or uv > 0 or obj_count > 0) and app_id ~= opts.application_id then
                error("DB_WRONG_APP_ID:" .. tostring(app_id), 0)
            end
            if uv ~= 0 and uv ~= opts.expected_version then
                error("SCHEMA_UNSUPPORTED:" .. tostring(uv), 0)
            end
            if uv == 0 and obj_count > 0 then
                error("DB_WRONG_APP_ID:unversioned", 0)
            end
            if mode == "ro" and uv ~= opts.expected_version then
                error("SCHEMA_UNSUPPORTED:" .. tostring(uv), 0)
            end
        end

        if mode ~= "ro" then
            local want_wal = opts.journal_mode == "wal"
                or (opts.journal_mode == nil and detect_can_use_wal())
            local actual
            if want_wal then
                local ok_w, res = pcall(row_value, conn, "PRAGMA journal_mode = WAL;")
                if not ok_w then rethrow_transient(res) end
                actual = ok_w and type(res) == "string" and res:lower() or ""
            end
            if actual ~= "wal" then
                local ok_t, res_t = pcall(row_value, conn, "PRAGMA journal_mode = TRUNCATE;")
                if not ok_t then rethrow_transient(res_t) end
                actual = ok_t and type(res_t) == "string" and res_t:lower() or ""
            end
            if actual ~= "wal" and actual ~= "truncate" then
                error("DB_JOURNAL_FAILED:" .. tostring(actual), 0)
            end
            self.journal_mode = actual
            local sync_mode = (opts.synchronous or "FULL"):upper()
            assert(sync_mode == "FULL" or sync_mode == "NORMAL" or sync_mode == "EXTRA", "invalid synchronous pragma")
            exec_each(conn, "PRAGMA synchronous = " .. sync_mode .. ";")
        else
            local cur = row_value(conn, "PRAGMA journal_mode;")
            self.journal_mode = type(cur) == "string" and cur:lower() or "unknown"
        end
    end)

    if not ok_init then
        self:close()
        local msg = tostring(init_err)
        if msg:find("SCHEMA_UNSUPPORTED:", 1, true) then
            return fail("SCHEMA_UNSUPPORTED", "資料庫版本高於目前插件支援範圍，已拒絕降級")
        end
        if msg:find("DB_WRONG_APP_ID:", 1, true) then
            return fail("DB_CORRUPT", "資料庫識別碼不符（非 ESJReader 資料庫）")
        end
        if msg:find("DB_JOURNAL_FAILED:", 1, true) then
            return fail("DB_JOURNAL_FAILED", "無法啟用安全日誌模式 (WAL/TRUNCATE)")
        end
        return fail_sqlite("DB_INIT_FAILED", "資料庫初始化失敗：" .. msg)
    end

    return self
end

function Db:_isOwnerPid()
    local pid = PosixIpc.getpid()
    return pid == 0 or self._owner_pid == 0 or pid == self._owner_pid
end

function Db:_assertOwner()
    if self._closed then error("Database connection is closed", 0) end
    if not self:_isOwnerPid() then
        error("SQLite connection used across fork (single-writer violation)", 0)
    end
end

function Db:isInitiallyEmpty()
    return self._initial_empty == true
end

function Db:applicationId()
    self:_assertOwner()
    return tonumber(row_value(self._conn, "PRAGMA application_id;")) or 0
end

function Db:userVersion()
    self:_assertOwner()
    return tonumber(row_value(self._conn, "PRAGMA user_version;")) or 0
end

function Db:setSchemaMeta(app_id, version)
    self:_assertOwner()
    if app_id then exec_each(self._conn, "PRAGMA application_id = " .. tostring(math.floor(app_id)) .. ";") end
    if version then exec_each(self._conn, "PRAGMA user_version = " .. tostring(math.floor(version)) .. ";") end
end

function Db:execRaw(sql)
    self:_assertOwner()
    local ok, err = pcall(exec_each, self._conn, sql)
    if not ok then return fail_sqlite("DB_EXEC_FAILED", err) end
    return true
end

function Db:stmt(sql)
    self:_assertOwner()
    local s = self._stmts[sql]
    if not s then
        s = self._conn:prepare(sql)
        self._stmts[sql] = s
    end
    return s
end

-- Only scalars, int64 cdata, and Db one-shot BLOB wrappers may be bound. Raw tables are
-- rejected BEFORE reaching lua-ljsqlite3: a borrowed result cell carries the same {ptr,len}
-- tag as an owned bind blob, and the binder would free() SQLite-owned memory.
local function bind_param(stmt, idx, val)
    if Db.isOneShotBlob(val) then
        if val.consumed or val.ptr == nil then
            error("BLOB_CONSUMED: one-shot SQLite blob already consumed", 0)
        end
        local ptr, len = val.ptr, val.len
        -- Construct the native bind object FIRST (it allocates); only then detach the GC
        -- guard, so an allocation failure here still frees the buffer via ffi.gc.
        local owned = SQ3.blob(ptr, len)
        val.consumed = true
        val.ptr = nil
        ffi.gc(ptr, nil)
        stmt:bind1(idx, owned) -- lua-ljsqlite3 frees ptr inside bind, success or error.
        return
    end
    local t = type(val)
    if t == "nil" or t == "number" or t == "string" then
        stmt:bind1(idx, val)
    elseif t == "cdata" and ok_ffi and ffi.istype("int64_t", val) then
        stmt:bind1(idx, val)
    else
        error("INVALID_BIND: parameter " .. tostring(idx) .. " has unsupported type " .. t, 0)
    end
end

function Db:run(sql, ...)
    self:_assertOwner()
    local n = select("#", ...)
    local args = {...}
    local ok, err = pcall(function()
        local s = self:stmt(sql)
        s:clearbind():reset()
        for i = 1, n do
            bind_param(s, i, args[i])
        end
        s:step()
        s:clearbind():reset()
    end)
    if not ok then
        local s = self._stmts[sql]
        if s then pcall(function() s:clearbind():reset() end) end
        local msg = tostring(err)
        if msg:find("BLOB_CONSUMED:", 1, true) then return fail("BLOB_CONSUMED", msg) end
        if msg:find("INVALID_BIND:", 1, true) then return fail("INVALID_BIND", msg) end
        return fail_sqlite("DB_WRITE_FAILED", msg)
    end
    return true
end

local function copy_row_values(row, ncols)
    local out = {}
    for i = 1, ncols do
        local v = row[i]
        if type(v) == "cdata" then
            v = Db.toNumber(v)
        elseif is_sq3_blob_cell(v) then
            -- Immediately copy borrowed SQLite BLOB bytes before step/reset invalidates pointer!
            v = Db.copyBlobToString(v)
        end
        out[i] = v
    end
    return out
end

-- Fetch first row via custom extractor `fn(row) -> val, err` while BLOB pointers are live,
-- preserving extractor errors cleanly after resetting the statement.
function Db:queryOne(sql, args, extractor)
    self:_assertOwner()
    args = args or {}
    local ok, found, result, ext_err = pcall(function()
        local s = self:stmt(sql)
        s:clearbind():reset()
        for i = 1, (args.n or #args) do
            bind_param(s, i, args[i])
        end
        local row = s:step()
        local out, e_out
        if row then
            if extractor then
                out, e_out = extractor(row)
            else
                out = copy_row_values(row, s:_ncol())
            end
        end
        s:clearbind():reset()
        return row ~= nil, out, e_out
    end)
    if not ok then
        local s = self._stmts[sql]
        if s then pcall(function() s:clearbind():reset() end) end
        local msg = tostring(found)
        if msg:find("INVALID_BIND:", 1, true) then return fail("INVALID_BIND", msg) end
        return fail_sqlite("DB_READ_FAILED", msg)
    end
    if not found then return nil, nil end
    if result == nil and ext_err ~= nil then return nil, ext_err end
    return result, nil
end

function Db:queryAll(sql, args, extractor)
    self:_assertOwner()
    args = args or {}
    local ok, rows_out, ext_err = pcall(function()
        local s = self:stmt(sql)
        s:clearbind():reset()
        for i = 1, (args.n or #args) do
            bind_param(s, i, args[i])
        end
        local out = {}
        local ncols = s:_ncol()
        while true do
            local row = s:step()
            if not row then break end
            if extractor then
                local val, e_out = extractor(row)
                if val == nil and e_out ~= nil then
                    s:clearbind():reset()
                    return nil, e_out
                end
                out[#out + 1] = val
            else
                out[#out + 1] = copy_row_values(row, ncols)
            end
        end
        s:clearbind():reset()
        return out, nil
    end)
    if not ok then
        local s = self._stmts[sql]
        if s then pcall(function() s:clearbind():reset() end) end
        local msg = tostring(rows_out)
        if msg:find("INVALID_BIND:", 1, true) then return fail("INVALID_BIND", msg) end
        return fail_sqlite("DB_READ_FAILED", msg)
    end
    if rows_out == nil and ext_err ~= nil then return nil, ext_err end
    return rows_out, nil
end

function Db:transaction(fn)
    self:_assertOwner()
    if self.mode == "ro" then return fail("DB_READONLY", "Cannot write to read-only database") end
    local depth = self._tx_depth
    local sp_name = depth > 0 and ("esj_sp_" .. tostring(depth)) or nil
    local begin_sql = sp_name and ("SAVEPOINT " .. sp_name .. ";") or "BEGIN IMMEDIATE;"
    local ok_b, err_b = pcall(exec_each, self._conn, begin_sql)
    if not ok_b then return fail_sqlite("DB_TX_FAILED", err_b) end

    self._tx_depth = depth + 1
    local ok, r1, r2 = pcall(fn, self)
    self._tx_depth = depth

    if not ok then
        local rb_sql = sp_name and ("ROLLBACK TO SAVEPOINT " .. sp_name .. "; RELEASE SAVEPOINT " .. sp_name .. ";") or "ROLLBACK;"
        pcall(exec_each, self._conn, rb_sql)
        return fail_sqlite("DB_TX_FAILED", r1)
    end
    if r1 == nil and type(r2) == "table" and r2.code then
        local rb_sql = sp_name and ("ROLLBACK TO SAVEPOINT " .. sp_name .. "; RELEASE SAVEPOINT " .. sp_name .. ";") or "ROLLBACK;"
        pcall(exec_each, self._conn, rb_sql)
        return nil, r2
    end

    local commit_sql = sp_name and ("RELEASE SAVEPOINT " .. sp_name .. ";") or "COMMIT;"
    local ok_c, err_c = pcall(exec_each, self._conn, commit_sql)
    if not ok_c then
        local rb_sql = sp_name and ("ROLLBACK TO SAVEPOINT " .. sp_name .. "; RELEASE SAVEPOINT " .. sp_name .. ";") or "ROLLBACK;"
        pcall(exec_each, self._conn, rb_sql)
        return fail_sqlite("DB_TX_FAILED", err_c)
    end
    return r1, r2
end

function Db:integrityCheck()
    self:_assertOwner()
    local ic, e1 = self:queryOne("PRAGMA integrity_check;", {})
    if e1 then return nil, e1 end
    if not ic or ic[1] ~= "ok" then
        return fail("DB_CORRUPT", "SQLite integrity_check failed: " .. tostring(ic and ic[1]))
    end
    local fk, e2 = self:queryAll("PRAGMA foreign_key_check;", {})
    if e2 then return nil, e2 end
    if fk and #fk > 0 then
        return fail("DB_CORRUPT", "SQLite foreign_key_check failed (" .. tostring(#fk) .. " violations)")
    end
    return true
end

function Db:close()
    if self._closed then return end
    self._closed = true
    -- Never finalize statements or close the parent's SQLite handle from a forked child.
    -- Dropping references is not enough: lua-ljsqlite3 statements finalize from __gc, so the
    -- inherited objects are pinned in a never-collected table for the child's lifetime.
    if not self:_isOwnerPid() then
        Db._inherited[#Db._inherited + 1] = {conn = self._conn, stmts = self._stmts}
        self._stmts = {}
        self._conn = nil
        return
    end
    for k, s in pairs(self._stmts) do
        pcall(s.close, s)
        self._stmts[k] = nil
    end
    if self._conn then
        pcall(self._conn.close, self._conn)
        self._conn = nil
    end
end

return Db
