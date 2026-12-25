-- Bottom panel: a head, then one action per line. The head is a book (cover, title and position), or for
-- the chapter being read a title with a caption and a line of buttons. A tap above the panel, Back or a
-- downward swipe closes it. Items: {text, value, bold, callback}; buttons: {text, primary, callback},
-- without a callback the button is greyed out.
local BottomContainer = require("ui/widget/container/bottomcontainer")
local Button = require("ui/widget/button")
local Device = require("device")
local FocusManager = require("ui/widget/focusmanager")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local LeftContainer = require("ui/widget/container/leftcontainer")
local OverlapGroup = require("ui/widget/overlapgroup")
local RightContainer = require("ui/widget/container/rightcontainer")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local util = require("util")
local K = require("esjleaf.ui.kit")
local Scale = require("esjleaf.ui.scale")
local T = require("esjleaf.ui.tokens")
local Screen = Device.screen

local Sheet = FocusManager:extend{name="esjleaf_sheet"}
function Sheet:init()
    local width, height = Screen:getWidth(), Screen:getHeight()
    local margin, border = K.px(T.MARGIN), K.FOCUS_BORDER()
    local inner = width - 2 * margin
    self.dimen = Geom:new{x=0, y=0, w=width, h=height}
    self.layout = {}
    local head = self.book and self:_head(inner) or self:_titleHead(inner)
    -- Small windows: the lines get lower before the panel grows past the screen.
    local room = math.floor((height * 0.94 - head:getSize().h - 2 * K.px(T.SPACE.m)) / math.max(1, #self.items))
    local row_h = math.max(K.px(28), math.min(K.px(48), room))
    local column = VerticalGroup:new{align="left", K.vspace(K.px(T.SPACE.m)), head, K.vspace(K.px(T.SPACE.m) - 2 * border),
        K.rule(inner, {color=K.BLACK})}
    self.rows = {}
    for i, item in ipairs(self.items) do
        local row = self:_row(item, inner, row_h, i < #self.items)
        self.rows[i] = row
        column[#column+1] = row
        self.layout[#self.layout+1] = {row}
    end
    self.frame = FrameContainer:new{width=width, padding=0, padding_left=margin, padding_right=margin, margin=0,
        bordersize=0, background=K.WHITE, column}
    self[1] = BottomContainer:new{dimen=Geom:new{w=width, h=height},
        VerticalGroup:new{align="left", K.rule(width, {color=K.BLACK, h=K.px(2)}), self.frame}}
    self.ges_events = {
        TapOutside={GestureRange:new{ges="tap", range=self.dimen}},
        SwipeDown={GestureRange:new{ges="swipe", range=self.dimen}},
    }
    -- The same dismiss keys as KOReader's ButtonDialog.
    if Device:hasKeys() then
        local keys = util.tableDeepCopy(Device.input.group.Back)
        keys[#keys+1] = Device:hasFewKeys() and "Left" or "Menu"
        self.key_events.Close = {{keys}}
    end
end
function Sheet:_run(callback)
    if self.closed then return end
    self:close()
    if callback then callback() end
end
function Sheet:_titleHead(inner)
    local border = K.FOCUS_BORDER()
    local column = VerticalGroup:new{align="left", K.box(self.title, {width=inner, size=17, bold=true, lines=2})}
    if self.caption and self.caption ~= "" then
        column[2] = K.vspace(K.px(T.SPACE.xs))
        column[3] = K.text(self.caption, {size=13, color=K.MUTED, width=inner})
    end
    if not self.buttons then return column end
    local gap, focus, line = K.px(T.SPACE.s), {}, HorizontalGroup:new{align="center"}
    local width = math.floor((inner - (#self.buttons - 1) * gap) / #self.buttons)
    self.button_widgets = {}
    for i, item in ipairs(self.buttons) do
        local enabled = item.callback ~= nil
        local function run() self:_run(item.callback) end
        local button
        if item.primary then
            button = K.primaryButton{text=item.text, width=width, height=K.px(T.HIT_PRIMARY), size=16, enabled=enabled,
                show_parent=self, callback=run}
        else
            button = Button:new{text=item.text, width=width, height=K.px(T.HIT_PRIMARY), radius=0, bordersize=K.px(2),
                margin=0, padding=0, text_font_size=Scale.font(16), text_font_bold=true, enabled=enabled,
                show_parent=self, callback=run}
        end
        if i > 1 then line[#line+1] = K.hspace(gap) end
        line[#line+1] = button
        self.button_widgets[i] = button
        if enabled then focus[#focus+1] = button end
    end
    if #focus > 0 then self.layout[1] = focus end
    column[#column+1] = K.vspace(K.px(T.SPACE.m))
    column[#column+1] = line
    column[#column+1] = K.vspace(2 * border)
    return column
end
function Sheet:_head(inner)
    local border = K.FOCUS_BORDER()
    local cover_h = K.px(96)
    local cover_w = math.floor(cover_h / 1.5)
    local book = self.book
    self.cover_slot = K.cover{path=self.cover_path, book_id=book.book_id, title=book.title, author=book.author,
        category=book.category, width=cover_w, height=cover_h}
    local text_w = inner - cover_w - K.px(T.SPACE.l) - 2 * border
    local link = K.text("详情 ›", {size=13, color=K.MUTED})
    local title_w = text_w - link:getSize().w - K.px(T.SPACE.m)
    local texts = VerticalGroup:new{align="left", K.text(book.title or "未命名作品", {size=18, bold=true, width=title_w})}
    if book.author and book.author ~= "" then
        texts[2] = K.text(book.author, {size=12, color=K.MUTED, width=text_w})
    end
    local foot = VerticalGroup:new{align="left"}
    -- The first line matters most; what does not fit beside the cover is left out.
    local used = texts:getSize().h
    for _, line in ipairs(self.lines or {}) do
        local text = K.text(line.text, {size=12, bold=line.strong, width=text_w, color=line.strong and K.BLACK or K.MUTED})
        used = used + text:getSize().h
        if used > cover_h then text:free(); break end
        foot[#foot+1] = text
    end
    foot.overlap_offset = {0, cover_h - foot:getSize().h}
    link.overlap_offset = {text_w - link:getSize().w, K.px(3)}
    local side = OverlapGroup:new{dimen=Geom:new{w=text_w, h=cover_h}, allow_mirroring=false, texts, foot, link}
    local tap = K.tap(HorizontalGroup:new{align="top", self.cover_slot, K.hspace(K.px(T.SPACE.l)), side},
        function() self:_run(self.on_detail) end, nil, {focus_border=true})
    self.head_widget = tap
    self.layout[1] = {tap}
    return tap
end
function Sheet:_row(item, inner, h, ruled)
    local row = OverlapGroup:new{dimen=Geom:new{w=inner, h=h}, allow_mirroring=false}
    local value_w = 0
    if item.value and item.value ~= "" then
        local value = K.text(item.value, {size=13, color=K.MUTED, width=math.floor(inner * 0.6)})
        value_w = value:getSize().w + K.px(T.SPACE.m)
        row[1] = RightContainer:new{dimen=Geom:new{w=inner, h=h}, value}
    end
    row[#row+1] = LeftContainer:new{dimen=Geom:new{w=inner, h=h}, K.text(item.text, {size=17, bold=item.bold, width=inner - value_w})}
    if ruled then
        local rule = K.rule(inner)
        rule.overlap_offset = {0, h - rule:getSize().h}
        row[#row+1] = rule
    end
    return K.tap(row, function() self:_run(item.callback) end)
end
function Sheet:onTapOutside(_, ges)
    local panel = self.frame.dimen
    if panel and ges.pos.y < panel.y then self:close() end
    return true
end
function Sheet:onSwipeDown(_, ges)
    if ges.direction == "south" then self:close() end
    return true
end
function Sheet:_region()
    local d = self.frame.dimen
    if not d then return self.dimen end
    local line = K.px(2)
    return Geom:new{x=0, y=d.y - line, w=self.dimen.w, h=self.dimen.h - d.y + line}
end
function Sheet:onShow()
    UIManager:setDirty(self, function() return "ui", self:_region() end)
end
function Sheet:onCloseWidget()
    self.closed = true
    UIManager:setDirty(nil, "ui", self:_region())
end
function Sheet:onSetDimensions() self:close() end
function Sheet:onClose() self:close(); return true end
function Sheet:close()
    if self.closed then return end
    self.closed = true
    UIManager:close(self)
end
return Sheet
