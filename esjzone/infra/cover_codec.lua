-- Cover images as stored: grayscale (BB8) thumbnails, ZSTD-compressed, at most MAX_W x MAX_H.
-- encode() decodes untrusted bytes with KOReader's native decoders (MuPDF; libwebp for WebP),
-- scales once, flattens onto white and compresses. It runs in the resident worker (no UI) or,
-- for EPUB packaging, in a forked task. decode() rebuilds a BB8 in about 0.1 ms.
local ImageProbe = require("esjzone.infra.image_probe")
local ZstdBB = require("esjzone.infra.zstd_bb")
local Hash = require("esjzone.infra.hash")

local CoverCodec = {}
CoverCodec.MAX_W, CoverCodec.MAX_H = 300, 450
CoverCodec.VARIANT = "grid"
CoverCodec.VERSION = 1

local function fail(code) return nil, {code = code, message = code, retryable = false} end

-- Stable cache key of a cover URL; nil for a missing or unacceptable URL.
function CoverCodec.key(url)
    if type(url) ~= "string" or url == "" then return nil, {code = "COVER_MISSING", message = "COVER_MISSING"} end
    if #url > 4096 or not url:match("^https://[%w%.%-]+/") or url:find("[%z\1-\32\127\\]") then
        return fail("COVER_METADATA")
    end
    return Hash.sha256(url)
end

local function fit(w, h, max_w, max_h)
    local ratio = math.min(1, max_w / w, max_h / h)
    return math.max(1, math.floor(w * ratio)), math.max(1, math.floor(h * ratio))
end

local function render(bytes, mime, tw, th)
    if mime == "image/webp" then
        local WebP = require("ffi/webp")
        local doc = WebP.fromData(bytes, #bytes)
        local ok, result = pcall(function()
            local frame = doc:getFrameImage(1, true)
            local scaled = require("ffi/mupdf").scaleBlitBuffer(frame, tw, th)
            if scaled == frame then scaled = frame:copy() end
            return scaled
        end)
        pcall(doc.close, doc)
        if not ok then error(result, 0) end
        return result
    end
    return require("ffi/mupdf").renderImage(bytes, #bytes, tw, th)
end

-- {w, h, bb_type, stride, decoded_bytes, bytes = zstd string} or nil, err.
function CoverCodec.encode(bytes, mime, opts)
    opts = opts or {}
    local w, h, code = ImageProbe.check(bytes, mime)
    if not w then return fail(code) end
    local tw, th = fit(w, h, opts.max_w or CoverCodec.MAX_W, opts.max_h or CoverCodec.MAX_H)
    local image, gray
    local ok, packed = pcall(function()
        image = render(bytes, mime, tw, th)
        gray = assert(ZstdBB.flattenToBB8(image))
        return assert(ZstdBB.compressToString(gray))
    end)
    if gray then pcall(gray.free, gray) end
    if image then pcall(image.free, image) end
    if not ok or type(packed) ~= "table" or type(packed.bytes) ~= "string" then return fail("COVER_DECODE") end
    return {w = packed.w, h = packed.h, bb_type = packed.bb_type, stride = packed.stride,
        decoded_bytes = packed.decoded_bytes, bytes = packed.bytes}
end

-- A fresh BB8 owned by the caller, or nil.
function CoverCodec.decode(meta, bytes)
    if type(meta) ~= "table" or type(bytes) ~= "string" then return nil end
    local bb = ZstdBB.decompress(meta, bytes, #bytes)
    return bb or nil
end

return CoverCodec
