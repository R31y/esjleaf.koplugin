-- Full-screen page frame: header, filter chips, paginated body, pager, bottom
-- navigation. Subclasses implement renderBody(width, height) and pageCount().
-- Rendering never performs network work.
-- luacheck: globals G_defaults
local Button = require("ui/widget/button")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local FocusManager = require("ui/widget/focusmanager")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local LeftContainer = require("ui/widget/container/leftcontainer")
local OverlapGroup = require("ui/widget/overlapgroup")
local RightContainer = require("ui/widget/container/rightcontainer")
local TopContainer = require("ui/widget/container/topcontainer")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local K = require("esjzone.ui.kit")
local Screen = Device.screen

local Shell = FocusManager:extend{covers_fullscreen=true, dithered=true, name="esjzone_shell", page=1}
function Shell:init()
    self.page = self.page or 1
    self.closed = false
    self:rebuild()
end
function Shell:pageCount() return 1 end
function Shell:renderBody() return K.vspace(0) end

function Shell:_button(label, width, height, callback, o)
    o = o or {}
    return Button:new{text=label, width=width, height=height, bordersize=0, radius=0, margin=0, padding=0,
        text_font_size=o.size or 16, text_font_bold=o.bold or false, enabled=o.enabled ~= false,
        show_parent=self, callback=function() if not self.closed and callback then callback() end end}
end
function Shell:_header(width)
    local margin = K.px(18)
    local inner = width - 2 * margin
    local actions = HorizontalGroup:new{}
    local focus = {}
    for _, action in ipairs(self.actions or {}) do
        local size = action.size or 16
        local label_w = K.text(action.text, {size=size}):getSize().w
        local button = self:_button(action.text, math.max(K.px(56), label_w + K.px(20)), K.px(40), action.callback, {size=size})
        button.action_key = action.key
        actions[#actions+1] = button; focus[#focus+1] = button
    end
    local back
    if self.back then
        back = self:_button("‹", K.px(36), K.px(40), function() self:close() end, {size=26})
        table.insert(focus, 1, back)
    end
    local title_width = inner - actions:getSize().w - (back and back:getSize().w or 0)
    local titles = VerticalGroup:new{align="left",
        K.text(self.title or "ESJReader", {size=24, bold=true, title=true, width=title_width})}
    if self.caption and self.caption ~= "" then
        titles[#titles+1] = K.text(self.caption, {size=13, color=K.MUTED, width=title_width})
    end
    local left = HorizontalGroup:new{align="center"}
    if back then left[#left+1] = back end
    left[#left+1] = titles
    -- A single chip row sits beside the title instead of on its own line.
    if self.inline_chips and self.chip_rows and self.chip_rows[1] then
        left[#left+1] = K.hspace(K.px(14))
        for n, item in ipairs(self.chip_rows[1]) do
            if n > 1 then left[#left+1] = K.hspace(K.px(6)) end
            local chip = K.chip(item.text, item.active, item.callback and function()
                if not self.closed then item.callback() end end, 14)
            left[#left+1] = chip; focus[#focus+1] = chip
        end
    end
    left:resetLayout()
    local height = math.max(K.px(52), titles:getSize().h + K.px(10))
    if #focus > 0 then self.layout[#self.layout+1] = focus end
    return FrameContainer:new{padding=0, padding_left=margin, padding_right=margin, margin=0, bordersize=0,
        OverlapGroup:new{dimen=Geom:new{w=inner, h=height}, allow_mirroring=false,
            LeftContainer:new{dimen=Geom:new{w=inner, h=height}, left},
            RightContainer:new{dimen=Geom:new{w=inner, h=height}, actions}}}
end
-- Chips flow into as many lines as needed.
function Shell:_chips(width)
    local margin, gap = K.px(18), K.px(6)
    if self.inline_chips then return nil end
    local group = VerticalGroup:new{align="left"}
    for _, row in ipairs(self.chip_rows or {}) do
        local line, used, focus = HorizontalGroup:new{}, 0, {}
        local function flush()
            if #line > 0 then
                if self.chip_action and #group == 0 then
                    local action = K.chip(self.chip_action.text, false, function()
                        if not self.closed then self.chip_action.callback() end end, 14)
                    focus[#focus+1] = action
                    local inner = width - 2 * margin
                    local h = math.max(line:getSize().h, action:getSize().h)
                    line = OverlapGroup:new{dimen=Geom:new{w=inner, h=h}, allow_mirroring=false,
                        LeftContainer:new{dimen=Geom:new{w=inner, h=h}, line},
                        RightContainer:new{dimen=Geom:new{w=inner, h=h}, action}}
                end
                group[#group+1] = line; group[#group+1] = K.vspace(gap)
                self.layout[#self.layout+1] = focus
            end
            line, used, focus = HorizontalGroup:new{}, 0, {}
        end
        for _, item in ipairs(row) do
            local chip = K.chip(item.text, item.active, item.callback and function()
                if not self.closed then item.callback() end end, 14)
            local w = chip:getSize().w
            if used > 0 and used + w > width - 2 * margin then flush() end
            if used > 0 then line[#line+1] = K.hspace(gap); used = used + gap end
            line[#line+1] = chip; focus[#focus+1] = chip; used = used + w
        end
        flush()
    end
    if #group == 0 then return nil end
    return FrameContainer:new{padding=0, padding_left=margin, padding_top=K.px(2), margin=0, bordersize=0, group}
end
function Shell:_pager(width)
    local pages = self:pageCount()
    if pages <= 1 and not self.on_next then return nil end
    local h, side = K.px(34), K.px(90)
    self.prev_button = self:_button("‹ 上一页", side, h, function() self:onPrevPage() end,
        {size=14, enabled=self.page > 1})
    self.next_button = self:_button("下一页 ›", side, h, function() self:onNextPage() end,
        {size=14, enabled=self.page < pages or self.on_next ~= nil})
    local total = self.total_books and math.max(pages, math.ceil(self.total_books / (self.page_size or 1)))
    local label = self.page .. " / " .. (total or (pages .. (self.on_next and "+" or "")))
    self.layout[#self.layout+1] = {self.prev_button, self.next_button}
    return HorizontalGroup:new{align="center", self.prev_button,
        CenterContainer:new{dimen=Geom:new{w=width - 2 * side, h=h}, K.text(label, {size=13, color=K.MUTED})},
        self.next_button}
end
function Shell:_nav(width)
    local items = self.nav and self.nav.items
    if not items or #items == 0 then return nil end
    local row, focus = HorizontalGroup:new{}, {}
    local h = K.px(52)
    for n, item in ipairs(items) do
        local w = n == #items and width - math.floor(width / #items) * (#items - 1) or math.floor(width / #items)
        local active = item.key == self.nav.active
        local button = self:_button(item.text, w, h - K.px(3), function()
            if not active then item.callback() end end, {size=17, bold=active})
        focus[#focus+1] = button
        row[#row+1] = VerticalGroup:new{align="center",
            K.rule(w, {color=active and K.BLACK or K.WHITE, h=K.px(3)}), button}
    end
    self.nav_buttons = focus
    return VerticalGroup:new{align="left", K.rule(width, {color=K.BLACK}), row}
end
-- Full-width primary action pinned where the navigation would be.
function Shell:_footer(width)
    local footer = self.footer
    if not footer then return nil end
    local margin = K.px(18)
    local button = Button:new{text=footer.text, width=width - 2 * margin - 2 * K.px(2), height=K.px(42), radius=K.px(21),
        bordersize=K.px(2), text_font_size=18, text_font_bold=true, enabled=footer.enabled ~= false,
        show_parent=self, callback=function() if not self.closed then footer.callback() end end}
    self.footer_button = button
    self.nav_buttons = {button}
    return VerticalGroup:new{align="center", K.rule(width),
        CenterContainer:new{dimen=Geom:new{w=width, h=button:getSize().h + K.px(16)}, button}}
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
    top[#top+1] = K.rule(width)
    local nav = self:_nav(width) or self:_footer(width)
    local pager_height = self.no_pager and 0 or K.px(34)
    local body_height = math.max(K.px(120), height - top:getSize().h - (nav and nav:getSize().h or 0) - pager_height)
    local body = self:renderBody(width, body_height)
    self.page = math.max(1, math.min(self.page, self:pageCount()))
    local page = VerticalGroup:new{align="left", top,
        TopContainer:new{dimen=Geom:new{w=width, h=body_height}, body},
        not self.no_pager and self:_pager(width) or K.vspace(pager_height)}
    if nav then
        page[#page+1] = K.vspace(height - page:getSize().h - nav:getSize().h)
        page[#page+1] = nav
        self.layout[#self.layout+1] = self.nav_buttons
        page:resetLayout()
    end
    self[1] = FrameContainer:new{width=width, height=height, padding=0, margin=0, bordersize=0,
        background=K.WHITE, page}
    self.ges_events = {ShellSwipe={GestureRange:new{ges="swipe", range=self.dimen}}}
    if self.show_menu then self:_menuZones() end
    self.key_events.Close = {{Device.input.group.Back}}
    self.key_events.NextPage = {{Device.input.group.PgFwd}}
    self.key_events.PrevPage = {{Device.input.group.PgBack}}
    if previous then previous:free() end
    self:refocusWidget()
end
-- KOReader sends input only to the top window. Mirror its configurable menu zones
-- so an unhandled top tap or downward swipe can reach the host menu.
function Shell:_menuZones()
    local zones = {}
    for _, def in ipairs({{"esjzone_menu", "DTAP_ZONE_MENU"}, {"esjzone_menu_ext", "DTAP_ZONE_MENU_EXT"}}) do
        local area = G_defaults:readSetting(def[2])
        local screen_zone = {ratio_x=area.x, ratio_y=area.y, ratio_w=area.w, ratio_h=area.h}
        local ext = def[1] == "esjzone_menu_ext"
        zones[#zones+1] = {id=def[1].."_tap", ges="tap", screen_zone=screen_zone,
            overrides=ext and {"esjzone_menu_tap"} or nil, handler=function(ges) return self.show_menu(ges) end}
        zones[#zones+1] = {id=def[1].."_swipe", ges="swipe", screen_zone=screen_zone,
            overrides=ext and {"esjzone_menu_swipe"} or nil, handler=function(ges) return self.show_menu(ges, true) end}
    end
    self:registerTouchZones(zones)
end
function Shell:refresh()
    if self.closed then return end
    self:rebuild(); UIManager:setDirty(self, "ui")
end
function Shell:refreshCovers(changed)
    if self.closed or not self.cover_path then return end
    for _,entry in ipairs(self.cover_widgets or {}) do
        if changed[entry.book.book_id] then
            local widget=entry.widget
            if widget:setCoverPath(self.cover_path(entry.book)) then
                UIManager:setDirty(self,"ui",widget.dimen)
            end
        end
    end
end
function Shell:onPageChanged() end
function Shell:onNextPage()
    if self.closed then return true end
    if self.page < self:pageCount() then
        self.page = self.page + 1; self:refresh(); self:onPageChanged()
    elseif self.on_next then self.on_next(self) end
    return true
end
function Shell:onPrevPage()
    if not self.closed and self.page > 1 then self.page = self.page - 1; self:refresh(); self:onPageChanged() end
    return true
end
function Shell:onShellSwipe(_, ges)
    if ges.direction == "west" then return self:onNextPage()
    elseif ges.direction == "east" then return self:onPrevPage() end
    return false
end
function Shell:onShow()
    UIManager:setDirty(self, "ui"); self:onPageChanged()
    -- A fullscreen view appeared: a covered cover queue stops (its timers too).
    if Shell.after_show then Shell.after_show(self) end
end
-- ReaderUI is about to open (also a native reload or document switch, after which no ESJReader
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
