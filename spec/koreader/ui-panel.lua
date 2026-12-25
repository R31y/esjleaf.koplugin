-- luacheck: globals G_defaults G_reader_settings
-- The reading panel: a tap where the host shows its bottom menu, the neighbours, the catalog, and the host's
-- own layout menu. Real ReaderUI/CREngine, synthetic chapters, no website traffic.
require("setupkoenv")
local root,evidence=assert(os.getenv("ESJ_SOURCE_DIR")),assert(os.getenv("ESJ_EVIDENCE_DIR"))
package.path=root.."/?.lua;"..package.path
G_defaults=require("luadefaults"):open()
G_reader_settings=require("luasettings"):open(evidence.."/settings.reader.lua")
G_reader_settings:saveSetting("extra_plugin_paths",{evidence.."/plugins"})
local Device=require("device")
require("document/canvascontext"):init(Device)
require("ui/bidi").setup("en")
require("ui/network/manager").isConnected=function() return false end
local Event,Geom=require("ui/event"),require("ui/geometry")
local UIManager=require("ui/uimanager")
local PluginLoader=require("pluginloader")
local ReaderUI=require("apps/reader/readerui")
local plugin
for _,p in ipairs(PluginLoader:loadPlugins()) do if p.name=="esjleaf" then plugin=p end end
local ok,host=PluginLoader:createPluginInstance(assert(plugin),{ui={menu={registerToMainMenu=function() end}}})
assert(ok,host)
host.app.client.account={account_key="synthetic-panel",auth_state="AUTHENTICATED"}
host.app.client.chapter=function(_,entry)
    return {xhtml=("<p>"..entry.title.." synthetic paragraph for the reading panel.</p>"):rep(60),asset_refs={},completeness="complete"}
end
host.app.client.history=function() return {items={}} end
host.app.client.http.request=function() error("unexpected network") end
assert(host.app.store:setPreferences({covers=false,preload=0}))
local store=assert(host.app:accountStore())
local book={book_id="321",title="面板",entries={{kind="volume",title="第一卷"}}}
for i=1,3 do book.entries[i+1]={kind="chapter",chapter_key="/forum/321/"..i..".html",title="话"..i} end
assert(store:putCacheEntry(host.app:cacheKey("detail",book.book_id),"detail",book,os.time()))
local services,pubs=assert(host:services()),{}
for i=1,3 do pubs[i]=assert(services.reading:prepare(book,{book.entries[i+1]})) end

local function fail(e) io.stderr:write(debug.traceback(tostring(e)).."\n"); UIManager:quit(1) end
local steps={}
local function run(i)
    if not steps[i] then return UIManager:quit(0) end
    UIManager:scheduleIn(0.6,function() if xpcall(steps[i],fail) then run(i+1) end end)
end
local function top() return UIManager:getTopmostVisibleWidget() end
local function send(ges,pos,extra)
    local ev={ges=ges,pos=Geom:new{x=pos.x,y=pos.y,w=0,h=0},time=require("ui/time").now()}
    for k,v in pairs(extra or {}) do ev[k]=v end
    UIManager:sendEvent(Event:new("Gesture",ev)); UIManager:forceRePaint()
end
local function bottom()
    local zone=G_defaults:readSetting("DTAP_ZONE_CONFIG")
    return {x=math.floor(Device.screen:getWidth()*(zone.x+zone.w/2)),y=math.floor(Device.screen:getHeight()*(zone.y+zone.h/4))}
end
-- KOReader's own notices take the first tap.
local function quiet()
    for i=#UIManager._window_stack,1,-1 do
        local w=UIManager._window_stack[i].widget
        if w.text and w~=ReaderUI.instance then UIManager:close(w) end
    end
end
local function panel()
    quiet()
    send("tap",bottom())
    local sheet=top()
    assert(sheet.name=="esjleaf_sheet","no panel: "..tostring(sheet.name or sheet.title))
    return sheet
end
local function tap(widget) local d=widget.dimen; send("tap",{x=d.x+d.w/2,y=d.y+d.h/2}) end
local function at(i)
    local reader=assert(ReaderUI.instance)
    assert(reader.document.file==pubs[i].epub_path,"not at chapter "..i)
end
local function row(sheet,text)
    for i,item in ipairs(sheet.items) do if item.text==text then return sheet.rows[i] end end
    error("no line "..text)
end

steps[#steps+1]=function() assert(host:readerPort():open(pubs[1])) end
steps[#steps+1]=function() at(1)
    local sheet=panel()
    assert(sheet.title=="话1" and sheet.caption=="第 1 / 3 章 · 面板",sheet.title.." "..sheet.caption)
    local buttons=sheet.button_widgets
    assert(not buttons[1].enabled and buttons[2].enabled and buttons[3].enabled,"first chapter: only the way back is closed")
    assert(buttons[1].dimen.h==buttons[3].dimen.h and buttons[1].dimen.w==buttons[3].dimen.w,"uneven buttons")
    Device.screen:shot(evidence.."/panel.png")
    tap(buttons[3])
end
steps[#steps+1]=function() at(2)
    local sheet=panel()
    assert(sheet.caption:find("第 2 / 3 章",1,true) and sheet.button_widgets[1].enabled)
    tap(sheet.button_widgets[3])
end
steps[#steps+1]=function() at(3)
    local sheet=panel()
    assert(not sheet.button_widgets[3].enabled,"last chapter")
    tap(sheet.button_widgets[1])
end
steps[#steps+1]=function() at(2)
    print("PASS panel: title, position and neighbours")
    tap(panel().button_widgets[2])
end
steps[#steps+1]=function()
    assert(top()~=ReaderUI.instance and top().name~="esjleaf_sheet" and top().rows,"no catalog")
    ReaderUI.instance.esjleaf.screens:dismissOverlays(); UIManager:forceRePaint()
    local sheet=panel()
    send("tap",{x=20,y=20}); assert(sheet.closed,"a tap above the panel closes it")
    tap(row(panel(),"排版设置"))
end
steps[#steps+1]=function()
    local config=ReaderUI.instance.config
    assert(top().config_options,"the host's layout menu"); config:onCloseConfigMenu(); UIManager:forceRePaint()
    send("swipe",bottom(),{direction="north",distance=200}); assert(top().config_options,"a swipe still opens it")
    config:onCloseConfigMenu(); UIManager:forceRePaint(); at(2)
    ReaderUI.instance.esjleaf.readingContext=function() return nil end
    send("tap",bottom()); assert(top().config_options,"other books keep the host's menu")
    config:onCloseConfigMenu()
    print("PASS panel: catalog, layout menu, swipe and other books")
end
UIManager:show(require("ui/widget/container/widgetcontainer"):new{covers_fullscreen=true})
run(1)
os.exit(UIManager:run())
