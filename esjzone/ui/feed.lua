-- Discovery feed: cover rows and numbered rankings, packed into screen pages.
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
local Shell = require("esjzone.ui.shell")

local function compact(n)
    if not n then return nil end
    if n >= 10000 then return string.format("%.1f万", n / 10000):gsub("%.0万", "万") end
    return tostring(n)
end

local Feed = Shell:extend{__esj_library=true, name="esjzone_feed", rank_size=4}
function Feed:init()
    self.sections = self.sections or {}
    Shell.init(self)
end
function Feed:pageCount() return math.max(1, #(self.pages or {})) end
function Feed:visibleBooks() return self.visible or {} end

function Feed:_select(book) if not self.closed and self.on_select then self.on_select(book) end end
function Feed:_heading(section, width)
    local inner = width - 2 * K.px(18)
    local h = section.kind == "link" and K.px(30) or K.px(34)
    local row = OverlapGroup:new{dimen=Geom:new{w=inner, h=h}, allow_mirroring=false,
        LeftContainer:new{dimen=Geom:new{w=inner, h=h},
            K.text(section.title, {size=18, bold=true, width=inner - K.px(70)})}}
    local more
    if section.on_more then
        more = K.tap(K.text("全部 ›", {size=14, color=K.MUTED}), function() if not self.closed then section.on_more() end end)
        row[#row+1] = RightContainer:new{dimen=Geom:new{w=inner, h=h}, more}
    end
    return FrameContainer:new{padding=0, padding_left=K.px(18), margin=0, bordersize=0, row}, more
end
-- One row of covers; the column count adapts to the screen width.
function Feed:_covers(section, width)
    local cols = 4
    local margin = K.px(12)
    local cell_w = math.floor((width - 2 * margin) / cols)
    local cover_w = cell_w - K.px(44)
    local cover_h = math.floor(cover_w * 1.42)
    local row, focus, books = HorizontalGroup:new{align="top"}, {}, {}
    for n = 1, math.min(cols, #section.items) do
        local book = section.items[n]
        books[#books+1] = book
        local cover=K.cover{path=self.cover_path and self.cover_path(book), title=book.title, width=cover_w, height=cover_h, small=true}
        local content = VerticalGroup:new{align="center",cover,
            K.vspace(K.px(5)),
            K.box(book.title or "", {width=cell_w - K.px(14), size=13, bold=true, lines=2, fixed=true}),
        }
        local cell = K.tap(CenterContainer:new{dimen=Geom:new{w=cell_w, h=content:getSize().h}, content},
            function() self:_select(book) end)
        cell.book = book
        cell.cover_widget=cover
        row[#row+1] = cell; focus[#focus+1] = cell
    end
    return FrameContainer:new{padding=0, padding_left=margin, margin=0, bordersize=0, row}, {focus}, books
end
function Feed:_ranks(section, width)
    local margin = K.px(18)
    local inner = width - 2 * margin
    local group, rows = VerticalGroup:new{align="left"}, {}
    for n = 1, math.min(self.rank_size, #section.items) do
        local book = section.items[n]
        local h = K.px(32)
        local number = K.text(tostring(n), {size=n <= 3 and 22 or 18, bold=n <= 3, title=true,
            color=n <= 3 and K.BLACK or K.MUTED})
        local heat = compact(book.views)
        local line = OverlapGroup:new{dimen=Geom:new{w=inner, h=h}, allow_mirroring=false,
            LeftContainer:new{dimen=Geom:new{w=inner, h=h}, HorizontalGroup:new{align="center",
                CenterContainer:new{dimen=Geom:new{w=K.px(30), h=h}, number}, K.hspace(K.px(8)),
                K.text(book.title, {size=16, width=inner - K.px(110)})}}}
        if heat then
            line[#line+1] = RightContainer:new{dimen=Geom:new{w=inner, h=h}, K.text(heat, {size=12, color=K.MUTED})}
        end
        local cell = K.tap(line, function() self:_select(book) end)
        cell.book = book
        group[#group+1] = cell; rows[#rows+1] = {cell}
        if n < math.min(self.rank_size, #section.items) then group[#group+1] = K.rule(inner) end
    end
    return FrameContainer:new{padding=0, padding_left=margin, margin=0, bordersize=0, group}, rows, {}
end
function Feed:_block(section, width)
    local heading, more = self:_heading(section, width)
    if section.kind == "link" then
        local cell = K.tap(heading, function() if not self.closed and section.on_more then section.on_more() end end)
        return VerticalGroup:new{align="left", cell}, {{cell}}, {}
    end
    local body, focus, books
    if section.kind == "rank" then body, focus, books = self:_ranks(section, width)
    else body, focus, books = self:_covers(section, width) end
    local group = VerticalGroup:new{align="left", K.vspace(K.px(6)), heading, K.vspace(K.px(4)), body, K.vspace(K.px(6))}
    if more then table.insert(focus, 1, {more}) end
    return group, focus, books
end
function Feed:renderBody(width, height)
    self.cells = {}
    self.cover_widgets = {}
    if #self.sections == 0 then
        self.pages = {}
        return CenterContainer:new{dimen=Geom:new{w=width, h=height}, VerticalGroup:new{align="center",
            K.text(self.empty_title or "正在打开首页", {size=22, bold=true}), K.vspace(K.px(12)),
            K.box(self.empty_text or "", {width=math.min(width - K.px(64), K.px(400)), size=16, color=K.MUTED, align="center"})}}
    end
    -- Measure every block, then pack consecutive blocks into pages.
    local blocks = {}
    for _, section in ipairs(self.sections) do
        local widget, focus, books = self:_block(section, width)
        blocks[#blocks+1] = {widget=widget, focus=focus, books=books, h=widget:getSize().h}
    end
    self.pages = {}
    local current, used = {}, 0
    for _, block in ipairs(blocks) do
        if #current > 0 and used + block.h > height then self.pages[#self.pages+1] = current; current, used = {}, 0 end
        current[#current+1] = block; used = used + block.h
    end
    if #current > 0 then self.pages[#self.pages+1] = current end
    self.page = math.max(1, math.min(self.page, #self.pages))
    local group = VerticalGroup:new{align="left"}
    self.visible = {}
    for _, block in ipairs(self.pages[self.page]) do
        group[#group+1] = block.widget
        for _, focus in ipairs(block.focus) do
            self.layout[#self.layout+1] = focus
            for _, cell in ipairs(focus) do
                if cell.book then self.cells[#self.cells+1] = cell end
                if cell.cover_widget then self.cover_widgets[#self.cover_widgets+1]={book=cell.book,widget=cell.cover_widget} end
            end
        end
        for _, book in ipairs(block.books) do self.visible[#self.visible+1] = book end
    end
    for _, page in ipairs(self.pages) do
        if page ~= self.pages[self.page] then for _, block in ipairs(page) do block.widget:free() end end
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
