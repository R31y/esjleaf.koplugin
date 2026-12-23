local Jar=require("esjzone.infra.cookiejar")
local Http11=require("esjzone.infra.http11")
local Telemetry=require("esjzone.infra.telemetry")
local Http={}; Http.__index=Http
local REQUEST_TIMEOUT=30
local function err(code,message,retryable) return nil,{code=code,message=message,retryable=retryable or false} end
-- Seconds until the next request to the site may start, or nil. The last request time is saved with
-- the session: after a clock correction (or a reboot) it can lie in the future and means nothing.
local function pace(last,now,interval)
    local elapsed=last and now-last
    if elapsed and elapsed>=0 and elapsed<interval then return interval-elapsed end
end
function Http.hostnameMatches(host,names)
    for _,name in ipairs(names or {}) do
        if type(name)=="string" and not name:find("[%z\r\n]") then
            name=name:lower()
            if name==host then return true end
            local suffix=name:match("^%*%.([%w%.%-]+)$")
            if suffix and suffix:find("%.") then
                local label,remaining=host:match("^([^.]+)%.(.+)$")
                if label and remaining==suffix then return true end
            end
        end
    end
    return false
end
function Http.new(opts)
    opts=opts or {}; local origin=opts.origin or "https://www.esjzone.cc"
    assert(origin=="https://www.esjzone.cc" or (opts.test_mode and origin:match("^http://127%.0%.0%.1:%d+$")),"Origin not allowed")
    local keep_alive = opts.keep_alive == true
    local use_http11 = opts.use_http11 == true or keep_alive or opts.allow_gzip == true or opts.on_wait ~= nil
    return setmetatable({origin=origin,jar=opts.jar or Jar.new(),test_mode=opts.test_mode,
        user_agent=opts.user_agent or "KOReader ESJZone/0.1",max_bytes=opts.max_bytes or 4194304,
        transport=opts.transport,cafile=opts.cafile,min_interval=opts.min_interval or 1.05,
        keep_alive=keep_alive,allow_gzip=opts.allow_gzip==true,use_http11=use_http11,
        pool=opts.pool or (keep_alive and Http11.newPool() or nil),
        clock=opts.clock,is_cancelled=opts.is_cancelled,on_wait=opts.on_wait},Http)
end
function Http:closeConnections(lane)
    if not self.pool then return end
    if lane then self.pool:closeLane(lane) else self.pool:closeAll() end
end
function Http:anonymousClone()
    local copy=Http.new{origin=self.origin,test_mode=self.test_mode,user_agent=self.user_agent,max_bytes=self.max_bytes,
        transport=self.transport,cafile=self.cafile,min_interval=self.min_interval,
        keep_alive=self.keep_alive,allow_gzip=self.allow_gzip,use_http11=self.use_http11,pool=self.pool,
        clock=self.clock,is_cancelled=self.is_cancelled,on_wait=self.on_wait}
    copy.last_request=self.last_request
    copy.retry_until=self.retry_until
    return copy
end
local function ca_file(configured)
    if configured then local f=io.open(configured,"rb"); if f then f:close(); return configured end; return nil end
    for _,name in ipairs({"data/ca-bundle.crt","common/ca-certificates.crt","data/ca-certificates.crt","/etc/ssl/certs/ca-certificates.crt"}) do
        local f=io.open(name,"rb"); if f then f:close(); return name end
    end
end
function Http:_send(options)
    if self.transport then return self.transport(options) end
    if self.use_http11 then
        -- Cooperative non-blocking HTTP/1.1 transport with unified monotonic pacing clock.
        local clock = self.clock or Telemetry.monotonicNow or Telemetry.now
        if options.url:sub(1,#self.origin+1)==self.origin.."/" then
            local wait_s=pace(self.last_request,clock(),self.min_interval)
            if wait_s then
                local now=clock()
                if self.on_wait then
                    local ok_w, ew = self.on_wait(nil, false, false, now + wait_s)
                    if not ok_w then return nil, ew or {code="CANCELLED",message="請求已取消",retryable=false} end
                else
                    require("socket").sleep(wait_s)
                end
            end
            self.last_request=clock()
        end
        local req_allow_gzip = self.allow_gzip
        if options.allow_gzip ~= nil then req_allow_gzip = options.allow_gzip == true end
        return Http11.request{
            url=options.url,method=options.method,headers=options.headers,body=options.body,
            cafile=self.cafile,connect_ip=options.connect_ip,
            keep_alive=self.keep_alive,
            allow_gzip=req_allow_gzip,
            allow_raw_unknown_encoding=options.allow_raw_unknown_encoding==true,
            pool=self.pool,lane=options.lane or "anon",
            max_bytes=self.max_bytes,timeout=REQUEST_TIMEOUT,
            clock=clock,
            is_cancelled=self.is_cancelled,on_wait=self.on_wait,
        }
    end
    local http=require("socket.http"); local socket=require("socket"); local ltn12=require("ltn12")
    if http.PROXY then return err("UNSUPPORTED_PROXY","尚未實作驗證目標的 TLS 代理連線，未發送憑據") end
    local socketutil=require("socketutil")
    -- Pace requests to ESJ only; third-party image hosts are not throttled.
    if options.url:sub(1,#self.origin+1)==self.origin.."/" then
        local wait_s=pace(self.last_request,socket.gettime(),self.min_interval)
        if wait_s then socket.sleep(wait_s) end
        self.last_request=socket.gettime()
    end
    local chunks,total={},0; local deadline=socket.gettime()+REQUEST_TIMEOUT
    local function remaining() return math.max(0,deadline-socket.gettime()) end
    local function set_deadline(sock)
        local budget=remaining()
        if budget==0 then return nil,"timeout" end
        sock:settimeout(budget,"b")
        return sock:settimeout(budget,"t")
    end
    local request={url=options.url,method=options.method,headers=options.headers,redirect=false,
        sink=function(chunk)
            if chunk then total=total+#chunk
                if total>self.max_bytes then return nil,"response limit" end
                if remaining()==0 then return nil,"sink timeout" end
                chunks[#chunks+1]=chunk
            end
            return 1
        end}
    if options.body then request.source=ltn12.source.string(options.body) end
    if options.url:match("^https:") then
        local expected_host=options.url:match("^https://([^/:]+)")
        local cafile=ca_file(self.cafile); if not cafile then return err("TLS_UNAVAILABLE","找不到受信任 CA 憑證；未發送憑據") end
        local ssl=require("ssl")
        request.create=function()
            local conn={sock=(options.connect_ip and options.connect_ip:find(":",1,true) and socket.tcp6 or socket.tcp)()}
            setmetatable(conn,{__index=function(_,name)
                return function(c,...) return c.sock[name](c.sock,...) end
            end})
            function conn.settimeout(c,...) return c.sock:settimeout(...) end
            function conn.connect(c,host,port)
                if host~=expected_host or tonumber(port)~=443 then return nil,"TLS hostname mismatch" end
                local ready,timeout_error=set_deadline(c.sock); if not ready then return nil,timeout_error end
                local success,reason=c.sock:connect(options.connect_ip or host,port); if not success then return nil,reason end
                local wrapped,we=ssl.wrap(c.sock,{mode="client",verify="peer",cafile=cafile,protocol="any",options={"all","no_sslv2","no_sslv3","no_tlsv1","no_tlsv1_1"}})
                if not wrapped then return nil,we end
                c.sock=wrapped
                ready,timeout_error=set_deadline(c.sock); if not ready then return nil,timeout_error end
                c.sock:sni(host)
                success,reason=c.sock:dohandshake(); if not success then return nil,reason end
                local cert=c.sock:getpeercertificate()
                local names=cert and cert:extensions()["2.5.29.17"]
                if not Http.hostnameMatches(host,names and names.dNSName) then c:close(); return nil,"TLS hostname mismatch" end
                return 1
            end
            -- Connection, TLS and response share the same thirty-second budget;
            -- never restart the deadline for another phase or response chunk.
            for _,method in ipairs({"send","receive"}) do
                conn[method]=function(c,...)
                    local ready,timeout_error=set_deadline(c.sock)
                    if not ready then return nil,timeout_error end
                    return c.sock[method](c.sock,...)
                end
            end
            return conn
        end
    end
    socketutil:set_timeout(REQUEST_TIMEOUT,REQUEST_TIMEOUT)
    local ok,a,status,headers=pcall(http.request,request)
    socketutil:reset_timeout()
    if not ok or not a then
        local failure=tostring(status or a)
        if failure:find("TLS hostname mismatch",1,true) or failure:find("certificate verify failed",1,true) then return err("TLS_VERIFY_FAILED","TLS 憑證或主機名稱驗證失敗") end
        if failure:find("limit",1,true) then return err("RESPONSE_TOO_LARGE","網站回應超過容量限制") end
        if failure:find("timeout",1,true) or failure=="wantread" or failure=="wantwrite" then
            return err("TIMEOUT","等待網站回應逾時，請稍後重試",true)
        end
        return err("NETWORK_OFFLINE","網路連線失敗，請稍後重試",true)
    end
    return {status=tonumber(status),body=table.concat(chunks),headers=headers or {}}
end
function Http:request(opts)
    opts=opts or {}; local path=opts.path
    if self.retry_until and os.time()<self.retry_until then
        local _,rate_error=err("RATE_LIMITED","網站要求稍後重試",true)
        rate_error.retry_after=self.retry_until-os.time()
        return nil,rate_error
    end
    if type(path)~="string" or path:sub(1,1)~="/" or path:sub(1,2)=="//" or path:find("[%z\r\n\\]") then return err("INVALID_URL","無效的站內路徑") end
    local headers={["User-Agent"]=self.user_agent}
    if not self.allow_gzip then headers["Accept-Encoding"]="identity" end
    if not self.keep_alive then headers["Connection"]="close" end
    local body=opts.body
    local body_len=type(body)=="string" and #body or 0
    for k,v in pairs(opts.headers or {}) do
        local ks,vs=tostring(k),tostring(v)
        if ks:find("[\r\n]") or vs:find("[\r\n]") then return err("INVALID_HEADER","無效請求標頭") end
        local lk=ks:lower()
        if lk=="transfer-encoding" or lk=="upgrade" then
            return err("INVALID_HEADER","不允許手動指定傳輸控制標頭："..ks)
        elseif lk=="content-length" then
            local trimmed=(vs:gsub("^%s+",""):gsub("%s+$",""))
            local n=tonumber(trimmed)
            if not trimmed:match("^%d+$") or not n or n~=body_len then
                return err("INVALID_HEADER","Content-Length 與實際主體長度不一致")
            end
        elseif lk~="cookie" and lk~="host" then
            headers[k]=v
        end
    end
    local host=self.origin:match("^https?://([^:/]+)")
    local jar=opts.anonymous and Jar.new() or self.jar
    local lane=opts.anonymous and "anon" or "auth"
    local method=opts.method or "GET"
    for redirect=0,4 do
        local cookie=jar:header(host,path,self.origin:match("^https:")~=nil)
        headers.Cookie=cookie~="" and cookie or nil
        if body then headers["Content-Length"]=tostring(#body) end
        local response,e=self:_send{url=self.origin..path,method=method,body=body,headers=headers,lane=lane}
        if not response then return nil,e end
        jar:receive(response.headers or {},host,path)
        local status=response.status
        if status==301 or status==302 or status==303 or status==307 or status==308 then
            local location=response.headers.location or response.headers.Location
            if type(location)~="string" or redirect==4 then return err("REDIRECT_REJECTED","網站重新導向異常") end
            if location:sub(1,#self.origin)==self.origin then location=location:sub(#self.origin+1) end
            if location:sub(1,1)~="/" or location:sub(1,2)=="//" or location:find("[%z\r\n\\]") then return err("REDIRECT_REJECTED","已拒絕跨站重新導向") end
            if method~="GET" and status~=303 then return err("WRITE_UNCERTAIN","寫入後重新導向，需先讀回確認") end
            if status==303 then method="GET"; body=nil; headers["Content-Length"]=nil; headers.Authorization=nil end
            path=location
        else
            if status==429 then
                local _,rate_error=err("RATE_LIMITED","網站限制請求頻率",true)
                local raw=response.headers["retry-after"] or ""
                local delay=tonumber(raw)
                if not delay then local date=Jar.parseHttpDate(raw); if date then delay=date-os.time() end end
                rate_error.retry_after=math.max(1,math.min(delay or 60,86400))
                self.retry_until=os.time()+rate_error.retry_after
                return nil,rate_error
            end
            if status==404 then return err("NOT_FOUND","找不到作品或章節") end
            if status==401 then return err("AUTH_REQUIRED","會話已過期，請重新登入") end
            local content=response.body or ""
            local challenge_title=content:find("<title>Just a moment",1,true) or content:find("<title>Attention Required",1,true)
            local challenge_form=content:find("challenge-form",1,true) or content:find("cf-chl-widget",1,true)
            if (challenge_title and (content:find("cf-chl-",1,true) or challenge_form)) or ((status==403 or status==503) and challenge_form) then return err("CHALLENGE_REQUIRED","網站要求人工驗證，請使用官方網頁") end
            if status and status>=500 then return err("SERVER_ERROR","網站暫時無法使用",true) end
            if status~=200 and status~=206 then return err("HTTP_ERROR","網站回應異常") end
            if response.headers["content-encoding"] and response.headers["content-encoding"]~="identity" then return err("UNSUPPORTED_ENCODING","網站忽略未壓縮請求") end
            response.final_path=path
            return response
        end
    end
end
function Http.isPublicAddress(ip)
    if type(ip)~="string" then return false end
    local a,b,c,d=ip:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
    if a then
        a,b,c,d=tonumber(a),tonumber(b),tonumber(c),tonumber(d)
        if a>255 or b>255 or c>255 or d>255 then return false end
        if a==0 or a==10 or a==127 or a>=224 or (a==100 and b>=64 and b<=127)
            or (a==169 and b==254) or (a==172 and b>=16 and b<=31) or (a==192 and (b==168 or b==0))
            or (a==198 and (b==18 or b==19 or (b==51 and c==100))) or (a==203 and b==0 and c==113)
            or (a==192 and b==88 and c==99) then return false end
        return true
    end
    -- Only global-unicast IPv6, no embedded IPv4/mapped/zone addresses.
    if ip:find("[%.%%]") or not ip:match("^[%x:]+$") then return false end
    local first=ip:match("^(%x+):"); local n=first and tonumber(first,16)
    return n~=nil and n>=8192 and n<=16383 and n~=8194 and not ip:lower():match("^2001:db8:") and not ip:lower():match("^2001:0*:")
end
local function asset_target(url)
    if type(url)~="string" or #url>4096 or url:find("[%z\r\n%s\\]") then return nil end
    local host,path=url:match("^https://([%w%.%-]+)(/.*)$")
    if not host or not host:find("%.") or host:match("^%d+[%d%.]*$") or host:find("%.%.") or host:sub(1,1)=="." then return nil end
    return host:lower(),path
end
function Http:fetchAsset(url,opts)
    opts=opts or {}; local requested_max=math.min(tonumber(opts.max_bytes) or 8388608,16777216)
    for redirect=0,4 do
        -- Image hosts serve raw UTF-8 paths; send them percent-encoded.
        url=url:gsub("[\128-\255 ]",function(c) return string.format("%%%02X",c:byte()) end)
        local host,path=asset_target(url)
        if not host then return err("UNSAFE_ASSET_URL","插圖來源必須是公開 HTTPS 主機") end
        local socket=require("socket")
        local addresses=socket.dns.getaddrinfo(host)
        if not addresses or #addresses==0 then return err("NETWORK_OFFLINE","無法解析插圖主機",true) end
        for _,address in ipairs(addresses) do if not Http.isPublicAddress(address.addr) then return err("UNSAFE_ASSET_URL","插圖主機解析至非公開位址") end end
        local old_max=self.max_bytes; self.max_bytes=requested_max
        local asset_headers={["User-Agent"]=self.user_agent,["Accept-Encoding"]="identity"}
        if not self.keep_alive then asset_headers.Connection="close" end
        local r,e=self:_send{url="https://"..host..path,method="GET",connect_ip=addresses[1].addr,
            lane="asset",headers=asset_headers,allow_gzip=false,allow_raw_unknown_encoding=true}
        self.max_bytes=old_max
        if not r then return nil,e end
        if r.status==301 or r.status==302 or r.status==303 or r.status==307 or r.status==308 then
            if redirect==4 then return err("REDIRECT_REJECTED","插圖重新導向過多") end
            local location=r.headers.location or r.headers.Location
            if type(location)~="string" then return err("REDIRECT_REJECTED","插圖重新導向不正確") end
            if location:sub(1,1)=="/" and location:sub(1,2)~="//" then location="https://"..host..location end
            url=location
        else
            if r.status~=200 then
                -- Permanent 4xx statuses (except 408/429) will not succeed on automatic retry.
                local retryable = r.status>=500 or r.status==408 or r.status==429
                local _,ae=err("ASSET_FAILED","插圖下載失敗",retryable)
                if r.status==429 then
                    local raw=r.headers["retry-after"] or r.headers["Retry-After"] or ""
                    local delay=tonumber(raw)
                    if not delay then local date=Jar.parseHttpDate(raw); if date then delay=date-os.time() end end
                    ae.retry_after=math.max(1,math.min(delay or 60,86400))
                end
                return nil,ae
            end
            local mime=(r.headers["content-type"] or ""):match("^([^;]+)")
            local body=r.body or ""
            local kind
            if body:sub(1,8)=="\137PNG\13\10\26\10" then kind="image/png"
            elseif body:sub(1,3)=="\255\216\255" then kind="image/jpeg"
            elseif body:sub(1,6)=="GIF87a" or body:sub(1,6)=="GIF89a" then kind="image/gif"
            elseif opts.allow_webp and body:sub(1,4)=="RIFF" and body:sub(9,12)=="WEBP" then kind="image/webp" end
            -- Image hosts often label files application/octet-stream; the file signature decides.
            if not kind or (mime and mime:match("^text/")) then return err("INVALID_ASSET","插圖格式不支援") end
            if #body>requested_max then return err("ASSET_TOO_LARGE","插圖超過大小限制") end
            return {body=body,mime=kind}
        end
    end
end
return Http
