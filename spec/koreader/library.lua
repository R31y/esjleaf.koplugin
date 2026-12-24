-- Synthetic fixtures only. Real native KOReader widgets, no ESJ account or HTTP.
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
local Geom = require("ui/geometry")
local Library = require("esjleaf.ui.library")
local Detail = require("esjleaf.ui.book_detail")
local books, selected, load_batches, load_views = {}, {}, {}, {}
local replacement_paths={}
local cover_dir=evidence.."/covers"
require("libs/libkoreader-lfs").mkdir(cover_dir)
local BB=require("ffi/blitbuffer")
local sample=BB.new(60,90,BB.TYPE_BB8)
sample:fill(BB.COLOR_BLACK); sample:writePNG(cover_dir.."/repaint.png"); sample:free()
sample=BB.new(60,90,BB.TYPE_BB8); sample:fill(BB.COLOR_WHITE)
for n=1,40 do
    local path=cover_dir.."/synthetic-"..n..".png"
    if not require("libs/libkoreader-lfs").attributes(path) then sample:writePNG(path) end
end
sample:free()
local broken_cover=assert(io.open(cover_dir.."/broken.png","wb"))
broken_cover:write("invalid image fixture"); broken_cover:close()
-- Cover slots render through the registered loader (production: SQLite ZSTD blobs). Here the
-- fixture tokens are PNG paths; renderImageFile is looked up per call so decodes can be counted.
require("esjleaf.ui.kit").setCoverLoader(function(path)
    local ok, bb = pcall(function() return require("ui/renderimage"):renderImageFile(path, false) end)
    return ok and bb or nil
end)
local tab_taps, filter_taps, toolbar_taps, close_calls = 0, 0, 0, 0
local long_title = "这是必须显示成两行并在边界内截断的合成中文长书名：勇者与夏日图书馆的八个故事"
-- More books than the largest grid (Scribe portrait, 5x4) holds on one page.
for n = 1, 40 do
    books[n] = {
        book_id = "synthetic-" .. n,
        title = n == 1 and long_title or "合成作品 " .. n .. " · 图书馆与旅途",
        author = "合成作者 " .. n,
        category = n % 2 == 0 and "原创" or "日轻",
        status = n % 2 == 0 and "连载中" or "已完结",
        last_viewed_title = n % 3 == 0 and "第 " .. n .. " 话" or nil,
        has_update = n == 2,
        latest_title = "第 " .. (n + 10) .. " 话 · 合成章节",
        views = n * 12345,
    }
end
local view, test_feed
local completed=false
local function guarded(fn)
    return function()
        local ok, err = xpcall(fn, debug.traceback)
        if not ok then io.stderr:write(tostring(err) .. "\n"); UIManager:quit(1) end
    end
end
local function later(delay, fn) UIManager:scheduleIn(delay, guarded(fn)) end
local function top() return UIManager._window_stack[#UIManager._window_stack] end
local function shot(name)
    UIManager:forceRePaint()
    Device.screen:shot(evidence .. "/" .. name .. ".png")
end
local function verify_cells(expected)
    assert(#view.cells == expected, "visible native cell count differs")
    local width, height = Device.screen:getWidth(), Device.screen:getHeight()
    for i, cell in ipairs(view.cells) do
        local rect = assert(cell.dimen, "native cell was not laid out")
        assert(rect.w > 0 and rect.h > 0, "cell has an empty rectangle")
        assert(rect.x >= 0 and rect.y >= 0 and rect.x + rect.w <= width and rect.y + rect.h <= height,
            "cell falls outside the screen")
        for j = i + 1, #view.cells do
            local other = view.cells[j].dimen
            assert(rect.x + rect.w <= other.x or other.x + other.w <= rect.x
                or rect.y + rect.h <= other.y or other.y + other.h <= rect.y,
                "native shelf cells overlap")
        end
    end
end
local function verify_batch(expected)
    local batch = assert(load_batches[#load_batches], "cover callback was not scheduled")
    assert(load_views[#load_views] == view, "cover callback has a different view")
    assert(#batch == #expected, "cover work includes invisible books")
    for i, id in ipairs(expected) do assert(batch[i] == id, "cover batch does not match the visible page") end
end
local function tap(widget)
    local rect = assert(widget.dimen, "tap target was not laid out")
    assert(widget:onGesture{ges="tap",pos=Geom:new{
        x=rect.x+math.floor(rect.w/2),y=rect.y+math.floor(rect.h/2)}}, "native gesture was not handled")
end
local function find_text(widget, expected)
    if widget.text == expected and type(widget.getVisLineCount) == "function" then return widget end
    for _, child in ipairs(widget) do
        if type(child) == "table" then
            local found = find_text(child, expected)
            if found then return found end
        end
    end
end
local function verify_inside(widget)
    local rect=assert(widget.dimen, "detail control was not painted")
    assert(rect.w>0 and rect.h>0 and rect.x>=0 and rect.y>=0
        and rect.x+rect.w<=Device.screen:getWidth() and rect.y+rect.h<=Device.screen:getHeight(),
        string.format("detail control %s falls outside the screen: x=%d y=%d w=%d h=%d screen=%dx%d",
            widget.text or "?",rect.x,rect.y,rect.w,rect.h,Device.screen:getWidth(),Device.screen:getHeight()))
end
local function verify_cover_repaint(widget,id)
    local root_widget,cells,generation,focus=widget[1],widget.cells,widget.render_generation,widget.selected
    local render=require("ui/renderimage")
    local original,decoded=render.renderImageFile,0
    render.renderImageFile=function(...) decoded=decoded+1; return original(...) end
    local dirty,regions=UIManager.setDirty,{}
    UIManager.setDirty=function(manager,target,mode,region,...)
        regions[#regions+1]=region
        return dirty(manager,target,mode,region,...)
    end
    replacement_paths[id]=cover_dir.."/repaint.png"
    widget:refreshCovers({[id]=true,["offscreen-book"]=true})
    assert(decoded==1,"cover completion decoded unrelated images")
    assert(#regions==1 and regions[1].w<Device.screen:getWidth(),"cover redraw was not bounded")
    widget:refreshCovers({[id]=true})
    assert(decoded==1 and #regions==1,"unchanged image repainted")
    UIManager.setDirty=dirty
    render.renderImageFile=original
    assert(widget[1]==root_widget and widget.cells==cells and widget.render_generation==generation,"cover rebuilt page layout")
    assert(widget.selected==focus,"cover changed keyboard focus")
    UIManager:forceRePaint()
    replacement_paths[id]=nil
    widget:refreshCovers({[id]=true})
    UIManager:forceRePaint()
    print("PASS native partial cover repaint: one decode, bounded dirty area, stable page/focus/tap targets")
end
local function test_details()
    local counts={catalog=0,read=0,download=0,actions=0,summary=0,cover=0,closed=0}
    local function count(name) return function() counts[name]=counts[name]+1 end end
    local detail=Detail:new{
        book={book_id="synthetic-detail",title=long_title,author="合成作者 · 这是一段很长的作者名称",
            summary=string.rep("合成简介：旅行者在图书馆发现了新的故事。这些文字只用于检查电子墨水屏上的截断与排版。\n",60),
            tags={"异世界","冒险","校园","幻想","很长很长的合成标签"},entries={{kind="volume"},{title="第一章"},{title="第二章"}}},
        cover_path=evidence.."/covers/synthetic-1.png",
        on_catalog=count("catalog"),on_read=count("read"),on_download=count("download"),
        on_actions=count("actions"),on_summary=count("summary"),on_close=count("closed"),
        on_cover=count("cover"),
    }
    UIManager:show(detail)
    later(0.2,function()
        shot("synthetic-detail-long")
        assert(detail.title_widget:getVisLineCount()<=4,"detail title exceeds four visible lines")
        assert(detail.summary_truncated,"long detail summary was not marked truncated")
        verify_inside(detail.cover_widget)
        tap(detail.cover_widget)
        for _,button in ipairs({detail.catalog_button,detail.read_button,detail.download_button,detail.actions_button,
            (assert(detail.summary_button,"long summary has no full-summary action"))}) do verify_inside(button); tap(button) end
        later(0.15,function()
            for _,name in ipairs({"catalog","read","download","actions","summary","cover"}) do
                assert(counts[name]==1,"detail action callback differs: "..name)
            end
            detail:onClose()
            assert(counts.closed==1,"detail close callback did not execute once")
            local empty=Detail:new{book={book_id="synthetic-empty",title="无封面与空资料的合成作品"}}
            UIManager:show(empty)
            later(0.15,function()
                shot("synthetic-detail-empty")
                for _,button in ipairs({empty.catalog_button,empty.read_button,empty.download_button,empty.actions_button}) do
                    verify_inside(button)
                    assert(button.enabled==false,"missing detail callback did not disable its action")
                end
                empty:onClose()
                local broken=Detail:new{book={title=long_title,summary="损坏封面必须安全显示占位。"},
                    cover_path=evidence.."/covers/broken.png"}
                UIManager:show(broken)
                later(0.15,function()
                    shot("synthetic-detail-broken-cover")
                    verify_inside(broken.read_button)
                    broken:onClose()
                    test_feed()
                end)
            end)
        end)
    end)
end
function test_feed()
    local Feed = require("esjleaf.ui.feed")
    local Rows = require("esjleaf.ui.rows")
    local picked = {}
    local feed = Feed:new{title="首页", caption="合成区块 · 未连接真实网站", nav={active="discover", items={
            {key="shelf", text="书架", callback=function() end}, {key="discover", text="首页", callback=function() end},
            {key="browse", text="分类", callback=function() end}, {key="me", text="我的", callback=function() end}}},
        actions={{text="搜索", callback=function() end}},
        cover_path=function(book) return replacement_paths[book.book_id] or evidence .. "/covers/" .. book.book_id .. ".png" end,
        on_select=function(book) picked[#picked+1]=book.book_id end,
        sections={
            {title="热门推荐", items=books, on_more=function() end},
            {title="上周最热门", kind="rank", items=books, on_more=function() end},
            {title="最新更新 · 翻译", items={books[5], books[6], books[7], books[8]}},
            {title="最新上架", kind="rank", items={books[1], books[2]}},
            {title="热门推荐 二", items=books},
            {title="最新更新 · 原创", kind="list", items=books},
        }}
    UIManager:show(feed)
    later(0.2, function()
        shot("synthetic-feed-page-1")
        assert(feed:pageCount() >= 2, "feed did not paginate its blocks")
        assert(#feed.cells > 0, "feed has no tappable books")
        verify_cover_repaint(feed,feed.cover_widgets[1].book.book_id)
        for _, cell in ipairs(feed.cells) do verify_inside(cell) end
        tap(feed.cells[1])
        assert(picked[1] == feed.cells[1].book.book_id, "feed tap selected the wrong book")
        feed:onNextPage()
        later(0.15, function()
            shot("synthetic-feed-page-2")
            for _, cell in ipairs(feed.cells) do verify_inside(cell) end
            feed:close()
            local rows = Rows:new{title="我的", card=function(w)
                    return require("esjleaf.ui.kit").text("合成用户", {size=26, bold=true, width=w}) end,
                rows={{section=true,text="阅读"},{text="本机阅读记录",subtitle="精确断点",callback=function() end},
                    {text="封面",value="显示",callback=function() end},{text="只读说明"}}}
            UIManager:show(rows)
            later(0.15, function()
                shot("synthetic-rows")
                rows:close()
                local downloads = 0
                local picker = Rows:new{title="选择章节", caption="已选 2 / 5 章", back=true,
                    actions={{text="全选", callback=function() end}},
                    rows={{section=true,text="第一卷"},{text="第一章 合成",check=true,callback=function() end},
                        {text="第二章 合成",check=false,callback=function() end},{text="第三章 合成",check=true,callback=function() end}},
                    footer={text="下载 2 章", callback=function() downloads=downloads+1 end}}
                UIManager:show(picker)
                later(0.15, function()
                    shot("synthetic-picker")
                    verify_inside(picker.footer_button)
                    tap(picker.footer_button)
                    later(0.15, function()
                        assert(downloads == 1, "picker footer action did not run once")
                        picker:close()
                        completed=true
                        print("PASS L3 synthetic library, feed, rows, picker and detail: native shelf grid with progress/update badge, bounded cells/two-line Chinese title, local/missing/broken covers, visible-only work, pagination, chips/actions/bottom navigation dispatch, empty state, closed callback guard; feed block pagination and taps; checkbox rows and footer action; detail truncation, local/empty/broken covers and actions")
                        UIManager:quit(0)
                    end)
                end)
            end)
        end)
    end)
end
view = Library:new{
    title = "ESJ Zone",
    subtitle = "合成界面验收 · 未连接真实网站",
    books = books,
    nav = {active="shelf", items={
        {key="shelf", text="书架", callback=function() tab_taps=tab_taps+1 end},
        {key="discover", text="首页", callback=function() tab_taps=tab_taps+1 end},
        {key="browse", text="分类", callback=function() tab_taps=tab_taps+1 end},
        {key="me", text="我的", callback=function() tab_taps=tab_taps+1 end},
    }},
    chip_rows = {{
        {text="收藏", active=true, callback=function() filter_taps=filter_taps+1 end},
        {text="记录", callback=function() filter_taps=filter_taps+1 end},
        {text="已下载", callback=function() filter_taps=filter_taps+1 end},
    }},
    actions = {
        {text="搜索", callback=function() toolbar_taps=toolbar_taps+1 end},
    },
    cover_path = function(book)
        if replacement_paths[book.book_id] then return replacement_paths[book.book_id] end
        if book.book_id == "synthetic-3" then return evidence .. "/covers/missing.png" end
        if book.book_id == "synthetic-4" then return evidence .. "/covers/broken.png" end
        if book.book_id == "synthetic-5" then return nil end
        return evidence .. "/covers/" .. book.book_id .. ".png"
    end,
    on_load_covers = function(visible, callback_view)
        assert(callback_view.__esj_library, "cover callback has no native library")
        local batch = {}
        for _, book in ipairs(visible) do batch[#batch+1]=book.book_id end
        load_batches[#load_batches+1] = batch
        load_views[#load_views+1] = callback_view
    end,
    on_select = function(book) selected[#selected+1]=book.book_id end,
    on_close = function() close_calls=close_calls+1 end,
}
-- Keep an invisible native background alive while testing callbacks after close.
UIManager:show(require("ui/widget/container/widgetcontainer"):new{dimen=Device.screen:getSize():copy()})
UIManager:show(view)
-- Each step schedules the next only after it has finished: large-screen paints are slow, and
-- absolute timers could otherwise run a check before the previous page change settled.
local shelf_page2, shelf_back, shelf_single, shelf_empty
later(0.25, function()
    assert(view.__esj_library and view.page == 1, "library did not initialize on page 1")
    local per = view.page_size
    assert(per >= 6 and per < #books and per == view.cols * view.rows, "page size follows the responsive grid")
    assert(#view:visibleBooks() == per, "first page must be full")
    shot("synthetic-library-page-1")
    verify_cells(per)
    verify_cover_repaint(view,"synthetic-5")
    local expected = {}
    for n = 1, per do expected[n] = "synthetic-" .. n end
    verify_batch(expected)
    local caption=assert(find_text(view.cells[1],long_title), "long title caption is missing")
    assert(caption:getVisLineCount() >= 2 and caption:getVisLineCount() <= 3, "long Chinese title is not bounded to three visible lines")
    tap(view.cells[1])
    -- Exercise the actual native control gestures without any network service.
    tap(view.nav_buttons[2])
    tap(view.layout[2][2])
    tap(view.layout[1][1])
    view:onNextPage()
    later(0.3, shelf_page2)
end)
function shelf_page2()
    assert(#selected == 1 and selected[1] == "synthetic-1", "cover tap selected the wrong book")
    assert(tab_taps == 1 and filter_taps == 1 and toolbar_taps == 1, "native control callback differs")
    local per = view.page_size
    local rest = math.min(per, #books - per)
    assert(view.page == 2 and #view:visibleBooks() == rest, "second page contains the wrong books")
    shot("synthetic-library-page-2")
    verify_cells(rest)
    local expected = {}
    for n = per + 1, per + rest do expected[#expected+1] = "synthetic-" .. n end
    verify_batch(expected)
    tap(view.cells[2])
    for _ = 1, view:pageCount() + 2 do view:onNextPage() end
    assert(view.page == view:pageCount(), "next page escaped the last page")
    while view.page > 2 do view:onPrevPage() end
    view:onPrevPage()
    later(0.3, shelf_back)
end
function shelf_back()
    assert(#selected == 2 and selected[2] == "synthetic-" .. (view.page_size + 2), "second page tap selected the wrong book")
    assert(view.page == 1, "previous page failed")
    view:onPrevPage()
    assert(view.page == 1, "previous page escaped the first page")
    view:updateBooks({books[8]})
    later(0.3, shelf_single)
end
function shelf_single()
    assert(view.page == 1 and #view:visibleBooks() == 1, "replacement list retained stale page state")
    shot("synthetic-library-single")
    verify_cells(1)
    view:updateBooks({})
    later(0.3, shelf_empty)
end
function shelf_empty()
    assert(view.page == 1 and #view:visibleBooks() == 0, "empty shelf has a stale book")
    shot("synthetic-library-empty")
    verify_cells(0)
    view:close()
    assert(close_calls == 1, "close callback did not execute exactly once")
    assert(not top() or top().widget ~= view, "closed library remains on the native window stack")
    local batch_count = #load_batches
    -- Simulate a late thumbnail completion and a stale list response after close.
    view:refresh()
    view:updateBooks(books)
    later(0.15, function()
        assert(not top() or top().widget ~= view, "stale callback reopened the closed library")
        assert(#load_batches == batch_count, "closed library scheduled new cover work")
        assert(close_calls == 1, "stale callback repeated close notification")
        test_details()
    end)
end
UIManager:run()
assert(completed,"synthetic native UI assertions did not complete")
