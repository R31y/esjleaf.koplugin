local Epub = require("esjzone.infra.epub")
local Rendition = require("esjzone.domain.rendition")
local Reading = {}
Reading.__index = Reading
local function failure(code, message, retryable)
    return nil, {code=code, message=message, retryable=retryable or false}
end
local function key(value)
    return (tostring(value or ""):gsub("[^%w_-]", function(c) return string.format("_%02x", c:byte()) end))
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
    local a,b,c,d = s:byte(p,p+3)
    if not d then return 0 end
    return ((a * 256 + b) * 256 + c) * 256 + d
end
local function u16be(s, p) local a,b=s:byte(p,p+1); return b and a*256+b or 0 end
local function u16le(s, p) local a,b=s:byte(p,p+1); return b and a+b*256 or 0 end
local function u24le(s, p) local a,b,c=s:byte(p,p+2); return c and a+b*256+c*65536 or 0 end
local function image_dimensions(bytes, extension)
    if extension == "png" then return u32be(bytes,17),u32be(bytes,21) end
    if extension == "gif" then return u16le(bytes,7),u16le(bytes,9) end
    if extension == "webp" then
        local kind = bytes:sub(13,16)
        if kind == "VP8X" and #bytes>=30 then return u24le(bytes,25)+1,u24le(bytes,28)+1 end
        if kind == "VP8 " and bytes:sub(24,26)=="\157\1\42" then return u16le(bytes,27)%16384,u16le(bytes,29)%16384 end
        if kind == "VP8L" and bytes:byte(21)==47 and #bytes>=25 then
            local a,b,c,d=bytes:byte(22,25)
            return 1+a+(b%64)*256,1+math.floor(b/64)+c*4+(d%16)*1024
        end
    end
    if extension == "jpg" then
        local cursor = 3
        while cursor < #bytes do
            if bytes:byte(cursor)~=255 then return nil end
            while bytes:byte(cursor)==255 do cursor=cursor+1 end
            local marker=bytes:byte(cursor); cursor=cursor+1
            if not marker or marker==217 or marker==218 then return nil end
            if marker~=216 and marker~=1 and not (marker>=208 and marker<=215) then
                local length=u16be(bytes,cursor)
                if length<2 or cursor+length-1>#bytes then return nil end
                if marker>=192 and marker<=207 and marker~=196 and marker~=200 and marker~=204 then
                    return u16be(bytes,cursor+5),u16be(bytes,cursor+3)
                end
                cursor=cursor+length
            end
        end
    end
end
function Reading.new(options)
    assert(options.store and (options.data_source or options.client) and options.root, "Reading needs store, content port/client and account root")
    return setmetatable({store=options.store, data_source=options.data_source, client=options.client, root=options.root:gsub("/+$", ""),
        epub=options.epub or Epub, reader=options.reader, cover=options.cover, max_image_bytes=8*1024*1024,
        max_image_pixels=40000000}, Reading)
end
-- Chapter cache rows live in chapter_blobs_meta; the XHTML and assets stay files under the account.
function Reading:cacheRecord(book_id, chapter_key)
    local row, e = self.store:getChapterBlob(book_id, chapter_key)
    if not row then return nil, e end
    row.path = row.xhtml_path
    return row
end
function Reading:cached(book_id, chapter_key)
    local cached, e = self:cacheRecord(book_id, chapter_key)
    if e then return nil, e end
    if cached and cached.path and Epub.exists(cached.path) and cached.completeness == "complete" then
        if Epub.fileDigest(cached.path) ~= cached.content_revision then return nil end
        for _, asset in ipairs(cached.assets or {}) do
            if not Epub.exists(asset.path) or Epub.fileDigest(asset.path) ~= asset.content_revision then return nil end
        end
        return cached
    end
end
function Reading:_asset(ref)
    local image, e
    if self.data_source then
        image, e = self.data_source.content:fetchAsset(ref.url, {max_bytes=self.max_image_bytes})
    else
        if type(self.client.asset) ~= "function" then
            return failure("ASSET_UNSUPPORTED", "This chapter has illustrations; safe image transport is unavailable")
        end
        image, e = self.client:asset(ref.url, {max_bytes=self.max_image_bytes})
    end
    if not image then return nil, e end
    local bytes = type(image) == "string" and image or image.body or image.bytes
    if type(bytes) ~= "string" or #bytes == 0 or #bytes > self.max_image_bytes then
        return failure("INVALID_ASSET", "Illustration exceeds the byte budget or is empty")
    end
    local media_type, extension = image_type(bytes)
    if not media_type then return failure("INVALID_ASSET", "Illustration has an unsupported signature") end
    local width, height = image_dimensions(bytes,extension)
    if not width or not height or width <= 0 or height <= 0 then return failure("INVALID_ASSET", "Illustration dimensions cannot be validated") end
    if width*height>self.max_image_pixels or width>20000 or height>20000 then return failure("ASSET_TOO_LARGE", "Illustration exceeds the pixel budget") end
    local name = "assets/" .. Epub.digest(bytes) .. "." .. extension
    local directory = self.root .. "/content/assets"
    local made, me = Epub.mkdir(directory)
    if not made then return nil, me end
    local path = directory .. "/" .. name:match("[^/]+$")
    local wrote, we = Epub.atomicWrite(path, bytes)
    if not wrote then return nil, we end
    return {name=name, path=path, media_type=media_type, content_revision=Epub.digest(bytes),width=width,height=height}
end
function Reading:fetch(book, entry, options)
    options = options or {}
    if not options.refresh then
        -- options.verified: chapter records the caller has just verified (no second checksum pass).
        local verified = options.verified and options.verified[entry.chapter_key]
        if verified then return verified end
        local cached, ce = self:cached(book.book_id, entry.chapter_key)
        if ce then return nil, ce end
        if cached then return cached end
    end
    if options.offline then return failure("NOT_CACHED", "Chapter is not available offline") end
    if entry.kind and entry.kind ~= "chapter" then return failure("EXTERNAL_SOURCE", "Only supported chapter entries can be downloaded") end
    local fetch_opts = {password=options.password}
    local content, e
    if self.data_source then
        content, e = self.data_source.content:fetchChapter(entry, fetch_opts)
    else
        content, e = self.client:chapter(entry, fetch_opts)
    end
    if not content then return nil, e end
    if type(content.xhtml) ~= "string" or content.xhtml == "" then return failure("EMPTY_CHAPTER", "Chapter has no usable content") end
    if #content.xhtml > 4*1024*1024 then return failure("CHAPTER_TOO_LARGE", "Chapter exceeds the 4 MiB HTML budget") end
    if content.completeness and content.completeness ~= "complete" and content.completeness ~= "pending_assets" then
        return failure("INCOMPLETE_CHAPTER", "Chapter is incomplete")
    end
    local xhtml, assets = content.xhtml, {}
    for _, ref in ipairs(content.asset_refs or {}) do
        local asset, ae = self:_asset(ref)
        if not asset then return nil, ae end
        assets[#assets + 1] = asset
        -- Parser emits XML-escaped absolute URLs in image src attributes.
        xhtml = replace_plain(xhtml, Epub.escape(ref.url), asset.name)
        if ref.original_url and ref.original_url ~= ref.url then
            xhtml = replace_plain(xhtml, Epub.escape(ref.original_url), asset.name)
        end
    end
    -- A safe parser must not leave network image references in an offline EPUB.
    if xhtml:find('<img[^>]-src=["\']https?://') then return failure("INCOMPLETE_ASSETS", "Chapter still references remote illustrations") end
    local revision = Epub.digest(xhtml)
    local directory = self.root .. "/content/books/" .. key(book.book_id) .. "/" .. key(entry.chapter_key)
    local made, me = Epub.mkdir(directory)
    if not made then return nil, me end
    local path = directory .. "/" .. revision .. ".xhtml"
    local wrote, we = Epub.atomicWrite(path, xhtml)
    if not wrote then return nil, we end
    local cached = {chapter_key=entry.chapter_key, source_url=entry.source_url, title=entry.title or content.title,
        book_id=tostring(book.book_id), path=path, content_revision=revision, assets=assets, completeness="complete"}
    local row = {}
    for k, v in pairs(cached) do row[k] = v end
    row.xhtml_path = path
    local saved, se = self.store:upsertChapterBlob(row)
    if not saved then return nil, se end
    -- Marked as fetched from the website now; the stored record stays unmarked.
    local result = {}
    for k, v in pairs(cached) do result[k] = v end
    result.fresh = true
    return result
end
-- prepare() records the stale row (file gone) a rebuild at the same path replaces.
function Reading.commitOptions(_, publication)
    return {supersede = publication and publication.supersedes or nil}
end
function Reading:commit(publication)
    return self.store:commitPublication(publication, self:commitOptions(publication))
end
-- Only reuse exactly the requested chapter selection. Immutable files and
-- native sidecars retain their identity even if cover metadata changes later.
function Reading:ready(book,entries)
    local items=self.store:listPublications(book.book_id)
    for _,publication in ipairs(items or {}) do
        local matches=publication.book_id==tostring(book.book_id) and #(publication.entries or {})==#entries
        if matches then
            for i,entry in ipairs(entries) do
                if publication.entries[i].chapter_key~=entry.chapter_key then matches=false; break end
            end
        end
        if matches and Epub.exists(publication.epub_path) then return publication end
    end
end
function Reading:prepare(book, entries, options)
    options = options or {}
    if not book or not book.book_id or type(entries) ~= "table" or #entries == 0 then
        return failure("INVALID_SELECTION", "Choose at least one chapter")
    end
    local chapters, assets, seen_assets, revisions, seen_chapters = {}, {}, {}, {tostring(book.book_id), tostring(book.title)}, {}
    local fresh = {}
    for _, entry in ipairs(entries) do
        if type(entry.chapter_key) ~= "string" or entry.chapter_key == "" then return failure("INVALID_CHAPTER", "Chapter lacks stable identity") end
        if not seen_chapters[entry.chapter_key] then
            seen_chapters[entry.chapter_key] = true
            local content, e = self:fetch(book, entry, options)
            if not content then return nil, e end
            chapters[#chapters + 1] = content
            if content.fresh then fresh[entry.chapter_key] = true end
            revisions[#revisions + 1] = entry.chapter_key .. ":" .. content.content_revision .. ":" .. tostring(entry.title)
            for _, asset in ipairs(content.assets or {}) do
                if not seen_assets[asset.name] then assets[#assets + 1] = asset; seen_assets[asset.name] = true end
            end
            if options.on_chapter then options.on_chapter(entry.chapter_key, #chapters) end
        end
    end
    -- The cover may be a temporary file (exported for this package); it is released on every outcome.
    local cover_path, release_cover
    if self.cover then cover_path, release_cover = self.cover(book, options) end
    local results = {pcall(self._package, self, book, options, chapters, assets, revisions, fresh, cover_path)}
    if release_cover then pcall(release_cover) end
    if not results[1] then error(results[2], 0) end
    return unpack(results, 2, table.maxn(results))
end
function Reading:_package(book, options, chapters, assets, revisions, fresh, cover_path)
    if cover_path then revisions[#revisions + 1] = "cover:" .. Epub.fileDigest(cover_path) end
    local cover = cover_path and {path=cover_path, media_type="image/png"} or nil
    -- One-chapter files are named after the chapter so they stay distinct in KOReader's history.
    local title = #chapters == 1 and (tostring(book.title) .. " · " .. tostring(chapters[1].title or "")) or book.title
    local revision = Epub.digest(table.concat(revisions, "\n"))
    local publications, pe = self.store:listPublications(book.book_id)
    if not publications then return nil, pe end
    for _, item in ipairs(publications) do
        if item.book_id == tostring(book.book_id) and item.revision == revision and Epub.exists(item.epub_path) then
            item.fresh = fresh
            return item
        end
    end
    local directory = options.output_dir or self.root .. "/publications"
    local made, me = Epub.mkdir(directory)
    if not made then return nil, me end
    local path = directory .. "/esj-" .. key(book.book_id) .. "-" .. revision .. ".epub"
    -- A row registered for this path whose file is gone: the rebuild below replaces exactly that row.
    local supersedes
    for _, item in ipairs(publications) do
        if item.epub_path == path and not Epub.exists(path) then supersedes = Rendition.signature(item) end
    end
    local publication, e = self.epub.build{path=path, title=title, book_id=book.book_id, revision=revision,
        source_url=book.canonical_url, chapters=chapters, assets=assets, cover=cover, author=book.author}
    if publication then publication.book_title, publication.author = book.title, book.author end
    if publication then publication.fresh, publication.supersedes = fresh, supersedes end
    if not publication then
        -- Interrupted after ZIP rename but before publication index commit:
        -- preserve the valid old output and build a distinct recovery version.
        if e and e.code == "PUBLICATION_EXISTS" then
            local suffix = 1
            while Epub.exists(path .. ".recovered-" .. suffix .. ".epub") do suffix = suffix + 1 end
            publication, e = self.epub.build{path=path .. ".recovered-" .. suffix .. ".epub", title=title,
                book_id=book.book_id, revision=revision, source_url=book.canonical_url, chapters=chapters, assets=assets,
                cover=cover, author=book.author}
        end
        if not publication then return nil, e end
    end
    if not options.defer_commit then
        local saved, se = self:commit(publication)
        if not saved then return nil, se end
    end
    return publication
end
function Reading:open(publication, options)
    if not self.reader then return failure("READER_UNAVAILABLE", "Native reader is unavailable") end
    return self.reader:open(publication, options)
end
return Reading
