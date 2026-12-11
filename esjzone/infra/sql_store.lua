-- Keyed JSON store backed by a GlobalDB/AccountDB `kv` table, with the same get/put/remove
-- contract as infra/store.lua. Services keep their key layout while state lives in SQLite.
--
-- Fork safety: KOReader runs ESJ tasks in forked subprocesses, and those tasks read and write the
-- store. A SQLite connection must never be used across fork, so the repository is opened lazily
-- PER PROCESS. When a forked child first touches the store, the inherited handle is released
-- through Db:close()'s non-owner path (pinned, never finalized) and a fresh connection is opened.
--
-- Secrets: keys under `secret_prefixes` are delegated to a file Store, whose remove() deletes every
-- copy. SQLite would keep deleted rows in free pages, so authentication material never enters it.
--
-- Typed repository methods (getProgress, recordReading, ...) are called straight on the store:
-- `store:getProgress(id)` runs AccountDB:getProgress through the same per-process connection,
-- retirement check and error translation as get/put. Only names listed in `opts.methods` resolve.
local Db = require("esjzone.infra.db")
local Errors = require("esjzone.domain.errors")
local Util = require("esjzone.domain.util")
local JsonFast = require("esjzone.infra.json_fast")
local PosixIpc = require("esjzone.worker.posix_ipc")

local SqlStore = {}
SqlStore.__index = function(self, name)
    local method = SqlStore[name]
    if method ~= nil then return method end
    local allowed = rawget(self, "methods")
    if type(name) == "string" and allowed and allowed[name] then
        return function(store, ...) return store:_call(name, ...) end
    end
end

local MAX_BYTES = 4 * 1024 * 1024

-- Lock contention that outlived busy_timeout stays retryable; a full device keeps DISK_FULL.
local function storage_error(default_code, e, fallback)
    local code = e and e.code
    local message = tostring(e and e.message or fallback)
    if code == "DB_BUSY" then return nil, Errors.new("STORAGE_BUSY", "数据库正忙，请稍后重试", true) end
    if code == "DISK_FULL" then return nil, Errors.new("DISK_FULL", "存储空间不足：" .. message) end
    return nil, Errors.new(default_code, message)
end

-- Database-layer codes become storage codes; domain codes (ACCOUNT_MISMATCH, NOT_FOUND, ...) pass.
local DB_CODES = {DB_READ_FAILED = "STORAGE_READ", DB_WRITE_FAILED = "STORAGE_WRITE", DB_TX_FAILED = "STORAGE_WRITE",
    DB_EXEC_FAILED = "STORAGE_WRITE", DB_READONLY = "STORAGE_WRITE", DB_BUSY = "STORAGE_BUSY", DISK_FULL = "DISK_FULL",
    INVALID_BIND = "STORAGE_INVALID", BLOB_CONSUMED = "STORAGE_INVALID"}
local function translate(e)
    if type(e) ~= "table" then return nil, Errors.new("STORAGE_READ", tostring(e)) end
    local mapped = DB_CODES[e.code]
    if mapped then return storage_error(mapped, e, mapped) end
    return nil, e
end

function SqlStore.new(opts)
    assert(type(opts.open) == "function", "SqlStore needs an open() repository factory")
    assert(type(opts.root) == "string" and #opts.root > 0, "SqlStore root required")
    return setmetatable({
        root = opts.root:gsub("[/\\]+$", ""),
        open = opts.open,
        secrets = opts.secrets,
        secret_prefixes = opts.secret_prefixes or {},
        max_bytes = opts.max_bytes or MAX_BYTES,
        methods = opts.methods,
        _repo = nil,
        _pid = nil,
    }, SqlStore)
end

function SqlStore:_isSecret(key)
    for _, prefix in ipairs(self.secret_prefixes) do
        if key:sub(1, #prefix) == prefix then return true end
    end
    return false
end

function SqlStore:repository()
    if self.retired then return nil, Errors.new("ACCOUNT_CHANGED", "账号已切换，请重新打开") end
    local pid = PosixIpc.getpid()
    if self._repo and self._pid == pid then return self._repo end
    if self._repo then
        -- Inherited from the parent: Db:close() pins it in a non-owner process.
        self._repo:close()
        self._repo = nil
    end
    local repo, err = self.open()
    if not repo then
        if err and (err.code == "DB_BUSY" or err.code == "DISK_FULL") then return storage_error("STORAGE_UNAVAILABLE", err) end
        return nil, Errors.new(err and err.code or "STORAGE_UNAVAILABLE", err and err.message or "无法打开数据库")
    end
    self._repo, self._pid = repo, pid
    return repo
end

-- Run one typed repository method. Results pass through unchanged; a nil result with an error
-- table is translated, and a raised error (e.g. a lock surfaced as an exception) is classified.
function SqlStore:_call(name, ...)
    local repo, re = self:repository(); if not repo then return nil, re end
    local fn = repo[name]
    if type(fn) ~= "function" then return nil, Errors.new("STORAGE_INVALID", "未知存储操作：" .. tostring(name)) end
    local results = {pcall(fn, repo, ...)}
    if not results[1] then
        local _, classified = Db._failSqlite("DB_EXEC_FAILED", results[2])
        return translate(classified)
    end
    if results[2] == nil and results[3] ~= nil then return translate(results[3]) end
    return unpack(results, 2, table.maxn(results))
end

function SqlStore:close()
    if self._repo then self._repo:close(); self._repo = nil end
end

-- Close for good: a holder of this instance (e.g. a reader still showing the previous account's
-- book) gets ACCOUNT_CHANGED instead of silently reopening a connection nobody tracks.
function SqlStore:retire()
    self.retired = true
    self:close()
end

local function check_key(key)
    if not Util.safeKey(key) then return nil, Errors.new("INVALID_PATH", "无效存储键") end
    return true
end

function SqlStore:get(key, default)
    local ok, e = check_key(key); if not ok then return nil, e end
    if self.secrets and self:_isSecret(key) then return self.secrets:get(key, default) end
    local repo, re = self:repository(); if not repo then return nil, re end
    local raw, ge = repo:getKv(key, self.max_bytes)
    if ge and ge.code == "TOO_LARGE" then return nil, Errors.new("STORAGE_CORRUPT", "数据记录超出大小限制：" .. key) end
    if ge then return storage_error("STORAGE_READ", ge, ge.code) end
    if raw == nil then return default end
    local value, de = JsonFast.decode(raw, {preserve_null = true, max_bytes = self.max_bytes})
    if value == nil then
        return nil, Errors.new("STORAGE_CORRUPT", "数据记录损坏：" .. key .. "（" .. tostring(de and de.message or de) .. "）")
    end
    return value
end

function SqlStore:put(key, value)
    local ok, e = check_key(key); if not ok then return nil, e end
    if self.secrets and self:_isSecret(key) then return self.secrets:put(key, value) end
    if value == nil then return nil, Errors.new("STORAGE_INVALID", "不能写入空值") end
    local raw, ee = JsonFast.encode(value, {max_bytes = self.max_bytes})
    if not raw then return nil, Errors.new("STORAGE_INVALID", "数据格式错误：" .. tostring(ee and ee.message or ee)) end
    if #raw > self.max_bytes then return nil, Errors.new("STORAGE_INVALID", "数据格式或大小超限") end
    local repo, re = self:repository(); if not repo then return nil, re end
    local done, we = repo:putKv(key, raw)
    if not done then return storage_error("STORAGE_WRITE", we, "写入失败") end
    return true
end

function SqlStore:remove(key)
    local ok, e = check_key(key); if not ok then return nil, e end
    if self.secrets and self:_isSecret(key) then return self.secrets:remove(key) end
    local repo, re = self:repository(); if not repo then return nil, re end
    local done, we = repo:removeKv(key)
    if not done then return storage_error("STORAGE_WRITE", we, "删除失败") end
    return true
end

-- Record ids under `prefix` (e.g. "outbox/" -> {"100", "200"}), sorted. Secrets are never listed.
function SqlStore:keys(prefix)
    if type(prefix) ~= "string" or not prefix:match("^[%w_%-]+/$") then
        return nil, Errors.new("INVALID_PATH", "无效存储键前缀")
    end
    local repo, re = self:repository(); if not repo then return nil, re end
    local keys, ke = repo:listKvKeys(prefix)
    if not keys then return storage_error("STORAGE_READ", ke, "读取失败") end
    local out = {}
    for _, key in ipairs(keys) do out[#out + 1] = key:sub(#prefix + 1) end
    return out
end

return SqlStore
