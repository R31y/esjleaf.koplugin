local Store = require("esjzone.infra.store")
local SqlStore = require("esjzone.infra.sql_store")
local Errors = require("esjzone.domain.errors")
local Util = require("esjzone.domain.util")
local App = {}; App.__index=App
-- Journal mode follows KOReader's Device:canUseWAL() (WAL on current Kindles such as Paperwhite 7
-- and Scribe; TRUNCATE only on Kindle 2/DX, whose kernels lack mmap on /mnt/us). A forked task and
-- the UI may write concurrently, so wait up to this long for the write lock.
App.BUSY_TIMEOUT_MS=1500
-- Global state lives in <root>/esjreader.sqlite3; credentials and the remembered session stay
-- in their own files so logout deletes every copy (SQLite keeps deleted rows in free pages).
function App.globalStore(root)
    local GlobalDB=require("esjzone.infra.global_db")
    return SqlStore.new{root=root,methods=GlobalDB.STORE_METHODS,secrets=Store.new{root=root},
        secret_prefixes={"sessions/","credentials/"},
        open=function() return GlobalDB.open(root.."/esjreader.sqlite3",{busy_timeout_ms=App.BUSY_TIMEOUT_MS}) end}
end
-- Per-account state lives in <root>/accounts/<key>/account.sqlite3 (files such as EPUBs stay beside it).
function App.accountStoreFor(root,key)
    local AccountDB=require("esjzone.infra.account_db")
    local account_root=root.."/accounts/"..key
    return SqlStore.new{root=account_root,methods=AccountDB.STORE_METHODS,
        open=function() return AccountDB.open(account_root.."/account.sqlite3",{account_key=key,busy_timeout_ms=App.BUSY_TIMEOUT_MS}) end}
end
function App.new(opts)
    local self=setmetatable({root=opts.root,client=opts.client,worker=opts.worker,generation=0,_account_stores={},
        account_store_factory=opts.account_store_factory or App.accountStoreFor},App)
    self.store=opts.store or App.globalStore(opts.root)
    local session,e=self.store:get("sessions/current")
    self.startup_error=e
    if session then
        local ok,err=self.client:restore(session)
        if not ok then self.startup_error=err end
    end
    return self
end
function App:account()
    return self.client:snapshot().account
end
function App:accountStore()
    local account=self:account()
    if not account or not account.account_key then return nil,Errors.new("AUTH_REQUIRED","请先登录") end
    local key=account.account_key
    if not key:match("^[%w_%-]+$") then return nil,Errors.new("STORAGE_INVALID","无效账号标识") end
    -- One store (and so one connection per process) for the current account, reused across calls.
    -- Switching accounts closes the previous account's connection.
    local store=self._account_stores[key]
    if not store then
        self:closeAccountStores()
        store=self.account_store_factory(self.root,key)
        self._account_stores[key]=store
    end
    return store
end
function App:closeAccountStores()
    for key,store in pairs(self._account_stores) do
        if store.retire then store:retire() elseif store.close then store:close() end
        self._account_stores[key]=nil
    end
end
function App:commitSession()
    local snapshot=self.client:snapshot()
    if snapshot.account and snapshot.remember then return self.store:put("sessions/current",snapshot) end
    return self.store:remove("sessions/current")
end
function App:credentials()
    local saved=self.store:get("credentials/current")
    if type(saved)=="table" and type(saved.email)=="string" and type(saved.password)=="string" then return saved end
end
function App:saveCredentials(email,password)
    local account=self:account()
    return self.store:put("credentials/current",{email=email,password=password,account_key=account and account.account_key})
end
function App:clearCredentials() return self.store:remove("credentials/current") end
function App:run(label,operation,options)
    local generation=self.generation
    local credentials=self:credentials()
    local result,e=self.worker.run(label,function()
        local value,err=operation(self.client)
        -- An expired session is renewed once with the saved password, then retried,
        -- only when the password belongs to this same account.
        local expected=self.client.account and self.client.account.account_key
        if err and err.code=="AUTH_REQUIRED" and credentials and expected and credentials.account_key==expected then
            local session_generation=self.client.generation
            local renewed=self.client:login(credentials.email,credentials.password,true)
            if renewed and renewed.account_key==expected then
                self.client.generation=session_generation
                value,err=operation(self.client)
            elseif self.client.account and self.client.account.account_key==expected then
                -- A rejected renewal leaves the same, now expired, account: no new session began,
                -- so the caller must see AUTH_REQUIRED rather than a generation-change cancellation.
                self.client.generation=session_generation
            end
        end
        return {value=value,error=err,session=self.client:snapshot()}
    end,options)
    if generation~=self.generation then return nil,Errors.new("CANCELLED","账号已切换") end
    if not result then return nil,e end
    if result.session then
        local before=self:account()
        local restored,err=self.client:restore(result.session)
        if not restored then return nil,err end
        local after=self:account()
        if (before and before.account_key)~=(after and after.account_key) then self:closeAccountStores() end
        local saved,save_err=self:commitSession()
        if not saved then return nil,save_err end
    end
    return result.value,result.error
end
function App:logout()
    self.generation=self.generation+1
    if self.worker.cancel then self.worker.cancel() end
    self.client:logout()
    self:closeAccountStores()
    self:clearCredentials()
    return self.store:remove("sessions/current")
end
function App:cacheKey(kind,args)
    if kind=="detail" and args~=nil then return "cache/detail/"..tostring(args) end
    return "cache/"..kind.."/"..Util.digest(args or "first")
end
function App:readCache(kind,args)
    local store=self:accountStore() or self.store
    local cached,e=store:getCacheEntry(self:cacheKey(kind,args))
    if not cached then return nil,e end
    if type(cached.value)~="table" then return nil,Errors.new("STORAGE_CORRUPT","缓存快照格式错误") end
    cached.value.cache_state="cached"; cached.value.fetched_at=tonumber(cached.fetched_at)
    return cached.value
end
function App:writeCache(kind,args,value)
    return (self:accountStore() or self.store):putCacheEntry(self:cacheKey(kind,args),kind,value,os.time())
end
function App:cached(kind,args,operation,options)
    options=options or {}
    local store=self:accountStore()
    if not store then store=self.store end
    local snapshot=self.client:snapshot()
    local account=snapshot.account and snapshot.account.account_key
    local key=self:cacheKey(kind,args)
    local result,err=self:run("加载中…",operation,options)
    local current=self.client:snapshot()
    if account~=(current.account and current.account.account_key) or snapshot.generation~=current.generation then
        return nil,Errors.new("CANCELLED","账号已切换")
    end
    if result then
        local ok,e=store:putCacheEntry(key,kind,result,os.time())
        if not ok then return nil,e end
        return result
    end
    local cached=store:getCacheEntry(key)
    if cached and err and (err.code=="NETWORK_OFFLINE" or err.code=="TIMEOUT") then
        cached.value.cache_state="offline"; cached.value.fetched_at=cached.fetched_at
        return cached.value
    end
    return nil,err
end
return App
