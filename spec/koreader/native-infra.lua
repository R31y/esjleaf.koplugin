-- Native KOReader C/FFI Stage 1 verification (libcrypto, libxxhash, libz, rapidjson,
-- ffi/zstd + Blitbuffer BB8 canonical safety, and LPeg detail/chapter equivalence + hardening).
-- luacheck: globals G_defaults G_reader_settings
require("setupkoenv")
local root = assert(os.getenv("ESJ_SOURCE_DIR"))
local evidence = assert(os.getenv("ESJ_EVIDENCE_DIR"))
package.path = root .. "/?.lua;" .. package.path

G_defaults = require("luadefaults"):open()
G_reader_settings = require("luasettings"):open(evidence .. "/settings.reader.lua")
local Device = require("device")
require("document/canvascontext"):init(Device)
local Blitbuffer = require("ffi/blitbuffer")
local Hash = require("esjzone.infra.hash")
local Zlib = require("esjzone.infra.zlib_stream")
local JsonFast = require("esjzone.infra.json_fast")
local ZstdBB = require("esjzone.infra.zstd_bb")
local LpegExtract = require("esjzone.adapters.esj.parsers.lpeg_extract")
local Pages = require("esjzone.adapters.esj.parsers.pages")

-- 1. Verify native C backends are active under KOReader runtime.
local backends = Hash.backend()
assert(backends.sha256 == "libcrypto", "expected libcrypto sha256, got " .. tostring(backends.sha256))
assert(backends.xxh3 == "libxxhash", "expected libxxhash xxh3, got " .. tostring(backends.xxh3))
assert(Hash.sha256("") == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
assert(Hash.sha256("esj-test-中文") == Hash.sha256Lua("esj-test-中文"))
assert(Hash.xxh3("") == "2d06800538d394c2", "unexpected XXH3 empty vector: " .. tostring(Hash.xxh3("")))

assert(Zlib.available(), "expected native libz")
assert(Zlib.zstreamSize() == 112 or Zlib.zstreamSize() == 56)
local gz = assert(Zlib.compress(string.rep("KOReader gzip test 12345\n", 300), "gzip"))
local inflated = assert(Zlib.decompress(gz, {encoding = "gzip"}))
assert(inflated == string.rep("KOReader gzip test 12345\n", 300))

-- Verify rapidjson pre-decode depth guard rejects BEFORE rapidjson.decode runs.
assert(JsonFast.backend() == "rapidjson", "expected rapidjson backend")
local rapidjson = require("rapidjson")
local rj_called = 0
local orig_rj_decode = rapidjson.decode
rapidjson.decode = function(...) rj_called = rj_called + 1; return orig_rj_decode(...) end
local deep_res, deep_err = JsonFast.decode(string.rep("[", 65) .. "1" .. string.rep("]", 65))
rapidjson.decode = orig_rj_decode
assert(deep_res == nil and deep_err.code == "JSON_INVALID")
assert(rj_called == 0, "depth preflight must reject before invoking rapidjson.decode")

local encoded = assert(JsonFast.encode({arr = {1, 2, 3}, flag = false, txt = "测试"}))
local decoded = assert(JsonFast.decode(encoded))
assert(decoded.flag == false and decoded.arr[3] == 3 and decoded.txt == "测试")
local _, nul_err = JsonFast.decode('{"a":1}\0garbage')
assert(nul_err and nul_err.code == "JSON_INVALID")

-- 2. Verify hardened ZstdBB: alpha flatten, compress/decompress, canonical checks
-- (rotated / viewport / invalid level / padded stride).
assert(ZstdBB.available(), "expected native zstd + Blitbuffer")
local rgba = Blitbuffer.new(120, 180, Blitbuffer.TYPE_BBRGB32) -- calloc-zeroed transparent
assert(rgba:getPixel(0, 0).alpha == 0)
rgba:paintRect(10, 20, 40, 50, Blitbuffer.ColorRGB32(0, 0, 0, 255))
local bb8 = assert(ZstdBB.flattenToBB8(rgba))
rgba:free()
assert(bb8:getType() == Blitbuffer.TYPE_BB8 and bb8:getWidth() == 120 and bb8:getHeight() == 180)
assert(bb8:getPixel(0, 0):getColor8().a == 0xFF, "transparent pixel must flatten to white")
assert(bb8:getPixel(15, 25):getColor8().a == 0x00, "opaque black pixel must stay black")

-- Rotated and viewport BlitBuffers MUST be rejected by compress (no OOB read!).
local rot_bb = bb8:copy()
rot_bb:rotate(90)
local r_rot, e_rot = ZstdBB.compress(rot_bb)
assert(r_rot == nil and e_rot.code == "NONCANONICAL_BB", "rotated BB must be rejected")
-- Flattening a rotated buffer produces a safe canonical BB8 that compresses cleanly.
local flat_rot = assert(ZstdBB.flattenToBB8(rot_bb))
assert(flat_rot:getWidth() == 180 and flat_rot:getHeight() == 120)
local packed_rot = assert(ZstdBB.compressToString(flat_rot))
assert(packed_rot.w == 180 and packed_rot.h == 120)
flat_rot:free()
rot_bb:free()

local vp = bb8:viewport(10, 10, 50, 60)
local r_vp, e_vp = ZstdBB.compress(vp)
assert(r_vp == nil and e_vp.code == "NONCANONICAL_BB", "viewport BB must be rejected")

-- Inverted BlitBuffer MUST be rejected directly; flattening normalizes logical pixels.
local inv_bb = bb8:copy()
inv_bb:invert()
assert(inv_bb:getInverse() == 1)
local r_inv, e_inv = ZstdBB.compress(inv_bb)
assert(r_inv == nil and e_inv.code == "NONCANONICAL_BB", "inverted BB must be rejected")
local flat_inv = assert(ZstdBB.flattenToBB8(inv_bb))
assert(flat_inv:getInverse() == 0)
assert(flat_inv:getPixel(0, 0):getColor8().a == inv_bb:getPixel(0, 0):getColor8().a)
assert(flat_inv:getPixel(15, 25):getColor8().a == inv_bb:getPixel(15, 25):getColor8().a)
local packed_inv = assert(ZstdBB.compressToString(flat_inv))
local restored_inv = assert(ZstdBB.decompress(packed_inv, packed_inv.bytes))
assert(restored_inv:getPixel(0, 0):getColor8().a == inv_bb:getPixel(0, 0):getColor8().a)
assert(restored_inv:getPixel(15, 25):getColor8().a == inv_bb:getPixel(15, 25):getColor8().a)
restored_inv:free()
flat_inv:free()
inv_bb:free()

-- Invalid compression level rejected before allocation.
local r_lvl, e_lvl = ZstdBB.compress(bb8, "bad")
assert(r_lvl == nil and e_lvl.code == "INVALID_LEVEL")
local r_lvl2, e_lvl2 = ZstdBB.compress(bb8, 99)
assert(r_lvl2 == nil and e_lvl2.code == "INVALID_LEVEL")

local packed = assert(ZstdBB.compressToString(bb8))
assert(#packed.bytes < packed.decoded_bytes)
local restored = assert(ZstdBB.decompress(packed, packed.bytes))
assert(restored:getWidth() == 120 and restored:getHeight() == 180 and restored:getType() == Blitbuffer.TYPE_BB8)
assert(tonumber(restored.stride) == 120 and tonumber(restored.pixel_stride) == 120)
assert(restored:getPixel(0, 0):getColor8().a == 0xFF)
assert(restored:getPixel(15, 25):getColor8().a == 0x00)
restored:free()
bb8:free()

-- Padded (non-tight) stride rejected cleanly by decompress.
local r_pad, e_pad = ZstdBB.decompress({w = 120, h = 180, bb_type = Blitbuffer.TYPE_BB8, stride = 128}, packed.bytes)
assert(r_pad == nil and e_pad.code == "INVALID_META")
local r_bad, e_bad = ZstdBB.decompress({w = 121, h = 180, bb_type = Blitbuffer.TYPE_BB8, stride = 121}, packed.bytes)
assert(r_bad == nil and e_bad.code == "ZSTD_CORRUPT")
local r_type, e_type = ZstdBB.decompress({w = 10, h = 10, bb_type = 99, stride = 10}, packed.bytes)
assert(r_type == nil and e_type.code == "UNSUPPORTED_BB_TYPE")
local r_corrupt, e_corrupt = ZstdBB.decompress(packed, "not-valid-zstd-frame-bytes")
assert(r_corrupt == nil and e_corrupt.code == "ZSTD_CORRUPT")

-- 3. Verify LPeg hot-path extractors match DOM parser COMPLETELY (including volume_id,
-- catalog_revision with comments/scripts inside catalog, xhtml, content_revision,
-- author entities, favorite priority, unquoted URLs, root policy, truncation, and caps).
assert(LpegExtract.available(), "expected native lpeg")
local detail_html = [[
<html><head><style>.x{color:black}</style><script>var s = "<a href='/forum/1/999.html'>fake</a>";</script></head>
<body>
<div class="product-gallery"><img data-src="https://img.example.com/gallery.jpg" /></div>
<div class="card-img-tiles"><div class="lazyload" data-src="//cdn.example.com/top.jpg"></div></div>
<div class="book-detail"><h2>異世界原生理論 &amp; 實戰</h2></div>
<ul class="book-detail">
  <li>作者：<a href="/author/1">A &amp;amp; B</a></li>
  <li>類型：日輕</li>
  <li>更新日期：2026-10-29</li>
</ul>
<div class="description"><p>第一段簡介。</p><p>第二段簡介。</p></div>
<div class="widget-tags"><a>奇幻</a><a>輕小說</a></div>
<button class="btn-favorite">取消收藏</button>
<div id="chapterList">
  <!-- comment inside catalog -->
  <style>.c{/* <!-- style comment --> */ color:black}</style>
  <script>var ignored = 1;</script>
  <details><summary>第一卷 序章</summary>
    <a href=/forum/88/1001.html data-title="第1話 開始">第1話</a>
    <a href="https://external.example.net/ep2">站外第2話</a>
  </details>
  <details><summary>第二卷 展開</summary>
    <div class="card-ep"><a href="/forum/88/1003.html">第3話 繼續</a></div>
  </details>
</div>
</body></html>
]]
local lp_detail = assert(LpegExtract.detail(detail_html, "88"))
local dom_detail = assert(Pages.detailDom(detail_html, "88"))
assert(lp_detail.title == dom_detail.title)
assert(lp_detail.cover_url == dom_detail.cover_url and lp_detail.cover_url == "https://cdn.example.com/top.jpg")
assert(lp_detail.author == dom_detail.author and lp_detail.author == "A &amp; B", "author entity mismatch: " .. tostring(lp_detail.author))
assert(lp_detail.category == dom_detail.category)
assert(lp_detail.updated_at == dom_detail.updated_at)
assert(lp_detail.summary == dom_detail.summary)
assert(lp_detail.is_favorite == dom_detail.is_favorite and lp_detail.is_favorite == true)
assert(#lp_detail.tags == #dom_detail.tags)
assert(#lp_detail.entries == #dom_detail.entries and #lp_detail.entries == 3, "missing entry (overlap capture?)")
for i = 1, 3 do
    assert(lp_detail.entries[i].chapter_key == dom_detail.entries[i].chapter_key)
    assert(lp_detail.entries[i].title == dom_detail.entries[i].title)
    assert(lp_detail.entries[i].kind == dom_detail.entries[i].kind)
    assert(lp_detail.entries[i].volume_id == dom_detail.entries[i].volume_id,
        "volume_id mismatch: " .. tostring(lp_detail.entries[i].volume_id) .. " vs " .. tostring(dom_detail.entries[i].volume_id))
    assert(lp_detail.entries[i].volume_title == dom_detail.entries[i].volume_title)
end
assert(lp_detail.catalog_revision == dom_detail.catalog_revision,
    "catalog_revision mismatch: " .. tostring(lp_detail.catalog_revision) .. " vs " .. tostring(dom_detail.catalog_revision))

-- Catalogs without <details> mark volumes with text-only <p class="non"> rows (real site shape:
-- headings with nested <strong>/<span>, anchors wrapping <p>). A p.non that wraps a link, a p.non
-- inside a link and chapters before the first heading stay outside any volume; both parsers agree.
local heading_html = [[
<html><body><div class="book-detail"><h2>分段作品</h2></div>
<div id="chapterList">
  <a href="/forum/90/1.html"><p>楔子</p></a>
  <p class="non"><strong><span>第一部</span> 王國篇</strong></p>
  <a href="/forum/90/2.html"><p>第1話</p></a><br>
  <a href="/forum/90/3.html"><p class="non">第2話</p></a>
  <p class="non"><a href="/forum/90/4.html">第3話</a></p>
  <p class="non">  </p>
  <p class="non">第二部 &amp; 終章</p>
  <a href="/forum/90/5.html"><p>第4話</p></a>
</div></body></html>
]]
local expect = {{nil, nil}, {"heading-1", "第一部 王國篇"}, {"heading-1", "第一部 王國篇"},
    {"heading-1", "第一部 王國篇"}, {"heading-2", "第二部 & 終章"}}
local lp_h = assert(LpegExtract.detail(heading_html, "90"))
local dom_h = assert(Pages.detailDom(heading_html, "90"))
assert(#lp_h.entries == 5 and #dom_h.entries == 5, "heading fixture entry count")
for i, want in ipairs(expect) do
    for _, got in ipairs({lp_h.entries[i], dom_h.entries[i]}) do
        assert(got.volume_id == want[1] and got.volume_title == want[2],
            string.format("heading volume %d: %s / %s", i, tostring(got.volume_id), tostring(got.volume_title)))
    end
end
-- Nested headings keep the outer one in both parsers; an upper-case CLASS attribute counts.
local nested_html = [[<html><body><div class="book-detail"><h2>T</h2></div><div id="chapterList">
<p class="non">A<p class="non">B</p></p><a href="/forum/91/1.html">x</a>
<P CLASS="non">C</P><a href="/forum/91/2.html">y</a></div></body></html>]]
local lp_n = assert(LpegExtract.detail(nested_html, "91"))
local dom_n = assert(Pages.detailDom(nested_html, "91"))
for i = 1, 2 do
    assert(lp_n.entries[i].volume_title == dom_n.entries[i].volume_title and lp_n.entries[i].volume_id == dom_n.entries[i].volume_id,
        string.format("nested/upper-case heading %d: %s vs %s", i, tostring(lp_n.entries[i].volume_title), tostring(dom_n.entries[i].volume_title)))
end
assert(dom_n.entries[2].volume_title == "C", "upper-case CLASS heading: " .. tostring(dom_n.entries[2].volume_title))
-- A p.non wrapping an upper-case <A> link is not a heading, and <A> links are chapters, in both.
local upper_a = [[<html><body><div class="book-detail"><h2>T</h2></div><div id="chapterList">
<P CLASS="non"><A href="/forum/92/1.html">X</A></P><a href="/forum/92/2.html">Y</a></div></body></html>]]
for _, parse in ipairs({LpegExtract.detail, Pages.detailDom}) do
    local u = assert(parse(upper_a, "92"))
    assert(#u.entries == 2 and u.entries[2].volume_id == nil, "upper-case link: " .. #u.entries .. " " .. tostring(u.entries[2] and u.entries[2].volume_title))
end
-- Upper-case HREF / DETAILS / SUMMARY parse the same in both parsers.
local upper_attrs = [[<html><body><div class="book-detail"><h2>T</h2></div><div id="chapterList">
<DETAILS><SUMMARY>第一卷</SUMMARY><A HREF="/forum/93/1.html">X</A><A HREF="/forum/93/2.html">Y</A></DETAILS></div></body></html>]]
local lu, du = assert(LpegExtract.detail(upper_attrs, "93")), assert(Pages.detailDom(upper_attrs, "93"))
assert(#lu.entries == 2 and #du.entries == 2, "upper-case HREF entries: " .. #lu.entries .. " / " .. #du.entries)
for i = 1, 2 do
    assert(du.entries[i].chapter_key == "/forum/93/" .. i .. ".html" and du.entries[i].kind == "chapter",
        "upper-case HREF key: " .. tostring(du.entries[i].chapter_key))
    assert(lu.entries[i].chapter_key == du.entries[i].chapter_key and du.entries[i].volume_title == "第一卷"
        and lu.entries[i].volume_title == du.entries[i].volume_title, "upper-case SUMMARY title: " .. tostring(du.entries[i].volume_title))
end
-- DOM: chapters inside a nested link still count before a following heading.
local nested_a = [[<html><body><div class="book-detail"><h2>T</h2></div><div id="chapterList">
<a href="/forum/94/1.html">a<A href="/forum/94/2.html">b</A></a><a href="/forum/94/3.html">c</a>
<p class="non">卷二</p><a href="/forum/94/4.html">d</a></div></body></html>]]
local dn = assert(Pages.detailDom(nested_a, "94"))
assert(#dn.entries == 4, "nested link entries")
for i = 1, 3 do assert(dn.entries[i].volume_id == nil, "a chapter before the heading got its volume: " .. i) end
assert(dn.entries[4].volume_title == "卷二", "the chapter after the heading lost its volume")
-- With <details> present, p.non rows are sub-headings inside a volume and are ignored.
local mixed_html = heading_html:gsub('<div id="chapterList">', '<div id="chapterList"><details><summary>卷</summary><a href="/forum/90/9.html">x</a></details>')
for _, parse in ipairs({LpegExtract.detail, Pages.detailDom}) do
    local mixed = assert(parse(mixed_html, "90"))
    for _, e in ipairs(mixed.entries) do
        assert(e.volume_id == nil or not e.volume_id:find("^heading"), "p.non used as volume despite <details>")
    end
end

-- catalog_revision must distinguish catalogs whose Adler-32 + length collide: replacing "204" with
-- "123" changes three bytes by +1/-2/+1, so the old H.digest is identical while the parsed
-- selection drops from two chapters to one (duplicate link deduplicated).
local function collide_html(second)
    return '<html><body><div class="book-detail"><h2>T</h2></div><div id="chapterList">'
        .. '<a href="/forum/96/50123.html">C1</a><a href="/forum/96/50' .. second .. '.html">C2</a></div></body></html>'
end
local H = require("esjzone.adapters.esj.parsers.html")
assert(H.digest(collide_html("204")) == H.digest(collide_html("123")), "fixture must collide under Adler-32")
for _, parse in ipairs({LpegExtract.detail, Pages.detailDom}) do
    local good = assert(parse(collide_html("204"), "96"))
    local dup = assert(parse(collide_html("123"), "96"))
    assert(#good.entries == 2 and #dup.entries == 1)
    assert(good.catalog_revision ~= dup.catalog_revision,
        "catalog_revision must distinguish an Adler-32-colliding contracted catalog")
end

-- Favorite selector priority: higher-priority .btn-favorite with unknown text MUST stay nil,
-- NOT fall through to lower-priority #favorite!
local fav_prio_html = [[
<html><body><div class="book-detail"><h2>書名</h2></div>
<button id="favorite">取消收藏</button>
<button class="btn-favorite">未知按鈕文案</button>
<div id="chapterList"><a href="/forum/1/2.html">Ch1</a></div></body></html>
]]
local lp_fp = assert(LpegExtract.detail(fav_prio_html, "1"))
local dom_fp = assert(Pages.detailDom(fav_prio_html, "1"))
assert(lp_fp.is_favorite == nil and dom_fp.is_favorite == nil, "favorite priority must preserve unknown on .btn-favorite")

-- Truncated #chapterList at EOF AND unwound by ancestor </body> MUST BOTH be rejected.
local trunc_detail, trunc_de = LpegExtract.detail('<html><body><h2>書名</h2><div id="chapterList"><a href="/forum/1/2.html">Ch1</a>', "1")
assert(trunc_detail == nil and trunc_de.code == "PARSE_TRUNCATED")
local anc_detail, anc_de = LpegExtract.detail('<html><body><h2>書名</h2><div id="chapterList"><a href="/forum/1/2.html">Ch1</a></body></html>', "1")
assert(anc_detail == nil and anc_de.code == "PARSE_TRUNCATED", "ancestor close must not mark #chapterList closed")

-- Nested .btn-favorite reserves OUTER node at open time (document order), not inner close order.
-- Descendant selector .card-ep a must NOT match <a class="card-ep"> itself; dotted attrs parse cleanly.
local nested_fav_html = [[
<html><body><div class="book-detail" data-reader.version="1"><h2>書名</h2></div>
<div class="btn-favorite"><span>取消收藏</span><span class="btn-favorite">加入收藏</span></div>
<span itemprop="author">低優先作者</span><span class="card-author">高優先作者</span>
<a class="card-ep">不是後代</a><div class="card-ep"><a>真正的最新章</a></div>
<input disabled/>
<div id="chapterList"><a href="/forum/1/2.html">Ch1</a></div></body></html>
]]
local lp_nf = assert(LpegExtract.detail(nested_fav_html, "1"))
assert(lp_nf.is_favorite == true, "outer .btn-favorite must win over inner close order")
assert(lp_nf.author == "高優先作者", "card-author priority must beat itemprop=author")
assert(lp_nf.latest_title == "真正的最新章", "descendant selector .card-ep a must not match self")

-- Empty higher-priority selector (<h2></h2>) must NOT fall through to lower-priority <h1> (matches DOM).
local empty_h2_html = '<html><body><h2></h2><h1>備用標題</h1><div id="chapterList"><a href="/forum/1/2.html">Ch1</a></div></body></html>'
local eh_lp, eh_le = LpegExtract.detail(empty_h2_html, "1")
local eh_dom, eh_de = Pages.detailDom(empty_h2_html, "1")
assert(eh_lp == nil and eh_le.code == "PARSE_CHANGED")
assert(eh_dom == nil and eh_de.code == "PARSE_CHANGED")
local empty_author_html = '<html><body><h2>書名</h2><span class="card-author"></span><span itemprop="author">低優先</span><div id="chapterList"><a href="/forum/1/2.html">Ch1</a></div></body></html>'
local ea_lp = assert(LpegExtract.detail(empty_author_html, "1"))
local ea_dom = assert(Pages.detailDom(empty_author_html, "1"))
assert(ea_lp.author == nil and ea_dom.author == nil, "empty .card-author must not fall through to itemprop=author")

-- Empty catalog enforces max_output_bytes unconditionally; populated detail checks exact vs -1 boundary.
local empty_cat_html = '<html><body><h2>書名</h2><div id="chapterList"></div></body></html>'
local _, empty_over = LpegExtract.detail(empty_cat_html, "1", {max_output_bytes = 1})
assert(empty_over and empty_over.code == "DETAIL_TOO_LARGE")
local function detail_byte_count(d)
    local n = #(tostring(d.book_id)) + #(d.canonical_url or "") + #(d.title or "") + #(d.cover_url or "")
        + #(d.author or "") + #(d.status or "") + #(d.latest_title or "") + #(d.summary or "")
        + #(d.category or "") + #(d.updated_at or "") + #(d.catalog_revision or "")
    for _, t in ipairs(d.tags or {}) do n = n + #t end
    for _, e in ipairs(d.entries or {}) do
        n = n + #(tostring(e.book_id or "")) + #(e.title or "") + #(e.kind or "")
            + #(e.chapter_key or "") + #(e.source_url or "") + #(e.access_state or "")
            + #(e.volume_id or "") + #(e.volume_title or "")
    end
    return n
end
local exact_detail_bytes = detail_byte_count(lp_detail)
assert(LpegExtract.detail(detail_html, "88", {max_output_bytes = exact_detail_bytes}) ~= nil)
local _, det_exact_over = LpegExtract.detail(detail_html, "88", {max_output_bytes = exact_detail_bytes - 1})
assert(det_exact_over and det_exact_over.code == "DETAIL_TOO_LARGE")

-- Chapter equivalence: exact XHTML, content_revision, inline h2 whitespace, unquoted img src.
local chapter_html = [[
<html><body>
<h2><span>第1話</span><em>開始</em></h2>
<div class="forum-content">
  <script>alert("xss")</script>
  <p>正文 <b>加粗</b> <ruby>漢字<rt>かんじ</rt></ruby></p>
  <details><summary>譯者註</summary><p>註解內容</p></details>
  <img src=images/pic.png alt="插圖1" />
  <table><tr><td colspan="2">表格</td></tr></table>
</div>
</body></html>
]]
local ch_entry = {chapter_key = "/forum/88/1001.html", title = "備用標題"}
local lp_ch = assert(LpegExtract.chapter(chapter_html, ch_entry))
local dom_ch = assert(Pages.chapterDom(chapter_html, ch_entry))
assert(lp_ch.title == dom_ch.title and lp_ch.title == "第1話 開始", "inline h2 title mismatch: " .. tostring(lp_ch.title))
assert(lp_ch.xhtml == dom_ch.xhtml, "chapter XHTML mismatch:\nLP=" .. lp_ch.xhtml .. "\nDOM=" .. dom_ch.xhtml)
assert(lp_ch.content_revision == dom_ch.content_revision, "content_revision mismatch")
assert(#lp_ch.asset_refs == 1 and lp_ch.asset_refs[1].url == "https://www.esjzone.cc/forum/88/images/pic.png")

-- <style> inside chapter is stripped (harder than legacy html.lua).
local styled_ch = assert(LpegExtract.chapter('<div class="forum-content"><style>body{display:none}</style><p>正文</p></div>', ch_entry))
assert(not styled_ch.xhtml:find("display:none", 1, true))

-- Non-div allowed root & forbidden root follow the same sanitizer policy as v1.
local p_root = assert(LpegExtract.chapter('<p class="forum-content">段落根</p>', ch_entry))
local dom_p_root = assert(Pages.chapterDom('<p class="forum-content">段落根</p>', ch_entry))
assert(p_root.xhtml == dom_p_root.xhtml and p_root.xhtml == "<p>段落根</p>")
local form_root, form_err = LpegExtract.chapter('<form class="forum-content"><p>不應出現</p></form>', ch_entry)
assert(form_root == nil and form_err.code == "EMPTY_CONTENT")

-- Truncated .forum-content at EOF, unwound by ancestor </body>, AND truncated quoted closing tag </div note="> MUST ALL be rejected!
local trunc_ch, trunc_ce = LpegExtract.chapter('<div class="forum-content"><p>只下載了一半', ch_entry)
assert(trunc_ch == nil and trunc_ce.code == "PARSE_TRUNCATED")
local anc_ch, anc_ce = LpegExtract.chapter('<html><body><div class="forum-content"><p>只下載了一半</body></html>', ch_entry)
assert(anc_ch == nil and anc_ce.code == "PARSE_TRUNCATED", "ancestor close must not mark .forum-content complete")
local qclose_ch, qclose_ce = LpegExtract.chapter('<div class="forum-content"><p>正文</p></div note=">', ch_entry)
assert(qclose_ch == nil and qclose_ce.code == "PARSE_TRUNCATED", "quoted > in truncated closer must not close .forum-content")

-- Exact vs +1-byte max_tag_bytes boundary on open tag, ordinary close tag, raw </script> closer, declaration, and long tag name.
local exact_open = '<div class="forum-content"><p>hi</p></div>'
assert(LpegExtract.chapter(exact_open, ch_entry, {max_tag_bytes = #('<div class="forum-content">')}) ~= nil)
local _, open_over = LpegExtract.chapter(exact_open, ch_entry, {max_tag_bytes = #('<div class="forum-content">') - 1})
assert(open_over and open_over.code == "PARSE_TOO_COMPLEX")

local close_tag = "</p                              >" -- 34 bytes (> 27-byte opener)
local exact_close_html = '<div class="forum-content"><p>hi' .. close_tag .. "</div>"
assert(LpegExtract.chapter(exact_close_html, ch_entry, {max_tag_bytes = #close_tag}) ~= nil)
local _, close_over = LpegExtract.chapter(exact_close_html, ch_entry, {max_tag_bytes = #close_tag - 1})
assert(close_over and close_over.code == "PARSE_TOO_COMPLEX")

local raw_close_tag = "</script                         >" -- 34 bytes
local exact_raw_html = "<script>var x=1;" .. raw_close_tag .. '<div class="forum-content"><p>hi</p></div>'
assert(LpegExtract.chapter(exact_raw_html, ch_entry, {max_tag_bytes = #raw_close_tag}) ~= nil)
local _, raw_over = LpegExtract.chapter(exact_raw_html, ch_entry, {max_tag_bytes = #raw_close_tag - 1})
assert(raw_over and raw_over.code == "PARSE_TOO_COMPLEX")

local decl_tag = "<!DOCTYPE html                   >" -- 34 bytes
local exact_decl_html = decl_tag .. '<div class="forum-content"><p>hi</p></div>'
assert(LpegExtract.chapter(exact_decl_html, ch_entry, {max_tag_bytes = #decl_tag}) ~= nil)
local _, decl_over = LpegExtract.chapter(exact_decl_html, ch_entry, {max_tag_bytes = #decl_tag - 1})
assert(decl_over and decl_over.code == "PARSE_TOO_COMPLEX")

local long_name_html = '<div class="forum-content"><' .. string.rep("a", 80) .. '>hi</' .. string.rep("a", 80) .. '></div>'
local _, ln_over = LpegExtract.chapter(long_name_html, ch_entry, {max_tag_bytes = 64})
assert(ln_over and ln_over.code == "PARSE_TOO_COMPLEX")

-- Space after "</" inside <script> MUST NOT prematurely end raw block (matches DOM EMPTY_CONTENT).
local script_fake_close = '<div class="forum-content"><script>const marker = "</ script>";</script></div>'
local sf_lp, sf_le = LpegExtract.chapter(script_fake_close, ch_entry)
local sf_dom, sf_de = Pages.chapterDom(script_fake_close, ch_entry)
assert(sf_lp == nil and sf_le.code == "EMPTY_CONTENT", "space after </ must not close <script>")
assert(sf_dom == nil and sf_de.code == "EMPTY_CONTENT")

-- Unterminated quoted tag rejected in linear time.
local unterm_ch, unterm_ce = LpegExtract.chapter('<div class="forum-content"><p>hi<div title="a>b', ch_entry)
assert(unterm_ch == nil and unterm_ce.code == "PARSE_TRUNCATED")

-- Boolean self-closing tag & dotted attributes outside/inside page parse cleanly.
local bool_ch = assert(LpegExtract.chapter('<input disabled data-reader.version="1"/><div class="forum-content"><p>正常正文</p></div>', ch_entry))
assert(bool_ch.xhtml == "<div><p>正常正文</p></div>")

-- Per-tag attribute count / tag length cap enforced before collecting unbounded attributes.
local many_attrs = '<div class="forum-content"><p ' .. string.rep('a="1" ', 80) .. '>hi</p></div>'
local _, attr_err = LpegExtract.chapter(many_attrs, ch_entry)
assert(attr_err and attr_err.code == "PARSE_TOO_COMPLEX")

-- Exact chapter output cap passes; 1 byte smaller fails closed (outer tag included in budget).
local exact_html = '<div class="forum-content"><p>abc</p></div>'
local exact_ok = assert(LpegExtract.chapter(exact_html, ch_entry, {max_output_bytes = #("<div><p>abc</p></div>")}))
assert(exact_ok.xhtml == "<div><p>abc</p></div>")
local exact_fail, exact_err = LpegExtract.chapter(exact_html, ch_entry, {max_output_bytes = #("<div><p>abc</p></div>") - 1})
assert(exact_fail == nil and exact_err.code == "CHAPTER_TOO_LARGE")

-- Token / depth caps & password gate.
local _, tok_err = LpegExtract.chapter(chapter_html, ch_entry, {max_tokens = 5})
assert(tok_err and tok_err.code == "PARSE_TOO_COMPLEX")
local _, dep_err = LpegExtract.chapter('<div class="forum-content">' .. string.rep("<div>", 12) .. "hi" .. string.rep("</div>", 12) .. "</div>", ch_entry, {max_depth = 10})
assert(dep_err and dep_err.code == "PARSE_TOO_COMPLEX")
local _, pw_err = LpegExtract.chapter('<div class="forum-content"><span id="oops"></span><input id="pw"><button class="btn-send-pw">ok</button></div>', ch_entry)
assert(pw_err and pw_err.code == "PASSWORD_REQUIRED")

print("PASS native-infra: libcrypto SHA-256, libxxhash XXH3, libz gzip/deflate/CRC32, rapidjson pre-decode depth, canonical ZstdBB BB8, hardened LPeg detail/chapter equivalence")
