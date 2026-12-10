local Hash = require("esjzone.infra.hash")
local Zlib = require("esjzone.infra.zlib_stream")
local JsonFast = require("esjzone.infra.json_fast")
local Codec = require("esjzone.infra.codec")
local Epub = require("esjzone.infra.epub")

return function(t)
    t.test("Hash.sha256 matches NIST vectors and pure-Lua fallback byte-for-byte", function()
        local vectors = {
            {"", "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"},
            {"abc", "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"},
            {"https://www.esjzone.cc\nuser@example.com", Hash.sha256Lua("https://www.esjzone.cc\nuser@example.com")},
            {string.rep("中文轻小说测试", 1024), Hash.sha256Lua(string.rep("中文轻小说测试", 1024))},
        }
        for _, v in ipairs(vectors) do
            t.eq(Hash.sha256(v[1]), v[2])
            t.eq(Hash.sha256Lua(v[1]), v[2])
        end
        local xh = Hash.xxh3("cache-key-1")
        t.eq(#xh, 16)
        t.ok(xh:match("^%x+$"))
    end)

    t.test("Zlib.crc32 matches pure-Lua CRC32 and Epub.digest across chunks", function()
        local samples = {"", "123456789", "hello world", string.rep("ESJ-EPUB-CRC32", 5000)}
        for _, s in ipairs(samples) do
            t.eq(Zlib.crc32(0, s), Zlib.crc32Lua(0, s))
        end
        t.eq(string.format("%08x", Zlib.crc32(0, "123456789")), "cbf43926")
        local c = Zlib.crc32(0, "1234")
        c = Zlib.crc32(c, "56789")
        t.eq(string.format("%08x", c), "cbf43926")
        t.eq(Epub.digest("123456789"), "cbf43926-9")
    end)

    t.test("Zlib streaming gzip/deflate enforces caps, integrity, and anti-zip-bomb", function()
        if not Zlib.available() then return end
        local sz = Zlib.zstreamSize()
        t.ok(sz == 56 or sz == 112, "unexpected z_stream ABI size: " .. tostring(sz))

        local payload = string.rep("ESJReader gzip streaming test 中文内容 0123456789\n", 400)
        for _, enc in ipairs({"gzip", "deflate"}) do
            local gz = assert(Zlib.compress(payload, enc))
            t.ok(#gz < #payload / 5)
            local out, err = Zlib.decompress(gz, {encoding = enc, max_in = #gz, max_out = #payload})
            t.eq(err, nil)
            t.eq(out, payload)

            -- Output cap exceeded by 1 byte must be rejected (anti-zip-bomb probe).
            local big_out, big_err = Zlib.decompress(gz, {encoding = enc, max_out = #payload - 1})
            t.eq(big_out, nil)
            t.eq(big_err.code, "RESPONSE_TOO_LARGE")

            -- Compressed input cap exceeded must be rejected.
            local in_out, in_err = Zlib.decompress(gz, {encoding = enc, max_in = #gz - 1})
            t.eq(in_out, nil)
            t.eq(in_err.code, "RESPONSE_TOO_LARGE")

            -- Truncated stream must be rejected.
            local tr_out, tr_err = Zlib.decompress(gz:sub(1, #gz - 4), {encoding = enc})
            t.eq(tr_out, nil)
            t.eq(tr_err.code, "ZLIB_TRUNCATED")

            -- Trailing bytes after stream end must be rejected by default.
            local tl_out, tl_err = Zlib.decompress(gz .. "extra", {encoding = enc})
            t.eq(tl_out, nil)
            t.eq(tl_err.code, "ZLIB_TRAILING_DATA")
        end

        -- Corrupt bytes rejected cleanly.
        local bad, bad_err = Zlib.decompress("not-a-gzip-stream", {encoding = "gzip"})
        t.eq(bad, nil)
        t.eq(bad_err.code, "ZLIB_DATA_ERROR")

        -- Concatenated gzip members allowed only when opted in and still share max_out.
        local g1 = assert(Zlib.compress("hello ", "gzip"))
        local g2 = assert(Zlib.compress("world", "gzip"))
        local cat, cat_err = Zlib.decompress(g1 .. g2, {encoding = "gzip", allow_concatenated = true, max_out = 11})
        t.eq(cat_err, nil)
        t.eq(cat, "hello world")
        local cat_over, cat_over_err = Zlib.decompress(g1 .. g2, {encoding = "gzip", allow_concatenated = true, max_out = 10})
        t.eq(cat_over, nil)
        t.eq(cat_over_err.code, "RESPONSE_TOO_LARGE")

        -- Non-finite / fractional inflate budgets rejected cleanly.
        for _, bad_opt in ipairs({
            {max_out = 0 / 0},
            {max_out = math.huge},
            {max_out = 10.5},
            {max_in = 0 / 0},
            {max_in = math.huge},
            {max_in = 0},
            {deadline = 0 / 0},
        }) do
            local inf_bad, e_bad = Zlib.newInflater(bad_opt)
            t.eq(inf_bad, nil)
            t.eq(e_bad.code, "INVALID_LIMIT")
        end

        -- Expired monotonic deadline aborts decompression.
        local g3 = assert(Zlib.compress(payload, "gzip"))
        local tick = 100
        local t_out, t_err = Zlib.decompress(g3, {
            encoding = "gzip",
            deadline = 101,
            clock = function() tick = tick + 1; return tick end,
        })
        t.eq(t_out, nil)
        t.eq(t_err.code, "TIMEOUT")
    end)

    t.test("JsonFast handles nulls, false, NUL bytes, pre-decode depth and size limits safely", function()
        local raw = assert(JsonFast.encode({ok = false, count = 3, title = "轻小说", items = {"a", "b"}}))
        local decoded, err = JsonFast.decode(raw)
        t.eq(err, nil)
        t.eq(decoded.ok, false)
        t.eq(decoded.count, 3)
        t.eq(decoded.title, "轻小说")
        t.eq(decoded.items[2], "b")

        -- Top-level false is valid, not an error.
        local bf, bfe = JsonFast.decode("false")
        t.eq(bfe, nil)
        t.eq(bf, false)

        -- Brackets inside strings do NOT falsely trip the pre-decode depth check.
        local str_brackets = assert(JsonFast.decode('{"s":"' .. string.rep("[", 80) .. '","q":"\\"[\\"["}'))
        t.eq(#str_brackets.s, 80)

        -- Null normalization: stripped by default, preserved as Codec.null when requested.
        local obj = assert(JsonFast.decode('{"a":null,"b":false}'))
        t.eq(obj.a, nil)
        t.eq(obj.b, false)
        local kept = assert(JsonFast.decode('{"a":null,"b":false}', {preserve_null = true}))
        t.eq(kept.a, Codec.null)
        t.eq(kept.b, false)

        -- Literal NUL byte rejected.
        local n_val, n_err = JsonFast.decode('{"a":1}\0trailing')
        t.eq(n_val, nil)
        t.eq(n_err.code, "JSON_INVALID")

        -- Excessive nesting rejected (65 > 64).
        local deep = string.rep("[", 65) .. "1" .. string.rep("]", 65)
        local d_val, d_err = JsonFast.decode(deep)
        t.eq(d_val, nil)
        t.eq(d_err.code, "JSON_INVALID")

        -- Non-finite number and cycle rejected.
        local inf_raw, inf_err = JsonFast.encode({x = 1 / 0})
        t.eq(inf_raw, nil)
        t.eq(inf_err.code, "JSON_INVALID")
        local cyc = {}
        cyc.self = cyc
        local c_raw, c_err = JsonFast.encode(cyc)
        t.eq(c_raw, nil)
        t.eq(c_err.code, "JSON_INVALID")
    end)
end
