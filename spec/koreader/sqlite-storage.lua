-- Native KOReader verification of the single-writer SQLite storage layer:
--  1. Db: identity/schema rejection before any journal change, verified WAL/TRUNCATE, nested
--     savepoints, one-shot BLOB transfer, copy-on-read BLOBs, bind type safety, fork-close guard.
--  2. AccountDB: non-cascading upserts, immutable renditions, narrow job state updates, on-disk owner.
--  3. GlobalDB: ZSTD BB8 cover blobs, authoritative byte counts, pinned LRU eviction, seen updates.
--  4. integrityCheck() detects a damaged data page with an intact catalog.
-- luacheck: globals G_defaults G_reader_settings
require("setupkoenv")
local root = assert(os.getenv("ESJ_SOURCE_DIR"))
local evidence = assert(os.getenv("ESJ_EVIDENCE_DIR"))
package.path = root .. "/?.lua;" .. package.path

G_defaults = require("luadefaults"):open()
G_reader_settings = require("luasettings"):open(evidence .. "/settings.reader.lua")
local Device = require("device")
require("document/canvascontext"):init(Device)

local Blitbuffer = require("ffi/blitbuffer")
local Db = require("esjzone.infra.db")
local GlobalDB = require("esjzone.infra.global_db")
local AccountDB = require("esjzone.infra.account_db")
local ZstdBB = require("esjzone.infra.zstd_bb")

local function read_bin(p) local f = assert(io.open(p, "rb")); local s = f:read("*a"); f:close(); return s end
local function write_bin(p, s) local f = assert(io.open(p, "wb")); f:write(s); f:close() end

assert(Db.available(), "expected lua-ljsqlite3 in KOReader runtime")

;(function() -- 1. Db
    -- A non-empty foreign database is refused (never stamped with our application_id).
    local foreign_path = evidence .. "/foreign.sqlite3"
    local fdb = assert(Db.open(foreign_path, {journal_mode = "truncate"}))
    assert(fdb:execRaw("CREATE TABLE unrelated(x TEXT); INSERT INTO unrelated VALUES ('keep');"))
    fdb:close()
    local f_res, f_err = GlobalDB.open(foreign_path)
    assert(f_res == nil and f_err.code == "DB_CORRUPT", "foreign non-empty DB must be rejected")

    local path = evidence .. "/db-core.sqlite3"
    local db1 = assert(Db.open(path, {journal_mode = "wal", application_id = 0x12345678, expected_version = 1}))
    assert(db1.journal_mode == "wal" or db1.journal_mode == "truncate")
    assert(db1:execRaw("CREATE TABLE t(k TEXT PRIMARY KEY, v INTEGER, b BLOB);"))
    db1:setSchemaMeta(0x12345678, 1)
    assert(db1:transaction(function(d)
        local b1 = assert(Db.makeBlob("raw-blob-bytes"))
        assert(d:run("INSERT INTO t VALUES (?, ?, ?);", "outer", 1, b1))
        local reuse_ok, reuse_err = d:run("INSERT INTO t VALUES (?, ?, ?);", "dup", 2, b1)
        assert(reuse_ok == nil and reuse_err.code == "BLOB_CONSUMED", "a consumed one-shot BLOB must not bind twice")
        local sp_ok = d:transaction(function(d2)
            assert(d2:run("INSERT INTO t VALUES (?, ?, ?);", "inner", 2, nil))
            return nil, {code = "ABORT_INNER", message = "rollback savepoint"}
        end)
        assert(sp_ok == nil)
        return true
    end) == true)
    local r_outer = assert(db1:queryOne("SELECT v, b FROM t WHERE k = ?;", {"outer"}))
    assert(r_outer[1] == 1 and r_outer[2] == "raw-blob-bytes", "BLOB bytes must be copied before reset")
    assert(db1:queryOne("SELECT v FROM t WHERE k = ?;", {"inner"}) == nil, "savepoint rollback")
    local ext_val, ext_err = db1:queryOne("SELECT b FROM t WHERE k = ?;", {"outer"}, function()
        return nil, {code = "ZSTD_CORRUPT", message = "bad frame"}
    end)
    assert(ext_val == nil and ext_err.code == "ZSTD_CORRUPT", "extractor errors are preserved")

    -- Bind type safety: borrowed result cells and booleans never reach lua-ljsqlite3.
    local borrowed = db1:queryOne("SELECT b FROM t WHERE k = ?;", {"outer"}, function(row) return row[1] end)
    assert(type(borrowed) == "table")
    local bb_ok, bb_err = db1:run("INSERT INTO t VALUES (?, ?, ?);", "borrowed", 3, borrowed)
    assert(bb_ok == nil and bb_err.code == "INVALID_BIND")
    local bool_ok, bool_err = db1:run("INSERT INTO t VALUES (?, ?, ?);", "bool", true, nil)
    assert(bool_ok == nil and bool_err.code == "INVALID_BIND")
    local qb_val, qb_err = db1:queryOne("SELECT ?;", {borrowed})
    assert(qb_val == nil and qb_err.code == "INVALID_BIND")

    -- Zero-length BLOB reads back as "" and stays distinct from SQL NULL.
    assert(db1:run("INSERT INTO t VALUES (?, ?, ?);", "empty-blob", 7, assert(Db.makeBlob(""))))
    assert(db1:run("INSERT INTO t VALUES (?, ?, ?);", "null-blob", 8, nil))
    assert(assert(db1:queryOne("SELECT b FROM t WHERE k = ?;", {"empty-blob"}))[1] == "")
    assert(assert(db1:queryOne("SELECT b FROM t WHERE k = ?;", {"null-blob"}))[1] == nil)

    -- Fork-close guard: a non-owner close must not let __gc finalize inherited statements.
    local guard_stmt = db1:stmt("SELECT 1;")
    local probe = setmetatable({guard_stmt}, {__mode = "v"})
    guard_stmt = nil -- luacheck: ignore
    local real_owner = db1._owner_pid
    db1._owner_pid = real_owner + 100000
    db1:close()
    collectgarbage("collect"); collectgarbage("collect")
    assert(probe[1] ~= nil and probe[1]._closed == false, "inherited statement must stay unfinalized")
    local inherited = Db._inherited[#Db._inherited]
    assert(tonumber(inherited.conn:rowexec("SELECT 1;")) == 1, "inherited connection must stay open")
    inherited.conn:close() -- test cleanup: we really are the owner process
    Db._inherited[#Db._inherited] = nil

    -- A newer schema is refused before any journal change.
    local db2 = assert(Db.open(path, {journal_mode = "truncate", application_id = 0x12345678, expected_version = 1}))
    assert(db2.journal_mode == "truncate")
    db2:setSchemaMeta(0x12345678, 99)
    db2:close()
    local down, down_err = Db.open(path, {journal_mode = "wal", application_id = 0x12345678, expected_version = 1})
    assert(down == nil and down_err.code == "SCHEMA_UNSUPPORTED")
    local ro = assert(Db.open(path, {mode = "ro"}))
    assert(ro.journal_mode ~= "wal", "rejected DB journal mode must be unchanged")
    ro:close()

    -- An objectless database with a foreign application_id is refused before journal selection.
    local fid_path = evidence .. "/foreign-appid.sqlite3"
    local fid = assert(Db.open(fid_path, {journal_mode = "truncate"}))
    assert(fid:execRaw("PRAGMA application_id = 286331153;"))
    fid:close()
    local fid_res, fid_err = GlobalDB.open(fid_path, {journal_mode = "wal"})
    assert(fid_res == nil and fid_err.code == "DB_CORRUPT")
    local fid_ro = assert(Db.open(fid_path, {mode = "ro"}))
    assert(fid_ro.journal_mode ~= "wal")
    fid_ro:close()
end)()

;(function() -- 2. AccountDB
    local p = evidence .. "/acct-a.sqlite3"
    local adb = assert(AccountDB.open(p, {account_key = "acct-a"}))
    -- A second rendition under one publication keeps the first rendition and its spine.
    assert(adb:upsertPublication({pub_id = "p1", book_id = "10", kind = "offline_volume", pinned = true},
        {rend_id = "r1", revision = "rev1", epub_path = "/tmp/r1.epub", title = "V1"},
        {{chapter_key = "/forum/10/1.html", title = "Ch1"}}))
    assert(adb:upsertPublication({pub_id = "p1", book_id = "10", kind = "offline_volume", pinned = true},
        {rend_id = "r2", revision = "rev2", epub_path = "/tmp/r2.epub", title = "V1 r2"},
        {{chapter_key = "/forum/10/1.html", title = "Ch1"}, {chapter_key = "/forum/10/2.html", title = "Ch2"}}))
    assert(#assert(adb:findRenditionByPath("/tmp/r1.epub")).entries == 1)
    assert(#assert(adb:findRenditionByPath("/tmp/r2.epub")).entries == 2)

    -- Renditions are immutable: identical repeat is a no-op, any conflict is rejected.
    assert(adb:upsertPublication({pub_id = "p1", book_id = "10", kind = "offline_volume", pinned = true},
        {rend_id = "r1", revision = "rev1", epub_path = "/tmp/r1.epub", title = "V1"},
        {{chapter_key = "/forum/10/1.html", title = "Ch1"}}))
    local function conflict(pub, rend, chapters, code)
        local ok, e = adb:upsertPublication(pub, rend, chapters)
        assert(ok == nil and e.code == (code or "RENDITION_CONFLICT"), "expected conflict, got " .. tostring(e and e.code))
    end
    local r1 = {rend_id = "r1", revision = "rev1", epub_path = "/tmp/r1.epub", title = "V1"}
    conflict({pub_id = "p2", book_id = "10", kind = "offline_volume"}, r1, nil)
    conflict({pub_id = "p1", book_id = "10", kind = "offline_volume", pinned = true}, r1,
        {{chapter_key = "/forum/10/9.html", title = "Other"}})
    conflict({pub_id = "p1", book_id = "10", kind = "offline_volume", pinned = true}, r1,
        {{chapter_key = "/forum/10/1.html", title = "Ch1", href = "text/changed.xhtml"}})
    conflict({pub_id = "p1", book_id = "77", kind = "offline_volume"},
        {rend_id = "r9", revision = "rev9", epub_path = "/tmp/r9.epub", title = "V9"}, {}, "PUBLICATION_CONFLICT")
    assert(#assert(adb:findRenditionByPath("/tmp/r1.epub")).entries == 1)

    -- Download jobs round-trip as job objects; a row-only save keeps every item, a dirty save
    -- rewrites only the listed chapters, and unmapped fields survive in extra_json.
    local ch = {{chapter_key = "/forum/10/1.html", title = "Ch1", source_url = "/forum/10/1.html", kind = "chapter"},
        {chapter_key = "/forum/10/2.html", title = "Ch2"}}
    local job = {job_id = "j1", book_id = "10", dedup_id = "d1", state = "QUEUED", book = {book_id = "10", title = "書十"},
        refresh = true, refresh_generation = 4, selected_chapters = ch, completed = {}, failed = {}, blocked = {},
        last_network = "/forum/10/1.html", account_key = "acct-a", _dirty = {ignored = true}}
    assert(adb:saveDownloadJob(job))
    job.completed["/forum/10/1.html"] = "rev1"; job.failed["/forum/10/2.html"] = "TIMEOUT"
    job.attempts = {["/forum/10/2.html"] = 2}; job.state = "RETRY_WAIT"; job.retry_at = 1234
    assert(adb:saveDownloadJob(job, {["/forum/10/1.html"] = true}))
    local j1 = assert(adb:getDownloadJob("j1"))
    assert(j1.state == "RETRY_WAIT" and j1.retry_at == 1234 and j1.book.title == "書十" and j1.refresh == true)
    assert(j1.refresh_generation == 4 and j1.last_network == "/forum/10/1.html" and j1._dirty == nil)
    assert(#j1.selected_chapters == 2 and j1.selected_chapters[1].kind == "chapter" and j1.account_key == "acct-a")
    assert(j1.completed["/forum/10/1.html"] == "rev1")
    assert(j1.failed["/forum/10/2.html"] == nil and j1.attempts == nil, "an undirtied item is not rewritten")
    assert(adb:saveDownloadJob(job, {["/forum/10/2.html"] = true}))
    j1 = assert(adb:getDownloadJob("j1"))
    assert(j1.failed["/forum/10/2.html"] == "TIMEOUT" and j1.attempts["/forum/10/2.html"] == 2)
    job.publication = {epub_path = "/tmp/r1.epub", fresh = {x = true}}; job.state = "READY"
    assert(adb:saveDownloadJob(job, {}))
    assert(assert(adb:getDownloadJob("j1")).publication.epub_path == "/tmp/r1.epub")
    local foreign_ok, foreign_err = adb:saveDownloadJob({job_id = "jx", book_id = "1", account_key = "acct-b"})
    assert(foreign_ok == nil and foreign_err.code == "ACCOUNT_MISMATCH")
    assert(adb:saveDownloadJob({job_id = "j2", book_id = "11", selected_chapters = {}, completed = {}, failed = {}}))
    local listed = assert(adb:listDownloadJobs())
    assert(#listed == 2 and listed[1].job_id == "j2" and listed[2].job_id == "j1", "newest first")
    assert(adb:retainDownloadJobs({j1 = true}))
    assert(#assert(adb:listDownloadJobs()) == 1 and adb:getDownloadJob("j2") == nil)
    local items = assert(adb.db:queryOne("SELECT COUNT(*) FROM download_job_items;", {}))
    assert(items[1] == 2)
    assert(adb:saveProgress({book_id = "10", chapter_key = "/forum/10/1.html", local_seq = 1}))
    adb:close()

    -- On-disk owner: creation needs a key; another account's file is refused; an unkeyed open
    -- still loads the owner, so outbox ownership stays enforced.
    local no_owner, no_owner_err = AccountDB.open(evidence .. "/no-owner.sqlite3", {})
    assert(no_owner == nil and no_owner_err.code == "INVALID_ACCOUNT")
    local pb = evidence .. "/acct-b.sqlite3"
    assert(AccountDB.open(pb, {account_key = "acct-b"})):close()
    local wrong, wrong_err = AccountDB.open(pb, {mode = "ro", account_key = "acct-a"})
    assert(wrong == nil and wrong_err.code == "ACCOUNT_MISMATCH")
    write_bin(evidence .. "/swapped.sqlite3", read_bin(pb))
    local sw, sw_err = AccountDB.open(evidence .. "/swapped.sqlite3", {account_key = "acct-a"})
    assert(sw == nil and sw_err.code == "ACCOUNT_MISMATCH", "a copied foreign account DB must be refused")
    local uk = assert(AccountDB.open(p, {}))
    assert(uk.account_key == "acct-a")
    local uk_ok, uk_err = uk:saveOutbox({book_id = "9", account_key = "acct-b", event_id = "e", chapter_key = "/forum/9/1.html"})
    assert(uk_ok == nil and uk_err.code == "ACCOUNT_MISMATCH")
    assert(uk:integrityCheck())
    uk:close()

    -- A damaged progress data page (catalog intact) is detected by integrityCheck().
    local probe = assert(Db.open(p, {mode = "ro"}))
    local rootpage = assert(probe:queryOne("SELECT rootpage FROM sqlite_master WHERE name = 'progress';", {}))[1]
    local page_size = assert(probe:queryOne("PRAGMA page_size;", {}))[1]
    probe:close()
    assert(rootpage > 1)
    local fh = assert(io.open(p, "r+b"))
    assert(fh:seek("set", (rootpage - 1) * page_size))
    assert(fh:write(string.rep("\255", page_size)))
    fh:close()
    local damaged = assert(AccountDB.open(p, {mode = "ro", account_key = "acct-a"}))
    local ic_ok, ic_err = damaged:integrityCheck()
    damaged:close()
    assert(ic_ok == nil and ic_err.code == "DB_CORRUPT", "damaged page must fail integrityCheck")
end)()

;(function() -- 3. GlobalDB
    local gdb = assert(GlobalDB.open(evidence .. "/global.sqlite3"))
    local c1 = Blitbuffer.new(80, 120, Blitbuffer.TYPE_BB8)
    c1:fill(Blitbuffer.COLOR_WHITE)
    c1:paintRect(10, 10, 30, 40, Blitbuffer.COLOR_BLACK)
    local packed1 = assert(ZstdBB.compress(c1))
    local blob1 = assert(Db.makeOwnedBlob(packed1.ptr, packed1.len))
    -- An understated meta.zstd_bytes is replaced by the actual bound length.
    assert(gdb:putCoverBlob({cover_key = "cov-1", variant = "grid", w = packed1.w, h = packed1.h,
        bb_type = packed1.bb_type, stride = packed1.stride, decoded_bytes = packed1.decoded_bytes,
        zstd_bytes = 1, last_used_at = 100}, blob1))
    local m1 = assert(gdb:getCoverBlob("cov-1", "grid"))
    assert(m1.zstd_bytes == packed1.len and #m1.bytes == packed1.len)
    local restored = assert(gdb:getCoverBlob("cov-1", "grid", function(meta, ptr, len)
        return ZstdBB.decompress(meta, ptr, len)
    end))
    assert(restored:getPixel(0, 0):getColor8().a == 0xFF and restored:getPixel(15, 15):getColor8().a == 0x00)
    restored:free()
    local packed2 = assert(ZstdBB.compressToString(c1))
    assert(gdb:putCoverBlob({cover_key = "cov-2", variant = "grid", w = packed2.w, h = packed2.h,
        bb_type = packed2.bb_type, stride = packed2.stride, decoded_bytes = packed2.decoded_bytes,
        zstd_bytes = #packed2.bytes, last_used_at = 200}, packed2.bytes))
    c1:free()
    assert(gdb:evictCoversToBudget(10, {["cov-1"] = true}) == 1)
    assert(gdb:getCoverBlob("cov-1", "grid") ~= nil and gdb:getCoverBlob("cov-2", "grid") == nil)

    assert(gdb:setSeenUpdate("100", "ch-99"))
    assert(assert(gdb:getSeenUpdates())["100"] == "ch-99")
    assert(gdb:setPreferences({covers = true, preload = 2}))
    local prefs = assert(gdb:getPreferences())
    assert(prefs.covers == true and prefs.preload == 2)
    assert(gdb:integrityCheck())
    gdb:close()
end)()

;(function() -- 4. SqlStore (App stores)
    local App = require("esjzone.services.application")
    local JsonFast = require("esjzone.infra.json_fast")
    local ffiutil = require("ffi/util")
    local lfs = require("libs/libkoreader-lfs")
    local data = evidence .. "/app-data"
    local store = App.accountStoreFor(data, "acct-f")
    assert(store.root == data .. "/accounts/acct-f")
    assert(store:getProgress("1") == nil)
    assert(store:saveProgress({book_id = "1", chapter_key = "/forum/1/1.html", local_seq = 1}))
    local bad_ok, bad_err = store:get("progress/1")
    assert(bad_ok == nil and bad_err.code == "INVALID_PATH", "only secrets use keyed access")
    assert(store.putKv == nil and store.nonexistentMethod == nil, "only whitelisted repository methods resolve")

    -- A forked task reads and writes through the same store object: it must open its own
    -- connection, and the parent's connection must keep working afterwards.
    local pid = ffiutil.runInSubProcess(function()
        local seen = store:getProgress("1")
        store:saveProgress({book_id = "2", chapter_key = "/forum/2/1.html", local_seq = seen and seen.local_seq or 0})
    end)
    assert(pid, "subprocess must start")
    local waited = 0
    while not ffiutil.isSubProcessDone(pid) do
        ffiutil.usleep(10000); waited = waited + 1
        assert(waited < 1000, "subprocess did not finish")
    end
    local child = assert(store:getProgress("2"), "the child's write must be visible to the parent")
    assert(child.chapter_key == "/forum/2/1.html" and child.local_seq == 1)
    assert(store:saveProgress({book_id = "1", chapter_key = "/forum/1/2.html", local_seq = 2}))
    assert(store:getProgress("1").local_seq == 2)
    assert(store:repository():integrityCheck())

    -- Global store: credentials and sessions live in files (logout deletes every copy), never in SQLite.
    local global = App.globalStore(data)
    assert(global:put("sessions/current", {account = {account_key = "acct-f"}}))
    assert(global:put("credentials/current", {email = "a@x.invalid", secret = "pw"}))
    assert(global:setPreferences({covers = false}))
    assert(global:getPreferences().covers == false)
    assert(lfs.attributes(data .. "/sessions/current.json", "mode") == "file")
    local raw = io.open(data .. "/esjreader.sqlite3", "rb"); local bytes = raw:read("*a"); raw:close()
    assert(not bytes:find("a@x.invalid", 1, true), "credentials never reach the database file")
    assert(global:remove("credentials/current") and global:get("credentials/current") == nil)
    assert(lfs.attributes(data .. "/credentials/current.json", "mode") == nil)
    -- Cover URLs keep "no cover" (false) distinct from unknown; cache entries round-trip on both stores.
    assert(global:setCoverUrls({["7"] = "https://example.invalid/7.png", ["8"] = false}))
    local urls = assert(global:getAllCoverUrls())
    assert(urls["7"] == "https://example.invalid/7.png" and urls["8"] == false and urls["9"] == nil)
    assert(global:putCacheEntry("cache/home/x", "home", {items = {1}}, 100))
    assert(store:putCacheEntry("cache/home/x", "home", {items = {2}}, 200))
    -- Tags of the books opened last, most frequent first.
    for i, tags in ipairs({{"日常", "奇幻"}, {"奇幻", "冒险"}, {"奇幻", "日常"}, {}}) do
        assert(store:putCacheEntry("cache/detail/t" .. i, "detail", {book_id = "t" .. i, tags = tags, entries = {{title = "x"}}}, 500 + i))
    end
    assert(table.concat(assert(store:frequentTags(2)), ",") == "奇幻,日常", "frequent tags: " .. table.concat(store:frequentTags(9), ","))
    -- Comments are cached per opened chapter: the 40 latest stay, other pages are not touched.
    for _, db in ipairs({store, global}) do
        for i = 1, 45 do assert(db:putCacheEntry("cache/comments/" .. i, "comments", {items = {i}}, 1000 + i)) end
        assert(db:getCacheEntry("cache/comments/5") == nil and db:getCacheEntry("cache/comments/6").value.items[1] == 6
            and db:getCacheEntry("cache/comments/45") and db:getCacheEntry("cache/home/x"), "comment cache limit")
    end
    assert(global:getCacheEntry("cache/home/x").value.items[1] == 1 and store:getCacheEntry("cache/home/x").fetched_at == 200)
    assert(global:setSearchHistory({"a", "b", "a"}) and table.concat(global:getSearchHistory(), ",") == "a,b")
    assert(global:setSeenUpdate("7", "ch-3") and global:getSeenUpdates()["7"] == "ch-3")
    store:close(); global:close()
    -- A second account never sees the first account's records.
    local other = App.accountStoreFor(data, "acct-g")
    assert(other:getProgress("1") == nil and other:getCacheEntry("cache/home/x") == nil)
    other:close()

    -- JSON depth parity: 64 containers encode and decode; a 65th is refused at encode time.
    local function nest(n) local t = {} for _ = 2, n do t = {t} end return t end
    assert(type(JsonFast.decode(assert(JsonFast.encode(nest(64))))) == "table")
    assert(JsonFast.encode(nest(65)) == nil)
end)()

;(function() -- 5. Lock contention and a killed writer, in both journal modes KOReader may pick
    local SqlStore = require("esjzone.infra.sql_store")
    local ffi = require("ffi")
    local ffiutil = require("ffi/util")
    local lfs = require("libs/libkoreader-lfs")
    pcall(ffi.cdef, "int kill(int pid, int sig);")
  for _, mode in ipairs({"truncate", "wal"}) do
    local dir = evidence .. "/contention-" .. mode
    lfs.mkdir(dir)
    local path = dir .. "/account.sqlite3"
    local flag = dir .. "/child-holds-lock"
    local function open_truncate()
        return AccountDB.open(path, {account_key = "acct-c", journal_mode = mode, busy_timeout_ms = 200})
    end
    local store = SqlStore.new{root = dir, open = open_truncate, methods = AccountDB.STORE_METHODS}
    assert(store:saveProgress({book_id = "1", chapter_key = "c", local_seq = 1}))
    assert(store:repository().db.journal_mode == mode)

    local pid = ffiutil.runInSubProcess(function()
        local repo = assert(store:repository())
        assert(repo.db:execRaw("BEGIN IMMEDIATE;"))
        assert(repo.db:run("UPDATE progress SET local_seq = ? WHERE book_id = ?;", 99, "1"))
        local fh = io.open(flag, "w"); fh:write("1"); fh:close()
        while true do ffiutil.usleep(100000) end
    end)
    assert(pid, "subprocess must start")
    local waited = 0
    -- The child holds RESERVED: readers still see the last commit, a writer times out retryably.
    -- (A failed assertion kills the lock-holding child first, so the suite fails instead of hanging.)
    local held_ok, held_err = pcall(function()
        while not lfs.attributes(flag, "mode") do
            ffiutil.usleep(10000); waited = waited + 1
            assert(waited < 1000, "child never took the write lock")
        end
        assert(store:getProgress("1").local_seq == 1, "uncommitted child write must be invisible")
        local busy_ok, busy_err = store:saveProgress({book_id = "1", chapter_key = "c", local_seq = 2})
        assert(busy_ok == nil and busy_err.code == "STORAGE_BUSY" and busy_err.retryable == true,
            "a timed-out writer must get a retryable STORAGE_BUSY, got " .. tostring(busy_err and busy_err.code))
    end)
    if not held_ok then ffi.C.kill(pid, 9); ffiutil.isSubProcessDone(pid, true); error(held_err, 0) end

    -- Killing the writer mid-transaction rolls it back; the parent connection keeps working.
    ffi.C.kill(pid, 9)
    waited = 0
    while not ffiutil.isSubProcessDone(pid) do
        ffiutil.usleep(10000); waited = waited + 1
        assert(waited < 1000, "killed subprocess was not reaped")
    end
    assert(store:getProgress("1").local_seq == 1, "killed transaction must not leave its value")
    local after_ok, after_err = store:saveProgress({book_id = "1", chapter_key = "c", local_seq = 2})
    assert(after_ok, mode .. ": write after the killed writer failed: " .. tostring(after_err and after_err.message))
    assert(store:getProgress("1").local_seq == 2)

    -- An EXCLUSIVE writer blocks readers too under TRUNCATE: both a warm read and a cold open
    -- (identity probes during Db.open) report a retryable STORAGE_BUSY, never a corrupt/foreign DB.
    local flag2 = dir .. "/child-holds-exclusive"
    local pid2 = ffiutil.runInSubProcess(function()
        local repo = assert(store:repository())
        assert(repo.db:execRaw("BEGIN EXCLUSIVE;"))
        assert(repo.db:run("UPDATE progress SET local_seq = ? WHERE book_id = ?;", 77, "1"))
        local fh = io.open(flag2, "w"); fh:write("1"); fh:close()
        while true do ffiutil.usleep(100000) end
    end)
    assert(pid2, "subprocess must start")
    waited = 0
    local cold = SqlStore.new{root = dir, open = open_truncate, methods = AccountDB.STORE_METHODS}
    local excl_ok, excl_err = pcall(function()
    while not lfs.attributes(flag2, "mode") do
        ffiutil.usleep(10000); waited = waited + 1
        assert(waited < 1000, "child never took the exclusive lock")
    end
    local cold_v, cold_e = cold:getProgress("1")
    local warm_v, warm_e = store:getProgress("1")
    if mode == "truncate" then
        assert(cold_v == nil and cold_e.code == "STORAGE_BUSY" and cold_e.retryable == true,
            "a cold open under contention must be retryable, got " .. tostring(cold_e and cold_e.code))
        assert(warm_v == nil and warm_e.code == "STORAGE_BUSY" and warm_e.retryable == true)
    else
        -- WAL: readers keep reading the last commit while a writer holds the lock.
        assert(cold_v and cold_v.local_seq == 2, "WAL cold read must see the last commit: " .. tostring(cold_e and cold_e.code))
        assert(warm_v and warm_v.local_seq == 2)
    end
    end)
    if not excl_ok then ffi.C.kill(pid2, 9); ffiutil.isSubProcessDone(pid2, true); error(excl_err, 0) end
    ffi.C.kill(pid2, 9)
    waited = 0
    while not ffiutil.isSubProcessDone(pid2) do
        ffiutil.usleep(10000); waited = waited + 1
        assert(waited < 1000, "killed subprocess was not reaped")
    end
    assert(cold:getProgress("1").local_seq == 2 and store:getProgress("1").local_seq == 2)
    cold:close()
    assert(store:repository():integrityCheck())
    store:close()
  end
end)()

;(function() -- 6. Production factories, concurrent first initialization, record size limit
    local App = require("esjzone.services.application")
    local SqlStore = require("esjzone.infra.sql_store")
    local expected = Device:canUseWAL() and "wal" or "truncate"
    local data = evidence .. "/factory"
    local acct = App.accountStoreFor(data, "acct-p")
    local glob = App.globalStore(data)
    assert(acct:saveProgress({book_id = "1", chapter_key = "c"}) and glob:setPreferences({x = 1}))
    assert(acct:repository().db.journal_mode == expected and glob:repository().db.journal_mode == expected,
        "factories follow Device:canUseWAL()")
    acct:close(); glob:close()

    -- Another process initializes the file between our version probe and our schema transaction.
    local function race(race_path, outer_open, inner_open, before_version_read)
    local real_open, raced = Db.open, false
    Db.open = function(p, o)
        local db, e = real_open(p, o)
        Db.open = real_open
        if db and before_version_read then
            raced = true
            assert(inner_open(race_path)):close()
        elseif db then
            local real_uv = db.userVersion
            db.userVersion = function(self)
                local v = real_uv(self)
                if not raced then
                    raced = true
                    assert(inner_open(race_path)):close()
                end
                return v
            end
        end
        return db, e
    end
    local first, first_err = outer_open(race_path)
    Db.open = real_open
    assert(raced, "race hook did not run")
    return first, first_err
    end
    local open_r = function(p) return AccountDB.open(p, {account_key = "acct-r"}) end
    local first, first_err = race(evidence .. "/race.sqlite3", open_r, open_r)
    assert(first, "a concurrently initialized DB must open: " .. tostring(first_err and first_err.code))
    assert(first.account_key == "acct-r" and first:integrityCheck())
    first:close()
    -- ...but a concurrent initializer of a different kind of database is not accepted.
    for _, early in ipairs({false, true}) do
        local kind_path = evidence .. "/race-kind-" .. tostring(early) .. ".sqlite3"
        local wrong, wrong_err = race(kind_path, function(p) return GlobalDB.open(p) end, open_r, early)
        assert(wrong == nil and wrong_err.code == "DB_CORRUPT",
            "identity must be rechecked (early=" .. tostring(early) .. "): " .. tostring(wrong_err and wrong_err.code))
    end
    local early_first = assert(race(evidence .. "/race-early.sqlite3", open_r, open_r, true))
    assert(early_first.account_key == "acct-r"); early_first:close()

    -- A retired store (evicted on account switch/logout) never reopens a connection.
    local opens = 0
    local retiring = SqlStore.new{root = evidence, methods = AccountDB.STORE_METHODS, open = function()
        opens = opens + 1
        return AccountDB.open(evidence .. "/retire.sqlite3", {account_key = "acct-t"})
    end}
    assert(retiring:saveProgress({book_id = "1", chapter_key = "c"}) and opens == 1)
    retiring:retire()
    local rv, re = retiring:getProgress("1")
    assert(rv == nil and re.code == "ACCOUNT_CHANGED" and opens == 1)
    local rp_ok, rp_err = retiring:saveProgress({book_id = "1", chapter_key = "c"})
    assert(rp_ok == nil and rp_err.code == "ACCOUNT_CHANGED" and opens == 1)

end)()

;(function() -- 7. Typed progress/sync methods through the account SqlStore
    local App = require("esjzone.services.application")
    local store = App.accountStoreFor(evidence .. "/typed", "acct-s")
    assert(store.getProgress and store.recordReading and store.nonexistentMethod == nil)
    assert(store:getProgress("5") == nil and store:getOutbox("5") == nil)
    local make = function(p, base)
        return {book_id = p.book_id, event_id = "e" .. p.local_seq, account_key = "acct-s", session_generation = 1,
            chapter_key = p.chapter_key, local_seq = p.local_seq, base_remote_fingerprint = base.fingerprint}
    end
    -- local_seq derives from the stored progress, and progress + intent commit together.
    assert(store:saveProgress({book_id = "5", chapter_key = "/forum/5/1.html", local_seq = 4}))
    local p = assert(store:recordReading({book_id = "5", chapter_key = "/forum/5/2.html"}, make))
    assert(p.local_seq == 5 and store:getProgress("5").local_seq == 5 and store:getOutbox("5").local_seq == 5)
    -- A failing intent (foreign account) rolls the progress write back too.
    local bad_ok, bad_err = store:recordReading({book_id = "5", chapter_key = "/forum/5/3.html"}, function(q)
        return {book_id = q.book_id, event_id = "x", account_key = "acct-other", chapter_key = q.chapter_key, local_seq = q.local_seq}
    end)
    assert(bad_ok == nil and bad_err.code == "ACCOUNT_MISMATCH")
    assert(store:getProgress("5").chapter_key == "/forum/5/2.html", "progress must roll back with its intent")
    -- confirmSync clears only the exact intent it confirmed.
    local stale = assert(store:getOutbox("5")); stale.local_seq = 4
    assert(store:confirmSync("5", {fingerprint = "f", chapter_key = "/forum/5/2.html"}, stale) == false)
    assert(store:getOutbox("5") ~= nil and store:getSyncBase("5") == nil)
    assert(store:saveSyncBaseIfIdle({book_id = "5", fingerprint = "g", chapter_key = "/forum/5/1.html"}) == false)
    assert(store:confirmSync("5", {fingerprint = "f", chapter_key = "/forum/5/2.html"}, store:getOutbox("5")) == true)
    assert(store:getOutbox("5") == nil and store:getSyncBase("5").fingerprint == "f")
    assert(store:saveSyncBaseIfIdle({book_id = "5", fingerprint = "g", chapter_key = "/forum/5/1.html"}) == true)
    assert(table.concat(assert(store:listProgressBookIds()), ",") == "5" and #assert(store:listOutboxBookIds()) == 0)
    -- Repository errors are translated; a retired store refuses typed calls without reopening.
    local repo = assert(store:repository())
    local real = repo.getProgress
    repo.getProgress = function() return nil, {code = "DB_BUSY", message = "locked", retryable = true} end
    local bv, be = store:getProgress("5")
    assert(bv == nil and be.code == "STORAGE_BUSY" and be.retryable == true)
    repo.getProgress = function() error("ljsqlite3[busy] database is locked", 0) end
    bv, be = store:getProgress("5")
    assert(bv == nil and be.code == "STORAGE_BUSY", "a raised lock error is classified: " .. tostring(be and be.code))
    repo.getProgress = real
    store:retire()
    local rv, re = store:getProgress("5")
    assert(rv == nil and re.code == "ACCOUNT_CHANGED")
end)()

;(function() -- 8. Publications and chapter cache through the account SqlStore
    local App = require("esjzone.services.application")
    local store = App.accountStoreFor(evidence .. "/typed-pubs", "acct-u")
    local function rec(book, path, keys)
        local entries = {}
        for i, k in ipairs(keys) do entries[i] = {chapter_key = k, title = "T" .. i, href = "c" .. i .. ".xhtml",
            content_revision = "cr" .. i, spine_index = i} end
        return {book_id = book, revision = "rev-" .. path, epub_path = "/x/" .. path, title = path, book_title = "B" .. book,
            author = "A", entries = entries, fresh = {ignored = true}}
    end
    assert(store:commitPublication(rec("1", "a.epub", {"/forum/1/1.html", "/forum/1/2.html"})))
    assert(store:commitPublication(rec("2", "b.epub", {"/forum/2/1.html"})))
    assert(store:commitPublication(rec("1", "a.epub", {"/forum/1/1.html", "/forum/1/2.html"})), "idempotent per path")
    local all = assert(store:listPublications())
    assert(#all == 2 and all[1].epub_path == "/x/b.epub" and all[2].epub_path == "/x/a.epub", "newest first")
    local a = assert(store:findPublicationByPath("/x/a.epub"))
    assert(a.book_id == "1" and a.book_title == "B1" and a.fresh == nil and a.completeness == "complete")
    assert(#a.entries == 2 and a.entries[1].chapter_key == "/forum/1/1.html" and a.entries[2].href == "c2.xhtml")
    assert(store:findPublicationByPath("/x/none.epub") == nil)
    assert(#assert(store:listPublications("1")) == 1)
    assert(table.concat(assert(store:listPublicationBookIds()), ",") == "1,2")
    -- replacePublications: a failed check changes nothing; otherwise the listed set becomes the library.
    assert(store:replacePublications({}, function() return false end) == false)
    assert(#assert(store:listPublications()) == 2)
    local rebuilt = rec("1", "a2.epub", {"/forum/1/1.html"})
    assert(store:replacePublications({rebuilt, all[1]}, function(cur) return #cur == 2 end) == true)
    local after = assert(store:listPublications())
    assert(#after == 2 and store:findPublicationByPath("/x/a.epub") == nil and store:findPublicationByPath("/x/a2.epub"))
    local repo = assert(store:repository())
    local orphans = assert(repo.db:queryOne(
        "SELECT COUNT(*) FROM publications WHERE pub_id NOT IN (SELECT pub_id FROM publication_renditions);", {}))
    assert(orphans[1] == 0, "publications without renditions are removed")
    local chapters = assert(repo.db:queryOne("SELECT COUNT(*) FROM rendition_chapters;", {}))
    assert(chapters[1] == 2, "removed renditions take their chapters with them")
    -- Chapter cache rows keep their asset list.
    assert(store:getChapterBlob("1", "/forum/1/1.html") == nil)
    assert(store:upsertChapterBlob({book_id = "1", chapter_key = "/forum/1/1.html", content_revision = "cr",
        title = "T", xhtml_path = "/x/c.xhtml", assets = {{name = "i.png", path = "/x/i.png", content_revision = "ar"}}}))
    local blob = assert(store:getChapterBlob("1", "/forum/1/1.html"))
    assert(blob.xhtml_path == "/x/c.xhtml" and blob.completeness == "complete" and blob.assets[1].name == "i.png")
    store:close()
end)()

;(function() -- 9. Rendition repeats, download steps across the worker pipe, atomic removal
    local App = require("esjzone.services.application")
    local Download = require("esjzone.services.download")
    local buffer = require("string.buffer")
    local store = App.accountStoreFor(evidence .. "/typed-jobs", "acct-j")
    local function rec(path, title)
        return {book_id = "1", revision = "rev", epub_path = path, title = "T",
            entries = {{chapter_key = "/forum/1/1.html", title = title, href = "c1.xhtml", spine_index = 1}}}
    end
    -- Registering a file again: identical is a no-op, a conflict is refused, a rebuild supersedes.
    assert(store:commitPublication(rec("/x/p.epub", "Old")))
    assert(store:commitPublication(rec("/x/p.epub", "Old")))
    local c_ok, c_err = store:commitPublication(rec("/x/p.epub", "New"))
    assert(c_ok == nil and c_err.code == "RENDITION_CONFLICT", "conflicting repeat: " .. tostring(c_err and c_err.code))
    local r_ok, r_err = store:replacePublications({rec("/x/p.epub", "New")})
    assert(r_ok == nil and r_err.code == "RENDITION_CONFLICT")
    assert(store:findPublicationByPath("/x/p.epub").entries[1].title == "Old", "a refused replace changes nothing")
    local Rendition = require("esjzone.domain.rendition")
    local old_sig = Rendition.signature(assert(store:findPublicationByPath("/x/p.epub")))
    local w_ok, w_err = store:commitPublication(rec("/x/p.epub", "New"), {supersede = "not-the-registered-row"})
    assert(w_ok == nil and w_err.code == "RENDITION_CONFLICT", "supersede needs the observed row's signature")
    assert(store:commitPublication(rec("/x/p.epub", "New"), {supersede = old_sig}))
    local p = assert(store:findPublicationByPath("/x/p.epub"))
    assert(p.entries[1].title == "New" and #assert(store:listPublications()) == 1)
    -- Replaying the earlier result (same expectation) cannot undo the newer rebuild.
    local rp_ok, rp_err = store:commitPublication(rec("/x/p.epub", "Old"), {supersede = old_sig})
    assert(rp_ok == nil and rp_err.code == "RENDITION_CONFLICT")
    assert(store:findPublicationByPath("/x/p.epub").entries[1].title == "New")
    -- An identical repeat writes nothing (the selection's active rendition stays the newest).
    assert(store:commitPublication(rec("/x/q.epub", "New")))
    local repo0 = assert(store:repository())
    local active = function()
        return assert(repo0.db:queryOne("SELECT active_rend_id FROM publications WHERE pub_id = ?;", {p.pub_id}))[1]
    end
    local newest = active()
    assert(store:commitPublication(rec("/x/p.epub", "New")) and active() == newest, "identical repeat is a no-op")
    -- Removing the active rendition while an identical one survives repairs the active pointer.
    assert(store:replacePublications({rec("/x/p.epub", "New")}))
    local after_active = active()
    local surviving = assert(repo0.db:queryOne("SELECT rend_id FROM publication_renditions WHERE epub_path = ?;", {"/x/p.epub"}))[1]
    assert(after_active == surviving, "active rendition must point at a surviving one")
    assert(store:commitPublication(rec("/x/q.epub", "New")))
    assert(p.chapter_to_href["/forum/1/1.html"] == "c1.xhtml" and p.chapter_to_spine["/forum/1/1.html"] == 1)

    -- Steps cross KOReader's worker pipe (string.buffer), then commit to and reload from SQLite:
    -- success, a retry with its attempt count, and a vanished cache re-queued before the build.
    local lost, fail_once = {}, {["/forum/2/2.html"] = true}
    local reading = {root = "unused",
        fetch = function(_, _, entry)
            if fail_once[entry.chapter_key] then
                fail_once[entry.chapter_key] = nil
                return nil, {code = "TIMEOUT", retryable = true}
            end
            lost[entry.chapter_key] = nil
            return {content_revision = "r-" .. entry.chapter_key}
        end,
        cached = function(_, _, key) if lost[key] then return nil end return {path = key} end,
        prepare = function(_, book) return {book_id = book.book_id, epub_path = "/x/b2.epub", revision = "b2", entries = {}} end,
        commit = function() return true end}
    local downloads = Download.new{store = store, reading = reading, account_key = "acct-j"}
    local entries = {}
    for i = 1, 3 do entries[i] = {chapter_key = "/forum/2/" .. i .. ".html", title = "C" .. i} end
    local job = assert(downloads:enqueue({book = {book_id = "2", title = "B"}, entries = entries}))
    local function step()
        local out = assert(downloads:step(job))
        out = buffer.decode(buffer.encode(out)) -- what the forked task hands back to the UI
        assert(downloads:commitStep(out))
        job = assert(store:getDownloadJob(out.job_id))
        return job
    end
    step(); step()
    assert(job.state == "RETRY_WAIT" and job.failed["/forum/2/2.html"] == "TIMEOUT" and job.attempts["/forum/2/2.html"] == 1)
    assert(job.completed["/forum/2/1.html"] == "r-/forum/2/1.html")
    job.retry_at = nil; job.state = "QUEUED"; assert(store:saveDownloadJob(job, {}))
    step(); step()
    assert(job.completed["/forum/2/2.html"] and job.completed["/forum/2/3.html"] and job.failed["/forum/2/2.html"] == nil)
    lost["/forum/2/1.html"] = true
    step()
    assert(job.state == "FETCH_CHAPTERS" and job.completed["/forum/2/1.html"] == nil, "a vanished chapter is re-queued")
    step(); step()
    assert(job.state == "READY" and job.publication.epub_path == "/x/b2.epub")
    assert(job.attempts["/forum/2/2.html"] == 1, "retry history survives later partial saves")

    -- A finished step whose job was removed neither returns nor registers its EPUB, even if retried.
    local done_job = assert(downloads:enqueue({book = {book_id = "3", title = "C"}, entries = {entries[1]}}))
    local finished = assert(downloads:step(done_job))
    finished = assert(downloads:step(buffer.decode(buffer.encode(finished))))
    assert(finished.state == "READY" and finished.publication)
    finished.publication = {book_id = "3", epub_path = "/x/b3.epub", revision = "b3", entries = {}}
    assert(store:retainDownloadJobs({[job.job_id] = true}))
    for _ = 1, 2 do
        local s_ok, s_err = downloads:commitStep(finished)
        assert(s_ok == nil and s_err.code == "NOT_FOUND", "a retried stale step stays refused")
    end
    assert(store:getDownloadJob(done_job.job_id) == nil and store:findPublicationByPath("/x/b3.epub") == nil)

    -- A partial save never recreates a removed job.
    assert(store:retainDownloadJobs({}))
    local gone_ok, gone_err = store:saveDownloadJob(job, {["/forum/2/1.html"] = true})
    assert(gone_ok == nil and gone_err.code == "NOT_FOUND" and store:getDownloadJob(job.job_id) == nil)

    -- Removal is atomic: a failure after the library was replaced rolls back library and jobs.
    assert(store:saveDownloadJob(job))
    local pubs_before = #assert(store:listPublications())
    assert(pubs_before >= 1)
    local repo = assert(store:repository())
    local real = repo.retainDownloadJobs
    repo.retainDownloadJobs = function() return nil, {code = "DB_WRITE_FAILED", message = "injected"} end
    local rm_ok, rm_err = store:applyLibraryRemoval({}, {}, function() return true end)
    repo.retainDownloadJobs = real
    assert(rm_ok == nil and rm_err ~= nil, "injected failure must surface")
    assert(#assert(store:listPublications()) == pubs_before and store:getDownloadJob(job.job_id) ~= nil, "removal rolled back")
    assert(store:applyLibraryRemoval({}, {}, function() return true end) == true)
    assert(#assert(store:listPublications()) == 0 and #assert(store:listDownloadJobs()) == 0)

    -- 10. Multi-revision CAS chapter_blobs_meta, tiered publications, archiving, and publicationGen()
    local gen0 = store:publicationGen()
    assert(store:upsertChapterBlob({book_id = "90", chapter_key = "/forum/90/1.html", content_revision = "rev-1",
        title = "C1", xhtml_path = "/tmp/r1.xhtml", assets = {{name = "a1.png", content_revision = "a-1"}}, updated_at = 100}))
    assert(store:upsertChapterBlob({book_id = "90", chapter_key = "/forum/90/1.html", content_revision = "rev-2",
        title = "C1", xhtml_path = "/tmp/r2.xhtml", assets = {{name = "a2.png", content_revision = "a-2"}}, updated_at = 200}))
    assert(assert(store:getChapterBlob("90", "/forum/90/1.html")).content_revision == "rev-2", "latest revision returned by default")
    assert(assert(store:getChapterBlob("90", "/forum/90/1.html", "rev-1")).xhtml_path == "/tmp/r1.xhtml", "locked old revision remains addressable")

    local vol_old = {book_id = "90", revision = "v1-old", epub_path = "/x/v1-old.epub", title = "B · V1",
        kind = "offline_volume", volume_key = "v1", pinned = true,
        entries = {{chapter_key = "/forum/90/1.html", title = "C1", href = "c1.xhtml", spine_index = 1, content_revision = "rev-1"}}}
    local vol_new = {book_id = "90", revision = "v1-new", epub_path = "/x/v1-new.epub", title = "B · V1",
        kind = "offline_volume", volume_key = "v1", pinned = true,
        entries = {{chapter_key = "/forum/90/1.html", title = "C1", href = "c1.xhtml", spine_index = 1, content_revision = "rev-2"}}}
    assert(store:commitPublication(vol_old))
    assert(store:publicationGen() > gen0, "publicationGen bumps on commit")
    local ok_upd, upd_info = store:commitPublication(vol_new, {replace_active = true, keep_archived = function() return true end})
    assert(ok_upd and #upd_info.archived_paths == 1 and upd_info.archived_paths[1] == "/x/v1-old.epub")
    assert(#assert(store:listPublications("90")) == 1 and store:listPublications("90")[1].epub_path == "/x/v1-new.epub")
    assert(store:listPublications("90")[1].kind == "offline_volume" and store:listPublications("90")[1].pinned == true)
    assert(#assert(store:listArchivedPublications("90")) == 1)
    local found_arch = assert(store:findPublicationByPath("/x/v1-old.epub"))
    assert(found_arch.archived == true, "findPublicationByPath still recognizes archived open EPUBs")
    assert(store:purgeArchivedRendition(found_arch.rend_id) == "/x/v1-old.epub")
    assert(#assert(store:listArchivedPublications("90")) == 0)

    -- applyLibraryRemoval archives protected paths while deleting unprotected ones.
    local keep_me = {book_id = "90", revision = "keep", epub_path = "/x/keep.epub", title = "Keep",
        kind = "offline_volume", volume_key = "v2", pinned = true,
        entries = {{chapter_key = "/forum/90/2.html", title = "C2", href = "c1.xhtml", spine_index = 1}}}
    assert(store:commitPublication(keep_me))
    assert(store:applyLibraryRemoval({}, {}, function() return true end, {["/x/v1-new.epub"] = true}) == true)
    assert(#assert(store:listPublications("90")) == 0)
    assert(#assert(store:listArchivedPublications("90")) == 1 and store:listArchivedPublications("90")[1].epub_path == "/x/v1-new.epub")
    assert(store:findPublicationByPath("/x/keep.epub") == nil)

    -- 11. SQLite family reconciliation (1->2->1 slices), zero-overlap volume guard, .old backup sidecar,
    -- and intermediate commitJobStep not bumping publicationGen().
    local Epub = require("esjzone.infra.epub")
    local fam_root = evidence .. "/family-sqlite"
    assert(Epub.mkdir(fam_root .. "/publications"))
    local p_s1 = fam_root .. "/publications/s1.epub"
    local p_s2 = fam_root .. "/publications/s2.epub"
    local p_one = fam_root .. "/publications/one.epub"
    for _, f in ipairs({p_s1, p_s2, p_one}) do assert(Epub.atomicWrite(f, "epub")) end
    -- Create ONLY a .old sidecar backup for p_s1 (interrupted KOReader write); no primary metadata.epub.lua!
    local sdr_dir = fam_root .. "/publications/s1.sdr"
    assert(Epub.mkdir(sdr_dir))
    assert(Epub.atomicWrite(sdr_dir .. "/metadata.epub.lua.old", "return {bookmarks = {}}"))
    local dl_check = Download.new{store = store, reading = {root = fam_root}, account_key = "acct-j"}
    assert(dl_check:_shouldPreserve(p_s1) == true, "backup-only .old sidecar must protect EPUB from deletion")
    assert(dl_check:_shouldPreserve(p_s2) == false, "EPUB without any sidecar or backup is not protected")

    -- Intermediate job step (publication == nil) must NOT bump SqlStore:publicationGen().
    local fjob = {job_id = "fj-1", book_id = "91", book = {book_id = "91", title = "Fam"}, account_key = "acct-j",
        pub_kind = "offline_book", selected_chapters = {{chapter_key = "/f/1.html", title = "1"}, {chapter_key = "/f/2.html", title = "2"}},
        completed = {}, failed = {}, state = "QUEUED"}
    assert(store:saveDownloadJob(fjob))
    local gen_mid = store:publicationGen()
    fjob.completed["/f/1.html"] = "r1"
    assert(store:commitJobStep(fjob, {["/f/1.html"] = true}, nil))
    assert(store:publicationGen() == gen_mid, "intermediate job step must not invalidate ReaderPort path cache")

    -- Commit 2 slices, then reconcile to 1 unsliced EPUB: p_s1 (.old sidecar) archived, p_s2 deleted!
    local sp1 = {book_id = "91", revision = "s1", epub_path = p_s1, title = "Fam (1/2)", kind = "offline_book",
        slice_key = "book#part-1", pinned = true, entries = {{chapter_key = "/f/1.html", title = "1", href = "c1.xhtml", spine_index = 1}}}
    local sp2 = {book_id = "91", revision = "s2", epub_path = p_s2, title = "Fam (2/2)", kind = "offline_book",
        slice_key = "book#part-2", pinned = true, entries = {{chapter_key = "/f/2.html", title = "2", href = "c1.xhtml", spine_index = 1}}}
    assert(store:commitJobStep(fjob, {}, {sp1, sp2}))
    assert(store:publicationGen() > gen_mid)
    assert(#assert(store:listPublications("91")) == 2)
    local sp_one = {book_id = "91", revision = "one", epub_path = p_one, title = "Fam", kind = "offline_book",
        pinned = true, entries = {{chapter_key = "/f/1.html", title = "1", href = "c1.xhtml", spine_index = 1},
            {chapter_key = "/f/2.html", title = "2", href = "c2.xhtml", spine_index = 2}}}
    local ok_rec, rec_info = store:commitJobStep(fjob, {}, {sp_one}, {
        reconcile_family = {
            book_id = "91", kind = "offline_book",
            keep_archived = function(path) return dl_check:_shouldPreserve(path) end,
        },
    })
    assert(ok_rec and #rec_info.archived_paths == 1 and rec_info.archived_paths[1] == p_s1)
    assert(#rec_info.deleted_paths == 1 and rec_info.deleted_paths[1] == p_s2)
    assert(#assert(store:listPublications("91")) == 1 and store:listPublications("91")[1].epub_path == p_one)
    assert(#assert(store:listArchivedPublications("91")) == 1 and store:listArchivedPublications("91")[1].epub_path == p_s1)

    -- 12. Real KOReader util.partialMD5() hash-sidecar isolation across updated EPUBs +
    -- relative-path separate-directory ("dir") + legacy <basename>.lua sidecar protection!
    local ko_util = require("util")
    local DocSettings = require("docsettings")
    local big_a = "<p>" .. string.rep("same-prefix-text-", 1300) .. "</p>" -- ~22 KiB
    local ep1 = assert(Epub.build{path = fam_root .. "/publications/hash-1.epub", book_id = "92",
        title = "HashIso", revision = "rev-ab",
        chapters = {{chapter_key = "a", title = "A", xhtml = big_a}, {chapter_key = "b", title = "B", xhtml = "<p>B</p>"}}})
    local ep2 = assert(Epub.build{path = fam_root .. "/publications/hash-2.epub", book_id = "92",
        title = "HashIso", revision = "rev-axb",
        chapters = {{chapter_key = "a", title = "A", xhtml = big_a}, {chapter_key = "x", title = "X", xhtml = "<p>X</p>"},
            {chapter_key = "b", title = "B", xhtml = "<p>B</p>"}}})
    local md5_1, md5_2 = assert(ko_util.partialMD5(ep1.epub_path)), assert(ko_util.partialMD5(ep2.epub_path))
    assert(md5_1 ~= md5_2, "distinct updated EPUBs must never share KOReader partialMD5 hash sidecars")

    -- Relative-path DocSettings "dir" location + legacy <basename>.lua inside .sdr/
    local rel_epub = "./rel-sidecar-test.epub"
    local dir_for_rel = DocSettings:getSidecarDir(rel_epub, "dir")
    assert(Epub.mkdir(dir_for_rel))
    assert(Epub.atomicWrite(dir_for_rel .. "/metadata.epub.lua", "return {bookmarks = {}}"))
    assert(dl_check:_shouldPreserve(rel_epub) == true,
        "relative-path separate-directory ('dir') metadata must be detected")
    os.remove(dir_for_rel .. "/metadata.epub.lua")
    local leg_epub = fam_root .. "/publications/legacy-name.epub"
    assert(Epub.atomicWrite(leg_epub, "epub"))
    assert(Epub.mkdir(fam_root .. "/publications/legacy-name.sdr"))
    assert(Epub.atomicWrite(fam_root .. "/publications/legacy-name.sdr/legacy-name.epub.lua", "return {p=1}"))
    assert(dl_check:_shouldPreserve(leg_epub) == true,
        "legacy <basename>.lua sidecar must protect EPUB from deletion")

    -- SQLite 3->2 offline_volume contraction reconciles disjoint trailing slice 3.
    local vp1 = {book_id = "93", revision = "v1", epub_path = fam_root .. "/publications/vc1.epub", title = "V (1/3)",
        kind = "offline_volume", volume_key = "vol:93", slice_key = "vol:93#part-1", pinned = true,
        entries = {{chapter_key = "/f/93/1.html", title = "1", href = "c1.xhtml", spine_index = 1}}}
    local vp2 = {book_id = "93", revision = "v2", epub_path = fam_root .. "/publications/vc2.epub", title = "V (2/3)",
        kind = "offline_volume", volume_key = "vol:93", slice_key = "vol:93#part-2", pinned = true,
        entries = {{chapter_key = "/f/93/2.html", title = "2", href = "c1.xhtml", spine_index = 1}}}
    local vp3 = {book_id = "93", revision = "v3", epub_path = fam_root .. "/publications/vc3.epub", title = "V (3/3)",
        kind = "offline_volume", volume_key = "vol:93", slice_key = "vol:93#part-3", pinned = true,
        entries = {{chapter_key = "/f/93/3.html", title = "3", href = "c1.xhtml", spine_index = 1}}}
    local vjob = {job_id = "vj-93", book_id = "93", book = {book_id = "93", title = "V"}, account_key = "acct-j",
        pub_kind = "offline_volume", volume_key = "vol:93", selected_chapters = {}, completed = {}, failed = {}, state = "READY"}
    assert(store:saveDownloadJob(vjob))
    assert(store:commitJobStep(vjob, {}, {vp1, vp2, vp3}))
    assert(#assert(store:listPublications("93")) == 3)
    local ok_vc, vc_info = store:commitJobStep(vjob, {}, {vp1, vp2}, {
        reconcile_family = {
            book_id = "93", kind = "offline_volume", volume_key = "vol:93",
            incoming_chapters = {["/f/93/1.html"] = true, ["/f/93/2.html"] = true},
            keep_archived = function() return false end,
        },
    })
    assert(ok_vc and #vc_info.deleted_paths == 1 and vc_info.deleted_paths[1] == vp3.epub_path)
    assert(#assert(store:listPublications("93")) == 2, "3->2 SQLite volume contraction removed disjoint slice 3")

    -- 13. Three-generation zero-overlap collision -> update regression on real SQLite:
    -- Gen 1: [A,B] in "default"; Gen 2: unrelated [X,Y] collides on "default" -> isolated onto its
    -- own family while [A,B] stays active; Gen 3: [X,Y] updates to [X,Y,Z] -> [A,B] stays untouched!
    local g_ab = {book_id = "94", revision = "ab", epub_path = fam_root .. "/publications/g-ab.epub", title = "AB",
        kind = "offline_volume", volume_key = "default", pinned = true,
        entries = {{chapter_key = "/f/94/a.html", title = "A", href = "c1.xhtml", spine_index = 1},
            {chapter_key = "/f/94/b.html", title = "B", href = "c2.xhtml", spine_index = 2}}}
    local g_xy = {book_id = "94", revision = "xy", epub_path = fam_root .. "/publications/g-xy.epub", title = "XY",
        kind = "offline_volume", volume_key = "default", pinned = true,
        entries = {{chapter_key = "/f/94/x.html", title = "X", href = "c1.xhtml", spine_index = 1},
            {chapter_key = "/f/94/y.html", title = "Y", href = "c2.xhtml", spine_index = 2}}}
    local g_job = {job_id = "gj-94", book_id = "94", book = {book_id = "94", title = "G"}, account_key = "acct-j",
        pub_kind = "offline_volume", volume_key = "default", selected_chapters = {}, completed = {}, failed = {}, state = "READY"}
    assert(store:saveDownloadJob(g_job))
    assert(store:commitJobStep(g_job, {}, {g_ab}, {
        reconcile_family = {book_id = "94", kind = "offline_volume", volume_key = "default",
            incoming_chapters = {["/f/94/a.html"] = true, ["/f/94/b.html"] = true}, keep_archived = function() return false end},
    }))
    local ok_g2, g2_info = store:commitJobStep(g_job, {}, {g_xy}, {
        reconcile_family = {book_id = "94", kind = "offline_volume", volume_key = "default",
            incoming_chapters = {["/f/94/x.html"] = true, ["/f/94/y.html"] = true}, keep_archived = function() return false end},
    })
    assert(ok_g2 and #g2_info.deleted_paths == 0 and #g2_info.archived_paths == 0)
    local after_g2 = assert(store:listPublications("94"))
    assert(#after_g2 == 2)
    local ab_row = assert(store:findPublicationByPath(g_ab.epub_path))
    local xy_row = assert(store:findPublicationByPath(g_xy.epub_path))
    assert(ab_row.is_active == true and xy_row.is_active == true and ab_row.volume_key ~= xy_row.volume_key,
        "zero-overlap collision isolates [X,Y] onto its own volume_key while keeping [A,B] active")
    assert(assert(store:getDownloadJob(g_job.job_id)).volume_key == xy_row.volume_key,
        "serialized job volume_key stays synchronized with isolated SQLite family")
    -- Gen 3: update [X,Y] -> [X,Y,Z] using xy_row.volume_key; [A,B] must stay untouched!
    local g_xyz = {book_id = "94", revision = "xyz", epub_path = fam_root .. "/publications/g-xyz.epub", title = "XYZ",
        kind = "offline_volume", volume_key = xy_row.volume_key, pinned = true,
        entries = {{chapter_key = "/f/94/x.html", title = "X", href = "c1.xhtml", spine_index = 1},
            {chapter_key = "/f/94/y.html", title = "Y", href = "c2.xhtml", spine_index = 2},
            {chapter_key = "/f/94/z.html", title = "Z", href = "c3.xhtml", spine_index = 3}}}
    local ok_g3, g3_info = store:commitJobStep(g_job, {}, {g_xyz}, {
        reconcile_family = {book_id = "94", kind = "offline_volume", volume_key = xy_row.volume_key,
            incoming_chapters = {["/f/94/x.html"] = true, ["/f/94/y.html"] = true, ["/f/94/z.html"] = true},
            keep_archived = function() return false end},
    })
    assert(ok_g3 and #g3_info.deleted_paths == 1 and g3_info.deleted_paths[1] == g_xy.epub_path,
        "Gen 3 update deletes only [X,Y], never [A,B]")
    assert(assert(store:findPublicationByPath(g_ab.epub_path)).is_active == true, "[A,B] survives Gen 3 update")

    -- 14. Resuming a failed older job cannot overwrite a newer larger volume committed meanwhile (real SQLite).
    local Reading = require("esjzone.services.reading")
    local b95 = {book_id = "95", title = "StaleResume"}
    local e95_1 = {kind = "chapter", chapter_key = "/f/95/1.html", title = "C1"}
    local e95_2 = {kind = "chapter", chapter_key = "/f/95/2.html", title = "C2"}
    local fail_first = true
    local r95 = Reading.new{root = fam_root, store = store, client = {chapter = function(_, entry)
        if fail_first then fail_first = false; return nil, {code = "EMPTY_CHAPTER", message = "fail", retryable = false} end
        return {xhtml = "<p>" .. entry.title .. "</p>", asset_refs = {}, completeness = "complete"}
    end}}
    local d95 = Download.new{store = store, reading = r95, account_key = "acct-j",
        limits = {max_chapters = 1, max_xhtml_bytes = 1024 * 1024, max_asset_bytes = 1024 * 1024}}
    local old_j = assert(d95:enqueue({book = b95, entries = {e95_1}},
        {pub_kind = "offline_volume", volume_key = "vol:95", volume_title = "V1", pinned = true}))
    old_j = assert(d95:step(old_j)); assert(d95:commitStep(old_j))
    assert(old_j.state == "FAILED")
    local new_j = assert(d95:enqueue({book = b95, entries = {e95_1, e95_2}},
        {pub_kind = "offline_volume", volume_key = "vol:95", volume_title = "V1", pinned = true}))
    while new_j.state ~= "READY" do new_j = assert(d95:step(new_j)); assert(d95:commitStep(new_j)) end
    assert(#assert(store:listPublications("95")) == 2)
    local p95_2 = new_j.publications[2].epub_path
    -- Now resume the stale old FAILED job: preflight rejects it as FAILED / LIBRARY_CHANGED,
    -- leaves no orphan EPUB, and does not block subsequent downloads with BOOK_BUSY!
    local rs_ok, rs_err = d95:resume(old_j)
    assert(rs_ok == nil and rs_err and rs_err.code == "LIBRARY_CHANGED", "resume rejects a stale family")
    old_j = assert(store:getDownloadJob(old_j.job_id))
    assert(old_j.state == "FAILED" and old_j.last_error == "LIBRARY_CHANGED",
        "stale resumed job preflight fails cleanly: " .. tostring(old_j.state) .. "/" .. tostring(old_j.last_error))
    assert(d95:commitStep(old_j))
    local reloaded_stale = assert(store:getDownloadJob(old_j.job_id))
    assert(reloaded_stale.state == "FAILED" and reloaded_stale.last_error == "LIBRARY_CHANGED")
    assert(#assert(store:listPublications("95")) == 2 and Epub.exists(p95_2),
        "newer 2-slice volume remains intact after stale job rejection")
    -- Also verify transactional LIBRARY_CHANGED path (concurrent change after step() built an EPUB):
    local race_j = assert(d95:enqueue({book = b95, entries = {e95_1}},
        {pub_kind = "offline_volume", volume_key = "vol:95", volume_title = "V1", pinned = true}))
    assert(race_j.state == "QUEUED" and race_j.job_id ~= old_j.job_id,
        "stale FAILED job neither triggers BOOK_BUSY nor hijacks deduplication")
    race_j = assert(d95:step(race_j)); assert(d95:commitStep(race_j))
    race_j = assert(d95:step(race_j))
    assert(race_j.state == "READY")
    local rejected_epub = race_j.publication.epub_path
    -- Capture newly built path (e95_1 was built fresh for this single-chapter offline_volume or reused;
    -- if newly built, commitStep must unlink it on LIBRARY_CHANGED).
    local was_newly_built = race_j._created_files and #race_j._created_files > 0
    -- Simulate family changing between step() and commitStep() by mutating expected_family_rend_ids:
    race_j.expected_family_rend_ids = {"rend:stale-other"}
    local race_ok, race_err = d95:commitStep(race_j)
    assert(race_ok == nil and race_err and race_err.code == "LIBRARY_CHANGED")
    assert(was_newly_built, "fixture must build a new EPUB before rejection")
    assert(not Epub.exists(rejected_epub), "newly built rejected EPUB must be unlinked")
    local reloaded_race = assert(store:getDownloadJob(race_j.job_id))
    assert(reloaded_race.state == "FAILED" and reloaded_race.last_error == "LIBRARY_CHANGED",
        "transactional LIBRARY_CHANGED persists terminal FAILED state")
    assert(#assert(store:listPublications("95")) == 2 and Epub.exists(p95_2))

    -- 15. Resumed stale contraction after refresh that reused identical rend_ids (real SQLite):
    -- 2-ch book active -> catalog shrinks to 1-ch & fails -> catalog returns to 2-ch (same rend_ids!)
    -- -> resuming old 1-ch job is rejected with CATALOG_STALE; chapter 2 stays active!
    local Util = require("esjzone.domain.util")
    local b96_v2 = {book_id = "96", title = "CatBounce", catalog_revision = "rev-2ch"}
    local b96_v1 = {book_id = "96", title = "CatBounce", catalog_revision = "rev-1ch"}
    local e96_1 = {kind = "chapter", chapter_key = "/f/96/1.html", title = "B1"}
    local e96_2 = {kind = "chapter", chapter_key = "/f/96/2.html", title = "B2"}
    local fail_96 = false
    local r96 = Reading.new{root = fam_root, store = store, client = {chapter = function(_, entry)
        if fail_96 then return nil, {code = "EMPTY_CHAPTER", message = "fail", retryable = false} end
        return {xhtml = "<p>" .. entry.title .. "</p>", asset_refs = {}, completeness = "complete"}
    end}}
    local d96 = Download.new{store = store, reading = r96, account_key = "acct-j",
        limits = {max_chapters = 1, max_xhtml_bytes = 1024 * 1024, max_asset_bytes = 1024 * 1024}}
    assert(store:putCacheEntry("cache/detail/" .. Util.digest("96"), "detail", b96_v2, os.time()))
    local j96_init = assert(d96:enqueue({book = b96_v2, entries = {e96_1, e96_2}, catalog_revision = "rev-2ch"},
        {pub_kind = "offline_book", pinned = true}))
    while j96_init.state ~= "READY" do j96_init = assert(d96:step(j96_init)); assert(d96:commitStep(j96_init)) end
    local rids_before = assert(store:listActiveFamilyRendIds("96", "offline_book"))
    assert(#rids_before == 2)
    -- Catalog contracts temporarily to 1-ch; update job fails with original rend_ids snapshotted.
    assert(store:putCacheEntry("cache/detail/" .. Util.digest("96"), "detail", b96_v1, os.time()))
    fail_96 = true
    local j96_stale = assert(d96:enqueue({book = b96_v1, entries = {e96_1}, catalog_revision = "rev-1ch"},
        {pub_kind = "offline_book", pinned = true, refresh = true}))
    j96_stale = assert(d96:step(j96_stale)); assert(d96:commitStep(j96_stale))
    assert(j96_stale.state == "FAILED")
    -- Catalog returns to 2-ch and refresh succeeds reusing the exact same rend_ids!
    fail_96 = false
    assert(store:putCacheEntry("cache/detail/" .. Util.digest("96"), "detail", b96_v2, os.time()))
    local j96_back = assert(d96:enqueue({book = b96_v2, entries = {e96_1, e96_2}, catalog_revision = "rev-2ch"},
        {pub_kind = "offline_book", pinned = true, refresh = true}))
    while j96_back.state ~= "READY" do j96_back = assert(d96:step(j96_back)); assert(d96:commitStep(j96_back)) end
    local rids_after = assert(store:listActiveFamilyRendIds("96", "offline_book"))
    assert(#rids_after == 2 and rids_after[1] == rids_before[1] and rids_after[2] == rids_before[2])
    -- Resuming old 1-ch failed job must be rejected with CATALOG_STALE!
    local res_ok, res_err = d96:resume(j96_stale)
    assert(res_ok == nil and res_err and res_err.code == "CATALOG_STALE",
        "resuming stale contracted job must fail with CATALOG_STALE")
    assert(#assert(store:listPublications("96")) == 2 and r96:resolveChapter(b96_v2, e96_2.chapter_key) ~= nil,
        "chapter 2 survives stale contraction resume")
    local reloaded_96 = assert(store:getDownloadJob(j96_stale.job_id))
    assert(reloaded_96.state == "FAILED" and reloaded_96.last_error == "CATALOG_STALE",
        "catalog-stale resume persists terminal FAILED/CATALOG_STALE")

    -- 16. Same catalog, same rendition IDs, newer completion: [A1,B1] active -> update fetches A2 and
    -- fails on B -> fresh update with A1 reuses the identical EPUB -> resuming the reloaded A2 job
    -- is rejected by the durable family generation; the A1 EPUB stays active.
    local b97 = {book_id = "97", title = "GenGuard"}
    local e97_a = {kind = "chapter", chapter_key = "/f/97/a.html", title = "GA"}
    local e97_b = {kind = "chapter", chapter_key = "/f/97/b.html", title = "GB"}
    local a_body, fail_b = "A-one", false
    local r97 = Reading.new{root = fam_root, store = store, client = {chapter = function(_, entry)
        if entry.chapter_key == e97_b.chapter_key and fail_b then
            return nil, {code = "EMPTY_CHAPTER", message = "fail", retryable = false}
        end
        local body = entry.chapter_key == e97_a.chapter_key and a_body or "B-one"
        return {xhtml = "<p>" .. body .. "</p>", asset_refs = {}, completeness = "complete"}
    end}}
    local d97 = Download.new{store = store, reading = r97, account_key = "acct-j",
        limits = {max_chapters = 10, max_xhtml_bytes = 1024 * 1024, max_asset_bytes = 1024 * 1024}}
    local function run97(j)
        local guard = 0
        while j.state ~= "READY" and j.state ~= "FAILED" do
            j = assert(d97:step(j)); assert(d97:commitStep(j))
            guard = guard + 1; assert(guard < 20)
        end
        return j
    end
    local j97 = run97(assert(d97:enqueue({book = b97, entries = {e97_a, e97_b}}, {pub_kind = "offline_book", pinned = true})))
    assert(j97.state == "READY")
    local good_path = j97.publication.epub_path
    local rids97 = assert(store:listActiveFamilyRendIds("97", "offline_book"))
    a_body, fail_b = "A-two", true
    local j97_stale = run97(assert(d97:enqueue({book = b97, entries = {e97_a, e97_b}},
        {pub_kind = "offline_book", pinned = true, refresh = true})))
    assert(j97_stale.state == "FAILED" and j97_stale.completed[e97_a.chapter_key], "A2 fetched, B failed")
    a_body, fail_b = "A-one", false
    local j97_new = run97(assert(d97:enqueue({book = b97, entries = {e97_a, e97_b}},
        {pub_kind = "offline_book", pinned = true, refresh = true})))
    assert(j97_new.state == "READY" and j97_new.publication.epub_path == good_path, "refresh reused the identical EPUB")
    local rids97_after = assert(store:listActiveFamilyRendIds("97", "offline_book"))
    assert(#rids97_after == #rids97 and rids97_after[1] == rids97[1], "rendition IDs unchanged")
    local stale97 = assert(store:getDownloadJob(j97_stale.job_id))
    local g_ok, g_err = d97:resume(stale97)
    assert(g_ok == nil and g_err and g_err.code == "LIBRARY_CHANGED",
        "resuming an older job after a newer identical-rendition completion must fail: " .. tostring(g_err and g_err.code))
    assert(assert(store:getDownloadJob(j97_stale.job_id)).state == "FAILED")
    local active97 = assert(store:listPublications("97"))
    assert(#active97 == 1 and active97[1].epub_path == good_path and Epub.exists(good_path),
        "newer A1 EPUB stays active")
    store:close()
end)()

print("PASS sqlite-storage: identity/schema refused pre-journal, one-shot + copy-on-read BLOBs, bind safety, fork-close guard, non-cascading upserts, immutable renditions, narrow job updates, on-disk account owner, ZSTD BB8 covers + pinned LRU, damaged page detected, SqlStore fork-safe reads/writes, secrets kept in files, prefix keys, TRUNCATE+WAL contention -> retryable STORAGE_BUSY, killed writer rolled back, factories follow canUseWAL, concurrent first init (identity rechecked), retired stores stay closed, typed progress/sync atomicity and error translation, publications and chapter cache, rendition repeats/supersede, download steps through the worker pipe, partial saves never recreate jobs (retried, finished), supersede only the observed row, identical repeat writes nothing, atomic removal")
