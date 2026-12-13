-- Plain typographic cover for books without a cover image, in one of three user-selectable styles:
--   page     书名页: title centred on light paper, a short rule, the author below.
--   vertical 竖排:   title set vertically from the right, the author in small type to its left.
--   corner   左下对齐: category at the top left, title and author at the bottom left under a bar.
-- Type sizes follow the cover width (not the screen DPI), so shelf, discovery and detail covers keep
-- the same proportions. Every pixel stays inside [x, x + w) x [y, y + h); nothing is dithered.
local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local Widget = require("ui/widget/widget")

local Screen = Device.screen

local TitleJacket = Widget:extend{
    width = 120,
    height = 180,
    style = "page",
}
TitleJacket.STYLES = {"page", "vertical", "corner"}
local KNOWN = {page = true, vertical = true, corner = true}
local PAPER = {
    page = {Blitbuffer.COLOR_WHITE, Blitbuffer.COLOR_GRAY_E, Blitbuffer.COLOR_GRAY_D},
    vertical = {Blitbuffer.COLOR_WHITE, Blitbuffer.COLOR_GRAY_E},
    corner = {Blitbuffer.COLOR_WHITE, Blitbuffer.COLOR_GRAY_E},
}
local INK = Blitbuffer.COLOR_BLACK
local MUTED = Blitbuffer.COLOR_DARK_GRAY
local RULE = Blitbuffer.COLOR_GRAY_9

-- Exact within Lua's 53-bit double integers (largest intermediate < 3e11).
local function hash_seed(str)
    local h = 5381
    for i = 1, #str do h = (h * 131 + str:byte(i)) % 1000000007 end
    return h
end

local function clean(v)
    if type(v) ~= "string" then return nil end
    local s = v:gsub("[%c]+", " "):match("^%s*(.-)%s*$")
    return s ~= "" and s or nil
end

local function chars(s)
    local out = {}
    for c in s:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
        if not c:match("^%s$") then out[#out + 1] = c end
    end
    return out
end

-- Font:getFace scales its size by the screen (and rounds); passing px / scale makes `px` the size in
-- cover pixels on every device, so a 60 px cover never gets 20 px type on a high-scale Scribe.
local function face(px)
    local scale = Screen:scaleBySize(1000) / 1000
    return Font:getFace("cfont", math.max(1, px / scale))
end

local function textbox(text, size_px, width, max_h, align, bold, bg)
    local f = face(size_px)
    local line_px = math.floor((1 + 0.2) * f.size + 0.5)
    if width < size_px or max_h < line_px then return nil end
    return TextBoxWidget:new{text = text, face = f, width = width, height = max_h, height_adjust = true,
        height_overflow_show_ellipsis = true, alignment = align or "left", bold = bold, fgcolor = INK,
        bgcolor = bg, line_height = 0.2}
end

local function single(text, size_px, max_w, color)
    if max_w < size_px then return nil end
    return TextWidget:new{text = text, face = face(size_px), fgcolor = color, max_width = max_w}
end

local function clamp(v, lo, hi) return math.max(lo, math.min(hi, v)) end

function TitleJacket:init()
    local w = math.max(1, math.floor(self.width or 120))
    local h = math.max(1, math.floor(self.height or 180))
    self.dimen = Geom:new{w = w, h = h}
    if not KNOWN[self.style] then self.style = "page" end
    local key = clean(self.book_id and tostring(self.book_id) or nil) or clean(self.title) or "esj"
    local papers = PAPER[self.style]
    self.bg = papers[hash_seed(key) % #papers + 1]
    self.title_text = clean(self.title) or "未命名作品"
    self.author_text = clean(self.author)
    self.category_text = clean(self.category)
    self._parts = {}
    -- Below this the cover is a plain sheet: legible type would not fit.
    if w < 40 or h < 56 then return end
    self["_build_" .. self.style](self, w, h)
    for i, part in ipairs(self._parts) do self[i] = part.widget end
end

function TitleJacket:_add(widget, x, y)
    if widget then self._parts[#self._parts + 1] = {widget = widget, x = x, y = y} end
    return widget
end

function TitleJacket:_build_page(w, h)
    local pad = math.max(4, math.floor(w * 0.09))
    local inner = w - 2 * pad
    local title_px = clamp(math.floor(w * 0.114), 9, 44)
    local author_px = clamp(math.floor(w * 0.064), 8, 24)
    local rule_w, rule_h, gap = math.max(8, math.floor(w * 0.13)), math.max(1, math.floor(w / 110)), math.floor(w * 0.07)
    local author = self.author_text and single(self.author_text, author_px, inner, MUTED)
    -- The title comes first: without room for one line, drop the author, then the rule, and last
    -- the space kept clear of the 「更新」 badge.
    local title, tail, first
    for _, try in ipairs({{true, true, true}, {false, true, true}, {false, false, true}, {false, false, false}}) do
        local with_author, with_rule, clear_badge = try[1] and author, try[2], try[3]
        tail = (with_rule and (rule_h + gap) or 0) + (with_author and (gap + author:getSize().h) or 0)
        first = clear_badge and self:_top(pad) or pad
        title = textbox(self.title_text, title_px, inner, math.min(4 * title_px * 1.25, h - first - pad - tail),
            "center", true, self.bg)
        if title then
            if not with_author and author then author:free(); author = nil end
            if not with_rule then rule_h = 0 end
            break
        end
    end
    if not title then
        if author then author:free() end
        return
    end
    local th = title:getSize().h
    local top = math.max(first, math.floor(h * 0.42 - th / 2))
    top = math.min(top, h - pad - th - tail)
    self:_add(title, pad, top)
    if rule_h > 0 then
        self._rule = {x = math.floor((w - rule_w) / 2), y = top + th + gap, w = rule_w, h = rule_h, color = INK}
    end
    if author then self:_add(author, math.floor((w - author:getSize().w) / 2), top + th + gap + rule_h + gap) end
end

function TitleJacket:_build_vertical(w, h)
    local pad = math.max(4, math.floor(w * 0.12))
    local top = self:_top(pad)
    local size = clamp(math.floor(w * 0.109), 9, 44)
    -- Measured in the weight it is drawn in: bold CJK from a fallback font is wider.
    local probe = TextWidget:new{text = "国", face = face(size), bold = true}
    local cell_w, cell_h = probe:getSize().w, math.floor(probe:getSize().h * 1.02)
    probe:free()
    local col_gap = math.floor(cell_w * 0.3)
    local per = math.floor((h - top - pad) / cell_h)
    if per < 2 or cell_w * 2 > w - 2 * pad then return self:_build_page(w, h) end
    local list = chars(self.title_text)
    local cols = math.min(2, math.ceil(#list / per))
    if #list > cols * per then list[cols * per] = "…"; for i = #list, cols * per + 1, -1 do list[i] = nil end end
    local right = w - pad
    for i, c in ipairs(list) do
        local col, row = math.floor((i - 1) / per), (i - 1) % per
        local g = TextWidget:new{text = c, face = face(size), bold = true, fgcolor = INK}
        -- A glyph wider than the column (Latin, punctuation) stays centred on it and is clamped to the cover.
        local gw = math.min(g:getSize().w, w)
        local cx = right - col * (cell_w + col_gap) - math.floor(cell_w / 2)
        self:_add(g, clamp(cx - math.floor(gw / 2), 0, w - gw), top + row * cell_h)
    end
    local left_edge = right - cols * cell_w - (cols - 1) * col_gap
    if self.author_text then
        local apx = clamp(math.floor(w * 0.059), 8, 22)
        local aprobe = TextWidget:new{text = "国", face = face(apx)}
        local acell_w, acell_h = aprobe:getSize().w, aprobe:getSize().h
        aprobe:free()
        local ax = left_edge - col_gap - math.floor(cell_w * 0.35) - acell_w
        local rule_x = ax + acell_w + math.floor((left_edge - ax - acell_w) / 2)
        local achars = chars(self.author_text)
        local fits = math.min(#achars, math.floor((h - top - pad - cell_h) / acell_h))
        if ax >= pad and fits >= 1 then
            for i = 1, fits do
                local g = TextWidget:new{text = achars[i], face = face(apx), fgcolor = MUTED}
                local gw = math.min(g:getSize().w, w)
                self:_add(g, clamp(ax + math.floor((acell_w - gw) / 2), 0, w - gw), top + math.floor(cell_h * 0.3) + (i - 1) * acell_h)
            end
            self._rule = {x = rule_x, y = top + math.floor(cell_h * 0.15), w = 1,
                h = math.min(h - top - pad, fits * acell_h + cell_h), color = RULE}
        end
    end
end

function TitleJacket:_build_corner(w, h)
    local pad = math.max(4, math.floor(w * 0.082))
    local inner = w - 2 * pad
    local small_px = clamp(math.floor(w * 0.059), 8, 22)
    local title_px = clamp(math.floor(w * 0.1), 9, 40)
    local bar_h, bar_gap = math.max(2, math.floor(w / 55)), math.floor(w * 0.06)
    local cat = self.category_text and single(self.category_text, small_px, inner, MUTED)
    local author = self.author_text and single(self.author_text, small_px, inner, MUTED)
    local line_px = math.floor((1 + 0.2) * face(title_px).size + 0.5)
    local clear_badge = true
    local function room()
        local top = (clear_badge and self:_top(pad) or pad) + (cat and (cat:getSize().h + math.floor(w * 0.05)) or 0)
        local bottom = h - pad - (author and (author:getSize().h + math.floor(w * 0.03)) or 0)
        return top, bottom, bottom - top - bar_h - bar_gap
    end
    -- The title comes first: without room for one line, drop the category, then the author.
    local _, bottom, avail = room()
    if avail < line_px and cat then cat:free(); cat = nil; _, bottom, avail = room() end
    if avail < line_px and author then author:free(); author = nil; _, bottom, avail = room() end
    if avail < line_px then clear_badge = false; _, bottom, avail = room() end
    local title = textbox(self.title_text, title_px, inner, math.min(4 * title_px * 1.25, avail), "left", true, self.bg)
    if not title then
        if cat then cat:free() end
        if author then author:free() end
        return
    end
    if cat then self:_add(cat, pad, clear_badge and self:_top(pad) or pad) end
    if author then self:_add(author, pad, h - pad - author:getSize().h) end
    local th = title:getSize().h
    self:_add(title, pad, bottom - th)
    self._rule = {x = pad, y = bottom - th - bar_gap - bar_h, w = math.max(8, math.floor(w * 0.14)), h = bar_h, color = INK}
end

-- First usable row: below the 「更新」 badge when the cover carries one.
function TitleJacket:_top(pad)
    local inset = tonumber(self.top_inset) or 0
    return inset > 0 and math.max(pad, inset + math.floor(pad / 2)) or pad
end

function TitleJacket:getSize()
    return self.dimen
end

function TitleJacket:free()
    for i, part in ipairs(self._parts or {}) do
        part.widget:free()
        self[i] = nil
    end
    self._parts = {}
end

function TitleJacket:paintTo(bb, x, y)
    local w, h = self.dimen.w, self.dimen.h
    bb:paintRect(x, y, w, h, self.bg)
    local r = self._rule
    if r then
        local rx, ry = math.max(0, r.x), math.max(0, r.y)
        local rw, rh = math.min(w, r.x + r.w) - rx, math.min(h, r.y + r.h) - ry
        if rw > 0 and rh > 0 then bb:paintRect(x + rx, y + ry, rw, rh, r.color) end
    end
    for _, part in ipairs(self._parts) do
        local s = part.widget:getSize()
        -- A part that would cross the edge is left out rather than painted outside the cover.
        if part.x >= 0 and part.y >= 0 and part.x + s.w <= w and part.y + s.h <= h then
            part.widget:paintTo(bb, x + part.x, y + part.y)
        end
    end
end

return TitleJacket
