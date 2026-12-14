local DownloadQueue = require("esjzone.services.download_queue")
local Download = require("esjzone.services.download")
local Reading = require("esjzone.services.reading")
local Epub = require("esjzone.infra.epub")
local Hash = require("esjzone.infra.hash")
local MemoryStore = require("spec.helpers.memory_store")

local function tmpdir()
    local path = os.tmpname()
    os.remove(path)
    assert(Epub.mkdir(path))
    return path
end

local function write_stage(dir, name, data)
    local p = dir .. "/" .. name
    local f = assert(io.open(p, "wb"))
    f:write(data)
    f:close()
    return p
end

local function fake_bus()
    local bus = {
        submitted = {},
        cancelled = {},
        sessions = {},
        cookie_updates = {},
        network_down = false,
        seq = 0,
    }
    function bus:isNetworkDown() return self.network_down end
    function bus:onSessionChanged(gen, jar) self.sessions[#self.sessions + 1] = {gen = gen, jar = jar} end
    function bus:updateCookies(jar) self.cookie_updates[#self.cookie_updates + 1] = jar end
    function bus:submit(op, payload, opts, on_done)
        self.seq = self.seq + 1
        local id = "b-" .. self.seq
        local rec = {id = id, op = op, payload = payload, opts = opts, on_done = on_done}
        self.submitted[#self.submitted + 1] = rec
        return id
    end
    function bus:cancel(id) self.cancelled[#self.cancelled + 1] = id; return true end
    return bus
end

local function fake_harness()
    local root = tmpdir()
    local stage = root .. "/staging"
    assert(Epub.mkdir(stage))
    local store = MemoryStore.new(root)
    local client = {capabilities = {chapter_fetch_side_effect = "accepted"}}
    local reading = Reading.new{store = store, client = client, root = root}
    local download = Download.new{store = store, reading = reading, account_key = "acct-q",
        has_sidecar = function() return false end, active_doc_path = function() return nil end}
    local bus = fake_bus()
    local now = 1000
    local timers, notices, summaries = {}, {}, {}
    local online = true
    local account_key, gen = "acct-q", 1
    local current_jar = {{name = "sid", value = "v1"}}
    local synced_jars = {}
    local cover_fetch_calls = 0
    local cover_skip_flags = {}
    reading.cover = function(_, opts)
        cover_fetch_calls = cover_fetch_calls + 1
        cover_skip_flags[#cover_skip_flags + 1] = opts and opts.skip_cover_fetch == true
        return nil
    end
    local function schedule(delay, fn) timers[#timers + 1] = {at = now + (delay or 0), fn = fn} end
    local function unschedule(fn)
        for i = #timers, 1, -1 do if timers[i].fn == fn then table.remove(timers, i) end end
    end
    local function drain(until_t)
        local target = until_t or now
        local ran = 0
        while true do
            local idx
            for i, tm in ipairs(timers) do
                if tm.at <= target and (not idx or tm.at < timers[idx].at) then idx = i end
            end
            if not idx then break end
            local tm = table.remove(timers, idx)
            if tm.at > now then now = tm.at end
            tm.fn()
            ran = ran + 1
            assert(ran < 50, "infinite timer loop")
        end
        if target > now then now = target end
    end
    local q = DownloadQueue.new{
        bus = bus,
        context = function()
            if not account_key then return nil end
            return {
                services = {store = store, reading = reading, download = download},
                snapshot = {account = {account_key = account_key}, generation = gen, jar = current_jar},
                capabilities = client.capabilities,
                sync_cookies = function(jar)
                    synced_jars[#synced_jars + 1] = jar
                    current_jar = jar
                end,
            }
        end,
        schedule = schedule,
        unschedule = unschedule,
        clock = function() return now end,
        is_online = function() return online and not bus.network_down end,
        notify = function(msg) notices[#notices + 1] = msg end,
        on_change = function(sum) summaries[#summaries + 1] = sum end,
        throttle_s = 2,
        max_auto_retries = 2,
    }
    return {
        q = q, bus = bus, download = download, reading = reading, store = store, stage = stage,
        notices = notices, summaries = summaries, timers = timers, drain = drain,
        synced_jars = synced_jars, cover_skip_flags = cover_skip_flags,
        set_online = function(v) online = v; bus.network_down = not v end,
        set_now = function(v) now = v end,
        set_account = function(k, g) account_key, gen = k, g; current_jar = {{name = "sid", value = "v" .. tostring(g)}} end,
        set_jar = function(jar) current_jar = jar end,
        get_jar = function() return current_jar end,
    }
end

return function(t)
    t.test("state labels distinguish every background download state", function()
        t.eq(DownloadQueue.stateLabel({state = "FETCH_CHAPTERS"}, {offline = true}), "网络离线暂停")
        t.eq(DownloadQueue.stateLabel({state = "PAUSED"}, {offline = true}), "已暂停")
        t.eq(DownloadQueue.stateLabel({state = "WAITING_PASSWORD"}), "需章节密码")
        t.eq(DownloadQueue.stateLabel({state = "RETRY_WAIT", retry_at = 1045}, {now = 1000}), "等待重试（45秒）")
        t.eq(DownloadQueue.stateLabel({state = "BLOCKED", last_error = "AUTH_REQUIRED"}), "需重新登录")
        t.eq(DownloadQueue.stateLabel({state = "FAILED", completed = {a = "r1"}, selected_chapters = {{}, {}}}), "部分失败")
        t.eq(DownloadQueue.stateLabel({state = "FAILED", completed = {}, selected_chapters = {{}}}), "失败")
        t.eq(DownloadQueue.stateLabel({state = "CANCELLED_RESUMABLE"}), "已取消")
        t.eq(DownloadQueue.stateLabel({state = "READY"}), "已完成")
    end)

    t.test("background queue fetches via worker, cleans staged files, builds EPUB, leaves zero timers", function()
        local h = fake_harness()
        local book = {book_id = "10", title = "后台测试书", author = "作者"}
        local entries = {
            {chapter_key = "/forum/10/1.html", title = "第一章", kind = "chapter"},
            {chapter_key = "/forum/10/2.html", title = "第二章", kind = "chapter"},
        }
        local job = assert(h.download:enqueue({book = book, entries = entries}))
        h.q:enqueueAndStart(job)
        h.drain()
        t.eq(#h.bus.submitted, 1)
        t.eq(h.bus.submitted[1].op, "fetch_chapter")
        t.eq(h.bus.submitted[1].opts.lane, "background")
        t.eq(#h.bus.sessions, 1)

        local x1 = "<p>第一章正文</p>"
        local s1 = write_stage(h.stage, "c1.part", x1)
        h.bus.submitted[1].on_done({
            chapter_key = "/forum/10/1.html", title = "第一章",
            content_revision = Epub.digest(x1), xhtml_path = s1, xhtml_sha256 = Hash.sha256(x1),
            assets = {}, staged_paths = {s1},
        })
        t.ok(not Epub.exists(s1), "staged file 1 must be unlinked after commit")
        h.drain()
        t.eq(#h.bus.submitted, 2)

        local x2 = "<p>第二章正文</p>"
        local s2 = write_stage(h.stage, "c2.part", x2)
        h.bus.submitted[2].on_done({
            chapter_key = "/forum/10/2.html", title = "第二章",
            content_revision = Epub.digest(x2), xhtml_path = s2, xhtml_sha256 = Hash.sha256(x2),
            assets = {}, staged_paths = {s2},
        })
        t.ok(not Epub.exists(s2), "staged file 2 must be unlinked after commit")
        h.drain()
        local jobs = h.download:list()
        t.eq(jobs[1].state, "READY")
        t.ok(Epub.exists(jobs[1].publication.epub_path))
        t.eq(h.q:summary(), nil)
        t.ok(not h.q:hasActiveTimer(), "idle queue must leave zero timers")
    end)

    t.test("password chapter pauses as WAITING_PASSWORD without modal and unlocks explicitly", function()
        local h = fake_harness()
        local book = {book_id = "11", title = "密码书", author = "作者"}
        local entries = {{chapter_key = "/forum/11/1.html", title = "密章", kind = "chapter"}}
        local job = assert(h.download:enqueue({book = book, entries = entries}))
        h.q:enqueueAndStart(job)
        h.drain()
        t.eq(#h.bus.submitted, 1)
        t.eq(h.bus.submitted[1].payload.password, nil)

        h.bus.submitted[1].on_done(nil, {code = "PASSWORD_REQUIRED", retryable = false})
        h.drain()
        local jobs = h.download:list()
        t.eq(jobs[1].state, "WAITING_PASSWORD")
        t.ok(h.q:summary() ~= nil and h.q:summary().text:find("需章节密码", 1, true) ~= nil)
        t.ok(not h.q:hasActiveTimer(), "waiting password must not spin timers")

        assert(h.download:resume(jobs[1]))
        h.q:unlock(jobs[1].job_id, "secret-123", "/forum/11/1.html")
        h.drain()
        t.eq(#h.bus.submitted, 2)
        t.eq(h.bus.submitted[2].payload.password, "secret-123")

        local x = "<p>解锁后的正文</p>"
        local s = write_stage(h.stage, "pw.part", x)
        h.bus.submitted[2].on_done({
            chapter_key = "/forum/11/1.html", title = "密章",
            content_revision = Epub.digest(x), xhtml_path = s, xhtml_sha256 = Hash.sha256(x),
            assets = {}, staged_paths = {s},
        })
        h.drain()
        t.eq(h.download:list()[1].state, "READY")
        t.eq(next(h.q._secrets), nil, "password cleared from memory after use")
        t.ok(h.cover_skip_flags[1] == true, "background build must pass skip_cover_fetch=true")
    end)

    t.test("unlock secret is bound to its exact chapter and never spills when cached externally", function()
        local h = fake_harness()
        local book = {book_id = "15", title = "密章隔离书", author = "作者"}
        local entries = {
            {chapter_key = "/forum/15/1.html", title = "密章A", kind = "chapter"},
            {chapter_key = "/forum/15/2.html", title = "密章B", kind = "chapter"},
        }
        local job = assert(h.download:enqueue({book = book, entries = entries}))
        h.q:enqueueAndStart(job)
        h.drain()
        h.bus.submitted[1].on_done(nil, {code = "PASSWORD_REQUIRED", retryable = false})
        h.drain()
        -- User independently opens and caches chapter A before unlocking the job.
        local x1 = "<p>外部解锁的章A</p>"
        local dir = h.reading.root .. "/content/books/15/_2fforum_2f15_2f1_2ehtml"
        assert(Epub.mkdir(dir))
        local p1 = dir .. "/" .. Epub.digest(x1) .. ".xhtml"
        assert(Epub.atomicWrite(p1, x1))
        assert(h.store:upsertChapterBlob({
            book_id = "15", chapter_key = "/forum/15/1.html", title = "密章A",
            xhtml_path = p1, content_revision = Epub.digest(x1), assets = {}, completeness = "complete",
        }))
        assert(h.download:resume(job.job_id))
        h.q:unlock(job.job_id, "secret-for-A", "/forum/15/1.html")
        h.drain()
        t.eq(#h.bus.submitted, 2)
        t.eq(h.bus.submitted[2].payload.entry.chapter_key, "/forum/15/2.html")
        t.eq(h.bus.submitted[2].payload.password, nil, "secret for chapter A must never be sent to chapter B")
    end)

    t.test("finite automatic retry cap stops retrying and failed build commit never spins at 0 delay", function()
        local h = fake_harness()
        local book = {book_id = "16", title = "上限书", author = "作者"}
        local entries = {{chapter_key = "/forum/16/1.html", title = "一", kind = "chapter"}}
        local job = assert(h.download:enqueue({book = book, entries = entries}))
        h.q:enqueueAndStart(job)
        h.drain()
        -- max_auto_retries = 2: attempts 1 and 2 enter RETRY_WAIT; attempt 3 transitions to FAILED.
        for attempt = 1, 3 do
            h.bus.submitted[attempt].on_done(nil, {code = "TIMEOUT", retryable = true})
            h.drain()
            local cur = h.download:list()[1]
            if attempt <= 2 then
                t.eq(cur.state, "RETRY_WAIT")
                h.drain(cur.retry_at + 1)
            else
                t.eq(cur.state, "FAILED")
                t.ok(not h.q:hasActiveTimer(), "exhausted retries must stop scheduling")
            end
        end

        -- Build commit failure when storage is completely full (even persisting FAILED fails):
        -- must stop pumping immediately instead of spinning at 0 delay.
        local h2 = fake_harness()
        local b2 = {book_id = "17", title = "满盘书", author = "作者"}
        local e2 = {{chapter_key = "/forum/17/1.html", title = "一", kind = "chapter"}}
        local j2 = assert(h2.download:enqueue({book = b2, entries = e2}))
        local x = "<p>正文</p>"
        local d = h2.reading.root .. "/content/books/17/_2fforum_2f17_2f1_2ehtml"
        assert(Epub.mkdir(d))
        local px = d .. "/" .. Epub.digest(x) .. ".xhtml"
        assert(Epub.atomicWrite(px, x))
        assert(h2.store:upsertChapterBlob({
            book_id = "17", chapter_key = "/forum/17/1.html", title = "一",
            xhtml_path = px, content_revision = Epub.digest(x), assets = {}, completeness = "complete",
        }))
        local orig_commit = h2.store.commitJobStep
        local fail_builds = 0
        local block_all_commits = false
        h2.store.commitJobStep = function(s, jb, dirty, pubs, opts)
            if pubs or block_all_commits then
                block_all_commits = true
                if pubs then fail_builds = fail_builds + 1 end
                return nil, {code = "DISK_FULL", message = "no space", retryable = false}
            end
            return orig_commit(s, jb, dirty, pubs, opts)
        end
        h2.q:enqueueAndStart(j2)
        h2.drain()
        t.eq(fail_builds, 1, "DISK_FULL build failure must not spin even when FAILED cannot be saved")
        t.ok(not h2.q:hasActiveTimer(), "failed build must leave zero timers")
    end)

    t.test("single transport NETWORK_OFFLINE while connected retries per-job without stranding queue", function()
        local h = fake_harness()
        local j1 = assert(h.download:enqueue({book = {book_id = "18", title = "书1", author = "A"},
            entries = {{chapter_key = "/forum/18/1.html", title = "1", kind = "chapter"}}}))
        local j2 = assert(h.download:enqueue({book = {book_id = "19", title = "书2", author = "A"},
            entries = {{chapter_key = "/forum/19/1.html", title = "1", kind = "chapter"}}}))
        h.q:enqueueAndStart(j1)
        h.q:enqueueAndStart(j2)
        h.drain()
        local first_ch = h.bus.submitted[1].payload.entry.chapter_key
        -- Device is still online, but this single request got NETWORK_OFFLINE (e.g. DNS blip).
        h.bus.submitted[1].on_done(nil, {code = "NETWORK_OFFLINE", retryable = true})
        h.drain()
        t.eq(#h.bus.submitted, 2, "second job must still run instead of stranding the whole queue")
        t.ok(h.bus.submitted[2].payload.entry.chapter_key ~= first_ch, "must advance the other job")
    end)

    t.test("same-generation cookie refresh uses updateCookies and stale receipts never clobber newer cookies", function()
        local h = fake_harness()
        local j = assert(h.download:enqueue({book = {book_id = "20", title = "续期书", author = "A"},
            entries = {
                {chapter_key = "/forum/20/1.html", title = "1", kind = "chapter"},
                {chapter_key = "/forum/20/2.html", title = "2", kind = "chapter"},
            }}))
        h.q:enqueueAndStart(j)
        h.drain()
        t.eq(#h.bus.sessions, 1)
        -- Foreground silent renewal replaced cookies while keeping generation == 1.
        h.set_jar({{name = "sid", value = "renewed"}})
        local x1 = "<p>章一</p>"
        local s1 = write_stage(h.stage, "r1.part", x1)
        h.bus.submitted[1].on_done({
            chapter_key = "/forum/20/1.html", title = "1",
            content_revision = Epub.digest(x1), xhtml_path = s1, xhtml_sha256 = Hash.sha256(x1),
            assets = {}, staged_paths = {s1},
            cookies = {{name = "sid", value = "v1"}},
        })
        t.eq(#h.synced_jars, 0, "stale receipt must not overwrite renewed cookies")
        t.eq(h.get_jar()[1].value, "renewed")
        h.drain()
        t.eq(#h.bus.sessions, 1, "same-gen cookie refresh must not reset_session")
        t.eq(#h.bus.cookie_updates, 1, "same-gen cookie refresh must push via updateCookies")
    end)

    t.test("manual resume resets persisted attempts while preserving future Retry-After", function()
        local h = fake_harness()
        local j = assert(h.download:enqueue({book = {book_id = "21", title = "重开书", author = "A"},
            entries = {{chapter_key = "/forum/21/1.html", title = "1", kind = "chapter"}}}))
        h.q:enqueueAndStart(j)
        h.drain()
        for attempt = 1, 3 do
            h.bus.submitted[attempt].on_done(nil, {code = "TIMEOUT", retryable = true})
            h.drain()
            local cur = h.download:list()[1]
            if attempt <= 2 then h.drain(cur.retry_at + 1) end
        end
        t.eq(h.download:list()[1].state, "FAILED")
        -- Resume by ID must persist attempts=0 into download_job_items, giving a fresh retry budget.
        assert(h.download:resume(j.job_id))
        local reloaded = h.download:list()[1]
        t.eq(reloaded.state, "QUEUED")
        h.q:start()
        h.drain()
        t.eq(#h.bus.submitted, 4)
        h.bus.submitted[4].on_done(nil, {code = "TIMEOUT", retryable = true})
        h.drain()
        t.eq(h.download:list()[1].state, "RETRY_WAIT", "reloaded job after resume must have a fresh retry budget")

        -- Server Retry-After on resume keeps state in RETRY_WAIT until deadline passes.
        local cur = h.download:list()[1]
        cur.retry_at = os.time() + 120
        cur.state = "PAUSED"
        assert(h.store:saveDownloadJob(cur, {}))
        assert(h.download:resume(cur.job_id))
        t.eq(h.download:list()[1].state, "RETRY_WAIT", "resume must stay in RETRY_WAIT while retry_at is in the future")
    end)

    t.test("cached chapter skipping yields with positive delay after MAX_CACHE_SKIP_PER_TICK", function()
        local h = fake_harness()
        local entries = {}
        for i = 1, 10 do
            local ch = "/forum/22/" .. i .. ".html"
            entries[i] = {chapter_key = ch, title = "第" .. i .. "章", kind = "chapter"}
            local x = "<p>缓存正文" .. i .. "</p>"
            local d = h.reading.root .. "/content/books/22/_2fforum_2f22_2f" .. i .. "_2ehtml"
            assert(Epub.mkdir(d))
            local px = d .. "/" .. Epub.digest(x) .. ".xhtml"
            assert(Epub.atomicWrite(px, x))
            assert(h.store:upsertChapterBlob({
                book_id = "22", chapter_key = ch, title = entries[i].title,
                xhtml_path = px, content_revision = Epub.digest(x), assets = {}, completeness = "complete",
            }))
        end
        local j = assert(h.download:enqueue({book = {book_id = "22", title = "批量缓存书", author = "A"}, entries = entries}))
        h.q:enqueueAndStart(j)
        -- Drain at t=1000 only (0-delay): batch 1 processes exactly 8 chapters and yields with +0.05s.
        h.drain(1000)
        local done = 0
        for _ in pairs(h.download:list()[1].completed or {}) do done = done + 1 end
        t.eq(done, 8, "first tick must stop at 8 cached chapters and yield to input")
        h.drain(1001)
        t.eq(h.download:list()[1].state, "READY")
    end)

    t.test("storage retry budget is not reset when blob write succeeds but progress commit fails", function()
        local h = fake_harness()
        h.q.max_storage_retries = 2
        local j = assert(h.download:enqueue({book = {book_id = "23", title = "锁冲突书", author = "A"},
            entries = {{chapter_key = "/forum/23/1.html", title = "1", kind = "chapter"}}}, {refresh = true}))
        local orig_commit = h.store.commitJobStep
        local busy_commits = 0
        h.store.commitJobStep = function(s, jb, dirty, pubs, opts)
            if dirty and dirty["/forum/23/1.html"] and jb.state == "FETCH_CHAPTERS" then
                busy_commits = busy_commits + 1
                return nil, {code = "STORAGE_BUSY", message = "busy", retryable = true}
            end
            return orig_commit(s, jb, dirty, pubs, opts)
        end
        h.q:enqueueAndStart(j)
        h.drain()
        for attempt = 1, 3 do
            local x = "<p>正文" .. attempt .. "</p>"
            local s = write_stage(h.stage, "busy" .. attempt .. ".part", x)
            h.bus.submitted[attempt].on_done({
                chapter_key = "/forum/23/1.html", title = "1",
                content_revision = Epub.digest(x), xhtml_path = s, xhtml_sha256 = Hash.sha256(x),
                assets = {}, staged_paths = {s},
            })
            if attempt <= 2 then h.drain(1000 + attempt * 60) else h.drain(1500) end
        end
        t.eq(busy_commits, 3)
        t.eq(h.download:list()[1].state, "FAILED", "exhausted storage retries must terminate job")
    end)

    t.test("Bus:ensureSession resets on a new account or generation, pushes new cookies, else does nothing", function()
        local Bus = require("esjzone.worker.bus")
        local b = Bus.new{staging_dir = tmpdir(), config = {origin = "http://127.0.0.1:9", test_mode = true}}
        local resets, pushes = 0, 0
        local on_changed, update = b.onSessionChanged, b.updateCookies
        b.onSessionChanged = function(...) resets = resets + 1; return on_changed(...) end
        b.updateCookies = function(...) pushes = pushes + 1; return update(...) end
        local jar = {{name = "sid", value = "a"}}
        b:ensureSession("acct-1", 3, jar)
        t.eq(resets, 1, "the first sync resets the worker session")
        b._retry_until = 9999
        b:ensureSession("acct-1", 3, {{name = "sid", value = "a"}})
        t.eq(resets + pushes, 1, "an unchanged session costs nothing")
        b:ensureSession("acct-1", 3, {{name = "sid", value = "b"}})
        t.eq(pushes, 1); t.eq(b._retry_until, 9999, "new cookies of the same session keep Retry-After")
        t.eq(b:_buildConfigPayload().cookies[1].value, "b")
        b:ensureSession("acct-2", 3, {})
        t.eq(resets, 2, "another account resets"); t.eq(b._retry_until, nil)
        b:ensureSession("acct-2", 4, {})
        t.eq(resets, 3, "another generation resets")
        -- Direct onSessionChanged invalidates ensureSession cache so re-syncing does not drift.
        b:ensureSession("acct-3", 5, {{name = "sid", value = "a", domain = "127.0.0.1", path = "/"}})
        local r_before = resets
        b:onSessionChanged(5, {{name = "sid", value = "b", domain = "127.0.0.1", path = "/"}})
        t.eq(resets, r_before + 1)
        b:ensureSession("acct-3", 5, {{name = "sid", value = "a", domain = "127.0.0.1", path = "/"}})
        t.eq(b:_buildConfigPayload().cookies[1].value, "a", "ensureSession after direct reset must not drift")
        -- Changing cookie attributes (e.g. expires) triggers an updateCookies push.
        local p_before = pushes
        b:ensureSession("acct-3", 5, {{name = "sid", value = "a", domain = "127.0.0.1", path = "/", expires = 9999999999}})
        t.eq(pushes, p_before + 1, "attribute change must push updated cookies")
        -- Direct configure invalidates _synced_sig so ensureSession pushes back original cookies.
        b:configure({origin = "http://127.0.0.1:9", test_mode = true, cookies = {{name = "sid", value = "c", domain = "127.0.0.1", path = "/"}}})
        b:ensureSession("acct-3", 5, {{name = "sid", value = "a", domain = "127.0.0.1", path = "/", expires = 9999999999}})
        t.eq(b:_buildConfigPayload().cookies[1].value, "a", "ensureSession after direct configure must not drift")
    end)

    t.test("Bus:updateCookies updates _config.cookies without resetting Retry-After", function()
        local Bus = require("esjzone.worker.bus")
        local b = Bus.new{staging_dir = tmpdir(), config = {origin = "http://127.0.0.1:9", test_mode = true}}
        b._retry_until = 99999
        b._retry_until_gen = 0
        assert(b:updateCookies({{name = "sid", value = "fresh-cookie"}}))
        local cfg = b:_buildConfigPayload()
        t.eq(cfg.cookies[1].value, "fresh-cookie")
        t.eq(b._retry_until, 99999, "updateCookies must preserve learned Retry-After")
    end)

    t.test("retry backoff schedules once and offline disconnect pauses until reconnect", function()
        local h = fake_harness()
        local book = {book_id = "12", title = "重试书", author = "作者"}
        local entries = {{chapter_key = "/forum/12/1.html", title = "一", kind = "chapter"}}
        local job = assert(h.download:enqueue({book = book, entries = entries}))
        h.q:enqueueAndStart(job)
        h.drain()
        t.eq(#h.bus.submitted, 1)
        h.bus.submitted[1].on_done(nil, {code = "TIMEOUT", retryable = true})
        h.drain()
        local jobs = h.download:list()
        t.eq(jobs[1].state, "RETRY_WAIT")
        t.ok(jobs[1].retry_at > 1000)
        t.ok(h.q:hasActiveTimer())

        h.drain(jobs[1].retry_at + 1)
        t.eq(#h.bus.submitted, 2)

        h.set_online(false)
        h.q:onNetworkDisconnected()
        t.eq(#h.bus.cancelled, 1)
        t.ok(h.q:summary().text:find("网络离线暂停", 1, true) ~= nil)
        t.ok(not h.q:hasActiveTimer())

        h.set_online(true)
        h.q:onNetworkConnected()
        h.drain()
        t.eq(#h.bus.submitted, 3)
    end)

    t.test("account switch drops late worker result and unlinks staged files", function()
        local h = fake_harness()
        local book = {book_id = "13", title = "换号书", author = "作者"}
        local entries = {{chapter_key = "/forum/13/1.html", title = "一", kind = "chapter"}}
        local job = assert(h.download:enqueue({book = book, entries = entries}))
        h.q:enqueueAndStart(job)
        h.drain()
        t.eq(#h.bus.submitted, 1)

        h.set_account("acct-other", 2)
        h.q:onAccountChanged()
        local x = "<p>迟到内容</p>"
        local s = write_stage(h.stage, "late.part", x)
        h.bus.submitted[1].on_done({
            chapter_key = "/forum/13/1.html", title = "一",
            content_revision = Epub.digest(x), xhtml_path = s, xhtml_sha256 = Hash.sha256(x),
            assets = {}, staged_paths = {s},
        })
        t.ok(not Epub.exists(s), "late staged file must still be deleted")
        t.eq(h.store:getChapterBlob("13", "/forum/13/1.html"), nil)
    end)

    t.test("progress strip notifications are throttled within throttle_s", function()
        local h = fake_harness()
        local book = {book_id = "14", title = "节流书", author = "作者"}
        local entries = {
            {chapter_key = "/forum/14/1.html", title = "1", kind = "chapter"},
            {chapter_key = "/forum/14/2.html", title = "2", kind = "chapter"},
            {chapter_key = "/forum/14/3.html", title = "3", kind = "chapter"},
        }
        local job = assert(h.download:enqueue({book = book, entries = entries}))
        h.q:enqueueAndStart(job)
        h.drain()
        local before = #h.summaries
        for i = 1, 2 do
            local x = "<p>第" .. i .. "章</p>"
            local s = write_stage(h.stage, "t" .. i .. ".part", x)
            h.bus.submitted[i].on_done({
                chapter_key = "/forum/14/" .. i .. ".html", title = tostring(i),
                content_revision = Epub.digest(x), xhtml_path = s, xhtml_sha256 = Hash.sha256(x),
                assets = {}, staged_paths = {s},
            })
            h.drain()
        end
        t.eq(#h.summaries, before, "rapid same-state progress must be throttled")
        h.drain(1003)
        t.eq(#h.summaries, before + 1, "throttled update fires once after throttle_s")
        t.ok(h.summaries[#h.summaries].text:find("2/3 章", 1, true) ~= nil)
    end)
end
