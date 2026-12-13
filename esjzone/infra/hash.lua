-- Native-first hashing: libcrypto SHA-256 (with ffi/sha2 & pure LuaJIT fallback)
-- and libxxhash XXH3-64 for explicitly versioned non-cryptographic cache IDs.
local bit = require("bit")
local band, bxor, bnot, rshift, ror, tobit = bit.band, bit.bxor, bit.bnot, bit.rshift, bit.ror, bit.tobit

local Hash = {}

local ok_ffi, ffi = pcall(require, "ffi")

local function load_shared(name, ver)
    if not ok_ffi or not ffi then return nil end
    if type(ffi.loadlib) == "function" then
        local ok, lib = pcall(ffi.loadlib, name, ver)
        if ok and lib then return lib end
    end
    local ok, lib = pcall(ffi.load, name)
    if ok and lib then return lib end
    return nil
end

-- Pure-LuaJIT SHA-256 fallback (byte-for-byte identical to v1 sha256.lua).
local K = {
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
}
local function word(n)
    return string.char(band(rshift(n, 24), 255), band(rshift(n, 16), 255), band(rshift(n, 8), 255), band(n, 255))
end
local function lua_sha256(source)
    local n = #source
    local data = source .. "\128" .. string.rep("\0", (55 - n) % 64) .. word(math.floor(n / 536870912)) .. word((n * 8) % 4294967296)
    local h = {0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19}
    local w = {}
    for start = 1, #data, 64 do
        for i = 0, 15 do
            local a, b, c, d = data:byte(start + i * 4, start + i * 4 + 3)
            w[i] = tobit(((a * 256 + b) * 256 + c) * 256 + d)
        end
        for i = 16, 63 do
            local x, y = w[i - 15], w[i - 2]
            w[i] = tobit(w[i - 16] + bxor(ror(x, 7), ror(x, 18), rshift(x, 3)) + w[i - 7] + bxor(ror(y, 17), ror(y, 19), rshift(y, 10)))
        end
        local a, b, c, d, e, f, g, j = unpack(h)
        for i = 0, 63 do
            local t1 = tobit(j + bxor(ror(e, 6), ror(e, 11), ror(e, 25)) + bxor(band(e, f), band(bnot(e), g)) + K[i + 1] + w[i])
            local t2 = tobit(bxor(ror(a, 2), ror(a, 13), ror(a, 22)) + bxor(band(a, b), band(a, c), band(b, c)))
            j, g, f, e, d, c, b, a = g, f, e, tobit(d + t1), c, b, a, tobit(t1 + t2)
        end
        local v = {a, b, c, d, e, f, g, j}
        for i = 1, 8 do h[i] = tobit(h[i] + v[i]) end
    end
    local result = {}
    for i = 1, 8 do
        local x = h[i]
        if x < 0 then x = x + 4294967296 end
        result[i] = string.format("%08x", x)
    end
    return table.concat(result)
end

-- Probe native libcrypto SHA256 (KOReader LibreSSL libcrypto.so.57).
local sha256_impl, sha256_backend, libcrypto_evp
do
    local libcrypto = load_shared("crypto", "57")
    if libcrypto then
        pcall(ffi.cdef, "unsigned char *SHA256(const unsigned char *data, size_t len, unsigned char *out);")
        pcall(ffi.cdef, "typedef struct evp_md_ctx_st EVP_MD_CTX;")
        pcall(ffi.cdef, "typedef struct evp_md_st EVP_MD;")
        pcall(ffi.cdef, "EVP_MD_CTX *EVP_MD_CTX_new(void);")
        pcall(ffi.cdef, "void EVP_MD_CTX_free(EVP_MD_CTX *ctx);")
        pcall(ffi.cdef, "const EVP_MD *EVP_sha256(void);")
        pcall(ffi.cdef, "int EVP_DigestInit_ex(EVP_MD_CTX *ctx, const EVP_MD *type, void *impl);")
        pcall(ffi.cdef, "int EVP_DigestUpdate(EVP_MD_CTX *ctx, const void *d, size_t cnt);")
        pcall(ffi.cdef, "int EVP_DigestFinal_ex(EVP_MD_CTX *ctx, unsigned char *md, unsigned int *s);")
        local out_buf = ffi.new("unsigned char[32]")
        local ok_probe, ptr = pcall(function() return libcrypto.SHA256("", 0, out_buf) end)
        if ok_probe and ptr ~= nil then
            local hex = {}
            for i = 0, 255 do hex[i] = string.format("%02x", i) end
            sha256_impl = function(source)
                assert(type(source) == "string", "sha256 expects string")
                local res = libcrypto.SHA256(source, #source, out_buf)
                if res == nil then return lua_sha256(source) end
                local parts = {}
                for i = 0, 31 do parts[i + 1] = hex[out_buf[i]] end
                return table.concat(parts)
            end
            sha256_backend = "libcrypto"
            local ok_evp, ctx_test = pcall(function() return libcrypto.EVP_MD_CTX_new() end)
            if ok_evp and ctx_test ~= nil then
                libcrypto.EVP_MD_CTX_free(ctx_test)
                libcrypto_evp = {lib = libcrypto, hex = hex}
            end
        end
    end
    if not sha256_impl then
        local ok_sha2, ffi_sha2 = pcall(require, "ffi/sha2")
        if ok_sha2 and type(ffi_sha2) == "table" and type(ffi_sha2.sha256) == "function" then
            sha256_impl = function(source)
                assert(type(source) == "string", "sha256 expects string")
                return ffi_sha2.sha256(source)
            end
            sha256_backend = "ffi/sha2"
        else
            sha256_impl = function(source)
                assert(type(source) == "string", "sha256 expects string")
                return lua_sha256(source)
            end
            sha256_backend = "lua"
        end
    end
end

-- Probe native libxxhash XXH3_64bits (non-cryptographic versioned cache keys only).
local xxh3_impl, xxh3_backend
do
    local libxx = load_shared("xxhash", "0")
    if libxx then
        pcall(require, "ffi/xxhash_h")
        pcall(ffi.cdef, "uint64_t XXH3_64bits(const void *input, size_t length);")
        local ok_probe, h = pcall(function() return libxx.XXH3_64bits("", 0) end)
        if ok_probe and h ~= nil then
            xxh3_impl = function(source)
                assert(type(source) == "string", "xxh3 expects string")
                local v = libxx.XXH3_64bits(source, #source)
                local hi = tobit(rshift(v, 32))
                local lo = tobit(v)
                if hi < 0 then hi = hi + 4294967296 end
                if lo < 0 then lo = lo + 4294967296 end
                return string.format("%08x%08x", hi, lo)
            end
            xxh3_backend = "libxxhash"
        end
    end
    if not xxh3_impl then
        xxh3_impl = function(source)
            return sha256_impl(source):sub(1, 16)
        end
        xxh3_backend = "sha256-trunc"
    end
end

-- Streaming SHA-256 hasher (constant O(1) memory via libcrypto EVP_MD_CTX when available).
function Hash.newSha256()
    if libcrypto_evp then
        local c = libcrypto_evp.lib
        local hex = libcrypto_evp.hex
        local ctx = c.EVP_MD_CTX_new()
        if ctx ~= nil then
            ffi.gc(ctx, c.EVP_MD_CTX_free)
            if c.EVP_DigestInit_ex(ctx, c.EVP_sha256(), nil) == 1 then
                local finalized = false
                return {
                    update = function(_, chunk)
                        assert(not finalized, "hasher already finalized")
                        if type(chunk) == "string" and #chunk > 0 then
                            assert(c.EVP_DigestUpdate(ctx, chunk, #chunk) == 1, "EVP_DigestUpdate failed")
                        end
                    end,
                    finish = function(_)
                        assert(not finalized, "hasher already finalized")
                        finalized = true
                        local out = ffi.new("unsigned char[32]")
                        local olen = ffi.new("unsigned int[1]")
                        assert(c.EVP_DigestFinal_ex(ctx, out, olen) == 1, "EVP_DigestFinal_ex failed")
                        ffi.gc(ctx, nil)
                        c.EVP_MD_CTX_free(ctx)
                        local parts = {}
                        for i = 0, 31 do parts[i + 1] = hex[out[i]] end
                        return table.concat(parts)
                    end,
                }
            else
                ffi.gc(ctx, nil)
                c.EVP_MD_CTX_free(ctx)
            end
        end
    end
    -- Streaming fallback (pure LuaJIT block-wise SHA-256, constant memory).
    local h = {0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19}
    local buf, total = "", 0
    local w = {}
    local function compress_block(data, start)
        for i = 0, 15 do
            local a, b, c, d = data:byte(start + i * 4, start + i * 4 + 3)
            w[i] = tobit(((a * 256 + b) * 256 + c) * 256 + d)
        end
        for i = 16, 63 do
            local x, y = w[i - 15], w[i - 2]
            w[i] = tobit(w[i - 16] + bxor(ror(x, 7), ror(x, 18), rshift(x, 3)) + w[i - 7] + bxor(ror(y, 17), ror(y, 19), rshift(y, 10)))
        end
        local a, b, c, d, e, f, g, j = unpack(h)
        for i = 0, 63 do
            local t1 = tobit(j + bxor(ror(e, 6), ror(e, 11), ror(e, 25)) + bxor(band(e, f), band(bnot(e), g)) + K[i + 1] + w[i])
            local t2 = tobit(bxor(ror(a, 2), ror(a, 13), ror(a, 22)) + bxor(band(a, b), band(a, c), band(b, c)))
            j, g, f, e, d, c, b, a = g, f, e, tobit(d + t1), c, b, a, tobit(t1 + t2)
        end
        local v = {a, b, c, d, e, f, g, j}
        for i = 1, 8 do h[i] = tobit(h[i] + v[i]) end
    end
    return {
        update = function(_, chunk)
            if type(chunk) ~= "string" or #chunk == 0 then return end
            total = total + #chunk
            buf = buf .. chunk
            local pos = 1
            while #buf - pos + 1 >= 64 do
                compress_block(buf, pos)
                pos = pos + 64
            end
            if pos > 1 then buf = buf:sub(pos) end
        end,
        finish = function(_)
            local pad = buf .. "\128" .. string.rep("\0", (55 - total) % 64)
                .. word(math.floor(total / 536870912)) .. word((total * 8) % 4294967296)
            for pos = 1, #pad, 64 do compress_block(pad, pos) end
            local result = {}
            for i = 1, 8 do
                local x = h[i]
                if x < 0 then x = x + 4294967296 end
                result[i] = string.format("%08x", x)
            end
            return table.concat(result)
        end,
    }
end

function Hash.sha256(source)
    return sha256_impl(source)
end

function Hash.sha256Lua(source)
    assert(type(source) == "string", "sha256 expects string")
    return lua_sha256(source)
end

function Hash.xxh3(source)
    return xxh3_impl(source)
end

function Hash.backend()
    return {sha256 = sha256_backend, xxh3 = xxh3_backend}
end

return Hash
