return function(t)
    local App=require("esjleaf.services.application")
    local Util=require("esjleaf.domain.util")
    local function fixture()
        local values={}
        local store={
            get=function(_,k,d) return values[k] or d end,
            put=function(_,k,v) values[k]=Util.copy(v); return true end,
            remove=function(_,k) values[k]=nil; return true end,
        }
        local client={state={schema_version=1,origin="https://www.esjzone.cc",jar={},generation=1,remember=true}}
        function client:snapshot() return Util.copy(self.state) end
        function client:restore(state) self.state=Util.copy(state); return true end
        function client:logout() self.state.account=nil; self.state.remember=false; return true end
        local worker={run=function(_,fn) return fn() end,cancel=function() end}
        return App.new{root=".work/app-test",store=store,client=client,worker=worker},values
    end
    t.test("Application commits remembered sessions and isolates account stores",function()
        local app,values=fixture()
        local account={account_key="acct-a",display_name="Synthetic"}
        local value=app:run("test",function(c) c.state.account=account; return account end)
        t.eq(value.account_key,"acct-a"); t.eq(values["sessions/current"].account.account_key,"acct-a")
        t.ok(app:accountStore().root:match("accounts/acct%-a$"))
        t.ok(app:logout()); t.eq(values["sessions/current"],nil); t.eq(app:account(),nil)
    end)
    t.test("Application discards results after account generation changes",function()
        local app,values=fixture()
        local value,e=app:run("test",function(c)
            c.state.account={account_key="old"}; app.generation=app.generation+1; return "stale"
        end)
        t.eq(value,nil); t.eq(e.code,"CANCELLED"); t.eq(values["sessions/current"],nil)
    end)
    t.test("Application preserves offline account identity on expiry without credentials",function()
        local app,values=fixture()
        app.client.state.account={account_key="acct-a"}; t.ok(app:commitSession())
        local value,e=app:run("test",function(c)
            c.state.account.auth_state="EXPIRED"; c.state.jar={}
            return nil,{code="AUTH_REQUIRED",message="expired"}
        end)
        t.eq(value,nil); t.eq(e.code,"AUTH_REQUIRED")
        t.eq(values["sessions/current"].account.account_key,"acct-a")
        t.eq(values["sessions/current"].account.auth_state,"EXPIRED")
        t.eq(next(values["sessions/current"].jar),nil)
        t.ok(app:accountStore().root:match("accounts/acct%-a$"))
    end)
    t.test("Saved password renews an expired session once and logout forgets it",function()
        local app,values=fixture()
        local logins,calls=0,0
        app.client.state.account={account_key="acct-a"}; app.client.account=app.client.state.account
        function app.client:login(email,password)
            logins=logins+1
            return email=="a@x.invalid" and password=="pw" and {account_key="acct-a"} or nil
        end
        t.ok(app:saveCredentials("a@x.invalid","pw"))
        local value=app:run("test",function()
            calls=calls+1
            if calls==1 then return nil,{code="AUTH_REQUIRED"} end
            return "renewed"
        end)
        t.eq(value,"renewed"); t.eq(logins,1); t.eq(calls,2)
        calls=0
        local _,e=app:run("test",function() calls=calls+1; return nil,{code="AUTH_REQUIRED"} end)
        t.eq(e.code,"AUTH_REQUIRED"); t.eq(calls,2); t.eq(logins,2)
        app.client.account={account_key="acct-b"}
        calls=0
        app:run("test",function() calls=calls+1; return nil,{code="AUTH_REQUIRED"} end)
        t.eq(calls,1); t.eq(logins,2) -- another account's password never renews this session
        t.ok(app:logout()); t.eq(values["credentials/current"],nil); t.eq(app:credentials(),nil)
    end)
    t.test("Persistent cached pages are readable without a worker and remain account scoped",function()
        local app=fixture()
        local stores={a={},b={}}
        app.client.state.account={account_key="a"}
        app.accountStore=function(self)
            local data=stores[self:account().account_key]
            return {getCacheEntry=function(_,key) return data[key] and Util.copy(data[key]) end,
                putCacheEntry=function(_,key,_,value,fetched_at) data[key]={value=Util.copy(value),fetched_at=fetched_at}; return true end}
        end
        local calls=0
        t.ok(app:cached("favorites","nil",function() calls=calls+1; return {items={{book_id="42"}}} end))
        t.eq(calls,1)
        t.eq(app:readCache("favorites","nil").items[1].book_id,"42"); t.eq(calls,1)
        app.client.state.account={account_key="b"}
        t.eq(app:readCache("favorites","nil"),nil)
        local _,e=app:cached("favorites","nil",function()
            app.client.state.account={account_key="a"}; return {items={{book_id="private"}}}
        end)
        t.eq(e.code,"CANCELLED"); t.eq(next(stores.b),nil)
    end)
    t.test("Switching accounts closes the previous account store at once",function()
        local app=fixture()
        -- Like a forked task: the operation's client changes never leak into the parent directly.
        app.worker={run=function(_,fn)
            local saved=Util.copy(app.client.state)
            local result=fn()
            app.client.state=saved
            return result
        end,cancel=function() end}
        local closed={}
        app.account_store_factory=function(_,key) return {root=key,close=function() closed[#closed+1]=key end} end
        app.client.state.account={account_key="acct-a"}
        t.ok(app:accountStore())
        t.ok(app:run("test",function(c) c.state.account={account_key="acct-b"}; return true end))
        t.eq(closed[1],"acct-a")
        t.ok(app:accountStore()); t.eq(#closed,1)
        t.ok(app:run("test",function() return true end)); t.eq(#closed,1)
        t.ok(app:logout()); t.eq(closed[2],"acct-b")
    end)
end
