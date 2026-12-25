-- Stage 5.1 UI foundation: persistent chrome, O(visible) list pages, in-place selection,
-- dithering only for pages with real cover images, and the solid primary button.
-- Synthetic fixtures, real native KOReader widgets, no network.
-- luacheck: globals G_defaults G_reader_settings
require("setupkoenv")
local root = assert(os.getenv("ESJ_SOURCE_DIR"))
local evidence = assert(os.getenv("ESJ_EVIDENCE_DIR"))
package.path = root .. "/?.lua;" .. package.path
G_defaults = require("luadefaults"):open()
G_reader_settings = require("luasettings"):open(evidence .. "/settings.reader.lua")
G_reader_settings:saveSetting("language", "zh_CN")
require("gettext").changeLang("zh_CN")
local Device = require("device")
require("document/canvascontext"):init(Device)
require("ui/bidi").setup("zh_CN")
local UIManager = require("ui/uimanager")
local TextWidget = require("ui/widget/textwidget")
local BB = require("ffi/blitbuffer")
local K = require("esjleaf.ui.kit")
local Tokens = require("esjleaf.ui.tokens")
local Rows = require("esjleaf.ui.rows")
local Library = require("esjleaf.ui.library")
local Screens = require("esjleaf.ui.screens")

local W, H = Device.screen:getWidth(), Device.screen:getHeight()
local counts = {text = 0}
local dirty = {}
local orig_text = TextWidget.new
TextWidget.new = function(...) counts.text = counts.text + 1; return orig_text(...) end
local orig_dirty = UIManager.setDirty
UIManager.setDirty = function(mgr, widget, refresh, region, dither)
    local dithered = dither == true or (dither == nil and type(widget) == "table" and widget.dithered == true)
    dirty[#dirty + 1] = {widget = widget, region = region, dither = dithered}
    return orig_dirty(mgr, widget, refresh, region, dither)
end
local function reset() counts.text = 0; dirty = {} end
local function paint() UIManager:forceRePaint() end
local function is_full(region)
    if type(region) == "function" then return false end
    return not region or region.w * region.h >= W * H * 0.9
end
-- Every repaint is a region below the header (the chrome is not repainted), never dithered.
local function no_full_or_dither(what, top_h)
    assert(#dirty > 0, what .. ": nothing repainted")
    for _, d in ipairs(dirty) do
        assert(not d.dither, what .. ": text-only change requested dithering")
        assert(type(d.region) == "table" and d.region.y, what .. ": whole-window repaint")
        if top_h then assert(d.region.y >= top_h, what .. ": repaint includes the header") end
        assert(not (d.region.y == 0 and is_full(d.region)), what .. ": full-screen repaint")
    end
end

-- 1. A 500-row list builds only the current page; a page turn keeps the chrome.
local rows = {}
for i = 1, 500 do
    rows[i] = {text = "第 " .. i .. " 话 原生控件目录性能", value = i <= 50 and "已下载" or nil, callback = function() end}
end
reset()
local view = Rows:new{title = "目录", caption = "500 章", back = true, rows = rows}
UIManager:show(view); paint()
local per_page = #view.pages[1]
assert(per_page > 3 and #view.pages >= 500 / per_page, "pagination")
assert(counts.text <= per_page * 2 + 40, "mount built more than one page of rows: " .. counts.text)
assert(view.dithered == false, "a text page must not dither")
local generation, title = view.render_generation, view.title_widget
reset()
view:onNextPage(); paint()
assert(view.page == 2)
assert(view.render_generation == generation and view.title_widget == title, "a page turn rebuilt the chrome")
assert(counts.text <= per_page * 2 + 2, "a page turn built more than one page: " .. counts.text .. " for " .. per_page)
no_full_or_dither("page turn", view._top_h)
for p, page in ipairs(view.pages) do
    for _, entry in ipairs(page) do
        assert((p == view.page) == (entry.widget ~= nil), "row widgets exist outside the current page")
    end
end
assert(view.pager_label.text == "2 / " .. #view.pages, "pager label updated in place")
print(string.format("METRIC %dx%d rows_per_page=%d page_turn_text_widgets=%d", W, H, per_page, counts.text))
view:close(); paint()
print("PASS 500-row list: mount and page turns build one page, chrome kept, body-only repaint without dither")

-- 2. A checkbox tap rebuilds only its row and updates the chrome in place.
local items = {}
for i = 1, 500 do items[i] = {text = "第 " .. i .. " 话", entry = {chapter_key = "/forum/1/" .. i .. ".html"}} end
local screens = Screens.new{app = {}}
local chosen
local pick = screens:pick("选择章节", items, function(n) return "下载 " .. n .. " 章" end, function(list) chosen = list end)
paint()
assert(pick.footer_button.enabled == false and pick.footer_button.label_widget.fgcolor == K.MUTED,
    "an empty selection disables the primary button")
generation = pick.render_generation
local body_generation = pick.body_generation
local caption_widget, footer = pick.caption_widget, pick.footer_button
reset()
pick.rows[1].callback(); paint()
assert(pick.render_generation == generation and pick.body_generation == body_generation, "toggle rebuilt the page")
assert(pick.rows[1].check == true and pick.pages[1][1].widget ~= nil, "row 1 checked in place")
assert(counts.text <= 4, "toggle created " .. counts.text .. " text widgets")
print(string.format("METRIC %dx%d checkbox_toggle_text_widgets=%d repaints=%d", W, H, counts.text, #dirty))
no_full_or_dither("checkbox toggle")
assert(pick.caption_widget == caption_widget and pick.caption_widget.text == "已选 1 / 500", "caption in place")
assert(pick.footer_button == footer and footer.text == "下载 1 章" and footer.enabled, "footer in place")
assert(footer.label_widget.fgcolor == K.WHITE and footer.frame.background == K.BLACK, "primary button is white on black")
pick.rows[1].callback(); paint()
assert(footer.enabled == false and footer.text == "请选择", "deselecting disables the footer")
-- Select all repaints only the viewport and chrome.
generation = pick.render_generation
reset()
pick.action_buttons.select_all.callback(); paint()
assert(pick.render_generation == generation, "select all rebuilt the chrome")
assert(pick.action_buttons.select_all.text == "取消全选" and footer.text == "下载 500 章")
for _, entry in ipairs(pick.pages[pick.page]) do assert(entry.item.check == true) end
no_full_or_dither("select all", nil)
footer.callback(); paint()
assert(#chosen == 500, "confirm returns the selection")
print("PASS picker: checkbox and select-all update in place; primary button white on black, dimmed when empty")

-- 3. Only pages that show real cover images dither.
K.setCoverLoader(function(token) if token == "img" then local bb = BB.new(30, 45, BB.TYPE_BB8); bb:fill(BB.COLOR_BLACK); return bb end end)
local books = {}
local probe_lib = Library:new{title = "书架", books = {}}
local lib_page = probe_lib.page_size
probe_lib:free()
for i = 1, 2 * lib_page do books[i] = {book_id = tostring(i), title = "书 " .. i, img = i <= lib_page} end
local lib = Library:new{title = "书架", books = books, cover_path = function(b) return b.img and "img" or nil end}
UIManager:show(lib); paint()
assert(lib.dithered == true, "a page with cover images dithers")
reset()
lib:onNextPage(); paint()
assert(lib.page == 2 and lib.dithered == false, "a page with only jackets does not dither")
for _, d in ipairs(dirty) do assert(not d.dither, "jacket page requested dithering") end
lib:onPrevPage(); paint()
assert(lib.dithered == true)
lib:close(); paint()
print("PASS dithering follows the visible page: images dither, jackets and text never do")

-- 4. Header actions dispatch the current callback: select all, then deselect all, on the real button.
local managed = {{book_id = "1", title = "书 1", publications = {{entries = {
    {chapter_key = "/forum/1/1.html", title = "一"}, {chapter_key = "/forum/1/2.html", title = "二"}}}}}}
local manage = screens:pickDownloads(managed, function() end)
paint()
manage.action_buttons.select_all.callback(); paint()
assert(manage.footer_button.enabled and manage.footer_button.text == "删除 2 章", "select all")
manage.action_buttons.select_all.callback(); paint()
assert(not manage.footer_button.enabled and manage.action_buttons.select_all.text == "全选",
    "the second tap on the mounted header button must deselect all")
manage:close(); paint()
print("PASS header action buttons dispatch the current callback (select all, then deselect all)")

-- 5. Focus stays on an existing target when the next page is shorter.
-- Size the fixture from the measured page capacity so the last page holds exactly one row.
local probe = Rows:new{title = "焦点", back = true, rows = {{text = "行", callback = function() end}}}
local per = math.floor(probe._body_h / probe.pages[1][1].h)
probe:free()
local frows = {}
for i = 1, per * 2 + 1 do frows[i] = {text = "行 " .. i, callback = function() end} end
local fview = Rows:new{title = "焦点", back = true, rows = frows}
UIManager:show(fview); paint()
per = #fview.pages[1]
local last_rows = #fview.pages[#fview.pages]
fview.selected = {x = 1, y = #fview.layout - 1}
for _ = 2, #fview.pages do fview:onNextPage(); paint() end
assert(last_rows < per, "fixture needs a shorter last page")
local sel = fview.selected
assert(fview.layout[sel.y] and fview.layout[sel.y][sel.x], "focus points at a missing target after a page turn")
assert(pcall(fview.onFocusMove, fview, {0, 1}) and pcall(fview.onFocusMove, fview, {0, -1}), "focus move failed")
fview:close(); paint()
print("PASS focus is normalized after a page turn to a shorter page")

-- 6. Cached row heights follow the screen scale: every row's measured height matches its widget.
local hrows = {}
for i = 1, 40 do hrows[i] = {text = "历史 " .. i, callback = function() end} end
local hview = Rows:new{title = "搜索历史", back = true, rows = hrows}
UIManager:show(hview); paint()
local screen = Device.screen
local orig_scale = screen.scaleBySize
-- Rows grow while the 18 px margins round to the same value, so the inner width is unchanged
-- (as when 900x568 is resized to 900x600): only a scale-aware cache key notices.
screen.scaleBySize = function(s, px)
    if px == 18 then return orig_scale(s, px) end
    return math.floor(orig_scale(s, px) * 1.1 + 0.5)
end
hview:refresh(); paint()
local used = 0
for _, entry in ipairs(hview.pages[hview.page]) do
    assert(entry.h == entry.widget:getSize().h, "stale cached row height after a scale change")
    used = used + entry.h
end
assert(used <= hview._body_h, "rows overflow into the pager")
screen.scaleBySize = orig_scale
-- Adjacent window sizes can keep every rounded scale value (margins, K.px(1000)) while a row
-- height still changes (Large DPI preset: 1200x821 -> 1200x822). Only the geometry key notices.
hview:refresh(); paint()
local orig_height = screen.getHeight
screen.getHeight = function(s) return orig_height(s) + 1 end
screen.scaleBySize = function(s, px)
    if px == 18 or px == 1000 then return orig_scale(s, px) end
    return orig_scale(s, px) + 1
end
hview:rebuild()
for _, entry in ipairs(hview.pages[hview.page]) do
    assert(entry.h == entry.widget:getSize().h, "stale cached row height after an adjacent-size resize")
end
screen.scaleBySize, screen.getHeight = orig_scale, orig_height
hview:rebuild()
hview:close(); paint()
print("PASS row height caches follow the effective screen scale")

-- 7. A comment taller than the viewport is shortened so it never overlaps the pager: a real tap
-- on 下一页 turns the page instead of opening the reply dialog.
local Event = require("ui/event")
local long = string.rep("这是一条非常长的评论正文，用来撑满整块内容区域并越过翻页按钮。", 80)
local replies = 0
local cview = Rows:new{title = "评论", back = true, rows = {
    {text = "甲", value = "1 小时前", body = long, body_lines = 60, callback = function() replies = replies + 1 end},
    {text = "乙", value = "2 小时前", body = "短评论", callback = function() replies = replies + 1 end}}}
UIManager:show(cview); paint()
assert(#cview.pages == 2, "the long comment must fill page 1 alone")
local first = cview.pages[1][1]
assert(first.lines and first.lines < 60, "the long comment was not shortened")
assert(first.widget:getSize().h == first.h and first.h <= cview._body_h, "comment row overflows the viewport")
local nb = cview.next_button.dimen
local tap_y = nb.y + math.floor(nb.h / 3)
UIManager:sendEvent(Event:new("Gesture", {ges = "tap", pos = require("ui/geometry"):new{x = nb.x + math.floor(nb.w / 2), y = tap_y, w = 0, h = 0},
    time = require("ui/time").now()}))
paint()
assert(replies == 0, "a tap on 下一页 opened the comment reply")
assert(cview.page == 2, "a tap on 下一页 did not turn the page")
cview:close(); paint()
print("PASS long comments are shortened to the viewport; the pager keeps its taps")

-- 8. The viewport only takes gestures inside its rectangle: a discovery block taller than the
-- viewport (wide, short windows) must not take taps on 上一页 / 下一页.
local Feed = require("esjleaf.ui.feed")
local Geom = require("ui/geometry")
local picked = 0
local TallFeed = Feed:extend{}
function TallFeed:_units(width, height)
    self._m = self:_metrics(width, height)
    return {{kind = "tall", h = height + K.px(80)}, {kind = "tall", h = height + K.px(80)}}
end
function TallFeed:_build(unit, m)
    local cell = K.tap(require("ui/widget/verticalgroup"):new{align="left", K.text("封面卡片"),
        K.vspace(unit.h), K.rule(m.inner)}, function() picked = picked + 1 end)
    cell.book = {book_id = "tall"}
    return require("ui/widget/verticalgroup"):new{align="left", cell}, {{cell}}
end
local tfeed = TallFeed:new{title = "发现", sections = {{title = "一", kind = "covers", items = {}},
    {title = "二", kind = "covers", items = {}}}}
UIManager:show(tfeed); tfeed:refreshBody(); paint()
assert(tfeed:pageCount() == 2, "fixture needs two pages")
local function tap_at(widget)
    local d = widget.dimen
    UIManager:sendEvent(Event:new("Gesture", {ges = "tap", pos = Geom:new{x = d.x + math.floor(d.w / 2),
        y = d.y + math.floor(d.h / 3), w = 0, h = 0}, time = require("ui/time").now()}))
    paint()
end
tap_at(tfeed.next_button)
assert(picked == 0 and tfeed.page == 2, "a tap on 下一页 went to the oversized card")
tap_at(tfeed.prev_button)
assert(picked == 0 and tfeed.page == 1, "a tap on 上一页 went to the oversized card")
-- Taps inside the viewport still reach the card.
local vp = tfeed._viewport._painted
UIManager:sendEvent(Event:new("Gesture", {ges = "tap", pos = Geom:new{x = vp.x + 10, y = vp.y + 10, w = 0, h = 0},
    time = require("ui/time").now()}))
paint()
assert(picked == 1, "a tap inside the viewport did not reach the card")
-- The first pager pixel row belongs to the pager (Geom:contains includes the bottom edge).
UIManager:sendEvent(Event:new("Gesture", {ges = "tap", pos = Geom:new{x = tfeed.next_button.dimen.x + 10,
    y = vp.y + vp.h, w = 0, h = 0}, time = require("ui/time").now()}))
paint()
assert(picked == 1 and tfeed.page == 2, "a tap on the viewport's bottom edge went to the card")
-- Before the replaced body is painted its widgets sit at (0,0): no gesture may reach them.
tfeed:refreshBody()
UIManager:sendEvent(Event:new("Gesture", {ges = "tap", pos = Geom:new{x = vp.x + 10, y = vp.y + 10, w = 0, h = 0},
    time = require("ui/time").now()}))
assert(picked == 1, "an unpainted body took a gesture")
paint()
tfeed:close(); paint()
print("PASS gestures outside the viewport go to the pager, not to oversized content")

-- KOReader's DPI setting resizes its menus, not these pages.
do
    local display, display_dpi = Device.screen, Device.display_dpi
    Device.display_dpi = display:getDPI()
    local function sizes()
        local out = {}
        for n = 1, 60 do out[#out + 1] = K.px(n) end
        for n = 12, 30 do out[#out + 1] = K.face(n).size end
        out[#out + 1] = K.text("国", {size = 16}):getSize().h
        local button = K.primaryButton and K.primaryButton{text = "继续阅读", width = K.px(200)}
        if button then out[#out + 1] = (button.label_widget or button[1].label_widget).face.size end
        out[#out + 1] = Tokens.cardColumns(display) .. Tokens.gridColumns(display)
        return table.concat(out, " ")
    end
    local before = sizes()
    for _, dpi in ipairs({120, 240, 400}) do
        display:setDPI(dpi)
        assert(sizes() == before, "the DPI setting changed the plugin's pages: " .. dpi)
    end
    Device.display_dpi = nil
    display:setDPI(240)
    assert(Tokens.dpi(display) == 160, "an unknown density took the DPI setting")
    display:setDPI(nil)
    Device.display_dpi = display_dpi
    print("PASS sizes do not follow the DPI setting")
end

TextWidget.new = orig_text
UIManager.setDirty = orig_dirty
print("PASS ui-foundation")
