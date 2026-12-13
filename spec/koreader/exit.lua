-- luacheck: globals G_defaults G_reader_settings
require("setupkoenv")
local root,evidence=assert(os.getenv("ESJ_SOURCE_DIR")),assert(os.getenv("ESJ_EVIDENCE_DIR"))
package.path=root.."/?.lua;"..package.path
G_defaults=require("luadefaults"):open()
G_reader_settings=require("luasettings"):open(evidence.."/settings.reader.lua")
G_reader_settings:saveSetting("extra_plugin_paths",{evidence.."/plugins"})
local Device=require("device")
require("document/canvascontext"):init(Device)
require("ui/bidi").setup("en")
local UIManager=require("ui/uimanager")
local Event=require("ui/event")
local Geom=require("ui/geometry")
local PluginLoader=require("pluginloader")
local plugin
for _,item in ipairs(PluginLoader:loadPlugins()) do if item.name=="esjzone" then plugin=item end end
local shown,tab=0,nil
local menu={activation_menu="swipe_tap",registerToMainMenu=function() end,
    _getTabIndexFromLocation=function() return 7 end,
    onShowMenu=function(_,index) shown=shown+1; tab=index end}
local ok,host=PluginLoader:createPluginInstance(assert(plugin),{ui={menu=menu}})
assert(ok,host)
local screens=host.screens
local background=require("ui/widget/container/widgetcontainer"):new{dimen=Device.screen:getSize():copy()}
UIManager:show(background)
local function gesture(kind,x,y,direction)
    UIManager:handleInputEvent(Event:new("Gesture",{ges=kind,pos=Geom:new{x=x,y=y},direction=direction}))
end
local function tap(widget)
    UIManager:forceRePaint()
    local d=assert(widget.dimen,"button has no painted geometry")
    gesture("tap",d.x+math.floor(d.w/2),d.y+math.floor(d.h/2))
end
local function closeButton(view)
    UIManager:forceRePaint()
    assert(view.nav and #view.nav.items==4,"root navigation missing")
    local row=assert(view.layout[1],"header focus row missing")
    local button=assert(row[#row],"header action missing")
    assert(button.action_key=="close","close action is not rightmost")
    return button
end
local function menuItem()
    local items={}; host:addToMainMenu(items)
    return assert(items.esjzone)
end
local completed=false
UIManager:scheduleIn(0.2,function()
    local success,err=xpcall(function()
        local item=menuItem()
        assert(item.text_func()=="ESJReader")
        host:launch()
        local view=assert(screens.library)
        closeButton(view)
        assert(item.text_func()=="退出 ESJReader")
        local x=math.floor(Device.screen:getWidth()/2)
        gesture("tap",x,4)
        assert(shown==1 and tab==7,"top tap did not reach host menu")
        gesture("swipe",x,4,"south")
        assert(shown==2,"downward swipe did not reach host menu")
        menu.activation_menu="swipe"
        gesture("tap",x,4)
        assert(shown==2,"tap ignored swipe-only setting")
        menu.activation_menu="tap"
        gesture("swipe",x,4,"south")
        assert(shown==2,"swipe ignored tap-only setting")
        menu.activation_menu="swipe_tap"
        gesture("swipe",x,4,"west")
        assert(shown==2,"horizontal swipe opened host menu")
        view:refresh()
        gesture("tap",x,4)
        assert(shown==3,"menu zone vanished after rebuild")
        local close=closeButton(view)
        tap(close)
        assert(shown==3,"header close tap opened host menu")
        assert(not screens:hasOpenWindows() and item.text_func()=="ESJReader","root close left plugin windows")
        local books={}
        for n=1,13 do books[n]={title="Synthetic book "..n} end
        local labels={}
        for _,nav_item in ipairs(screens.library and screens.library.nav.items or screens:nav("shelf").items) do labels[#labels+1]=nav_item.text end
        assert(table.concat(labels," ")=="书架 发现 分类 我的","root navigation labels differ")
        for _,open in ipairs({
            function() return screens:bookList("favorites") end,
            function() return screens:libraryView{title="分类",nav_key="browse",books=books} end,
            function() return screens:more() end,
        }) do
            screens.exiting=false
            local root_view=assert(open())
            if root_view.nav.active=="browse" then
                gesture("swipe",x,math.floor(Device.screen:getHeight()/2),"west")
                assert(root_view.page==2,"west swipe did not advance the page")
                gesture("swipe",x,math.floor(Device.screen:getHeight()/2),"east")
                assert(root_view.page==1,"east swipe did not return to the first page")
            end
            -- Every root page closes ESJReader from its rightmost header action.
            tap(closeButton(root_view))
            assert(not screens:hasOpenWindows(),"root close left a window")
        end
        host.app.client.account={account_key="synthetic-exit",auth_state="AUTHENTICATED"}
        local load=screens.loadDiscovery
        screens.loadDiscovery=function() end
        screens.exiting=false
        local feed=assert(screens:discovery())
        assert(feed.nav.active=="discover" and feed.name=="esjzone_feed")
        tap(closeButton(feed))
        assert(not screens:hasOpenWindows(),"discovery close left a window")
        screens.loadDiscovery=load
        host.app.client.account=nil
        host:launch()
        assert(screens.library)
        local child=screens:menu("子页",{{text="测试"}})
        UIManager:forceRePaint()
        assert(child.back and not child.nav,"child page has root navigation")
        assert(child.layout[1][1].action_key~="close","child page has close action")
        gesture("tap",x,4)
        assert(shown==4,"child page did not forward top tap")
        local dialog=screens:input("测试","",function() end)
        assert(dialog and screens:hasOpenWindows())
        item.callback()
        assert(not screens:hasOpenWindows(),"menu exit left child or dialog windows")
        assert(UIManager._window_stack[#UIManager._window_stack].widget==background,"exit did not restore host window")
        assert(item.text_func()=="ESJReader")
        assert(screens:libraryView{title="迟到页面",nav_key="browse",books={}}==nil)
        screens:info("迟到通知")
        assert(not screens:hasOpenWindows() and screens.library==nil,"late callback reopened a plugin window")
        item.callback()
        assert(screens:hasOpenWindows() and item.text_func()=="退出 ESJReader","menu entry did not relaunch")
        screens:exit()
        completed=true
        print("PASS exit: close on all four roots (书架 发现 分类 我的), host menu gestures, activation modes, child/dialog stack, menu toggle")
        UIManager:quit(0)
    end,debug.traceback)
    if not success then io.stderr:write(tostring(err).."\n"); UIManager:quit(1) end
end)
UIManager:run()
assert(completed,"exit assertions did not complete")
