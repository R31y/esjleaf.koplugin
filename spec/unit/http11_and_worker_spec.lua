local Protocol = require("esjleaf.worker.protocol")
local Http = require("esjleaf.infra.http")
local Http11 = require("esjleaf.infra.http11")
local Zlib = require("esjleaf.infra.zlib_stream")
local ReaderPort = require("esjleaf.koreader.reader_port")
local lfs = require("lfs")

local function make_mock_env(responses, opts)
    opts = opts or {}
    local clock = opts.clock or 0
    local connects = 0
    local sent_requests = {}
    local closed_count = 0
    local resp_idx = 0

    local function new_sock()
        local s = {
            _closed = false,
            _rx = "",
            _rx_pos = 1,
            _rx_chunks = nil,
            _chunk_idx = 0,
            _readable_before_send = false,
            _fail_after_send = false,
            _handshake_err = nil,
            _san = opts.san or {"www.esjzone.cc"},
        }
        function s:settimeout() return 1 end
        function s:close()
            if not self._closed then
                self._closed = true
                closed_count = closed_count + 1
            end
            return 1
        end
        function s:connect()
            connects = connects + 1
            if opts.connect_delay then clock = clock + opts.connect_delay end
            return 1
        end
        function s:sni(host) self._sni = host end
        function s:dohandshake()
            if opts.handshake_delay then clock = clock + opts.handshake_delay end
            if opts.handshake_err then return nil, opts.handshake_err end
            return 1
        end
        function s:getpeercertificate()
            return {extensions = function() return {["2.5.29.17"] = {dNSName = self._san}} end}
        end
        function s:send(data, i, j)
            local slice = data:sub(i or 1, j or #data)
            sent_requests[#sent_requests + 1] = slice
            resp_idx = resp_idx + 1
            local spec = responses[resp_idx]
            if type(spec) == "table" then
                if spec.send_error then return nil, spec.send_error end
                self._rx_chunks = spec.chunks or {spec.raw or ""}
                self._chunk_idx = 0
                self._close_on_eof = spec.close_on_eof ~= false
                self._readable_after = spec.readable_after == true
            else
                self._rx_chunks = {spec or ""}
                self._chunk_idx = 0
                self._close_on_eof = true
            end
            return j or #data
        end
        function s:receive()
            self._chunk_idx = self._chunk_idx + 1
            local chunk = self._rx_chunks and self._rx_chunks[self._chunk_idx]
            if chunk == nil then
                return nil, self._close_on_eof and "closed" or "timeout"
            end
            if type(chunk) == "table" then
                if chunk.delay then clock = clock + chunk.delay end
                if chunk.err then return nil, chunk.err end
                return chunk.data
            end
            return chunk
        end
        return s
    end

    local socket_mod = {
        tcp = new_sock,
        tcp6 = new_sock,
        select = function(r)
            if r and r[1] and r[1]._readable_after then
                return {r[1]}, {}
            end
            return {}, {}
        end,
    }
    local ssl_mod = {
        wrap = function(tcp) return tcp end,
    }
    return {
        socket_mod = socket_mod,
        ssl_mod = ssl_mod,
        clock = function() return clock end,
        advance = function(dt) clock = clock + dt end,
        stats = function() return {connects = connects, closed = closed_count, sent = sent_requests} end,
    }
end

return function(t)
    t.test("Protocol frames handle partial/coalesced reads, 64 KiB cap, and writer backpressure", function()
        local f1 = assert(Protocol.encodeFrame({v = 1, kind = "req", epoch = 1, gen = 2, job_id = "j1", op = "ping", payload = {a = 1}}))
        local f2 = assert(Protocol.encodeFrame({v = 1, kind = "res", epoch = 1, gen = 2, job_id = "j1", payload = {ok = true}}))
        local reader = Protocol.newReader()

        -- Feed fragmented bytes across both frames coalesced.
        local combined = f1 .. f2
        local collected = {}
        local pos = 1
        while pos <= #combined do
            local piece = combined:sub(pos, pos + 6)
            local out, err = reader:push(piece)
            t.eq(err, nil)
            for _, m in ipairs(out) do collected[#collected + 1] = m end
            pos = pos + 7
        end
        t.eq(#collected, 2)
        t.eq(collected[1].op, "ping")
        t.eq(collected[2].kind, "res")
        t.eq(reader:bufferedBytes(), 0)

        -- Oversized frame rejected before decode.
        local _, big_err = Protocol.encodeFrame({v = 1, kind = "req", job_id = "big1", op = "x", payload = {blob = string.rep("A", 70000)}})
        t.eq(big_err.code, "JSON_TOO_LARGE")
        local r2 = Protocol.newReader()
        local bad_out, bad_err = r2:push("\0\2\0\0xxxx") -- length = 131072 > 65536
        t.eq(bad_out, nil)
        t.eq(bad_err.code, "IPC_FRAME_TOO_LARGE")

        -- Kind-specific required routing fields enforced.
        local _, k1 = Protocol.validateEnvelope({v = 1, kind = "req", op = "ping"})
        t.eq(k1.code, "IPC_INVALID")
        local _, k2 = Protocol.validateEnvelope({v = 1, kind = "req", job_id = "j1"})
        t.eq(k2.code, "IPC_INVALID")
        local _, k3 = Protocol.validateEnvelope({v = 1, kind = "cancel"})
        t.eq(k3.code, "IPC_INVALID")
        local _, k4 = Protocol.validateEnvelope({v = 1, kind = "ctl"})
        t.eq(k4.code, "IPC_INVALID")

        -- Writer handles multi-frame partial writes, EAGAIN, explicit head/tail indices, and queue cap.
        local w = Protocol.newWriter(260)
        t.ok(w:enqueue({v = 1, kind = "req", job_id = "j1", op = "ping"}))
        t.ok(w:enqueue({v = 1, kind = "req", job_id = "j2", op = "ping"}))
        t.ok(w:enqueue({v = 1, kind = "req", job_id = "j3", op = "ping"}))
        local _, bp_err = w:enqueue({v = 1, kind = "req", job_id = "j4", op = "ping", payload = {s = string.rep("x", 220)}})
        t.eq(bp_err.code, "IPC_BACKPRESSURE")
        local written_parts = {}
        local calls = 0
        while w:hasPending() do
            local st = w:flush(function(slice)
                calls = calls + 1
                if calls % 4 == 0 then return nil, "EAGAIN" end
                local take = math.min(9, #slice)
                written_parts[#written_parts + 1] = slice:sub(1, take)
                return take
            end)
            t.ok(st == "wouldblock" or st == "done")
        end
        t.eq(w:hasPending(), false)
        t.eq(w:queuedBytes(), 0)
        local r3 = Protocol.newReader()
        local msgs = assert(r3:push(table.concat(written_parts)))
        t.eq(#msgs, 3)
        t.eq(msgs[1].job_id, "j1")
        t.eq(msgs[2].job_id, "j2")
        t.eq(msgs[3].job_id, "j3")
    end)

    t.test("Http11 Keep-Alive reuses a single verified socket across 5 requests and isolates lanes", function()
        local resps = {}
        for i = 1, 6 do
            local body = "resp-" .. i
            resps[i] = {raw = "HTTP/1.1 200 OK\r\nContent-Length: " .. #body .. "\r\nSet-Cookie: sid=" .. i .. "; Path=/\r\n\r\n" .. body}
        end
        local env = make_mock_env(resps)
        local pool = Http11.newPool{clock = env.clock, idle_ttl = 30}

        for i = 1, 5 do
            local r, e = Http11.request{
                url = "https://www.esjzone.cc/p/" .. i,
                cafile = "README.md",
                keep_alive = true,
                pool = pool,
                lane = "auth",
                clock = env.clock,
                socket_mod = env.socket_mod,
                ssl_mod = env.ssl_mod,
            }
            t.eq(e, nil)
            t.eq(r.status, 200)
            t.eq(r.body, "resp-" .. i)
            t.eq(r.reused, i > 1)
            t.eq(type(r.headers["set-cookie"]), "table")
        end
        t.eq(env.stats().connects, 1)
        t.eq(pool:stats().reuses, 4)

        -- Different lane ("anon") MUST dial its own separate socket (never share auth socket).
        local r_anon = assert(Http11.request{
            url = "https://www.esjzone.cc/public",
            cafile = "README.md",
            keep_alive = true,
            pool = pool,
            lane = "anon",
            clock = env.clock,
            socket_mod = env.socket_mod,
            ssl_mod = env.ssl_mod,
        })
        t.eq(r_anon.reused, false)
        t.eq(env.stats().connects, 2)
        t.eq(pool:stats().idle, 2)

        -- closeLane("auth") closes ONLY auth socket, leaving anon socket intact.
        pool:closeLane("auth")
        t.eq(pool:stats().idle, 1)
        pool:closeAll()
        t.eq(pool:stats().idle, 0)
    end)

    t.test("Http11 handles chunked + gzip streaming, anti-smuggling, and idempotent stale retry", function()
        if not Zlib.available() then return end
        local plain = string.rep("ESJ chunked gzip payload 中文 ", 100)
        local gz = assert(Zlib.compress(plain, "gzip"))
        local half = math.floor(#gz / 2)
        local c1, c2 = gz:sub(1, half), gz:sub(half + 1)
        local chunked_body = string.format("%x;ext=1\r\n%s\r\n%x\r\n%s\r\n0\r\nX-Trailer: ok\r\n\r\n", #c1, c1, #c2, c2)

        local env = make_mock_env({
            {raw = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Encoding: gzip\r\n\r\n" .. chunked_body},
            -- Second request on reused socket hits immediate EOF -> GET retries once on fresh socket!
            {chunks = {}, close_on_eof = true},
            {raw = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"},
            -- Fourth request is POST hitting immediate EOF on reused socket -> MUST NOT auto-retry!
            {chunks = {}, close_on_eof = true},
            {raw = "HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\nfail"},
        })
        local pool = Http11.newPool{clock = env.clock}

        local r1, e1 = Http11.request{
            url = "https://www.esjzone.cc/c",
            cafile = "README.md",
            keep_alive = true,
            allow_gzip = true,
            pool = pool,
            lane = "auth",
            clock = env.clock,
            socket_mod = env.socket_mod,
            ssl_mod = env.ssl_mod,
        }
        t.eq(e1, nil)
        t.eq(r1.body, plain)
        t.eq(r1.headers["content-encoding"], "identity")
        t.eq(pool:stats().idle, 1)

        -- Stale socket EOF on idempotent GET retries ONCE transparently.
        local r2, e2 = Http11.request{
            url = "https://www.esjzone.cc/c2",
            cafile = "README.md",
            keep_alive = true,
            pool = pool,
            lane = "auth",
            clock = env.clock,
            socket_mod = env.socket_mod,
            ssl_mod = env.ssl_mod,
        }
        t.eq(e2, nil)
        t.eq(r2.body, "ok")
        t.eq(env.stats().connects, 2)

        -- Stale socket EOF on non-idempotent POST MUST NOT retry!
        local r3, e3 = Http11.request{
            url = "https://www.esjzone.cc/post",
            method = "POST",
            body = "x=1",
            cafile = "README.md",
            keep_alive = true,
            pool = pool,
            lane = "auth",
            clock = env.clock,
            socket_mod = env.socket_mod,
            ssl_mod = env.ssl_mod,
        }
        t.eq(r3, nil)
        t.eq(e3.code, "NETWORK_OFFLINE")
        t.eq(env.stats().connects, 2)

        -- Anti-smuggling: TE + CL together rejected cleanly.
        local env_smug = make_mock_env({
            {raw = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Length: 5\r\n\r\n0\r\n\r\n"},
        })
        local rs, es = Http11.request{
            url = "https://www.esjzone.cc/smug",
            cafile = "README.md",
            clock = env_smug.clock,
            socket_mod = env_smug.socket_mod,
            ssl_mod = env_smug.ssl_mod,
        }
        t.eq(rs, nil)
        t.eq(es.code, "HTTP_PROTOCOL_ERROR")

        -- TLS hostname mismatch stops before sending any bytes.
        local env_tls = make_mock_env({}, {san = {"other.invalid"}})
        local rt, et = Http11.request{
            url = "https://www.esjzone.cc/tls",
            cafile = "README.md",
            clock = env_tls.clock,
            socket_mod = env_tls.socket_mod,
            ssl_mod = env_tls.ssl_mod,
        }
        t.eq(rt, nil)
        t.eq(et.code, "TLS_VERIFY_FAILED")
        t.eq(#env_tls.stats().sent, 0)
    end)

    t.test("Http & Http11 enforce framing ownership, reject 101/bad CL, and enforce post-receive deadline", function()
        local env_tls = make_mock_env({}, {san = {"www.esjzone.cc"}})

        -- Public Http:request rejects caller Transfer-Encoding & mismatched Content-Length BEFORE sending!
        local h = Http.new{origin = "https://www.esjzone.cc", keep_alive = true, cafile = "README.md"}
        local _, hte = h:request{path = "/x", headers = {["Transfer-Encoding"] = "chunked"}}
        t.eq(hte.code, "INVALID_HEADER")
        local _, hcl = h:request{path = "/x", method = "POST", body = "abc", headers = {["content-length"] = "99"}}
        t.eq(hcl.code, "INVALID_HEADER")

        -- Http11.request also enforces framing ownership directly.
        local _, te_err = Http11.request{
            url = "https://www.esjzone.cc/x",
            headers = {["Transfer-Encoding"] = "chunked"},
            cafile = "README.md",
            clock = env_tls.clock,
            socket_mod = env_tls.socket_mod,
            ssl_mod = env_tls.ssl_mod,
        }
        t.eq(te_err.code, "INVALID_HEADER")
        local _, cl_err = Http11.request{
            url = "https://www.esjzone.cc/x",
            method = "POST",
            body = "abc",
            headers = {["content-length"] = "99"},
            cafile = "README.md",
            clock = env_tls.clock,
            socket_mod = env_tls.socket_mod,
            ssl_mod = env_tls.ssl_mod,
        }
        t.eq(cl_err.code, "INVALID_HEADER")

        -- Status 101 Switching Protocols rejected (never enters pool).
        local env_101 = make_mock_env({{raw = "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n"}})
        local p101 = Http11.newPool{clock = env_101.clock}
        local r101, e101 = Http11.request{
            url = "https://www.esjzone.cc/ws", cafile = "README.md", keep_alive = true, pool = p101,
            clock = env_101.clock, socket_mod = env_101.socket_mod, ssl_mod = env_101.ssl_mod,
        }
        t.eq(r101, nil)
        t.eq(e101.code, "HTTP_PROTOCOL_ERROR")
        t.eq(p101:stats().idle, 0)

        -- Empty / comma-only Content-Length returns HTTP_PROTOCOL_ERROR (no Lua nil error).
        for _, bad_cl in ipairs({"", " , , "}) do
            local env_cl = make_mock_env({{raw = "HTTP/1.1 200 OK\r\nContent-Length: " .. bad_cl .. "\r\n\r\nhi"}})
            local rcl, ecl = Http11.request{
                url = "https://www.esjzone.cc/cl", cafile = "README.md",
                clock = env_cl.clock, socket_mod = env_cl.socket_mod, ssl_mod = env_cl.ssl_mod,
            }
            t.eq(rcl, nil)
            t.eq(ecl.code, "HTTP_PROTOCOL_ERROR")
        end

        -- Lowercase `head` method is normalized so bodyless response reuses socket cleanly.
        local env_head = make_mock_env({{raw = "HTTP/1.1 200 OK\r\nContent-Length: 9999\r\n\r\n"}})
        local ph = Http11.newPool{clock = env_head.clock}
        local rh = assert(Http11.request{
            url = "https://www.esjzone.cc/h", method = "head", cafile = "README.md", keep_alive = true, pool = ph,
            clock = env_head.clock, socket_mod = env_head.socket_mod, ssl_mod = env_head.ssl_mod,
        })
        t.eq(rh.status, 200)
        t.eq(rh.body, "")
        t.eq(ph:stats().idle, 1)

        -- Partial status-line EOF on a reused socket MUST NOT trigger stale retry (bytes already received).
        local env_part = make_mock_env({
            {raw = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"},
            {chunks = {"HTTP/1.1 200"}, close_on_eof = true},
            {raw = "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nbad"},
        })
        local pp = Http11.newPool{clock = env_part.clock}
        assert(Http11.request{
            url = "https://www.esjzone.cc/p1", cafile = "README.md", keep_alive = true, pool = pp,
            clock = env_part.clock, socket_mod = env_part.socket_mod, ssl_mod = env_part.ssl_mod,
        })
        local rpart, epart = Http11.request{
            url = "https://www.esjzone.cc/p2", cafile = "README.md", keep_alive = true, pool = pp,
            clock = env_part.clock, socket_mod = env_part.socket_mod, ssl_mod = env_part.ssl_mod,
        }
        t.eq(rpart, nil)
        t.eq(epart.code, "NETWORK_OFFLINE")
        t.eq(env_part.stats().connects, 1)

        -- Final read arriving past the 30s deadline (36s > 30s) MUST reject with TIMEOUT!
        local env_drip = make_mock_env({
            {chunks = {
                {data = "HTTP/1.1 200 OK\r\nContent-Length: 30\r\n\r\n0123456789", delay = 12},
                {data = "0123456789", delay = 12},
                {data = "0123456789", delay = 12},
            }},
        })
        local rd, ed = Http11.request{
            url = "https://www.esjzone.cc/drip", cafile = "README.md", timeout = 30,
            clock = env_drip.clock, socket_mod = env_drip.socket_mod, ssl_mod = env_drip.ssl_mod,
        }
        t.eq(rd, nil)
        t.eq(ed.code, "TIMEOUT")

        -- Final close-delimited EOF arriving past the 30s deadline MUST also reject with TIMEOUT!
        local env_eof_late = make_mock_env({
            {chunks = {
                {data = "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\nhello", delay = 20},
                {err = "closed", delay = 15},
            }},
        })
        local reof, eeof = Http11.request{
            url = "https://www.esjzone.cc/eof-late", cafile = "README.md", timeout = 30,
            clock = env_eof_late.clock, socket_mod = env_eof_late.socket_mod, ssl_mod = env_eof_late.ssl_mod,
        }
        t.eq(reof, nil)
        t.eq(eeof.code, "TIMEOUT")
    end)

    t.test("ReaderPort early suspend preserves prior-revision progress and re-arms cleanly on Resume", function()
        local tmp = ".work/test-rp-suspend-" .. tostring(os.time()) .. "-" .. tostring(math.random(1000, 9999))
        lfs.mkdir(".work")
        lfs.mkdir(tmp)
        local store = require("spec.helpers.memory_store").new{root = tmp}
        -- Seed prior-revision progress BEFORE opening the new revision.
        assert(store:saveProgress({
            book_id = "42",
            chapter_key = "/forum/42/1.html",
            content_revision = "cr1",
            publication_revision = "r0-old",
            xpointer = "/body/DocFragment[1]/body/p[9]",
            local_seq = 5,
        }))
        local timers = {}
        local intents = {}
        local goto_targets = {}
        local port = ReaderPort.new{
            store = store,
            on_intent = function(pos) intents[#intents + 1] = pos end,
            on_notice = function() end,
            schedule = function(_, fn) timers[#timers + 1] = fn end,
            unschedule = function(fn)
                for i = #timers, 1, -1 do
                    if timers[i] == fn then table.remove(timers, i) end
                end
            end,
            clock = function() return 1000 end,
        }
        local xp = "/body/DocFragment[1]/body/p[1]"
        local fake_ui = {
            document = {file = tmp .. "/book.epub"},
            toc = {
                toc = {{title = "Ch1", xpointer = "/body/DocFragment[1]/body/h1[1]"}},
                fillToc = function() end,
                getTocIndexByPage = function() return 1 end,
            },
            rolling = {
                getLastProgress = function() return xp end,
                onGotoXPointer = function(_, target) goto_targets[#goto_targets + 1] = target; xp = target end,
            },
        }
        local pub = {
            book_id = "42",
            revision = "r1-new",
            epub_path = tmp .. "/book.epub",
            entries = {{chapter_key = "/forum/42/1.html", title = "Ch1", content_revision = "cr1", source_url = "https://www.esjzone.cc/forum/42/1.html"}},
        }
        t.ok(port:attach(fake_ui, pub))
        t.eq(port.suppressed, true)
        t.eq(#timers, 1)

        -- Device suspends BEFORE the 0.15s initial capture timer fires!
        -- Direct save() (as called by main.lua:onSuspend) AND observe("Suspend") must NOT overwrite r0-old!
        t.eq(port:save(fake_ui), false)
        port:observe(fake_ui, "Suspend")
        t.eq(#timers, 0)
        t.eq(port.suppressed, true)
        local preserved = assert(store:getProgress("42"))
        t.eq(preserved.publication_revision, "r0-old")

        -- Device resumes: initial capture re-arms AND restores prior-revision progress cleanly!
        port:observe(fake_ui, "Resume")
        t.eq(#timers, 1)
        local capture_fn = table.remove(timers, 1)
        capture_fn()
        t.eq(port.suppressed, false)
        t.eq(#goto_targets, 1)
        t.eq(goto_targets[1], "/body/DocFragment[1]/body/h1[1]")

        -- Subsequent page turn is now observed properly.
        xp = "/body/DocFragment[1]/body/p[2]"
        t.ok(port:observe(fake_ui, "PageUpdate"))
        t.eq(#timers, 1)
        table.remove(timers, 1)() -- capture
        t.ok(#timers >= 1)        -- dwell + save scheduled
        timers[1]()               -- dwell fires -> intent recorded
        t.eq(#intents, 1)
        t.eq(intents[1].xpointer, xp)

        -- CloseDocument cleans up cleanly.
        port:observe(fake_ui, "CloseDocument")
        t.eq(port.publication, nil)

        -- Early suppressAutomaticNavigation settles capture_pending so subsequent save() succeeds!
        t.ok(port:attach(fake_ui, pub))
        t.eq(port.capture_pending, true)
        t.ok(port:suppressAutomaticNavigation(function() xp = "/body/DocFragment[1]/body/p[5]" end) == nil)
        t.eq(port.capture_pending, false)
        local saved_after_jump = assert(port:save(fake_ui))
        t.eq(saved_after_jump.xpointer, "/body/DocFragment[1]/body/p[5]")
        port:observe(fake_ui, "CloseDocument")
    end)

    t.test("Bus drains EINTR + terminal result on EPIPE write failure and fences deferred batch callbacks", function()
        local Bus = require("esjleaf.worker.bus")
        local PosixIpc = require("esjleaf.worker.posix_ipc")
        local saved = {
            available = PosixIpc.available,
            ignoreSigpipe = PosixIpc.ignoreSigpipe,
            setNonBlocking = PosixIpc.setNonBlocking,
            setCloexec = PosixIpc.setCloexec,
            close = PosixIpc.close,
            readNonBlocking = PosixIpc.readNonBlocking,
            writeNonBlocking = PosixIpc.writeNonBlocking,
            poll = PosixIpc.poll,
            waitpidNoHang = PosixIpc.waitpidNoHang,
            killProcessGroup = PosixIpc.killProcessGroup,
            mkdirPrivateExclusive = PosixIpc.mkdirPrivateExclusive,
        }
        local ok_test, test_err = pcall(function()
            local read_seq, write_fail = {}, false
            PosixIpc.available = function() return true end
            PosixIpc.ignoreSigpipe = function() return true end
            PosixIpc.setNonBlocking = function() return true end
            PosixIpc.setCloexec = function() return true end
            PosixIpc.close = function() end
            PosixIpc.poll = function(entries) for i = 1, #entries do entries[i].revents = 0 end; return 0 end
            PosixIpc.waitpidNoHang = function() return false end
            PosixIpc.killProcessGroup = function() return true end
            PosixIpc.mkdirPrivateExclusive = function() return true end
            PosixIpc.writeNonBlocking = function(_, s)
                if write_fail then return nil, "EPIPE" end
                return #s
            end
            PosixIpc.readNonBlocking = function()
                if #read_seq == 0 then return nil, "EAGAIN" end
                local item = table.remove(read_seq, 1)
                return item[1], item[2]
            end

            local bus = Bus.new{
                staging_dir = ".work",
                schedule = function() end,
                unschedule = function() end,
                spawn_fn = function() return 99999, 10, 11 end,
            }
            local r1_val, r1_err
            local j1 = assert(bus:submit("ping", {}, {lane = "interactive"}, function(v, e) r1_val, r1_err = v, e end))
            -- Next write hits EPIPE, while read pipe delivers EINTR + a >5 KiB result in 1-byte fragments (>4096 reads!) + EOF.
            local res_frame = assert(Protocol.encodeFrame({v = 1, kind = "res", epoch = bus:epoch(), gen = 0, job_id = j1, payload = {ok = true, value = {pong = true, pad = string.rep("x", 5000)}}}))
            read_seq = {{nil, "EINTR"}}
            for idx = 1, #res_frame do
                read_seq[#read_seq + 1] = {res_frame:sub(idx, idx), nil}
            end
            read_seq[#read_seq + 1] = {"", nil}
            write_fail = true
            local j2_err
            bus:submit("ping", {}, {lane = "interactive"}, function(_, e) j2_err = e end)
            t.eq(r1_err, nil)
            t.ok(r1_val and r1_val.pong == true and #r1_val.pad == 5000)
            t.ok(j2_err ~= nil)

            -- Deferred batch callback generation fencing: callback 1 calls onSessionChanged,
            -- callback 2 MUST receive ACCOUNT_CHANGED instead of stale old-gen data!
            write_fail = false
            local a1_val, a2_val, a2_err
            local b1 = assert(bus:submit("ping", {}, {lane = "interactive"}, function(v)
                a1_val = v
                bus:onSessionChanged(9, {})
            end))
            local b2 = assert(bus:submit("ping", {}, {lane = "interactive"}, function(v, e)
                a2_val, a2_err = v, e
            end))
            local ep = bus:epoch()
            local f_b1 = assert(Protocol.encodeFrame({v = 1, kind = "res", epoch = ep, gen = 0, job_id = b1, payload = {ok = true, value = {ok = 1}}}))
            local f_b2 = assert(Protocol.encodeFrame({v = 1, kind = "res", epoch = ep, gen = 0, job_id = b2, payload = {ok = true, value = {stale = true}}}))
            read_seq = {{f_b1 .. f_b2, nil}}
            bus:_pollOnce()
            t.ok(a1_val and a1_val.ok == 1)
            t.eq(a2_val, nil)
            t.eq(a2_err.code, "ACCOUNT_CHANGED")

            -- Mixed batch (decoded result A + pending job B at EOF): A calls shutdown() ->
            -- B's teardown callback MUST receive CANCELLED (not retryable WORKER_RESTARTED)!
            local m1_val, m2_err
            local c1 = assert(bus:submit("ping", {}, {lane = "interactive"}, function(v)
                m1_val = v
                bus:shutdown()
            end))
            assert(bus:submit("ping", {}, {lane = "interactive"}, function(_, e) m2_err = e end))
            local ep2 = bus:epoch()
            local f_c1 = assert(Protocol.encodeFrame({v = 1, kind = "res", epoch = ep2, gen = 9, job_id = c1, payload = {ok = true, value = {ok = 2}}}))
            read_seq = {{f_c1, nil}, {"", nil}}
            bus:_pollOnce()
            t.ok(m1_val and m1_val.ok == 2)
            t.eq(m2_err.code, "CANCELLED")
        end)
        for k, v in pairs(saved) do PosixIpc[k] = v end
        if not ok_test then error(test_err) end
    end)
    t.test("The bus keeps a cover rate limit from a discarded result and hands it to a new worker", function()
        local Bus = require("esjleaf.worker.bus")
        local bus = Bus.new{staging_dir = ".work", schedule = function() end, unschedule = function() end}
        t.eq(bus:coverRetryUntil(), 0)
        local deadline = os.time() + 600
        bus._cancelled_acks["j-1-7"] = true -- e.g. cancelled by suspend before its 429 was read
        bus:_settleFrame({kind = "res", gen = 0, job_id = "j-1-7",
            payload = {ok = false, error = {code = "RATE_LIMITED", retry_after = 600, cover_retry_until = deadline}}}, nil, {})
        t.eq(bus:coverRetryUntil(), deadline)
        t.eq(bus:_buildConfigPayload().cover_retry_until, deadline)
        bus:noteCoverRetryUntil(deadline - 100); t.eq(bus:coverRetryUntil(), deadline, "the latest deadline wins")
        bus._cover_retry_until = os.time() - 1
        t.eq(bus:_buildConfigPayload().cover_retry_until, nil, "an expired limit is not passed on")
    end)
    t.test("A forced suspend teardown still reads a finished cover rate limit", function()
        local Bus = require("esjleaf.worker.bus")
        local PosixIpc = require("esjleaf.worker.posix_ipc")
        local saved = {}
        for _, k in ipairs({"readNonBlocking", "writeNonBlocking", "close", "killProcessGroup", "waitpidNoHang"}) do saved[k] = PosixIpc[k] end
        local ok_test, test_err = pcall(function()
            local bus = Bus.new{staging_dir = ".work", schedule = function() end, unschedule = function() end}
            bus._pid, bus._read_fd, bus._write_fd = 99999, 10, 11
            bus._reader, bus._writer = Protocol.newReader(), Protocol.newWriter()
            bus._epoch = 3
            local deadline = os.time() + 600
            local frame = assert(Protocol.encodeFrame({v = 1, kind = "res", epoch = 3, gen = 0, job_id = "j-3-1",
                payload = {ok = false, error = {code = "RATE_LIMITED", retry_after = 600, cover_retry_until = deadline}}}))
            local reads = {frame}
            PosixIpc.readNonBlocking = function() local c = table.remove(reads, 1); if c then return c end; return nil, "EAGAIN" end
            PosixIpc.writeNonBlocking = function() return nil, "EAGAIN" end -- the suspend control frame cannot be sent
            PosixIpc.close = function() end
            PosixIpc.killProcessGroup = function() end
            PosixIpc.waitpidNoHang = function() return true end
            bus.isRunning = function(self) return self._pid ~= nil end
            bus:onSuspend()
            t.eq(bus:coverRetryUntil(), deadline)
        end)
        for k, v in pairs(saved) do PosixIpc[k] = v end
        if not ok_test then error(test_err) end
    end)
    t.test("A new host clears a stale offline bus only when KOReader reports a connection", function()
        local Bus = require("esjleaf.worker.bus")
        local bus = Bus.new{staging_dir = ".work", schedule = function() end, unschedule = function() end}
        t.eq(bus:reconcileNetwork(function() return true end), false, "nothing to do while online")
        bus._network_down = true
        t.eq(bus:reconcileNetwork(function() return false end), false); t.eq(bus:isNetworkDown(), true)
        t.eq(bus:reconcileNetwork(function() error("no NetworkMgr") end), false); t.eq(bus:isNetworkDown(), true)
        bus._suspended = true
        t.eq(bus:reconcileNetwork(function() return true end), false, "a suspended bus is left alone")
        bus._suspended = false
        t.eq(bus:reconcileNetwork(function() return true end), true); t.eq(bus:isNetworkDown(), false)
    end)

    t.test("Http11 ignores spurious unknown Content-Encoding only when allow_raw_unknown_encoding is set for assets", function()
        local jpeg = "\255\216\255\224raw-jpeg-bytes"
        local raw = "HTTP/1.1 200 OK\r\nContent-Type: image/jpeg\r\nContent-Encoding: base64\r\nContent-Length: "
            .. #jpeg .. "\r\nConnection: close\r\n\r\n" .. jpeg
        local env1 = make_mock_env({{raw = raw}}, {san = {"i.meee.com.tw"}})
        local r1, e1 = Http11.request{
            url = "https://i.meee.com.tw/x.jpg", method = "GET", allow_gzip = false, keep_alive = false,
            socket_mod = env1.socket_mod, ssl_mod = env1.ssl_mod, clock = env1.get_clock,
        }
        t.eq(r1, nil)
        t.eq(e1 and e1.code, "UNSUPPORTED_ENCODING", "HTML/API requests must still reject unknown Content-Encoding")

        local env2 = make_mock_env({{raw = raw}}, {san = {"i.meee.com.tw"}})
        local r2, e2 = Http11.request{
            url = "https://i.meee.com.tw/x.jpg", method = "GET", allow_gzip = false, allow_raw_unknown_encoding = true,
            keep_alive = false, socket_mod = env2.socket_mod, ssl_mod = env2.ssl_mod, clock = env2.get_clock,
        }
        t.eq(e2, nil)
        t.eq(r2 and r2.body, jpeg, "asset fetch must receive raw bytes for signature check")

        -- Production worker path: Http.new{use_http11=true, allow_gzip=true}:fetchAsset must forward
        -- allow_gzip=false (explicit false, not swallowed by Lua and/or) and allow_raw_unknown_encoding=true.
        local orig_socket = package.loaded.socket
        local orig_req = Http11.request
        local captured_opts
        package.loaded.socket = {dns = {getaddrinfo = function() return {{addr = "93.184.216.34"}} end}}
        Http11.request = function(req_opts)
            captured_opts = req_opts
            local env3 = make_mock_env({{raw = raw}}, {san = {"i.meee.com.tw"}})
            req_opts.socket_mod, req_opts.ssl_mod, req_opts.clock = env3.socket_mod, env3.ssl_mod, env3.get_clock
            return orig_req(req_opts)
        end
        local client_http = Http.new{use_http11 = true, allow_gzip = true, keep_alive = true, min_interval = 0}
        local ok_call, asset, aerr = pcall(client_http.fetchAsset, client_http, "https://i.meee.com.tw/IZwTh7C.jpeg", {allow_webp = true})
        package.loaded.socket = orig_socket
        Http11.request = orig_req
        t.ok(ok_call, asset)
        t.eq(aerr, nil, "gzip-enabled Http:fetchAsset must accept raw JPEG despite spurious Content-Encoding: base64")
        t.eq(captured_opts and captured_opts.allow_gzip, false, "fetchAsset must forward explicit allow_gzip=false")
        t.eq(captured_opts and captured_opts.allow_raw_unknown_encoding, true)
        t.eq(asset and asset.mime, "image/jpeg")
        t.eq(asset and asset.body, jpeg)
    end)
end
