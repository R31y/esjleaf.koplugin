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
    local function books(n,offset)
        local out={}
        for i=1,n do
            local id=tostring((offset or 0)+i)
            out[i]={book_id=id,cover_url="https://covers.invalid/"..id..".png"}
        end
        return out
    end
    t.test("Stored covers are not scheduled again",function()
        local bus=fake_bus()
        local covers=Covers.new{store=MemoryStore.new(),bus=bus}
        local list=books(2)
        covers:schedule(list,nil,function() end,"a"); bus:complete("1",true); bus:complete("2",true)
        t.eq(bus.submitted,2)
        covers:schedule(list,nil,function() error("nothing to repaint") end,"a"); t.eq(bus.submitted,2)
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
        t.eq(covers._failed["1"],1); t.eq(covers:inFlight(),0)
        -- A full bus is not a failure: the queue stops and waits for the next completion.
        local full=Covers.new{store=MemoryStore.new(),bus=fake_bus{refuse="IPC_BACKPRESSURE"}}
        full:schedule(books(3),nil,function() end,"a"); t.eq(full._failed["1"],nil); t.eq(full._failed["2"],nil)
        local idle=Covers.new{store=MemoryStore.new()}
        idle:schedule(books(1),nil,function() end,"a"); t.eq(idle:inFlight(),0)
    end)
    t.test("After stop(), finished covers are stored but nothing new starts",function()
        local bus=fake_bus()
        local covers=Covers.new{store=MemoryStore.new(),bus=bus,max_in_flight=1}
        covers:schedule(books(2),nil,function() error("no repaint after stop") end,"a")
        covers:stop(); bus:complete("1",true)
        t.eq(bus.submitted,1); t.ok(covers:token({book_id="1",cover_url="https://covers.invalid/1.png"}))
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
        t.eq(covers._failed["1"],nil); t.eq(bus.submitted,1,"a paused queue does not refill")
        bus.paused=false
        covers:resume(); t.eq(bus.submitted,2); t.eq(bus:ids(),"1")
        bus.paused=true
        bus:complete("1",false,nil,"NETWORK_OFFLINE"); t.eq(covers._failed["1"],nil); t.eq(#bus.jobs,0)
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
        t.eq(covers._failed["A"],nil,"an old page's failure is not counted on the new page")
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
        t.eq(covers._failed["1"],1); t.eq(covers._paused,false); t.eq(bus:ids(),"1","retried, not paused")
        bus:complete("1",true); t.eq(bus:ids(),"2")
        -- A lifecycle cancellation delivered after reconnect is dropped without pausing.
        bus:complete("2",false,nil,"CANCELLED"); t.eq(covers._failed["2"],nil); t.eq(covers._paused,false); t.eq(bus:ids(),"2")
    end)
    t.test("A site rate limit pauses the queue until Retry-After, without using attempts",function()
        local bus=fake_bus()
        local timers={}
        local covers=Covers.new{store=MemoryStore.new(),bus=bus,max_in_flight=1,
            schedule=function(delay,fn) timers[#timers+1]={delay=delay,fn=fn} end}
        covers:schedule(books(2),nil,function() end,"a")
        local job=bus:find("1"); table.remove(bus.jobs,1)
        job.cb(nil,{code="RATE_LIMITED",retryable=true,retry_after=30})
        t.eq(covers._failed["1"],nil); t.eq(#bus.jobs,0); t.eq(#timers,1); t.eq(timers[1].delay,30)
        covers:resume(); t.eq(#bus.jobs,0,"resume does not cut a rate limit short")
        covers:schedule(books(2),nil,function() end,"a"); t.eq(#bus.jobs,0,"nor does navigation")
        timers[1].fn(); t.eq(bus:ids(),"1")
    end)
    t.test("A full bus with nothing of ours running retries on a timer",function()
        local bus=fake_bus()
        local timers={}
        local covers=Covers.new{store=MemoryStore.new(),bus=bus,max_in_flight=1,
            schedule=function(_,fn) timers[#timers+1]=fn end}
        covers:schedule(books(1),nil,function() end,"a")
        local job=bus:find("1"); table.remove(bus.jobs,1)
        job.cb(nil,{code="IPC_BACKPRESSURE",retryable=true})
        t.eq(#bus.jobs,0); t.eq(#timers,1); t.eq(covers._failed["1"],nil)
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
end
