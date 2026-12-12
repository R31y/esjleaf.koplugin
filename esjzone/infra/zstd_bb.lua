-- Hardened ZSTD + BlitBuffer codec for device-native cover thumbnails.
-- Enforces canonical unrotated tight owned BlitBuffers on compress/decompress,
-- validates geometry & ZSTD frame content size BEFORE allocation, and guards
-- every C allocation with ffi.gc until ownership transfers cleanly.
local ZstdBB = {}

local MAX_SIDE = 2048
local MAX_BYTES = 4 * 1024 * 1024

local ok_ffi, ffi = pcall(require, "ffi")
local ok_bb, Blitbuffer = pcall(require, "ffi/blitbuffer")
local zst, C, DCtx
local CONTENTSIZE_UNKNOWN, CONTENTSIZE_ERROR

if ok_ffi and ffi and ok_bb and Blitbuffer then
    pcall(require, "ffi/posix_h")
    pcall(require, "ffi/zstd_h")
    C = ffi.C
    local loaded
    if type(ffi.loadlib) == "function" then
        local ok, handle = pcall(ffi.loadlib, "zstd", "1")
        if ok and handle then loaded = handle end
    end
    if loaded then
        zst = loaded
        CONTENTSIZE_UNKNOWN = ffi.cast("unsigned long long", -1)
        CONTENTSIZE_ERROR = ffi.cast("unsigned long long", -2)
    end
end

local function fail(code, message)
    return nil, {code = code, message = message, retryable = false}
end

local function integer(n, minimum, maximum)
    return type(n) == "number" and n == n and n % 1 == 0 and n >= minimum and n <= maximum
end

local ALLOWED_BPP = ok_bb and Blitbuffer and {
    [Blitbuffer.TYPE_BB8] = 1,
    [Blitbuffer.TYPE_BBRGB24] = 3,
    [Blitbuffer.TYPE_BBRGB32] = 4,
} or {}

function ZstdBB.available()
    return zst ~= nil and ok_bb and Blitbuffer ~= nil
end

-- Flatten any BlitBuffer (including rotated/viewport sources) onto a white
-- background into a canonical, unrotated, tight, owned 8-bit grayscale BB8.
-- opts.premultiplied: the source alpha is premultiplied (MuPDF output); otherwise straight (libwebp).
-- opts.max_side: a larger bound for decoded sources (stored thumbnails stay within MAX_SIDE).
function ZstdBB.flattenToBB8(source, opts)
    if not ok_bb or not Blitbuffer then return fail("BLITBUFFER_UNAVAILABLE", "Blitbuffer unavailable") end
    if not source or type(source.getWidth) ~= "function" then return fail("INVALID_BB", "Invalid BlitBuffer") end
    local w, h = source:getWidth(), source:getHeight()
    local max_side = opts and opts.max_side or MAX_SIDE
    if not integer(w, 1, max_side) or not integer(h, 1, max_side) then
        return fail("INVALID_BB", "BlitBuffer dimensions out of bounds")
    end
    local dest = Blitbuffer.new(w, h, Blitbuffer.TYPE_BB8)
    dest:fill(Blitbuffer.COLOR_WHITE)
    local src_type = source:getType()
    if src_type == Blitbuffer.TYPE_BB8A or src_type == Blitbuffer.TYPE_BBRGB32 then
        if opts and opts.premultiplied then
            dest:pmulalphablitFrom(source, 0, 0, 0, 0, w, h)
        else
            dest:alphablitFrom(source, 0, 0, 0, 0, w, h)
        end
    else
        dest:blitFrom(source, 0, 0, 0, 0, w, h)
    end
    return dest
end

-- Verify that bb is canonical: unrotated, owned (not a viewport slice), and tight
-- (stride == w * bpp, pixel_stride == w, physical w/h == logical w/h).
local function validate_canonical_bb(bb)
    if not bb or type(bb.getType) ~= "function" then return fail("INVALID_BB", "Invalid BlitBuffer") end
    local bb_type = bb:getType()
    local bpp = ALLOWED_BPP[bb_type]
    if not bpp then return fail("UNSUPPORTED_BB_TYPE", "BlitBuffer type not allowed in cover cache") end
    if type(bb.getRotation) ~= "function" or bb:getRotation() ~= 0 then
        return fail("NONCANONICAL_BB", "Rotated BlitBuffer must be flattened/copied before compression")
    end
    if type(bb.getInverse) ~= "function" or bb:getInverse() ~= 0 then
        return fail("NONCANONICAL_BB", "Inverted BlitBuffer must be normalized before compression")
    end
    if type(bb.getAllocated) ~= "function" or bb:getAllocated() ~= 1 then
        return fail("NONCANONICAL_BB", "Viewport or unowned BlitBuffer cannot be compressed directly")
    end
    local w, h = bb:getWidth(), bb:getHeight()
    if not integer(w, 1, MAX_SIDE) or not integer(h, 1, MAX_SIDE) then
        return fail("INVALID_BB", "Invalid BlitBuffer dimensions")
    end
    local phys_w, phys_h = tonumber(bb.w), tonumber(bb.h)
    local stride, pixel_stride = tonumber(bb.stride), tonumber(bb.pixel_stride)
    if phys_w ~= w or phys_h ~= h or stride ~= w * bpp or pixel_stride ~= w then
        return fail("NONCANONICAL_BB", "Non-tight or viewport BlitBuffer rejected")
    end
    local raw_size = stride * h
    if raw_size < 1 or raw_size > MAX_BYTES then return fail("BB_TOO_LARGE", "BlitBuffer exceeds byte budget") end
    return {w = w, h = h, bb_type = bb_type, stride = stride, raw_size = raw_size}
end

-- Compress a canonical BlitBuffer into a calloc-owned buffer (suitable for SQ3.blob
-- which frees the supplied pointer immediately on bind, or manual ZstdBB.freeBuffer).
function ZstdBB.compress(bb, level)
    if not ZstdBB.available() then return fail("ZSTD_UNAVAILABLE", "Native zstd/BlitBuffer unavailable") end
    local clevel = level == nil and tonumber(zst.ZSTD_CLEVEL_DEFAULT) or level
    if not integer(clevel, 1, 22) then
        return fail("INVALID_LEVEL", "ZSTD compression level must be an integer in 1..22")
    end
    local geom, ge = validate_canonical_bb(bb)
    if not geom then return nil, ge end

    local bound = tonumber(zst.ZSTD_compressBound(geom.raw_size))
    if not bound or bound < 1 or bound > MAX_BYTES * 2 then
        return fail("ZSTD_COMPRESS_FAILED", "Invalid compress bound")
    end
    local cbuff = C.calloc(bound, 1)
    if cbuff == nil then return fail("OOM", "Failed to allocate ZSTD compression buffer") end
    -- Guard allocation across any Lua/FFI error until explicit ownership transfer.
    ffi.gc(cbuff, C.free)

    local ok_call, clen = pcall(zst.ZSTD_compress, cbuff, bound, bb.data, geom.raw_size, clevel)
    if not ok_call or zst.ZSTD_isError(clen) ~= 0 then
        local msg = ok_call and ffi.string(zst.ZSTD_getErrorName(clen)) or tostring(clen)
        ffi.gc(cbuff, nil)
        C.free(cbuff)
        return fail("ZSTD_COMPRESS_FAILED", msg)
    end
    local clen_num = tonumber(clen)
    if not clen_num or clen_num < 1 or clen_num > MAX_BYTES then
        ffi.gc(cbuff, nil)
        C.free(cbuff)
        return fail("BB_TOO_LARGE", "Compressed cover exceeds byte budget")
    end
    -- Allocate result table while cbuff is still GC-guarded; detach as the final step before return.
    local result = {
        w = geom.w,
        h = geom.h,
        bb_type = geom.bb_type,
        stride = geom.stride,
        decoded_bytes = geom.raw_size,
        ptr = cbuff,
        len = clen_num,
    }
    ffi.gc(cbuff, nil)
    return result
end

function ZstdBB.freeBuffer(ptr)
    if ptr ~= nil and C then C.free(ptr) end
end

-- Convenience wrapper returning compressed data as an immutable Lua string (safe under exceptions).
function ZstdBB.compressToString(bb, level)
    local res, e = ZstdBB.compress(bb, level)
    if not res then return nil, e end
    local ptr = res.ptr
    ffi.gc(ptr, C.free)
    local ok_str, bytes = pcall(ffi.string, ptr, res.len)
    ffi.gc(ptr, nil)
    C.free(ptr)
    res.ptr = nil
    if not ok_str then return fail("OOM", tostring(bytes)) end
    res.bytes = bytes
    return res
end

local function get_dctx()
    if DCtx == nil then
        DCtx = ffi.gc(zst.ZSTD_createDCtx(), zst.ZSTD_freeDCtx)
        if DCtx == nil then return nil end
    else
        local rc = zst.ZSTD_DCtx_reset(DCtx, zst.ZSTD_reset_session_only)
        if zst.ZSTD_isError(rc) ~= 0 then return nil end
    end
    return DCtx
end

-- Decompress a borrowed pointer/length (or Lua string) into a newly owned tight BlitBuffer.
-- Validates geometry (requiring tight stride == w * bpp) and ZSTD frame content size BEFORE allocation.
function ZstdBB.decompress(meta, data, data_len)
    if not ZstdBB.available() then return fail("ZSTD_UNAVAILABLE", "Native zstd/BlitBuffer unavailable") end
    if type(meta) ~= "table" then return fail("INVALID_META", "Cover metadata required") end
    local w, h, bb_type, stride = meta.w, meta.h, meta.bb_type, meta.stride
    local bpp = ALLOWED_BPP[bb_type]
    if not bpp then return fail("UNSUPPORTED_BB_TYPE", "Unsupported cached BlitBuffer type") end
    if not integer(w, 1, MAX_SIDE) or not integer(h, 1, MAX_SIDE) or stride ~= w * bpp then
        return fail("INVALID_META", "Invalid or non-tight cached cover geometry")
    end
    local expected = stride * h
    if expected < 1 or expected > MAX_BYTES then return fail("BB_TOO_LARGE", "Cached cover exceeds pixel budget") end
    if meta.decoded_bytes ~= nil and meta.decoded_bytes ~= expected then
        return fail("INVALID_META", "Cached cover byte length mismatch")
    end

    local ptr, len
    if type(data) == "string" then
        ptr, len = data, #data
    else
        ptr, len = data, data_len
    end
    if ptr == nil or not integer(len, 1, MAX_BYTES) then
        return fail("INVALID_BLOB", "Compressed cover blob invalid or oversized")
    end

    local frame_size = zst.ZSTD_getFrameContentSize(ptr, len)
    if frame_size == CONTENTSIZE_UNKNOWN or frame_size == CONTENTSIZE_ERROR
        or frame_size ~= ffi.cast("unsigned long long", expected) then
        return fail("ZSTD_CORRUPT", "ZSTD frame content size mismatch or unknown")
    end

    local dctx = get_dctx()
    if dctx == nil then return fail("OOM", "Failed to initialize ZSTD decompression context") end

    local buff = C.calloc(expected, 1)
    if buff == nil then return fail("OOM", "Failed to allocate BlitBuffer pixel memory") end
    ffi.gc(buff, C.free)

    local ok_dec, ulen = pcall(zst.ZSTD_decompressDCtx, dctx, buff, expected, ptr, len)
    if not ok_dec or zst.ZSTD_isError(ulen) ~= 0 or tonumber(ulen) ~= expected then
        local msg = not ok_dec and tostring(ulen)
            or (zst.ZSTD_isError(ulen) ~= 0 and ffi.string(zst.ZSTD_getErrorName(ulen)) or "decoded length mismatch")
        ffi.gc(buff, nil)
        C.free(buff)
        return fail("ZSTD_CORRUPT", msg)
    end

    local ok_new, bb = pcall(Blitbuffer.new, w, h, bb_type, buff, stride, w)
    if not ok_new or not bb then
        ffi.gc(buff, nil)
        C.free(buff)
        return fail("INVALID_BB", "Failed to wrap decompressed BlitBuffer")
    end
    -- Hand ownership to BlitBuffer first (non-allocating flag bit), then immediately detach temporary guard.
    bb:setAllocated(1)
    ffi.gc(buff, nil)
    return bb
end

return ZstdBB
