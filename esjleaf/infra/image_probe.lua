-- Image header sniffing for untrusted cover bytes: format and pixel size are read from the header
-- (no decoder runs) so oversized or unexpected images are refused before any C decoder sees them.
local ImageProbe = {}

ImageProbe.SOURCE_LIMIT = 16 * 1024 * 1024
-- MuPDF and libwebp decode the source raster before scaling, so this bounds the worker's transient
-- memory: 16 Mi pixels covers 3500x3500 Novelpia PNGs and 2900x4215 WebPs (~80 MiB peak working
-- memory for still WebP RGBA + BB8 before freeing) while rejecting decompression bombs.
ImageProbe.PIXEL_LIMIT = 16 * 1024 * 1024
ImageProbe.SIDE_LIMIT = 8192

local function u16(s,p) local a,b=s:byte(p,p+1); return b and a*256+b or 0 end
local function u32(s,p) local a,b,c,d=s:byte(p,p+3); return d and ((a*256+b)*256+c)*256+d or 0 end
local function dimensions(bytes, mime)
    if mime=="image/png" and bytes:sub(1,8)=="\137PNG\13\10\26\10"
        and #bytes>=33 and u32(bytes,9)==13 and bytes:sub(13,16)=="IHDR" then
        local cursor=9
        local saw_iend=false
        while cursor+11<=#bytes do
            local size=u32(bytes,cursor)
            local chunk_type=bytes:sub(cursor+4,cursor+7)
            if cursor+size+11>#bytes or chunk_type=="acTL" then return nil end
            if chunk_type=="IEND" then
                if size~=0 then return nil end
                saw_iend=true
                break
            end
            cursor=cursor+size+12
        end
        if not saw_iend then return nil end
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

ImageProbe.dimensions = dimensions

-- Width and height of an acceptable image, or nil and an error code.
function ImageProbe.check(bytes, mime)
    if type(bytes) ~= "string" or #bytes == 0 then return nil, nil, "COVER_FORMAT" end
    if #bytes > ImageProbe.SOURCE_LIMIT then return nil, nil, "COVER_TOO_LARGE" end
    local w, h = dimensions(bytes, mime)
    if not w or not h then return nil, nil, "COVER_FORMAT" end
    if w < 1 or h < 1 or w > ImageProbe.SIDE_LIMIT or h > ImageProbe.SIDE_LIMIT or w * h > ImageProbe.PIXEL_LIMIT then
        return nil, nil, "COVER_TOO_LARGE"
    end
    return w, h
end

return ImageProbe
