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
local K = require("esjzone.ui.kit")
local Library = require("esjzone.ui.library")
local Screens = require("esjzone.ui.screens")
local App = require("esjzone.services.application")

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

-- 1. A jacket shows only the title's first character; focus outlines a card without inverting it.
do
    local slot = K.cover{title = "勇者与夏日图书馆", width = 120, height = 180}
    assert(find(slot, function(w) return w.text == "勇" end), "jacket lacks the initial")
    assert(not find(slot, function(w) return type(w.text) == "string" and w.text:find("图书馆", 1, true) end),
        "jacket repeats the title printed below the cover")
    assert(not slot:isLoaded(), "typographic jacket must stay unloaded (zero dithering)")
    slot:free()
    -- BunkoJacket determinism & variety: same book_id gives identical palette/motif;
    -- distinct books sharing the same first character produce varied palettes/motifs.
    local BunkoJacket = require("esjzone.ui.bunko_jacket")
    local j1 = BunkoJacket:new{width = 180, height = 270, book_id = "1700001", title = "我的测试书一", author = "作者甲", category = "日轻"}
    local j1b = BunkoJacket:new{width = 180, height = 270, book_id = "1700001", title = "我的测试书一", author = "作者甲", category = "日轻"}
    assert(j1.palette_index == j1b.palette_index and j1.motif_index == j1b.motif_index, "jacket must be deterministic per book_id")
    j1:free(); j1b:free()
    local combos = {}
    for i = 1, 40 do
        local j = BunkoJacket:new{width = 180, height = 270, book_id = tostring(1700000 + i), title = "我同首字书" .. i}
        combos[j.palette_index .. ":" .. j.motif_index] = true
        j:free()
    end
    local n_combos = 0
    for _ in pairs(combos) do n_combos = n_combos + 1 end
    assert(n_combos >= 12, "bunko jacket hash should spread across palettes and motifs, got " .. n_combos)
    -- Include the inner size of a 22×24 slot after its border and shadow.
    local BB = require("ffi/blitbuffer")
    -- Use 0xA5 (not present in any BunkoJacket palette) as the out-of-bounds pixel sentinel.
    local sentinel = BB.Color8(0xA5)
    local pad = 16
    local seeds, remaining = {}, 24
    for cand = 1, 2000 do
        local j = BunkoJacket:new{width = 120, height = 180, book_id = tostring(cand), title = "勇"}
        local k = j.palette_index .. ":" .. j.motif_index
        if not seeds[k] then seeds[k], remaining = tostring(cand), remaining - 1 end
        j:free()
        if remaining == 0 then break end
    end
    for p_idx = 1, 4 do
        for m_idx = 1, 6 do
            local bid = assert(seeds[p_idx .. ":" .. m_idx], "missing seed for " .. p_idx .. ":" .. m_idx)
            for _, dims in ipairs({{17, 19}, {19, 27}, {24, 32}, {120, 180}, {270, 395}}) do
                local jw, jh = dims[1], dims[2]
                local canvas = BB.new(jw + 2 * pad, jh + 2 * pad, BB.TYPE_BB8)
                canvas:fill(sentinel)
                local jacket = BunkoJacket:new{width = jw, height = jh, book_id = bid, title = "勇",
                    author = "作者\n换行", category = "日轻"}
                assert(jacket:getSize().w == jw and jacket:getSize().h == jh, "jacket expanded past requested size")
                jacket:paintTo(canvas, pad, pad)
                jacket:free()
                for yy = 0, jh + 2 * pad - 1 do
                    for xx = 0, jw + 2 * pad - 1 do
                        if xx < pad or xx >= pad + jw or yy < pad or yy >= pad + jh then
                            assert(canvas:getPixel(xx, yy) == sentinel,
                                string.format("jacket %d:%d %dx%d painted outside at (%d,%d)",
                                    p_idx, m_idx, jw, jh, xx - pad, yy - pad))
                        end
                    end
                end
                canvas:free()
            end
        end
    end
    local narrow = BunkoJacket:new{width = K.px(100), height = K.px(150), book_id = seeds["3:3"], title = "我"}
    local wide = BunkoJacket:new{width = K.px(150), height = K.px(150), book_id = seeds["3:3"], title = "我"}
    assert(narrow.initial_widget:getSize().h < wide.initial_widget:getSize().h, "seal does not scale with width")
    narrow:free(); wide:free()
    for _, key in ipairs({"2:2", "3:3"}) do
        local j = BunkoJacket:new{width = 480, height = 720, book_id = seeds[key], title = "勇",
            category = "日轻", author = string.rep("很长的作者名\r\n", 20)}
        local meta = assert(j.meta_widget)
        assert(not meta.text:find("[\r\n]"), "multi-line jacket credit")
        local inset = math.floor(j._body_w * 0.06) + j._lw
        assert(meta:getSize().w <= j._body_w - 2 * inset, "jacket credit overlaps inset frame")
        j:free()
    end
    for _, id in ipairs({"作品", " 1234 "}) do
        local j = BunkoJacket:new{width = 480, height = 720, book_id = id, title = "勇"}
        assert(j.meta_widget == nil, "only decimal IDs should produce a catalog number")
        j:free()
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
    print("PASS jacket shows the initial only; cover cards take an outline focus without inversion")
end

-- 2. The continue card sits on page 1 only, keeps the page size, and opens the book.
do
    local opened = 0
    local plain = Library:new{title = "书架", books = books_list(1)}
    local per = plain.page_size
    plain:free()
    local lib = Library:new{title = "书架", books = books_list(3 * per),
        lead = {title = "继续阅读 · 合成作品 7", subtitle = "第 3 章 · 本机离线", callback = function() opened = opened + 1 end}}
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
        -- Inner content must fit inside the top-aligned container without painting past its cell.
        local container = c.child
        assert(container and container.align == "top", "cell container must center horizontally (align=top)")
        local content_h = container[1]:getSize().h
        assert(content_h <= container.dimen.h,
            string.format("card content (%d) overflows cell inner height (%d)", content_h, container.dimen.h))
    end
    tap(lib.lead_widget)
    assert(opened == 1, "continue card did not open the book")
    lib:onNextPage(); paint()
    assert(lib.page == 2 and lib.lead_widget == nil and #lib:visibleBooks() == per, "card shown beyond page 1")
    lib:close(); paint()
    print("PASS continue card: page 1 only, same page size, inside the viewport, opens the book")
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
        local cols, _, caption_h = grid(self, height)
        local rows = self.notice and 2 or 3
        self.rows, self.page_size = rows, cols * rows
        return cols, rows, caption_h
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
    local lead_screens = Screens.new{app = {store = App.globalStore(evidence), accountStore = function() return real end}}
    local lead = assert(lead_screens:continueLead(), "no continue card with the production store")
    assert(lead.title == "继续阅读 · 合成作品 7" and lead.subtitle == "第 3 章 旅途 · 本机离线", "lead: " .. lead.subtitle)
    -- Two local books saved in the same second: the later save is the most recent.
    local path12 = evidence .. "/lead-12.epub"
    fh = assert(io.open(path12, "wb")); fh:write("synthetic"); fh:close()
    assert(real:commitPublication({book_id = "12", revision = "rev-12", epub_path = path12, title = "合成作品 12",
        book_title = "合成作品 12", author = "A", entries = {{chapter_key = "/forum/12/1.html", title = "第 1 章",
            href = "c1.xhtml", content_revision = "cr1", spine_index = 1}}}))
    assert(real:saveProgress({book_id = "12", chapter_key = "/forum/12/1.html", local_seq = 5, updated_at = t + 60}))
    assert(real:saveProgress({book_id = "7", chapter_key = "/forum/7/3.html", local_seq = 2, updated_at = t + 60}))
    lead = assert(lead_screens:continueLead())
    assert(lead.title == "继续阅读 · 合成作品 7", "equal-second tie did not follow save order: " .. lead.title)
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
    assert(lead.title == "继续阅读 · 合成作品 7", "a breakpoint without its chapter was offered: " .. lead.title)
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
    assert(view.lead and view.lead.title == "继续阅读 · 合成作品 7" and view.lead.subtitle:find("第 3 章 旅途", 1, true),
        "continue card does not show the local breakpoint")
    local detail_opened
    view.on_select = function(book) detail_opened = book.book_id end
    local menu = screens:bookMenu({book_id = "7", title = "合成作品 7", has_update = true}, view, "favorites")
    paint()
    local texts = {}
    for _, row in ipairs(menu.buttons) do texts[#texts+1] = row[1].text end
    assert(table.concat(texts, ",") == "继续阅读,查看详情,打开目录,下载章节,标记更新为已读", "menu: " .. table.concat(texts, ","))
    menu.buttons[2][1].callback(); paint()
    assert(detail_opened == "7" and top() ~= menu, "查看详情 did not run from the long-press menu")
    local menu2 = screens:bookMenu({book_id = "9", title = "无进度"}, view, "local")
    texts = {}
    for _, row in ipairs(menu2.buttons) do texts[#texts+1] = row[1].text end
    assert(not table.concat(texts, ","):find("继续阅读", 1, true), "menu offers 继续阅读 without progress")
    UIManager:close(menu2); paint()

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
    for _, row in ipairs(sheet.buttons) do
        if row[1].text == "标记更新为已读" then row[1].callback() end
    end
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
    for _, row in ipairs(top().buttons) do if row[1].text == "标记更新为已读" then row[1].callback() end end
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
    for _, row in ipairs(top().buttons) do if row[1].text == "标记更新为已读" then row[1].callback() end end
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
    assert(view.lead and view.lead.title == "继续阅读 · 合成作品 7", "a refresh did not recompute the continue card")
    screens:exit(); paint(); screens.exiting = false
    results.favorites = nil
    print("PASS reused records with cleared badges rebuild; refresh recomputes the continue card")
end

-- 8. Discovery pages by row: headings stay with their first row, measured heights match the
--    built rows, only the current page decodes covers, ranking and update lines are 44 px targets.
do
    local Feed = require("esjzone.ui.feed")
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
    local hist = assert(screens:startSearch()); paint()
    assert(top() ~= hist and top().getInputText, "搜索 did not open the keyboard")
    UIManager:close(top()); paint()
    assert(top() == hist and not hist.closed, "cancelling the keyboard closed the history")
    local clear
    for _, row in ipairs(hist.rows) do if row.key == "clear-history" then clear = row end end
    assert(clear, "history has no 清空历史 row")
    clear.callback(); paint()
    local confirm = top()
    assert(confirm.ok_callback, "清空历史 asks for no confirmation")
    UIManager:close(confirm); confirm.ok_callback(); paint()
    assert(#history == 0 and not hist.closed, "清空历史 did not clear the history")
    hist:close(); paint()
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
