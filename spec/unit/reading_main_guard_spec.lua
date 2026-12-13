return function(t)
    t.test("main rejects stale reading callbacks before starting a new account request",function()
        local names={"ui/widget/container/widgetcontainer","ui/uimanager","datastorage","esjzone.services.application",
            "esjzone.adapters.esj.client","esjzone.infra.http","esjzone.koreader.worker","esjzone.ui.screens","ui/network/manager"}
        local previous={}
        for _,name in ipairs(names) do previous[name]=package.loaded[name] end
        local timers={}
        package.loaded[names[1]]={extend=function(_,definition) return definition end}
        package.loaded[names[2]]={scheduleIn=function(_,_,fn) timers[#timers+1]=fn end}
        for i=3,8 do package.loaded[names[i]]={} end
        package.loaded[names[9]]={isConnected=function() return true end}
        local success,message=pcall(function()
            local ESJ=assert(loadfile("main.lua"))()
            local snapshot={account={account_key="account-a"},generation=1}
            local observations,network_requests=0,0
            local sync={observe=function() observations=observations+1; return true end,
                syncBook=function() network_requests=network_requests+1; return {state="synced"} end}
            local app={client={snapshot=function() return snapshot end},run=function(_,_,fn) return fn() end,
                accountStore=function() return {root="root/"..snapshot.account.account_key} end}
            local plugin=setmetatable({app=app,screens={task=function(_,fn) fn() end,error=function() end}}, {__index=ESJ})
            plugin.syncService=function() return sync end
            local position={book_id="100",chapter_key="/forum/200/300.html",local_seq=1}
            plugin:onReadingIntent(position,"account-a",1)
            t.eq(observations,1); t.eq(#timers,1)
            snapshot={account={account_key="account-b"},generation=2}
            timers[1]()
            t.eq(network_requests,0,"queued old-account reading intent must not use new cookies")
            plugin:onReadingIntent(position,"account-a",1)
            t.eq(observations,1,"old account must not enqueue into new account")
            snapshot={account={account_key="account-a"},generation=3}
            plugin:onReadingIntent(position,"account-a",1)
            t.eq(observations,1,"same account with new session rejects an old callback")
            local first=plugin:readerPort()
            local suspended=false
            first.suspend=function() suspended=true end
            snapshot={account={account_key="account-b"},generation=4}
            local second=plugin:readerPort()
            t.ok(first~=second and suspended,"account switch must detach the old reader port")
            first.on_intent(position)
            t.eq(observations,1,"detached port callback must not enqueue a new-account event")
        end)
        for _,name in ipairs(names) do package.loaded[name]=previous[name] end
        assert(success,message)
    end)
    t.test("main reconnect flush sends durable pending chapters without inventing reading",function()
        local names={"ui/widget/container/widgetcontainer","ui/uimanager","datastorage","esjzone.services.application",
            "esjzone.adapters.esj.client","esjzone.infra.http","esjzone.koreader.worker","esjzone.ui.screens","ui/network/manager"}
        local previous={}
        for _,name in ipairs(names) do previous[name]=package.loaded[name] end
        local timers,connected={},true
        package.loaded[names[1]]={extend=function(_,definition) return definition end}
        package.loaded[names[2]]={scheduleIn=function(_,_,fn) timers[#timers+1]=fn end}
        for i=3,8 do package.loaded[names[i]]={} end
        package.loaded[names[9]]={isConnected=function() return connected end}
        local success,message=pcall(function()
            local ESJ=assert(loadfile("main.lua"))()
            local snapshot={account={account_key="account-a",auth_state="AUTHENTICATED"},generation=1}
            local values={
                ["publications/index"]={{book_id="100"},{book_id="200"},{book_id="100"}},
                ["outbox/100"]={chapter_key="/forum/1/2.html",status="pending"},
            }
            local store={get=function(_,key,default) local v=values[key]; if v==nil then return default end; return v end}
            store.keys=function(_,prefix)
                local ids={}
                for key in pairs(values) do
                    if key:sub(1,#prefix)==prefix then ids[#ids+1]=key:sub(#prefix+1) end
                end
                table.sort(ids); return ids
            end
            -- Typed reads over the same fixture map (outbox/<id>, progress/<id>).
            store.getOutbox=function(_,id) return values["outbox/"..id] end
            store.getProgress=function(_,id) return values["progress/"..id] end
            store.listOutboxBookIds=function(self) return self:keys("outbox/") end
            store.listProgressBookIds=function(self) return self:keys("progress/") end
            store.listPublicationBookIds=function()
                local ids={}
                for _,pub in ipairs(values["publications/index"] or {}) do ids[#ids+1]=pub.book_id end
                return ids
            end
            local requested,observations,worker_calls,events,notices={},0,0,{},0
            local after_request
            local sync={observe=function() observations=observations+1; return true end,
                syncBook=function(_,id) requested[#requested+1]=id; return {state="synced"} end}
            local app={client={snapshot=function() return snapshot end,capabilities={history_write="visit_chapter"}},
                run=function(_,_,fn)
                    worker_calls=worker_calls+1
                    local value,e=fn()
                    if after_request then after_request() end
                    return value,e
                end}
            local plugin=setmetatable({app=app,ui={},screens={dismissOverlays=function() end,task=function(_,fn,done) fn(); if done then done(true) end end,error=function() notices=notices+1 end,info=function() end},
                port={observe=function(_,_,event) events[#events+1]=event end}}, {__index=ESJ})
            plugin.syncService=function() return sync end
            plugin.services=function()
                return {store=store,context={account_key=snapshot.account.account_key,generation=snapshot.generation}}
            end
            local function drain()
                local queued=timers; timers={}
                for _,callback in ipairs(queued) do callback() end
            end
            plugin:onNetworkConnected()
            t.eq(#timers,1); t.eq(worker_calls,0,"network work must be deferred")
            drain()
            t.eq(worker_calls,1); t.eq(#requested,1); t.eq(requested[1],"100","only a durable pending book is sent")
            t.eq(observations,0,"network recovery cannot manufacture a reading intent")
            values["outbox/100"]=nil
            plugin:onNetworkConnected(); plugin:onResume(); plugin:onCloseDocument()
            t.eq(#timers,0,"no pending event means no work on connect/resume/close")
            t.eq(worker_calls,1); t.eq(observations,0)
            t.eq(events[1],"Resume"); t.eq(events[2],"CloseDocument")
            values["outbox/100"]={chapter_key="/forum/1/2.html",status="pending"}
            plugin:onNetworkConnected(); t.eq(#timers,1)
            snapshot={account={account_key="account-b",auth_state="AUTHENTICATED"},generation=2}
            drain()
            t.eq(worker_calls,1,"queued flush must be discarded after account switch")
            snapshot={account={account_key="account-a",auth_state="EXPIRED"},generation=3}
            plugin:onNetworkConnected(); plugin:onResume(); plugin:onCloseDocument(); drain()
            t.eq(worker_calls,1,"expired identity must not start a flush request")
            t.eq(observations,0,"expired recovery must preserve existing outbox without new intent")
            snapshot={account={account_key="account-a",auth_state="AUTHENTICATED"},generation=4}
            connected=false; plugin:onNetworkConnected(); drain()
            t.eq(worker_calls,1,"offline event must not start network work")
            connected=true; app.client.capabilities.history_write="unknown"
            plugin:onNetworkConnected(); drain()
            t.eq(worker_calls,1,"unverified history write cannot be flushed automatically")
            app.client.capabilities.history_write="visit_chapter"
            values["outbox/200"]={chapter_key="/forum/2/3.html",status="pending"}
            after_request=function()
                snapshot={account={account_key="account-b",auth_state="AUTHENTICATED"},generation=5}
            end
            plugin:onNetworkConnected(); drain()
            t.eq(worker_calls,2,"switch between two pending books must stop the second request")
            t.eq(#requested,2); t.eq(observations,0)
            after_request=nil
            snapshot={account={account_key="account-a",auth_state="AUTHENTICATED"},generation=6}
            sync.syncBook=function() return nil,{code="SYNC_CONFLICT"} end
            local before_failures=worker_calls
            plugin:onNetworkConnected(); drain(); plugin:onResume(); drain(); plugin:onCloseDocument(); drain()
            t.eq(notices,0,"background sync failures must not interrupt chapter changes")
            t.eq(worker_calls,before_failures+2,"each pending book should back off after its first failed attempt")
            t.eq(app.sync_status.state,"SYNC_CONFLICT"); t.ok(values["outbox/100"])
            plugin:flushPending(true); drain(); t.eq(notices,1,"explicit sync must still explain failures")
            local book_attempts=0
            sync.syncBook=function(_,id)
                book_attempts=book_attempts+1
                return {state=id=="100" and "pending_confirmation" or "synced"}
            end
            plugin:flushPending(true); drain()
            t.eq(book_attempts,2,"an unconfirmed book must not block other pending books")
            t.eq(app.sync_status.state,"pending_confirmation","batch result cannot hide an unconfirmed book")
            local overwritten={}
            sync.resolveLocal=function(_,id) overwritten[#overwritten+1]=id; return {state="synced"} end
            values["outbox/100"]=nil; values["outbox/200"]=nil
            values["progress/100"]={book_id="100",chapter_key="/forum/1/2.html",local_seq=7}
            values["progress/300"]={book_id="300",chapter_key="/forum/3/4.html",local_seq=8}
            app.sync_failures={["100"]={account_key="account-a",generation=6,retry_at=os.time()+3600}}
            plugin:overwriteLocalProgress(); plugin:overwriteLocalProgress()
            t.eq(#timers,1,"repeated taps must not queue duplicate batches"); drain()
            t.eq(table.concat(overwritten,","),"100,300","include saved positions without outboxes or downloads, never unread publications")
            t.eq(observations,0,"manual overwrite cannot manufacture new local reading")
            t.eq(plugin.sync_flushing,nil)
            overwritten={}; plugin:overwriteLocalProgress("300"); drain()
            t.eq(table.concat(overwritten,","),"300","per-book overwrite must not touch other books")
            -- A confirmed set sends exactly those books, even when another position exists now.
            overwritten={}; local done=0
            plugin:overwriteLocalProgress({["100"]=true},function() done=done+1 end); drain()
            t.eq(table.concat(overwritten,","),"100","a confirmed set must not grow"); t.eq(done,1)
            -- Nothing to send still reports completion (an open sync page redraws).
            values["outbox/100"]=nil; values["outbox/300"]=nil
            plugin:flushPending(true,false,nil,function() done=done+1 end); t.eq(done,2)
            overwritten={}; plugin:overwriteLocalProgress()
            snapshot={account={account_key="account-b",auth_state="AUTHENTICATED"},generation=7}; drain()
            t.eq(#overwritten,0,"queued manual overwrite must stop after account switch")
            t.eq(plugin.sync_flushing,nil)
        end)
        for _,name in ipairs(names) do package.loaded[name]=previous[name] end
        assert(success,message)
    end)
end
