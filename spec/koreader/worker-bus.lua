-- Native KOReader Stage 2 verification: clean fork->exec persistent LuaJIT worker,
-- 64 KiB framed IPC, HTTP/1.1 Keep-Alive connection reuse + chunked gzip + large-body staging,
-- zero timers when idle, cooperative cancel, session generation fencing, crash recovery, and idle auto-exit.
-- luacheck: globals G_defaults G_reader_settings
require("setupkoenv")
local root = assert(os.getenv("ESJ_SOURCE_DIR"))
local evidence = assert(os.getenv("ESJ_EVIDENCE_DIR"))
package.path = root .. "/?.lua;" .. package.path

G_defaults = require("luadefaults"):open()
G_reader_settings = require("luasettings"):open(evidence .. "/settings.reader.lua")
local Device = require("device")
require("document/canvascontext"):init(Device)

local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local socket = require("socket")
local Bus = require("esjzone.worker.bus")
local PosixIpc = require("esjzone.worker.posix_ipc")
local Telemetry = require("esjzone.infra.telemetry")
local Hash = require("esjzone.infra.hash")
local Epub = require("esjzone.infra.epub")

Telemetry.setEnabled(true)
Telemetry.reset()

-- Start a tiny real local Python HTTP/1.1 Keep-Alive + chunked + gzip loopback server.
local srv_port_file = evidence .. "/srv.port"
local srv_stats_file = evidence .. "/srv.stats"
local srv_script = evidence .. "/keepalive_srv.py"
do
    local f = assert(io.open(srv_script, "wb"))
    f:write([[
import gzip, http.server, json, os, socketserver, sys, time

port_file, stats_file = sys.argv[1], sys.argv[2]
stats = {"connections": 0, "requests": 0}

def save_stats():
    with open(stats_file + ".tmp", "w") as fp:
        json.dump(stats, fp)
    os.replace(stats_file + ".tmp", stats_file)

class CountingTCPServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    allow_reuse_address = True
    daemon_threads = True
    def get_request(self):
        conn, addr = super().get_request()
        stats["connections"] += 1
        save_stats()
        return conn, addr

class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *args):
        pass
    def do_GET(self):
        stats["requests"] += 1
        save_stats()
        if self.path.startswith("/paced/") and self.path != "/paced/0":
            remaining = int(self.path.rsplit("/", 1)[1])
            self.send_response(302)
            self.send_header("Location", f"/paced/{remaining - 1}")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if self.path == "/slow":
            time.sleep(2.0)
            body = b"slow-done"
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if self.path == "/large-gzip" or self.path == "/large-gzip-delayed":
            if self.path == "/large-gzip-delayed":
                time.sleep(0.15)
            plain = ("ESJReader Stage2 KeepAlive Gzip Large Body 中文内容 0123456789\n" * 1200).encode("utf-8")
            gz = gzip.compress(plain)
            self.send_response(200)
            self.send_header("Content-Encoding", "gzip")
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            mid = len(gz) // 2
            for part in (gz[:mid], gz[mid:]):
                self.wfile.write(f"{len(part):x}\r\n".encode("ascii") + part + b"\r\n")
            self.wfile.write(b"0\r\n\r\n")
            return
        if self.path == "/escaped-35k":
            # 35 KiB raw quotes -> >70 KiB once JSON-escaped (exceeds 64 KiB IPC frame!).
            body = (b'"' * 35000)
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if self.path in ("/detail/7001.html", "/detail/7002.html"):
            cover = '<div class="product-gallery"><img src="https://covers.invalid/7002.png"></div>' if self.path.endswith("7002.html") else ""
            body = ('<div class="book-detail"><h2>封面</h2></div>' + cover + '<ul class="book-detail"><li>作者：作家</li></ul><div id="chapterList"></div>').encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if self.path in ("/detail/7005.html", "/detail/7006.html"):
            # Fails when a site lookup starts within the request interval (0.5 s) of the previous
            # one, or carries the cookie an earlier anonymous response set.
            started = time.monotonic()
            overlapped = started - stats.get("lookup_at", -10) < 0.45 or "anon=" in (self.headers.get("Cookie") or "")
            stats["lookup_at"] = started
            time.sleep(0.2)
            body = b'<div class="book-detail"><h2>x</h2></div><ul class="book-detail"><li>a</li></ul><div id="chapterList"></div>'
            self.send_response(503 if overlapped else 200)
            self.send_header("Set-Cookie", "anon=1; Path=/")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if self.path == "/detail/7003.html":
            # Like ESJ Zone: book details only for a signed-in reader, a login page otherwise.
            hdr = self.headers.get("Cookie")
            signed_in = hdr is not None and "sid=reader" in hdr
            if signed_in:
                body = '<div class="book-detail"><h2>登录可见</h2></div><ul class="book-detail"><li>作者：作家</li></ul><div id="chapterList"></div>'
            elif hdr:
                self.send_response(400)
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            else:
                body = '<html><body><form action="/my/login">登入</form></body></html>'
            body = body.encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if self.path == "/forum/7004/1.html":
            # Delayed 401/login-page response to simulate an old chapter expiring after same-gen cookie refresh.
            time.sleep(0.25)
            body = b'<html><body><form action="/my/login">login</form></body></html>'
            self.send_response(401)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if self.path == "/echo-cookie":
            body = (self.headers.get("Cookie") or "NONE").encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        body = f"ok:{self.path}:{stats['requests']}".encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Set-Cookie", f"esj_sid={stats['requests']}; Path=/")
        self.end_headers()
        self.wfile.write(body)

srv = CountingTCPServer(("127.0.0.1", 0), Handler)
with open(port_file + ".tmp", "w") as fp:
    fp.write(str(srv.server_address[1]))
os.replace(port_file + ".tmp", port_file)
save_stats()
srv.serve_forever()
]])
    f:close()
end

local srv_pid_file = evidence .. "/srv.pid"
os.execute(string.format("python3 %q %q %q >/dev/null 2>&1 & echo $! > %q", srv_script, srv_port_file, srv_stats_file, srv_pid_file))

local port
for _ = 1, 50 do
    local f = io.open(srv_port_file, "rb")
    if f then
        port = tonumber(f:read("*a"))
        f:close()
        if port then break end
    end
    socket.sleep(0.05)
end
assert(port, "test HTTP/1.1 server failed to bind")

local origin = "http://127.0.0.1:" .. tostring(port)
local staging = evidence .. "/staging"
assert(Epub.mkdir(staging))

local function read_stats()
    local f = assert(io.open(srv_stats_file, "rb"))
    local s = f:read("*a"); f:close()
    return require("rapidjson").decode(s)
end

local function kill_server()
    local f = io.open(srv_pid_file, "rb")
    if f then
        local spid = tonumber(f:read("*a"))
        f:close()
        if spid then os.execute("kill " .. tostring(spid) .. " >/dev/null 2>&1 || true") end
    end
end

local completed = false
UIManager:scheduleIn(0.05, function()
    local ok, err = xpcall(function()
        local bus = Bus.new{
            plugin_root = root,
            staging_dir = staging,
            idle_timeout_s = 1.0,
            rss_recycle_kb = 64 * 1024,
            cover_slots = 2,
            config = {
                origin = origin,
                test_mode = true,
                keep_alive = true,
                allow_gzip = true,
                min_interval = 0.0,
            },
        }

        local function run_sync(op, payload, opts)
            local done, val, ferr = false, nil, nil
            local jid = bus:submit(op, payload, opts, function(v, e)
                done, val, ferr = true, v, e
            end)
            assert(jid, "submit failed: " .. tostring(ferr and ferr.message))
            local deadline = Telemetry.now() + 8
            while not done and Telemetry.now() < deadline do
                bus:_pollOnce()
                if not done then socket.sleep(0.02) end
            end
            assert(done, "timed out waiting for job " .. tostring(op))
            return val, ferr
        end

        -- 0. Staging directories left by a process that no longer exists are swept at startup.
        local lfs = require("libs/libkoreader-lfs")
        local stale = staging .. "/esj-bus-999999-1-1"
        lfs.mkdir(stale)
        local orphan = assert(io.open(stale .. "/j-1-1.part", "wb")); orphan:write("orphan"); orphan:close()

        -- 1. Clean exec ping: low RSS (< 24 MiB vs >140 MiB parent KOReader) and 1 worker spawn.
        local pong = assert(run_sync("ping", {}))
        assert(pong.pong == true and pong.pid > 0)
        assert(pong.rss_kb and pong.rss_kb < 24576, "expected clean worker RSS < 24 MiB, got " .. tostring(pong.rss_kb))
        assert(Telemetry.snapshot().counters.worker_spawns == 1)
        assert(lfs.attributes(stale, "mode") == nil, "a dead process's staging directory is swept")

        -- 2. 5 sequential HTTP/1.1 Keep-Alive requests (including chunked gzip > 40 KiB staged to disk).
        local reused_count = 0
        for i = 1, 4 do
            local r = assert(run_sync("http_request", {path = "/item/" .. i}))
            assert(r.status == 200 and r.body:find("^ok:/item/" .. i .. ":"))
            if r.reused then reused_count = reused_count + 1 end
        end
        local big = assert(run_sync("http_request", {path = "/large-gzip"}))
        assert(big.status == 200 and big.reused == true, "expected 5th request to reuse same Keep-Alive TCP socket")
        reused_count = reused_count + 1
        assert(reused_count == 4, "expected 4 reuses across 5 requests, got " .. tostring(reused_count))
        assert(big.body == nil and type(big.body_path) == "string", "large body must be staged, not inlined over 64 KiB IPC")
        local bf = assert(io.open(big.body_path, "rb"))
        local staged_bytes = bf:read("*a"); bf:close()
        local expected_large = string.rep("ESJReader Stage2 KeepAlive Gzip Large Body 中文内容 0123456789\n", 1200)
        assert(staged_bytes == expected_large, "staged gzip body mismatch")
        assert(big.body_sha256 == Hash.sha256(expected_large))
        os.remove(big.body_path)

        local st = read_stats()
        assert(st.requests == 5 and st.connections == 1,
            string.format("expected 5 requests over 1 TCP connection, got %d reqs / %d conns", st.requests, st.connections))

        -- 2B. Encoded-envelope staging: 35 KiB raw quotes (>70 KiB JSON-escaped) MUST stage cleanly, never drop!
        local esc = assert(run_sync("http_request", {path = "/escaped-35k"}))
        assert(esc.status == 200 and esc.body == nil and type(esc.body_path) == "string",
            "35 KiB heavily-escaped body must be staged when encoded frame > 64 KiB")
        local ef = assert(io.open(esc.body_path, "rb"))
        local esc_bytes = ef:read("*a"); ef:close()
        assert(esc_bytes == string.rep('"', 35000))
        os.remove(esc.body_path)

        -- 2B. fetch_cover in the clean worker: an unknown URL is resolved anonymously from the
        -- public detail page (no cover -> missing); an unreachable cover fails without staging.
        local miss = assert(run_sync("fetch_cover", {book_id = "7001"}, {lane = "cover"}))
        assert(miss.missing == true and miss.cover_url == "", "a coverless book resolves to missing")
        local none, cerr = run_sync("fetch_cover", {book_id = "7002"}, {lane = "cover"})
        assert(none == nil and type(cerr) == "table" and cerr.code, "an unreachable cover must fail")
        local leftovers = 0
        for name in require("libs/libkoreader-lfs").dir(bus:stagingDir()) do
            if name ~= "." and name ~= ".." and name:find("%.part$") then leftovers = leftovers + 1 end
        end
        assert(leftovers == 0, "a failed cover must not leave staged files")
        print("PASS worker fetch_cover: anonymous detail resolution, missing cover, failure without staging (" .. tostring(cerr.code) .. ")")

        -- 2C. Details visible only when signed in: clear earlier cookies first so the anonymous
        -- check truly sends no Cookie header; then verify signed-in lookup works.
        bus:onSessionChanged(10, {})
        local anon_cover, anon_err = run_sync("fetch_cover", {book_id = "7003"}, {lane = "cover"})
        assert(anon_cover == nil and anon_err and anon_err.code == "PARSE_CHANGED",
            "fixture: cookie-free lookup must fail with PARSE_CHANGED, got " .. tostring(anon_err and anon_err.code))
        -- Without a session these lookups are still requests to the site: one at a time, with the
        -- site's request interval between them, and no cookie carried from one to the next.
        do
            bus._config.min_interval = 0.5
            assert(bus:updateCookies({}))
            local results, count = {}, 0
            for _, id in ipairs({"7005", "7006"}) do
                bus:submit("fetch_cover", {book_id = id}, {lane = "cover"}, function(v, e) results[id] = v or e; count = count + 1 end)
            end
            local dl = Telemetry.now() + 5
            while count < 2 and Telemetry.now() < dl do bus:_pollOnce(); socket.sleep(0.02) end
            for _, id in ipairs({"7005", "7006"}) do
                assert(results[id] and results[id].missing == true, "signed-out cover lookups ran too close or shared a cookie: "
                    .. tostring(results[id] and (results[id].code or results[id].message)))
            end
            local echoed = assert(run_sync("http_request", {path = "/echo-cookie"}, {lane = "interactive"}))
            assert(not tostring(echoed.body):find("anon=", 1, true), "an anonymous response's cookie reached the session")
            bus._config.min_interval = 0.0
            assert(bus:updateCookies({}))
        end
        bus:ensureSession("acct-signed", 11, {{name = "sid", value = "reader", domain = "127.0.0.1", path = "/", secure = false}})
        local signed = assert(run_sync("fetch_cover", {book_id = "7003"}, {lane = "cover"}),
            "a signed-in session must resolve covers of books visible only when signed in")
        assert(signed.missing == true and signed.cover_url == "", "signed-in lookup result")

        -- 2D. Same-generation account switch MUST still fence queued lookups so account A's job
        -- never executes with account B's cookies.
        bus:ensureSession("acct-A", 20, {{name = "sid", value = "oldA", domain = "127.0.0.1", path = "/", secure = false}})
        local slow_err, queued_val, queued_err
        bus:submit("http_request", {path = "/slow"}, {lane = "interactive"}, function(_, e) slow_err = e end)
        bus:submit("fetch_cover", {book_id = "7003"}, {lane = "cover"}, function(v, e) queued_val, queued_err = v, e end)
        socket.sleep(0.05)
        -- Account B with the EXACT SAME foreground generation (20)!
        bus:ensureSession("acct-B", 20, {{name = "sid", value = "reader", domain = "127.0.0.1", path = "/", secure = false}})
        local fence_dl = Telemetry.now() + 5
        while (not slow_err or (not queued_val and not queued_err)) and Telemetry.now() < fence_dl do
            bus:_pollOnce(); socket.sleep(0.02)
        end
        assert(queued_val == nil and queued_err and queued_err.code == "ACCOUNT_CHANGED",
            "same-generation account switch must fence queued cover lookup, got val="
                .. tostring(queued_val ~= nil) .. " err=" .. tostring(queued_err and queued_err.code))

        -- 2E. Same-generation cookie refresh while an old authenticated chapter request is in flight:
        -- when the old request receives 401 and calls Client:_expire(), it must NOT wipe the renewed cookies!
        bus:ensureSession("acct-C", 30, {{name = "sid", value = "expired-old", domain = "127.0.0.1", path = "/", secure = false}})
        local ch_done, ch_err = false, nil
        bus:submit("fetch_chapter", {entry = {chapter_key = "/forum/7004/1.html", source_url = "/forum/7004/1.html", title = "一", kind = "chapter"}},
            {lane = "background"}, function(_, e) ch_done = true; ch_err = e end)
        socket.sleep(0.05)
        -- Foreground silent renewal pushes fresh cookies under the SAME generation 30 while /forum/7004/1.html is in flight.
        bus:ensureSession("acct-C", 30, {{name = "sid", value = "reader", domain = "127.0.0.1", path = "/", secure = false}})
        local ch_dl = Telemetry.now() + 5
        while not ch_done and Telemetry.now() < ch_dl do
            bus:_pollOnce(); socket.sleep(0.02)
        end
        assert(ch_done and ch_err and ch_err.code == "AUTH_REQUIRED",
            "old in-flight chapter should fail with AUTH_REQUIRED, got " .. tostring(ch_err and ch_err.code))
        -- Subsequent lookup must still hold the renewed `sid=reader` cookies!
        local after_expire = assert(run_sync("fetch_cover", {book_id = "7003"}, {lane = "cover"}),
            "old request _expire() wiped renewed same-generation cookies!")
        assert(after_expire.missing == true and after_expire.cover_url == "")
        print("PASS worker fetch_cover: signed-in lookup, same-gen account fence, same-gen renewal survives old 401")

        -- 3. Zero timers when idle.
        assert(bus:inFlightCount() == 0 and not bus:hasActiveTimer(), "bus must have ZERO active timers when idle")

        -- 4. Re-entrant session rollover: old-gen callback submits a new-gen request immediately;
        -- reset_session MUST take effect first so zero old cookies leak to the new account!
        local reentrant_done, reentrant_cookie = false, nil
        bus:submit("http_request", {path = "/slow"}, {lane = "interactive"}, function(_, err_old)
            assert(err_old and err_old.code == "ACCOUNT_CHANGED")
            -- Immediately submit under the NEW generation from inside the old-gen callback!
            bus:submit("http_request", {path = "/echo-cookie"}, {lane = "interactive"}, function(val_new, err_new)
                assert(not err_new and val_new)
                reentrant_cookie = val_new.body
                reentrant_done = true
            end)
        end)
        socket.sleep(0.05)
        bus:onSessionChanged(2, {})
        local re_dl = Telemetry.now() + 8
        while not reentrant_done and Telemetry.now() < re_dl do
            bus:_pollOnce()
            if not reentrant_done then socket.sleep(0.02) end
        end
        assert(reentrant_done and reentrant_cookie == "NONE",
            "new-account request after re-entrant onSessionChanged must NOT send old cookies, got: " .. tostring(reentrant_cookie))

        -- 4B. Cooperative cancel of slow request + drain terminal cancel ack cleanly back to 0 idle timers.
        local slow_done = false
        local slow_id = assert(bus:submit("http_request", {path = "/slow"}, {lane = "interactive"}, function() slow_done = true end))
        socket.sleep(0.05)
        assert(bus:cancel(slow_id) == true)
        assert(bus:inFlightCount() == 0)
        local c_dl = Telemetry.now() + 2
        while bus:hasActiveTimer() and Telemetry.now() < c_dl do
            bus:_pollOnce()
            if bus:hasActiveTimer() then socket.sleep(0.02) end
        end
        assert(not bus:hasActiveTimer(), "bus must return to 0 timers once cancel ack drains")
        assert(slow_done == false, "cancelled job must suppress late parent callback")

        -- 5. Re-entrant retry from crash teardown callback: SIGKILL worker while job is in flight;
        -- teardown callback immediately submits retry -> only ONE replacement worker spawns and succeeds!
        local spawns_before_crash = Telemetry.snapshot().counters.worker_spawns
        local retry_done, retry_val = false, nil
        assert(bus:submit("http_request", {path = "/slow"}, {lane = "interactive"}, function(_, err_crash)
            assert(err_crash and err_crash.code == "WORKER_RESTARTED")
            -- Immediately retry inside the teardown callback!
            assert(bus:submit("ping", {}, {lane = "interactive"}, function(v, e)
                assert(not e and v)
                retry_val = v
                retry_done = true
            end))
        end))
        socket.sleep(0.05)
        local old_pid = pong.pid
        PosixIpc.killProcessGroup(old_pid, 9)
        socket.sleep(0.1)
        -- Trigger probe via a concurrent direct submit (exercises re-entrant spawn guard too!).
        local probe_done, probe_val = false, nil
        assert(bus:submit("ping", {}, {lane = "interactive"}, function(v, e)
            assert(not e and v)
            probe_val = v
            probe_done = true
        end))
        local r_dl = Telemetry.now() + 5
        while (not retry_done or not probe_done) and Telemetry.now() < r_dl do
            bus:_pollOnce()
            if not retry_done or not probe_done then socket.sleep(0.02) end
        end
        assert(retry_done and probe_done and retry_val.pid == probe_val.pid and retry_val.pid ~= old_pid)
        assert(Telemetry.snapshot().counters.worker_spawns == spawns_before_crash + 1,
            "re-entrant crash recovery must spawn exactly ONE replacement worker")

        -- 6. Two unread results (one STAGED >40 KiB gzip body + one ping) sitting in pipe across
        -- idle auto-exit, AND whichever callback runs FIRST re-entrantly submits job 3 ->
        -- BOTH unread jobs MUST succeed, the delivered staged file MUST survive worker recycle,
        -- and the replacement job MUST succeed on the new worker!
        local u1_calls, u1_val, u1_err = 0, nil, nil
        local u2_calls, u2_val, u2_err = 0, nil, nil
        local u3_calls, u3_val, u3_err = 0, nil, nil
        local triggered_first = false
        local function trigger_reentrant_on_first()
            if triggered_first then return end
            triggered_first = true
            assert(bus:submit("ping", {}, {lane = "interactive"}, function(v3, e3)
                u3_calls = u3_calls + 1
                u3_val, u3_err = v3, e3
            end))
        end
        assert(bus:submit("http_request", {path = "/large-gzip-delayed"}, {lane = "interactive"}, function(v, e)
            u1_calls = u1_calls + 1
            u1_val, u1_err = v, e
            trigger_reentrant_on_first()
        end))
        assert(bus:submit("http_request", {path = "/item/batch2"}, {lane = "interactive"}, function(v, e)
            u2_calls = u2_calls + 1
            u2_val, u2_err = v, e
            trigger_reentrant_on_first()
        end))
        socket.sleep(1.50) -- Worker finishes BOTH jobs (serialized on auth lane), flushes both + bye, and auto-exits!
        assert(u1_calls == 0 and u2_calls == 0, "neither unread callback should have run before explicit poll")
        bus:_pollOnce()
        local ai_dl = Telemetry.now() + 5
        while u3_calls == 0 and Telemetry.now() < ai_dl do
            bus:_pollOnce()
            if u3_calls == 0 then socket.sleep(0.02) end
        end
        assert(triggered_first == true)
        assert(u1_calls == 1 and u1_err == nil and u1_val and type(u1_val.body_path) == "string",
            "unread staged result before idle exit must be delivered intact, got err=" .. tostring(u1_err and u1_err.code))
        assert(u2_calls == 1 and u2_err == nil and u2_val and u2_val.status == 200,
            "second unread result in same batch must NOT be lost when first callback submits re-entrantly!")
        assert(u3_calls == 1 and u3_err == nil and u3_val and u3_val.pong == true and u3_val.pid ~= retry_val.pid,
            "re-entrant submit from first callback must run on a fresh replacement worker")
        -- Staged file delivered to caller MUST still exist and verify intact AFTER recycle!
        local sf = assert(io.open(u1_val.body_path, "rb"), "delivered staged file must survive worker recycle!")
        local sbytes = sf:read("*a"); sf:close()
        assert(sbytes == expected_large)
        os.remove(u1_val.body_path)

        local before = assert(run_sync("ping", {}))
        -- Shorter waits at different phases expose rounding even when long polls oversleep.
        for _, interval in ipairs({0.50075, 0.05025, 0.05075}) do
            local paced = assert(run_sync("http_request", {
                path = "/paced/4", anonymous = true, min_interval = interval,
            }, {lane = "interactive"}))
            assert(paced.status == 200 and paced.body:find("^ok:/paced/0:"))
        end
        local after = assert(run_sync("ping", {}))
        assert(after.pid == before.pid, "worker recycled during paced requests")
        local wakes = after.wake_reasons
        local zero = wakes.zero - before.wake_reasons.zero
        local timeouts = wakes.timeout - before.wake_reasons.timeout
        local ipc = wakes.ipc - before.wake_reasons.ipc
        local task_fd = wakes.task_fd - before.wake_reasons.task_fd
        print(string.format("Worker paced redirects: zero=%d timeout=%d ipc=%d task_fd=%d", zero, timeouts, ipc, task_fd))
        assert(timeouts >= 8 and ipc > 0 and task_fd > 0, "paced redirects must exercise timer, IPC and socket wakes")
        assert(zero <= 2, "worker spun on sub-millisecond deadlines: " .. zero .. " zero-timeout polls")

        local function timed_ping()
            local started = Telemetry.now()
            local elapsed, result
            assert(bus:submit("ping", {}, {lane = "interactive"}, function(value)
                elapsed, result = Telemetry.now() - started, value
            end))
            while not elapsed and Telemetry.now() - started < 3 do
                socket.sleep(0.005)
                UIManager:_checkTasks()
            end
            assert(result and result.pid == after.pid, "timed ping did not complete on the same worker")
            return elapsed
        end
        assert(not bus:hasActiveTimer() and bus:inFlightCount() == 0)
        local idle = timed_ping()
        local background = assert(bus:submit("http_request", {path = "/slow"}, {lane = "background"}))
        socket.sleep(0.55)
        UIManager:_checkTasks()
        assert(bus:hasActiveTimer() and bus._poll_step == 2, "expected one-second background poll")
        socket.sleep(0.20)
        local busy = timed_ping()
        print(string.format("Worker foreground ping: idle=%.1f ms background=%.1f ms", idle * 1000, busy * 1000))
        assert(busy <= idle * 1.5 and busy < 0.5, "foreground ping delayed by background poll")
        assert(bus:cancel(background), "background request must still be running")

        -- Verify exclusive private staging directory lives inside staging base and is removed cleanly on shutdown.
        local pstage = bus:stagingDir()
        assert(type(pstage) == "string" and pstage:sub(1, #staging + 1) == staging .. "/")
        bus:shutdown()
        kill_server()
        print(string.format("PASS worker-bus: clean exec RSS=%d KiB, 5 reqs / 1 TCP Keep-Alive conn, encoded-size staging, re-entrant session & crash & batch-recycle isolation, staged file survives recycle, 0 idle timers", pong.rss_kb))
        completed = true
        UIManager:quit(0)
    end, debug.traceback)
    if not ok then
        kill_server()
        io.stderr:write(tostring(err) .. "\n")
        UIManager:quit(1)
    end
end)

UIManager:show(WidgetContainer:new{dimen = Device.screen:getSize():copy()})
UIManager:run()
assert(completed, "worker-bus test did not complete")
