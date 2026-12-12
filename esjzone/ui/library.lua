-- Cover grid page. Rendering never performs a network request.
local CenterContainer = require("ui/widget/container/centercontainer")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local Button = require("ui/widget/button")
local K = require("esjzone.ui.kit")
local Shell = require("esjzone.ui.shell")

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
-- While more website pages exist, only full screens are shown; the remainder waits
-- for the next page so no screen is ever half empty.
function Library:pageCount()
    if self.on_next and #self.books >= self.page_size then return math.floor(#self.books / self.page_size) end
    return math.max(1, math.ceil(#self.books / self.page_size))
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
function Library:renderBody(width, height)
    self.cells = {}
    self.cover_widgets = {}
    self.page = math.max(1, math.min(self.page, self:pageCount()))
    local visible = self:visibleBooks()
    if #visible == 0 then return self:_empty(width, height) end
    local cols = 4
    local rows = math.ceil(self.page_size / cols)
    local margin = K.px(14)
    local cell_w = math.floor((width - 2 * margin) / cols)
    local cell_h = math.floor((height - K.px(8)) / rows)
    local caption_h = self.hide_meta and K.px(42) or K.px(58)
    local cover_h = math.max(K.px(60), math.min(cell_h - caption_h - K.px(10), math.floor((cell_w - K.px(14)) * 1.45)))
    local cover_w = math.floor(cover_h / 1.45)
    local text_w = cell_w - K.px(8)
    local grid = VerticalGroup:new{align="left"}
    for row = 1, rows do
        local line, focus = HorizontalGroup:new{align="top"}, {}
        for col = 1, cols do
            local book = visible[(row - 1) * cols + col]
            if book then
                local path = self.cover_path and self.cover_path(book)
                local cover=K.cover{path=path, title=book.title, width=cover_w, height=cover_h,
                    badge=book.has_update and "更新" or nil}
                self.cover_widgets[#self.cover_widgets+1]={book=book,widget=cover}
                local content = VerticalGroup:new{align="center",cover,
                    K.vspace(K.px(7)),
                    K.box(book.title or "未命名作品", {width=text_w, size=13, bold=true, lines=2, fixed=true}),
                    not self.hide_meta and K.text(meta_line(book), {width=text_w, size=11, color=K.MUTED}) or nil,
                }
                local cell = K.tap(CenterContainer:new{dimen=Geom:new{w=cell_w, h=cell_h}, content},
                    function() if not self.closed and self.on_select then self.on_select(book) end end,
                    function() if not self.closed then (self.on_hold or self.on_select or function() end)(book) end end)
                cell.book = book
                line[#line+1] = cell; focus[#focus+1] = cell; self.cells[#self.cells+1] = cell
            else line[#line+1] = K.hspace(cell_w) end
        end
        grid[#grid+1] = line; self.layout[#self.layout+1] = focus
    end
    -- Top-left aligned; a short last page leaves the bottom-right empty.
    return FrameContainer:new{padding=0, padding_left=margin, padding_top=K.px(4), margin=0, bordersize=0, grid}
end
function Library:updateBooks(books)
    if self.closed then return false end
    self.books = books or {}
    if self.advance_pending then
        self.advance_pending = nil
        if self.page < self:pageCount() then self.page = self.page + 1 end
    end
    self.page = math.min(self.page, self:pageCount())
    self:refreshBody(); self:queueCovers()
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
