-- Sizes for the plugin's own pages, from the screen alone. KOReader's DPI setting is there to resize its menus;
-- these pages are laid out for the real screen, and a changed DPI would shrink the type and add columns.
local Device = require("device")
local Font = require("ui/font")
local Screen = Device.screen

local Scale = {}

-- Screen:scaleBySize as it is without a DPI override.
function Scale.px(n)
    if not Screen.dpi_override then return Screen:scaleBySize(n) end
    return math.ceil(n * (math.min(Screen:getWidth(), Screen:getHeight()) / 600))
end

-- KOReader's widgets scale a font size by the overridden DPI and round up: the size to give them for Scale.px(size).
function Scale.font(size)
    local px = Scale.px(size)
    if px == Screen:scaleBySize(size) then return size end
    return (px - 0.5) / (Screen:scaleBySize(1000000) / 1000000)
end

function Scale.face(name, size, index) return Font:getFace(name, Scale.font(size), index) end

return Scale
