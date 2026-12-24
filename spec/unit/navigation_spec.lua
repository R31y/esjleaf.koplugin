return function(t)
    local function with_plugin(fn)
        local names={"ui/widget/container/widgetcontainer","ui/uimanager","datastorage","esjleaf.services.application",
            "esjleaf.adapters.esj.client","esjleaf.infra.http","esjleaf.koreader.worker","esjleaf.ui.screens"}
        local old,timers={},{}
        for _,name in ipairs(names) do old[name]=package.loaded[name] end
        package.loaded[names[1]]={extend=function(_,value) return value end,new=function(_,value) return value end}
        package.loaded[names[2]]={scheduleIn=function(_,_,f) timers[#timers+1]=f end,unschedule=function() end}
        for i=3,8 do package.loaded[names[i]]={} end
        local ok,e=pcall(function() fn(assert(loadfile("main.lua"))(),timers) end)
        for _,name in ipairs(names) do package.loaded[name]=old[name] end
        assert(ok,e)
    end
    t.test("Preload prepares both directions, skips catalog headings and retains finished work",function()
        with_plugin(function(ESJ,timers)
            local entries={{kind="chapter",chapter_key="previous"},{kind="volume"},
                {kind="chapter",chapter_key="current"},{kind="volume"},{kind="chapter",chapter_key="next"}}
            local prepared,committed={},{}
            local reading={ready=function(_,_,selection) return committed[selection[1].chapter_key] end,
                prepare=function(_,_,selection,options)
                    t.ok(options.defer_commit and options.skip_cover_fetch)
                    local key=selection[1].chapter_key
                    prepared[#prepared+1]=key
                    if key=="next" then return nil,{code="PASSWORD_REQUIRED"} end
                    return {key=key,fresh={}}
                end,commit=function(_,publication) committed[publication.key]=publication; return true end}
            local screens={preferences=function() return {preload=1} end,
                task=function(_,f,done) f(); if done then done() end end}
            local p=setmetatable({ui={document={}},screens=screens,app={account=function() return {account_key="acct-a",auth_state="AUTHENTICATED"} end,run=function(_,_,f) return f() end}},{__index=ESJ})
            p.readingContext=function() return {book={entries=entries},first=3,last=3} end
            p.services=function() return {reading=reading,context={}} end
            p.guardContext=function() return true end
            p.syncService=function() end
            p:schedulePreload(); p:schedulePreload(); t.eq(#timers,1)
            table.remove(timers,1)()
            t.eq(table.concat(prepared,","),"next,previous"); t.ok(committed.previous)
            t.ok(not p.preloading)
            p:schedulePreload(); table.remove(timers,1)()
            t.eq(table.concat(prepared,","),"next,previous,next")
        end)
    end)
    t.test("Repeated end-of-book input waits for the active chapter request to finish",function()
        with_plugin(function(ESJ,timers)
            local calls,finish=0,nil
            local p=setmetatable({screens={reactivate=function() end,read=function(_,_,_,_,options) calls=calls+1; finish=options.on_complete end}},{__index=ESJ})
            p.readingContext=function() return {book={entries={{kind="chapter"},{kind="chapter"}}},last=1} end
            t.ok(p:openNeighbor(1,true)); t.ok(p:openNeighbor(1,true)); t.eq(calls,1)
            t.eq(#timers,0); finish()
            p:openNeighbor(1,true); t.eq(calls,2)
        end)
    end)
    t.test("Preload obeys the selected count including zero",function()
        for _,count in ipairs({0,1,3}) do
            with_plugin(function(ESJ,timers)
                local entries,prepared={},{}
                for i=1,9 do entries[i]={kind="chapter",chapter_key=tostring(i)} end
                local reading={ready=function() end,prepare=function(_,_,selection)
                    prepared[#prepared+1]=selection[1].chapter_key; return {fresh={}}
                end,commit=function() return true end}
                local p=setmetatable({ui={document={}},app={account=function() return {account_key="acct-a",auth_state="AUTHENTICATED"} end,run=function(_,_,fn) return fn() end},
                    screens={preferences=function() return {preload=count} end,
                        task=function(_,fn,done) fn(); if done then done() end end}},{__index=ESJ})
                p.readingContext=function() return {book={entries=entries},first=5,last=5} end
                p.services=function() return {reading=reading,context={}} end
                p.guardContext=function() return true end
                p.syncService=function() end
                p:schedulePreload(); table.remove(timers,1)()
                -- At most two chapters in each direction; an older stored 3 acts as 2.
                t.eq(#prepared,math.min(count,2)*2)
                if count==3 then t.eq(table.concat(prepared,","),"6,4,7,3") end
            end)
        end
    end)
    t.test("Preload stops at an expired login but continues past a chapter-specific failure",function()
        for _,code in ipairs({"AUTH_REQUIRED","PASSWORD_REQUIRED"}) do
            with_plugin(function(ESJ,timers)
                local entries,runs={},0
                for i=1,9 do entries[i]={kind="chapter",chapter_key=tostring(i)} end
                local reading={ready=function() end,prepare=function() return nil end,commit=function() return true end}
                local p=setmetatable({ui={document={}},app={account=function() return {account_key="acct-a",auth_state="AUTHENTICATED"} end,run=function() runs=runs+1; return nil,{code=code} end},
                    screens={preferences=function() return {preload=3} end,
                        task=function(_,fn,done) fn(); if done then done() end end}},{__index=ESJ})
                p.readingContext=function() return {book={entries=entries},first=5,last=5} end
                p.services=function() return {reading=reading,context={}} end
                p.guardContext=function() return true end
                p.syncService=function() end
                p:schedulePreload(); table.remove(timers,1)()
                t.eq(runs,code=="AUTH_REQUIRED" and 1 or 4,code)
            end)
        end
    end)
    t.test("Backward page turns cross chapters only at the first page or top of scroll",function()
        with_plugin(function(ESJ)
            local turns,switches=0,0
            local rolling={view={view_mode="page"},current_page=2,current_pos=40,
                onGotoViewRel=function() turns=turns+1; return true end}
            local p=setmetatable({ui={rolling=rolling}}, {__index=ESJ})
            p.openNeighbor=function(_,step,boundary)
                t.eq(step,-1); t.eq(boundary,true); switches=switches+1; return true
            end
            p:hookReader(); p:hookReader()
            rolling:onGotoViewRel(-1); t.eq(turns,1); t.eq(switches,0)
            rolling.current_page=1
            rolling:onGotoViewRel(-1); t.eq(switches,1); t.eq(turns,1)
            rolling:onGotoViewRel(1); t.eq(turns,2); t.eq(switches,1)
            rolling.view.view_mode="scroll"
            rolling:onGotoViewRel(-1); t.eq(turns,3); t.eq(switches,1)
            rolling.current_pos=0
            rolling:onGotoViewRel(-1); t.eq(switches,2); t.eq(turns,3)
        end)
    end)
    t.test("Backward chapter boundary requests the previous end instead of its saved position",function()
        with_plugin(function(ESJ)
            local options
            local p=setmetatable({screens={reactivate=function() end,read=function(_,_,_,_,value) options=value end}}, {__index=ESJ})
            p.readingContext=function() return {book={entries={{kind="chapter"},{kind="chapter"}}},first=2} end
            p.currentIndex=function() return 2 end
            p:openNeighbor(-1,true); t.eq(options.start_at_end,true)
            options.on_complete()
            p:openNeighbor(-1); t.eq(options.start_at_end,false)
        end)
    end)
end
