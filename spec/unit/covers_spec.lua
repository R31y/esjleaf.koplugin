return function(t)
    local Covers=require("esjzone.services.covers")
    local Codec=require("esjzone.infra.codec")
    local Hash=require("esjzone.adapters.esj.sha256")
    local Parser=require("esjzone.adapters.esj.parsers.pages")
    local fs=require("lfs")
    local run=tostring(os.time()).."-"..tostring(math.floor(os.clock()*1000000))
    local serial=0
    local function word(n)
        return string.char(math.floor(n/16777216)%256,math.floor(n/65536)%256,math.floor(n/256)%256,n%256)
    end
    -- Structural PNG for transport/cache unit tests; native decoding has a
    -- separate real KOReader smoke with a valid encoded image.
    local function png(w,h,payload)
        local function chunk(kind,data) return word(#data)..kind..data.."\0\0\0\0" end
        return "\137PNG\13\10\26\10"..chunk("IHDR",word(w)..word(h).."\8\2\0\0\0")
            ..chunk("IDAT",payload or "synthetic")..chunk("IEND","")
    end
    local function write(path,bytes)
        local f=assert(io.open(path,"wb")); assert(f:write(bytes)); assert(f:close())
    end
    local function read(path)
        local f=assert(io.open(path,"rb")); local bytes=f:read("*a"); f:close(); return bytes
    end
    local function book(id) return {book_id=tostring(id),cover_url="https://covers.invalid/"..id..".png"} end
    local function setup(options)
        serial=serial+1; options=options or {}
        fs.mkdir(".work"); fs.mkdir(".work/cover-tests")
        options.root=".work/cover-tests/"..run.."-"..serial
        local calls={network=0,render=0}
        options.http=options.http or {fetchAsset=function(_,url,opts)
            calls.network=calls.network+1; t.eq(opts.max_bytes,16*1024*1024)
            t.ok(url:match("^https://covers%.invalid/")); return {body=png(600,900),mime="image/png"}
        end}
        if options.render~=false then
            options.render=options.render or function(source,target,w,h)
                calls.render=calls.render+1; t.eq(w,300); t.eq(h,450)
                t.ok(fs.attributes(source)); t.ok(target:match("%.png%.part$"))
                t.eq(fs.attributes(target:gsub("%.part$","")),nil)
                write(target,png(300,450)); return true
            end
        else options.render=nil end
        return Covers.new(options),calls
    end
    local function no_parts(root)
        for name in fs.dir(root) do t.ok(not name:match("%.part$"),"partial cover left after completion") end
    end
    t.test("Book metadata captures lazy DIV covers, authors, status and relative URLs",function()
        local html='<img src="https://sidebar.invalid/logo.png"><div class="card"><a class="card-img-tiles" href="/detail/42.html"><div class="main-img"><div class="lazyload" data-src="//covers.invalid/a.png?x=1&amp;y=2"></div></div></a><h5 class="card-title"><a href="/detail/42.html">作品</a></h5><div class="card-author">作者： 作家</div><span class="card-status">連載</span></div>'
        local b=assert(Parser.list(html)).items[1]
        t.eq(b.cover_url,"https://covers.invalid/a.png?x=1&y=2"); t.eq(b.author,"作家"); t.eq(b.status,"連載")
        html='<div class="card"><img data-original="/covers/42.png"><a class="card-title" href="/detail/42.html">作品</a></div>'
        t.eq(assert(Parser.list(html)).items[1].cover_url,"https://www.esjzone.cc/covers/42.png")
    end)
    t.test("Missing card/detail covers never adopt sidebar or site logos",function()
        local html='<img src="https://sidebar.invalid/logo.png"><div class="card"><a class="card-title" href="/detail/42.html">作品</a></div>'
        t.eq(assert(Parser.list(html)).items[1].cover_url,nil)
        html='<img src="https://sidebar.invalid/logo.png"><div class="book-detail"><h2>作品</h2></div><ul class="book-detail"><li>作者：作家</li><li>狀態：連載中</li></ul><div id="chapterList"></div>'
        local b=assert(Parser.detail(html,"42")); t.eq(b.cover_url,nil); t.eq(b.author,"作家"); t.eq(b.status,"連載中")
    end)
    t.test("Coverless and malformed metadata cause no network or detail lookup",function()
        local cache,calls=setup()
        t.eq(cache:cached({book_id="1"}),nil)
        local r=assert(cache:fetch{{book_id="1"},{book_id="2",cover_url="file:///etc/passwd"}})
        t.eq(r.missing,1); t.eq(r.failed,1); t.eq(calls.network,0); t.eq(calls.render,0)
        local _,e=cache:cached({book_id="3",cover_url={}}); t.eq(e.code,"COVER_METADATA")
    end)
    t.test("More than six covers and sparse batches are rejected before network",function()
        local cache,calls=setup(); local books={}
        for i=1,7 do books[i]=book(i) end
        local _,e=cache:fetch(books); t.eq(e.code,"COVER_BATCH_LIMIT"); t.eq(calls.network,0)
        _,e=cache:fetch{[1]=book(1),[9]=book(9)}; t.eq(e.code,"COVER_BATCH_LIMIT"); t.eq(calls.network,0)
    end)
    t.test("Cover commits a thumbnail and reuses it offline without source or URL storage",function()
        local cache,calls=setup(); local b=book(1)
        local r=assert(cache:fetch{b}); t.eq(r.fetched,1); t.eq(r.failed,0); t.eq(calls.network,1)
        local path=assert(cache:cached(b)); t.eq(r.paths["1"],path)
        local meta=read(cache.root.."/"..Hash(b.cover_url)..".json")
        t.ok(not meta:find("covers.invalid",1,true)); no_parts(cache.root)
        cache.http={fetchAsset=function() error("offline: network must not run") end}
        r=assert(cache:fetch{b}); t.eq(r.cached,1); t.eq(r.paths["1"],path); t.eq(calls.render,1)
    end)
    t.test("Cover size, MIME, animation and pixel limits precede native decode",function()
        local cases={
            {{body=string.rep("x",16*1024*1024+1),mime="image/png"},"COVER_TOO_LARGE"},
            {{body=png(8193,1),mime="image/png"},"COVER_TOO_LARGE"},
            {{body=png(4097,4096),mime="image/png"},"COVER_TOO_LARGE"},
            {{body=png(1,1),mime="image/jpeg"},"COVER_FORMAT"},
            {{body="GIF89a\1\0\1\0",mime="image/gif"},"COVER_FORMAT"},
            {{body=png(1,1):gsub("IDAT","acTL"),mime="image/png"},"COVER_FORMAT"},
        }
        for _,case in ipairs(cases) do
            local cache,calls=setup{http={fetchAsset=function() return case[1] end}}
            local r=assert(cache:fetch{book(1)})
            t.eq(r.failed,1); t.eq(r.errors[1].code,case[2]); t.eq(calls.render,0)
        end
    end)
    t.test("WebP covers within the side and pixel limits are accepted",function()
        local function webp(w,h)
            local function le16(n) return string.char(n%256,math.floor(n/256)%256) end
            return "RIFF\0\0\0\0WEBPVP8 \0\0\0\0\0\0\0\157\1\42"..le16(w)..le16(h).."payload"
        end
        local cache=setup{http={fetchAsset=function(_,_,opts) t.eq(opts.allow_webp,true); return {body=webp(2900,4215),mime="image/webp"} end}}
        t.eq(assert(cache:fetch{book(1)}).fetched,1)
        cache=setup{http={fetchAsset=function() return {body=webp(8193,10),mime="image/webp"} end}}
        local r=assert(cache:fetch{book(2)}); t.eq(r.errors[1].code,"COVER_TOO_LARGE")
    end)
    t.test("Corrupt metadata and PNG bytes safely fall back without network",function()
        local cache,calls=setup(); local b=book(1); assert(cache:fetch{b})
        local prefix=cache.root.."/"..Hash(b.cover_url)
        write(prefix..".json",'{"key":"../../outside","path":"/etc/passwd"}')
        local path,e=cache:cached(b); t.eq(path,nil); t.eq(e.code,"COVER_CACHE_CORRUPT"); t.eq(calls.network,1)
        t.eq(assert(cache:fetch{b}).fetched,1)
        local meta=Codec.decode(read(prefix..".json"))
        write(prefix..".png",png(meta.width,meta.height,"corrupted"))
        path,e=cache:cached(b); t.eq(path,nil); t.eq(e.code,"COVER_CACHE_CORRUPT"); t.eq(calls.network,2)
    end)
    t.test("UI cover reuse avoids content reads while strict consumers still verify every byte",function()
        local now=100
        local cache=setup{clock=function() return now end}
        local b=book(1); assert(cache:fetch{b})
        local path=assert(cache:cached(b,true))
        local original,reads=io.open,0
        io.open=function(p,mode) -- luacheck: ignore 122
            if mode=="rb" then reads=reads+1 end
            return original(p,mode)
        end
        local ok,e=pcall(function()
            t.eq(cache:cached(b,true),path); t.eq(cache:peek(b),path); t.eq(reads,0)
            t.eq(cache:cached(b),path); t.eq(reads,2)
            now=161
            t.eq(cache:peek(b),nil)
            t.eq(cache:cached(b,true),nil); t.eq(reads,2)
            t.eq(cache:cached(b),path); t.eq(reads,4)
        end)
        io.open=original -- luacheck: ignore 122
        assert(ok,e)
    end)
    t.test("UI cover reuse invalidates replaced or removed files and never hides corrupt bytes from strict readers",function()
        local cache=setup(); local b=book(1); assert(cache:fetch{b})
        local path=assert(cache:cached(b,true))
        write(path..".replace",png(300,450,"corrupted"))
        assert(os.rename(path..".replace",path))
        local found,e=cache:cached(b,true)
        t.eq(found,nil); t.eq(e,nil); t.eq(cache:peek(b),nil)
        assert(cache:fetch{b}); assert(cache:cached(b,true))
        write(path,png(300,450,"corrupted"))
        found,e=cache:cached(b)
        t.eq(found,nil); t.eq(e.code,"COVER_CACHE_CORRUPT"); t.eq(cache:peek(b),nil)
        assert(cache:fetch{b}); assert(cache:cached(b,true)); assert(os.remove(path))
        t.eq(cache:cached(b,true),nil); t.eq(cache:peek(b),nil)
    end)
    t.test("Cold UI lookups use worker receipts without reading image bytes or trusting paths",function()
        local cache=setup(); local b=book(1); assert(cache:fetch{b})
        local receipt=assert(cache:verification(b))
        local parent=Covers.new{root=cache.root}
        t.eq(parent:cached(b,true),nil); t.eq(parent:peek(b),nil)
        receipt.path="/outside/not-a-cover.png"
        local path=assert(parent:accept(b,receipt))
        t.eq(path,cache:cached(b)); t.eq(parent:cached(b,true),path)
        t.eq(parent:accept(book(2),receipt),nil)
        t.eq(parent:accept(b,{key=receipt.key}),nil)
    end)
    t.test("Failed native rendering cleans temporary files and cannot publish a cover",function()
        local cache=setup{render=function(_,target) write(target,"partial"); error("decode failure") end}
        local r=assert(cache:fetch{book(1)}); t.eq(r.failed,1); t.eq(r.errors[1].code,"COVER_DECODE")
        t.eq(cache:cached(book(1)),nil); no_parts(cache.root)
    end)
    t.test("Interrupted metadata commit is rejected and a later retry recovers",function()
        local cache=setup(); local original=os.rename
        os.rename=function(from,to) -- luacheck: ignore 122
            if to:match("%.json$") then return nil,"injected interruption" end
            return original(from,to)
        end
        local called,r=pcall(cache.fetch,cache,{book(1)}); os.rename=original -- luacheck: ignore 122
        t.ok(called); t.eq(r.failed,1); t.eq(cache:cached(book(1)),nil); no_parts(cache.root)
        t.eq(assert(cache:fetch{book(1)}).fetched,1); t.ok(cache:cached(book(1)))
    end)
    t.test("Eviction preserves current page entries and never deletes unrelated files",function()
        local cache=setup{max_bytes=1000}; t.eq(assert(cache:fetch{book(1)}).fetched,1)
        local existing=0
        for name in fs.dir(cache.root) do local a=fs.attributes(cache.root.."/"..name); if a and a.mode=="file" then existing=existing+a.size end end
        cache.max_bytes=existing+100
        write(cache.root.."/user-notes.txt","preserve")
        t.eq(assert(cache:fetch{book(2)}).fetched,1); t.eq(cache:cached(book(1)),nil); t.ok(cache:cached(book(2)))
        t.eq(read(cache.root.."/user-notes.txt"),"preserve")
        local r=assert(cache:fetch{book(2),book(3)}); t.eq(r.cached,1); t.eq(r.failed,1)
        t.eq(r.errors[1].code,"COVER_CACHE_FULL"); t.ok(cache:cached(book(2))); no_parts(cache.root)
    end)
    t.test("Concurrent cover commit recognizes its own lock but rejects unrelated directories",function()
        local cache=setup(); assert(cache:fetch{book(1)})
        assert(fs.mkdir(cache.root.."/.decode.lock"))
        local ok,e=cache:_room(1,{},nil)
        fs.rmdir(cache.root.."/.decode.lock")
        t.ok(ok,e and e.code)
        assert(fs.mkdir(cache.root.."/user-directory"))
        ok,e=cache:_room(1,{},nil)
        t.eq(ok,nil); t.eq(e.code,"COVER_CACHE_LAYOUT")
    end)
    t.test("Native renderer frees both buffers on success and writePNG failure",function()
        local previous=package.loaded["ui/renderimage"]
        local freed,writes=0,0
        local original={getWidth=function() return 600 end,getHeight=function() return 900 end,
            free=function() freed=freed+1 end}
        local scaled={free=function() freed=freed+1 end,writePNG=function(_,path) writes=writes+1; write(path,png(300,450)) end}
        package.loaded["ui/renderimage"]={renderImageFile=function(_,_,frames) t.eq(frames,false); return original end,
            scaleBlitBuffer=function(_,bb,w,h,free) t.eq(bb,original); t.eq(w,300); t.eq(h,450); t.eq(free,false); return scaled end}
        local cache=setup{render=false}; local called,r=pcall(cache.fetch,cache,{book(1)})
        local first_freed,first_writes=freed,writes
        scaled.writePNG=function() error("disk full") end
        local called2,r2=pcall(cache.fetch,cache,{book(2)})
        package.loaded["ui/renderimage"]=previous
        t.ok(called); t.eq(r.fetched,1); t.eq(first_freed,2); t.eq(first_writes,1)
        t.ok(called2); t.eq(r2.failed,1); t.eq(freed,4); no_parts(cache.root)
    end)
end
