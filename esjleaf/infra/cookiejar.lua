-- Cookie state is private application data. Never print this object.
local Jar = {}; Jar.__index = Jar
local function trim(s) return (s:gsub("^%s+", ""):gsub("%s+$", "")) end
local function domain_match(host, domain) return host == domain or host:sub(-#domain-1) == "." .. domain end
function Jar.parseHttpDate(value)
    local day,mon,year,h,m,s=value:match("(%d+)%-(%a+)%-(%d+)%s+(%d+):(%d+):(%d+)")
    if not day then day,mon,year,h,m,s=value:match("(%d+)%s+(%a+)%s+(%d+)%s+(%d+):(%d+):(%d+)") end
    local months={Jan=1,Feb=2,Mar=3,Apr=4,May=5,Jun=6,Jul=7,Aug=8,Sep=9,Oct=10,Nov=11,Dec=12}
    if day and months[mon] then
        local utc=os.time{year=tonumber(year),month=months[mon],day=tonumber(day),hour=tonumber(h),min=tonumber(m),sec=tonumber(s)}
        local local_t=os.date("*t",utc); local utc_t=os.date("!*t",utc); utc_t.isdst=local_t.isdst
        return utc+os.difftime(os.time(local_t),os.time(utc_t))
    end
end
function Jar.new(state) local self=setmetatable({cookies={}},Jar); self:load(state or {}); return self end
function Jar:clear() self.cookies={} end
function Jar:load(state)
    self.cookies={}
    for _, c in ipairs(state.cookies or state or {}) do
        if type(c)=="table" and type(c.name)=="string" and c.name:match("^[%w_%-]+$")
            and type(c.value)=="string" and not c.value:find("[%z\r\n;]")
            and type(c.domain)=="string" and (c.domain:gsub("^%.","")=="www.esjzone.cc" or c.domain:gsub("^%.","")=="esjzone.cc" or c.domain=="127.0.0.1")
            and type(c.path)=="string" and c.path:sub(1,1)=="/" then
            self.cookies[#self.cookies+1]={name=c.name,value=c.value,domain=c.domain:gsub("^%.",""),path=c.path,
                expires=tonumber(c.expires),secure=c.secure~=false,host_only=c.host_only~=false}
        end
    end
end
function Jar:snapshot()
    local state={}
    for _,c in ipairs(self.cookies) do local x={}; for k,v in pairs(c) do x[k]=v end; state[#state+1]=x end
    return state
end
function Jar:set(line, host, path, now)
    now=now or os.time(); if type(line)~="string" then return end
    local first, rest=line:match("^([^;]+)(.*)$"); if not first then return end
    local name,value=first:match("^%s*([%w_%-]+)=([^;]*)$"); if not name or value:find("[%z\r\n]") then return end
    local c={name=name,value=value,domain=host,path=path:match("^(.*/)") or "/",secure=false,host_only=true}
    for attr in rest:gmatch(";([^;]+)") do
        local k,v=trim(attr):match("^([^=]+)=?(.*)$"); k=k:lower(); v=trim(v)
        if k=="domain" then
            v=v:lower():gsub("^%.","")
            if v~="esjzone.cc" and v~="www.esjzone.cc" and v~=host then return end
            if not domain_match(host,v) then return end
            c.domain=v; c.host_only=false
        elseif k=="path" and v:sub(1,1)=="/" then c.path=v
        elseif k=="secure" then c.secure=true
        elseif k=="max-age" then local age=tonumber(v); if age then c.expires=now+age end
        elseif k=="expires" and not c.expires then
            c.expires=Jar.parseHttpDate(v,now)
        end
    end
    for i=#self.cookies,1,-1 do local old=self.cookies[i]
        if old.name==c.name and old.domain==c.domain and old.path==c.path then table.remove(self.cookies,i) end
    end
    if not c.expires or c.expires>now then self.cookies[#self.cookies+1]=c end
end
function Jar:receive(headers,host,path)
    local lines=headers["set-cookie"] or headers["Set-Cookie"]
    if type(lines)=="string" then
        -- LuaSocket joins repeated headers. A comma followed by cookie-name= is
        -- a boundary; the comma in Expires=Wed, ... is not.
        local marked=lines:gsub(",%s*([%w_%-]+)=", "\n%1=")
        for line in marked:gmatch("[^\n]+") do self:set(line,host,path) end
    elseif type(lines)=="table" then for _,line in ipairs(lines) do self:set(line,host,path) end end
end
function Jar:header(host,path,secure,now)
    now=now or os.time(); local found={}
    for _,c in ipairs(self.cookies) do
        local match_path=path==c.path or (path:sub(1,#c.path)==c.path and (c.path:sub(-1)=="/" or path:sub(#c.path+1,#c.path+1)=="/"))
        if (not c.expires or c.expires>now) and (not c.secure or secure)
            and ((c.host_only and host==c.domain) or (not c.host_only and domain_match(host,c.domain))) and match_path then found[#found+1]=c end
    end
    table.sort(found,function(a,b) return #a.path>#b.path end)
    local result={}; for _,c in ipairs(found) do result[#result+1]=c.name.."="..c.value end
    return table.concat(result,"; ")
end
return Jar
