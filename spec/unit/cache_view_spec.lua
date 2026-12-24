return function(t)
    local function fixture(fn)
        local names={"ui/uimanager","ui/widget/inputdialog","ui/widget/infomessage","ui/widget/confirmbox","ui/trapper"}
        local saved,timers={},{}
        for _,name in ipairs(names) do saved[name]=package.loaded[name]; package.loaded[name]={} end
        package.loaded[names[1]].scheduleIn=function(_,_,callback) timers[#timers+1]=callback end
        local ok,e=pcall(function()
            local Screens=assert(loadfile("esjleaf/ui/screens.lua"))()
            local account={account_key="a"}
            local data={items={{book_id="1"}},fetched_at=os.time()-11*3600}
            local requests,renders,errors=0,0,0
            local app={account=function() return account end,readCache=function() return data end,
                cached=function() requests=requests+1; return nil,{code="TIMEOUT"} end}
            local screens=Screens.new{app=app}
            screens.task=function(_,callback) callback() end
            screens.error=function() errors=errors+1 end
            local function render(value,view)
                renders=renders+1
                view=view or {page=1}; view.books=value.items; screens.library=view; return view
            end
            fn(screens,timers,data,account,render,function() return requests,renders,errors end)
        end)
        for _,name in ipairs(names) do package.loaded[name]=saved[name] end
        assert(ok,e)
    end
    t.test("Eleven-hour caches render without requests and expired refresh failure preserves the view quietly",function()
        fixture(function(screens,timers,data,_,render,counts)
            local view=screens:cachedView("favorites","nil",function() end,render)
            t.eq(#timers,0); t.eq(counts(),0); t.eq(view.books[1].book_id,"1")
            data.fetched_at=os.time()-13*3600
            view=screens:cachedView("favorites","nil",function() end,render)
            t.eq(#timers,1); t.eq(counts(),0)
            table.remove(timers,1)()
            local requests,renders,errors=counts()
            t.eq(requests,1); t.eq(renders,2); t.eq(errors,0); t.eq(screens.library,view)
        end)
    end)
    t.test("Closed views, changed accounts and late results cannot restore an old screen",function()
        fixture(function(screens,timers,data,account,render,counts)
            data.fetched_at=0
            local view=screens:cachedView("list","1",function() end,render)
            view.closed=true; table.remove(timers,1)(); t.eq(counts(),0)
            screens:cachedView("list","1",function() end,render)
            account.account_key="b"; table.remove(timers,1)(); t.eq(counts(),0)
            account.account_key="a"
            screens:cachedView("list","1",function() end,render)
            local replacement={}
            screens.app.cached=function() screens.library=replacement; return {items={}} end
            table.remove(timers,1)(); t.eq(screens.library,replacement)
            local _,renders=counts(); t.eq(renders,3)
        end)
    end)
end
