-- Native cover pipeline: real MuPDF decode + ZSTD BB8 encode, the worker's cover job, receipt
-- commit into the SQLite global store, token rendering in a real Library view, and EPUB export.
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
local Jpeg=require("ffi/jpeg")
local clock=require("socket").gettime
local App=require("esjzone.services.application")
local CoverCodec=require("esjzone.infra.cover_codec")
local CoverJob=require("esjzone.worker.cover_job")
local Covers=require("esjzone.services.covers")
local Library=require("esjzone.ui.library")
local Screens=require("esjzone.ui.screens")

local function read(path) local f=assert(io.open(path,"rb")); local s=f:read("*a"); f:close(); return s end

-- 1. Real decode: a 600x900 color image (left half dark, right half light) as PNG and JPEG.
local W,H=600,900
local src=BB.new(W,H,BB.TYPE_BBRGB24)
src:fill(BB.ColorRGB24(230,230,230))
src:paintRectRGB32(0,0,W/2,H,BB.ColorRGB32(20,20,20,0xFF))
src:writePNG(evidence.."/c.png")
Jpeg.encodeToFile(evidence.."/c.jpg",ffi.cast("const unsigned char*",src.data),W,H,3,90,src.stride)
src:free()
local sources={png={read(evidence.."/c.png"),"image/png"},jpeg={read(evidence.."/c.jpg"),"image/jpeg"}}
for name,source in pairs(sources) do
    local t0=clock()
    local enc=assert(CoverCodec.encode(source[1],source[2]))
    local took=clock()-t0
    assert(enc.w==300 and enc.h==450 and enc.bb_type==BB.TYPE_BB8,name.." must be fitted to 300x450 BB8")
    local bb=assert(CoverCodec.decode(enc,enc.bytes))
    local dark,light=bb:getPixel(60,200):getColor8().a,bb:getPixel(240,200):getColor8().a
    bb:free()
    assert(dark<60 and light>200,name.." pixels must survive: "..dark.."/"..light)
    print(string.format("PASS native encode %s: %d bytes -> %d (%.1f ms)",name,#source[1],#enc.bytes,took*1000))
end
-- MuPDF output is premultiplied: 50% transparent white over white must stay white (straight-alpha
-- blending would darken it to about 191).
-- (bb:writePNG would drop the alpha channel, so the RGBA fixture is encoded with ffi/png directly.)
local px=ffi.new("unsigned char[?]",40*60*4)
for i=0,40*60-1 do px[i*4],px[i*4+1],px[i*4+2],px[i*4+3]=255,255,255,128 end
assert(require("ffi/png").encodeToFile(evidence.."/alpha.png",px,40,60,4))
local aenc=assert(CoverCodec.encode(read(evidence.."/alpha.png"),"image/png"))
local abb=assert(CoverCodec.decode(aenc,aenc.bytes))
local white=abb:getPixel(10,10):getColor8().a; abb:free()
assert(white>=245,"premultiplied alpha must be flattened as premultiplied, got "..white)
-- A real WebP taller than 2048 px with straight-alpha transparency (libwebp's encoder).
pcall(ffi.cdef, "size_t WebPEncodeRGBA(const uint8_t* rgba, int w, int h, int stride, float q, uint8_t** out); void WebPFree(void* p);")
local libwebp = ffi.load("libs/libwebp.so.7")
local WW,WH=1800,2600
local wpx=ffi.new("uint8_t[?]",WW*WH*4)
for i=0,WW*WH-1 do
    local x=i%WW
    -- left: opaque near-black; right: 50% transparent black (composited over white: mid gray)
    local v=x<WW/2 and 20 or 0
    wpx[i*4],wpx[i*4+1],wpx[i*4+2],wpx[i*4+3]=v,v,v,x<WW/2 and 255 or 128
end
local wout=ffi.new("uint8_t*[1]")
local wlen=tonumber(libwebp.WebPEncodeRGBA(wpx,WW,WH,WW*4,90,wout))
assert(wlen>0,"libwebp encode")
local webp=ffi.string(wout[0],wlen); libwebp.WebPFree(wout[0])
local wenc=assert(CoverCodec.encode(webp,"image/webp"),"a 1800x2600 WebP must encode")
local wbb=assert(CoverCodec.decode(wenc,wenc.bytes))
assert(wenc.w==300 and wenc.h==433,"fitted to 300x433: "..wenc.w.."x"..wenc.h)
local wdark,wlight=wbb:getPixel(20,200):getColor8().a,wbb:getPixel(wenc.w-20,200):getColor8().a
wbb:free()
assert(wdark<60 and wlight>=100 and wlight<=160,"WebP straight alpha composites to mid gray: "..wdark.."/"..wlight)
print(string.format("PASS native encode webp %dx%d (alpha): %d bytes -> %dx%d",WW,WH,#webp,wenc.w,wenc.h))
local broken=sources.png[1]:sub(1,200)
local bad,be=CoverCodec.encode(broken,"image/png")
assert(bad==nil and (be.code=="COVER_DECODE" or be.code=="COVER_FORMAT"),"a truncated image fails cleanly")

-- 2. The worker's cover job (unknown URL -> detail page -> asset) with injected HTTP and staging,
--    then Covers:commit into the real global SQLite store.
local fetches=0
local http={
    request=function(_,req)
        assert(req.anonymous==true and req.path=="/detail/1.html")
        return {status=200,body='<div class="book-detail"><h2>书</h2></div><div class="product-gallery"><img src="https://covers.invalid/1.png"></div><ul class="book-detail"><li>作者：甲</li></ul><div id="chapterList"></div>'}
    end,
    fetchAsset=function(_,url,opts)
        fetches=fetches+1
        assert(opts.allow_webp==true)
        local n=tonumber(url:match("/(%d+)%.png$"))
        return {body=n%2==0 and sources.jpeg[1] or sources.png[1],mime=n%2==0 and "image/jpeg" or "image/png"}
    end,
}
local stage_n=0
local function stage(bytes)
    stage_n=stage_n+1
    local path=evidence.."/staged-"..stage_n..".part"
    local f=assert(io.open(path,"wb")); f:write(bytes); f:close()
    return path
end
local data=evidence.."/app"
local store=App.globalStore(data)
local covers=Covers.new{store=store,http=http}
local first=assert(CoverJob.run(http,{book_id="1"},stage))
assert(first.cover_url=="https://covers.invalid/1.png" and first.zstd_bytes>0)
assert(covers:commit(first))
assert(io.open(first.path,"rb")==nil,"the staged file is removed after commit")
assert(covers:rememberUrls({["1"]=first.cover_url}))
local books={}
for n=1,12 do
    books[n]={book_id=tostring(n),title="合成封面 "..n,cover_url="https://covers.invalid/"..n..".png"}
    if n>1 then assert(covers:commit(assert(CoverJob.run(http,{book_id=books[n].book_id,url=books[n].cover_url},stage)))) end
end
assert(fetches==12)

-- 3. A fresh Covers (cold process) renders from SQLite: tokens from the key index, images from blobs.
local cold=Covers.new{store=App.globalStore(data),http=http}
local real_fetch=http.fetchAsset
http.fetchAsset=function(self,url,opts)
    assert(url:match("/7[78]%.png$") or url:match("/99%.png$"),"stored covers must not download")
    return real_fetch(self,url,opts)
end
local screens=Screens.new{app={store=cold.store,client={}}}
screens.cover_service=cold
require("esjzone.ui.kit").setCoverLoader(function(token) return cold:image(token) end)
local t0=clock()
local view=Library:new{title="封面回归",books=books,cover_path=function(book) return cold:token(book) end}
UIManager:show(view); UIManager:forceRePaint()
local first_paint=clock()-t0
for _,entry in ipairs(view.cover_widgets) do
    assert(entry.widget.cover_path==cold:token(entry.book) and entry.widget.cover_path,"every stored cover renders by token")
end
local reads=0
local real_get=cold.store.getCoverBlob
cold.store.getCoverBlob=function(...) reads=reads+1; return real_get(...) end
t0=clock()
view:refresh(); UIManager:forceRePaint()
local warm_paint=clock()-t0
assert(reads==0,"a repaint is served from the memory LRU, not SQLite")
cold.store.getCoverBlob=real_get
Device.screen:shot(evidence.."/covers-ready.png")
print(string.format("PASS native render: first paint %.1f ms (SQLite + ZSTD), repaint %.1f ms (memory, 0 DB reads)",
    first_paint*1000,warm_paint*1000))

-- 4. A cover arriving later repaints only its slot.
local late={book_id="99",title="后到",cover_url="https://covers.invalid/99.png"}
local view2=Library:new{title="后到",books={late},cover_path=function(book) return cold:token(book) end}
UIManager:show(view2); UIManager:forceRePaint()
local layout=view2[1]
assert(not view2.cover_widgets[1].widget.cover_path)
assert(cold:commit(assert(CoverJob.run(http,{book_id="99",url=late.cover_url},stage))))
view2:refreshCovers({["99"]=true})
assert(view2.cover_widgets[1].widget.cover_path and view2[1]==layout,"late cover updates its slot without a rebuild")
view2:close(); view:close()

-- 5. EPUB packaging gets a PNG exported from the stored cover; the stored blob is untouched.
-- A temporary PNG left by a killed packaging task (dead PID) is removed by the next export.
require("libs/libkoreader-lfs").mkdir(evidence.."/epub-covers")
local orphan=evidence.."/epub-covers/"..string.rep("a",64).."-999999-1.png"
local of=assert(io.open(orphan,"wb")); of:write("orphan"); of:close()
local png_path,release=cold:exportPng(books[3],evidence.."/epub-covers")
assert(io.open(orphan,"rb")==nil,"a dead task's temporary PNG is swept")
assert(png_path and release,"a stored cover exports")
local second=assert(cold:exportPng(books[3],evidence.."/epub-covers"))
assert(second~=png_path,"each export is a new file, never a reused one")
local reread=assert(require("ui/renderimage"):renderImageFile(png_path,false))
assert(reread:getWidth()==300 and reread:getHeight()==450); reread:free()
release(); assert(io.open(png_path,"rb")==nil,"release removes the temporary PNG"); os.remove(second)
assert(cold:exportPng({book_id="77",cover_url="https://covers.invalid/77.png"},evidence.."/epub-covers")==nil,
    "no fetch unless asked")
local writes=0
for _,name in ipairs({"putCoverBlob","touchCoverBlobs","evictCoversToBudget","deleteCoverBlob","setCoverUrls"}) do
    local real=cold.store[name]
    cold.store[name]=function(...) writes=writes+1; return real(...) end
end
local fetched_path,fetched_release=cold:exportPng({book_id="78",cover_url="https://covers.invalid/78.png"},
    evidence.."/epub-covers",{fetch=true})
assert(fetched_path and writes==0,"a packaging export fetches for itself and never writes the cover store")
fetched_release()

-- 6. A slot whose stored cover failed to load shows the jacket and reloads the same token later.
local fails=true
require("esjzone.ui.kit").setCoverLoader(function(token) if fails then return nil end return cold:image(token) end)
local slot=require("esjzone.ui.kit").cover{path=cold:token(books[1]),title="重试",width=100,height=150}
fails=false
assert(slot:setCoverPath(cold:token(books[1]))==true,"an unchanged token reloads while the jacket is shown")
assert(slot:setCoverPath(cold:token(books[1]))==false,"a loaded cover is not reloaded")
slot:free()
print("PASS native cover job + commit + cold SQLite render + slot repaint + EPUB PNG export")
-- 7. Real window stack: the topmost uncovered view owns the queue; a fullscreen window above
--    (another ESJReader view, ReaderUI) pauses it; closing any view wakes the one underneath;
--    a resize registers the queue again.
local Shell=require("esjzone.ui.shell")
local jobs,submitted={},0
local fbus={isPaused=function() return false end,
    submit=function(_,_,payload,_,cb) submitted=submitted+1; jobs[#jobs+1]={id=payload.book_id,cb=cb}; return "j"..submitted end}
local later={}
local lq=Covers.new{store=cold.store,bus=fbus,max_in_flight=1,
    schedule=function(d,fn) if d==0 then fn() else later[#later+1]=fn end end}
screens.cover_service=lq
Shell.after_close=function() lq:wakeSoon() end
Shell.after_paint=function(v) lq:painted(tostring(v)) end
Shell.on_showing_reader=function() lq:hold() end
local function shelf(start_id)
    local list={}
    for n=start_id,start_id+2 do list[#list+1]={book_id=tostring(n),title="队列 "..n,cover_url="https://covers.invalid/q"..n..".png"} end
    local v=Library:new{title="队列",books=list,cover_path=function(book) return lq:token(book) end,
        on_load_covers=function(visible_books,shown) screens:loadCovers(visible_books,shown) end}
    UIManager:show(v); UIManager:forceRePaint()
    screens:loadCovers(v:visibleBooks(),v)
    return v
end
local under=shelf(500)
assert(lq._target and lq._target.owner==tostring(under) and jobs[1].id=="500")
local over=shelf(600) -- e.g. a root or overlay list opened above
assert(lq._target.owner==tostring(over),"the view on top owns the queue")
table.remove(jobs,1).cb(nil,{code="COVER_FETCH_FAILED"})
assert(jobs[#jobs].id=="600","the covered view's queue does not continue")
over:close()
assert(lq._target and lq._target.owner==tostring(under),"closing the top view wakes the one underneath")
local reader=require("ui/widget/container/widgetcontainer"):new{covers_fullscreen=true,dimen=Device.screen:getSize()}
UIManager:show(reader)
local before=submitted
for _=1,#jobs do table.remove(jobs,1).cb(nil,{code="COVER_FETCH_FAILED"}) end
assert(lq._target==nil and submitted==before,"nothing runs behind a fullscreen reader")
-- A non-ESJ fullscreen window closing sends no event; repainting the uncovered shelf wakes it.
UIManager:close(reader); UIManager:forceRePaint()
assert(lq._target and lq._target.owner==tostring(under),"the shelf continues once the reader closes")
-- Exiting another ESJReader host closes only its own views; this shelf keeps its queue.
local screens2=Screens.new{app=screens.app}
screens2.cover_service=lq
local other=Library:new{title="另一宿主",books={{book_id="700",title="x",cover_url="https://covers.invalid/q700.png"}},
    cover_path=function(book) return lq:token(book) end}
screens2:showWindow(other); UIManager:forceRePaint()
screens2:loadCovers(other:visibleBooks(),other)
assert(lq._target.owner==tostring(other))
screens2:exit(); UIManager:forceRePaint()
assert(not lq._stopped and lq._target and lq._target.owner==tostring(under),"another host's exit leaves this shelf served")
local queued=0
local real_queue=under.queueCovers
under.queueCovers=function(self) queued=queued+1; return real_queue(self) end
under:onSetDimensions()
assert(queued==1,"a resize registers the cover queue again")
-- ReaderUI opening (also a native reload/switch: the broadcast reaches only open windows) holds the
-- queue; the exposed shelf is painted but starts nothing until ReaderReady.
local held_before=submitted
UIManager:broadcastEvent(require("ui/event"):new("ShowingReader"))
assert(lq._held,"the open shelf forwards ShowingReader")
for _=1,#jobs do table.remove(jobs,1).cb(nil,{code="COVER_FETCH_FAILED"}) end
UIManager:setDirty(under,"ui"); UIManager:forceRePaint()
assert(submitted==held_before,"nothing starts while the reader is opening")
lq:release()
assert(submitted==held_before+1 and lq._hold_cb==nil,"release continues and cancels the watchdog")
-- Covers off drops retained views; back on, open views register again.
require("ffi/util").usleep(150000); UIManager:_checkTasks() -- run registrations queued earlier
lq:setEnabled(false); assert(next(lq._views)==nil)
lq:setEnabled(true); screens:requeueOpenCovers()
require("ffi/util").usleep(150000); UIManager:_checkTasks()
assert(lq._views[tostring(under)] and lq._target and lq._target.owner==tostring(under),"re-enabled covers re-register open views")
-- A reconnect broadcast while only ESJReader views are open (no plugin host) reaches them.
local reconnects=0
Shell.on_network_connected=function() reconnects=reconnects+1 end
UIManager:broadcastEvent(require("ui/event"):new("NetworkConnected"))
assert(reconnects>=1,"open views forward NetworkConnected")
Shell.on_network_connected=nil
lq:stop(); under:close(); Shell.after_close=nil; Shell.after_paint=nil; Shell.on_showing_reader=nil
assert(lq:hold()==nil and lq._hold_cb==nil,"no hold timer without registered views")
print("PASS native cover queue follows the window stack: top view served, fullscreen reader pauses, uncover repaint wakes, other host's exit scoped, resize requeues")
UIManager:quit(0)
