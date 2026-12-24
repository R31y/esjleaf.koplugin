return function(t)
    local Util = require("esjleaf.domain.util")

    t.test("Unsupported glyphs are dropped while CJK Extension B-H characters are kept", function()
        t.eq(Util.stripUnsupportedGlyphs("笑\240\159\152\128了"), "笑了") -- U+1F600
        t.eq(Util.stripUnsupportedGlyphs("\240\159\145\141\240\159\143\187好"), "好") -- thumbs up + skin tone
        t.eq(Util.stripUnsupportedGlyphs("心\226\157\164\239\184\143"), "心\226\157\164") -- U+2764 kept, FE0F dropped
        t.eq(Util.stripUnsupportedGlyphs("a\226\128\141b"), "ab") -- ZWJ
        t.eq(Util.stripUnsupportedGlyphs("1\226\131\163"), "1") -- keycap
        t.eq(Util.stripUnsupportedGlyphs("\240\160\128\139\240\170\156\128"), "\240\160\128\139\240\170\156\128") -- U+2000B, U+2A700
        t.eq(Util.stripUnsupportedGlyphs("\240\176\128\128"), "\240\176\128\128") -- U+30000 (Extension G)
        t.eq(Util.stripUnsupportedGlyphs("x\243\160\128\129y\244\143\191\191"), "xy") -- tag, plane 16
        t.eq(Util.stripUnsupportedGlyphs("\240\155\128\128"), "\240\155\128\128") -- U+1B000 Kana Supplement
        t.eq(Util.stripUnsupportedGlyphs("\240\159\172\128"), "\240\159\172\128") -- U+1FB00 legacy computing
        t.eq(Util.stripUnsupportedGlyphs("a\240\159\152"), "a\240\159\152") -- truncated sequence untouched
        t.eq(Util.stripUnsupportedGlyphs(nil), "")
    end)
end
