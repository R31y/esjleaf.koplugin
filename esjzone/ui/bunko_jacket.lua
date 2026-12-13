-- Japanese bunkobon-inspired typographic book jacket for coverless books on monochrome e-ink.
-- Deterministic per book (book_id or title): 4 monochrome palettes (素纸 / 石纸 / 炭墨 / 腰封)
-- x 6 geometric ex-libris motifs + spine crease + square seal initial + optional subtle footer
-- metadata (category / author / № catalog tail). Draws directly onto the screen Blitbuffer
-- with zero offscreen bitmaps and zero dithered refreshes (loaded stays false), and strictly
-- confines every drawn pixel inside [x, x + w) x [y, y + h).
local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local TextWidget = require("ui/widget/textwidget")
local Widget = require("ui/widget/widget")

local Screen = Device.screen
local function px(n) return Screen:scaleBySize(n) end

local PALETTES = {
    -- 1. 素纸 (Iwanami paper white)
    {
        name = "paper",
        bg = Blitbuffer.COLOR_WHITE,
        spine = Blitbuffer.COLOR_GRAY_E,
        spine_line = Blitbuffer.COLOR_GRAY_9,
        spine_hi = Blitbuffer.COLOR_GRAY_D,
        ink = Blitbuffer.COLOR_BLACK,
        accent = Blitbuffer.COLOR_GRAY_9,
        meta = Blitbuffer.COLOR_DARK_GRAY,
        frame = false,
        obi = false,
    },
    -- 2. 石纸 (Chikuma warm stone)
    {
        name = "stone",
        bg = Blitbuffer.COLOR_GRAY_E,
        spine = Blitbuffer.COLOR_GRAY_D,
        spine_line = Blitbuffer.COLOR_GRAY_7,
        spine_hi = Blitbuffer.COLOR_WHITE,
        ink = Blitbuffer.COLOR_BLACK,
        accent = Blitbuffer.COLOR_GRAY_7,
        meta = Blitbuffer.COLOR_DARK_GRAY,
        frame = true,
        obi = false,
    },
    -- 3. 炭墨 (Shincho charcoal)
    {
        name = "charcoal",
        bg = Blitbuffer.COLOR_GRAY_3,
        spine = Blitbuffer.COLOR_GRAY_2,
        spine_line = Blitbuffer.COLOR_GRAY_6,
        spine_hi = Blitbuffer.COLOR_GRAY_5,
        ink = Blitbuffer.COLOR_WHITE,
        accent = Blitbuffer.COLOR_GRAY_B,
        meta = Blitbuffer.COLOR_GRAY_D,
        frame = true,
        obi = false,
    },
    -- 4. 腰封 (Paper top + deep charcoal obi band)
    {
        name = "obi",
        bg = Blitbuffer.COLOR_WHITE,
        spine = Blitbuffer.COLOR_GRAY_E,
        spine_line = Blitbuffer.COLOR_GRAY_9,
        spine_hi = Blitbuffer.COLOR_GRAY_D,
        ink = Blitbuffer.COLOR_BLACK,
        accent = Blitbuffer.COLOR_GRAY_9,
        obi_bg = Blitbuffer.COLOR_GRAY_2,
        obi_spine = Blitbuffer.COLOR_GRAY_1,
        obi_ink = Blitbuffer.COLOR_WHITE,
        obi_accent = Blitbuffer.COLOR_GRAY_9,
        meta = Blitbuffer.COLOR_WHITE,
        frame = false,
        obi = true,
    },
}

-- Exact within Lua's 53-bit double integer precision (max intermediate < 3e11 << 9e15).
local function hash_seed(str)
    local h = 5381
    str = tostring(str or "")
    for i = 1, #str do
        h = (h * 131 + str:byte(i)) % 1000000007
    end
    return h
end

local function first_char(title)
    local clean = (tostring(title or "")):gsub("^[%s\r\n]+", "")
    return clean:match("^[%z\1-\127\194-\244][\128-\191]*") or ""
end

local function clean_single_line(v)
    if type(v) ~= "string" then return nil end
    local s = v:gsub("[\r\n]+", " "):match("^%s*(.-)%s*$")
    return s ~= "" and s or nil
end

local function build_meta(o)
    local cat = clean_single_line(o.category)
    local author = clean_single_line(o.author)
    if cat and author then return cat .. " · " .. author end
    if author then return author end
    if cat then return cat end
    local id = o.book_id and tostring(o.book_id):match("^%d+$")
    if id then
        local tail = #id > 4 and id:sub(-4) or id
        return "№ " .. tail
    end
    return nil
end

-- Clip every painted rectangle to the jacket's allowed interior [x0, x1) x [y0, y1).
local function clipped_rect(bb, rx, ry, rw, rh, color, x0, y0, x1, y1)
    if rw <= 0 or rh <= 0 then return end
    local ax = math.max(x0, rx)
    local ay = math.max(y0, ry)
    local bx = math.min(x1, rx + rw)
    local by = math.min(y1, ry + rh)
    if bx > ax and by > ay then
        bb:paintRect(ax, ay, bx - ax, by - ay, color)
    end
end

local BunkoJacket = Widget:extend{
    width = 120,
    height = 180,
}

function BunkoJacket:init()
    -- Never expand past the supplied cover slot dimensions.
    local w, h = math.max(1, math.floor(self.width or 120)), math.max(1, math.floor(self.height or 180))
    self.dimen = Geom:new{w = w, h = h}
    local key = clean_single_line(self.book_id and tostring(self.book_id) or nil)
        or clean_single_line(self.title) or "esj"
    local seed = hash_seed(key)
    self.palette_index = (seed % #PALETTES) + 1
    self.motif_index = (math.floor(seed / #PALETTES) % 6) + 1
    self.palette = PALETTES[self.palette_index]

    local lw = math.max(1, math.min(math.floor(px(1)), math.max(1, math.floor(math.min(w, h) / 16))))
    self._lw = lw
    self._spine_w = w >= 44 and math.min(math.floor(w * 0.14), math.max(4, px(6), math.floor(w * 0.095))) or 0
    local body_w = math.max(1, w - self._spine_w)
    self._body_w = body_w
    -- Only enable the obi band when there is room for both the band and a usable upper field.
    self._obi_h = (self.palette.obi and h >= math.max(48, px(64))) and math.floor(h * 0.30) or 0

    local short_side = math.min(body_w, h - self._obi_h)
    self._frame_pad = 0
    if self.palette.frame and self.motif_index ~= 5 and short_side >= 24 then
        self._frame_pad = math.max(4, math.floor(short_side * 0.06))
    end

    local compact = self.small or h < px(135) or body_w < px(64)
    -- Keep a gap between the seal and the surrounding motif as shelf rows shrink.
    local field = short_side - 2 * self._frame_pad
    local init_size = field < px(75) and 10 or field < px(100) and 13 or field < px(125) and 16
        or field < px(150) and 19 or 22
    if compact then init_size = math.min(15, init_size) end
    self._seal_pad = math.min(px(5), math.floor(field * 0.03))
    local initial = first_char(self.title)
    self.initial_widget = TextWidget:new{
        text = initial,
        face = Font:getFace("tfont", init_size),
        bold = true,
        fgcolor = self.palette.ink,
        max_width = math.max(1, body_w - math.min(px(16), math.floor(body_w * 0.25))),
    }
    -- Expose child widgets via numeric slots so tree-walking tests can inspect TextWidgets.
    self[1] = self.initial_widget

    if not compact then
        local meta = build_meta(self)
        if meta then
            local margin = math.max(px(7), self._frame_pad + lw + px(3))
            self.meta_widget = TextWidget:new{
                text = meta,
                face = Font:getFace("cfont", 10),
                fgcolor = self.palette.meta,
                max_width = math.max(1, body_w - 2 * margin),
            }
            self[2] = self.meta_widget
        end
    end
end

function BunkoJacket:getSize()
    return self.dimen
end

function BunkoJacket:free()
    if self.initial_widget then self.initial_widget:free(); self.initial_widget = nil end
    if self.meta_widget then self.meta_widget:free(); self.meta_widget = nil end
    self[1], self[2] = nil, nil
end

function BunkoJacket:_paintMotif(bb, cx, cy, r, bx, by, bw, bh, clip_x0, clip_y0, clip_x1, clip_y1)
    local p = self.palette
    local lw = self._lw
    local m = self.motif_index
    local function rect(rx, ry, rw, rh, col)
        clipped_rect(bb, rx, ry, rw, rh, col, clip_x0, clip_y0, clip_x1, clip_y1)
    end
    local function circle_fits(ccx, ccy, rad)
        return rad >= 4 and (ccx - rad - lw) >= clip_x0 and (ccx + rad + lw) < clip_x1
            and (ccy - rad - lw) >= clip_y0 and (ccy + rad + lw) < clip_y1
    end
    if r < 10 then return end
    if m == 1 then
        -- Concentric sun / moon rings with vertical axis ticks.
        if circle_fits(cx, cy, r) then bb:paintCircle(cx, cy, r, p.ink, lw) end
        local r2 = math.max(4, math.floor(r * 0.78))
        if circle_fits(cx, cy, r2) then bb:paintCircle(cx, cy, r2, p.accent, lw) end
        local tick = math.max(2, math.floor(r * 0.24))
        rect(cx - math.floor(lw / 2), cy - r - tick, lw, tick, p.accent)
        rect(cx - math.floor(lw / 2), cy + r + 1, lw, tick, p.accent)
    elseif m == 2 then
        -- Double-lined classical bookplate frame with corner squares.
        local side = math.min(math.floor(r * 1.75), clip_x1 - clip_x0 - 2, clip_y1 - clip_y0 - 2)
        if side < 12 then return end
        local fx, fy = cx - math.floor(side / 2), cy - math.floor(side / 2)
        bb:paintBorder(fx, fy, side, side, lw, p.ink)
        local inset = math.max(3, math.floor(r * 0.16))
        if side > inset * 2 + 6 then
            bb:paintBorder(fx + inset, fy + inset, side - 2 * inset, side - 2 * inset, lw, p.accent)
        end
        local dot = math.max(2, lw * 2)
        rect(fx, fy, dot, dot, p.ink)
        rect(fx + side - dot, fy, dot, dot, p.ink)
        rect(fx, fy + side - dot, dot, dot, p.ink)
        rect(fx + side - dot, fy + side - dot, dot, dot, p.ink)
    elseif m == 3 then
        -- Classical arch (semicircle over framed pillars), bounded strictly inside clip rect.
        local max_aw = math.max(0, (clip_x1 - clip_x0) - 4 * lw - 4)
        local aw = math.min(math.floor(r * 1.6), max_aw)
        local ar = math.floor(aw / 2)
        local ah = math.min(math.floor(r * 1.1), math.max(0, clip_y1 - cy - lw - 2))
        local arch_y = cy - math.floor(r * 0.12)
        if ar < 6 or ah < 6 or not circle_fits(cx, arch_y, ar) then return end
        local ax = cx - ar
        bb:paintCircle(cx, arch_y, ar, p.ink, lw)
        rect(ax - lw, arch_y, aw + 2 * lw, ar + lw + 2, p.bg)
        rect(ax, arch_y, lw, ah, p.ink)
        rect(ax + aw - lw, arch_y, lw, ah, p.ink)
        rect(ax - math.max(2, lw * 2), arch_y + ah, aw + math.max(4, lw * 4), lw, p.ink)
        local in_r = ar - math.max(3, lw * 3)
        if circle_fits(cx, arch_y, in_r) then
            bb:paintCircle(cx, arch_y, in_r, p.accent, lw)
            rect(cx - in_r - lw, arch_y, in_r * 2 + 2 * lw, in_r + lw + 2, p.bg)
        end
    elseif m == 4 then
        -- Stepped architectural horizontal ribs above and below the seal.
        local gap = math.max(3, math.floor(r * 0.22))
        local half_s = math.floor(r * 0.58)
        for i = 0, 2 do
            local rw = math.floor(r * (1.7 - i * 0.32))
            local rx = cx - math.floor(rw / 2)
            local color = i == 0 and p.ink or p.accent
            rect(rx, cy - half_s - (i + 1) * gap, rw, lw, color)
            rect(rx, cy + half_s + (i + 1) * gap, rw, lw, color)
        end
    elseif m == 5 then
        -- Inner hairline border + bold L-corner brackets around the main field.
        local pad = math.max(4, math.floor(math.min(bw, bh) * 0.08))
        local fx, fy, fw, fh = bx + pad, by + pad, bw - 2 * pad, bh - 2 * pad
        if fw > 16 and fh > 16 and fx >= clip_x0 and fy >= clip_y0 and fx + fw <= clip_x1 and fy + fh <= clip_y1 then
            bb:paintBorder(fx, fy, fw, fh, lw, p.accent)
            local arm = math.max(6, math.floor(math.min(fw, fh) * 0.16))
            local thick = math.max(2, lw * 2)
            rect(fx, fy, arm, thick, p.ink); rect(fx, fy, thick, arm, p.ink)
            rect(fx + fw - arm, fy, arm, thick, p.ink); rect(fx + fw - thick, fy, thick, arm, p.ink)
            rect(fx, fy + fh - thick, arm, thick, p.ink); rect(fx, fy + fh - arm, thick, arm, p.ink)
            rect(fx + fw - arm, fy + fh - thick, arm, thick, p.ink)
            rect(fx + fw - thick, fy + fh - arm, thick, arm, p.ink)
        end
    else
        -- Star-compass circle with extended cardinal crosshairs and end dots, clamped inside clip rect.
        local dot = math.max(2, lw * 2)
        local max_ext = math.min(cx - clip_x0 - dot - 1, clip_x1 - cx - dot - 1,
            cy - clip_y0 - dot - 1, clip_y1 - cy - dot - 1)
        local ext = math.min(math.floor(r * 1.28), max_ext)
        if ext < 8 then return end
        local cr = math.min(r, math.floor(ext * 0.78))
        if circle_fits(cx, cy, cr) then bb:paintCircle(cx, cy, cr, p.accent, lw) end
        rect(cx - ext, cy - math.floor(lw / 2), ext * 2, lw, p.ink)
        rect(cx - math.floor(lw / 2), cy - ext, lw, ext * 2, p.ink)
        rect(cx - ext - dot, cy - math.floor(dot / 2), dot, dot, p.ink)
        rect(cx + ext, cy - math.floor(dot / 2), dot, dot, p.ink)
        rect(cx - math.floor(dot / 2), cy - ext - dot, dot, dot, p.ink)
        rect(cx - math.floor(dot / 2), cy + ext, dot, dot, p.ink)
    end
end

function BunkoJacket:paintTo(bb, x, y)
    local w, h = self.dimen.w, self.dimen.h
    local x1, y1 = x + w, y + h
    local p = self.palette
    local lw = self._lw
    local spine_w = self._spine_w
    local obi_h = self._obi_h

    -- 1. Base cover field + left spine band.
    bb:paintRect(x, y, w, h, p.bg)
    if spine_w > 0 then
        clipped_rect(bb, x, y, spine_w, h, p.spine, x, y, x1, y1)
    end

    -- 2. Optional lower obi wraparound band (palette 4, only when tall enough).
    local upper_h = h - obi_h
    if p.obi and obi_h > 0 then
        local oy = y + upper_h
        clipped_rect(bb, x, oy, w, obi_h, p.obi_bg, x, y, x1, y1)
        if spine_w > 0 then clipped_rect(bb, x, oy, spine_w, obi_h, p.obi_spine, x, y, x1, y1) end
        clipped_rect(bb, x, oy, w, lw, p.obi_accent, x, y, x1, y1)
        local rule_w = math.floor(self._body_w * 0.36)
        local rx = x + spine_w + math.floor((self._body_w - rule_w) / 2)
        clipped_rect(bb, rx, oy + math.max(3, math.floor(obi_h * 0.24)), rule_w, lw, p.obi_accent, x, y, x1, y1)
    end

    -- 3. Spine binding crease line (continuous across obi).
    if spine_w > 0 then
        clipped_rect(bb, x + spine_w - lw, y, lw, h, p.spine_line, x, y, x1, y1)
        if spine_w + 2 * lw < w then
            clipped_rect(bb, x + spine_w + lw, y, lw, upper_h, p.spine_hi, x, y, x1, y1)
        end
    end

    -- 4. Subtle inset frame for stone / charcoal palettes (motifs 1-4, 6; motif 5 draws its own).
    local bx = x + spine_w
    local bw = self._body_w
    local frame_pad = self._frame_pad
    if frame_pad > 0 then
        bb:paintBorder(bx + frame_pad, y + frame_pad, bw - 2 * frame_pad, upper_h - 2 * frame_pad, lw, p.accent)
    end

    -- 5. Deterministic geometric motif in upper-center of the cover field.
    local foot_band = (not p.obi and self.meta_widget) and (px(26) + frame_pad) or 0
    local field_h = math.max(1, p.obi and upper_h or (h - foot_band))
    local clip_x0 = bx + frame_pad + (frame_pad > 0 and lw or 1)
    local clip_x1 = bx + bw - frame_pad - (frame_pad > 0 and lw or 1)
    local clip_y0 = y + frame_pad + (frame_pad > 0 and lw or 1)
    local clip_y1 = y + field_h - (frame_pad > 0 and (frame_pad + lw) or 1)
    local cx = bx + math.floor(bw / 2)
    local cy = y + math.floor(field_h * (p.obi and 0.50 or 0.46))
    if clip_x1 - clip_x0 >= 24 and clip_y1 - clip_y0 >= 24 then
        local avail_r = math.min(cx - clip_x0 - lw - 2, clip_x1 - cx - lw - 2,
            cy - clip_y0 - lw - 2, clip_y1 - cy - lw - 2)
        local r = math.min(avail_r, math.floor(math.min((bw - 2 * frame_pad) * 0.34, (field_h - 2 * frame_pad) * 0.31)))
        self:_paintMotif(bb, cx, cy, r, bx, y, bw, field_h, clip_x0, clip_y0, clip_x1, clip_y1)
    end

    -- 6. Square ex-libris seal clearing the motif behind the initial (strictly clamped inside jacket).
    if self.initial_widget then
        local sz = self.initial_widget:getSize()
        local max_side = math.min(bw - 2, field_h - 2)
        if max_side >= sz.w and max_side >= sz.h and max_side >= 8 then
            local pad = math.max(1, math.min(self._seal_pad, math.floor((max_side - math.max(sz.w, sz.h)) / 2)))
            local side = math.min(max_side, math.max(sz.w, sz.h) + 2 * pad)
            local sx = math.max(bx, math.min(bx + bw - side, cx - math.floor(side / 2)))
            local sy = math.max(y, math.min(y + field_h - side, cy - math.floor(side / 2)))
            clipped_rect(bb, sx, sy, side, side, p.bg, x, y, x1, y1)
            if side >= lw * 2 + 4 then bb:paintBorder(sx, sy, side, side, lw, p.ink) end
            local tx = math.max(bx, math.min(bx + bw - sz.w, sx + math.floor((side - sz.w) / 2)))
            local ty = math.max(y, math.min(y + field_h - sz.h, sy + math.floor((side - sz.h) / 2)))
            self.initial_widget:paintTo(bb, tx, ty)
        elseif sz.w <= bw and sz.h <= field_h then
            -- Tiny constrained slot: paint the initial directly centered without a seal frame.
            self.initial_widget:paintTo(bb, bx + math.floor((bw - sz.w) / 2), y + math.floor((field_h - sz.h) / 2))
        end
    end

    -- 7. Subtle footer metadata (inside obi band for palette 4, or cleanly inside frame_pad at bottom).
    if self.meta_widget then
        local msz = self.meta_widget:getSize()
        if msz.w <= bw and msz.h <= h then
            local mx = math.max(bx, math.min(bx + bw - msz.w, bx + math.floor((bw - msz.w) / 2)))
            local my
            if p.obi and obi_h > 0 then
                my = math.max(y + upper_h + lw, math.min(y1 - msz.h, y + upper_h + math.floor((obi_h - msz.h) * 0.62)))
            else
                local foot_bottom = y + h - frame_pad - px(5)
                my = math.max(y, math.min(y1 - msz.h, foot_bottom - msz.h))
                local rw = math.floor(bw * 0.26)
                clipped_rect(bb, cx - math.floor(rw / 2), my - px(5), rw, lw, p.accent, x, y, x1, y1)
            end
            self.meta_widget:paintTo(bb, mx, my)
        end
    elseif not p.obi and h >= px(120) and bw >= 24 then
        local rw = math.floor(bw * 0.24)
        clipped_rect(bb, cx - math.floor(rw / 2), y + h - frame_pad - px(14), rw, lw, p.accent, x, y, x1, y1)
    end
end

return BunkoJacket
