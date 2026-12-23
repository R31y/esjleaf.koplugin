-- luacheck: globals G_defaults G_reader_settings
-- Real ReaderUI/CREngine, deterministic synthetic chapters, no website traffic.
require("setupkoenv")
local root,evidence=assert(os.getenv("ESJ_SOURCE_DIR")),assert(os.getenv("ESJ_EVIDENCE_DIR"))
package.path=root.."/?.lua;"..package.path
G_defaults=require("luadefaults"):open()
G_reader_settings=require("luasettings"):open(evidence.."/settings.reader.lua")
G_reader_settings:saveSetting("extra_plugin_paths",{evidence.."/plugins"})
G_reader_settings:saveSetting("reader_font_face","Noto Serif CJK SC")
G_reader_settings:saveSetting("show_cbook_alt_toc",false)
local Device=require("device")
require("document/canvascontext"):init(Device)
require("ui/bidi").setup("en")
require("ui/network/manager").isConnected=function() return false end
local UIManager=require("ui/uimanager")
local PluginLoader=require("pluginloader")
local ReaderUI=require("apps/reader/readerui")
local Epub=require("esjzone.infra.epub")
local clock=require("socket").gettime
local plugin
for _,p in ipairs(PluginLoader:loadPlugins()) do if p.name=="esjzone" then plugin=p end end
local ok,host=PluginLoader:createPluginInstance(assert(plugin),{ui={menu={registerToMainMenu=function() end}}})
assert(ok,host)
host.app.client.account={account_key="synthetic-navigation",auth_state="AUTHENTICATED"}
host.app.client.chapter=function(_,entry)
    require("ffi/util").usleep(80000)
    local paragraphs={}
    for i=1,60 do paragraphs[i]="<p>"..entry.title.." synthetic paragraph "..i..". Chapter navigation retains the last page until the next chapter is ready.</p>" end
    return {xhtml=table.concat(paragraphs),asset_refs={},completeness="complete"}
end
host.app.client.history=function() return {items={}} end
host.app.client.http.request=function() error("unexpected network") end
assert(host.app.store:setPreferences({covers=false,preload=1}))
local store=assert(host.app:accountStore())
local book={book_id="123",title="Synthetic navigation",entries={}}
for i=1,3 do book.entries[i]={kind="chapter",chapter_key="/forum/123/"..i..".html",title="Chapter "..i} end
assert(store:putCacheEntry(host.app:cacheKey("detail",book.book_id),"detail",book,os.time()))
local services=assert(host:services())
local middle=assert(services.reading:prepare(book,{book.entries[2]}))
local notices=0
require("esjzone.koreader.reader_port")._notice=function() notices=notices+1 end
local complete=false
local function guarded(fn)
    return function()
        local success,e=xpcall(fn,debug.traceback)
        if not success then io.stderr:write(tostring(e).."\n"); UIManager:quit(1) end
    end
end
local function later(delay,fn) UIManager:scheduleIn(delay,guarded(fn)) end
-- A real fullscreen shelf behind ReaderUI makes the original flash observable.
local shelf=require("ui/widget/container/widgetcontainer"):new{covers_fullscreen=true}
local shelf_paints=0
function shelf:paintTo(bb) shelf_paints=shelf_paints+1; bb:paintRect(0,0,Device.screen:getWidth(),Device.screen:getHeight(),require("ffi/blitbuffer").COLOR_WHITE) end
UIManager:show(shelf)
local before_paints,started
-- Count real ReaderReady deliveries per instance, not across chapter switches.
local ready_calls,on_ready={},plugin.onReaderReady
function plugin:onReaderReady(...)
    ready_calls[self]=(ready_calls[self] or 0)+1
    return on_ready(self,...)
end
-- An expired login the site has refused: turning pages does not start another preload (each one
-- would send the saved password again). Once renewed, preloading continues.
local real_run,runs=host.app.run,0
host.app.run=function(...) runs=runs+1; return real_run(...) end
host.app.client.account.auth_state="EXPIRED"
later(0.1,function() assert(host:readerPort():open(middle)) end)
local function active() return assert(ReaderUI.instance).esjzone or assert(PluginLoader:getPluginInstance("esjzone")) end
local expired_checks=0
local function wait_preloaded()
    local current=active()
    if host.app.client.account.auth_state=="EXPIRED" then
        if not current.ui.document or not current.ui._esj_hooked then return later(0.1,wait_preloaded) end
        current:schedulePreload()
        expired_checks=expired_checks+1
        if expired_checks<20 then return later(0.1,wait_preloaded) end
        assert(runs==0 and not current.preloaded,"an expired login was used for preloading: "..runs)
        host.app.client.account.auth_state="AUTHENTICATED"
        current:schedulePreload()
    end
    if not current.preloaded then return later(0.1,wait_preloaded) end
    local read=current:services().reading
    assert(read:ready(book,{book.entries[1]}),"previous chapter was not prepared")
    local next_pub=assert(read:ready(book,{book.entries[3]}),"next chapter was not prepared")
    local reader=ReaderUI.instance
    plugin.onReaderReady=on_ready
    assert(ready_calls[current]==1,"onReaderReady calls on the same ESJ instance: "..tostring(ready_calls[current]))
    local listener=assert(reader._esj_listener,"ESJ listener missing after ReaderReady")
    assert(reader[2]==listener,"ESJ listener must precede ReaderStatus")
    local listeners=0
    for _,child in ipairs(reader) do
        if child==reader.status then break end
        if child.onEndOfBook then listeners=listeners+1 end
    end
    assert(listeners==1,"expected one ESJ listener insertion, got "..listeners)
    local end_calls,on_end=0,listener.onEndOfBook
    function listener:onEndOfBook(...)
        end_calls=end_calls+1
        return on_end(self,...)
    end
    reader.rolling:onGotoPage(reader.document:getPageCount())
    UIManager:forceRePaint()
    Device.screen:shot(evidence.."/last-page.png")
    before_paints=shelf_paints
    local saved_xp=reader.rolling:getLastProgress()
    local worker_runs=0
    local original_run=host.app.run
    host.app.run=function(...) worker_runs=worker_runs+1; return original_run(...) end
    started=clock()
    -- Exercise the actual end-of-book listener via the reader's page-turn event.
    reader.rolling:onGotoViewRel(1)
    assert(end_calls==1,"the ESJ listener must receive EndOfBook once")
    print("PASS one ReaderReady per ESJ instance, one listener, one native EndOfBook")
    local function verify_next()
        local next_reader=ReaderUI.instance
        if not next_reader or next_reader.document.file~=next_pub.epub_path then return later(0.01,verify_next) end
        local elapsed=clock()-started
        assert(shelf_paints==before_paints,"shelf repainted during chapter transition")
        assert(worker_runs==0,"cached chapter switch started background/network work before opening")
        assert(notices==0,"normal chapter navigation showed a migration warning")
        assert(next_reader.rolling.current_page==1,"next chapter did not open at the beginning")
        assert(Epub.exists(middle.epub_path),"previous publication was removed")
        print(string.format("PASS cached next chapter: %.3fs, zero worker requests, zero shelf paints",elapsed))
        UIManager:forceRePaint()
        Device.screen:shot(evidence.."/next-chapter.png")
        later(0.25,function()
            host.app.run=original_run
            local next_plugin=active()
            assert(next_plugin:openNeighbor(-1))
            later(0.3,function()
                local previous=assert(ReaderUI.instance)
                assert(previous.document.file==middle.epub_path,"previous chapter did not open")
                assert(previous.rolling:getLastProgress()==saved_xp,"previous chapter lost native saved position")
                assert(notices==0,"previous chapter showed a migration warning")
                assert(shelf_paints==before_paints,"previous transition flashed shelf")
                print("PASS bidirectional prepared chapters, native previous position, no migration notices")
                -- Give the previous file a saved position distinct from its end.
                -- A backward swipe from the next chapter must override it.
                previous.rolling:onGotoPage(2)
                active():openNeighbor(1)
                later(0.3,function()
                    local next_first=assert(ReaderUI.instance)
                    assert(next_first.document.file==next_pub.epub_path and next_first.rolling.current_page==1)
                    next_first.rolling:onSwipe(nil,{direction=next_first.view.inverse_reading_order and "west" or "east"})
                    later(0.3,function()
                        local previous_end=assert(ReaderUI.instance)
                        assert(previous_end.document.file==middle.epub_path,"backward swipe at first page did not cross chapters")
                        assert(previous_end.rolling.current_page==previous_end.document:getPageCount(),"backward boundary restored saved page instead of last page")
                        assert(shelf_paints==before_paints,"backward boundary flashed the shelf")
                        assert(notices==0,"backward boundary showed migration notice")
                        UIManager:forceRePaint()
                        Device.screen:shot(evidence.."/backward-boundary-last-page.png")
                        print("PASS native backward swipe: first page -> previous chapter last page, overriding saved page 2")
                        -- Tiered multi-chapter offline volumes: intra-volume jump = 0 reloads,
                        -- cross-volume boundary opens Volume 2 directly without creating single-chapter EPUBs,
                        -- and non-ESJ book path lookups hit the negative cache with 0 DB reads.
                        local vol_book={book_id="777",title="Tiered Volume Book",entries={}}
                        for i=1,4 do
                            local v=i<=2 and 1 or 2
                            vol_book.entries[i]={kind="chapter",chapter_key="/forum/777/"..i..".html",
                                title="Vol "..v.." Ch "..i,volume_id="v"..v,volume_title="第"..v.."卷"}
                        end
                        assert(store:putCacheEntry(host.app:cacheKey("detail",vol_book.book_id),"detail",vol_book,os.time()))
                        local vol_services=assert(active():services())
                        local vol1=assert(vol_services.reading:prepare(vol_book,{vol_book.entries[1],vol_book.entries[2]},
                            {pub_kind="offline_volume",volume_key="v1",volume_title="第1卷",pinned=true}))
                        local vol2=assert(vol_services.reading:prepare(vol_book,{vol_book.entries[3],vol_book.entries[4]},
                            {pub_kind="offline_volume",volume_key="v2",volume_title="第2卷",pinned=true}))
                        assert(active():readerPort():open(vol1,{user_initiated=true}))
                        later(0.35,function()
                            local vr=assert(ReaderUI.instance)
                            assert(vr.document.file==vol1.epub_path,"Volume 1 did not open")
                            local vp=active()
                            -- Non-ESJ negative cache: first lookup queries SQLite, next 5 do 0 DB reads.
                            local vport=vp:readerPort()
                            local real_find_db=vport.store.findPublicationByPath
                            local db_lookups=0
                            vport.store.findPublicationByPath=function(s,...) db_lookups=db_lookups+1; return real_find_db(s,...) end
                            assert(vport:findPublication("/tmp/unrelated-non-esj.epub")==nil and db_lookups==1)
                            for _=1,5 do assert(vport:findPublication("/tmp/unrelated-non-esj.epub")==nil) end
                            assert(db_lookups==1,"non-ESJ book must hit negative cache with 0 DB reads")
                            vport.store.findPublicationByPath=real_find_db
                            -- Intra-volume chapter switch via catalog overlay: overlay dismissed so ReaderUI
                            -- is visibly topmost, 0 document reloads, XPointer advances to chapter 2.
                            local before_doc=vr.document
                            local xp_before=vr.rolling:getLastProgress()
                            local Rows=require("esjzone.ui.rows")
                            local overlay=Rows:new{title="目录",rows={{text="Vol 1 Ch 2",callback=function() end}}}
                            vp.screens:showWindow(overlay)
                            assert(UIManager:getTopmostVisibleWidget()==overlay,"overlay should cover ReaderUI before selection")
                            vp.screens:read(vol_book,{vol_book.entries[2]},true)
                            later(0.25,function()
                                assert(UIManager:getTopmostVisibleWidget()==vr,"in-place chapter jump must dismiss ESJ overlay before foreground dwell")
                                assert(ReaderUI.instance==vr and vr.document==before_doc,"intra-volume chapter switch must not reload document")
                                assert(vr.rolling:getLastProgress()~=xp_before,"intra-volume gotoChapter did not advance XPointer")
                                -- Save exact mid-chapter progress in vol1, then verify continueLocal() resumes
                                -- without forcing chapter_index (preserving exact breakpoint).
                                vr.rolling:onGotoPage(vr.rolling.current_page + 1)
                                later(0.2,function()
                                    local mid_xp=vr.rolling:getLastProgress()
                                    local mid_pos=assert(vp:readerPort():save(vr))
                                    local saved_mid_digest=mid_pos.paragraph_digest
                                    -- New multi-slice book with no progress starts at slice 1 (chapter 1), not newest slice!
                                    local sliced_book={book_id="778",title="SlicedBook",entries={
                                        {kind="chapter",chapter_key="/forum/778/1.html",title="S Ch 1"},
                                        {kind="chapter",chapter_key="/forum/778/2.html",title="S Ch 2"},
                                    }}
                                    local s1=assert(vol_services.reading:prepare(sliced_book,{sliced_book.entries[1]},
                                        {pub_kind="offline_book",slice_key="book#part-1",slice_index=1,slice_count=2,pinned=true}))
                                    local s2=assert(vol_services.reading:prepare(sliced_book,{sliced_book.entries[2]},
                                        {pub_kind="offline_book",slice_key="book#part-2",slice_index=2,slice_count=2,pinned=true}))
                                    assert(s1 and s2)
                                    -- Spy on open() to verify continueLocal selects s1 (ch 1) for new book and vol1 without chapter_index for resume.
                                    local orig_open=vp:readerPort().open
                                    local seen_opens={}
                                    vp:readerPort().open=function(_,pub_arg,opts_arg)
                                        seen_opens[#seen_opens+1]={pub=pub_arg,opts=opts_arg}
                                        return true
                                    end
                                    vp.screens:continueLocal(vol_book)
                                    vp.screens:continueLocal(sliced_book)
                                    -- Saved chapter not in any active offline EPUB: never silently opens chapter 1!
                                    local missing_book={book_id="779",title="RemovedSaved",entries={
                                        {kind="chapter",chapter_key="/forum/779/1.html",title="Ch 1"},
                                        {kind="chapter",chapter_key="/forum/779/2.html",title="Ch 2"},
                                    }}
                                    local only_ch1=assert(vol_services.reading:prepare(missing_book,{missing_book.entries[1]},
                                        {pub_kind="offline_book",pinned=true}))
                                    assert(only_ch1 and store:saveProgress({book_id="779",chapter_key="/forum/779/2.html",
                                        publication_revision="old-rev",xpointer="saved-ch2",local_seq=3}))
                                    local read_calls={}
                                    local orig_read=vp.screens.read
                                    vp.screens.read=function(_,b,es,ui_flag) read_calls[#read_calls+1]={b=b,es=es,ui=ui_flag} end
                                    vp.screens:continueLocal(missing_book)
                                    vp.screens.read=orig_read
                                    vp:readerPort().open=orig_open
                                    assert(seen_opens[1].pub.epub_path==vol1.epub_path and seen_opens[1].opts.chapter_index==nil,
                                        "continueLocal with saved progress must not force chapter_index (preserves exact breakpoint "..tostring(mid_xp)..")")
                                    assert(seen_opens[2].pub.epub_path==s1.epub_path,
                                        "continueLocal on a new sliced book must open slice 1, not the newest slice")
                                    assert(#seen_opens==2 and #read_calls==1 and read_calls[1].es[1].chapter_key=="/forum/779/2.html"
                                        and read_calls[1].ui==false,
                                        "continueLocal with removed saved chapter must open saved chapter (not chapter 1)")
                                    -- Host-menu openNeighbor(-1, false) with an ESJ overlay open above ReaderUI
                                    -- must also dismiss the overlay before jumping in-place!
                                    local overlay2=Rows:new{title="书架",rows={{text="Item",callback=function() end}}}
                                    vp.screens:showWindow(overlay2)
                                    assert(UIManager:getTopmostVisibleWidget()==overlay2)
                                    assert(vp:openNeighbor(-1,false))
                                    assert(UIManager:getTopmostVisibleWidget()==vr,"host-menu openNeighbor must dismiss ESJ overlay before jumping")
                                    -- End-of-volume boundary transitions directly to Volume 2 with 0 network/worker calls.
                                    local cross_runs=0
                                    local orig_run=host.app.run
                                    host.app.run=function(...) cross_runs=cross_runs+1; return orig_run(...) end
                                    assert(vp:openNeighbor(1,true))
                                    later(0.35,function()
                                        host.app.run=orig_run
                                        local vr2=assert(ReaderUI.instance)
                                        assert(vr2.document.file==vol2.epub_path,"cross-volume boundary did not open Volume 2 directly")
                                        assert(cross_runs==0,"cross-volume boundary to offline Volume 2 must not trigger worker/network")
                                        assert(#store:listPublications("777")==2,"must not create duplicate single-chapter EPUB for Volume 2")
                                        print("PASS tiered offline volumes: overlay dismissed + intra-volume 0 reloads, continueLocal exact/slice1, cross-volume 0 network, non-ESJ 0 DB reads")
                                        print("VOLUME_EPUB="..vol1.epub_path)
                                        -- P0-3 real ReaderUI regression: same revision + same rend_id with
                                        -- missing native sidecar restores exact chapter-2 breakpoint (not ch 1).
                                        local saved_mid=assert(store:getProgress("777"))
                                        vr2:onClose()
                                        local DocSettings=require("docsettings")
                                        -- Restore vol1's exact chapter-2 progress (saved earlier) with matching
                                        -- revision and rend_id, then purge vol1's native sidecar before reopening.
                                        local vol1_row=assert(store:findPublicationByPath(vol1.epub_path))
                                        assert(store:saveProgress({
                                            book_id="777",chapter_key="/forum/777/2.html",
                                            content_revision=vol1_row.entries[2].content_revision,
                                            rend_id=vol1_row.rend_id,publication_revision=vol1_row.revision,
                                            xpointer=mid_xp,paragraph_digest=saved_mid_digest,
                                            local_seq=(saved_mid.local_seq or 1)+1,updated_at=os.time(),
                                        }))
                                        local sdr_file=DocSettings:findSidecarFile(vol1.epub_path)
                                        if sdr_file then os.remove(sdr_file); os.remove(sdr_file..".old") end
                                        assert(not DocSettings:hasSidecarFile(vol1.epub_path),"sidecar purged")
                                        assert(host:readerPort():open(vol1,{user_initiated=true}))
                                        later(0.4,function()
                                            local vr_re=assert(ReaderUI.instance)
                                            assert(vr_re.document.file==vol1.epub_path)
                                            local re_xp=vr_re.rolling:getLastProgress()
                                            assert(re_xp==mid_xp,
                                                "missing native sidecar at same path must restore exact saved chapter-2 XPointer, got "..tostring(re_xp).." expected "..tostring(mid_xp))
                                            print("PASS same-path missing-sidecar reopen restores exact saved chapter-2 XPointer")
                                            -- P0-2 (Round 6): When the cached catalog drops the final chapter of an
                                            -- open offline volume (context.last == nil), a forward boundary turn must
                                            -- NOT fall back to context.first and jump backward!
                                            -- Catalog [1,3,4]: vol1's physical last chapter 2 is gone, so the old
                                            -- `context.last or context.first` fallback would pick chapter 1 and
                                            -- read its catalog neighbour (chapter 3). It must refuse instead.
                                            local vp_re=active()
                                            local infos={}
                                            local orig_info=vp_re.screens.info
                                            vp_re.screens.info=function(s,msg,...) infos[#infos+1]=msg; return orig_info(s,msg,...) end
                                            local orig_nb_read=vp_re.screens.read
                                            local reads=0
                                            vp_re.screens.read=function(...) reads=reads+1; return orig_nb_read(...) end
                                            local shrunk_book={book_id="777",title="Tiered Volume Book",
                                                entries={vol_book.entries[1],vol_book.entries[3],vol_book.entries[4]}}
                                            assert(store:putCacheEntry(host.app:cacheKey("detail","777"),"detail",shrunk_book,os.time()))
                                            assert(vp_re:openNeighbor(1,true))
                                            assert(reads==0 and infos[#infos] and infos[#infos]:find("目录已变更",1,true),
                                                "forward boundary turn with removed final chapter must refuse and notify")
                                            -- Reordered catalog [2,1,3,4]: forward from vol1's physical end (chapter 2)
                                            -- has catalog neighbour 1, which lies inside the open spine: refuse.
                                            local reordered={book_id="777",title="Tiered Volume Book",
                                                entries={vol_book.entries[2],vol_book.entries[1],vol_book.entries[3],vol_book.entries[4]}}
                                            assert(store:putCacheEntry(host.app:cacheKey("detail","777"),"detail",reordered,os.time()))
                                            local n_infos=#infos
                                            assert(vp_re:openNeighbor(1,true))
                                            later(0.3,function()
                                                vp_re.screens.info,vp_re.screens.read=orig_info,orig_nb_read
                                                assert(reads==0 and #infos==n_infos+1 and infos[#infos]:find("目录已变更",1,true),
                                                    "reordered catalog boundary turn must refuse a neighbour inside the open spine")
                                                assert(ReaderUI.instance==vr_re and vr_re.rolling:getLastProgress()==mid_xp,
                                                    "reordered catalog boundary turn must not jump backward")
                                                -- Cross-file reorder [2,3,4,1]: the immediate neighbour (3) lies outside
                                                -- vol1, but vol1's chapter 1 now comes after vol2's chapter 4, so forward
                                                -- turns would cycle vol1 -> vol2 -> vol1. It must be refused as well.
                                                local looped={book_id="777",title="Tiered Volume Book",
                                                    entries={vol_book.entries[2],vol_book.entries[3],vol_book.entries[4],vol_book.entries[1]}}
                                                assert(store:putCacheEntry(host.app:cacheKey("detail","777"),"detail",looped,os.time()))
                                                vp_re.screens.info=function(s,msg,...) infos[#infos+1]=msg; return orig_info(s,msg,...) end
                                                vp_re.screens.read=function(...) reads=reads+1; return orig_nb_read(...) end
                                                local n2=#infos
                                                assert(vp_re:openNeighbor(1,true))
                                                vp_re.screens.info,vp_re.screens.read=orig_info,orig_nb_read
                                                assert(reads==0 and #infos==n2+1 and infos[#infos]:find("目录已变更",1,true),
                                                    "cross-file reorder boundary turn must refuse instead of looping")
                                                print("PASS boundary turns refuse removed-endpoint fallback and reordered in-spine neighbours")
                                                complete=true
                                                vr_re:onClose()
                                                UIManager:quit(0)
                                            end)
                                        end)
                                    end)
                                end)
                            end)
                        end)
                    end)
                end)
            end)
        end)
    end
    later(0.01,verify_next)
end
later(0.5,wait_preloaded)
UIManager:run()
assert(complete,"navigation assertions did not complete")
