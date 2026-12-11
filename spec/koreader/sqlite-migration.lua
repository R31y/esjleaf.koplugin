-- Native KOReader Stage 3 verification:
--  1. Single-writer SQLite3 (WAL/TRUNCATE, foreign DB rejection, schema downgrade refusal,
--     nested savepoints, one-shot BLOB safety, copy-on-read BLOB bytes, extractor error preservation).
--  2. AccountDB non-cascading ON CONFLICT upserts (2 renditions under 1 pub; state-only job update).
--  3. GlobalDB ZSTD BB8 cover blob zero-copy round-trip & authoritative byte-count LRU eviction.
--  4. Full 6-step lossless v1->v2 migration with real v1 Reading:fetch output (`ch.path`),
--     `hashdocsettings` sidecar backup + actual backup byte restoration, real `fetched_at` & account `search`
--     cache, job `attempts`/`RETRY_WAIT`, external job EPUBs, interrupted migration + v1 deletion retry
--     (zero stale rows!), cross-account outbox rejection, and fail-closed schema/missing-EPUB guards.
-- luacheck: globals G_defaults G_reader_settings
require("setupkoenv")
local root = assert(os.getenv("ESJ_SOURCE_DIR"))
local evidence = assert(os.getenv("ESJ_EVIDENCE_DIR"))
package.path = root .. "/?.lua;" .. package.path

G_defaults = require("luadefaults"):open()
G_reader_settings = require("luasettings"):open(evidence .. "/settings.reader.lua")
local Device = require("device")
require("document/canvascontext"):init(Device)
local util = require("util")

local Blitbuffer = require("ffi/blitbuffer")
local Db = require("esjzone.infra.db")
local GlobalDB = require("esjzone.infra.global_db")
local AccountDB = require("esjzone.infra.account_db")
local ZstdBB = require("esjzone.infra.zstd_bb")
local Store = require("esjzone.infra.store")
local Codec = require("esjzone.infra.codec")
local Epub = require("esjzone.infra.epub")
local Hash = require("esjzone.infra.hash")
local Reading = require("esjzone.services.reading")
local Migrator = require("esjzone.services.migrator")

local function write_file(path, data)
    local parent = path:match("^(.*)/[^/]+$")
    if parent then assert(Epub.mkdir(parent)) end
    local f = assert(io.open(path, "wb"))
    assert(f:write(data))
    assert(f:close())
end

local function read_file(path)
    local f = assert(io.open(path, "rb"))
    local s = f:read("*a"); f:close()
    return s
end

-- 1. Db: WAL/TRUNCATE, foreign non-empty DB refusal, downgrade refusal, one-shot BLOB & extractor errors.
assert(Db.available(), "expected lua-ljsqlite3 in KOReader runtime")
local foreign_path = evidence .. "/foreign.sqlite3"
local fdb = assert(Db.open(foreign_path, {journal_mode = "truncate"}))
assert(fdb:execRaw("CREATE TABLE unrelated(x TEXT); INSERT INTO unrelated VALUES ('keep');"))
fdb:close()
-- Opening a non-empty foreign DB with GlobalDB MUST fail cleanly (never stamp our app_id!).
local f_res, f_err = GlobalDB.open(foreign_path)
assert(f_res == nil and f_err.code == "DB_CORRUPT", "foreign non-empty DB must be rejected")

local db_test_path = evidence .. "/test-journal.sqlite3"
local db1 = assert(Db.open(db_test_path, {journal_mode = "wal", application_id = 0x12345678, expected_version = 2}))
assert(db1.journal_mode == "wal" or db1.journal_mode == "truncate")
assert(db1:execRaw("CREATE TABLE t(k TEXT PRIMARY KEY, v INTEGER, b BLOB);"))
db1:setSchemaMeta(0x12345678, 2)
local ok_tx = db1:transaction(function(d)
    local b1 = assert(Db.makeBlob("raw-blob-bytes"))
    assert(d:run("INSERT INTO t VALUES (?, ?, ?);", "outer", 1, b1))
    -- Reusing a consumed one-shot BLOB MUST fail cleanly (zero double-free!).
    local reuse_ok, reuse_err = d:run("INSERT INTO t VALUES (?, ?, ?);", "dup", 2, b1)
    assert(reuse_ok == nil and reuse_err.code == "BLOB_CONSUMED")
    local sp_ok = d:transaction(function(d2)
        assert(d2:run("INSERT INTO t VALUES (?, ?, ?);", "inner", 2, nil))
        return nil, {code = "ABORT_INNER", message = "rollback savepoint"}
    end)
    assert(sp_ok == nil)
    return true
end)
assert(ok_tx == true)
-- Default extractor MUST copy BLOB bytes to Lua string (no dangling SQLite pointer after reset!).
local r_outer = assert(db1:queryOne("SELECT v, b FROM t WHERE k = ?;", {"outer"}))
assert(r_outer[1] == 1 and type(r_outer[2]) == "string" and r_outer[2] == "raw-blob-bytes")
assert(db1:queryOne("SELECT v FROM t WHERE k = ?;", {"inner"}) == nil)
-- Extractor error MUST be preserved instead of turning into cache miss (nil, nil)!
local ext_val, ext_err = db1:queryOne("SELECT b FROM t WHERE k = ?;", {"outer"}, function()
    return nil, {code = "ZSTD_CORRUPT", message = "bad frame"}
end)
assert(ext_val == nil and ext_err and ext_err.code == "ZSTD_CORRUPT")
-- A borrowed result cell ({ptr,len}) handed back to a bind MUST be rejected before lua-ljsqlite3
-- can free() SQLite-owned memory.
local borrowed = db1:queryOne("SELECT b FROM t WHERE k = ?;", {"outer"}, function(row) return row[1] end)
assert(type(borrowed) == "table")
local bb_ok, bb_err = db1:run("INSERT INTO t VALUES (?, ?, ?);", "borrowed", 3, borrowed)
assert(bb_ok == nil and bb_err.code == "INVALID_BIND")
local bool_ok, bool_err = db1:run("INSERT INTO t VALUES (?, ?, ?);", "bool", true, nil)
assert(bool_ok == nil and bool_err.code == "INVALID_BIND")
-- Zero-length BLOB round-trips as "" (distinct from SQL NULL).
assert(db1:run("INSERT INTO t VALUES (?, ?, ?);", "empty-blob", 7, assert(Db.makeBlob(""))))
assert(db1:run("INSERT INTO t VALUES (?, ?, ?);", "null-blob", 8, nil))
assert(assert(db1:queryOne("SELECT b FROM t WHERE k = ?;", {"empty-blob"}))[1] == "", "empty BLOB must read back as an empty string")
assert(assert(db1:queryOne("SELECT b FROM t WHERE k = ?;", {"null-blob"}))[1] == nil, "SQL NULL must stay nil")
local qb_val, qb_err = db1:queryOne("SELECT ?;", {borrowed})
assert(qb_val == nil and qb_err.code == "INVALID_BIND", "query binds must report INVALID_BIND too")

-- Fork-close guard: a non-owner close must NOT let __gc finalize inherited statements.
local guard_stmt = db1:stmt("SELECT 1;")
local probe = setmetatable({guard_stmt}, {__mode = "v"})
guard_stmt = nil -- luacheck: ignore
local real_owner = db1._owner_pid
db1._owner_pid = real_owner + 100000
db1:close()
collectgarbage("collect"); collectgarbage("collect")
assert(probe[1] ~= nil and probe[1]._closed == false, "inherited statement must stay unfinalized after child close + GC")
local inherited = Db._inherited[#Db._inherited]
assert(tonumber(inherited.conn:rowexec("SELECT 1;")) == 1, "inherited connection must stay open in the child")
-- Test cleanup only (we are really still the owner process): release the pinned handle.
inherited.conn:close()
Db._inherited[#Db._inherited] = nil

-- An older-but-same-app DB must be rejected BEFORE its journal mode is changed.
local old_path = evidence .. "/old-version.sqlite3"
local odb = assert(Db.open(old_path, {journal_mode = "truncate"}))
assert(odb:execRaw("CREATE TABLE legacy(x TEXT);"))
odb:setSchemaMeta(0x45534A47, 1)
odb:close()
local old_res, old_err = GlobalDB.open(old_path, {journal_mode = "wal"})
assert(old_res == nil and old_err.code == "SCHEMA_UNSUPPORTED")
local odb_ro = assert(Db.open(old_path, {mode = "ro"}))
assert(odb_ro.journal_mode ~= "wal", "rejected DB journal mode must be unchanged, got " .. tostring(odb_ro.journal_mode))
odb_ro:close()
-- An OBJECTLESS database carrying a foreign application_id is rejected before journal selection too.
local fid_path = evidence .. "/foreign-appid.sqlite3"
local fid = assert(Db.open(fid_path, {journal_mode = "truncate"}))
assert(fid:execRaw("PRAGMA application_id = 286331153;"))
fid:close()
local fid_res, fid_err = GlobalDB.open(fid_path, {journal_mode = "wal"})
assert(fid_res == nil and fid_err.code == "DB_CORRUPT")
local fid_ro = assert(Db.open(fid_path, {mode = "ro"}))
assert(fid_ro.journal_mode ~= "wal")
fid_ro:close()

local db2 = assert(Db.open(db_test_path, {journal_mode = "truncate", application_id = 0x12345678, expected_version = 2}))
assert(db2.journal_mode == "truncate")
db2:setSchemaMeta(0x12345678, 99)
db2:close()
local db_down, down_err = Db.open(db_test_path, {application_id = 0x12345678, expected_version = 2})
assert(db_down == nil and down_err.code == "SCHEMA_UNSUPPORTED")

-- 2. AccountDB non-cascading ON CONFLICT updates:
--    (a) adding rendition 2 under same pub_id MUST preserve rendition 1 & its chapters!
--    (b) updating job state with items == nil MUST preserve existing download_job_items!
local adb_up = assert(AccountDB.open(evidence .. "/acct-upsert.sqlite3", {account_key = "acct-u"}))
assert(adb_up:upsertPublication(
    {pub_id = "p1", book_id = "10", kind = "offline_volume", pinned = true},
    {rend_id = "r1", revision = "rev1", epub_path = "/tmp/r1.epub", title = "V1"},
    {{chapter_key = "/forum/10/1.html", title = "Ch1"}}
))
assert(adb_up:upsertPublication(
    {pub_id = "p1", book_id = "10", kind = "offline_volume", pinned = true},
    {rend_id = "r2", revision = "rev2", epub_path = "/tmp/r2.epub", title = "V1 r2"},
    {{chapter_key = "/forum/10/1.html", title = "Ch1"}, {chapter_key = "/forum/10/2.html", title = "Ch2"}}
))
local r1_after = assert(adb_up:findRenditionByPath("/tmp/r1.epub"), "updating pub_id MUST NOT cascade-delete sibling rendition r1!")
local r2_after = assert(adb_up:findRenditionByPath("/tmp/r2.epub"))
assert(#r1_after.entries == 1 and #r2_after.entries == 2)
-- Immutable renditions: identical repeat is idempotent; conflicting owner or spine is rejected.
assert(adb_up:upsertPublication(
    {pub_id = "p1", book_id = "10", kind = "offline_volume", pinned = true},
    {rend_id = "r1", revision = "rev1", epub_path = "/tmp/r1.epub", title = "V1"},
    {{chapter_key = "/forum/10/1.html", title = "Ch1"}}
))
local rc_ok, rc_err = adb_up:upsertPublication(
    {pub_id = "p2", book_id = "10", kind = "offline_volume"},
    {rend_id = "r1", revision = "rev1", epub_path = "/tmp/r1.epub", title = "V1"}, nil)
assert(rc_ok == nil and rc_err.code == "RENDITION_CONFLICT", "rend_id must not be reassigned to another publication")
local rs_ok, rs_err = adb_up:upsertPublication(
    {pub_id = "p1", book_id = "10", kind = "offline_volume", pinned = true},
    {rend_id = "r1", revision = "rev1", epub_path = "/tmp/r1.epub", title = "V1"},
    {{chapter_key = "/forum/10/9.html", title = "Other"}})
assert(rs_ok == nil and rs_err.code == "RENDITION_CONFLICT", "immutable spine must not be replaced")
local rh_ok, rh_err = adb_up:upsertPublication(
    {pub_id = "p1", book_id = "10", kind = "offline_volume", pinned = true},
    {rend_id = "r1", revision = "rev1", epub_path = "/tmp/r1.epub", title = "V1"},
    {{chapter_key = "/forum/10/1.html", title = "Ch1", href = "text/changed.xhtml"}})
assert(rh_ok == nil and rh_err.code == "RENDITION_CONFLICT", "same chapter keys but different href is still a conflict")
local rb_ok, rb_err = adb_up:upsertPublication(
    {pub_id = "p1", book_id = "99", kind = "offline_volume", pinned = true},
    {rend_id = "r1", revision = "rev1", epub_path = "/tmp/r1.epub", title = "V1"}, nil)
assert(rb_ok == nil and (rb_err.code == "PUBLICATION_CONFLICT" or rb_err.code == "RENDITION_CONFLICT"),
    "rendition book ownership must not change")
-- The parent publication cannot move to another book even via a NEW sibling rendition.
local pb_ok, pb_err = adb_up:upsertPublication(
    {pub_id = "p1", book_id = "77", kind = "offline_volume"},
    {rend_id = "r9", revision = "rev9", epub_path = "/tmp/r9.epub", title = "V9"}, {})
assert(pb_ok == nil and pb_err.code == "PUBLICATION_CONFLICT")
assert(#assert(adb_up:findRenditionByPath("/tmp/r1.epub")).entries == 1)

assert(adb_up:upsertDownloadJob(
    {job_id = "j1", book_id = "10", dedup_id = "d1", state = "QUEUED", book = {book_id = "10", title = "書十"},
     refresh = true, refresh_gen = 4, result_rend_id = "r1"},
    {{ordinal = 1, chapter_key = "/forum/10/1.html", title = "Ch1", state = "PENDING"}}
))
assert(adb_up:updateJobState("j1", {state = "PAUSED", last_error = "TIMEOUT"}))
local jobs_after = assert(adb_up:listDownloadJobs())
local j1 = jobs_after[1]
assert(#jobs_after == 1 and j1.state == "PAUSED" and j1.last_error == "TIMEOUT" and #j1.items == 1,
    "state-only job update MUST NOT cascade-delete download_job_items!")
assert(j1.book.title == "書十" and j1.result_rend_id == "r1" and j1.refresh == true and j1.refresh_gen == 4,
    "state-only job update MUST preserve book metadata, refresh settings and result rendition")
local miss_ok, miss_err = adb_up:updateJobState("no-such-job", {state = "PAUSED"})
assert(miss_ok == nil and miss_err.code == "NOT_FOUND")
adb_up:close()

-- 3. GlobalDB ZSTD BB8 cover blob zero-copy round-trip & authoritative zstd_bytes LRU eviction.
local gdb = assert(GlobalDB.open(evidence .. "/global-test.sqlite3"))
local c1 = Blitbuffer.new(80, 120, Blitbuffer.TYPE_BB8)
c1:fill(Blitbuffer.COLOR_WHITE)
c1:paintRect(10, 10, 30, 40, Blitbuffer.COLOR_BLACK)
local packed1 = assert(ZstdBB.compress(c1))
local blob1 = assert(Db.makeOwnedBlob(packed1.ptr, packed1.len))
-- Intentionally pass understated meta.zstd_bytes=1: GlobalDB MUST record actual bound length!
assert(gdb:putCoverBlob({
    cover_key = "cov-1", variant = "grid", w = packed1.w, h = packed1.h,
    bb_type = packed1.bb_type, stride = packed1.stride,
    decoded_bytes = packed1.decoded_bytes, zstd_bytes = 1, last_used_at = 100,
}, blob1))
local m1 = assert(gdb:getCoverBlob("cov-1", "grid"))
assert(m1.zstd_bytes == packed1.len and #m1.bytes == packed1.len)
local restored1 = assert(gdb:getCoverBlob("cov-1", "grid", function(meta, ptr, len)
    return ZstdBB.decompress(meta, ptr, len)
end))
assert(restored1:getPixel(0, 0):getColor8().a == 0xFF and restored1:getPixel(15, 15):getColor8().a == 0x00)
restored1:free()

local packed2 = assert(ZstdBB.compressToString(c1))
assert(gdb:putCoverBlob({
    cover_key = "cov-2", variant = "grid", w = packed2.w, h = packed2.h,
    bb_type = packed2.bb_type, stride = packed2.stride,
    decoded_bytes = packed2.decoded_bytes, zstd_bytes = #packed2.bytes, last_used_at = 200,
}, packed2.bytes))
c1:free()
local evicted = assert(gdb:evictCoversToBudget(10, {["cov-1"] = true}))
assert(evicted == 1 and gdb:getCoverBlob("cov-1", "grid") ~= nil and gdb:getCoverBlob("cov-2", "grid") == nil)
assert(gdb:integrityCheck())
gdb:close()

-- 4. Full 6-step lossless v1 -> v2 migration using REAL v1 Reading:fetch output, hashdocsettings
--    sidecar backup + restore verification, real fetched_at & account search cache, retryable job
--    attempts, external job EPUBs, and interrupted-retry-after-v1-deletion!
local mig_root = evidence .. "/mig-esj"
local ko_data = evidence .. "/mig-ko-data"
local ext_dir = evidence .. "/mig-external"
assert(Epub.mkdir(mig_root))
assert(Epub.mkdir(ko_data))
assert(Epub.mkdir(ext_dir))

local rstore = Store.new{root = mig_root, sync = false}
assert(rstore:put("ui/preferences", {covers = true, preload = 2}))
assert(rstore:put("ui/seen-updates", {["100"] = "ch-99"}))
assert(rstore:put("cache/cover-urls", {["100"] = "https://cdn.example.com/100.jpg"}))
assert(rstore:put("search/recent", {"異世界", "輕小說"}))
assert(rstore:put("cache/home/abcd", {fetched_at = 1700000123, value = {sections = {{title = "最新"}}}}))
write_file(mig_root .. "/sessions/current.json", '{"schema_version":1,"value":{"account":{"account_key":"acct-one"}}}')
write_file(mig_root .. "/credentials/current.json", '{"schema_version":1,"value":{"email":"u@example.com"}}')

local a1_root = mig_root .. "/accounts/acct-one"
local a1 = Store.new{root = a1_root, sync = false}
local epub1_path = a1_root .. "/publications/esj-100-multi.epub"
local epub_ext_path = ext_dir .. "/external-101.epub"
local epub_job_ext_path = ext_dir .. "/job-only-102.epub"
local epub_orphan_path = a1_root .. "/publications/esj-100.recovered-1.epub"
write_file(epub1_path, string.rep("EPUB1-BINARY-BYTES-UNCHANGED", 6000)) -- ~168 KiB (> 2 stream chunks)
write_file(epub_ext_path, "EXT-EPUB-BINARY-BYTES-UNCHANGED")
write_file(epub_job_ext_path, "JOB-ONLY-EXT-EPUB-BYTES")
write_file(epub_orphan_path, "ORPHAN-RECOVERED-EPUB-BYTES")
local epub1_hash = Hash.sha256(read_file(epub1_path))
local epub_ext_hash = Hash.sha256("EXT-EPUB-BINARY-BYTES-UNCHANGED")
local epub_job_ext_hash = Hash.sha256("JOB-ONLY-EXT-EPUB-BYTES")

-- Real KOReader hashdocsettings sidecar (computed with KOReader's own util.partialMD5!) + sibling + docsettings!
local hsh1 = assert(util.partialMD5(epub1_path))
local sdr_hash_meta = string.format("%s/hashdocsettings/%s/%s.sdr/metadata.epub.lua", ko_data, hsh1:sub(1, 2), hsh1)
local sdr1_meta = a1_root .. "/publications/esj-100-multi.sdr/metadata.epub.lua"
local sdr_docset = ko_data .. "/docsettings/" .. epub1_path:gsub("%.epub$", ""):gsub("^/", "") .. ".sdr/metadata.epub.lua"
write_file(sdr_hash_meta, "-- HASH-ONLY USER HIGHLIGHTS & BOOKMARKS")
-- Legacy history-only annotations in the EXPLICIT profile, named exactly like DocSettings:getHistoryPath().
local hist_name = "[" .. (epub1_path:gsub("(.*/)([^/]+)", "%1] %2"):gsub("/", "#")) .. ".lua"
local hist_primary = ko_data .. "/history/" .. hist_name
write_file(hist_primary, "-- LEGACY HISTORY ANNOTATIONS")
write_file(hist_primary .. ".old", "-- LEGACY HISTORY ANNOTATIONS OLD")
write_file(sdr1_meta, "-- user highlights for epub1")
write_file(sdr_docset, "-- docsettings highlight")

-- Use REAL v1 Reading:fetch writer so chapter JSON has the real v1 `path` field!
local real_reading = Reading.new{
    store = a1,
    root = a1_root,
    client = {
        chapter = function(_, entry)
            return {chapter_key = entry.chapter_key, title = entry.title, xhtml = "<div><p>真實v1章節</p></div>", asset_refs = {}, completeness = "complete"}
        end,
    },
}
local fetched_ch = assert(real_reading:fetch(
    {book_id = "100", title = "書名一百"},
    {chapter_key = "/forum/100/1.html", source_url = "https://www.esjzone.cc/forum/100/1.html", title = "第1話", kind = "chapter"}
))
assert(fetched_ch.path and not fetched_ch.xhtml_path, "real v1 Reading:fetch writes `path`")

assert(a1:put("publications/index", {
    {
        book_id = "100", title = "書名一百", book_title = "書名一百", author = "作者A",
        revision = "rev-100", epub_path = epub1_path,
        entries = {
            {chapter_key = "/forum/100/1.html", title = "第1話", content_revision = fetched_ch.content_revision, source_url = "https://www.esjzone.cc/forum/100/1.html"},
            {chapter_key = "/forum/100/2.html", title = "第2話", content_revision = "c2", source_url = "https://www.esjzone.cc/forum/100/2.html"},
        },
    },
    {
        book_id = "101", title = "外置書101", book_title = "外置書101",
        revision = "rev-101", epub_path = epub_ext_path,
        entries = {{chapter_key = "/forum/101/1.html", title = "第1話", content_revision = "c101"}},
    },
}))
assert(a1:put("jobs/index", {
    {
        job_id = "job-100", account_key = "acct-one", book_id = "100", book = {book_id = "100", title = "書名一百"},
        state = "RETRY_WAIT", dedup_id = "dedup-100", catalog_revision = "cat-1", retry_at = 1700009999,
        selected_chapters = {
            {chapter_key = "/forum/100/1.html", title = "第1話"},
            {chapter_key = "/forum/100/2.html", title = "第2話"},
        },
        completed = {["/forum/100/1.html"] = fetched_ch.content_revision},
        failed = {["/forum/100/2.html"] = "TIMEOUT"},
        attempts = {["/forum/100/2.html"] = 3},
        publication = {epub_path = epub1_path},
    },
    {
        job_id = "job-legacy-unowned", book_id = "103", state = "QUEUED", dedup_id = "dedup-103",
        selected_chapters = {{chapter_key = "/forum/103/1.html", title = "第1話"}},
    },
    {
        job_id = "job-102-ext", account_key = "acct-one", book_id = "102", book = {book_id = "102", title = "任務外置書"},
        state = "READY", dedup_id = "dedup-102",
        selected_chapters = {{chapter_key = "/forum/102/1.html", title = "第1話"}},
        completed = {["/forum/102/1.html"] = "c102"},
        publication = {book_id = "102", title = "任務外置書", revision = "rev-102", epub_path = epub_job_ext_path, entries = {{chapter_key = "/forum/102/1.html", title = "第1話"}}},
    },
}))
assert(a1:put("progress/100", {
    book_id = "100", chapter_key = "/forum/100/2.html", content_revision = "c2",
    publication_revision = "rev-100", xpointer = "/body/DocFragment[2]/body/p[5]", local_seq = 7, updated_at = 1700001000,
}))
write_file(a1_root .. "/progress/200.json.bak", Codec.encode({
    schema_version = 1,
    value = {book_id = "200", chapter_key = "/forum/200/9.html", xpointer = "/body/p[3]", local_seq = 4, updated_at = 1700002000},
}))
assert(a1:put("outbox/100", {
    book_id = "100", account_key = "acct-one", event_id = "evt-100", session_generation = 2,
    chapter_key = "/forum/100/2.html", source_url = "https://www.esjzone.cc/forum/100/2.html",
    local_seq = 7, base_remote_fingerprint = "fp-old", status = "pending",
}))
assert(a1:put("sync-base/100", {book_id = "100", fingerprint = "fp-old", chapter_key = "/forum/100/1.html", precision = "chapter"}))
assert(a1:put("search/recent", {"帳號一搜尋"}))
assert(a1:put("cache/detail/100", {fetched_at = 1700000456, value = {book_id = "100", title = "書名一百", entries = {}}}))
assert(a1:put("cache/search/s1", {fetched_at = 1700000789, value = {books = {{book_id = "100"}}}}))

local a2_root = mig_root .. "/accounts/acct-two"
local a2 = Store.new{root = a2_root, sync = false}
assert(a2:put("progress/300", {book_id = "300", chapter_key = "/forum/300/1.html", xpointer = "/body/p[1]", local_seq = 1, updated_at = 1700003000}))

-- A read error part-way through a large EPUB MUST abort before activation, leaving no partial backup.
local faulted, fault_err = Migrator.run{root = mig_root, koreader_data_dir = ko_data, sync = false,
    _inject_read_error = function(path, offset) return path == epub1_path and offset >= 65536 end}
assert(faulted == nil and fault_err.code == "MIGRATION_READ_FAILED", "mid-file read error must fail: " .. tostring(fault_err and fault_err.code) .. " " .. tostring(fault_err and fault_err.message))
assert(Migrator.activeVersion(mig_root) == 1)
for name in require("libs/libkoreader-lfs").dir(mig_root) do
    assert(not name:match("^v1%-backup%-") and not name:match("^v2"), "failed attempt must not leave " .. name)
end

local res = assert(Migrator.run{root = mig_root, koreader_data_dir = ko_data, sync = false})
assert(res.status == "migrated" and res.marker.active_version == 2)
assert(res.marker.sdr_sidecars_backed_up == 5,
    "expected sibling + docsettings + hashdocsettings + history + history.old (5), got " .. tostring(res.marker.sdr_sidecars_backed_up))
local q1 = res.accounts[1].quarantined
assert(res.accounts[1].account_key == "acct-one" and #q1 == 1 and q1[1].kind == "job", "unowned v1 job must be quarantined, not adopted")

-- Verify ACTUAL backup blob bytes for the hash-only sidecar can restore the exact annotation content!
local manifest = Codec.decode(read_file(res.backup_dir .. "/manifest.json"))
local restored_hash_sdr
for _, item in ipairs(manifest.sdr_sidecars) do
    if item.path == sdr_hash_meta then
        restored_hash_sdr = read_file(res.backup_dir .. "/" .. item.blob)
    end
end
assert(restored_hash_sdr == "-- HASH-ONLY USER HIGHLIGHTS & BOOKMARKS", "hashdocsettings backup bytes must match exact annotation content")
local hist_found = 0
for _, item in ipairs(manifest.sdr_sidecars) do
    if item.path == hist_primary or item.path == hist_primary .. ".old" then hist_found = hist_found + 1 end
end
assert(hist_found == 2, "explicit-profile legacy history primary and .old must be backed up")
-- Authentication material is NEVER copied into durable migration backups.
for _, item in ipairs(manifest.files) do
    assert(not item.rel:match("^credentials/") and not item.rel:match("^sessions/"), "secret leaked into backup: " .. item.rel)
end
assert(manifest.excluded_secrets[1] == "credentials" and type(manifest.private_permissions_enforced) == "boolean")

-- Verify GlobalDB preserved exact fetched_at!
local mg = assert(GlobalDB.open(mig_root .. "/v2/global.sqlite3", {mode = "ro"}))
local mhome = assert(mg:getAnonCache("cache/home/abcd"))
assert(mhome.cached_at == 1700000123, "real v1 fetched_at must be preserved")
mg:close()

-- Verify Account 1 DB: real v1 chapter `ch.path`, job-only external EPUB, RETRY_WAIT item & attempts=3,
-- account `search` cache with real `fetched_at`, outbox account_key preserved!
local ma1 = assert(AccountDB.open(mig_root .. "/v2/accounts/acct-one/account.sqlite3", {mode = "ro", account_key = "acct-one"}))
assert(assert(ma1:findRenditionByPath(epub1_path)).epub_sha256 == epub1_hash)
assert(assert(ma1:findRenditionByPath(epub_ext_path)).epub_sha256 == epub_ext_hash)
assert(assert(ma1:findRenditionByPath(epub_job_ext_path)).epub_sha256 == epub_job_ext_hash, "job-only external EPUB must be backed up & registered")
local ch1_row = assert(ma1:getChapterBlob("100", "/forum/100/1.html"), "real v1 Reading:fetch `ch.path` must migrate!")
assert(ch1_row.xhtml_path == fetched_ch.path)
local ob100 = assert(ma1:getOutbox("100"))
assert(ob100.event_id == "evt-100" and ob100.account_key == "acct-one")
assert(ma1:getOutbox("200") == nil)
local next_retry = assert(ma1:nextPendingJobItem("job-100"), "RETRY_WAIT item must remain selectable by nextPendingJobItem")
assert(next_retry.chapter_key == "/forum/100/2.html" and next_retry.state == "RETRY_WAIT" and next_retry.attempts == 3)
local msearch = assert(ma1:getCache("cache/search/s1"), "account search cache must migrate")
assert(msearch.fetched_at == 1700000789)
local mdetail = assert(ma1:getCache("cache/detail/100"))
assert(mdetail.fetched_at == 1700000456)
ma1:close()

-- Interrupted retry AFTER a v1 deletion: simulate interrupted run (remove marker), delete v1 outbox/100
-- and a preference key, then re-run Migrator -> MUST succeed cleanly with ZERO stale outbox or pref!
os.remove(mig_root .. "/store-active.json")
os.remove(a1_root .. "/outbox/100.json")
assert(rstore:put("ui/preferences", {covers = true})) -- deleted `preload` key
local res_retry = assert(Migrator.run{root = mig_root, koreader_data_dir = ko_data, sync = false})
assert(res_retry.status == "migrated")
local ma1_r = assert(AccountDB.open(mig_root .. "/v2/accounts/acct-one/account.sqlite3", {mode = "ro", account_key = "acct-one"}))
assert(ma1_r:getOutbox("100") == nil, "stale outbox row must NOT survive retry after v1 deletion!")
ma1_r:close()
local mg_r = assert(GlobalDB.open(mig_root .. "/v2/global.sqlite3", {mode = "ro"}))
local prefs_r = assert(mg_r:getPreferences())
assert(prefs_r.covers == true and prefs_r.preload == nil, "deleted preference key must NOT survive retry!")
mg_r:close()

-- Cross-account and unowned outbox events are quarantined (never adopted, never synced).
local bad_acct_root = evidence .. "/mig-bad-acct"
local ba_s = Store.new{root = bad_acct_root .. "/accounts/acct-a", sync = false}
assert(ba_s:put("outbox/1", {book_id = "1", account_key = "acct-OTHER", event_id = "e1", chapter_key = "/forum/1/1.html"}))
assert(ba_s:put("outbox/2", {book_id = "2", event_id = "e2", chapter_key = "/forum/2/1.html"}))
assert(ba_s:put("outbox/3", {book_id = "3", account_key = "acct-a", event_id = "e3", chapter_key = "/forum/3/1.html"}))
local ba_res = assert(Migrator.run{root = bad_acct_root, sync = false})
assert(#ba_res.accounts[1].quarantined == 2 and ba_res.accounts[1].counts.outbox == 1)
local ba_db = assert(AccountDB.open(bad_acct_root .. "/v2/accounts/acct-a/account.sqlite3", {mode = "ro", account_key = "acct-a"}))
assert(ba_db:getOutbox("1") == nil and ba_db:getOutbox("2") == nil and ba_db:getOutbox("3").event_id == "e3")
ba_db:close()

-- Malformed publications fail closed with STORAGE_CORRUPT (never silently dropped, never thrown).
for i, bad_index in ipairs({
    {{book_id = "1", entries = {}}},             -- missing epub_path
    {"not-a-table"},                             -- non-table entry
    {["1"] = {epub_path = "/x.epub"}},           -- not an array
    "JSON_NULL",                                 -- {"value":null} -> Codec.null sentinel
    {{book_id = "1", epub_path = "/x.epub", entries = {a = {chapter_key = "/forum/1/1.html"}}}}, -- object-shaped entries
}) do
    local mroot = evidence .. "/mig-malformed-" .. i
    if bad_index == "JSON_NULL" then
        write_file(mroot .. "/accounts/a1/publications/index.json", '{"schema_version":1,"value":null}')
    else
        local ms = Store.new{root = mroot .. "/accounts/a1", sync = false}
        assert(ms:put("publications/index", bad_index))
    end
    local m_res, m_err = Migrator.run{root = mroot, sync = false}
    assert(m_res == nil and m_err.code == "STORAGE_CORRUPT", "malformed index " .. i .. " -> " .. tostring(m_err and m_err.code))
    assert(Migrator.activeVersion(mroot) == 1)
end

-- An unreadable marker location (EACCES) fails closed instead of being treated as v1.
-- (/tmp, not the evidence dir: drvfs mounts under /mnt ignore chmod.)
local locked_root = "/tmp/esj-mig-locked-" .. tostring(require("esjzone.worker.posix_ipc").getpid())
assert(Epub.mkdir(locked_root))
os.execute("chmod 000 '" .. locked_root .. "'")
local lk_ver, lk_err = Migrator.activeVersion(locked_root)
os.execute("chmod 700 '" .. locked_root .. "'")
assert(lk_ver == nil and lk_err.code == "STORAGE_CORRUPT", "EACCES on marker stat must not mean v1")

-- Higher schema_version & missing EPUB fail closed without creating store-active.json!
local bad_schema_root = evidence .. "/mig-bad-schema"
write_file(bad_schema_root .. "/accounts/a1/progress/1.json", '{"schema_version":99,"value":{"chapter_key":"/forum/1/1.html"}}')
local bs_res, bs_err = Migrator.run{root = bad_schema_root, sync = false}
assert(bs_res == nil and bs_err.code == "SCHEMA_UNSUPPORTED")
assert(Migrator.activeVersion(bad_schema_root) == 1)

local bad_epub_root = evidence .. "/mig-missing-epub"
local be_store = Store.new{root = bad_epub_root .. "/accounts/a1", sync = false}
assert(be_store:put("publications/index", {{book_id = "1", epub_path = evidence .. "/does-not-exist.epub", entries = {}}}))
local be_res, be_err = Migrator.run{root = bad_epub_root, sync = false}
assert(be_res == nil and be_err.code == "MIGRATION_MISSING_EPUB")
assert(Migrator.activeVersion(bad_epub_root) == 1)

-- Malformed / newer store-active.json fails closed (never treated as v1).
local bad_marker_root = evidence .. "/mig-bad-marker"
write_file(bad_marker_root .. "/store-active.json", '{"schema_version":99,"active_version":2}')
local bm_ver, bm_err = Migrator.activeVersion(bad_marker_root)
assert(bm_ver == nil and bm_err.code == "SCHEMA_UNSUPPORTED")

do -- round-3 regressions (scoped)
-- A failed directory fsync AFTER the marker rename must keep the backup the visible marker names.
local ps_root = evidence .. "/mig-postsync"
assert(Store.new{root = ps_root .. "/accounts/a1", sync = false}:put("progress/1",
    {book_id = "1", chapter_key = "/forum/1/1.html", local_seq = 1}))
local ps_sync = {
    fsyncOpenedFile = function() return true end,
    fsyncDirectory = function(p)
        if p == ps_root and require("libs/libkoreader-lfs").attributes(ps_root .. "/store-active.json", "mode") then
            return false
        end
        return true
    end,
}
local ps_res, ps_err = Migrator.run{root = ps_root, sync = ps_sync}
assert(ps_res == nil and ps_err.code == "POST_ACTIVATION_SYNC_FAILED")
local ps_ver, ps_marker = Migrator.activeVersion(ps_root)
assert(ps_ver == 2 and ps_marker.backup_dir, "marker is visible")
assert(require("libs/libkoreader-lfs").attributes(ps_marker.backup_dir .. "/manifest.json", "mode") == "file",
    "the backup named by a visible marker must be retained")
-- A retry must re-establish durability before reporting already_v2.
local ps_again, ps_again_err = Migrator.run{root = ps_root, sync = ps_sync}
assert(ps_again == nil and ps_again_err.code == "POST_ACTIVATION_SYNC_FAILED", "retry must not report success while fsync fails")
assert(assert(Migrator.run{root = ps_root, sync = {fsyncOpenedFile = function() return true end,
    fsyncDirectory = function() return true end}}).status == "already_v2")

-- A damaged PRIMARY backup blob must abort, never silently fall back to the older .bak.
local dm_root = evidence .. "/mig-damaged-primary"
assert(Store.new{root = dm_root .. "/accounts/a1", sync = false}:put("progress/1",
    {book_id = "1", chapter_key = "/forum/1/1.html", local_seq = 1}))
assert(Store.new{root = dm_root .. "/accounts/a1", sync = false}:put("progress/1",
    {book_id = "1", chapter_key = "/forum/1/2.html", local_seq = 2})) -- primary=seq2, .bak=seq1
local dm_sync = {
    fsyncOpenedFile = function() return true end,
    fsyncDirectory = function(p)
        if p:match("/blobs$") then write_file(p .. "/obj-000001.bin", "{") end -- truncate primary copy
        return true
    end,
}
local dm_res, dm_err = Migrator.run{root = dm_root, sync = dm_sync}
assert(dm_res == nil and dm_err.code == "MIGRATION_VERIFY_FAILED", "damaged primary must abort: " .. tostring(dm_err and dm_err.code))
assert(Migrator.activeVersion(dm_root) == 1)

-- Secret directories are excluded case-insensitively; aliased in-root EPUB paths stay in-root.
local sc_root = evidence .. "/mig-secret-case"
write_file(sc_root .. "/Sessions/current.json", '{"schema_version":1,"value":{"jar":["cookie-secret"]}}')
write_file(sc_root .. "/CREDENTIALS/current.json", '{"schema_version":1,"value":{"password":"pw-secret"}}')
local sc_epub = sc_root .. "/accounts/a1/publications/x.epub"
write_file(sc_epub, "ALIAS-EPUB")
assert(Store.new{root = sc_root .. "/accounts/a1", sync = false}:put("publications/index",
    {{book_id = "9", epub_path = sc_root .. "//accounts/./a1/publications/x.epub", entries = {}}}))
local sc_res = assert(Migrator.run{root = sc_root, sync = false})
local sc_man = Codec.decode(read_file(sc_res.backup_dir .. "/manifest.json"))
for _, coll in ipairs({"files", "external_epubs", "sdr_sidecars"}) do
    for _, item in ipairs(sc_man[coll]) do
        local p = (item.rel or item.path):lower()
        assert(not p:find("sessions/", 1, true) and not p:find("credentials/", 1, true), "secret in backup: " .. p)
    end
end
assert(#sc_man.external_epubs == 0, "an aliased in-root EPUB must not be classified as external")
local sc_db = assert(AccountDB.open(sc_root .. "/v2/accounts/a1/account.sqlite3", {mode = "ro", account_key = "a1"}))
assert(#assert(sc_db:listRenditions("9")) == 1)
sc_db:close()
-- An EPUB path pointing into a secret directory is refused.
local sp_root = evidence .. "/mig-secret-epub"
write_file(sp_root .. "/Sessions/x.epub", "X")
assert(Store.new{root = sp_root .. "/accounts/a1", sync = false}:put("publications/index",
    {{book_id = "9", epub_path = sp_root .. "/Sessions/x.epub", entries = {}}}))
local sp_res, sp_err = Migrator.run{root = sp_root, sync = false}
assert(sp_res == nil and sp_err.code == "MIGRATION_UNSAFE_PATH")

-- Many quarantined records keep the marker bounded and readable (< 64 KiB).
local lg_root = evidence .. "/mig-large-marker"
local many = {}
for i = 1, 1500 do
    many[i] = {job_id = string.format("unowned-job-with-a-fairly-long-identifier-%05d", i), book_id = tostring(i), state = "QUEUED"}
end
assert(Store.new{root = lg_root .. "/accounts/a1", sync = false}:put("jobs/index", many))
local lg_res = assert(Migrator.run{root = lg_root, sync = false})
assert(#lg_res.accounts[1].quarantined == 1500)
local lg_ver, lg_marker = Migrator.activeVersion(lg_root)
assert(lg_ver == 2 and lg_marker.quarantined == 1500, "large-quarantine marker must stay parseable")
assert(lg_marker.accounts == nil and lg_marker.account_count == 1, "marker carries aggregates only (bounded)")
local lg_report = Codec.decode(read_file(lg_res.backup_dir .. "/migration-report.json"))
assert(#lg_report.accounts[1].quarantined == 1500)

end

do -- round-4/5 regressions (scoped)
-- A RELATIVE data root (KOReader's DataStorage defaults to ".") still classifies an absolute
-- reference into its secret directory by identity.
local lfs_mod = require("libs/libkoreader-lfs")
local saved_cwd = lfs_mod.currentdir()
local rel_base = "/tmp/esj-mig-relroot-" .. tostring(require("esjzone.worker.posix_ipc").getpid())
assert(Epub.mkdir(rel_base .. "/esjzone/sessions"))
write_file(rel_base .. "/esjzone/sessions/s.epub", "S")
assert(Store.new{root = rel_base .. "/esjzone/accounts/a1", sync = false}:put("publications/index",
    {{book_id = "9", epub_path = rel_base .. "/esjzone/sessions/s.epub", entries = {}}}))
assert(lfs_mod.chdir(rel_base))
local rr_res, rr_err = Migrator.run{root = "./esjzone", sync = false}
assert(lfs_mod.chdir(saved_cwd))
assert(rr_res == nil and rr_err.code == "MIGRATION_UNSAFE_PATH", "relative root must not hide a secret: " .. tostring(rr_err and rr_err.code))
os.execute("rm -rf '" .. rel_base .. "'")

-- Every registered SPELLING of an EPUB path gets its legacy history sidecar backed up.
local hs_root = evidence .. "/mig-history-spelling"
local hs_kd = evidence .. "/mig-history-spelling-ko"
local hs_epub = hs_root .. "/accounts/a1/publications/h.epub"
write_file(hs_epub, "H")
local hs_alias = hs_root .. "//accounts/./a1/publications/h.epub"
assert(Store.new{root = hs_root .. "/accounts/a1", sync = false}:put("publications/index",
    {{book_id = "5", epub_path = hs_alias, entries = {}}}))
local hs_hist = hs_kd .. "/history/[" .. (hs_alias:gsub("(.*/)([^/]+)", "%1] %2"):gsub("/", "#")) .. ".lua"
write_file(hs_hist, "-- ALIAS SPELLING HISTORY")
local hs_res = assert(Migrator.run{root = hs_root, koreader_data_dir = hs_kd, sync = false})
local hs_man = Codec.decode(read_file(hs_res.backup_dir .. "/manifest.json"))
local hs_found = false
for _, item in ipairs(hs_man.sdr_sidecars) do
    if read_file(hs_res.backup_dir .. "/" .. item.blob) == "-- ALIAS SPELLING HISTORY" then hs_found = true end
end
assert(hs_found, "history sidecar keyed by the registered alias spelling must be backed up")

-- v1 layout names resolve with the filesystem's own case semantics (vfat: case-insensitive).
local mc_root = evidence .. "/mig-mixed-case"
assert(Epub.mkdir(mc_root .. "/Accounts/a1/Progress"))
write_file(mc_root .. "/Accounts/a1/Progress/1.json", Codec.encode({schema_version = 1,
    value = {book_id = "1", chapter_key = "/forum/1/7.html", local_seq = 3}}))
local probe_ci = lfs_mod.attributes(mc_root .. "/accounts", "mode") == "directory"
local mc_res = assert(Migrator.run{root = mc_root, sync = false})
if probe_ci then
    -- v1 reads Accounts/a1/Progress as accounts/a1/progress here, so the row MUST migrate.
    assert(#mc_res.accounts == 1 and mc_res.accounts[1].counts.progress == 1, "mixed-case layout must not import as empty")
else
    -- On a case-sensitive filesystem v1 never sees these names; neither does the importer.
    assert(#mc_res.accounts == 0, "case-sensitive fs: Accounts/ is not the v1 accounts directory")
end
print("INFO mixed-case layout exercised on a " .. (probe_ci and "case-insensitive" or "case-sensitive") .. " filesystem")

do -- round-5 regressions (scoped: Lua main chunks allow at most 200 locals)
local pid_tag = tostring(require("esjzone.worker.posix_ipc").getpid())
local function collect_backup_bytes(backup_dir)
    local all = {}
    for name in lfs_mod.dir(backup_dir .. "/blobs") do
        if name:match("^obj%-") then all[#all + 1] = read_file(backup_dir .. "/blobs/" .. name) end
    end
    return table.concat(all, "\n")
end

-- `sessions` symlinked to an ordinary directory INSIDE the root: the target's bytes never reach a backup.
local sl_root = "/tmp/esj-mig-seclink-" .. pid_tag
write_file(sl_root .. "/sess-real/current.json", '{"schema_version":1,"value":{"jar":["TOP-SECRET-COOKIE"]}}')
os.execute("ln -s '" .. sl_root .. "/sess-real' '" .. sl_root .. "/sessions'")
assert(Store.new{root = sl_root .. "/accounts/a1", sync = false}:put("progress/1",
    {book_id = "1", chapter_key = "/forum/1/1.html", local_seq = 1}))
local sl_res = assert(Migrator.run{root = sl_root, sync = false})
assert(not collect_backup_bytes(sl_res.backup_dir):find("TOP-SECRET-COOKIE", 1, true), "secret bytes reached the backup")
os.execute("rm -rf '" .. sl_root .. "'")

-- A symlinked authoritative v1 snapshot is refused (v1 would follow it; never fall back to .bak).
local sk_root = "/tmp/esj-mig-snaplink-" .. pid_tag
assert(Store.new{root = sk_root .. "/accounts/a1", sync = false}:put("progress/1",
    {book_id = "1", chapter_key = "/forum/1/1.html", local_seq = 1}))
assert(Store.new{root = sk_root .. "/accounts/a1", sync = false}:put("progress/1",
    {book_id = "1", chapter_key = "/forum/1/2.html", local_seq = 2}))
write_file(sk_root .. "/elsewhere/1.json", read_file(sk_root .. "/accounts/a1/progress/1.json"))
os.remove(sk_root .. "/accounts/a1/progress/1.json")
os.execute("ln -s '" .. sk_root .. "/elsewhere/1.json' '" .. sk_root .. "/accounts/a1/progress/1.json'")
local sk_res, sk_err = Migrator.run{root = sk_root, sync = false}
assert(sk_res == nil and sk_err.code == "MIGRATION_UNSAFE_PATH", "symlinked snapshot must be refused: " .. tostring(sk_err and sk_err.code))
assert(Migrator.activeVersion(sk_root) == 1)
os.execute("rm -rf '" .. sk_root .. "'")

-- An EPUB registered inside a migrator-managed tree (v2/) is refused; a pre-existing unactivated
-- v2 tree is retired (kept), never deleted.
local mv_root = evidence .. "/mig-managed-v2"
write_file(mv_root .. "/v2/live.epub", "LIVE")
assert(Store.new{root = mv_root .. "/accounts/a1", sync = false}:put("publications/index",
    {{book_id = "3", epub_path = mv_root .. "/v2/live.epub", entries = {}}}))
local mv_res, mv_err = Migrator.run{root = mv_root, sync = false}
assert(mv_res == nil and mv_err.code == "MIGRATION_UNSAFE_PATH")
assert(read_file(mv_root .. "/v2/live.epub") == "LIVE")
local kv_root = evidence .. "/mig-keep-v2"
write_file(kv_root .. "/v2/unknown.bin", "KEEP-ME")
assert(Store.new{root = kv_root .. "/accounts/a1", sync = false}:put("progress/1",
    {book_id = "1", chapter_key = "/forum/1/1.html", local_seq = 1}))
assert(Migrator.run{root = kv_root, sync = false})
local kept = false
for name in lfs_mod.dir(kv_root) do
    if name:match("^v2%.old%-") and lfs_mod.attributes(kv_root .. "/" .. name .. "/unknown.bin", "mode") == "file" then kept = true end
end
assert(kept, "pre-existing v2 tree must be retired, not deleted")

-- Two publication records naming the SAME EPUB but disagreeing on the book abort the migration.
local cp_root = evidence .. "/mig-conflicting-pubs"
local cp_epub = cp_root .. "/accounts/a1/publications/c.epub"
write_file(cp_epub, "C")
assert(Store.new{root = cp_root .. "/accounts/a1", sync = false}:put("publications/index", {
    {book_id = "1", epub_path = cp_epub, entries = {{chapter_key = "/forum/1/1.html", title = "A"}}},
    {book_id = "2", epub_path = cp_root .. "//accounts/a1/publications/c.epub", entries = {{chapter_key = "/forum/2/1.html", title = "B"}}},
}))
local cp_res, cp_err = Migrator.run{root = cp_root, sync = false}
assert(cp_res == nil and cp_err.code == "STORAGE_CORRUPT", "conflicting publication records must abort")

-- KOReader's `dir` sidecar location concatenates DOCSETTINGS_DIR .. path literally (relative too).
local rd_base = "/tmp/esj-mig-reldir-" .. pid_tag
write_file(rd_base .. "/books/r.epub", "R")
local rd_root = rd_base .. "/esjzone"
assert(Store.new{root = rd_root .. "/accounts/a1", sync = false}:put("publications/index",
    {{book_id = "4", epub_path = "books/r.epub", entries = {}}}))
local rd_kd = rd_base .. "/ko"
write_file(rd_kd .. "/docsettings" .. "books/r.sdr/metadata.epub.lua", "-- RELATIVE DIR SIDECAR")
assert(lfs_mod.chdir(rd_base))
local rd_res, rd_err = Migrator.run{root = rd_root, koreader_data_dir = rd_kd, sync = false}
assert(lfs_mod.chdir(saved_cwd))
assert(rd_res, "relative publication migration: " .. tostring(rd_err and rd_err.code))
assert(collect_backup_bytes(rd_res.backup_dir):find("RELATIVE DIR SIDECAR", 1, true), "relative dir sidecar must be backed up")
os.execute("rm -rf '" .. rd_base .. "'")

-- Disposable page caches: corrupt envelope or non-table page value -> skipped AND reported.
local pc_root = evidence .. "/mig-page-cache"
write_file(pc_root .. "/cache/home/bad.json", "{not json")
assert(Store.new{root = pc_root, sync = false}:put("cache/list/scalar", {fetched_at = 1, value = "oops"}))
assert(Store.new{root = pc_root, sync = false}:put("cache/list/good", {fetched_at = 2, value = {items = {}}}))
local pc_res = assert(Migrator.run{root = pc_root, sync = false})
assert(#pc_res.global_skipped == 2 and pc_res.marker.quarantined == 2, "invalid caches must be skipped and reported")

-- An oversized marker is rejected (never decoded from a truncated prefix).
local om_root = evidence .. "/mig-oversized-marker"
write_file(om_root .. "/store-active.json", '{"schema_version":2,"active_version":2}' .. string.rep(" ", 70000))
local om_ver, om_err = Migrator.activeVersion(om_root)
assert(om_ver == nil and om_err.code == "STORAGE_CORRUPT")

-- Round 6 -------------------------------------------------------------------------------------
-- A symlinked FILE inside a secret directory is refused (its target could be walked elsewhere).
local lf_root = "/tmp/esj-mig-secfile-" .. pid_tag
write_file(lf_root .. "/hidden/secret.json", '{"schema_version":1,"value":{"jar":["LINKED-SECRET"]}}')
assert(Epub.mkdir(lf_root .. "/sessions"))
os.execute("ln -s '" .. lf_root .. "/hidden/secret.json' '" .. lf_root .. "/sessions/current.json'")
local lf_res, lf_err = Migrator.run{root = lf_root, sync = false}
assert(lf_res == nil and lf_err.code == "MIGRATION_UNSAFE_PATH", "linked secret file must be refused")
for name in lfs_mod.dir(lf_root) do assert(not name:match("^v1%-backup%-"), "no backup may remain") end
os.execute("rm -rf '" .. lf_root .. "'")

-- A symlinked sidecar directory (KOReader would follow it) is refused, not silently skipped.
local ls_base = "/tmp/esj-mig-sdrlink-" .. pid_tag
write_file(ls_base .. "/ext/x.epub", "X")
write_file(ls_base .. "/real-sdr/metadata.epub.lua", "-- LINKED ANNOTATIONS")
os.execute("ln -s '" .. ls_base .. "/real-sdr' '" .. ls_base .. "/ext/x.sdr'")
assert(Store.new{root = ls_base .. "/esjzone/accounts/a1", sync = false}:put("publications/index",
    {{book_id = "6", epub_path = ls_base .. "/ext/x.epub", entries = {}}}))
local ls_res, ls_err = Migrator.run{root = ls_base .. "/esjzone", sync = false}
assert(ls_res == nil and ls_err.code == "MIGRATION_UNSAFE_PATH", "linked .sdr must be refused")
os.execute("rm -rf '" .. ls_base .. "'")

-- Account directory capitalization (case-insensitive fs): ownership uses the logical lowercase key.
local hex = string.rep("ab", 32)
local ac_root = evidence .. "/mig-acct-case"
assert(Store.new{root = ac_root .. "/accounts/ACCT-" .. hex:upper(), sync = false}:put("outbox/1",
    {book_id = "1", account_key = "acct-" .. hex, event_id = "e1", chapter_key = "/forum/1/1.html"}))
local ac_ci = lfs_mod.attributes(ac_root .. "/accounts/acct-" .. hex, "mode") == "directory"
local ac_res = assert(Migrator.run{root = ac_root, sync = false})
if ac_ci then
    assert(ac_res.accounts[1].account_key == "acct-" .. hex and ac_res.accounts[1].counts.outbox == 1
        and #ac_res.accounts[1].quarantined == 0, "owner must not be quarantined over directory case")
else
    assert(#ac_res.accounts[1].quarantined == 1, "case-sensitive fs: a differently spelled directory is another account")
end

-- Case aliases of ONE external EPUB with conflicting books abort (case-insensitive fs).
local xc_root = evidence .. "/mig-ext-case"
write_file(evidence .. "/mig-ext-case-books/Book.epub", "B")
assert(Store.new{root = xc_root .. "/accounts/a1", sync = false}:put("publications/index", {
    {book_id = "1", epub_path = evidence .. "/mig-ext-case-books/Book.epub", entries = {}},
    {book_id = "2", epub_path = evidence .. "/mig-ext-case-books/book.epub", entries = {}},
}))
local xc_ci = lfs_mod.attributes(evidence .. "/mig-ext-case-books/book.epub", "mode") == "file"
local xc_res, xc_err = Migrator.run{root = xc_root, sync = false}
assert(xc_res == nil and xc_err.code == (xc_ci and "STORAGE_CORRUPT" or "MIGRATION_MISSING_EPUB"),
    "external case aliases: " .. tostring(xc_err and xc_err.code))

-- A refetch that FAILED after an earlier completion migrates as retryable, not DONE; and v1's
-- newest-first index order survives as rendition order.
local fr_root = evidence .. "/mig-failed-refetch"
local fr_new = fr_root .. "/accounts/a1/publications/new.epub"
local fr_old = fr_root .. "/accounts/a1/publications/old.epub"
write_file(fr_new, "NEW")
write_file(fr_old, "OLD")
local fr_store = Store.new{root = fr_root .. "/accounts/a1", sync = false}
assert(fr_store:put("publications/index", {
    {book_id = "8", revision = "r-new", epub_path = fr_new, entries = {}},
    {book_id = "8", revision = "r-old", epub_path = fr_old, entries = {}},
}))
assert(fr_store:put("jobs/index", {{job_id = "j8", account_key = "a1", book_id = "8", state = "RETRY_WAIT",
    selected_chapters = {{chapter_key = "/forum/8/1.html", title = "1"}},
    completed = {["/forum/8/1.html"] = "rev-stale"}, failed = {["/forum/8/1.html"] = "TIMEOUT"},
    attempts = {["/forum/8/1.html"] = 2}}}))
local tick = 1700000000
assert(Migrator.run{root = fr_root, sync = false, clock = function() tick = tick + 10; return tick end})
local fr_db = assert(AccountDB.open(fr_root .. "/v2/accounts/a1/account.sqlite3", {mode = "ro", account_key = "a1"}))
local fr_next = assert(fr_db:nextPendingJobItem("j8"), "failed refetch must stay selectable")
assert(fr_next.state == "RETRY_WAIT" and fr_next.pinned_revision == nil and fr_next.attempts == 2)
local fr_rends = assert(fr_db:listRenditions("8"))
assert(fr_rends[1].revision == "r-new", "newest-first v1 order must be preserved")
fr_db:close()

;(function() -- Round 7 (own function scope: Lua's 200-active-locals limit per function)
-- Unmappable components (vfat 8.3 short names, ambiguous case) fail closed; true case aliases map.
local L = {["/"] = {mnt = true}, ["/mnt"] = {us = true}, ["/mnt/us"] = {credentials = true, books = true},
    ["/mnt/us/books"] = {["Book.epub"] = true}, ["/mnt/us/credentials"] = {["current.json"] = true}}
assert(Migrator._ondiskCaseForTest("/mnt/us/CREDEN~1/current.json", L, "/mnt/us") == nil, "8.3 alias must fail closed")
assert(Migrator._ondiskCaseForTest("/mnt/US/BOOKS/book.EPUB", L, "/mnt/us") == "/mnt/us/books/Book.epub")
local L2 = {["/"] = {d = true}, ["/d"] = {["A.epub"] = true, ["a.epub"] = true}}
assert(Migrator._ondiskCaseForTest("/d/A.EPUB", L2, "/elsewhere") == nil, "ambiguous case alias must fail closed")
assert(Migrator._ondiskCaseForTest("/d/a.epub", L2, "/elsewhere") == "/d/a.epub", "exact entry always wins")
local L3 = {["/"] = {r = true}, ["/r"] = false}
assert(Migrator._ondiskCaseForTest("/r/x", L3, "/r") == nil, "unlistable dir inside the root must fail closed")
assert(Migrator._ondiskCaseForTest("/r/x", L3, "/elsewhere") == "/r/x", "unlistable dir outside the root is accepted")

-- An UNFINISHED job's completed chapter whose v1 cache is gone migrates as PENDING (v1 would
-- refetch it on resume); a job with a result EPUB but no book identity aborts.
local uc_root = evidence .. "/mig-unfinished-cache"
local uc_store = Store.new{root = uc_root .. "/accounts/a1", sync = false}
assert(uc_store:put("jobs/index", {{job_id = "j9", account_key = "a1", book_id = "9", state = "PAUSED",
    selected_chapters = {{chapter_key = "/forum/9/1.html", title = "1"}},
    completed = {["/forum/9/1.html"] = "rev-gone"}}}))
assert(uc_store:put("books/9/chapters/_2fforum_2f9_2f1_2ehtml", {chapter_key = "/forum/9/1.html",
    path = uc_root .. "/accounts/a1/content/books/9/missing.xhtml", content_revision = "rev-gone", completeness = "complete"}))
assert(Migrator.run{root = uc_root, sync = false})
local uc_db = assert(AccountDB.open(uc_root .. "/v2/accounts/a1/account.sqlite3", {mode = "ro", account_key = "a1"}))
local uc_next = assert(uc_db:nextPendingJobItem("j9"), "lost-cache chapter must stay selectable")
assert(uc_next.state == "PENDING" and uc_next.pinned_revision == nil)
uc_db:close()

local nb_root = evidence .. "/mig-job-no-book"
local nb_epub = nb_root .. "/accounts/a1/publications/n.epub"
write_file(nb_epub, "N")
local nb_store = Store.new{root = nb_root .. "/accounts/a1", sync = false}
assert(nb_store:put("publications/index", {{book_id = "5", epub_path = nb_epub, entries = {}}}))
assert(nb_store:put("jobs/index", {{job_id = "jn", account_key = "a1", state = "READY",
    selected_chapters = {}, publication = {epub_path = nb_epub}}}))
local nb_res, nb_err = Migrator.run{root = nb_root, sync = false}
assert(nb_res == nil and nb_err.code == "STORAGE_CORRUPT", "result without book identity must abort")

-- A restored marker without its v2 database is reported, never treated as a healthy v2 store.
local pr_root = evidence .. "/mig-partial-restore"
assert(assert(Migrator.run{root = pr_root, sync = false}).status == "fresh_v2")
os.remove(pr_root .. "/v2/global.sqlite3")
local pr_res, pr_err = Migrator.run{root = pr_root, sync = false}
assert(pr_res == nil and pr_err.code == "STORAGE_CORRUPT", "marker without database must be reported")
end)()

;(function() -- Round 8
-- A requeued job (v1 Download:resume -> QUEUED, failed[ck] kept) keeps its failed chapter selectable.
local rq_root = evidence .. "/mig-requeued"
assert(Store.new{root = rq_root .. "/accounts/a1", sync = false}:put("jobs/index", {{job_id = "jq", account_key = "a1",
    book_id = "7", state = "QUEUED", selected_chapters = {{chapter_key = "/forum/7/1.html", title = "1"}},
    completed = {}, failed = {["/forum/7/1.html"] = "INVALID_ASSET"}, attempts = {["/forum/7/1.html"] = 1}}}))
assert(Migrator.run{root = rq_root, sync = false})
local rq_db = assert(AccountDB.open(rq_root .. "/v2/accounts/a1/account.sqlite3", {mode = "ro", account_key = "a1"}))
local rq_next = assert(rq_db:nextPendingJobItem("jq"), "failed chapter of a requeued job must stay selectable")
assert(rq_next.state == "PENDING" and rq_next.last_error == "INVALID_ASSET" and rq_next.attempts == 1)
rq_db:close()

-- A registered account whose database is missing makes already_v2 report corruption.
local ma_root = evidence .. "/mig-missing-account-db"
assert(Store.new{root = ma_root .. "/accounts/a1", sync = false}:put("progress/1",
    {book_id = "1", chapter_key = "/forum/1/1.html", local_seq = 1}))
assert(Migrator.run{root = ma_root, sync = false})
assert(assert(Migrator.run{root = ma_root, sync = false}).status == "already_v2")
os.remove(ma_root .. "/v2/accounts/a1/account.sqlite3")
local ma_res, ma_err = Migrator.run{root = ma_root, sync = false}
assert(ma_res == nil and ma_err.code == "STORAGE_CORRUPT", "missing account db must be reported")

-- JSON null book ids never satisfy the result identity check.
local jn_root = evidence .. "/mig-null-book"
local jn_epub = jn_root .. "/accounts/a1/publications/j.epub"
write_file(jn_epub, "J")
write_file(jn_root .. "/accounts/a1/publications/index.json",
    '{"schema_version":1,"value":[{"book_id":null,"epub_path":"' .. jn_epub .. '","entries":[]}]}')
write_file(jn_root .. "/accounts/a1/jobs/index.json",
    '{"schema_version":1,"value":[{"job_id":"jj","account_key":"a1","book_id":null,"state":"READY","selected_chapters":[],"publication":{"epub_path":"' .. jn_epub .. '"}}]}')
local jn_res, jn_err = Migrator.run{root = jn_root, sync = false}
assert(jn_res == nil and jn_err.code == "STORAGE_CORRUPT", "null book identity must abort")

-- Malformed cache asset metadata never yields DONE.
local ma2_root = evidence .. "/mig-bad-assets"
local ma2_x = ma2_root .. "/accounts/a1/content/books/4/c.xhtml"
write_file(ma2_x, "<p>x</p>")
local ma2_rev = Epub.fileDigest(ma2_x)
local ma2_store = Store.new{root = ma2_root .. "/accounts/a1", sync = false}
assert(ma2_store:put("books/4/chapters/_2fforum_2f4_2f1_2ehtml", {chapter_key = "/forum/4/1.html",
    path = ma2_x, content_revision = ma2_rev, completeness = "complete", assets = true}))
assert(ma2_store:put("jobs/index", {{job_id = "ja", account_key = "a1", book_id = "4", state = "PAUSED",
    selected_chapters = {{chapter_key = "/forum/4/1.html", title = "1"}}, completed = {["/forum/4/1.html"] = ma2_rev}}}))
assert(Migrator.run{root = ma2_root, sync = false})
local ma2_db = assert(AccountDB.open(ma2_root .. "/v2/accounts/a1/account.sqlite3", {mode = "ro", account_key = "a1"}))
assert(assert(ma2_db:nextPendingJobItem("ja")).state == "PENDING", "malformed assets must not validate the pin")
assert(ma2_db:getChapterBlob("4", "/forum/4/1.html").completeness == "incomplete")
ma2_db:close()
end)()

;(function() -- Round 9
local function read_bin(p) local f = assert(io.open(p, "rb")); local s = f:read("*a"); f:close(); return s end
local function write_bin(p, s) local f = assert(io.open(p, "wb")); f:write(s); f:close() end

-- Two VALID account databases swapped between directories are detected (on-disk owner).
local sw_root = evidence .. "/mig-swapped-accounts"
for _, a in ipairs({"a1", "a2"}) do
    assert(Store.new{root = sw_root .. "/accounts/" .. a, sync = false}:put("progress/1",
        {book_id = "1", chapter_key = "/forum/1/" .. (a == "a1" and "1" or "2") .. ".html", local_seq = 1}))
end
assert(Migrator.run{root = sw_root, sync = false})
assert(assert(Migrator.run{root = sw_root, sync = false}).status == "already_v2")
local p1 = sw_root .. "/v2/accounts/a1/account.sqlite3"
local p2 = sw_root .. "/v2/accounts/a2/account.sqlite3"
local b1, b2 = read_bin(p1), read_bin(p2)
write_bin(p1, b2); write_bin(p2, b1)
local sw_db, sw_err = AccountDB.open(p1, {mode = "ro", account_key = "a1"})
assert(sw_db == nil and sw_err.code == "ACCOUNT_MISMATCH", "another account's database must be refused")
local sw_res, sw_rerr = Migrator.run{root = sw_root, sync = false}
assert(sw_res == nil and sw_rerr.code == "STORAGE_CORRUPT", "swapped account databases must be reported")
write_bin(p1, b1); write_bin(p2, b2)
assert(assert(Migrator.run{root = sw_root, sync = false}).status == "already_v2")
-- An unkeyed open still loads the persisted owner, so the outbox ownership check stays active.
local uk_db = assert(AccountDB.open(p1, {}))
assert(uk_db.account_key == "a1")
local uk_ok, uk_err = uk_db:saveOutbox({book_id = "9", account_key = "a2", event_id = "e", chapter_key = "/forum/9/1.html"})
assert(uk_ok == nil and uk_err.code == "ACCOUNT_MISMATCH")
uk_db:close()
-- Creating an account database without an owner key is refused.
local no_owner, no_owner_err = AccountDB.open(evidence .. "/no-owner.sqlite3", {})
assert(no_owner == nil and no_owner_err.code == "INVALID_ACCOUNT")

-- A damaged progress data page (catalog intact) makes already_v2 report corruption.
local dp_root = evidence .. "/mig-damaged-page"
assert(Store.new{root = dp_root .. "/accounts/a1", sync = false}:put("progress/1",
    {book_id = "1", chapter_key = "/forum/1/1.html", local_seq = 1}))
assert(Migrator.run{root = dp_root, sync = false})
local dp_path = dp_root .. "/v2/accounts/a1/account.sqlite3"
local dp_probe = assert(Db.open(dp_path, {mode = "ro"}))
local rootpage = assert(dp_probe:queryOne("SELECT rootpage FROM sqlite_master WHERE name = 'progress';", {}))[1]
local page_size = assert(dp_probe:queryOne("PRAGMA page_size;", {}))[1]
dp_probe:close()
assert(rootpage > 1, "progress must not live on the catalog page")
local fh = assert(io.open(dp_path, "r+b"))
assert(fh:seek("set", (rootpage - 1) * page_size))
assert(fh:write(string.rep("\255", page_size)))
fh:close()
local dp_res, dp_err = Migrator.run{root = dp_root, sync = false}
assert(dp_res == nil and dp_err.code == "STORAGE_CORRUPT", "damaged account page must be reported: " .. tostring(dp_err and dp_err.code))

-- Requeued failed chapters migrate as PENDING whatever the previous failure code was.
local rq_root = evidence .. "/mig-requeued-codes"
assert(Store.new{root = rq_root .. "/accounts/a1", sync = false}:put("jobs/index", {{job_id = "jr", account_key = "a1",
    book_id = "7", state = "QUEUED", selected_chapters = {{chapter_key = "/forum/7/1.html", title = "1"},
        {chapter_key = "/forum/7/2.html", title = "2"}},
    completed = {}, failed = {["/forum/7/1.html"] = "PASSWORD_REQUIRED", ["/forum/7/2.html"] = "TIMEOUT"}}}))
assert(Migrator.run{root = rq_root, sync = false})
local rq_db = assert(AccountDB.open(rq_root .. "/v2/accounts/a1/account.sqlite3", {mode = "ro", account_key = "a1"}))
local rq_items = assert(rq_db:listDownloadJobs())[1].items
assert(rq_items[1].state == "PENDING" and rq_items[2].state == "PENDING", "requeued items must be PENDING")
rq_db:close()

-- Chapter metadata without an explicit completeness is never promoted to complete.
local cm_root = evidence .. "/mig-no-completeness"
assert(Store.new{root = cm_root .. "/accounts/a1", sync = false}:put("books/3/chapters/_2fforum_2f3_2f1_2ehtml",
    {chapter_key = "/forum/3/1.html", path = cm_root .. "/x.xhtml", content_revision = "r"}))
assert(Migrator.run{root = cm_root, sync = false})
local cm_db = assert(AccountDB.open(cm_root .. "/v2/accounts/a1/account.sqlite3", {mode = "ro", account_key = "a1"}))
assert(cm_db:getChapterBlob("3", "/forum/3/1.html").completeness == "incomplete")
cm_db:close()
end)()
end
end

-- A stat/enumeration error inside an account (EACCES) fails closed instead of shrinking the import.
local se_root = "/tmp/esj-mig-staterr-" .. tostring(require("esjzone.worker.posix_ipc").getpid())
assert(Store.new{root = se_root .. "/accounts/a1", sync = false}:put("progress/1",
    {book_id = "1", chapter_key = "/forum/1/1.html", local_seq = 1}))
os.execute("chmod 000 '" .. se_root .. "/accounts/a1/progress'")
local se_res, se_err = Migrator.run{root = se_root, sync = false}
os.execute("chmod 700 '" .. se_root .. "/accounts/a1/progress'")
assert(se_res == nil and se_err.code == "MIGRATION_READ_FAILED", "unreadable subtree must fail: " .. tostring(se_err and se_err.code))
assert(Migrator.activeVersion(se_root) == 1)
os.execute("rm -rf '" .. se_root .. "'")

-- Fresh empty install activates cleanly as fresh_v2.
local fresh_root = evidence .. "/mig-fresh"
local fr = assert(Migrator.run{root = fresh_root, sync = false})
assert(fr.status == "fresh_v2" and Migrator.activeVersion(fresh_root) == 2)

print("PASS sqlite-migration: foreign/older DB refused pre-journal, borrowed-BLOB bind rejected, fork-close pins statements, narrow job state update, mid-file read error aborts w/o partial backup, secrets excluded, history+hash sidecars, owner quarantine, malformed index fail-closed, EACCES marker fail-closed, real v1 ch.path + fetched_at/search + RETRY_WAIT + clean deletion-retry")
