-- Page track for long lists: a line with a tick where each volume starts and a handle at the
-- current page. Tapping or dragging picks a page; the page is built once, when the finger lifts.
local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local UIManager = require("ui/uimanager")
local K = require("esjzone.ui.kit")
local T = require("esjzone.ui.tokens")
local Screen = Device.screen

local Scrubber = InputContainer:extend{page=1, pages=1}
function Scrubber:init()
    self.dimen = Geom:new{w=self.width, h=self.height}
    self.pad = K.px(T.SPACE.m)
    self.shown = self.page
    self[1] = K.text(self.label(self.page), {size=12, color=K.BLACK, width=self.width})
    -- A drag may leave the strip, so every handler receives the whole screen and checks where
    -- the gesture began.
    local everywhere = function() return Geom:new{x=0, y=0, w=Screen:getWidth(), h=Screen:getHeight()} end
    self.ges_events = {}
    for name, ges in pairs({ScrubTouch="touch", ScrubTap="tap", ScrubPan="pan", ScrubPanRelease="pan_release", ScrubSwipe="swipe",
            ScrubMultiswipe="multiswipe", ScrubHold="hold", ScrubHoldPan="hold_pan", ScrubHoldRelease="hold_release"}) do
        self.ges_events[name] = {GestureRange:new{ges=ges, range=everywhere}}
    end
end
function Scrubber:update(page, pages, marks)
    self.page, self.pages, self.marks, self.shown, self.dragging = page, pages, marks, page, nil
    self[1]:setText(self.label(page))
end
function Scrubber:_track() return self.pad, self.width - 2 * self.pad end
function Scrubber:_offset(page)
    local x, w = self:_track()
    return x + (self.pages > 1 and math.floor(w * (page - 1) / (self.pages - 1)) or 0)
end
function Scrubber:pageAt(screen_x)
    local x, w = self:_track()
    local ratio = math.max(0, math.min(1, (screen_x - self.dimen.x - x) / w))
    return 1 + math.floor(ratio * (self.pages - 1) + 0.5)
end
function Scrubber:_hit(pos)
    return self._painted == true and pos ~= nil and pos.x >= self.dimen.x and pos.x < self.dimen.x + self.width
        and pos.y >= self.dimen.y and pos.y < self.dimen.y + self.height
end
function Scrubber:_preview(screen_x)
    local page = self:pageAt(screen_x)
    if page == self.shown then return end
    self.shown = page
    self[1]:setText(self.label(page))
    UIManager:setDirty(self.show_parent, "fast", self.dimen)
end
function Scrubber:_commit(screen_x)
    self.dragging = nil
    local page = self:pageAt(screen_x)
    if self.on_select(page) then return true end
    self.shown = self.page
    self[1]:setText(self.label(self.page))
    UIManager:setDirty(self.show_parent, "ui", self.dimen)
    return true
end
-- The end of a drag can be lost (sleep, a window opening above): every new contact, and sleep
-- itself, ends an unfinished one without changing the page.
function Scrubber:_abort()
    if not self.dragging then return end
    self.dragging, self.shown = nil, self.page
    self[1]:setText(self.label(self.page))
    UIManager:setDirty(self.show_parent, "ui", self.dimen)
end
function Scrubber:onScrubTouch() self:_abort(); return false end
function Scrubber:onSuspend() self:_abort() end
function Scrubber:onScrubTap(_, ges)
    if not self:_hit(ges.pos) then return false end
    return self:_commit(ges.pos.x)
end
function Scrubber:onScrubPan(_, ges)
    if not self:_hit(ges.start_pos) then self:_abort(); return false end
    self.dragging = true
    self:_preview(ges.pos.x)
    return true
end
function Scrubber:onScrubPanRelease(_, ges)
    if not self.dragging then return false end
    return self:_commit(ges.pos.x)
end
-- KOReader reports a quick drag as a swipe positioned at its start.
function Scrubber:onScrubSwipe(_, ges)
    if not self:_hit(ges.pos) then self:_abort(); return false end
    return self:_commit((ges.end_pos or ges.pos).x)
end
Scrubber.onScrubMultiswipe = Scrubber.onScrubSwipe
function Scrubber:onScrubHold(_, ges)
    if not self:_hit(ges.pos) then return false end
    self.dragging = true
    self:_preview(ges.pos.x)
    return true
end
function Scrubber:onScrubHoldPan(_, ges)
    if not self.dragging then return false end
    self:_preview(ges.pos.x)
    return true
end
Scrubber.onScrubHoldRelease = Scrubber.onScrubPanRelease
function Scrubber:paintTo(bb, x, y)
    self.dimen.x, self.dimen.y, self._painted = x, y, true
    local label = self[1]
    label:paintTo(bb, x + math.floor((self.width - label:getSize().w) / 2), y + K.px(2))
    local line = y + math.floor(self.height * 0.72)
    local track_x, track_w = self:_track()
    local hair = K.hairline()
    bb:paintRect(x + track_x, line, track_w, hair, Blitbuffer.COLOR_GRAY_9)
    local tick = K.px(9)
    for _, page in ipairs(self.marks or {}) do
        bb:paintRect(x + self:_offset(page), line - math.floor(tick / 2), hair, tick, K.MUTED)
    end
    local handle_w, handle_h = K.px(13), K.px(12)
    bb:paintRect(x + self:_offset(self.shown) - math.floor(handle_w / 2), line - math.floor(handle_h / 2),
        handle_w, handle_h, K.BLACK)
end
return Scrubber
