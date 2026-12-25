-- Full-screen page frame: header, filter chips, paginated body, pager, bottom navigation.
-- Subclasses implement renderBody(width, height) and pageCount(). Rendering never performs
-- network work.
--
-- The chrome (header, chips, navigation/footer) is built once by rebuild(). A page turn or a
-- data update calls refreshBody(), which replaces only the viewport and updates the pager in
-- place, then repaints just that rectangle. Pages dither only while they show cover images.
-- luacheck: globals G_defaults
local Button = require("ui/widget/button")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local FocusManager = require("ui/widget/focusmanager")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local IconWidget = require("ui/widget/iconwidget")
local LeftContainer = require("ui/widget/container/leftcontainer")
local OverlapGroup = require("ui/widget/overlapgroup")
local RightContainer = require("ui/widget/container/rightcontainer")
local TopContainer = require("ui/widget/container/topcontainer")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local K = require("esjleaf.ui.kit")
local Scale = require("esjleaf.ui.scale")
local T = require("esjleaf.ui.tokens")

-- The body viewport only receives gestures that start inside its painted rectangle (bottom edge
-- exclusive). KOReader does not clip child gesture regions, so a row or cover card taller than
-- the viewport would otherwise take taps meant for the pager below it.
local Viewport = TopContainer:extend{}
function Viewport:paintTo(bb, x, y)
    self._painted = Geom:new{x=x, y=y, w=self.dimen.w, h=self.dimen.h}
    TopContainer.paintTo(self, bb, x, y)
end
function Viewport:propagateEvent(event)
    local r = self._painted
    if event.handler == "onGesture" then
        -- Unpainted content still has default (0,0) origins: it takes no gestures until painted.
        if not r then return false end
        local pos = event.args[1] and event.args[1].pos
        if pos and (pos.x < r.x or pos.x >= r.x + r.w or pos.y < r.y or pos.y >= r.y + r.h) then
            return false
        end
    end
    return TopContainer.propagateEvent(self, event)
end
local Screen = Device.screen

local Shell = FocusManager:extend{covers_fullscreen=true, dithered=false, name="esjleaf_shell", page=1}
function Shell:init()
    self.page = self.page or 1
    self.closed = false
    self:rebuild()
end
function Shell:pageCount() return 1 end
function Shell:renderBody() return K.vspace(0) end

-- Icons shipped with the plugin (KOReader has no plain refresh icon); other names are KOReader's.
local ICON_DIR = (debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or ".") .. "/icons/"
local PLUGIN_ICONS = {refresh = true, close = true}
function Shell:_button(label, width, height, callback, o)
    o = o or {}
    local icon_size = o.icon and K.px(T.ICON)
    local plugin_icon = o.icon and PLUGIN_ICONS[o.icon]
    local button = Button:new{text=not o.icon and label or nil, icon=o.icon and (plugin_icon and "check" or o.icon),
        icon_width=icon_size, icon_height=icon_size,
        width=width, height=height, bordersize=0, radius=0, margin=0, padding=0,
        text_font_size=Scale.font(o.size or 16), text_font_bold=o.bold or false, enabled=o.enabled ~= false,
        align=o.align == "left" and "left" or nil,
        show_parent=self, callback=function() if not self.closed and callback then callback() end end}
    if plugin_icon then
        -- Button only resolves icon names in KOReader's directories: swap in the plugin's file.
        local own = IconWidget:new{file=ICON_DIR .. o.icon .. ".svg", width=icon_size, height=icon_size}
        button.label_widget:free()
        button.label_widget = own
        button.label_container[1] = own
    end
    -- Button knows left and centre; the last control of a row ends at the page margin.
    if o.align == "right" then
        local container = RightContainer:new{dimen=button.label_container.dimen, button.label_widget}
        button.label_container, button.frame[1] = container, container
    end
    return button
end
function Shell:_header(width)
    local margin = K.px(T.MARGIN)
    local inner = width - 2 * margin
    local hit = K.px(T.HIT)
    local actions = HorizontalGroup:new{}
    local focus = {}
    self.action_buttons = {}
    for _, action in ipairs(self.actions or {}) do
        local size = action.size or 16
        -- Icon actions (search, refresh) take a square hit target; text actions fit their label.
        local label_w = action.icon and 0 or K.text(action.text, {size=size}):getSize().w
        local alt_w = action.alt_text and K.text(action.alt_text, {size=size}):getSize().w or 0
        -- Dispatch through the current actions table: views replace self.actions (and their
        -- closures) without rebuilding the header, so a mounted button must not keep a stale callback.
        local button = self:_button(action.text, math.max(hit, math.max(label_w, alt_w) + K.px(20)), hit,
            function()
                local current = action
                if action.key then
                    for _, a in ipairs(self.actions or {}) do if a.key == action.key then current = a; break end end
                end
                if current.callback then current.callback() end
            end, {size=size, icon=action.icon})
        button.action_key = action.key
        if action.key then self.action_buttons[action.key] = button end
        actions[#actions+1] = button; focus[#focus+1] = button
    end
    local back
    if self.back then
        back = self:_button("‹", hit, hit, function() self:close() end, {size=26, align="left"})
        table.insert(focus, 1, back)
    end
    local title_width = inner - actions:getSize().w - (back and back:getSize().w or 0)
    self.title_widget = K.text(self.title or "ESJLeaf", {size=T.FONT.title, bold=true, title=true, width=title_width})
    local titles = VerticalGroup:new{align="left", self.title_widget}
    self.caption_widget = nil
    if self.caption and self.caption ~= "" then
        self.caption_widget = K.text(self.caption, {size=T.FONT.meta, color=K.MUTED, width=title_width})
        titles[#titles+1] = self.caption_widget
    end
    self._caption_width = title_width
    local left = HorizontalGroup:new{align="center"}
    if back then left[#left+1] = back end
    left[#left+1] = titles
    left:resetLayout()
    local height = math.max(K.px(56), titles:getSize().h + K.px(10))
    if #focus > 0 then self.layout[#self.layout+1] = focus end
    return FrameContainer:new{padding=0, padding_left=margin, padding_right=margin, margin=0, bordersize=0,
        OverlapGroup:new{dimen=Geom:new{w=inner, h=height}, allow_mirroring=false,
            LeftContainer:new{dimen=Geom:new{w=inner, h=height}, left},
            RightContainer:new{dimen=Geom:new{w=inner, h=height}, actions}}}
end
-- One compact filter row: dropdown selectors on the left, a short note on the right
-- (UX_SPEC §3.3). Each selector is a 44 px target that opens a choice sheet.
function Shell:_filterBar(width)
    local margin, gap = K.px(T.MARGIN), K.px(T.SPACE.s)
    local inner = width - 2 * margin
    local h = K.px(T.HIT_MIN)
    local line, focus = HorizontalGroup:new{align="center"}, {}
    self.filter_buttons = {}
    for n, item in ipairs(self.filters) do
        if n > 1 then line[#line+1] = K.hspace(gap) end
        local label = K.text(item.text .. " ▾", {size=15})
        local frame = FrameContainer:new{padding=0, padding_right=K.px(T.SPACE.l), margin=0, bordersize=0,
            CenterContainer:new{dimen=Geom:new{w=label:getSize().w, h=h}, label}}
        local button = K.tap(frame, function() if not self.closed and item.callback then item.callback() end end)
        button.filter_key = item.key
        if item.key then self.filter_buttons[item.key] = button end
        line[#line+1] = button; focus[#focus+1] = button
    end
    self.filter_note_widget = K.text(self.filter_note or "", {size=T.FONT.meta, color=K.MUTED,
        width=math.max(K.px(40), inner - line:getSize().w - gap)})
    self.layout[#self.layout+1] = focus
    return FrameContainer:new{padding=0, padding_left=margin, margin=0, bordersize=0,
        OverlapGroup:new{dimen=Geom:new{w=inner, h=h}, allow_mirroring=false,
            LeftContainer:new{dimen=Geom:new{w=inner, h=h}, line},
            RightContainer:new{dimen=Geom:new{w=inner, h=h}, self.filter_note_widget}}}
end
function Shell:setFilterNote(text)
    self.filter_note = text
    local widget = self.filter_note_widget
    if self.closed or not widget then return end
    widget:setText(text or "")
    UIManager:setDirty(self, "ui", Geom:new{x=0, y=0, w=self.width, h=self._top_h})
end
-- A one-line, non-modal status strip (offline snapshot, failed refresh) with an optional action.
function Shell:_notice(width)
    local notice = self.notice
    local margin = K.px(T.MARGIN)
    local inner = width - 2 * margin
    local h = K.px(T.HIT_MIN)
    local action = notice.callback and (notice.action or "重试") .. " ›" or ""
    local action_widget = K.text(action, {size=T.FONT.small, bold=true})
    self.notice_widget = K.text(notice.text or "", {size=T.FONT.small,
        width=inner - action_widget:getSize().w - K.px(T.SPACE.m)})
    local row = FrameContainer:new{padding=0, padding_left=margin, padding_right=margin, margin=0, bordersize=0,
        background=K.PAPER, OverlapGroup:new{dimen=Geom:new{w=inner, h=h}, allow_mirroring=false,
            LeftContainer:new{dimen=Geom:new{w=inner, h=h}, self.notice_widget},
            RightContainer:new{dimen=Geom:new{w=inner, h=h}, action_widget}}}
    if not notice.callback then return row end
    local tap = K.tap(row, function() if not self.closed and self.notice and self.notice.callback then self.notice.callback() end end)
    tap.notice = true
    self.layout[#self.layout+1] = {tap}
    return tap
end
-- nil removes the strip. Appearing or disappearing changes the header height: rebuild.
function Shell:setNotice(notice)
    local had = self.notice ~= nil
    self.notice = notice
    if self.closed or not self._viewport then return end
    if had ~= (notice ~= nil) or (notice and not self.notice_widget) then return self:refresh() end
    if not notice then return end
    self.notice_widget:setText(notice.text or "")
    UIManager:setDirty(self, "ui", Geom:new{x=0, y=0, w=self.width, h=self._top_h})
end
-- One-row action toolbar below the header (catalog sort, jump, volume, search, download).
function Shell:_toolbar(width)
    local margin = K.px(T.MARGIN)
    local inner = width - 2 * margin
    local h = K.px(T.HIT_MIN)
    local items = self.toolbar
    local count = #items
    -- Labels are spread with equal space between them, from margin to margin; half of the space on
    -- either side belongs to each target.
    local label_w, total = {}, 0
    for n, item in ipairs(items) do
        local sample = K.text(item.text, {size=T.FONT.small})
        label_w[n] = sample:getSize().w + K.px(2); total = total + label_w[n]
        sample:free()
    end
    -- Too narrow for the labels: equal parts, each label shortened by its button.
    if total > inner then for n = 1, count do label_w[n] = math.floor(inner / count) end; total = inner end
    local space = count > 1 and math.max(0, math.floor((inner - total) / (count - 1))) or 0
    local line, focus, used = HorizontalGroup:new{align="center"}, {}, 0
    self.toolbar_buttons = {}
    for n, item in ipairs(items) do
        local w = label_w[n] + space - ((n == 1 or n == count) and math.floor(space / 2) or 0)
        if n == count then w = inner - used end
        used = used + w
        local current_item = item
        local button = self:_button(item.text, w, h, function()
            local active = current_item
            if current_item.key then
                for _, it in ipairs(self.toolbar or {}) do if it.key == current_item.key then active = it; break end end
            end
            if active.callback then active.callback() end
        end, {size=T.FONT.small, align=count > 1 and (n == 1 and "left" or n == count and "right") or "left"})
        if item.key then self.toolbar_buttons[item.key] = button end
        line[#line+1] = button; focus[#focus+1] = button
    end
    self.layout[#self.layout+1] = focus
    return FrameContainer:new{padding=0, padding_left=margin, margin=0, bordersize=0, line}
end
function Shell:setToolbarText(key, text)
    for _, item in ipairs(self.toolbar or {}) do if item.key == key then item.text = text end end
    local button = self.toolbar_buttons and self.toolbar_buttons[key]
    if self.closed or not button then return end
    button:setText(text, button.width)
    local d = button.dimen
    if d and d.x and d.y and d.w and d.h then
        UIManager:setDirty(self, "ui", Geom:new{x=d.x, y=d.y, w=d.w, h=d.h})
    else
        UIManager:setDirty(self, "ui", Geom:new{x=0, y=0, w=self.width, h=self._top_h})
    end
end
-- One-line non-modal background download strip above the pager/nav bar (UX_SPEC §3.7).
function Shell:_progressStrip(width)
    local strip = self.progress_strip
    local margin = K.px(T.MARGIN)
    local inner = width - 2 * margin
    local h = K.px(T.HIT_MIN)
    local action = K.text((strip.action or "查看") .. " ›", {size=T.FONT.meta, bold=true})
    self.progress_strip_widget = K.text(strip.text or "", {size=T.FONT.meta,
        width=inner - action:getSize().w - K.px(T.SPACE.m)})
    self.progress_gauge = K.gauge(width, strip.ratio)
    local row = VerticalGroup:new{align="left", self.progress_gauge,
        FrameContainer:new{padding=0, padding_left=margin, padding_right=margin, margin=0, bordersize=0,
            OverlapGroup:new{dimen=Geom:new{w=inner, h=h}, allow_mirroring=false,
                LeftContainer:new{dimen=Geom:new{w=inner, h=h}, self.progress_strip_widget},
                RightContainer:new{dimen=Geom:new{w=inner, h=h}, action}}}}
    local tap = K.tap(row, function()
        if not self.closed and self.progress_strip and self.progress_strip.callback then
            self.progress_strip.callback()
        end
    end)
    tap.progress_strip = true
    self.progress_strip_tap = tap
    return tap
end
-- Appearing/disappearing changes the viewport height (one rebuild); text updates repaint only
-- the strip rectangle (UX_SPEC §2.2).
function Shell:setProgressStrip(strip)
    local had = self.progress_strip ~= nil
    self.progress_strip = strip
    if self.closed or not self._viewport then return end
    if had ~= (strip ~= nil) or (strip and not self.progress_strip_widget) then return self:refresh() end
    if not strip then return end
    local ratio = self.progress_gauge.ratio
    self.progress_gauge:setRatio(strip.ratio)
    if self.progress_strip_widget.text == (strip.text or "") and self.progress_gauge.ratio == ratio then return end
    self.progress_strip_widget:setText(strip.text or "")
    local d = self.progress_strip_tap and self.progress_strip_tap.dimen
    if d and d.x and d.y and d.w and d.h then
        UIManager:setDirty(self, "ui", Geom:new{x=d.x, y=d.y, w=d.w, h=d.h})
    else
        UIManager:setDirty(self, "ui", Geom:new{x=0, y=self._top_h + self._body_h, w=self.width,
            h=self._strip_h or K.px(T.HIT_MIN)})
    end
end
-- The line under the page head, inset to the margins: black below filters and toolbars, a hairline
-- below tabs and plain titles. Pages whose content opens with its own heading have none (flat_header).
function Shell:_headRule(width, chips)
    if not chips and self.flat_header then return nil end
    local strong = chips and (self.filters or (self.toolbar and #self.toolbar > 0))
    local margin = K.px(T.MARGIN)
    return FrameContainer:new{padding=0, padding_left=margin, margin=0, bordersize=0,
        K.rule(width - 2 * margin, {color=strong and K.BLACK or K.RULE})}
end
-- Tabs flow into as many lines as needed.
function Shell:_chips(width)
    local margin = K.px(T.MARGIN)
    if self.toolbar and #self.toolbar > 0 then return self:_toolbar(width) end
    if self.filters then return self:_filterBar(width) end
    local group = VerticalGroup:new{align="left"}
    for _, row in ipairs(self.chip_rows or {}) do
        local line, used, focus = HorizontalGroup:new{}, 0, {}
        local function flush()
            if #line > 0 then
                if self.chip_action and #group == 0 then
                    local action = K.tab(self.chip_action.text, false, function()
                        if not self.closed then self.chip_action.callback() end end)
                    focus[#focus+1] = action
                    local inner = width - 2 * margin
                    local h = math.max(line:getSize().h, action:getSize().h)
                    line = OverlapGroup:new{dimen=Geom:new{w=inner, h=h}, allow_mirroring=false,
                        LeftContainer:new{dimen=Geom:new{w=inner, h=h}, line},
                        RightContainer:new{dimen=Geom:new{w=inner, h=h}, action}}
                end
                group[#group+1] = line
                self.layout[#self.layout+1] = focus
            end
            line, used, focus = HorizontalGroup:new{}, 0, {}
        end
        for _, item in ipairs(row) do
            local chip = K.tab(item.text, item.active, item.callback and function()
                if not self.closed then item.callback() end end)
            local w = chip:getSize().w
            if used > 0 and used + w > width - 2 * margin then flush() end
            line[#line+1] = chip; focus[#focus+1] = chip; used = used + w
        end
        flush()
    end
    if #group == 0 then return nil end
    return FrameContainer:new{padding=0, padding_left=margin, margin=0, bordersize=0, group}
end
function Shell:_hasPager()
    return not self.no_pager and (self:pageCount() > 1 or self.on_next ~= nil)
end
function Shell:_pagerLabel()
    local pages = self:pageCount()
    local total = self.total_books and math.max(pages, math.ceil(self.total_books / (self.page_size or 1)))
    return self.page .. " / " .. (total or (pages .. (self.on_next and "+" or "")))
end
-- Long lists that describe their pages (self.scrub: label(view, page), marks(view)) get a page track
-- instead of the page number, where fingers can drag it and it is wide enough to aim at.
function Shell:_wantsScrubber(width)
    return self.scrub ~= nil and self.on_next == nil and self:pageCount() >= 4 and Device:isTouchDevice()
        and width - 2 * K.px(T.MARGIN) - 2 * K.px(T.HIT) >= K.px(200)
end
function Shell:_scrubPager(width)
    local h, margin = K.px(T.HIT), K.px(T.MARGIN)
    local pages = self:pageCount()
    self.pager_label, self.pager_jump = nil, nil
    self.prev_button = self:_button("‹", h, h, function() self:onPrevPage() end,
        {size=22, enabled=self.page > 1, align="left"})
    self.next_button = self:_button("›", h, h, function() self:onNextPage() end,
        {size=22, enabled=self.page < pages, align="right"})
    self.scrubber = require("esjleaf.ui.scrubber"):new{width=width - 2 * margin - 2 * h, height=h, page=self.page,
        pages=pages, marks=self.scrub.marks(self), label=function(page) return self.scrub.label(self, page) end,
        show_parent=self, on_select=function(page) return self:goToPage(page) end}
    return HorizontalGroup:new{align="center", K.hspace(margin), self.prev_button, self.scrubber, self.next_button,
        K.hspace(margin)}
end
function Shell:_pager(width)
    if self:_wantsScrubber(width) then return self:_scrubPager(width) end
    self.scrubber = nil
    local pages = self:pageCount()
    local h, side = K.px(T.HIT), math.min(K.px(96), math.floor((width - 2 * K.px(T.MARGIN)) / 3))
    self.prev_button = self:_button("‹ 上一页", side, h, function() self:onPrevPage() end,
        {size=T.FONT.small, enabled=self.page > 1, align="left"})
    self.next_button = self:_button("下一页 ›", side, h, function() self:onNextPage() end,
        {size=T.FONT.small, enabled=self.page < pages or self.on_next ~= nil, align="right"})
    local middle_w = width - 2 * side - 2 * K.px(T.MARGIN)
    self.pager_label = K.text(self:_pagerLabel(), {size=T.FONT.small, color=K.MUTED, width=middle_w})
    -- The page number is a 48 px target that opens a jump dialog (UX_SPEC §3.1).
    self.pager_jump = K.tap(CenterContainer:new{dimen=Geom:new{w=middle_w, h=h}, self.pager_label},
        function() if not self.closed then self:_jumpDialog() end end)
    local margin = K.px(T.MARGIN)
    return HorizontalGroup:new{align="center", K.hspace(margin), self.prev_button, self.pager_jump, self.next_button,
        K.hspace(margin)}
end
function Shell:_pagerFocus()
    if self.scrubber then return {self.prev_button, self.next_button} end
    return {self.prev_button, self.pager_jump, self.next_button}
end
function Shell:_open(widget)
    if self.open_window then return self.open_window(widget) end
    UIManager:show(widget)
    return widget
end
function Shell:_jumpDialog()
    local pages = self:pageCount()
    if pages < 2 then return end
    local InputDialog = require("ui/widget/inputdialog")
    local dialog
    dialog = InputDialog:new{title = "跳到第几页（1–" .. pages .. "）", input = "", input_type = "number",
        buttons = {{
            {text = "取消", id = "close", callback = function() UIManager:close(dialog) end},
            {text = "跳转", is_enter_default = true, callback = function()
                local n = tonumber(dialog:getInputText())
                UIManager:close(dialog)
                self:goToPage(n)
            end},
        }}}
    if self:_open(dialog) then dialog:onShowKeyboard() end
end
-- Jump within the loaded pages (clamped); returns whether the page changed.
function Shell:goToPage(n)
    n = tonumber(n)
    if self.closed or not n then return false end
    n = math.max(1, math.min(math.floor(n), self:pageCount()))
    if n == self.page then return false end
    self.page = n
    self:refreshBody(); self:onPageChanged()
    return true
end
-- Update only the pager strip (page label, button states); the body is unchanged.
function Shell:refreshPager()
    if self.closed then return end
    if self._pager_h == 0 and self:_hasPager() then return self:refresh() end
    if not self._pager_slot then return self:refreshBody() end
    local had = self._pager_slot[1] ~= self._pager_blank
    if had ~= self:_hasPager() then return self:refreshBody() end
    if not had then return end
    self:_updatePager(self.width)
    UIManager:setDirty(self, "ui", Geom:new{x=0, y=self._top_h + self._body_h + (self._strip_h or 0),
        w=self.width, h=self._pager_h})
end
-- Update the pager in place; returns false when its presence changed (the caller rebuilds it).
function Shell:_updatePager(width)
    local slot = self._pager_slot
    if not slot then return false end
    local wanted = self:_hasPager()
    if wanted and slot[1] and slot[1] ~= self._pager_blank
        and (self.scrubber ~= nil) == self:_wantsScrubber(width) then
        if self.scrubber then self.scrubber:update(self.page, self:pageCount(), self.scrub.marks(self))
        else self.pager_label:setText(self:_pagerLabel()) end
        self.prev_button:enableDisable(self.page > 1)
        self.next_button:enableDisable(self.page < self:pageCount() or self.on_next ~= nil)
        return true
    end
    local previous = slot[1]
    if wanted then
        slot[1] = self:_pager(width)
    else
        self.prev_button, self.next_button, self.pager_label, self.pager_jump, self.scrubber = nil, nil, nil, nil, nil
        slot[1] = self._pager_blank
    end
    if previous and previous ~= slot[1] and previous ~= self._pager_blank then previous:free() end
    return true
end
function Shell:_nav(width)
    local items = self.nav and self.nav.items
    if not items or #items == 0 then return nil end
    local row, focus = HorizontalGroup:new{}, {}
    local h = K.px(T.HIT_PRIMARY)
    for n, item in ipairs(items) do
        local w = n == #items and width - math.floor(width / #items) * (#items - 1) or math.floor(width / #items)
        local active = item.key == self.nav.active
        local button = self:_button(item.text, w, h - K.px(3), function()
            if not active then item.callback() end end, {size=17, bold=active})
        if not active then button.label_widget.fgcolor = K.MUTED end
        focus[#focus+1] = button
        row[#row+1] = VerticalGroup:new{align="center",
            CenterContainer:new{dimen=Geom:new{w=w, h=K.px(3)},
                K.rule(K.px(34), {color=active and K.BLACK or K.WHITE, h=K.px(3)})}, button}
    end
    self.nav_buttons = focus
    return VerticalGroup:new{align="left", K.rule(width, {color=K.BLACK}), row}
end
-- Full-width primary action pinned where the navigation would be.
function Shell:_footer(width)
    local footer = self.footer
    if not footer then return nil end
    local margin = K.px(T.MARGIN)
    local button = K.primaryButton{text=footer.text, width=width - 2 * margin, height=K.px(T.HIT_PRIMARY),
        enabled=footer.enabled ~= false, show_parent=self,
        callback=function() if not self.closed and self.footer and self.footer.callback then self.footer.callback() end end}
    self.footer_button = button
    self.nav_buttons = {button}
    return VerticalGroup:new{align="center", K.rule(width),
        CenterContainer:new{dimen=Geom:new{w=width, h=button:getSize().h + K.px(16)}, button}}
end

-- Whether the current page shows at least one real cover image (only those pages dither).
function Shell:_showsImages()
    for _, entry in ipairs(self.cover_widgets or {}) do
        if entry.widget and entry.widget.isLoaded and entry.widget:isLoaded() then return true end
    end
    return self.cover_slot ~= nil and self.cover_slot.isLoaded ~= nil and self.cover_slot:isLoaded() == true
end

local function copy_list(list)
    local out = {}
    for i, v in ipairs(list or {}) do out[i] = v end
    return out
end

function Shell:rebuild()
    self.render_generation = (self.render_generation or 0) + 1
    local previous = self[1]
    self.layout = {}
    local width, height = Screen:getWidth(), Screen:getHeight()
    self.width, self.height = width, height
    self.dimen = Geom:new{x=0, y=0, w=width, h=height}
    local top = VerticalGroup:new{align="left", self:_header(width)}
    local chips = self:_chips(width)
    if chips then top[#top+1] = chips end
    top[#top+1] = self:_headRule(width, chips)
    self.notice_widget = nil
    if self.notice then top[#top+1] = self:_notice(width) end
    self._chrome_top = copy_list(self.layout)
    self.nav_buttons = nil
    local nav = self:_nav(width) or self:_footer(width)
    self._chrome_bottom = self.nav_buttons
    self.progress_strip_widget, self.progress_strip_tap = nil, nil
    local strip = self.progress_strip and self:_progressStrip(width) or nil
    self._chrome_strip = strip and {strip} or nil
    local strip_h = strip and strip:getSize().h or 0
    local pager_height = self.no_pager and 0 or K.px(T.HIT)
    local top_h = top:getSize().h
    local nav_h = nav and nav:getSize().h or 0
    local full_body_h = math.max(K.px(120), height - top_h - nav_h - strip_h)
    -- Static single-page screens (no on_next) ask their subclass's lightweight needsPager()
    -- before rendering once, so rebuild() and refreshBody() use the exact same height without
    -- double-building widgets or double-decoding covers.
    if not self.no_pager and self.on_next == nil and pager_height > 0
        and self.needsPager and not self:needsPager(width, full_body_h) then
        pager_height = 0
    end
    local body_height = math.max(K.px(120), full_body_h - pager_height)
    self._top_h, self._body_h, self._strip_h, self._pager_h = top_h, body_height, strip_h, pager_height
    self._full_body_h = full_body_h
    local body = self:renderBody(width, body_height)
    self.page = math.max(1, math.min(self.page, self:pageCount()))
    self._viewport = Viewport:new{dimen=Geom:new{w=width, h=self._body_h}, body}
    self._pager_blank = K.vspace(pager_height)
    self._pager_slot = TopContainer:new{dimen=Geom:new{w=width, h=pager_height}, self._pager_blank}
    if self._chrome_strip then self.layout[#self.layout+1] = self._chrome_strip end
    if self:_hasPager() then
        self._pager_slot[1] = self:_pager(width)
        self.layout[#self.layout+1] = self:_pagerFocus()
    else
        self.prev_button, self.next_button, self.pager_label, self.pager_jump, self.scrubber = nil, nil, nil, nil, nil
    end
    local page = VerticalGroup:new{align="left", top, self._viewport}
    if strip then page[#page+1] = strip end
    page[#page+1] = self._pager_slot
    if nav then
        page[#page+1] = K.vspace(height - page:getSize().h - nav:getSize().h)
        page[#page+1] = nav
        self.layout[#self.layout+1] = self.nav_buttons
        page:resetLayout()
    end
    self[1] = FrameContainer:new{width=width, height=height, padding=0, margin=0, bordersize=0,
        background=K.WHITE, page}
    self.dithered = self:_showsImages()
    self.ges_events = {ShellSwipe={GestureRange:new{ges="swipe", range=self.dimen}}}
    if self.show_menu then self:_menuZones() end
    self.key_events.Close = {{Device.input.group.Back}}
    self.key_events.NextPage = {{Device.input.group.PgFwd}}
    self.key_events.PrevPage = {{Device.input.group.PgBack}}
    if previous then previous:free() end
    self:_normalizeFocus()
    self:refocusWidget()
end

-- Rebuild only the viewport (and the pager in place). Falls back to a full rebuild when the
-- chrome was never built or the screen size changed.
function Shell:refreshBody()
    if self.closed then return end
    if not self._viewport or self.width ~= Screen:getWidth() or self.height ~= Screen:getHeight() then
        return self:refresh()
    end
    -- If an eligible view's pager requirement changed (grew past 1 page or shrank back to 1),
    -- rebuild once so the pager strip appears or collapses cleanly in both directions.
    if not self.no_pager and self.on_next == nil and self.needsPager then
        -- The height rebuild() asked with: in very short windows the body has a minimum height, so
        -- adding the parts up again would answer differently and rebuild on every page turn.
        local want_pager = self:needsPager(self.width, self._full_body_h)
        if want_pager ~= ((self._pager_h or 0) > 0) then return self:refresh() end
    end
    self.body_generation = (self.body_generation or 0) + 1
    local old = self._viewport[1]
    self.layout = copy_list(self._chrome_top)
    local body = self:renderBody(self.width, self._body_h)
    self.page = math.max(1, math.min(self.page, self:pageCount()))
    self._viewport[1] = body
    self._viewport._painted = nil
    if old and old ~= body then old:free() end
    -- A single-page view that collapsed its pager must rebuild once if content grows past 1 page.
    if self._pager_h == 0 and self:_hasPager() then return self:refresh() end
    self:_updatePager(self.width)
    if self._chrome_strip then self.layout[#self.layout+1] = self._chrome_strip end
    if self.prev_button and self._pager_slot[1] ~= self._pager_blank then
        self.layout[#self.layout+1] = self:_pagerFocus()
    end
    if self._chrome_bottom then self.layout[#self.layout+1] = self._chrome_bottom end
    self.dithered = self:_showsImages()
    self:_normalizeFocus()
    self:refocusWidget()
    UIManager:setDirty(self, "ui", Geom:new{x=0, y=self._top_h, w=self.width,
        h=self._body_h + (self._strip_h or 0) + self._pager_h}, self.dithered)
end

-- Keep the focus cursor on an existing target after the layout changed (a shorter page, a
-- pager that disappeared): KOReader's FocusManager retries stale coordinates and later indexes
-- a missing row on the next key press.
function Shell:_normalizeFocus()
    local sel = self.selected
    if not sel then return end
    local layout = self.layout or {}
    local row = layout[sel.y]
    if row and row[sel.x] then return end
    local y = math.min(math.max(1, sel.y or 1), #layout)
    -- Nearest non-empty row at or above the old position, else below it.
    local found
    for yy = y, 1, -1 do if layout[yy] and #layout[yy] > 0 then found = yy; break end end
    if not found then for yy = y + 1, #layout do if layout[yy] and #layout[yy] > 0 then found = yy; break end end end
    if not found then self.selected = {x = 1, y = 1}; return end
    self.selected = {x = math.min(math.max(1, sel.x or 1), #layout[found]), y = found}
end

-- In-place chrome updates: repaint only the changed widget once it has been painted.
local function dirty_widget(self, widget)
    local d = widget and widget.dimen
    if d and d.x and d.y and d.w and d.h then
        UIManager:setDirty(self, "ui", Geom:new{x=d.x, y=d.y, w=d.w, h=d.h})
    else
        UIManager:setDirty(self, "ui")
    end
end
function Shell:setCaption(text)
    if text == "" then text = nil end
    local had = self.caption_widget ~= nil
    self.caption = text
    if self.closed or not self._viewport then return end
    -- A caption that appears or disappears changes the header height: rebuild.
    if had ~= (text ~= nil) then return self:refresh() end
    if not had then return end
    self.caption_widget:setText(text or "")
    -- A TextWidget keeps no painted position: repaint the header strip (its height is unchanged).
    UIManager:setDirty(self, "ui", Geom:new{x=0, y=0, w=self.width, h=self._top_h})
end
function Shell:setActionText(key, text)
    for _, action in ipairs(self.actions or {}) do if action.key == key then action.text = text end end
    local button = self.action_buttons and self.action_buttons[key]
    if self.closed or not button then return end
    button:setText(text, button.width)
    dirty_widget(self, button)
end
function Shell:setFooter(footer)
    self.footer = footer
    local button = self.footer_button
    if self.closed or not button then return self:refresh() end
    button:setText(footer.text, button.width)
    button:enableDisable(footer.enabled ~= false)
    dirty_widget(self, button)
end

-- KOReader sends input only to the top window. Mirror its configurable menu zones
-- so an unhandled top tap or downward swipe can reach the host menu.
function Shell:_menuZones()
    local zones = {}
    for _, def in ipairs({{"esjleaf_menu", "DTAP_ZONE_MENU"}, {"esjleaf_menu_ext", "DTAP_ZONE_MENU_EXT"}}) do
        local area = G_defaults:readSetting(def[2])
        local screen_zone = {ratio_x=area.x, ratio_y=area.y, ratio_w=area.w, ratio_h=area.h}
        local ext = def[1] == "esjleaf_menu_ext"
        zones[#zones+1] = {id=def[1].."_tap", ges="tap", screen_zone=screen_zone,
            overrides=ext and {"esjleaf_menu_tap"} or nil, handler=function(ges) return self.show_menu(ges) end}
        zones[#zones+1] = {id=def[1].."_swipe", ges="swipe", screen_zone=screen_zone,
            overrides=ext and {"esjleaf_menu_swipe"} or nil, handler=function(ges) return self.show_menu(ges, true) end}
    end
    self:registerTouchZones(zones)
end
-- Full rebuild: for chrome changes (title, actions, chips, navigation).
function Shell:refresh()
    if self.closed then return end
    self:rebuild(); UIManager:setDirty(self, "ui", nil, self.dithered)
end
function Shell:refreshCovers(changed)
    if self.closed or not self.cover_path then return end
    local any = false
    for _,entry in ipairs(self.cover_widgets or {}) do
        if changed[entry.book.book_id] then
            local widget=entry.widget
            if widget:setCoverPath(self.cover_path(entry.book)) then
                any = true
                -- Only the cover rectangle repaints; it dithers when it holds an image.
                UIManager:setDirty(self,"ui",widget.dimen,widget:isLoaded())
            end
        end
    end
    if any then self.dithered = self:_showsImages() end
end
function Shell:onPageChanged() end
function Shell:onNextPage()
    if self.closed then return true end
    if self.page < self:pageCount() then
        self.page = self.page + 1; self:refreshBody(); self:onPageChanged()
    elseif self.on_next then self.on_next(self) end
    return true
end
function Shell:onPrevPage()
    if not self.closed and self.page > 1 then self.page = self.page - 1; self:refreshBody(); self:onPageChanged() end
    return true
end
function Shell:onShellSwipe(_, ges)
    if ges.direction == "west" then return self:onNextPage()
    elseif ges.direction == "east" then return self:onPrevPage() end
    return false
end
function Shell:onShow()
    UIManager:setDirty(self, "ui", nil, self.dithered); self:onPageChanged()
    -- A fullscreen view appeared: a covered cover queue stops (its timers too).
    if Shell.after_show then Shell.after_show(self) end
end
-- ReaderUI is about to open (also a native reload or document switch, after which no ESJLeaf
-- plugin instance receives this broadcast): views left open here hold their cover queue.
function Shell:onShowingReader()
    if Shell.on_showing_reader then Shell.on_showing_reader(self) end
end
-- Also a reconnect that happens while no plugin host exists reaches the open views.
function Shell:onNetworkConnected()
    if Shell.on_network_connected then Shell.on_network_connected(self) end
end
function Shell:paintTo(bb, x, y)
    FocusManager.paintTo(self, bb, x, y)
    -- KOReader paints only uncovered windows: being painted means being visible.
    if Shell.after_paint then Shell.after_paint(self) end
end
-- Repacking can change the page and the visible books: register the cover queue again.
function Shell:onSetDimensions()
    self:refresh()
    if self.queueCovers then self:queueCovers() end
    return true
end
function Shell:onClose() self:close(); return true end
function Shell:close()
    if self.closed then return end
    self.closed = true; UIManager:close(self)
    if self.on_close then self.on_close() end
    -- Whatever window is uncovered now (or replaces this one) takes over the cover queue.
    if Shell.after_close then Shell.after_close(self) end
end
function Shell:onCloseWidget()
    if self._freed then return end
    self._freed = true
    self.closed = true; self.render_generation = (self.render_generation or 0) + 1
    self:free()
    UIManager:setDirty(nil, "ui")
end
return Shell
