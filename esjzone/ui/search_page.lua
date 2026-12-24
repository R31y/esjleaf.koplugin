-- Search page: the input box is part of the page and the keyboard is up at once. Above the keyboard
-- stay, in this order, books of the saved shelves that match what is typed, the last searches and
-- the tags of the books opened last. Data and callbacks are injected; nothing is requested here.
-- luacheck: globals G_reader_settings
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local InputText = require("ui/widget/inputtext")
local LeftContainer = require("ui/widget/container/leftcontainer")
local OverlapGroup = require("ui/widget/overlapgroup")
local RightContainer = require("ui/widget/container/rightcontainer")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local K = require("esjzone.ui.kit")
local T = require("esjzone.ui.tokens")
local Shell = require("esjzone.ui.shell")

local SearchPage = Shell:extend{name="esjzone_search", title="搜索", back=true, no_pager=true, no_progress_strip=true, text=""}
local MATCHES, LINES = 3, 2
function SearchPage:init()
    self.recent, self.tags = self.recent or {}, self.tags or {}
    self.actions = {{text="确定", key="submit", callback=function() self:submit() end}}
    self.on_text = function()
        if self.closed then return end
        local matches = self:_matches()
        local key = {}
        for i, book in ipairs(matches) do key[i] = tostring(book.book_id) end
        key = table.concat(key, " ")
        if key ~= self._match_key then self:refreshBody() end
    end
    -- Key focus starts in the input box, the row below the page head.
    self.selected = {x = 1, y = 2}
    Shell.init(self)
end
-- Devices with a physical keyboard show the one on screen only when KOReader is told to.
local function on_screen_keyboard()
    return not ((Device:hasKeyboard() or Device:hasScreenKB()) and G_reader_settings:nilOrFalse("virtual_keyboard_enabled"))
end
function SearchPage:currentText() return self.input and self.input:getText() or self.text end
-- The input box belongs to the page head: it survives every update of the body.
function SearchPage:_chips(width)
    local margin = K.px(T.MARGIN)
    local inner = width - 2 * margin
    local shown = self.input and self.input:isKeyboardVisible()
    if self.input then self.text = self:_finishInput() end
    local ready = false
    local border, padding = K.px(1), K.px(8)
    self.input = InputText:new{text=self.text, hint="书名、作者或标签", parent=self, face=Font:getFace("cfont", 18),
        width=inner - 2 * (border + padding), bordersize=border, padding=padding, margin=0,
        -- A rebuild leaves the key focus where it was.
        focused=not self.input or self.input.focused == true,
        enter_callback=function()
            -- KOReader calls this 0.3 s after the key: another window may have opened since.
            if self:_isFront() then self:submit() end
        end,
        edit_callback=function(edited)
            if not ready or not edited or self.closed then return end
            -- E-ink: matches are looked up once typing pauses.
            UIManager:unschedule(self.on_text)
            UIManager:scheduleIn(0.4, self.on_text)
        end}
    ready = true
    local page, show = self, self.input.onShowKeyboard
    -- While the keyboard is up it is the top window; the page below must still receive taps. Without
    -- it the page must not: KOReader would also pass it what a window above leaves unhandled.
    self.input.onShowKeyboard = function(input, ...)
        page.is_always_active = true
        return show(input, ...)
    end
    local keyboard = self.input.keyboard
    local on_close = keyboard.onCloseWidget
    -- However the keyboard goes (Back closes it directly), the page stops listening from below.
    keyboard.onCloseWidget = function(...)
        page.is_always_active = false
        return on_close(...)
    end
    local set_layout = keyboard.setKeyboardLayout
    -- Another layout drops the input method with its candidates still in the box; KOReader's input
    -- methods finish a composition when the box loses the focus.
    keyboard.setKeyboardLayout = function(...)
        local input = page.input
        local focused = input.focused
        input:unfocus()
        if focused then input:focus() end
        return set_layout(...)
    end
    -- The box takes key presses only while it has the key focus.
    function self.input.onFocus(input) input:focus(); return true end
    function self.input.onUnfocus(input) input:unfocus(); return true end
    if shown then self.input:onShowKeyboard() end
    self.layout[#self.layout+1] = {self.input}
    return FrameContainer:new{padding=0, padding_left=margin, padding_top=K.px(2), padding_bottom=K.px(T.SPACE.s), margin=0,
        bordersize=0, self.input}
end
function SearchPage:_headRule() return nil end
-- When the focused target is gone the focus falls back to the box, which must then take the keys.
function SearchPage:_normalizeFocus()
    Shell._normalizeFocus(self)
    local row = self.layout[self.selected.y]
    if self.input and row and row[self.selected.x] == self.input and not self.input.focused then
        self.input:focus()
        UIManager:setDirty(self, "ui", self.input.dimen)
    end
end
function SearchPage:showKeyboard()
    if not self.closed and on_screen_keyboard() then self.input:onShowKeyboard() end
end
function SearchPage:hideKeyboard()
    if self.input then self:_finishInput() end
    self.is_always_active = false
end
-- Closes the keyboard with the windows its keys opened (layout choice) and returns the text. Closing
-- first matters: an input method keeps its candidates in the box until then.
function SearchPage:_finishInput()
    local keyboard = self.input.keyboard
    for i = #UIManager._window_stack, 1, -1 do
        local widget = UIManager._window_stack[i].widget
        local key = widget.parent_key or widget.parent
        if type(key) == "table" and key.keyboard == keyboard then UIManager:close(widget) end
    end
    self.input:onCloseKeyboard()
    return self.input:getText()
end
-- Whether nothing but the keyboard and toasts lies above the page.
function SearchPage:_isFront()
    if self.closed then return false end
    for i = #UIManager._window_stack, 1, -1 do
        local widget = UIManager._window_stack[i].widget
        if widget == self then return true end
        if not widget.toast and widget ~= self.input.keyboard then return false end
    end
    return false
end
function SearchPage:onKeyboardHeightChanged() self:refreshBody() end
function SearchPage:onCloseDialog() self:close() end
-- Every way out of the page goes through here, so no keyboard and no active flag stays behind.
function SearchPage:_leave(callback, ...)
    if self.closed then return end
    self:hideKeyboard()
    if callback then callback(...) end
end
-- Without `text`: what the box holds.
function SearchPage:submit(text)
    if self.closed then return end
    if not text then
        local shown = self.input:isKeyboardVisible()
        text = self:_finishInput()
        if shown and text:match("^%s*$") then return self:showKeyboard() end
    end
    text = text:match("^%s*(.-)%s*$")
    if text == "" then return end
    self:_leave(self.on_submit, text)
end
function SearchPage:close()
    UIManager:unschedule(self.on_text)
    if not self.closed then self:hideKeyboard() end
    Shell.close(self)
end
function SearchPage:setRecent(list)
    self.recent = list or {}
    self:refreshBody()
end
-- Saved shelf books whose title or author holds the typed text.
function SearchPage:_matches()
    local out = {}
    local text = self:currentText():match("^%s*(.-)%s*$"):lower()
    if text == "" then return out end
    -- An unfinished composition shows its candidates in brackets. The reader may have typed brackets
    -- too, so the text counts both as it stands and without them.
    local composed = text:gsub("%[[^%]\1-\127]+%]", "")
    if composed == "" then composed = text end
    local function holds(value)
        value = (value or ""):lower()
        return value:find(text, 1, true) or value:find(composed, 1, true)
    end
    for _, book in ipairs(self.books or {}) do
        if #out >= MATCHES then break end
        if holds(book.title) or holds(book.author) then
            out[#out+1] = book
        end
    end
    return out
end
function SearchPage:_heading(width, title, link, callback)
    local h = K.px(38)
    local row = OverlapGroup:new{dimen=Geom:new{w=width, h=h}, allow_mirroring=false,
        LeftContainer:new{dimen=Geom:new{w=width, h=h}, K.text(title, {size=13, color=K.MUTED})}}
    if not link then return row end
    local label = K.text(link, {size=13, color=K.MUTED})
    local tap = K.tap(RightContainer:new{dimen=Geom:new{w=label:getSize().w + K.px(28), h=h}, label}, callback)
    tap.action_key = "clear-history"
    row[2] = RightContainer:new{dimen=Geom:new{w=width, h=h}, tap}
    return row, tap
end
function SearchPage:_chip(label, width, callback, hold)
    local h, border, pad = K.px(38), K.hairline(), K.px(12)
    local text = K.text(label, {size=15, width=width - 2 * (pad + border)})
    return K.tap(FrameContainer:new{padding=0, padding_left=pad, padding_right=pad, margin=0, bordersize=border, color=K.EDGE,
        CenterContainer:new{dimen=Geom:new{w=text:getSize().w, h=h - 2 * border}, text}}, callback, hold)
end
-- Lines of chips, at most `lines` and only as many as fit in `room`; returns the group and its rows.
function SearchPage:_chipLines(labels, width, room, lines, key, hold)
    local gap, group, rows = K.px(T.SPACE.s), VerticalGroup:new{align="left"}, {}
    local line, used, focus = HorizontalGroup:new{align="center"}, 0, {}
    local height = 0
    local function flush()
        if #focus == 0 then return true end
        local h = line:getSize().h + gap
        if height + h > room or #rows >= lines then line:free(); return false end
        group[#group+1] = line; group[#group+1] = K.vspace(gap)
        height, rows[#rows+1] = height + h, focus
        line, used, focus = HorizontalGroup:new{align="center"}, 0, {}
        return true
    end
    local complete = true
    for _, label in ipairs(labels) do
        local chip = self:_chip(label, width, function() self:submit(label) end,
            hold and function() if not self.closed then hold(label) end end)
        chip.action_key = key .. ":" .. label
        local w = chip:getSize().w
        if used > 0 and used + gap + w > width and not flush() then chip:free(); complete = false; break end
        if used > 0 then line[#line+1] = K.hspace(gap); used = used + gap end
        line[#line+1] = chip; focus[#focus+1] = chip; used = used + w
    end
    if complete then flush() end
    return group, rows, height
end
function SearchPage:_bookRow(book, width)
    local h, cover_h = K.px(56), K.px(48)
    local cover = K.cover{path=self.cover_of and self.cover_of(book), book_id=book.book_id, title=book.title, author=book.author,
        category=book.category, width=math.floor(cover_h / 1.5), height=cover_h}
    self.cover_widgets[#self.cover_widgets+1] = {book=book, widget=cover}
    local text_w = width - cover:getSize().w - K.px(T.SPACE.m)
    local texts = VerticalGroup:new{align="left", K.text(book.title or "未命名作品", {size=15, bold=true, width=text_w})}
    local line = self.describe and self.describe(book)[1]
    if line then texts[2] = K.text(line.text, {size=12, color=K.MUTED, width=text_w}) end
    local row = OverlapGroup:new{dimen=Geom:new{w=width, h=h}, allow_mirroring=false,
        LeftContainer:new{dimen=Geom:new{w=width, h=h}, HorizontalGroup:new{align="center", cover, K.hspace(K.px(T.SPACE.m)), texts}}}
    local cell = K.tap(row, function() self:_leave(self.on_book, book) end)
    cell.book = book
    return cell
end
function SearchPage:renderBody(width, height)
    local margin = K.px(T.MARGIN)
    local inner = width - 2 * margin
    -- The part below the keyboard's upper edge stays empty, whether the keyboard is up or not.
    if on_screen_keyboard() then height = math.max(0, height - self.input:getKeyboardDimen().h) end
    self.cover_widgets, self.match_cells = {}, {}
    local column, used = VerticalGroup:new{align="left"}, 0
    local key = {}
    local matches = self:_matches()
    for i, book in ipairs(matches) do key[i] = tostring(book.book_id) end
    self._match_key = table.concat(key, " ")
    local function add(head, head_tap, body, rows, body_h)
        if #rows == 0 then head:free(); body:free(); return end
        column[#column+1] = head; column[#column+1] = body
        used = used + head:getSize().h + body_h
        if head_tap then self.layout[#self.layout+1] = {head_tap} end
        for _, row in ipairs(rows) do self.layout[#self.layout+1] = row end
    end
    if #matches > 0 then
        local head = self:_heading(inner, "书架里的书")
        local room = height - head:getSize().h
        local group, rows, h = VerticalGroup:new{align="left"}, {}, 0
        for _, book in ipairs(matches) do
            local cell = self:_bookRow(book, inner)
            if h + cell:getSize().h > room then cell:free(); break end
            h = h + cell:getSize().h
            group[#group+1] = cell; rows[#rows+1] = {cell}
            self.match_cells[#self.match_cells+1] = cell
        end
        -- Covers of cells that did not fit are gone with them.
        for i = #self.cover_widgets, #rows + 1, -1 do self.cover_widgets[i] = nil end
        add(head, nil, group, rows, h)
    end
    if #self.recent > 0 then
        local head, tap = self:_heading(inner, "最近搜过（长按可删除）", "清空", function() self:_leave(self.on_clear) end)
        local group, rows, h = self:_chipLines(self.recent, inner, height - used - head:getSize().h, LINES, "history",
            function(label) self:_leave(self.on_remove, label) end)
        add(head, tap, group, rows, h)
    end
    if #self.tags > 0 then
        local head = self:_heading(inner, "看过的书里常见的标签")
        local group, rows, h = self:_chipLines(self.tags, inner, height - used - head:getSize().h, LINES, "tag")
        add(head, nil, group, rows, h)
    end
    return FrameContainer:new{padding=0, padding_left=margin, margin=0, bordersize=0, column}
end
return SearchPage
