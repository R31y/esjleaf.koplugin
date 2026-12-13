-- Deterministic EPUB 3 writer. ZIP entries are streamed and stored (no shell tools).
local Zlib = require("esjzone.infra.zlib_stream")
local Epub = {}
local floor, char = math.floor, string.char
function Epub.digest(bytes)
    return string.format("%08x-%x", Zlib.crc32(0, bytes), #bytes)
end
-- Decode exact byte size from an Epub.digest / Epub.fileDigest string (hexadecimal length suffix).
function Epub.digestSize(revision)
    if type(revision) ~= "string" then return nil end
    local hex = revision:match("^%x%x%x%x%x%x%x%x%-(%x+)$")
    return hex and tonumber(hex, 16) or nil
end
function Epub.fileDigest(path)
    local file = io.open(path, "rb")
    if not file then return nil end
    local crc, size = 0, 0
    while true do
        local bytes = file:read(65536)
        if not bytes then break end
        crc, size = Zlib.crc32(crc, bytes), size + #bytes
    end
    file:close()
    return string.format("%08x-%x", crc, size)
end
local function u16(n) return char(n % 256, floor(n / 256) % 256) end
local function u32(n) return u16(n % 65536) .. u16(floor(n / 65536)) end
local function err(code, message) return nil, {code=code, message=message, retryable=false} end
local function xml(s)
    return tostring(s or ""):gsub("[\1-\8\11\12\14-\31]", ""):gsub("&", "&amp;")
        :gsub("<", "&lt;"):gsub(">", "&gt;"):gsub('"', "&quot;"):gsub("'", "&apos;")
end
Epub.escape = xml
local function exists(path)
    local f = io.open(path, "rb")
    if f then f:close(); return true end
    return false
end
Epub.exists = exists
function Epub.mkdir(path)
    local loaded, lfs = pcall(require, "libs/libkoreader-lfs")
    if not loaded then loaded, lfs = pcall(require, "lfs") end
    if not loaded then return err("FILESYSTEM_UNAVAILABLE", "LuaFileSystem is required") end
    path = path:gsub("\\", "/"):gsub("/+$", "")
    if lfs.attributes(path, "mode") == "directory" then return true end
    local parent = path:match("^(.*)/[^/]+$")
    if parent and parent ~= "" and not parent:match("^%a:$") then
        local ok, e = Epub.mkdir(parent)
        if not ok then return nil, e end
    end
    local made = lfs.mkdir(path)
    if not made and lfs.attributes(path, "mode") ~= "directory" then
        return err("DISK_FULL", "Cannot create content directory")
    end
    return true
end
local atomic_seq = 0
local function current_pid()
    local ok_ipc, PosixIpc = pcall(require, "esjzone.worker.posix_ipc")
    if ok_ipc and type(PosixIpc.getpid) == "function" then return PosixIpc.getpid() end
    return 0
end
function Epub.atomicWrite(path, bytes)
    atomic_seq = atomic_seq + 1
    local tmp = string.format("%s.tmp.%d.%d", path, current_pid(), atomic_seq)
    local f = io.open(tmp, "wb")
    if not f then return err("DISK_FULL", "Cannot create content file") end
    local wrote = f:write(bytes)
    local closed = f:close()
    if not wrote or not closed then os.remove(tmp); return err("DISK_FULL", "Cannot write content file") end
    -- Versioned content files are never replaced.
    if exists(path) then
        os.remove(tmp)
        if Epub.fileDigest(path) ~= Epub.digest(bytes) then return err("CACHE_CORRUPT", "Existing content checksum does not match") end
        return true
    end
    if not os.rename(tmp, path) then
        os.remove(tmp)
        -- A concurrent writer may have committed identical immutable content first.
        if exists(path) and Epub.fileDigest(path) == Epub.digest(bytes) then return true end
        return err("DISK_FULL", "Cannot commit content file")
    end
    return true
end

-- Remove atomicWrite temp files (`<name>.tmp.<pid>.<seq>`) left by processes that no longer exist
-- (KOReader kills cancelled subprocesses without cleanup). Only regular files, never symlinks,
-- never our own PID or an unknown (0) PID; bounded depth. Returns count and bytes removed.
function Epub.sweepStaleTemps(root, max_depth)
    local loaded, lfs = pcall(require, "libs/libkoreader-lfs")
    if not loaded then loaded, lfs = pcall(require, "lfs") end
    if not loaded or type(root) ~= "string" then return 0, 0 end
    local me = current_pid()
    local count, bytes = 0, 0
    local function walk(dir, depth)
        if depth > (max_depth or 6) then return end
        local ok, iter, state = pcall(lfs.dir, dir)
        if not ok then return end
        for name in iter, state do
            if name ~= "." and name ~= ".." then
                local path = dir .. "/" .. name
                local attr = lfs.symlinkattributes(path)
                if attr and attr.mode == "directory" then
                    walk(path, depth + 1)
                elseif attr and attr.mode == "file" then
                    local pid = tonumber(name:match("%.tmp%.(%d+)%.%d+$"))
                    if pid and pid ~= 0 and pid ~= me and not lfs.attributes("/proc/" .. pid, "mode") then
                        if os.remove(path) then count = count + 1; bytes = bytes + (attr.size or 0) end
                    end
                end
            end
        end
    end
    -- Liveness must be decidable: without /proc nothing is deleted.
    if lfs.attributes("/proc/self", "mode") ~= "directory" then return 0, 0 end
    local root_attr = lfs.symlinkattributes(root)
    if root_attr and root_attr.mode == "directory" then walk(root, 0) end
    return count, bytes
end

local function valid_name(name)
    return type(name) == "string" and #name < 65536 and not name:find("\\", 1, true)
        and not name:find("%z") and not name:match("^/") and not name:match("^%a:")
        and not ("/" .. name .. "/"):find("/../", 1, true)
        and not ("/" .. name .. "/"):find("/./", 1, true)
end

-- Each file-backed entry is read twice: CRC/size pass, then copy pass.
-- Only the central directory (not book contents) remains in memory.
local function write_zip(path, entries)
    local out = io.open(path, "wb")
    if not out then return err("DISK_FULL", "Cannot create EPUB") end
    local offset, directory, used = 0, {}, {}
    local function write(bytes)
        if not out:write(bytes) then error("write", 0) end
        offset = offset + #bytes
        if offset > 4294967295 then error("zip64", 0) end
    end
    local function chunks(entry, consume, verify)
        if entry.before then consume(entry.before) end
        if entry.path then
            local file = io.open(entry.path, "rb")
            if not file then error("missing", 0) end
            local fcrc, fsize = 0, 0
            while true do
                local bytes = file:read(65536)
                if not bytes then break end
                if verify then fcrc, fsize = Zlib.crc32(fcrc, bytes), fsize + #bytes end
                consume(bytes)
            end
            file:close()
            -- A cached file must still be the verified revision (same format as Epub.fileDigest).
            if verify and string.format("%08x-%x", fcrc, fsize) ~= entry.expect then error("changed", 0) end
        else consume(entry.data or "") end
        if entry.after then consume(entry.after) end
    end
    local succeeded, reason = pcall(function()
        if #entries > 65535 then error("zip64", 0) end
        for _, entry in ipairs(entries) do
            if not valid_name(entry.name) or used[entry.name] then error("entry", 0) end
            used[entry.name] = true
            local crc, size = 0, 0
            chunks(entry, function(bytes) crc = Zlib.crc32(crc, bytes); size = size + #bytes end, entry.expect ~= nil)
            if size > 4294967295 then error("zip64", 0) end
            local start = offset
            -- UTF-8 flag, STORE, fixed DOS date 1980-01-01 for reproducibility.
            write("PK\3\4" .. u16(20) .. u16(2048) .. u16(0) .. u16(0) .. u16(33)
                .. u32(crc) .. u32(size) .. u32(size) .. u16(#entry.name) .. u16(0) .. entry.name)
            local copied_crc, copied_size = 0, 0
            chunks(entry, function(bytes)
                copied_crc, copied_size = Zlib.crc32(copied_crc, bytes), copied_size + #bytes
                write(bytes)
            end)
            if copied_size ~= size or copied_crc ~= crc then error("changed", 0) end
            directory[#directory + 1] = "PK\1\2" .. u16(20) .. u16(20) .. u16(2048) .. u16(0)
                .. u16(0) .. u16(33) .. u32(crc) .. u32(size) .. u32(size)
                .. u16(#entry.name) .. u16(0) .. u16(0) .. u16(0) .. u16(0)
                .. u32(0) .. u32(start) .. entry.name
        end
        local start = offset
        for _, bytes in ipairs(directory) do write(bytes) end
        local size = offset - start
        write("PK\5\6" .. u16(0) .. u16(0) .. u16(#entries) .. u16(#entries)
            .. u32(size) .. u32(start) .. u16(0))
    end)
    local closed = out:close()
    if not succeeded or not closed then
        os.remove(path)
        return err(reason == "zip64" and "BOOK_TOO_LARGE" or "EPUB_BUILD_FAILED", "EPUB could not be safely written")
    end
    return true
end

-- A content revision in Epub.fileDigest format, which the ZIP writer can re-check while copying.
local function expected(revision)
    if type(revision) == "string" and revision:match("^%x%x%x%x%x%x%x%x%-%x+$") then return revision end
end
function Epub.build(options)
    if type(options) ~= "table" or type(options.path) ~= "string"
        or type(options.chapters) ~= "table" or #options.chapters == 0 then
        return err("INVALID_PUBLICATION", "At least one complete chapter is required")
    end
    if exists(options.path) then return err("PUBLICATION_EXISTS", "Existing EPUB is immutable") end
    local id = "urn:esjzone:" .. tostring(options.book_id or "unknown") .. ":" .. tostring(options.revision or "1")
    -- Include a deterministic revision marker in the first 1 KiB of the EPUB (after mimetype and
    -- container.xml) so KOReader's util.partialMD5() hash-mode sidecars never collide across updates.
    local css_rev = tostring(options.revision or "1"):gsub("[^%w_.:-]", "_")
    local entries = {
        {name="mimetype", data="application/epub+zip"},
        {name="META-INF/container.xml", data='<?xml version="1.0" encoding="UTF-8"?>\n<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>'},
        {name="OEBPS/style.css",data="/* esj-rev:" .. css_rev .. " */\nbody { line-height: 1.5; } img { max-width: 100%; max-height: 68vh; width: auto; height: auto; } pre { white-space: pre-wrap; } rt { font-size: 0.6em; } .esj-summary { font-weight: bold; margin: 1em 0 0.3em; border-bottom: 1px solid #000; } .esj-details { margin-bottom: 1em; }"},
    }
    local manifest, spine, nav, ncx, chapter_to_href, chapter_to_spine, published = {}, {}, {}, {}, {}, {}, {}
    local prefix = '<?xml version="1.0" encoding="UTF-8"?>\n'
    for i, chapter in ipairs(options.chapters) do
        if not chapter.chapter_key or (not chapter.xhtml and not chapter.path) then
            return err("INVALID_CHAPTER", "Chapter lacks stable identity or content")
        end
        if chapter_to_href[chapter.chapter_key] then return err("INVALID_CHAPTER", "Duplicate chapter identity") end
        local href = string.format("chapter-%06d.xhtml", i)
        local title = chapter.title or ("Chapter " .. i)
        local before = prefix .. '<html xmlns="http://www.w3.org/1999/xhtml" xml:lang="zh" lang="zh"><head><title>'
                .. xml(title) .. '</title><link rel="stylesheet" type="text/css" href="style.css"/></head><body><section id="esj-chapter-'
                .. i .. '"><h1>' .. xml(title) .. '</h1>'
        entries[#entries + 1] = {name="OEBPS/" .. href, data=chapter.xhtml, path=chapter.path,
            before=before, after='</section></body></html>', expect=chapter.path and expected(chapter.content_revision)}
        manifest[#manifest + 1] = '<item id="c' .. i .. '" href="' .. href .. '" media-type="application/xhtml+xml"/>'
        spine[#spine + 1] = '<itemref idref="c' .. i .. '"/>'
        nav[#nav + 1] = '<li><a href="' .. href .. '#esj-chapter-' .. i .. '">' .. xml(title) .. '</a></li>'
        ncx[#ncx + 1] = '<navPoint id="n' .. i .. '" playOrder="' .. i .. '"><navLabel><text>' .. xml(title)
            .. '</text></navLabel><content src="' .. href .. '#esj-chapter-' .. i .. '"/></navPoint>'
        chapter_to_href[chapter.chapter_key], chapter_to_spine[chapter.chapter_key] = href, i
        published[i] = {chapter_key=chapter.chapter_key, title=title, source_url=chapter.source_url,
            content_revision=chapter.content_revision, href=href, spine_index=i}
    end
    local asset_ids = {}
    for i, asset in ipairs(options.assets or {}) do
        if not valid_name(asset.name) or asset_ids[asset.name] or not asset.media_type
            or not asset.path and not asset.data then return err("INVALID_ASSET", "Invalid EPUB asset") end
        asset_ids[asset.name] = true
        entries[#entries + 1] = {name="OEBPS/" .. asset.name, path=asset.path, data=asset.data,
            expect=asset.path and expected(asset.content_revision)}
        manifest[#manifest + 1] = '<item id="a' .. i .. '" href="' .. xml(asset.name) .. '" media-type="' .. xml(asset.media_type) .. '"/>'
    end
    local cover_meta = ""
    if options.cover then
        if not options.cover.path or not options.cover.media_type then return err("INVALID_ASSET", "Invalid cover") end
        local ext = options.cover.media_type == "image/png" and "png" or "jpg"
        entries[#entries + 1] = {name="OEBPS/cover." .. ext, path=options.cover.path}
        manifest[#manifest + 1] = '<item id="cover-image" href="cover.' .. ext .. '" media-type="' .. xml(options.cover.media_type) .. '" properties="cover-image"/>'
        cover_meta = '<meta name="cover" content="cover-image"/>'
    end
    local creator = options.author and options.author ~= "" and ('<dc:creator>' .. xml(options.author) .. '</dc:creator>') or ""
    entries[#entries + 1] = {name="OEBPS/nav.xhtml", data=prefix .. '<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops" xml:lang="zh"><head><title>目录</title></head><body><nav epub:type="toc" id="toc"><h1>目录</h1><ol>' .. table.concat(nav) .. '</ol></nav></body></html>'}
    entries[#entries + 1] = {name="OEBPS/toc.ncx", data=prefix .. '<ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1"><head><meta name="dtb:uid" content="' .. xml(id) .. '"/></head><docTitle><text>' .. xml(options.title) .. '</text></docTitle><navMap>' .. table.concat(ncx) .. '</navMap></ncx>'}
    entries[#entries + 1] = {name="OEBPS/content.opf", data=prefix .. '<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="pub-id" xml:lang="zh"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="pub-id">' .. xml(id) .. '</dc:identifier><dc:title>' .. xml(options.title) .. '</dc:title><dc:language>zh</dc:language>' .. creator .. cover_meta .. '<dc:source>' .. xml(options.source_url or "https://www.esjzone.cc/") .. '</dc:source><meta property="dcterms:modified">2026-10-27T00:00:00Z</meta></metadata><manifest><item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/><item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/><item id="style" href="style.css" media-type="text/css"/>' .. table.concat(manifest) .. '</manifest><spine toc="ncx">' .. table.concat(spine) .. '</spine></package>'}
    local written, failure = write_zip(options.path .. ".tmp", entries)
    if not written then return nil, failure end
    if exists(options.path) or not os.rename(options.path .. ".tmp", options.path) then
        os.remove(options.path .. ".tmp")
        return err("DISK_FULL", "Cannot commit completed EPUB")
    end
    return {book_id=tostring(options.book_id), title=options.title, revision=options.revision,
        epub_path=options.path, chapter_to_href=chapter_to_href, chapter_to_spine=chapter_to_spine,
        entries=published, completeness="complete"}
end

return Epub
