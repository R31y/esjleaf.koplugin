return function(t)
    local Covers=require("esjzone.services.covers")
    local CoverCodec=require("esjzone.infra.cover_codec")
    local Hash=require("esjzone.infra.hash")
    local MemoryStore=require("spec.helpers.memory_store")
    local fs=require("lfs")
    local serial=0
    -- A worker bus whose jobs complete when the test says so.
    local function fake_bus(opts)
        opts=opts or {}
        local bus={jobs={},submitted=0,paused=false}
        function bus:isPaused() return self.paused end
        function bus:submit(op,payload,options,cb)
            t.eq(op,"fetch_cover"); t.eq(options.lane,"cover")
            if opts.refuse then cb(nil,{code=opts.refuse,retryable=true}); return nil end
            if opts.on_submit then opts.on_submit(self) end
            self.submitted=self.submitted+1
            self.jobs[#self.jobs+1]={payload=payload,cb=cb}
            return "j"..self.submitted
        end
        function bus:find(id) for i,job in ipairs(self.jobs) do if job.payload.book_id==id then return job,i end end end
        function bus:ids()
            local out={}
            for _,job in ipairs(self.jobs) do out[#out+1]=job.payload.book_id end
            return table.concat(out,",")
        end
        function bus:complete(id,ok,url,code)
            local job,i=self:find(id); assert(job,"no job for "..id)
            table.remove(self.jobs,i)
            if not ok then return job.cb(nil,{code=code or "COVER_FETCH_FAILED"}) end
            if url=="" then return job.cb({book_id=id,cover_url="",missing=true}) end
            url=url or job.payload.url
            local bytes="zstd-"..id
            serial=serial+1; fs.mkdir(".work"); fs.mkdir(".work/cover-tests")
            local path=".work/cover-tests/sched-"..os.time().."-"..serial
            local f=assert(io.open(path,"wb")); f:write(bytes); f:close()
            job.cb({book_id=id,cover_url=url,cover_key=CoverCodec.key(url),variant="grid",w=2,h=3,bb_type=1,stride=2,
                decoded_bytes=6,zstd_bytes=#bytes,sha256=Hash.sha256(bytes),path=path})
        end
        return bus
    end
    local function failures(covers,id,url)
        return covers._failed[tostring(id).."\n"..tostring(url or ("https://covers.invalid/"..id..".png"))]
    end
    local function books(n,offset)
        local out={}
        for i=1,n do
            local id=tostring((offset or 0)+i)
            out[i]={book_id=id,cover_url="https://covers.invalid/"..id..".png"}
        end
        return out
    end
    t.test("A receipt submitted before clearAll is discarded and its staged file removed",function()
        local bus=fake_bus()
        local store=MemoryStore.new()
        local covers=Covers.new{store=store,bus=bus}
        covers:schedule(books(1),nil,function() end,"a")
        t.eq(bus.submitted,1)
        assert(covers:clearAll())
        local job=bus:find("1")
        local cb=job.cb
        local staged
        job.cb=function(result,err) staged=result and result.path; return cb(result,err) end
        bus:complete("1",true)
        t.eq(next(store.cover_blobs or {}),nil,"a pre-clear receipt recreated a cover")
        t.ok(staged and not fs.attributes(staged),"the discarded receipt's staged file was kept")
        t.eq(covers:token({book_id="1",cover_url="https://covers.invalid/1.png"}),nil)
    end)
    t.test("A cover lookup (unknown URL) brings the worker session up to date first; a known URL does not",function()
        local synced,at_submit=0,{}
        local bus=fake_bus{on_submit=function() at_submit[#at_submit+1]=synced end}
        local covers=Covers.new{store=MemoryStore.new(),bus=bus,ensure_session=function() synced=synced+1 end}
        covers:schedule({{book_id="1"},{book_id="2",cover_url="https://covers.invalid/2.png"}},nil,function() end,"a")
        t.eq(bus.submitted,2)
        local lookup_first=bus.jobs[1].payload.url==nil
        t.eq(synced,1,"exactly one sync, for the lookup")
        t.eq(at_submit[lookup_first and 1 or 2],1,"the session was synced before the lookup was submitted")
        t.eq(at_submit[lookup_first and 2 or 1],lookup_first and 1 or 0)
        -- ACCOUNT_CHANGED is a lifecycle rollover and must not charge a failed retry attempt.
        bus:complete("2",false,nil,"ACCOUNT_CHANGED")
        t.eq(failures(covers,"2"),nil,"ACCOUNT_CHANGED must not charge a cover failure attempt")
    end)
    t.test("Stored covers are not scheduled again",function()
        local bus=fake_bus()
        local covers=Covers.new{store=MemoryStore.new(),bus=bus}
        local list=books(2)
        covers:schedule(list,nil,function() end,"a"); bus:complete("1",true); bus:complete("2",true)
        t.eq(bus.submitted,2)
        local repainted={}
        covers:schedule(list,nil,function(ready) for id in pairs(ready) do repainted[id]=true end end,"a")
        t.eq(bus.submitted,2); t.ok(repainted["1"] and repainted["2"],"stored covers are painted, not fetched")
    end)
    t.test("A finished cover repaints only its own slot and the queue refills",function()
        local bus=fake_bus()
        local covers=Covers.new{store=MemoryStore.new(),bus=bus,max_in_flight=2}
        local updates={}
        covers:schedule(books(3),nil,function(ready) updates[#updates+1]=ready end,"a")
        t.eq(bus:ids(),"1,2")
        bus:complete("2",true) -- 1 is still running; 3 takes the free slot
        t.eq(#updates,1); t.ok(updates[1]["2"]); t.eq(updates[1]["1"],nil); t.eq(bus:ids(),"1,3")
        t.ok(covers:token({book_id="2",cover_url="https://covers.invalid/2.png"}))
    end)
    t.test("Visible covers finish before the next pages use slots",function()
        local bus=fake_bus()
        local covers=Covers.new{store=MemoryStore.new(),bus=bus,max_in_flight=4}
        local list=books(4)
        covers:schedule(list,{["1"]=1,["2"]=1,["3"]=2,["4"]=2},function() end,"a")
        t.eq(bus:ids(),"1,2","a spare slot must not bypass unfinished visible covers")
        bus:complete("1",true); t.eq(bus:ids(),"2")
        bus:complete("2",true); t.eq(bus:ids(),"3,4")
    end)
    t.test("A failing cover gets three attempts per page, and a new page starts over",function()
        local bus=fake_bus()
        local covers=Covers.new{store=MemoryStore.new(),bus=bus}
        local list={{book_id="9",cover_url="https://covers.invalid/9.png"}}
        covers:schedule(list,nil,function() end,"page-1")
        for _=1,3 do bus:complete("9",false) end
        t.eq(bus.submitted,3); t.eq(#bus.jobs,0)
        covers:schedule(list,nil,function() end,"page-1"); t.eq(bus.submitted,3)
        covers:schedule(list,nil,function() end,"page-2"); t.eq(bus.submitted,4)
    end)
    t.test("Unknown URLs are resolved by the worker and remembered, including books without covers",function()
        local bus=fake_bus()
        local store=MemoryStore.new()
        local covers=Covers.new{store=store,bus=bus}
        covers:schedule({{book_id="5"},{book_id="6"}},nil,function() end,"a")
        t.eq(bus:find("5").payload.url,nil)
        bus:complete("5",true,"https://covers.invalid/5.png"); bus:complete("6",true,"")
        t.eq(store.cover_urls["5"],"https://covers.invalid/5.png"); t.eq(store.cover_urls["6"],false)
        t.ok(covers:token({book_id="5"}))
        covers:schedule({{book_id="5"},{book_id="6"}},nil,function() end,"a"); t.eq(bus.submitted,2)
    end)
    t.test("A refused submission counts once and never recurses; without a worker nothing runs",function()
        local bus=fake_bus{refuse="COVER_FETCH_FAILED"}
        local covers=Covers.new{store=MemoryStore.new(),bus=bus}
        covers:schedule(books(1),nil,function() error("no repaint") end,"a")
        t.eq(failures(covers,"1"),1); t.eq(covers:inFlight(),0)
        -- A full bus is not a failure: the queue stops and waits for the next completion.
        local full=Covers.new{store=MemoryStore.new(),bus=fake_bus{refuse="IPC_BACKPRESSURE"}}
        full:schedule(books(3),nil,function() end,"a"); t.eq(failures(full,"1"),nil); t.eq(failures(full,"2"),nil)
        local idle=Covers.new{store=MemoryStore.new()}
        idle:schedule(books(1),nil,function() end,"a"); t.eq(idle:inFlight(),0)
    end)
    t.test("After stop(), finished covers are stored but nothing new starts",function()
        local bus=fake_bus()
        local covers=Covers.new{store=MemoryStore.new(),bus=bus,max_in_flight=1}
        covers:schedule(books(2),nil,function() error("no repaint after stop") end,"a")
        covers:stop(); bus:complete("1",true)
        t.eq(bus.submitted,1); t.ok(covers:token({book_id="1",cover_url="https://covers.invalid/1.png"}))
        -- Shelf under a detail, then exit: closing the detail must not revive the shelf.
        local b2=fake_bus()
        local c2=Covers.new{store=MemoryStore.new(),bus=b2,max_in_flight=1}
        local repaints=0
        c2:schedule(books(3),nil,function() repaints=repaints+1 end,"shelf")
        local open=true
        c2:schedule({{book_id="9",cover_url="https://covers.invalid/9.png"}},nil,function() end,"detail",function() return open end)
        c2:stop(); open=false; c2:wake()
        b2:complete("1",true)
        t.eq(b2.submitted,1); t.eq(repaints,0)
    end)
    t.test("A URL cache that cannot be written does not make the same lookup repeat",function()
        local bus=fake_bus()
        local store=MemoryStore.new()
        store.setCoverUrls=function() return nil,{code="DISK_FULL"} end
        local covers=Covers.new{store=store,bus=bus}
        local list={{book_id="5"},{book_id="6"}}
        covers:schedule(list,nil,function() end,"a")
        bus:complete("5",true,""); bus:complete("6",true,"https://covers.invalid/6.png")
        covers:schedule(list,nil,function() end,"a")
        t.eq(bus.submitted,2,"no new detail lookups after a failed URL write")
        t.ok(covers:token({book_id="6"}),"the cover itself is still stored")
    end)
    t.test("A closed view stops its queue; running covers are still stored",function()
        local bus=fake_bus()
        local covers=Covers.new{store=MemoryStore.new(),bus=bus,max_in_flight=1}
        local closed=false
        covers:schedule(books(3),nil,function() error("closed views are not repainted") end,"a",function() return not closed end)
        closed=true; bus:complete("1",true)
        t.eq(bus.submitted,1); t.ok(covers:token({book_id="1",cover_url="https://covers.invalid/1.png"}))
    end)
    t.test("Suspend and offline pause the queue without using attempts; resume continues",function()
        local bus=fake_bus()
        local covers=Covers.new{store=MemoryStore.new(),bus=bus,max_in_flight=1}
        covers:schedule(books(2),nil,function() end,"a")
        bus.paused=true
        bus:complete("1",false,nil,"SUSPENDED")
        t.eq(failures(covers,"1"),nil); t.eq(bus.submitted,1,"a paused queue does not refill")
        bus.paused=false
        covers:resume(); t.eq(bus.submitted,2); t.eq(bus:ids(),"1")
        bus.paused=true
        bus:complete("1",false,nil,"NETWORK_OFFLINE"); t.eq(failures(covers,"1"),nil); t.eq(#bus.jobs,0)
        bus.paused=false
        covers:resume(); bus:complete("1",true); t.eq(bus:ids(),"2")
    end)
    t.test("A completion delivered during submission cannot duplicate jobs or charge the wrong page",function()
        local older
        local bus
        bus=fake_bus{on_submit=function(self)
            if older then local id=older; older=nil; self:complete(id,false) end
        end}
        local covers=Covers.new{store=MemoryStore.new(),bus=bus,max_in_flight=4}
        covers:schedule({{book_id="A",cover_url="https://covers.invalid/A.png"}},nil,function() end,"page-1")
        older="A"
        covers:schedule(books(2),nil,function() end,"page-2") -- A's failure arrives inside this submit
        t.eq(bus:ids(),"1,2"); t.eq(bus.submitted,3)
        t.eq(failures(covers,"A"),nil,"an old page's failure is not counted on the new page")
    end)
    t.test("A corrupt stored cover is forgotten at once and deleted with the next stored cover",function()
        local bus=fake_bus()
        local store=MemoryStore.new()
        local covers=Covers.new{store=store,bus=bus}
        local real=CoverCodec.decode
        CoverCodec.decode=function() return nil,{code="ZSTD_CORRUPT",corrupt=true} end
        local ok,e=pcall(function()
            covers:schedule(books(1),nil,function() end,"a"); bus:complete("1",true)
            local token=assert(covers:token({book_id="1",cover_url="https://covers.invalid/1.png"}))
            local writes=store.writes
            t.eq(covers:image(token),nil); t.eq(store.writes,writes,"rendering never writes")
            t.eq(covers:token({book_id="1",cover_url="https://covers.invalid/1.png"}),nil)
            covers:schedule(books(2),nil,function() end,"a"); bus:complete("2",true)
            t.eq(store.cover_blobs[Hash.sha256("https://covers.invalid/1.png")],nil)
        end)
        CoverCodec.decode=real
        assert(ok,e)
    end)
    t.test("Anonymous detail lookups share one rate limit across cover jobs",function()
        local CoverJob=require("esjzone.worker.cover_job")
        local requests,clock=0,1000
        local http={request=function() requests=requests+1; return nil,{code="RATE_LIMITED",retryable=true,retry_after=30} end}
        local pacing={}
        local _,e=CoverJob.run(http,{book_id="1"},nil,pacing,function() return clock end)
        t.eq(e.code,"RATE_LIMITED"); t.eq(pacing.retry_until,1030)
        _,e=CoverJob.run(http,{book_id="2"},nil,pacing,function() return clock end)
        t.eq(e.code,"RATE_LIMITED"); t.eq(requests,1,"no request inside the Retry-After window")
        clock=1031
        CoverJob.run(http,{book_id="3"},nil,pacing,function() return clock end); t.eq(requests,2)
    end)
    t.test("A cover downloading when the page turns reaches the new page that shows it",function()
        local bus=fake_bus()
        local covers=Covers.new{store=MemoryStore.new(),bus=bus,max_in_flight=4}
        local page2={}
        covers:schedule(books(2),nil,function() error("page 1 is no longer current") end,"page-1")
        covers:schedule(books(2,1),nil,function(ready) for id in pairs(ready) do page2[#page2+1]=id end end,"page-2")
        t.eq(bus:ids(),"1,2,3","book 2 is not requested twice")
        bus:complete("2",true)
        t.eq(table.concat(page2,","),"2")
    end)
    t.test("One unreachable image host is an ordinary failure; the queue keeps going",function()
        local bus=fake_bus()
        local covers=Covers.new{store=MemoryStore.new(),bus=bus,max_in_flight=1}
        covers:schedule(books(2),nil,function() end,"a")
        bus:complete("1",false,nil,"NETWORK_OFFLINE") -- the bus itself is online
        t.eq(failures(covers,"1"),1); t.eq(covers._paused,false); t.eq(bus:ids(),"1","retried, not paused")
        bus:complete("1",true); t.eq(bus:ids(),"2")
        -- A lifecycle cancellation delivered after reconnect is dropped without pausing.
        bus:complete("2",false,nil,"CANCELLED"); t.eq(failures(covers,"2"),nil); t.eq(covers._paused,false); t.eq(bus:ids(),"2")
    end)
    t.test("A site rate limit pauses the queue until Retry-After, without using attempts",function()
        local bus=fake_bus()
        local timers,now={},500
        local covers=Covers.new{store=MemoryStore.new(),bus=bus,max_in_flight=1,clock=function() return now end,
            schedule=function(delay,fn) timers[#timers+1]={delay=delay,fn=fn} end}
        covers:schedule(books(2),nil,function() end,"a")
        local job=bus:find("1"); table.remove(bus.jobs,1)
        job.cb(nil,{code="RATE_LIMITED",retryable=true,retry_after=30})
        t.eq(failures(covers,"1"),nil); t.eq(#bus.jobs,0); t.eq(#timers,1); t.eq(timers[1].delay,30)
        covers:resume(); t.eq(#bus.jobs,0,"resume does not cut a rate limit short")
        covers:schedule(books(2),nil,function() end,"a"); t.eq(#bus.jobs,0,"nor does navigation")
        now=530; timers[1].fn(); t.eq(#bus.jobs,0,"a timer replaced by resume() does nothing")
        timers[#timers].fn(); t.eq(bus:ids(),"1")
    end)
    t.test("A full bus with nothing of ours running retries on a timer",function()
        local bus=fake_bus()
        local timers={}
        local covers=Covers.new{store=MemoryStore.new(),bus=bus,max_in_flight=1,
            schedule=function(_,fn) timers[#timers+1]=fn end}
        covers:schedule(books(1),nil,function() end,"a")
        local job=bus:find("1"); table.remove(bus.jobs,1)
        job.cb(nil,{code="IPC_BACKPRESSURE",retryable=true})
        t.eq(#bus.jobs,0); t.eq(#timers,1); t.eq(failures(covers,"1"),nil)
        timers[1](); t.eq(bus:ids(),"1")
    end)
    t.test("Closing a detail view resumes the shelf underneath and refreshes its slots",function()
        local bus=fake_bus()
        local covers=Covers.new{store=MemoryStore.new(),bus=bus,max_in_flight=1}
        local refreshed={}
        covers:schedule(books(3),nil,function(ready) for id in pairs(ready) do refreshed[id]=true end end,"shelf")
        local detail_open=true
        covers:schedule({{book_id="9",cover_url="https://covers.invalid/9.png"}},nil,function() end,"detail",
            function() return detail_open end)
        bus:complete("1",true) -- stored while the shelf was covered
        detail_open=false
        bus:complete("9",true)
        covers:wake()
        t.ok(refreshed["1"],"covers stored meanwhile are repainted"); t.eq(bus:ids(),"2")
    end)
    t.test("A late lookup result never overwrites a URL a listing reported meanwhile",function()
        local bus=fake_bus()
        local store=MemoryStore.new()
        local covers=Covers.new{store=store,bus=bus}
        covers:schedule({{book_id="5"}},nil,function() end,"a")
        covers:rememberUrls({["5"]="https://covers.invalid/5-new.png"})
        bus:complete("5",true,"")
        t.eq(store.cover_urls["5"],"https://covers.invalid/5-new.png")
    end)
    t.test("A cover stored before the next view registers is shown when it registers",function()
        local bus=fake_bus()
        local covers=Covers.new{store=MemoryStore.new(),bus=bus,max_in_flight=4}
        local first_open=true
        covers:schedule(books(2),nil,function() end,"shelf-a",function() return first_open end,"view-a")
        first_open=false -- the new shelf is built and shown; its queue registers 100 ms later
        bus:complete("2",true)
        local shown={}
        covers:schedule(books(2,1),nil,function(ready) for id in pairs(ready) do shown[id]=true end end,"shelf-b",nil,"view-b")
        t.ok(shown["2"],"the stored cover is painted on registration"); t.eq(bus:ids(),"1,3")
    end)
    t.test("The latest Retry-After deadline wins, also beyond five minutes",function()
        local bus=fake_bus()
        local now,timers=1000,{}
        local covers=Covers.new{store=MemoryStore.new(),bus=bus,max_in_flight=2,clock=function() return now end,
            schedule=function(delay,fn) timers[#timers+1]={at=now+delay,fn=fn} end}
        covers:schedule(books(2),nil,function() end,"a")
        local j1,j2=bus.jobs[1],bus.jobs[2]; bus.jobs={}
        j1.cb(nil,{code="RATE_LIMITED",retry_after=90}); j2.cb(nil,{code="RATE_LIMITED",retry_after=600})
        t.eq(#timers,1,"one timer"); t.eq(timers[1].at,1090)
        local function fire()
            local timer=table.remove(timers,1); now=timer.at; timer.fn()
        end
        fire(); t.eq(#bus.jobs,0,"not before the latest deadline"); t.eq(timers[1].at,1390)
        fire(); t.eq(#bus.jobs,0); t.eq(timers[1].at,1600)
        fire(); t.eq(bus:ids(),"1,2"); t.eq(failures(covers,"1"),nil)
    end)
    t.test("Worker cancellations from a disconnect use no attempts even after reconnect",function()
        local bus=fake_bus()
        local covers=Covers.new{store=MemoryStore.new(),bus=bus,max_in_flight=1}
        covers:schedule(books(1),nil,function() end,"a")
        local job=bus.jobs[1]; bus.jobs={}
        job.cb(nil,{code="NETWORK_OFFLINE",lifecycle=true}) -- bus already reconnected
        t.eq(failures(covers,"1"),nil); t.eq(bus:ids(),"1")
    end)
    t.test("A new cover URL for a book gets its own attempts",function()
        local bus=fake_bus()
        local covers=Covers.new{store=MemoryStore.new(),bus=bus,max_in_flight=1}
        local book={book_id="4",cover_url="https://covers.invalid/4-a.png"}
        covers:schedule({book},nil,function() end,"a")
        for _=1,3 do bus:complete("4",false) end
        t.eq(#bus.jobs,0)
        book.cover_url="https://covers.invalid/4-b.png"
        covers:schedule({book},nil,function() end,"a")
        t.eq(bus:find("4").payload.url,"https://covers.invalid/4-b.png")
    end)
    t.test("Closing stacked overlays hands the queue back view by view",function()
        local bus=fake_bus()
        local covers=Covers.new{store=MemoryStore.new(),bus=bus,max_in_flight=1}
        local open={shelf=true,all=true,detail=true}
        local function sched(list,name,page)
            covers:schedule(list,nil,function() end,name..":"..page,function() return open[name] end,name)
        end
        sched(books(1),"shelf",1); bus:complete("1",true)
        sched(books(1,10),"all",1); sched(books(1,20),"all",2) -- a page change keeps the shelf below
        bus:complete("11",true); bus:complete("21",true)
        sched({{book_id="30",cover_url="https://covers.invalid/30.png"}},"detail",1)
        open.detail=false; bus:complete("30",true); covers:wake()
        t.eq(covers._target.id,"all:2")
        open.all=false; covers:wake(); t.eq(covers._target.id,"shelf:1")
    end)
    t.test("The topmost view gets the queue whatever order views register in",function()
        local bus=fake_bus()
        local covers=Covers.new{store=MemoryStore.new(),bus=bus,max_in_flight=1}
        local depth={shelf=1,detail=2}
        local detail_open=true
        local shown={}
        covers:schedule({{book_id="9",cover_url="https://covers.invalid/9.png"}},nil,
            function(ready) for id in pairs(ready) do shown[id]=true end end,"detail",
            function() return detail_open end,"detail",function() return depth.detail end)
        -- The shelf's delayed registration (or a background refresh) arrives while the detail is on top.
        covers:schedule(books(2),nil,function() error("the covered shelf is not repainted") end,"shelf",nil,"shelf",
            function() return depth.shelf end)
        t.eq(bus:ids(),"9")
        bus:complete("9",true); t.ok(shown["9"],"the visible detail gets its cover")
        detail_open=false; covers:wake(); t.eq(bus:ids(),"1")
    end)
    t.test("A view that left its page is not restored as it was",function()
        local bus=fake_bus()
        local covers=Covers.new{store=MemoryStore.new(),bus=bus,max_in_flight=1}
        local page=1
        covers:schedule(books(1),nil,function() end,"shelf:1",function() return page==1 end,"shelf")
        local open=true
        covers:schedule({{book_id="9",cover_url="https://covers.invalid/9.png"}},nil,function() end,"detail",
            function() return open end,"detail")
        page=2; open=false -- the shelf turned its page; its new registration has not run yet
        bus:complete("1",true); covers:wake()
        t.eq(covers._target,nil); t.eq(bus.submitted,1,"nothing from the outdated page")
    end)
    t.test("A rate limit kept by the shared bus also holds a new screen's queue",function()
        local bus=fake_bus()
        local deadline=0
        bus.coverRetryUntil=function() return deadline end
        bus.noteCoverRetryUntil=function(_,v) deadline=math.max(deadline,v) end
        local now,timers=1000,{}
        local first=Covers.new{store=MemoryStore.new(),bus=bus,clock=function() return now end,
            schedule=function(d,fn) timers[#timers+1]={at=now+d,fn=fn} end}
        first:schedule(books(1),nil,function() end,"a")
        local job=bus.jobs[1]; bus.jobs={}
        job.cb(nil,{code="RATE_LIMITED",retry_after=600,cover_retry_until=1600})
        t.eq(deadline,1600)
        first:stop()
        local second=Covers.new{store=MemoryStore.new(),bus=bus,clock=function() return now end,
            schedule=function(d,fn) timers[#timers+1]={at=now+d,fn=fn} end}
        second:schedule(books(1),nil,function() end,"b")
        t.eq(#bus.jobs,0,"a new screen respects the deadline"); t.eq(timers[#timers].at,1300)
        -- The device slept past the deadline: resuming continues at once, without waiting for timers.
        now=1700; second:resume(); t.eq(bus:ids(),"1")
        -- A timer firing after stop() does not re-arm.
        local before=#timers
        timers[1].fn(); t.eq(#timers,before)
    end)
    t.test("Books sharing one cover URL are all repainted when it is stored",function()
        local bus=fake_bus()
        local covers=Covers.new{store=MemoryStore.new(),bus=bus,max_in_flight=1}
        local shown={}
        local url="https://covers.invalid/shared.png"
        covers:schedule({{book_id="1",cover_url=url},{book_id="5",cover_url=url}},nil,
            function(ready) for id in pairs(ready) do shown[id]=true end end,"a")
        bus:complete("1",true)
        t.ok(shown["1"] and shown["5"]); t.eq(bus.submitted,1)
    end)
    t.test("A covered view keeps its snapshot and is served again once uncovered",function()
        local bus=fake_bus()
        local covers=Covers.new{store=MemoryStore.new(),bus=bus,max_in_flight=1}
        local covered=false
        local shown={}
        covers:schedule(books(2),nil,function(ready) for id in pairs(ready) do shown[id]=true end end,"detail",nil,"detail",
            function() return covered and 0 or 1 end)
        covered=true -- e.g. a new root or ReaderUI on top
        bus:complete("1",true)
        t.eq(covers._target,nil); t.eq(#bus.jobs,0,"no work behind a fullscreen window")
        covered=false; covers:wake()
        t.ok(shown["1"],"the uncovered view repaints the cover stored meanwhile"); t.eq(bus:ids(),"2")
        -- All views covered: no recursion, nothing runs.
        covered=true; bus:complete("2",true); covers:wake(); t.eq(covers._target,nil)
    end)
    t.test("Timers exist only while covers are wanted and are cancelled on stop and resume",function()
        local bus=fake_bus()
        local deadline=0
        bus.coverRetryUntil=function() return deadline end
        local now,timers,cancelled=1000,{},{}
        local covers=Covers.new{store=MemoryStore.new(),bus=bus,clock=function() return now end,
            schedule=function(d,fn) timers[#timers+1]={at=now+d,fn=fn} end,
            unschedule=function(fn) cancelled[fn]=true end}
        deadline=1600
        local stored=Covers.new{store=MemoryStore.new(),bus=fake_bus()}
        t.eq(stored and #timers,0)
        covers:schedule({},nil,function() end,"empty")
        t.eq(#timers,0,"a view without missing covers arms no timer during a rate limit")
        covers:schedule(books(1),nil,function() end,"a")
        t.eq(#timers,1); t.eq(timers[1].at,1300)
        -- Asleep for 590 of the 600 seconds: resume() re-arms for the 10 seconds left.
        now=1590; covers:resume()
        t.ok(cancelled[timers[1].fn],"the old timer is unscheduled"); t.eq(timers[2].at,1600)
        covers:stop(); t.ok(cancelled[timers[2].fn],"stop() unschedules")
    end)
    t.test("A refused submission with nothing running retries once on a timer",function()
        local refuse=true
        local bus=fake_bus()
        local submit=bus.submit
        bus.submit=function(self,op,payload,options,cb)
            if refuse then cb(nil,{code="WORKER_SPAWN_FAILED",retryable=true}); return nil end
            return submit(self,op,payload,options,cb)
        end
        local timers={}
        local covers=Covers.new{store=MemoryStore.new(),bus=bus,max_in_flight=1,schedule=function(_,fn) timers[#timers+1]=fn end}
        covers:schedule(books(1),nil,function() end,"a")
        t.eq(#timers,1); t.eq(failures(covers,"1"),1)
        refuse=false; timers[1](); t.eq(bus:ids(),"1")
    end)
    t.test("While ReaderUI opens nothing new starts; release re-evaluates, and a stuck hold expires",function()
        local bus=fake_bus()
        local timers={}
        local covers=Covers.new{store=MemoryStore.new(),bus=bus,max_in_flight=1,schedule=function(d,fn) timers[#timers+1]={d=d,fn=fn} end}
        covers:schedule(books(2),nil,function() end,"shelf")
        covers:hold()
        bus:complete("1",true)
        t.eq(#bus.jobs,0,"no new download while the reader is opening")
        covers:wakeSoon(); covers:resume(); covers:painted("shelf"); t.eq(#bus.jobs,0)
        covers:release(); timers[#timers].fn(); t.eq(bus:ids(),"2")
        covers:hold(5); local expiry=timers[#timers]; t.eq(expiry.d,5)
        expiry.fn(); t.eq(covers._held,false,"a hold that is never released ends")
    end)
    t.test("Painting a registered view that is not served wakes the queue once",function()
        local bus=fake_bus()
        local wakes={}
        local covers=Covers.new{store=MemoryStore.new(),bus=bus,max_in_flight=1,schedule=function(_,fn) wakes[#wakes+1]=fn end}
        local covered=true
        covers:schedule(books(1),nil,function() end,"shelf",nil,"shelf",function() return covered and 0 or 1 end)
        t.eq(#bus.jobs,0)
        covers:painted("unregistered"); t.eq(#wakes,0)
        covered=false; covers:painted("shelf"); covers:painted("shelf"); t.eq(#wakes,1,"coalesced")
        wakes[1](); t.eq(bus:ids(),"1")
        covers:painted("shelf"); t.eq(#wakes,1,"the served view does not wake again")
    end)
    t.test("Covers switched off drop retained views; a covered view is not repainted",function()
        local bus=fake_bus()
        local covers=Covers.new{store=MemoryStore.new(),bus=bus,max_in_flight=1}
        local covered=false
        local repaints=0
        covers:schedule(books(2),nil,function() repaints=repaints+1 end,"shelf",nil,"shelf",function() return covered and 0 or 1 end)
        covered=true; bus:complete("1",true)
        t.eq(repaints,0,"a cover stored while covered is painted on uncover, not now")
        covered=false; covers:wake(); t.eq(repaints,1); t.eq(bus:ids(),"2")
        covers:setEnabled(false); bus:complete("2",true); covers:wake()
        t.eq(#bus.jobs,0); t.eq(next(covers._views),nil)
    end)
    t.test("A backpressure stall cancelled while covered does not block the view later",function()
        local bus=fake_bus()
        local covers=Covers.new{store=MemoryStore.new(),bus=bus,max_in_flight=1,schedule=function() end}
        local covered=false
        covers:schedule(books(1),nil,function() end,"shelf",nil,"shelf",function() return covered and 0 or 1 end)
        local job=bus.jobs[1]; bus.jobs={}
        job.cb(nil,{code="IPC_BACKPRESSURE",retryable=true})
        t.eq(covers._stalled,true)
        covered=true; covers:wake(); covered=false; covers:wake()
        t.eq(bus:ids(),"1")
    end)
    t.test("A cover stored while held is painted on release for the same view",function()
        local bus=fake_bus()
        local timers,cancelled={},{}
        local covers=Covers.new{store=MemoryStore.new(),bus=bus,max_in_flight=1,
            schedule=function(d,fn) if d==0 then fn() else timers[#timers+1]=fn end end,
            unschedule=function(fn) cancelled[fn]=true end}
        local shown={}
        covers:schedule(books(2),nil,function(ready) for id in pairs(ready) do shown[id]=true end end,"shelf")
        local snapshot=covers._target
        covers:hold()
        local watchdog=covers._hold_cb
        bus:complete("1",true); t.eq(shown["1"],nil,"not painted while held"); t.eq(#bus.jobs,0)
        covers:release()
        t.ok(covers._target==snapshot,"the same snapshot is served"); t.ok(shown["1"],"painted once released")
        t.ok(cancelled[watchdog],"release cancels the watchdog"); t.eq(bus:ids(),"2")
    end)
    t.test("A resume delivered during a hold is recorded; dispatch waits for release",function()
        local bus=fake_bus()
        local covers=Covers.new{store=MemoryStore.new(),bus=bus,max_in_flight=2,schedule=function(d,fn) if d==0 then fn() end end}
        covers:schedule(books(3),nil,function() end,"shelf")
        covers:hold()
        bus.paused=true; bus:complete("1",false,nil,"SUSPENDED")
        t.eq(covers._paused,true)
        bus.paused=false; covers:resume()
        t.eq(covers._paused,false,"recorded while held"); t.eq(bus:ids(),"2","no new submission while held")
        covers:release(); t.eq(bus:ids(),"2,1","the cancelled cover is fetched again first")
    end)
    t.test("Covers switched off are not switched on again by a registration",function()
        local bus=fake_bus()
        local covers=Covers.new{store=MemoryStore.new(),bus=bus}
        covers:setEnabled(false)
        covers:schedule(books(1),nil,function() end,"shelf")
        t.eq(#bus.jobs,0); t.eq(covers:isEnabled(),false)
        covers:setEnabled(true); covers:schedule(books(1),nil,function() end,"shelf"); t.eq(bus:ids(),"1")
    end)
    t.test("No hold without registered views",function()
        local timers={}
        local covers=Covers.new{store=MemoryStore.new(),bus=fake_bus(),schedule=function(_,fn) timers[#timers+1]=fn end}
        covers:hold(); t.eq(#timers,0); t.eq(covers._held,nil)
    end)
end
