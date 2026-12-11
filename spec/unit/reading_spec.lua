-- Local integration-style LuaJIT tests. No real ESJ traffic or credentials.
return function(t)
t.test("EPUB/cache/download/reader lifecycle regressions", function()
package.path = "./?.lua;./?/init.lua;" .. package.path
local Epub = require("esjzone.infra.epub")
local Reading = require("esjzone.services.reading")
local Download = require("esjzone.services.download")
local Reader = require("esjzone.koreader.reader_port")
local function check(ok, label) assert(ok, label) end
local MemoryStore=require("spec.helpers.memory_store")
local function memoryStore() return MemoryStore.new() end
local tmp = os.getenv("ESJ_TEST_TMP") or ".work/test-reading"
assert(Epub.mkdir(tmp))
local run_id = tostring(os.time()) .. "-" .. tostring(math.floor(os.clock()*1000000))
local root = tmp .. "/run-" .. run_id
assert(Epub.mkdir(root))
check(Epub.digest("123456789") == "cbf43926-9", "standard CRC32 vector")
local book = {book_id="100",title="合成 & 小说",canonical_url="https://www.esjzone.cc/detail/100.html"}
local entries = {
    {chapter_key="/forum/200/301.html",book_id="100",title="第一章 & <雪>",source_url="https://www.esjzone.cc/forum/200/301.html"},
    {chapter_key="/forum/200/302.html",book_id="100",title="同名章",source_url="https://www.esjzone.cc/forum/200/302.html"},
}
local store = memoryStore()
local calls = 0
local client = {chapter=function(_,entry)
    calls = calls + 1
    return {chapter_key=entry.chapter_key,xhtml='<p>合成文本：<ruby>雪<rt>ゆき</rt></ruby> &amp; 安全。</p><pre>AA\n /\\</pre>',
        content_revision="fixture-v1",asset_refs={},completeness="complete"}
end}
local reading = Reading.new{store=store,client=client,root=root}
local pub = assert(reading:prepare(book, entries, {defer_commit=true}))
local fetched_fresh = pub.fresh[entries[1].chapter_key]
check(calls == 2, "one fetch per chapter")
check(#store:get("publications/index", {}) == 0, "child does not publish index")
assert(reading:commit(pub))
check(#store:get("publications/index", {}) == 1, "parent commits publication")
local offline = assert(reading:prepare(book, entries, {offline=true}))
check(fetched_fresh and not offline.fresh[entries[1].chapter_key], "only a network fetch is marked fresh")
check(offline.epub_path == pub.epub_path and calls == 2, "offline reuses immutable EPUB and cache")
check(reading:ready(book,entries).epub_path==pub.epub_path and calls==2,"ready publication lookup has no chapter fetch")
check(not reading:ready(book,{entries[2],entries[1]}),"ready lookup preserves exact chapter order")
check(not reading:ready(book,{entries[1]}),"a multi-chapter file is not a ready single chapter")
local f = assert(io.open(pub.epub_path,"rb"))
local bytes = f:read("*all"); f:close()
check(bytes:sub(1,4)=="PK\3\4", "ZIP local header")
check(bytes:sub(9,10)=="\0\0", "first entry STORE")
check(bytes:sub(31,38)=="mimetype", "mimetype first entry")
local duplicate, duplicate_error = Epub.build{path=pub.epub_path,chapters={{chapter_key="x",title="x",xhtml="<p>x</p>"}}}
check(not duplicate and duplicate_error.code=="PUBLICATION_EXISTS", "existing publication cannot be replaced")
local invalid, invalid_error = Epub.build{path=root.."/invalid.epub",book_id="x",title="x",
    chapters={{chapter_key="x",xhtml="<p>x</p>"}},assets={{name="../escape.png",data="x",media_type="image/png"}}}
check(not invalid and invalid_error.code=="INVALID_ASSET", "archive traversal rejected")
local changed_client = {chapter=function()
    return {xhtml="<p>更新后的独立内容。</p>",asset_refs={},completeness="complete"}
end}
reading.client = changed_client
local newer = assert(reading:prepare(book, entries, {refresh=true}))
check(newer.epub_path ~= pub.epub_path and Epub.exists(pub.epub_path), "update preserves old EPUB and sidecar identity")
reading.client = {chapter=function() return {xhtml='<p><img src="https://example.invalid/p.png"/></p>',
    asset_refs={{url="https://example.invalid/p.png"}},completeness="pending_assets"} end}
local illustrated, image_error = reading:prepare(book, entries, {refresh=true})
check(not illustrated and image_error.code=="ASSET_UNSUPPORTED", "missing safe illustrations prevent false complete")
local tiny_gif = "GIF89a\1\0\1\0\128\0\0\0\0\0\255\255\255!\249\4\1\0\0\0\0,\0\0\0\0\1\0\1\0\0\2\2D\1\0;"
reading.client.asset=function() return tiny_gif end
local with_image = assert(reading:prepare(book,{entries[1]},{refresh=true}))
check(Epub.exists(with_image.epub_path), "safe image is validated, cached and packaged")
reading.client.asset=function() return "GIF89a\255\255\255\255" end
local huge_image, huge_image_error=reading:prepare(book,{entries[1]},{refresh=true})
check(not huge_image and huge_image_error.code=="ASSET_TOO_LARGE", "GIF pixel budget enforced")
reading.client = client
local downloads = Download.new{store=store,reading=reading}
local job = assert(downloads:enqueue({book=book,entries=entries}))
check(assert(downloads:enqueue({book=book,entries=entries})).job_id==job.job_id, "deduplicate same task")
assert(downloads:cancel(job))
check(assert(downloads:step(job)).state=="CANCELLED_RESUMABLE", "cancel does not fetch")
assert(downloads:resume(job))
local steps = 0
while job.state ~= "READY" and steps < 10 do
    job = assert(downloads:step(job)); assert(downloads:commitStep(job)); steps=steps+1
end
check(job.state=="READY" and steps<=3, "resume cached chapters and produce publication")
check(calls==2, "resumed download does not refetch cached chapters")
local refresh_book={book_id="100",title=book.title,canonical_url=book.canonical_url,catalog_revision="catalog-same-ids"}
local refresh_job=assert(downloads:enqueue({book=refresh_book,entries=entries},{refresh=true}))
check(assert(downloads:enqueue({book=refresh_book,entries=entries},{refresh=true})).job_id==refresh_job.job_id,
    "active refresh task deduplicates")
local before_refresh=calls
while refresh_job.state~="READY" do refresh_job=assert(downloads:step(refresh_job)); assert(downloads:commitStep(refresh_job)) end
check(calls==before_refresh+2, "refresh refetches each selected chapter exactly once")
local second_refresh=assert(downloads:enqueue({book=refresh_book,entries=entries},{refresh=true}))
check(second_refresh.job_id~=refresh_job.job_id and next(second_refresh.completed)==nil,
    "finished refresh does not suppress a future update check")
assert(downloads:cancel(second_refresh))
local external_book={book_id="external-book",title="External sample"}
local external_job=assert(downloads:enqueue({book=external_book,entries={{chapter_key="https://example.invalid/story",kind="external",title="外链"}}}))
external_job=assert(downloads:step(external_job))
check(external_job.state=="FAILED" and external_job.last_error=="EXTERNAL_SOURCE", "external chapter cannot silently disappear from a complete export")
local rate_calls=0
local rate_reader=Reading.new{root=root,store=store,client={chapter=function()
    rate_calls=rate_calls+1
    return nil,{code="RATE_LIMITED",message="synthetic",retryable=true,retry_after=120}
end}}
local rate_download=Download.new{store=store,reading=rate_reader}
local rate_job=assert(rate_download:enqueue({book={book_id="rate",title="Rate"},entries={entries[1]}}))
rate_job=assert(rate_download:step(rate_job)); assert(rate_download:commitStep(rate_job)); assert(rate_download:resume(rate_job))
rate_job=assert(rate_download:step(rate_job))
check(rate_job.state=="RETRY_WAIT" and rate_calls==1 and rate_job.retry_at>=os.time()+119,
    "manual resume cannot bypass Retry-After")
local owner_a_store,owner_b_store=memoryStore(),memoryStore()
owner_a_store.root,owner_b_store.root="/data/accounts/owner-a","/data/accounts/owner-b"
local owner_a=Download.new{store=owner_a_store,reading=reading}
local owner_b=Download.new{store=owner_b_store,reading=reading}
local owned_job=assert(owner_a:enqueue({book=book,entries=entries}))
local foreign,foreign_error=owner_b:step(owned_job)
check(not foreign and foreign_error.code=="ACCOUNT_CHANGED", "old download callback cannot fetch as another account")
local committed_foreign,foreign_commit_error=owner_b:commitStep(owned_job)
check(not committed_foreign and foreign_commit_error.code=="ACCOUNT_CHANGED" and #owner_b:list()==0,
    "old download result cannot enter another account index")
for _,method in ipairs({"resume","pause","cancel"}) do
    local old_state=owned_job.state
    local changed,change_error=owner_b[method](owner_b,owned_job)
    check(not changed and change_error.code=="ACCOUNT_CHANGED" and owned_job.state==old_state,
        "foreign "..method.." is rejected before mutation")
end

-- Deterministic event clock tests: layout/restore are not reading intent.
local now, scheduled, intents = 0, {}, {}
local function schedule(delay, fn) scheduled[fn]=now+delay end
local function unschedule(fn) scheduled[fn]=nil end
local function advance(delta)
    local target = now + delta
    while true do
        local next_fn, next_time
        for fn, at in pairs(scheduled) do if at<=target and (not next_time or at<next_time) then next_fn,next_time=fn,at end end
        if not next_fn then break end
        now=next_time; scheduled[next_fn]=nil; next_fn()
    end
    now=target
end
local port_store = memoryStore()
local xp = "xp-1"
local ui = {document={file=pub.epub_path},rolling={getLastProgress=function() return xp end}}
local one = {book_id="100",revision="v1",epub_path=pub.epub_path,entries={pub.entries[1]}}
port_store:put("publications/index",{one})
local notices = {}
local port = Reader.new{store=port_store,on_intent=function(position) intents[#intents+1]=position end,
    on_notice=function(message) notices[#notices+1]=message end,
    schedule=schedule,unschedule=unschedule,clock=function() return now end}
check(port:findPublication(pub.epub_path).revision=="v1" and not port:findPublication(root.."/unrelated.epub"), "only indexed publications attach")
port:attach(ui,one); advance(3)
check(#intents==0, "restore never creates a reading intent")
port:observe(ui,"PageUpdate"); advance(3)
check(#intents==0, "layout without stable pointer change never creates intent")
xp="xp-2"; port:observe(ui,"PageUpdate"); advance(1)
check(#intents==0, "reading intent waits for foreground dwell")
advance(2)
check(#intents==1 and intents[1].chapter_key==entries[1].chapter_key, "actual page movement and dwell creates chapter intent")
xp="xp-3"; port:observe(ui,"PosUpdate"); advance(3)
check(#intents==1, "same chapter does not repeatedly sync")
check(port_store:getProgress("100").xpointer=="xp-3", "local exact pointer still advances")
-- Saving an unchanged position writes nothing.
local progress_writes,real_save=0,port_store.saveProgress
port_store.saveProgress=function(self,...) progress_writes=progress_writes+1; return real_save(self,...) end
check(port:save(ui) and port:save(ui) and progress_writes==0, "unchanged saves are read-only")
port_store.saveProgress=real_save
local old_seq=port_store:getProgress("100").local_seq
local second_single={book_id="100",revision="single-B",epub_path=pub.epub_path,entries={pub.entries[2]}}
port.publication=second_single
local same_xp_other_chapter=assert(port:save(ui))
check(same_xp_other_chapter.local_seq==old_seq+1, "same pointer in a different single-chapter EPUB increases sequence")
port.publication=one
port:suppressAutomaticNavigation(function() xp="xp-remote"; port:observe(ui,"PageUpdate") end); advance(3)
check(#intents==1, "automatic positioning has no readback loop")
xp="xp-4"; port:observe(ui,"PageUpdate"); port:observe(ui,"Suspend"); advance(10)
check(#intents==1, "suspend cancels delayed intent")
check(port_store:getProgress("100").xpointer=="xp-4", "suspend saves exact local position")
port:observe(ui,"Resume"); advance(3)
check(#intents==1, "resume alone has no reading intent")
local index = 1
local toc_ui = {document={file=pub.epub_path},rolling=ui.rolling,
    toc={toc={{title=pub.entries[1].title},{title=pub.entries[2].title}},getTocIndexByPage=function() return index end}}
port:attach(toc_ui,pub); advance(0.2)
index=2; xp="xp-chapter-2"; port:observe(toc_ui,"PageUpdate"); advance(3)
check(intents[#intents].chapter_key==entries[2].chapter_key, "TOC stable ordinal maps to chapter identity")
index=1; xp="xp-reread-1"; port:observe(toc_ui,"PageUpdate"); advance(3)
check(intents[#intents].chapter_key==entries[1].chapter_key, "rereading syncs current chapter, not furthest")
toc_ui.toc.toc[1].title="Changed TOC"
xp="xp-unknown"; local intent_count=#intents; port:observe(toc_ui,"PageUpdate"); advance(3)
check(#intents==intent_count, "unmatched TOC refuses guessed chapter mapping")
port:observe(toc_ui,"CloseDocument")
-- An intent whose outbox write failed is retried on the next dwell in the same chapter.
local intent_attempts=0
local retry_port=Reader.new{store=port_store,on_intent=function()
        intent_attempts=intent_attempts+1
        if intent_attempts==1 then return nil,{code="STORAGE_BUSY",retryable=true} end
    end,on_notice=function() end,schedule=schedule,unschedule=unschedule,clock=function() return now end}
xp="xp-r0"; retry_port:attach(ui,one); advance(3)
xp="xp-r1"; retry_port:observe(ui,"PageUpdate"); advance(3)
check(intent_attempts==1, "first dwell delivers an intent")
xp="xp-r2"; retry_port:observe(ui,"PageUpdate"); advance(3)
check(intent_attempts==2, "a failed intent is retried in the same chapter")
xp="xp-r3"; retry_port:observe(ui,"PageUpdate"); advance(3)
check(intent_attempts==2, "a delivered intent is not repeated in the same chapter")
retry_port:observe(ui,"CloseDocument")
-- New publication recovery is gated by stable chapter/content and checked DOM.
local migration_store=memoryStore()
local migration_xp="initial"
local newpub={book_id="migration",revision="new",epub_path=pub.epub_path,entries={
    {chapter_key="stable-A",title="A",content_revision="unchanged"},
    {chapter_key="stable-B",title="B",content_revision="new-content"},
}}
local migration_ui={document={file=pub.epub_path,
    isXPointerInDocument=function(_,value) return value=="/body/DocFragment[1]/body/p/text().3" end,
    getTextFromXPointer=function() return "same paragraph" end},
    rolling={getLastProgress=function() return migration_xp end,onGotoXPointer=function(_,value) migration_xp=value end},
    toc={toc={{title="A",xpointer="chapter-A-start"},{title="B",xpointer="chapter-B-start"}},getTocIndexByPage=function() return 1 end}}
migration_store:saveProgress({book_id="migration",chapter_key="stable-A",publication_revision="old",content_revision="unchanged",
    xpointer="/body/DocFragment[2]/body/p/text().3",paragraph_digest=Epub.digest("same paragraph"),local_seq=7})
local migration_port=Reader.new{store=migration_store,on_intent=function() error("automatic migration must not sync") end,
    on_notice=function(message) notices[#notices+1]=message end,schedule=schedule,unschedule=unschedule,clock=function() return now end}
migration_port:attach(migration_ui,newpub); advance(3)
check(migration_xp=="/body/DocFragment[1]/body/p/text().3" and migration_port.resume_precision=="same-content-xpointer",
    "same content remaps validated native fragment pointer")
migration_store:saveProgress({book_id="migration",chapter_key="stable-B",publication_revision="old",content_revision="changed",
    xpointer="old",local_seq=8})
migration_port:attach(migration_ui,newpub); advance(3)
check(migration_xp=="chapter-B-start" and migration_port.resume_precision=="chapter-start" and #notices>0,
    "changed content explicitly degrades to stable chapter start")
migration_port:observe(migration_ui,"CloseDocument")
local notice_count=#notices
migration_store:saveProgress({book_id="migration",chapter_key="a-different-chapter",publication_revision="another-file"})
migration_xp="native-saved-position"
migration_port:attach(migration_ui,newpub); advance(1)
check(#notices==notice_count and migration_xp=="native-saved-position",
    "normal chapter navigation keeps native position without a false revision warning")
-- A failed progress read must not unblock saves: the unknown position is restored on retry.
migration_port:observe(migration_ui,"CloseDocument")
migration_store:saveProgress({book_id="migration",chapter_key="stable-B",publication_revision="old",content_revision="changed",
    xpointer="old",local_seq=9})
local real_get,failed_reads=migration_store.getProgress,1
migration_store.getProgress=function(self,book_id)
    if book_id=="migration" and failed_reads>0 then failed_reads=failed_reads-1; return nil,{code="STORAGE_BUSY",retryable=true} end
    return real_get(self,book_id)
end
migration_xp="unrestored-native-position"
migration_port:attach(migration_ui,newpub); advance(0.2)
check(migration_port.capture_pending==true and migration_port:save(migration_ui)==false,
    "saves stay blocked after a failed progress read")
check(migration_store:getProgress("migration").xpointer=="old", "the saved position is not overwritten")
advance(3)
check(migration_xp=="chapter-B-start" and migration_port.capture_pending==false, "restoration is retried and then saves resume")
migration_store.getProgress=real_get
migration_port:suspend()
-- File-backed chapters are processed in bounded chunks by the ZIP writer.
local fragment_path=root.."/large-fragment.xhtml"
local large_file=assert(io.open(fragment_path,"wb"))
for _=1,2048 do assert(large_file:write("<p>"..string.rep("x",1024).."</p>")) end
large_file:close()
local streamed=assert(Epub.build{path=root.."/streamed.epub",title="Large synthetic",book_id="stream",revision="1",
    chapters={{chapter_key="large-A",title="A",path=fragment_path},{chapter_key="large-B",title="B",path=fragment_path}}})
check(Epub.exists(streamed.epub_path), "file-backed multichapter streaming EPUB built")
print("PASS reading: EPUB, immutable updates, offline cache, resumable jobs, reader lifecycle")
print("EPUB_FIXTURE="..pub.epub_path)
end)
end
