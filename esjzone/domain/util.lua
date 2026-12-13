local M = {}
function M.digest(value)
    -- Adler-32 is an identity checksum, never an authentication primitive.
    local a, b = 1, 0
    for i = 1, #value do a = (a + value:byte(i)) % 65521; b = (b + a) % 65521 end
    return string.format("%08x", b * 65536 + a)
end
function M.copy(value)
    if type(value) ~= "table" then return value end
    local result = {}
    for k, v in pairs(value) do result[k] = M.copy(v) end
    return result
end
function M.escape(value)
    return (tostring(value or ""):gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;")
        :gsub('"', "&quot;"):gsub("'", "&apos;"))
end
function M.safeKey(value)
    return type(value) == "string" and #value > 0 and #value <= 240
        and not value:find("[^%w_/%-]") and not value:find("//", 1, true)
        and value:sub(1,1) ~= "/" and value:sub(-1) ~= "/"
end
-- E-ink fonts have no emoji glyphs: drop the emoji/symbol blocks U+1F000-U+1FAFF, planes 4-16
-- and the invisible emoji joiners/selectors. Every other character is kept, including the rest of
-- plane 1 (Kana Supplement) and planes 2-3 (CJK Extension B-H); malformed bytes are left as is.
function M.stripUnsupportedGlyphs(text)
    if type(text) ~= "string" then return "" end
    text = text:gsub("\240\159[\128-\171][\128-\191]", "")
    text = text:gsub("[\241-\244][\128-\191][\128-\191][\128-\191]", "")
    text = text:gsub("\239\184[\142\143]", ""):gsub("\226\128\141", ""):gsub("\226\131\163", "")
    return text
end
return M
