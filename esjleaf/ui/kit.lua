-- Shared e-ink primitives: monochrome hierarchy by weight, size and whitespace.
local Blitbuffer = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalSpan = require("ui/widget/horizontalspan")
local ImageWidget = require("ui/widget/imagewidget")
local InputContainer = require("ui/widget/container/inputcontainer")
local LineWidget = require("ui/widget/linewidget")
local OverlapGroup = require("ui/widget/overlapgroup")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local T = require("esjleaf.ui.tokens")
local Screen = Device.screen

local K = {
    BLACK=Blitbuffer.COLOR_BLACK, WHITE=Blitbuffer.COLOR_WHITE, MUTED=Blitbuffer.COLOR_GRAY_6,
    RULE=Blitbuffer.COLOR_GRAY_B, PAPER=Blitbuffer.COLOR_GRAY_E, EDGE=Blitbuffer.COLOR_GRAY_5,
}
function K.px(n) return Screen:scaleBySize(n) end
function K.face(size, title) return Font:getFace(title and "tfont" or "cfont", size) end

function K.text(value, o)
    o = o or {}
    return TextWidget:new{text=value or "", face=K.face(o.size or 16, o.title), bold=o.bold,
        max_width=o.width, fgcolor=o.color or K.BLACK}
end
-- Wrapped text bounded to a number of lines; truncation ends with an ellipsis.
function K.box(value, o)
    local face = K.face(o.size or 16, o.title)
    return TextBoxWidget:new{text=value or "", face=face, bold=o.bold, width=o.width,
        alignment=o.align or "left", fgcolor=o.color or K.BLACK, bgcolor=o.bg,
        height=o.lines and math.ceil(face.size * 1.35) * o.lines or nil,
        height_adjust=not o.fixed, height_overflow_show_ellipsis=true}
end
-- Two thirds of a logical pixel: a line that separates without drawing attention.
function K.hairline() return math.max(1, math.floor(K.px(1) * 2 / 3 + 0.5)) end
function K.rule(width, o)
    o = o or {}
    return LineWidget:new{dimen=Geom:new{w=width, h=o.h or K.hairline()}, background=o.color or K.RULE}
end
-- Thin progress line: a hairline track with a solid part. setRatio() changes it in place.
function K.gauge(width, ratio)
    local h, track_h = K.px(3), K.hairline()
    local track = K.rule(width, {h=track_h})
    track.overlap_offset = {0, math.floor((h - track_h) / 2)}
    local bar = K.rule(0, {h=h, color=K.BLACK})
    local group = OverlapGroup:new{dimen=Geom:new{w=width, h=h}, allow_mirroring=false, track, bar}
    function group:setRatio(value)
        self.ratio = math.max(0, math.min(1, tonumber(value) or 0))
        bar.dimen.w = math.floor(width * self.ratio)
    end
    group:setRatio(ratio)
    return group
end
-- 94289 -> "9.4万".
function K.count(n)
    n = tonumber(n)
    if not n then return nil end
    if n >= 10000 then return (string.format("%.1f万", n / 10000):gsub("%.0万", "万")) end
    return tostring(n)
end
function K.vspace(h) return VerticalSpan:new{width=math.max(0, h)} end
function K.hspace(w) return HorizontalSpan:new{width=math.max(0, w)} end

-- A tappable region; focus inverts it so keyboard/page-key devices stay usable. Cards that
-- show a cover image use an outline instead (UX_SPEC §1.2: focus never inverts a cover); the
-- outline's width is always reserved, so focusing does not change the layout.
local Tap = InputContainer:extend{}
function Tap:init()
    local border = self.focus_border and K.px(2) or 0
    self.frame = FrameContainer:new{padding=0, margin=0, bordersize=border, color=K.WHITE, self.child}
    self[1] = self.frame
    self.dimen = Geom:new{w=self.frame:getSize().w, h=self.frame:getSize().h}
    self.ges_events = {TapItem={GestureRange:new{ges="tap", range=function() return self.dimen end}},
        HoldItem={GestureRange:new{ges="hold", range=function() return self.dimen end}}}
end
function Tap:onTapItem() if self.callback then self.callback() end; return true end
function Tap:onHoldItem() (self.hold_callback or self.callback or function() end)(); return true end
function Tap:onFocus()
    if self.focus_border then self.frame.color = K.BLACK else self.frame.invert = true end
    return true
end
function Tap:onUnfocus()
    if self.focus_border then self.frame.color = K.WHITE else self.frame.invert = false end
    return true
end
K.Tap = Tap
function K.tap(child, callback, hold, o)
    return Tap:new{child=child, callback=callback, hold_callback=hold, focus_border=o and o.focus_border}
end
K.FOCUS_BORDER = function() return K.px(2) end

-- Text tab: the active one is bold with a bar on the line below. The label starts at the left edge,
-- so the first tab lines up with the page margin; the space after it belongs to the target.
function K.tab(label, active, callback)
    local text = K.text(label, {size=16, bold=active, color=active and K.BLACK or K.MUTED})
    local w, bar = text:getSize().w, K.px(3)
    return K.tap(FrameContainer:new{padding=0, padding_right=K.px(26), margin=0, bordersize=0,
        VerticalGroup:new{align="left",
            CenterContainer:new{dimen=Geom:new{w=w, h=K.px(T.HIT_MIN) - bar}, text},
            K.rule(w, {h=bar, color=active and K.BLACK or K.WHITE})}}, callback)
end
-- Square checkbox: an inverted box with a check mark when selected.
function K.checkbox(checked, size)
    local side = K.px(size or 22)
    return FrameContainer:new{width=side, height=side, padding=0, margin=0, bordersize=K.px(2),
        color=K.BLACK, background=checked and K.BLACK or K.WHITE,
        CenterContainer:new{dimen=Geom:new{w=side - 2 * K.px(2), h=side - 2 * K.px(2)},
            K.text(checked=="partial" and "−" or checked and "\u{2713}" or "", {size=size and size - 6 or 16, bold=true, color=K.WHITE})}}
end
-- The one solid action per screen: black background, white bold label (KOReader's Button keeps
-- a black label on any background, so the colours are re-applied after every init/enable/disable).
local Button
local function style_primary(button)
    local frame = button.frame or button[1]
    if frame then frame.background = button.enabled and K.BLACK or K.PAPER; frame.color = button.enabled and K.BLACK or K.RULE end
    if button.label_widget then button.label_widget.fgcolor = button.enabled and K.WHITE or K.MUTED end
end
function K.primaryButton(o)
    Button = Button or require("ui/widget/button")
    local button = Button:new{text=o.text, width=o.width, height=o.height or K.px(52), radius=o.radius or 0,
        bordersize=K.px(2), margin=0, padding=0, background=K.BLACK, text_font_size=o.size or 18,
        -- One line with an ellipsis: Button's own fallback for long labels is a text box that is
        -- already drawn in black, which the colours set below cannot reach.
        avoid_text_truncation=false, text_font_bold=true, enabled=o.enabled ~= false, show_parent=o.show_parent, callback=o.callback}
    button.init = function(self) Button.init(self); style_primary(self) end
    button.enable = function(self) Button.enable(self); style_primary(self) end
    button.disable = function(self) Button.disable(self); style_primary(self) end
    style_primary(button)
    return button
end
K.stylePrimary = style_primary

-- Stored covers are shown through display tokens ("esjcover:<key>"); the loader returns a fresh
-- BB8 that the ImageWidget owns and frees. Without an image, a typographic jacket is drawn.
local cover_loader
function K.setCoverLoader(fn) cover_loader = fn end
-- Style of the typographic cover drawn for books without an image (「我的 → 封面」).
local jacket_style = "page"
function K.setJacketStyle(style) jacket_style = style or "page" end
function K.jacketStyle() return jacket_style end
local function valid_image(token, w, h)
    if type(token) ~= "string" or token == "" or not cover_loader then return nil end
    local ok, bb = pcall(cover_loader, token)
    if not ok or not bb then return nil end
    -- Fill the frame and trim the overhang; an image that would lose more than a fifth (square or
    -- landscape covers) is shown whole instead.
    local bw, bh = bb:getWidth(), bb:getHeight()
    local fill = math.max((w + 0.5) / bw, (h + 0.5) / bh)
    local kept = math.min(w / (bw * fill), h / (bh * fill))
    return ImageWidget:new{image=bb, image_disposable=true, width=w, height=h,
        scale_factor=kept >= 0.8 and fill or 0, alpha=false}
end
-- Flat book cover inside a hairline. Without an image, a typographic cover.
local function cover_widget(o)
    local inner_w, inner_h = o.width - 2, o.height - 2
    local content = valid_image(o.path, inner_w, inner_h)
    o.loaded = content ~= nil
    if not content then
        content = require("esjleaf.ui.title_jacket"):new{
            width = inner_w, height = inner_h, style = jacket_style,
            book_id = o.book_id, title = o.title, author = o.author, category = o.category,
        }
    end
    return FrameContainer:new{width=o.width, height=o.height, padding=0, margin=0, bordersize=1,
        color=K.EDGE, background=K.PAPER,
        CenterContainer:new{dimen=Geom:new{w=inner_w, h=inner_h}, content}}
end
-- Keep a fixed-size cover slot so an arriving image cannot rebuild its row,
-- replace tap targets or alter focus. Each slot owns and frees its own image.
function K.cover(o)
    local slot=FrameContainer:new{width=o.width,height=o.height,padding=0,margin=0,bordersize=0,cover_widget(o)}
    slot.cover_path=o.path
    -- An unchanged token is reloaded only while its slot still shows the typographic jacket
    -- (e.g. the stored cover was unreadable and has since been fetched again).
    function slot:isLoaded() return o.loaded == true end
    function slot:setCoverPath(path)
        if self.cover_path==path and (o.loaded or not path) then return false end
        local previous=self[1]
        o.path=path
        self[1]=cover_widget(o)
        self.cover_path=path
        previous:free()
        return true
    end
    return slot
end
return K
