-- Native, paginated KOReader controls; all network work enters through app.run.
-- luacheck: globals G_reader_settings
local UIManager=require("ui/uimanager")
local InputDialog=require("ui/widget/inputdialog")
local InfoMessage=require("ui/widget/infomessage")
local ConfirmBox=require("ui/widget/confirmbox")
local Trapper=require("ui/trapper")
local Screens={}; Screens.__index=Screens
local CACHE_MAX_AGE=12*60*60
function Screens.new(opts) return setmetatable(opts,Screens) end
function Screens:showHostMenu(ges,swipe)
    local menu=self.plugin and self.plugin.ui and self.plugin.ui.menu
    if not menu or not menu.onShowMenu then return false end
    if swipe and (menu.activation_menu=="tap" or ges.direction~="south")
        or not swipe and menu.activation_menu=="swipe" then return false end
    -- KOReader would put its menu below an open keyboard.
    for view in pairs(self.windows or {}) do
        if view.hideKeyboard and not view.closed then view:hideKeyboard() end
    end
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
    -- Dialogs a view opens itself (page jump) are tracked too, so exit() closes them.
    if view._menuZones then view.open_window=function(widget) return self:showWindow(widget) end end
    if view._menuZones then
        view.show_menu=function(ges,swipe) return self:showHostMenu(ges,swipe) end
        view:_menuZones()
    end
    if view.setProgressStrip and not view.no_progress_strip then
        local strip=self:progressStrip()
        if (strip~=nil)~=(view.progress_strip~=nil)
            or (strip and view.progress_strip and strip.text~=view.progress_strip.text) then
            view:setProgressStrip(strip)
        end
    end
    UIManager:show(view)
    return view
end
-- Non-modal toast at the top of the screen: auto-dismisses and never swallows page turns.
function Screens:notify(text,timeout)
    if self.exiting or type(text)~="string" or text=="" then return nil end
    local ok_n,Notification=pcall(require,"ui/widget/notification")
    if not ok_n or not Notification then return self:info(text) end
    local toast=Notification:new{text=text,timeout=timeout or 3,toast=true}
    UIManager:show(toast)
    return toast
end
-- Current background download strip for any open Shell (nil when idle).
function Screens:progressStrip(summary)
    local sum=summary
    if sum==nil and self.plugin and self.plugin.downloadSummary then
        sum=self.plugin:downloadSummary()
    end
    if not sum or not sum.text then return nil end
    return {text=sum.text,ratio=sum.ratio,action="查看",callback=function()
        if not self.exiting and self.jobs then self:jobs() end
    end}
end
function Screens:downloadLabel(summary)
    local sum=summary
    if sum==nil and self.plugin and self.plugin.downloadSummary then sum=self.plugin:downloadSummary() end
    if not sum or (sum.total or 0)==0 then return nil end
    return (sum.done or 0).." / "..sum.total.." 章"
end
-- Update the non-modal ProgressStrip on every open ESJ window (in-place text repaint).
function Screens:syncProgressStrip(summary)
    if not self.windows then return end
    local strip=self:progressStrip(summary)
    for _,entry in ipairs(UIManager._window_stack or {}) do
        local view=entry.widget
        if self.windows[view] and not view.closed and view.setProgressStrip and not view.no_progress_strip then
            if view.on_progress then view.on_progress(summary) end
            view:setProgressStrip(strip)
        end
    end
end
function Screens:hasOpenWindows()
    for _, entry in ipairs(UIManager._window_stack or {}) do
        if self.windows and self.windows[entry.widget] then return true end
    end
    return false
end
-- Close all open ESJReader windows owned by this Screens instance without locking `exiting`,
-- e.g. when revealing the underlying ReaderUI for an in-place chapter jump.
function Screens:dismissOverlays()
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
-- A fresh, explicit user action (launch, a reader menu entry or gesture) reopens this Screens after
-- exit(); callbacks still pending from the exited session check `exiting` before they run.
function Screens:reactivate()
    self.exiting=false
end
function Screens:exit()
    if self.exiting then return end
    self.exiting=true
    -- The shared cover queue is not stopped: other hosts' views may stay open. Closing these
    -- windows retires their snapshots.
    self:dismissOverlays()
end
function Screens:closeAction()
    return {text="×",icon="close",key="close",callback=function() self:exit() end}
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
    self:info(require("esjzone.ui.messages").text(err or {code="UNKNOWN"}))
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
                -- An explicit refresh of an open view keeps it and reports in its notice strip.
                if options.on_failure and view and not view.closed then return options.on_failure(e,view) end
                -- A first open without any cached page still needs a navigable root (offline,
                -- expired login): the caller builds one instead of a lone error box.
                if not view and options.on_initial_failure then return options.on_initial_failure(e) end
                return self:error(e)
            end
            -- A stale-cache refresh that fell back offline keeps the shown data, but says so.
            if background and value.cache_state=="offline" and options.on_offline and view and not view.closed then
                return options.on_offline(value,view)
            end
            if background and value.cache_state=="offline" then return end
            -- A list that changed since the request (an append, a prefetch) or that holds
            -- appended website pages is not replaced by one page; it only takes the fresh
            -- records it lists, so none stays stale on screen.
            if background and view.books and value.items
                and (view.books~=visible or view.extended and not options.continuation) then
                return self:reconcileBooks(view,value.items)
            end
            if background and (view.books or view.sections)~=visible then return end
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
    -- false forgets the saved list.
    if value~=nil then self.root_states[key]=value or nil end
    return self.root_states[key]
end
function Screens:menu(title,items,options)
    options=options or {}
    local view=require("esjzone.ui.rows"):new{title=title,caption=options.caption,back=true,rows=items,
        empty_text=options.empty_text,grouped=options.grouped}
    self:showWindow(view)
    return view
end
function Screens:input(title,hint,submit,password,initial,english,multiline,on_cancel)
    local dialog
    dialog=InputDialog:new{
        title=title,input=initial or "",input_hint=hint,text_type=password and "password" or "text",
        allow_newline=multiline==true,
        buttons={{
            {text="取消",id="close",callback=function()
                local value=on_cancel and dialog:getInputText()
                UIManager:close(dialog)
                if on_cancel then on_cancel(value) end
            end},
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
-- With `key` (one key or a list written in one transaction), only those settings are written, so a
-- settings page left open (e.g. under the reader) cannot write back values another page changed.
function Screens:savePreferences(prefs,read_error,committed,key)
    local ok,e
    local subset=prefs
    if type(key)=="table" then
        subset={}
        for _,k in ipairs(key) do subset[k]=prefs[k] end
    elseif key then subset={[key]=prefs[key]} end
    if read_error then e=read_error
    else ok,e=self.app.store:setPreferences(subset) end
    if committed then
        if ok then replaceContents(committed,prefs) else replaceContents(prefs,committed) end
    end
    if not ok then return nil,e end
    return true
end
function Screens:coverService()
    -- The plugin shares one Covers across screens and hosts (see ESJ:coverService).
    if not self.cover_service and self.plugin and self.plugin.coverService then
        self.cover_service=self.plugin:coverService()
        -- Rendering reads the in-memory switch; it starts from the saved preference.
        local prefs=self:preferences()
        if prefs.covers==false then self.cover_service:setEnabled(false) end
        require("esjzone.ui.kit").setJacketStyle(prefs.cover_style)
    end
    if not self.cover_service then
        local Covers=require("esjzone.services.covers")
        self.cover_service=Covers.new{store=self.app.store,bus=self.plugin and self.plugin.worker_bus,
            http=self.app.client and self.app.client.http,
            schedule=function(delay,fn) UIManager:scheduleIn(delay,fn) end}
        local prefs=self:preferences()
        if prefs.covers==false then self.cover_service:setEnabled(false) end
        require("esjzone.ui.kit").setJacketStyle(prefs.cover_style)
        -- Cover slots render stored covers through this loader (a fresh BB8 per widget).
        require("esjzone.ui.kit").setCoverLoader(function(token) return self.cover_service:image(token) end)
    end
    return self.cover_service
end
-- Remember cover URLs seen on any listing so shelves rarely need a detail lookup.
function Screens:rememberCovers(books)
    local changed=nil
    for _,book in ipairs(books or {}) do
        if book.book_id and type(book.cover_url)=="string" then
            changed=changed or {}; changed[book.book_id]=book.cover_url~="" and book.cover_url or false
        end
    end
    if changed then self:coverService():rememberUrls(changed) end
end
-- The resident worker fetches, decodes and compresses missing covers (visible tier first); each
-- finished cover repaints only its own slot. Nothing polls: completion arrives with worker results.
function Screens:loadCovers(books,view,on_done,priorities)
    if self:preferences().covers==false or view.closed then return end
    local covers=self:coverService()
    local page=view.page
    local target=tostring(view)..":"..tostring(page)
    covers:schedule(books,priorities,function(ready)
        if on_done then on_done()
        elseif view.refreshCovers then view:refreshCovers(ready)
        else view:refresh() end
    end,target,
    -- A snapshot lives while its view is open on that page; the topmost open view is served first.
    function() return not view.closed and view.page==page end,
    tostring(view),
    -- Its window-stack position, or 0 while a fullscreen window (ESJReader view, ReaderUI,
    -- FileManager) lies above it or it is not shown.
    function()
        local stack=UIManager._window_stack or {}
        for i=#stack,1,-1 do
            local widget=stack[i].widget
            if widget==view then return i end
            if widget.covers_fullscreen then return 0 end
        end
        return 0
    end)
end
-- Views left open (also under other windows) register their cover queue again.
function Screens:requeueOpenCovers()
    for _,entry in ipairs(UIManager._window_stack or {}) do
        local w=entry.widget
        if w.queueCovers and not w.closed then w:queueCovers() end
    end
end
function Screens:nav(active)
    return {active=active,items={
        {key="shelf",text="书架",callback=function() self:bookList("favorites") end},
        {key="discover",text="发现",callback=function() self:discovery() end},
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
    return {text="搜索",icon="appbar.search",callback=function() self:startSearch() end}
end
local CATEGORIES={{"0","全部类型"},{"1","日轻"},{"2","原创"},{"3","韩轻"}}
local SORTS={"最新更新","最新上架","最高评分","最多观看","最多文章","最多讨论","最多收藏","最多字数"}
-- The category/sort selectors shared by the category page and search results (UX_SPEC §3.3).
function Screens:filterChoices(opts,apply)
    local cat_label,sort_label=CATEGORIES[1][2],SORTS[tonumber(opts.sort)] or SORTS[1]
    for _,cat in ipairs(CATEGORIES) do if cat[1]==opts.category then cat_label=cat[2] end end
    return {
        {key="category",text=cat_label,callback=function()
            local list={}
            for _,cat in ipairs(CATEGORIES) do
                local value=cat[1]
                list[#list+1]={text=cat[2],checked=value==opts.category,callback=function()
                    if value~=opts.category then apply{category=value,sort=opts.sort} end end}
            end
            self:choose("类型",list)
        end},
        {key="sort",text=sort_label,callback=function()
            local list={}
            for i,name in ipairs(SORTS) do
                local value=tostring(i)
                list[#list+1]={text=name,checked=value==opts.sort,callback=function()
                    if value~=opts.sort then apply{category=opts.category,sort=value} end end}
            end
            self:choose("排序",list)
        end},
    }
end
-- Books with an update first, otherwise in the given order.
local function updates_first(books,from)
    local updated,rest={},{}
    for i=from,#books do
        local group=books[i].has_update and updated or rest
        group[#group+1]=books[i]
    end
    for i,book in ipairs(updated) do books[from+i-1]=book end
    for i,book in ipairs(rest) do books[from+#updated+i-1]=book end
end
local SHELF_SORT={{"updates","有更新在前"},{"site","收藏顺序"}}
-- Set of the books with a saved position on this device; nil when it cannot be read.
function Screens:booksReadHere()
    local store=self.app:accountStore()
    local ids=store and store.listProgressBookIds and store:listProgressBookIds()
    if not ids then return nil end
    local set={}
    for _,id in ipairs(ids) do set[tostring(id)]=true end
    return set
end
function Screens:shelfSort() return self:preferences().shelf_sort=="site" and "site" or "updates" end
function Screens:chooseShelfSort()
    local current,choices=self:shelfSort(),{}
    for _,item in ipairs(SHELF_SORT) do
        local key=item[1]
        choices[#choices+1]={text=item[2],checked=key==current,callback=function()
            if key==current then return end
            local prefs,e=self:preferences()
            prefs.shelf_sort=key
            local ok,se=self:savePreferences(prefs,e,nil,"shelf_sort")
            if not ok then return self:error(se) end
            -- The list saved when this order was last used is older than the page cache.
            self:rootState("favorites",false)
            self:bookList("favorites")
        end}
    end
    return self:choose("收藏排序",choices)
end
local SHELF_TABS={{"favorites","收藏"},{"history","记录"},{"local","已下载"}}
-- Cover grid. Root shelves (favorites/history/local) get the bottom navigation.
function Screens:libraryView(options)
    local Library=require("esjzone.ui.library")
    local view
    options.density=options.density or self:preferences().grid_density
    -- The download strip is part of the first layout, so a restored anchor is resolved with it.
    if options.progress_strip==nil then options.progress_strip=self:progressStrip() end
    local state=options.restore_state and options.state_key and self:rootState(options.state_key)
    if state and state.fetched_at and state.sort==options.sort and os.time()-state.fetched_at<CACHE_MAX_AGE then
        options.books,options.page,options.on_next,options.total_books=state.books,state.page,state.on_next,state.total_books
        -- The first visible book, not the page number: a density change repacks the pages.
        options.anchor=state.anchor
        options.extended=state.extended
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
        elseif options.sort then
            options.chip_action={text=(options.sort=="site" and SHELF_SORT[2] or SHELF_SORT[1])[2].." ▾",
                callback=function() self:chooseShelfSort() end}
        end
    elseif options.nav_key then
        options.nav=self:nav(options.nav_key)
    else
        options.back=true
    end
    -- Every root page closes ESJReader from its top-right corner (UX_SPEC §3).
    if shelf then
        options.actions=options.actions or {self:searchAction()}
        options.lead=self:continueLead()
        options.reserve_lead=true
        if tab=="favorites" then options.read_here=self:booksReadHere() end
    end
    if options.on_refresh then
        options.actions=options.actions or {}
        options.actions[#options.actions+1]={text="刷新",icon="refresh",key="refresh",callback=function()
            if view and not view.closed then options.on_refresh(view) end end}
    end
    options.on_hold=options.on_hold or function(book) self:bookMenu(book,view,tab) end
    -- After a restored (possibly longer) list: the note counts what is actually loaded.
    if options.filters then options.filter_note="已加载 "..#(options.books or {}).." 本" end
    -- The widget is built from this table: it must not keep the replaced results alive.
    local replace=options.replace
    options.replace=nil
    if options.nav then options.actions=self:rootActions(options.actions) end
    if not shelf then options.caption=options.caption or options.subtitle end
    options.on_select=options.on_select or function(book) self:detail(book) end
    if options.notice and options.on_refresh and not options.notice.callback then
        options.notice.callback=function() if view and not view.closed then options.on_refresh(view) end end
    end
    self:applySeen(options.books)
    local covers=self:coverService()
    options.cover_path=function(book)
        if not self:coverService():isEnabled() then return nil end
        -- A record without its own URL follows the live URL index; writing the URL back here would
        -- freeze an old one (the continue card and the grid may show the same book).
        return covers:token(book)
    end
    options.on_load_covers=function(books,shown)
        -- Finish the visible screen before spending slots on either following
        -- screen. Each tier retains bounded retries so one bad cover cannot stall all.
        local pending,priorities={},{}
        for _,book in ipairs(books) do pending[#pending+1]=book; if book.book_id then priorities[book.book_id]=1 end end
        local lead=shown.lead_widget and shown.lead.book
        if lead and not priorities[lead.book_id] then table.insert(pending,1,lead); priorities[lead.book_id]=1 end
        for offset=1,2 do
            for i=(shown.page+offset-1)*shown.page_size+1,math.min((shown.page+offset)*shown.page_size,#shown.books) do
                local book=shown.books[i]
                if not (book.book_id and priorities[book.book_id]) then
                    pending[#pending+1]=book; if book.book_id then priorities[book.book_id]=offset+1 end
                end
            end
        end
        self:loadCovers(pending,shown,nil,priorities)
    end
    local account=self.app:account()
    local owner=account and account.account_key
    options.on_close=function()
        local current=self.app:account()
        if options.state_key and owner==(current and current.account_key) then self:rootState(options.state_key,
            {sort=options.sort,books=view.books,page=view.page,on_next=view.on_next,total_books=view.total_books,fetched_at=view.fetched_at,
                extended=view.extended,anchor=(view:visibleBooks()[1] or {}).book_id}) end
        if self.library==view then self.library=nil end
    end
    view=Library:new(options)
    if options.nav then return self:showRoot(view) end
    self:showWindow(view)
    -- A results page for new filters replaces the previous one only once it is shown.
    for _,old in ipairs(replace and (replace.close and {replace} or replace) or {}) do
        if not old.closed then old:close() end
    end
    return view
end
function Screens:home()
    if self.app:account() then return self:bookList("favorites") end
    return self:libraryView{nav_key="discover",title="发现",books={},
        empty_title="你的下一本故事",
        empty_text="登录 ESJ Zone，浏览推荐、收藏与观看记录。\n已下载的小说可以离线继续阅读。",
        empty_action={text="登录 ESJ Zone",callback=function() self:login() end}}
end
local DENSITY_LABEL={compact="紧凑",standard="标准",comfortable="舒适"}
-- 「封面」: no website images, or website images with one of three text covers for books without one.
local COVER_CHOICES={{key="none",text="无封面",hint="不下载网站封面，所有书都用文字封面"},
    {key="page",text="书名页",hint="居中书名、短线、作者"},
    {key="vertical",text="竖排",hint="书名右起竖排"},
    {key="corner",text="左下对齐",hint="分类在上，书名与作者在左下"}}
local function cover_choice(prefs)
    if prefs.covers==false then return "none" end
    for _,c in ipairs(COVER_CHOICES) do if c.key==prefs.cover_style then return c.key end end
    return "page"
end
-- Rebuild open views that show covers so a changed cover setting is visible without leaving them.
function Screens:refreshOpenCovers(except)
    local covers=self:coverService()
    for _,entry in ipairs(UIManager._window_stack or {}) do
        local w=entry.widget
        if w~=except and self.windows and self.windows[w] and not w.closed and w.queueCovers and w.refreshBody then
            -- A detail page keeps the token it was opened with; recompute it for the new switch.
            if w.book and w.setCover then
                w.cover_path=covers:isEnabled() and covers:token(w.book) or nil
            end
            w:refreshBody()
        end
    end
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
        local Geom=require("ui/geometry")
        local h=K.px(48)
        local status=K.text(state,{size=13,color=K.MUTED,width=math.floor(width*0.6)})
        return require("ui/widget/verticalgroup"):new{align="left",
            require("ui/widget/overlapgroup"):new{dimen=Geom:new{w=width,h=h},allow_mirroring=false,
                require("ui/widget/container/leftcontainer"):new{dimen=Geom:new{w=width,h=h},
                    K.text(name,{size=22,bold=true,width=width-status:getSize().w-K.px(12)})},
                require("ui/widget/container/rightcontainer"):new{dimen=Geom:new{w=width,h=h},status}},
            K.rule(width,{color=K.BLACK})}
    end
    -- One preference change: save, apply, and rebuild from a fresh read (a transient read error
    -- must not outlive this screen).
    local function set_pref(key,value,apply)
        prefs[key]=value
        local ok,e=self:savePreferences(prefs,prefs_err,prefs_committed,key)
        if ok and apply then apply() end
        self:more()
        if not ok then return self:error(e) end
    end
    local preload=math.min(2,tonumber(prefs.preload) or 1)
    local preload_label=preload==0 and "关闭" or ("前后 "..preload.." 章")
    local density=DENSITY_LABEL[prefs.grid_density] and prefs.grid_density or "standard"
    local jobs_row={text="下载任务",value=self:downloadLabel(),callback=function() self:jobs() end}
    local view
    view=require("esjzone.ui.rows"):new{title="我的",grouped=true,flat_header=true,card=card,nav=self:nav("me"),actions=self:rootActions{},rows={
        {section=true,text="账号"},
        {text=account and "账号管理" or "登录 ESJ Zone",
            callback=function() if account then self:account() else self:login() end end},
        {text="记住密码",value=prefs.remember_password==false and "关" or "开",callback=function()
            set_pref("remember_password",prefs.remember_password==false,function()
                if not prefs.remember_password then self.app:clearCredentials() end
            end)
        end},
        {section=true,text="阅读与同步"},
        {text="预加载章节",value=preload_label,callback=function()
            local choices={}
            for _,n in ipairs({0,1,2}) do
                choices[#choices+1]={text=n==0 and "关闭" or ("前后各 "..n.." 章"),checked=n==preload,
                    callback=function() set_pref("preload",n) end}
            end
            self:choose("预加载章节",choices)
        end},
        {text="阅读进度同步",callback=function() self:syncCenter() end},
        {section=true,text="下载与存储"},
        jobs_row,
        {text="存储与缓存",callback=function() self:storage() end},
        {section=true,text="外观与诊断"},
        {text="封面",value=(function()
            local key=cover_choice(prefs)
            for _,c in ipairs(COVER_CHOICES) do if c.key==key then return c.text end end
        end)(),callback=function()
            local current=cover_choice(prefs)
            local choices={}
            for _,c in ipairs(COVER_CHOICES) do
                choices[#choices+1]={text=c.text.."（"..c.hint.."）",checked=c.key==current,callback=function()
                    if c.key==current then return end
                    -- K: the kit module (upvalue)
                    local function apply()
                        local enabled=prefs.covers~=false
                        self:coverService():setEnabled(enabled)
                        K.setJacketStyle(prefs.cover_style)
                        self:refreshOpenCovers()
                        if enabled then self:requeueOpenCovers() end
                    end
                    if c.key=="none" then
                        set_pref("covers",false,apply)
                    else
                        -- Style and switch in one transaction: a failed save changes neither.
                        prefs.cover_style,prefs.covers=c.key,true
                        local ok,e=self:savePreferences(prefs,prefs_err,prefs_committed,{"cover_style","covers"})
                        if ok then apply() end
                        self:more()
                        if not ok then return self:error(e) end
                    end
                end}
            end
            self:choose("封面",choices)
        end},
        {text="书架网格",value=DENSITY_LABEL[density],callback=function()
            local choices={}
            for _,key in ipairs({"compact","standard","comfortable"}) do
                choices[#choices+1]={text=DENSITY_LABEL[key],checked=key==density,callback=function()
                    set_pref("grid_density",key)
                end}
            end
            self:choose("书架网格",choices)
        end},
        {text="关于与诊断",callback=function() self:diagnostics() end},
    },on_progress=function(summary)
        local value=self:downloadLabel(summary)
        if value==jobs_row.value then return end
        jobs_row.value=value
        for i,row in ipairs(view.rows) do if row==jobs_row then view:replaceRow(i,row); break end end
    end,on_close=function() if self.library==view then self.library=nil end end}
    return self:showRoot(view)
end
-- Reading-progress sync (UX_SPEC §3.9): pending records, a manual send, and the overwrite of the
-- website by local positions behind a confirmation that names its scope.
function Screens:syncCenter()
    local view,rows
    local account=self.app:account()
    local owner=account and account.account_key
    -- Called when a send finishes: redraw only if this page is still open for the same account.
    local function refresh()
        local now=self.app:account()
        if view and not view.closed and (now and now.account_key)==owner then
            view.rows=rows(); view:invalidateRows(); view:refreshBody()
        end
    end
    rows=function()
        local store=self.app:accountStore()
        if not store then
            return {{text="登录后才能同步阅读进度",callback=function() self:login() end}}
        end
        local outbox=store.listOutboxBookIds and store:listOutboxBookIds()
        local progress=store.listProgressBookIds and store:listProgressBookIds()
        -- The overwrite writes only books with a local reading position (ESJ:flushPending reads
        -- getProgress for each candidate); downloads that were never read are not counted.
        local function eligible(list)
            local set,n={},0
            for _,id in ipairs(list or {}) do
                id=tostring(id)
                if id:match("^%d+$") and not set[id] then set[id]=true; n=n+1 end
            end
            return set,n
        end
        local scope_set,scope
        if progress then scope_set,scope=eligible(progress) end
        local list={
            {section=true,text="状态"},
            {text="待同步",value=outbox and (#outbox.." 本") or "无法读取"},
            {text="立即发送待同步记录",callback=outbox and #outbox>0 and function()
                if self.plugin and self.plugin.flushPending then self.plugin:flushPending(true,false,nil,refresh) end
            end or nil},
            {section=true,text="覆盖网站"},
            {key="sync_progress",text="用本机进度覆盖网站",subtitle="网站上较新的阅读位置会被替换",
                value=scope and (scope.." 本") or "无法读取",callback=scope and scope>0 and function()
                self:showWindow(ConfirmBox:new{
                    text="把本机 "..scope.." 本作品的阅读位置写到网站？\n网站的「最後觀看」会改为本机的章节，网站上较新的位置会被替换。",
                    ok_text="覆盖网站",ok_callback=function()
                        -- Exactly the confirmed books: if a position appeared or went away meanwhile
                        -- (e.g. a save on suspend), the page is redrawn and asks again.
                        local now_account=self.app:account()
                        local current=(now_account and now_account.account_key)==owner and store:listProgressBookIds()
                        local now_set,now_n=eligible(current)
                        local same=current and now_n==scope
                        if same then for id in pairs(scope_set) do if not now_set[id] then same=false end end end
                        if not same then
                            refresh()
                            return self:notify("阅读记录有变化，请重新确认")
                        end
                        if self.plugin and self.plugin.overwriteLocalProgress then self.plugin:overwriteLocalProgress(scope_set,refresh) end
                    end})
            end or nil},
        }
        return list
    end
    view=require("esjzone.ui.rows"):new{title="阅读进度同步",grouped=true,back=true,rows=rows()}
    self:showWindow(view)
    return view
end
-- About and diagnostics (UX_SPEC §3.9): versions, device, and an export of an allowlisted
-- summary (no account, cookies, titles or paths).
function Screens:diagnostics()
    local Device=require("device")
    local meta_ok,meta=pcall(dofile,(self.plugin and self.plugin.path or ".").."/_meta.lua")
    local version=meta_ok and type(meta)=="table" and meta.version or "unknown"
    local ko_ok,ko=pcall(function() return require("version"):getCurrentRevision() end)
    local ko_version=ko_ok and ko or "unknown"
    local Telemetry=require("esjzone.infra.telemetry")
    local screen=Device.screen and string.format("%d×%d @%d dpi",Device.screen:getWidth(),Device.screen:getHeight(),
        Device.screen:getDPI()) or "unknown"
    local view
    local function export()
        local Codec=require("esjzone.infra.codec")
        local summary={plugin_version=version,koreader_version=ko_version,device=Device.model or "unknown",screen=screen,
            telemetry=Telemetry.enabled() and Telemetry.snapshot() or nil,generated_at=os.time()}
        local path=self.app.root.."/diagnostics.json"
        local f=io.open(path,"wb")
        if not f then return self:error{code="DISK_FULL",message="无法写入诊断文件"} end
        local wrote=f:write(Codec.encode(summary))
        local closed=f:close()
        if not wrote or not closed then return self:error{code="DISK_FULL",message="无法写入诊断文件"} end
        self:info("诊断信息已保存到：\n"..path.."\n不含账号、Cookie、书名或阅读记录。")
    end
    view=require("esjzone.ui.rows"):new{title="关于与诊断",grouped=true,back=true,rows={
        {section=true,text="版本"},
        {text="ESJReader",value=version},
        {text="KOReader",value=ko_version},
        {text="设备",value=Device.model or "unknown"},
        {text="屏幕",value=screen},
        {section=true,text="诊断"},
        {text="性能计数",value=Telemetry.enabled() and "开启" or "关闭",subtitle="以 ESJ_BENCH=1 启动 KOReader 时开启，只记录在本机"},
        {text="导出诊断信息",callback=export},
    }}
    self:showWindow(view)
    return view
end
local function format_bytes(n)
    n=tonumber(n) or 0
    if n>=1024*1024 then return string.format("%.1f MiB",n/(1024*1024)) end
    if n>=1024 then return string.format("%.0f KiB",n/1024) end
    return n.." B"
end
-- Storage by category (UX_SPEC §3.9). Each clear action names what it removes and what it keeps;
-- unreadable statistics show as such and never as zero.
function Screens:storage()
    local view
    local function rows()
        local global=self.app.store
        local store=self.app:accountStore()
        local g=global.storageStats and global:storageStats()
        local a=store and store.browseCacheStats and store:browseCacheStats()
        local held=store and store.publicationHoldings and store:publicationHoldings()
        local function size_of(kind)
            return format_bytes(held[kind.."_bytes"])..((held[kind.."_unknown"] or 0)>0 and "+" or "")
        end
        local cover_value=g and (g.cover_count.." 张 · "..format_bytes(g.cover_bytes)) or "无法读取"
        local browse_value
        if g and (a or not store) then
            browse_value=((a and a.count or 0)+g.anon_cache_count).." 页 · "..format_bytes((a and a.bytes or 0)+g.anon_cache_bytes)
        else browse_value="无法读取" end
        local function refresh() if view and not view.closed then view.rows=rows(); view:invalidateRows(); view:refreshBody() end end
        local function confirm(text,ok_text,action)
            self:showWindow(ConfirmBox:new{text=text,ok_text=ok_text,ok_callback=function()
                local ok,e=action()
                if not ok then return self:error(e) end
                refresh()
            end})
        end
        return {
            {section=true,text="缓存"},
            {text="封面缓存",value=cover_value,callback=function()
                confirm("清除全部已保存的封面？\n之后浏览时会重新下载。","清除",function()
                    return self:coverService():clearAll()
                end)
            end},
            {text="浏览缓存",subtitle="书架、发现、分类与搜索页；作品详情与目录保留，用于离线阅读",value=browse_value,
                callback=function()
                    confirm("清除书架、发现、分类与搜索页的缓存？\n作品详情、目录、下载与阅读进度都会保留。","清除",function()
                        local ok,e=global:clearBrowseCache(); if not ok then return nil,e end
                        if store then
                            ok,e=store:clearBrowseCache(); if not ok then return nil,e end
                        end
                        self.root_states=nil
                        return true
                    end)
                end},
            {text="临时文件",subtitle="已中断的写入留下的残余文件",callback=function()
                -- Only the account's content directory (atomic chapter and illustration writes),
                -- walked in a subprocess so a large library never blocks the UI thread.
                local content=store and store.root and (store.root.."/content")
                if not content then return self:notify("没有需要清理的临时文件") end
                self:task(function()
                    -- The foreground worker directly: a filesystem-only task must not restore the
                    -- session snapshot of its subprocess over newer cookies.
                    local result,e=self.app.worker.run("正在清理…",function()
                        local n,bytes=require("esjzone.infra.epub").sweepStaleTemps(content,6)
                        return {count=n,bytes=bytes}
                    end)
                    if not result then return self:error(e) end
                    self:notify(result.count>0 and ("已清理 "..result.count.." 个临时文件（"..format_bytes(result.bytes).."）")
                        or "没有需要清理的临时文件")
                end)
            end},
            {section=true,text="离线内容"},
            {text="本机作品",subtitle=held and ("离线下载 "..held.pinned_books.." 本 · "..size_of("pinned")
                    .."　在线预加载 "..held.preload_books.." 本 · "..size_of("preload")) or nil,
                value=held and "管理" or (store and "无法读取" or "未登录"),
                callback=store and function()
                    if not self.localLibrary then return end
                    if view and not view.closed then view:close() end
                    self:localLibrary()
                end or nil},
            {text="下载任务",callback=store and function() self:jobs() end or nil},
        }
    end
    view=require("esjzone.ui.rows"):new{title="存储与缓存",grouped=true,back=true,rows=rows()}
    self:showWindow(view)
    return view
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
                local ok,e=self.app:logout()
                if self.plugin and self.plugin.onAccountChanged then self.plugin:onAccountChanged() end
                if ok then self:info("已退出") else self:error(e) end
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
                if value then
                    if self.plugin and self.plugin.onAccountChanged then self.plugin:onAccountChanged() end
                    self:home()
                else self:error(e) end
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
        if value then
            self.app:clearCredentials()
            if self.plugin and self.plugin.onAccountChanged then self.plugin:onAccountChanged() end
            self:info("导入成功")
        else self:error(e) end
    end)
end
function Screens:books(title,page,on_next,options)
    options=options or {}
    options.fetched_at=page.fetched_at or os.time()
    -- Offline data is labelled in the notice strip, with its age.
    local notice=page.cache_state=="offline" and {text=require("esjzone.ui.messages").offline(page.fetched_at)} or nil
    options.notice=options.notice or notice
    options.title=options.title or title
    options.caption=options.caption or title
    local books,seen={},{}
    for _,source in ipairs({options.previous_books or {},page.items or {}}) do
        for _,book in ipairs(source) do
            local id=book.book_id or book.canonical_url or book.title
            if not seen[id] then books[#books+1]=book; seen[id]=true end
        end
    end
    if options.sort=="updates" then
        -- Each website page is ordered on its own: a page loaded later never moves the books of the
        -- pages already read. Updates opened since the listing was saved no longer count.
        self:applySeen(page.items)
        updates_first(books,#(options.previous_books or {})+1)
    end
    options.books=books
    options.extended=#(options.previous_books or {})>0 or nil
    self:rememberCovers(books)
    options.page=options.initial_page or 1
    options.empty_title=options.empty_title or "没有找到作品"
    options.empty_text=options.empty_text or "换一个关键词、分类或书架再试试。"
    -- Prefetch (explicit=false) runs quietly; an explicit next-page request shows progress.
    if page.next_cursor and on_next then options.on_next=function(view,explicit)
        if self.extending then return end
        self.extending,self.extending_quiet=view,not explicit
        -- Build on the list the view shows now: reconciliation may have replaced records since.
        local current=view and view.books or books
        on_next(page.next_cursor,current,view and view.page or math.floor(#current/12)+1)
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
        -- Clearing a badge on a reused (mounted) record is a visible change.
        local cleared=self:applySeen(books,target.visibleBooks and target:visibleBooks())>0
        -- A refresh that fell back to cached data keeps the open (possibly longer) list.
        if options.refresh and notice then
            notice.callback=options.on_refresh and function() options.on_refresh(target) end
            target:setNotice(notice)
            return target
        end
        -- A successful refresh is authoritative: the fresh first website page replaces the list
        -- (no old record survives to shadow a newer one), and pagination restarts from its
        -- cursor. The reader keeps the first visible book if it is still listed, else page 1.
        local anchor=options.refresh and (target:visibleBooks()[1] or {}).book_id or nil
        -- A shelf built after a failed first load gets its normal empty-state text back.
        if (options.empty_title and target.empty_title~=options.empty_title)
            or (options.empty_text and target.empty_text~=options.empty_text) then
            target.empty_title,target.empty_text=options.empty_title,options.empty_text
            cleared=true
        end
        if options.refresh then target:setNotice(nil) end
        target.on_next,target.fetched_at,target.total_books=options.on_next,options.fetched_at,options.total_books
        target.extended=options.extended
        -- A refreshed shelf recomputes its continue card (a chapter may have been downloaded).
        if options.refresh and target.tab then
            local lead,old=self:continueLead(),target.lead
            if (lead and lead.book_id)~=(old and old.book_id) or (lead and lead.title)~=(old and old.title)
                or (lead and lead.subtitle)~=(old and old.subtitle) or (lead and lead.ratio)~=(old and old.ratio)
                or (lead and lead.remote and lead.remote.title)~=(old and old.remote and old.remote.title) then
                cleared=true
            end
            target.lead=lead
        end
        -- Shelves are deliberately captionless; only views that show a caption update it.
        if target.caption then target:setCaption(options.caption) end
        if target.filters then target:setFilterNote("已加载 "..#books.." 本") end
        if notice then
            notice.callback=options.on_refresh and function() options.on_refresh(target) end
            target:setNotice(notice)
        end
        target:updateBooks(books,anchor,options.refresh,cleared)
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
        end,{tab=kind,title="书架",previous_books=previous_books,initial_page=initial_page,refresh=refresh,
            state_key=kind,restore_state=not refresh and not cursor,sort=kind=="favorites" and self:shelfSort() or nil,
            actions={self:searchAction()},
            on_refresh=function(v) self:refreshShelf(kind,v) end,
            empty_title=kind=="favorites" and "还没有收藏" or "还没有观看记录",
            empty_text="在发现页打开作品并加入收藏，就会出现在这里。"})
    end
    -- Without a cached first page (cleared cache, first launch) a failed load still opens the
    -- shelf root, so 已下载 and 我的 (login) stay reachable offline or with an expired session.
    local function initial_failure(e)
        local text=require("esjzone.ui.messages").text(e)
        local v=render({items={},fetched_at=0},nil)
        if not v then return self:error(e) end
        v.empty_title="暂时无法加载书架"
        v.empty_text="已下载的作品可在“已下载”中离线阅读；登录相关问题可在“我的”中处理。"
        v:refreshBody()
        v:setNotice{text=text,action="重试",callback=function() self:refreshShelf(kind,v) end}
        return v
    end
    return self:cachedView(kind,tostring(cursor),function(c) return c[kind](c,cursor) end,render,
        {target=target,quiet=quiet,refresh=refresh,continuation=cursor~=nil,
        on_initial_failure=(not target and not cursor) and initial_failure or nil,on_failure=target and refresh and function(_,v)
            v:setNotice{text="刷新失败，显示的是之前的内容",callback=function() self:refreshShelf(kind,v) end}
        end or nil})
end
-- Reload the first website page into the open shelf: the view, its page and its first visible
-- book stay on screen; a failure keeps the old list and says so in the notice strip.
function Screens:refreshShelf(kind,view)
    if view.closed then return end
    self.extending,self.extending_quiet=view,false
    return self:bookList(kind,nil,nil,nil,true)
end
-- A choice sheet: one row per option, the current one checked and bold. Tracked by showWindow
-- so exit() closes it.
function Screens:choose(title,choices)
    local dialog
    local buttons={}
    for _,c in ipairs(choices) do
        local choice=c
        buttons[#buttons+1]={{text=(choice.checked and "✓ " or "")..choice.text,font_bold=choice.checked==true,
            align="left",callback=function()
                UIManager:close(dialog)
                if not self.exiting and choice.callback then choice.callback() end
            end}}
    end
    dialog=require("ui/widget/buttondialog"):new{title=title,title_align="center",buttons=buttons}
    return self:showWindow(dialog)
end
-- Book detail for actions that need the catalog: the cached copy, else one fetch.
function Screens:withDetail(book,fn)
    local cached=self.app:readCache("detail",book.book_id)
    if cached and cached.entries then return fn(cached) end
    self:task(function()
        local detail,e=self.app:cached("detail",book.book_id,function(c) return c:detail(book.book_id) end)
        if not detail then return self:error(e) end
        if not self.exiting then fn(detail) end
    end)
end
-- Long press on a shelf card: only the actions that apply to this book (UX_SPEC §3.1).
-- Opens the first chapter after the furthest position read here or on the website. The website is asked:
-- a saved listing may be hours old. Where a position cannot be confirmed, the detail page opens.
function Screens:readNew(book)
    self:task(function()
        local detail,e=self.app:cached("detail",book.book_id,function(c) return c:detail(book.book_id) end)
        if self.exiting then return end
        if not detail then
            if e and e.code=="CANCELLED" then return end
            return self:error(e)
        end
        local _,progress,at,_,local_error=self:localProgress(detail)
        local key,remote_error
        if self.websiteChapter then key,remote_error=self:websiteChapter(book.book_id) end
        if self.exiting or remote_error and remote_error.code=="CANCELLED" then return end
        local position,site_at=0,nil
        for _,entry in ipairs(detail.entries or {}) do
            if entry.kind~="volume" then
                position=position+1
                if key and entry.chapter_key==key then site_at=position end
            end
        end
        if local_error or remote_error or progress and at==0 or key and not site_at then
            self:showDetail(detail)
            return self:notify("无法确认读到哪一章，请从目录选择")
        end
        at=math.max(at or 0,site_at or 0)
        position=0
        for _,entry in ipairs(at>0 and detail.entries or {}) do
            if entry.kind~="volume" then
                position=position+1
                if position>at and entry.kind=="chapter" then return self:read(detail,{entry},true) end
            end
        end
        self:showDetail(detail)
    end)
end
-- Long press on a book: a panel with its position and the actions that apply to it.
function Screens:bookMenu(book,view,tab)
    if not book or not book.book_id then return end
    local saved=self.app:readCache("detail",book.book_id)
    local catalog=saved and saved.entries and saved or nil
    local entry,progress,_,_,progress_error=self:localProgress(catalog or book)
    local site_title=not progress and (book.last_viewed_title or book.precision=="chapter" and book.chapter_title) or nil
    local items={}
    if progress or progress_error then
        items[1]={text="继续阅读",bold=true,value=entry and entry.title,callback=function() self:continueLocal(catalog or book) end}
    elseif site_title and self.continueRemote then
        items[1]={text="继续阅读",bold=true,value=site_title,
            callback=function() self:withDetail(book,function(d)
                local site=self:websitePosition(d,nil,book)
                self:continueRemote(d,"unread",site and site.entry)
            end) end}
    else
        items[1]={text="开始阅读",bold=true,callback=function()
            -- What is on this device opens without asking the website for the catalog.
            local here=self:downloadedKeys(book.book_id,true)
            if catalog and self.isOffline and self:isOffline() then
                for _,first in ipairs(catalog.entries) do
                    if first.kind=="chapter" and here[first.chapter_key] then return self:read(catalog,{first},true) end
                end
            end
            if catalog or next(here) then return self:continueLocal(catalog or book) end
            self:withDetail(book,function(d) self:continueLocal(d) end)
        end}
    end
    if book.has_update then
        items[#items+1]={text="看新章节",value=book.latest_title and "最新 "..book.latest_title,callback=function() self:readNew(book) end}
    end
    items[#items+1]={text="目录",callback=function()
        if not catalog and book.publications and self.downloadedChapters then return self:downloadedChapters(book) end
        self:withDetail(book,function(d) self:catalog(d) end)
    end}
    items[#items+1]={text="下载",callback=function() self:withDetail(book,function(d) self:downloadMenu(d) end) end}
    items[#items+1]={text="评论",callback=function()
        self:comments(book.title,require("esjzone.adapters.esj.routes").detail(book.book_id)) end}
    if book.has_update then
        items[#items+1]={text="标为已读",callback=function()
            self:markSeen(book)
            if view and not view.closed then view:updateBooks(view.books) end
        end}
    end
    if tab=="local" and self.manageDownloads then
        items[#items+1]={text="移出下载",callback=function() self:manageDownloads({book}) end}
    end
    local covers=self:coverService()
    return self:showWindow(require("esjzone.ui.sheet"):new{book=book,items=items,
        lines=(require("esjzone.ui.library").describe(book,view and view.read_here)),
        cover_path=covers:isEnabled() and covers:token(book) or nil,
        on_detail=function() if view and view.on_select then view.on_select(book) else self:detail(book) end end})
end
-- The most recent local breakpoint that an existing offline EPUB can open (UX_SPEC §3.1):
-- shown as a card on the first shelf page. Read errors only hide the card.
-- The reader's position on the website, from the newest saved shelf page that lists the book (fetched
-- after `saved_at`, if given): {entry, index, total} in the given catalog, or nil. Nothing is requested.
function Screens:websitePosition(detail,saved_at,card)
    local newest,found
    -- The card the reader is looking at may come from a later website page than the saved first ones.
    if card and (card.precision=="chapter" and card.chapter_key or card.last_viewed_title) then found=card end
    for _,kind in ipairs(found and {} or {"history","favorites"}) do
        local page=self.app:readCache(kind,"nil")
        local fetched=page and tonumber(page.fetched_at)
        if fetched and fetched>(tonumber(saved_at) or 0) and (not newest or fetched>newest) then
            for _,item in ipairs(page.items or {}) do
                if item.book_id==detail.book_id then newest,found=fetched,item; break end
            end
        end
    end
    if not found then return nil end
    local function plain(title) return (title:gsub("%s+",""):gsub("\227\128\128","")) end
    local wanted_key=found.precision=="chapter" and found.chapter_key or nil
    local wanted_title=not wanted_key and found.last_viewed_title and plain(found.last_viewed_title) or nil
    local position,match=0,nil
    for _,entry in ipairs(detail.entries or {}) do
        if entry.kind~="volume" then
            position=position+1
            if wanted_key and entry.chapter_key==wanted_key or wanted_title and plain(entry.title or "")==wanted_title then
                -- A title used twice does not identify a chapter.
                if match then return nil end
                match={index=position,entry=entry}
            end
        end
    end
    if match then match.total=position end
    return match
end
-- The website read further than this device (whose position is chapter `at`, saved at `saved_at`).
function Screens:websiteAhead(detail,at,saved_at)
    if not (at and self.continueRemote) then return nil end
    local site=self:websitePosition(detail,saved_at)
    if not site or site.index<=at then return nil end
    return {title=site.entry.title,callback=function() self:continueRemote(detail,"ahead",site.entry) end}
end
-- Whether a website chapter may replace the position on this device. "ahead": only a later one;
-- "unread": only while there is none here; nil: the reader chose the website explicitly.
function Screens:mayFollowWebsite(book,entry,mode)
    if mode=="ahead" then return self:isAheadOfLocal(book,entry) end
    if mode~="unread" then return true end
    local _,progress,_,_,e=self:localProgress(book)
    return progress==nil and e==nil
end
-- Whether a chapter lies after the saved position on this device; false when that is unknown
-- (also when the position cannot be read).
function Screens:isAheadOfLocal(book,entry)
    local _,progress,at=self:localProgress(book)
    if not progress or at==0 then return false end
    local position=0
    for _,e in ipairs(book.entries or {}) do
        if e.kind~="volume" then
            position=position+1
            if e.chapter_key==entry.chapter_key then return position>at end
        end
    end
    return false
end
function Screens:continueLead()
    local store=self.app:accountStore()
    if not store or not store.listRecentProgress then return nil end
    local list=store:listRecentProgress(3)
    if not list then return nil end
    local Packaging=require("esjzone.domain.packaging")
    local Epub=require("esjzone.infra.epub")
    for i=1,#list do
        local p=list[i]
        local pubs=store:listPublications(p.book_id)
        local pub=pubs and p.chapter_key and Packaging.choosePublication(pubs,p.chapter_key,{
            preferred_rend_id=p.rend_id,preferred_revision=p.publication_revision,exists=Epub.exists})
        if pub then
            local chapter
            for _,entry in ipairs(pub.entries or {}) do
                if entry.chapter_key==p.chapter_key then chapter=entry.title; break end
            end
            local title=pub.book_title or (pub.title and pub.title:match("^(.-) · ")) or pub.title or tostring(p.book_id)
            local book={book_id=p.book_id,title=title}
            -- Position in the whole book, from the saved catalog.
            local detail=self.app:readCache("detail",p.book_id)
            local total,at=0,nil
            for _,entry in ipairs(detail and detail.entries or {}) do
                if entry.kind~="volume" then
                    total=total+1
                    if entry.chapter_key==p.chapter_key then at=total end
                end
            end
            return {title=title,remote=self:websiteAhead(detail,at,p.updated_at),subtitle=(chapter and chapter.." · " or "").."本机离线",
                book_id=p.book_id,book=book,ratio=at and at/total or nil,callback=function() self:continueLocal(book) end}
        end
    end
    return nil
end
local function section_label(title)
    return (title:gsub("熱門推薦","热门推荐"):gsub("上週最熱門","上周最热门"):gsub("翻譯小說","翻译"):gsub("原創","原创")
        :gsub("最新更新（(.-)）","最新更新 · %1"))
end
function Screens:discovery()
    if not self.app:account() then return self:home() end
    local view
    view=require("esjzone.ui.feed"):new{title="发现",caption="正在读取…",nav=self:nav("discover"),
        restore_page=(self:rootState("home") or {}).page or 1,
        actions=self:rootActions{self:searchAction(),{text="刷新",icon="refresh",key="refresh",callback=function()
            if view and not view.closed then self:loadDiscovery(view,true) end end}},
        cover_path=function(book)
            if not self:coverService():isEnabled() then return nil end
            return self:coverService():token(book)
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
    local function offline_notice(home)
        return {text=require("esjzone.ui.messages").offline(home.fetched_at),
            callback=function() if not view.closed then self:loadDiscovery(view,true) end end}
    end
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
            -- Latest updates read best as a compact list with the newest chapter.
            local kind=source.kind or (rank(source)==2 and "list" or "covers")
            sections[#sections+1]={title=label,kind=kind,items=source.items,on_more=function()
                self:books(label,{items=source.items},nil,{caption="首页 · "..#source.items.." 本"})
            end}
        end
        view:setCaption(nil)
        if home.cache_state=="offline" then view:setNotice(offline_notice(home)) else view:setNotice(nil) end
        if view.restore_page then view.page=view.restore_page; view.restore_page=nil end
        view:updateSections(sections)
        return view
    end,{target=view,refresh=refresh,
        -- A stale-cache refresh that fell back offline keeps the sections and says so.
        on_offline=function(home) view:setNotice(offline_notice(home)) end,
        on_failure=refresh and function()
            view:setNotice{text="刷新失败，显示的是之前的内容",callback=function() self:loadDiscovery(view,true) end}
        end or nil})
end
-- 搜索 opens the keyboard at once, over the history page (UX_SPEC §3.4); cancelling the
-- keyboard leaves the history visible.
function Screens:startSearch() return self:searchPage() end
-- Tells later whether another account is signed in than now. Search pages and results show and change
-- one account's data, so they close instead of acting for the next one.
function Screens:accountExpiry()
    local function current()
        local account=self.app.account and self.app:account()
        return account and account.account_key
    end
    local owner=current()
    return function() return current()~=owner end
end
-- `initial`, `opts` and `results`: changing the words of an open result list, which stays below until
-- the new results are shown.
function Screens:searchPage(initial,opts,results)
    local store=self.app:accountStore() or self.app.store
    local books,seen={},{}
    for _,kind in ipairs({"favorites","history"}) do
        local page=self.app.readCache and self.app:readCache(kind,"nil")
        for _,book in ipairs(page and page.items or {}) do
            if book.book_id and not seen[book.book_id] then seen[book.book_id]=true; books[#books+1]=book end
        end
    end
    local covers=self:coverService()
    local view
    local expired=self:accountExpiry()
    local function mine(fn)
        return function(...)
            if expired() then view:close(); return end
            return fn(...)
        end
    end
    local forget=mine(function(keyword)
        local saved_list,re=store:getSearchHistory()
        if not saved_list then return self:error(re) end
        local remaining={}
        for _,saved in ipairs(saved_list) do if saved~=keyword then remaining[#remaining+1]=saved end end
        local ok,e=store:setSearchHistory(remaining)
        if not ok then return self:error(e) end
        if not view.closed then view:setRecent(remaining) end
    end)
    view=require("esjzone.ui.search_page"):new{text=initial or "",recent=store:getSearchHistory() or {},
        tags=store.frequentTags and store:frequentTags(12) or {},books=books,
        describe=require("esjzone.ui.library").describe,
        cover_of=function(book) return covers:isEnabled() and covers:token(book) or nil end,
        on_submit=mine(function(query) self:search(query,opts,nil,nil,nil,results and {view,results} or {view}) end),
        on_book=mine(function(book) self:detail(book) end),
        on_remove=mine(function(keyword)
            self:choose(keyword,{{text="搜索",callback=function() view:submit(keyword) end},
                {text="从最近搜过中删除",callback=function() forget(keyword) end}})
        end),
        on_clear=mine(function()
            self:showWindow(ConfirmBox:new{text="清空全部搜索历史？",ok_text="清空",ok_callback=mine(function()
                local ok,e=store:setSearchHistory({})
                if not ok then return self:error(e) end
                if not view.closed then view:setRecent({}) end
            end)})
        end)}
    view.expired=expired
    if not self:showWindow(view) then return nil end
    view:showKeyboard()
    return view
end
-- `replace`: windows that close once the results are shown.
function Screens:search(query,opts,cursor,previous_books,initial_page,replace)
    local store=self.app:accountStore() or self.app.store
    -- Unreadable history is left alone rather than replaced by this single query.
    local recent=store:getSearchHistory()
    if recent then
        local next_recent={query}
        for _,q in ipairs(recent) do if q~=query and #next_recent<12 then next_recent[#next_recent+1]=q end end
        store:setSearchHistory(next_recent)
    end
    opts=opts or {category="0",sort="1"}
    -- Results for a new query or filter start a new sequence; later pages of an older one drop.
    if not cursor then self.search_seq=(self.search_seq or 0)+1 end
    local seq=self.search_seq
    -- The filters are part of the cache key: the same words under another category or sort are
    -- another result list.
    local key=table.concat({query,opts.category or "",opts.sort or "",tostring(cursor)},"\0")
    local expired=self:accountExpiry()
    local results
    local function mine(fn)
        return function(...)
            if not expired() then return fn(...) end
            self.extending,self.extending_quiet=nil,nil
            if results and not results.closed then results:close() end
        end
    end
    self:task(function()
        local page,e=self.app:cached("search",key,function(c) return c:search(query,opts,cursor) end,{quiet=self.extending_quiet})
        if seq~=self.search_seq then self.extending,self.extending_quiet=nil,nil; return end
        if not page then
            local quiet,view=self.extending_quiet,self.extending
            self.extending,self.extending_quiet=nil,nil
            if view then view.advance_pending=nil end
            -- Cancelled by a change of account: the pages that asked belong to the previous one.
            local askers={view}
            for _,asked in ipairs(replace or {}) do askers[#askers+1]=asked end
            for _,asked in ipairs(askers) do
                if asked.expired and not asked.closed and asked.expired() then asked:close() end
            end
            if quiet or (e and e.code=="CANCELLED") then return end
            return self:error(e)
        end
        results=self:books("“"..query.."”",page,mine(function(next_cursor,books,next_page) self:search(query,opts,next_cursor,books,next_page) end),
            {title="搜索结果",previous_books=previous_books,initial_page=initial_page,replace=replace,
             filters=self:filterChoices(opts,mine(function(next_opts) self:search(query,next_opts,nil,nil,nil,{results}) end)),
             actions={{text="改词",key="edit",callback=mine(function() self:searchPage(query,opts,results) end)}},
             empty_title="没有找到作品",empty_text="换一个关键词、类型或排序再试试。"})
        if results then results.expired=expired end
    end)
end
function Screens:browse(opts)
    opts=opts or self.browse_opts or {category="0",sort="1"}
    self.browse_opts=opts
    return self:list(opts)
end
function Screens:list(opts,cursor,previous_books,initial_page,refresh)
    local target,quiet=self.extending,self.extending_quiet
    self.extending,self.extending_quiet=nil,nil
    -- The open list stays until the new one arrives; cachedView drops a late response for an
    -- earlier filter because the root view changed meanwhile.
    return self:cachedView("list",opts.category..opts.sort..tostring(cursor),function(c) return c:list(opts,cursor) end,function(page,view)
        self.extending=view
        return self:books("分类",page,function(next_cursor,books,next_page)
            self:list(opts,next_cursor,books,next_page) end,
            {title="分类",caption="",nav_key="browse",
             filters=self:filterChoices(opts,function(next_opts) self:browse(next_opts) end),
             state_key="list:"..opts.category..":"..opts.sort,restore_state=not refresh and not cursor,
             actions={self:searchAction()},
             on_refresh=function(v) self.extending,self.extending_quiet=v,false; self:list(opts,nil,nil,nil,true) end,
             refresh=refresh,previous_books=previous_books,initial_page=initial_page})
    end,{target=target,quiet=quiet,refresh=refresh,continuation=cursor~=nil,on_failure=target and refresh and function(_,v)
        v:setNotice{text="刷新失败，显示的是之前的内容",callback=function()
            self.extending,self.extending_quiet=v,false; self:list(opts,nil,nil,nil,true) end}
    end or nil})
end
-- Books whose latest chapter was already seen show no update badge (on construction, refresh
-- and appended pages alike). Returns how many badges it cleared on the given mounted records
-- (cards on screen keep their painted badge otherwise).
function Screens:applySeen(books,mounted)
    local seen=self.app.store:getSeenUpdates() or {}
    local on_screen={}
    for _,book in ipairs(mounted or {}) do on_screen[book]=true end
    local changed=0
    for _,book in ipairs(books or {}) do
        if book.has_update and seen[book.book_id]==book.latest_title then
            book.has_update=false
            if on_screen[book] then changed=changed+1 end
        end
    end
    return changed
end
-- Replace the records of an extended list that a fresh first page lists again, in place.
function Screens:reconcileBooks(view,items)
    local fresh={}
    for _,book in ipairs(items) do if book.book_id then fresh[book.book_id]=book end end
    local books={}
    for i,book in ipairs(view.books) do books[i]=fresh[book.book_id] or book end
    local cleared=self:applySeen(books,view:visibleBooks())>0
    self:rememberCovers(items)
    view:updateBooks(books,nil,nil,cleared)
    return view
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
function Screens:detail(book,fallback,refresh,replace_views)
    self:markSeen(book)
    if fallback and not self.app:readCache("detail",book.book_id) then return fallback() end
    return self:cachedView("detail",book.book_id,function(c) return c:detail(book.book_id) end,function(detail,old_view)
        detail.cover_url=detail.cover_url or book.cover_url
        if old_view and not old_view.closed then old_view:close() end
        for _,stale in ipairs(replace_views or {}) do
            if stale and not stale.closed then stale:close() end
        end
        return self:showDetail(detail)
    end,{refresh=refresh,retain_view=true})
end
-- Honest favorite capability check (UX_SPEC §3.5): never pretend writes are verified.
function Screens:canWriteFavorite()
    if self.plugin and self.plugin.data_source and type(self.plugin.data_source.capabilities)=="function" then
        local caps=self.plugin.data_source:capabilities()
        return type(caps)=="table" and caps.favorite_write=="yes"
    end
    local caps=self.app and self.app.client and self.app.client.capabilities
    return type(caps)=="table" and caps.favorite_write=="yes"
end
-- entry, progress, index, total; with nil progress the fifth value tells "could not be read" (an error)
-- from "never read here" (nil). Only the latter may be replaced by the website's position.
function Screens:localProgress(book)
    local store=self.app:accountStore()
    local progress,e
    if store then progress,e=store:getProgress(book.book_id) end
    if not progress then return nil,nil,nil,nil,e end
    local idx,total,matched=0,0,nil
    for _,entry in ipairs(book.entries or {}) do
        if entry.kind~="volume" then
            total=total+1
            if entry.chapter_key==progress.chapter_key then matched=entry; idx=total end
        end
    end
    return matched,progress,idx,total
end
function Screens:showDetail(book)
    local Detail=require("esjzone.ui.book_detail")
    local covers=self:coverService()
    local entry,progress,idx,total,progress_error=self:localProgress(book)
    local downloaded=self:downloadedKeys(book.book_id)
    local downloaded_count=0
    for _,e in ipairs(book.entries or {}) do
        if e.kind~="volume" and downloaded[e.chapter_key] then downloaded_count=downloaded_count+1 end
    end
    local progress_info
    if entry and total>0 then
        local frac=progress and tonumber(progress.chapter_fraction)
        if frac and frac>=0 and frac<=1 then
            local pct=math.max(0,math.min(1,((idx-1)+frac)/total))
            progress_info={chapter_index=idx,chapter_total=total,percent=pct,
                label=string.format("读到第 %d / %d 章",idx,total)}
        else
            -- Without a saved in-chapter fraction, report chapter index honestly (never show 100% at ch 1 start).
            progress_info={chapter_index=idx,chapter_total=total,
                label=string.format("读到第 %d / %d 章",idx,total)}
        end
    elseif progress then
        progress_info={label="已保存本机阅读断点"}
    elseif progress_error then
        progress_info={label="暂时读不到本机进度"}
    end
    -- Not read on this device: the website's record says where to go on.
    local site=not progress and not progress_error and self.continueRemote and self:websitePosition(book) or nil
    if site then
        progress_info={chapter_index=site.index,chapter_total=site.total,percent=(site.index-1)/site.total,
            label=string.format("网站记录读到第 %d / %d 章，本机还没读过",site.index,site.total)}
    end
    local current=entry or site and site.entry
    local ahead=entry and self:websiteAhead(book,idx,progress.updated_at) or nil
    local writable=self:canWriteFavorite()
    local view
    view=Detail:new{book=book,cover_path=covers:isEnabled() and covers:token(book) or nil,
        downloaded_count=downloaded_count,progress_info=progress_info,favorite_writable=writable,
        progress_strip=self:progressStrip(),
        actions={{key="refresh",text="刷新",icon="refresh",callback=function() self:detail(book,nil,true,{view}) end}},
        downloaded_keys=downloaded,current_key=current and current.chapter_key,website_ahead=ahead,
        on_chapter=function(chapter)
            if site and chapter.chapter_key==site.entry.chapter_key then return self:continueRemote(book,"unread",chapter) end
            self:read(book,{chapter},true)
        end,
        read_label=current and ("继续阅读　"..(current.title or "")) or progress and "继续阅读" or "开始阅读",
        on_catalog=function() self:catalog(book) end,
        on_read=function()
            if site then return self:continueRemote(book,"unread",site.entry) end
            self:continueLocal(book)
        end,
        on_download=function() self:downloadMenu(book,{current_entry=current}) end,
        on_favorite=function() self:toggleFavorite(book,view) end,
        on_comments=function() self:comments(book.title,require("esjzone.adapters.esj.routes").detail(book.book_id)) end,
        on_actions=function() self:detailActions(book,view) end,
        on_summary=function()
            local TextViewer=require("ui/widget/textviewer")
            self:showWindow(TextViewer:new{title=book.title,text=(book.summary or "暂无简介").."\n\n"..(book.canonical_url or "")})
        end}
    -- Also when the stored cover could not be shown (the slot fell back to the jacket).
    view.on_load_covers=function()
        if not (view.cover_path and view.cover_slot and view.cover_slot:isLoaded()) then
            self:loadCovers({book},view,function() view:setCover(covers:token(book)) end)
        end
    end
    if not self:showWindow(view) then return nil end
    view:queueCovers()
    return view
end
function Screens:toggleFavorite(book,view)
    if not self:canWriteFavorite() then
        return self:info("网站收藏写回尚未完成真站验证，当前仅显示只读状态。")
    end
    local account=self.app:account()
    if not account or account.auth_state=="EXPIRED" or book.is_favorite==nil then
        return self:info("无法确认当前收藏状态，请先登录或刷新详情。")
    end
    if view and view._favorite_busy then return end
    if view then view._favorite_busy=true end
    return self:favorite(book,book.is_favorite~=true,view)
end
function Screens:continueLocal(book)
    local store=self.app:accountStore()
    if store then
        local Packaging=require("esjzone.domain.packaging")
        local Epub=require("esjzone.infra.epub")
        local publications,pe=store:listPublications(book.book_id)
        if pe then return self:error(pe) end
        publications=publications or {}
        local progress,pge=store:getProgress(book.book_id)
        if pge then return self:error(pge) end
        local chosen
        if progress and progress.chapter_key then
            chosen=Packaging.choosePublication(publications,progress.chapter_key,{
                preferred_rend_id=progress.rend_id,
                preferred_revision=progress.publication_revision,
                exists=Epub.exists,
            })
            if chosen then
                -- Resume without forcing chapter_index so native saved XPointer (same rendition) or
                -- verified same-content migration (updated/recovered rendition) preserves exact breakpoint.
                local ok,e=self.plugin:readerPort():open(chosen,{user_initiated=true})
                if not ok then self:error(e) end
                return
            end
            -- Saved breakpoint exists, but that chapter is not in any active local EPUB (e.g. it
            -- was removed or its slice vanished). Never silently fall back to chapter 1 and overwrite
            -- the preserved breakpoint: open the saved catalog chapter or ask the user to pick.
            for _,entry in ipairs(book.entries or {}) do
                if entry.kind=="chapter" and entry.chapter_key==progress.chapter_key then
                    return self:read(book,{entry},false,{preferred_rend_id=progress.rend_id,
                        preferred_revision=progress.publication_revision})
                end
            end
            return self:info("上次阅读的章节已不在离线书库中，请从目录选择章节。")
        end
        -- No saved progress (or saved chapter not in local files): resolve the first readable catalog
        -- chapter so a newly downloaded multi-slice book starts at slice 1 rather than the newest slice.
        for _,entry in ipairs(book.entries or {}) do
            if entry.kind=="chapter" then
                local pub,idx=Packaging.choosePublication(publications,entry.chapter_key,{exists=Epub.exists})
                if pub then
                    local ok,e=self.plugin:readerPort():open(pub,{user_initiated=true,
                        chapter_index=#(pub.entries or {})>1 and idx or nil})
                    if not ok then self:error(e) end
                    return
                end
                return self:read(book,{entry},true)
            end
        end
        -- Local-only book without cached catalog entries: prefer earliest slice / oldest active EPUB.
        for i=#publications,1,-1 do
            local pub=publications[i]
            if pub.book_id==book.book_id and Epub.exists(pub.epub_path) then
                local ok,e=self.plugin:readerPort():open(pub,{user_initiated=true})
                if not ok then self:error(e) end
                return
            end
        end
    end
    for _,entry in ipairs(book.entries or {}) do if entry.kind=="chapter" then return self:read(book,{entry},true) end end
    self:error{code="NOT_FOUND",message="暂无可读章节"}
end
function Screens:pickVolume(book,vols,resolved)
    local Packaging=require("esjzone.domain.packaging")
    local list=vols
    if not resolved then
        local store=self.app:accountStore()
        local pubs,pe
        if store then
            pubs,pe=store:listPublications(book.book_id)
            if pe then return self:error(pe) end
        end
        list=Packaging.resolveVolumeTargets(pubs or {},vols or {})
    end
    local downloaded=self:downloadedKeys(book.book_id)
    local items={}
    for _,vol in ipairs(list or {}) do
        local done=0
        for _,entry in ipairs(vol.entries) do if downloaded[entry.chapter_key] then done=done+1 end end
        items[#items+1]={
            text=vol.volume_title,
            value=done.."/"..#vol.entries.." 章",
            callback=function()
                self:confirmDownload(book,vol.entries,{pub_kind="offline_volume",volume_key=vol.volume_key,
                    volume_title=vol.volume_title,pinned=true,label="按卷下载 · "..vol.volume_title})
            end,
        }
    end
    self:menu("按卷下载",items,{caption=book.title})
end
function Screens:updateDownloaded(book)
    local Packaging=require("esjzone.domain.packaging")
    local store=self.app:accountStore()
    local pubs,pe
    if store then
        pubs,pe=store:listPublications(book.book_id)
        if pe then return self:error(pe) end
    end
    pubs=pubs or {}
    local has_volumes=false
    for _,pub in ipairs(pubs) do
        if pub.kind=="offline_volume" and pub.volume_key then has_volumes=true; break end
    end
    if has_volumes then
        local vols=Packaging.volumes(book.entries)
        -- Resolve safe volume_keys against downloaded families (bijective overlap for matched
        -- families; distinct unoccupied keys for unmatched/ambiguous volumes so splits never collide).
        local all_targets=Packaging.resolveVolumeTargets(pubs,vols)
        local targets={}
        for _,t in ipairs(all_targets) do if t.matched then targets[#targets+1]=t end end
        if #targets==1 then
            local vol=targets[1]
            return self:download(book,vol.entries,{pub_kind="offline_volume",volume_key=vol.volume_key,
                volume_title=vol.volume_title,pinned=true,refresh=false})
        elseif #targets>1 then
            return self:pickVolume(book,targets,true)
        elseif #all_targets>1 then
            -- Ambiguous or unrelated catalog reorganization: show picker with safe unoccupied keys.
            return self:pickVolume(book,all_targets,true)
        end
    end
    self:download(book,book.entries,{pub_kind="offline_book",pinned=true,refresh=true})
end
function Screens:bookCacheInfo(book)
    local store=self.app:accountStore()
    local pubs=store and store:listPublications(book.book_id) or {}
    local archived_pubs=(store and store.listArchivedPublications and store:listArchivedPublications(book.book_id)) or {}
    local Epub=require("esjzone.infra.epub")
    local total_bytes,chapters,active_count,archived_count=0,0,0,0
    local seen,seen_paths={},{}
    local function add_size(pub)
        local p=pub and pub.epub_path
        if p and not seen_paths[p] and Epub.exists(p) then
            seen_paths[p]=true
            local f=io.open(p,"rb")
            if f then total_bytes=total_bytes+(f:seek("end") or 0); f:close() end
        end
    end
    for _,pub in ipairs(pubs) do
        active_count=active_count+1
        add_size(pub)
        for _,e in ipairs(pub.entries or {}) do
            if not seen[e.chapter_key] then seen[e.chapter_key]=true; chapters=chapters+1 end
        end
    end
    for _,pub in ipairs(archived_pubs) do
        archived_count=archived_count+1
        add_size(pub)
    end
    local mb=string.format("%.2f MiB",total_bytes/(1024*1024))
    local rows={
        {text="本机保存的章节",value=tostring(chapters).." 章"},
        {text="活跃离线文件",value=tostring(active_count).." 个"},
        {text="已归档旧版本",value=tostring(archived_count).." 个"},
        {text="本地 EPUB 占用",value=mb},
        {text="目录修订",value=book.catalog_revision and book.catalog_revision:sub(1,12) or "—"},
    }
    return self:menu("缓存与版本信息",rows,{caption=book.title})
end
function Screens:detailActions(book,detail_view)
    local menu_view
    local items={
        {section=true,text="同步"},
        {text="从网站进度继续",callback=function() self:continueRemote(book) end},
        {text="阅读进度与同步",callback=function() self:syncStatus(book) end},
        {section=true,text="离线内容"},
        {text="更新已下载内容",callback=function() self:updateDownloaded(book) end},
        {text="书本缓存与版本信息",callback=function() self:bookCacheInfo(book) end},
        {section=true,text="详情"},
        {text="刷新目录与详情",callback=function() self:detail(book,nil,true,{menu_view,detail_view}) end},
    }
    menu_view=self:menu(book.title,items,{caption="更多操作",grouped=true})
    return menu_view
end
function Screens:favorite(book,desired,detail_view)
    self:task(function()
        local value,e=self.app:run("处理中…",function(c) return c:setFavorite(book.book_id,desired) end)
        if detail_view then detail_view._favorite_busy=nil end
        if value then
            book.is_favorite=desired
            -- Update the detail button in place instead of jumping away from the book.
            if detail_view and not detail_view.closed and detail_view.setFavorite then
                detail_view:setFavorite(desired,true)
            end
            -- Synchronize account-scoped detail & favorites caches so reopening reflects the write.
            local store=self.app:accountStore()
            if store and store.getCacheEntry and store.putCacheEntry and self.app.cacheKey then
                local dk=self.app:cacheKey("detail",book.book_id)
                local dc=store:getCacheEntry(dk)
                if dc and type(dc.value)=="table" then
                    dc.value.is_favorite=desired
                    store:putCacheEntry(dk,"detail",dc.value,dc.fetched_at or os.time())
                end
                local fk=self.app:cacheKey("favorites","nil")
                local fc=store:getCacheEntry(fk)
                if fc and type(fc.value)=="table" then
                    store:putCacheEntry(fk,"favorites",fc.value,0)
                end
            end
            local state=self:rootState("favorites")
            if state then state.fetched_at=0 end
            self:notify(desired and "已加入收藏" or "已取消收藏")
        else self:error(e) end
    end,function()
        if detail_view then detail_view._favorite_busy=nil end
    end)
end
-- Chapters the reader downloaded. Chapters kept by reading or preloading online are not among them;
-- with `any` they are (their text needs no second request).
function Screens:downloadedKeys(book_id,any)
    local store=self.app:accountStore()
    local keys={}
    for _,pub in ipairs(store and store:listPublications(book_id) or {}) do
        if tostring(pub.book_id)==tostring(book_id) and not pub.archived and (any or pub.pinned~=false) then
            for _,entry in ipairs(pub.entries or {}) do keys[entry.chapter_key]=true end
        end
    end
    return keys
end
-- Catalog (UX_SPEC §3.6): one-row toolbar (正序/倒序, 定位当前, 分卷, 搜目录, 下载) + collapsible
-- volumes; every toggle/sort/jump repaints only the list viewport.
function Screens:catalog(book,opts)
    if type(opts)=="string" then opts={query=opts} end
    opts=opts or {}
    -- From the reader, the chapter on screen is "current"; an unverifiable position is none
    -- (the saved breakpoint may lag behind the page the reader shows).
    local current
    local from_site=false
    if opts.live then current=opts.current_entry
    else
        local progress,progress_error,_
        current,progress,_,_,progress_error=self:localProgress(book)
        -- Not read on this device: the website's record.
        if not progress and not progress_error then
            local site=self:websitePosition(book)
            if site then current,from_site=site.entry,true end
        end
    end
    local downloaded=self:downloadedKeys(book.book_id)
    local reverse=opts.reverse==true
    local query=opts.query
    local collapsed={}
    local chapters,vol_order,vol_stats={},{},{}
    local current_vol_key,current_position
    local vol_seq,last_raw_id,last_title=0,nil,nil
    local chapter_vol={}
    for _,entry in ipairs(book.entries or {}) do
        if entry.kind=="volume" then
            -- Explicit volume separator starts a distinct volume bucket even when titles repeat.
            vol_seq=vol_seq+1
            last_raw_id=entry.volume_id or ("__sep_"..vol_seq)
            last_title=entry.title
        else
            chapters[#chapters+1]=entry
            if current and entry.chapter_key==current.chapter_key then current_position=#chapters end
            local vt=(entry.volume_title and entry.volume_title~="") and entry.volume_title or nil
            local vid
            if type(entry.volume_id)=="string" and entry.volume_id~="" then
                vid=entry.volume_id
            elseif vt then
                if last_title~=vt or not last_raw_id then
                    vol_seq=vol_seq+1; last_raw_id="__title_"..vol_seq; last_title=vt
                end
                vid=last_raw_id
            end
            chapter_vol[entry]=vid
            if vid then
                if not vol_stats[vid] then
                    vol_stats[vid]={key=vid,title=vt or vid,total=0,done=0}
                    vol_order[#vol_order+1]=vol_stats[vid]
                end
                vol_stats[vid].total=vol_stats[vid].total+1
                if downloaded[entry.chapter_key] then vol_stats[vid].done=vol_stats[vid].done+1 end
                if current and entry.chapter_key==current.chapter_key then current_vol_key=vid end
            end
        end
    end
    local view,rebuild_rows
    local current_row_index,vol_row_index
    local function caption_text()
        if query and query~="" then return "筛选“"..query.."”" end
    end
    local function build_rows()
        local rows={}
        current_row_index,vol_row_index=nil,{}
        local list={}
        for i=1,#chapters do list[i]=chapters[reverse and (#chapters-i+1) or i] end
        local seen_vol
        for i,chapter in ipairs(list) do
            local match=not query or query=="" or (chapter.title or ""):find(query,1,true)
            if match then
                local vid=chapter_vol[chapter]
                if vid and vid~=seen_vol then
                    seen_vol=vid
                    local stat=vol_stats[vid]
                    local vkey=vid
                    rows[#rows+1]={section_toggle=true,text=stat and stat.title or vkey,collapsed=collapsed[vkey]==true,
                        value=stat and (stat.total.." 章"..(stat.done==stat.total and " · 已全部下载"
                            or stat.done>0 and " · 已下载 "..stat.done or "")) or nil,
                        callback=function()
                            collapsed[vkey]=not collapsed[vkey] or nil
                            rebuild_rows()
                        end}
                    if not vol_row_index[vkey] then vol_row_index[vkey]=#rows end
                end
                if not (vid and collapsed[vid] and (not query or query=="")) then
                    local ch=chapter
                    local is_cur=current~=nil and ch.chapter_key==current.chapter_key
                    local position=reverse and (#chapters-i+1) or i
                    rows[#rows+1]={text=ch.title or "未命名章节",bold=is_cur,mark=is_cur,plain=true,
                        position=position,volume=vid and vol_stats[vid] and vol_stats[vid].title,
                        dim=current_position~=nil and position<current_position,
                        value=is_cur and (from_site and "网站读到这里" or "读到这里") or downloaded[ch.chapter_key] and "已下载"
                            or ch.kind=="external" and "站外" or nil,
                        callback=ch.kind=="chapter" and function()
                            -- The website's record may have moved on since it was saved: ask again.
                            if is_cur and from_site and self.continueRemote then
                                return self:continueRemote(book,"unread",ch)
                            end
                            self:read(book,{ch},true)
                        end
                            or function() self:info("此章节为站外来源，无法在插件内直接阅读或下载。") end}
                    if is_cur then current_row_index=#rows end
                end
            end
        end
        return rows
    end
    rebuild_rows=function()
        if not view or view.closed then return end
        view.rows=build_rows()
        view:invalidateRows()
        view:refreshBody()
        view:setCaption(caption_text())
    end
    local toolbar={
        {key="sort",text=reverse and "倒序" or "正序",callback=function()
            reverse=not reverse
            view:setToolbarText("sort",reverse and "倒序" or "正序")
            view.page=1
            rebuild_rows()
        end},
        {key="locate",text="定位当前",callback=function()
            if not current then return self:info("还没有这本书的本机阅读记录。") end
            if current_vol_key and collapsed[current_vol_key] then collapsed[current_vol_key]=nil end
            if query and query~="" then
                query=nil
                view:setToolbarText("search","搜目录")
            end
            rebuild_rows()
            if current_row_index then
                view:goToIndex(current_row_index,true)
            else
                self:info("当前阅读章节不在最新目录中。")
            end
        end},
    }
    if #vol_order>1 then
        toolbar[#toolbar+1]={key="volumes",text="分卷 ▾",callback=function()
            local choices={}
            for _,stat in ipairs(vol_order) do
                local vkey=stat.key
                choices[#choices+1]={text=stat.title.."（"..stat.done.."/"..stat.total.." 章）",callback=function()
                    collapsed[vkey]=nil
                    if query and query~="" then query=nil; view:setToolbarText("search","搜目录") end
                    rebuild_rows()
                    if vol_row_index[vkey] then view:goToIndex(vol_row_index[vkey],true) end
                end}
            end
            self:choose("跳到分卷",choices)
        end}
    end
    toolbar[#toolbar+1]={key="search",text=(query and query~="") and "清筛选" or "搜目录",callback=function()
        if query and query~="" then
            query=nil
            view:setToolbarText("search","搜目录")
            view.page=1
            rebuild_rows()
            return
        end
        self:input("目录搜索","标题关键词",function(q)
            q=(q or ""):match("^%s*(.-)%s*$")
            query=q~="" and q or nil
            view:setToolbarText("search",query and "清筛选" or "搜目录")
            view.page=1
            rebuild_rows()
        end)
    end}
    toolbar[#toolbar+1]={key="download",text="下载 ▾",callback=function()
        self:downloadMenu(book,{current_entry=current,live=opts.live})
    end}
    -- What a page holds, shown above the page track (also while dragging it).
    local function page_label(v,page)
        local shown={}
        for _,entry in ipairs(v.pages and v.pages[page] or {}) do
            if entry.item and entry.item.position then shown[#shown+1]=entry.item end
        end
        local first,last=shown[1],shown[#shown]
        if not first or query and query~="" then return page.." / "..v:pageCount() end
        local range=first.position==last.position and first.position or first.position.."–"..last.position
        -- A page across two volumes is named after the one in its middle.
        local volume=shown[math.ceil(#shown/2)].volume
        return (volume and volume.." · " or "")..range.." / "..#chapters.." 章"
    end
    local function volume_pages(v)
        local marks,seen={},{}
        for _,index in pairs(vol_row_index or {}) do
            local page=v._page_of and v._page_of[index]
            if page and not seen[page] then seen[page]=true; marks[#marks+1]=page end
        end
        table.sort(marks)
        return marks
    end
    local rows=build_rows()
    view=require("esjzone.ui.rows"):new{title=book.title,caption=caption_text(),back=true,
        toolbar=toolbar,rows=rows,start_index=current_row_index,scrub={label=page_label,marks=volume_pages},
        empty_text="没有匹配的章节",progress_strip=self:progressStrip()}
    self:showWindow(view)
    return view
end
-- Unified download confirmation: shows selected, already-downloaded, external (never silently
-- dropped as "complete"), and packaging mode; enqueues immediately without blocking UI.
function Screens:confirmDownload(book,raw_entries,options)
    options=options or {}
    local downloaded=self:downloadedKeys(book.book_id,true)
    local supported,external,already,to_fetch={},{},0,0
    for _,entry in ipairs(raw_entries or {}) do
        if entry.kind~="volume" then
            if entry.kind=="chapter" or entry.kind==nil then
                supported[#supported+1]=entry
                if downloaded[entry.chapter_key] and not options.refresh then already=already+1
                else to_fetch=to_fetch+1 end
            else
                external[#external+1]=entry
            end
        end
    end
    if #supported==0 then
        if #external>0 then return self:info("所选的 "..#external.." 个章节均为站外来源，无法自动下载。") end
        return self:error{message="暂无可下载章节"}
    end
    local kind=options.pub_kind or "custom_selection"
    local eff_options={}
    for k,v in pairs(options) do eff_options[k]=v end
    -- A selection containing unsupported external chapters must never be registered as a complete
    -- offline_book / offline_volume family or replace an existing complete family.
    local downgraded=false
    if #external>0 and (kind=="offline_book" or kind=="offline_volume") then
        kind="custom_selection"
        eff_options.pub_kind="custom_selection"
        eff_options.volume_key=nil
        eff_options.volume_title=nil
        downgraded=true
    end
    local mode_label=kind=="offline_volume" and "按卷合包" or kind=="offline_book" and "整本合包"
        or (#supported==1 and "单章离线" or "选章合包")
    local lines={
        (options.label or "确认后台下载").."（"..mode_label.."）",
        string.format("站内可下载：%d 章（本机已有 %d 章，需联网 %d 章）",#supported,already,to_fetch),
    }
    if #external>0 then
        if downgraded then
            lines[#lines+1]=string.format("注意：包含 %d 个站外章节无法自动下载，本次将以选章合包仅保存上述 %d 个站内章节，不会覆盖已有整本或分卷。",
                #external,#supported)
        else
            lines[#lines+1]=string.format("注意：包含 %d 个站外章节无法自动下载，本次将仅下载上述 %d 个站内章节。",
                #external,#supported)
        end
    end
    lines[#lines+1]="确认后立即加入后台队列，可继续看书。"
    return self:showWindow(ConfirmBox:new{
        text=table.concat(lines,"\n"),
        ok_text="开始后台下载",
        cancel_text="取消",
        ok_callback=function()
            self:download(book,supported,eff_options)
        end,
    })
end
-- Efficient download presets (UX_SPEC §3.6): current volume, pick volume, next 20/50,
-- all unread, whole book, start..end chapter range, or manual checkbox selection.
function Screens:downloadMenu(book,opts)
    opts=opts or {}
    local Packaging=require("esjzone.domain.packaging")
    local current
    if opts.live then current=opts.current_entry else current=opts.current_entry or self:localProgress(book) end
    local all_entries={}
    local start_idx=1
    for _,entry in ipairs(book.entries or {}) do
        if entry.kind~="volume" then
            all_entries[#all_entries+1]=entry
            if current and entry.chapter_key==current.chapter_key then start_idx=#all_entries end
        end
    end
    if #all_entries==0 then return self:error{message="暂无可下载章节"} end
    local function slice_from(from,count)
        local out={}
        local last=count and math.min(#all_entries,from+count-1) or #all_entries
        for i=from,last do out[#out+1]=all_entries[i] end
        return out
    end
    local vols=Packaging.volumes(book.entries)
    local choices={}
    if #vols>1 then
        -- Direct shortcut for the volume containing the current chapter (UX_SPEC §3.6).
        local cur_vol
        if current then
            for _,vol in ipairs(vols) do
                for _,e in ipairs(vol.entries) do
                    if e.chapter_key==current.chapter_key then cur_vol=vol; break end
                end
                if cur_vol then break end
            end
        end
        if cur_vol then
            choices[#choices+1]={text="下载本卷 · "..cur_vol.volume_title.."（"..#cur_vol.entries.." 章）",callback=function()
                local store=self.app:accountStore()
                local pubs,pe
                if store then pubs,pe=store:listPublications(book.book_id); if pe then return self:error(pe) end end
                local resolved=Packaging.resolveVolumeTargets(pubs or {},vols)
                local target=cur_vol
                for _,rv in ipairs(resolved) do
                    if rv.raw_volume_id==cur_vol.raw_volume_id and rv.volume_title==cur_vol.volume_title then target=rv; break end
                end
                self:confirmDownload(book,target.entries,{pub_kind="offline_volume",volume_key=target.volume_key,
                    volume_title=target.volume_title,pinned=true,label="下载本卷 · "..target.volume_title})
            end}
        end
        choices[#choices+1]={text="按卷下载（共 "..#vols.." 卷）",callback=function() self:pickVolume(book,vols) end}
    end
    -- From the reader without a verified chapter there is no "current" to count from.
    local remaining=(opts.live and not current) and 0 or #all_entries-start_idx+1
    if remaining>20 then
        local next20=slice_from(start_idx,20)
        choices[#choices+1]={text="从当前章起下载后 20 章",callback=function()
            self:confirmDownload(book,next20,{pub_kind="custom_selection",pinned=true,label="后 20 章"})
        end}
    end
    if remaining>50 then
        local next50=slice_from(start_idx,50)
        choices[#choices+1]={text="从当前章起下载后 50 章",callback=function()
            self:confirmDownload(book,next50,{pub_kind="custom_selection",pinned=true,label="后 50 章"})
        end}
    end
    local unread=slice_from(start_idx,nil)
    if #unread>0 and start_idx>1 then
        choices[#choices+1]={text="下载全部未读（共 "..#unread.." 章）",callback=function()
            self:confirmDownload(book,unread,{pub_kind="custom_selection",pinned=true,label="全部未读"})
        end}
    end
    choices[#choices+1]={text="下载整本（共 "..#all_entries.." 章）",callback=function()
        self:confirmDownload(book,all_entries,{pub_kind="offline_book",pinned=true,label="整本下载"})
    end}
    choices[#choices+1]={text="选择起止章节（1–"..#all_entries.."）",callback=function()
        self:input("起止章节","例如 1-50 或 20-80",function(text)
            local a,b=(text or ""):match("^%s*(%d+)%s*[-~到至]%s*(%d+)%s*$")
            a,b=tonumber(a),tonumber(b)
            if not a or not b or a<1 or b<a or b>#all_entries then
                return self:info("请输入有效的起止章号，例如 1-"..math.min(50,#all_entries))
            end
            local range={}
            for i=a,b do range[#range+1]=all_entries[i] end
            self:confirmDownload(book,range,{pub_kind="custom_selection",pinned=true,
                label="第 "..a.."–"..b.." 章"})
        end)
    end}
    choices[#choices+1]={text="手动勾选章节",callback=function() self:pickChapters(book) end}
    return self:choose("下载章节",choices)
end
-- Whether nothing but a toast (or an invisible trap) lies above the window.
local function is_top(view)
    for i=#UIManager._window_stack,1,-1 do
        local widget=UIManager._window_stack[i].widget
        if widget==view then return true end
        if not widget.toast and not widget.invisible then return false end
    end
    return false
end
-- The comments seen last time open at once; the site is asked in the background (it can pause for
-- many seconds) and the open list is updated in place. A tap cancels quiet work, so the update is
-- tried again a few times.
function Screens:comments(title,path)
    local function load_page(c)
        local page,e=c:comments(path)
        return page and {items=page.items},e
    end
    local cached=self.app:readCache("comments",path)
    local view=cached and self:showComments(title,path,cached,{updating=true}) or nil
    local account=self.app:account()
    local owner=account and account.account_key
    local tries,waits=0,0
    local fetch
    -- One pending run at a time, however it was asked for.
    local function later(seconds)
        UIManager:unschedule(fetch)
        UIManager:scheduleIn(seconds,fetch)
    end
    fetch=function()
        UIManager:unschedule(fetch)
        local now=self.app:account()
        if self.exiting or view and view.closed or owner~=(now and now.account_key) then return end
        -- Not while other work runs or something (the comment editor) is open above the list.
        if view and (self.app.worker and self.app.worker.busy or not is_top(view)) then
            waits=waits+1
            return later(waits>60 and 5 or 1)
        end
        self:task(function()
            local page,e=self.app:cached("comments",path,load_page,{quiet=view~=nil})
            if view and view.closed then return end
            if page and page.cache_state~="offline" then
                if not view then return self:showComments(title,path,page) end
                UIManager:unschedule(fetch)
                view:setNotice(nil)
                view:updateComments(page)
            elseif not view then
                if page then return self:showComments(title,path,page,{stale=true}) end
                self:error(e)
            elseif e and e.code=="CANCELLED" and tries<3 then
                tries=tries+1
                later(3)
            else
                view:updateComments(nil)
                if e and e.code=="CANCELLED" then return end
                view:setNotice{text=page and "网络不可用，显示的是之前的评论" or "更新失败，显示的是之前的评论",
                    callback=function() view:setNotice(nil); view:reload() end}
            end
        end)
    end
    if view then view.reload=function() tries,waits=0,0; view:updateComments(nil,true); fetch() end end
    if view then later(0.2) else fetch() end
end
local function comment_author(c) return (c.author and c.author~="") and c.author or "匿名" end
-- "2026-12-23 21:03:11" -> "12 月 23 日 21:03"; the year only when it is not this one. The site's
-- clock may be in another time zone, so no "today" is derived. Other formats are shown as they are.
local function comment_time(value)
    local y,m,d,hm=(value or ""):match("^(%d%d%d%d)[-/](%d+)[-/](%d+)%s+(%d+:%d+)")
    if not y then return value or "" end
    if y==os.date("%Y") then return tonumber(m).." 月 "..tonumber(d).." 日 "..hm end
    return y.." 年 "..tonumber(m).." 月 "..tonumber(d).." 日"
end
-- Comments: newest first by default (parsed page order reversed), toggled in place; a quoted comment
-- takes two grey lines; a tap shows the full text or replies. Unsupported glyphs are dropped, rare
-- CJK characters kept.
function Screens:showComments(title,path,page,opts)
    opts=opts or {}
    local Util=require("esjzone.domain.util")
    local newest_first=opts.newest_first~=false
    local view
    -- Row objects are built once: an order toggle reverses references, so measured comment
    -- heights (cached per row object) are reused.
    local base,shown
    local function signature(items)
        local parts={}
        for i,c in ipairs(items) do parts[i]=(c.id or "").."\1"..(c.text or "").."\1"..(c.reply_key or "") end
        return table.concat(parts,"\2")
    end
    local function take(items)
        base,shown={},signature(items)
        for _,current in ipairs(items) do
            local body=Util.stripUnsupportedGlyphs(current.text or "")
            local quote=current.quote and Util.stripUnsupportedGlyphs(current.quote):match("^%s*(.-)%s*$") or ""
            base[#base+1]={text=comment_author(current),bold=true,value=comment_time(current.time),
                body=body,body_lines=6,quote=quote~="" and quote or nil,callback=function()
                    self:commentActions(title,path,current,(quote~="" and "「"..quote.."」\n" or "")..body,view) end}
        end
    end
    take(page.items or {})
    local function build()
        local rows={}
        if not newest_first then for n=1,#base do rows[n]=base[n] end; return rows end
        for n=#base,1,-1 do rows[#rows+1]=base[n] end
        return rows
    end
    local function order_text() return newest_first and "最新在前" or "最早在前" end
    local function caption(updating) return title.." · "..#base.." 条"..(updating and " · 正在更新" or "") end
    view=require("esjzone.ui.rows"):new{title="评论",caption=caption(opts.updating),back=true,rows=build(),
        empty_text="还没有评论",
        actions={{key="order",text=order_text(),alt_text="最早在前",callback=function()
                newest_first=not newest_first
                view.rows=build(); view.page=1; view:invalidateRows(); view:refreshBody()
                view:setActionText("order",order_text())
            end},
            {key="refresh",text="刷新",icon="refresh",callback=function()
                if view.reload then return view:reload() end
                view:close(); self:comments(title,path)
            end},
            {key="write",text="写评论",callback=function() self:writeComment(title,path,nil,view) end}}}
    -- nil: nothing new arrived (`updating` says whether a request is running).
    function view:updateComments(fresh,updating)
        if self.closed then return end
        if fresh and signature(fresh.items or {})~=shown then
            take(fresh.items or {})
            self.rows=build(); self:invalidateRows(); self:refreshBody()
        end
        self:setCaption(caption(updating))
    end
    self:showWindow(view)
    if opts.stale then view:setNotice{text="网络不可用，显示的是之前的评论",callback=function()
        view:close(); self:comments(title,path) end} end
    return view
end
function Screens:commentActions(title,path,comment,body,view)
    local function full()
        local TextViewer=require("ui/widget/textviewer")
        self:showWindow(TextViewer:new{title=comment_author(comment)..((comment.floor or "")~="" and (" · "..comment.floor) or ""),
            text=body})
    end
    if not comment.reply_key then return full() end
    return self:choose(comment_author(comment),{
        {text="查看全文",callback=full},
        {text="回复",callback=function() self:writeComment(title,path,comment,view) end},
    })
end
-- Drafts survive cancel and failed sends (per comment thread and reply target) until a send is
-- confirmed. An uncertain write keeps the draft and is never resent automatically.
function Screens:writeComment(title,path,reply_to,view)
    self.comment_drafts=self.comment_drafts or {}
    -- Drafts belong to the signed-in account: the same Screens survives logout and login.
    local account=self.app:account()
    local owner=account and account.account_key or ""
    local key=owner.."\0"..tostring(path).."\0"..tostring(reply_to and reply_to.reply_key or "")
    local function keep(text)
        if type(text)=="string" and not text:match("^%s*$") then self.comment_drafts[key]=text else self.comment_drafts[key]=nil end
    end
    self:input(reply_to and ("回复 "..comment_author(reply_to)) or "写评论","",function(text)
        keep(text)
        if not self.comment_drafts[key] then return end
        self:task(function()
            local page,e=self.app:run("发送中…",function(c) return c:postComment(path,text,reply_to and reply_to.reply_key) end)
            local now=self.app:account()
            if (now and now.account_key or "")~=owner then return end
            if not page then
                if e and e.code=="WRITE_UNCERTAIN" then
                    return self:info("评论可能已经发送。请先刷新评论确认；草稿已保留，确认未发送后再提交。")
                end
                return self:error(e)
            end
            self.comment_drafts[key]=nil
            -- The next opening starts from the list that holds this comment.
            self.app:writeCache("comments",path,{items=page.items})
            if view then view:close() end
            self:showComments(title,path,page)
            self:notify("评论已发送")
        end)
    end,false,self.comment_drafts[key],false,true,keep)
end
-- Multi-select list: items {text, section?}; on_confirm receives the chosen items.
function Screens:pickDownloads(books,on_confirm)
    local groups,selected,expanded={},{},{}
    for _,book in ipairs(books) do
        local chapters,seen,downloaded={},{},{}
        for _,pub in ipairs(book.publications or {}) do
            for _,entry in ipairs(pub.entries or {}) do
                if pub.pinned~=false then downloaded[entry.chapter_key]=true end
                if not seen[entry.chapter_key] then chapters[#chapters+1]=entry; seen[entry.chapter_key]=true end
            end
        end
        table.sort(chapters,function(a,b)
            return (tonumber(a.chapter_key:match("(%d+)%.html$")) or 0)<(tonumber(b.chapter_key:match("(%d+)%.html$")) or 0)
        end)
        local kept=0
        for _,chapter in ipairs(chapters) do if not downloaded[chapter.chapter_key] then kept=kept+1 end end
        groups[#groups+1]={book=book,chapters=chapters,downloaded=downloaded,kept=kept}; selected[tostring(book.book_id)]={}
    end
    local view,update
    -- Selection changes repaint the list viewport and the chrome in place (no shell rebuild).
    local function apply()
        update()
        view:invalidateRows(); view:refreshBody()
        view:setCaption(view.caption); view:setActionText("select_all",view.actions[1].text); view:setFooter(view.footer)
    end
    update=function()
        local rows,total,count={ },0,0
        for _,group in ipairs(groups) do
            local id=tostring(group.book.book_id)
            local choices,n=selected[id],0
            for _,chapter in ipairs(group.chapters) do if choices[chapter.chapter_key] then n=n+1 end end
            total=total+#group.chapters; count=count+n
            rows[#rows+1]={text=group.book.title,subtitle="已选 "..n.." / "..#group.chapters.." 章"
                    ..(group.kept>0 and "，其中自动保存的 "..group.kept.." 章" or ""),
                check=n==#group.chapters and n>0 or n>0 and "partial" or false,expanded=expanded[id],
                callback=function()
                    for _,chapter in ipairs(group.chapters) do choices[chapter.chapter_key]=n~=#group.chapters or nil end
                    apply()
                end,
                expand_callback=function() expanded[id]=not expanded[id]; apply() end}
            if expanded[id] then
                for _,chapter in ipairs(group.chapters) do
                    local key=chapter.chapter_key
                    rows[#rows+1]={text=chapter.title or key,check=choices[key]==true,indent=true,
                        value=not group.downloaded[key] and "自动保存" or nil,
                        callback=function() choices[key]=not choices[key] or nil; apply() end}
                end
            end
        end
        view.rows=rows; view.caption="已选 "..count.." / "..total.." 章"
        view.actions={{key="select_all",text=count==total and "取消全选" or "全选",alt_text="取消全选",callback=function()
            for _,group in ipairs(groups) do
                for _,chapter in ipairs(group.chapters) do selected[tostring(group.book.book_id)][chapter.chapter_key]=count~=total or nil end
            end
            apply()
        end}}
        view.footer={text=count>0 and "删除 "..count.." 章" or "请选择要删除的章节",enabled=count>0,callback=function()
            if count>0 then on_confirm(require("esjzone.domain.util").copy(selected),count,view) end
        end}
    end
    view=require("esjzone.ui.rows"):new{title="管理本机章节",back=true,rows={},footer={text="请选择章节"}}
    update(); view:refresh(); self:showWindow(view)
    return view
end
-- Multi-select list: a checkbox tap rebuilds and repaints only its own row, the caption,
-- the select-all action and the footer button.
function Screens:pick(title,items,label,on_confirm)
    local selected,count,total={},0,0
    for _,item in ipairs(items) do if not item.section and not item.disabled then total=total+1 end end
    local view,row_for
    local function footer()
        return {text=count>0 and label(count) or "请选择",enabled=count>0,callback=function()
            local chosen={}
            for n,item in ipairs(items) do if selected[n] then chosen[#chosen+1]=item end end
            view:close()
            on_confirm(chosen)
        end}
    end
    local function caption() return "已选 "..count.." / "..total end
    local function all_label() return count==total and total>0 and "取消全选" or "全选" end
    local function update_chrome()
        view:setCaption(caption()); view:setActionText("select_all",all_label()); view:setFooter(footer())
    end
    row_for=function(n,item)
        if item.section then return {section=true,text=item.text} end
        if item.disabled then return {text=item.text,value=item.disabled} end
        return {text=item.text,subtitle=item.subtitle,check=selected[n]==true,callback=function()
            selected[n]=not selected[n] or nil
            count=count+(selected[n] and 1 or -1)
            view:replaceRow(n,row_for(n,item))
            update_chrome()
        end}
    end
    local function all_rows()
        local rows={}
        for n,item in ipairs(items) do rows[n]=row_for(n,item) end
        return rows
    end
    view=require("esjzone.ui.rows"):new{title=title,back=true,rows=all_rows(),caption=caption(),footer=footer(),
        actions={{key="select_all",text=all_label(),alt_text="取消全选",callback=function()
            local all=count==total
            for n,item in ipairs(items) do if not item.section and not item.disabled then selected[n]=not all or nil end end
            count=all and 0 or total
            view.rows=all_rows(); view:invalidateRows(); view:refreshBody()
            update_chrome()
        end}}}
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
        self:confirmDownload(book,entries,{pub_kind="custom_selection",pinned=true,label="手动选章"})
    end)
end
-- Reading/download methods are bound by the main composition root.
return Screens
