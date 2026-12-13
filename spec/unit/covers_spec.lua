return function(t)
    local Covers=require("esjzone.services.covers")
    local CoverCodec=require("esjzone.infra.cover_codec")
    local ImageProbe=require("esjzone.infra.image_probe")
    local Hash=require("esjzone.infra.hash")
    local Parser=require("esjzone.adapters.esj.parsers.pages")
    local MemoryStore=require("spec.helpers.memory_store")
    local fs=require("lfs")
    local run=tostring(os.time()).."-"..tostring(math.floor(os.clock()*1000000))
    local serial=0
    local function word(n)
        return string.char(math.floor(n/16777216)%256,math.floor(n/65536)%256,math.floor(n/256)%256,n%256)
    end
    -- Structural PNG header for limit checks; native decoding is covered by spec/koreader/covers.lua.
    local function png(w,h,payload)
        local function chunk(kind,data) return word(#data)..kind..data.."\0\0\0\0" end
        return "\137PNG\13\10\26\10"..chunk("IHDR",word(w)..word(h).."\8\2\0\0\0")
            ..chunk("IDAT",payload or "synthetic")..chunk("IEND","")
    end
    local function staged(bytes)
        serial=serial+1
        fs.mkdir(".work"); fs.mkdir(".work/cover-tests")
        local path=".work/cover-tests/"..run.."-"..serial..".zst"
        local f=assert(io.open(path,"wb")); f:write(bytes); f:close()
        return path
    end
    local function receipt(id,url,bytes)
        return {book_id=id,cover_url=url,cover_key=CoverCodec.key(url),variant="grid",w=2,h=3,bb_type=1,stride=2,
            decoded_bytes=6,zstd_bytes=#bytes,sha256=Hash.sha256(bytes),path=staged(bytes)}
    end
    local function with_decode(fn)
        local real=CoverCodec.decode
        local decoded=0
        CoverCodec.decode=function(_,bytes) decoded=decoded+1; return {bytes=bytes,free=function() end} end
        local ok,e=pcall(fn,function() return decoded end)
        CoverCodec.decode=real
        assert(ok,e)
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
    t.test("Cover size, format, animation and pixel limits are checked from the header",function()
        local cases={
            {string.rep("x",16*1024*1024+1),"image/png","COVER_TOO_LARGE"},
            {png(8193,1),"image/png","COVER_TOO_LARGE"},
            {png(4097,4096),"image/png","COVER_TOO_LARGE"},
            {png(1,1),"image/jpeg","COVER_FORMAT"},
            {"GIF89a\1\0\1\0","image/gif","COVER_FORMAT"},
            {(png(1,1):gsub("IDAT","acTL")),"image/png","COVER_FORMAT"},
        }
        for _,case in ipairs(cases) do
            local w,_,code=ImageProbe.check(case[1],case[2]); t.eq(w,nil); t.eq(code,case[3])
            local enc,e=CoverCodec.encode(case[1],case[2]); t.eq(enc,nil); t.eq(e.code,case[3])
        end
        local function webp(w,h)
            local function le16(n) return string.char(n%256,math.floor(n/256)%256) end
            return "RIFF\0\0\0\0WEBPVP8 \0\0\0\0\0\0\0\157\1\42"..le16(w)..le16(h).."payload"
        end
        local w,h=ImageProbe.check(webp(2480,3508),"image/webp"); t.eq(w,2480); t.eq(h,3508)
        local _,_,big=ImageProbe.check(webp(3100,3100),"image/webp"); t.eq(big,"COVER_TOO_LARGE","9 Mi pixel decode bound")
        local _,_,code=ImageProbe.check(webp(8193,10),"image/webp"); t.eq(code,"COVER_TOO_LARGE")
    end)
    t.test("Cover keys need a public HTTPS URL; books without one have no token",function()
        local covers=Covers.new{store=MemoryStore.new()}
        t.eq(covers:token({book_id="1"}),nil)
        t.eq(covers:key({book_id="2",cover_url="file:///etc/passwd"}),nil)
        t.eq(covers:key({book_id="3",cover_url="https://a.invalid/x\\y"}),nil)
        t.eq(covers:key({book_id="4",cover_url="https://covers.invalid/4.png"}),Hash.sha256("https://covers.invalid/4.png"))
    end)
    t.test("A worker receipt is stored only when size, digest and key match; the staged file always goes",function()
        local store=MemoryStore.new()
        local covers=Covers.new{store=store}
        local url="https://covers.invalid/1.png"
        local bad=receipt("1",url,"compressed-bytes"); bad.sha256=string.rep("0",64)
        local ok,e=covers:commit(bad); t.eq(ok,nil); t.eq(e.code,"COVER_RECEIPT"); t.eq(fs.attributes(bad.path),nil)
        local short=receipt("1",url,"compressed-bytes"); short.zstd_bytes=3
        t.eq(covers:commit(short),nil); t.eq(fs.attributes(short.path),nil)
        local foreign=receipt("1",url,"compressed-bytes"); foreign.cover_key=string.rep("a",64)
        t.eq(covers:commit(foreign),nil)
        t.eq(covers:token({book_id="1",cover_url=url}),nil)
        local good=receipt("1",url,"compressed-bytes")
        t.ok(covers:commit(good)); t.eq(fs.attributes(good.path),nil)
        t.eq(covers:token({book_id="1",cover_url=url}),"esjcover:"..Hash.sha256(url))
    end)
    t.test("Rendering reads each blob once, keeps memory bounded and never writes",function()
        with_decode(function(decoded)
            local store=MemoryStore.new()
            local covers=Covers.new{store=store,memory_budget=25}
            local tokens={}
            for i=1,3 do
                local url="https://covers.invalid/"..i..".png"
                assert(covers:commit(receipt(tostring(i),url,string.rep(tostring(i),10))))
                tokens[i]=covers:token({book_id=tostring(i),cover_url=url})
            end
            local writes=store.writes
            store.cover_reads=0
            t.ok(covers:image(tokens[1])); t.ok(covers:image(tokens[1])); t.eq(store.cover_reads,1)
            t.ok(covers:image(tokens[2])); t.ok(covers:image(tokens[3])) -- 30 bytes > 25: oldest leaves memory
            t.eq(covers._mem_bytes<=25,true); t.eq(covers._mem[Hash.sha256("https://covers.invalid/1.png")],nil)
            t.ok(covers:image(tokens[1])); t.eq(store.cover_reads,4)
            t.eq(store.writes,writes,"page turns must not write"); t.eq(decoded(),5)
            -- An unreadable blob keeps the cover known; a vanished one is forgotten.
            local real=store.getCoverBlob
            store.getCoverBlob=function() return nil,{code="STORAGE_BUSY",retryable=true} end
            covers._mem={}; covers._mem_bytes=0
            t.eq(covers:image(tokens[2]),nil); t.ok(covers:token({book_id="2",cover_url="https://covers.invalid/2.png"}))
            store.getCoverBlob=function() return nil end
            t.eq(covers:image(tokens[2]),nil); t.eq(covers:token({book_id="2",cover_url="https://covers.invalid/2.png"}),nil)
            store.getCoverBlob=real
            t.eq(covers:image("/some/file.png"),nil)
        end)
    end)
    t.test("Use is recorded in one batch before eviction, which keeps pinned and newest covers",function()
        with_decode(function()
            local store=MemoryStore.new()
            local covers=Covers.new{store=store,disk_budget=25}
            local function add(i,pinned)
                local url="https://covers.invalid/"..i..".png"
                assert(covers:commit(receipt(tostring(i),url,string.rep("x",10)),pinned))
                return covers:token({book_id=tostring(i),cover_url=url}),Hash.sha256(url)
            end
            local t1,k1=add(1); local _,k2=add(2)
            covers._mem={}; covers._mem_bytes=0
            t.ok(covers:image(t1)) -- 1 is now more recently used than 2
            local _,k3=add(3)
            t.ok(store.cover_blobs[k1] and store.cover_blobs[k3]); t.eq(store.cover_blobs[k2],nil)
            t.eq(covers._known[k2],nil)
            add(4,{[k1]=true})
            t.ok(store.cover_blobs[k1],"pinned cover is kept")
        end)
    end)
    t.test("Cover URLs are cached in memory and an unreadable cache is never written back",function()
        local store=MemoryStore.new()
        local covers=Covers.new{store=store}
        t.ok(covers:rememberUrls({["1"]="https://covers.invalid/1.png",["2"]=false}))
        local writes=store.writes
        t.ok(covers:rememberUrls({["1"]="https://covers.invalid/1.png"})); t.eq(store.writes,writes)
        t.eq(covers:urlFor({book_id="1"}),"https://covers.invalid/1.png"); t.eq(covers:urlFor({book_id="2"}),nil)
        local broken=MemoryStore.new()
        broken.getAllCoverUrls=function() return nil,{code="STORAGE_BUSY"} end
        local c2=Covers.new{store=broken}
        t.eq(c2:rememberUrls({["9"]="https://covers.invalid/9.png"}),nil); t.eq(broken.writes,nil)
    end)
end
