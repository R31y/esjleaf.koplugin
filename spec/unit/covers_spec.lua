return function(t)
    local Covers=require("esjleaf.services.covers")
    local CoverCodec=require("esjleaf.infra.cover_codec")
    local ImageProbe=require("esjleaf.infra.image_probe")
    local Hash=require("esjleaf.infra.hash")
    local Parser=require("esjleaf.adapters.esj.parsers.pages")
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
        -- The site's "no cover" picture means there is none: "", not unknown (nil).
        t.eq(assert(Parser.list('<div class="card"><img class="lazyload" data-src="/assets/img/empty.jpg"/><h5 class="card-title"><a href="/detail/7.html">七</a></h5></div>')).items[1].cover_url,"")
        t.eq(assert(Parser.detail('<div class="product-gallery"><img src="https://www.esjzone.cc/assets/img/empty.jpg"/></div><div class="book-detail"><h2>七</h2></div><div id="chapterList"></div>',"7")).cover_url,"")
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
        local w,h=ImageProbe.check(webp(2900,4215),"image/webp"); t.eq(w,2900); t.eq(h,4215)
        local pw,ph=ImageProbe.check(png(3500,3500),"image/png"); t.eq(pw,3500); t.eq(ph,3500)
        -- Trailing garbage after PNG IEND (e.g. i.ibb.co) is ignored by standard decoders,
        -- while nonzero-length IEND, missing IEND, or truncated chunks are rejected.
        local tw,th=ImageProbe.check(png(1728,2304).."\0\0\0\12trailing-meta","image/png"); t.eq(tw,1728); t.eq(th,2304)
        local function raw_chunk(kind,data) return word(#data)..kind..data.."\0\0\0\0" end
        local bad_iend="\137PNG\13\10\26\10"..raw_chunk("IHDR",word(10)..word(10).."\8\2\0\0\0")..raw_chunk("IEND","x")
        local _,_,c_bi=ImageProbe.check(bad_iend,"image/png"); t.eq(c_bi,"COVER_FORMAT","nonzero IEND rejected")
        local no_iend="\137PNG\13\10\26\10"..raw_chunk("IHDR",word(10)..word(10).."\8\2\0\0\0")..raw_chunk("IDAT","abc")
        local _,_,c_ni=ImageProbe.check(no_iend,"image/png"); t.eq(c_ni,"COVER_FORMAT","missing IEND rejected")
        local trunc_png=no_iend.."\0\0\0\10IDAT"
        local _,_,c_tr=ImageProbe.check(trunc_png,"image/png"); t.eq(c_tr,"COVER_FORMAT","truncated chunk rejected")
        local _,_,big=ImageProbe.check(webp(4200,4200),"image/webp"); t.eq(big,"COVER_TOO_LARGE","16 Mi pixel decode bound")
        local _,_,code=ImageProbe.check(webp(8193,10),"image/webp"); t.eq(code,"COVER_TOO_LARGE")
    end)
    t.test("CoverJob falls back from hdslb.com @*.avif to .webp while keeping original cover_key",function()
        local CoverJob=require("esjleaf.worker.cover_job")
        local seen={}
        local orig_encode=CoverCodec.encode
        CoverCodec.encode=function()
            return {w=100,h=150,bb_type=1,stride=100,decoded_bytes=15000,bytes="fake-zstd"}
        end
        local http={fetchAsset=function(_,url)
            seen[#seen+1]=url
            if url:match("%.avif$") then return nil,{code="INVALID_ASSET",message="unsupported"} end
            return {body="fake-webp",mime="image/webp"}
        end}
        local orig="https://i1.hdslb.com/bfs/new_dyn/abc.png@1192w_1788h.avif"
        local staged_path
        local ok_run,res,err=pcall(CoverJob.run,http,{book_id="99",url=orig},function(b)
            staged_path=staged(b); return staged_path
        end)
        CoverCodec.encode=orig_encode
        if staged_path then os.remove(staged_path) end
        t.ok(ok_run,res)
        t.eq(err,nil)
        t.eq(#seen,2)
        t.eq(seen[1],orig)
        t.eq(seen[2],"https://i1.hdslb.com/bfs/new_dyn/abc.png@1192w_1788h.webp")
        t.eq(res.cover_url,orig,"receipt keeps original cover_url")
        t.eq(res.cover_key,CoverCodec.key(orig),"receipt keeps original cover_key")
        -- Query/fragment @*.avif must NOT trigger the hdslb path fallback.
        for _,neg in ipairs({
            "https://i1.hdslb.com/image?token=@x.avif",
            "https://i1.hdslb.com/image#@x.avif",
        }) do
            seen={}
            local r2,e2=CoverJob.run(http,{book_id="100",url=neg},function() return "/tmp/x" end)
            t.eq(r2,nil); t.eq(e2 and e2.code,"INVALID_ASSET")
            t.eq(#seen,1,"query/fragment must not rewrite: "..neg)
        end
    end)
    t.test("Cover keys need a public HTTPS URL; books without one have no token",function()
        local covers=Covers.new{store=MemoryStore.new()}
        t.eq(covers:token({book_id="1"}),nil)
        t.eq(covers:key({book_id="2",cover_url="file:///etc/passwd"}),nil)
        t.eq(covers:key({book_id="2",cover_url="https://www.esjzone.cc/assets/img/empty.jpg"}),nil)
        t.eq(covers:key({book_id="3",cover_url="https://a.invalid/x\\y"}),nil)
        t.eq(covers:key({book_id="4",cover_url="https://covers.invalid/4.png"}),Hash.sha256("https://covers.invalid/4.png"))
    end)
    t.test("A book known to have no cover is not looked up and does not fall back to an older URL",function()
        for _,saved in ipairs({false,"https://covers.invalid/old.png"}) do
            local store=MemoryStore.new()
            if saved then assert(store:setCoverUrls({["7"]=saved})) end
            local submitted=0
            local covers=Covers.new{store=store,bus={submit=function() submitted=submitted+1; return true end},
                clock=function() return 0 end,schedule=function() end,unschedule=function() end}
            t.eq(covers:key({book_id="7",cover_url=""}),nil)
            covers:schedule({{book_id="7",cover_url=""}},{["7"]=1},function() end,"page",function() return true end,"view",function() return 1 end)
            t.eq(submitted,0)
            covers:schedule({{book_id="8"}},{["8"]=1},function() end,"page2",function() return true end,"view",function() return 1 end)
            t.eq(submitted,1,"fixture: an unknown cover is looked up")
        end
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
