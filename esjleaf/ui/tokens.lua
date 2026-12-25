-- Design tokens for the e-ink UI: one place for type sizes, spacing, touch targets and the
-- responsive grid. Sizes are logical (ui/scale.lua scales them per screen).
local T = {}

-- Type scale (UX_SPEC §1.2).
T.FONT = {
    meta = 13,      -- secondary metadata
    small = 14,     -- captions, page labels, trailing values
    body = 17,      -- list rows, buttons
    section = 20,   -- block headings
    title = 24,     -- screen titles
    hero = 28,      -- detail book title
}

-- Spacing steps and page margins.
T.SPACE = {xs = 4, s = 8, m = 12, l = 16, xl = 24}
T.MARGIN = 18

-- Touch targets: minimum 44, recommended 48; primary and bottom bars 52.
T.HIT_MIN = 44
T.HIT = 48
-- Header icon (search, refresh, close) inside a T.HIT target.
T.ICON = 24
T.HIT_PRIMARY = 52

-- The density of the screen itself, whatever KOReader's DPI setting says.
function T.dpi(screen)
    local dpi
    if screen.dpi_override then dpi = screen.device and screen.device.display_dpi
    else dpi = screen.getDPI and screen:getDPI() end
    return dpi and dpi > 0 and dpi or 160
end

-- Physical screen width in inches (portrait or landscape as currently shown).
function T.widthInches(screen)
    return screen:getWidth() / T.dpi(screen)
end

-- Grid columns by physical width: 6" small and 7" Paperwhite portrait get 3, Paperwhite
-- landscape 4, Scribe portrait 5, Scribe landscape 6 (UX_SPEC §1.3).
function T.gridColumns(screen)
    local inches = T.widthInches(screen)
    if inches < 5.0 then return 3 end
    if inches < 6.4 then return 4 end
    if inches < 8.0 then return 5 end
    return 6
end

-- Book cards (cover left, text right) per row: 2 on every portrait screen, 3 on Paperwhite
-- landscape, 4 on Scribe landscape.
function T.cardColumns(screen)
    local inches = T.widthInches(screen)
    if inches < 5.0 or screen:getWidth() < screen:getHeight() then return 2 end
    if inches < 7.0 then return 3 end
    return 4
end

return T
