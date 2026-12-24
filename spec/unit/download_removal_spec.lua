return function(t)
    local Epub=require("esjleaf.infra.epub")
    local Reading=require("esjleaf.services.reading")
    local Download=require("esjleaf.services.download")
    local Util=require("esjleaf.domain.util")
    local serial=0
    local function fixture()
        serial=serial+1
        local root=".work/test-removal/"..os.time().."-"..math.floor(os.clock()*1000000).."-"..serial
        local store=require("spec.helpers.memory_store").new{root=root}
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
        return Download.new{store=store,reading=reading,account_key="synthetic"},nil,pub,other,entries,store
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
    t.test("A real download checksums each cached chapter once, and fresh and cached publications have one shape",function()
        serial=serial+1
        local root=".work/test-digest/"..os.time().."-"..math.floor(os.clock()*1000000).."-"..serial
        local store=require("spec.helpers.memory_store").new{root=root}
        local client={chapter=function(_,entry) return {xhtml="<p>"..entry.title.."</p>",asset_refs={},completeness="complete"} end}
        local reading=Reading.new{root=root,store=store,client=client}
        local downloads=Download.new{store=store,reading=reading,account_key="synthetic"}
        local entries={}
        for i=1,10 do entries[i]={kind="chapter",chapter_key="/forum/5/"..i..".html",title="C"..i} end
        local book={book_id="5",title="Digest"}
        local job=assert(downloads:enqueue({book=book,entries=entries}))
        local digests,real=0,Epub.fileDigest
        Epub.fileDigest=function(...) digests=digests+1; return real(...) end
        local ok,err=pcall(function()
            while job.state~="READY" do job=assert(downloads:step(job)); assert(downloads:commitStep(job)) end
        end)
        Epub.fileDigest=real
        assert(ok,err)
        t.eq(digests,10)
        local fresh=job.publication
        -- A verified chapter file that changes before the build is caught while it is copied.
        local verified={}
        for _,entry in ipairs(entries) do verified[entry.chapter_key]=assert(reading:cached("5",entry.chapter_key)) end
        local victim=verified[entries[3].chapter_key].path
        local original=assert(io.open(victim,"rb")):read("*a")
        local function overwrite(bytes) local f=assert(io.open(victim,"wb")); f:write(bytes); f:close() end
        overwrite((original:gsub("C3","X3"))) -- an outside edit; the plugin itself never rewrites cache files
        local changed,ce=reading:prepare({book_id="5",title="Digest again"},entries,{offline=true,defer_commit=true,verified=verified})
        t.eq(changed,nil); t.eq(ce.code,"EPUB_BUILD_FAILED")
        overwrite(original)
        local cached=assert(reading:prepare(book,entries,{offline=true}))
        t.eq(cached.epub_path,fresh.epub_path)
        for _,entry in ipairs(entries) do
            t.eq(cached.chapter_to_href[entry.chapter_key],fresh.chapter_to_href[entry.chapter_key])
            t.eq(cached.chapter_to_spine[entry.chapter_key],fresh.chapter_to_spine[entry.chapter_key])
        end
    end)
    t.test("A step result committed after its job was removed does not recreate the job",function()
        local store=require("spec.helpers.memory_store").new()
        local reading={root="unused",fetch=function() return {content_revision="r"} end,cached=function() return {path="p"} end}
        local downloads=Download.new{store=store,reading=reading,account_key="synthetic"}
        local job=assert(downloads:enqueue({book={book_id="6",title="Removed"},
            entries={{chapter_key="/forum/6/1.html",title="a"},{chapter_key="/forum/6/2.html",title="b"}}}))
        local stepped=assert(downloads:step(job))
        t.ok(downloads:retain(function() return false end))
        local ok,e=downloads:commitStep(stepped)
        t.eq(ok,nil); t.eq(e.code,"NOT_FOUND"); t.eq(#store:listDownloadJobs(),0)
        ok,e=downloads:commitStep(stepped)
        t.eq(ok,nil); t.eq(e.code,"NOT_FOUND"); t.eq(#store:listDownloadJobs(),0)
    end)
    t.test("A temporary cover file is released after packaging, also when an existing EPUB is reused or the build fails",function()
        serial=serial+1
        local root=".work/test-cover-release/"..os.time().."-"..math.floor(os.clock()*1000000).."-"..serial
        local store=require("spec.helpers.memory_store").new{root=root}
        local client={chapter=function(_,entry) return {xhtml="<p>"..entry.title.."</p>",asset_refs={},completeness="complete"} end}
        local issued,released=0,0
        local png="\137PNG\13\10\26\10fixture"
        local function cover()
            issued=issued+1
            local path=root.."/cover-"..issued..".png"
            assert(Epub.mkdir(root)); local f=assert(io.open(path,"wb")); f:write(png); f:close()
            return path,function() released=released+1; os.remove(path) end
        end
        local reading=Reading.new{store=store,client=client,root=root,cover=cover}
        local entries={{kind="chapter",chapter_key="/forum/7/1.html",title="C1"}}
        local book={book_id="7",title="Cover release"}
        local first=assert(reading:prepare(book,entries))
        t.eq(issued,1); t.eq(released,1); t.eq(io.open(root.."/cover-1.png","rb"),nil)
        local again=assert(reading:prepare(book,entries,{offline=true}))
        t.eq(again.epub_path,first.epub_path); t.eq(issued,2); t.eq(released,2,"reusing the EPUB still releases the cover")
        reading.epub={build=function() error("disk failure") end}
        t.ok(not pcall(reading.prepare,reading,{book_id="8",title="Fails"},entries)); t.eq(released,3)
    end)

    t.test("Partial removal rebuilds strictly from the locked CAS revision, never a newer refreshed cache",function()
        serial=serial+1
        local root=".work/test-cas-pin/"..os.time().."-"..math.floor(os.clock()*1000000).."-"..serial
        local store=require("spec.helpers.memory_store").new{root=root}
        local entries={
            {kind="chapter",chapter_key="/forum/20/1.html",title="Ch1"},
            {kind="chapter",chapter_key="/forum/20/2.html",title="Ch2"},
        }
        local body="REVISION-ONE-TEXT"
        local client={chapter=function(_,entry)
            return {xhtml="<p>"..entry.title.." "..body.."</p>",asset_refs={},completeness="complete"}
        end}
        local reading=Reading.new{root=root,store=store,client=client}
        local book={book_id="20",title="CAS Pin"}
        local pub=assert(reading:prepare(book,entries,{pub_kind="offline_volume",volume_key="v1",pinned=true}))
        local r1_rev=pub.entries[1].content_revision
        local r1_path=assert(reading:cacheRecord("20",entries[1].chapter_key,r1_rev)).path
        -- Refresh chapter 1 to a newer revision R2; latest cache is now R2, while pub locks R1.
        body="REVISION-TWO-TEXT"
        local refreshed=assert(reading:fetch(book,entries[1],{refresh=true}))
        t.ok(refreshed.content_revision~=r1_rev)
        t.eq(store:getChapterBlob("20",entries[1].chapter_key).content_revision,refreshed.content_revision)
        -- Delete chapter 2: remaining chapter 1 must rebuild from R1, never R2.
        client.chapter=function() error("must not touch network") end
        local downloads=Download.new{store=store,reading=reading,account_key="synthetic"}
        local plan=assert(downloads:prepareRemoval({["20"]={[entries[2].chapter_key]=true}}))
        t.ok(downloads:commitRemoval(plan))
        local pubs=store:listPublications("20")
        t.eq(#pubs,1)
        t.eq(pubs[1].entries[1].content_revision,r1_rev,"rebuilt EPUB keeps locked R1 revision")
        local f=assert(io.open(pubs[1].epub_path,"rb")); local zip=f:read("*a"); f:close()
        t.ok(zip:find("REVISION-ONE-TEXT",1,true) and not zip:find("REVISION-TWO-TEXT",1,true),
            "rebuilt EPUB bytes come strictly from R1")
        -- If the locked R1 CAS file vanishes on disk, partial removal must fail closed (NOT_CACHED)
        -- rather than silently substituting R2.
        local pub2=assert(reading:prepare(book,entries,{pub_kind="offline_volume",volume_key="v2",pinned=true}))
        -- Wait: pub2 used R2 (latest), so build a pub locked to R1 first:
        local pub_r1=assert(reading:prepare(book,entries,{offline=true,pinned_revisions={[entries[1].chapter_key]=r1_rev,
            [entries[2].chapter_key]=pub.entries[2].content_revision},pub_kind="offline_volume",volume_key="v3",pinned=true}))
        t.ok(pub2 and pub_r1)
        os.remove(r1_path)
        local failed,fe=downloads:prepareRemoval({["20"]={[entries[2].chapter_key]=true}})
        t.eq(failed,nil); t.eq(fe.code,"NOT_CACHED","missing locked CAS fails closed")
    end)

    t.test("Annotated or currently open old EPUBs are archived instead of unlinked on removal",function()
        local downloads,_,pub,_,entries,store=fixture()
        downloads.has_sidecar=function(path) return path==pub.epub_path end
        local plan=assert(downloads:prepareRemoval({["1"]={[entries[2].chapter_key]=true}}))
        local ok,info=downloads:commitRemoval(plan)
        t.ok(ok)
        t.eq(#(info.archived_paths or {}),1); t.eq(info.archived_paths[1],pub.epub_path)
        t.ok(Epub.exists(pub.epub_path),"annotated old EPUB stays on disk")
        local archived=store:listArchivedPublications("1")
        t.eq(#archived,1); t.eq(archived[1].epub_path,pub.epub_path)
        -- ReaderPort can still look up the archived EPUB by path while active list excludes it.
        t.ok(store:findPublicationByPath(pub.epub_path).archived)
        for _,active_pub in ipairs(store:listPublications("1")) do
            t.ok(active_pub.epub_path~=pub.epub_path)
        end
    end)

    t.test("Volume update reuses unchanged CAS chapters, switches active rendition, and archives annotated/open old EPUB",function()
        serial=serial+1
        local root=".work/test-vol-update/"..os.time().."-"..math.floor(os.clock()*1000000).."-"..serial
        local store=require("spec.helpers.memory_store").new{root=root}
        local fetches=0
        local client={chapter=function(_,entry)
            fetches=fetches+1
            return {xhtml="<p>"..entry.title.."</p>",asset_refs={},completeness="complete"}
        end}
        local reading=Reading.new{root=root,store=store,client=client}
        local open_path=nil
        local sidecars={}
        local downloads=Download.new{store=store,reading=reading,account_key="synthetic",
            has_sidecar=function(p) return sidecars[p]==true end,
            active_doc_path=function() return open_path end}
        local book={book_id="30",title="VolBook"}
        local e1={kind="chapter",chapter_key="/forum/30/1.html",title="C1",volume_id="v1",volume_title="第一卷"}
        local e2={kind="chapter",chapter_key="/forum/30/2.html",title="C2",volume_id="v1",volume_title="第一卷"}
        local e3={kind="chapter",chapter_key="/forum/30/3.html",title="C3",volume_id="v1",volume_title="第一卷"}
        local function run_job(j)
            local last_info
            while j.state~="READY" do
                j=assert(downloads:step(j))
                local ok,info=downloads:commitStep(j); assert(ok,info); last_info=info
            end
            return j,last_info
        end
        -- Initial Volume 1 download (2 chapters)
        local j1=assert(downloads:enqueue({book=book,entries={e1,e2}},
            {pub_kind="offline_volume",volume_key="v1",volume_title="第一卷",pinned=true}))
        j1=run_job(j1)
        t.eq(fetches,2)
        local old_epub=j1.publication.epub_path
        t.ok(Epub.exists(old_epub))
        -- Mark old volume as currently open in ReaderUI, then update Volume 1 with C3 added.
        open_path=old_epub
        local j2=assert(downloads:enqueue({book=book,entries={e1,e2,e3}},
            {pub_kind="offline_volume",volume_key="v1",volume_title="第一卷",pinned=true}))
        local info2
        j2,info2=run_job(j2)
        t.eq(fetches,3,"unchanged C1 and C2 reused from CAS without refetching")
        t.ok(j2.publication.epub_path~=old_epub,"new immutable file built alongside open old EPUB")
        t.ok(Epub.exists(old_epub),"open old EPUB is archived, never hot-replaced")
        t.eq(#(info2.archived_paths or {}),1); t.eq(info2.archived_paths[1],old_epub)
        t.eq(#store:listPublications("30"),1); t.eq(store:listPublications("30")[1].epub_path,j2.publication.epub_path)
        t.eq(#store:listArchivedPublications("30"),1)
        -- Unannotated closed volume update removes the superseded file cleanly after commit.
        open_path=nil
        local e4={kind="chapter",chapter_key="/forum/30/4.html",title="C4",volume_id="v1",volume_title="第一卷"}
        local mid_epub=j2.publication.epub_path
        local j3=assert(downloads:enqueue({book=book,entries={e1,e2,e3,e4}},
            {pub_kind="offline_volume",volume_key="v1",volume_title="第一卷",pinned=true}))
        local info3
        j3,info3=run_job(j3)
        t.eq(fetches,4)
        t.eq(#(info3.archived_paths or {}),0)
        t.ok(not Epub.exists(mid_epub),"unannotated closed superseded EPUB removed")
        t.ok(Epub.exists(j3.publication.epub_path))
    end)

    t.test("Capacity-exceeding download slices into multiple valid EPUBs committed atomically",function()
        serial=serial+1
        local root=".work/test-slice/"..os.time().."-"..math.floor(os.clock()*1000000).."-"..serial
        local store=require("spec.helpers.memory_store").new{root=root}
        local client={chapter=function(_,entry)
            return {xhtml="<p>"..entry.title.."</p>",asset_refs={},completeness="complete"}
        end}
        local reading=Reading.new{root=root,store=store,client=client}
        local downloads=Download.new{store=store,reading=reading,account_key="synthetic",
            limits={max_chapters=2,max_xhtml_bytes=1024*1024,max_asset_bytes=1024*1024}}
        local book={book_id="40",title="BigBook"}
        local entries={}
        for i=1,5 do entries[i]={kind="chapter",chapter_key="/forum/40/"..i..".html",title="Ch "..i} end
        local job=assert(downloads:enqueue({book=book,entries=entries},{pub_kind="offline_book",pinned=true}))
        while job.state~="READY" do
            job=assert(downloads:step(job)); assert(downloads:commitStep(job))
        end
        t.ok(job.sliced,"5 chapters with max_chapters=2 produces slices")
        t.eq(#job.publications,3)
        t.eq(#store:listPublications("40"),3)
        for i=1,5 do
            local pub,idx=reading:resolveChapter(book,entries[i].chapter_key)
            t.ok(pub and idx and Epub.exists(pub.epub_path),"chapter "..i.." resolves to its slice")
        end
    end)

    t.test("Real hex Epub.digest sizes drive XHTML byte slicing, multi-slice removal preserves slice pub_ids, and slice-count transitions reconcile obsolete slices",function()
        serial=serial+1
        local root=".work/test-slice-lifecycle/"..os.time().."-"..math.floor(os.clock()*1000000).."-"..serial
        local store=require("spec.helpers.memory_store").new{root=root}
        -- ~700 bytes per chapter -> hex length suffix has letters (e.g. 0x2c6), verifying base-16 decoding!
        local payload=string.rep("A",680)
        local client={chapter=function(_,entry)
            return {xhtml="<p>"..entry.title.." "..payload.."</p>",asset_refs={},completeness="complete"}
        end}
        local reading=Reading.new{root=root,store=store,client=client}
        local downloads=Download.new{store=store,reading=reading,account_key="synthetic",
            limits={max_chapters=10,max_xhtml_bytes=1000,max_asset_bytes=1024*1024}}
        local book={book_id="41",title="HexSlice"}
        local entries={}
        for i=1,4 do entries[i]={kind="chapter",chapter_key="/forum/41/"..i..".html",title="H"..i} end
        local function run_job(j)
            while j.state~="READY" do j=assert(downloads:step(j)); assert(downloads:commitStep(j)) end
            return j
        end
        -- 1. Hex byte cap: 1 chapter fits (<1000 bytes), 2 chapters (~1400 bytes) exceed 1000 -> 2 slices!
        local j_hex=run_job(assert(downloads:enqueue({book=book,entries={entries[1],entries[2]}},
            {pub_kind="offline_book",pinned=true})))
        t.eq(#j_hex.publications,2,"hex length suffix decoded in base 16 triggers byte slicing")

        -- 2. Partial removal across 2 multi-chapter slices preserves distinct active slice pub_ids!
        downloads.limits={max_chapters=2,max_xhtml_bytes=1024*1024,max_asset_bytes=1024*1024}
        local j_two=run_job(assert(downloads:enqueue({book=book,entries=entries},{pub_kind="offline_book",pinned=true})))
        t.eq(#j_two.publications,2)
        t.eq(#store:listPublications("41"),2,"obsolete hex slices reconciled atomically on offline_book update")
        local plan=assert(downloads:prepareRemoval({["41"]={[entries[2].chapter_key]=true,[entries[4].chapter_key]=true}}))
        t.ok(downloads:commitRemoval(plan))
        local after_rm=store:listPublications("41")
        t.eq(#after_rm,2)
        t.ok(after_rm[1].is_active and after_rm[2].is_active,"both rebuilt slices stay active with distinct pub_ids")
        t.ok(after_rm[1].pub_id~=after_rm[2].pub_id)
        t.ok(reading:resolveChapter(book,entries[1].chapter_key))
        t.ok(reading:resolveChapter(book,entries[3].chapter_key))

        -- 3. Slice-count transition: 2 slices -> 1 unsliced EPUB -> 2 slices -> 0 leftover old slices!
        local old_paths={after_rm[1].epub_path,after_rm[2].epub_path}
        local j_one=run_job(assert(downloads:enqueue({book=book,entries={entries[1],entries[2]}},
            {pub_kind="offline_book",pinned=true})))
        t.eq(#j_one.publications,1)
        t.eq(#store:listPublications("41"),1,"2->1 slice transition removes both old slices")
        for _,op in ipairs(old_paths) do t.ok(not Epub.exists(op),"unannotated obsolete slice file unlinked") end
        local unsliced_path=j_one.publication.epub_path
        local j_back=run_job(assert(downloads:enqueue({book=book,entries=entries},
            {pub_kind="offline_book",pinned=true})))
        t.eq(#j_back.publications,2)
        t.eq(#store:listPublications("41"),2,"1->2 slice transition replaces old unsliced EPUB")
        t.ok(not Epub.exists(unsliced_path))

        -- 4. Re-enqueueing a READY job whose EPUB file vanished creates a fresh job instead of stale READY.
        os.remove(j_back.publications[1].epub_path)
        local fresh_job=assert(downloads:enqueue({book=book,entries=entries},{pub_kind="offline_book",pinned=true}))
        t.eq(fresh_job.state,"QUEUED","deleted result invalidates READY job deduplication")
        t.ok(fresh_job.job_id~=j_back.job_id)
    end)

    t.test("Colliding volume_key with zero chapter overlap refuses destructive replacement; online chapter never satisfies offline book; failed slice cleans up earlier slices",function()
        serial=serial+1
        local root=".work/test-guards/"..os.time().."-"..math.floor(os.clock()*1000000).."-"..serial
        local store=require("spec.helpers.memory_store").new{root=root}
        local client={chapter=function(_,entry)
            return {xhtml="<p>"..entry.title.."</p>",asset_refs={},completeness="complete"}
        end}
        local reading=Reading.new{root=root,store=store,client=client}
        local downloads=Download.new{store=store,reading=reading,account_key="synthetic",
            limits={max_chapters=1,max_xhtml_bytes=1024*1024,max_asset_bytes=1024*1024}}
        local book={book_id="42",title="Guards"}
        local c1={kind="chapter",chapter_key="/forum/42/1.html",title="C1"}
        local c2={kind="chapter",chapter_key="/forum/42/2.html",title="C2"}
        local c3={kind="chapter",chapter_key="/forum/42/3.html",title="C3"}
        local function run_job(j)
            while j.state~="READY" do j=assert(downloads:step(j)); assert(downloads:commitStep(j)) end
            return j
        end
        -- 1. Online single-chapter EPUB must NOT be reused as an offline_book download.
        local online=assert(reading:prepare(book,{c1},{pub_kind="online_chapter",pinned=false}))
        local j_book=run_job(assert(downloads:enqueue({book=book,entries={c1}},{pub_kind="offline_book",pinned=true})))
        t.ok(j_book.publication.epub_path~=online.epub_path and j_book.publication.kind=="offline_book"
            and j_book.publication.pinned==true,"offline_book builds its own pinned EPUB distinct from online_chapter")

        -- 2. Zero-overlap volume with colliding positional volume_key must NOT delete the unrelated volume.
        downloads.limits={max_chapters=10,max_xhtml_bytes=1024*1024,max_asset_bytes=1024*1024}
        local jv1=run_job(assert(downloads:enqueue({book=book,entries={c2}},
            {pub_kind="offline_volume",volume_key="volume-1",volume_title="原卷一",pinned=true})))
        local v1_path=jv1.publication.epub_path
        local jv_new=run_job(assert(downloads:enqueue({book=book,entries={c3}},
            {pub_kind="offline_volume",volume_key="volume-1",volume_title="插入新卷",pinned=true})))
        t.ok(Epub.exists(v1_path),"unrelated volume with colliding volume_key is preserved")
        t.ok(Epub.exists(jv_new.publication.epub_path))

        -- 3. Failed second slice cleans up the newly created first slice file.
        downloads.limits={max_chapters=1,max_xhtml_bytes=1024*1024,max_asset_bytes=1024*1024}
        local j_fail=assert(downloads:enqueue({book={book_id="43",title="FailSlice"},entries={c1,c2}},
            {pub_kind="offline_book",pinned=true}))
        j_fail=assert(downloads:step(j_fail)); assert(downloads:commitStep(j_fail))
        j_fail=assert(downloads:step(j_fail)); assert(downloads:commitStep(j_fail))
        local slice1_path
        local build_n,real_build=0,reading.epub.build
        reading.epub={build=function(opts)
            build_n=build_n+1
            if build_n==2 then return nil,{code="DISK_FULL",message="full"} end
            local p,e=real_build(opts)
            if p then slice1_path=p.epub_path end
            return p,e
        end}
        local stepped=assert(downloads:step(j_fail))
        reading.epub=Epub
        t.eq(stepped.state,"FAILED"); t.eq(stepped.last_error,"DISK_FULL")
        t.ok(slice1_path and not Epub.exists(slice1_path),"newly built earlier slice cleaned up on failure")

        -- 4. 3->2 offline_volume slice contraction reconciles the disjoint obsolete 3rd slice.
        downloads.limits={max_chapters=1,max_xhtml_bytes=1024*1024,max_asset_bytes=1024*1024}
        local b44={book_id="44",title="ContractVol"}
        local j_3=run_job(assert(downloads:enqueue({book=b44,entries={c1,c2,c3}},
            {pub_kind="offline_volume",volume_key="vol:c1",volume_title="卷一",pinned=true})))
        t.eq(#j_3.publications,3); t.eq(#store:listPublications("44"),3)
        local slice3_path=j_3.publications[3].epub_path
        local j_2=run_job(assert(downloads:enqueue({book=b44,entries={c1,c2}},
            {pub_kind="offline_volume",volume_key="vol:c1",volume_title="卷一",pinned=true})))
        t.eq(#j_2.publications,2)
        t.eq(#store:listPublications("44"),2,"3->2 volume contraction removes disjoint obsolete 3rd slice")
        t.ok(not Epub.exists(slice3_path))

        -- 5. Re-downloading exact archived multi-slice renditions reactivates them with archived=false,
        --    is_active=true in BOTH SQLite and the serialized READY job (selecting slice 2 works!).
        local b45={book_id="45",title="Reactivate"}
        downloads.limits={max_chapters=1,max_xhtml_bytes=1024*1024,max_asset_bytes=1024*1024}
        local j_a=run_job(assert(downloads:enqueue({book=b45,entries={c1,c2}},
            {pub_kind="offline_book",pinned=true})))
        t.eq(#j_a.publications,2)
        local orig_p1,orig_p2=j_a.publications[1].epub_path,j_a.publications[2].epub_path
        downloads.has_sidecar=function(p) return p==orig_p1 or p==orig_p2 end
        local rm_plan=assert(downloads:prepareRemoval({["45"]={[c1.chapter_key]=true,[c2.chapter_key]=true}}))
        assert(downloads:commitRemoval(rm_plan))
        t.eq(#store:listPublications("45"),0); t.eq(#store:listArchivedPublications("45"),2)
        local j_b=run_job(assert(downloads:enqueue({book=b45,entries={c1,c2}},
            {pub_kind="offline_book",pinned=true})))
        t.eq(j_b.publications[1].epub_path,orig_p1,"reactivated slice 1 reuses original path")
        t.eq(j_b.publications[2].epub_path,orig_p2,"reactivated slice 2 reuses original path")
        t.eq(j_b.publications[2].archived,false,"READY job publication has archived=false")
        t.eq(j_b.publications[2].is_active,true,"READY job publication has is_active=true")
        local reloaded_jb=assert(store:getDownloadJob(j_b.job_id))
        local Packaging=require("esjleaf.domain.packaging")
        local picked=Packaging.choosePublication(reloaded_jb.publications,c2.chapter_key,{exists=Epub.exists})
        t.ok(picked and picked.epub_path==orig_p2,"job detail footer resolves slice 2 after archived reactivation")
        t.eq(#store:listPublications("45"),2); t.eq(#store:listArchivedPublications("45"),0)

        -- 6. Ambiguous 50/50 split through resolveVolumeTargets -> enqueue -> commit never deletes
        --    the unselected second half of the original volume!
        downloads.has_sidecar=function() return false end
        downloads.limits={max_chapters=2,max_xhtml_bytes=1024*1024,max_asset_bytes=1024*1024}
        local b46={book_id="46",title="SplitVol"}
        local s_entries={}
        for i=1,4 do s_entries[i]={kind="chapter",chapter_key="/forum/46/"..i..".html",title="S"..i,volume_id="v1",volume_title="大卷"} end
        local initial_vols=Packaging.volumes(s_entries)
        local j_orig=run_job(assert(downloads:enqueue({book=b46,entries=initial_vols[1].entries},
            {pub_kind="offline_volume",volume_key=initial_vols[1].volume_key,volume_title="大卷",pinned=true})))
        t.eq(#j_orig.publications,2)
        local unselected_half_path=j_orig.publications[2].epub_path
        -- Author splits [1..4] into [1..2] and [3..4]: volume 1 still starts with chapter 1!
        local split_catalog={
            {kind="chapter",chapter_key="/forum/46/1.html",title="S1",volume_id="v1a",volume_title="上卷"},
            {kind="chapter",chapter_key="/forum/46/2.html",title="S2",volume_id="v1a",volume_title="上卷"},
            {kind="chapter",chapter_key="/forum/46/3.html",title="S3",volume_id="v1b",volume_title="下卷"},
            {kind="chapter",chapter_key="/forum/46/4.html",title="S4",volume_id="v1b",volume_title="下卷"},
        }
        local targets=Packaging.resolveVolumeTargets(store:listPublications("46"),Packaging.volumes(split_catalog))
        t.eq(#targets,2)
        t.ok(targets[1].volume_key~=initial_vols[1].volume_key,"ambiguous split volume 1 gets a distinct unoccupied key")
        run_job(assert(downloads:enqueue({book=b46,entries=targets[1].entries},
            {pub_kind="offline_volume",volume_key=targets[1].volume_key,volume_title=targets[1].volume_title,pinned=true})))
        t.ok(Epub.exists(unselected_half_path),"unselected half [3..4] of original volume survives split download")
        -- Repeated download of the same split half reuses its exact volset key instead of minting :2.
        local repeat_targets=Packaging.resolveVolumeTargets(store:listPublications("46"),Packaging.volumes(split_catalog))
        t.eq(repeat_targets[1].volume_key,targets[1].volume_key,"exact chapter-set match prevents duplicate :2 families")

        -- 6b. Unequal split ([1..5] -> A=[1..2], B=[3..5]): selecting the LARGER half B must NOT
        --     inherit [1..5]'s family key and delete the unselected smaller half A=[1..2]!
        downloads.limits={max_chapters=3,max_xhtml_bytes=1024*1024,max_asset_bytes=1024*1024}
        local b47={book_id="47",title="UnequalSplit"}
        local u_entries={}
        for i=1,5 do u_entries[i]={kind="chapter",chapter_key="/forum/47/"..i..".html",title="U"..i,volume_id="vu",volume_title="原大卷"} end
        local u_init=Packaging.volumes(u_entries)
        run_job(assert(downloads:enqueue({book=b47,entries=u_init[1].entries},
            {pub_kind="offline_volume",volume_key=u_init[1].volume_key,volume_title="原大卷",pinned=true})))
        local u_split={
            {kind="chapter",chapter_key="/forum/47/1.html",title="U1",volume_id="va",volume_title="小卷A"},
            {kind="chapter",chapter_key="/forum/47/2.html",title="U2",volume_id="va",volume_title="小卷A"},
            {kind="chapter",chapter_key="/forum/47/3.html",title="U3",volume_id="vb",volume_title="大卷B"},
            {kind="chapter",chapter_key="/forum/47/4.html",title="U4",volume_id="vb",volume_title="大卷B"},
            {kind="chapter",chapter_key="/forum/47/5.html",title="U5",volume_id="vb",volume_title="大卷B"},
        }
        local u_targets=Packaging.resolveVolumeTargets(store:listPublications("47"),Packaging.volumes(u_split))
        t.eq(#u_targets,2)
        t.ok(u_targets[2].volume_key~=u_init[1].volume_key,"larger half of unequal split does not steal original family key")
        run_job(assert(downloads:enqueue({book=b47,entries=u_targets[2].entries},
            {pub_kind="offline_volume",volume_key=u_targets[2].volume_key,volume_title=u_targets[2].volume_title,pinned=true})))
        t.ok(reading:resolveChapter(b47,"/forum/47/1.html"),"unselected smaller half chapter 1 still resolves offline")
        t.ok(reading:resolveChapter(b47,"/forum/47/2.html"),"unselected smaller half chapter 2 still resolves offline")
        t.ok(reading:resolveChapter(b47,"/forum/47/5.html"),"newly downloaded larger half chapter 5 resolves offline")

        -- 6c. Stale catalog selection (e.g. old action menu) is refused with CATALOG_STALE when
        --     cached detail already holds a newer catalog_revision; newer slices survive untouched.
        local b48_old={book_id="48",title="StaleCat",catalog_revision="cat-v1"}
        local b48_new={book_id="48",title="StaleCat",catalog_revision="cat-v2"}
        local e48={}
        for i=1,3 do e48[i]={kind="chapter",chapter_key="/forum/48/"..i..".html",title="E"..i} end
        store:putCacheEntry("cache/detail/"..Util.digest("48"),"detail",b48_new,os.time())
        run_job(assert(downloads:enqueue({book=b48_new,entries=e48,catalog_revision="cat-v2"},
            {pub_kind="offline_book",pinned=true})))
        local stale_cat,sce=downloads:enqueue({book=b48_old,entries={e48[1],e48[2]},catalog_revision="cat-v1"},
            {pub_kind="offline_book",pinned=true})
        t.eq(stale_cat,nil); t.eq(sce.code,"CATALOG_STALE","stale detail catalog refused before enqueue")
        t.ok(reading:resolveChapter(b48_new,e48[3].chapter_key),"newer chapter 3 stays available offline")

        -- 6d. Split family B=[3,4] still matches B'=[3,4,5] even when pre-split [1,2,3,4] is retained.
        local split_retained={
            {kind="offline_volume",volume_key="vol:orig",archived=false,is_active=true,
                entries={{chapter_key="k1"},{chapter_key="k2"},{chapter_key="k3"},{chapter_key="k4"}}},
            {kind="offline_volume",volume_key="vol:A",archived=false,is_active=true,
                entries={{chapter_key="k1"},{chapter_key="k2"}}},
            {kind="offline_volume",volume_key="vol:B",archived=false,is_active=true,
                entries={{chapter_key="k3"},{chapter_key="k4"}}},
        }
        local grown_vols=Packaging.volumes({
            {kind="chapter",chapter_key="k1",volume_id="va",volume_title="A"},
            {kind="chapter",chapter_key="k2",volume_id="va",volume_title="A"},
            {kind="chapter",chapter_key="k3",volume_id="vb",volume_title="B"},
            {kind="chapter",chapter_key="k4",volume_id="vb",volume_title="B"},
            {kind="chapter",chapter_key="k5",volume_id="vb",volume_title="B"},
        })
        local rt_grown=Packaging.resolveVolumeTargets(split_retained,grown_vols)
        t.eq(rt_grown[1].volume_key,"vol:A"); t.eq(rt_grown[1].matched,true)
        t.eq(rt_grown[2].volume_key,"vol:B","unsafe pre-split family excluded before scoring so B updates cleanly")
        t.eq(rt_grown[2].matched,true)

        -- 7. Renamed catalog chapter packages with its new title when reusing CAS bytes.
        local renamed_c1={kind="chapter",chapter_key=c1.chapter_key,title="Renamed Chapter One"}
        local pub_renamed=assert(reading:prepare(b45,{renamed_c1},{offline=true,pub_kind="offline_volume",volume_key="vol:ren",pinned=true}))
        t.eq(pub_renamed.entries[1].title,"Renamed Chapter One","reused CAS packages with current catalog title")
    end)
end
