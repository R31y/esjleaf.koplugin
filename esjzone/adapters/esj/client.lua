local Routes=require("esjzone.adapters.esj.routes")
local Parser=require("esjzone.adapters.esj.parsers.pages")
local H=require("esjzone.adapters.esj.parsers.html")
local Capabilities=require("esjzone.adapters.esj.capabilities")
local Client={}; Client.__index=Client
local function err(code,message,retryable) return nil,{code=code,message=message,retryable=retryable or false} end
local function decode_json(text)
    local ok,json=pcall(require,"json"); if not ok then ok,json=pcall(require,"rapidjson") end
    if not ok then ok,json=pcall(require,"esjzone.infra.codec") end
    if not ok then return nil end
    local success,value=pcall(json.decode,text); if success and type(value)=="table" then return value end
end
function Client.new(opts)
    assert(opts and opts.http,"HTTP port required")
    local self=setmetatable({http=opts.http,store=opts.store,generation=0,remember=false,capabilities={}},Client)
    for k,v in pairs(Capabilities) do self.capabilities[k]=v end
    if opts.http.test_mode then
        for k,v in pairs(opts.capabilities or {history_write="visit_chapter",anonymous_fetch="yes",favorite_write="yes"}) do self.capabilities[k]=v end
    end
    return self
end
function Client:snapshot()
    return {schema_version=1,origin=self.http.origin,jar=self.http.jar:snapshot(),account=self.account,
        generation=self.generation,remember=self.remember,user_agent=self.http.user_agent,last_request=self.http.last_request,retry_until=self.http.retry_until}
end
function Client:restore(snapshot)
    if type(snapshot)~="table" or snapshot.schema_version~=1 or snapshot.origin~=self.http.origin
        or type(snapshot.jar)~="table" then return err("SESSION_INVALID","會話格式或來源不正確") end
    self.http.jar:load(snapshot.jar)
    self.account=snapshot.account
    if self.account and (type(self.account.account_key)~="string" or not self.account.account_key:match("^[%w_%-]+$")) then self.account=nil; self.http.jar:clear(); return err("SESSION_INVALID","無效帳號識別") end
    self.generation=tonumber(snapshot.generation) or 0; self.remember=snapshot.remember==true
    if self.account and self.account.auth_state=="EXPIRED" then self.http.jar:clear() end
    self.http.last_request=tonumber(snapshot.last_request)
    self.http.retry_until=tonumber(snapshot.retry_until)
    if type(snapshot.user_agent)=="string" and #snapshot.user_agent<512 and not snapshot.user_agent:find("[%z\r\n]") then self.http.user_agent=snapshot.user_agent end
    return true
end
function Client:_expire()
    if self.account then self.account.auth_state="EXPIRED" end
    self.http.jar:clear()
end
function Client:importSession(snapshot)
    if type(snapshot)~="table" or snapshot.schema_version~=1 or snapshot.origin~=self.http.origin
        or type(snapshot.jar or snapshot.cookies)~="table" then return err("SESSION_INVALID","只接受同站點的版本一會話 JSON") end
    local cookies=snapshot.jar or snapshot.cookies
    for _,c in ipairs(cookies) do
        if type(c)~="table" or (c.domain~="www.esjzone.cc" and c.domain~=".www.esjzone.cc" and c.domain~="esjzone.cc" and c.domain~=".esjzone.cc")
            or c.secure~=true or (c.expires and (not tonumber(c.expires) or tonumber(c.expires)<=os.time())) then return err("SESSION_INVALID","Cookie 來源、有效期或安全屬性不正確") end
    end
    local previous=self:snapshot()
    local ok,e=self:restore{schema_version=1,origin=snapshot.origin,jar=cookies,remember=true,user_agent=snapshot.user_agent,generation=self.generation+1}
    if not ok then return nil,e end
    local account,verify_error=self:validateSession()
    if not account then self:restore(previous); return nil,verify_error end
    return account
end
function Client:_transaction(fn)
    if self.busy then return err("BUSY","另一個網站交易正在進行",true) end
    self.busy=true
    local ok,value,e=pcall(fn)
    self.busy=false
    if not ok then return err("INTERNAL_ERROR","網站交易失敗；未記錄敏感回應") end
    return value,e
end
function Client:_request(path,body,token,anonymous)
    local headers={Referer=self.http.origin..path}
    if body~=nil then headers["Content-Type"]="application/x-www-form-urlencoded"; headers["X-Requested-With"]="XMLHttpRequest" end
    if token then headers.Authorization=token end
    local response,e=self.http:request{method=body~=nil and "POST" or "GET",path=path,body=body,headers=headers,anonymous=anonymous}
    if not response then if e and e.code=="AUTH_REQUIRED" then self:_expire() end; return nil,e end
    if H.loggedOut(response.body) or (response.final_path and response.final_path:match("^/my/login") and path~="/my/login") then
        self:_expire()
        return err("AUTH_REQUIRED","會話已過期，請重新登入")
    end
    -- An account that should be signed in got a visitor's page. Chapters are judged by _parsed().
    if not anonymous and body==nil and self.account and self.account.auth_state~="EXPIRED"
        and path~="/my/login" and not Routes.chapterKey(path) and H.signedOut(response.body) then
        self:_expire()
        return err("AUTH_REQUIRED","會話已過期，請重新登入")
    end
    return response
end
-- A page that does not parse because the site showed it to a visitor is an ended session, not a
-- changed page structure.
function Client:_parsed(response,value,e)
    if value==nil and (not e or e.code=="PARSE_CHANGED") and H.signedOut(response.body) then
        self:_expire()
        return err("AUTH_REQUIRED","會話已過期，請重新登入")
    end
    return value,e
end
function Client:_token(path)
    local response,e=self:_request(path,"plxf=getAuthToken"); if not response then return nil,e end
    local matches={}; for value in response.body:gmatch("<JinJing>([^<]+)</JinJing>") do matches[#matches+1]=value end
    if #matches~=1 or matches[1]:match("^%s*$") then return err("TOKEN_MISSING","未取得唯一有效的網站授權令牌") end
    return matches[1]
end
function Client:validateSession()
    local response,e=self:_request("/my/profile.html"); if not response then return nil,e end
    local account,pe=Parser.profile(response.body); if not account then if pe and pe.code=="AUTH_REQUIRED" then self:_expire() end; return nil,pe end
    account.origin=self.http.origin; account.session_generation=self.generation; account.auth_state="AUTHENTICATED"
    self.account=account; return account
end
function Client:login(email,password,remember)
    if type(email)~="string" or type(password)~="string" or email=="" or password=="" then return err("AUTH_REJECTED","請輸入郵箱和密碼") end
    return self:_transaction(function()
        local previous_account=self.account
        local function rejected_login(e)
            self.account=previous_account; self:_expire()
            return nil,e
        end
        self.account=nil; self.http.jar:clear(); self.generation=self.generation+1; self.remember=remember==true
        local response,e=self:_request("/my/login"); if not response then return rejected_login(e) end
        local token,te=self:_token("/my/login"); if not token then return rejected_login(te) end
        local body="email="..Routes.encode(email).."&pwd="..Routes.encode(password)..(remember and "&remember_me=on" or "")
        local headers={Referer=self.http.origin.."/my/login",Authorization=token,["Content-Type"]="application/x-www-form-urlencoded",["X-Requested-With"]="XMLHttpRequest"}
        response,e=self.http:request{method="POST",path="/inc/mem_login.php",headers=headers,body=body}
        if not response then return rejected_login(e) end
        local data=decode_json(response.body)
        if not data or tostring(data.status)~="200" then local _,ae=err("AUTH_REJECTED","網站未接受登入資料或回應格式異常"); return rejected_login(ae) end
        local account,ve=self:validateSession()
        if not account then return rejected_login(ve) end
        -- The profile page, not the login input, determines the identity.
        return account
    end)
end
function Client:logout()
    -- Remote revocation semantics unverified. Local logout is deterministic.
    self.http.jar:clear(); self.account=nil; self.remember=false; self.generation=self.generation+1
    return true
end
function Client:home() local r,e=self:_request("/"); if not r then return nil,e end; return self:_parsed(r,Parser.home(r.body)) end
local function cursor_path(cursor,base)
    if cursor==nil then return base end
    if type(cursor)=="number" or tostring(cursor):match("^%d+$") then return base.."/"..tostring(cursor) end
    local path=Routes.path(cursor)
    if path and path:sub(1,#base)==base then return path end
end
function Client:favorites(cursor)
    local path=cursor_path(cursor,"/my/favorite"); if not path then return err("INVALID_CURSOR","收藏頁碼不正確") end
    local r,e=self:_request(path); if not r then return nil,e end
    return self:_parsed(r,Parser.shelf(r.body,"favorite"))
end
function Client:history(cursor)
    local path=cursor_path(cursor,"/my/view"); if not path then return err("INVALID_CURSOR","記錄頁碼不正確") end
    local r,e=self:_request(path); if not r then return nil,e end; return self:_parsed(r,Parser.shelf(r.body,"history"))
end
function Client:list(opts,cursor)
    local path=type(cursor)=="string" and cursor:sub(1,1)=="/" and Routes.path(cursor) or Routes.list(opts,cursor)
    if not path or not path:match("^/list%-") then return err("INVALID_QUERY","分類、排序或頁碼不正確") end
    local r,e=self:_request(path); if not r then return nil,e end; return self:_parsed(r,Parser.list(r.body))
end
function Client:search(query,opts,cursor)
    local path=type(cursor)=="string" and cursor:sub(1,1)=="/" and Routes.path(cursor) or Routes.search(query,opts,cursor)
    if not path or not path:match("^/tags%-") then return err("INVALID_QUERY","請輸入搜尋詞並確認頁碼") end
    local r,e=self:_request(path); if not r then return nil,e end; return self:_parsed(r,Parser.list(r.body))
end
function Client:detail(id)
    id=tostring(id or ""); local path=Routes.detail(id)
    if not path then return err("INVALID_BOOK","作品識別不正確") end
    local r,e=self:_request(path); if not r then return nil,e end; return self:_parsed(r,Parser.detail(r.body,id))
end
function Client:chapter(entry,opts)
    opts=opts or {}; local path=Routes.chapterKey(entry.source_url or entry.chapter_key)
    if not path then return err("EXTERNAL_SOURCE","此章節為站外來源，尚未支援") end
    -- ESJ serves novel text only to signed-in members; fetching may update 最後觀看.
    if self.capabilities.chapter_fetch_side_effect=="unknown" then return err("UNSAFE_DOWNLOAD","尚未允許登入抓章") end
    return self:_transaction(function()
        local response,e=self:_request(path); if not response then return nil,e end
        local chapter,pe=self:_parsed(response,Parser.chapter(response.body,entry))
        if not chapter and pe and pe.code=="PASSWORD_REQUIRED" and opts.password then
            if type(opts.password)~="string" or #opts.password>1024 then return err("PASSWORD_REJECTED","章節密碼格式不正確") end
            local token,te=self:_token(path); if not token then return nil,te end
            local unlocked,ue=self.http:request{method="POST",path="/inc/forum_pw.php",body="pw="..Routes.encode(opts.password),
                headers={Authorization=token,Referer=self.http.origin..path,["Content-Type"]="application/x-www-form-urlencoded",["X-Requested-With"]="XMLHttpRequest"}}
            if not unlocked then return nil,ue end
            local data=decode_json(unlocked.body)
            if data and tostring(data.status)=="206" then return err("PASSWORD_REJECTED","章節密碼錯誤") end
            if not data or tostring(data.status)~="200" or type(data.html)~="string" or data.html=="" then return err("PASSWORD_UNLOCK_FAILED","網站未回傳有效的解鎖正文") end
            local fragment=data.html
            if not fragment:match('class=["\'][^"\']*forum%-content') then fragment='<div class="forum-content">'..fragment..'</div>' end
            chapter,pe=Parser.chapter(fragment,entry)
        end
        return chapter,pe
    end)
end
function Client:visitChapter(entry)
    if self.capabilities.history_write~="visit_chapter" then return err("SYNC_UNVERIFIED","網站章節寫回路徑仍待真實驗證；未宣告同步成功") end
    local path=Routes.chapterKey(entry.source_url or entry.chapter_key)
    if not path then return err("INVALID_CHAPTER","章節來源不正確") end
    local r,e=self:_request(path); if not r then return nil,e end
    local parsed,pe=self:_parsed(r,Parser.chapter(r.body,entry)); if not parsed then return nil,pe end
    return true
end
function Client:comments(path)
    if not Routes.chapterKey(path) and not Routes.bookID(path) then return err("INVALID_PATH","評論頁面不正確") end
    local r,e=self:_request(path); if not r then return nil,e end
    return self:_parsed(r,Parser.comments(r.body))
end
-- Post, then read the page back: success only when a new comment by this account appears.
function Client:postComment(path,text,reply_key)
    if type(text)~="string" or text:match("^%s*$") or #text>8000 then return err("INVALID_COMMENT","請輸入評論內容") end
    return self:_transaction(function()
        local before,e=self:comments(path); if not before then return nil,e end
        local token,te=self:_token(path); if not token then return nil,te end
        local body="content="..Routes.encode((H.escape(text):gsub("\r?\n","<br>"))).."&data="..Routes.encode(before.fields.data or "")
        if before.fields.forum_id then body=body.."&forum_id="..Routes.encode(before.fields.forum_id) end
        if reply_key then body=body.."&reply="..Routes.encode(reply_key) end
        local response,re=self.http:request{method="POST",path="/inc/forum_reply.php",body=body,headers={Authorization=token,
            Referer=self.http.origin..path,["Content-Type"]="application/x-www-form-urlencoded",["X-Requested-With"]="XMLHttpRequest"}}
        local data=response and decode_json(response.body)
        local after,ae=self:comments(path)
        if not after and ae and ae.code=="AUTH_REQUIRED" then
            ae={code="WRITE_UNCERTAIN",message="评论可能已发送，请刷新查看"}
        end
        if after then
            local known={}
            for _,c in ipairs(before.items) do known[c.id]=true end
            for _,c in ipairs(after.items) do
                if not known[c.id] and self.account and c.author==self.account.display_name then return after end
            end
        end
        if data and type(data.msg)=="string" and data.msg~="" then return err("COMMENT_REJECTED",data.msg) end
        if not response then return nil,re end
        if not after then return nil,ae end
        return err("WRITE_UNCERTAIN","評論送出後未能確認，請刷新查看")
    end)
end
function Client:asset(url,opts) return self.http:fetchAsset(url,opts) end
function Client:setFavorite(id,desired)
    if self.capabilities.favorite_write~="yes" then return err("WRITE_UNVERIFIED","收藏寫入尚待真實網站驗證") end
    return self:_transaction(function()
        local detail,e=self:detail(id); if not detail then return nil,e end
        if detail.is_favorite==nil then return err("PARSE_CHANGED","無法確認目前收藏狀態，未執行切換") end
        if detail.is_favorite==desired then return true end
        local path=Routes.detail(tostring(id)); local token,te=self:_token(path); if not token then return nil,te end
        local response,re=self.http:request{method="POST",path="/inc/mem_favorite.php",body="",headers={Authorization=token,Referer=self.http.origin..path,["Content-Type"]="application/x-www-form-urlencoded",["X-Requested-With"]="XMLHttpRequest"}}
        -- Even a timeout may have committed. Always read before deciding.
        local confirmed,ce=self:detail(id)
        if confirmed and confirmed.is_favorite==desired then return true end
        if not response then return nil,re end
        if not confirmed then return nil,ce end
        return err("WRITE_UNCERTAIN","收藏寫入未經讀回確認；請刷新後重試")
    end)
end
return Client
