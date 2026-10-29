-- Real fork/pipe cover completion with a warm disk cache and cold UI index.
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
local BB=require("ffi/blitbuffer")
local ffi=require("ffi")
local clock=require("socket").gettime
local Covers=require("esjzone.services.covers")
local Library=require("esjzone.ui.library")
local Screens=require("esjzone.ui.screens")
local sample=BB.new(60,90,BB.TYPE_BB8)
sample:fill(BB.COLOR_GRAY); sample:writePNG(evidence.."/source.png"); sample:free()
local file=assert(io.open(evidence.."/source.png","rb"))
local bytes=file:read("*a"); file:close()
local cache_root=evidence.."/covers"
local producer=Covers.new{root=cache_root,http={fetchAsset=function() return {body=bytes,mime="image/png"} end}}
local books={}
for n=1,12 do
    books[n]={book_id=tostring(n),title="合成封面 "..n,cover_url="https://covers.invalid/"..n..".png"}
    assert(producer:fetch{books[n]}.fetched==1)
end
local covers=Covers.new{root=cache_root,http={fetchAsset=function() error("warm cache must not download") end}}
local parent_pid=ffi.C.getpid()
local original=covers.cached
covers.cached=function(self,book,fast)
    assert(fast or ffi.C.getpid()~=parent_pid,"UI thread performed full cover validation")
    return original(self,book,fast)
end
local screens=Screens.new{app={client={},store={put=function() return true end}}}
screens.preferences=function() return {cover_concurrency=2} end
screens.coverURLs=function() return {} end
screens.coverService=function() return covers end
local started=clock()
local view=Library:new{title="封面回归",books=books,cover_path=function(book) return covers:cached(book,true) end}
UIManager:show(view); UIManager:forceRePaint()
print(string.format("PASS native first paint with cold cover index %.3fs; zero UI content validation",clock()-started))
local layout=view[1]
for _,entry in ipairs(view.cover_widgets) do assert(not entry.widget.cover_path) end
screens:loadCovers(books,view)
local finished=false
local function check()
    local ok,e=xpcall(function()
        if next(screens.cover_jobs) then UIManager:scheduleIn(0.1,check); return end
        for _,entry in ipairs(view.cover_widgets) do
            assert(entry.widget.cover_path==covers:peek(entry.book),"worker receipt did not update the native cover")
            assert(entry.widget.cover_path,"cover was not verified")
        end
        assert(view[1]==layout,"background completion rebuilt the native page")
        UIManager:forceRePaint(); Device.screen:shot(evidence.."/covers-ready.png")
        print("PASS native fork/pipe receipts: cold index, warm files, no HTTP, no UI full verification, partial repaint")
        local start=clock()
        screens:loadCovers(books,view)
        assert(not next(screens.cover_jobs),"warm scheduling started redundant workers")
        print(string.format("PASS native warm cover queue %.6fs",clock()-start))
        view:close(); view:refreshCovers({["1"]=true})
        finished=true; UIManager:quit(0)
    end,debug.traceback)
    if not ok then io.stderr:write(tostring(e).."\n"); UIManager:quit(1) end
end
UIManager:scheduleIn(0.1,check)
UIManager:scheduleIn(15,function() if not finished then UIManager:quit(1) end end)
UIManager:run()
assert(finished,"cover subprocess regression did not complete")
