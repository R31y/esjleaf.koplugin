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
check(#store:listPublications() == 0, "child does not publish index")
assert(reading:commit(pub))
check(#store:listPublications() == 1, "parent commits publication")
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
port_store:commitPublication(one)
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

-- High-performance ReaderPort: positive/negative path cache (0 DB reads on non-ESJ books),
-- one-time TOC validation + intra-volume gotoChapter (0 reload), and zero-read unchanged save().
local perf_store = memoryStore()
local find_calls, get_prog_calls, save_prog_calls = 0, 0, 0
local real_find = perf_store.findPublicationByPath
local real_getp = perf_store.getProgress
local real_savep = perf_store.saveProgress
perf_store.findPublicationByPath = function(self, p) find_calls = find_calls + 1; return real_find(self, p) end
perf_store.getProgress = function(self, id) get_prog_calls = get_prog_calls + 1; return real_getp(self, id) end
perf_store.saveProgress = function(self, ...) save_prog_calls = save_prog_calls + 1; return real_savep(self, ...) end
local vol_pub = {book_id="500", revision="vol1", epub_path=root.."/vol1.epub", kind="offline_volume",
    volume_key="v1", pinned=true, entries={
        {chapter_key="/forum/500/1.html", title="VolCh1", href="c1.xhtml", spine_index=1, content_revision="r1"},
        {chapter_key="/forum/500/2.html", title="VolCh2", href="c2.xhtml", spine_index=2, content_revision="r2"},
    }}
perf_store:commitPublication(vol_pub)
local perf_port = Reader.new{store=perf_store, schedule=schedule, unschedule=unschedule, clock=function() return now end}
-- Non-ESJ book: misses once, then 0 DB lookups across repeated checks until publicationGen changes.
check(perf_port:findPublication("/non-esj/book.epub") == nil and find_calls == 1, "first non-ESJ miss queries store")
for _ = 1, 10 do check(perf_port:findPublication("/non-esj/book.epub") == nil) end
check(find_calls == 1, "subsequent non-ESJ lookups hit negative cache with 0 DB reads")
-- Positive cache hit for ESJ book:
check(perf_port:findPublication(vol_pub.epub_path).revision == "vol1" and find_calls == 2)
for _ = 1, 10 do check(perf_port:findPublication(vol_pub.epub_path).revision == "vol1") end
check(find_calls == 2, "repeated ESJ path lookups hit positive cache")
-- Transient DB error must NOT be negative-cached:
local busy_once = true
perf_store.findPublicationByPath = function(self, p)
    find_calls = find_calls + 1
    if busy_once then busy_once = false; return nil, {code="STORAGE_BUSY", retryable=true} end
    return real_find(self, p)
end
local _, busy_e = perf_port:findPublication("/transient/book.epub")
check(busy_e and busy_e.code == "STORAGE_BUSY")
check(perf_port:findPublication("/transient/book.epub") == nil and find_calls == 4, "busy error is not cached")
perf_store.findPublicationByPath = function(self, p) find_calls = find_calls + 1; return real_find(self, p) end
-- Committing a new publication invalidates the path cache automatically via publicationGen().
perf_store:commitPublication({book_id="501", revision="r501", epub_path="/non-esj/book.epub",
    entries={{chapter_key="/forum/501/1.html", title="New", href="c1.xhtml", spine_index=1}}})
check(perf_port:findPublication("/non-esj/book.epub").book_id == "501" and find_calls == 5,
    "publicationGen invalidates path cache automatically")

-- One-time TOC verification + intra-volume gotoChapter (0 reload) + zero-read unchanged save():
local fill_calls, goto_xp, perf_xp, perf_idx = 0, nil, "v-xp-1", 1
local perf_ui = {
    document = {file = vol_pub.epub_path},
    rolling = {
        getLastProgress = function() return perf_xp end,
        onGotoXPointer = function(_, target) goto_xp = target; perf_xp = target end,
    },
    toc = {
        fillToc = function(self)
            fill_calls = fill_calls + 1
            self.toc = {{title="VolCh1", xpointer="xp-vol-1"}, {title="VolCh2", xpointer="xp-vol-2"}}
        end,
        getTocIndexByPage = function() return perf_idx end,
    },
}
perf_port:attach(perf_ui, perf_store:findPublicationByPath(vol_pub.epub_path))
advance(0.2)
for i = 1, 5 do
    perf_xp = "v-xp-" .. (i + 1)
    perf_port:observe(perf_ui, "PageUpdate")
    advance(0.2)
end
check(fill_calls == 1, "fillToc runs once per attached document, not on every page turn: " .. fill_calls)
-- Intra-volume chapter jump via gotoChapter (0 document reload):
check(perf_port:gotoChapter(perf_ui, "/forum/500/2.html") == true and goto_xp == "xp-vol-2",
    "intra-volume gotoChapter jumps directly to spine anchor")
check(perf_port:gotoChapter(perf_ui, "/forum/500/999.html") == false, "missing chapter returns false")
-- Zero-read & zero-write dedup on unchanged save():
perf_idx = 2
local first_saved = assert(perf_port:save(perf_ui))
local reads_after, writes_after = get_prog_calls, save_prog_calls
for _ = 1, 5 do
    local again = assert(perf_port:save(perf_ui))
    check(again.local_seq == first_saved.local_seq)
end
check(get_prog_calls == reads_after and save_prog_calls == writes_after,
    "unchanged save() performs 0 DB reads and 0 DB writes")

-- P0-7: suppressAutomaticNavigation resets last_intent_chapter baseline (A dwell -> accept B -> back to A syncs A).
local r_intents = {}
local r_xp, r_idx = "xp-a1", 1
local r_ui = {
    document = {file = vol_pub.epub_path},
    rolling = {
        getLastProgress = function() return r_xp end,
        onGotoXPointer = function(_, target) r_xp = target end,
    },
    toc = {
        toc = {{title="VolCh1", xpointer="xp-a0"}, {title="VolCh2", xpointer="xp-b0"}},
        getTocIndexByPage = function() return r_idx end,
    },
}
local r_port = Reader.new{store=perf_store, on_intent=function(p) r_intents[#r_intents+1]=p end,
    on_notice=function(m) notices[#notices+1]=m end, schedule=schedule, unschedule=unschedule, clock=function() return now end}
r_port:attach(r_ui, perf_store:findPublicationByPath(vol_pub.epub_path)); advance(0.2)
r_xp = "xp-a2"; r_port:observe(r_ui, "PageUpdate"); advance(3)
check(#r_intents == 1 and r_intents[1].chapter_key == "/forum/500/1.html", "dwell in A records intent for A")
-- Accept website at B via suppressAutomaticNavigation: no intent for B, baseline moves to B.
r_port:suppressAutomaticNavigation(function() r_idx = 2; r_xp = "xp-b0" end)
advance(3)
check(#r_intents == 1, "automatic jump to B records no intent")
-- User returns to A and dwells: must deliver a fresh intent for A!
r_idx = 1; r_xp = "xp-a3"; r_port:observe(r_ui, "PageUpdate"); advance(3)
check(#r_intents == 2 and r_intents[2].chapter_key == "/forum/500/1.html", "returning to A after accepting B syncs A")
r_port:observe(r_ui, "CloseDocument")

-- P0-8: Rejected/custom TOC refuses initial chapter_index jump and queues no intent.
local bad_intents, bad_notices, bad_jumps = 0, 0, 0
local bad_xp = "xp-initial"
local bad_ui = {
    document = {file = vol_pub.epub_path},
    rolling = {
        getLastProgress = function() return bad_xp end,
        onGotoXPointer = function(_, target) bad_jumps = bad_jumps + 1; bad_xp = target end,
    },
    toc = {
        toc = {{title="Custom Handmade 1", xpointer="xp-h1"}, {title="Custom Handmade 2", xpointer="xp-h2"}},
        getTocIndexByPage = function() return 1 end,
    },
}
local bad_port = Reader.new{store=perf_store, on_intent=function() bad_intents = bad_intents + 1 end,
    on_notice=function() bad_notices = bad_notices + 1 end, schedule=schedule, unschedule=unschedule, clock=function() return now end}
-- Simulate pending open with chapter_index=2 by using real file path + open_id via ReaderPort.open-like setup:
-- Instead, call open() with a stubbed ReaderUI so pending_open is populated cleanly.
local saved_rui = package.loaded["apps/reader/readerui"]
package.loaded["apps/reader/readerui"] = {showReader = function() end}
assert(Epub.atomicWrite(vol_pub.epub_path, "dummy-epub"))
assert(bad_port:open(vol_pub, {user_initiated = true, chapter_index = 2}))
package.loaded["apps/reader/readerui"] = saved_rui
bad_port:attach(bad_ui, perf_store:findPublicationByPath(vol_pub.epub_path))
advance(3)
check(bad_jumps == 0 and bad_xp == "xp-initial" and bad_intents == 0 and bad_notices == 1,
    "invalid/handmade TOC refuses initial chapter_index jump and shows notice")
bad_port:observe(bad_ui, "CloseDocument")

-- P1: Backward start_at_end into non-final chapter jumps to last page before next chapter anchor.
local goto_page_val = nil
local back_ui = {
    document = {
        file = vol_pub.epub_path,
        getPageFromXPointer = function(_, x) return x == "xp-a0" and 1 or (x == "xp-b0" and 7 or 1) end,
    },
    rolling = {
        getLastProgress = function() return "xp-page-6" end,
        onGotoPage = function(_, p) goto_page_val = p end,
        onGotoXPointer = function() end,
    },
    toc = {
        toc = {{title="VolCh1", xpointer="xp-a0"}, {title="VolCh2", xpointer="xp-b0"}},
        getTocIndexByPage = function() return 1 end,
    },
}
package.loaded["apps/reader/readerui"] = {showReader = function() end}
assert(bad_port:open(vol_pub, {user_initiated = true, chapter_index = 1, start_at_end = true}))
package.loaded["apps/reader/readerui"] = saved_rui
bad_port:attach(back_ui, perf_store:findPublicationByPath(vol_pub.epub_path))
advance(0.2)
check(goto_page_val == 6, "backward start_at_end into chapter 1 lands on page before chapter 2: " .. tostring(goto_page_val))
bad_port:observe(back_ui, "CloseDocument")

-- P0-2: Equal revision with a DIFFERENT rend_id (e.g. .recovered-1.epub) must run _restoreProgress
-- instead of trusting the new file's empty native sidecar, and save() persists the new rend_id.
local rec_store = memoryStore()
local rec_xp = "xp-ch1-start"
local rec_ui = {
    document = {
        file = root .. "/recovered.epub",
        isXPointerInDocument = function(_, v) return v == "/body/DocFragment[2]/body/p/text().9" end,
        getTextFromXPointer = function() return "chapter B mid paragraph" end,
    },
    rolling = {
        getLastProgress = function() return rec_xp end,
        onGotoXPointer = function(_, v) rec_xp = v end,
    },
    toc = {
        toc = {{title="ChA", xpointer="xp-a"}, {title="ChB", xpointer="xp-b"}},
        getTocIndexByPage = function() return rec_xp == "/body/DocFragment[2]/body/p/text().9" and 2 or 1 end,
    },
}
rec_store:saveProgress({
    book_id = "rec", chapter_key = "ch-b", content_revision = "rev-b",
    rend_id = "rend:original", publication_revision = "same-rev",
    xpointer = "/body/DocFragment[2]/body/p/text().9",
    paragraph_digest = Epub.digest("chapter B mid paragraph"), local_seq = 5,
})
local rec_pub = {
    book_id = "rec", rend_id = "rend:recovered", revision = "same-rev",
    epub_path = root .. "/recovered.epub",
    entries = {
        {chapter_key = "ch-a", title = "ChA", content_revision = "rev-a", spine_index = 1},
        {chapter_key = "ch-b", title = "ChB", content_revision = "rev-b", spine_index = 2},
    },
}
local rec_port = Reader.new{store = rec_store, on_intent = function() end, on_notice = function() end,
    schedule = schedule, unschedule = unschedule, clock = function() return now end}
rec_port:attach(rec_ui, rec_pub); advance(0.2)
check(rec_xp == "/body/DocFragment[2]/body/p/text().9" and rec_port.resume_precision == "same-content-xpointer",
    "same revision at a different rend_id runs verified restoration instead of starting at chapter 1")
local rec_saved = assert(rec_port:save(rec_ui))
check(rec_saved.rend_id == "rend:recovered" and rec_store:getProgress("rec").rend_id == "rend:recovered",
    "save() persists the new rend_id even when revision and xpointer match")
rec_port:observe(rec_ui, "CloseDocument")

-- P0-2 (Round 5): ReaderReady (empty doc_settings) -> FlushSettings writes ch1 -> Suspend -> Resume -> capture
-- must still see _had_native_pos == false and restore the exact saved chapter-2 XPointer!
local sus_settings = {}
local sus_xp = "xp-ch1-start"
local sus_ui = {
    document = {
        file = root .. "/recovered.epub",
        isXPointerInDocument = function(_, v) return v == "/body/DocFragment[2]/body/p/text().9" end,
        getTextFromXPointer = function() return "chapter B mid paragraph" end,
    },
    doc_settings = {
        readSetting = function(_, k) return sus_settings[k] end,
        saveSetting = function(_, k, v) sus_settings[k] = v end,
        delSetting = function(_, k) sus_settings[k] = nil end,
    },
    rolling = {
        getLastProgress = function() return sus_xp end,
        onGotoXPointer = function(_, v) sus_xp = v end,
    },
    toc = {
        toc = {{title="ChA", xpointer="xp-a"}, {title="ChB", xpointer="xp-b"}},
        getTocIndexByPage = function() return sus_xp == "/body/DocFragment[2]/body/p/text().9" and 2 or 1 end,
    },
}
local sus_port = Reader.new{store = rec_store, on_intent = function() end, on_notice = function() end,
    schedule = schedule, unschedule = unschedule, clock = function() return now end}
-- Attach with matching revision & rend_id while doc_settings is EMPTY:
sus_port:attach(sus_ui, rec_pub)
-- Early suspend before 150ms capture: KOReader flushes chapter-1 last_xpointer into doc_settings!
sus_settings.last_xpointer = "xp-ch1-start"
sus_port:observe(sus_ui, "Suspend")
sus_port:observe(sus_ui, "Resume")
-- P0-3 (Round 6): Wake-up profile closes ReaderUI BEFORE the rearmed 150ms capture fires!
sus_port:observe(sus_ui, "CloseDocument")
-- Fresh ReaderPort reopens with those flushed settings (last_xpointer="xp-ch1-start", esj_pending_restore=true):
local sus_port2 = Reader.new{store = rec_store, on_intent = function() end, on_notice = function() end,
    schedule = schedule, unschedule = unschedule, clock = function() return now end}
sus_port2:attach(sus_ui, rec_pub)
advance(0.2)
check(sus_xp == "/body/DocFragment[2]/body/p/text().9" and sus_port2.resume_precision == "same-content-xpointer",
    "interrupted capture closed before rearmed capture must not poison next attachment")
check(sus_settings.esj_pending_restore == nil, "pending-restore marker cleared after verified restoration")
sus_port2:observe(sus_ui, "CloseDocument")

-- P0-3 (Round 5): Unverified single-chapter fallback blocks Suspend/CloseDocument saves until real movement!
local blk_store = memoryStore()
blk_store:saveProgress({
    book_id = "blk", chapter_key = "ch-1", content_revision = "rev-new",
    rend_id = "rend:offline", publication_revision = "rev-offline",
    xpointer = "/body/DocFragment[1]/body/p[40]/text().0", local_seq = 12,
})
local blk_xp = "xp-old-online-ch1"
local blk_ui = {
    document = {file = root .. "/online-old.epub"},
    rolling = {getLastProgress = function() return blk_xp end, onGotoXPointer = function() end},
    toc = {toc = {{title = "Handmade Custom TOC", xpointer = "xp-custom"}}, getTocIndexByPage = function() return 1 end},
}
local blk_pub = {
    book_id = "blk", rend_id = "rend:online", revision = "rev-online-old",
    epub_path = root .. "/online-old.epub",
    entries = {{chapter_key = "ch-1", title = "Chapter 1", content_revision = "rev-old", spine_index = 1}},
}
local blk_notices = 0
local blk_port = Reader.new{store = blk_store, on_intent = function() end,
    on_notice = function() blk_notices = blk_notices + 1 end,
    schedule = schedule, unschedule = unschedule, clock = function() return now end}
blk_port:attach(blk_ui, blk_pub); advance(0.2)
check(blk_port.resume_precision == "unavailable" and blk_notices == 1)
-- P2-1: Failed suppressAutomaticNavigation must preserve _save_blocked!
local nav_fail = blk_port:suppressAutomaticNavigation(function() error("boom") end)
check(nav_fail == nil and blk_port._save_blocked == true, "failed suppressed navigation keeps save block")
blk_port:observe(blk_ui, "Suspend")
blk_port:observe(blk_ui, "CloseDocument")
check(blk_store:getProgress("blk").xpointer == "/body/DocFragment[1]/body/p[40]/text().0",
    "unavailable single-chapter restoration must not overwrite saved breakpoint on Suspend or CloseDocument")
-- Once the user genuinely moves to a new page, saving resumes normally:
blk_port:attach(blk_ui, blk_pub); advance(0.2)
blk_xp = "xp-user-turned-page"; blk_port:observe(blk_ui, "PageUpdate"); advance(0.2)
check(assert(blk_port:save(blk_ui)).xpointer == "xp-user-turned-page", "genuine movement unblocks saves")
blk_port:observe(blk_ui, "CloseDocument")

-- P2-1: Dwell suppressed while ReaderUI is covered rearms once uncovered via onUncovered().
local cov_intents = {}
local cov_xp = "xp-cov-1"
local cov_ui = {
    document = {file = vol_pub.epub_path},
    rolling = {getLastProgress = function() return cov_xp end},
    toc = {toc = {{title="VolCh1", xpointer="xp-a"}, {title="VolCh2", xpointer="xp-b"}}, getTocIndexByPage = function() return 2 end},
}
local saved_uim = package.loaded["ui/uimanager"]
local fake_stack = {{widget = cov_ui}, {widget = {covers_fullscreen = true}}}
package.loaded["ui/uimanager"] = {_window_stack = fake_stack}
local cov_port = Reader.new{store = perf_store, on_intent = function(p) cov_intents[#cov_intents + 1] = p end,
    on_notice = function() end, schedule = schedule, unschedule = unschedule, clock = function() return now end}
cov_port:attach(cov_ui, perf_store:findPublicationByPath(vol_pub.epub_path)); advance(0.2)
cov_xp = "xp-cov-2"; cov_port:observe(cov_ui, "PageUpdate"); advance(3)
check(#cov_intents == 0, "dwell does not deliver intent while covered by a fullscreen widget")
table.remove(fake_stack, 2)
cov_port:onUncovered(); advance(3)
check(#cov_intents == 1 and cov_intents[1].chapter_key == "/forum/500/2.html",
    "uncovering rearms a single full dwell and delivers intent")
cov_port:observe(cov_ui, "CloseDocument")
package.loaded["ui/uimanager"] = saved_uim
os.remove(vol_pub.epub_path)

print("PASS reading: EPUB, immutable updates, offline cache, resumable jobs, reader lifecycle, high-perf ReaderPort")
print("EPUB_FIXTURE="..pub.epub_path)
end)
end
