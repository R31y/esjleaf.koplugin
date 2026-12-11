return function(t)
    local Epub=require("esjzone.infra.epub")
    local Reading=require("esjzone.services.reading")
    local Download=require("esjzone.services.download")
    local Util=require("esjzone.domain.util")
    local serial=0
    local function fixture()
        serial=serial+1
        local root=".work/test-removal/"..os.time().."-"..math.floor(os.clock()*1000000).."-"..serial
        local store=require("spec.helpers.memory_store").new{root=root}
        local data=store.data
        local entries={}
        for i=1,3 do entries[i]={kind="chapter",chapter_key="/forum/1/"..i..".html",title="Chapter "..i} end
        local client={chapter=function(_,entry) return {xhtml="<p>"..entry.title.."</p>",asset_refs={},completeness="complete"} end}
        local reading=Reading.new{root=root,store=store,client=client}
        local book={book_id="1",title="Synthetic removal"}
        local pub=assert(reading:prepare(book,entries))
        local other=assert(reading:prepare({book_id="2",title="Untouched"},{entries[1]}))
        assert(Epub.atomicWrite(pub.epub_path..".annotation-test","original annotations"))
        store:saveProgress{book_id="1",chapter_key=entries[1].chapter_key,xpointer="saved"}
        store:saveOutbox{book_id="1",event_id="e",chapter_key=entries[1].chapter_key}
        store:saveDownloadJob{job_id="j2",book_id="2",selected_chapters={entries[1]},completed={},failed={}}
        store:saveDownloadJob{job_id="j1",book_id="1",selected_chapters=entries,completed={},failed={}}
        client.chapter=function() error("removal must not access the network") end
        return Download.new{store=store,reading=reading,account_key="synthetic"},data,pub,other,entries,store
    end
    t.test("Deleting selected chapters rebuilds a multi-chapter EPUB and preserves other downloads and progress",function()
        local downloads,_,pub,other,entries,store=fixture()
        local plan=assert(downloads:prepareRemoval({["1"]={[entries[2].chapter_key]=true}}))
        t.ok(Epub.exists(pub.epub_path),"planning must not remove originals")
        t.ok(downloads:commitRemoval(plan)); t.ok(not Epub.exists(pub.epub_path)); t.ok(Epub.exists(other.epub_path))
        t.ok(Epub.exists(pub.epub_path..".annotation-test"))
        t.eq(store:getProgress("1").xpointer,"saved"); t.ok(store:getOutbox("1"))
        t.eq(#store:listDownloadJobs(),1); t.eq(store:listDownloadJobs()[1].book_id,"2")
        local remaining=assert(downloads.reading:ready({book_id="1"},{entries[1],entries[3]}))
        t.eq(#remaining.entries,2)
        for _,item in ipairs(store:listPublications()) do
            if item.book_id=="1" then for _,entry in ipairs(item.entries) do t.ok(entry.chapter_key~=entries[2].chapter_key) end end
        end
        local remove_all=assert(downloads:prepareRemoval({["1"]={[entries[1].chapter_key]=true,[entries[3].chapter_key]=true}}))
        t.ok(downloads:commitRemoval(remove_all)); t.eq(#store:listPublications(),1); t.ok(Epub.exists(other.epub_path))
    end)
    t.test("Missing cached remainder, changed indexes and another account cannot delete an original EPUB",function()
        local downloads,_,pub,_,entries,store=fixture()
        local selection={["1"]={[entries[2].chapter_key]=true}}
        local plan=assert(downloads:prepareRemoval(selection))
        local foreign=Util.copy(plan); foreign.account_key="other"
        local _,e=downloads:commitRemoval(foreign); t.eq(e.code,"ACCOUNT_CHANGED"); t.ok(Epub.exists(pub.epub_path))
        local changed=store:listDownloadJobs()[1]; changed.state="PAUSED"; store:saveDownloadJob(changed)
        _,e=downloads:commitRemoval(plan); t.eq(e.code,"LIBRARY_CHANGED"); t.ok(Epub.exists(pub.epub_path))
        store:removeChapterBlob("1",entries[1].chapter_key)
        local missing,me=downloads:prepareRemoval(selection)
        t.eq(missing,nil); t.eq(me.code,"NOT_CACHED"); t.ok(Epub.exists(pub.epub_path))
    end)
    t.test("Removing jobs after a failed read writes nothing",function()
        local writes=0
        local store={listDownloadJobs=function() return nil,{code="STORAGE_BUSY",retryable=true} end,
            retainDownloadJobs=function() writes=writes+1; return true end}
        local downloads=Download.new{store=store,reading={root="unused"},account_key="synthetic"}
        local ok,e=downloads:retain(function() return true end)
        t.eq(ok,nil); t.eq(e.code,"STORAGE_BUSY"); t.eq(writes,0)
        store=require("spec.helpers.memory_store").new()
        store:saveDownloadJob{job_id="b",state="PAUSED"}; store:saveDownloadJob{job_id="a",state="READY"}
        downloads=Download.new{store=store,reading={root="unused"},account_key="synthetic"}
        t.ok(downloads:retain(function(j) return j.state~="READY" end))
        t.eq(#store:listDownloadJobs(),1); t.eq(store:listDownloadJobs()[1].job_id,"b")
    end)
    t.test("A 100-chapter download fetches each chapter once and verifies the cache once (O(N))",function()
        local store=require("spec.helpers.memory_store").new()
        local fetches,verifies,lost=0,0,{}
        local reading={root="unused",
            fetch=function(_,_,entry) fetches=fetches+1; lost[entry.chapter_key]=nil; return {content_revision="r"} end,
            cached=function(_,_,key) verifies=verifies+1; if lost[key] then return nil end; return {path="p"} end,
            prepare=function(_,book) return {book_id=book.book_id,epub_path="/x/"..book.book_id..".epub",entries={}} end,
            commit=function() return true end}
        local downloads=Download.new{store=store,reading=reading,account_key="synthetic"}
        local entries={}
        for i=1,100 do entries[i]={chapter_key="/forum/9/"..i..".html",title="C"..i} end
        local job=assert(downloads:enqueue({book={book_id="9",title="Long"},entries=entries}))
        local steps=0
        while job.state~="READY" do
            job=assert(downloads:step(job)); assert(downloads:commitStep(job)); steps=steps+1
            assert(steps<=110,"download did not finish")
        end
        t.eq(fetches,100); t.eq(verifies,100)
        -- A chapter whose cache vanished is found by the single pre-build check and fetched again.
        local stored=store:getDownloadJob(job.job_id)
        t.eq(stored.state,"READY"); t.eq(stored.completed[entries[50].chapter_key],"r")
        local again=assert(downloads:enqueue({book={book_id="10",title="Other"},entries=entries}))
        fetches,verifies=0,0
        for _=1,100 do again=assert(downloads:step(again)); assert(downloads:commitStep(again)) end
        t.eq(fetches,100); t.eq(verifies,0)
        lost[entries[7].chapter_key]=true
        again=assert(downloads:step(again)); assert(downloads:commitStep(again))
        t.eq(again.state,"FETCH_CHAPTERS"); t.eq(verifies,100)
        t.eq(store:getDownloadJob(again.job_id).completed[entries[7].chapter_key],nil)
        again=assert(downloads:step(again)); assert(downloads:commitStep(again))
        t.eq(fetches,101)
        again=assert(downloads:step(again)); assert(downloads:commitStep(again))
        t.eq(again.state,"READY"); t.eq(verifies,200)
    end)
end
