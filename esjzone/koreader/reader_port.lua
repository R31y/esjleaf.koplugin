local Epub = require("esjzone.infra.epub")
local ReaderPort = {}
ReaderPort.__index = ReaderPort
-- Attempts to re-read saved progress after a storage error before giving up (saves stay blocked).
ReaderPort.CAPTURE_RETRIES = 6
local pending_open = {}
local pending_open_seq = 0
local function failure(code, message) return nil, {code=code,message=message,retryable=false} end
local function ui_manager() return require("ui/uimanager") end
local PENDING_RESTORE_KEY = "esj_pending_restore"
local function clear_pending_restore_marker(ui)
    if not (ui and ui.doc_settings) then return end
    if type(ui.doc_settings.delSetting) == "function" then
        ui.doc_settings:delSetting(PENDING_RESTORE_KEY)
    elseif type(ui.doc_settings.saveSetting) == "function" then
        ui.doc_settings:saveSetting(PENDING_RESTORE_KEY, nil)
    end
end
-- True when ui is not covered by a fullscreen widget above it on KOReader's window stack.
local function is_reader_visible(ui)
    local ok, mgr = pcall(ui_manager)
    local stack = ok and type(mgr) == "table" and mgr._window_stack or nil
    if type(stack) ~= "table" or #stack == 0 then return true end
    for i = #stack, 1, -1 do
        local w = stack[i] and stack[i].widget
        if w == ui then return true end
        if w and w.covers_fullscreen then return false end
    end
    return true
end
local function positionAtBoundary(reader,options)
    if not options or not reader.rolling then return false end
    if options.start_at_end then
        reader.rolling:onGotoPercent(100)
    elseif options.start_at_beginning then
        reader.rolling:onGotoPercent(0)
    else return false end
    return true
end
-- switchDocument closes ReaderUI before showReader's forced repaint. Keep a
-- rendered copy underneath the replacement reader so the shelf cannot flash.
local function holdReaderPage(reader)
    local manager=ui_manager()
    local screen=require("device").screen
    local buffer=screen.bb:copy()
    reader:paintTo(buffer,0,0)
    local hold=require("ui/widget/container/widgetcontainer"):new{
        name="esj_chapter_transition",covers_fullscreen=true,dimen=screen:getSize(),
        paintTo=function(_,bb,x,y) bb:blitFrom(buffer,x,y,0,0,buffer:getWidth(),buffer:getHeight()) end,
        onGesture=function() return true end,onKeyPress=function() return true end,
    }
    local released=false
    local release
    release=function()
        if released then return end
        released=true
        manager:unschedule(release)
        manager:close(hold)
        buffer:free()
    end
    manager:show(hold)
    -- Also release on engine/open failure, whose modal message remains visible.
    manager:scheduleIn(15,release)
    return release
end
function ReaderPort.new(options)
    return setmetatable({store=assert(options.store),on_intent=options.on_intent,on_notice=options.on_notice,
        schedule=options.schedule or function(delay, fn) ui_manager():scheduleIn(delay, fn) end,
        unschedule=options.unschedule or function(fn) ui_manager():unschedule(fn) end,
        clock=options.clock or os.time, generation=0, save_interval=5, dwell_interval=2,
        _path_cache={}, _path_cache_count=0, _path_cache_gen=nil,
        _toc_ref=nil, _toc_valid=nil, _last_saved=nil}, ReaderPort)
end
function ReaderPort:invalidateCache()
    self._path_cache = {}
    self._path_cache_count = 0
    self._path_cache_gen = nil
end
function ReaderPort:_storeGen()
    if type(self.store.publicationGen) == "function" then return self.store:publicationGen() end
    return nil
end
-- Positive + negative in-memory path cache keyed by (file, store:publicationGen()):
-- non-ESJ books miss once per publication change, then perform 0 DB/disk reads on every turn.
function ReaderPort:findPublication(file)
    if not file then return nil end
    local gen = self:_storeGen()
    if gen ~= nil then
        if self._path_cache_gen ~= gen then
            self._path_cache, self._path_cache_count, self._path_cache_gen = {}, 0, gen
        end
        local cached = self._path_cache[file]
        if cached then return cached.hit end
    end
    local pub, err = self.store:findPublicationByPath(file)
    if err then return nil, err end
    if gen ~= nil then
        if self._path_cache_count >= 64 then self._path_cache, self._path_cache_count = {}, 0 end
        self._path_cache[file] = pub and {hit = pub} or {miss = true}
        self._path_cache_count = self._path_cache_count + 1
    end
    return pub
end
function ReaderPort.open(_, publication, options)
    options = options or {}
    if not publication or not publication.epub_path or not Epub.exists(publication.epub_path) then
        return failure("NOT_FOUND", "Offline publication is unavailable")
    end
    local entry_count = #(publication.entries or {})
    local use_boundary = not options.chapter_index or (options.start_at_end and options.chapter_index == entry_count)
    pending_open_seq = pending_open_seq + 1
    local open_id = pending_open_seq
    pending_open[publication.epub_path] = {open_id = open_id, user_initiated=options.user_initiated == true,
        chapter_index=options.chapter_index,start_at_beginning=options.start_at_beginning,start_at_end=options.start_at_end}
    local ReaderUI = require("apps/reader/readerui")
    if ReaderUI.instance then
        -- Defer so a chapter switch never tears down the document inside a page-turn event chain.
        local original=ReaderUI.instance
        ui_manager():nextTick(function()
            if ReaderUI.instance~=original then
                if pending_open[publication.epub_path] and pending_open[publication.epub_path].open_id == open_id then
                    pending_open[publication.epub_path] = nil
                end
                return
            end
            local release=holdReaderPage(original)
            local ok=pcall(original.switchDocument,original,publication.epub_path,true,function(reader)
                if use_boundary then positionAtBoundary(reader,options) end
                ui_manager():nextTick(release)
            end)
            if not ok then
                if pending_open[publication.epub_path] and pending_open[publication.epub_path].open_id == open_id then
                    pending_open[publication.epub_path] = nil
                end
                release()
                ui_manager():show(require("ui/widget/infomessage"):new{text="章节打开失败，请重试。"})
            end
        end)
    else
        ReaderUI:showReader(publication.epub_path,nil,nil,nil,function(reader)
            if use_boundary then positionAtBoundary(reader,options) end
        end)
    end
    return true
end
function ReaderPort:_cancelTimers()
    if self.capture_timer then self.unschedule(self.capture_timer); self.capture_timer = nil end
    if self.dwell_timer then self.unschedule(self.dwell_timer); self.dwell_timer = nil end
    if self.save_timer then self.unschedule(self.save_timer); self.save_timer = nil end
end
function ReaderPort.clearPending(path)
    if path then pending_open[path] = nil else pending_open = {} end
end
function ReaderPort:_scheduleInitialCapture(ui)
    local generation = self.generation
    self.capture_pending = true
    self.suppressed = true
    self.capture_attempts = 0
    local capture
    capture = function()
        self.capture_timer = nil
        if generation ~= self.generation or not ui or not ui.document or self.suspended then return end
        local raw_pending = self.publication and pending_open[self.publication.epub_path]
        -- Only apply or clear pending_open when its open_id strictly matches THIS attach!
        local pending = (raw_pending and self.attached_open_id ~= nil and raw_pending.open_id == self.attached_open_id)
            and raw_pending or nil
        local entry_count = #(self.publication and self.publication.entries or {})
        local at_last_end = pending and pending.start_at_end and pending.chapter_index == entry_count
        local jump_chapter = pending and pending.chapter_index and not at_last_end
        if not jump_chapter and not positionAtBoundary(ui, pending) then
            local _, restore_error = self:_restoreProgress(ui)
            if restore_error then
                -- Unknown saved position: keep saves blocked (a save now could overwrite the position
                -- we failed to restore) and retry this attach with backoff.
                self.last_error = restore_error
                self.capture_attempts = (self.capture_attempts or 0) + 1
                if self.capture_attempts <= ReaderPort.CAPTURE_RETRIES then
                    self.capture_timer = capture
                    self.schedule(math.min(5, 0.5 * 2 ^ (self.capture_attempts - 1)), capture)
                end
                return
            end
        end
        self.last_xpointer = self:_xpointer(ui)
        self.capture_pending = false
        self.suppressed = false
        if self.publication and pending then
            pending_open[self.publication.epub_path] = nil
        end
        if jump_chapter and ui.toc and ui.rolling then
            local toc, valid = self:_ensureToc(ui)
            local entry = self.publication and self.publication.entries and self.publication.entries[pending.chapter_index]
            local item = valid and toc and toc[pending.chapter_index]
            if entry and item and item.xpointer and item.title == entry.title then
                if pending.start_at_end and toc[pending.chapter_index + 1] and toc[pending.chapter_index + 1].xpointer
                    and ui.document and type(ui.document.getPageFromXPointer) == "function"
                    and type(ui.rolling.onGotoPage) == "function" then
                    local start_p = ui.document:getPageFromXPointer(item.xpointer)
                    local next_p = ui.document:getPageFromXPointer(toc[pending.chapter_index + 1].xpointer)
                    if start_p and next_p and next_p > start_p then
                        ui.rolling:onGotoPage(next_p - 1)
                    else
                        ui.rolling:onGotoXPointer(item.xpointer)
                    end
                else
                    ui.rolling:onGotoXPointer(item.xpointer)
                end
                self.last_xpointer = self:_xpointer(ui)
                clear_pending_restore_marker(ui)
                if pending.user_initiated then self:_queueCandidate(ui, self.last_xpointer) end
            else
                -- TOC failed verification (e.g. custom/handmade TOC): do not jump by ordinal,
                -- block local saves until genuine movement, and notify the user.
                self._save_blocked = true
                self:_notice("目录结构已变更，无法自动定位到目标章节，请从目录选择。")
            end
        else
            if not self._save_blocked then clear_pending_restore_marker(ui) end
            if pending and pending.user_initiated and self.resume_precision ~= "unavailable" then
                self:_queueCandidate(ui, self.last_xpointer)
            end
        end
    end
    self.capture_timer = capture
    -- ReaderRolling initializes its stable XPointer during ReaderReady.
    self.schedule(0.15, self.capture_timer)
end
function ReaderPort:attach(ui, publication)
    self:_cancelTimers()
    self.generation = self.generation + 1
    self.ui = ui
    self.publication = publication or self:findPublication(ui and ui.document and ui.document.file)
    self.last_xpointer, self.candidate, self.last_intent_chapter = nil, nil, nil
    self._toc_ref, self._toc_valid, self._last_saved, self._save_blocked = nil, nil, nil, false
    -- Snapshot whether KOReader's doc_settings already held a trustworthy native position at attach
    -- time (BEFORE any early FlushSettings/Suspend can write the initial chapter-1 XPointer).
    -- Persist a pending-restoration marker when untrusted so closing before capture completes
    -- (e.g. a wake-up profile) cannot poison the next attachment's snapshot either.
    local had_native = true
    if ui and ui.doc_settings and type(ui.doc_settings.readSetting) == "function" then
        local pending_marker = ui.doc_settings:readSetting(PENDING_RESTORE_KEY)
        local native_xp = ui.doc_settings:readSetting("last_xpointer")
        local native_per = ui.doc_settings:readSetting("last_percent")
        had_native = (not pending_marker) and ((type(native_xp) == "string" and native_xp ~= "") or (native_per ~= nil))
        if not had_native and self.publication and type(ui.doc_settings.saveSetting) == "function" then
            ui.doc_settings:saveSetting(PENDING_RESTORE_KEY, true)
        end
    end
    self._had_native_pos = had_native
    self.suspended, self.suppressed, self.capture_pending = false, true, false
    local pending = self.publication and pending_open[self.publication.epub_path]
    self.attached_open_id = pending and pending.open_id or nil
    if not self.publication then return false end
    self:_scheduleInitialCapture(ui)
    return true
end
-- Validate the document's TOC against our publication's spine ONCE per attached document (or if
-- KOReader replaces the toc table), avoiding fillToc() and O(N) scans on every PageUpdate.
function ReaderPort:_ensureToc(ui)
    if not (ui and ui.toc) then return nil, false end
    if not ui.toc.toc and type(ui.toc.fillToc) == "function" then ui.toc:fillToc() end
    local toc = ui.toc.toc
    if toc ~= nil and toc == self._toc_ref and self._toc_valid ~= nil then
        return toc, self._toc_valid
    end
    local entries = self.publication and self.publication.entries or {}
    local valid = type(toc) == "table" and #toc == #entries
    if valid then
        for i, entry in ipairs(entries) do
            if toc[i].title ~= entry.title then valid = false; break end
        end
    end
    self._toc_ref = toc
    self._toc_valid = valid
    return toc, valid
end
-- Jump directly to another chapter inside the currently open multi-chapter EPUB (0 document reload).
function ReaderPort:gotoChapter(ui, chapter_key)
    ui = ui or self.ui
    if not (self.publication and ui and ui.rolling and type(ui.rolling.onGotoXPointer) == "function") then
        return false
    end
    local index = self.publication.chapter_to_spine and self.publication.chapter_to_spine[chapter_key]
    if not index then
        for i, entry in ipairs(self.publication.entries or {}) do
            if entry.chapter_key == chapter_key then index = i; break end
        end
    end
    if not index then return false end
    local toc, valid = self:_ensureToc(ui)
    local item = valid and toc and toc[index]
    if not (item and item.xpointer and item.title == self.publication.entries[index].title) then return false end
    self._save_blocked = false
    clear_pending_restore_marker(ui)
    ui.rolling:onGotoXPointer(item.xpointer)
    return true
end
function ReaderPort._xpointer(_, ui)
    if not ui or not ui.document then return nil end
    if ui.rolling and type(ui.rolling.getLastProgress) == "function" then return ui.rolling:getLastProgress() end
    return nil -- Reflowable CREngine only; never infer identity from page percent.
end
function ReaderPort:_position(ui, xp)
    if not self.publication or not xp then return nil end
    local entries, index = self.publication.entries or {}, nil
    local toc, toc_valid
    if #entries == 1 then
        index = 1
        if ui.toc then toc = ui.toc.toc or (type(ui.toc.fillToc) == "function" and select(1, self:_ensureToc(ui)) or nil) end
    elseif ui.toc and type(ui.toc.getTocIndexByPage) == "function" then
        toc, toc_valid = self:_ensureToc(ui)
        if toc_valid then
            local candidate = ui.toc:getTocIndexByPage(xp)
            -- O(1) guard against in-place TOC mutation while avoiding an O(N) scan on every turn.
            if candidate and entries[candidate] and toc[candidate]
                and toc[candidate].title == entries[candidate].title then
                index = candidate
            end
        end
    end
    local entry = index and entries[index]
    if not entry then return nil end
    local position = {book_id=self.publication.book_id, chapter_key=entry.chapter_key,
        content_revision=entry.content_revision, rend_id=self.publication.rend_id,
        publication_revision=self.publication.revision,
        xpointer=xp, source_url=entry.source_url, spine_index=index, updated_at=self.clock()}
    if type(ui.document.getTextFromXPointer) == "function" then
        local text = ui.document:getTextFromXPointer(xp)
        if type(text) == "string" and #text > 0 and #text <= 65536 then position.paragraph_digest = Epub.digest(text) end
    end
    local document = ui.document
    if document and type(document.getPosFromXPointer) == "function" and toc and toc[index] then
        local start = document:getPosFromXPointer(toc[index].xpointer)
        local finish = toc[index+1] and document:getPosFromXPointer(toc[index+1].xpointer)
            or document.info and document.info.doc_height
        local current = document:getPosFromXPointer(xp)
        if start and finish and current and finish > start then
            position.chapter_fraction = math.max(0, math.min(1, (current-start)/(finish-start)))
        end
    end
    return position
end
function ReaderPort:_notice(message)
    if self.on_notice then self.on_notice(message); return end
    local InfoMessage = require("ui/widget/infomessage")
    ui_manager():show(InfoMessage:new{text=message,timeout=6})
end
function ReaderPort:_restoreProgress(ui)
    self.resume_precision = nil
    if not self.publication or not ui.document or not ui.rolling then return end
    local old, oe = self.store:getProgress(self.publication.book_id)
    if oe then return nil, oe end
    -- Trust native sidecar restoration ONLY when revision AND rendition identity match AND
    -- doc_settings ALREADY held a saved position at attach time (immune to early Suspend flush).
    local same_rendition = old and old.publication_revision == self.publication.revision
        and (not old.rend_id or not self.publication.rend_id or old.rend_id == self.publication.rend_id)
    if not old or (same_rendition and self._had_native_pos ~= false) then return end
    local index, entry
    for i, candidate in ipairs(self.publication.entries or {}) do
        if candidate.chapter_key == old.chapter_key then index,entry=i,candidate; break end
    end
    if not entry then
        -- Different single-chapter files are normal navigation, not revisions of
        -- the previous chapter. Keep this file's own native saved position.
        self.resume_precision = "native"
        return
    end
    if ui.toc and type(ui.toc.fillToc) == "function" then ui.toc:fillToc() end
    local toc = ui.toc and ui.toc.toc
    local target
    -- Exact migration only when content bytes match and a known fragment
    -- component can be remapped, then both DOM existence and text are checked.
    if old.content_revision == entry.content_revision and old.xpointer and old.paragraph_digest
        and type(ui.document.isXPointerInDocument) == "function"
        and type(ui.document.getTextFromXPointer) == "function" then
        local candidate, replacements = old.xpointer:gsub("/DocFragment%[%d+%]", "/DocFragment[" .. index .. "]", 1)
        if replacements == 1 and ui.document:isXPointerInDocument(candidate) then
            local text = ui.document:getTextFromXPointer(candidate)
            if type(text) == "string" and Epub.digest(text) == old.paragraph_digest then target=candidate end
        end
    end
    if target then
        self.resume_precision = "same-content-xpointer"
    elseif toc and #toc == #(self.publication.entries or {}) and toc[index] and toc[index].xpointer then
        local matched = true
        for i, chapter in ipairs(self.publication.entries) do
            if toc[i].title ~= chapter.title then matched=false; break end
        end
        if matched then target=toc[index].xpointer; self.resume_precision="chapter-start" end
    end
    if target and type(ui.rolling.onGotoXPointer) == "function" then
        ui.rolling:onGotoXPointer(target)
        if self.resume_precision == "chapter-start" then
            self:_notice("新版正文位置无法精确匹配，已回到上次章节开头；旧文件与标注已保留。")
        end
    else
        self.resume_precision = "unavailable"
        self._save_blocked = true
        self:_notice("新版位置无法验证，请从目录选择章节；旧文件与标注已保留。")
    end
end
function ReaderPort:_queueCandidate(ui, xp)
    if self.suppressed or self.suspended or not xp then return end
    local position = self:_position(ui, xp)
    if not position then return end
    self.candidate = position
    self._deferred_dwell = nil
    if self.dwell_timer then self.unschedule(self.dwell_timer) end
    local generation = self.generation
    self.dwell_timer = function()
        self.dwell_timer = nil
        if generation ~= self.generation or self.suspended or self.suppressed or not ui.document
            or self:_xpointer(ui) ~= xp then return end
        if not is_reader_visible(ui) then
            -- Covered by a fullscreen overlay at expiry: remember candidate and rearm a fresh dwell
            -- once uncovered (onUncovered) without polling.
            self._deferred_dwell = {generation = generation, xp = xp}
            return
        end
        local saved, e = self:save(ui)
        if saved and self.last_intent_chapter ~= saved.chapter_key then
            -- Mark the chapter delivered only once the intent was durably recorded, so a failed
            -- outbox write is retried on the next dwell in the same chapter.
            local delivered, intent_error = true, nil
            if self.on_intent then delivered, intent_error = self.on_intent(saved) end
            if delivered ~= false and intent_error == nil then
                self.last_intent_chapter = saved.chapter_key
            else self.last_error = intent_error end
        elseif not saved then self.last_error = e end
    end
    self.schedule(self.dwell_interval, self.dwell_timer)
end
-- Rearm a single full foreground dwell if a pending candidate was deferred while covered.
function ReaderPort:onUncovered()
    local pending = self._deferred_dwell
    if not pending or self.suspended or self.suppressed or not self.ui or not self.ui.document then return end
    if pending.generation ~= self.generation then self._deferred_dwell = nil; return end
    if not is_reader_visible(self.ui) then return end
    self._deferred_dwell = nil
    if self:_xpointer(self.ui) == pending.xp then
        self:_queueCandidate(self.ui, pending.xp)
    end
end
function ReaderPort:observe(ui, event)
    if event == "ReaderReady" then return self:attach(ui) end
    if event == "CloseDocument" then
        if self.publication then
            local pending = pending_open[self.publication.epub_path]
            -- Only clear pending_open belonging to THIS attached open; never erase a replacement open for the same EPUB.
            if pending and self.attached_open_id ~= nil and pending.open_id == self.attached_open_id then
                pending_open[self.publication.epub_path] = nil
            end
        end
        self:save(ui)
        self:suspend()
        self.publication = nil
        self.attached_open_id = nil
        self.capture_pending = false
        self._toc_ref, self._toc_valid, self._last_saved, self._save_blocked = nil, nil, nil, false
        return true
    end
    if event == "Suspend" then self:save(ui); self:suspend(); return true end
    if event == "Resume" then
        self.suspended = false
        if self.publication and self.capture_pending then
            -- Re-arm initial capture if device suspended before the 0.15s ReaderReady timer fired.
            self:_scheduleInitialCapture(ui or self.ui)
        else
            self.last_xpointer = self:_xpointer(ui)
        end
        return true
    end
    if not self.publication or self.suspended or self.suppressed then return false end
    if event ~= "PageUpdate" and event ~= "PosUpdate" then return false end
    if self.capture_timer then self.unschedule(self.capture_timer) end
    local generation = self.generation
    self.capture_timer = function()
        self.capture_timer = nil
        if generation ~= self.generation or not ui.document or self.suppressed then return end
        local xp = self:_xpointer(ui)
        if xp and xp ~= self.last_xpointer then
            self.last_xpointer = xp
            self._save_blocked = false
            clear_pending_restore_marker(ui)
            self:_queueCandidate(ui, xp)
            if not self.save_timer then
                self.save_timer = function() self.save_timer = nil; self:save(ui) end
                self.schedule(self.save_interval, self.save_timer)
            end
        end
    end
    self.schedule(0.1, self.capture_timer)
    return true
end
function ReaderPort:save(ui)
    -- Never overwrite prior-revision progress while initial capture/restoration is still pending
    -- or after an unverified/unavailable restoration until genuine user movement occurs!
    if self.capture_pending or self._save_blocked then return false end
    ui = ui or self.ui
    local position = self:_position(ui, self:_xpointer(ui))
    if not position then return false end
    local cached = self._last_saved
    if cached and cached.local_seq and cached.book_id == position.book_id
        and cached.xpointer == position.xpointer and cached.chapter_key == position.chapter_key
        and cached.content_revision == position.content_revision
        and cached.rend_id == position.rend_id
        and cached.publication_revision == position.publication_revision then
        return cached.record
    end
    local old, oe = self.store:getProgress(position.book_id)
    if oe then return nil, oe end
    old = old or {}
    local unchanged = old.xpointer == position.xpointer and old.chapter_key == position.chapter_key
        and old.content_revision == position.content_revision
        and old.rend_id == position.rend_id
        and old.publication_revision == position.publication_revision
    position.local_seq = (old.local_seq or 0) + (unchanged and 0 or 1)
    -- Unchanged position: nothing to write (suspend and periodic saves stay read-only).
    if unchanged and old.local_seq then
        self._last_saved = {book_id=position.book_id, xpointer=position.xpointer, chapter_key=position.chapter_key,
            content_revision=position.content_revision, rend_id=position.rend_id,
            publication_revision=position.publication_revision,
            local_seq=position.local_seq, record=position}
        return position
    end
    -- No network and no implicit new reading event here.
    local saved, e = self.store:saveProgress(position)
    if not saved then self._last_saved = nil; return nil, e end
    self._last_saved = {book_id=position.book_id, xpointer=position.xpointer, chapter_key=position.chapter_key,
        content_revision=position.content_revision, rend_id=position.rend_id,
        publication_revision=position.publication_revision,
        local_seq=position.local_seq, record=position}
    return position
end
function ReaderPort:suppressAutomaticNavigation(callback)
    self:_cancelTimers()
    self.suppressed = true
    self.generation = self.generation + 1
    local ok, result = pcall(callback)
    self.last_xpointer = self:_xpointer(self.ui)
    self.capture_pending = false
    self.suppressed = false
    if not ok then return failure("POSITION_UNAVAILABLE", "Cannot navigate to the requested position") end
    -- Reset delivered-chapter baseline to the newly landed chapter without queueing an intent,
    -- so returning to a previously read chapter (A -> accept B -> back to A) properly syncs A.
    local pos = self.last_xpointer and self:_position(self.ui, self.last_xpointer) or nil
    self.last_intent_chapter = pos and pos.chapter_key or nil
    self._last_saved = nil
    self._save_blocked = false
    clear_pending_restore_marker(self.ui)
    return result
end
function ReaderPort:suspend()
    self:_cancelTimers()
    self.generation = self.generation + 1
    self._deferred_dwell = nil
    self.suspended = true
end
return ReaderPort
