-- Worker-side chapter fetch for non-blocking background downloads (UX_SPEC §3.7).
-- Runs inside the resident clean-exec LuaJIT worker: reuses Client:chapter (LPEG parser,
-- password unlock, auth check) and the HTTP/1.1 Keep-Alive pool, stages XHTML and validated
-- illustrations to exclusive 0600 files, and never touches SQLite or the account directory.
local Client = require("esjzone.adapters.esj.client")
local Epub = require("esjzone.infra.epub")
local Hash = require("esjzone.infra.hash")

local M = {}
local MAX_CHAPTER_BYTES = 4 * 1024 * 1024
local MAX_IMAGE_BYTES = 8 * 1024 * 1024
local MAX_IMAGE_PIXELS = 40000000

local function failure(code, message, retryable)
    return nil, {code = code, message = message, retryable = retryable or false}
end

local function replace_plain(text, needle, value)
    local result, start = {}, 1
    while true do
        local a, b = text:find(needle, start, true)
        if not a then result[#result + 1] = text:sub(start); break end
        result[#result + 1] = text:sub(start, a - 1); result[#result + 1] = value
        start = b + 1
    end
    return table.concat(result)
end

local function image_type(bytes)
    if bytes:sub(1, 8) == "\137PNG\13\10\26\10" then return "image/png", "png" end
    if bytes:sub(1, 3) == "\255\216\255" then return "image/jpeg", "jpg" end
    if bytes:sub(1, 6) == "GIF87a" or bytes:sub(1, 6) == "GIF89a" then return "image/gif", "gif" end
    if bytes:sub(1, 4) == "RIFF" and bytes:sub(9, 12) == "WEBP" then return "image/webp", "webp" end
end

local function u32be(s, p)
    local a, b, c, d = s:byte(p, p + 3)
    if not d then return 0 end
    return ((a * 256 + b) * 256 + c) * 256 + d
end
local function u16be(s, p) local a, b = s:byte(p, p + 1); return b and a * 256 + b or 0 end
local function u16le(s, p) local a, b = s:byte(p, p + 1); return b and a + b * 256 or 0 end
local function u24le(s, p) local a, b, c = s:byte(p, p + 2); return c and a + b * 256 + c * 65536 or 0 end

local function image_dimensions(bytes, extension)
    if extension == "png" then return u32be(bytes, 17), u32be(bytes, 21) end
    if extension == "gif" then return u16le(bytes, 7), u16le(bytes, 9) end
    if extension == "webp" then
        local kind = bytes:sub(13, 16)
        if kind == "VP8X" and #bytes >= 30 then return u24le(bytes, 25) + 1, u24le(bytes, 28) + 1 end
        if kind == "VP8 " and bytes:sub(24, 26) == "\157\1\42" then return u16le(bytes, 27) % 16384, u16le(bytes, 29) % 16384 end
        if kind == "VP8L" and bytes:byte(21) == 47 and #bytes >= 25 then
            local a, b, c, d = bytes:byte(22, 25)
            return 1 + a + (b % 64) * 256, 1 + math.floor(b / 64) + c * 4 + (d % 16) * 1024
        end
    end
    if extension == "jpg" then
        local cursor = 3
        while cursor < #bytes do
            if bytes:byte(cursor) ~= 255 then return nil end
            while bytes:byte(cursor) == 255 do cursor = cursor + 1 end
            local marker = bytes:byte(cursor); cursor = cursor + 1
            if not marker or marker == 217 or marker == 218 then return nil end
            if marker ~= 216 and marker ~= 1 and not (marker >= 208 and marker <= 215) then
                local length = u16be(bytes, cursor)
                if length < 2 or cursor + length - 1 > #bytes then return nil end
                if marker >= 192 and marker <= 207 and marker ~= 196 and marker ~= 200 and marker ~= 204 then
                    return u16be(bytes, cursor + 5), u16be(bytes, cursor + 3)
                end
                cursor = cursor + length
            end
        end
    end
end

local function cleanup(paths)
    for _, p in ipairs(paths) do pcall(os.remove, p) end
end

function M.run(auth_http, anon_http, payload, write_staged)
    local entry = payload and payload.entry
    if type(entry) ~= "table" or type(entry.chapter_key) ~= "string" or entry.chapter_key == "" then
        return failure("INVALID_CHAPTER", "Chapter lacks stable identity")
    end
    if entry.kind and entry.kind ~= "chapter" then
        return failure("EXTERNAL_SOURCE", "Only supported chapter entries can be downloaded")
    end
    local client = Client.new{http = auth_http, capabilities = payload.capabilities}
    if type(payload.capabilities) == "table" then
        for k, v in pairs(payload.capabilities) do client.capabilities[k] = v end
    end
    local content, err = client:chapter(entry, {password = payload.password})
    if not content then return nil, err end
    if type(content.xhtml) ~= "string" or content.xhtml == "" then
        return failure("EMPTY_CHAPTER", "Chapter has no usable content")
    end
    if #content.xhtml > MAX_CHAPTER_BYTES then
        return failure("CHAPTER_TOO_LARGE", "Chapter exceeds the 4 MiB HTML budget")
    end
    if content.completeness and content.completeness ~= "complete" and content.completeness ~= "pending_assets" then
        return failure("INCOMPLETE_CHAPTER", "Chapter is incomplete")
    end
    local xhtml = content.xhtml
    local assets, staged_paths = {}, {}
    local seen_urls = {}
    for _, ref in ipairs(content.asset_refs or {}) do
        local url = ref and ref.url
        if type(url) == "string" and url ~= "" then
            local rec = seen_urls[url]
            if not rec then
                local image, ae = anon_http:fetchAsset(url, {max_bytes = MAX_IMAGE_BYTES})
                if not image then cleanup(staged_paths); return nil, ae end
                local bytes = type(image) == "string" and image or image.body or image.bytes
                if type(bytes) ~= "string" or #bytes == 0 or #bytes > MAX_IMAGE_BYTES then
                    cleanup(staged_paths); return failure("INVALID_ASSET", "Illustration exceeds the byte budget or is empty")
                end
                local media_type, ext = image_type(bytes)
                if not media_type then
                    cleanup(staged_paths); return failure("INVALID_ASSET", "Illustration has an unsupported signature")
                end
                local w, h = image_dimensions(bytes, ext)
                if not w or not h or w <= 0 or h <= 0 then
                    cleanup(staged_paths); return failure("INVALID_ASSET", "Illustration dimensions cannot be validated")
                end
                if w * h > MAX_IMAGE_PIXELS or w > 20000 or h > 20000 then
                    cleanup(staged_paths); return failure("ASSET_TOO_LARGE", "Illustration exceeds the pixel budget")
                end
                local digest = Epub.digest(bytes)
                local staged, se = write_staged(bytes)
                if not staged then cleanup(staged_paths); return nil, se end
                staged_paths[#staged_paths + 1] = staged
                rec = {
                    name = "assets/" .. digest .. "." .. ext,
                    staged_path = staged,
                    sha256 = Hash.sha256(bytes),
                    media_type = media_type,
                    content_revision = digest,
                    width = w,
                    height = h,
                    bytes = #bytes,
                }
                seen_urls[url] = rec
                assets[#assets + 1] = rec
            end
            xhtml = replace_plain(xhtml, Epub.escape(url), rec.name)
            if ref.original_url and ref.original_url ~= url then
                xhtml = replace_plain(xhtml, Epub.escape(ref.original_url), rec.name)
            end
        end
    end
    if xhtml:find('<img[^>]-src=["\']https?://') then
        cleanup(staged_paths)
        return failure("INCOMPLETE_ASSETS", "Chapter still references remote illustrations")
    end
    local xhtml_path, xe = write_staged(xhtml)
    if not xhtml_path then cleanup(staged_paths); return nil, xe end
    staged_paths[#staged_paths + 1] = xhtml_path
    return {
        chapter_key = entry.chapter_key,
        source_url = entry.source_url,
        title = entry.title or content.title,
        content_revision = Epub.digest(xhtml),
        xhtml_path = xhtml_path,
        xhtml_sha256 = Hash.sha256(xhtml),
        bytes = #xhtml,
        assets = assets,
        staged_paths = staged_paths,
        cookies = auth_http.jar:snapshot(),
    }
end

return M
