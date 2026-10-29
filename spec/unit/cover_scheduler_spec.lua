return function(t)
    local function fake_cache(impl)
        impl.peek=impl.cached
        impl.verification=function(self,book)
            local path=self:cached(book)
            return path and {path=path}
        end
        impl.accept=function(_,_,receipt) return receipt and receipt.path end
        return impl
    end
    local function run_test(fn)
        local names={"ui/uimanager","ui/widget/inputdialog","ui/widget/infomessage","ui/widget/confirmbox","ui/trapper","ffi/util"}
        local old,jobs,writes={}, {},{}
        for _,name in ipairs(names) do old[name]=package.loaded[name] end
        for i=1,5 do package.loaded[names[i]]={} end
        package.loaded[names[1]].scheduleIn=function() end
        local started=0
        package.loaded[names[6]]={runInSubProcess=function(task)
            started=started+1; jobs[started]={done=true}; task(nil,started); return started,started
        end,writeToFD=function(fd,value) writes[fd]=value end,
            isSubProcessDone=function(id) return jobs[id].done end,readAllFromFD=function(fd) return writes[fd] end}
        local ok,e=pcall(function() fn(assert(loadfile("esjzone/ui/screens.lua"))(),jobs,function() return started end) end)
        for _,name in ipairs(names) do package.loaded[name]=old[name] end
        assert(ok,e)
    end
    t.test("Warm cover scheduling performs no disk validation or worker work",function()
        run_test(function(Screens,_,started)
            local s=Screens.new{app={client={}}}
            s.preferences=function() return {} end
            s.coverURLs=function() return {} end
            s.coverService=function() return {peek=function() return "verified.png" end,
                cached=function() error("scheduler must not read cached files") end} end
            local books={}
            for i=1,36 do books[i]={book_id=tostring(i),cover_url="https://covers.invalid/"..i..".png"} end
            s:loadCovers(books,{page=1,refresh=function() error("no repaint needed") end})
            t.eq(started(),0)
        end)
    end)
    t.test("Cover completions update only completed IDs instead of rebuilding the view",function()
        run_test(function(Screens)
            local ready,changed={},nil
            local s=Screens.new{app={client={},store={put=function() return true end}}}
            s.preferences=function() return {} end
            s.coverURLs=function() return {} end
            s.coverService=function() return fake_cache{cached=function(_,book) return ready[book.book_id] end,
                fetch=function(_,books) ready[books[1].book_id]="cover.png" end} end
            s:loadCovers({{book_id="1",cover_url="https://covers.invalid/1.png"}},
                {refresh=function() error("cover completion rebuilt the whole page") end,
                    refreshCovers=function(_,ids) changed=ids end})
            s:pollCovers(); t.ok(changed["1"]); t.eq(changed["2"],nil)
        end)
    end)
    t.test("Cover failure retries without restarting the application",function()
        run_test(function(Screens,_,started)
            local attempts,ready,urls=0,{},{}
            local s=Screens.new{app={client={},store={put=function() return true end}}}
            s.preferences=function() return {cover_concurrency=2} end
            s.coverURLs=function() return urls end
            s.coverService=function() return fake_cache{
                cached=function(_,book) return ready[book.book_id] end,
                fetch=function(_,books) attempts=attempts+1; if attempts>1 then ready[books[1].book_id]="cover.png" end end,
            } end
            local view={refresh=function() end}
            s:loadCovers({{book_id="1",cover_url="https://covers.invalid/1.png"}},view)
            s:pollCovers(); t.eq(started(),2)
            s:pollCovers(); t.ok(ready["1"]); t.eq(next(s.cover_jobs),nil)
            t.eq(s.cover_failed["1"],nil)
        end)
    end)
    t.test("Cover queue fills free slots while a slower download is still running",function()
        run_test(function(Screens,jobs,started)
            local ready={}
            local s=Screens.new{app={client={},store={put=function() return true end}}}
            s.preferences=function() return {cover_concurrency=2} end
            s.coverURLs=function() return {} end
            s.coverService=function() return fake_cache{cached=function(_,book) return ready[book.book_id] end,
                fetch=function(_,books) ready[books[1].book_id]="cover.png" end} end
            local books={}
            for i=1,3 do books[i]={book_id=tostring(i),cover_url="https://covers.invalid/"..i..".png"} end
            s:loadCovers(books,{refresh=function() end}); t.eq(started(),2)
            jobs[1].done=false
            s:pollCovers(); t.eq(started(),3); t.ok(s.cover_jobs["1"])
        end)
    end)
    t.test("Visible-page covers finish before the next two pages can consume slots",function()
        run_test(function(Screens,jobs,started)
            local ready,order={},{}
            local s=Screens.new{app={client={},store={put=function() return true end}}}
            s.preferences=function() return {cover_concurrency=4} end
            s.coverURLs=function() return {} end
            s.coverService=function() return fake_cache{cached=function(_,book) return ready[book.book_id] end,
                fetch=function(_,books) local id=books[1].book_id; order[#order+1]=id; ready[id]="cover.png" end} end
            local books,priorities={},{}
            for i=1,6 do books[i]={book_id=tostring(i),cover_url="https://covers.invalid/"..i..".png"}; priorities[tostring(i)]=math.ceil(i/2) end
            s:loadCovers(books,{page=1,refresh=function() end},nil,priorities)
            t.eq(started(),2); jobs[2].done=false
            s:pollCovers(); t.eq(started(),2,"a spare slot must not bypass unfinished visible covers")
            jobs[2].done=true; s:pollCovers(); t.eq(started(),4)
            s:pollCovers(); t.eq(started(),6); t.eq(table.concat(order,","),"1,2,3,4,5,6")
        end)
    end)
    t.test("Changing pages reprioritizes queued covers without retrying permanently broken ones forever",function()
        run_test(function(Screens,jobs,started)
            local ready={}
            local s=Screens.new{app={client={},store={put=function() return true end}}}
            s.preferences=function() return {cover_concurrency=2} end
            s.coverURLs=function() return {} end
            s.coverService=function() return fake_cache{cached=function(_,book) return ready[book.book_id] end,
                fetch=function(_,books) if books[1].book_id~="broken" then ready[books[1].book_id]="cover.png" end end} end
            local a={book_id="old",cover_url="https://covers.invalid/a.png"}
            local b={book_id="new",cover_url="https://covers.invalid/b.png"}
            local c={book_id="broken",cover_url="https://covers.invalid/c.png"}
            local view={page=1,refresh=function() end}
            s:loadCovers({a,b},view,nil,{old=1,new=2}); jobs[1].done=false
            view.page=2; s:loadCovers({b,c},view,nil,{new=1,broken=2})
            t.eq(started(),2); t.ok(s.cover_jobs.new)
            jobs[1].done=true
            for _=1,5 do s:pollCovers() end
            t.eq(s.cover_failed.broken,3); t.eq(started(),5); t.eq(next(s.cover_jobs),nil)
        end)
    end)
    t.test("Thumbnail repaints cannot cancel the current library page's cover queue",function()
        local names={"ui/widget/container/centercontainer","ui/widget/container/framecontainer","ui/geometry",
            "ui/widget/horizontalgroup","ui/uimanager","ui/widget/verticalgroup","ui/widget/button","esjzone.ui.kit","esjzone.ui.shell"}
        local saved,timers={},{}
        for _,name in ipairs(names) do saved[name]=package.loaded[name]; package.loaded[name]={} end
        package.loaded["esjzone.ui.shell"]={extend=function(_,value) return value end}
        package.loaded["ui/uimanager"]={scheduleIn=function(_,_,fn) timers[#timers+1]=fn end}
        local ok,e=pcall(function()
            local Library=assert(loadfile("esjzone/ui/library.lua"))()
            local loaded={}
            local view=setmetatable({page=1,books={{book_id="1"},{book_id="2"}},page_size=1,render_generation=1,
                on_load_covers=function(books) loaded[#loaded+1]=books[1].book_id end},{__index=Library})
            view:queueCovers(); view.render_generation=2; table.remove(timers,1)()
            t.eq(loaded[1],"1")
            view:queueCovers(); view.page=2; view:queueCovers(); view.render_generation=3
            table.remove(timers,1)(); table.remove(timers,1)()
            t.eq(#loaded,2); t.eq(loaded[2],"2")
        end)
        for _,name in ipairs(names) do package.loaded[name]=saved[name] end
        assert(ok,e)
    end)
end
