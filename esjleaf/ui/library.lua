-- Book cards: cover left, title and position right (shelves, categories, search). Rendering never performs a network request.
local CenterContainer = require("ui/widget/container/centercontainer")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local LeftContainer = require("ui/widget/container/leftcontainer")
local OverlapGroup = require("ui/widget/overlapgroup")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local Button = require("ui/widget/button")
local K = require("esjleaf.ui.kit")
local Scale = require("esjleaf.ui.scale")
local T = require("esjleaf.ui.tokens")
local Shell = require("esjleaf.ui.shell")
local Screen = require("device").screen

-- The same chapter can be spelled with different spacing in two columns of the site.
local function same_title(a, b)
    local function plain(title) return (title:gsub("%s+", ""):gsub("\227\128\128", "")) end
    return plain(a) == plain(b)
end
-- What a card says about a book, from the fields its listing carries: the author, and up to two
-- lines at the bottom, the more important one first. Shelves show the newest chapter and the
-- reader's position, or one line when both are the same; listings show the newest chapter and the
-- number of views; the download shelf says what is stored (book.meta).
-- `read_here` (favorites): the set of books read on this device, to tell unread books from those the
-- website merely has no record of; nil when that is not known.
local function card_lines(book, read_here)
    if book.meta then return {{text = book.meta, ink = true}}, book.author end
    local viewed = book.last_viewed_title or (book.precision == "chapter" and book.chapter_title) or nil
    local latest = book.latest_title or (not viewed and book.chapter_title) or nil
    if viewed and latest and same_title(viewed, latest) then
        return {{text = "读到最新 · " .. latest}}
    end
    local lines = {}
    if latest and book.has_update then lines[1] = {text = "有更新 · " .. latest, strong = true}
    elseif latest and (viewed or read_here) then lines[1] = {text = "最新 " .. latest}
    elseif latest then lines[1] = {text = latest, ink = true} end
    if viewed then lines[#lines+1] = {text = "读到 " .. viewed}
    elseif read_here and not read_here[tostring(book.book_id)] then lines[#lines+1] = {text = "还没开始"} end
    local views = #lines < 2 and K.count(book.views)
    if views then lines[#lines+1] = {text = views .. " 阅读"} end
    if #lines == 0 and book.status and book.status ~= "" then lines[1] = {text = book.status} end
    return lines, not viewed and book.author or nil
end

local Library = Shell:extend{__esj_library=true, name="esjleaf_library", page_size=12, describe=card_lines}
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
    local page, size, lead = self.page, self.page_size, self.lead_widget ~= nil
    Shell.setNotice(self, notice)
    self:_restoreAnchor(first)
    if self.page ~= page or self.page_size ~= size or lead ~= (self.lead_widget ~= nil) then self:queueCovers() end
end
-- The background download strip also changes the grid height when it appears or disappears.
function Library:setProgressStrip(strip)
    local first = (self:visibleBooks()[1] or {}).book_id
    local page, size, lead = self.page, self.page_size, self.lead_widget ~= nil
    Shell.setProgressStrip(self, strip)
    self:_restoreAnchor(first)
    if self.page ~= page or self.page_size ~= size or lead ~= (self.lead_widget ~= nil) then self:queueCovers() end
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
            bordersize=K.px(2), padding=K.px(2), text_font_size=Scale.font(17), show_parent=self,
            callback=function() if not self.closed then self.empty_action.callback() end end}
        group[#group+1] = action; self.layout[#self.layout+1] = {action}
    end
    return CenterContainer:new{dimen=Geom:new{w=width, h=height}, group}
end
-- Smallest card row per density, in logical px. On portrait Kindles standard gives 4 rows on shelves
-- and 5 on listings, and keeps the 4 when a notice or download strip takes one line.
local ROW_MIN = {compact = 84, standard = 99, comfortable = 140}
-- Columns follow the physical width; rows are as many as fit. Every page holds the same number of
-- books: shelves reserve the continue card's height on all pages, so neither the card nor its
-- absence moves books between pages.
function Library:_grid(height)
    local lead_h = (self.reserve_lead or self.lead) and self:_leadHeight(height) or 0
    local room = height - lead_h - K.px(T.SPACE.m)
    local function rows_for(density) return math.max(1, math.min(8, math.floor(room / K.px(ROW_MIN[density])))) end
    local cols, rows = T.cardColumns(Screen), rows_for("standard")
    -- A density whose rows tie with the standard ones changes the columns instead.
    if self.density == "compact" or self.density == "comfortable" then
        local own = rows_for(self.density)
        if own == rows then cols = math.max(1, cols + (self.density == "compact" and 1 or -1)) end
        rows = own
    end
    self.cols, self.rows, self.page_size = cols, rows, cols * rows
    return cols, rows
end
-- 0 in windows too short for the card: it is left out rather than cut off.
function Library:_leadHeight(height)
    local h = math.min(K.px(134), math.floor(height * 0.42))
    return h >= K.px(84) and h or 0
end
-- The continue card: cover, position and one solid button; the whole block is the tap target.
function Library:_lead(width, height)
    local lead = self.lead
    local margin, gap, border = K.px(T.MARGIN), K.px(T.SPACE.l), K.FOCUS_BORDER()
    local inner = width - 2 * margin
    local h = height - K.hairline() - K.px(T.SPACE.m) - 2 * border
    local cover_h = h - K.px(T.SPACE.s)
    local cover_w = math.floor(cover_h / 1.5)
    local book = lead.book or {title = lead.title}
    -- The same book in the grid below: both show the cover that record resolves to.
    for _, shown in ipairs(self:visibleBooks()) do
        if shown.book_id and shown.book_id == book.book_id then book = shown; break end
    end
    local cover = K.cover{path=self.cover_path and self.cover_path(book), book_id=book.book_id, title=book.title,
        width=cover_w, height=cover_h}
    self.cover_widgets[#self.cover_widgets+1] = {book=book, widget=cover}
    local text_w = inner - cover_w - gap
    local button_w, button_h = K.px(100), math.min(K.px(38), cover_h)
    local button = FrameContainer:new{padding=0, margin=0, bordersize=0, background=K.BLACK,
        CenterContainer:new{dimen=Geom:new{w=button_w, h=button_h}, K.text("继续", {size=16, bold=true, color=K.WHITE})}}
    button.overlap_offset = {text_w - button_w, cover_h - button_h}
    -- Text stays left of the button column. The title comes first, then the position, then the label.
    local head_w = text_w - button_w - gap
    local title = K.text(lead.title, {size=T.FONT.section, bold=true, width=head_w})
    local texts, used = VerticalGroup:new{align="left", title}, title:getSize().h
    local function fit(at, widget)
        local wh = widget:getSize().h
        if used + wh > cover_h then widget:free(); return end
        table.insert(texts, at, widget); used = used + wh
    end
    fit(2, K.text(lead.subtitle or "", {size=T.FONT.meta, color=K.MUTED, width=head_w}))
    -- The gauge keeps its place at the bottom; the hint takes what is left above it.
    local gauge_h = lead.ratio and math.ceil(K.face(12).size * 1.5) or 0
    if lead.remote and used + K.px(24) + gauge_h <= cover_h then
        local hint_h = math.min(K.px(34), cover_h - used - gauge_h)
        local hint = K.tap(LeftContainer:new{dimen=Geom:new{w=head_w, h=hint_h},
            K.text("网站上读到 " .. lead.remote.title .. "，点此跳过去 ›", {size=12, width=head_w})},
            function() if not self.closed and self.lead and self.lead.remote then self.lead.remote.callback() end end)
        texts[#texts+1] = hint; used = used + hint_h
        self.lead_hint = hint
    end
    -- The button already says what the card does: the label gives way to the hint.
    if not self.lead_hint then fit(1, K.text("继续阅读", {size=12, color=K.MUTED})) end
    local side = OverlapGroup:new{dimen=Geom:new{w=text_w, h=cover_h}, allow_mirroring=false, texts, button}
    if lead.ratio then
        local percent = K.text(math.floor(lead.ratio * 100 + 0.5) .. "%", {size=12, color=K.MUTED})
        local space = K.px(T.SPACE.s)
        local line = HorizontalGroup:new{align="center",
            K.gauge(head_w - percent:getSize().w - space, lead.ratio), K.hspace(space), percent}
        if used + line:getSize().h <= cover_h then
            line.overlap_offset = {0, cover_h - line:getSize().h}
            side[#side+1] = line
            self.lead_gauge = line[1]
        else line:free() end
    end
    local tap = K.tap(HorizontalGroup:new{align="top", cover, K.hspace(gap), side},
        function() if not self.closed and self.lead and self.lead.callback then self.lead.callback() end end,
        nil, {focus_border=true})
    tap.lead = true
    self.lead_widget = tap
    self.layout[#self.layout+1] = {tap}
    if self.lead_hint then self.layout[#self.layout+1] = {self.lead_hint} end
    return VerticalGroup:new{align="left", K.vspace(K.px(T.SPACE.m)),
        FrameContainer:new{padding=0, padding_left=margin - border, margin=0, bordersize=0, tap},
        K.vspace(K.px(T.SPACE.s)),
        FrameContainer:new{padding=0, padding_left=margin, margin=0, bordersize=0, K.rule(inner)}}
end
function Library:_card(book, w, h)
    local cover_w = math.floor(h / 1.5)
    local text_w = w - cover_w - K.px(T.SPACE.m)
    local cover = K.cover{path=self.cover_path and self.cover_path(book), book_id=book.book_id,
        title=book.title, author=book.author, category=book.category, width=cover_w, height=h}
    self.cover_widgets[#self.cover_widgets+1] = {book=book, widget=cover}
    local lines, author = card_lines(book, self.read_here)
    local title_line = math.ceil(K.face(15).size * 1.35)
    local foot = VerticalGroup:new{align="left"}
    -- The title always keeps one line; the reader's position gives way before the newest chapter.
    for i = 1, #lines do
        local line = lines[i]
        local text = K.text(line.text, {size=12, bold=line.strong, width=text_w,
            color=(line.strong or line.ink) and K.BLACK or K.MUTED})
        if foot:getSize().h + text:getSize().h + title_line > h then text:free(); break end
        foot[#foot+1] = text; foot:resetLayout()
    end
    local room = h - foot:getSize().h
    local title = K.box(book.title or "未命名作品", {width=text_w, size=15, bold=true,
        lines=math.max(1, math.min(3, math.floor(room / title_line)))})
    local texts = VerticalGroup:new{align="left", title}
    if author and author ~= "" then
        local text = K.text(author, {size=12, color=K.MUTED, width=text_w})
        if title:getSize().h + text:getSize().h <= room then texts[2] = text else text:free() end
    end
    foot.overlap_offset = {0, h - foot:getSize().h}
    return HorizontalGroup:new{align="top", cover, K.hspace(K.px(T.SPACE.m)),
        OverlapGroup:new{dimen=Geom:new{w=text_w, h=h}, allow_mirroring=false, texts, foot}}
end
function Library:renderBody(width, height)
    self.cells = {}
    self.cover_widgets = {}
    self.lead_widget, self.lead_gauge, self.lead_hint = nil, nil, nil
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
    local lead_h = self.lead and self.page == 1 and self:_leadHeight(height) or 0
    local lead = lead_h > 0 and self:_lead(width, lead_h) or nil
    if #visible == 0 and not lead then return self:_empty(width, height) end
    local margin, gap, border = K.px(T.MARGIN), K.px(T.SPACE.xl), K.FOCUS_BORDER()
    local card_w = math.floor((width - 2 * margin - (cols - 1) * gap) / cols)
    -- Row pitch from the space left; the cover stops growing at a third of the card.
    local pitch = math.floor((height - lead_h - K.px(T.SPACE.m)) / rows)
    local card_h = math.min(pitch - 2 * border - K.px(T.SPACE.s), math.floor(card_w * 0.32 * 1.5))
    local grid = VerticalGroup:new{align="left"}
    if lead then grid[1] = lead end
    grid[#grid+1] = K.vspace(K.px(T.SPACE.m) - border)
    for row = 1, rows do
        local line, focus = HorizontalGroup:new{align="top"}, {}
        for col = 1, cols do
            local book = visible[(row - 1) * cols + col]
            if book then
                if col > 1 then line[#line+1] = K.hspace(gap - 2 * border) end
                local cell = K.tap(self:_card(book, card_w, card_h),
                    function() if not self.closed and self.on_select then self.on_select(book) end end,
                    function() if not self.closed then (self.on_hold or self.on_select or function() end)(book) end end,
                    {focus_border=true})
                cell.book = book
                line[#line+1] = cell; focus[#focus+1] = cell; self.cells[#self.cells+1] = cell
            end
        end
        if #focus > 0 then
            grid[#grid+1] = FrameContainer:new{padding=0, padding_left=margin - border, margin=0, bordersize=0, line}
            if row < rows then grid[#grid+1] = K.vspace(pitch - line:getSize().h) end
            self.layout[#self.layout+1] = focus
        end
    end
    -- Top-left aligned; a short last page leaves the bottom-right empty.
    return FrameContainer:new{padding=0, margin=0, bordersize=0, grid}
end
-- What the current page shows: a list update that leaves it unchanged (a prefetched website page
-- appended after it) repaints only the pager.
function Library:_pageSignature()
    local parts = {self.page, self.lead and self.page == 1 and self.lead.title or ""}
    for _, book in ipairs(self:visibleBooks()) do
        local token = self.cover_path and self.cover_path(book)
        local lines, author = card_lines(book, self.read_here)
        local texts = {}
        for i, line in ipairs(lines) do texts[i] = line.text end
        parts[#parts+1] = table.concat({tostring(book.book_id), book.title or "", author or "",
            table.concat(texts, "\3"), tostring(token)}, "\1")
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
