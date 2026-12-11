-- Website sync is chapter-only. Exact XPointer remains local.
local Sync={}; Sync.__index=Sync
local function err(code,message) return nil,{code=code,message=message,retryable=false} end
function Sync.new(opts)
    assert(opts.store and (opts.data_source or opts.client) and opts.account_key,"Sync ports/account required")
    return setmetatable({store=opts.store,data_source=opts.data_source,client=opts.client,account_key=opts.account_key,generation=opts.generation or 0},Sync)
end
function Sync._key(_,kind,id) return kind.."/"..tostring(id) end
-- Returns snapshot, or (nil, true) when no identity source exists at all (pure legacy fakes).
-- A configured DataSource is authoritative: its snapshot is required and never bypassed.
function Sync:_snapshot()
    if self.data_source then return self.data_source.session:snapshot(), false end
    if self.client and type(self.client.snapshot)=="function" then return self.client:snapshot(), false end
    return nil, true
end
function Sync:_history(cursor)
    if self.data_source then return self.data_source.progress:listHistory(cursor) end
    return self.client:history(cursor)
end
-- Common write boundary: a configured port's capability is authoritative for EVERY write path
-- (flushes and reading-triggered syncs alike). Denial leaves the local outbox intact.
function Sync:_writeProgress(intent)
    if self.data_source then
        local caps=self.data_source:capabilities()
        if not (type(caps)=="table" and type(caps.progress)=="table" and caps.progress.can_write==true) then
            return nil,{code="SYNC_UNVERIFIED",message="此資料來源不允許寫回網站進度",retryable=false,denied=true}
        end
        return self.data_source.progress:writeProgress(intent)
    end
    return self.client:visitChapter(intent)
end
function Sync:_checkAccount(allow_expired)
    local snapshot,no_identity_source=self:_snapshot()
    if no_identity_source then return true end
    if type(snapshot)~="table" then return err("ACCOUNT_CHANGED","無法確認目前帳號；請重新登入") end
    if not snapshot.account or snapshot.account.account_key~=self.account_key or snapshot.generation~=self.generation then
        return err("ACCOUNT_CHANGED","帳號或會話已改變；請重新開啟此操作")
    end
    if snapshot.account.auth_state=="EXPIRED" and not allow_expired then return err("AUTH_REQUIRED","會話已過期；本地斷點仍保留，請重新登入") end
    return true
end
function Sync:observe(position)
    local bound,binding_error=self:_checkAccount(true); if not bound then return nil,binding_error end
    if type(position)~="table" or not tostring(position.book_id or ""):match("^%d+$")
        or not tostring(position.chapter_key or ""):match("^/forum/%d+/%d+%.html$") then return err("INVALID_PROGRESS","無效閱讀位置") end
    local old,oe=self.store:get(self:_key("progress",position.book_id),{}); if not old then return nil,oe end
    local local_seq=tonumber(position.local_seq) or ((tonumber(old.local_seq) or 0)+1)
    local p={}; for k,v in pairs(position) do p[k]=v end; p.local_seq=local_seq
    local ok,e=self.store:put(self:_key("progress",position.book_id),p); if not ok then return nil,e end
    local base,be=self.store:get(self:_key("sync-base",position.book_id),{}); if not base then return nil,be end
    local intent={event_id=self.account_key..":"..tostring(position.book_id)..":"..local_seq,
        account_key=self.account_key,session_generation=self.generation,book_id=position.book_id,
        chapter_key=position.chapter_key,source_url=position.source_url,local_seq=local_seq,
        base_remote_fingerprint=base.fingerprint,status="pending",attempts=0}
    ok,e=self.store:put(self:_key("outbox",position.book_id),intent); if not ok then return nil,e end
    return p
end
function Sync:_remote(id)
    local bound,binding_error=self:_checkAccount(); if not bound then return nil,binding_error end
    local cursor,seen=nil,{}
    repeat
        local page,e=self:_history(cursor); if not page then return nil,e end
        for _,record in ipairs(page.items) do if record.book_id==id then return record end end
        cursor=page.next_cursor
        if cursor and seen[cursor] then return err("PARSE_CHANGED","網站記錄分頁形成循環") end
        if cursor then seen[cursor]=true end
    until not cursor
    -- /my/view may be a bounded list. Missing is unknown, never zero/deleted.
    return {book_id=id,precision="unknown",missing=true}
end
function Sync:reconcile(id)
    id=tostring(id)
    local bound,binding_error=self:_checkAccount(); if not bound then return nil,binding_error end
    local intent,ie=self.store:get(self:_key("outbox",id)); if ie then return nil,ie end
    if intent and intent.account_key~=self.account_key then return err("ACCOUNT_CHANGED","不能同步其他帳號的事件") end
    local remote,e=self:_remote(id); if not remote then return nil,e end
    local base,be=self.store:get(self:_key("sync-base",id),{}); if not base then return nil,be end
    if not intent then
        return {state=(base.fingerprint and remote.fingerprint~=base.fingerprint and not remote.missing) and "remote_changed" or "idle",remote=remote}
    end
    -- A new login for the same verified account may resume durable intent
    -- after a successful authenticated read. Never adopt another account's event.
    if intent.session_generation~=self.generation then
        local rebound,rebind_error=self:rebindPending(id); if not rebound then return nil,rebind_error end
        intent.session_generation=self.generation
    end
    if remote.chapter_key==intent.chapter_key then return {state="confirmed",remote=remote,intent=intent} end
    -- Product policy: actual local reading wins, including rereading an earlier
    -- chapter. Authenticated preloads may move the website without any reading.
    return {state="upload",remote=remote,intent=intent,reason="local_priority"}
end
function Sync:syncBook(id)
    id=tostring(id)
    local state,e=self:reconcile(id); if not state then return nil,e end
    if state.state=="idle" or state.state=="remote_changed" then return state end
    local intent=state.intent
    if state.state=="upload" then
        local bound,binding_error=self:_checkAccount(); if not bound then return nil,binding_error end
        local pending,pe=self.store:get(self:_key("outbox",id)); if pe then return nil,pe end
        if not pending or pending.local_seq~=intent.local_seq or pending.chapter_key~=intent.chapter_key then
            return {state="pending",remote=state.remote}
        end
        local wrote,we=self:_writeProgress({chapter_key=intent.chapter_key,source_url=intent.source_url or intent.chapter_key,book_id=id,title=""})
        -- A capability denial means NO write was attempted: never read back, never clear the outbox.
        if not wrote and we and we.denied then return nil,we end
        -- Writes with an uncertain response still require a readback before a
        -- retry. Never infer success from an HTTP status or local state.
        local remote,re=self:_remote(id)
        if not remote then return nil,re end
        if remote.chapter_key~=intent.chapter_key then
            if not wrote then return nil,we end
            return {state="pending_confirmation",remote=remote}
        end
        state.remote=remote
    end
    local latest,le=self.store:get(self:_key("outbox",id)); if le then return nil,le end
    if not latest or latest.local_seq~=intent.local_seq or latest.chapter_key~=intent.chapter_key then return {state="pending",remote=state.remote} end
    local ok,se=self.store:put(self:_key("sync-base",id),{fingerprint=intent.chapter_key,chapter_key=intent.chapter_key,confirmed_at=os.time(),precision="chapter"})
    if not ok then return nil,se end
    ok,se=self.store:remove(self:_key("outbox",id)); if not ok then return nil,se end
    return {state="synced",precision="chapter",remote=state.remote}
end
function Sync:acceptRemote(id,remote)
    local bound,binding_error=self:_checkAccount(); if not bound then return nil,binding_error end
    id=tostring(id)
    if not remote or remote.book_id~=id or not remote.chapter_key then return err("INVALID_PROGRESS","無法確認網站章節") end
    local _,pending_error=self.store:get(self:_key("outbox",id)); if pending_error then return nil,pending_error end
    local ok,e=self.store:put(self:_key("sync-base",id),{fingerprint=remote.chapter_key,chapter_key=remote.chapter_key,precision="chapter"})
    if not ok then return nil,e end
    return self.store:remove(self:_key("outbox",id))
end
function Sync:recordBase(id,remote)
    local bound,binding_error=self:_checkAccount(); if not bound then return nil,binding_error end
    id=tostring(id)
    local pending,pe=self.store:get(self:_key("outbox",id)); if pe then return nil,pe end
    if pending then return {state="pending"} end
    if not remote or remote.book_id~=id or not remote.chapter_key then return {state="unknown"} end
    return self.store:put(self:_key("sync-base",id),{fingerprint=remote.chapter_key,chapter_key=remote.chapter_key,precision="chapter"})
end
-- Signed-in chapter fetches move 最後觀看 themselves; adopt that state as the
-- base only when the site now points exactly at the chapter we fetched.
function Sync:adoptFetch(id,chapter_key)
    local bound,binding_error=self:_checkAccount(); if not bound then return nil,binding_error end
    id=tostring(id)
    local remote,e=self:_remote(id); if not remote then return nil,e end
    if remote.missing or remote.chapter_key~=chapter_key then return {state="unchanged"} end
    return self.store:put(self:_key("sync-base",id),{fingerprint=remote.fingerprint or remote.chapter_key,chapter_key=remote.chapter_key,precision="chapter"})
end
function Sync:remoteHistory(id) return self:_remote(tostring(id)) end
-- Explicit overwrite can resend a saved position after its old outbox was
-- confirmed. Do not call observe: this action must not alter exact local progress.
function Sync:queueLocal(id)
    local bound,binding_error=self:_checkAccount(); if not bound then return nil,binding_error end
    id=tostring(id)
    local position,pe=self.store:get(self:_key("progress",id)); if pe then return nil,pe end
    if not position then return err("NO_LOCAL_PROGRESS","这本书还没有本机阅读记录") end
    if not id:match("^%d+$") or tostring(position.book_id)~=id
        or not tostring(position.chapter_key or ""):match("^/forum/%d+/%d+%.html$") then
        return err("INVALID_PROGRESS","无效的本机阅读记录")
    end
    local pending,ie=self.store:get(self:_key("outbox",id)); if ie then return nil,ie end
    if pending and pending.account_key~=self.account_key then return err("ACCOUNT_CHANGED","不能同步其他账号的事件") end
    local seq=tonumber(position.local_seq) or 0
    if pending and (tonumber(pending.local_seq) or 0)>seq then return true end
    return self.store:put(self:_key("outbox",id),{event_id=self.account_key..":"..id..":"..seq,
        account_key=self.account_key,session_generation=self.generation,book_id=id,
        chapter_key=position.chapter_key,source_url=position.chapter_key,local_seq=seq,status="pending",attempts=0})
end
function Sync:resolveLocal(id)
    local queued,e=self:queueLocal(id); if not queued then return nil,e end
    return self:syncBook(id)
end
function Sync:rebindPending(id)
    local bound,binding_error=self:_checkAccount(); if not bound then return nil,binding_error end
    id=tostring(id)
    local intent,ie=self.store:get(self:_key("outbox",id)); if ie then return nil,ie end; if not intent then return {state="idle"} end
    if intent.account_key~=self.account_key then return err("ACCOUNT_CHANGED","不能綁定其他帳號的事件") end
    intent.session_generation=self.generation
    return self.store:put(self:_key("outbox",id),intent)
end
return Sync
