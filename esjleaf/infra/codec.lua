-- Strict JSON for snapshots. No loadstring and no executable settings files.
local M = {}
M.null = setmetatable({}, {__tostring = function() return "null" end})
local escapes = {['"']='\\"', ['\\']='\\\\', ['\b']='\\b', ['\f']='\\f', ['\n']='\\n', ['\r']='\\r', ['\t']='\\t'}
local function quote(s)
    return '"' .. s:gsub('[%z\1-\31\\"]', function(c) return escapes[c] or string.format('\\u%04x', c:byte()) end) .. '"'
end
function M.encode(value)
    local seen = {}
    local function enc(v, depth)
        if depth > 64 then error("JSON nesting limit") end
        if v == M.null or v == nil then return "null" end
        local typ = type(v)
        if typ == "string" then return quote(v) end
        if typ == "boolean" then return tostring(v) end
        if typ == "number" then
            if v ~= v or math.abs(v) == math.huge then error("Invalid JSON number") end
            return string.format("%.17g", v)
        end
        if typ ~= "table" or seen[v] then error("Invalid JSON value") end
        seen[v] = true
        local n, count, is_array = #v, 0, true
        for k in pairs(v) do
            count = count + 1
            if type(k) ~= "number" or k < 1 or k > n or k % 1 ~= 0 then is_array = false end
        end
        is_array = is_array and count == n and n > 0
        local out = {}
        if is_array then
            for i = 1, n do out[i] = enc(v[i], depth + 1) end
        else
            local keys = {}
            for k in pairs(v) do if type(k) ~= "string" then error("JSON object key must be string") end; keys[#keys+1] = k end
            table.sort(keys)
            for _, k in ipairs(keys) do out[#out+1] = quote(k) .. ":" .. enc(v[k], depth + 1) end
        end
        seen[v] = nil
        return (is_array and "[" or "{") .. table.concat(out, ",") .. (is_array and "]" or "}")
    end
    return enc(value, 0)
end
local function utf8(cp)
    if cp < 128 then return string.char(cp) end
    if cp < 2048 then return string.char(192 + math.floor(cp/64), 128 + cp%64) end
    if cp < 65536 then return string.char(224 + math.floor(cp/4096), 128 + math.floor(cp/64)%64,128+cp%64) end
    return string.char(240+math.floor(cp/262144),128+math.floor(cp/4096)%64,128+math.floor(cp/64)%64,128+cp%64)
end
function M.decode(source)
    assert(type(source) == "string", "JSON string required")
    local p, length = 1, #source
    local parse
    local function fail() error("Invalid JSON at byte " .. p, 0) end
    local function ws() local _, e = source:find("^[ \t\n\r]*", p); p = (e or p-1) + 1 end
    local function codepoint()
        local raw = source:sub(p,p+3)
        if #raw ~= 4 or not raw:match("^%x%x%x%x$") then fail() end
        p = p + 4; return tonumber(raw,16)
    end
    local function str()
        p = p+1
        local out = {}
        while p <= length do
            local c = source:sub(p,p); p = p+1
            if c == '"' then return table.concat(out) end
            if c == "\\" then
                local e = source:sub(p,p); p = p+1
                local map = {['"']='"', ['\\']='\\', ['/']='/', b='\b', f='\f', n='\n', r='\r', t='\t'}
                if e == "u" then
                    local cp = codepoint()
                    if cp >= 55296 and cp <= 56319 then
                        if source:sub(p,p+1) ~= "\\u" then fail() end
                        p=p+2; local low=codepoint()
                        if low < 56320 or low > 57343 then fail() end
                        cp=65536+(cp-55296)*1024+low-56320
                    elseif cp >= 56320 and cp <= 57343 then fail() end
                    out[#out+1] = utf8(cp)
                elseif map[e] then out[#out+1]=map[e] else fail() end
            elseif c:byte() < 32 then fail() else out[#out+1]=c end
        end
        fail()
    end
    function parse(depth)
        if depth > 64 then fail() end
        ws(); local c=source:sub(p,p)
        if c == '"' then return str() end
        if c == "{" or c == "[" then
            local object = c == "{"; local close = object and "}" or "]"
            p=p+1; ws(); local out,keys={},{}
            if source:sub(p,p)==close then p=p+1; return out end
            repeat
                ws(); local key
                if object then
                    if source:sub(p,p)~='"' then fail() end
                    key=str(); if keys[key] then fail() end; keys[key]=true; ws()
                    if source:sub(p,p)~=':' then fail() end; p=p+1
                else key=#out+1 end
                out[key]=parse(depth+1); ws(); c=source:sub(p,p); p=p+1
                if c==close then return out end
                if c~="," then fail() end
            until false
        end
        for word, value in pairs({["true"]=true,["false"]=false,["null"]=M.null}) do
            if source:sub(p,p+#word-1)==word then p=p+#word; return value end
        end
        local raw=source:sub(p):match("^-?%d+%.?%d*[eE]?[+-]?%d*")
        if not raw or raw=="" or raw:match("^-?0%d") or raw:match("%.$") or raw:match("[eE][+-]?$") then fail() end
        -- A fractional point must have digits even when followed by an exponent.
        if raw:find("%.[eE]") then fail() end
        local n=tonumber(raw); if not n or n~=n or math.abs(n)==math.huge then fail() end
        p=p+#raw; return n
    end
    local value=parse(0); ws(); if p<=length then fail() end; return value
end
return M
