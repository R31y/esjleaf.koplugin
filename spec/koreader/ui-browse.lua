-- Stage 5.2 browsing screens: shelf grid, continue card, long-press menu, refresh, page jump,
-- notice strip, filters, discovery rows and search. Synthetic fixtures, real native KOReader
-- widgets and real SQLite stores, no network.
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
local Event = require("ui/event")
local Geom = require("ui/geometry")
local K = require("esjleaf.ui.kit")
-- Lays the pages out as on a screen of another density.
local Scale = require("esjleaf.ui.scale")
local Tokens = require("esjleaf.ui.tokens")
local native_px, native_dpi = Scale.px, Tokens.dpi
local function simulateDensity(dpi)
    Scale.px, Tokens.dpi = native_px, native_dpi
    if not dpi then return end
    local factor = (math.min(Device.screen:getWidth(), Device.screen:getHeight()) / 600 + dpi / 160) / 2
    Scale.px = function(n) return math.ceil(n * factor) end
    Tokens.dpi = function() return dpi end
end
local Library = require("esjleaf.ui.library")
local Screens = require("esjleaf.ui.screens")
local App = require("esjleaf.services.application")

local function paint() UIManager:forceRePaint() end
local function top() local e = UIManager._window_stack[#UIManager._window_stack]; return e and e.widget end
local function tap_at(x, y)
    UIManager:sendEvent(Event:new("Gesture", {ges = "tap", pos = Geom:new{x = x, y = y, w = 0, h = 0},
        time = require("ui/time").now()}))
    paint()
end
local function tap(widget)
    local d = assert(widget.dimen, "tap target was not painted")
    tap_at(d.x + math.floor(d.w / 2), d.y + math.floor(d.h / 2))
end
local function find(widget, pred)
    if type(widget) ~= "table" then return nil end
    if pred(widget) then return widget end
    for _, child in ipairs(widget) do
        local found = find(child, pred)
        if found then return found end
    end
end
local function books_list(n, prefix)
    local list = {}
    for i = 1, n do list[i] = {book_id = (prefix or "b") .. i, title = "合成作品 " .. i} end
    return list
end
-- Deferred timers so a test can order network results.
local scheduled = {}
local function run_scheduled() local list = scheduled; scheduled = {}; for _, fn in ipairs(list) do fn() end end
local orig_schedule = UIManager.scheduleIn
local function defer_timers() UIManager.scheduleIn = function(_, _, fn) scheduled[#scheduled+1] = fn end end
local function real_timers() UIManager.scheduleIn = orig_schedule; scheduled = {} end
local function inside(rect, box)
    return rect.x >= box.x and rect.y >= box.y and rect.x + rect.w <= box.x + box.w and rect.y + rect.h <= box.y + box.h
end

-- 1. Text covers in the three selectable styles show the title, stay unloaded (no dithering) and
--    never paint outside their rectangle; focus outlines a card without inverting it.
do
    local TitleJacket = require("esjleaf.ui.title_jacket")
    local long_title = "我被逐出勇者小队后开始在边境种田顺便经营一家书店"
    for _, style in ipairs(TitleJacket.STYLES) do
        K.setJacketStyle(style)
        local slot = K.cover{book_id = "90001", title = "勇者与夏日图书馆", author = "青柳 澪", category = "日轻",
            width = K.px(150), height = K.px(220)}
        if style == "vertical" then
            assert(find(slot, function(w) return w.text == "勇" end) and find(slot, function(w) return w.text == "馆" end),
                "vertical cover lacks title characters")
        else
            assert(find(slot, function(w) return w.text == "勇者与夏日图书馆" end), style .. " cover lacks the title")
        end
        assert(find(slot, function(w) return type(w.text) == "string" and w.text:find("青", 1, true) end), style .. " lacks author")
        assert(not slot:isLoaded(), "text cover must stay unloaded (zero dithering)")
        slot:free()
    end
    K.setJacketStyle("page")
    -- Images fill the frame edge to edge; one that would lose more than a fifth is shown whole.
    do
        local BB = require("ffi/blitbuffer")
        local size
        K.setCoverLoader(function()
            local bb = BB.new(size[1], size[2], BB.TYPE_BB8); bb:fill(BB.COLOR_BLACK); return bb
        end)
        local function edges(w, h)
            size = {w, h}
            local slot = K.cover{path = "esjcover:x", title = "书", width = 122, height = 182}
            local canvas = BB.new(122, 182, BB.TYPE_BB8); canvas:fill(BB.COLOR_WHITE)
            slot:paintTo(canvas, 0, 0)
            local left, top_px = canvas:getPixel(1, 90):getColor8().a, canvas:getPixel(60, 1):getColor8().a
            slot:free(); canvas:free()
            return left, top_px
        end
        for _, dims in ipairs({{300, 450}, {300, 433}, {280, 450}, {60, 90}}) do
            local left, top_px = edges(dims[1], dims[2])
            assert(left < 0x20 and top_px < 0x20, string.format("a %dx%d cover leaves bars: %x %x", dims[1], dims[2], left, top_px))
        end
        local _, square_top = edges(300, 300)
        assert(square_top > 0xC0, "a square cover was cropped instead of shown whole")
        K.setCoverLoader(nil)
    end
    -- Latin letters, digits and full-width punctuation in a vertical title are kept, not dropped.
    local mixed = TitleJacket:new{width = K.px(150), height = K.px(220), style = "vertical", book_id = "9", title = "Re：从零W1⸺"}
    local drawn = {}
    for _, part in ipairs(mixed._parts) do drawn[#drawn + 1] = part.widget.text end
    assert(table.concat(drawn) == "Re：从零W1⸺", "vertical title dropped characters: " .. table.concat(drawn))
    mixed:free()
    local a1 = TitleJacket:new{width = 180, height = 270, book_id = "1700001", title = "书"}
    local a2 = TitleJacket:new{width = 180, height = 270, book_id = "1700001", title = "另一本"}
    assert(a1.bg == a2.bg, "paper tone must follow the book id")
    a1:free(); a2:free()
    local BB = require("ffi/blitbuffer")
    local sentinel = BB.Color8(0xA5) -- not a jacket colour
    local pad = 16
    for _, style in ipairs(TitleJacket.STYLES) do
        for _, dims in ipairs({{17, 19}, {24, 32}, {44, 60}, {60, 90}, {120, 180}, {220, 320}, {270, 395}, {480, 720}}) do
            for _, meta in ipairs({{}, {author = string.rep("很长的作者名\r\n", 12), category = "日轻 · 很长的分类名称"}}) do
                local jw, jh = dims[1], dims[2]
                local canvas = BB.new(jw + 2 * pad, jh + 2 * pad, BB.TYPE_BB8)
                canvas:fill(sentinel)
                local j = TitleJacket:new{width = jw, height = jh, style = style, book_id = "7", title = long_title,
                    author = meta.author, category = meta.category}
                assert(j:getSize().w == jw and j:getSize().h == jh, "cover expanded past requested size")
                j:paintTo(canvas, pad, pad)
                for yy = 0, jh + 2 * pad - 1 do
                    for xx = 0, jw + 2 * pad - 1 do
                        if xx < pad or xx >= pad + jw or yy < pad or yy >= pad + jh then
                            assert(canvas:getPixel(xx, yy):getColor8().a == 0xA5,
                                string.format("%s %dx%d painted outside at (%d,%d)", style, jw, jh, xx - pad, yy - pad))
                        end
                    end
                end
                -- From the smallest lettered size (40×56) the title is drawn; paintTo skips parts that would
                -- cross the edge, so the part must also lie inside the cover.
                local titled = false
                for _, part in ipairs(j._parts) do
                    local ps = part.widget:getSize()
                    local t = part.widget.text
                    if (t == long_title or t == "我") and part.x >= 0 and part.y >= 0
                        and part.x + ps.w <= jw and part.y + ps.h <= jh then titled = true end
                end
                assert(jw < 40 or jh < 56 or titled, string.format("%s %dx%d %s shows no title", style, jw, jh,
                    meta.author and "with credits" or "plain"))
                for _, part in ipairs(j._parts) do
                    assert(not tostring(part.widget.text):find("[\r\n]"), "multi-line author or category")
                end
                j:free()
                canvas:free()
            end
        end
    end
    local lib = Library:new{title = "书架", books = books_list(4)}
    UIManager:show(lib); paint()
    local cell = lib.cells[1]
    local size = cell:getSize()
    cell:onFocus()
    assert(cell.frame.color == K.BLACK and not cell.frame.invert, "focus inverts a cover card")
    assert(cell:getSize().w == size.w and cell:getSize().h == size.h, "focus changes the card size")
    cell:onUnfocus()
    lib:close(); paint()
    print("PASS text covers (书名页/竖排/左下对齐) show the title inside the cover; images fill the frame; cover cards take an outline focus without inversion")
end

-- 2. The continue card sits on page 1 only, keeps the page size, and opens the book.
do
    local opened = 0
    local plain = Library:new{title = "书架", books = books_list(1), reserve_lead = true}
    local per = plain.page_size
    plain:free()
    local lib = Library:new{title = "书架", books = books_list(3 * per), reserve_lead = true,
        lead = {title = "合成作品 7", subtitle = "第 3 章 · 本机离线", ratio = 0.5, callback = function() opened = opened + 1 end}}
    UIManager:show(lib); paint()
    assert(lib.page_size == per, "the continue card changed the page size")
    print(string.format("METRIC %dx%d grid=%dx%d per_page=%d", Device.screen:getWidth(), Device.screen:getHeight(),
        lib.cols, lib.rows, per))
    assert(#lib:visibleBooks() == per and lib.lead_widget, "page 1 lacks the card or books")
    local vp = lib._viewport._painted
    assert(inside(lib.lead_widget.dimen, vp), "continue card leaves the viewport")
    for _, c in ipairs(lib.cells) do
        assert(inside(c.dimen, vp), "a card leaves the viewport on the continue page")
        assert(c.dimen.y >= lib.lead_widget.dimen.y + lib.lead_widget.dimen.h, "a card overlaps the continue card")
        for _, other in ipairs(lib.cells) do
            assert(other == c or not (c.dimen.x < other.dimen.x + other.dimen.w and other.dimen.x < c.dimen.x + c.dimen.w
                and c.dimen.y < other.dimen.y + other.dimen.h and other.dimen.y < c.dimen.y + c.dimen.h), "cards overlap")
        end
    end
    -- Every part of the card lies inside it; a normal window shows the position in the book.
    local side = lib.lead_widget.child[3]
    local side_h = side.dimen.h
    for _, part in ipairs(side) do
        local top_px = part.overlap_offset and part.overlap_offset[2] or 0
        assert(top_px >= 0 and top_px + part:getSize().h <= side_h, "a part of the continue card leaves it")
    end
    assert(lib._body_h < K.px(320) or (lib.lead_gauge and lib.lead_gauge.ratio == 0.5), "position in the book not shown")
    tap(lib.lead_widget)
    assert(opened == 1, "continue card did not open the book")
    lib:onNextPage(); paint()
    assert(lib.page == 2 and lib.lead_widget == nil and #lib:visibleBooks() == per, "card shown beyond page 1")
    lib:close(); paint()
    -- The same book in the card and the grid resolves its cover from one record.
    local same = books_list(4)
    same[2].cover_url = "https://a.example/own.png"
    lib = Library:new{title = "书架", books = same, lead = {title = "x", book = {book_id = same[2].book_id, title = "x"}},
        cover_path = function() end}
    assert(lib.cover_widgets[1].book == same[2], "card and grid resolve different covers for one book")
    lib:free()
    -- Very short bodies: the card is complete or left out, and the books stay on screen.
    for _, logical in ipairs({120, 150, 190, 210, 240, 280}) do
        local short = Library:new{title = "书架", books = books_list(3), reserve_lead = true,
            lead = {title = "合成作品 7", subtitle = "第 3 章", ratio = 0.5, callback = function() end}}
        local body = short:renderBody(Device.screen:getWidth(), K.px(logical))
        assert(body:getSize().h <= K.px(logical), "body of " .. logical .. " px overflows: " .. body:getSize().h)
        if short.lead_widget then
            local parts = short.lead_widget.child[3]
            for _, part in ipairs(parts) do
                local top_px = part.overlap_offset and part.overlap_offset[2] or 0
                assert(top_px >= 0 and top_px + part:getSize().h <= parts.dimen.h, "continue card cut off at " .. logical)
            end
        end
        for _, cell in ipairs(short.cells) do
            local box = cell.child[3]
            assert(box[1]:getSize().h + box[2]:getSize().h <= cell.child[1]:getSize().h, "card text cut off at " .. logical)
        end
        body:free(); short:free()
    end
    print("PASS continue card: page 1 only, same page size, inside the viewport, opens the book")
end

-- 2a. What a card shows: position against the newest chapter on shelves; author, newest chapter and
--     views on listings; a long title keeps its lines inside the cover height.
do
    local list = {
        {book_id = "1", title = "有更新的书", last_viewed_title = "第 80 话", latest_title = "第 86 话", has_update = true},
        {book_id = "2", title = "读完的书", last_viewed_title = "第 26 话", latest_title = "第 26 话"},
        {book_id = "3", title = string.rep("被勇者小队除名的我开了面包店", 6), author = "藤宫 结", latest_title = "第 56 话", views = 53468},
        {book_id = "4", title = "已下载的书", meta = "已下载 24 章", author = "作者"},
        {book_id = "5", title = "记录", chapter_title = "第 3 话", precision = "chapter"},
        {book_id = "6", title = "收藏", chapter_title = "第 9 话"},
    }
    local want = {{"有更新 · 第 86 话", "读到 第 80 话"}, {"读到最新 · 第 26 话"}, {"第 56 话"}, {"已下载 24 章"},
        {"读到 第 3 话"}, {"第 9 话"}}
    for i, book in ipairs(list) do
        local lib = Library:new{title = "书架", books = {book}}
        UIManager:show(lib); paint()
        local cell = lib.cells[1]
        for _, text in ipairs(want[i]) do
            assert(find(cell, function(w) return w.text == text end), "card lacks " .. text)
        end
        local cover, texts = cell.child[1], cell.child[3]
        assert(texts[1]:getSize().h + texts[2]:getSize().h <= cover:getSize().h, "card text runs into its bottom lines")
        lib:close(); paint()
    end
    -- Favorites: "not started" needs both the website and this device to have no position.
    for id, unread in pairs({["1"] = false, ["2"] = true}) do
        local lib = Library:new{title = "书架", tab = "favorites", read_here = {["1"] = true},
            books = {{book_id = id, title = "书", latest_title = "第 9 话"}}}
        UIManager:show(lib); paint()
        local function shows(text) return find(lib.cells[1], function(w) return w.text == text end) ~= nil end
        assert(shows("最新 第 9 话") and shows("还没开始") == unread, "unread label of book " .. id)
        lib:close(); paint()
    end
    print("PASS cards: position, newest chapter, stored chapters; long titles stay inside")
end

-- 3. A prefetched website page appended after the visible screen repaints only the pager;
--    replacing the list keeps the first visible book on screen.
do
    local lib = Library:new{title = "书架", books = books_list(1), on_next = function() end}
    local per = lib.page_size
    lib:free()
    local list = books_list(2 * per)
    lib = Library:new{title = "书架", books = list, on_next = function() end}
    UIManager:show(lib); paint()
    local body, chrome = lib.body_generation, lib.render_generation
    local longer = {}
    for i, b in ipairs(list) do longer[i] = b end
    for i = 1, per do longer[#longer+1] = {book_id = "x" .. i, title = "追加 " .. i} end
    lib:updateBooks(longer); paint()
    assert(lib.body_generation == body and lib.render_generation == chrome, "a prefetch rebuilt the body")
    assert(lib.pager_label.text == "1 / 3+", "pager not updated in place: " .. lib.pager_label.text)
    lib:onNextPage(); paint()
    local first = lib:visibleBooks()[1].book_id
    local shifted = books_list(per, "new")
    for _, b in ipairs(longer) do shifted[#shifted+1] = b end
    lib:updateBooks(shifted); paint()
    assert(lib:visibleBooks()[1].book_id == first and lib.page == 3, "the first visible book left the screen")
    -- A refresh returns new records that look the same (title, last viewed, cover, badge) but
    -- carry a newer chapter: the mounted cards must act on the new records.
    local held
    lib.on_hold = function(book) held = book end
    local renewed = {}
    for i, b in ipairs(shifted) do
        renewed[i] = {book_id = b.book_id, title = b.title, last_viewed_title = "第 1 话", latest_title = "第 10 话"}
    end
    for _, b in ipairs(shifted) do b.last_viewed_title = "第 1 话"; b.latest_title = "第 9 话" end
    lib:refreshBody(); paint()
    body = lib.body_generation
    lib:updateBooks(renewed); paint()
    assert(lib.body_generation ~= body, "replacement records kept the old cards")
    lib.cells[1].hold_callback()
    assert(held and held.latest_title == "第 10 话", "a mounted card acts on the replaced record")
    lib:close(); paint()
    print("PASS prefetch repaints only the pager; list replacement keeps the first visible book")
end

-- 4. The page number opens a tracked jump dialog; a jump keeps the chrome.
do
    local lib = Library:new{title = "书架", books = books_list(60)}
    local dialogs = {}
    lib.open_window = function(w) dialogs[#dialogs+1] = w; UIManager:show(w); return w end
    UIManager:show(lib); paint()
    assert(lib.pager_jump and lib.pager_jump.dimen.h >= K.px(48) - 1, "page number is not a 48 px target")
    tap(lib.pager_jump)
    assert(#dialogs == 1 and top() == dialogs[1], "page number did not open the jump dialog")
    UIManager:close(dialogs[1]); paint()
    local chrome = lib.render_generation
    assert(lib:pageCount() >= 3, "fixture needs three pages")
    assert(lib:goToPage(2) and lib.page == 2 and lib.render_generation == chrome, "jump rebuilt the chrome")
    assert(lib:goToPage(999) and lib.page == lib:pageCount(), "jump is not clamped")
    lib:close(); paint()
    local rows = {}
    for i = 1, 80 do rows[i] = {text = "行 " .. i, callback = function() end} end
    local tracked_screens = Screens.new{app = {}}
    local menu = tracked_screens:menu("目录", rows)
    paint(); tap(menu.pager_jump)
    local jump = top()
    assert(jump ~= menu and jump.getInputText, "jump dialog did not open")
    tracked_screens:exit(); paint()
    for _, entry in ipairs(UIManager._window_stack) do
        assert(entry.widget ~= jump and entry.widget ~= menu, "exit left the jump dialog open")
    end
    print("PASS page number opens a tracked jump dialog; jumps are clamped and keep the chrome")
end

-- 5. The notice strip: appearing rebuilds once, a text change updates in place, the action runs.
do
    local retried = 0
    local lib = Library:new{title = "书架", books = books_list(4)}
    UIManager:show(lib); paint()
    local g = lib.render_generation
    lib:setNotice{text = "离线快照 · 更新于 3 小时前", callback = function() retried = retried + 1 end}; paint()
    assert(lib.render_generation == g + 1 and lib.notice_widget, "notice did not appear")
    local strip = find(lib[1], function(w) return w.notice == true end)
    tap(assert(strip, "notice has no tap target"))
    assert(retried == 1, "notice action did not run")
    g = lib.render_generation
    lib:setNotice{text = "刷新失败，显示的是之前的内容", callback = function() end}; paint()
    assert(lib.render_generation == g and lib.notice_widget.text == "刷新失败，显示的是之前的内容", "text not in place")
    lib:setNotice(nil); paint()
    assert(lib.notice_widget == nil and lib.render_generation == g + 1, "notice did not disappear")
    lib:close(); paint()
    -- A notice that changes the rows per page keeps the first visible book on screen.
    local grid = Library._grid
    local rlib = Library:new{title = "书架", books = books_list(80)}
    rlib._grid = function(self, height)
        local cols = grid(self, height)
        local rows = self.notice and 2 or 3
        self.rows, self.page_size = rows, cols * rows
        return cols, rows
    end
    rlib:refresh()
    UIManager:show(rlib); paint()
    rlib:goToPage(4); paint()
    local shown_first = rlib:visibleBooks()[1].book_id
    local queued = 0
    rlib.on_load_covers = function() queued = queued + 1 end
    defer_timers()
    rlib:setNotice{text = "离线快照"}; paint()
    run_scheduled(); real_timers()
    local visible = false
    for _, b in ipairs(rlib:visibleBooks()) do if b.book_id == shown_first then visible = true end end
    assert(visible, "a notice repack moved the first visible book off screen")
    assert(queued == 1, "a notice repack that changed the page did not requeue its covers")
    rlib:close(); paint()
    -- A repack that turns the shown screen into a trailing partial one keeps it reachable.
    local klib = Library:new{title = "书架", books = books_list(1), on_next = function() end,
        notice = {text = "离线快照"}}
    klib._grid = rlib._grid
    klib:refresh()
    local small = klib.page_size
    local cols = small / 2
    klib.books = books_list(8 * cols)
    klib:refresh()
    UIManager:show(klib); paint()
    klib:goToPage(4); paint()
    local anchor_id = klib:visibleBooks()[1].book_id
    klib:setNotice(nil); paint()
    local seen_anchor = false
    for _, b in ipairs(klib:visibleBooks()) do if b.book_id == anchor_id then seen_anchor = true end end
    assert(seen_anchor, "a full-to-partial repack hid the first visible book")
    klib:close(); paint()
    -- A refresh anchored on the trailing partial screen keeps it until more books arrive.
    local plib = Library:new{title = "书架", books = books_list(1), on_next = function() end}
    local p = plib.page_size
    plib:free()
    plib = Library:new{title = "书架", books = books_list(4 * p), on_next = function() end}
    UIManager:show(plib); paint()
    plib:goToPage(2); paint()
    local fresh = {}
    for i = 1, 2 * p - 1 do fresh[i] = {book_id = "b" .. i, title = "合成作品 " .. i} end
    plib:updateBooks(fresh, nil, true); paint()
    assert(plib.page == 2 and plib:visibleBooks()[1].book_id == "b" .. (p + 1), "the anchored partial screen was hidden")
    -- 下一页 on the partial screen first fills it with the arriving books.
    plib:onNextPage()
    local more = {}
    for i, b in ipairs(fresh) do more[i] = b end
    for i = 2 * p, 3 * p do more[#more+1] = {book_id = "b" .. i, title = "合成作品 " .. i} end
    plib:updateBooks(more); paint()
    assert(plib.page == 2 and plib:visibleBooks()[1].book_id == "b" .. (p + 1) and #plib:visibleBooks() == p,
        "advancing from the partial screen skipped books")
    plib:close(); paint()
    print("PASS notice strip appears once, updates in place, runs its action and disappears")
end

-- 2b. The continue card through the production account store (typed SqlStore methods).
do
    local real = App.accountStoreFor(evidence .. "/lead", "acct-lead")
    local path = evidence .. "/lead-7.epub"
    local fh = assert(io.open(path, "wb")); fh:write("synthetic"); fh:close()
    assert(real:commitPublication({book_id = "7", revision = "rev-7", epub_path = path, title = "合成作品 7", book_title = "合成作品 7",
        author = "A", entries = {{chapter_key = "/forum/7/3.html", title = "第 3 章 旅途", href = "c1.xhtml",
            content_revision = "cr1", spine_index = 1}}}))
    local t = os.time() - 100
    assert(real:saveProgress({book_id = "7", chapter_key = "/forum/7/3.html", local_seq = 1, updated_at = t}))
    -- More recent breakpoints of books whose downloads were removed do not hide the card.
    for _, id in ipairs({"8", "9", "10"}) do
        assert(real:saveProgress({book_id = id, chapter_key = "/forum/" .. id .. "/1.html", local_seq = 9, updated_at = t + 50}))
    end
    local catalog
    local lead_screens = Screens.new{app = {store = App.globalStore(evidence), accountStore = function() return real end,
        readCache = function() return catalog end}}
    local lead = assert(lead_screens:continueLead(), "no continue card with the production store")
    assert(lead.title == "合成作品 7" and lead.subtitle == "第 3 章 旅途 · 本机离线", "lead: " .. lead.subtitle)
    assert(lead.ratio == nil and lead.book.book_id == "7", "position shown without a saved catalog")
    catalog = {entries = {{kind = "volume", title = "卷"}, {chapter_key = "/forum/7/1.html"}, {chapter_key = "/forum/7/2.html"},
        {chapter_key = "/forum/7/3.html"}, {chapter_key = "/forum/7/4.html"}}}
    assert(lead_screens:continueLead().ratio == 0.75, "position in the whole book")
    -- The website read further, seen after the last reading here: offered, and only then.
    do
        local shelf_page = {fetched_at = t + 10, items = {{book_id = "7", precision = "chapter", chapter_key = "/forum/7/4.html"}}}
        catalog.book_id = "7"; catalog.entries[5].title = "第 4 章"
        local pages = {history = shelf_page}
        local plain_read = lead_screens.app.readCache
        lead_screens.app.readCache = function(_, kind) if kind == "detail" then return catalog end; return pages[kind] end
        assert(lead_screens:continueLead().remote == nil, "offered without a way to continue there")
        local continued
        local only_ahead, saved_entry
        lead_screens.continueRemote = function(_, b, o, e) continued, only_ahead, saved_entry = b, o, e end
        local ahead = assert(lead_screens:continueLead().remote, "the website's position is not offered")
        assert(ahead.title == "第 4 章"); ahead.callback(); assert(continued == catalog and only_ahead == "ahead" and saved_entry == catalog.entries[5])
        assert(lead_screens:isAheadOfLocal(catalog, catalog.entries[5]) and not lead_screens:isAheadOfLocal(catalog, catalog.entries[4])
            and not lead_screens:isAheadOfLocal(catalog, catalog.entries[2]), "position against this device")
        shelf_page.fetched_at = t - 10
        assert(lead_screens:continueLead().remote == nil, "a listing older than the last reading was used")
        shelf_page.fetched_at = t + 10; shelf_page.items[1].chapter_key = "/forum/7/2.html"
        assert(lead_screens:continueLead().remote == nil, "an earlier website position was offered")
        pages = {favorites = {fetched_at = t + 10, items = {{book_id = "7", last_viewed_title = "第 4　章 "}}}}
        assert(lead_screens:continueLead().remote, "the favorites title was not matched")
        catalog.entries[2].title = "第 4 章"
        assert(lead_screens:continueLead().remote == nil, "an ambiguous title was matched")
        lead_screens.app.readCache = plain_read
        -- On the card: its own target above the gauge; the rest of the card still continues here.
        local here, there = 0, 0
        local card = Library:new{title = "书架", books = books_list(2), reserve_lead = true, lead = {title = "合成作品 7",
            subtitle = "第 3 章", ratio = 0.5, callback = function() here = here + 1 end,
            remote = {title = "第 4 章", callback = function() there = there + 1 end}}}
        UIManager:show(card); paint()
        if card.lead_hint then
            tap(card.lead_hint); assert(there == 1 and here == 0, "the hint did not open the website position")
        else assert(card._body_h < K.px(400), "no room for the hint in a normal window") end
        card.lead.callback(); assert(here == 1)
        card:close(); paint()
    end
    catalog = nil
    -- Two local books saved in the same second: the later save is the most recent.
    local path12 = evidence .. "/lead-12.epub"
    fh = assert(io.open(path12, "wb")); fh:write("synthetic"); fh:close()
    assert(real:commitPublication({book_id = "12", revision = "rev-12", epub_path = path12, title = "合成作品 12",
        book_title = "合成作品 12", author = "A", entries = {{chapter_key = "/forum/12/1.html", title = "第 1 章",
            href = "c1.xhtml", content_revision = "cr1", spine_index = 1}}}))
    assert(real:saveProgress({book_id = "12", chapter_key = "/forum/12/1.html", local_seq = 5, updated_at = t + 60}))
    assert(real:saveProgress({book_id = "7", chapter_key = "/forum/7/3.html", local_seq = 2, updated_at = t + 60}))
    lead = assert(lead_screens:continueLead())
    assert(lead.title == "合成作品 7", "equal-second tie did not follow save order: " .. lead.title)
    -- Newer breakpoints whose chapter was removed (other chapters still downloaded) are skipped.
    for _, id in ipairs({"20", "21", "22"}) do
        local pth = evidence .. "/lead-" .. id .. ".epub"
        fh = assert(io.open(pth, "wb")); fh:write("synthetic"); fh:close()
        assert(real:commitPublication({book_id = id, revision = "rev-" .. id, epub_path = pth, title = "部分 " .. id,
            book_title = "部分 " .. id, author = "A", entries = {{chapter_key = "/forum/" .. id .. "/2.html", title = "第 2 章",
                href = "c1.xhtml", content_revision = "cr1", spine_index = 1}}}))
        assert(real:saveProgress({book_id = id, chapter_key = "/forum/" .. id .. "/1.html", local_seq = 1, updated_at = t + 90}))
    end
    lead = assert(lead_screens:continueLead(), "removed chapters hid the continue card")
    assert(lead.title == "合成作品 7", "a breakpoint without its chapter was offered: " .. lead.title)
    print("PASS continue card reads the production account store (bounded recent progress)")
end

-- Synthetic app around real SQLite stores: scripted network results, local progress and EPUB.
local global = App.globalStore(evidence)
local epub_path = evidence .. "/continue.epub"
local f = assert(io.open(epub_path, "wb")); f:write("synthetic"); f:close()
local progress = {book_id = "7", chapter_key = "/forum/7/3.html", rend_id = "r7"}
local account_store = {
    getProgress = function(_, id) return id == "7" and progress or nil end,
    listRecentProgress = function() return {progress} end,
    listPublications = function(_, id)
        if id ~= "7" then return {} end
        return {{book_id = "7", rend_id = "r7", epub_path = epub_path, book_title = "合成作品 7",
            entries = {{chapter_key = "/forum/7/3.html", title = "第 3 章 旅途"}}}}
    end,
    getSearchHistory = function() return {} end,
    setSearchHistory = function() return true end,
}
local results = {}
local app = {store = global}
function app:account() return {account_key = "acct-browse", auth_state = "AUTHENTICATED"} end
function app:accountStore() return account_store end
function app:readCache(kind, key)
    local r = results["cache:" .. kind]
    if type(r) == "function" then return r(key) end
    return r
end
function app:cached(kind, key) local r = results[kind]; if type(r) == "function" then return r(key) end; return r and r[1], r and r[2] end
local screens = Screens.new{app = app}
screens.loadCovers = function() end
function screens:task(fn, done) local ok, e = pcall(fn); if not ok then io.stderr:write(tostring(e) .. "\n") end; if done then done(ok) end; assert(ok, e) end

-- 6. Shelf root: search, refresh, close; continue card from local progress; long-press menu.
do
    results["cache:favorites"] = {items = books_list(20), fetched_at = os.time()}
    local view = assert(screens:bookList("favorites"))
    paint()
    local keys = {}
    for _, a in ipairs(view.actions) do keys[#keys+1] = a.key or a.text end
    assert(table.concat(keys, ",") == "搜索,refresh,close", "shelf actions: " .. table.concat(keys, ","))
    assert(view.lead and view.lead.title == "合成作品 7" and view.lead.subtitle:find("第 3 章 旅途", 1, true),
        "continue card does not show the local breakpoint")
    -- A continue book listed on the next page is fetched once, with the visible books; its cover
    -- follows the live URL index, like the grid.
    do
        local lead_before, load_before = view.lead, screens.loadCovers
        local ahead = view.books[view.page_size + 1]
        view.lead = {title = ahead.title, book = {book_id = ahead.book_id, title = ahead.title}}
        local pending, priorities
        screens.loadCovers = function(_, list, _, _, tiers) pending, priorities = list, tiers end
        view.on_load_covers(view:visibleBooks(), view)
        local times = 0
        for _, b in ipairs(pending) do if b.book_id == ahead.book_id then times = times + 1 end end
        assert(times == 1 and priorities[ahead.book_id] == 1, "the continue cover lost its place among visible covers")
        local covers = screens:coverService()
        covers:rememberUrls({[ahead.book_id] = "https://a.example/1.png"})
        view.cover_path(view.lead.book)
        covers:rememberUrls({[ahead.book_id] = "https://b.example/2.png"})
        assert(covers:urlFor(view.lead.book) == "https://b.example/2.png", "the continue cover kept an old URL")
        view.lead, screens.loadCovers = lead_before, load_before
    end
    local detail_opened
    view.on_select = function(book) detail_opened = book.book_id end
    local menu = screens:bookMenu({book_id = "7", title = "合成作品 7", has_update = true}, view, "favorites")
    paint()
    local texts = {}
    for _, item in ipairs(menu.items) do texts[#texts+1] = item.text end
    assert(table.concat(texts, ",") == "继续阅读,看新章节,目录,下载,评论,标为已读", "menu: " .. table.concat(texts, ","))
    tap(menu.head_widget); paint()
    assert(detail_opened == "7" and top() ~= menu, "the panel head did not open the detail page")
    local menu2 = screens:bookMenu({book_id = "9", title = "无进度"}, view, "local"); paint()
    texts = {}
    for _, item in ipairs(menu2.items) do texts[#texts+1] = item.text end
    assert(table.concat(texts, ","):find("^开始阅读,"), "menu offers 继续阅读 without progress")
    -- The panel stands at the bottom, every line inside the screen; a tap above it only closes it.
    local W, H = Device.screen:getWidth(), Device.screen:getHeight()
    local panel = menu2.frame.dimen
    assert(panel.x == 0 and panel.w == W and panel.y + panel.h == H and panel.y > 0, "the panel is not at the bottom")
    for i, row in ipairs(menu2.rows) do
        assert(inside(row.dimen, Geom:new{x = 0, y = panel.y, w = W, h = panel.h}), "panel line " .. i .. " outside")
        assert(row.dimen.h >= K.px(28), "panel line " .. i .. " is too low")
    end
    local shelf_page, opened_before = view.page, detail_opened
    UIManager:sendEvent(Event:new("Gesture", {ges = "tap", pos = Geom:new{x = math.floor(W / 2), y = panel.y - K.px(8), w = 0, h = 0},
        time = require("ui/time").now()})); paint()
    assert(menu2.closed and top() ~= menu2 and view.page == shelf_page and detail_opened == opened_before,
        "a tap above the panel did more than close it")
    -- Read on the website only: continuing goes there.
    do
        local site_book = {book_id = "31", title = "网站在读", last_viewed_title = "第 5 话", latest_title = "第 5 话"}
        local continued
        local with, before = screens.withDetail, screens.continueRemote
        screens.withDetail = function(_, b, fn) fn({book_id = b.book_id, entries = {}}) end
        local mode
        screens.continueRemote = function(_, d, m) continued, mode = d.book_id, m end
        local panel3 = screens:bookMenu(site_book, view, "favorites"); paint()
        assert(panel3.items[1].text == "继续阅读" and panel3.items[1].value == "第 5 话", "website position missing in the panel")
        assert(find(panel3.head_widget, function(w) return w.text == "读到最新 · 第 5 话" end), "the panel head lacks the position")
        local updated = screens:bookMenu({book_id = "32", title = "书", author = "作者", last_viewed_title = "第 5 话", latest_title = "第 6 话",
            has_update = true}, view, "favorites"); paint()
        assert(find(updated.head_widget, function(w) return w.text == "有更新 · 第 6 话" end), "the panel head lacks the update")
        updated:close(); paint()
        tap(panel3.rows[1])
        assert(continued == "31" and mode == "unread" and panel3.closed, "continue did not use the website's position")
        -- The position on this device could not be read: that is not "never read".
        local real_progress = account_store.getProgress
        account_store.getProgress = function() return nil, {code = "STORAGE_BUSY"} end
        local panel4 = screens:bookMenu(site_book, view, "favorites"); paint()
        local here
        local real_local = screens.continueLocal
        screens.continueLocal = function() here = true end
        continued = nil
        tap(panel4.rows[1])
        assert(here and continued == nil, "an unreadable local position was replaced by the website's")
        account_store.getProgress = real_progress
        -- Without a saved catalog, a downloaded book opens and lists its chapters without a request.
        here = nil
        local listed
        local real_keys, chapters = screens.downloadedKeys, screens.downloadedChapters
        screens.downloadedKeys = function() return {["/forum/33/1.html"] = true} end
        screens.downloadedChapters = function(_, b) listed = b.book_id end
        screens.withDetail = function() error("the website was asked for the catalog") end
        local local_book = {book_id = "33", title = "离线书", meta = "已下载 1 章", publications = {{entries = {}}}}
        local panel5 = screens:bookMenu(local_book, view, "local"); paint()
        assert(panel5.items[1].text == "开始阅读"); tap(panel5.rows[1]); assert(here, "offline start")
        panel5 = screens:bookMenu(local_book, view, "local"); paint()
        assert(panel5.items[2].text == "目录"); tap(panel5.rows[2]); assert(listed == "33", "offline chapter list")
        -- Offline with a saved catalog: the first chapter that is on this device, not chapter 1.
        do
            local plain_cache, plain_read, offline, read_key = app.readCache, screens.read, true, nil
            local cached_detail = {book_id = "33", entries = {{kind = "chapter", chapter_key = "/forum/33/1.html", title = "一"},
                {kind = "chapter", chapter_key = "/forum/33/2.html", title = "二"}}}
            app.readCache = function(_, kind) return kind == "detail" and cached_detail or nil end
            screens.downloadedKeys = function() return {["/forum/33/2.html"] = true} end
            screens.isOffline = function() return offline end
            screens.read = function(_, _, list) read_key = list[1].chapter_key end
            panel5 = screens:bookMenu(local_book, view, "local"); paint(); tap(panel5.rows[1])
            assert(read_key == "/forum/33/2.html", "offline start tried a chapter that is not here")
            offline, here, read_key = false, nil, nil
            panel5 = screens:bookMenu(local_book, view, "local"); paint(); tap(panel5.rows[1])
            assert(here and read_key == nil, "online start does not begin with the first chapter")
            app.readCache, screens.read, screens.isOffline = plain_cache, plain_read, nil
        end
        -- Menu closes the panel like any KOReader dialog.
        local panel6 = screens:bookMenu(local_book, view, "local"); paint()
        local dismiss = panel6.key_events.Close[1][1]
        assert(dismiss[#dismiss] == (Device:hasFewKeys() and "Left" or "Menu"), "dismiss keys")
        panel6:close(); paint()
        screens.continueLocal, screens.downloadedKeys, screens.downloadedChapters = real_local, real_keys, chapters
        screens.withDetail, screens.continueRemote = with, before
    end

    -- Search and refresh are icons in a square target; the refresh icon is the plugin's own file.
    local refresh_btn = view.action_buttons.refresh
    assert(refresh_btn.icon and not refresh_btn.text, "refresh is not an icon")
    assert(tostring(refresh_btn.label_widget.file):match("/esjleaf/ui/icons/refresh%.svg$"), "refresh icon file")
    local lfs = require("libs/libkoreader-lfs")
    assert(lfs.attributes(refresh_btn.label_widget.file, "mode") == "file", "refresh icon missing")
    -- × is drawn with the same stroke as the other two icons, so the three read as one set.
    local close_btn = view.action_buttons.close
    assert(close_btn.icon and tostring(close_btn.label_widget.file):match("/esjleaf/ui/icons/close%.svg$"), "close is not an icon")
    assert(lfs.attributes(close_btn.label_widget.file, "mode") == "file", "close icon missing")
    local icons = 0
    for _, b in pairs(view.action_buttons) do if b.icon then icons = icons + 1 end end
    for _, row in ipairs(view.layout) do for _, w in ipairs(row) do
        if w.icon == "appbar.search" then icons = icons + 1 end end end
    assert(icons >= 2, "search is not an icon")
    -- 7. A failed refresh keeps the shelf and its page, and says so; a retry updates in place.
    view:onNextPage(); paint()
    local page, first = view.page, view:visibleBooks()[1].book_id
    results.favorites = {nil, {code = "TIMEOUT"}}
    view.action_buttons.refresh.callback(); paint()
    assert(screens.library == view and not view.closed, "a failed refresh replaced the shelf")
    assert(view.notice and view.notice.text == "刷新失败，显示的是之前的内容", "failed refresh has no notice")
    assert(view.page == page and view:visibleBooks()[1].book_id == first, "a failed refresh moved the shelf")
    -- A second failure only updates the strip in place (no clear-then-show repack).
    local g = view.render_generation
    view.action_buttons.refresh.callback(); paint()
    assert(view.render_generation == g and view.notice, "a repeated failure rebuilt the shelf twice")
    local fresh = books_list(20)
    table.insert(fresh, 1, {book_id = "new", title = "新收藏"})
    results.favorites = {{items = fresh, fetched_at = os.time()}}
    local strip = find(view[1], function(w) return w.notice == true end)
    tap(assert(strip, "failed refresh notice is not tappable"))
    assert(screens.library == view and view.notice == nil, "retry did not clear the notice in place")
    local still = false
    for _, b in ipairs(view:visibleBooks()) do if b.book_id == first then still = true end end
    assert(#view.books == 21 and still, "retry lost the reading position")
    -- An offline fallback leaves a longer open list untouched; a successful refresh replaces it.
    local longer = {}
    for i, b in ipairs(view.books) do longer[i] = b end
    for i = 1, 40 do longer[#longer+1] = {book_id = "more" .. i, title = "后续 " .. i} end
    view:updateBooks(longer); view:goToPage(view:pageCount()); paint()
    local last = view:visibleBooks()[1].book_id
    -- The cached first page differs from the open list: an offline fallback must not touch it.
    results.favorites = {{items = books_list(5, "cached"), fetched_at = os.time() - 7200, cache_state = "offline"}}
    view.action_buttons.refresh.callback(); paint()
    assert(#view.books == #longer and view.books[1] == longer[1] and view.notice and view.notice.text == "离线快照 · 更新于 2 小时前",
        "an offline refresh replaced the longer list")
    local _ = last
    -- A successful refresh is authoritative: the fresh first page replaces the list, pagination
    -- restarts from its cursor, and the reader returns to page 1 when the book shown first is gone.
    results["cache:favorites"] = nil
    local first_page = books_list(40, "f")
    local second_page = {{book_id = "moved", title = "移到第二页", last_viewed_title = "第 1 话", latest_title = "第 10 话",
        has_update = true}}
    results.favorites = function(key)
        if key == "nil" then return {items = first_page, next_cursor = "/p2", fetched_at = os.time()} end
        return {items = second_page, fetched_at = os.time()}
    end
    -- The open list holds an older record of the book that moved to the second website page.
    local open = books_list(60, "o")
    open[#open+1] = {book_id = "moved", title = "移到第二页", last_viewed_title = "第 1 话", latest_title = "第 9 话", has_update = true}
    view:updateBooks(open); view:goToPage(view:pageCount()); paint()
    assert(view.page > 2, "fixture needs a deep page")
    view.action_buttons.refresh.callback(); paint()
    assert(view.notice == nil and view.page == 1, "refresh did not restart at page 1")
    for _, b in ipairs(view.books) do assert(b.book_id ~= "moved", "a stale record survived the refresh") end
    -- Page forward through the real cursor. Its page was cached 13 hours ago with an older
    -- chapter; the background revalidation brings the newer one onto the mounted card.
    results["cache:favorites"] = function(key)
        if key == "/p2" then
            return {items = {{book_id = "moved", title = "移到第二页", last_viewed_title = "第 1 话", latest_title = "第 9 话",
                has_update = true}}, fetched_at = os.time() - 13 * 3600, cache_state = "cached"}
        end
    end
    defer_timers()
    while view.page < view:pageCount() do view:onNextPage(); paint() end
    view:onNextPage(); paint()
    run_scheduled(); run_scheduled(); real_timers()
    results["cache:favorites"] = nil
    paint()
    local moved
    for n, b in ipairs(view.books) do if b.book_id == "moved" then moved = n end end
    assert(moved and view.books[moved].latest_title == "第 10 话", "the next website page lost the updated record")
    view:goToPage(math.ceil(moved / view.page_size)); paint()
    local cell
    for _, c in ipairs(view.cells) do if c.book.book_id == "moved" then cell = c end end
    cell.hold_callback(); paint()
    local sheet = top()
    for i, item in ipairs(sheet.items) do if item.text == "标为已读" then tap(sheet.rows[i]) end end
    paint()
    assert((global:getSeenUpdates() or {}).moved == "第 10 话", "marked an outdated chapter as read")
    -- A refresh that lists the same chapter again keeps the badge cleared.
    first_page = {{book_id = "moved", title = "移到第二页", last_viewed_title = "第 1 话", latest_title = "第 10 话", has_update = true}}
    view.action_buttons.refresh.callback(); paint()
    assert(view.books[1].book_id == "moved" and view.books[1].has_update == false, "refresh resurrected a read update badge")
    -- A terminal empty response proves the list is empty.
    results.favorites = {{items = {}, fetched_at = os.time()}}
    view.action_buttons.refresh.callback(); paint()
    assert(#view.books == 0, "a refresh kept books the website no longer lists")
    screens:exit(); paint()
    assert(not screens:hasOpenWindows(), "exit left browsing windows")
    screens.exiting = false
    print("PASS shelf: search/refresh/× actions, continue card from local progress, long-press menu, failed refresh keeps the shelf")
end

-- 7c. Background revalidation of a shelf: a shorter fresh first page replaces an untouched cached
--     list; a restored list with appended pages keeps its length but takes the fresh records.
do
    local old = os.time() - 13 * 3600
    local function rec(id, chapter) return {book_id = id, title = "书 " .. id, last_viewed_title = "第 1 话",
        latest_title = chapter, has_update = true} end
    results["cache:history"] = function(key) if key == "nil" then return {items = {rec("B", "第 9 话"), rec("C", "第 3 话")}, fetched_at = old} end end
    results.history = {{items = {rec("B", "第 10 话")}, fetched_at = os.time()}}
    defer_timers()
    local view = assert(screens:bookList("history"))
    run_scheduled(); run_scheduled(); real_timers(); paint()
    assert(#view.books == 1 and view.books[1].latest_title == "第 10 话", "a shorter fresh first page was discarded")
    view.cells[1].hold_callback(); paint()
    for _, item in ipairs(top().items) do if item.text == "标为已读" then item.callback() end end
    top():close()
    paint()
    assert((global:getSeenUpdates() or {}).B == "第 10 话", "marked an outdated chapter as read")
    view:close(); paint()
    -- Restored extended list: append a second website page, close, reopen from the old cache.
    local first = {}
    for i = 1, 30 do first[i] = rec("h" .. i, "第 1 话") end
    first[1] = rec("D", "第 4 话")
    results["cache:history"] = function(key)
        if key == "nil" then return {items = first, next_cursor = "/h2", fetched_at = old} end
    end
    results.history = function(key)
        if key == "/h2" then return {items = {rec("E", "第 2 话")}, fetched_at = os.time()} end
        local renewed = {}
        for i, b in ipairs(first) do renewed[i] = b end
        renewed[1] = rec("D", "第 5 话")
        return {items = renewed, next_cursor = "/h2", fetched_at = os.time()}
    end
    screens.root_states = nil
    defer_timers()
    view = assert(screens:bookList("history"))
    scheduled = {}
    -- Large screens prefetch the next website page as soon as one screen holds the whole page.
    if not view.extended then view.on_next(view, true); paint() end
    real_timers()
    local count = #view.books
    assert(count == 31 and view.extended, "fixture did not append the second website page")
    view:close(); paint()
    defer_timers()
    local reopened = assert(screens:bookList("history"))
    assert(#reopened.books == count and reopened.extended, "the extended list was not restored")
    run_scheduled(); run_scheduled(); real_timers(); paint()
    assert(#reopened.books == count, "a first-page revalidation shortened the extended list")
    local d
    for _, b in ipairs(reopened.books) do if b.book_id == "D" then d = b end end
    assert(d and d.latest_title == "第 5 话", "the extended list kept a stale record")
    reopened:close(); paint()
    -- The list changes (an append) while the first-page revalidation is in flight: the fresh
    -- records still replace the stale ones.
    screens.root_states = nil
    first[1] = rec("D", "第 4 话")
    results.history = function(key)
        if key == "/h2" then return {items = {rec("F", "第 1 话")}, next_cursor = "/h3", fetched_at = os.time()} end
        local renewed = {}
        for i, b in ipairs(first) do renewed[i] = b end
        renewed[1] = rec("D", "第 6 话")
        renewed[1].cover_url = "https://covers.invalid/d6.png"
        return {items = renewed, next_cursor = "/h2", fetched_at = os.time()}
    end
    defer_timers()
    local moving = assert(screens:bookList("history"))
    local pending = scheduled; scheduled = {}
    if moving.on_next and not moving.extended then moving.on_next(moving, true) end
    assert(moving.extended, "fixture did not append during the revalidation")
    for _, fn in ipairs(pending) do fn() end
    run_scheduled(); real_timers(); paint()
    d = nil
    for _, b in ipairs(moving.books) do if b.book_id == "D" then d = b end end
    assert(d and d.latest_title == "第 6 话", "a revalidation after an append kept a stale record")
    -- The next website page builds on the reconciled list, not on the one captured before.
    local inner = results.history
    results.history = function(key)
        if key == "/h3" then return {items = {rec("G", "第 1 话")}, fetched_at = os.time()} end
        return inner(key)
    end
    moving.on_next(moving, true); paint()
    d = nil
    for n, b in ipairs(moving.books) do if b.book_id == "D" then d = b; moving:goToPage(math.ceil(n / moving.page_size)) end end
    assert(d and d.latest_title == "第 6 话" and d.cover_url == "https://covers.invalid/d6.png", "an append resurrected a reconciled record")
    paint()
    for _, c in ipairs(moving.cells) do if c.book.book_id == "D" then c.hold_callback() end end
    paint()
    for _, item in ipairs(top().items) do if item.text == "标为已读" then item.callback() end end
    top():close()
    paint()
    assert((global:getSeenUpdates() or {}).D == "第 6 话", "marked a superseded chapter as read")
    moving:close(); paint()
    results["cache:history"], results.history = nil, nil
    print("PASS shelf revalidation: shorter fresh page accepted, extended list reconciled by record")
end

-- 7d. Clearing a badge on reused records rebuilds the cards; a refresh recomputes the continue card.
do
    local shelf = {}
    for i = 1, 30 do shelf[i] = {book_id = "r" .. i, title = "书 " .. i, latest_title = "第 2 话", has_update = i == 1} end
    results["cache:favorites"] = function(key) if key == "nil" then return {items = shelf, next_cursor = "/r2", fetched_at = os.time()} end end
    -- Books with an update come first, per website page; the site's order is one choice away.
    do
        local function shelf_books(prefix, updated)
            local list = {}
            for i = 1, 4 do list[i] = {book_id = prefix .. i, title = prefix .. i, latest_title = "9", last_viewed_title = updated[i] and "8" or "9",
                has_update = updated[i] or false} end
            return list
        end
        local function ids(v) local o = {}; for i, b in ipairs(v.books) do o[i] = b.book_id end; return table.concat(o, " ") end
        local restore_favorites, restore_states = results.favorites, screens.root_states
        screens.root_states = nil
        results.favorites = function() return {items = shelf_books("s", {[2] = true, [4] = true}), fetched_at = os.time()} end
        local sorted = screens:bookList("favorites", nil, nil, nil, true); paint()
        sorted = sorted or screens.library
        assert(ids(sorted) == "s2 s4 s1 s3", "updates are not first: " .. ids(sorted))
        local merged = screens:books("x", {items = shelf_books("u", {[3] = true}), fetched_at = os.time()}, nil,
            {sort = "updates", previous_books = sorted.books, title = "x"}); paint()
        assert(ids(merged) == "s2 s4 s1 s3 u3 u1 u2 u4", "a later website page moved earlier books: " .. ids(merged))
        merged:close(); paint()
        assert(global:setPreferences({shelf_sort = "site"}))
        local site = screens:books("x", {items = shelf_books("s", {[2] = true, [4] = true}), fetched_at = os.time()}, nil,
            {sort = screens:shelfSort(), title = "x"}); paint()
        assert(ids(site) == "s1 s2 s3 s4", "site order: " .. ids(site))
        -- Choosing an order drops the list saved when it was last used.
        screens:rootState("favorites", {sort = "updates", books = {}, fetched_at = os.time()})
        local list_books, asked = screens.bookList, nil
        screens.bookList = function(_, kind) asked = kind end
        local sheet = screens:chooseShelfSort(); paint()
        assert(sheet.buttons[2][1].text:find("收藏顺序", 1, true) and sheet.buttons[2][1].font_bold, "current order not marked")
        sheet.buttons[1][1].callback(); paint()
        screens.bookList = list_books
        assert(asked == "favorites" and screens:shelfSort() == "updates" and screens:rootState("favorites") == nil,
            "an old list survived the change of order")
        site:close(); paint()
        assert(global:setPreferences({shelf_sort = "updates"}))
        results.favorites, screens.root_states = restore_favorites, restore_states
    end
    results.favorites = function() return {items = {{book_id = "r99", title = "末尾"}}, next_cursor = "/r3", fetched_at = os.time()} end
    screens.root_states = nil
    local recent = account_store.listRecentProgress
    account_store.listRecentProgress = function() return {} end
    local view = assert(screens:bookList("favorites")); paint()
    assert(view.lead == nil, "fixture starts without a continue card")
    global:setSeenUpdate("r1", "第 2 话")
    local body = view.body_generation
    view.on_next(view, false); paint()
    assert(view.books[1].has_update == false and view.body_generation ~= body, "a cleared badge stayed painted")
    -- A reconciliation that clears a badge on a reused visible record rebuilds the cards too.
    view.books[2].has_update = true
    view:refreshBody(); paint()
    global:setSeenUpdate("r2", "第 2 话")
    body = view.body_generation
    screens:reconcileBooks(view, {}); paint()
    assert(view.books[2].has_update == false and view.body_generation ~= body, "reconciliation left a cleared badge painted")
    -- A badge cleared on an off-screen record does not repaint the visible cards.
    local off = view.books[#view.books]
    off.has_update, off.latest_title = true, "第 3 话"
    global:setSeenUpdate(off.book_id, "第 3 话")
    body = view.body_generation
    screens:reconcileBooks(view, {}); paint()
    assert(off.has_update == false and view.body_generation == body, "an off-screen badge rebuilt the visible cards")
    account_store.listRecentProgress = recent
    results["cache:favorites"] = nil
    results.favorites = function() return {items = shelf, fetched_at = os.time()} end
    view.action_buttons.refresh.callback(); paint()
    assert(view.lead and view.lead.title == "合成作品 7", "a refresh did not recompute the continue card")
    screens:exit(); paint(); screens.exiting = false
    results.favorites = nil
    print("PASS reused records with cleared badges rebuild; refresh recomputes the continue card")
end

-- 8. Discovery pages by row: headings stay with their first row, measured heights match the
--    built rows, only the current page decodes covers, ranking and update lines are 44 px targets.
do
    local Feed = require("esjleaf.ui.feed")
    local decodes = 0
    local BB = require("ffi/blitbuffer")
    K.setCoverLoader(function() decodes = decodes + 1; local bb = BB.new(30, 45, BB.TYPE_BB8); bb:fill(BB.COLOR_BLACK); return bb end)
    local items = books_list(12)
    for _, b in ipairs(items) do b.latest_title = "第 9 话"; b.views = 12345 end
    local feed = Feed:new{title = "发现", cover_path = function() return "img" end, sections = {
        {title = "热门推荐", items = items, on_more = function() end},
        {title = "最新更新 · 翻译", kind = "list", items = items, on_more = function() end},
        {title = "上周最热门", kind = "rank", items = items, on_more = function() end},
        {title = "热门推荐 二", items = items},
        {title = "上周最热门 二", kind = "rank", items = items}}}
    UIManager:show(feed); paint()
    assert(feed:pageCount() >= 2, "feed fixture needs two pages")
    local function check_page()
        local units = feed.pages[feed.page]
        assert(units[#units].kind ~= "heading", "a heading ends the page alone")
        local used = 0
        for _, u in ipairs(units) do
            assert(u.widget:getSize().h == u.h, string.format("%s measured %d, built %d", u.kind, u.h, u.widget:getSize().h))
            used = used + u.h
        end
        assert(used <= feed._body_h, "rows overflow the viewport")
        for _, c in ipairs(feed.cells) do
            if not c.cover_widget then assert(c.dimen.h >= K.px(44) - 1, "a ranking or update line is below 44 px") end
        end
        assert(decodes == #feed.cover_widgets, "decoded covers outside the current page: " .. decodes .. " vs " .. #feed.cover_widgets)
    end
    check_page()
    for _ = 2, feed:pageCount() do decodes = 0; feed:onNextPage(); paint(); check_page() end
    feed:close(); paint()
    -- Whatever the page height, a heading never ends a page and no unit is lost.
    for height = 30, 130 do
        local units = {}
        for n = 1, 9 do units[n] = n % 3 == 1 and {kind = "heading", h = 10, joined = true} or {kind = "list", h = 20} end
        local count = 0
        for _, page in ipairs(Feed:_paginate(units, height)) do
            assert(page[#page].kind ~= "heading", "a heading ends a page at height " .. height)
            count = count + #page
        end
        assert(count == 9, "pagination lost a unit at height " .. height)
    end
    -- Narrow, short and single-book blocks: the title always has room, nothing gets a negative size.
    for _, w in ipairs({110, 160, 240, 400}) do
        for _, h in ipairs({120, 200, 320, 600}) do
            for _, amount in ipairs({1, 2, 12}) do
                local picks = {}
                for i = 1, amount do picks[i] = items[i] end
                local small = Feed:new{title = "发现", sections = {{title = "热门推荐", items = picks},
                    {title = "最新更新", kind = "list", items = items}}}
                local body = small:renderBody(K.px(w), K.px(h))
                local where = string.format(" at %dx%d with %d books", w, h, amount)
                local unit = small.pages[1][2]
                local fm = unit.metrics
                assert(fm.cover_h > 0 and fm.right_w > 2 * small._m.border, "no room beside the featured cover" .. where)
                assert(fm.text_h >= small._m.title_h, "the featured title has no room" .. where)
                assert(fm.count == #unit.items - 1 and (fm.count == 0 or fm.small_w > 0), "small covers" .. where)
                assert(unit.widget:getSize().h == unit.h, "featured height" .. where)
                assert(find(unit.widget, function(x) return x.text == picks[1].title end), "title missing" .. where)
                body:free(); small:free()
            end
        end
    end
    -- A strip that comes or goes repacks the pages: the shown covers are queued again.
    do
        local queued
        local strip_feed = Feed:new{title = "发现", sections = {{title = "热门推荐", items = items}},
            progress_strip = {text = "下载中", ratio = 0.5}, on_load_covers = function(list) queued = list end}
        UIManager:show(strip_feed); paint()
        for _, change in ipairs({function() strip_feed:setProgressStrip(nil) end,
            function() strip_feed:setNotice{text = "离线快照"} end, function() strip_feed:setNotice(nil) end}) do
            queued = nil
            defer_timers(); change(); run_scheduled(); real_timers()
            assert(queued == strip_feed:visibleBooks(), "a repacked discovery page did not queue its covers")
        end
        strip_feed:close(); paint()
    end
    -- The pager question is asked with one height, also where a high DPI setting leaves less than
    -- the minimum body; every section still renders there.
    do
        local screen = Device.screen
        local w, h = screen:getWidth(), screen:getHeight()
        local clamped = 0
        for logical = 160, 280, 4 do
            simulateDensity(math.floor((2 * h / logical - math.min(w, h) / 600) * 160))
            local asked = {}
            local short = Feed:new{title = "发现", sections = {{title = "热门推荐", items = items},
                {title = "最新更新", kind = "list", items = items}, {title = "上周最热门", kind = "rank", items = items}},
                needsPager = function(_, _, height) asked[#asked+1] = height; return true end}
            short:refreshBody()
            for _, height in ipairs(asked) do
                assert(height == asked[1], "rebuild and refreshBody disagree on the page height at " .. logical)
            end
            if short._body_h + short._pager_h ~= short._full_body_h then clamped = clamped + 1 end
            short:free()
        end
        simulateDensity(nil)
        assert(clamped > 0, "fixture never reached the minimum body height")
    end
    -- The three production sections share one screen on a portrait Kindle, also while the download
    -- strip is shown; the small covers fill the space beside the featured one.
    local sections = {{title = "热门推荐", items = items}, {title = "最新更新 · 翻译", kind = "list", items = items},
        {title = "上周最热门", kind = "rank", items = items}}
    local sw, sh = Device.screen:getWidth(), Device.screen:getHeight()
    for _, strip in ipairs({false, {text = "下载中", ratio = 0.5}}) do
        local one = Feed:new{title = "发现", nav = {active = "discover", items = {{key = "discover", text = "发现", callback = function() end}}},
            progress_strip = strip or nil, sections = sections}
        UIManager:show(one); paint()
        if sh > sw then
            assert(one:pageCount() == 1, "discovery needs a second page" .. (strip and " with the download strip" or ""))
            assert(one._pager_h == 0, "a single discovery page keeps an empty pager strip")
        end
        local hm = one._m
        if one:pageCount() > 1 and one._body_h >= 2 * hm.head_h + hm.list_h + K.px(150 + 16) then
            assert(#one.pages[1] >= 4, "the featured block leaves the rest of page 1 empty")
        end
        local fm = one.pages[1][2].metrics
        assert(fm.count * fm.small_w + (fm.count - 1) * K.px(8) <= fm.right_w, "small covers overrun the row")
        local vp = one._viewport._painted
        for _, c in ipairs(one.cells) do assert(inside(c.dimen, vp), "a discovery target leaves the viewport") end
        assert(one.cells[1].book == items[1] and one.cells[2].book == items[2], "featured order")
        one:close(); paint()
    end
    K.setCoverLoader(nil)
    print("PASS discovery: row pagination, headings kept with a row, exact heights, current-page decodes only, 44 px lines")
end


-- 9. Discovery: a stale cache that refreshes offline keeps the sections and shows the snapshot
--    age; a failed manual refresh keeps them and says so.
do
    local sections = {{title = "熱門推薦", items = books_list(4)}, {title = "上週最熱門", kind = "rank", items = books_list(4)}}
    results["cache:home"] = {sections = sections, fetched_at = os.time() - 13 * 3600, cache_state = "cached"}
    results.home = {{sections = sections, fetched_at = os.time() - 13 * 3600, cache_state = "offline"}}
    defer_timers()
    local view = assert(screens:discovery())
    local shown = #view.sections
    run_scheduled(); run_scheduled()
    UIManager.scheduleIn = orig_schedule
    paint()
    assert(view.notice and view.notice.text == "离线快照 · 更新于 13 小时前", "stale offline refresh: " .. tostring(view.notice and view.notice.text))
    assert(#view.sections == shown and view.caption == nil, "offline refresh dropped the sections or kept the loading caption")
    results.home = {nil, {code = "TIMEOUT"}}
    view.action_buttons.refresh.callback(); paint()
    assert(view.notice and view.notice.text == "刷新失败，显示的是之前的内容" and not view.closed, "failed discovery refresh")
    view:close(); paint()
    print("PASS discovery: offline snapshot age after a stale refresh, failed refresh keeps the sections")
end

-- 10. Category: one filter row with choice sheets; a late response for an earlier filter is dropped.
do
    results["cache:list"] = nil
    results.list = function(key) return {items = books_list(6, "c" .. key:sub(1, 2)), fetched_at = os.time()} end
    local view = assert(screens:browse{category = "0", sort = "1"}); paint()
    local cat, sort = view.filter_buttons.category, view.filter_buttons.sort
    assert(cat and sort and cat.dimen.y == sort.dimen.y and cat.dimen.h >= K.px(44) - 1, "filters are not one 44 px row")
    assert(view.filter_note == "已加载 6 本", "filter note: " .. tostring(view.filter_note))
    tap(cat)
    local sheet = top()
    assert(sheet.buttons and sheet.buttons[1][1].text == "✓ 全部类型", "category sheet lacks the current choice")
    sheet.buttons[2][1].callback(); paint()
    assert(screens.library ~= view and screens.library.filters[1].text == "日轻", "choosing a category did not show it")
    local listed = screens.library
    listed:setNotice{text = "离线快照 · 更新于 2 小时前", callback = function() end}
    listed.action_buttons.refresh.callback(); paint()
    assert(screens.library == listed and listed.notice == nil, "a successful category refresh kept the offline notice")
    -- Deferred network: choose 原创 then 韩轻; the 原创 response arrives last and is dropped.
    local tasks = {}
    local sync_task = screens.task
    screens.task = function(_, fn) tasks[#tasks+1] = fn end
    screens:browse{category = "2", sort = "1"}
    screens:browse{category = "3", sort = "1"}
    screens.task = sync_task
    tasks[2](); tasks[1](); paint()
    assert(screens.library.filters[1].text == "韩轻", "a late response replaced the newer filter")
    screens:exit(); paint(); screens.exiting = false
    print("PASS category: one 44 px filter row, choice sheet with the current choice, late responses dropped")
end

-- 11. Search: the keyboard opens at once; history can be cleared; filters are part of the cache
--     key; results offer filters and 改词, and a new filter replaces the open results.
do
    local history = {"勇者"}
    account_store.getSearchHistory = function() return history end
    account_store.setSearchHistory = function(_, list) history = list; return true end
    local keys = {}
    results.search = function(key) keys[#keys+1] = key; return {items = books_list(3, "s"), fetched_at = os.time()} end
    -- The page under test uses the on-screen keyboard, as on a Kindle.
    G_reader_settings:saveSetting("virtual_keyboard_enabled", true)
    local SW, SH = Device.screen:getWidth(), Device.screen:getHeight()
    results["cache:favorites"] = {items = {{book_id = "61", title = "夏日图书馆的魔女", author = "青柳", latest_title = "第 9 话"},
        {book_id = "62", title = "Night Library", author = "Aoyagi"}, {book_id = "63", title = "别的书"}}}
    results["cache:history"] = {items = {{book_id = "61", title = "夏日图书馆的魔女"}, {book_id = "64", title = "图书馆战记"}}}
    account_store.frequentTags = function() return {"日常", "奇幻"} end
    local function key_of(page, key)
        for _, row in ipairs(page.layout) do for _, w in ipairs(row) do if w.action_key == key then return w end end end
    end
    local page = assert(screens:startSearch()); paint()
    local keyboard = page.input.keyboard
    assert(page.input:isKeyboardVisible() and top() == keyboard, "搜索 did not open the keyboard")
    assert(page.layout[page.selected.y][page.selected.x] == page.input and page.input.focused, "key focus does not start in the box")
    assert(page.input.dimen.y + page.input.dimen.h < SH - keyboard.dimen.h, "the keyboard covers the input box")
    -- Everything offered lies above the keyboard and can be tapped while it is up.
    local function check_visible()
        for _, row in ipairs(page.layout) do for _, w in ipairs(row) do
            if w.dimen and w.action_key then
                assert(w.dimen.x >= 0 and w.dimen.x + w.dimen.w <= SW and w.dimen.y + w.dimen.h <= SH - keyboard.dimen.h,
                    "behind the keyboard: " .. w.action_key)
            end
        end end
    end
    check_visible()
    -- Typing finds books of the saved shelves, once each, without a request.
    local function type_text(text) page.input:setText(""); page.input:addChars(text); page.on_text(); paint() end
    type_text("图书馆")
    local small = page._full_body_h - keyboard.dimen.h < K.px(100)
    if not small then
        assert(page.match_cells[1].book.book_id == "61", "shelf match missing")
        assert(#page:_matches() == 2 and page:_matches()[2].book_id == "64", "matches of both shelves, once each")
        check_visible()
    end
    type_text("LIBRARY"); assert(page:_matches()[1].book_id == "62", "Latin letters are compared without case")
    type_text("青柳"); assert(page:_matches()[1].book_id == "61", "author")
    type_text("没有这本"); assert(#page:_matches() == 0 and #page.match_cells == 0)
    assert(page.input:getText() == "没有这本", "an update of the page lost the typed text")
    assert(#keys == 0, "typing asked the website")
    -- A match opens with the keyboard gone; the page below no longer listens to stray taps.
    if not small then
        type_text("图书馆")
        local opened_book
        local real_detail = screens.detail
        screens.detail = function(_, b) opened_book = b.book_id end
        tap(page.match_cells[1]); paint()
        screens.detail = real_detail
        assert(opened_book == "61" and not page.closed and not page.input:isKeyboardVisible() and not page.is_always_active,
            "opening a match left the keyboard or the page active")
        tap(page.input); assert(page.input:isKeyboardVisible() and page.is_always_active, "a tap on the box did not bring the keyboard back")
    end
    -- Rotation keeps the text and leaves no second keyboard.
    type_text("旋转"); page:onSetDimensions(); paint()
    assert(page.input:getText() == "旋转", "a rebuild lost the typed text")
    local boards = 0
    for _, w in ipairs(UIManager._window_stack) do if w.widget.inputbox then boards = boards + 1 end end
    assert(boards == 1 and page.input:isKeyboardVisible(), "keyboards after a rebuild: " .. boards)
    -- Rotating with the keyboard's layout choice open leaves neither it nor the old keyboard.
    do
        local dialog = require("ui/widget/widget"):new{name = "layout_choice", parent = {keyboard = page.input.keyboard}, dimen = Geom:new{w = 1, h = 1},
            paintTo = function() end}
        UIManager:show(dialog); page:onSetDimensions(); paint()
        for _, w in ipairs(UIManager._window_stack) do assert(w.widget ~= dialog, "the old keyboard's layout choice stayed open") end
    end
    -- Pinyin candidates stand in the box while composing; only finished text is kept or searched.
    do
        page.input:setText(""); page.input:addChars("b"); page.input:addChars("a")
        if page.input:getText():find("[", 1, true) then
            local asked
            local real_submit = page.on_submit
            page.on_submit = function(query) asked = query end
            page.actions[1].callback(); paint()
            page.on_submit = real_submit
            assert(asked and not asked:find("[%[%]]"), "candidates were searched: " .. tostring(asked))
            page.input:setText(""); page:showKeyboard(); page.input:addChars("b"); page.input:addChars("a")
            page:onSetDimensions(); paint()
            assert(not page.input:getText():find("[%[%]]"), "candidates survived a rotation: " .. page.input:getText())
            -- Another layout ends the composition; the box keeps the key focus.
            local layout = G_reader_settings:readSetting("keyboard_layout")
            page:showKeyboard(); page.input:setText(""); page.input:addChars("b"); page.input:addChars("a")
            local own_books = page.books
            page.books = {{book_id = "71", title = "酒吧物语"}, {book_id = "72", title = "作品 [ABC]"}, {book_id = "73", title = "作品 [魔女]"}}
            assert(page.input:getText():find("吧[", 1, true) and page:_matches()[1] and page:_matches()[1].book_id == "71",
                "candidates hide the match: " .. page.input:getText())
            page.input.keyboard:setKeyboardLayout("en"); paint()
            assert(page.input:getText() == "吧" and page.input.focused, "candidates survived another layout: " .. page.input:getText())
            -- Brackets the reader typed count.
            page.input:setText("[ABC]"); assert(#page:_matches() == 1 and page:_matches()[1].book_id == "72", "typed brackets were dropped")
            page.input:setText("[魔女]"); assert(#page:_matches() == 1 and page:_matches()[1].book_id == "73", "typed brackets were dropped")
            page.books = {{book_id = "74", title = "旧版[魔女]日记"}}
            page.input:setText("版[魔女]日"); assert(#page:_matches() == 1, "typed brackets inside the words were dropped")
            page.books = own_books
            page.input.keyboard:setKeyboardLayout("zh_CN")
            if layout then G_reader_settings:saveSetting("keyboard_layout", layout) else G_reader_settings:delSetting("keyboard_layout") end
        else error("fixture: the pinyin keyboard shows no candidates: " .. page.input:getText()) end
        page.input:setText(""); paint()
    end
    -- Back closes the keyboard itself: the page must stop listening from below at once.
    page:showKeyboard(); assert(page.is_always_active)
    page.input.keyboard:onClose(); paint()
    assert(not page.is_always_active, "the page keeps listening after Back closed the keyboard")
    -- The host menu opens above no keyboard.
    do
        local shown
        page:showKeyboard()
        local plugin = screens.plugin
        screens.plugin = {ui = {menu = {onShowMenu = function() shown = page.input:isKeyboardVisible() end}}}
        assert(screens:showHostMenu({direction = "south"}, true) and shown == false, "the host menu opened below the keyboard")
        screens.plugin = plugin
    end
    -- Key focus starts in the box; elsewhere the box takes no key presses.
    do
        local FORCED = require("ui/widget/focusmanager").FORCED_FOCUS
        local function box_row() for y, row in ipairs(page.layout) do if row[1] == page.input then return y end end end
        page:moveFocusTo(1, box_row(), FORCED); assert(page.input.focused, "the box did not take the key focus")
        page:moveFocusTo(1, 1, FORCED); assert(not page.input.focused, "the box keeps taking key presses without the focus")
        page:onSetDimensions(); paint()
        assert(not page.input.focused and page.selected.y == 1, "a rebuild gave the box the key presses back")
        page:moveFocusTo(1, box_row(), FORCED); assert(page.input.focused); paint()
        -- The focused target disappears: the focus falls back to the box, which takes the keys again.
        local tags = page.tags
        page:hideKeyboard(); page.tags = {}; page:setRecent({"勇者"}); paint()
        for y, row in ipairs(page.layout) do
            if row[1].action_key == "clear-history" then
                page:moveFocusTo(1, y, FORCED); assert(not page.input.focused)
                page:setRecent({}); paint()
                assert(page.layout[page.selected.y][page.selected.x] == page.input and page.input.focused, "the box lost the key presses")
                break
            end
        end
        page.tags = tags; page:setRecent(history); paint()
    end
    -- Enter is reported late: after a book was opened it no longer searches.
    do
        page:showKeyboard(); type_text("迟到")
        local above = require("ui/widget/widget"):new{name = "detail", dimen = Geom:new{w = 1, h = 1}, paintTo = function() end}
        local asked
        local real_submit = page.on_submit
        page.on_submit = function() asked = true end
        page:hideKeyboard(); UIManager:show(above)
        page.input.enter_callback(); assert(not asked, "a late Enter searched below another window")
        UIManager:close(above); page.on_submit = real_submit
    end
    -- Another account: the page of the previous one closes instead of writing into the new one.
    do
        local other = assert(screens:searchPage()); paint()
        local own = app.account
        app.account = function() return {account_key = "acct-next", auth_state = "AUTHENTICATED"} end
        local history_before = table.concat(history, ",")
        other:submit("串号"); paint()
        assert(other.closed and table.concat(history, ",") == history_before and #keys == 0, "the previous account's page searched")
        app.account = own
        other = assert(screens:searchPage()); paint()
        results.search = function()
            app.account = function() return {account_key = "acct-next", auth_state = "AUTHENTICATED"} end
            return nil, {code = "CANCELLED"}
        end
        other:submit("切换"); paint()
        assert(other.closed, "a page cancelled by a change of account stayed open")
        app.account = own
        results.search = function(key) keys[#keys+1] = key; return {items = books_list(3, "s"), fetched_at = os.time()} end
        -- Results of the previous account: filters, 改词 and the next page close them, nothing is written.
        page:hideKeyboard()
        for _, act in ipairs({
            function(v) v.filters[2].callback(); paint(); top().buttons[3][1].callback() end,
            function(v) v.action_buttons.edit.callback() end,
            function(v) v.on_next(v, true) end,
        }) do
            local plain_search = results.search
            results.search = function(key)
                local found = plain_search(key); found.next_cursor = "2"; return found
            end
            screens:search("甲", {category = "0", sort = "1"}); paint()
            results.search = plain_search
            local old = top()
            assert(old.filters and old.on_next, "fixture: no results")
            keys, history_before = {}, table.concat(history, ",")
            app.account = function() return {account_key = "acct-next", auth_state = "AUTHENTICATED"} end
            act(old); paint()
            assert(old.closed and #keys == 0 and table.concat(history, ",") == history_before and screens.extending == nil,
                "the previous account's results stayed usable")
            app.account = own
        end
        -- 改词 cancelled by a change of account takes the search page and the results with it.
        screens:search("乙", {category = "0", sort = "1"}); paint()
        local old = top()
        other = assert(screens:searchPage("乙", {category = "0", sort = "1"}, old)); paint()
        local plain_search = results.search
        results.search = function()
            app.account = function() return {account_key = "acct-next", auth_state = "AUTHENTICATED"} end
            return nil, {code = "CANCELLED"}
        end
        other:submit("丙"); paint()
        assert(other.closed and old.closed, "results of the previous account stayed open")
        results.search, app.account, keys = plain_search, own, {}
        history = {"勇者"}
        account_store.getSearchHistory = function() return history end
        page:setRecent(history); paint()
    end
    -- Clearing asks first.
    page.input:setText(""); page.on_text(); paint()
    local clear = key_of(page, "clear-history")
    if clear then clear.callback() else page:_leave(page.on_clear) end
    paint()
    local confirm = top()
    assert(confirm.ok_callback and not page.input:isKeyboardVisible(), "清空 asks for no confirmation")
    UIManager:close(confirm); confirm.ok_callback(); paint()
    assert(#history == 0 and not page.closed and key_of(page, "history:勇者") == nil, "清空 did not clear the history")
    -- Enter searches; the page goes once the results are shown, not before.
    page:showKeyboard(); type_text("  魔女 "); page.input.enter_callback(); paint()
    assert(#keys == 1 and keys[1]:find("^魔女") and history[1] == "魔女", "Enter did not search the typed words")
    assert(page.closed and top().filters and not keyboard:isVisible(), "the search page or its keyboard stayed above the results")
    top():close(); paint()
    -- A failed search keeps the page and the words; an empty box does nothing.
    results.search = function() return nil, {code = "TIMEOUT", message = "x"} end
    page = assert(screens:startSearch()); paint()
    page:submit("   "); assert(page.input:isKeyboardVisible(), "an empty box was submitted")
    type_text("失败"); page.actions[1].callback(); paint()
    assert(not page.closed and page.input:getText() == "失败" and top() ~= page, "a failed search lost the page")
    UIManager:close(top()); page:close(); paint()
    for _, w in ipairs(UIManager._window_stack) do assert(not w.widget.inputbox, "a closed page left its keyboard") end
    -- 改词 starts from the words and filters of the results, which stay until new ones arrive.
    results.search = function(key) keys[#keys+1] = key; return {items = books_list(3, "s"), fetched_at = os.time()} end
    keys = {}
    screens:search("旧词", {category = "2", sort = "3"}); paint()
    local before = top()
    before.action_buttons.edit.callback(); paint()
    page = screens.windows and (function() for w in pairs(screens.windows) do if w.name == "esjleaf_search" and not w.closed then return w end end end)()
    assert(page and page.input:getText() == "旧词" and not before.closed, "改词 did not start from the current words")
    type_text("新词"); page:submit(page:currentText()); paint()
    assert(before.closed and page.closed and keys[2]:find("^新词%z2%z3"), "改词 lost the filters or kept the old results")
    top():close(); paint()
    keys = {}
    results["cache:favorites"], results["cache:history"], account_store.frequentTags = nil, nil, nil
    G_reader_settings:delSetting("virtual_keyboard_enabled")
    screens:search("勇者", {category = "1", sort = "2"})
    screens:search("勇者", {category = "0", sort = "1"})
    assert(#keys == 2 and keys[1] ~= keys[2] and keys[1]:find("\0" .. "1" .. "\0" .. "2", 1, true), "search cache key ignores filters")
    local results_view = top()
    assert(results_view.filters and results_view.action_buttons.edit, "results lack filters or 改词")
    results_view.filters[2].callback(); paint()
    top().buttons[3][1].callback(); paint()
    assert(results_view.closed and top() ~= results_view and top().filters[2].text == "最高评分", "a new filter did not replace the results")
    assert(top().replace == nil, "new results keep the replaced view alive")
    -- A slower response for an earlier query never opens on top of a newer one.
    local tasks = {}
    local sync_task = screens.task
    screens.task = function(_, fn) tasks[#tasks+1] = fn end
    screens:search("旧词", {category = "0", sort = "1"})
    screens:search("新词", {category = "0", sort = "1"})
    screens.task = sync_task
    tasks[2](); tasks[1](); paint()
    assert(top().caption and top().caption:find("新词", 1, true), "a late response for an older query opened on top")
    screens:exit(); paint(); screens.exiting = false
    print("PASS search: keyboard at once, clear history, filter-aware cache keys, results filters replace the list")
end

print("PASS ui-browse")
