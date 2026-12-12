-- One cover fetch as the resident worker runs it (op "fetch_cover"): resolve the URL from the
-- public detail page when unknown, download the image, encode it (CoverCodec) and stage the
-- compressed bytes. `http` provides request{} and fetchAsset(); `stage(bytes)` writes the staged
-- file and returns its path. Returns a small receipt for Covers:commit().
local CoverCodec = require("esjzone.infra.cover_codec")
local Hash = require("esjzone.infra.hash")

local CoverJob = {}

function CoverJob.run(http, payload, stage)
    local url = payload.url
    if url == nil then
        local Routes = require("esjzone.adapters.esj.routes")
        local Pages = require("esjzone.adapters.esj.parsers.pages")
        local path = Routes.detail(tostring(payload.book_id or ""))
        if not path then return nil, {code = "COVER_METADATA", message = "COVER_METADATA", retryable = false} end
        local res, err = http:request{path = path, method = "GET", anonymous = true}
        if not res then return nil, err end
        if res.status ~= 200 then return nil, {code = "COVER_FETCH_FAILED", message = "detail " .. tostring(res.status), retryable = true} end
        local detail, pe = Pages.detail(res.body or "", tostring(payload.book_id))
        if not detail then return nil, pe end
        url = type(detail.cover_url) == "string" and detail.cover_url or ""
        if url == "" then return {book_id = payload.book_id, cover_url = "", missing = true} end
    end
    local cover_key, ke = CoverCodec.key(url)
    if not cover_key then return nil, ke end
    local asset, err = http:fetchAsset(url, {max_bytes = 16 * 1024 * 1024, allow_webp = true})
    if not asset then return nil, err end
    local encoded, ee = CoverCodec.encode(asset.body, asset.mime, {max_w = payload.max_w, max_h = payload.max_h})
    asset = nil -- luacheck: ignore 311 (release the source bytes before staging)
    if not encoded then return nil, ee end
    local staged, se = stage(encoded.bytes)
    if not staged then return nil, se end
    return {
        book_id = payload.book_id, cover_url = url, cover_key = cover_key,
        variant = payload.variant or CoverCodec.VARIANT,
        w = encoded.w, h = encoded.h, bb_type = encoded.bb_type, stride = encoded.stride,
        decoded_bytes = encoded.decoded_bytes, zstd_bytes = #encoded.bytes,
        sha256 = Hash.sha256(encoded.bytes), path = staged,
    }
end

return CoverJob
