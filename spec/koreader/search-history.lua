-- Real independent tap targets and durable per-account deletion, without network.
-- luacheck: globals G_defaults G_reader_settings
require("setupkoenv")
local root=assert(os.getenv("ESJ_SOURCE_DIR"))
local evidence=assert(os.getenv("ESJ_EVIDENCE_DIR"))
package.path=root.."/?.lua;"..package.path
G_defaults=require("luadefaults"):open()
G_reader_settings=require("luasettings"):open(evidence.."/settings.reader.lua")
local Device=require("device")
require("document/canvascontext"):init(Device)
require("ui/bidi").setup("zh_CN")
local UIManager=require("ui/uimanager")
local Event=require("ui/event")
local Geom=require("ui/geometry")
local App=require("esjleaf.services.application")
local store=App.accountStoreFor(evidence,"acct-alpha")
local other=App.accountStoreFor(evidence,"acct-beta")
local active=store
local app={store=App.globalStore(evidence)}
function app:accountStore() return active end
local screens=require("esjleaf.ui.screens").new{app=app}
local searched={}
function screens:task() searched[#searched+1]=true end
local view
local function paint() UIManager:forceRePaint() end
local function tap(key,ges)
    paint()
    local target
    for _,row in ipairs(view.layout) do for _,widget in ipairs(row) do
        if widget.action_key==key then target=widget end
    end end
    local r=assert(target,"missing search history target: "..key).dimen
    assert(r.x>=0 and r.y>=0 and r.x+r.w<=Device.screen:getWidth() and r.y+r.h<=Device.screen:getHeight())
    UIManager:handleInputEvent(Event:new("Gesture",{ges=ges or "tap",pos=Geom:new{x=r.x+r.w/2,y=r.y+r.h/2}}))
    paint()
end
local function top() return UIManager._window_stack[#UIManager._window_stack].widget end
-- A long press asks; the first choice searches, the second deletes.
local function delete(keyword)
    local windows=#UIManager._window_stack
    tap("history:"..keyword,"hold")
    local sheet=top()
    assert(sheet~=view and sheet.buttons[2][1].text:find("删除",1,true),"a long press offers no deletion")
    sheet.buttons[2][1].callback(); paint()
    assert(#UIManager._window_stack==windows,"deleting left a window open")
end
local complete=false
UIManager:show(require("ui/widget/container/widgetcontainer"):new{dimen=Device.screen:getSize():copy()})
UIManager:scheduleIn(0.1,function()
    local ok,e=xpcall(function()
        assert(store:setSearchHistory({"历史关键词","要删除的记录","很长的搜索关键词"}))
        view=screens:searchPage(); paint(); Device.screen:shot(evidence.."/search-history.png")
        local windows=#UIManager._window_stack
        delete("要删除的记录")
        assert(#searched==0 and #store:getSearchHistory()==2 and #UIManager._window_stack==windows)
        view:close(); view=screens:searchPage(); paint()
        assert(#App.accountStoreFor(evidence,"acct-alpha"):getSearchHistory()==2)
        tap("history:历史关键词")
        -- The page stays until results are shown: a failed search keeps it.
        assert(#searched==1 and not view.closed and store:getSearchHistory()[1]=="历史关键词")
        view:close(); view=screens:searchPage(); paint()
        delete("历史关键词")
        delete("很长的搜索关键词")
        assert(#store:getSearchHistory()==0 and #searched==1 and not view.closed)
        Device.screen:shot(evidence.."/search-history-empty.png")
        view:close()
        assert(other:setSearchHistory({"另一个账号的记录"})); active=other
        view=screens:searchPage(); delete("另一个账号的记录")
        assert(#other:getSearchHistory()==0 and #store:getSearchHistory()==0)
        view:close()
        -- A failed read is never written back: that would erase history, update badges, cover URLs or settings.
        local writes=0
        local busy=function() return nil,{code="STORAGE_BUSY",retryable=true} end
        local write=function() writes=writes+1; return true end
        local broken={getSearchHistory=busy,getSeenUpdates=busy,getAllCoverUrls=busy,getPreferences=busy,
            setSearchHistory=write,setSeenUpdate=write,setCoverUrls=write,setPreferences=write}
        active=broken; app.store=broken
        screens:search("读失败时不覆盖历史")
        screens:markSeen({book_id="9",latest_title="新章"})
        screens:rememberCovers({{book_id="9",cover_url="https://example.invalid/c.png"}})
        local prefs,pe=screens:preferences()
        assert(type(prefs)=="table" and pe.code=="STORAGE_BUSY")
        local saved,se=screens:savePreferences(prefs,pe)
        assert(saved==nil and se.code=="STORAGE_BUSY")
        assert(writes==0,"failed reads must not be written back")
        -- A failed save restores the settings snapshot, so a later save cannot persist it.
        app.store={getPreferences=function() return {} end,setPreferences=busy}
        local committed,edited={covers=true},{covers=true}
        edited.covers=false
        assert(screens:savePreferences(edited,nil,committed)==nil and edited.covers==true)
        -- A settings page writes only the setting it changed, never its stale copy of the others.
        local written
        app.store={setPreferences=function(_,map) written=map; return true end}
        assert(screens:savePreferences({covers=true,preload=0,remember_password=false},nil,nil,"preload"))
        assert(written.preload==0 and written.covers==nil and written.remember_password==nil,"only the changed key is written")
        -- Unreadable preferences are not consent to remember the password.
        app.store=broken
        local credential_writes=0
        app.run=function() return {account_key="acct-alpha"} end
        app.saveCredentials=function() credential_writes=credential_writes+1 end
        local input,task,home=screens.input,screens.task,screens.home
        screens.input=function(_,_,_,callback) callback("x") end
        screens.task=function(_,fn) fn() end
        screens.home=function() end
        screens:login()
        screens.input,screens.task,screens.home=input,task,home
        assert(credential_writes==0,"credentials must not be saved when the opt-out is unreadable")
        complete=true
        print("PASS ESJ search history: tap searches, long press deletes, persisted deletion, no query on delete, no stacked menu, empty state and account stores")
        UIManager:quit(0)
    end,debug.traceback)
    if not ok then io.stderr:write(tostring(e).."\n"); UIManager:quit(1) end
end)
UIManager:run()
assert(complete,"ESJ search history regression did not finish")
