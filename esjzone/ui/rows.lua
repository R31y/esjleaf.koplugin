-- Paginated row list: title, optional subtitle, optional trailing value.
-- Rows with section=true render as small headings and are not tappable.
local CenterContainer = require("ui/widget/container/centercontainer")
local Button = require("ui/widget/button")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local LeftContainer = require("ui/widget/container/leftcontainer")
local OverlapGroup = require("ui/widget/overlapgroup")
local RightContainer = require("ui/widget/container/rightcontainer")
local VerticalGroup = require("ui/widget/verticalgroup")
local K = require("esjzone.ui.kit")
local Shell = require("esjzone.ui.shell")

local Rows = Shell:extend{name="esjzone_rows"}
function Rows:init()
    self.rows = self.rows or {}
    Shell.init(self)
end
function Rows:pageCount() return math.max(1, #(self.pages or {})) end
function Rows:_row(item, inner)
    if item.section then
        return FrameContainer:new{padding=0, padding_top=K.px(12), padding_bottom=K.px(4), margin=0, bordersize=0,
            K.text(item.text, {size=13, bold=true, color=K.MUTED, width=inner})}
    end
    if item.button then
        return Button:new{text=item.text,width=inner,height=K.px(46),bordersize=K.px(1),radius=0,
            margin=0,padding=0,text_font_size=16,text_font_bold=true,show_parent=self,callback=function()
            if not self.closed and item.callback then item.callback() end
        end}
    end
    if item.expand_callback then return self:_expandableRow(item,inner) end
    if item.remove_callback then return self:_removableRow(item,inner) end
    if item.body then return self:_bodyRow(item, inner) end
    local value_w = item.value and math.min(K.px(170), math.floor(inner * 0.4)) or 0
    local box = item.check ~= nil and K.checkbox(item.check) or nil
    local box_w = box and box:getSize().w + K.px(14) or 0
    local text_w = inner - value_w - box_w - (item.callback and item.check == nil and K.px(22) or 0)
    local lines = VerticalGroup:new{align="left",
        K.text(item.text, {size=item.size or 17, bold=item.bold, width=text_w,
            color=item.callback == nil and not item.bold and K.MUTED or K.BLACK})}
    if item.subtitle and item.subtitle ~= "" then
        lines[#lines+1] = K.text(item.subtitle, {size=12, color=K.MUTED, width=text_w})
    end
    local h = math.max(K.px(item.subtitle and 54 or 46), lines:getSize().h + K.px(12))
    local trailing = (item.value or "") .. (item.callback and item.check == nil and "  ›" or "")
    if box then lines = HorizontalGroup:new{align="center", box, K.hspace(K.px(14)), lines} end
    local row = OverlapGroup:new{dimen=Geom:new{w=inner, h=h}, allow_mirroring=false,
        LeftContainer:new{dimen=Geom:new{w=inner, h=h}, lines},
        RightContainer:new{dimen=Geom:new{w=inner, h=h}, K.text(trailing, {size=14, color=K.MUTED, width=value_w + K.px(24)})}}
    local cell = VerticalGroup:new{align="left", row, K.rule(inner)}
    if not item.callback then return cell end
    return K.tap(cell, function() if not self.closed then item.callback() end end)
end
-- Search and delete have distinct hit regions, including keyboard focus.
function Rows:_removableRow(item,inner)
    local side,height=K.px(46),K.px(46)
    local keyword=K.tap(LeftContainer:new{dimen=Geom:new{w=inner-side,h=height},
        K.text(item.text,{size=17,width=inner-side-K.px(12)})},function()
        if not self.closed then item.callback() end
    end)
    keyword.action_key="history:"..item.text
    local remove=self:_button("×",side,height,item.remove_callback,{size=20})
    remove.action_key="delete-history:"..item.text
    local row=VerticalGroup:new{align="left",HorizontalGroup:new{align="center",keyword,remove},K.rule(inner)}
    row.focus_widgets={keyword,remove}
    return row
end
-- Separate hit targets: checkbox selects chapters, title/triangle expands them.
function Rows:_expandableRow(item,inner)
    local side,h=K.px(46),K.px(56)
    local check=K.tap(CenterContainer:new{dimen=Geom:new{w=side,h=h},K.checkbox(item.check)},
        function() if not self.closed then item.callback() end end)
    local title=VerticalGroup:new{align="left",
        K.text(item.text,{size=17,bold=true,width=inner-2*side}),
        K.text(item.subtitle or "",{size=12,color=K.MUTED,width=inner-2*side})}
    local expand=K.tap(HorizontalGroup:new{align="center",
        LeftContainer:new{dimen=Geom:new{w=inner-2*side,h=h},title},
        CenterContainer:new{dimen=Geom:new{w=side,h=h},K.text(item.expanded and "▲" or "▼",{size=18})}},
        function() if not self.closed then item.expand_callback() end end)
    local cell=VerticalGroup:new{align="left",HorizontalGroup:new{align="center",check,expand},K.rule(inner)}
    cell.focus_widgets={check,expand}
    return cell
end
-- Long-text row (comments): title and trailing value share the first line.
function Rows:_bodyRow(item, inner)
    local head_h = K.px(30)
    local head = OverlapGroup:new{dimen=Geom:new{w=inner, h=head_h}, allow_mirroring=false,
        LeftContainer:new{dimen=Geom:new{w=inner, h=head_h}, K.text(item.text, {size=16, bold=true, width=math.floor(inner * 0.5)})},
        RightContainer:new{dimen=Geom:new{w=inner, h=head_h}, K.text(item.value or "", {size=12, color=K.MUTED, width=math.floor(inner * 0.5)})}}
    local cell = VerticalGroup:new{align="left", K.vspace(K.px(6)), head,
        K.box(item.body, {width=inner, size=15, lines=item.body_lines or 8}), K.vspace(K.px(8)), K.rule(inner)}
    if not item.callback then return cell end
    return K.tap(cell, function() if not self.closed then item.callback() end end)
end
function Rows:renderBody(width, height)
    local margin = K.px(18)
    local inner = width - 2 * margin
    self.pages = {}
    local current, used = {}, 0
    local head = self.card and self.card(inner)
    if head then current[1] = {widget=head}; used = head:getSize().h end
    for _, item in ipairs(self.rows) do
        local indent=item.indent and K.px(32) or 0
        local widget = self:_row(item, inner-indent)
        if indent>0 then widget=FrameContainer:new{padding=0,padding_left=indent,margin=0,bordersize=0,widget} end
        local h = widget:getSize().h
        if #current > 0 and used + h > height then self.pages[#self.pages+1] = current; current, used = {}, 0 end
        current[#current+1] = {widget=widget, tappable=item.callback ~= nil and not item.section}
        used = used + h
    end
    if #current > 0 then self.pages[#self.pages+1] = current end
    if #self.pages == 0 then
        return CenterContainer:new{dimen=Geom:new{w=width, h=height},
            K.text(self.empty_text or "暂无内容", {size=17, color=K.MUTED})}
    end
    self.page = math.max(1, math.min(self.page, #self.pages))
    local group = VerticalGroup:new{align="left"}
    for _, entry in ipairs(self.pages[self.page]) do
        group[#group+1] = entry.widget
        if entry.tappable then self.layout[#self.layout+1] = entry.widget.focus_widgets or {entry.widget} end
    end
    for n, page in ipairs(self.pages) do
        if n ~= self.page then for _, entry in ipairs(page) do entry.widget:free() end end
    end
    return FrameContainer:new{width=width, height=height, padding=0, padding_left=margin, margin=0, bordersize=0, group}
end
return Rows
