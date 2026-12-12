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
        network_down = false,
        seq = 0,
    }
    function bus:isNetworkDown() return self.network_down end
    function bus:onSessionChanged(gen, jar) self.sessions[#self.sessions + 1] = {gen = gen, jar = jar} end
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
                snapshot = {account = {account_key = account_key}, generation = gen, jar = {{name = "sid", value = "v" .. gen}}},
                capabilities = client.capabilities,
            }
        end,
        schedule = schedule,
        unschedule = unschedule,
        clock = function() return now end,
        is_online = function() return online and not bus.network_down end,
        notify = function(msg) notices[#notices + 1] = msg end,
        on_change = function(sum) summaries[#summaries + 1] = sum end,
        throttle_s = 2,
    }
    return {
        q = q, bus = bus, download = download, store = store, stage = stage,
        notices = notices, summaries = summaries, timers = timers, drain = drain,
        set_online = function(v) online = v; bus.network_down = not v end,
        set_now = function(v) now = v end,
        set_account = function(k, g) account_key, gen = k, g end,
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
        h.q:unlock(jobs[1].job_id, "secret-123")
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
        t.eq(h.q._passwords[jobs[1].job_id], nil, "password cleared from memory after use")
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
