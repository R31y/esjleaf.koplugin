-- luacheck: globals G_defaults G_reader_settings
require("setupkoenv")
local root, evidence = assert(os.getenv("ESJ_SOURCE_DIR")), assert(os.getenv("ESJ_EVIDENCE_DIR"))
package.path = root .. "/?.lua;" .. package.path
G_defaults = require("luadefaults"):open()
G_reader_settings = require("luasettings"):open(evidence .. "/settings.reader.lua")
G_reader_settings:saveSetting("extra_plugin_paths", {evidence .. "/plugins"})
G_reader_settings:saveSetting("language", "zh_CN")
require("gettext").changeLang("zh_CN")
local Device = require("device")
require("document/canvascontext"):init(Device)
require("ui/bidi").setup("zh_CN")
local UIManager = require("ui/uimanager")
local PluginLoader = require("pluginloader")
local plugins = PluginLoader:loadPlugins()
local plugin
for _, p in ipairs(plugins) do if p.name == "esjzone" then plugin=p end end
assert(plugin, "PluginLoader did not discover plugin")
local ok, instance = PluginLoader:createPluginInstance(plugin, {ui={menu={registerToMainMenu=function() end}}})
assert(ok, instance)
local Trapper = require("ui/trapper")
local ReaderUI = require("apps/reader/readerui")
local publication
local function check(value, err) assert(value, err and (err.code .. ": " .. err.message) or "expected result"); return value end
local function guarded(fn)
    return function()
        local success, err = xpcall(fn, debug.traceback)
        if not success then io.stderr:write(tostring(err) .. "\n"); UIManager:quit(1) end
    end
end
local function later(delay, fn) UIManager:scheduleIn(delay, guarded(fn)) end
local function coroutine_task(fn)
    Trapper:wrap(guarded(fn))
end
UIManager:show(require("ui/widget/infomessage"):new{text="ESJ 合成闭环验收运行中"})
later(0.1, function()
    coroutine_task(function()
        check(instance.app:run("Mock login", function(c) return c:login("fake@example.invalid", "mock-password", true) end))
        local favorites = check(instance.app:run("Mock favorites", function(c) return c:favorites() end))
        assert(#favorites.items == 2 and favorites.next_cursor)
        local book = check(instance.app:run("Mock catalog", function(c) return c:detail(favorites.items[1].book_id) end))
        assert(#book.entries == 5)
        local services = check(instance:services())
        publication = check(instance.app:run("Mock publication", function()
            -- Signed-in prefetch moves the website to chapter 3. No baseline is
            -- established; actual local reading at chapter 2 must still win.
            return services.reading:prepare(book, {book.entries[1],book.entries[2],book.entries[3]}, {defer_commit=true})
        end))
        check(services.reading:commit(publication))
        check(instance:readerPort():open(publication, {user_initiated=true}))
        later(1, function()
            local reader = assert(ReaderUI.instance)
            local active = assert(PluginLoader:getPluginInstance("esjzone"))
            active.suspended = true -- Preserve outbox for independent inspection before explicit sync.
            assert(active.port and active.port.publication, "main ReaderReady did not associate publication")
            reader.toc:fillToc()
            assert(#reader.toc.toc == 3, "native TOC length differs")
            for index, entry in ipairs(publication.entries) do assert(reader.toc.toc[index].title == entry.title, "TOC title sequence differs") end
            reader.rolling:onGotoXPointer(reader.toc.toc[2].xpointer)
            later(2.8, function()
                coroutine_task(function()
                    local store = check(active.app:accountStore())
                    local progress = check(store:get("progress/1"))
                    local pending = check(store:get("outbox/1"))
                    assert(progress.chapter_key == "/forum/1/2.html" and type(progress.xpointer) == "string", "actual native position was not saved")
                    assert(pending.chapter_key == "/forum/1/2.html", "actual native reading did not queue intent")
                    assert(store:get("sync-base/1")==nil,"fixture unexpectedly established a common sync base")
                    local native_sync = check(active:syncService())
                    local result = check(active.app:run("Mock confirmed visit sync", function() return native_sync:syncBook("1") end))
                    assert(result.state == "synced" and result.remote.chapter_key == "/forum/1/2.html")
                    assert(store:get("outbox/1") == nil, "confirmed event was not removed")
                    local xpointer = progress.xpointer
                    reader:onClose()
                    check(active:readerPort():open(publication, {user_initiated=false}))
                    later(1, function()
                        local reopened = assert(ReaderUI.instance)
                        assert(reopened.rolling:getLastProgress() == xpointer, "plugin EPUB exact logical position did not restore")
                        assert(reopened.document:isXPointerInDocument(xpointer), "saved logical position is absent from DOM")
                        local reopened_plugin = assert(PluginLoader:getPluginInstance("esjzone"))
                        reopened_plugin.suspended = true
                        local reopened_store = check(reopened_plugin.app:accountStore())
                        assert(reopened_store:get("outbox/1") == nil, "automatic reopen generated false reading intent")
                        Device.screen:shot(evidence .. "/roundtrip-reader.png")
                        coroutine_task(function()
                            check(reopened_plugin.app:run("Mock other browser reads chapter 3", function(c)
                                return c.http:request{method="POST",path="/__control",body='{"history":{"1":"3"}}',headers={["Content-Type"]="application/json"}}
                            end))
                            local before=check(reopened_store:get("progress/1"))
                            local forced_sync=check(reopened_plugin:syncService())
                            local forced=check(reopened_plugin.app:run("Mock explicit local overwrite",function() return forced_sync:resolveLocal("1") end))
                            assert(forced.state=="synced" and forced.remote.chapter_key=="/forum/1/2.html")
                            local after=check(reopened_store:get("progress/1"))
                            assert(after.xpointer==before.xpointer and after.local_seq==before.local_seq,"overwrite changed local exact progress")
                            assert(reopened_store:get("outbox/1")==nil)
                            print("PASS manual overwrite restores confirmed local chapter after website moves, preserving exact local progress")
                            check(reopened_plugin.app:run("Mock other browser reads chapter 3 again", function(c)
                                return c.http:request{method="POST",path="/__control",body='{"history":{"1":"3"}}',headers={["Content-Type"]="application/json"}}
                            end))
                            reopened_plugin.screens:continueRemote(book)
                            local started = os.time()
                            local function verify_remote()
                                local remote_reader = ReaderUI.instance
                                local remote_plugin = PluginLoader:getPluginInstance("esjzone")
                                if not remote_reader or not remote_plugin or not remote_plugin.port or not remote_plugin.port.publication
                                    or remote_plugin.port.publication.epub_path == publication.epub_path then
                                    assert(os.time()-started < 15, "website continue did not open remote publication")
                                    return later(0.5, verify_remote)
                                end
                                remote_plugin.suspended = true
                                local remote_pub = remote_plugin.port.publication
                                assert(remote_pub.entries[1].chapter_key == "/forum/1/3.html", "website continue selected incorrect chapter")
                                later(2.8, function()
                                    local remote_store = check(remote_plugin.app:accountStore())
                                    assert(remote_store:get("outbox/1") == nil, "website continue generated false reading intent")
                                    Device.screen:shot(evidence .. "/remote-continue.png")
                                    remote_reader:onClose()
                                    print("PASS L2/L3 mock roundtrip: real login/session, favorites/catalog, signed-in 3-chapter EPUB, main ReaderReady, native TOC mapping, dwell/outbox, visit+server readback, native exact reopen, website chapter continue without automatic intent")
                                    UIManager:quit(0)
                                end)
                            end
                            later(0.5, verify_remote)
                        end)
                    end)
                end)
            end)
        end)
    end)
end)
UIManager:run()
