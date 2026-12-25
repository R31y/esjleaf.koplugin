local WidgetContainer=require("ui/widget/container/widgetcontainer")
local UIManager=require("ui/uimanager")
local DataStorage=require("datastorage")
local App=require("esjleaf.services.application")
local Client=require("esjleaf.adapters.esj.client")
local EsjDataSource=require("esjleaf.adapters.esj.data_source")
local Http=require("esjleaf.infra.http")
local Worker=require("esjleaf.koreader.worker")
local WorkerBus=require("esjleaf.worker.bus")
local Screens=require("esjleaf.ui.screens")
local shared_app, shared_bus, shared_source
local function chapterIndex(entries,key)
    for i,entry in ipairs(entries) do if entry.chapter_key==key then return i end end
end
local function neighbor(entries,from,step)
    local i=from and from+step
    while i and entries[i] do
        if entries[i].kind=="chapter" then return entries[i],i end
        i=i+step
    end
end
local ESJ=WidgetContainer:extend{name="esjleaf",is_doc_only=false,version="1.1.0"}
local shared_covers
local shared_downloads
local shared_flush_missed
local shared_hosts=setmetatable({},{__mode="k"})
local function broadcast_strip(summary)
    for host in pairs(shared_hosts) do
        if host.screens and host.screens.syncProgressStrip then host.screens:syncProgressStrip(summary) end
    end
end
local function notify_toast(text)
    if type(text)~="string" or text=="" then return end
    for host in pairs(shared_hosts) do
        if host.screens and host.screens:hasOpenWindows() and host.screens.notify then
            host.screens:notify(text)
            return
        end
    end
    local ok_n,Notification=pcall(require,"ui/widget/notification")
    if ok_n and Notification then UIManager:show(Notification:new{text=text,timeout=3,toast=true}) end
end
local function on_shell_after_close()
    if shared_covers then shared_covers:wakeSoon() end
    UIManager:nextTick(function()
        local ReaderUI = package.loaded["apps/reader/readerui"]
        local rui = type(ReaderUI) == "table" and ReaderUI.instance or nil
        local port = rui and rui.esjleaf and rui.esjleaf.port or nil
        if port and port.onUncovered then port:onUncovered() end
    end)
end
local function install_shell_close_hook()
    local ok_sh, Shell = pcall(require, "esjleaf.ui.shell")
    if ok_sh and type(Shell) == "table" and Shell.after_close ~= on_shell_after_close then
        Shell.after_close = on_shell_after_close
    end
end
-- One cover scheduler for every screen and host (FileManager, ReaderUI): the window stack decides
-- which view it serves, so a host switch cannot leave a second scheduler working behind ReaderUI.
function ESJ:coverService()
    if not shared_covers then
        local Covers=require("esjleaf.services.covers")
        shared_covers=Covers.new{store=shared_app.store,bus=shared_bus,http=shared_app.client and shared_app.client.http,
            -- Shelves carry no cover URLs and ESJ Zone shows book details only when signed in.
            ensure_session=function()
                local snap=shared_app.client:snapshot()
                local key=snap.account and snap.account.account_key
                if key then shared_bus:ensureSession(key,snap.generation,snap.jar) end
            end,
            schedule=function(delay,fn) UIManager:scheduleIn(delay,fn) end,
            unschedule=function(fn) UIManager:unschedule(fn) end}
        require("esjleaf.ui.kit").setCoverLoader(function(token) return shared_covers:image(token) end)
        local Shell=require("esjleaf.ui.shell")
        install_shell_close_hook()
        Shell.after_show=function() shared_covers:wakeSoon() end
        Shell.after_paint=function(view) shared_covers:painted(tostring(view)) end
        Shell.on_showing_reader=function() shared_covers:hold() end
        Shell.on_network_connected=function()
            if shared_bus:isNetworkDown() then
                shared_bus:onNetworkConnected(); shared_covers:resume()
                if shared_downloads then shared_downloads:onNetworkConnected() end
                -- No host saw this reconnect: the next host flushes pending sync.
                shared_flush_missed=true
            end
        end
    end
    return shared_covers
end
local cached_mem_mib
local function device_mem_mib()
    if cached_mem_mib ~= nil then return cached_mem_mib or nil end
    local f = io.open("/proc/meminfo", "r")
    if f then
        local first = f:read("*l")
        f:close()
        local kb = first and tonumber(first:match("MemTotal:%s*(%d+)"))
        if kb and kb > 0 then cached_mem_mib = math.floor(kb / 1024); return cached_mem_mib end
    end
    cached_mem_mib = false
    return nil
end
local function shared_bound_snapshot()
    if not shared_app then return nil end
    local legacy=shared_app.client:snapshot()
    if not shared_source then
        if not (legacy and legacy.account and legacy.account.account_key) then return nil end
        return legacy
    end
    local snap=shared_source.session:snapshot()
    if type(snap)~="table" or type(snap.account)~="table" or not snap.account.account_key then return nil end
    if not (legacy and legacy.account and legacy.account.account_key==snap.account.account_key) then return nil end
    return snap
end
local function shared_cover_for(book,options)
    local prefs=shared_app and shared_app.store and shared_app.store:getPreferences()
    if type(prefs)=="table" and prefs.covers==false then return nil end
    if not shared_covers then return nil end
    -- Background builds always pass skip_cover_fetch=true (0 network I/O on the UI thread).
    return shared_covers:exportPng(book,shared_app.root.."/cache/epub-covers",{fetch=not (options and options.skip_cover_fetch)})
end
-- Build services from module-level shared state so the background queue never pins a destroyed host.
local function shared_queue_context()
    if not shared_app then return nil end
    local store=shared_app:accountStore(); if not store then return nil end
    local snap=shared_bound_snapshot(); if not snap then return nil end
    local Reading=require("esjleaf.services.reading")
    local Download=require("esjleaf.services.download")
    local reading=Reading.new{store=store,data_source=shared_source,client=shared_app.client,root=store.root,
        cover=shared_cover_for}
    local download=Download.new{store=store,reading=reading,account_key=snap.account.account_key,
        mem_mib=device_mem_mib()}
    return {
        services={store=store,reading=reading,download=download,
            context={account_key=snap.account.account_key,generation=snap.generation}},
        snapshot=snap,
        capabilities=shared_app.client.capabilities,
        sync_cookies=function(jar)
            shared_app.client.http.jar:load(jar)
            shared_app:commitSession()
        end,
    }
end
-- One shared non-blocking background download queue for every host (UX_SPEC §3.7).
function ESJ:downloadQueue()
    if not shared_downloads then
        local DownloadQueue=require("esjleaf.services.download_queue")
        shared_downloads=DownloadQueue.new{
            bus=shared_bus,
            context=shared_queue_context,
            is_online=function()
                if shared_bus and shared_bus:isNetworkDown() then return false end
                local ok_nm,NetworkMgr=pcall(require,"ui/network/manager")
                if ok_nm and NetworkMgr and type(NetworkMgr.isConnected)=="function" then
                    return NetworkMgr:isConnected()==true
                end
                return true
            end,
            notify=notify_toast,
            on_change=broadcast_strip,
        }
    end
    return shared_downloads
end
function ESJ:downloadSummary()
    return shared_downloads and shared_downloads:summary() or nil
end
function ESJ:onAccountChanged()
    local snap=self.app.client:snapshot()
    if shared_bus then
        shared_bus:ensureSession(snap.account and snap.account.account_key,snap.generation or 0,snap.jar or {})
    end
    if shared_downloads then shared_downloads:onAccountChanged() end
    broadcast_strip(nil)
end
function ESJ:init()
    install_shell_close_hook()
    if not shared_app then
        local test_mode=os.getenv("ESJ_TEST_MODE")=="1"
        local origin=test_mode and os.getenv("ESJ_TEST_ORIGIN") or "https://www.esjzone.cc"
        local http=Http.new{origin=origin or "https://www.esjzone.cc",test_mode=test_mode}
        local client=Client.new{http=http}
        local base_dir=type(DataStorage.getFullDataDir)=="function" and DataStorage:getFullDataDir()
            or DataStorage:getDataDir()
        local data_root=base_dir.."/esjleaf"
        shared_app=App.new{root=data_root,client=client,worker=Worker}
        shared_source=EsjDataSource.new{client=client}
        shared_bus=WorkerBus.new{
            staging_dir=data_root.."/staging",
            -- gzip verified on the real site 2026-12-13 (docs/protocol.md L5); illustrations stay identity.
            config={origin=origin or "https://www.esjzone.cc",test_mode=test_mode,keep_alive=true,allow_gzip=true},
        }
    end
    self.app=shared_app
    self.data_source=shared_source
    self.worker_bus=shared_bus
    shared_hosts[self]=true
    self.screens=Screens.new{app=self.app,plugin=self}
    self:bindScreens()
    -- A reconnect broadcast while no host existed left the shared bus "offline": check once.
    UIManager:nextTick(function() self:reconcileNetwork() end)
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
end
-- Gesture/keyboard actions (KOReader Dispatcher). Reader actions act only on ESJ publications and
-- say so otherwise; they never change KOReader's own menu entries.
function ESJ:onDispatcherRegisterActions()
    local ok,Dispatcher=pcall(require,"dispatcher")
    if not ok or not Dispatcher then return end
    Dispatcher:registerAction("esjleaf_open",{category="none",event="ESJOpen",title="ESJLeaf：打开",general=true})
    Dispatcher:registerAction("esjleaf_panel",{category="none",event="ESJPanel",title="ESJLeaf：阅读面板",reader=true})
    Dispatcher:registerAction("esjleaf_prev_chapter",{category="none",event="ESJPrevChapter",title="ESJLeaf：上一章",reader=true})
    Dispatcher:registerAction("esjleaf_next_chapter",{category="none",event="ESJNextChapter",title="ESJLeaf：下一章",reader=true})
    Dispatcher:registerAction("esjleaf_catalog",{category="none",event="ESJCatalog",title="ESJLeaf：目录",reader=true})
    Dispatcher:registerAction("esjleaf_download",{category="none",event="ESJDownload",title="ESJLeaf：下载章节",reader=true})
    Dispatcher:registerAction("esjleaf_back_to_detail",{category="none",event="ESJBackToDetail",title="ESJLeaf：返回作品详情",reader=true})
    Dispatcher:registerAction("esjleaf_back_to_shelf",{category="none",event="ESJBackToShelf",title="ESJLeaf：返回书架",reader=true})
    Dispatcher:registerAction("esjleaf_chapter_comments",{category="none",event="ESJChapterComments",title="ESJLeaf：本章评论",reader=true,separator=true})
end
function ESJ:_withReading(fn)
    -- An explicit reader action reopens a Screens that an earlier × closed.
    self.screens:reactivate()
    local context=self.ui and self.ui.document and self:readingContext()
    if not context then self.screens:notify("当前不是 ESJ 作品"); return true end
    fn(context)
    return true
end
-- The catalog entry of the chapter on screen; nil when the position cannot be verified in a
-- multi-chapter EPUB (a saved breakpoint or the last chapter is never substituted).
function ESJ:liveEntry(context)
    local idx=self:currentIndex(context)
    if not idx and context.first and context.first==context.last then idx=context.first end
    return idx and context.book.entries[idx] or nil
end
function ESJ:onESJOpen()
    if not self.screens:hasOpenWindows() then self:launch() end
    return true
end
function ESJ:onESJPanel() return self:_withReading(function(context) self:readingPanel(context) end) end
function ESJ:onESJPrevChapter() return self:_withReading(function() self:openNeighbor(-1) end) end
function ESJ:onESJNextChapter() return self:_withReading(function() self:openNeighbor(1) end) end
function ESJ:onESJCatalog()
    return self:_withReading(function(context)
        self.screens:catalog(context.book,{live=true,current_entry=self:liveEntry(context)})
    end)
end
function ESJ:onESJDownload()
    return self:_withReading(function(context)
        self.screens:downloadMenu(context.book,{live=true,current_entry=self:liveEntry(context)})
    end)
end
-- Only from an ESJ publication: on any other document the gesture must not close it.
function ESJ:onESJBackToShelf()
    return self:_withReading(function()
        local ui=self.ui
        local file=ui.document.file
        ui:onClose(); ui:showFileManager(file)
        UIManager:nextTick(function()
            local FileManager=require("apps/filemanager/filemanager")
            local host=FileManager.instance and FileManager.instance.esjleaf or self
            host:launch()
        end)
    end)
end
function ESJ:onESJBackToDetail() return self:_withReading(function() self:backToDetail() end) end
function ESJ:onESJChapterComments() return self:_withReading(function(context) self:chapterComments(context) end) end
-- The chapter being read, its neighbours, and the ways out of it.
function ESJ:readingPanel(context)
    local entries=context.book.entries
    local current=self:liveEntry(context)
    local index,ordinal,total=nil,nil,0
    for i,entry in ipairs(entries) do
        if entry.kind=="chapter" then
            total=total+1
            if entry==current then index,ordinal=i,total end
        end
    end
    -- An unverified position keeps both buttons: they then explain themselves.
    local function step(n)
        if index and not neighbor(entries,index,n) then return nil end
        return function() self:openNeighbor(n) end
    end
    local caption={context.book.title}
    if ordinal then table.insert(caption,1,"第 "..ordinal.." / "..total.." 章") end
    return self.screens:showWindow(require("esjleaf.ui.sheet"):new{
        title=current and current.title or context.publication.title or context.book.title,
        caption=table.concat(caption," · "),
        buttons={{text="上一章",callback=step(-1)},{text="目录",callback=function() self:onESJCatalog() end},
            {text="下一章",primary=true,callback=step(1)}},
        items={
            {text="作品详情",callback=function() self:onESJBackToDetail() end},
            {text="本章评论",callback=function() self:onESJChapterComments() end},
            {text="下载章节",callback=function() self:onESJDownload() end},
            {text="排版设置",value="字号、行距、边距",callback=function() self.ui.config:onShowConfigMenu() end},
            {text="回书架",value="位置会自动保存",callback=function() self:onESJBackToShelf() end},
        }})
end
function ESJ:chapterComments(context)
    local entry=self:liveEntry(context)
    if not (entry and entry.chapter_key) then
        return self.screens:notify("无法确定当前章节，请从目录选择")
    end
    self.screens:comments(entry.title,entry.chapter_key)
end
function ESJ:addToMainMenu(items)
    items.esjleaf={text_func=function()
        return self.screens:hasOpenWindows() and "退出 ESJLeaf" or "ESJLeaf"
    end,sorting_hint="more_tools",callback=function()
        if self.screens:hasOpenWindows() then self.screens:exit() else self:launch() end
    end}
    if self.ui and self.ui.document and self:readingContext() then
        items.esjleaf_reader={text="ESJLeaf",sorting_hint="main",sub_item_table={
            {text="返回作品详情",callback=function() self:onESJBackToDetail() end},
            {text="上一章",callback=function() self:onESJPrevChapter() end},
            {text="下一章",callback=function() self:onESJNextChapter() end},
            {text="目录",callback=function() self:onESJCatalog() end},
            {text="下载章节",callback=function() self:onESJDownload() end},
            {text="本章评论",callback=function() self:onESJChapterComments() end},
            {text="返回 ESJ 书架",callback=function() self:onESJBackToShelf() end},
        }}
    end
end
-- The open ESJ publication and its position in the cached catalog; nil for other books.
function ESJ:readingContext()
    local document=self.ui and self.ui.document
    local port=document and self:readerPort()
    local publication=port and port:findPublication(document.file)
    if not publication or type(publication.entries)~="table" or #publication.entries==0 then return nil end
    local store=self.app:accountStore()
    local cached=store and store:getCacheEntry(self.app:cacheKey("detail",publication.book_id))
    local book=cached and cached.value
    if not book or type(book.entries)~="table" then return nil end
    return {book=book,publication=publication,
        first=chapterIndex(book.entries,publication.entries[1].chapter_key),
        last=chapterIndex(book.entries,publication.entries[#publication.entries].chapter_key)}
end
-- Catalog index of the chapter on screen; publication bounds when unknown.
function ESJ:currentIndex(context)
    local port=self.port
    local xp=port and port.publication and port:_xpointer(self.ui)
    local position=xp and port:_position(self.ui,xp)
    return position and chapterIndex(context.book.entries,position.chapter_key)
end
-- Shared verified-anchor + overlay-dismissal + in-place chapter jump helper used by both
-- openNeighbor() (host menu) and screens.read() (catalog/remote continue), so an in-place jump
-- never advances or syncs progress while ReaderUI is covered by an opaque ESJ screen.
function ESJ:_jumpInPlace(open_ui, port, chapter_key, user_initiated)
    if not (open_ui and port and port.publication and chapter_key) then return false end
    local spine_index = port.publication.chapter_to_spine and port.publication.chapter_to_spine[chapter_key]
    if not spine_index then return false end
    local toc, valid = port:_ensureToc(open_ui)
    local entry_ref = port.publication.entries and port.publication.entries[spine_index]
    local item_ref = valid and toc and toc[spine_index]
    if not (entry_ref and item_ref and item_ref.xpointer and item_ref.title == entry_ref.title) then
        return false
    end
    -- Dismiss any ESJ overlays owned by this host (and the reader host if distinct) before jumping.
    if self.screens and self.screens.dismissOverlays then self.screens:dismissOverlays() end
    if open_ui.esjleaf and open_ui.esjleaf ~= self and open_ui.esjleaf.screens
        and open_ui.esjleaf.screens.dismissOverlays then
        open_ui.esjleaf.screens:dismissOverlays()
    end
    if user_initiated == true then
        return port:gotoChapter(open_ui, chapter_key) == true
    end
    local res = port:suppressAutomaticNavigation(function()
        if not port:gotoChapter(open_ui, chapter_key) then error("no anchor") end
        return true
    end)
    return res == true
end
function ESJ:openNeighbor(step,from_boundary)
    if self.switching then return true end
    -- A chapter turn is an explicit action: notices and the next chapter must not be swallowed
    -- because ESJLeaf was closed with × earlier over this reader.
    self.screens:reactivate()
    local context=self:readingContext(); if not context then return false end
    local from
    if not from_boundary then
        from=self:currentIndex(context)
    elseif step>0 then
        from=context.last
    else
        from=context.first
    end
    if not from then
        self.screens:info("目录已变更，无法定位当前章节，请从目录选择。")
        return true
    end
    -- A boundary transition leaves the open spine only if its physical endpoint is still the
    -- furthest surviving chapter of that spine in the catalog direction; otherwise the catalog was
    -- reordered (e.g. [1,2]+[3,4] under [1,4,2,3,5]) and sequential turns could loop between files.
    if from_boundary and context.publication then
        local position={}
        for i,e in ipairs(context.book.entries) do
            if e.chapter_key and not position[e.chapter_key] then position[e.chapter_key]=i end
        end
        for _,pe in ipairs(context.publication.entries or {}) do
            local i=position[pe.chapter_key]
            if i and ((step>0 and i>from) or (step<0 and i<from)) then
                self.screens:info("目录已变更，无法按顺序翻章，请从目录选择。")
                return true
            end
        end
    end
    local entry=neighbor(context.book.entries,from,step)
    -- A non-modal toast: a modal box here would take the next page-turn tap.
    if not entry then self.screens:notify(step>0 and "已是最后一章" or "已是第一章"); return true end
    -- A boundary transition past the physical first/last chapter cannot jump back inside the
    -- currently open spine (e.g. reordered catalog [A,B,C] -> [A,C,B,D]).
    if from_boundary and context.publication and context.publication.chapter_to_spine
        and context.publication.chapter_to_spine[entry.chapter_key] then
        self.screens:info("目录已变更，无法按顺序翻章，请从目录选择。")
        return true
    end
    -- Within a multi-chapter volume/book EPUB, dismiss any ESJ overlays and jump in-place (0 reload).
    if not from_boundary and context.publication and context.publication.chapter_to_spine
        and context.publication.chapter_to_spine[entry.chapter_key] then
        local port=self:readerPort()
        if self:_jumpInPlace(self.ui,port,entry.chapter_key,true) then return true end
    end
    self.switching=true
    self.screens:read(context.book,{entry},true,{neighbor=true,start_at_beginning=step>0,
        start_at_end=step<0 and from_boundary==true,
        on_complete=function() self.switching=nil end})
    return true
end
function ESJ:backToDetail()
    local context=self:readingContext()
    local ui=self.ui
    local file=ui.document.file
    ui:onClose(); ui:showFileManager(file)
    if not context then return end
    UIManager:nextTick(function()
        local FileManager=require("apps/filemanager/filemanager")
        local host=FileManager.instance and FileManager.instance.esjleaf or self
        host.screens:showDetail(context.book)
    end)
end
-- Prepare complete publications on both sides. Commit each result before starting
-- the next job so a page turn can reuse completed work even if it cancels a fetch.
function ESJ:schedulePreload()
    if self.preloaded or self.preload_timer or self.preloading or self.switching or self.suspended then return end
    self.preload_timer=function()
        self.preload_timer=nil
        if self.suspended or self.preloaded or not (self.ui and self.ui.document) then return end
        local context=self:readingContext(); if not context then return end
        -- A login the site has already refused is not sent again on every page turn; opening
        -- something by hand renews it.
        local account=self.app:account()
        if account and account.auth_state=="EXPIRED" then return end
        -- 0, 1 or 2 chapters in each direction (older stored values above 2 act as 2).
        local count=math.max(0,math.min(2,tonumber(self.screens:preferences().preload) or 1))
        local pending,bounds={},{context.last,context.first}
        for _=1,count do
            for direction,step in ipairs({1,-1}) do
                local entry,index=neighbor(context.book.entries,bounds[direction],step)
                if entry then pending[#pending+1]=entry; bounds[direction]=index end
            end
        end
        if #pending==0 then self.preloaded=true; return end
        if Worker.busy then self:schedulePreload(); return end
        self.preloading=true
        self.screens:task(function()
            local services=self:services(); if not services then return end
            local complete=true
            for _,entry in ipairs(pending) do
                if self.suspended or self.switching or not self.ui.document then return end
                local has_local=(services.reading.resolveChapter and services.reading:resolveChapter(context.book,entry.chapter_key))
                    or services.reading:ready(context.book,{entry})
                if has_local then goto continue end
                local publication,e=self.app:run("预加载",function()
                    return services.reading:prepare(context.book,{entry},{defer_commit=true,skip_cover_fetch=true,pub_kind="online_chapter",pinned=false})
                end,{quiet=true})
                if not self:guardContext(services.context) then return end
                if publication then
                    if not services.reading:commit(publication) then complete=false end
                else
                    complete=false
                    -- An expired login (renewal already rejected) fails every chapter alike: stop the
                    -- batch instead of repeating the failed renewal per chapter.
                    if e and (e.code=="CANCELLED" or e.code=="BUSY" or e.code=="AUTH_REQUIRED") then return end
                    -- A locked/unavailable next chapter must not prevent the previous one.
                end
                ::continue::
            end
            self.preloaded=complete
        end,function() self.preloading=nil end)
    end
    UIManager:scheduleIn(0.5,self.preload_timer)
end
function ESJ:hookReader()
    local ui=self.ui
    if ui._esj_hooked then return end
    ui._esj_hooked=true
    -- Inserting while ReaderReady walks the children would shift this plugin
    -- forward and deliver the same event to it twice.
    local document=ui.document
    if document then
        UIManager:nextTick(function()
            local ReaderUI=require("apps/reader/readerui")
            if ReaderUI.instance~=ui or ui.document~=document or ui._esj_listener then return end
            -- Handle the chapter boundary before ReaderStatus opens its dialog.
            local listener=WidgetContainer:new{}
            listener.onEndOfBook=function() return self:openNeighbor(1,true) end
            table.insert(ui,2,listener)
            ui._esj_listener=listener
        end)
    end
    -- The tap that shows the host's bottom menu shows the chapter panel; the layout menu is one line in it,
    -- and still one swipe away. Overriding the method keeps the host's zones and their priorities.
    local config=ui.config
    if config and config.onTapShowConfigMenu then
        local original=config.onTapShowConfigMenu
        config.onTapShowConfigMenu=function(menu,...)
            local context=menu.activation_menu~="swipe" and not self.switching and self:readingContext()
            if not context then return original(menu,...) end
            self.screens:reactivate()
            self:readingPanel(context)
            return true
        end
    end
    -- CREngine has no BeginningOfBook event. Both taps and swipes reach this
    -- instance method after core has resolved the configured reading direction.
    local rolling=ui.rolling
    if rolling then
        local original=rolling.onGotoViewRel
        rolling.onGotoViewRel=function(reader,diff,...)
            local at_start=reader.view.view_mode=="page" and reader.current_page==1
                or reader.view.view_mode=="scroll" and reader.current_pos==0
            if diff<0 and at_start and self:openNeighbor(-1,true) then return true end
            return original(reader,diff,...)
        end
    end
end
function ESJ:launch()
    self.screens:reactivate()
    if self.app:account() then
        local q=self:downloadQueue()
        local sum=q:refreshSummary()
        if sum then q:start() end
    end
    self.screens:home()
end
-- The account the services act for. With a configured DataSource port, its snapshot is
-- authoritative and must name the SAME account whose store App:accountStore() opened.
function ESJ:boundSnapshot()
    local legacy=self.app.client:snapshot()
    if not self.data_source then
        if not (legacy and legacy.account and legacy.account.account_key) then
            return nil,{code="AUTH_REQUIRED",message="请先登录",retryable=false}
        end
        return legacy
    end
    local snap=self.data_source.session:snapshot()
    if type(snap)~="table" or type(snap.account)~="table" or not snap.account.account_key then
        return nil,{code="ACCOUNT_CHANGED",message="無法確認目前帳號；請重新登入",retryable=false}
    end
    if not (legacy and legacy.account and legacy.account.account_key==snap.account.account_key) then
        return nil,{code="ACCOUNT_CHANGED",message="帳號綁定不一致；請重新開啟此操作",retryable=false}
    end
    return snap
end
function ESJ:services()
    local store,e=self.app:accountStore(); if not store then return nil,e end
    local snapshot,se=self:boundSnapshot(); if not snapshot then return nil,se end
    local Reading=require("esjleaf.services.reading")
    local Download=require("esjleaf.services.download")
    local reading=Reading.new{store=store,data_source=self.data_source,client=self.app.client,root=store.root,
        cover=function(book,options) return self:coverFor(book,options) end}
    local download=Download.new{store=store,reading=reading,account_key=snapshot.account.account_key,
        mem_mib=device_mem_mib()}
    return {store=store,reading=reading,download=download,
        context={account_key=snapshot.account.account_key,generation=snapshot.generation}}
end
-- Cover thumbnail for EPUB packaging; runs inside worker tasks, failures leave no cover.
function ESJ:coverFor(book,options)
    if self.screens:preferences().covers==false then return nil end
    local covers=self.screens:coverService()
    -- A PNG of the stored grayscale cover; fetched in this task when it is not stored yet.
    return covers:exportPng(book,self.app.root.."/cache/epub-covers",{fetch=not (options and options.skip_cover_fetch)})
end
-- Compare a captured context with the CURRENT binding from the same identity source
-- (the configured port when present, otherwise the legacy client).
function ESJ:guardContext(context)
    local current=self:boundSnapshot()
    if not current or current.account.account_key~=context.account_key or current.generation~=context.generation then
        return nil,{code="ACCOUNT_CHANGED",message="账号已切换，请重新打开"}
    end
    return true
end
function ESJ:readerPort()
    local store=self.app:accountStore()
    if not store then if self.port then self.port:suspend(); self.port=nil end; return nil end
    local snapshot=self.app.client:snapshot()
    -- A new store instance (account switch, logout, re-login) always gets a new port.
    if not self.port or self.port_store~=store or self.port_root~=store.root or self.port_generation~=snapshot.generation then
        if self.port then self.port:suspend() end
        self.port_store=store
        self.port_root=store.root
        self.port_generation=snapshot.generation
        local expected_account,expected_generation=snapshot.account.account_key,snapshot.generation
        self.port=require("esjleaf.koreader.reader_port").new{store=store,on_intent=function(position)
            return self:onReadingIntent(position,expected_account,expected_generation)
        end}
    end
    return self.port
end
function ESJ:syncService()
    local store,e=self.app:accountStore(); if not store then return nil,e end
    local snapshot,se=self:boundSnapshot(); if not snapshot then return nil,se end
    return require("esjleaf.services.sync").new{store=store,data_source=self.data_source,client=self.app.client,
        account_key=snapshot.account.account_key,generation=snapshot.generation}
end
function ESJ:onReadingIntent(position,expected_account,expected_generation)
    local snapshot=self.app.client:snapshot()
    expected_account=expected_account or (snapshot.account and snapshot.account.account_key)
    expected_generation=expected_generation or snapshot.generation
    if expected_account and (not snapshot.account or snapshot.account.account_key~=expected_account or snapshot.generation~=expected_generation) then
        return nil,{code="CANCELLED",message="账号已切换"}
    end
    local sync,e=self:syncService(); if not sync then return nil,e end
    local ok,observation_error=sync:observe(position)
    if not ok then self.screens:error(observation_error); return nil,observation_error end
    -- New reading is a new intent; an older failed attempt must not delay it.
    if self.app.sync_failures then self.app.sync_failures[tostring(position.book_id)]=nil end
    local NetworkMgr=require("ui/network/manager")
    if not self.suspended and NetworkMgr:isConnected() then
        UIManager:scheduleIn(0,function()
            if self.suspended then return end
            local current=self.app.client:snapshot()
            if not current.account or current.account.account_key~=expected_account or current.generation~=expected_generation then return end
            self.screens:task(function()
                local result,err=self.app:run("同步中…",function() return sync:syncBook(position.book_id) end,{quiet=true})
                self.last_sync_status=result and result.state or (err and err.code or "pending")
                self:rememberSyncStatus(result,err,position.book_id)
            end)
        end)
    end
end
function ESJ:bindScreens()
    local screens=self.screens
    screens.read=function(_,book,entries,user_initiated,options)
        options=options or {}
        screens:task(function()
            local services,e=self:services(); if not services then return screens:error(e) end
            -- Tiered resolution: prefer a pinned offline volume/book containing the chapter, then
            -- a ready online single-chapter EPUB (no network, cover lookup, or rebuild on turn).
            local ready,spine_index
            if not options.password and not options.refresh then
                if #entries==1 and services.reading.resolveChapter then
                    ready,spine_index=services.reading:resolveChapter(book,entries[1].chapter_key,
                        {preferred_rend_id=options.preferred_rend_id,preferred_revision=options.preferred_revision})
                else
                    ready=services.reading:ready(book,entries)
                end
            end
            if ready then
                local ReaderUI=package.loaded["apps/reader/readerui"]
                local open_ui=type(ReaderUI)=="table" and ReaderUI.instance or nil
                if open_ui and open_ui.document and open_ui.document.file==ready.epub_path
                    and #(ready.entries or {})>1 and spine_index and not options.start_at_end then
                    local port=(open_ui.esjleaf and open_ui.esjleaf.port) or self:readerPort()
                    if port and port.publication and port.publication.epub_path==ready.epub_path
                        and self:_jumpInPlace(open_ui,port,entries[1].chapter_key,user_initiated==true) then
                        return
                    end
                end
                local ok,oe=self:readerPort():open(ready,{user_initiated=user_initiated==true,
                    chapter_index=#(ready.entries or {})>1 and spine_index or nil,
                    start_at_beginning=options.start_at_beginning,start_at_end=options.start_at_end})
                if not ok then screens:error(oe) end
                return
            end
            -- Local reading is authoritative; opening/preloading needs no extra
            -- website-history request just to establish a conflict baseline.
            local read_options={defer_commit=true,skip_cover_fetch=true,password=options.password,refresh=options.refresh,
                pub_kind=#entries==1 and "online_chapter" or "custom_selection",pinned=#entries>1}
            local publication,err=self.app:run("加载中…",function()
                return services.reading:prepare(book,entries,read_options)
            end)
            read_options.password=nil
            if not publication then
                if err and (err.code=="PASSWORD_REQUIRED" or err.code=="PASSWORD_REJECTED") then
                    return screens:input("章节密码","",function(password)
                        screens:read(book,entries,user_initiated,{password=password,neighbor=options.neighbor,
                            start_at_beginning=options.start_at_beginning,start_at_end=options.start_at_end}); password=nil -- luacheck: ignore 311
                    end,true)
                end
                return screens:error(err)
            end
            local current,context_error=self:guardContext(services.context); if not current then return screens:error(context_error) end
            local committed,ce=services.reading:commit(publication); if not committed then return screens:error(ce) end
            local port=self:readerPort()
            local ok,oe=port:open(publication,{user_initiated=user_initiated==true,
                start_at_beginning=options.start_at_beginning,start_at_end=options.start_at_end})
            if not ok then screens:error(oe) end
        end,options.on_complete)
    end
    screens.download=function(_,book,entries,options)
        local services,e=self:services(); if not services then return screens:error(e) end
        local selected={}
        for _,entry in ipairs(entries or {}) do if entry.kind~="volume" then selected[#selected+1]=entry end end
        options=options or {}
        local job,err,existed=services.download:enqueue({book=book,entries=selected,catalog_revision=book.catalog_revision},options)
        if not job then return screens:error(err) end
        -- Deduplication may return an existing task: report its real state without announcing a new admission.
        if job.state=="READY" then
            screens:notify("所选章节已完成下载")
            screens:jobDetail(job)
            return job
        end
        if job.state=="PAUSED" or job.state=="CANCELLED_RESUMABLE" or job.state=="FAILED"
            or job.state=="BLOCKED" or job.state=="WAITING_PASSWORD" then
            local label=require("esjleaf.services.download_queue").stateLabel(job,{now=os.time()})
            screens:notify("已有相同下载任务（"..label.."），可在此继续或解锁")
            screens:jobDetail(job)
            return job
        end
        if existed then
            local label=require("esjleaf.services.download_queue").stateLabel(job,{now=os.time()})
            screens:notify("该下载任务已在进行中（"..label.."）")
            self:downloadQueue():start()
            return job
        end
        self:downloadQueue():enqueueAndStart(job)
        return job
    end
    screens.localLibrary=function(_,anchor)
        local services,e=self:services(); if not services then return screens:error(e) end
        local pubs,err=services.store:listPublications(); if not pubs then return screens:error(err) end
        local books,by_id={},{}
        for _,pub in ipairs(pubs) do
            local id=tostring(pub.book_id)
            local book=by_id[id]
            if not book then
                book={book_id=id,downloaded=0,title=pub.book_title or (#(pub.entries or {})==1 and pub.title and pub.title:match("^(.-) · ")) or pub.title or id,
                    author=pub.author,publications={},chapters=0,seen={}}
                by_id[id]=book; books[#books+1]=book
            end
            book.publications[#book.publications+1]=pub
            for _,entry in ipairs(pub.entries or {}) do
                if not book.seen[entry.chapter_key] then book.seen[entry.chapter_key]=0; book.chapters=book.chapters+1 end
                if pub.pinned and book.seen[entry.chapter_key]==0 then book.seen[entry.chapter_key]=1; book.downloaded=book.downloaded+1 end
            end
        end
        -- Books the reader downloaded first; then those that only hold chapters kept by reading online.
        local kept={}
        for i=#books,1,-1 do
            local book=books[i]
            book.seen=nil
            if book.downloaded>0 then book.meta="已下载 "..book.downloaded.." 章"
            else
                book.meta="自动保存 "..book.chapters.." 章"
                table.insert(kept,1,table.remove(books,i))
            end
        end
        for _,book in ipairs(kept) do books[#books+1]=book end
        screens:libraryView{tab="local",books=books,anchor=anchor,
            on_refresh=function(v) screens:localLibrary((v:visibleBooks()[1] or {}).book_id) end,
            empty_title="还没有下载小说",empty_text="在作品详情中下载章节，即可在这里离线阅读。",
            on_select=function(book) screens:detail(book,function() screens:downloadedChapters(book) end) end}
    end
    screens.downloadedChapters=function(_,book)
        local Packaging=require("esjleaf.domain.packaging")
        local Epub=require("esjleaf.infra.epub")
        local items,seen={},{}
        for _,pub in ipairs(book.publications) do
            for _,entry in ipairs(pub.entries or {}) do
                if not seen[entry.chapter_key] then
                    seen[entry.chapter_key]=true
                    local chosen,position=Packaging.choosePublication(book.publications,entry.chapter_key,{exists=Epub.exists})
                    local target=chosen or pub
                    local spine=position or (target.chapter_to_spine and target.chapter_to_spine[entry.chapter_key])
                    items[#items+1]={key=tonumber(entry.chapter_key:match("(%d+)%.html$")) or 0,text=entry.title,callback=function()
                        local active,ae=self:guardContext(self:services().context); if not active then return screens:error(ae) end
                        local ok,oe=self:readerPort():open(target,{user_initiated=true,chapter_index=#(target.entries or {})>1 and spine or nil})
                        if not ok then screens:error(oe) end
                    end}
                end
            end
        end
        table.sort(items,function(x,y) return x.key<y.key end)
        screens:menu(book.title,items,{caption="本机有 "..#items.." 章"})
    end
    screens.manageDownloads=function(_,books)
        local services,e=self:services(); if not services then return screens:error(e) end
        screens:pickDownloads(books,function(selected,count,view)
            screens:showWindow(require("ui/widget/confirmbox"):new{text="删除选中的 "..count.." 章下载？未选章节和阅读进度会保留。",
                ok_text="删除",ok_callback=function()
                    screens:task(function()
                        local active,ae=self:guardContext(services.context); if not active then return screens:error(ae) end
                        local plan,pe=self.app:run("整理下载…",function() return services.download:prepareRemoval(selected) end)
                        if not plan then if pe and pe.code=="CANCELLED" then return end; return screens:error(pe) end
                        active,ae=self:guardContext(services.context); if not active then return screens:error(ae) end
                        local ok,ce=services.download:commitRemoval(plan); if not ok then return screens:error(ce) end
                        if shared_downloads then shared_downloads:pruneRemovedJobs() end
                        view:close(); screens:localLibrary()
                        if type(ce)=="table" and #(ce.archived_paths or {})>0 then
                            screens:info("旧版本含标注，已归档保留")
                        end
                    end)
                end})
        end)
    end
    local DownloadQueue=require("esjleaf.services.download_queue")
    local Messages=require("esjleaf.ui.messages")
    local function is_offline()
        if self.worker_bus and self.worker_bus:isNetworkDown() then return true end
        local ok_nm,NetworkMgr=pcall(require,"ui/network/manager")
        if ok_nm and NetworkMgr and type(NetworkMgr.isConnected)=="function" then
            return not NetworkMgr:isConnected()
        end
        return false
    end
    screens.isOffline=function() return is_offline() end
    local function count(map) local n=0; for _ in pairs(map or {}) do n=n+1 end; return n end
    local function guarded(services,fn)
        return function()
            local active,ae=self:guardContext(services.context); if not active then return screens:error(ae) end
            fn()
        end
    end
    local function reload_job(services,job_id)
        local list,le=services.download:list()
        if not list then return nil,le end
        for _,j in ipairs(list) do if j.job_id==job_id then return j end end
        return nil
    end
    screens.jobDetail=function(_,job)
        local services,e=self:services(); if not services then return screens:error(e) end
        -- Re-read the latest persisted state so live progress is shown accurately.
        local job_id=type(job)=="table" and job.job_id or job
        local live_init,le=reload_job(services,job_id)
        if le then return screens:error(le) end
        if not live_init then screens:info("该下载任务已不存在"); return screens:jobs() end
        job=live_init
        local title=job.book and job.book.title or job.book_id or job.job_id
        local total,done=#(job.selected_chapters or {}),count(job.completed)
        local state_label=DownloadQueue.stateLabel(job,{offline=is_offline(),now=os.time()})
        local rows={
            {section=true,text="状态"},
            {text=state_label,bold=true,value=done.." / "..total.." 章"},
        }
        if job.state=="WAITING_PASSWORD" then
            rows[#rows+1]={text="说明",subtitle="此任务包含加密章节，不会在阅读时弹窗打断；点击下方按钮输入密码即可继续。"}
        elseif job.last_error and job.state~="READY" then
            rows[#rows+1]={text="原因",value=Messages.text({code=job.last_error})}
        end
        local view
        local function refresh_stale(msg,current_job)
            screens:notify(msg)
            if view and not view.closed then view:close() end
            if current_job then screens:jobDetail(current_job) else screens:jobs() end
        end
        if job.state=="QUEUED" or job.state=="FETCH_CHAPTERS" or job.state=="BUILD" or job.state=="RETRY_WAIT"
            or job.state=="PAUSED" or job.state=="WAITING_PASSWORD" then
            rows[#rows+1]={text="取消任务",callback=guarded(services,function()
                local cur,re=reload_job(services,job_id); if re then return screens:error(re) end
                if not cur or cur.state=="READY" then
                    return refresh_stale(cur and "该任务已完成，未取消" or "该任务已不存在",cur)
                end
                local ok,ce=services.download:cancel(job_id); if not ok then return screens:error(ce) end
                self:downloadQueue():cancelJob(job_id)
                view:close(); screens:jobs()
            end)}
        end
        local job_pubs=(type(job.publications)=="table" and #job.publications>0) and job.publications
            or (job.publication and {job.publication} or {})
        if #job_pubs>0 then
            rows[#rows+1]={section=true,text=#job_pubs>1 and ("保存位置（共 "..#job_pubs.." 卷）") or "保存位置"}
            for _,p in ipairs(job_pubs) do
                if p.epub_path then
                    local target_pub=p
                    rows[#rows+1]={text=p.epub_path:match("[^/]+$"),subtitle=p.epub_path:match("^(.*)/[^/]+$"),
                        callback=job.state=="READY" and guarded(services,function()
                            -- Only a live, active registration may be opened from a task row.
                            local cur,fe=services.store:findPublicationByPath(target_pub.epub_path)
                            if fe then return screens:error(fe) end
                            if not cur or cur.archived or cur.is_active==false
                                or not require("esjleaf.infra.epub").exists(cur.epub_path) then
                                return screens:info("该分卷文件已被替换或不可用。")
                            end
                            if view then view:close() end
                            local ok,oe=self:readerPort():open(cur,{user_initiated=true})
                            if not ok then screens:error(oe) end
                        end) or nil}
                end
            end
        end
        rows[#rows+1]={section=true,text="章节"}
        for _,entry in ipairs(job.selected_chapters or {}) do
            local key=entry.chapter_key
            local fail_code=job.failed and job.failed[key]
            rows[#rows+1]={text=entry.title or key,
                value=job.completed and job.completed[key] and "已下载"
                    or fail_code=="PASSWORD_REQUIRED" and "需密码"
                    or fail_code=="PASSWORD_REJECTED" and "密码错误"
                    or fail_code and "失败" or "等待"}
        end
        local footer
        if job.state=="READY" then
            footer={text="阅读",callback=guarded(services,function()
                local Packaging=require("esjleaf.domain.packaging")
                local Epub=require("esjleaf.infra.epub")
                local progress,pge=services.store:getProgress(job.book_id)
                if pge then return screens:error(pge) end
                local live_pubs={}
                for _,p in ipairs(job_pubs) do
                    if p.epub_path then
                        local cur,fe=services.store:findPublicationByPath(p.epub_path)
                        if fe then return screens:error(fe) end
                        if cur and not cur.archived and cur.is_active~=false and Epub.exists(cur.epub_path) then
                            live_pubs[#live_pubs+1]=cur
                        end
                    end
                end
                if #live_pubs==0 then
                    return screens:info("该任务的离线文件已不可用或已被替换。")
                end
                local target_pub
                if progress and progress.chapter_key then
                    target_pub=Packaging.choosePublication(live_pubs,progress.chapter_key,{
                        preferred_rend_id=progress.rend_id,preferred_revision=progress.publication_revision,
                        exists=Epub.exists})
                    if not target_pub then
                        for _,entry in ipairs(job.selected_chapters or {}) do
                            if entry.chapter_key==progress.chapter_key then
                                return screens:info("上次阅读的章节文件已不可用，请从上方分卷列表选择。")
                            end
                        end
                    end
                end
                target_pub=target_pub or live_pubs[1]
                view:close()
                local ok,oe=self:readerPort():open(target_pub,{user_initiated=true}); if not ok then screens:error(oe) end
            end)}
        elseif job.state=="WAITING_PASSWORD" then
            local pw_chapter
            for _,entry in ipairs(job.selected_chapters or {}) do
                local fc=job.failed and job.failed[entry.chapter_key]
                if fc=="PASSWORD_REQUIRED" or fc=="PASSWORD_REJECTED" then pw_chapter=entry.chapter_key; break end
            end
            footer={text="输入章节密码解锁",callback=guarded(services,function()
                screens:input("章节密码","输入密码后继续后台下载",function(password)
                    local active,ae=self:guardContext(services.context); if not active then return screens:error(ae) end
                    if not password or password=="" then return end
                    local cur,re=reload_job(services,job_id); if re then return screens:error(re) end
                    if not cur or cur.state~="WAITING_PASSWORD" then
                        password=nil -- luacheck: ignore 311
                        return refresh_stale("任务状态已更新",cur)
                    end
                    local resumed,rse=services.download:resume(job_id)
                    if not resumed then return screens:error(rse) end
                    self:downloadQueue():unlock(job_id,password,pw_chapter)
                    password=nil -- luacheck: ignore 311
                    if view and not view.closed then view:close() end
                    screens:notify("已提交密码，继续后台下载")
                    screens:jobs()
                end,true)
            end)}
        elseif job.state=="QUEUED" or job.state=="FETCH_CHAPTERS" or job.state=="BUILD" or job.state=="RETRY_WAIT" then
            footer={text="暂停",callback=guarded(services,function()
                local cur,re=reload_job(services,job_id); if re then return screens:error(re) end
                if not cur or cur.state=="READY" then
                    return refresh_stale(cur and "该任务已完成，未暂停" or "该任务已不存在",cur)
                end
                local ok,pe=services.download:pause(job_id); if not ok then return screens:error(pe) end
                self:downloadQueue():pauseJob(job_id)
                view:close(); screens:jobs()
            end)}
        else
            local retry_label=(job.state=="FAILED" or job.state=="BLOCKED") and "重试下载" or "继续下载"
            footer={text=retry_label,callback=guarded(services,function()
                local cur,re=reload_job(services,job_id); if re then return screens:error(re) end
                if not cur or cur.state=="READY" then
                    return refresh_stale(cur and "该任务已完成" or "该任务已不存在",cur)
                end
                local ok,rse=services.download:resume(job_id); if not ok then return screens:error(rse) end
                self:downloadQueue():start()
                view:close(); screens:jobs()
            end)}
        end
        view=require("esjleaf.ui.rows"):new{title=title,caption="下载任务",back=true,no_progress_strip=true,
            rows=rows,footer=footer,
            actions={{text="刷新",icon="refresh",callback=function() view:close(); screens:jobDetail(job_id) end},
                {text="删除记录",callback=guarded(services,function()
                    self:downloadQueue():cancelJob(job_id)
                    local ok,re=services.download:retain(function(j) return j.job_id~=job_id end); if not ok then return screens:error(re) end
                    self:downloadQueue():refreshSummary()
                    view:close(); screens:jobs()
                end)}}}
        screens:showWindow(view)
        return view
    end
    screens.jobs=function()
        local services,e=self:services(); if not services then return screens:error(e) end
        local jobs,err=services.download:list(); if not jobs then return screens:error(err) end
        local offline=is_offline()
        local now=os.time()
        local rows,finished={},0
        for _,job in ipairs(jobs) do
            local current=job
            if job.state=="READY" then finished=finished+1 end
            local sub=count(job.completed).." / "..#(job.selected_chapters or {}).." 章"
            if job.state=="WAITING_PASSWORD" then sub=sub.." · 点此输入密码解锁" end
            rows[#rows+1]={text=job.book and job.book.title or job.book_id or job.job_id,
                subtitle=sub,
                value=DownloadQueue.stateLabel(job,{offline=offline,now=now}),
                callback=function() screens:jobDetail(current) end}
        end
        if screens.jobs_view and not screens.jobs_view.closed then screens.jobs_view:close() end
        local actions={{text="刷新",icon="refresh",callback=function() screens:jobs() end}}
        if finished>0 then
            actions[#actions+1]={text="清除已完成",callback=guarded(services,function()
                local ok,re=services.download:retain(function(j) return j.state~="READY" end); if not ok then return screens:error(re) end
                self:downloadQueue():refreshSummary()
                screens:jobs()
            end)}
        end
        local view=require("esjleaf.ui.rows"):new{title="下载任务",back=true,no_progress_strip=true,
            rows=rows,empty_text="没有下载任务",actions=actions}
        screens.jobs_view=view
        screens:showWindow(view)
        return view
    end
    -- mode: see Screens:mayFollowWebsite. saved: the chapter of the last known website record, used
    -- without a connection when it is on this device.
    screens.continueRemote=function(_,book,mode,saved)
        screens:task(function()
            local sync,e=self:syncService(); if not sync then return screens:error(e) end
            local remote,re=self.app:run("加载中…",function() return sync:remoteHistory(book.book_id) end)
            if not remote then
                if saved and re and (re.code=="NETWORK_OFFLINE" or re.code=="TIMEOUT")
                    and screens:downloadedKeys(book.book_id,true)[saved.chapter_key]
                    and screens:mayFollowWebsite(book,saved,mode) then
                    return screens:read(book,{saved},false)
                end
                return screens:error(re)
            end
            local target=remote.chapter_key or remote.source_url
            if not target then return screens:error{code="REMOTE_UNKNOWN",message="网站没有这本书的阅读记录"} end
            for _,entry in ipairs(book.entries or {}) do
                if entry.chapter_key==target or entry.source_url==target then
                    if not screens:mayFollowWebsite(book,entry,mode) then
                        return screens:info("网站进度现在是「"..(entry.title or "未命名章节").."」，"
                            ..(mode=="ahead" and "无法确认比本机更靠后" or "但本机已有这本书的进度，或暂时读不到").."。已保留本机进度。")
                    end
                    local ok,ae=sync:acceptRemote(tostring(book.book_id),remote)
                    if not ok then return screens:error(ae) end
                    return screens:read(book,{entry},false)
                end
            end
            screens:error{code="NOT_FOUND",message="章节已不存在"}
        end)
    end
    -- Chapter the website has on record now. Its list may be bounded: a book missing from it is unknown,
    -- not unread.
    screens.websiteChapter=function(_,book_id)
        local sync,e=self:syncService(); if not sync then return nil,e end
        local remote,re=self.app:run("加载中…",function() return sync:remoteHistory(tostring(book_id)) end)
        if remote and remote.chapter_key then return remote.chapter_key end
        return nil,re or {code="REMOTE_UNKNOWN",message="网站没有这本书的阅读记录"}
    end
    screens.syncStatus=function(_,book)
        screens:task(function()
            local sync,e=self:syncService(); if not sync then return screens:error(e) end
            local state,re=self.app:run("加载中…",function() return sync:reconcile(book.book_id) end)
            if not state then return screens:error(re) end
            local items={
                {text="状态："..(({idle="已同步",confirmed="已同步",synced="已同步",upload="待同步",pending="待同步",pending_confirmation="待网站确认",
                    remote_changed="网站记录不同，本机断点保留"})[state.state] or state.state),subtitle="同步以本机实际阅读位置为准"},
                {text="用本机进度覆盖网站",button=true,callback=function() self:overwriteLocalProgress(book.book_id) end},
                {text="以网站进度为准",callback=function() screens:continueRemote(book) end},
            }
            if state.intent then
                items[#items+1]={text="本机进度："..state.intent.chapter_key}
            end
            screens:menu("阅读进度",items)
        end)
    end
end
function ESJ:runDownload(job,options)
    if options and options.password then
        self:downloadQueue():unlock(job.job_id,options.password)
        return
    end
    self:downloadQueue():enqueueAndStart(job)
end
function ESJ:canAutoSync(id)
    local failure=self.app.sync_failures and self.app.sync_failures[tostring(id)]
    if not failure then return true end
    local snapshot=self.app.client:snapshot()
    return not snapshot.account or failure.account_key~=snapshot.account.account_key
        or failure.generation~=snapshot.generation or os.time()>=failure.retry_at
end
function ESJ:rememberSyncStatus(result,e,id)
    if e and (e.code=="BUSY" or e.code=="CANCELLED") then return end
    local snapshot=self.app.client:snapshot()
    local account=snapshot.account
    self.app.sync_status={account_key=account and account.account_key,state=result and result.state or (e and e.code or "pending")}
    if id then
        self.app.sync_failures=self.app.sync_failures or {}
        self.app.sync_failures[tostring(id)]=(e or result and result.state=="pending_confirmation") and
            {account_key=account and account.account_key,generation=snapshot.generation,retry_at=os.time()+60} or nil
    end
end
function ESJ:overwriteLocalProgress(book_id,on_done) return self:flushPending(true,true,book_id,on_done) end
-- on_done runs after the sends finished (or failed) and when there was nothing to send.
function ESJ:flushPending(explicit,overwrite_local,book_id,on_done)
    if self.suspended then return end
    if self.sync_flushing then if explicit then self.screens:info("正在同步，请稍候") end; return end
    local snapshot=self.app.client:snapshot()
    if not snapshot.account then if explicit then self.screens:error{code="AUTH_REQUIRED",message="请先登录"} end; return end
    if snapshot.account.auth_state=="EXPIRED" then if explicit then self.screens:error{code="AUTH_REQUIRED",message="登录已过期，请重新登录"} end; return end
    if not require("ui/network/manager"):isConnected() then
        if explicit then self.screens:info("未联网") end
        return
    end
    -- A configured DataSource port is authoritative (its denial is never overridden);
    -- the legacy client capability applies only when no port is configured.
    local can_write
    if self.data_source then
        local caps = self.data_source:capabilities()
        can_write = type(caps) == "table" and type(caps.progress) == "table" and caps.progress.can_write == true
    else
        can_write = self.app.client and self.app.client.capabilities
            and self.app.client.capabilities.history_write=="visit_chapter"
    end
    if not can_write then
        if explicit then self.screens:error{code="SYNC_UNVERIFIED",message="暂不支持同步到网站"} end
        return
    end
    local services,e=self:services(); if not services then if explicit then self.screens:error(e) end; return end
    local publication_ids,pe=services.store:listPublicationBookIds()
    if not publication_ids then if explicit then self.screens:error(pe) end; return end
    -- book_id: one id, or a set {[id]=true} confirmed by the user (nothing outside it is sent).
    local function allowed(id)
        if not book_id then return true end
        if type(book_id)=="table" then return book_id[id]==true end
        return id==tostring(book_id)
    end
    local ids,seen={},{}
    local function add(id)
        id=tostring(id)
        if id:match("^%d+$") and not seen[id] and allowed(id) then ids[#ids+1]=id; seen[id]=true end
    end
    for _,id in ipairs(publication_ids) do add(id) end
    -- Reading records outlive deleted downloads, so enumerate them from the account store.
    for _,kind in ipairs(overwrite_local and {"progress","outbox"} or {"outbox"}) do
        local names,ke
        if kind=="progress" then names,ke=services.store:listProgressBookIds() else names,ke=services.store:listOutboxBookIds() end
        if not names then if explicit then self.screens:error(ke) end; return end
        for _,name in ipairs(names) do add(name) end
    end
    if book_id and type(book_id)~="table" then add(book_id) end
    table.sort(ids)
    local pending={}
    for _,id in ipairs(ids) do
        local intent,ie
        if overwrite_local then intent,ie=services.store:getProgress(id) else intent,ie=services.store:getOutbox(id) end
        if ie then if explicit then self.screens:error(ie) end; return end
        if intent and (explicit or self:canAutoSync(id)) then pending[#pending+1]=id end
    end
    if #pending==0 then
        if explicit then self:rememberSyncStatus({state="idle"}); self.screens:info(overwrite_local and "还没有本机阅读记录" or "没有需要同步的进度") end
        if on_done then on_done() end
        return
    end
    self.sync_flushing=true
    UIManager:scheduleIn(0,function()
        if self.suspended or not self:guardContext(services.context) then self.sync_flushing=nil; return end
        self.screens:task(function()
            local still_pending=false
            for _,id in ipairs(pending) do
                if self.suspended or not self:guardContext(services.context) then return end
                local sync=self:syncService()
                local result,se=self.app:run(overwrite_local and "正在用本机进度覆盖网站…" or "同步中…",function()
                    if overwrite_local then return sync:resolveLocal(id) end
                    return sync:syncBook(id)
                end,{quiet=not explicit})
                self:rememberSyncStatus(result,se,id)
                if result and (result.state=="pending" or result.state=="pending_confirmation") then still_pending=result.state end
                if not result then
                    -- Background retries preserve intent without interrupting every
                    -- chapter close/resume. Explicit sync still explains failures.
                    if explicit then self.screens:error(se) end
                    return
                end
            end
            if still_pending then self:rememberSyncStatus({state=still_pending}) end
            if explicit then self.screens:info(still_pending and "已尝试写入，但网站记录尚未更新；本机进度已保留，可再次点击重试。"
                or overwrite_local and "已用本机进度覆盖网站" or "同步完成") end
        end,function() self.sync_flushing=nil; if on_done then on_done() end end)
    end)
end
function ESJ:resumeCovers()
    if shared_covers then shared_covers:resume() end
end
function ESJ:reconcileNetwork()
    local bus=self.worker_bus
    if shared_flush_missed and bus and not bus:isNetworkDown() then
        shared_flush_missed=false
        self:flushPending(false)
        return
    end
    if not (bus and bus.isNetworkDown and bus:isNetworkDown()) then return end
    local NetworkMgr=require("ui/network/manager")
    if bus:reconcileNetwork(function() return NetworkMgr:isConnected() end) then
        self:resumeCovers()
        if shared_downloads then shared_downloads:onNetworkConnected() end
        self:flushPending(false)
    end
end
function ESJ:onNetworkConnected()
    shared_flush_missed=false
    if self.worker_bus then self.worker_bus:onNetworkConnected() end
    self:resumeCovers()
    if shared_downloads then shared_downloads:onNetworkConnected() end
    self:flushPending(false)
end
function ESJ:onNetworkDisconnecting()
    shared_flush_missed=false
    if self.preload_timer then UIManager:unschedule(self.preload_timer); self.preload_timer=nil end
    if self.worker_bus then self.worker_bus:onNetworkDisconnecting() end
    if shared_downloads then shared_downloads:onNetworkDisconnected() end
    if Worker.cancel then Worker.cancel() end
end
function ESJ:onNetworkDisconnected()
    shared_flush_missed=false
    if self.preload_timer then UIManager:unschedule(self.preload_timer); self.preload_timer=nil end
    if self.worker_bus then self.worker_bus:onNetworkDisconnected() end
    if shared_downloads then shared_downloads:onNetworkDisconnected() end
    if Worker.cancel then Worker.cancel() end
end
-- ReaderUI is being opened: hold the cover queue until it is ready (views exposed in between are
-- about to be covered).
function ESJ:onShowingReader()
    if shared_covers then shared_covers:hold() end
    -- KOReader destroys the FileManager when a reader opens; the ESJ windows this FileManager
    -- host opened would stay under the reader for good (each return builds a new host).
    if self.ui and not self.ui.document and self.screens then self.screens:dismissOverlays() end
end
function ESJ:onReaderReady()
    if shared_covers then shared_covers:release() end
    local port=self:readerPort()
    if port and self.ui.document then
        local file=self.ui.document.file
        local pub=port:findPublication(file)
        if pub then
            port:attach(self.ui,pub)
            if self:readingContext() then self:hookReader(); self:schedulePreload() end
        end
    end
end
function ESJ:observeReader(event)
    local port=self:readerPort()
    if not port then return end
    if not port.publication and self.ui.document then
        local publication=port:findPublication(self.ui.document.file)
        if publication then port:attach(self.ui,publication) end
    end
    port:observe(self.ui,event)
end
function ESJ:onPageUpdate() self:observeReader("PageUpdate"); if self.ui._esj_hooked then self:schedulePreload() end end
function ESJ:onPosUpdate() self:observeReader("PosUpdate"); if self.ui._esj_hooked then self:schedulePreload() end end
function ESJ:onCloseDocument()
    if self.preload_timer then UIManager:unschedule(self.preload_timer); self.preload_timer=nil end
    -- Windows this reader host opened (catalog, comments, download menus) belong to the closing
    -- document; other hosts' windows and the shared download queue are untouched.
    self.screens:dismissOverlays()
    -- A view uncovered by the closing reader continues its cover queue.
    if shared_covers then shared_covers:wakeSoon() end
    if self.port then self.port:observe(self.ui,"CloseDocument") end
    self:flushPending(false)
end
function ESJ:onSuspend()
    self.suspended=true
    if self.preload_timer then UIManager:unschedule(self.preload_timer); self.preload_timer=nil end
    if self.port then self.port:save(self.ui); self.port:suspend() end
    if shared_downloads then shared_downloads:onSuspend() end
    if self.worker_bus then self.worker_bus:onSuspend() end
    if Worker.cancel then Worker.cancel() end
end
function ESJ:onResume()
    self.suspended=false
    if self.worker_bus then self.worker_bus:onResume() end
    self:resumeCovers()
    if shared_downloads then shared_downloads:onResume() end
    if self.port then self.port:observe(self.ui,"Resume") end
    self:flushPending(false)
    if self.ui and self.ui._esj_hooked then self:schedulePreload() end
end
return ESJ
