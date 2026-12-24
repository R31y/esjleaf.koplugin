-- Paginated row list: title, optional subtitle, optional trailing value.
-- Rows with section=true render as small headings and are not tappable. With `grouped`, the lines
-- separate the groups instead of every row (settings pages).
local CenterContainer = require("ui/widget/container/centercontainer")
local Button = require("ui/widget/button")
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

local Rows = Shell:extend{name="esjzone_rows"}
function Rows:init()
    self.rows = self.rows or {}
    Shell.init(self)
end
-- A full refresh re-measures (callers may have changed rows in place); page turns reuse the pages.
function Rows:refresh()
    self._page_key = nil
    return Shell.refresh(self)
end
function Rows:invalidateRows()
    self._page_key = nil
end
function Rows:pageCount() return math.max(1, #(self.pages or {})) end
-- `first`: the row opens its page, right below the line under the page head.
function Rows:_row(item, inner, body_lines, first)
    if item.section_toggle then return self:_sectionToggleRow(item, inner, first) end
    if item.section and self.grouped then
        local group = VerticalGroup:new{align="left"}
        if not self:_opensGroups(item) then group[1] = K.vspace(K.px(4)); group[2] = K.rule(inner) end
        group[#group+1] = FrameContainer:new{padding=0, padding_top=K.px(8), margin=0, bordersize=0,
            K.text(item.text, {size=12, color=K.MUTED, width=inner})}
        return group
    end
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
    if item.body then return self:_bodyRow(item, inner, body_lines) end
    local box = item.check ~= nil and K.checkbox(item.check) or nil
    local lead_w = box and box:getSize().w + K.px(14) or item.mark and K.px(14) or 0
    -- A value says enough; the arrow marks rows that only lead somewhere (`plain` lists need neither).
    local trailing = item.value and tostring(item.value) or ""
    if trailing == "" and item.callback and item.check == nil and not item.plain then trailing = "›" end
    local value = trailing ~= "" and K.text(trailing, {size=item.value and 13 or 16,
        color=item.mark and K.BLACK or K.MUTED, width=math.min(K.px(190), math.floor(inner * 0.45))}) or nil
    local text_w = inner - lead_w - (value and value:getSize().w + K.px(12) or 0)
    local lines = VerticalGroup:new{align="left",
        K.text(item.text, {size=item.size or 17, bold=item.bold, width=text_w,
            color=(item.dim or item.callback == nil and not item.bold) and K.MUTED or K.BLACK})}
    if item.subtitle and item.subtitle ~= "" then
        lines[#lines+1] = K.text(item.subtitle, {size=12, color=K.MUTED, width=text_w})
    end
    local h = math.max(K.px(item.subtitle and 54 or self.grouped and 44 or 46), lines:getSize().h + K.px(self.grouped and 6 or 12))
    if box then lines = HorizontalGroup:new{align="center", box, K.hspace(K.px(14)), lines}
    elseif item.mark then
        lines = HorizontalGroup:new{align="center", K.rule(K.px(4), {h=K.px(26), color=K.BLACK}), K.hspace(K.px(10)), lines}
    end
    local row = OverlapGroup:new{dimen=Geom:new{w=inner, h=h}, allow_mirroring=false,
        LeftContainer:new{dimen=Geom:new{w=inner, h=h}, lines}}
    if value then row[2] = RightContainer:new{dimen=Geom:new{w=inner, h=h}, value} end
    local cell = self.grouped and row or VerticalGroup:new{align="left", row, K.rule(inner)}
    if not item.callback then return cell end
    return K.tap(cell, function() if not self.closed then item.callback() end end)
end
-- The first group needs no line above it: the page head or the card already ends with one.
function Rows:_opensGroups(item) return item.opens_groups == true or item == self.rows[1] end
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
-- Collapsible volume heading in catalogs: 44 px target with a triangle, the title and the count.
-- A black line on top separates it from the previous volume (drawn inside the row's height).
function Rows:_sectionToggleRow(item, inner, first)
    local h, glyph_w = K.px(46), K.px(20)
    local value = item.value and item.value ~= "" and K.text(item.value, {size=13, color=K.MUTED,
        width=math.floor(inner * 0.45)}) or nil
    local row = OverlapGroup:new{dimen=Geom:new{w=inner, h=h}, allow_mirroring=false,
        LeftContainer:new{dimen=Geom:new{w=inner, h=h}, HorizontalGroup:new{align="center",
            LeftContainer:new{dimen=Geom:new{w=glyph_w, h=h}, K.text(item.collapsed and "▶" or "▼", {size=9})},
            K.text(item.text, {size=17, bold=true,
                width=inner - glyph_w - (value and value:getSize().w + K.px(12) or 0)})}}}
    if value then row[2] = RightContainer:new{dimen=Geom:new{w=inner, h=h}, value} end
    if not first then row[#row+1] = K.rule(inner, {color=K.BLACK}) end
    local cell = VerticalGroup:new{align="left", row, K.rule(inner)}
    if not item.callback then return cell end
    return K.tap(cell, function() if not self.closed then item.callback() end end)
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
function Rows:_bodyRow(item, inner, lines)
    local head_h = K.px(28)
    local value = K.text(item.value or "", {size=12, color=K.MUTED, width=math.floor(inner * 0.5)})
    local head = OverlapGroup:new{dimen=Geom:new{w=inner, h=head_h}, allow_mirroring=false,
        LeftContainer:new{dimen=Geom:new{w=inner, h=head_h}, K.text(item.text, {size=14, bold=true,
            width=inner - value:getSize().w - K.px(12)})},
        RightContainer:new{dimen=Geom:new{w=inner, h=head_h}, value}}
    local cell = VerticalGroup:new{align="left", K.vspace(K.px(6)), head}
    if item.quote then
        local bar, gap = K.px(2), K.px(10)
        local quote = K.box(item.quote, {width=inner - bar - gap, size=12, color=K.MUTED, lines=2})
        cell[#cell+1] = HorizontalGroup:new{align="top", K.rule(bar, {h=quote:getSize().h}), K.hspace(gap), quote}
        cell[#cell+1] = K.vspace(K.px(4))
    end
    cell[#cell+1] = K.box(item.body, {width=inner, size=15, lines=lines or item.body_lines or 8})
    cell[#cell+1] = K.vspace(K.px(10))
    cell[#cell+1] = K.rule(inner)
    if not item.callback then return cell end
    return K.tap(cell, function() if not self.closed then item.callback() end end)
end
-- `lines` caps a comment body so that the row fits the viewport (see _paginate).
function Rows:_build(item, inner, lines, first)
    local indent = item.indent and K.px(32) or 0
    local widget = self:_row(item, inner - indent, lines, first)
    if indent > 0 then widget = FrameContainer:new{padding=0, padding_left=indent, margin=0, bordersize=0, widget} end
    return widget
end

-- Row heights without building every row: single-line kinds have a height that does not depend
-- on their text, so one template per kind/width is measured once per process. Long-text rows
-- (comments) are measured once and the height is cached on the item for that width.
-- Keys include the effective scale (K.px(1000)) as well as the width: KOReader's scale depends
-- on both screen dimensions, so a resize can change row heights at an unchanged inner width.
local Screen = require("device").screen
local templates, templates_geometry = {}, nil
local body_heights = setmetatable({}, {__mode="k"})
-- Exact screen geometry plus the scale proxy: KOReader's DPI-adjusted rounding can change a
-- row height between two adjacent window sizes that share every rounded scale value.
local function geometry()
    return Screen:getWidth() .. "x" .. Screen:getHeight() .. "@" .. tostring(Screen:getDPI()) .. "/" .. K.px(1000)
end
local function template_key(item, inner, grouped)
    if item.body then return nil end
    local kind = item.section_toggle and "st" or item.section and "s" or item.button and "b"
        or item.expand_callback and "e" or item.remove_callback and "r" or "n"
    return table.concat({kind, inner, geometry(), item.indent and 1 or 0, item.size or 17,
        (item.subtitle and item.subtitle ~= "") and 1 or 0, grouped}, ":")
end
function Rows:_height(item, inner, lines)
    local opens = item.section and self:_opensGroups(item)
    local key = template_key(item, inner, self.grouped and (opens and 2 or 1) or 0)
    if key then
        -- Keep templates for the current geometry only (window resizes would otherwise
        -- accumulate entries for every size).
        local g = geometry()
        if templates_geometry ~= g then templates, templates_geometry = {}, g end
        local h = templates[key]
        if not h then
            local sample = {}
            for k, v in pairs(item) do sample[k] = v end
            sample.text, sample.opens_groups = "测", opens
            if sample.subtitle and sample.subtitle ~= "" then sample.subtitle = "测" end
            local widget = self:_build(sample, inner)
            h = widget:getSize().h
            widget:free()
            templates[key] = h
        end
        return h
    end
    local scale = geometry()
    local cache = body_heights[item]
    if cache and cache.inner == inner and cache.scale == scale and cache.body == item.body
        and cache.lines == lines then return cache.h end
    local widget = self:_build(item, inner, lines)
    local h = widget:getSize().h
    widget:free()
    body_heights[item] = {inner=inner, scale=scale, body=item.body, lines=lines, h=h}
    return h
end

-- A row taller than the whole viewport would overlap the pager and steal its taps (KOReader
-- does not clip child gesture regions). Comment bodies are shortened until the row fits;
-- other kinds are a single line and always fit.
function Rows:_fit(item, inner, height)
    local h = self:_height(item, inner)
    if h <= height or not item.body then return h, nil end
    local lines = (item.body_lines or 8) - 1
    while lines > 1 do
        h = self:_height(item, inner, lines)
        if h <= height then return h, lines end
        lines = lines - 1
    end
    return self:_height(item, inner, 1), 1
end

-- Split rows into pages by height. Pages hold lightweight entries {item, index, h}; only the
-- current page's entries get a widget. Pagination is reused across page turns.
function Rows:_paginate(inner, height)
    -- Identity of the rows table is compared by reference (kept alive here), never by address.
    local key = #self.rows .. ":" .. inner .. ":" .. height .. ":" .. geometry() .. ":" .. (self._rows_rev or 0)
    if self._page_key == key and self._paged_rows == self.rows and self._paged_card == self.card and self.pages then
        return
    end
    self._page_key, self._paged_rows, self._paged_card = key, self.rows, self.card
    self._paged_geometry = geometry()
    self.pages = {}
    self._entry_of, self._page_of = {}, {}
    self._rendered_page = nil
    local current, used = {}, 0
    if self.card then
        local head = self.card(inner)
        current[1] = {head=true, h=head:getSize().h}
        used = current[1].h
        head:free()
    end
    for index, item in ipairs(self.rows) do
        local h, lines = self:_fit(item, inner, height)
        if #current > 0 and used + h > height then self.pages[#self.pages+1] = current; current, used = {}, 0 end
        local entry = {item=item, index=index, h=h, lines=lines, tappable=item.callback ~= nil and not item.section}
        current[#current+1] = entry
        self._entry_of[index], self._page_of[index] = entry, #self.pages + 1
        used = used + h
    end
    if #current > 0 then self.pages[#self.pages+1] = current end
end

-- Lightweight check before Shell:rebuild reserves pager space (reuses _paginate cache).
function Rows:needsPager(width, full_height)
    self:_paginate(width - 2 * K.px(18), full_height)
    return #(self.pages or {}) > 1
end

function Rows:renderBody(width, height)
    local margin = K.px(18)
    local inner = width - 2 * margin
    self._inner = inner
    self:_paginate(inner, height)
    if #self.pages == 0 then
        self._group = nil
        return CenterContainer:new{dimen=Geom:new{w=width, h=height},
            K.text(self.empty_text or "暂无内容", {size=17, color=K.MUTED})}
    end
    -- A list can open at a row other than its first (the chapter being read).
    if self.start_index then
        self.page = self._page_of[self.start_index] or self.page
        self.start_index = nil
    end
    self.page = math.max(1, math.min(self.page, #self.pages))
    -- Widgets of the previously rendered page belong to the old body, which the Shell frees.
    local previous = self._rendered_page and self.pages[self._rendered_page]
    for _, entry in ipairs(previous or {}) do entry.widget = nil end
    self._rendered_page = self.page
    local group = VerticalGroup:new{align="left"}
    for n, entry in ipairs(self.pages[self.page]) do
        entry.widget = entry.head and self.card(inner) or self:_build(entry.item, inner, entry.lines, n == 1)
        group[#group+1] = entry.widget
        if entry.tappable then self.layout[#self.layout+1] = entry.widget.focus_widgets or {entry.widget} end
    end
    self._group = group
    return FrameContainer:new{width=width, height=height, padding=0, padding_left=margin, margin=0, bordersize=0, group}
end

-- Replace one row in place. When its height is unchanged and it is on the current page, only
-- that row is rebuilt and repainted (e.g. a checkbox); otherwise the viewport is rebuilt.
function Rows:replaceRow(index, item)
    if self.closed then return end
    self.rows[index] = item
    local inner = self._inner
    local entry = self._entry_of and self._entry_of[index]
    -- Compare with the height the row was paginated with, under the geometry it was paginated
    -- for: a live DPI change must repaginate rather than repaint the old rectangle.
    local same = inner and entry and self._paged_geometry == geometry()
        and self:_height(item, inner, entry.lines) == entry.h
    if not same or not entry then
        self._rows_rev = (self._rows_rev or 0) + 1
        return self:refreshBody()
    end
    -- Heights match: pagination stays valid; an off-page row needs no repaint.
    entry.item, entry.tappable = item, item.callback ~= nil and not item.section
    if self._page_of[index] ~= self.page or not entry.widget or not self._group then return end
    local position
    for n, e in ipairs(self.pages[self.page]) do if e == entry then position = n; break end end
    if not position then return end
    local old = entry.widget
    local d = old.dimen
    local widget = self:_build(item, inner, entry.lines, position == 1)
    entry.widget = widget
    self._group[position] = widget
    self._group:resetLayout()
    -- Swap the row's focus targets in the layout.
    local old_focus = old.focus_widgets or {old}
    local new_focus = widget.focus_widgets or {widget}
    for _, row in ipairs(self.layout) do
        for i, w in ipairs(row) do
            for j, o in ipairs(old_focus) do if w == o then row[i] = new_focus[j] or new_focus[1] end end
        end
    end
    old:free()
    self:refocusWidget()
    if d and d.x and d.y then
        UIManager:setDirty(self, "ui", Geom:new{x=d.x, y=d.y, w=d.w, h=d.h})
    else
        UIManager:setDirty(self, "ui", Geom:new{x=0, y=self._top_h, w=self.width, h=self._body_h})
    end
end
-- Jump to the page containing `index` and optionally move keyboard focus to that row.
function Rows:goToIndex(index, focus)
    if self.closed or not index then return false end
    if not self._page_of and self._inner and self._body_h then self:_paginate(self._inner, self._body_h) end
    local target_page = self._page_of and self._page_of[index]
    if not target_page then return false end
    if target_page ~= self.page then
        self.page = target_page
        self:refreshBody()
    end
    if focus then
        local entry = self._entry_of and self._entry_of[index]
        local widget = entry and entry.widget
        local first_focus = widget and (widget.focus_widgets and widget.focus_widgets[1] or widget)
        if first_focus then
            for y, row in ipairs(self.layout or {}) do
                for x, w in ipairs(row) do
                    if w == first_focus then
                        self.selected = {x = x, y = y}
                        self:refocusWidget()
                        return true
                    end
                end
            end
        end
    end
    return true
end
return Rows
