local M={}
local function utf8(n)
    if n<0 or n>1114111 or (n>=55296 and n<=57343) or n==0 then return "�" end
    if n<128 then return string.char(n) end
    if n<2048 then return string.char(192+math.floor(n/64),128+n%64) end
    if n<65536 then return string.char(224+math.floor(n/4096),128+math.floor(n/64)%64,128+n%64) end
    return string.char(240+math.floor(n/262144),128+math.floor(n/4096)%64,128+math.floor(n/64)%64,128+n%64)
end
function M.decode(s)
    local entities={amp="&",lt="<",gt=">",quot='"',apos="'",nbsp=" "}
    return ((s or ""):gsub("&(#?[%w]+);",function(x)
        if entities[x] then return entities[x] end
        local n=x:match("^#x(%x+)$") or x:match("^#X(%x+)$")
        if n then return utf8(tonumber(n,16)) end
        n=x:match("^#(%d+)$"); if n then return utf8(tonumber(n)) end
        return "&"..x..";"
    end))
end
function M.escape(s)
    local clean=tostring(s or ""):gsub("[%z\1-\8\11\12\14-\31]","")
    return (clean:gsub("&","&amp;"):gsub("<","&lt;"):gsub(">","&gt;"):gsub('"',"&quot;"))
end
function M.text(node)
    if not node then return "" end
    return (M.decode(node:getcontent():gsub("<[^>]*>"," ")):gsub("%s+"," "):gsub("^%s+",""):gsub("%s+$",""))
end
function M.parse(source)
    if type(source)~="string" or #source>4194304 then return nil,{code="RESPONSE_TOO_LARGE",message="網頁過大"} end
    local ok,parser=pcall(require,"htmlparser")
    if not ok then return nil,{code="DEPENDENCY_MISSING",message="KOReader 缺少 htmlparser"} end
    -- Never execute script. Remove raw script/style to prevent their markup-like
    -- strings from confusing the HTML selector parser.
    source=source:gsub("<[sS][cC][rR][iI][pP][tT]%f[%s>].-</[sS][cC][rR][iI][pP][tT]%s*>","")
    local ok_root,root=pcall(parser.parse,source,60000)
    if not ok_root or not root then return nil,{code="PARSE_CHANGED",message="網站 HTML 無法解析"} end
    return root
end
function M.first(root,selector) return root and root:select(selector)[1] end
function M.loggedOut(source)
    return source:match("location%.href%s*=%s*['\"]/my/login") or source:match("location%s*=%s*['\"]/my/login")
        or source:match("location%.replace%s*%(%s*['\"]/my/login")
end
-- A full site page seen by a visitor who is not signed in: the navigation offers 登入 and no 登出.
-- Without a redirect script, an ended session shows only as such a page (the login form, the forum
-- index, or a public page in its visitor version).
function M.signedOut(source)
    return type(source)=="string" and source:find("href%s*=%s*[\"']/my/login[\"']")~=nil
        and not source:find("/my/logout",1,true)
end
-- Noncryptographic content identifier; never used as an authentication token.
function M.digest(source)
    local a,b=1,0
    for i=1,#source do a=(a+source:byte(i))%65521; b=(b+a)%65521 end
    return string.format("%08x-%d",b*65536+a,#source)
end
return M
