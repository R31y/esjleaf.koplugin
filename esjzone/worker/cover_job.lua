-- One cover fetch as the resident worker runs it (op "fetch_cover"): resolve the URL from the
-- detail page when unknown, download the image, encode it (CoverCodec) and stage the
-- compressed bytes. `http` provides request{} and fetchAsset(); `stage(bytes)` writes the staged
-- file and returns its path; `pacing` ({retry_until}) is shared by all cover jobs of the worker, so
-- an HTTP 429 from the site holds every anonymous detail lookup until its Retry-After passes.
-- `lookup_http`, when given, reads the detail page with the signed-in session: ESJ Zone serves
-- book details only to signed-in readers, and shelves (favorites, history) carry no cover URLs.
-- The image itself is always fetched anonymously through `http`.
-- Returns a small receipt for Covers:commit().
local CoverCodec = require("esjzone.infra.cover_codec")
local Hash = require("esjzone.infra.hash")

local CoverJob = {}

function CoverJob.run(http, payload, stage, pacing, now, lookup_http)
    pacing, now = pacing or {}, now or os.time
    local url = payload.url
    if url == nil then
        if (pacing.retry_until or 0) > now() then
            return nil, {code = "RATE_LIMITED", message = "RATE_LIMITED", retryable = true,
                retry_after = pacing.retry_until - now(), cover_retry_until = pacing.retry_until}
        end
        local Routes = require("esjzone.adapters.esj.routes")
        local Pages = require("esjzone.adapters.esj.parsers.pages")
        local path = Routes.detail(tostring(payload.book_id or ""))
        if not path then return nil, {code = "COVER_METADATA", message = "COVER_METADATA", retryable = false} end
        local res, err = (lookup_http or http):request{path = path, method = "GET", anonymous = lookup_http == nil}
        if not res then
            if type(err) == "table" and err.code == "RATE_LIMITED" then
                pacing.retry_until = math.max(pacing.retry_until or 0, now() + math.max(1, tonumber(err.retry_after) or 60))
                -- Absolute deadline for the parent bus, which keeps it across worker replacement.
                err.cover_retry_until = pacing.retry_until
            end
            return nil, err
        end
        if res.status ~= 200 then return nil, {code = "COVER_FETCH_FAILED", message = "detail " .. tostring(res.status), retryable = true} end
        local detail, pe = Pages.detail(res.body or "", tostring(payload.book_id))
        if not detail then
            if require("esjzone.adapters.esj.parsers.html").signedOut(res.body) then
                return nil, {code = "AUTH_REQUIRED", message = "AUTH_REQUIRED", retryable = false}
            end
            return nil, pe
        end
        url = type(detail.cover_url) == "string" and detail.cover_url or ""
        if url == "" then return {book_id = payload.book_id, cover_url = "", missing = true} end
    end
    local cover_key, ke = CoverCodec.key(url)
    if not cover_key then return nil, ke end
    local asset, err = http:fetchAsset(url, {max_bytes = 16 * 1024 * 1024, allow_webp = true})
    -- KOReader has no AVIF decoder; Bilibili's hdslb.com CDN serves WebP for the same path @-transform.
    if not asset and type(err) == "table" and err.code == "INVALID_ASSET"
        and url:match("^https://[%w%.%-]*%.hdslb%.com/[^%?#@]+@[^/%?#]+%.avif$") then
        local webp_url = url:gsub("%.avif$", ".webp")
        local alt, aerr = http:fetchAsset(webp_url, {max_bytes = 16 * 1024 * 1024, allow_webp = true})
        if alt then asset, err = alt, nil else err = aerr end
    end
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
