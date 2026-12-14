-- Cover grid page. Rendering never performs a network request.
local CenterContainer = require("ui/widget/container/centercontainer")
local TopContainer = require("ui/widget/container/topcontainer")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local Button = require("ui/widget/button")
local K = require("esjzone.ui.kit")
local T = require("esjzone.ui.tokens")
local Shell = require("esjzone.ui.shell")
local Screen = require("device").screen

local function meta_line(book)
    if book.meta then return book.meta end
    if book.last_viewed_title then return book.last_viewed_title end
    if book.chapter_title then return book.chapter_title end
    if book.latest_title then return "最新 " .. book.latest_title end
    return book.author or book.status or ""
end

local Library = Shell:extend{__esj_library=true, name="esjzone_library", page_size=12}
function Library:init()
    self.books = self.books or {}
    Shell.init(self)
end
-- Page of a book id under the current page size, or nil.
function Library:_pageOf(id)
    if not id then return nil end
    for n, book in ipairs(self.books) do
        if book.book_id == id then return math.ceil(n / self.page_size) end
    end
end
-- After a repack (notice strip, rotation): bring the given book back on screen.
function Library:_restoreAnchor(id)
    local page = self:_pageOf(id)
    if page and page > self:pageCount() then self._keep_partial = true end
    if page and page ~= self.page then self.page = page; self:refreshBody() end
end
-- The notice strip changes the grid height, and with it the rows per page.
function Library:setNotice(notice)
    local first = (self:visibleBooks()[1] or {}).book_id
    local page, size = self.page, self.page_size
    Shell.setNotice(self, notice)
    self:_restoreAnchor(first)
    if self.page ~= page or self.page_size ~= size then self:queueCovers() end
end
-- The background download strip also changes the grid height when it appears or disappears.
function Library:setProgressStrip(strip)
    local first = (self:visibleBooks()[1] or {}).book_id
    local page, size = self.page, self.page_size
    Shell.setProgressStrip(self, strip)
    self:_restoreAnchor(first)
    if self.page ~= page or self.page_size ~= size then self:queueCovers() end
end
-- While more website pages exist, only full screens are shown; the remainder waits
-- for the next page so no screen is ever half empty.
function Library:pageCount()
    local full = math.max(1, math.ceil(#self.books / self.page_size))
    if self.on_next and #self.books >= self.page_size then
        -- A refresh anchored on the trailing partial screen keeps it until more books arrive.
        if self._keep_partial then return full end
        return math.floor(#self.books / self.page_size)
    end
    return full
end
function Library:onPrevPage()
    self.advance_pending = nil
    return Shell.onPrevPage(self)
end
function Library:onNextPage()
    if not self.closed and self.page >= self:pageCount() and self.on_next then
        self.advance_pending = true
        self.on_next(self, true)
        return true
    end
    return Shell.onNextPage(self)
end
function Library:visibleBooks()
    local result = {}
    for n = (self.page - 1) * self.page_size + 1, math.min(self.page * self.page_size, #self.books) do
        result[#result+1] = self.books[n]
    end
    return result
end
function Library:_empty(width, height)
    local group = VerticalGroup:new{align="center",
        K.text(self.empty_title or "这里还没有书", {size=22, bold=true, width=width - K.px(56)}),
        K.vspace(K.px(14)),
        K.box(self.empty_text or "试试搜索小说，或切换到其他书架。",
            {width=math.min(width - K.px(64), K.px(400)), size=16, color=K.MUTED, align="center"}),
        K.vspace(K.px(26)),
    }
    if self.empty_action then
        local action = Button:new{text=self.empty_action.text, width=K.px(210), height=K.px(46), radius=K.px(23),
            bordersize=K.px(2), text_font_size=17, show_parent=self,
            callback=function() if not self.closed then self.empty_action.callback() end end}
        group[#group+1] = action; self.layout[#self.layout+1] = {action}
    end
    return CenterContainer:new{dimen=Geom:new{w=width, h=height}, group}
end
-- Columns follow the physical width (UX_SPEC §1.3); rows are as many as fit with a cover of at
-- least 96 logical px. Every page holds the same number of books: the continue card on page 1
-- shrinks that page's cells instead of moving books between pages.
function Library:_grid(height)
    -- Density also changes the column count, so it is visible when the rows that fit tie.
    local cols = T.gridColumns(Screen) + (self.density == "compact" and 1 or self.density == "comfortable" and -1 or 0)
    cols = math.max(2, cols)
    local caption_h = self.hide_meta and K.px(42) or K.px(56)
    -- Grid density preference: standard favours large readable covers (2 rows on Paperwhite),
    -- compact fits an extra row/column, comfortable enlarges further with one fewer column.
    local min_cover = self.density == "compact" and 100 or self.density == "comfortable" and 210 or 170
    local min_cell = caption_h + K.px(10) + K.px(min_cover)
    local rows = math.max(2, math.min(4, math.floor((height - K.px(8)) / min_cell)))
    self.cols, self.rows, self.page_size = cols, rows, cols * rows
    return cols, rows, caption_h
end
function Library:_lead(width)
    local lead = self.lead
    local margin = K.px(T.MARGIN)
    local inner = width - 2 * margin
    local go = K.text("继续 ›", {size=T.FONT.body, bold=true})
    local text_w = inner - go:getSize().w - K.px(T.SPACE.l) - 2 * K.px(T.SPACE.m)
    local texts = VerticalGroup:new{align="left",
        K.text(lead.title, {size=T.FONT.body, bold=true, width=text_w}),
        K.text(lead.subtitle or "", {size=T.FONT.meta, color=K.MUTED, width=text_w})}
    local h = math.max(K.px(T.HIT_PRIMARY), texts:getSize().h + K.px(T.SPACE.m))
    local box = FrameContainer:new{width=inner, height=h + 2 * K.px(1), padding=0, padding_left=K.px(T.SPACE.m),
        padding_right=K.px(T.SPACE.m), margin=0, bordersize=K.px(1), color=K.BLACK,
        require("ui/widget/overlapgroup"):new{dimen=Geom:new{w=inner - 2 * K.px(T.SPACE.m) - 2 * K.px(1), h=h},
            allow_mirroring=false,
            require("ui/widget/container/leftcontainer"):new{dimen=Geom:new{w=inner - 2 * K.px(T.SPACE.m) - 2 * K.px(1), h=h}, texts},
            require("ui/widget/container/rightcontainer"):new{dimen=Geom:new{w=inner - 2 * K.px(T.SPACE.m) - 2 * K.px(1), h=h}, go}}}
    local tap = K.tap(box, function() if not self.closed and self.lead and self.lead.callback then self.lead.callback() end end)
    tap.lead = true
    self.lead_widget = tap
    self.layout[#self.layout+1] = {tap}
    return FrameContainer:new{padding=0, padding_left=margin, padding_top=K.px(T.SPACE.s), padding_bottom=K.px(T.SPACE.s),
        margin=0, bordersize=0, tap}
end
function Library:renderBody(width, height)
    self.cells = {}
    self.cover_widgets = {}
    self.lead_widget = nil
    local cols, rows = self:_grid(height)
    -- Reopened lists (local shelf refresh) start on the page of the book that was shown first.
    if self.anchor then
        local page = self:_pageOf(self.anchor)
        if page then
            self.page = page
            -- The anchor on a trailing short screen stays reachable until more books arrive.
            if page > self:pageCount() then self._keep_partial = true end
        end
        self.anchor = nil
    end
    self.page = math.max(1, math.min(self.page, self:pageCount()))
    local visible = self:visibleBooks()
    local lead = self.lead and self.page == 1 and self:_lead(width) or nil
    if #visible == 0 and not lead then return self:_empty(width, height) end
    local grid_h = height - (lead and lead:getSize().h or 0)
    local margin = K.px(14)
    local border = K.FOCUS_BORDER()
    local cell_w = math.floor((width - 2 * margin) / cols)
    local cell_h = math.floor((grid_h - K.px(8)) / rows)
    local inner_w = cell_w - 2 * border
    local inner_h = cell_h - 2 * border
    local text_w = cell_w - K.px(8) - 2 * border
    -- Measure actual worst-case 2-line title + meta heights so top-aligned cells never paint
    -- captions past their bottom edge on short landscape screens.
    local title_lines = 2
    local title_sample = K.box("标\n题", {width=text_w, size=13, bold=true, lines=2, align="center", fixed=false})
    local title_h = title_sample:getSize().h; title_sample:free()
    local meta_h = 0
    if not self.hide_meta then
        local ms = K.text("最新 第 1 话", {width=text_w, size=11, color=K.MUTED})
        meta_h = ms:getSize().h; ms:free()
    end
    local show_meta = not self.hide_meta
    local top_pad, gap_title, gap_meta = K.px(4), K.px(6), show_meta and K.px(2) or 0
    local needed_text = top_pad + gap_title + title_h + gap_meta + meta_h
    if show_meta and inner_h - needed_text < K.px(48) then
        show_meta, gap_meta = false, 0
        needed_text = top_pad + gap_title + title_h
    end
    -- Under extreme short landscape + Large DPI, drop to a 1-line title so cover + text still fit inner_h.
    if inner_h - needed_text < K.px(32) then
        local t1 = K.box("标", {width=text_w, size=13, bold=true, lines=1, align="center", fixed=false})
        title_lines, title_h = 1, t1:getSize().h; t1:free()
        needed_text = top_pad + gap_title + title_h
    end
    local avail_cover_h = math.max(K.px(24), math.min(inner_h - needed_text, math.max(K.px(32), inner_h - needed_text)))
    local cover_h = math.min(avail_cover_h, math.floor((cell_w - K.px(14)) * 1.45))
    local cover_w = math.max(K.px(22), math.floor(cover_h / 1.45))
    local grid = VerticalGroup:new{align="left"}
    if lead then grid[#grid+1] = lead end
    for row = 1, rows do
        local line, focus = HorizontalGroup:new{align="top"}, {}
        for col = 1, cols do
            local book = visible[(row - 1) * cols + col]
            if book then
                local path = self.cover_path and self.cover_path(book)
                local cover=K.cover{path=path, book_id=book.book_id, title=book.title,
                    author=book.author, category=book.category, width=cover_w, height=cover_h,
                    badge=book.has_update and "更新" or nil}
                self.cover_widgets[#self.cover_widgets+1]={book=book,widget=cover}
                local content = VerticalGroup:new{align="center",
                    K.vspace(top_pad),
                    cover,
                    K.vspace(gap_title),
                    K.box(book.title or "未命名作品", {width=text_w, size=13, bold=true, lines=title_lines, align="center", fixed=false}),
                    show_meta and K.vspace(gap_meta) or nil,
                    show_meta and K.text(meta_line(book), {width=text_w, size=11, color=K.MUTED}) or nil,
                }
                -- Top-align and center horizontally inside each cell so covers on the same row
                -- share a horizontal baseline without clipping captions past cell_h.
                local cell = K.tap(TopContainer:new{dimen=Geom:new{w=inner_w, h=inner_h}, align="top", content},
                    function() if not self.closed and self.on_select then self.on_select(book) end end,
                    function() if not self.closed then (self.on_hold or self.on_select or function() end)(book) end end,
                    {focus_border=true})
                cell.book = book
                line[#line+1] = cell; focus[#focus+1] = cell; self.cells[#self.cells+1] = cell
            else line[#line+1] = K.hspace(cell_w) end
        end
        if #focus > 0 then
            local wrapped = FrameContainer:new{padding=0, padding_left=margin, margin=0, bordersize=0, line}
            grid[#grid+1] = wrapped; self.layout[#self.layout+1] = focus
        end
    end
    -- Top-left aligned; a short last page leaves the bottom-right empty.
    return FrameContainer:new{padding=0, padding_top=K.px(4), margin=0, bordersize=0, grid}
end
-- What the current page shows: a list update that leaves it unchanged (a prefetched website page
-- appended after it) repaints only the pager.
function Library:_pageSignature()
    local parts = {self.page, self.lead and self.page == 1 and self.lead.title or ""}
    for _, book in ipairs(self:visibleBooks()) do
        local token = self.cover_path and self.cover_path(book)
        parts[#parts+1] = table.concat({tostring(book.book_id), book.title or "", meta_line(book),
            book.has_update and "u" or "", tostring(token)}, "\1")
    end
    return table.concat(parts, "\2")
end
-- Replace the list. The first visible book stays on screen (refresh, rotation) unless a
-- requested next page is being appended; with reset_missing, a list without it starts at page 1.
function Library:updateBooks(books, anchor, reset_missing, changed)
    if self.closed then return false end
    local before = self._viewport and self:_pageSignature()
    local shown = self:visibleBooks()
    local first = anchor or (shown[1] or {}).book_id
    self.books = books or {}
    -- Whether the screen being left was short (a refresh-anchored trailing screen): measured on
    -- the screen itself, so a repack since then cannot make a stale answer.
    local was_partial = #shown > 0 and #shown < self.page_size
    self._keep_partial = nil
    if self.advance_pending then
        self.advance_pending = nil
        -- A partial screen first fills with the newly arrived books.
        if not was_partial and self.page < self:pageCount() then self.page = self.page + 1 end
    elseif first then
        local page = self:_pageOf(first)
        if page then
            self.page = page
            if page > self:pageCount() then self._keep_partial = true end
        elseif reset_missing then self.page = 1 end
    end
    self.page = math.max(1, math.min(self.page, self:pageCount()))
    -- Mounted cards keep closures over their book tables: the pager-only path needs the very same
    -- records on screen (an append), not merely equal-looking ones (a refresh).
    local same = not changed and before ~= nil and before == self:_pageSignature()
    if same then
        local now = self:visibleBooks()
        same = #now == #shown
        for i = 1, #now do if now[i] ~= shown[i] then same = false; break end end
    end
    if same then self:refreshPager() else self:refreshBody() end
    self:queueCovers()
    return true
end
-- Rotation or a DPI change repacks the grid: keep the first visible book on screen.
function Library:onSetDimensions()
    local first = (self:visibleBooks()[1] or {}).book_id
    self:refresh()
    self:_restoreAnchor(first)
    self:queueCovers()
    return true
end
function Library:queueCovers()
    if not self.on_load_covers or self.closed then return end
    local page,books = self.page,self.books
    UIManager:scheduleIn(0.1, function()
        -- A thumbnail repaint changes render_generation too; it must not cancel
        -- the new page's queue and leave downloads targeting the previous page.
        if not self.closed and page==self.page and books==self.books then self.on_load_covers(self:visibleBooks(), self) end
    end)
end
function Library:onPageChanged()
    self:queueCovers()
    -- Fetch the next website page early, from the second-to-last screen.
    if self.on_next and self.page >= self:pageCount() - 1 then self.on_next(self, false) end
end
return Library
