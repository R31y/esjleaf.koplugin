-- Native, paginated KOReader controls; all network work enters through app.run.
-- luacheck: globals G_reader_settings
local UIManager=require("ui/uimanager")
local InputDialog=require("ui/widget/inputdialog")
local InfoMessage=require("ui/widget/infomessage")
local ConfirmBox=require("ui/widget/confirmbox")
local Trapper=require("ui/trapper")
local Codec=require("esjzone.infra.codec")
local Screens={}; Screens.__index=Screens
local CACHE_MAX_AGE=12*60*60
function Screens.new(opts) return setmetatable(opts,Screens) end
function Screens:showHostMenu(ges,swipe)
    local menu=self.plugin and self.plugin.ui and self.plugin.ui.menu
    if not menu or not menu.onShowMenu then return false end
    if swipe and (menu.activation_menu=="tap" or ges.direction~="south")
        or not swipe and menu.activation_menu=="swipe" then return false end
    menu:onShowMenu(menu._getTabIndexFromLocation and menu:_getTabIndexFromLocation(ges))
    return true
end
function Screens:showWindow(view)
    if self.exiting then
        if view.free then view:free() end
        return nil
    end
    self.windows=self.windows or setmetatable({}, {__mode="k"})
    self.windows[view]=true
    if view._menuZones then
        view.show_menu=function(ges,swipe) return self:showHostMenu(ges,swipe) end
        view:_menuZones()
    end
    UIManager:show(view)
    return view
end
function Screens:hasOpenWindows()
    for _, entry in ipairs(UIManager._window_stack or {}) do
        if self.windows and self.windows[entry.widget] then return true end
    end
    return false
end
function Screens:exit()
    if self.exiting then return end
    self.exiting=true
    self.cover_target=nil
    self.extending,self.extending_quiet=nil,nil
    local open={}
    for i=#(UIManager._window_stack or {}),1,-1 do
        local view=UIManager._window_stack[i].widget
        if self.windows and self.windows[view] then open[#open+1]=view end
    end
    for _,view in ipairs(open) do
        if view.close then view:close() else UIManager:close(view) end
        self.windows[view]=nil
    end
    self.library=nil
end
function Screens:closeAction()
    return {text="×",key="close",size=24,callback=function() self:exit() end}
end
function Screens:rootActions(actions)
    local result={}
    for _,action in ipairs(actions or {}) do result[#result+1]=action end
    result[#result+1]=self:closeAction()
    return result
end
function Screens:info(text)
    self:showWindow(InfoMessage:new{text=text})
end
function Screens:error(err)
    err=err or {code="UNKNOWN",message="操作失败"}
    self:info(err.message or err.user_message or "操作失败")
end
function Screens:task(fn,on_done)
    Trapper:wrap(function()
        local ok=pcall(fn)
        if on_done then on_done(ok) end
        -- Never display arbitrary exceptions containing server responses or secrets.
        if not ok then self:error{code="INTERNAL_ERROR",message="出错了，请重试"} end
    end)
end
-- Paint disk data before scheduling network work. Late refreshes may update the
-- cache, but cannot reopen a closed view or discard pages appended meanwhile.
function Screens:cachedView(kind,key,operation,render,options)
    options=options or {}
    local target=options.target
    local cached=not options.refresh and self.app:readCache(kind,key)
    local view=cached and render(cached,target) or target
    local visible=view and (view.books or view.sections)
    local expected_root=self.library
    local expected_account=self.app:account()
    expected_account=expected_account and expected_account.account_key
    local function load(background)
        if self.exiting then return end
        local account=self.app:account()
        if expected_account~=(account and account.account_key) then return end
        if view and view.closed or self.library~=expected_root then return end
        if background and self.app.worker and self.app.worker.busy then
            UIManager:scheduleIn(0.5,function() load(true) end); return
        end
        self:task(function()
            local value,e=self.app:cached(kind,key,operation,{quiet=background or options.quiet})
            if self.exiting or view and view.closed or self.library~=expected_root then return end
            if not value then
                if target then target.advance_pending=nil end
                if background or options.quiet or (e and e.code=="CANCELLED") then return end
                return self:error(e)
            end
            if background and (value.cache_state=="offline" or (view.books or view.sections)~=visible
                or view.books and value.items and #view.books>#value.items) then return end
            if background and options.retain_view then return end
            view=render(value,view)
        end)
    end
    if cached then
        local age=cached.fetched_at and os.time()-cached.fetched_at
        if not age or age<0 or age>=CACHE_MAX_AGE then UIManager:scheduleIn(0.2,function() load(true) end) end
    else load(false) end
    return view
end
function Screens:rootState(key,value)
    local account=self.app:account()
    key=(account and account.account_key or "anonymous")..":"..key
    self.root_states=self.root_states or {}
    if value then self.root_states[key]=value end
    return self.root_states[key]
end
function Screens:menu(title,items,options)
    options=options or {}
    local view=require("esjzone.ui.rows"):new{title=title,caption=options.caption,back=true,rows=items,
        empty_text=options.empty_text}
    self:showWindow(view)
    return view
end
function Screens:input(title,hint,submit,password,initial,english,multiline)
    local dialog
    dialog=InputDialog:new{
        title=title,input=initial or "",input_hint=hint,text_type=password and "password" or "text",
        allow_newline=multiline==true,
        buttons={{
            {text="取消",id="close",callback=function() UIManager:close(dialog) end},
            {text="确定",is_enter_default=true,callback=function()
                local value=dialog:getInputText()
                UIManager:close(dialog)
                submit(value)
            end},
        }},
    }
    if not self:showWindow(dialog) then return nil end
    dialog:onShowKeyboard()
    if english or password then
        local keyboard=dialog._input_widget and dialog._input_widget.keyboard
        if keyboard then
            local preferences=G_reader_settings
            local previous=preferences:readSetting("keyboard_layout")
            keyboard:setKeyboardLayout("en")
            local on_close=dialog.onCloseWidget
            dialog.onCloseWidget=function(widget,...)
                if previous then preferences:saveSetting("keyboard_layout",previous)
                else preferences:delSetting("keyboard_layout") end
                return on_close(widget,...)
            end
        end
    end
    return dialog
end
-- Read-modify-write callers must not save after a failed read: that would reset every setting.
function Screens:preferences()
    local prefs,e=self.app.store:getPreferences()
    return prefs or {},e
end
-- `committed` is the last persisted state: a failed save restores `prefs` from it, so an earlier
-- failed toggle is never persisted later by an unrelated successful one.
local function replaceContents(target,source)
    for k in pairs(target) do target[k]=nil end
    for k,v in pairs(require("esjzone.domain.util").copy(source)) do target[k]=v end
end
function Screens:savePreferences(prefs,read_error,committed)
    local ok,e
    if read_error then e=read_error else ok,e=self.app.store:setPreferences(prefs) end
    if committed then
        if ok then replaceContents(committed,prefs) else replaceContents(prefs,committed) end
    end
    if not ok then return nil,e end
    return true
end
function Screens:coverService()
    if not self.cover_service then
        self.cover_service=require("esjzone.services.covers").new{root=self.app.root.."/cache/covers",http=self.app.client.http}
    end
    return self.cover_service
end
-- Second value is false when the cache could not be read, so callers never write it back.
function Screens:coverURLs()
    local urls=self.app.store:getAllCoverUrls()
    return urls or {},urls~=nil
end
-- Remember cover URLs seen on any listing so shelves rarely need a detail lookup.
function Screens:rememberCovers(books)
    local urls,readable=self:coverURLs()
    if not readable then return end
    local changed=nil
    for _,book in ipairs(books or {}) do
        if book.book_id and book.cover_url and urls[book.book_id]~=book.cover_url then
            urls[book.book_id]=book.cover_url; changed=changed or {}; changed[book.book_id]=book.cover_url
        end
    end
    if changed then self.app.store:setCoverUrls(changed) end
end
-- Each cover runs in its own subprocess (default 16 at once) so they download in
-- parallel; finished covers are shown together on the next 0.3 s poll. Children
-- only report the resolved URL; the parent is the single writer of the URL cache.
function Screens:loadCovers(books,view,on_done,priorities)
    if self:preferences().covers==false or view.closed then return end
    local ffiutil=require("ffi/util")
    local covers,urls=self:coverService(),self:coverURLs()
    self.cover_failed=self.cover_failed or {}
    self.cover_jobs=self.cover_jobs or {}
    if self.cover_target and (self.cover_target.view~=view or self.cover_target.page~=view.page) then self.cover_failed={} end
    priorities=priorities or {}
    self.cover_target={books=books,view=view,page=view.page,on_done=on_done,priorities=priorities}
    local limit=tonumber(self:preferences().cover_concurrency) or 16
    local running=0
    for _ in pairs(self.cover_jobs) do running=running+1 end
    local client=self.app.client
    local active_priority,needed=nil,{}
    for _,book in ipairs(books) do
        local id=book.book_id
        book.cover_url=book.cover_url or urls[id] or nil
        if id then
            needed[id]=(self.cover_failed[id] or 0)<3 and
                (book.cover_url and not covers:peek(book) or not book.cover_url and urls[id]==nil)
            if needed[id] or self.cover_jobs[id] then
                active_priority=math.min(active_priority or math.huge,priorities[id] or 1)
            end
        end
    end
    for _,book in ipairs(books) do
        local id=book.book_id
        if running<limit and id and needed[id] and not self.cover_jobs[id] and (priorities[id] or 1)==active_priority then
            local known=book.cover_url
            local pid,fd=ffiutil.runInSubProcess(function(_,write_fd)
                local url,status=known,nil
                if not url then
                    local detail=client:detail(id)
                    url=detail and detail.cover_url
                    if not detail then status="!" end
                end
                local receipt
                if url then
                    local cover={book_id=id,cover_url=url}
                    covers:fetch{cover}
                    receipt=covers:verification(cover)
                end
                ffiutil.writeToFD(write_fd,Codec.encode{url=status or url or "",verified=receipt},true)
            end,true)
            if pid then self.cover_jobs[id]={pid=pid,fd=fd}; running=running+1 end
        end
    end
    if running>0 and not self.cover_poll then
        self.cover_poll=function() self:pollCovers() end
        UIManager:scheduleIn(0.3,self.cover_poll)
    end
end
function Screens:pollCovers()
    local ffiutil=require("ffi/util")
    local covers,urls,changed=self:coverService(),nil,false
    local urls_readable,url_changes=true,nil
    local ready={}
    for id,job in pairs(self.cover_jobs) do
        if ffiutil.isSubProcessDone(job.pid) then
            local ok,packet=pcall(Codec.decode,ffiutil.readAllFromFD(job.fd) or "")
            local url=ok and type(packet)=="table" and type(packet.url)=="string" and packet.url or "!"
            self.cover_jobs[id]=nil
            if not urls then urls,urls_readable=self:coverURLs() end
            -- "!" means the lookup itself failed, so it remains eligible for a bounded retry.
            if url=="!" then self.cover_failed[id]=(self.cover_failed[id] or 0)+1; changed=changed or true; goto continue end
            if urls[id]~=(url~="" and url or false) then
                urls[id]=url~="" and url or false; changed="urls"
                url_changes=url_changes or {}; url_changes[id]=urls[id]
            end
            local book={book_id=id,cover_url=url}
            local path=url~="" and covers:accept(book,packet.verified)
            if url~="" and not path then
                self.cover_failed[id]=(self.cover_failed[id] or 0)+1
            else self.cover_failed[id]=nil; if url~="" then ready[id]=true end end
            changed=changed or true
        end
        ::continue::
    end
    if changed=="urls" and urls_readable then self.app.store:setCoverUrls(url_changes) end
    local target=self.cover_target
    if changed and target and not target.view.closed then
        urls=self:coverURLs()
        for _,book in ipairs(target.books) do book.cover_url=book.cover_url or urls[book.book_id] or nil end
        if target.on_done then target.on_done()
        elseif next(ready) then
            if target.view.refreshCovers then target.view:refreshCovers(ready) else target.view:refresh() end
        end
    end
    -- Refill free slots immediately instead of waiting for the slowest image in
    -- the whole batch. A failed image gets two more attempts, not a session ban.
    if changed and target and not target.view.closed then self:loadCovers(target.books,target.view,target.on_done,target.priorities) end
    if next(self.cover_jobs) then
        UIManager:scheduleIn(0.3,self.cover_poll)
    else
        self.cover_poll=nil
    end
end
function Screens:nav(active)
    return {active=active,items={
        {key="shelf",text="书架",callback=function() self:bookList("favorites") end},
        {key="discover",text="首页",callback=function() self:discovery() end},
        {key="browse",text="分类",callback=function() self:browse() end},
        {key="me",text="我的",callback=function() self:more() end},
    }}
end
function Screens:showRoot(view)
    if self.exiting then view:free(); return nil end
    local old=self.library
    self.library=view
    self:showWindow(view)
    if old and old~=view then old:close() end
    return view
end
function Screens:searchAction()
    return {text="搜索",callback=function() self:search() end}
end
local SHELF_TABS={{"favorites","收藏"},{"history","记录"},{"local","已下载"}}
-- Cover grid. Root shelves (favorites/history/local) get the bottom navigation.
function Screens:libraryView(options)
    local Library=require("esjzone.ui.library")
    local state=options.restore_state and options.state_key and self:rootState(options.state_key)
    if state and state.fetched_at and os.time()-state.fetched_at<CACHE_MAX_AGE then
        options.books,options.page,options.on_next,options.total_books=state.books,state.page,state.on_next,state.total_books
        options.fetched_at=state.fetched_at
    end
    local tab=options.tab
    local shelf=tab=="favorites" or tab=="history" or tab=="local"
    if shelf then
        options.title="书架"
        local chips={}
        for _,t in ipairs(SHELF_TABS) do
            local key=t[1]
            chips[#chips+1]={text=t[2],active=key==tab,callback=function()
                if key=="local" then self:localLibrary() else self:bookList(key) end
            end}
        end
        options.chip_rows={chips}
        options.caption=nil
        options.subtitle=nil
        options.nav=self:nav("shelf")
        if tab=="local" and #(options.books or {})>0 then
            options.chip_action={text="管理",callback=function() self:manageDownloads(options.books) end}
        end
    elseif options.nav_key then
        options.nav=self:nav(options.nav_key)
    else
        options.back=true
    end
    if options.nav and options.nav.active=="discover" then options.actions=self:rootActions(options.actions) end
    if not shelf then options.caption=options.caption or options.subtitle end
    options.on_select=options.on_select or function(book) self:detail(book) end
    local seen=self.app.store:getSeenUpdates() or {}
    for _,book in ipairs(options.books or {}) do
        if book.has_update and seen[book.book_id]==book.latest_title then book.has_update=false end
    end
    local show_covers=self:preferences().covers~=false
    local urls,covers=self:coverURLs(),self:coverService()
    options.cover_path=function(book)
        if not show_covers then return nil end
        book.cover_url=book.cover_url or urls[book.book_id]
        local url=book.cover_url
        if not url then return nil end
        return covers:cached(book,true)
    end
    options.on_load_covers=function(books,view)
        -- Finish the visible screen before spending slots on either following
        -- screen. Each tier retains bounded retries so one bad cover cannot stall all.
        local pending,priorities={},{}
        for _,book in ipairs(books) do pending[#pending+1]=book; if book.book_id then priorities[book.book_id]=1 end end
        for offset=1,2 do
            for i=(view.page+offset-1)*view.page_size+1,math.min((view.page+offset)*view.page_size,#view.books) do
                local book=view.books[i]
                pending[#pending+1]=book; if book.book_id then priorities[book.book_id]=offset+1 end
            end
        end
        self:loadCovers(pending,view,nil,priorities)
    end
    local view
    local account=self.app:account()
    local owner=account and account.account_key
    options.on_close=function()
        local current=self.app:account()
        if options.state_key and owner==(current and current.account_key) then self:rootState(options.state_key,
            {books=view.books,page=view.page,on_next=view.on_next,total_books=view.total_books,fetched_at=view.fetched_at}) end
        if self.library==view then self.library=nil end
    end
    view=Library:new(options)
    if options.nav then return self:showRoot(view) end
    self:showWindow(view)
    return view
end
function Screens:home()
    if self.app:account() then return self:bookList("favorites") end
    return self:libraryView{nav_key="discover",title="首页",books={},
        empty_title="你的下一本故事",
        empty_text="登录 ESJ Zone，浏览推荐、收藏与观看记录。\n已下载的小说可以离线继续阅读。",
        empty_action={text="登录 ESJ Zone",callback=function() self:login() end}}
end
function Screens:more()
    local prefs,prefs_err=self:preferences()
    local prefs_committed=require("esjzone.domain.util").copy(prefs)
    local account=self.app:account()
    local K=require("esjzone.ui.kit")
    local function card(width)
        local name=account and (account.display_name or "ESJ 帐号") or "未登录"
        local state=not account and "登录后同步收藏与观看记录" or account.auth_state=="EXPIRED"
            and "登录已过期" or "已登录"
        return require("ui/widget/verticalgroup"):new{align="left",K.vspace(K.px(14)),
            K.text(name,{size=26,bold=true,title=true,width=width}),K.vspace(K.px(4)),
            K.text(state,{size=14,color=K.MUTED,width=width}),K.vspace(K.px(14)),K.rule(width,{color=K.BLACK})}
    end
    local view
    view=require("esjzone.ui.rows"):new{title="我的",card=card,nav=self:nav("me"),rows={
        {section=true,text="阅读"},
        {text="下载任务",callback=function() self:jobs() end},
        {key="sync_progress",text="用本机进度覆盖网站",button=true,callback=function() self.plugin:overwriteLocalProgress() end},
        {section=true,text="设置"},
        {text="封面",value=prefs.covers==false and "已隐藏" or "显示",callback=function()
            prefs.covers=prefs.covers==false
            local ok,e=self:savePreferences(prefs,prefs_err,prefs_committed)
            -- Rebuild from a fresh read, so a transient read error does not outlive this screen.
            if not ok then self:more(); return self:error(e) end
            self:more()
        end},
        {text="封面并发",value=(tonumber(prefs.cover_concurrency) or 16).." 张",callback=function()
            local next_value={[4]=8,[8]=16,[16]=4}
            prefs.cover_concurrency=next_value[tonumber(prefs.cover_concurrency) or 16] or 16
            local ok,e=self:savePreferences(prefs,prefs_err,prefs_committed)
            -- Rebuild from a fresh read, so a transient read error does not outlive this screen.
            if not ok then self:more(); return self:error(e) end
            self:more()
        end},
        {text="预加载章节",value="前后各 "..(tonumber(prefs.preload) or 1).." 章",callback=function()
            prefs.preload=((tonumber(prefs.preload) or 1)+1)%4
            local ok,e=self:savePreferences(prefs,prefs_err,prefs_committed)
            -- Rebuild from a fresh read, so a transient read error does not outlive this screen.
            if not ok then self:more(); return self:error(e) end
            self:more()
        end},
        {text="记住密码",value=prefs.remember_password==false and "关" or "开",callback=function()
            prefs.remember_password=prefs.remember_password==false
            local ok,e=self:savePreferences(prefs,prefs_err,prefs_committed)
            -- Rebuild from a fresh read, so a transient read error does not outlive this screen.
            if not ok then self:more(); return self:error(e) end
            if not prefs.remember_password then self.app:clearCredentials() end
            self:more()
        end},
        {text=account and "账号" or "登录 ESJ Zone",callback=function()
            if account then self:account() else self:login() end end},
    },on_close=function() if self.library==view then self.library=nil end end}
    return self:showRoot(view)
end
function Screens:account()
    local account=self.app:account()
    local title=account and ("账号："..(account.display_name or "ESJ 账号")) or "账号：未登录"
    if account and account.auth_state=="EXPIRED" then title=title.." · 已过期" end
    self:menu(title,{
        {text="重新登录",callback=function() self:login() end},
        {text="检查登录状态",callback=function() self:task(function()
            local value,e=self.app:run("检查中…",function(c) return c:validateSession() end)
            if value then self:info("登录有效") else self:error(e) end
        end) end},
        {text="导入登录信息",callback=function()
            self:input("文件路径","",function(path)
                self:importSession(path)
            end)
        end},
        {text="退出登录",callback=function()
            self:showWindow(ConfirmBox:new{text="确定退出登录？",ok_callback=function()
                local ok,e=self.app:logout(); if ok then self:info("已退出") else self:error(e) end
            end})
        end},
    })
end
function Screens:login()
    self:input("邮箱","",function(email)
        self:input("密码","",function(password)
            self:task(function()
                local value,e=self.app:run("登录中…",function(c) return c:login(email,password,true) end)
                -- Unreadable preferences must not count as consent to store the password.
                local login_prefs,login_prefs_err=self:preferences()
                if value and not login_prefs_err and login_prefs.remember_password~=false then self.app:saveCredentials(email,password) end
                password=nil; email=nil
                if value then self:home() else self:error(e) end
            end)
        end,true)
    end,false,nil,true)
end
function Screens:importSession(path)
    self:task(function()
        local f=io.open(path,"rb")
        if not f then return self:error{code="NOT_FOUND",message="无法打开文件"} end
        local raw=f:read(65537); f:close()
        if not raw or #raw>65536 then return self:error{code="STORAGE_INVALID",message="文件过大"} end
        local ok,snapshot=pcall(require("esjzone.infra.codec").decode,raw)
        raw=nil -- luacheck: ignore 311 (release imported session bytes promptly)
        if not ok then return self:error{code="STORAGE_INVALID",message="文件格式错误"} end
        local value,e=self.app:run("导入中…",function(c)
            if not c.importSession then return nil,{code="UNSUPPORTED",message="此版本尚不支持导入格式"} end
            return c:importSession(snapshot)
        end)
        snapshot=nil
        if value then self.app:clearCredentials(); self:info("导入成功") else self:error(e) end
    end)
end
function Screens:books(title,page,on_next,options)
    options=options or {}
    options.fetched_at=page.fetched_at or os.time()
    if page.cache_state=="offline" then title=title end
    options.title=options.title or title
    options.caption=options.caption or title
    local books,seen={},{}
    for _,source in ipairs({options.previous_books or {},page.items or {}}) do
        for _,book in ipairs(source) do
            local id=book.book_id or book.canonical_url or book.title
            if not seen[id] then books[#books+1]=book; seen[id]=true end
        end
    end
    options.books=books
    self:rememberCovers(books)
    options.page=options.initial_page or 1
    options.empty_title=options.empty_title or "没有找到作品"
    options.empty_text=options.empty_text or "换一个关键词、分类或书架再试试。"
    -- Prefetch (explicit=false) runs quietly; an explicit next-page request shows progress.
    if page.next_cursor and on_next then options.on_next=function(view,explicit)
        if self.extending then return end
        self.extending,self.extending_quiet=view,not explicit
        on_next(page.next_cursor,books,view and view.page or math.floor(#books/12)+1)
    end end
    if page.page_count and page.page_count>1 then
        options.total_books=math.max(#books,page.page_count*#(page.items or {}))
    end
    if page.page_count and page.page_count>1 and options.caption~="" then
        options.caption=options.caption.." · 网站 "..(page.page_number or 1).."/"..page.page_count.." 页"
    end
    -- The next website page is appended to the open list, keeping the reader's screen.
    local target=self.extending
    self.extending,self.extending_quiet=nil,nil
    if target and not target.closed then
        target.on_next,target.caption,target.fetched_at=options.on_next,options.caption,options.fetched_at
        target:updateBooks(books)
        return target
    end
    return self:libraryView(options)
end
function Screens:bookList(kind,cursor,previous_books,initial_page,refresh)
    if not self.app:account() then
        return self:libraryView{tab=kind,books={},empty_title="登录后查看书架",
            empty_text="收藏与网站观看记录需要登录 ESJ Zone。\n已下载的小说在“已下载”中离线阅读。",
            empty_action={text="登录 ESJ Zone",callback=function() self:login() end}}
    end
    local target,quiet=self.extending,self.extending_quiet
    self.extending,self.extending_quiet=nil,nil
    local function render(page,view)
        self.extending=view
        return self:books(kind=="favorites" and "我的收藏" or "网站观看记录",page,function(next_cursor,books,next_page)
            self:bookList(kind,next_cursor,books,next_page)
        end,{tab=kind,title="书架",previous_books=previous_books,initial_page=initial_page,
            state_key=kind,restore_state=not refresh and not cursor,
            actions={self:searchAction()},
            empty_title=kind=="favorites" and "还没有收藏" or "还没有观看记录",
            empty_text="在首页打开作品并加入收藏，就会出现在这里。"})
    end
    return self:cachedView(kind,tostring(cursor),function(c) return c[kind](c,cursor) end,render,
        {target=target,quiet=quiet,refresh=refresh})
end
local function section_label(title)
    return (title:gsub("熱門推薦","热门推荐"):gsub("上週最熱門","上周最热门"):gsub("翻譯小說","翻译"):gsub("原創","原创")
        :gsub("最新更新（(.-)）","最新更新 · %1"))
end
function Screens:discovery()
    if not self.app:account() then return self:home() end
    local view
    view=require("esjzone.ui.feed"):new{title="首页",caption="正在读取…",nav=self:nav("discover"),
        restore_page=(self:rootState("home") or {}).page or 1,
        actions=self:rootActions{self:searchAction()},
        cover_path=function(book)
            if self:preferences().covers==false then return nil end
            return (self:coverService():cached(book,true))
        end,
        on_load_covers=function(books,v)
            local all,priorities={},{}
            for _,book in ipairs(books) do
                if book.book_id then all[#all+1]=book; priorities[book.book_id]=1 end
            end
            for _,section in ipairs(v.sections or {}) do
                for _,book in ipairs(section.items or {}) do
                    if book.book_id and not priorities[book.book_id] then all[#all+1]=book; priorities[book.book_id]=2 end
                end
            end
            self:loadCovers(all,v,nil,priorities)
        end,
        on_select=function(book) self:detail(book) end,
        on_close=function()
            self:rootState("home",{page=view.page})
            if self.library==view then self.library=nil end
        end}
    self:showRoot(view)
    self:loadDiscovery(view)
    return view
end
function Screens:loadDiscovery(view,refresh)
    return self:cachedView("home","home",function(c) return c:home() end,function(home)
        if view.closed then return end
        if #(home.sections or {})==0 then return self:error{code="PARSE_CHANGED",message="无法识别首页区块"} end
        -- Featured picks, then the compact rankings, then the update streams.
        local function rank(section)
            if section.title:find("熱門推薦",1,true) then return 1 end
            if section.title:find("翻譯小說）",1,true) and section.title:find("最新更新",1,true) then return 2 end
            if section.title:find("上週最熱門",1,true) then return 3 end
            return 4
        end
        local ordered={}
        for n,section in ipairs(home.sections) do ordered[n]={section=section,n=n} end
        table.sort(ordered,function(a,b)
            if rank(a.section)~=rank(b.section) then return rank(a.section)<rank(b.section) end
            return a.n<b.n
        end)
        local sections={}
        for _,section in ipairs(home.sections) do self:rememberCovers(section.items) end
        for _,item in ipairs(ordered) do
            local source,label=item.section,section_label(item.section.title)
            -- Home shows featured, latest translated and last week's ranking only.
            if rank(source)==4 then break end
            local kind=source.kind or "covers"
            sections[#sections+1]={title=label,kind=kind,items=source.items,on_more=function()
                self:books(label,{items=source.items},nil,{caption="首页 · "..#source.items.." 本"})
            end}
        end
        view.caption=home.cache_state=="offline" and "离线" or nil
        if view.restore_page then view.page=view.restore_page; view.restore_page=nil end
        view:updateSections(sections)
        return view
    end,{target=view,refresh=refresh})
end
function Screens:search(query,opts,cursor,previous_books,initial_page)
    if not query then
        local store=self.app:accountStore() or self.app.store
        local view
        local function rows()
            local recent=store:getSearchHistory() or {}
            local items={{text="输入关键词搜索",bold=true,callback=function()
                self:input("搜索","书名或关键词",function(q)
                    q=q:match("^%s*(.-)%s*$")
                    if q~="" then view:close(); self:search(q) end
                end)
            end}}
            if #recent>0 then items[#items+1]={section=true,text="最近搜索"} end
            for _,q in ipairs(recent) do
                local keyword=q
                items[#items+1]={text=keyword,callback=function() view:close(); self:search(keyword) end,
                    remove_callback=function()
                        local saved_list,re=store:getSearchHistory()
                        if not saved_list then self:error(re); return end
                        local remaining={}
                        for _,saved in ipairs(saved_list) do
                            if saved~=keyword then remaining[#remaining+1]=saved end
                        end
                        local ok,e=store:setSearchHistory(remaining)
                        if not ok then self:error(e); return end
                        if not view.closed then view.rows=rows(); view:refresh() end
                    end}
            end
            return items
        end
        view=self:menu("搜索",rows())
        return view
    end
    local store=self.app:accountStore() or self.app.store
    -- Unreadable history is left alone rather than replaced by this single query.
    local recent=store:getSearchHistory()
    if recent then
        local next_recent={query}
        for _,q in ipairs(recent) do if q~=query and #next_recent<12 then next_recent[#next_recent+1]=q end end
        store:setSearchHistory(next_recent)
    end
    self:task(function()
        local page,e=self.app:cached("search",query..tostring(cursor),function(c) return c:search(query,opts or {},cursor) end,{quiet=self.extending_quiet})
        if not page then
            local quiet,view=self.extending_quiet,self.extending
            self.extending,self.extending_quiet=nil,nil
            if view then view.advance_pending=nil end
            if quiet or (e and e.code=="CANCELLED") then return end
            return self:error(e)
        end
        self:books("“"..query.."”",page,function(next_cursor,books,next_page) self:search(query,opts,next_cursor,books,next_page) end,
            {title="搜索结果",previous_books=previous_books,initial_page=initial_page})
    end)
end
local CATEGORIES={{"0","全部"},{"1","日轻"},{"2","原创"},{"3","韩轻"}}
local SORTS={"最新更新","最新上架","最高评分","最多观看","最多文章","最多讨论","最多收藏","最多字数"}
function Screens:browse(opts)
    opts=opts or self.browse_opts or {category="0",sort="1"}
    self.browse_opts=opts
    self:list(opts)
end
function Screens:list(opts,cursor,previous_books,initial_page,refresh)
    local categories,sorts,label={},{},"全部"
    for _,cat in ipairs(CATEGORIES) do
        local value=cat[1]
        if value==opts.category then label=cat[2] end
        categories[#categories+1]={text=cat[2],active=opts.category==value,callback=function()
            self:browse{category=value,sort=opts.sort} end}
    end
    for i,name in ipairs(SORTS) do
        local value=tostring(i)
        sorts[#sorts+1]={text=name,active=opts.sort==value,callback=function()
            self:browse{category=opts.category,sort=value} end}
    end
    local target,quiet=self.extending,self.extending_quiet
    self.extending,self.extending_quiet=nil,nil
    return self:cachedView("list",opts.category..opts.sort..tostring(cursor),function(c) return c:list(opts,cursor) end,function(page,view)
        self.extending=view
        return self:books(label.." · "..(SORTS[tonumber(opts.sort)] or ""),page,function(next_cursor,books,next_page)
            self:list(opts,next_cursor,books,next_page) end,
            {title="分类",caption="",nav_key="browse",hide_meta=true,chip_rows={categories,sorts},
             state_key="list:"..opts.category..":"..opts.sort,restore_state=not refresh and not cursor,
             actions={self:searchAction()},
             previous_books=previous_books,initial_page=initial_page})
    end,{target=target,quiet=quiet,refresh=refresh})
end
-- Opening a book counts as seeing its latest chapter: its shelf update badge clears.
function Screens:markSeen(book)
    if not book.book_id or not book.latest_title then return end
    local seen=self.app.store:getSeenUpdates()
    if seen and seen[book.book_id]==book.latest_title then return end
    if seen then
        self.app.store:setSeenUpdate(book.book_id,book.latest_title)
    end
    if book.has_update then book.has_update=false; if self.library and not self.library.closed then self.library:refresh() end end
end
function Screens:detail(book,fallback,refresh)
    self:markSeen(book)
    if fallback and not self.app:readCache("detail",book.book_id) then return fallback() end
    return self:cachedView("detail",book.book_id,function(c) return c:detail(book.book_id) end,function(detail,old_view)
        detail.cover_url=detail.cover_url or book.cover_url
        if old_view and not old_view.closed then old_view:close() end
        return self:showDetail(detail)
    end,{refresh=refresh,retain_view=true})
end
function Screens:localProgress(book)
    local store=self.app:accountStore()
    local progress=store and store:getProgress(book.book_id)
    if not progress then return nil end
    for _,entry in ipairs(book.entries or {}) do
        if entry.chapter_key==progress.chapter_key then return entry,progress end
    end
    return nil,progress
end
function Screens:showDetail(book)
    local Detail=require("esjzone.ui.book_detail")
    local covers=self:coverService()
    local show_covers=self:preferences().covers~=false
    local entry,progress=self:localProgress(book)
    local view
    view=Detail:new{book=book,cover_path=show_covers and (covers:cached(book,true)) or nil,
        read_label=entry and ("继续阅读 · "..entry.title) or progress and "继续阅读" or "开始阅读",
        on_catalog=function() self:catalog(book) end,
        on_read=function() self:continueLocal(book) end,
        on_download=function() self:pickChapters(book) end,
        on_comments=function() self:comments(book.title,require("esjzone.adapters.esj.routes").detail(book.book_id)) end,
        on_actions=function() self:detailActions(book) end,
        on_summary=function()
            local TextViewer=require("ui/widget/textviewer")
            self:showWindow(TextViewer:new{title=book.title,text=(book.summary or "暂无简介").."\n\n"..(book.canonical_url or "")})
        end}
    self:showWindow(view)
    if show_covers and book.cover_url and not view.cover_path then
        self:loadCovers({book},view,function() view:setCover((covers:cached(book,true))) end)
    end
    return view
end
function Screens:continueLocal(book)
    local store=self.app:accountStore()
    if store then
        local publications=store:listPublications(book.book_id) or {}
        local progress=store:getProgress(book.book_id)
        local chosen
        for _,pub in ipairs(publications) do
            if pub.book_id==book.book_id then
                chosen=chosen or pub
                if progress and pub.revision==progress.publication_revision then chosen=pub; break end
            end
        end
        if chosen then
            local ok,e=self.plugin:readerPort():open(chosen,{user_initiated=true})
            if not ok then self:error(e) end
            return
        end
    end
    for _,entry in ipairs(book.entries or {}) do if entry.kind=="chapter" then return self:read(book,{entry},true) end end
    self:error{code="NOT_FOUND",message="暂无可读章节"}
end
function Screens:detailActions(book)
    self:menu(book.title,{
        {text="刷新目录与详情",callback=function() self:detail(book,nil,true) end},
        {section=true,text="同步"},
        {text="从网站进度继续",callback=function() self:continueRemote(book) end},
        {text="阅读进度",callback=function() self:syncStatus(book) end},
        {section=true,text="下载"},
        {text="下载整本 EPUB",callback=function() self:download(book,book.entries) end},
        {text="更新已下载内容",callback=function() self:download(book,book.entries,{refresh=true}) end},
        {section=true,text="收藏"},
        {text=book.is_favorite==true and "取消收藏" or "加入收藏",callback=function() self:favorite(book,book.is_favorite~=true) end},
    })
end
function Screens:favorite(book,desired)
    self:task(function()
        local value,e=self.app:run("处理中…",function(c) return c:setFavorite(book.book_id,desired) end)
        if value then
            -- A deliberate favorite edit refreshes that shelf immediately instead
            -- of leaving the user's own change hidden for the normal cache period.
            local state=self:rootState("favorites")
            if state then state.fetched_at=0 end
            self:bookList("favorites",nil,nil,nil,true)
        else self:error(e) end
    end)
end
function Screens:downloadedKeys(book_id)
    local store=self.app:accountStore()
    local keys={}
    for _,pub in ipairs(store and store:listPublications(book_id) or {}) do
        if tostring(pub.book_id)==tostring(book_id) then for _,entry in ipairs(pub.entries or {}) do keys[entry.chapter_key]=true end end
    end
    return keys
end
function Screens:catalog(book,query)
    local current=self:localProgress(book)
    local downloaded=self:downloadedKeys(book.book_id)
    local items={{text=query and ("筛选：“"..query.."” · 点此更换") or "在目录中搜索",bold=true,callback=function()
        self:input("目录搜索","标题关键词",function(q) self:catalog(book,q~="" and q or nil) end) end}}
    local volume
    for _,entry in ipairs(book.entries or {}) do
        if entry.kind~="volume" and (not query or (entry.title or ""):find(query,1,true)) then
            if entry.volume_title and entry.volume_title~="" and entry.volume_title~=volume then
                volume=entry.volume_title; items[#items+1]={section=true,text=volume}
            end
            local chapter=entry
            items[#items+1]={text=chapter.title or "未命名章节",bold=current==chapter,
                value=current==chapter and "读到这里" or downloaded[chapter.chapter_key] and "已下载" or chapter.kind=="external" and "站外" or nil,
                callback=chapter.kind=="chapter" and function() self:read(book,{chapter},true) end or nil}
        end
    end
    self:menu(book.title,items,{caption="目录",empty_text="没有匹配的章节"})
end
function Screens:comments(title,path)
    self:task(function()
        local page,e=self.app:run("加载中…",function(c) return c:comments(path) end)
        if not page then return self:error(e) end
        self:showComments(title,path,page)
    end)
end
-- E-ink fonts have no emoji glyphs; drop 4-byte UTF-8 sequences instead of showing boxes.
local function drop_emoji(text) return (text:gsub("[\240-\244][\128-\191][\128-\191][\128-\191]","")) end
function Screens:showComments(title,path,page)
    local view
    local rows={}
    for n=#page.items,1,-1 do
        local current=page.items[n]
        rows[#rows+1]={text=current.author~="" and current.author or "匿名",bold=true,
            value=(current.floor~="" and current.floor.."  " or "")..current.time,
            body=drop_emoji((current.quote and current.quote~="" and ("「"..current.quote.."」\n") or "")..current.text),
            callback=current.reply_key and function() self:writeComment(title,path,current,view) end or nil}
    end
    view=require("esjzone.ui.rows"):new{title=title,caption=#page.items.." 条评论",back=true,rows=rows,
        empty_text="还没有评论",
        actions={{text="刷新",callback=function() view:close(); self:comments(title,path) end}},
        footer={text="写评论",callback=function() self:writeComment(title,path,nil,view) end}}
    self:showWindow(view)
    return view
end
function Screens:writeComment(title,path,reply_to,view)
    self:input(reply_to and ("回复 "..reply_to.author) or "写评论","",function(text)
        if text:match("^%s*$") then return end
        self:task(function()
            local page,e=self.app:run("发送中…",function(c) return c:postComment(path,text,reply_to and reply_to.reply_key) end)
            if not page then return self:error(e) end
            if view then view:close() end
            self:showComments(title,path,page)
        end)
    end,false,nil,false,true)
end
-- Multi-select list: items {text, section?}; on_confirm receives the chosen items.
function Screens:pickDownloads(books,on_confirm)
    local groups,selected,expanded={},{},{}
    for _,book in ipairs(books) do
        local chapters,seen={},{}
        for _,pub in ipairs(book.publications or {}) do
            for _,entry in ipairs(pub.entries or {}) do
                if not seen[entry.chapter_key] then chapters[#chapters+1]=entry; seen[entry.chapter_key]=true end
            end
        end
        table.sort(chapters,function(a,b)
            return (tonumber(a.chapter_key:match("(%d+)%.html$")) or 0)<(tonumber(b.chapter_key:match("(%d+)%.html$")) or 0)
        end)
        groups[#groups+1]={book=book,chapters=chapters}; selected[tostring(book.book_id)]={}
    end
    local view,update
    update=function()
        local rows,total,count={ },0,0
        for _,group in ipairs(groups) do
            local id=tostring(group.book.book_id)
            local choices,n=selected[id],0
            for _,chapter in ipairs(group.chapters) do if choices[chapter.chapter_key] then n=n+1 end end
            total=total+#group.chapters; count=count+n
            rows[#rows+1]={text=group.book.title,subtitle="已选 "..n.." / "..#group.chapters.." 章",
                check=n==#group.chapters and n>0 or n>0 and "partial" or false,expanded=expanded[id],
                callback=function()
                    for _,chapter in ipairs(group.chapters) do choices[chapter.chapter_key]=n~=#group.chapters or nil end
                    update(); view:refresh()
                end,
                expand_callback=function() expanded[id]=not expanded[id]; update(); view:refresh() end}
            if expanded[id] then
                for _,chapter in ipairs(group.chapters) do
                    local key=chapter.chapter_key
                    rows[#rows+1]={text=chapter.title or key,check=choices[key]==true,indent=true,
                        callback=function() choices[key]=not choices[key] or nil; update(); view:refresh() end}
                end
            end
        end
        view.rows=rows; view.caption="已选 "..count.." / "..total.." 章"
        view.actions={{text=count==total and "取消全选" or "全选",callback=function()
            for _,group in ipairs(groups) do
                for _,chapter in ipairs(group.chapters) do selected[tostring(group.book.book_id)][chapter.chapter_key]=count~=total or nil end
            end
            update(); view:refresh()
        end}}
        view.footer={text=count>0 and "删除 "..count.." 章" or "请选择要删除的章节",enabled=count>0,callback=function()
            if count>0 then on_confirm(require("esjzone.domain.util").copy(selected),count,view) end
        end}
    end
    view=require("esjzone.ui.rows"):new{title="管理已下载",back=true,rows={},footer={text="请选择章节"}}
    update(); view:refresh(); self:showWindow(view)
    return view
end
function Screens:pick(title,items,label,on_confirm)
    local selected,count,total={},0,0
    for _,item in ipairs(items) do if not item.section and not item.disabled then total=total+1 end end
    local view
    local function update()
        local rows={}
        for n,item in ipairs(items) do
            if item.section then rows[#rows+1]={section=true,text=item.text}
            elseif item.disabled then rows[#rows+1]={text=item.text,value=item.disabled}
            else
                rows[#rows+1]={text=item.text,subtitle=item.subtitle,check=selected[n]==true,callback=function()
                    selected[n]=not selected[n] or nil
                    count=count+(selected[n] and 1 or -1)
                    update(); view:refresh()
                end}
            end
        end
        local all=count==total
        view.rows=rows
        view.caption="已选 "..count.." / "..total
        view.actions={{text=all and "取消全选" or "全选",callback=function()
            for n,item in ipairs(items) do if not item.section and not item.disabled then selected[n]=not all or nil end end
            count=all and 0 or total
            update(); view:refresh()
        end}}
        view.footer={text=count>0 and label(count) or "请选择",enabled=count>0,callback=function()
            local chosen={}
            for n,item in ipairs(items) do if selected[n] then chosen[#chosen+1]=item end end
            view:close()
            on_confirm(chosen)
        end}
    end
    view=require("esjzone.ui.rows"):new{title=title,back=true,rows={},footer={text="",callback=function() end}}
    update(); view:refresh()
    self:showWindow(view)
    return view
end
function Screens:pickChapters(book)
    local items,volume={},nil
    local downloaded=self:downloadedKeys(book.book_id)
    for _,entry in ipairs(book.entries or {}) do
        if entry.kind=="chapter" then
            if entry.volume_title and entry.volume_title~="" and entry.volume_title~=volume then
                volume=entry.volume_title; items[#items+1]={section=true,text=volume}
            end
            items[#items+1]={text=entry.title or "未命名章节",entry=entry,disabled=downloaded[entry.chapter_key] and "已下载" or nil}
        end
    end
    if #items==0 then return self:error{message="暂无可下载章节"} end
    self:pick("选择章节",items,function(n) return "下载 "..n.." 章" end,function(chosen)
        local entries={}
        for _,item in ipairs(chosen) do entries[#entries+1]=item.entry end
        self:download(book,entries)
    end)
end
-- Reading/download methods are bound by the main composition root.
return Screens
