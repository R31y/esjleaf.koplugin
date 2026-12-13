-- Discovery feed (UX_SPEC §3.2): sections split into row units — a heading, one row of covers,
-- ranking lines, update lines — packed into screen pages by row. Heights are arithmetic, so only
-- the current page builds widgets or decodes covers; a heading never ends a page alone.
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

local function compact(n)
    if not n then return nil end
    if n >= 10000 then return (string.format("%.1f万", n / 10000):gsub("%.0万", "万")) end
    return tostring(n)
end

local Feed = Shell:extend{__esj_library=true, name="esjzone_feed", rank_size=4, list_size=4}
function Feed:init()
    self.sections = self.sections or {}
    Shell.init(self)
end
function Feed:pageCount() return math.max(1, #(self.pages or {})) end
function Feed:visibleBooks() return self.visible or {} end
function Feed:_select(book) if not self.closed and self.on_select then self.on_select(book) end end

-- Geometry shared by measuring and building (one place, so they cannot disagree).
function Feed:_metrics(width, height)
    local m = {}
    m.margin = K.px(T.MARGIN)
    m.inner = width - 2 * m.margin
    m.head_row = K.px(T.HIT_MIN)
    m.head_h = K.px(T.SPACE.s) + m.head_row
    m.line_h = K.px(T.HIT_MIN)
    m.list_h = K.px(56)
    m.rule = K.px(1)
    m.cols = T.gridColumns(Screen)
    m.cell_w = math.floor(m.inner / m.cols)
    -- One sample of the fixed two-line title box (its height does not depend on the text).
    local sample = K.box("测", {width=m.cell_w - K.px(14), size=13, bold=true, lines=2, fixed=true})
    m.title_h = sample:getSize().h
    sample:free()
    m.border = K.FOCUS_BORDER()
    local space = K.px(5) + m.title_h + K.px(T.SPACE.s) + 2 * m.border
    -- A heading plus one cover row always fits the viewport (wide, short windows).
    m.cover_w = m.cell_w - K.px(T.SPACE.xl)
    m.cover_h = math.max(K.px(48), math.min(math.floor(m.cover_w * 1.42), height - m.head_h - space - K.px(T.SPACE.s)))
    m.cover_w = math.min(m.cover_w, math.floor(m.cover_h / 1.42))
    m.covers_h = m.cover_h + space
    return m
end

-- Row units without widgets: {kind, section, items, h}. A heading is joined with the unit after it.
function Feed:_units(width, height)
    local m = self:_metrics(width, height)
    self._m = m
    local units = {}
    for _, section in ipairs(self.sections) do
        units[#units+1] = {kind = "heading", section = section, h = m.head_h, joined = section.kind ~= "link"}
        if section.kind == "rank" or section.kind == "list" then
            local limit = math.min(section.kind == "rank" and self.rank_size or self.list_size, #(section.items or {}))
            for n = 1, limit do
                units[#units+1] = {kind = section.kind, section = section, n = n, items = {section.items[n]},
                    h = (section.kind == "rank" and m.line_h or m.list_h) + (n < limit and m.rule or 0)}
            end
        elseif section.kind ~= "link" then
            local row = {}
            for n = 1, math.min(m.cols, #(section.items or {})) do row[n] = section.items[n] end
            if #row > 0 then units[#units+1] = {kind = "covers", section = section, items = row, h = m.covers_h} end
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
        local more = K.tap(CenterContainer:new{dimen=Geom:new{w=math.max(K.px(T.HIT), label:getSize().w + K.px(16)),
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
function Feed:_coverRow(unit, m)
    local row, focus = HorizontalGroup:new{align="top"}, {}
    for _, book in ipairs(unit.items) do
        local cover = K.cover{path=self.cover_path and self.cover_path(book), book_id=book.book_id,
            title=book.title, author=book.author, category=book.category,
            width=m.cover_w, height=m.cover_h, small=true}
        local content = VerticalGroup:new{align="center", cover, K.vspace(K.px(5)),
            K.box(book.title or "", {width=m.cell_w - K.px(14), size=13, bold=true, lines=2, fixed=true})}
        local cell = K.tap(CenterContainer:new{dimen=Geom:new{w=m.cell_w - 2 * m.border, h=content:getSize().h}, content},
            function() self:_select(book) end, nil, {focus_border=true})
        cell.book, cell.cover_widget = book, cover
        row[#row+1] = cell; focus[#focus+1] = cell
    end
    return VerticalGroup:new{align="left", row, K.vspace(K.px(T.SPACE.s))}, {focus}
end
function Feed:_line(unit, m)
    local book, n = unit.items[1], unit.n
    local h = unit.kind == "rank" and m.line_h or m.list_h
    local line = OverlapGroup:new{dimen=Geom:new{w=m.inner, h=h}, allow_mirroring=false}
    if unit.kind == "rank" then
        local number = K.text(tostring(n), {size=n <= 3 and 22 or 18, bold=n <= 3, title=true,
            color=n <= 3 and K.BLACK or K.MUTED})
        line[1] = LeftContainer:new{dimen=Geom:new{w=m.inner, h=h}, HorizontalGroup:new{align="center",
            CenterContainer:new{dimen=Geom:new{w=K.px(30), h=h}, number}, K.hspace(K.px(T.SPACE.s)),
            K.text(book.title, {size=16, width=m.inner - K.px(110)})}}
        local heat = compact(book.views)
        if heat then line[2] = RightContainer:new{dimen=Geom:new{w=m.inner, h=h}, K.text(heat, {size=12, color=K.MUTED})} end
    else
        line[1] = LeftContainer:new{dimen=Geom:new{w=m.inner, h=h}, VerticalGroup:new{align="left",
            K.text(book.title, {size=16, bold=true, width=m.inner - K.px(24)}),
            K.text(book.latest_title and ("最新 " .. book.latest_title) or (book.author or ""),
                {size=T.FONT.meta, color=K.MUTED, width=m.inner - K.px(24)})}}
        line[2] = RightContainer:new{dimen=Geom:new{w=m.inner, h=h}, K.text("›", {size=16, color=K.MUTED})}
    end
    local cell = K.tap(line, function() self:_select(book) end)
    cell.book = book
    local group = VerticalGroup:new{align="left", cell}
    if unit.h > h then group[#group+1] = K.rule(m.inner) end
    return group, {{cell}}
end
function Feed:_build(unit, m)
    local widget, focus
    if unit.kind == "heading" then widget, focus = self:_heading(unit.section, m)
    elseif unit.kind == "covers" then widget, focus = self:_coverRow(unit, m)
    else widget, focus = self:_line(unit, m) end
    return FrameContainer:new{padding=0, padding_left=m.margin, margin=0, bordersize=0, widget}, focus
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
return Feed
