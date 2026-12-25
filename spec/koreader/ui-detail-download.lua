-- Stage 5.3 native KOReader suite: book detail (high-contrast CTA, honest progress & favorite
-- capability, rotation/landscape no overflow), catalog (toolbar, sort, locate current, volume
-- collapse, download presets & external-chapter warning), and real WorkerBus non-blocking
-- background download (zero TrapWidget, ProgressStrip in-place update, WAITING_PASSWORD unlock).
-- luacheck: globals G_defaults G_reader_settings
require("setupkoenv")
local root = assert(os.getenv("ESJ_SOURCE_DIR"))
local evidence = assert(os.getenv("ESJ_EVIDENCE_DIR"))
package.path = root .. "/?.lua;" .. package.path

G_defaults = require("luadefaults"):open()
G_reader_settings = require("luasettings"):open(evidence .. "/settings.reader.lua")
G_reader_settings:saveSetting("extra_plugin_paths", {evidence .. "/plugins"})
G_reader_settings:saveSetting("language", "zh_CN")
require("gettext").changeLang("zh_CN")
local Device = require("device")
require("document/canvascontext"):init(Device)
require("ui/bidi").setup("zh_CN")

local UIManager = require("ui/uimanager")
local Event = require("ui/event")
local Geom = require("ui/geometry")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local TrapWidget = require("ui/widget/trapwidget")
local socket = require("socket")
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
local Client = require("esjleaf.adapters.esj.client")
local Http = require("esjleaf.infra.http")
local Reading = require("esjleaf.services.reading")
local Download = require("esjleaf.services.download")
local DownloadQueue = require("esjleaf.services.download_queue")
local Bus = require("esjleaf.worker.bus")
local Epub = require("esjleaf.infra.epub")

local W, H = Device.screen:getWidth(), Device.screen:getHeight()
local function paint() UIManager:forceRePaint() end
local function top() local e = UIManager._window_stack[#UIManager._window_stack]; return e and e.widget end
local function tap(widget)
    local d = assert(widget.dimen, "tap target not painted")
    UIManager:sendEvent(Event:new("Gesture", {ges = "tap",
        pos = Geom:new{x = d.x + math.floor(d.w / 2), y = d.y + math.floor(d.h / 2), w = 0, h = 0},
        time = require("ui/time").now()}))
    paint()
end
local function inside_screen(widget, label)
    local d = assert(widget.dimen, (label or "widget") .. " not painted")
    assert(d.w > 0 and d.h > 0 and d.x >= 0 and d.y >= 0 and d.x + d.w <= W and d.y + d.h <= H,
        string.format("%s outside %dx%d: (%d,%d,%dx%d)", label or "?", W, H, d.x, d.y, d.w, d.h))
end
local function make_book()
    local entries = {}
    for v = 1, 3 do
        local vname = "第 " .. v .. " 卷"
        entries[#entries + 1] = {kind = "volume", title = vname}
        for c = 1, 20 do
            local idx = (v - 1) * 20 + c
            local ext = (v == 3 and c >= 19)
            entries[#entries + 1] = {
                kind = ext and "external" or "chapter",
                volume_id = "vol-" .. v,
                volume_title = vname,
                chapter_key = ext and ("ext-" .. idx) or ("/forum/50/" .. idx .. ".html"),
                source_url = ext and ("https://example.invalid/" .. idx) or ("/forum/50/" .. idx .. ".html"),
                title = string.format("第 %d 章 测试章节", idx),
            }
        end
    end
    return {
        book_id = "50",
        title = "高对比排版测试作品：很长的书名用于检查横竖屏都不会超出边界",
        author = "合成作者",
        updated_at = "2026-10-28",
        category = "日轻",
        tags = {"异世界", "冒险", "校园", "日常"},
        summary = string.rep("这是一段足够长的作品简介正文，用来测试在横屏和竖屏下是否正确截断并展示展开全文按钮。\n", 30),
        canonical_url = "https://www.esjzone.cc/detail/50.html",
        catalog_revision = "rev-50-abc123",
        is_favorite = false,
        entries = entries,
    }
end

local bg = WidgetContainer:new{dimen = Device.screen:getSize():copy()}
UIManager:show(bg); paint()

-- Build a real SQLite-backed app for sections 1-3.
local global_store = App.globalStore(evidence .. "/store")
local acct_store = App.accountStoreFor(evidence .. "/store", "acct-detail")
local book = make_book()
assert(acct_store:saveProgress({book_id = "50", chapter_key = "/forum/50/28.html", chapter_fraction = 0.5,
    local_seq = 1, updated_at = os.time()}))

local fav_write_cap = "unknown"
local set_fav_calls = 0
local client_stub = {
    capabilities = {favorite_write = "unknown"},
    setFavorite = function(_, _, desired) set_fav_calls = set_fav_calls + 1; return desired end,
}
local app_stub = {store = global_store, client = client_stub}
function app_stub:account() return {account_key = "acct-detail", auth_state = "AUTHENTICATED"} end
function app_stub:accountStore() return acct_store end
function app_stub:readCache() return nil end
function app_stub:run(_, fn) return fn(client_stub) end
local plugin_stub = {
    data_source = {
        capabilities = function() return {favorite_write = fav_write_cap} end,
    },
}
local screens = Screens.new{app = app_stub, plugin = plugin_stub}
screens.loadCovers = function() end
function screens:task(fn, done) local ok, e = pcall(fn); if done then done(ok) end; assert(ok, e) end

local function find(widget, match)
    if match(widget) then return widget end
    for _, child in ipairs(widget) do
        local found = type(child) == "table" and find(child, match)
        if found then return found end
    end
end

-- 1. Detail page: high-contrast primary CTA, honest progress, honest favorite capability,
--    in-place rotation without closing, every control inside the screen.
do
    local view = assert(screens:showDetail(book)); paint()
    for name, w in pairs({
        read = view.read_button, catalog = view.catalog_button, download = view.download_button,
        favorite = view.favorite_button, comments = view.comments_button, actions = view.actions_button,
        summary = view.summary_button, cover = view.cover_widget,
    }) do
        inside_screen(w, name)
    end
    -- Primary CTA is solid black with white label.
    assert(view.read_button[1].background == K.BLACK and view.read_button.label_widget.fgcolor == K.WHITE,
        "primary CTA must be solid black with white text")
    assert(view.read_button.text:find("第 28 章", 1, true), "read button must name current chapter")
    assert(view.progress_info and view.progress_info.chapter_index == 28 and view.progress_info.chapter_total == 60
        and view.progress_info.label == "读到第 28 / 60 章"
        and math.abs(view.progress_gauge_widget.ratio - 27.5 / 60) < 0.001
        and find(view[1], function(w) return w.text == "46%" end),
        "honest local progress mismatch: " .. tostring(view.progress_info and view.progress_info.label))
    -- Next unread chapters: readable ones only, in reading order; a tap reads that chapter. Everything below
    -- the actions stays inside the page.
    local newest = view.latest_cells
    assert(#newest >= 1, "no newest chapters on the detail page")
    for i, cell in ipairs(newest) do
        inside_screen(cell, "latest" .. i)
        assert(cell.entry.chapter_key == "/forum/50/" .. (28 + i) .. ".html", "latest " .. i .. ": " .. cell.entry.chapter_key)
    end
    assert(view.summary_widget:getVisLineCount() >= 3, "the newest chapters pushed out the summary")
    local vp = view._viewport
    assert(vp[1][1]:getSize().h <= view._body_h, "detail content is taller than its page")
    local opened
    local real_read = screens.read
    screens.read = function(_, b, list, now) opened = {b, list[1].chapter_key, now} end
    tap(newest[1])
    screens.read = real_read
    assert(opened and opened[1] == book and opened[2] == newest[1].entry.chapter_key and opened[3] == true,
        "a newest chapter did not open")
    -- At every height: the lower part fits, and chapters are shown only beside three summary lines.
    local probe = require("esjleaf.ui.book_detail"):new{book = book, on_chapter = function() end,
        on_catalog = function() end, on_summary = function() end}
    local seen = {}
    for logical = 80, 520, 10 do
        local block = probe:_lowerBlock(K.px(420), K.px(logical), {}, probe:_measureSummary(K.px(420)))
        if logical >= 100 then
            assert(block:getSize().h <= K.px(logical), "lower part overflows at " .. logical .. ": " .. block:getSize().h)
        end
        seen[#probe.latest_cells] = true
        assert(#probe.latest_cells == 0 or probe.summary_widget:getVisLineCount() >= 3,
            "chapters displaced the summary at " .. logical)
        block:free()
    end
    assert(seen[0] and seen[1] and seen[3], "heights without, with one and with three chapters")
    -- A cover that still could shrink never costs the newest chapter.
    for logical = 440, 900, 7 do
        local page = probe:renderBody(K.px(420), K.px(logical))
        local cover_h = probe.cover_slot:getSize().h
        -- 120: one title line, author, category and counts need 116.
        assert(#probe.latest_cells > 0 or cover_h <= K.px(120), "the cover took the chapter's row at " .. logical)
        assert(cover_h <= K.px(120) or page[1]:getSize().h <= K.px(logical), "detail overflows at " .. logical)
        page:free()
    end
    probe:free()
    -- A long chapter title keeps the primary button's label white on black.
    do
        local BB = require("ffi/blitbuffer")
        local w, h = K.px(200), K.px(52)
        local button = K.primaryButton{text = "继续阅读　" .. string.rep("很长的章节标题", 5), width = w, height = h}
        local canvas = BB.new(w, h, BB.TYPE_BB8); canvas:fill(BB.COLOR_BLACK)
        button:paintTo(canvas, 0, 0)
        local white = 0
        for y = 0, h - 1 do for x = 0, w - 1 do
            if canvas:getPixel(x, y):getColor8().a > 0xC0 then white = white + 1 end
        end end
        assert(white > w, "the label of a long primary button is invisible: " .. white)
        canvas:free(); button:free()
    end
    -- Simultaneous reading progress AND non-modal download ProgressStrip on Detail (no name clash,
    -- keyboard Hold on strip does not crash, text update repaints strip in place).
    local strip_taps = 0
    view:setProgressStrip{text = "下载中 · 伴读 1/5 章", callback = function() strip_taps = strip_taps + 1 end}; paint()
    assert(view.progress_strip_tap and view.progress_strip_widget, "detail failed to render download ProgressStrip")
    inside_screen(view.progress_strip_tap, "detail_progress_strip")
    local g_strip = view.render_generation
    view:setProgressStrip{text = "下载中 · 伴读 2/5 章", callback = function() strip_taps = strip_taps + 1 end}; paint()
    assert(view.render_generation == g_strip and view.progress_strip_widget.text == "下载中 · 伴读 2/5 章",
        "detail ProgressStrip text update rebuilt the screen")
    -- Move focus to the download strip row and send real Hold / Press events (P0-1 & P0-2 regression).
    view.selected = {x = 1, y = #view.layout}
    assert(pcall(UIManager.sendEvent, UIManager, Event:new("Hold")), "Hold on detail download strip crashed")
    UIManager:sendEvent(Event:new("Press")); paint()
    assert(strip_taps >= 1, "Press on focused detail download strip did not activate it")
    view:setProgressStrip(nil); paint()
    assert(view.favorite_button.text == "未收藏", "unverified favorite_write must show read-only status")
    assert(view.action_buttons and view.action_buttons.refresh, "detail lacks header refresh action")

    -- Clicking favorite when favorite_write == "unknown" explains honestly and never writes.
    tap(view.favorite_button)
    assert(set_fav_calls == 0, "unverified favorite_write must not call setFavorite")
    assert(top() ~= view and top().text and top().text:find("只读", 1, true), "missing honest read-only notice")
    UIManager:close(top()); paint()

    -- Rotation repacks in place instead of closing the detail screen.
    local gen_before = view.render_generation
    view:onSetDimensions(); paint()
    assert(not view.closed and view.render_generation == gen_before + 1, "rotation closed detail instead of repacking")
    view:close(); paint()

    -- When favorite_write == "yes", clicking toggles in place without leaving the detail page.
    fav_write_cap = "yes"
    client_stub.capabilities.favorite_write = "yes"
    local view2 = assert(screens:showDetail(book)); paint()
    assert(view2.favorite_button.text == "☆ 收藏", "writable unfavorited label mismatch: " .. view2.favorite_button.text)
    local gen2 = view2.render_generation
    tap(view2.favorite_button)
    assert(set_fav_calls == 1 and book.is_favorite == true, "writable favorite did not call setFavorite")
    assert(not view2.closed and view2.render_generation == gen2, "favorite toggle rebuilt or closed detail")
    assert(view2.favorite_button.text == "★ 已收藏", "favorite button not updated in place: " .. view2.favorite_button.text)
    view2:close(); paint()
    print("PASS detail: solid CTA, honest progress & favorite capability, in-place toggle, rotation keeps context")
end

-- 1b. Positions from the website, and what counts as downloaded.
do
    local history = {fetched_at = os.time() + 5, items = {{book_id = "51", precision = "chapter", chapter_key = "/forum/50/40.html"},
        {book_id = "50", precision = "chapter", chapter_key = "/forum/50/33.html"}}}
    local plain_read, plain_remote = app_stub.readCache, screens.continueRemote
    app_stub.readCache = function(_, kind) return kind == "history" and history or nil end
    local calls = {}
    screens.continueRemote = function(_, b, only_ahead) calls[#calls+1] = b.book_id .. tostring(only_ahead) end
    -- Never read here: the website's chapter is the one to continue at.
    local other = make_book(); other.book_id = "51"
    local view = assert(screens:showDetail(other)); paint()
    assert(view.read_button.text:find("第 40 章", 1, true), "read button ignores the website's position: " .. view.read_button.text)
    assert(view.progress_info.label:find("网站记录读到第 40 / 60 章", 1, true) and view.stats_widget.text:find("还剩 20 章", 1, true),
        "website position: " .. view.progress_info.label .. " / " .. view.stats_widget.text)
    assert(view.latest_cells[1].entry.chapter_key == "/forum/50/41.html" and view.website_button == nil, "unread chapters after the website's")
    assert(find(view[1], function(w) return w.text == "还没读的" end), "heading of the unread chapters")
    assert(#view.latest_cells == 5 or view.summary_widget:getVisLineCount() <= 4, "the summary took the room of unread chapters")
    tap(view.read_button); assert(calls[1] == "51unread", "reading did not continue at the website's position")
    local cat = screens:catalog(other); paint()
    local marked
    for _, r in ipairs(cat.rows) do if r.mark then marked = r end end
    assert(marked and marked.text:find("第 40 章", 1, true) and marked.value == "网站读到这里", "catalog position")
    marked.callback(); assert(calls[#calls] == "51unread", "the website's row opened a saved chapter without asking again")
    cat:close(); view:close(); paint()
    -- Read here, further on the website: this device leads, the website is offered next to it.
    view = assert(screens:showDetail(book)); paint()
    assert(view.read_button.text:find("第 28 章", 1, true) and view.website_button, "no offer of the website's position")
    inside_screen(view.website_button, "website offer")
    for _, w in ipairs({view.catalog_button, view.latest_cells[1]}) do inside_screen(w, "below the offer") end
    assert(view._viewport[1][1]:getSize().h <= view._body_h, "the offer pushes the page out of the screen")
    tap(view.website_button); assert(calls[#calls] == "50ahead", "the offer did not ask for a later position only")
    view:close(); paint()
    -- The position here cannot be read: the website's is not taken instead.
    do
        local real_store = app_stub.accountStore
        app_stub.accountStore = function()
            return setmetatable({getProgress = function() return nil, {code = "STORAGE_BUSY"} end}, {__index = function(_, k)
                local v = acct_store[k]
                return type(v) == "function" and function(_, ...) return v(acct_store, ...) end or v
            end})
        end
        view = assert(screens:showDetail(other)); paint()
        assert(view.progress_info.label == "暂时读不到本机进度" and view.read_button.text == "开始阅读", "unreadable progress: " .. view.read_button.text)
        cat = screens:catalog(other); paint()
        for _, r in ipairs(cat.rows) do assert(not r.mark, "catalog marks the website's chapter although progress is unreadable") end
        cat:close(); view:close(); paint()
        app_stub.accountStore = real_store
    end
    -- At the last chapter there is nothing unread: the newest chapters are listed again.
    history.items[1].chapter_key = "/forum/50/58.html"
    for _, e in ipairs(other.entries) do if e.chapter_key == "/forum/50/58.html" then e.title = "最后一章" end end
    view = assert(screens:showDetail(other)); paint()
    assert(#view.latest_cells >= 1 and view.latest_cells[1].entry.chapter_key == "/forum/50/58.html"
        and not find(view[1], function(w) return w.text == "还没读的" end), "a finished book lists unread chapters")
    view:close(); paint()
    app_stub.readCache, screens.continueRemote = plain_read, plain_remote

    -- 看新章节: the first readable chapter after the furthest known position.
    local plain_cached, read_key, shown = app_stub.cached, nil, nil
    local real_read, real_show, real_mark = screens.read, screens.showDetail, screens.markSeen
    app_stub.cached = function() return book end
    screens.read = function(_, _, list) read_key = list[1].chapter_key end
    screens.showDetail = function() shown = true end
    local seen, site_key, site_error, notices = false, nil, nil, 0
    screens.markSeen = function() seen = true end
    local real_notify = screens.notify
    screens.notify = function() notices = notices + 1 end
    screens.websiteChapter = function() return site_key, site_error end
    screens:readNew({book_id = "50"})
    assert(read_key == "/forum/50/29.html" and not shown, "new chapters start at " .. tostring(read_key))
    site_key = "/forum/50/41.html"; screens:readNew({book_id = "50"})
    assert(read_key == "/forum/50/42.html" and not shown, "the website's later position was ignored: " .. tostring(read_key))
    assert(not seen, "the update mark went before anything was read")
    -- Unconfirmed positions open the detail page instead of a guess.
    for _, case in ipairs({{"/forum/50/999.html"}, {nil, {code = "TIMEOUT"}}}) do
        read_key, shown, notices, site_key, site_error = nil, nil, 0, case[1], case[2]
        screens:readNew({book_id = "50"})
        assert(read_key == nil and shown and notices == 1, "guessed a chapter from an unconfirmed position")
    end
    site_key, site_error, shown = nil, nil, nil
    read_key = nil
    local unread_book = make_book(); unread_book.book_id = "52"
    app_stub.cached = function() return unread_book end
    screens:readNew({book_id = "52"})
    assert(read_key == nil and shown, "a book without a position opened a chapter")
    screens.read, screens.showDetail, screens.markSeen, app_stub.cached = real_read, real_show, real_mark, plain_cached
    screens.notify, screens.websiteChapter = real_notify, nil

    -- Chapters kept by reading online are not "downloaded", but need no second request.
    local function publish(rev, key, pinned, kind)
        local path = evidence .. "/" .. rev .. ".epub"
        local fh = assert(io.open(path, "wb")); fh:write("synthetic"); fh:close()
        assert(acct_store:commitPublication({book_id = "53", revision = rev, epub_path = path, title = rev, book_title = "统计", kind = kind,
            pinned = pinned, entries = {{chapter_key = key, title = key, href = "c.xhtml", content_revision = rev, spine_index = 1}}}))
    end
    publish("kept", "/forum/53/1.html", false, "online_chapter")
    publish("loaded", "/forum/53/2.html", true, "custom_selection")
    local own, any = screens:downloadedKeys("53"), screens:downloadedKeys("53", true)
    assert(own["/forum/53/2.html"] and not own["/forum/53/1.html"], "a chapter kept by reading counts as downloaded")
    assert(any["/forum/53/1.html"] and any["/forum/53/2.html"], "local chapters")
    -- Managing local chapters says which ones were only kept by reading.
    local manage = screens:pickDownloads({{book_id = "53", title = "统计", publications = assert(acct_store:listPublications("53"))}}, function() end); paint()
    assert(manage.rows[1].subtitle:find("其中自动保存的 1 章", 1, true), "kept chapters are not announced: " .. manage.rows[1].subtitle)
    manage.rows[1].expand_callback(); paint()
    assert(manage.rows[2].value == "自动保存" and manage.rows[3].value == nil, "kept chapter not labelled")
    manage:close(); paint()
    print("PASS positions from the website, unread chapters, downloaded versus kept chapters")
end

-- 2. Catalog: one-row toolbar, volume collapse, locate current (auto-expands & focuses),
--    reverse sort in place, external chapter notice.
do
    local cat = assert(screens:catalog(book)); paint()
    assert(cat.toolbar_buttons and cat.toolbar_buttons.sort and cat.toolbar_buttons.locate
        and cat.toolbar_buttons.volumes and cat.toolbar_buttons.search and cat.toolbar_buttons.download,
        "catalog lacks 5-button toolbar")
    -- Opens on the page of the chapter being read.
    local function shows_current(v)
        for _, entry in ipairs(v.pages[v.page]) do if entry.item.mark then return true end end
    end
    assert(shows_current(cat), "the catalog did not open at the current chapter")
    -- Page track: one page per position, a drag previews without building, lifting builds once.
    if cat:pageCount() >= 4 then
        local bar = assert(cat.scrubber, "no page track in a long catalog")
        local function gesture(ges, x, y, from)
            UIManager:sendEvent(Event:new("Gesture", {ges = ges, pos = Geom:new{x = x, y = y, w = 0, h = 0},
                start_pos = from and Geom:new{x = from[1], y = from[2], w = 0, h = 0} or nil,
                direction = ges == "swipe" and "east" or nil, end_pos = ges == "swipe" and Geom:new{x = from[1], y = from[2], w = 0, h = 0} or nil,
                time = require("ui/time").now()}))
            paint()
        end
        local d, pages = bar.dimen, cat:pageCount()
        local mid = d.y + math.floor(d.h / 2)
        local function x_of(page) return d.x + bar:_offset(page) end
        for page = 1, pages do assert(bar:pageAt(x_of(page)) == page, "page track position " .. page) end
        assert(#bar.marks >= 2 and bar[1].text:find(" / 58 章", 1, true) or bar[1].text:find(" / 60 章", 1, true),
            "page track label: " .. bar[1].text)
        gesture("tap", x_of(pages), mid)
        assert(cat.page == pages, "a tap on the track did not change the page")
        local built = cat.body_generation
        -- The finger leaves the strip while dragging and is lifted over the list.
        gesture("pan", x_of(2), d.y - 200, {x_of(pages), mid})
        assert(bar.shown == 2 and cat.page == pages and cat.body_generation == built, "dragging built pages")
        gesture("pan_release", x_of(2), d.y - 200)
        assert(cat.page == 2 and cat.body_generation == built + 1, "lifting the finger did not open the page")
        -- A quick drag arrives as a swipe: it must follow the track, not turn one page.
        gesture("swipe", x_of(2), mid, {x_of(pages), mid})
        assert(cat.page == pages, "a quick drag turned a page instead of following the track")
        -- A drag that began in the list belongs to the list.
        gesture("pan", x_of(1), mid, {x_of(1), 300})
        assert(bar.dragging == nil and cat.page == pages, "a drag from the list moved the track")
        -- A drag whose end was lost does not take over later gestures.
        for _, ending in ipairs({"touch", "Suspend", "pan"}) do
            gesture("pan", x_of(2), mid, {x_of(pages), mid})
            assert(bar.dragging and bar.shown == 2)
            if ending == "touch" then gesture("touch", x_of(1), 300)
            elseif ending == "pan" then gesture("pan", x_of(1), 320, {x_of(1), 300}) else UIManager:broadcastEvent(Event:new("Suspend")) end
            assert(not bar.dragging and bar.shown == pages and cat.page == pages, "an unfinished drag survived " .. ending)
            gesture("pan_release", x_of(1), 300)
            assert(cat.page == pages, "a lost drag changed the page after " .. ending)
        end
        gesture("hold", x_of(1), mid); gesture("hold_release", x_of(1), mid)
        assert(cat.page == 1, "press, wait and lift did not select the page")
    end
    cat:goToPage(1); paint()
    local y0 = cat.toolbar_buttons.sort.dimen.y
    for _, k in ipairs({"sort", "locate", "volumes", "search", "download"}) do
        local b = cat.toolbar_buttons[k]
        inside_screen(b, "toolbar:" .. k)
        assert(b.dimen.y == y0 and b.dimen.h >= K.px(44) - 1, "toolbar button not on one 44 px row: " .. k)
    end
    -- The labels span the page from margin to margin.
    local margin = K.px(18)
    assert(cat.toolbar_buttons.sort.dimen.x == margin and cat.toolbar_buttons.download.dimen.x
        + cat.toolbar_buttons.download.dimen.w == Device.screen:getWidth() - margin, "toolbar leaves the margins")
    -- Chapters before the current one are grey, in either order; only the current one is marked.
    local function check_marks(where)
        local marks = 0
        for _, r in ipairs(cat.rows) do
            local n = tonumber((r.text or ""):match("^第 (%d+) 章"))
            if n then
                assert((r.dim == true) == (n < 28), where .. ": wrong read state for chapter " .. n)
                if r.mark then marks = marks + 1; assert(n == 28, where .. ": wrong chapter marked") end
            end
        end
        assert(marks == 1, where .. ": current chapter not marked once")
    end
    check_marks("in order")
    -- A high DPI setting on a narrow window: no control gets a zero or negative width.
    do
        local screen = Device.screen
        local short = math.min(screen:getWidth(), screen:getHeight())
        simulateDensity(math.floor((2 * screen:getWidth() / 150 - short / 600) * 160))
        local narrow = screens:catalog(book); paint()
        local edge = K.px(18)
        for key, b in pairs(narrow.toolbar_buttons) do
            assert(b.dimen.w > 0 and b.dimen.x >= edge and b.dimen.x + b.dimen.w <= screen:getWidth() - edge,
                "narrow toolbar: " .. key)
        end
        for _, b in ipairs({narrow.prev_button, narrow.pager_jump, narrow.next_button}) do
            assert(b.dimen.w > 0 and b.dimen.x >= edge and b.dimen.x + b.dimen.w <= screen:getWidth() - edge, "narrow pager")
        end
        narrow:goToPage(narrow:pageCount()); paint()
        assert(narrow.pager_label:getSize().w <= narrow.pager_jump.dimen.w, "page number runs under the pager buttons")
        narrow:close(); simulateDensity(nil); cat:refresh(); paint()
    end
    local total_before = #cat.rows
    -- Collapse volume 2 (where current chapter 28 lives).
    local vol2_row
    for _, r in ipairs(cat.rows) do if r.section_toggle and r.text == "第 2 卷" then vol2_row = r; break end end
    assert(vol2_row, "missing collapsible volume 2 row")
    vol2_row.callback(); paint()
    assert(#cat.rows == total_before - 20, "collapsing volume 2 did not hide its 20 chapters")

    -- Locate current chapter: auto-expands volume 2, jumps to its page, focuses that row.
    local chrome_gen = cat.render_generation
    tap(cat.toolbar_buttons.locate)
    assert(#cat.rows == total_before, "locate did not expand collapsed volume")
    assert(cat.render_generation == chrome_gen, "locate rebuilt the shell chrome")
    local sel = cat.selected
    local focused_widget = cat.layout[sel.y] and cat.layout[sel.y][sel.x]
    local found_current = false
    for _, entry in ipairs(cat.pages[cat.page]) do
        if entry.item.value == "读到这里" and entry.widget == focused_widget then found_current = true end
    end
    assert(found_current, "locate did not jump to and focus the current chapter row")
    -- Real Press (keyboard Enter) on the located row must open chapter 28, not toggle volume 1 (P0-1).
    local read_ch
    screens.read = function(_, _, entries) read_ch = entries[1].chapter_key end
    UIManager:sendEvent(Event:new("Press")); paint()
    assert(read_ch == "/forum/50/28.html", "Press on located chapter triggered wrong action: " .. tostring(read_ch))

    -- Reverse sort updates toolbar text and order in place.
    tap(cat.toolbar_buttons.sort)
    assert(cat.toolbar_buttons.sort.text == "倒序" and cat.render_generation == chrome_gen, "reverse sort failed")
    assert(cat.rows[2].text:find("第 60 章", 1, true), "first chapter in reverse order should be 60")
    check_marks("reversed")
    cat:close(); paint()
    print("PASS catalog: 1-row toolbar, volume collapse, locate expands & focuses, reverse sort in place")
end

-- 3. Download presets & confirmation: external chapters are reported explicitly (never silently dropped).
do
    local enqueued
    screens.download = function(_, b, entries, opts) enqueued = {book = b, entries = entries, opts = opts} end
    local menu = assert(screens:downloadMenu(book)); paint()
    local labels = {}
    for _, row in ipairs(menu.buttons) do labels[#labels + 1] = row[1].text end
    local joined = table.concat(labels, "|")
    assert(joined:find("按卷下载", 1, true) and joined:find("后 20 章", 1, true) and joined:find("下载整本", 1, true)
        and joined:find("起止章节", 1, true) and joined:find("手动勾选", 1, true),
        "download presets incomplete: " .. joined)
    -- Pick "下载整本": confirmation must warn about the 2 external chapters and downgrade to custom_selection.
    for _, row in ipairs(menu.buttons) do
        if row[1].text:find("下载整本", 1, true) then row[1].callback(); break end
    end
    paint()
    local confirm = top()
    assert(confirm and confirm.text and confirm.text:find("2 个站外章节", 1, true)
        and confirm.text:find("58 章", 1, true) and confirm.text:find("选章合包", 1, true),
        "confirm dialog missing external warning or downgrade: " .. tostring(confirm and confirm.text))
    UIManager:close(confirm); confirm.ok_callback(); paint()
    assert(enqueued and #enqueued.entries == 58 and enqueued.opts.pub_kind == "custom_selection",
        "mixed external whole-book must downgrade to custom_selection")
    print("PASS download menu & confirmation: presets, explicit external-chapter warning, safe downgrade")
end

-- 3b. Real main.lua jobDetail: Press (Enter) on focused footer button does NOT trigger row 1
--     (取消任务), and stale pause/cancel buttons cannot overwrite a job that already finished (P0-1 & P0-5).
do
    local PluginLoader = require("pluginloader")
    local esj_plugin
    for _, item in ipairs(PluginLoader:loadPlugins()) do if item.name == "esjleaf" then esj_plugin = item end end
    local ok_p, host = PluginLoader:createPluginInstance(assert(esj_plugin), {ui = {menu = {registerToMainMenu = function() end}}})
    assert(ok_p, host)
    host.app.client.account = {account_key = "acct-stale-job", auth_state = "AUTHENTICATED"}
    host.app.client.generation = 1
    local svcs = assert(host:services())
    local j = assert(svcs.download:enqueue({
        book = {book_id = "77", title = "任务测试书", author = "作者"},
        entries = {{chapter_key = "/forum/77/1.html", title = "第一章", kind = "chapter"}},
    }))
    local detail_view = assert(host.screens:jobDetail(j)); paint()
    -- Focus the bottom footer button (暂停) and send real Enter (Press): must pause, NOT cancel!
    detail_view.selected = {x = 1, y = #detail_view.layout}
    UIManager:sendEvent(Event:new("Press")); paint()
    local after_press = svcs.download:list()[1]
    assert(after_press and after_press.state == "PAUSED",
        "Enter on focused 暂停 triggered wrong action; state=" .. tostring(after_press and after_press.state))

    -- Reopen while PAUSED, finish the job behind the scenes, then invoke stale 取消任务: must keep READY!
    local stale_view = assert(host.screens:jobDetail(j.job_id)); paint()
    local live_job = svcs.download:list()[1]
    live_job.state = "READY"
    live_job.publication = {epub_path = evidence .. "/done-77.epub"}
    live_job.publications = {live_job.publication}
    assert(svcs.store:saveDownloadJob(live_job, {}))
    local cancel_row
    for _, r in ipairs(stale_view.rows) do if r.text == "取消任务" then cancel_row = r; break end end
    assert(cancel_row and cancel_row.callback, "missing cancel row")
    cancel_row.callback(); paint()
    local still_ready = svcs.download:list()[1]
    assert(still_ready and still_ready.state == "READY" and still_ready.publication,
        "stale jobDetail overwrote completed READY job: state=" .. tostring(still_ready and still_ready.state))
    -- Continuing at the website's position: it is asked again, and a position that is no longer
    -- ahead of this device changes nothing here.
    do
        local entries = {}
        for i = 1, 5 do entries[i] = {kind = "chapter", chapter_key = "/forum/78/" .. i .. ".html", title = "第 " .. i .. " 话"} end
        local shelf_book = {book_id = "78", title = "续读书", entries = entries}
        assert(svcs.store:saveProgress({book_id = "78", chapter_key = entries[3].chapter_key, local_seq = 1, updated_at = os.time()}))
        local site, accepted, opened = nil, 0, nil
        local real_sync, real_run, real_task, real_read = host.syncService, host.app.run, host.screens.task, host.screens.read
        host.syncService = function() return {remoteHistory = function() return {book_id = "78", chapter_key = site} end,
            acceptRemote = function() accepted = accepted + 1; return true end} end
        host.app.run = function(_, _, fn) return fn() end
        host.screens.task = function(_, fn) fn() end
        host.screens.read = function(_, _, list) opened = list[1].chapter_key end
        for _, at in ipairs({2, 3}) do
            site = entries[at].chapter_key
            host.screens:continueRemote(shelf_book, "ahead"); paint()
            local message
            for _, w in ipairs(UIManager._window_stack) do
                if not w.widget.toast and (w.widget.text or ""):find("已保留本机进度", 1, true) then message = w.widget end
            end
            assert(accepted == 0 and opened == nil and message, "went back to chapter " .. at)
            UIManager:close(message); paint()
        end
        site = entries[5].chapter_key
        -- The position here cannot be read: nothing is replaced either.
        local real_store = host.app.accountStore
        host.app.accountStore = function()
            return setmetatable({getProgress = function() return nil, {code = "STORAGE_BUSY"} end}, {__index = svcs.store})
        end
        host.screens:continueRemote(shelf_book, "ahead"); paint()
        host.app.accountStore = real_store
        assert(accepted == 0 and opened == nil, "an unreadable local position was replaced")
        host.screens:continueRemote(shelf_book, "ahead")
        assert(accepted == 1 and opened == site, "a later website position did not open")
        -- Chosen explicitly in the sync menu, an earlier position is accepted.
        site = entries[2].chapter_key
        host.screens:continueRemote(shelf_book)
        assert(accepted == 2 and opened == site, "the explicit choice was refused")
        -- Offered as "not read here": a position saved meanwhile stays.
        accepted, opened = 0, nil
        host.screens:continueRemote(shelf_book, "unread"); paint()
        assert(accepted == 0 and opened == nil, "a local position was replaced by an unread offer")
        -- Offline, the saved record opens only a chapter that is on this device.
        local offline_book = {book_id = "79", title = "离线续读", entries = {{kind = "chapter", chapter_key = "/forum/79/1.html", title = "一"},
            {kind = "chapter", chapter_key = "/forum/79/2.html", title = "二"}}}
        local offline_path = evidence .. "/offline-79.epub"
        local offline_file = assert(io.open(offline_path, "wb")); offline_file:write("synthetic"); offline_file:close()
        assert(svcs.store:commitPublication({book_id = "79", revision = "o79", epub_path = offline_path, title = "离线续读", book_title = "离线续读",
            kind = "online_chapter", pinned = false, entries = {{chapter_key = "/forum/79/2.html", title = "二", href = "c.xhtml",
                content_revision = "o", spine_index = 1}}}))
        -- The website's list may not reach back to the book: unknown, never "not read".
        host.syncService = function() return {remoteHistory = function(_, id) return {book_id = id, precision = "unknown", missing = true} end} end
        local key, key_error = host.screens:websiteChapter("79")
        assert(key == nil and key_error and key_error.code == "REMOTE_UNKNOWN", "a book missing from the website's list")
        host.syncService = function() return {remoteHistory = function(_, id) return {book_id = id, chapter_key = "/forum/79/2.html"} end} end
        assert(host.screens:websiteChapter("79") == "/forum/79/2.html")
        assert(type(host.screens:isOffline()) == "boolean")
        host.syncService = function() return {remoteHistory = function() return nil, {code = "NETWORK_OFFLINE", message = "x"} end} end
        local errors, real_error = 0, host.screens.error
        host.screens.error = function() errors = errors + 1 end
        host.screens:continueRemote(offline_book, "unread", offline_book.entries[1])
        assert(errors == 1 and opened == nil, "offline: a chapter that is not here")
        host.screens:continueRemote(offline_book, "unread", offline_book.entries[2])
        assert(errors == 1 and opened == "/forum/79/2.html", "offline: a chapter kept on this device did not open")
        host.screens.error = real_error
        host.syncService, host.app.run, host.screens.task, host.screens.read = real_sync, real_run, real_task, real_read
    end
    -- 已下载: downloaded books first with their own count; chapters kept by reading say so.
    do
        local function publish(id, n, pinned)
            local entries = {}
            for i = 1, n do entries[i] = {chapter_key = "/forum/" .. id .. "/" .. i .. ".html", title = "章", href = i .. ".xhtml",
                content_revision = "r" .. i, spine_index = i} end
            local path = evidence .. "/shelf-" .. id .. tostring(pinned) .. ".epub"
            local fh = assert(io.open(path, "wb")); fh:write("synthetic"); fh:close()
            assert(svcs.store:commitPublication({book_id = id, revision = "s" .. id .. tostring(pinned), epub_path = path, title = "书" .. id,
                book_title = "书" .. id, kind = "custom_selection", pinned = pinned, entries = entries}))
        end
        publish("81", 2, false); publish("80", 3, true); publish("82", 1, false); publish("82", 4, true)
        local shown
        local real_view = host.screens.libraryView
        host.screens.libraryView = function(_, options) shown = options.books end
        host.screens:localLibrary()
        host.screens.libraryView = real_view
        local meta, order = {}, {}
        for i, b in ipairs(shown) do meta[b.book_id], order[b.book_id] = b.meta, i end
        assert(meta["80"] == "已下载 3 章" and meta["82"] == "已下载 4 章" and meta["81"] == "自动保存 2 章",
            "counts: " .. tostring(meta["80"]) .. " " .. tostring(meta["82"]) .. " " .. tostring(meta["81"]))
        assert(order["81"] > order["80"] and order["81"] > order["82"], "kept chapters are listed before downloads")
    end
    host.screens:exit(); paint()
    print("PASS jobDetail: real Press activates focused footer (not row 1), stale view never overwrites READY")
end

-- 4. End-to-end real WorkerBus non-blocking background download:
--    real local HTTP/1.1 server (1 normal chapter + 1 password chapter), real SQLite store,
--    zero TrapWidget modals, ProgressStrip in-place repaint, WAITING_PASSWORD unlock -> valid EPUB.
local trap_shown = 0
local orig_trap_new = TrapWidget.new
TrapWidget.new = function(...) trap_shown = trap_shown + 1; return orig_trap_new(...) end

local srv_port_file = evidence .. "/ch_srv.port"
local srv_script = evidence .. "/ch_srv.py"
do
    local f = assert(io.open(srv_script, "wb"))
    f:write([[
import http.server, json, os, socketserver, sys, urllib.parse
port_file = sys.argv[1]
class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
    allow_reuse_address = True
    daemon_threads = True
class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *args): pass
    def send_body(self, code, body, ctype="text/html; charset=utf-8"):
        data = body.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)
    def do_GET(self):
        if self.path == "/forum/90/1.html":
            self.send_body(200, '<html><body><div class="forum-content"><p>第一章非阻塞后台下载正文。</p></div></body></html>')
        elif self.path == "/forum/90/2.html":
            self.send_body(200, '<html><body><div class="forum-content"><div id="oops">密碼章節</div><input id="pw" name="pw"><button class="btn-send-pw">送出</button></div></body></html>')
        else:
            self.send_body(404, "not found")
    def do_POST(self):
        length = int(self.headers.get("Content-Length") or "0")
        raw = self.rfile.read(length).decode("utf-8", "replace")
        if self.path == "/forum/90/2.html" and "getAuthToken" in raw:
            self.send_body(200, "<JinJing>tok-90</JinJing>")
        elif self.path == "/inc/forum_pw.php":
            qs = urllib.parse.parse_qs(raw)
            if qs.get("pw", [""])[0] == "open-sesame":
                self.send_body(200, json.dumps({"status": 200, "html": "<p>第二章密码解锁后的正文。</p>"}), "application/json")
            else:
                self.send_body(200, json.dumps({"status": 206}), "application/json")
        else:
            self.send_body(404, "not found")
srv = Server(("127.0.0.1", 0), Handler)
with open(port_file + ".tmp", "w") as fp: fp.write(str(srv.server_address[1]))
os.replace(port_file + ".tmp", port_file)
srv.serve_forever()
]])
    f:close()
end
local pid_file = evidence .. "/ch_srv.pid"
assert(os.execute(string.format("python3 %q %q >/dev/null 2>&1 & echo $! > %q", srv_script, srv_port_file, pid_file)) == 0)
local port
for _ = 1, 50 do
    local pf = io.open(srv_port_file, "r")
    if pf then port = tonumber(pf:read("*a")); pf:close(); if port then break end end
    socket.sleep(0.05)
end
assert(port, "local chapter server failed to start")

local bus
local completed = false
local function cleanup_server()
    if bus then pcall(bus.shutdown, bus) end
    local pf = io.open(pid_file, "r")
    if pf then local pid = pf:read("*a"):match("%d+"); pf:close(); if pid then os.execute("kill " .. pid .. " >/dev/null 2>&1") end end
    TrapWidget.new = orig_trap_new
end

local origin = "http://127.0.0.1:" .. tostring(port)
local dl_store = App.accountStoreFor(evidence .. "/dl", "acct-bg")
local real_http = Http.new{origin = origin, test_mode = true, min_interval = 0}
local real_client = Client.new{http = real_http}
real_client.account = {account_key = "acct-bg", auth_state = "AUTHENTICATED"}
real_client.generation = 1
local real_reading = Reading.new{store = dl_store, client = real_client, root = dl_store.root}
local real_download = Download.new{store = dl_store, reading = real_reading, account_key = "acct-bg",
    has_sidecar = function() return false end, active_doc_path = function() return nil end}

bus = Bus.new{
    plugin_root = root,
    koreader_root = assert(os.getenv("KOREADER_DIR")),
    staging_dir = evidence .. "/dl-staging",
    config = {origin = origin, test_mode = true, keep_alive = true, allow_gzip = false, min_interval = 0},
}

local shelf = Library:new{title = "书架", books = {{book_id = "1", title = "伴读测试"}}}
UIManager:show(shelf); paint()
local strip_updates = 0
local queue
queue = DownloadQueue.new{
    bus = bus,
    context = function()
        return {
            services = {store = dl_store, reading = real_reading, download = real_download},
            snapshot = real_client:snapshot(),
            capabilities = real_client.capabilities,
        }
    end,
    throttle_s = 0,
    notify = function() end,
    on_change = function(sum)
        strip_updates = strip_updates + 1
        shelf:setProgressStrip(sum and {text = sum.text, callback = function() end} or nil)
    end,
}

local bg_book = {book_id = "90", title = "后台密码测试书", author = "作者"}
local bg_entries = {
    {chapter_key = "/forum/90/1.html", source_url = "/forum/90/1.html", title = "第一章", kind = "chapter"},
    {chapter_key = "/forum/90/2.html", source_url = "/forum/90/2.html", title = "第二章密", kind = "chapter"},
}
local job = assert(real_download:enqueue({book = bg_book, entries = bg_entries}))
queue:enqueueAndStart(job)

local unlocked = false
local deadline = os.time() + 20
local function poll()
    local jobs = real_download:list()
    local cur = jobs and jobs[1]
    if cur and cur.state == "WAITING_PASSWORD" and not unlocked then
        -- Must NOT have popped a password InputDialog or TrapWidget on top of the shelf.
        assert(trap_shown == 0, "background download opened TrapWidget")
        assert(not (top() and top().getInputText), "background download interrupted UI with a password modal")
        assert(shelf.progress_strip and shelf.progress_strip.text:find("需章节密码", 1, true),
            "ProgressStrip did not show WAITING_PASSWORD: " .. tostring(shelf.progress_strip and shelf.progress_strip.text))
        -- Verify ProgressStrip text updates in place without rebuilding the shelf.
        local g = shelf.render_generation
        shelf:setProgressStrip{text = "测试原地更新", callback = function() end}; paint()
        assert(shelf.render_generation == g and shelf.progress_strip_widget.text == "测试原地更新",
            "ProgressStrip text update rebuilt the shelf")
        unlocked = true
        assert(real_download:resume(cur))
        queue:unlock(cur.job_id, "open-sesame")
    elseif cur and cur.state == "READY" then
        assert(trap_shown == 0, "background download opened TrapWidget")
        assert(unlocked, "should have paused for password first")
        assert(Epub.exists(cur.publication.epub_path), "final EPUB missing")
        assert(shelf.progress_strip == nil, "ProgressStrip did not clear after completion")
        assert(strip_updates >= 2, "ProgressStrip did not update")
        shelf:close(); paint()
        completed = true
        print("PASS real WorkerBus non-blocking download: 0 TrapWidgets, ProgressStrip in-place, WAITING_PASSWORD unlock -> EPUB")
        cleanup_server()
        UIManager:quit(0)
        return
    end
    if os.time() > deadline then
        cleanup_server()
        error("timed out waiting for background download; state=" .. tostring(cur and cur.state)
            .. " err=" .. tostring(cur and cur.last_error))
    end
    UIManager:scheduleIn(0.1, poll)
end
UIManager:scheduleIn(0.1, poll)
local ok_run, run_err = xpcall(function() UIManager:run() end, debug.traceback)
cleanup_server()
assert(ok_run, run_err)
assert(completed, "background download assertions did not complete")
print("PASS ui-detail-download")
