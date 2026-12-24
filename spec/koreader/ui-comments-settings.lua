-- Stage 5.4 native suite: comments (glyph filter keeps rare CJK, order toggle in place, full text
-- and reply sheet, drafts survive cancel/failure/uncertain writes), grouped 我的 page, storage
-- categories (cover cache, browse cache keeps details, dead-PID temp sweep), and reader
-- integration (Dispatcher actions, KOReader's file-manager menu entry left untouched, non-modal
-- first/last-chapter notice). Real KOReader widgets and real SQLite stores, no network.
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
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local Screens = require("esjzone.ui.screens")
local App = require("esjzone.services.application")
local Epub = require("esjzone.infra.epub")

local function paint() UIManager:forceRePaint() end
-- Topmost window that is not a toast (toasts never take input).
local function top_view()
    for i = #UIManager._window_stack, 1, -1 do
        local w = UIManager._window_stack[i].widget
        if not w.toast then return w end
    end
end
local function confirm_ok()
    local box = top_view()
    assert(box.ok_callback, "no confirmation box")
    UIManager:close(box); box.ok_callback(); paint()
end
local function texts(sheet) local out = {}; for _, row in ipairs(sheet.buttons) do out[#out+1] = row[1].text end; return out end
UIManager:show(WidgetContainer:new{dimen = Device.screen:getSize():copy()}); paint()

local data_root = evidence .. "/data"
local global = App.globalStore(data_root)
local account = App.accountStoreFor(data_root, "acct-ui54")
local posted, post_result = {}, nil
local client = {
    capabilities = {},
    comments = function() return {items = {}} end,
    postComment = function(_, path, text, reply_key)
        posted[#posted+1] = {path = path, text = text, reply_key = reply_key}
        return post_result()
    end,
}
local app = {store = global, client = client, root = data_root,
    worker = {run = function(_, fn) return fn() end}}
function app:account() return {account_key = "acct-ui54", auth_state = "AUTHENTICATED"} end
function app:accountStore() return account end
function app:run(_, fn) return fn(client) end
function app:cacheKey(kind, id) return "cache/" .. kind .. "/" .. tostring(id) end
app.readCache, app.writeCache = App.readCache, App.writeCache
local screens = Screens.new{app = app}
screens.loadCovers = function() end
function screens:task(fn, done) local ok, e = pcall(fn); if done then done(ok) end; assert(ok, e) end
local notices = {}
local orig_notify = screens.notify
screens.notify = function(s, text, ...) notices[#notices+1] = text; return orig_notify(s, text, ...) end

-- 1. Comments: newest first, glyph filter keeps CJK Extension B, order toggles in place,
--    tap opens full text (no reply key) or a sheet with 查看全文 / 回复.
do
    local ext_b = "\240\160\128\139" -- U+2000B (CJK Extension B)
    local emoji = "\240\159\152\128" -- U+1F600
    local page = {items = {
        {author = "甲", floor = "#1", time = "1 天前", text = "最早的评论" .. emoji .. "\239\184\143"},
        {author = "乙", floor = "#2", time = "1 小时前", text = "生僻字" .. ext_b .. "保留", reply_key = "r2"},
    }}
    local view = assert(screens:showComments("第 1 章", "/forum/1/1.html", page)); paint()
    assert(view._pager_h == 0, "single-page comments should collapse the empty pager strip")
    -- Consistent two-pass geometry: rebuild() and refreshBody() use the exact same _body_h.
    local bh_before, pc_before = view._body_h, view:pageCount()
    view:refreshBody(); paint()
    assert(view._body_h == bh_before and view._pager_h == 0 and view:pageCount() == pc_before,
        "refreshBody changed collapsed single-page geometry")
    -- If rows later grow past 1 page, refreshBody() rebuilds once to restore the pager.
    local saved_rows = view.rows
    local many = {}
    for i = 1, 40 do many[i] = {text = "长评 " .. i, body = "第 " .. i .. " 条评论正文"} end
    view.rows = many; view:invalidateRows(); view:refreshBody(); paint()
    assert(view:pageCount() > 1 and view._pager_h > 0, "growing past 1 page did not restore pager")
    view.rows = saved_rows; view:invalidateRows(); view:refreshBody(); paint()
    assert(view:pageCount() == 1 and view._pager_h == 0, "shrinking back to 1 page via refreshBody did not collapse pager")
    assert(view.rows[1].text == "乙" and view.rows[2].text == "甲", "comments are not newest first")
    assert(view.rows[1].body == "生僻字" .. ext_b .. "保留", "a rare CJK character was dropped")
    assert(view.rows[2].body == "最早的评论", "emoji or variation selector kept: " .. view.rows[2].body)
    local chrome = view.render_generation
    view.action_buttons.order.callback(); paint()
    assert(view.rows[1].text == "甲" and view.render_generation == chrome, "order toggle rebuilt the shell")
    assert(view.action_buttons.order.text == "最早在前", "order button label not updated in place")
    view.rows[1].callback(); paint()
    assert(top_view().text == "最早的评论", "a comment without reply key did not open its full text")
    UIManager:close(top_view()); paint()
    view.rows[2].callback(); paint()
    local sheet = top_view()
    assert(table.concat(texts(sheet), ",") == "查看全文,回复", "comment sheet: " .. table.concat(texts(sheet), ","))
    UIManager:close(sheet); paint()

    -- 2. Drafts: cancel keeps the text; an uncertain write keeps it and is not resent; success clears it.
    screens:writeComment("第 1 章", "/forum/1/1.html", nil, view); paint()
    local dialog = top_view()
    dialog:setInputText("我的长评论")
    dialog.button_table:getButtonById("close").callback(); paint()
    screens:writeComment("第 1 章", "/forum/1/1.html", nil, view); paint()
    dialog = top_view()
    assert(dialog:getInputText() == "我的长评论", "cancel lost the draft")
    post_result = function() return nil, {code = "WRITE_UNCERTAIN", message = "uncertain"} end
    dialog.buttons[1][2].callback(); paint()
    assert(#posted == 1 and top_view().text and top_view().text:find("草稿已保留", 1, true), "uncertain write message")
    UIManager:close(top_view()); paint()
    screens:writeComment("第 1 章", "/forum/1/1.html", nil, view); paint()
    dialog = top_view()
    assert(dialog:getInputText() == "我的长评论", "an uncertain write lost the draft")
    assert(#posted == 1, "an uncertain write was resent without the user")
    post_result = function() return {items = {{author = "我", floor = "#3", time = "刚刚", text = "我的长评论"}}} end
    dialog.buttons[1][2].callback(); paint()
    assert(#posted == 2 and view.closed and top_view().rows[1].text == "我", "successful send did not show the new list")
    assert(notices[#notices] == "评论已发送", "no sent notice")
    local fresh = top_view()
    screens:writeComment("第 1 章", "/forum/1/1.html", nil, fresh); paint()
    assert(top_view():getInputText() == "", "a sent draft was offered again")
    UIManager:close(top_view()); fresh:close(); paint()
    -- Reply drafts are separate from the thread draft.
    screens:writeComment("第 1 章", "/forum/1/1.html", {author = "乙", reply_key = "r2"}, nil); paint()
    top_view():setInputText("回复草稿"); top_view().button_table:getButtonById("close").callback(); paint()
    screens:writeComment("第 1 章", "/forum/1/1.html", nil, nil); paint()
    assert(top_view():getInputText() == "", "a reply draft leaked into the thread draft")
    top_view():setInputText("甲的草稿"); top_view().button_table:getButtonById("close").callback(); paint()
    local own_account = app.account
    app.account = function() return {account_key = "acct-other", auth_state = "AUTHENTICATED"} end
    screens:writeComment("第 1 章", "/forum/1/1.html", nil, nil); paint()
    assert(top_view():getInputText() == "", "a draft leaked to another account")
    UIManager:close(top_view()); paint()
    app.account = own_account
    -- Quotes take two grey lines above the text; the full text keeps them. Site times are shortened.
    do
        local quoted = assert(screens:showComments("书名", "/detail/1.html", {items = {{author = "丙", id = "9",
            time = os.date("%Y") .. "-03-05 21:03:11", quote = string.rep("被引用的长评论", 60), text = "同意"},
            {author = "丁", id = "10", time = "2019-12-01 08:00:00", text = "旧评论"}}})); paint()
        local row = quoted.rows[2]
        assert(row.body == "同意" and row.value == "3 月 5 日 21:03" and quoted.rows[1].value == "2019 年 12 月 1 日", "comment head: " .. row.value)
        local function find_text(w, want)
            if w.text == want then return w end
            for _, c in ipairs(w) do local f = type(c) == "table" and find_text(c, want); if f then return f end end
        end
        local cell
        for _, entry in ipairs(quoted.pages[1]) do if entry.item == row then cell = entry.widget end end
        assert(find_text(cell, row.quote):getVisLineCount() == 2, "a quote takes more than two lines")
        row.callback(); paint()
        assert(top_view().text:find("被引用的长评论", 1, true) and top_view().text:find("同意", 1, true), "full text lost the quote")
        UIManager:close(top_view()); quoted:close(); paint()
    end
    -- The saved list opens at once; the site's answer updates it in place. A cancelled update is
    -- tried again, a failed one says so and keeps the list.
    do
        local pending, schedule = {}, UIManager.scheduleIn
        UIManager.scheduleIn = function(_, _, fn) pending[#pending+1] = fn end
        local unschedule = UIManager.unschedule
        UIManager.unschedule = function(_, fn)
            for i = #pending, 1, -1 do if pending[i] == fn then table.remove(pending, i) end end
            return unschedule(UIManager, fn)
        end
        local function next_timer() local list = pending; pending = {}; for _, fn in ipairs(list) do fn() end; paint() end
        local calls, answer = 0, nil
        app.cached = function(_, kind, path, _, opts) calls = calls + 1; assert(kind == "comments" and path == "/forum/1/2.html"); return answer(opts) end
        local first = {items = {{id = "1", author = "甲", text = "第一条"}}}
        answer = function(opts) assert(not opts.quiet, "nothing on screen: the wait must be visible"); app:writeCache("comments", "/forum/1/2.html", first); return first end
        screens:comments("第 2 章", "/forum/1/2.html"); paint()
        local list = top_view()
        assert(calls == 1 and #list.rows == 1 and list.caption == "第 2 章 · 1 条", "first load: " .. tostring(list.caption))
        list:close(); paint()
        answer = function(opts) assert(opts.quiet); return nil, {code = "CANCELLED", message = "x"} end
        screens:comments("第 2 章", "/forum/1/2.html"); paint()
        list = top_view()
        assert(calls == 1 and #list.rows == 1 and list.caption:find("正在更新", 1, true), "the saved list did not open first")
        -- The editor above the list postpones the update.
        screens:writeComment("第 2 章", "/forum/1/2.html", nil, list); paint()
        for _ = 1, 70 do next_timer() end
        assert(calls == 1, "comments were requested under the editor")
        UIManager:close(top_view()); paint()
        next_timer(); assert(calls == 2 and #pending == 1, "a cancelled update was not tried again")
        answer = function() return {items = {{id = "1", author = "甲", text = "第一条"}, {id = "2", author = "乙", text = "第二条"}}} end
        local chrome_gen = list.render_generation
        next_timer()
        assert(not list.closed and #list.rows == 2 and list.rows[1].text == "乙" and list.caption == "第 2 章 · 2 条"
            and list.render_generation == chrome_gen, "the open list was not updated in place")
        answer = function() return nil, {code = "TIMEOUT", message = "x"} end
        list.action_buttons.refresh.callback(); next_timer()
        assert(#list.rows == 2 and list.notice and list.notice.text:find("更新失败", 1, true), "failed update")
        -- A refresh by hand replaces the pending retry: one request, and the failure note goes.
        answer = function() return nil, {code = "CANCELLED", message = "x"} end
        list.action_buttons.refresh.callback()
        assert(#pending == 1, "no retry pending")
        calls = 0
        answer = function() return {items = {{id = "2", author = "乙", text = "第二条"}}} end
        list.action_buttons.refresh.callback(); paint()
        for _ = 1, 3 do next_timer() end
        assert(calls == 1 and list.notice == nil and #list.rows == 1, "refresh: " .. calls .. " requests")
        answer = function() return nil, {code = "CANCELLED", message = "x"} end
        list.action_buttons.refresh.callback()
        assert(#pending == 1, "no retry pending before closing")
        list:close(); paint()
        calls = 0
        for _ = 1, 3 do next_timer() end
        assert(calls == 0 and #pending == 0, "a closed list was updated")
        UIManager.scheduleIn, UIManager.unschedule = schedule, unschedule
        assert(account:clearBrowseCache())
    end
    print("PASS comments: newest first, CJK Ext-B kept, emoji dropped, order in place, full text/reply, drafts")
end

-- 3. 我的 is grouped; storage page clears covers and browse pages but keeps book details.
do
    local view = assert(screens:more()); paint()
    local sections = {}
    for _, row in ipairs(view.rows) do if row.section then sections[#sections+1] = row.text end end
    assert(table.concat(sections, ",") == "账号,阅读与同步,下载与存储,外观与诊断", "我的 sections: " .. table.concat(sections, ","))
    -- One page on portrait screens, also with the download strip; measured heights match the rows.
    local had_strip = view.progress_strip
    view:setProgressStrip{text = "下载中", ratio = 0.5}; paint()
    if Device.screen:getHeight() > Device.screen:getWidth() then
        assert(view:pageCount() == 1, "我的 needs a second page")
    end
    for _, entry in ipairs(view.pages[view.page]) do
        assert(entry.widget:getSize().h == entry.h, "我的 row height: " .. tostring(entry.item and entry.item.text))
        assert(entry.head or entry.item.section or entry.h == require("esjzone.ui.kit").px(44), "a line under every settings row")
    end
    view:setProgressStrip(had_strip); paint()
    -- The download row follows the queue while the page stays open.
    do
        local plugin, sum = screens.plugin, nil
        screens.plugin = {downloadSummary = function() return sum end}
        local function has(widget, text)
            if widget.text == text then return true end
            for _, c in ipairs(widget) do if type(c) == "table" and has(c, text) then return true end end
        end
        for _, step in ipairs({{3, "3 / 10 章"}, {4, "4 / 10 章"}, {}}) do
            sum = step[1] and {text = "下载中", done = step[1], total = 10, ratio = step[1] / 10} or nil
            screens:syncProgressStrip(sum); paint()
            for i, r in ipairs(view.rows) do
                if r.text == "下载任务" then
                    assert(r.value == step[2], "download row did not follow the queue: " .. tostring(r.value))
                    local entry = view._entry_of[i]
                    assert(not step[2] or view._page_of[i] ~= view.page or has(entry.widget, step[2]), "download row not redrawn")
                end
            end
        end
        screens.plugin = plugin
    end
    local function my_row(v, text) for _, r in ipairs(v.rows) do if r.text == text then return r end end end
    for _, r in ipairs(view.rows) do assert(r.text ~= "用本机进度覆盖网站", "overwrite is still a direct button on 我的") end
    -- Preload is a choice of 关闭 / 前后 1 章 / 前后 2 章; the choice is saved.
    my_row(view, "预加载章节").callback(); paint()
    local sheet = top_view()
    assert(table.concat(texts(sheet), ",") == "关闭,✓ 前后各 1 章,前后各 2 章", "preload sheet: " .. table.concat(texts(sheet), ","))
    sheet.buttons[3][1].callback(); paint()
    assert(global:getPreferences().preload == 2 and my_row(screens.library, "预加载章节").value == "前后 2 章", "preload not saved")
    -- Grid density changes the real shelf root (tabs, navigation, notice strip) at every size.
    local sizes = {}
    local sample = {}
    for i = 1, 60 do sample[i] = {book_id = "d" .. i, title = "书 " .. i} end
    for _, d in ipairs({"compact", "standard", "comfortable"}) do
        assert(global:setPreferences({grid_density = d}))
        local shelf = assert(screens:libraryView{tab = "local", books = sample, notice = {text = "离线快照"}}); paint()
        sizes[d] = shelf.page_size
        shelf:close(); paint()
    end
    -- A density change keeps the first visible book of a restored shelf on screen.
    local shelf = assert(screens:libraryView{tab = "local", books = sample, state_key = "density-test", restore_state = true,
        fetched_at = os.time()}); paint()
    shelf:goToPage(3); paint()
    local first = shelf:visibleBooks()[1].book_id
    shelf:close(); paint()
    assert(global:setPreferences({grid_density = "compact"}))
    shelf = assert(screens:libraryView{tab = "local", books = {}, state_key = "density-test", restore_state = true}); paint()
    local kept = false
    for _, b in ipairs(shelf:visibleBooks()) do if b.book_id == first then kept = true end end
    assert(kept, "a density change lost the shelf position")
    shelf:close(); paint()
    -- An anchor on the trailing short screen of a list with more website pages stays visible.
    local Library = require("esjzone.ui.library")
    local probe = Library:new{title = "书架", books = {}}
    local per = probe.page_size; probe:free()
    local long = {}
    for i = 1, 3 * per + 2 do long[i] = {book_id = "t" .. i, title = "书 " .. i} end
    local tail = Library:new{title = "书架", books = long, on_next = function() end, anchor = "t" .. (3 * per + 2)}
    UIManager:show(tail); paint()
    local last_seen = false
    for _, b in ipairs(tail:visibleBooks()) do if b.book_id == "t" .. (3 * per + 2) then last_seen = true end end
    assert(last_seen, "an anchor on the trailing short screen was clamped away")
    tail:close(); paint()
    -- With a download running, the strip is part of the first layout: a shelf saved with the
    -- strip on page 2 reopens on the same books.
    local plugin_before = screens.plugin
    screens.plugin = {downloadSummary = function() return {text = "下载中 · 测试 1/5 章"} end}
    shelf = assert(screens:libraryView{tab = "local", books = sample, state_key = "strip-test", restore_state = true,
        fetched_at = os.time()}); paint()
    assert(shelf.progress_strip, "the shelf opened without the running download strip")
    shelf:goToPage(2); paint()
    local strip_first = shelf:visibleBooks()[1].book_id
    shelf:close(); paint()
    shelf = assert(screens:libraryView{tab = "local", books = {}, state_key = "strip-test", restore_state = true}); paint()
    kept = false
    for _, b in ipairs(shelf:visibleBooks()) do if b.book_id == strip_first then kept = true end end
    assert(kept, "the download strip moved the restored shelf position")
    shelf:close(); paint()
    screens.plugin = plugin_before
    assert(global:setPreferences({grid_density = "standard"}))
    assert(sizes.compact > sizes.standard and sizes.standard > sizes.comfortable,
        string.format("density does not change the grid: %d %d %d", sizes.compact, sizes.standard, sizes.comfortable))
    screens:more(); paint()
    my_row(screens.library, "书架网格").callback(); paint()
    top_view().buttons[3][1].callback(); paint()
    assert(global:getPreferences().grid_density == "comfortable", "grid density not saved")
    -- 封面 is one choice of four: 无封面 / 书名页 / 竖排 / 左下对齐. A style turns website covers on and
    -- sets the text cover; 无封面 turns website covers off and keeps the last style.
    local Kit = require("esjzone.ui.kit")
    assert(my_row(screens.library, "封面").value == "书名页", "default cover choice")
    my_row(screens.library, "封面").callback(); paint()
    local labels = {}
    for _, l in ipairs(texts(top_view())) do labels[#labels+1] = (l:gsub("（.*", "")) end
    assert(table.concat(labels, ",") == "无封面,✓ 书名页,竖排,左下对齐", "cover sheet: " .. table.concat(labels, ","))
    top_view().buttons[3][1].callback(); paint()
    local p = global:getPreferences()
    assert(p.cover_style == "vertical" and p.covers ~= false and Kit.jacketStyle() == "vertical"
        and screens:coverService():isEnabled() and my_row(screens.library, "封面").value == "竖排", "竖排 not applied")
    my_row(screens.library, "封面").callback(); paint()
    top_view().buttons[1][1].callback(); paint()
    p = global:getPreferences()
    assert(p.covers == false and p.cover_style == "vertical" and not screens:coverService():isEnabled()
        and my_row(screens.library, "封面").value == "无封面", "无封面 not applied")
    my_row(screens.library, "封面").callback(); paint()
    top_view().buttons[2][1].callback(); paint()
    p = global:getPreferences()
    assert(p.covers == true and p.cover_style == "page" and Kit.jacketStyle() == "page" and screens:coverService():isEnabled(),
        "书名页 did not turn covers back on")
    -- An open detail page drops the website cover it was opened with when covers are switched off.
    local fake = {book = {book_id = "77"}, cover_path = "esjcover:stale", queueCovers = function() end,
        setCover = function() end, refreshBody = function(v) v.refreshed = true end}
    screens.windows[fake] = true
    UIManager._window_stack[#UIManager._window_stack + 1] = {widget = fake}
    screens:coverService():setEnabled(false)
    screens:refreshOpenCovers()
    table.remove(UIManager._window_stack); screens.windows[fake] = nil
    screens:coverService():setEnabled(true)
    assert(fake.cover_path == nil and fake.refreshed, "detail page kept its website cover after 无封面")
    -- Sync page: the overwrite names its scope and runs only after confirmation.
    local overwrites = 0
    local sent_set
    screens.plugin = {overwriteLocalProgress = function(_, set) overwrites = overwrites + 1; sent_set = set end, flushPending = function() end}
    -- No local position: nothing to overwrite.
    my_row(screens.library, "阅读进度同步").callback(); paint()
    assert(my_row(top_view(), "用本机进度覆盖网站").callback == nil, "overwrite offered without any local position")
    top_view():close(); paint()
    -- One read book plus an unread download: the scope counts only the read one.
    assert(account:saveProgress({book_id = "41", chapter_key = "/forum/41/1.html", local_seq = 1, updated_at = os.time()}))
    local unread = data_root .. "/unread.epub"
    local uf = assert(io.open(unread, "wb")); uf:write("x"); uf:close()
    assert(account:commitPublication({book_id = "42", revision = "r42", epub_path = unread, title = "未读", book_title = "未读",
        author = "A", kind = "offline_book",
        entries = {{chapter_key = "/forum/42/1.html", title = "一", href = "c1.xhtml", content_revision = "c", spine_index = 1}}}))
    assert(account:saveOutbox({book_id = "41", event_id = "e1", chapter_key = "/forum/41/1.html", local_seq = 1}))
    -- The pending count is redrawn when a send finishes.
    screens.plugin.flushPending = function(_, _, _, _, on_done) assert(account:clearOutbox("41")); on_done() end
    my_row(screens.library, "阅读进度同步").callback(); paint()
    local sync = top_view()
    assert(my_row(sync, "待同步").value == "1 本", "pending count")
    my_row(sync, "立即发送待同步记录").callback(); paint()
    assert(my_row(sync, "待同步").value == "0 本", "pending count not refreshed after the send")
    local over = my_row(sync, "用本机进度覆盖网站")
    assert(over and over.value == "1 本", "overwrite scope: " .. tostring(over and over.value))
    over.callback(); paint()
    local box = top_view()
    assert(box.text and box.text:find("1 本作品", 1, true) and overwrites == 0, "overwrite ran without confirmation")
    -- A position saved while the box is open (suspend) changes the scope: nothing is sent, ask again.
    assert(account:saveProgress({book_id = "43", chapter_key = "/forum/43/1.html", local_seq = 1, updated_at = os.time()}))
    UIManager:close(box); box.ok_callback(); paint()
    assert(overwrites == 0, "a changed scope was sent without a new confirmation")
    assert(my_row(sync, "用本机进度覆盖网站").value == "2 本", "the page did not show the new scope")
    my_row(sync, "用本机进度覆盖网站").callback(); paint()
    box = top_view()
    UIManager:close(box); box.ok_callback(); paint()
    assert(overwrites == 1 and sent_set["41"] and sent_set["43"] and not sent_set["42"], "confirmed overwrite did not send the shown set")
    sync:close(); paint()
    -- Diagnostics: versions shown; the export carries no account data.
    my_row(screens.library, "关于与诊断").callback(); paint()
    local diag = top_view()
    assert(my_row(diag, "KOReader").value ~= "unknown", "KOReader version missing")
    my_row(diag, "导出诊断信息").callback(); paint()
    UIManager:close(top_view()); paint()
    local fh = assert(io.open(data_root .. "/diagnostics.json", "rb")); local exported = fh:read("*a"); fh:close()
    assert(exported:find("koreader_version", 1, true) and not exported:find("acct", 1, true), "diagnostics export content")
    diag:close(); paint()
    screens.plugin = nil
    screens:exit(); paint(); screens.exiting = false

    assert(global:putCoverBlob({cover_key = "k1", variant = "grid", w = 10, h = 15, bb_type = 1, stride = 10,
        decoded_bytes = 150}, "zstd-bytes"))
    assert(account:putCacheEntry(app:cacheKey("favorites", "nil"), "favorites", {items = {}}, os.time()))
    assert(account:putCacheEntry(app:cacheKey("detail", "7"), "detail", {book_id = "7", entries = {}}, os.time()))
    assert(global:putCacheEntry("anon/home", "home", {sections = {}}, os.time()))
    assert(global:putCacheEntry("anon/detail/8", "detail", {book_id = "8"}, os.time()))
    local covers = screens:coverService()
    assert(covers:token({book_id = "x", cover_url = "https://example.invalid/a.png"}) == nil)
    local store_view = assert(screens:storage()); paint()
    local function row(text) for _, r in ipairs(store_view.rows) do if r.text == text then return r end end end
    assert(row("封面缓存").value:find("^1 张"), "cover stats: " .. row("封面缓存").value)
    assert(row("浏览缓存").value:find("^2 页"), "browse stats: " .. row("浏览缓存").value)
    row("封面缓存").callback(); paint(); confirm_ok()
    assert(global:storageStats().cover_count == 0, "cover cache not cleared")
    assert(row("封面缓存").value:find("^0 张"), "storage page not refreshed in place")
    row("浏览缓存").callback(); paint(); confirm_ok()
    assert(account:browseCacheStats().count == 0 and global:storageStats().anon_cache_count == 0, "browse cache kept")
    assert(account:getCacheEntry(app:cacheKey("detail", "7")) and global:getCacheEntry("anon/detail/8"),
        "clearing the browse cache removed book details")

    -- Dead-PID temp files go; our own PID, unknown PID 0, other names and symlinks stay.
    local dir = data_root .. "/accounts/acct-ui54/content/books/9/c1"
    assert(Epub.mkdir(dir))
    local pid = require("esjzone.worker.posix_ipc").getpid()
    local function put(name) local f = assert(io.open(dir .. "/" .. name, "wb")); f:write("x"); f:close() end
    put("a.xhtml.tmp.999999.1"); put("b.xhtml.tmp." .. pid .. ".1"); put("c.xhtml.tmp.0.1"); put("d.xhtml")
    os.execute(string.format("ln -s %q %q", dir .. "/d.xhtml", dir .. "/e.xhtml.tmp.999998.1"))
    row("临时文件").callback(); paint()
    assert(notices[#notices] == "已清理 1 个临时文件（1 B）", "sweep notice: " .. tostring(notices[#notices]))
    for _, keep in ipairs({"b.xhtml.tmp." .. pid .. ".1", "c.xhtml.tmp.0.1", "d.xhtml", "e.xhtml.tmp.999998.1"}) do
        assert(require("libs/libkoreader-lfs").symlinkattributes(dir .. "/" .. keep), "sweep removed " .. keep)
    end
    -- Offline and preload byte totals come from the active EPUB files.
    local pin_path = data_root .. "/pinned.epub"
    fh = assert(io.open(pin_path, "wb")); fh:write(string.rep("x", 3000)); fh:close()
    assert(account:commitPublication({book_id = "61", revision = "r61", epub_path = pin_path, title = "钉住", book_title = "钉住",
        author = "A", kind = "offline_book", pinned = true,
        entries = {{chapter_key = "/forum/61/1.html", title = "一", href = "c1.xhtml", content_revision = "c", spine_index = 1}}}))
    store_view:close(); paint()
    store_view = assert(screens:storage()); paint()
    local held_row = row("本机作品")
    assert(held_row.subtitle:find("离线下载 2 本 · 3 KiB", 1, true), "offline bytes: " .. tostring(held_row.subtitle))
    store_view:close(); paint()
    print("PASS 我的 grouped; storage clears covers and browse pages, keeps details, sweeps dead-PID temps only")
end

-- 3b. No cached shelf page and a failed load (cleared cache offline, expired login): the shelf
--     root still opens with a retry notice and navigation, and a retry fills it in place.
do
    for _, code in ipairs({"NETWORK_OFFLINE", "AUTH_REQUIRED"}) do
        local result = {nil, {code = code}}
        local app2 = {store = global, client = client, root = data_root, worker = app.worker}
        function app2:account() return {account_key = "acct-ui54", auth_state = "AUTHENTICATED"} end
        function app2:accountStore() return account end
        function app2:readCache() return nil end
        function app2:cached() return result[1], result[2] end
        local s2 = Screens.new{app = app2}
        s2.loadCovers = function() end
        function s2:task(fn, done) local ok, e = pcall(fn); if done then done(ok) end; assert(ok, e) end
        s2:home(); paint()
        local shelf = s2.library
        assert(shelf and not shelf.closed and shelf.nav and #shelf.nav.items == 4, code .. ": no navigable shelf root")
        assert(shelf.notice and shelf.notice.callback and shelf.empty_title == "暂时无法加载书架", code .. ": no retry notice")
        result = {{items = {{book_id = "r1", title = "恢复后的收藏"}}, fetched_at = os.time()}}
        shelf.notice.callback(); paint()
        assert(s2.library == shelf and #shelf.books == 1 and shelf.notice == nil, code .. ": retry did not fill the shelf")
        -- A retry that succeeds with an empty shelf shows the normal empty text, not the failure.
        shelf:setNotice{text = "x", callback = function() s2:refreshShelf("favorites", shelf) end}
        shelf.empty_title = "暂时无法加载书架"
        result = {{items = {}, fetched_at = os.time()}}
        shelf.notice.callback(); paint()
        assert(#shelf.books == 0 and shelf.empty_title == "还没有收藏", code .. ": empty retry kept the failure text: "
            .. tostring(shelf.empty_title))
        s2:exit(); paint()
    end
    print("PASS a shelf without cache opens offline / with an expired login and recovers on retry")
end

-- 4. Reader integration through the real plugin: Dispatcher actions, file-manager entry untouched,
--    non-ESJ documents get a notice, first/last chapter is a non-modal toast.
do
    local Dispatcher = require("dispatcher")
    local registered = {}
    local orig_register = Dispatcher.registerAction
    Dispatcher.registerAction = function(d, name, value) registered[name] = value; return orig_register(d, name, value) end
    local PluginLoader = require("pluginloader")
    local plugin
    for _, item in ipairs(PluginLoader:loadPlugins()) do if item.name == "esjzone" then plugin = item end end
    local fm_callback = function() end
    local closed_docs = 0
    local ui = {menu = {registerToMainMenu = function() end, menu_items = {filemanager = {callback = fm_callback}}},
        document = {file = evidence .. "/other.epub"}, onClose = function() closed_docs = closed_docs + 1 end}
    local ok_p, host = PluginLoader:createPluginInstance(assert(plugin), {ui = ui})
    assert(ok_p, host)
    Dispatcher.registerAction = orig_register
    assert(host.worker_bus and host.worker_bus._config.keep_alive == true and host.worker_bus._config.allow_gzip == true,
        "the background worker must use Keep-Alive and gzip")
    for _, name in ipairs({"esjzone_open", "esjzone_prev_chapter", "esjzone_next_chapter", "esjzone_catalog",
        "esjzone_back_to_detail", "esjzone_chapter_comments", "esjzone_download", "esjzone_back_to_shelf"}) do
        assert(registered[name] and host["on" .. registered[name].event], "action or handler missing: " .. name)
    end
    host:hookReader()
    assert(ui.menu.menu_items.filemanager.callback == fm_callback, "the plugin replaced KOReader's file-manager entry")
    local toasts = {}
    host.screens.notify = function(_, text) toasts[#toasts+1] = text end
    host.readingContext = function() return nil end
    assert(host:onESJNextChapter() == true and toasts[#toasts] == "当前不是 ESJ 作品", "non-ESJ document notice")
    assert(host:onESJBackToShelf() == true and closed_docs == 0 and toasts[#toasts] == "当前不是 ESJ 作品",
        "返回书架 closed a document that is not an ESJ publication")
    -- A reader opening from the FileManager retires that FileManager host's ESJ windows; a reader
    -- host keeps its own (closing its document handles those).
    local ok_fm, fm_host = PluginLoader:createPluginInstance(plugin, {ui = {menu = {registerToMainMenu = function() end}}})
    assert(ok_fm, fm_host)
    fm_host.screens:showWindow(require("esjzone.ui.rows"):new{title = "书架", rows = {{text = "a"}}}); paint()
    host.screens:showWindow(require("esjzone.ui.rows"):new{title = "目录", rows = {{text = "b"}}}); paint()
    fm_host:onShowingReader(); host:onShowingReader(); paint()
    assert(not fm_host.screens:hasOpenWindows(), "the FileManager host's windows stayed under the reader")
    assert(host.screens:hasOpenWindows(), "a reader reload closed the reader host's windows")
    host.screens:dismissOverlays(); paint()
    -- Last chapter of the catalog: a toast, never an InfoMessage.
    local entries = {{kind = "chapter", chapter_key = "/forum/5/1.html", title = "一"}}
    host.readingContext = function() return {book = {book_id = "5", entries = entries},
        publication = {entries = entries}, first = 1, last = 1} end
    host.currentIndex = function() return 1 end
    local infos = 0
    host.screens.info = function() infos = infos + 1 end
    assert(host:openNeighbor(1) == true and toasts[#toasts] == "已是最后一章" and infos == 0, "last chapter notice")
    assert(host:openNeighbor(-1) == true and toasts[#toasts] == "已是第一章" and infos == 0, "first chapter notice")
    host.screens:exit(); paint()
    -- × over the reader, then a reader action: the catalog opens and marks the chapter on screen,
    -- not the saved breakpoint that lags behind it.
    -- More than 20 chapters, so "from the current chapter" presets would be offered if allowed.
    local live = {}
    for i = 1, 25 do live[i] = {kind = "chapter", chapter_key = "/forum/5/" .. i .. ".html", title = "第 " .. i .. " 章"} end
    live[2].title = "二"
    host.readingContext = function() return {book = {book_id = "5", title = "五", entries = live},
        publication = {entries = live}, first = 1, last = 25} end
    host.screens.localProgress = function() return live[1] end
    host.currentIndex = function() return 2 end
    assert(host.screens.exiting, "fixture: × must lock the Screens")
    host:onESJCatalog(); paint()
    local cat = top_view()
    assert(cat.rows and host.screens:hasOpenWindows(), "a reader action after × did not open the catalog")
    local marked
    for _, r in ipairs(cat.rows) do if r.value == "读到这里" then marked = r.text end end
    assert(marked == "二", "catalog marked the saved breakpoint, not the chapter on screen: " .. tostring(marked))
    -- Closing the document (a switch to another EPUB) closes this host's windows.
    host:onCloseDocument(); paint()
    assert(not host.screens:hasOpenWindows(), "closing the document left the reader catalog open")
    -- Unverifiable position in a multi-chapter EPUB: no "from current" presets; comments refuse.
    host.currentIndex = function() return nil end
    host:onESJDownload(); paint()
    local sheet = top_view()
    for _, label in ipairs(texts(sheet)) do assert(not label:find("当前章", 1, true), "unverified position offered " .. label) end
    UIManager:close(sheet); paint()
    host:onESJChapterComments()
    assert(toasts[#toasts] == "无法确定当前章节，请从目录选择", "comments used an unverified chapter")
    host.screens:exit(); paint()
    print("PASS reader: Dispatcher actions, file-manager entry untouched, non-modal first/last notices")
end

print("PASS ui-comments-settings")
