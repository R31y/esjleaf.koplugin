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
later(0.1,function() assert(host:readerPort():open(middle)) end)
local function active() return assert(ReaderUI.instance).esjzone or assert(PluginLoader:getPluginInstance("esjzone")) end
local function wait_preloaded()
    local current=active()
    if not current.preloaded then return later(0.1,wait_preloaded) end
    local read=current:services().reading
    assert(read:ready(book,{book.entries[1]}),"previous chapter was not prepared")
    local next_pub=assert(read:ready(book,{book.entries[3]}),"next chapter was not prepared")
    local reader=ReaderUI.instance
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
                        complete=true
                        print("PASS native backward swipe: first page -> previous chapter last page, overriding saved page 2")
                        previous_end:onClose()
                        UIManager:quit(0)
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
