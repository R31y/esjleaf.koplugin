return function(t)
    local Epub=require("esjzone.infra.epub")
    local Reading=require("esjzone.services.reading")
    local Download=require("esjzone.services.download")
    local Util=require("esjzone.domain.util")
    local serial=0
    local function fixture()
        serial=serial+1
        local root=".work/test-removal/"..os.time().."-"..math.floor(os.clock()*1000000).."-"..serial
        local data={}
        local store={root=root,get=function(_,key,default) return Util.copy(data[key] or default) end,
            put=function(_,key,value) data[key]=Util.copy(value); return true end}
        local entries={}
        for i=1,3 do entries[i]={kind="chapter",chapter_key="/forum/1/"..i..".html",title="Chapter "..i} end
        local client={chapter=function(_,entry) return {xhtml="<p>"..entry.title.."</p>",asset_refs={},completeness="complete"} end}
        local reading=Reading.new{root=root,store=store,client=client}
        local book={book_id="1",title="Synthetic removal"}
        local pub=assert(reading:prepare(book,entries))
        local other=assert(reading:prepare({book_id="2",title="Untouched"},{entries[1]}))
        assert(Epub.atomicWrite(pub.epub_path..".annotation-test","original annotations"))
        store:put("progress/1",{chapter_key=entries[1].chapter_key,xpointer="saved"})
        store:put("outbox/1",{chapter_key=entries[1].chapter_key})
        store:put("jobs/index",{{book_id="1",selected_chapters=entries},{book_id="2",selected_chapters={entries[1]}}})
        client.chapter=function() error("removal must not access the network") end
        return Download.new{store=store,reading=reading,account_key="synthetic"},data,pub,other,entries
    end
    t.test("Deleting selected chapters rebuilds a multi-chapter EPUB and preserves other downloads and progress",function()
        local downloads,data,pub,other,entries=fixture()
        local plan=assert(downloads:prepareRemoval({["1"]={[entries[2].chapter_key]=true}}))
        t.ok(Epub.exists(pub.epub_path),"planning must not remove originals")
        t.ok(downloads:commitRemoval(plan)); t.ok(not Epub.exists(pub.epub_path)); t.ok(Epub.exists(other.epub_path))
        t.ok(Epub.exists(pub.epub_path..".annotation-test"))
        t.eq(data["progress/1"].xpointer,"saved"); t.ok(data["outbox/1"])
        t.eq(#data["jobs/index"],1); t.eq(data["jobs/index"][1].book_id,"2")
        local remaining=assert(downloads.reading:ready({book_id="1"},{entries[1],entries[3]}))
        t.eq(#remaining.entries,2)
        for _,item in ipairs(data["publications/index"]) do
            if item.book_id=="1" then for _,entry in ipairs(item.entries) do t.ok(entry.chapter_key~=entries[2].chapter_key) end end
        end
        local remove_all=assert(downloads:prepareRemoval({["1"]={[entries[1].chapter_key]=true,[entries[3].chapter_key]=true}}))
        t.ok(downloads:commitRemoval(remove_all)); t.eq(#data["publications/index"],1); t.ok(Epub.exists(other.epub_path))
    end)
    t.test("Missing cached remainder, changed indexes and another account cannot delete an original EPUB",function()
        local downloads,data,pub,_,entries=fixture()
        local selection={["1"]={[entries[2].chapter_key]=true}}
        local plan=assert(downloads:prepareRemoval(selection))
        local foreign=Util.copy(plan); foreign.account_key="other"
        local _,e=downloads:commitRemoval(foreign); t.eq(e.code,"ACCOUNT_CHANGED"); t.ok(Epub.exists(pub.epub_path))
        data["jobs/index"][1].state="PAUSED"
        _,e=downloads:commitRemoval(plan); t.eq(e.code,"LIBRARY_CHANGED"); t.ok(Epub.exists(pub.epub_path))
        data[downloads.reading:cacheKey("1",entries[1].chapter_key)]=nil
        local missing,me=downloads:prepareRemoval(selection)
        t.eq(missing,nil); t.eq(me.code,"NOT_CACHED"); t.ok(Epub.exists(pub.epub_path))
    end)
    t.test("Removing jobs after a failed read writes nothing",function()
        local writes=0
        local store={get=function() return nil,{code="STORAGE_BUSY",retryable=true} end,
            put=function() writes=writes+1; return true end}
        local downloads=Download.new{store=store,reading={root="unused"},account_key="synthetic"}
        local ok,e=downloads:retain(function() return true end)
        t.eq(ok,nil); t.eq(e.code,"STORAGE_BUSY"); t.eq(writes,0)
        local data={["jobs/index"]={{job_id="a",state="READY"},{job_id="b",state="PAUSED"}}}
        store={get=function(_,k,d) return Util.copy(data[k] or d) end,put=function(_,k,v) data[k]=Util.copy(v); return true end}
        downloads=Download.new{store=store,reading={root="unused"},account_key="synthetic"}
        t.ok(downloads:retain(function(j) return j.state~="READY" end))
        t.eq(#data["jobs/index"],1); t.eq(data["jobs/index"][1].job_id,"b")
    end)
end
