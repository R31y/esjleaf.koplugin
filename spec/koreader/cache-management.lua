-- Synthetic native cache/navigation and independent download selection targets.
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
local Util=require("esjleaf.domain.util")
local clock=require("socket").gettime
local account={account_key="synthetic-cache",auth_state="AUTHENTICATED"}
local requests,quiet={},{}
local client={snapshot=function() return {account=account,generation=1,remember=true} end,restore=function() return true end}
local books={}
for i=1,24 do books[i]={book_id=tostring(i),title="合成作品 "..i,latest_title="最新章节"} end
local entries={}
for i=1,3 do entries[i]={kind="chapter",chapter_key="/forum/1/"..i..".html",title="第 "..i.." 章"} end
local detail={book_id="1",title="合成作品",entries=entries}
local fixtures={favorites={items=books},list={items=books},home={sections={{title="熱門推薦",kind="covers",items=books}}},
    detail=detail,search={items=books}}
for kind,value in pairs(fixtures) do
    client[kind]=function() requests[kind]=(requests[kind] or 0)+1; return Util.copy(value) end
end
local App=require("esjleaf.services.application")
local app=App.new{root=evidence.."/esjleaf",client=client,worker={run=function(_,fn,options)
    quiet[#quiet+1]=options and options.quiet==true; return fn()
end}}
assert(app.store:setPreferences({covers=false,preload=3}))
local store=assert(app:accountStore())
local keys={favorites="nil",list="11nil",home="home",detail="1"}
for kind,args in pairs(keys) do assert(store:putCacheEntry(app:cacheKey(kind,args),kind,fixtures[kind],os.time()-3600)) end
local screens=require("esjleaf.ui.screens").new{app=app}
screens.task=function(_,fn,done) fn(); if done then done(true) end end
local complete=false
local function later(delay,fn)
    UIManager:scheduleIn(delay,function()
        local ok,e=xpcall(fn,debug.traceback)
        if not ok then io.stderr:write(tostring(e).."\n"); UIManager:quit(1) end
    end)
end
local function paint() UIManager:forceRePaint() end
local function top() return UIManager._window_stack[#UIManager._window_stack].widget end
local function tap(widget)
    local r=assert(widget.dimen)
    assert(widget:onGesture{ges="tap",pos=require("ui/geometry"):new{x=r.x+r.w/2,y=r.y+r.h/2}})
end
UIManager:show(require("ui/widget/container/widgetcontainer"):new{dimen=Device.screen:getSize()})
later(0.1,function()
    local start=clock()
    screens:home(); paint()
    assert(screens.library.tab=="favorites" and #screens.library.books==24)
    print(string.format("PASS native cached shelf first paint %.3fs, zero worker requests",clock()-start))
    screens.library:onNextPage(); assert(screens.library.page==2)
    screens:discovery(); paint()
    screens:browse{category="1",sort="1"}; screens.library:onNextPage()
    screens:bookList("favorites"); assert(screens.library.page==2,"shelf page was lost")
    screens:browse(); assert(screens.library.page==2,"category page was lost")
    screens:detail(books[1]); assert(next(requests)==nil,"cached navigation accessed network")
    top():onClose()
    screens:search("synthetic"); top():close()
    screens:search("synthetic"); top():close()
    assert(requests.search==2,"search must remain live")
    screens:detail(books[1],nil,true); top():onClose()
    assert(requests.detail==1,"explicit book refresh did not fetch")
    assert(store:putCacheEntry(app:cacheKey("favorites","nil"),"favorites",fixtures.favorites,os.time()-13*3600))
    screens:bookList("favorites")
    assert(not requests.favorites,"stale cache must paint before network")
    later(0.35,function()
        assert(requests.favorites==1 and quiet[#quiet]==true,"expired cache refresh was not quiet")
        assert(screens.library.page==2,"background refresh changed the user's page")
        print("PASS home/shelf/category/detail reuse 1-hour-old caches; search stays live; expiry refresh is quiet")
        local chosen,count
        local picker=screens:pickDownloads({{book_id="1",title="合成作品 · 章节管理",publications={{entries=entries}}}},
            function(value,n) chosen,count=value,n end)
        paint()
        local controls=picker.pages[1][1].widget.focus_widgets
        tap(controls[2]); paint()
        assert(#picker.rows==4 and picker.rows[1].check==false,"expand also selected the book")
        tap(picker.pages[1][2].widget[1]); paint()
        assert(picker.rows[1].check=="partial" and picker.rows[2].check==true,"chapter selection not reflected in parent")
        Device.screen:shot(evidence.."/download-partial.png")
        tap(picker.pages[1][1].widget.focus_widgets[1]); paint()
        assert(picker.rows[1].check==true,"book checkbox did not select all chapters")
        picker.footer.callback(); assert(count==3 and chosen["1"][entries[3].chapter_key])
        tap(picker.pages[1][1].widget.focus_widgets[2]); paint()
        assert(#picker.rows==1 and picker.rows[1].check==true,"collapse lost selection")
        print("PASS native separate book checkbox, expand/collapse, chapter checkbox and partial state")
        picker:close()
        local overwrite_calls=0
        screens.plugin={overwriteLocalProgress=function() overwrite_calls=overwrite_calls+1 end}
        app.sync_status={account_key=account.account_key,state="pending_confirmation"}
        assert(store:saveProgress({book_id="301",chapter_key="/forum/301/1.html",local_seq=1,updated_at=os.time()}))
        local sync=screens:syncCenter(); paint()
        local row
        for _,r in ipairs(sync.rows) do if r.key=="sync_progress" then row=r end end
        assert(row and row.text=="用本机进度覆盖网站" and row.callback,"sync page lacks the overwrite action")
        row.callback(); paint()
        local box=UIManager._window_stack[#UIManager._window_stack].widget
        assert(box.ok_callback and overwrite_calls==0,"overwrite ran without confirmation")
        UIManager:close(box); box.ok_callback()
        assert(overwrite_calls==1,"overwrite button did not dispatch its action")
        sync:close()
        Device.screen:shot(evidence.."/local-overwrite-button.png")
        print("PASS native My-page overwrite button replaces the persistent pending status")
        complete=true; UIManager:quit(0)
    end)
end)
UIManager:run()
assert(complete,"cache/management assertions did not complete")
