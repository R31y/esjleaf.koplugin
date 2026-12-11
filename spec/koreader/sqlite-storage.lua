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

    -- Job items survive a state-only update, and so do book metadata and the result rendition.
    assert(adb:upsertDownloadJob({job_id = "j1", book_id = "10", dedup_id = "d1", state = "QUEUED",
        book = {book_id = "10", title = "書十"}, refresh = true, refresh_gen = 4, result_rend_id = "r1"},
        {{ordinal = 1, chapter_key = "/forum/10/1.html", title = "Ch1", state = "PENDING"}}))
    assert(adb:updateJobState("j1", {state = "PAUSED", last_error = "TIMEOUT"}))
    local j1 = assert(adb:listDownloadJobs())[1]
    assert(j1.state == "PAUSED" and j1.last_error == "TIMEOUT" and #j1.items == 1)
    assert(j1.book.title == "書十" and j1.result_rend_id == "r1" and j1.refresh == true and j1.refresh_gen == 4)
    local miss_ok, miss_err = adb:updateJobState("no-such-job", {state = "PAUSED"})
    assert(miss_ok == nil and miss_err.code == "NOT_FOUND")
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

print("PASS sqlite-storage: identity/schema refused pre-journal, one-shot + copy-on-read BLOBs, bind safety, fork-close guard, non-cascading upserts, immutable renditions, narrow job updates, on-disk account owner, ZSTD BB8 covers + pinned LRU, damaged page detected")
