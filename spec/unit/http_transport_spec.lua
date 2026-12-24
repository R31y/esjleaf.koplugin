return function(t)
    local Http=require("esjleaf.infra.http")
    local function simulate(scenario,check)
        local names={"socket","socket.http","socketutil","ssl","ltn12"}
        local saved={}
        for _,name in ipairs(names) do saved[name]=package.loaded[name] end
        local trace={clock=0,sent=0,resets=0}
        local function sock()
            return {settimeout=function(self,value,mode) self[mode or "b"]=value; return 1 end,
                close=function() return 1 end}
        end
        local function wait_for(self,delay,code)
            if delay>self.b then trace.clock=trace.clock+self.b; return nil,code end
            trace.clock=trace.clock+delay; return 1
        end
        local tcp=sock()
        tcp.connect=function(self)
            trace.connect_budget=self.b
            return wait_for(self,scenario.connect_delay or 0.02,"timeout")
        end
        local tls=sock()
        tls.sni=function(_,host) trace.sni=host end
        tls.dohandshake=function(self)
            trace.handshake_budget=self.b
            local ready,e=wait_for(self,scenario.handshake_delay or 0.03,"wantread")
            if not ready then return nil,e end
            if scenario.handshake_error then return nil,scenario.handshake_error end
            return 1
        end
        tls.getpeercertificate=function()
            return {extensions=function() return {["2.5.29.17"]={dNSName=scenario.names or {"www.esjzone.cc"}}} end}
        end
        tls.send=function(_,data) trace.sent=trace.sent+1; return #data end
        local index=0
        tls.receive=function(self)
            index=index+1
            local delay=(scenario.delays or {14})[index]
            trace.read_budget=self.b
            if delay>self.b then
                trace.clock=trace.clock+self.b; return nil,scenario.timeout_error or "wantread"
            end
            trace.clock=trace.clock+delay; return "data"
        end
        local http={}
        http.request=function(request)
            local c=request.create()
            c:settimeout(http.TIMEOUT)
            local ok,e=c:connect("www.esjzone.cc",443)
            if not ok then c:close(); return nil,e end
            c:send("GET / HTTP/1.1\r\n\r\n")
            for _=1,#(scenario.delays or {14}) do
                local data,failure=c:receive("*l")
                if not data then c:close(); return nil,failure end
                local accepted,sink_error=request.sink(data)
                if not accepted then c:close(); return nil,sink_error end
            end
            c:close(); return 1,200,{}
        end
        package.loaded["socket"]={tcp=function() return tcp end,gettime=function() return trace.clock end}
        package.loaded["socket.http"]=http
        package.loaded["socketutil"]={set_timeout=function(_,block) http.TIMEOUT=block end,
            reset_timeout=function() trace.resets=trace.resets+1 end}
        package.loaded["ssl"]={wrap=function(_,config) trace.tls_config=config; return tls end}
        package.loaded["ltn12"]={}
        local ok,e=pcall(function()
            -- Only file existence is tested here; the fake TLS layer never reads it.
            local response,failure=Http.new{cafile="README.md"}:request{path="/",anonymous=true}
            check(response,failure,trace)
            t.eq(trace.resets,1)
        end)
        for _,name in ipairs(names) do package.loaded[name]=saved[name] end
        if not ok then error(e) end
    end
    t.test("HTTPS accepts a verified response taking more than ten seconds",function()
        simulate({},function(response,e,trace)
            t.eq(e,nil); t.eq(response.status,200); t.eq(response.body,"data")
            t.ok(trace.clock>14); t.ok(trace.read_budget>14)
            t.eq(trace.connect_budget,30); t.ok(trace.handshake_budget>29 and trace.handshake_budget<=30)
            t.eq(trace.tls_config.verify,"peer"); t.eq(trace.sni,"www.esjzone.cc")
        end)
    end)
    t.test("Slow connection and TLS handshake can each exceed ten seconds within the shared budget",function()
        simulate({connect_delay=12,handshake_delay=12,delays={5}},function(response,e,trace)
            t.eq(e,nil); t.eq(response.status,200); t.eq(trace.clock,29)
            t.eq(trace.read_budget,6)
        end)
    end)
    t.test("Connection and TLS handshake cannot restart the thirty-second request deadline",function()
        simulate({connect_delay=16,handshake_delay=16},function(response,e,trace)
            t.eq(response,nil); t.eq(e.code,"TIMEOUT"); t.eq(trace.clock,30); t.eq(trace.sent,0)
        end)
    end)
    t.test("HTTPS response chunks share a thirty-second request deadline",function()
        simulate({delays={14,14,5}},function(response,e,trace)
            t.eq(response,nil); t.eq(e.code,"TIMEOUT"); t.ok(e.retryable)
            t.eq(trace.clock,30); t.ok(trace.read_budget<2)
        end)
    end)
    t.test("LuaSec read and write waits report timeout rather than certificate failure",function()
        for _,code in ipairs({"wantread","wantwrite"}) do
            simulate({handshake_error=code},function(response,e,trace)
                t.eq(response,nil); t.eq(e.code,"TIMEOUT"); t.eq(trace.sent,0)
            end)
        end
    end)
    t.test("TLS certificate and hostname failures still stop HTTP data transmission",function()
        for _,scenario in ipairs({{handshake_error="certificate verify failed"},{names={"other.invalid"}}}) do
            simulate(scenario,function(response,e,trace)
                t.eq(response,nil); t.eq(e.code,"TLS_VERIFY_FAILED"); t.eq(trace.sent,0)
            end)
        end
    end)
end
