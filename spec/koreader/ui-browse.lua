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
local function inside(rect, box)
    return rect.x >= box.x and rect.y >= box.y and rect.x + rect.w <= box.x + box.w and rect.y + rect.h <= box.y + box.h
end

-- 1. A jacket shows only the title's first character; focus outlines a card without inverting it.
do
    local slot = K.cover{title = "勇者与夏日图书馆", width = 120, height = 180}
    assert(find(slot, function(w) return w.text == "勇" end), "jacket lacks the initial")
    assert(not find(slot, function(w) return type(w.text) == "string" and w.text:find("图书馆", 1, true) end),
        "jacket repeats the title printed below the cover")
    slot:free()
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
    print("PASS notice strip appears once, updates in place, runs its action and disappears")
end

-- Synthetic app around real SQLite stores: scripted network results, local progress and EPUB.
local global = App.globalStore(evidence)
local epub_path = evidence .. "/continue.epub"
local f = assert(io.open(epub_path, "wb")); f:write("synthetic"); f:close()
local progress = {book_id = "7", chapter_key = "/forum/7/3.html", rend_id = "r7"}
local account_store = {
    getProgress = function(_, id) return id == "7" and progress or nil end,
    listProgress = function() return {progress} end,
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
function app:readCache(kind) return results["cache:" .. kind] end
function app:cached(kind, key) local r = results[kind]; if type(r) == "function" then return r(key) end; return r and r[1], r and r[2] end
local screens = Screens.new{app = app}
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
    local fresh = books_list(20)
    table.insert(fresh, 1, {book_id = "new", title = "新收藏"})
    results.favorites = {{items = fresh, fetched_at = os.time()}}
    local strip = find(view[1], function(w) return w.notice == true end)
    tap(assert(strip, "failed refresh notice is not tappable"))
    assert(screens.library == view and view.notice == nil, "retry did not clear the notice in place")
    local still = false
    for _, b in ipairs(view:visibleBooks()) do if b.book_id == first then still = true end end
    assert(#view.books == 21 and still, "retry lost the reading position")
    screens:exit(); paint()
    assert(not screens:hasOpenWindows(), "exit left browsing windows")
    screens.exiting = false
    print("PASS shelf: search/refresh/× actions, continue card from local progress, long-press menu, failed refresh keeps the shelf")
end

print("PASS ui-browse")
