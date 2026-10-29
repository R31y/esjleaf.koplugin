-- Anonymous, bounded bookshelf covers. Downloads/decoding run in subprocesses.
-- cached() verifies bytes; UI callers may reuse a verified, unchanged file pair.
local Codec = require("esjzone.infra.codec")
local Hash = require("esjzone.adapters.esj.sha256")
local Covers = {}; Covers.__index = Covers
local SOURCE_LIMIT, THUMB_LIMIT, PIXEL_LIMIT, SIDE_LIMIT = 16*1024*1024, 1024*1024, 4096*4096, 8192
local WIDTH, HEIGHT = 300, 450
local function failure(code) return nil, {code=code, message=code} end
local function filesystem()
    local ok, fs = pcall(require, "libs/libkoreader-lfs")
    return ok and fs or require("lfs")
end
local function integer(n, minimum, maximum)
    return type(n)=="number" and n==n and n%1==0 and n>=minimum and n<=maximum
end
local function u16(s,p) local a,b=s:byte(p,p+1); return b and a*256+b or 0 end
local function u32(s,p) local a,b,c,d=s:byte(p,p+3); return d and ((a*256+b)*256+c)*256+d or 0 end
local function dimensions(bytes, mime)
    if mime=="image/png" and bytes:sub(1,8)=="\137PNG\13\10\26\10"
        and #bytes>=33 and u32(bytes,9)==13 and bytes:sub(13,16)=="IHDR" then
        local cursor=9
        while cursor+11<=#bytes do
            local size=u32(bytes,cursor)
            if cursor+size+11>#bytes or bytes:sub(cursor+4,cursor+7)=="acTL" then return nil end
            cursor=cursor+size+12
        end
        return u32(bytes,17),u32(bytes,21)
    elseif mime=="image/webp" and #bytes>=30 and bytes:sub(1,4)=="RIFF" and bytes:sub(9,12)=="WEBP" then
        local function le(p,n) local v=0; for i=n-1,0,-1 do v=v*256+bytes:byte(p+i) end; return v end
        local chunk=bytes:sub(13,16)
        if chunk=="VP8X" then return le(25,3)+1,le(28,3)+1
        elseif chunk=="VP8 " and bytes:sub(24,26)=="\157\1\42" then return le(27,2)%16384,le(29,2)%16384
        elseif chunk=="VP8L" and bytes:byte(21)==47 then
            local bits=le(22,4); return bits%16384+1,math.floor(bits/16384)%16384+1
        end
    elseif mime=="image/jpeg" and bytes:sub(1,3)=="\255\216\255" then
        local cursor=3
        while cursor<#bytes do
            if bytes:byte(cursor)~=255 then return nil end
            while bytes:byte(cursor)==255 do cursor=cursor+1 end
            local marker=bytes:byte(cursor); cursor=cursor+1
            if not marker or marker==217 or marker==218 then return nil end
            if marker~=216 and marker~=1 and not (marker>=208 and marker<=215) then
                local size=u16(bytes,cursor)
                if size<2 or cursor+size-1>#bytes then return nil end
                if marker>=192 and marker<=207 and marker~=196 and marker~=200 and marker~=204 then
                    if size<8 then return nil end
                    return u16(bytes,cursor+5),u16(bytes,cursor+3)
                end
                cursor=cursor+size
            end
        end
    end
end
local function bounded_read(path, limit)
    local f=io.open(path,"rb"); if not f then return nil end
    local bytes=f:read(limit+1); f:close()
    if bytes and #bytes<=limit then return bytes end
end
local function write(path, bytes)
    local f=io.open(path,"wb"); if not f then return failure("COVER_STORAGE") end
    local wrote=f:write(bytes); local flushed=f:flush(); local closed=f:close()
    if wrote and flushed and closed then return true end
    os.remove(path); return failure("COVER_STORAGE")
end
local function pid()
    local ok,ffi=pcall(require,"ffi")
    if not ok then return tostring(os.time()) end
    pcall(ffi.cdef,"int getpid(void);")
    local got,value=pcall(function() return ffi.C.getpid() end)
    return got and tostring(value) or tostring(os.time())
end
-- Decoding is memory-heavy: one decode at a time across all cover workers,
-- downloads stay parallel. A stale lock (crashed worker) expires after 30 s.
local function with_decode_lock(root,fn)
    local fs=filesystem()
    local lock=root.."/.decode.lock"
    local socket_ok,socket=pcall(require,"socket")
    local started=os.time()
    while not fs.mkdir(lock) do
        local attr=fs.attributes(lock)
        if attr and os.time()-(attr.modification or os.time())>30 then fs.rmdir(lock) end
        if os.time()-started>60 then return failure("COVER_BUSY") end
        if socket_ok then socket.sleep(0.05) end
    end
    local ok,a,b=pcall(fn)
    fs.rmdir(lock)
    if not ok then error(a) end
    return a,b
end
local function native_render(source,target,max_width,max_height)
    local image, scaled
    local ok=pcall(function()
        local render=require("ui/renderimage")
        image=assert(render:renderImageFile(source,false,nil,nil))
        local w,h=image:getWidth(),image:getHeight()
        assert(integer(w,1,SIDE_LIMIT) and integer(h,1,SIDE_LIMIT) and w*h<=PIXEL_LIMIT)
        local ratio=math.min(1,max_width/w,max_height/h)
        local tw,th=math.max(1,math.floor(w*ratio)),math.max(1,math.floor(h*ratio))
        scaled=(tw==w and th==h) and image or assert(render:scaleBlitBuffer(image,tw,th,false))
        scaled:writePNG(target) -- writePNG raises on failure and returns nil on success.
    end)
    if scaled and scaled~=image then pcall(scaled.free,scaled) end
    if image then pcall(image.free,image) end
    if ok then return true end
    return failure("COVER_DECODE")
end
function Covers.new(opts)
    assert(type(opts.root)=="string" and #opts.root>0,"Covers root required")
    local budget=opts.max_bytes or 64*1024*1024
    assert(integer(budget,1,128*1024*1024),"Cover cache budget must be 1..128 MiB")
    return setmetatable({root=opts.root:gsub("[/\\]+$",""),http=opts.http,
        fs=opts.fs or filesystem(),render=opts.render or native_render,max_bytes=budget,
        verified={},verify_sequence=0,clock=opts.clock or os.time},Covers)
end
function Covers:_attr(path)
    return (self.fs.symlinkattributes or self.fs.attributes)(path)
end
function Covers:_mkdir(path)
    local attrs=self:_attr(path)
    if attrs then
        if attrs.mode=="directory" then return true end
        return failure("COVER_STORAGE")
    end
    local parent=path:match("^(.*)[/\\][^/\\]+$")
    if parent and parent~="" and parent~=path then local ok,e=self:_mkdir(parent); if not ok then return nil,e end end
    local ok=self.fs.mkdir(path)
    if not ok then return failure("COVER_STORAGE") end
    return true
end
function Covers:_identity(book)
    if type(book)~="table" or type(book.book_id)~="string" or #book.book_id>32 or not book.book_id:match("^%d+$") then
        return failure("COVER_METADATA")
    end
    local url=book.cover_url
    if url==nil or url=="" then return failure("COVER_MISSING") end
    if type(url)~="string" or #url>4096 or not url:match("^https://[%w%.%-]+/") or url:find("[%z\1-\32\127\\]") then
        return failure("COVER_METADATA")
    end
    return Hash(url)
end
local function signature(attr)
    if not attr then return nil end
    return table.concat({attr.mode or "",attr.dev or "",attr.ino or "",attr.size or "",
        attr.modification or "",attr.change or ""},":")
end
function Covers:_remember(key,path,meta_signature,image_signature)
    self.verify_sequence=self.verify_sequence+1
    self.verified[key]={path=path,meta=meta_signature,image=image_signature,
        time=self.clock(),sequence=self.verify_sequence}
    -- Metadata only, bounded independently from the disk thumbnail allowance.
    local count,oldest,sequence=0,nil,math.huge
    for id,item in pairs(self.verified) do
        count=count+1
        if item.sequence<sequence then oldest,sequence=id,item.sequence end
    end
    if count>256 then self.verified[oldest]=nil end
end
function Covers:_recent(key)
    local item=self.verified[key]
    local age=item and self.clock()-item.time
    if age and age>=0 and age<60 then return item end
end
-- Scheduling hint only: visible rendering checks file attributes again. Unknown
-- or expired entries are checked by the cover worker, without blocking input.
function Covers:peek(book)
    local key=self:_identity(book)
    local item=key and self:_recent(key)
    return item and item.path
end
-- Only the plugin's own cover subprocess supplies this small verification
-- receipt. Paths are reconstructed locally, never accepted from IPC data.
function Covers:verification(book)
    local key=self:_identity(book)
    local item=key and self:_recent(key)
    if item then return {key=key,meta=item.meta,image=item.image} end
end
function Covers:accept(book,receipt)
    local key=self:_identity(book)
    if not key or type(receipt)~="table" or receipt.key~=key
        or type(receipt.meta)~="string" or #receipt.meta>1024
        or type(receipt.image)~="string" or #receipt.image>1024 then return nil end
    local path=self.root.."/"..key..".png"
    self:_remember(key,path,receipt.meta,receipt.image)
    return path
end
function Covers:_cached(key,fast)
    local prefix=self.root.."/"..key
    local previous=fast and self:_recent(key)
    -- A cold UI lookup must not read/hash image data. The scheduler will verify
    -- it in a child and return a receipt, including when the disk cache is warm.
    if fast and not previous then self.verified[key]=nil; return nil end
    local meta_attr, image_attr=self:_attr(prefix..".json"),self:_attr(prefix..".png")
    if previous and previous.meta==signature(meta_attr) and previous.image==signature(image_attr) then return previous.path end
    self.verified[key]=nil
    if fast then return nil end
    if not meta_attr and not image_attr then return nil end
    if not meta_attr or not image_attr or meta_attr.mode~="file" or image_attr.mode~="file"
        or meta_attr.size>2048 or image_attr.size>THUMB_LIMIT then return failure("COVER_CACHE_CORRUPT") end
    local raw=bounded_read(prefix..".json",2048)
    local ok,meta=pcall(Codec.decode,raw)
    if not ok or type(meta)~="table" or meta.version~=1 or meta.key~=key or not integer(meta.bytes,1,THUMB_LIMIT)
        or not integer(meta.width,1,WIDTH) or not integer(meta.height,1,HEIGHT)
        or type(meta.digest)~="string" or #meta.digest~=64 or not meta.digest:match("^%x+$")
        or not integer(meta.fetched_at,0,9007199254740991) then return failure("COVER_CACHE_CORRUPT") end
    local image=bounded_read(prefix..".png",THUMB_LIMIT)
    if not image or #image~=meta.bytes or Hash(image)~=meta.digest then return failure("COVER_CACHE_CORRUPT") end
    local w,h=dimensions(image,"image/png")
    if w~=meta.width or h~=meta.height then return failure("COVER_CACHE_CORRUPT") end
    self:_remember(key,prefix..".png",signature(meta_attr),signature(image_attr))
    return prefix..".png"
end
function Covers:cached(book,fast)
    local key,e=self:_identity(book); if not key then return nil,e end
    local ok,path,err=pcall(self._cached,self,key,fast)
    if not ok then self.verified[key]=nil; return failure("COVER_CACHE_CORRUPT") end
    return path,err
end
-- Only these exact, cache-owned names may be removed. Unrelated files count
-- towards the budget but are preserved. Unexpected directories fail closed.
local function owned(name)
    local key,suffix=name:match("^(%x+)%.(.+)$")
    if not key or #key~=64 then return nil end
    if suffix=="png" or suffix=="json" or suffix=="source.part" or suffix=="png.part" or suffix=="json.part" then return key end
end
function Covers:_room(required,protect,replacing)
    local total,groups=0,{}
    for name in self.fs.dir(self.root) do
        if name~="." and name~=".." then
            local path=self.root.."/"..name; local attr=self:_attr(path)
            -- The lock is ours; another worker may finish a temporary file
            -- between dir() and stat(). Neither is committed cache data.
            local skip=name==".decode.lock" and attr and attr.mode=="directory"
                or not attr and name:match("%.part$")
            if not skip then
                if not attr or attr.mode~="file" then return failure("COVER_CACHE_LAYOUT") end
                local key=not name:match("%.part$") and owned(name) or nil
                if not name:match("%.part$") then total=total+attr.size end
                if key then
                    local group=groups[key] or {bytes=0,time=math.huge,paths={}}
                    groups[key]=group
                    group.bytes=group.bytes+attr.size
                    group.time=math.min(group.time,attr.modification or 0)
                    group.paths[#group.paths+1]=path
                end
            end
        end
    end
    total=total-((groups[replacing] or {}).bytes or 0)+required
    local victims={}
    for key,group in pairs(groups) do if not protect[key] then victims[#victims+1]=group end end
    table.sort(victims,function(a,b) return a.time<b.time end)
    for _,group in ipairs(victims) do
        if total<=self.max_bytes then break end
        for _,path in ipairs(group.paths) do if not os.remove(path) then return failure("COVER_STORAGE") end end
        total=total-group.bytes
    end
    if total>self.max_bytes then return failure("COVER_CACHE_FULL") end
    return true
end
function Covers:_fetch(book,key,protect)
    if not self.http or type(self.http.fetchAsset)~="function" then return failure("COVER_TRANSPORT") end
    local response,e=self.http:fetchAsset(book.cover_url,{max_bytes=SOURCE_LIMIT,allow_webp=true})
    if not response then return nil,e or {code="COVER_FETCH_FAILED"} end
    local bytes=type(response)=="table" and response.body
    if type(bytes)~="string" or #bytes==0 or #bytes>SOURCE_LIMIT then return failure("COVER_TOO_LARGE") end
    local w,h=dimensions(bytes,response.mime)
    if not w or not h then return failure("COVER_FORMAT") end
    if w<1 or h<1 or w>SIDE_LIMIT or h>SIDE_LIMIT or w*h>PIXEL_LIMIT then return failure("COVER_TOO_LARGE") end
    local ok,err=self:_mkdir(self.root); if not ok then return nil,err end
    local prefix=self.root.."/"..key
    local tag="."..pid()
    local source,target,metadata=prefix..tag..".source.part",prefix..tag..".png.part",prefix..tag..".json.part"
    local function cleanup() os.remove(source); os.remove(target); os.remove(metadata) end
    cleanup()
    ok,err=write(source,bytes); if not ok then cleanup(); return nil,err end
    local called,path,commit_error=pcall(with_decode_lock,self.root,function()
        if not self.render(source,target,WIDTH,HEIGHT) then return failure("COVER_DECODE") end
        local image=bounded_read(target,THUMB_LIMIT)
        local tw,th=dimensions(image or "","image/png")
        if not tw or tw<1 or tw>WIDTH or th<1 or th>HEIGHT then return failure("COVER_DECODE") end
        local raw=Codec.encode({version=1,key=key,bytes=#image,width=tw,height=th,digest=Hash(image),fetched_at=os.time()})
        local room,room_error=self:_room(#image+#raw,protect,key)
        if not room then return nil,room_error end
        local wrote,write_error=write(metadata,raw)
        if not wrote then return nil,write_error end
        -- Serialize eviction and the PNG/metadata pair with decode, so another
        -- cover worker cannot evict or reject a half-published pair.
        if not os.rename(target,prefix..".png") or not os.rename(metadata,prefix..".json") then return failure("COVER_STORAGE") end
        self:_remember(key,prefix..".png",signature(self:_attr(prefix..".json")),signature(self:_attr(prefix..".png")))
        return prefix..".png"
    end)
    cleanup()
    if not called then return failure("COVER_DECODE") end
    return path,commit_error
end
function Covers:fetch(books)
    if type(books)~="table" or #books>6 then return failure("COVER_BATCH_LIMIT") end
    for index in pairs(books) do if not integer(index,1,#books) then return failure("COVER_BATCH_LIMIT") end end
    local result={fetched=0,cached=0,missing=0,failed=0,paths={},errors={}}
    local protect={}
    for _,book in ipairs(books) do local key=self:_identity(book); if key then protect[key]=true end end
    for _,book in ipairs(books) do
        local key,e=self:_identity(book)
        if not key and e.code=="COVER_MISSING" then result.missing=result.missing+1
        else
            local path,cache_error
            if key then path,cache_error=self:cached(book) end
            local hit=path~=nil
            if key and not path then
                -- A corrupt or half-committed pair is purged before refetching.
                if cache_error and cache_error.code=="COVER_CACHE_CORRUPT" then
                    os.remove(self.root.."/"..key..".png"); os.remove(self.root.."/"..key..".json")
                end
                local called,value,err=pcall(self._fetch,self,book,key,protect)
                if called then path,e=value,err else path,e=nil,{code="COVER_FETCH_FAILED"} end
            end
            if path then
                result[hit and "cached" or "fetched"]=result[hit and "cached" or "fetched"]+1
                result.paths[book.book_id]=path
            else
                result.failed=result.failed+1
                local code=type(e)=="table" and e.code or "COVER_FETCH_FAILED"
                if type(code)~="string" or #code>64 or not code:match("^[A-Z_]+$") then code="COVER_FETCH_FAILED" end
                result.errors[#result.errors+1]={book_id=type(book)=="table" and book.book_id or "",code=code}
            end
        end
    end
    return result
end
return Covers
