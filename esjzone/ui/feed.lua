-- Discovery feed: sections split into row units — a heading, a featured book with smaller covers
-- beside it, rows of update or ranking entries in columns — packed into screen pages by row.
-- Heights are arithmetic, so only the current page builds widgets or decodes covers; a heading
-- never ends a page alone. The featured block takes the height the other rows leave, so all
-- sections share one screen where they fit.
local CenterContainer = require("ui/widget/container/centercontainer")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local LeftContainer = require("ui/widget/container/leftcontainer")
local OverlapGroup = require("ui/widget/overlapgroup")
local RightContainer = require("ui/widget/container/rightcontainer")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local K = require("esjzone.ui.kit")
local T = require("esjzone.ui.tokens")
local Shell = require("esjzone.ui.shell")
local Screen = require("device").screen

local Feed = Shell:extend{__esj_library=true, name="esjzone_feed", flat_header=true, rank_rows=2, list_rows=3}
function Feed:init()
    self.sections = self.sections or {}
    Shell.init(self)
end
function Feed:pageCount() return math.max(1, #(self.pages or {})) end
function Feed:visibleBooks() return self.visible or {} end
function Feed:_select(book) if not self.closed and self.on_select then self.on_select(book) end end

-- Geometry shared by measuring and building (one place, so they cannot disagree).
function Feed:_metrics(width)
    local m = {}
    m.margin = K.px(T.MARGIN)
    m.inner = width - 2 * m.margin
    m.head_row = K.px(T.HIT_MIN)
    m.head_h = K.px(T.SPACE.s) + m.head_row
    m.line_h = K.px(T.HIT_MIN)
    m.list_h = K.px(56)
    m.border = K.FOCUS_BORDER()
    m.cols = T.cardColumns(Screen)
    m.col_gap = K.px(T.SPACE.xl)
    m.col_w = math.floor((m.inner - (m.cols - 1) * m.col_gap) / m.cols)
    local sample = K.text("测", {size=11})
    m.caption_h = sample:getSize().h
    m.title_h = math.ceil(K.face(22).size * 1.35)
    sample:free()
    return m
end
-- Featured block for a cover of `cover_h`: small covers with captions take the lower part beside it.
-- Without further books, or where they would push the title out, the text has the whole height.
function Feed:_featuredMetrics(m, cover_h, available)
    local f = {cover_h = cover_h, cover_w = math.floor(cover_h / 1.5), gap = K.px(T.SPACE.l)}
    f.right_w = m.inner - f.cover_w - f.gap
    -- As many small covers as fit at 85% of the nominal size or more, then sized to fill the row.
    local gap, nominal = K.px(T.SPACE.m), math.floor(cover_h * 0.47 / 1.5)
    f.count = math.max(0, math.min(available, math.max(1, math.floor((f.right_w + gap) / (nominal * 0.85 + gap)))))
    f.text_h = cover_h + m.border
    if f.count == 0 then return f end
    f.small_w = math.min(nominal, math.floor((f.right_w - (f.count - 1) * gap) / f.count))
    f.small_h = math.floor(f.small_w * 1.5)
    local small_total = f.small_h + K.px(T.SPACE.xs) + m.caption_h + 2 * m.border
    if f.text_h - small_total < m.title_h then f.count = 0; return f end
    f.text_h = f.text_h - small_total
    return f
end

-- Row units without widgets: {kind, section, items, h}. A heading is joined with the unit after it.
function Feed:_units(width, height)
    local m = self:_metrics(width)
    self._m = m
    local units, featured, used = {}, {}, 0
    for _, section in ipairs(self.sections) do
        local items = section.items or {}
        units[#units+1] = {kind = "heading", section = section, h = m.head_h, joined = section.kind ~= "link"}
        used = used + m.head_h
        if section.kind == "rank" or section.kind == "list" then
            local rows = section.kind == "rank" and self.rank_rows or self.list_rows
            for first = 1, math.min(rows * m.cols, #items), m.cols do
                local row = {}
                for n = first, math.min(first + m.cols - 1, #items) do row[#row+1] = items[n] end
                local h = section.kind == "rank" and m.line_h or m.list_h
                units[#units+1] = {kind = section.kind, section = section, n = first, items = row, h = h}
                used = used + h
            end
        elseif section.kind ~= "link" and #items > 0 then
            local unit = {kind = "featured", section = section, items = items}
            units[#units+1] = unit; featured[#featured+1] = unit
        end
    end
    if #featured > 0 then
        local extra = 2 * m.border + K.px(T.SPACE.s)
        local low, high = K.px(150), K.px(256)
        local share = math.floor((height - used) / #featured) - extra
        -- Too little left for every section on one screen: the rows continue on page 2, and the
        -- cover leaves room for the next heading and its first row where that keeps it large enough.
        if share < low then
            local beside = height - 2 * m.head_h - extra - m.list_h
            share = beside >= low and math.min(beside, K.px(228)) or K.px(228)
        end
        -- At most 45% of the width, so the text beside the cover always has room.
        local cover_h = math.min(math.max(K.px(60), math.min(share, high, height - m.head_h - extra)),
            math.floor(m.inner * 0.45 * 1.5))
        for _, unit in ipairs(featured) do
            unit.metrics = self:_featuredMetrics(m, cover_h, #unit.items - 1)
            local shown = {}
            for n = 1, math.min(1 + unit.metrics.count, #unit.items) do shown[n] = unit.items[n] end
            unit.items, unit.h = shown, unit.metrics.cover_h + extra
        end
    end
    return units
end

function Feed:_heading(section, m)
    local row = OverlapGroup:new{dimen=Geom:new{w=m.inner, h=m.head_row}, allow_mirroring=false,
        LeftContainer:new{dimen=Geom:new{w=m.inner, h=m.head_row},
            K.text(section.title, {size=T.FONT.section, bold=true, width=m.inner - K.px(90)})}}
    local focus = {}
    if section.on_more then
        local label = K.text("全部 ›", {size=T.FONT.small, color=K.MUTED})
        local more = K.tap(RightContainer:new{dimen=Geom:new{w=math.max(K.px(T.HIT), label:getSize().w + K.px(16)),
            h=m.head_row}, label}, function() if not self.closed then section.on_more() end end)
        row[#row+1] = RightContainer:new{dimen=Geom:new{w=m.inner, h=m.head_row}, more}
        focus[1] = more
    end
    local group = VerticalGroup:new{align="left", K.vspace(K.px(T.SPACE.s)), row}
    if section.kind == "link" and section.on_more then
        local cell = K.tap(group, function() if not self.closed then section.on_more() end end)
        return cell, {{cell}}
    end
    return group, #focus > 0 and {focus} or {}
end
function Feed:_cover(book, w, h)
    return K.cover{path=self.cover_path and self.cover_path(book), book_id=book.book_id,
        title=book.title, author=book.author, category=book.category, width=w, height=h}
end
-- Title, author, newest chapter and counts of the featured book, as far as they fit.
function Feed:_featuredText(book, w, h, line_h)
    local group, used = VerticalGroup:new{align="left"}, 0
    if h >= line_h then
        local lines = h >= line_h * 2 + 3 * K.px(20) and 2 or 1
        group[1] = K.box(book.title or "", {width=w, size=22, bold=true, lines=lines})
        used = group[1]:getSize().h
    end
    local counts = {}
    if K.count(book.views) then counts[1] = K.count(book.views) .. " 阅读" end
    if K.count(book.likes) then counts[#counts+1] = K.count(book.likes) .. " 收藏" end
    for _, line in ipairs({{book.author, K.MUTED}, {book.latest_title and "最新 " .. book.latest_title, K.BLACK},
            {table.concat(counts, "　"), K.MUTED}}) do
        if line[1] and line[1] ~= "" then
            local text = K.text(line[1], {size=12, color=line[2], width=w})
            if used + text:getSize().h > h then text:free(); break end
            group[#group+1] = text; used = used + text:getSize().h
        end
    end
    return OverlapGroup:new{dimen=Geom:new{w=w, h=h}, allow_mirroring=false, group}
end
function Feed:_featured(unit, m)
    local f, lead = unit.metrics, unit.items[1]
    local function select(book) return function() self:_select(book) end end
    local cover = self:_cover(lead, f.cover_w, f.cover_h)
    local cell = K.tap(cover, select(lead), nil, {focus_border=true})
    cell.book, cell.cover_widget = lead, cover
    local focus = {cell}
    -- The text opens the same book as the big cover, which is the focus target for both.
    local text = K.tap(self:_featuredText(lead, f.right_w - m.border, f.text_h, m.title_h), select(lead))
    local small = HorizontalGroup:new{align="top"}
    local gap = f.count > 1 and math.min(K.px(T.SPACE.xl), math.floor((f.right_w - f.count * f.small_w) / (f.count - 1))) or 0
    for n = 2, #unit.items do
        local book = unit.items[n]
        local thumb = self:_cover(book, f.small_w, f.small_h)
        local item = K.tap(VerticalGroup:new{align="left", thumb, K.vspace(K.px(T.SPACE.xs)),
            CenterContainer:new{dimen=Geom:new{w=f.small_w, h=m.caption_h}, K.text(book.title, {size=11, width=f.small_w})}},
            select(book), nil, {focus_border=true})
        item.book, item.cover_widget = book, thumb
        if n > 2 then small[#small+1] = K.hspace(gap - 2 * m.border) end
        small[#small+1] = item; focus[#focus+1] = item
    end
    local right = VerticalGroup:new{align="left", K.vspace(m.border),
        HorizontalGroup:new{K.hspace(m.border), text}, small}
    local row = HorizontalGroup:new{align="top", cell, K.hspace(f.gap - 2 * m.border), right}
    return VerticalGroup:new{align="left", row, K.vspace(K.px(T.SPACE.s))}, {focus}, m.margin - m.border
end
function Feed:_entry(unit, m, book, n)
    local w, h = m.col_w, unit.h
    local line = OverlapGroup:new{dimen=Geom:new{w=w, h=h}, allow_mirroring=false}
    if unit.kind == "rank" then
        local heat = K.count(book.views)
        local heat_w = 0
        if heat then
            local views = K.text(heat, {size=12, color=K.MUTED})
            heat_w = views:getSize().w + K.px(T.SPACE.s)
            line[1] = RightContainer:new{dimen=Geom:new{w=w, h=h}, views}
        end
        local number_w = K.px(24)
        local number = K.text(tostring(n), {size=17, bold=true, color=n <= 3 and K.BLACK or K.MUTED})
        line[#line+1] = LeftContainer:new{dimen=Geom:new{w=w, h=h}, HorizontalGroup:new{align="center",
            LeftContainer:new{dimen=Geom:new{w=number_w, h=h}, number},
            K.text(book.title, {size=15, width=w - number_w - heat_w})}}
    else
        line[1] = K.rule(w)
        line[2] = LeftContainer:new{dimen=Geom:new{w=w, h=h}, VerticalGroup:new{align="left",
            K.text(book.title, {size=15, bold=true, width=w}),
            K.text(book.latest_title or book.author or "", {size=12, color=K.MUTED, width=w})}}
    end
    local cell = K.tap(line, function() self:_select(book) end)
    cell.book = book
    return cell
end
function Feed:_entryRow(unit, m)
    local row, focus = HorizontalGroup:new{align="top"}, {}
    for i, book in ipairs(unit.items) do
        if i > 1 then row[#row+1] = K.hspace(m.col_gap) end
        local cell = self:_entry(unit, m, book, unit.n + i - 1)
        row[#row+1] = cell; focus[i] = cell
    end
    return row, {focus}
end
function Feed:_build(unit, m)
    local widget, focus, inset
    if unit.kind == "heading" then widget, focus = self:_heading(unit.section, m)
    elseif unit.kind == "featured" then widget, focus, inset = self:_featured(unit, m)
    else widget, focus = self:_entryRow(unit, m) end
    return FrameContainer:new{padding=0, padding_left=inset or m.margin, margin=0, bordersize=0, widget}, focus
end

-- Pack units by height; a joined heading moves to the next page together with its first row.
function Feed:_paginate(units, height)
    local pages, current, used = {}, {}, 0
    local i = 1
    while i <= #units do
        local group, h = {units[i]}, units[i].h
        if units[i].joined and units[i + 1] then group[2] = units[i + 1]; h = h + units[i + 1].h end
        if #current > 0 and used + h > height then pages[#pages+1] = current; current, used = {}, 0 end
        for _, u in ipairs(group) do current[#current+1] = u end
        used = used + h
        i = i + #group
    end
    if #current > 0 then pages[#pages+1] = current end
    return pages
end

-- One screen without the pager strip: the shell gives its height to the page.
function Feed:needsPager(width, full_height)
    if #self.sections == 0 then return false end
    return #self:_paginate(self:_units(width, full_height), full_height) > 1
end
function Feed:renderBody(width, height)
    self.cells = {}
    self.cover_widgets = {}
    self.visible = {}
    if #self.sections == 0 then
        self.pages = {}
        return CenterContainer:new{dimen=Geom:new{w=width, h=height}, VerticalGroup:new{align="center",
            K.text(self.empty_title or "正在打开发现页", {size=22, bold=true}), K.vspace(K.px(12)),
            K.box(self.empty_text or "", {width=math.min(width - K.px(64), K.px(400)), size=16, color=K.MUTED, align="center"})}}
    end
    self.pages = self:_paginate(self:_units(width, height), height)
    self.page = math.max(1, math.min(self.page, #self.pages))
    local m = self._m
    local group = VerticalGroup:new{align="left"}
    for _, unit in ipairs(self.pages[self.page]) do
        local widget, focus = self:_build(unit, m)
        unit.widget = widget
        group[#group+1] = widget
        for _, row in ipairs(focus) do
            self.layout[#self.layout+1] = row
            for _, cell in ipairs(row) do
                if cell.book then self.cells[#self.cells+1] = cell; self.visible[#self.visible+1] = cell.book end
                if cell.cover_widget then self.cover_widgets[#self.cover_widgets+1] = {book=cell.book, widget=cell.cover_widget} end
            end
        end
    end
    return FrameContainer:new{width=width, height=height, padding=0, margin=0, bordersize=0, group}
end
function Feed:updateSections(sections)
    if self.closed then return false end
    self.sections = sections or {}
    self:refreshBody(); self:queueCovers()
    return true
end
function Feed:queueCovers()
    if not self.on_load_covers or self.closed then return end
    local page,sections = self.page,self.sections
    UIManager:scheduleIn(0.1, function()
        if not self.closed and page==self.page and sections==self.sections then self.on_load_covers(self:visibleBooks(), self) end
    end)
end
function Feed:onPageChanged() self:queueCovers() end
-- A notice or download strip that appears or disappears repacks the pages: the covers queued for the
-- previous packing belong to a page that may be gone.
local function repacked(self, method, value)
    local generation = self.render_generation
    Shell[method](self, value)
    if not self.closed and self.render_generation ~= generation then self:queueCovers() end
end
function Feed:setNotice(notice) repacked(self, "setNotice", notice) end
function Feed:setProgressStrip(strip) repacked(self, "setProgressStrip", strip) end
return Feed
