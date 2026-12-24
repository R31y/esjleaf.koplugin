-- luacheck: globals G_defaults G_reader_settings
require("setupkoenv")
local root = assert(os.getenv("ESJ_SOURCE_DIR"))
local evidence = assert(os.getenv("ESJ_EVIDENCE_DIR"))
package.path = root .. "/?.lua;" .. package.path
G_defaults = require("luadefaults"):open()
G_reader_settings = require("luasettings"):open(evidence .. "/settings.reader.lua")
G_reader_settings:saveSetting("language", "zh_CN")
G_reader_settings:saveSetting("extra_plugin_paths", {evidence .. "/plugins"})
G_reader_settings:saveSetting("reader_font_face", "Noto Serif CJK SC")
G_reader_settings:saveSetting("show_cbook_alt_toc", false)
require("gettext").changeLang("zh_CN")
local Device = require("device")
require("document/canvascontext"):init(Device)
require("ui/bidi").setup("zh_CN")
local UIManager = require("ui/uimanager")
local PluginLoader = require("pluginloader")
local loaded = PluginLoader:loadPlugins()
local plugin
local weread
for _, item in ipairs(loaded) do if item.name == "esjleaf" then plugin = item end end
for _, item in ipairs(loaded) do if item.name == "weread" then weread = item end end
assert(plugin, "real PluginLoader did not load esjleaf")
if os.getenv("WEREAD_DIR") then assert(weread, "weread co-install load failed") end
local registered
local ok, instance = PluginLoader:createPluginInstance(plugin, {ui={menu={registerToMainMenu=function(_, p) registered=p end}}})
assert(ok, instance)
assert(registered == instance)
if weread then
    local wok, winst = PluginLoader:createPluginInstance(weread, {ui={menu={registerToMainMenu=function() end}}})
    assert(wok, winst)
    assert(package.loaded["esjleaf.services.application"])
    print("PASS I01: fixed weread and ESJ real PluginLoader instances coexist")
end
local items = {}
instance:addToMainMenu(items)
assert(items.esjleaf and type(items.esjleaf.callback) == "function")
instance:launch()
local library = UIManager._window_stack[#UIManager._window_stack].widget
local completed=false
local email_dialog,password_dialog
local function guarded(fn)
    return function(...)
        local count,args=select("#",...),{...}
        local success, err = xpcall(function() return fn(unpack(args,1,count)) end, debug.traceback)
        if not success then io.stderr:write(tostring(err) .. "\n"); UIManager:quit(1) end
    end
end
UIManager:scheduleIn(0.2, guarded(function()
    UIManager:forceRePaint()
    Device.screen:shot(evidence .. "/native-home.png")
    assert(library.__esj_library, "home did not open the native ESJ library")
    assert(library.nav and #library.nav.items == 4 and library.nav.active == "discover", "home has no bottom navigation")
    assert(library.empty_action, "logged-out home has no login action")
    library:close()
    G_reader_settings:saveSetting("keyboard_layout","zh_CN")
    email_dialog=instance.screens:input("合成邮箱输入验证","无真实凭据",function() end,false,"fake@example.invalid",true)
end))
UIManager:scheduleIn(0.5, guarded(function()
    UIManager:forceRePaint()
    Device.screen:shot(evidence .. "/native-email.png")
    local keyboard=assert(email_dialog._input_widget.keyboard)
    assert(G_reader_settings:readSetting("keyboard_layout")=="en","email keyboard is not English")
    assert(keyboard.KEYS==require("ui/data/keyboardlayouts/en_keyboard").keys,"email native key map is not English")
    UIManager:close(email_dialog)
    assert(G_reader_settings:readSetting("keyboard_layout")=="zh_CN","email dialog did not restore Chinese keyboard")
    password_dialog=instance.screens:input("合成密码输入验证", "无真实凭据", function() end, true, "synthetic-password")
end))
UIManager:scheduleIn(0.8, guarded(function()
    UIManager:forceRePaint()
    Device.screen:shot(evidence .. "/native-password.png")
    assert(password_dialog.text_type == "password", "password field mode differs")
    assert(G_reader_settings:readSetting("keyboard_layout")=="en","password keyboard is not English")
    assert(password_dialog._input_widget.keyboard.KEYS==require("ui/data/keyboardlayouts/en_keyboard").keys,
        "password native key map is not English")
    UIManager:close(password_dialog)
    assert(G_reader_settings:readSetting("keyboard_layout")=="zh_CN","password dialog did not restore Chinese keyboard")
    local Epub = require("esjleaf.infra.epub")
    local paragraphs = {}
    for n=1,100 do paragraphs[#paragraphs+1] = "<p>合成段落 " .. n .. "：固定 KOReader 原生 EPUB 阅读和断点恢复验证。</p>" end
    local publication, err = Epub.build{path=evidence .. "/synthetic.epub",title="ESJ 合成阅读验收",book_id="synthetic",revision="one",
        chapters={{chapter_key="/forum/1/1.html",title="第一章",xhtml=table.concat(paragraphs)}}}
    assert(publication, err and err.message)
    require("apps/reader/readerui"):doShowReader(publication.epub_path)
end))
local saved_xpointer
UIManager:scheduleIn(2, guarded(function()
    local reader = assert(require("apps/reader/readerui").instance, "ReaderUI did not instantiate")
    assert(reader.document:getPageCount() > 2, "synthetic EPUB did not paginate")
    reader.rolling:onGotoPage(3)
    saved_xpointer = reader.document:getXPointer()
    assert(type(saved_xpointer) == "string")
    UIManager:forceRePaint()
    Device.screen:shot(evidence .. "/native-reader.png")
    reader:onClose()
    require("apps/reader/readerui"):doShowReader(evidence .. "/synthetic.epub")
end))
UIManager:scheduleIn(3, guarded(function()
    local reader = assert(require("apps/reader/readerui").instance)
    assert(reader.document:getXPointer() == saved_xpointer, "same-file native XPointer failed to restore")
    reader:onClose()
    local Worker = require("esjleaf.koreader.worker")
    UIManager:scheduleIn(0.2, function() Worker.cancel() end)
    Worker.start("可取消子进程验证", function() require("ffi/util").usleep(5000000); return "late" end, guarded(function(value, err)
        assert(value == nil and err and err.code == "CANCELLED", "worker cancellation failed")
        assert(not Worker.busy, "worker lock leaked")
        local taps=0
        local button=require("ui/widget/button"):new{text="合成导航",width=200,callback=function() taps=taps+1 end}
        -- Earlier reader steps may leave a timed InfoMessage that would take the replayed tap.
        for i=#UIManager._window_stack,1,-1 do
            local w=UIManager._window_stack[i].widget
            if w.modal or w.text then UIManager:close(w) end
        end
        UIManager:show(button); UIManager:forceRePaint()
        require("ui/trapper"):wrap(guarded(function()
            UIManager:scheduleIn(0.2,guarded(function()
                assert(Worker.widget and Worker.widget.text==nil,"quiet worker displays a status message")
                assert(Worker.widget.resend_event==true,"quiet worker does not replay navigation")
                local rect=assert(button.dimen)
                UIManager:handleInputEvent(require("ui/event"):new("Gesture",{ges="tap",pos=require("ui/geometry"):new{
                    x=rect.x+math.floor(rect.w/2),y=rect.y+math.floor(rect.h/2)}}))
            end))
            local quiet,quiet_error=Worker.run("合成后台封面",function() require("ffi/util").usleep(5000000); return "late" end,{quiet=true})
            assert(quiet==nil and quiet_error and quiet_error.code=="CANCELLED","navigation did not cancel quiet work")
            assert(not Worker.busy,"quiet cancellation leaked the worker lock")
            UIManager:scheduleIn(0.2,guarded(function()
                assert(taps==1,"quiet worker consumed or repeated the first navigation tap")
                UIManager:close(button)
                completed=true
                print("PASS L3: synthetic real PluginLoader, native library/InputDialog, English email/password and layout restore, EPUB/ReaderUI exact reopen, subprocess cancellation, quiet work navigation replay")
                UIManager:quit(0)
            end))
        end))
    end))
end))
UIManager:run()
assert(completed,"native integration assertions did not complete")
