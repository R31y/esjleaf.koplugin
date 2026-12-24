-- Per-account SQLite repository (<data>/esjzone/accounts/<account_key>/account.sqlite3).
-- Single-writer transactional store for logical publications, immutable renditions,
-- chapter mappings, per-chapter download items, atomic progress+outbox, sync_base,
-- page cache, search history, and account-scoped seen updates.
local Db = require("esjzone.infra.db")
local JsonFast = require("esjzone.infra.json_fast")
local Hash = require("esjzone.infra.hash")
local Rendition = require("esjzone.domain.rendition")

local AccountDB = {}
AccountDB.__index = AccountDB

AccountDB.APP_ID = 0x45534A41 -- "ESJA"
AccountDB.SCHEMA_VERSION = 1

-- Typed methods callable directly on an account SqlStore (see infra/sql_store.lua).
AccountDB.STORE_METHODS = {
    getProgress = true, saveProgress = true, listProgressBookIds = true, listRecentProgress = true, recordReading = true,
    getOutbox = true, saveOutbox = true, clearOutbox = true, listOutboxBookIds = true,
    getSyncBase = true, saveSyncBase = true, saveSyncBaseIfIdle = true, confirmSync = true,
    getChapterBlob = true, upsertChapterBlob = true,
    listPublications = true, listArchivedPublications = true, findPublicationByPath = true,
    listPublicationBookIds = true, listActiveFamilyRendIds = true, getFamilyGeneration = true,
    commitPublication = true, replacePublications = true,
    archiveRenditions = true, purgeArchivedRendition = true, publicationGen = true,
    saveDownloadJob = true, listDownloadJobs = true, getDownloadJob = true, retainDownloadJobs = true,
    applyLibraryRemoval = true, commitJobStep = true,
    getSearchHistory = true, setSearchHistory = true, getCacheEntry = true, putCacheEntry = true, frequentTags = true,
    getCachedCatalogRevision = true, browseCacheStats = true, clearBrowseCache = true, publicationHoldings = true,
}

local SCHEMA_SQL = [[
CREATE TABLE IF NOT EXISTS publications (
    pub_id         TEXT PRIMARY KEY,
    source_id      TEXT NOT NULL DEFAULT 'esj',
    book_id        TEXT NOT NULL,
    kind           TEXT NOT NULL,
    volume_key     TEXT,
    pinned         INTEGER NOT NULL DEFAULT 0,
    active_rend_id TEXT,
    updated_at     INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_pub_book ON publications(book_id, kind);

CREATE TABLE IF NOT EXISTS publication_renditions (
    rend_id         TEXT PRIMARY KEY,
    pub_id          TEXT NOT NULL REFERENCES publications(pub_id) ON DELETE CASCADE,
    book_id         TEXT NOT NULL,
    revision        TEXT NOT NULL,
    epub_path       TEXT NOT NULL UNIQUE,
    epub_sha256     TEXT,
    epub_size       INTEGER,
    title           TEXT NOT NULL,
    book_title      TEXT,
    author          TEXT,
    source_url      TEXT,
    builder_version INTEGER NOT NULL DEFAULT 2,
    archived        INTEGER NOT NULL DEFAULT 0,
    created_at      INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_rend_path ON publication_renditions(epub_path);
CREATE INDEX IF NOT EXISTS idx_rend_book ON publication_renditions(book_id, archived);

CREATE TABLE IF NOT EXISTS rendition_chapters (
    rend_id          TEXT NOT NULL REFERENCES publication_renditions(rend_id) ON DELETE CASCADE,
    spine_index      INTEGER NOT NULL,
    chapter_key      TEXT NOT NULL,
    title            TEXT NOT NULL,
    source_url       TEXT,
    href             TEXT,
    content_revision TEXT,
    PRIMARY KEY (rend_id, spine_index)
);
CREATE INDEX IF NOT EXISTS idx_rc_chapter ON rendition_chapters(chapter_key);

CREATE TABLE IF NOT EXISTS chapter_blobs_meta (
    book_id          TEXT NOT NULL,
    chapter_key      TEXT NOT NULL,
    content_revision TEXT NOT NULL,
    title            TEXT NOT NULL,
    source_url       TEXT,
    xhtml_path       TEXT NOT NULL,
    assets_json      TEXT NOT NULL DEFAULT '[]',
    completeness     TEXT NOT NULL DEFAULT 'complete',
    updated_at       INTEGER NOT NULL,
    PRIMARY KEY (book_id, chapter_key, content_revision)
);
CREATE INDEX IF NOT EXISTS idx_cbm_latest ON chapter_blobs_meta(book_id, chapter_key, updated_at DESC);

CREATE TABLE IF NOT EXISTS download_jobs (
    job_id           TEXT PRIMARY KEY,
    book_id          TEXT NOT NULL,
    book_json        TEXT NOT NULL DEFAULT '{}',
    pub_kind         TEXT NOT NULL DEFAULT 'custom_selection',
    volume_key       TEXT,
    dedup_id         TEXT NOT NULL,
    catalog_revision TEXT,
    refresh          INTEGER NOT NULL DEFAULT 0,
    refresh_gen      INTEGER NOT NULL DEFAULT 0,
    state            TEXT NOT NULL,
    image_policy     TEXT NOT NULL DEFAULT 'all',
    last_error       TEXT,
    retry_at         INTEGER,
    result_rend_id   TEXT,
    result_json      TEXT,
    extra_json       TEXT NOT NULL DEFAULT '{}',
    created_at       INTEGER NOT NULL,
    updated_at       INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_jobs_state ON download_jobs(state, updated_at);

CREATE TABLE IF NOT EXISTS download_job_items (
    job_id          TEXT NOT NULL REFERENCES download_jobs(job_id) ON DELETE CASCADE,
    ordinal         INTEGER NOT NULL,
    chapter_key     TEXT NOT NULL,
    title           TEXT NOT NULL,
    source_url      TEXT,
    state           TEXT NOT NULL DEFAULT 'PENDING',
    pinned_revision TEXT,
    attempts        INTEGER NOT NULL DEFAULT 0,
    last_error      TEXT,
    entry_json      TEXT NOT NULL DEFAULT '{}',
    PRIMARY KEY (job_id, ordinal)
);
CREATE INDEX IF NOT EXISTS idx_job_next ON download_job_items(job_id, state, ordinal);

CREATE TABLE IF NOT EXISTS progress (
    book_id          TEXT PRIMARY KEY,
    chapter_key      TEXT NOT NULL,
    content_revision TEXT,
    rend_id          TEXT,
    publication_rev  TEXT,
    xpointer         TEXT,
    paragraph_digest TEXT,
    chapter_fraction REAL,
    spine_index      INTEGER,
    source_url       TEXT,
    local_seq        INTEGER NOT NULL DEFAULT 0,
    updated_at       INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS sync_outbox (
    book_id          TEXT PRIMARY KEY,
    account_key      TEXT,
    event_id         TEXT NOT NULL,
    session_gen      INTEGER NOT NULL,
    chapter_key      TEXT NOT NULL,
    source_url       TEXT,
    local_seq        INTEGER NOT NULL DEFAULT 0,
    base_fingerprint TEXT,
    status           TEXT NOT NULL DEFAULT 'pending',
    attempts         INTEGER NOT NULL DEFAULT 0,
    retry_at         INTEGER
);

CREATE TABLE IF NOT EXISTS sync_base (
    book_id      TEXT PRIMARY KEY,
    fingerprint  TEXT NOT NULL,
    chapter_key  TEXT NOT NULL,
    precision    TEXT NOT NULL DEFAULT 'chapter',
    confirmed_at INTEGER
);

CREATE TABLE IF NOT EXISTS page_cache (
    cache_key        TEXT PRIMARY KEY,
    kind             TEXT NOT NULL,
    book_id          TEXT,
    catalog_revision TEXT,
    value_json       TEXT NOT NULL,
    cached_at        INTEGER NOT NULL,
    byte_size        INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_page_cache_kind ON page_cache(kind, cached_at);
CREATE INDEX IF NOT EXISTS idx_page_cache_book ON page_cache(kind, book_id);

CREATE TABLE IF NOT EXISTS family_generations (
    family_key TEXT PRIMARY KEY,
    gen        INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS search_history (
    ordinal    INTEGER PRIMARY KEY,
    query      TEXT NOT NULL UNIQUE,
    updated_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS seen_updates (
    book_id    TEXT PRIMARY KEY,
    marker     TEXT NOT NULL,
    updated_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS account_owner (
    id          INTEGER PRIMARY KEY CHECK (id = 1),
    account_key TEXT NOT NULL
);
]]

function AccountDB.open(path, opts)
    opts = opts or {}
    local db, err = Db.open(path, {
        mode = opts.mode,
        journal_mode = opts.journal_mode,
        synchronous = opts.synchronous or "FULL",
        busy_timeout_ms = opts.busy_timeout_ms or 250,
        application_id = AccountDB.APP_ID,
        expected_version = AccountDB.SCHEMA_VERSION,
    })
    if not db then return nil, err end

    local ok_uv, uv = pcall(db.userVersion, db)
    if not ok_uv then
        db:close()
        return Db._failSqlite("DB_READ_FAILED", uv)
    end
    if (opts.mode or "rwc") ~= "ro" then
        -- A file that was empty at the probe goes through the locked re-check even if another
        -- process has initialized it since, so its identity is always verified.
        if uv == 0 or db:isInitiallyEmpty() then
            if not db:isInitiallyEmpty() then
                db:close()
                return nil, {code = "DB_CORRUPT", message = "非空帳號資料庫缺少 ESJReader 版本標記", retryable = false}
            end
            -- Every account database records its owner on disk, so a file restored into the
            -- wrong account directory is detected instead of serving another account's data.
            if type(opts.account_key) ~= "string" or #opts.account_key == 0 then
                db:close()
                return nil, {code = "INVALID_ACCOUNT", message = "建立帳號資料庫需要帳號識別", retryable = false}
            end
            local ok, se = db:transaction(function(d)
                -- Another process may have initialized the file since the probe; the owner and
                -- schema checks below then apply to its result.
                local current = d:userVersion()
                if current == AccountDB.SCHEMA_VERSION then
                    if d:applicationId() == AccountDB.APP_ID then return true end
                    return nil, {code = "DB_CORRUPT", message = "database identity mismatch", retryable = false}
                end
                if current ~= 0 then
                    return nil, {code = "SCHEMA_UNSUPPORTED", message = "unsupported schema " .. tostring(current), retryable = false}
                end
                local ok_s, e_s = d:execRaw(SCHEMA_SQL)
                if not ok_s then return nil, e_s end
                local ok_o, e_o = d:run("INSERT INTO account_owner(id, account_key) VALUES (1, ?);", opts.account_key)
                if not ok_o then return nil, e_o end
                d:setSchemaMeta(AccountDB.APP_ID, AccountDB.SCHEMA_VERSION)
                return true
            end)
            if not ok then
                db:close()
                return nil, se
            end
        elseif uv ~= AccountDB.SCHEMA_VERSION then
            db:close()
            return nil, {code = "SCHEMA_UNSUPPORTED", message = "不支援的帳號資料庫版本：" .. tostring(uv), retryable = false}
        end
    elseif uv ~= AccountDB.SCHEMA_VERSION then
        db:close()
        return nil, {code = "SCHEMA_UNSUPPORTED", message = "唯讀開啟的帳號資料庫版本不符：" .. tostring(uv), retryable = false}
    end

    -- The persisted owner is authoritative; a caller-supplied key is only compared with it.
    local owner, oe = db:queryOne("SELECT account_key FROM account_owner WHERE id = 1;", {})
    if oe then
        db:close()
        return nil, oe
    end
    if not owner or type(owner[1]) ~= "string"
        or (opts.account_key ~= nil and owner[1] ~= tostring(opts.account_key)) then
        db:close()
        return nil, {code = "ACCOUNT_MISMATCH", retryable = false,
            message = "帳號資料庫不屬於此帳號：" .. tostring(opts.account_key)}
    end

    return setmetatable({db = db, account_key = owner[1], clock = opts.clock or os.time, _pub_gen = 0}, AccountDB)
end

function AccountDB:close()
    if self.db then self.db:close(); self.db = nil end
end

function AccountDB:integrityCheck()
    return self.db:integrityCheck()
end

-- Publications + immutable renditions + ordered chapter spine map.
-- Uses ON CONFLICT DO UPDATE (never INSERT OR REPLACE!) so updating a parent publication
-- NEVER cascades deletion to existing sibling renditions, and a conflicting epub_path
-- owned by another rendition fails explicitly instead of silently overwriting it.
function AccountDB:upsertPublication(pub, rend, chapters)
    local now = self.clock()
    return self.db:transaction(function()
        -- A publication never changes books: its renditions (immutable) belong to that book.
        local cur, ce = self.db:queryOne("SELECT book_id FROM publications WHERE pub_id = ?;", {tostring(pub.pub_id)})
        if ce then return nil, ce end
        if cur and cur[1] ~= tostring(pub.book_id) then
            return nil, {code = "PUBLICATION_CONFLICT", retryable = false,
                message = "出版物不可改歸其他作品：" .. tostring(pub.pub_id)}
        end
        local ok1, e1 = self.db:run(
            [[INSERT INTO publications(
                pub_id, source_id, book_id, kind, volume_key, pinned, active_rend_id, updated_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(pub_id) DO UPDATE SET
                source_id = excluded.source_id,
                book_id = excluded.book_id,
                kind = excluded.kind,
                volume_key = excluded.volume_key,
                pinned = excluded.pinned,
                active_rend_id = COALESCE(excluded.active_rend_id, publications.active_rend_id),
                updated_at = excluded.updated_at;]],
            tostring(pub.pub_id),
            tostring(pub.source_id or "esj"),
            tostring(pub.book_id),
            tostring(pub.kind or "online_chapter"),
            pub.volume_key,
            pub.pinned and 1 or 0,
            rend and tostring(rend.rend_id) or pub.active_rend_id,
            math.floor(pub.updated_at or now)
        )
        if not ok1 then return nil, e1 end

        if rend then
            -- Renditions are immutable: an identical repeat is an idempotent no-op; any conflicting
            -- owner, path, revision, hash or spine under an existing rend_id is rejected.
            local existing, xe = self.db:queryOne(
                "SELECT pub_id, epub_path, revision, epub_sha256, book_id FROM publication_renditions WHERE rend_id = ?;",
                {tostring(rend.rend_id)}
            )
            if xe then return nil, xe end
            local function conflict(what)
                return nil, {code = "RENDITION_CONFLICT", retryable = false,
                    message = "不可變版本衝突（" .. what .. "）：" .. tostring(rend.rend_id)}
            end
            if existing then
                if existing[1] ~= tostring(pub.pub_id) then return conflict("owner") end
                if existing[5] ~= tostring(pub.book_id) then return conflict("book_id") end
                if existing[2] ~= tostring(rend.epub_path) then return conflict("epub_path") end
                if existing[3] ~= tostring(rend.revision) then return conflict("revision") end
                if existing[4] ~= rend.epub_sha256 then return conflict("epub_sha256") end
                if chapters then
                    local spine, se = self.db:queryAll(
                        [[SELECT chapter_key, title, source_url, href, content_revision
                          FROM rendition_chapters WHERE rend_id = ? ORDER BY spine_index ASC;]],
                        {tostring(rend.rend_id)}
                    )
                    if not spine then return nil, se end
                    if #spine ~= #chapters then return conflict("spine") end
                    for i, ch in ipairs(chapters) do
                        local row = spine[i]
                        if row[1] ~= tostring(ch.chapter_key)
                            or row[2] ~= tostring(ch.title or ch.chapter_key)
                            or row[3] ~= ch.source_url
                            or row[4] ~= ch.href
                            or row[5] ~= ch.content_revision then
                            return conflict("spine")
                        end
                    end
                end
                return true
            end
            local ok2, e2 = self.db:run(
                [[INSERT INTO publication_renditions(
                    rend_id, pub_id, book_id, revision, epub_path, epub_sha256, epub_size,
                    title, book_title, author, source_url, builder_version, archived, created_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);]],
                tostring(rend.rend_id),
                tostring(pub.pub_id),
                tostring(pub.book_id),
                tostring(rend.revision),
                tostring(rend.epub_path),
                rend.epub_sha256,
                rend.epub_size and math.floor(rend.epub_size) or nil,
                tostring(rend.title or pub.book_id),
                rend.book_title,
                rend.author,
                rend.source_url,
                math.floor(rend.builder_version or 2),
                rend.archived and 1 or 0,
                math.floor(rend.created_at or now)
            )
            if not ok2 then return nil, e2 end

            if chapters then
                local ok3, e3 = self.db:run("DELETE FROM rendition_chapters WHERE rend_id = ?;", tostring(rend.rend_id))
                if not ok3 then return nil, e3 end

                for idx, ch in ipairs(chapters) do
                    local ok4, e4 = self.db:run(
                        [[INSERT INTO rendition_chapters(
                            rend_id, spine_index, chapter_key, title, source_url, href, content_revision
                        ) VALUES (?, ?, ?, ?, ?, ?, ?);]],
                        tostring(rend.rend_id),
                        idx,
                        tostring(ch.chapter_key),
                        tostring(ch.title or ch.chapter_key),
                        ch.source_url,
                        ch.href,
                        ch.content_revision
                    )
                    if not ok4 then return nil, e4 end
                end
            end
        end
        return true
    end)
end

local function hydrate_rendition(self, rrow)
    if not rrow then return nil end
    local rend_id = rrow[1]
    local ch_rows, cerr = self.db:queryAll(
        [[SELECT spine_index, chapter_key, title, source_url, href, content_revision
          FROM rendition_chapters WHERE rend_id = ? ORDER BY spine_index ASC;]],
        {rend_id}
    )
    if not ch_rows then return nil, cerr end
    local entries = {}
    for i = 1, #ch_rows do
        local c = ch_rows[i]
        entries[i] = {
            spine_index = c[1],
            chapter_key = c[2],
            title = c[3],
            source_url = c[4],
            href = c[5],
            content_revision = c[6],
        }
    end
    return {
        rend_id = rend_id,
        pub_id = rrow[2],
        book_id = rrow[3],
        revision = rrow[4],
        epub_path = rrow[5],
        epub_sha256 = rrow[6],
        epub_size = rrow[7],
        title = rrow[8],
        book_title = rrow[9],
        author = rrow[10],
        source_url = rrow[11],
        builder_version = rrow[12],
        archived = rrow[13] == 1,
        created_at = rrow[14],
        entries = entries,
    }
end

function AccountDB:findRenditionByPath(epub_path)
    local row, err = self.db:queryOne(
        [[SELECT rend_id, pub_id, book_id, revision, epub_path, epub_sha256, epub_size,
                 title, book_title, author, source_url, builder_version, archived, created_at
          FROM publication_renditions WHERE epub_path = ?;]],
        {tostring(epub_path)}
    )
    if err or not row then return nil, err end
    return hydrate_rendition(self, row)
end

function AccountDB:listRenditions(book_id, include_archived)
    local sql, args
    if book_id then
        if include_archived then
            sql = [[SELECT rend_id, pub_id, book_id, revision, epub_path, epub_sha256, epub_size,
                           title, book_title, author, source_url, builder_version, archived, created_at
                    FROM publication_renditions WHERE book_id = ? ORDER BY created_at DESC;]]
        else
            sql = [[SELECT rend_id, pub_id, book_id, revision, epub_path, epub_sha256, epub_size,
                           title, book_title, author, source_url, builder_version, archived, created_at
                    FROM publication_renditions WHERE book_id = ? AND archived = 0 ORDER BY created_at DESC;]]
        end
        args = {tostring(book_id)}
    else
        sql = [[SELECT rend_id, pub_id, book_id, revision, epub_path, epub_sha256, epub_size,
                       title, book_title, author, source_url, builder_version, archived, created_at
                FROM publication_renditions]]
            .. (include_archived and "" or " WHERE archived = 0")
            .. " ORDER BY created_at DESC;"
        args = {}
    end
    local rows, err = self.db:queryAll(sql, args)
    if not rows then return nil, err end
    local out = {}
    for i = 1, #rows do
        local h, he = hydrate_rendition(self, rows[i])
        if not h then return nil, he end
        out[i] = h
    end
    return out
end

function AccountDB:publicationGen()
    return self._pub_gen or 0
end

local function bump_pub_gen(self)
    self._pub_gen = (self._pub_gen or 0) + 1
end

-- Publication records as the services use them: one record per EPUB file (a rendition), with its
-- chapter entries in spine order and logical publication metadata. Records are listed newest first.
local REND_COLUMNS = [[r.rend_id, r.pub_id, r.book_id, r.revision, r.epub_path, r.title, r.book_title, r.author,
    r.source_url, r.created_at, p.kind, p.volume_key, p.pinned, p.active_rend_id, r.archived]]

local function short_id(value) return Hash.sha256(value):sub(1, 32) end

local function records_from(self, where, args, include_archived)
    local base_where = include_archived and "1 = 1" or "r.archived = 0"
    local rows, err = self.db:queryAll("SELECT " .. REND_COLUMNS
        .. " FROM publication_renditions r JOIN publications p ON p.pub_id = r.pub_id WHERE "
        .. base_where .. where .. " ORDER BY r.created_at DESC, r.rowid DESC;", args)
    if not rows then return nil, err end
    if #rows == 0 then return {} end
    local chapters, ce = self.db:queryAll([[SELECT c.rend_id, c.spine_index, c.chapter_key, c.title, c.source_url, c.href,
            c.content_revision FROM rendition_chapters c JOIN publication_renditions r ON r.rend_id = c.rend_id
            JOIN publications p ON p.pub_id = r.pub_id
            WHERE ]] .. base_where .. where .. " ORDER BY c.rend_id, c.spine_index;", args)
    if not chapters then return nil, ce end
    local by_rend = {}
    for _, c in ipairs(chapters) do
        local list = by_rend[c[1]]
        if not list then list = {}; by_rend[c[1]] = list end
        list[#list + 1] = {spine_index = c[2], chapter_key = c[3], title = c[4], source_url = c[5], href = c[6],
            content_revision = c[7]}
    end
    local out = {}
    for i, r in ipairs(rows) do
        local entries = by_rend[r[1]] or {}
        -- Same shape as a freshly built publication (infra/epub.lua), including its lookup maps.
        local to_href, to_spine = {}, {}
        for _, entry in ipairs(entries) do
            to_href[entry.chapter_key], to_spine[entry.chapter_key] = entry.href, entry.spine_index
        end
        out[i] = {rend_id = r[1], pub_id = r[2], book_id = r[3], revision = r[4], epub_path = r[5], title = r[6],
            book_title = r[7], author = r[8], source_url = r[9], created_at = r[10], kind = r[11],
            volume_key = r[12], pinned = r[13] == 1, is_active = r[14] == r[1], archived = r[15] == 1,
            completeness = "complete", entries = entries, chapter_to_href = to_href, chapter_to_spine = to_spine}
    end
    return out
end

function AccountDB:listPublications(book_id)
    if book_id ~= nil then return records_from(self, " AND r.book_id = ?", {tostring(book_id)}, false) end
    return records_from(self, "", {}, false)
end

function AccountDB:listArchivedPublications(book_id)
    if book_id ~= nil then
        return records_from(self, " AND r.archived = 1 AND r.book_id = ?", {tostring(book_id)}, true)
    end
    return records_from(self, " AND r.archived = 1", {}, true)
end

-- Looks up archived renditions too so an open EPUB archived by a background update remains tracked.
function AccountDB:findPublicationByPath(epub_path)
    local list, err = records_from(self, " AND r.epub_path = ?", {tostring(epub_path)}, true)
    if not list then return nil, err end
    return list[1]
end

function AccountDB:listPublicationBookIds()
    local rows, err = self.db:queryAll(
        "SELECT DISTINCT book_id FROM publication_renditions WHERE archived = 0 ORDER BY book_id;", {})
    if not rows then return nil, err end
    local out = {}
    for i = 1, #rows do out[i] = rows[i][1] end
    return out
end

-- Narrow query returning only sorted active rendition IDs for a logical family (0 chapter rows
-- hydrated), used by Download:enqueue / step preflight.
function AccountDB:listActiveFamilyRendIds(book_id, kind, volume_key)
    local sql, args
    if kind == "offline_volume" and type(volume_key) == "string" and volume_key ~= "" then
        sql = [[SELECT r.rend_id FROM publication_renditions r
                JOIN publications p ON p.pub_id = r.pub_id
                WHERE r.archived = 0 AND r.rend_id = p.active_rend_id
                  AND r.book_id = ? AND p.kind = 'offline_volume' AND p.volume_key = ?
                ORDER BY r.rend_id ASC;]]
        args = {tostring(book_id), volume_key}
    elseif kind == "offline_book" then
        sql = [[SELECT r.rend_id FROM publication_renditions r
                JOIN publications p ON p.pub_id = r.pub_id
                WHERE r.archived = 0 AND r.rend_id = p.active_rend_id
                  AND r.book_id = ? AND p.kind = 'offline_book'
                ORDER BY r.rend_id ASC;]]
        args = {tostring(book_id)}
    else
        return {}
    end
    local rows, err = self.db:queryAll(sql, args)
    if not rows then return nil, err end
    local out = {}
    for i = 1, #rows do out[i] = rows[i][1] end
    return out
end

local function family_gen_key(book_id, kind, volume_key)
    if kind == "offline_volume" and type(volume_key) == "string" and volume_key ~= "" then
        return "vol:" .. tostring(book_id) .. ":" .. volume_key
    elseif kind == "offline_book" then
        return "book:" .. tostring(book_id)
    end
    return nil
end

-- Durable monotonic completion generation per replacement family (bumped on every successful
-- family publication commit, including identical-rendition reuse).
function AccountDB:getFamilyGeneration(book_id, kind, volume_key)
    local fk = family_gen_key(book_id, kind, volume_key)
    if not fk then return 0 end
    local row, err = self.db:queryOne("SELECT gen FROM family_generations WHERE family_key = ?;", {fk})
    if err then return nil, err end
    return row and row[1] or 0
end

local function bump_family_gen(self, book_id, kind, volume_key)
    local fk = family_gen_key(book_id, kind, volume_key)
    if not fk then return true end
    return self.db:run([[INSERT INTO family_generations(family_key, gen) VALUES (?, 1)
        ON CONFLICT(family_key) DO UPDATE SET gen = gen + 1;]], fk)
end

local function file_size(path)
    local ok, lfs = pcall(require, "libs/libkoreader-lfs")
    if not ok then ok, lfs = pcall(require, "lfs") end
    if not ok or type(path) ~= "string" then return nil end
    return lfs.attributes(path, "size")
end

local function pub_identity(record)
    local kind = record.kind or "custom_selection"
    local volume_key = record.volume_key
    local pinned
    if record.pinned ~= nil then
        pinned = record.pinned == true
    else
        pinned = (kind == "offline_volume" or kind == "offline_book")
    end
    local pub_id = record.pub_id
    if type(pub_id) ~= "string" or pub_id == "" then
        local book_id = tostring(record.book_id)
        if kind == "online_chapter" and #(record.entries or {}) == 1 then
            pub_id = "ch:" .. book_id .. ":" .. short_id(tostring(record.entries[1].chapter_key))
        elseif kind == "offline_volume" then
            local vkey = tostring(volume_key or "default")
            pub_id = "vol:" .. book_id .. ":" .. short_id(vkey)
                .. (record.slice_key and (":" .. short_id(tostring(record.slice_key))) or "")
        elseif kind == "offline_book" then
            pub_id = "book:" .. book_id
                .. (record.slice_key and (":" .. short_id(tostring(record.slice_key))) or "")
        else
            local keys = {book_id}
            for i, entry in ipairs(record.entries or {}) do keys[i + 1] = tostring(entry.chapter_key) end
            pub_id = "sel:" .. book_id .. ":" .. short_id(table.concat(keys, "\n"))
        end
    end
    return pub_id, kind, volume_key, pinned
end

local function repair_active_renditions(self)
    local ok, e = self.db:run(
        "DELETE FROM publications WHERE pub_id NOT IN (SELECT pub_id FROM publication_renditions);")
    if not ok then return nil, e end
    return self.db:run([[UPDATE publications SET active_rend_id = (
            SELECT r.rend_id FROM publication_renditions r
            WHERE r.pub_id = publications.pub_id AND r.archived = 0
            ORDER BY r.created_at DESC, r.rowid DESC LIMIT 1)
        WHERE active_rend_id IS NULL
           OR active_rend_id NOT IN (SELECT rend_id FROM publication_renditions WHERE archived = 0);]])
end

-- Register a built EPUB. Registering a path again writes nothing when the record is the same
-- non-archived rendition (Rendition.signature) and is refused otherwise, except when opts.supersede
-- is the signature of the row currently registered there (observed stale because its file was gone).
-- When opts.replace_active is true (volume/book update), prior non-archived renditions of the same
-- logical pub_id are either archived (default, fail-closed) or deleted when opts.keep_archived(path, rend_id)
-- returns false; returns true, {deleted_paths = ..., archived_paths = ...}.
function AccountDB:commitPublication(record, opts)
    if type(record) ~= "table" or not record.book_id or type(record.epub_path) ~= "string"
        or type(record.entries) ~= "table" then
        return nil, {code = "INVALID_PUBLICATION", message = "invalid publication record", retryable = false}
    end
    local pub_id, kind, volume_key, pinned = pub_identity(record)
    local new_rend_id = "rend:" .. short_id(record.epub_path)
    local ok, info = self.db:transaction(function()
        local current, ce = records_from(self, " AND r.epub_path = ?", {record.epub_path}, true)
        if not current then return nil, ce end
        local existing = current[1]
        local skipped_upsert = false
        if existing then
            local have = Rendition.signature(existing)
            if have == Rendition.signature(record) then
                if existing.archived then
                    local uok, ue = self.db:run(
                        "UPDATE publication_renditions SET archived = 0 WHERE rend_id = ?;", existing.rend_id)
                    if not uok then return nil, ue end
                    uok, ue = self.db:run(
                        "UPDATE publications SET active_rend_id = ?, updated_at = ? WHERE pub_id = ?;",
                        existing.rend_id, self.clock(), existing.pub_id)
                    if not uok then return nil, ue end
                    pub_id, new_rend_id = existing.pub_id, existing.rend_id
                    skipped_upsert = true
                elseif opts and opts.replace_active then
                    local uok, ue = self.db:run(
                        "UPDATE publications SET active_rend_id = ?, updated_at = ? WHERE pub_id = ?;",
                        existing.rend_id, self.clock(), existing.pub_id)
                    if not uok then return nil, ue end
                    pub_id, new_rend_id = existing.pub_id, existing.rend_id
                    skipped_upsert = true
                else
                    return true
                end
            elseif not (opts and opts.supersede == have) then
                return nil, {code = "RENDITION_CONFLICT", retryable = false,
                    message = "该路径已登记为其他版本：" .. record.epub_path}
            else
                local dok, de = self.db:run("DELETE FROM publication_renditions WHERE rend_id = ?;", existing.rend_id)
                if not dok then return nil, de end
                dok, de = self.db:run(
                    "DELETE FROM publications WHERE pub_id = ? AND pub_id NOT IN (SELECT pub_id FROM publication_renditions);",
                    existing.pub_id)
                if not dok then return nil, de end
            end
        end
        if not skipped_upsert then
            local uok, ue = self:upsertPublication(
                {pub_id = pub_id, book_id = record.book_id, kind = kind, volume_key = volume_key, pinned = pinned},
                {rend_id = new_rend_id, revision = tostring(record.revision or ""),
                    epub_path = record.epub_path, title = record.title, book_title = record.book_title,
                    author = record.author, source_url = record.source_url,
                    -- Recorded once here, so storage totals never stat every EPUB on the UI thread.
                    epub_size = tonumber(record.epub_size) or file_size(record.epub_path)},
                record.entries)
            if not uok then return nil, ue end
        end
        if opts and opts.replace_active then
            local siblings, se = self.db:queryAll(
                "SELECT rend_id, epub_path FROM publication_renditions WHERE pub_id = ? AND rend_id != ? AND archived = 0;",
                {pub_id, new_rend_id})
            if not siblings then return nil, se end
            local deleted_paths, archived_paths = {}, {}
            for _, sib in ipairs(siblings) do
                local old_id, old_path = sib[1], sib[2]
                local archive = true
                if type(opts.keep_archived) == "function" then
                    archive = opts.keep_archived(old_path, old_id) ~= false
                end
                if archive then
                    local aok, ae = self.db:run(
                        "UPDATE publication_renditions SET archived = 1 WHERE rend_id = ?;", old_id)
                    if not aok then return nil, ae end
                    archived_paths[#archived_paths + 1] = old_path
                else
                    local dok, de = self.db:run(
                        "DELETE FROM publication_renditions WHERE rend_id = ?;", old_id)
                    if not dok then return nil, de end
                    deleted_paths[#deleted_paths + 1] = old_path
                end
            end
            return true, {deleted_paths = deleted_paths, archived_paths = archived_paths}
        end
        return true
    end)
    if ok then bump_pub_gen(self) end
    return ok, info
end

function AccountDB:archiveRenditions(rend_ids)
    local ok, err = self.db:transaction(function()
        for _, rend_id in ipairs(rend_ids or {}) do
            local uok, ue = self.db:run(
                "UPDATE publication_renditions SET archived = 1 WHERE rend_id = ?;", tostring(rend_id))
            if not uok then return nil, ue end
        end
        return repair_active_renditions(self)
    end)
    if ok then bump_pub_gen(self) end
    return ok, err
end

function AccountDB:purgeArchivedRendition(rend_id)
    local path, err = self.db:transaction(function()
        local row, qe = self.db:queryOne(
            "SELECT epub_path, archived FROM publication_renditions WHERE rend_id = ?;", {tostring(rend_id)})
        if qe then return nil, qe end
        if not row or row[2] ~= 1 then return false end
        local dok, de = self.db:run("DELETE FROM publication_renditions WHERE rend_id = ? AND archived = 1;",
            tostring(rend_id))
        if not dok then return nil, de end
        local rok, re = repair_active_renditions(self)
        if not rok then return nil, re end
        return row[1]
    end)
    if path then bump_pub_gen(self) end
    return path, err
end

-- Make the listed records the active library in one transaction: renditions not listed are either
-- archived (when in archive_paths, preserving .sdr/open files) or removed (caller unlinks files).
-- check(current) guards against concurrent changes; when it returns false nothing changes.
function AccountDB:replacePublications(records, check, archive_paths)
    local ok, err = self.db:transaction(function()
        local current, le = self:listPublications()
        if not current then return nil, le end
        if check and not check(current) then return false end
        local keep = {}
        for _, record in ipairs(records) do keep[record.epub_path] = true end
        for _, old in ipairs(current) do
            if not keep[old.epub_path] then
                local rok, re
                if archive_paths and archive_paths[old.epub_path] then
                    rok, re = self.db:run(
                        "UPDATE publication_renditions SET archived = 1 WHERE epub_path = ?;", old.epub_path)
                else
                    rok, re = self.db:run(
                        "DELETE FROM publication_renditions WHERE epub_path = ?;", old.epub_path)
                end
                if not rok then return nil, re end
            end
        end
        for i = #records, 1, -1 do
            local cok, ce = self:commitPublication(records[i])
            if not cok then return nil, ce end
        end
        return repair_active_renditions(self)
    end)
    if ok then bump_pub_gen(self) end
    return ok, err
end

-- Chapter blob metadata
function AccountDB:upsertChapterBlob(meta)
    local assets_json, ae = JsonFast.encode(meta.assets or {})
    if not assets_json then return nil, ae end
    return self.db:run(
        [[INSERT OR REPLACE INTO chapter_blobs_meta(
            book_id, chapter_key, content_revision, title, source_url, xhtml_path, assets_json, completeness, updated_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);]],
        tostring(meta.book_id),
        tostring(meta.chapter_key),
        tostring(meta.content_revision),
        tostring(meta.title or meta.chapter_key),
        meta.source_url,
        tostring(meta.xhtml_path),
        assets_json,
        tostring(meta.completeness or "complete"),
        math.floor(meta.updated_at or self.clock())
    )
end

function AccountDB:getChapterBlob(book_id, chapter_key, content_revision)
    local row, err
    if type(content_revision) == "string" and content_revision ~= "" then
        row, err = self.db:queryOne(
            [[SELECT content_revision, title, source_url, xhtml_path, assets_json, completeness, updated_at
              FROM chapter_blobs_meta WHERE book_id = ? AND chapter_key = ? AND content_revision = ?;]],
            {tostring(book_id), tostring(chapter_key), content_revision}
        )
    else
        row, err = self.db:queryOne(
            [[SELECT content_revision, title, source_url, xhtml_path, assets_json, completeness, updated_at
              FROM chapter_blobs_meta WHERE book_id = ? AND chapter_key = ?
              ORDER BY updated_at DESC, rowid DESC LIMIT 1;]],
            {tostring(book_id), tostring(chapter_key)}
        )
    end
    if err or not row then return nil, err end
    local assets, ae = JsonFast.decode(row[5])
    if ae then return nil, ae end
    return {
        book_id = tostring(book_id),
        chapter_key = tostring(chapter_key),
        content_revision = row[1],
        title = row[2],
        source_url = row[3],
        xhtml_path = row[4],
        assets = assets or {},
        completeness = row[6],
        updated_at = row[7],
    }
end

-- Download jobs. Services work with job objects (selected_chapters, completed/failed/attempts maps);
-- they are stored as one download_jobs row plus one download_job_items row per chapter, so a step
-- rewrites only the chapters it touched. Fields without a column travel in extra_json.
local JOB_COLUMNS = {job_id = true, book_id = true, book = true, dedup_id = true, catalog_revision = true,
    refresh = true, refresh_generation = true, state = true, image_policy = true, last_error = true, retry_at = true,
    publication = true, selected_chapters = true, completed = true, failed = true, attempts = true, account_key = true}

local function encode_or_nil(value)
    if value == nil then return nil end
    return JsonFast.encode(value)
end

local function upsert_item(self, job, ordinal, entry)
    local key = tostring(entry.chapter_key)
    local revision = job.completed and job.completed[key]
    local failed = job.failed and job.failed[key]
    local entry_json, ee = JsonFast.encode(entry)
    if not entry_json then return nil, ee end
    return self.db:run([[INSERT INTO download_job_items(job_id, ordinal, chapter_key, title, source_url, state,
            pinned_revision, attempts, last_error, entry_json) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(job_id, ordinal) DO UPDATE SET chapter_key = excluded.chapter_key, title = excluded.title,
            source_url = excluded.source_url, state = excluded.state, pinned_revision = excluded.pinned_revision,
            attempts = excluded.attempts, last_error = excluded.last_error, entry_json = excluded.entry_json;]],
        tostring(job.job_id), ordinal, key, tostring(entry.title or key), entry.source_url,
        revision and "DONE" or (failed and "FAILED" or "PENDING"), revision and tostring(revision) or nil,
        math.floor(tonumber(job.attempts and job.attempts[key]) or 0), failed and tostring(failed) or nil, entry_json)
end

-- Save a job. With dirty_keys (a set of chapter keys), only those chapters' items are written;
-- without it every item is rewritten. The job row is always written.
function AccountDB:saveDownloadJob(job, dirty_keys)
    if self.account_key and job.account_key and job.account_key ~= self.account_key then
        return nil, {code = "ACCOUNT_MISMATCH", message = "download job belongs to another account", retryable = false}
    end
    local extra = {}
    for k, v in pairs(job) do
        if not JOB_COLUMNS[k] and type(k) == "string" and k:sub(1, 1) ~= "_" then extra[k] = v end
    end
    local book_json, be = JsonFast.encode(job.book or {})
    if not book_json then return nil, be end
    local extra_json, xe = JsonFast.encode(extra)
    if not extra_json then return nil, xe end
    local result_json, re
    if job.publication ~= nil then
        result_json, re = encode_or_nil(job.publication)
        if not result_json then return nil, re end
    end
    local now = self.clock()
    return self.db:transaction(function()
        if dirty_keys then
            -- A partial save updates an existing job; it must not recreate one that was removed
            -- meanwhile (that would leave a job with only some of its chapters).
            local found, fe = self.db:queryOne("SELECT 1 FROM download_jobs WHERE job_id = ?;", {tostring(job.job_id)})
            if fe then return nil, fe end
            if not found then
                return nil, {code = "NOT_FOUND", message = "下载任务已被删除", retryable = false}
            end
        end
        local ok, e = self.db:run([[INSERT INTO download_jobs(job_id, book_id, book_json, dedup_id, catalog_revision,
                refresh, refresh_gen, state, image_policy, last_error, retry_at, result_json, extra_json,
                created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(job_id) DO UPDATE SET book_id = excluded.book_id, book_json = excluded.book_json,
                dedup_id = excluded.dedup_id, catalog_revision = excluded.catalog_revision, refresh = excluded.refresh,
                refresh_gen = excluded.refresh_gen, state = excluded.state, image_policy = excluded.image_policy,
                last_error = excluded.last_error, retry_at = excluded.retry_at, result_json = excluded.result_json,
                extra_json = excluded.extra_json, updated_at = excluded.updated_at;]],
            tostring(job.job_id), tostring(job.book_id), book_json, tostring(job.dedup_id or job.job_id),
            job.catalog_revision and tostring(job.catalog_revision) or nil, job.refresh and 1 or 0,
            math.floor(tonumber(job.refresh_generation) or 0), tostring(job.state or "QUEUED"),
            tostring(job.image_policy or "all"), job.last_error and tostring(job.last_error) or nil,
            job.retry_at and math.floor(job.retry_at) or nil, result_json, extra_json, now, now)
        if not ok then return nil, e end
        local entries = job.selected_chapters or {}
        if not dirty_keys then
            ok, e = self.db:run("DELETE FROM download_job_items WHERE job_id = ?;", tostring(job.job_id))
            if not ok then return nil, e end
        end
        for ordinal, entry in ipairs(entries) do
            if not dirty_keys or dirty_keys[tostring(entry.chapter_key)] then
                ok, e = upsert_item(self, job, ordinal, entry)
                if not ok then return nil, e end
            end
        end
        return true
    end)
end

-- Snapshot ONLY currently active non-archived renditions in a logical publication family so an
-- unrelated inactive sibling can never be swept by another rendition's overlap.
local function family_query(family)
    if family.kind == "offline_volume" and type(family.volume_key) == "string" and family.volume_key ~= "" then
        return " AND r.book_id = ? AND p.kind = 'offline_volume' AND p.volume_key = ? AND r.rend_id = p.active_rend_id",
            {tostring(family.book_id), family.volume_key}
    elseif family.kind == "offline_book" then
        return " AND r.book_id = ? AND p.kind = 'offline_book' AND r.rend_id = p.active_rend_id",
            {tostring(family.book_id)}
    end
    return nil, nil
end

local function family_overlaps(preexisting, incoming_ch)
    if type(incoming_ch) ~= "table" then return true end
    for _, old in ipairs(preexisting) do
        for _, entry in ipairs(old.entries or {}) do
            if incoming_ch[entry.chapter_key] then return true end
        end
    end
    return false
end

local function reconcile_family(self, family, preexisting, incoming_rend_ids)
    local deleted_paths, archived_paths = {}, {}
    if not preexisting or #preexisting == 0 then
        return {deleted_paths = deleted_paths, archived_paths = archived_paths}
    end
    if family.kind == "offline_volume" and not family_overlaps(preexisting, family.incoming_chapters) then
        return {deleted_paths = deleted_paths, archived_paths = archived_paths}
    end
    for _, old in ipairs(preexisting) do
        if not incoming_rend_ids[old.rend_id] then
            local archive = true
            if type(family.keep_archived) == "function" then
                archive = family.keep_archived(old.epub_path, old.rend_id) ~= false
            end
            if archive then
                local aok, ae = self.db:run(
                    "UPDATE publication_renditions SET archived = 1 WHERE rend_id = ?;", old.rend_id)
                if not aok then return nil, ae end
                archived_paths[#archived_paths + 1] = old.epub_path
            else
                local dok, de = self.db:run(
                    "DELETE FROM publication_renditions WHERE rend_id = ?;", old.rend_id)
                if not dok then return nil, de end
                deleted_paths[#deleted_paths + 1] = old.epub_path
            end
        end
    end
    local rok, re = repair_active_renditions(self)
    if not rok then return nil, re end
    return {deleted_paths = deleted_paths, archived_paths = archived_paths}
end

local function rend_id_sets_equal(preexisting, expected)
    local cur = {}
    local n_cur = 0
    for _, r in ipairs(preexisting or {}) do
        if not cur[r.rend_id] then cur[r.rend_id] = true; n_cur = n_cur + 1 end
    end
    local n_exp = 0
    local seen = {}
    for _, id in ipairs(expected or {}) do
        if not seen[id] then
            if not cur[id] then return false end
            seen[id] = true
            n_exp = n_exp + 1
        end
    end
    return n_cur == n_exp
end

-- Commit one download step: the touched items (job must still exist) and, for a finished job,
-- its publication(s) (one record or a list of capacity-sliced records), in one transaction.
function AccountDB:commitJobStep(job, dirty_keys, publication, publication_opts)
    local ok, info = self.db:transaction(function()
        local family_spec = type(publication_opts) == "table" and publication_opts.reconcile_family or nil
        local list = publication and (publication.epub_path and {publication} or publication) or nil
        local preexisting
        local isolated_vkey
        if list and family_spec then
            if family_spec.expected_gen ~= nil then
                local cur_gen, ge = self:getFamilyGeneration(family_spec.book_id, family_spec.kind, family_spec.volume_key)
                if cur_gen == nil then return nil, ge end
                if cur_gen ~= family_spec.expected_gen then
                    return nil, {code = "LIBRARY_CHANGED", retryable = false,
                        message = "离线书库已变化，请重新发起下载"}
                end
            end
            local fwhere, fargs = family_query(family_spec)
            if fwhere then
                local pe
                preexisting, pe = records_from(self, fwhere, fargs, false)
                if not preexisting then return nil, pe end
                -- Guard against stale resumed jobs overwriting a family that changed since enqueue.
                if type(family_spec.expected_rend_ids) == "table"
                    and not rend_id_sets_equal(preexisting, family_spec.expected_rend_ids) then
                    return nil, {code = "LIBRARY_CHANGED", retryable = false,
                        message = "离线书库已变化，请重新发起下载"}
                end
                -- Prevent a zero-overlap offline_volume from taking ownership of an unrelated
                -- existing family's pub_id/volume_key; normalize job & publications before saving.
                if family_spec.kind == "offline_volume" and #preexisting > 0
                    and not family_overlaps(preexisting, family_spec.incoming_chapters) then
                    local ch_keys = {}
                    for _, pub in ipairs(list) do
                        for _, entry in ipairs(pub.entries or {}) do
                            ch_keys[#ch_keys + 1] = tostring(entry.chapter_key)
                        end
                    end
                    isolated_vkey = tostring(family_spec.volume_key) .. ":sep:" .. short_id(table.concat(ch_keys, "\n"))
                    preexisting = nil
                end
            end
        end
        local job_to_save = job
        local pubs_to_commit = list
        if isolated_vkey and list then
            pubs_to_commit = {}
            for i, pub in ipairs(list) do
                local cp = {}
                for k, v in pairs(pub) do cp[k] = v end
                cp.volume_key = isolated_vkey
                cp.pub_id = nil
                pubs_to_commit[i] = cp
            end
            job_to_save = {}
            for k, v in pairs(job) do job_to_save[k] = v end
            job_to_save.volume_key = isolated_vkey
            if job.publications then job_to_save.publications = pubs_to_commit end
            if job.publication then job_to_save.publication = pubs_to_commit[1] end
        end
        local sok, se = self:saveDownloadJob(job_to_save, dirty_keys or {})
        if not sok then return nil, se end
        if pubs_to_commit then
            local deleted_paths, archived_paths = {}, {}
            local incoming_rend_ids = {}
            for i, commit_pub in ipairs(pubs_to_commit) do
                local opts
                if type(publication_opts) == "function" then
                    opts = publication_opts(commit_pub, i)
                elseif type(publication_opts) == "table" and publication_opts[i] ~= nil then
                    opts = publication_opts[i]
                elseif type(publication_opts) == "table" and type(publication_opts.opts_for) == "function" then
                    opts = publication_opts.opts_for(commit_pub, i)
                else
                    opts = publication_opts
                end
                local cok, cinfo = self:commitPublication(commit_pub, opts)
                if not cok then return nil, cinfo end
                incoming_rend_ids["rend:" .. short_id(commit_pub.epub_path)] = true
                if type(cinfo) == "table" then
                    for _, p in ipairs(cinfo.deleted_paths or {}) do deleted_paths[#deleted_paths + 1] = p end
                    for _, p in ipairs(cinfo.archived_paths or {}) do archived_paths[#archived_paths + 1] = p end
                end
            end
            if family_spec and preexisting then
                local finfo, fe = reconcile_family(self, family_spec, preexisting, incoming_rend_ids)
                if not finfo then return nil, fe end
                for _, p in ipairs(finfo.deleted_paths or {}) do deleted_paths[#deleted_paths + 1] = p end
                for _, p in ipairs(finfo.archived_paths or {}) do archived_paths[#archived_paths + 1] = p end
            end
            if family_spec then
                local bok, be = bump_family_gen(self, family_spec.book_id, family_spec.kind,
                    isolated_vkey or family_spec.volume_key)
                if not bok then return nil, be end
            end
            return true, {deleted_paths = deleted_paths, archived_paths = archived_paths}
        end
        return true
    end)
    if ok and publication then bump_pub_gen(self) end
    return ok, info
end

local function hydrate_jobs(self, rows, items)
    local by_job = {}
    for _, it in ipairs(items) do
        local list = by_job[it[1]]
        if not list then list = {}; by_job[it[1]] = list end
        list[#list + 1] = it
    end
    local out = {}
    for i, r in ipairs(rows) do
        local job, de = JsonFast.decode(r[13])
        if de then return nil, de end
        job = type(job) == "table" and job or {}
        local book, bde = JsonFast.decode(r[3])
        if bde then return nil, bde end
        job.job_id, job.book_id, job.book, job.dedup_id, job.catalog_revision = r[1], r[2], book or {}, r[4], r[5]
        job.refresh, job.refresh_generation, job.state, job.image_policy = r[6] == 1, r[7], r[8], r[9]
        job.last_error, job.retry_at, job.account_key = r[10], r[11], self.account_key
        if r[12] then
            local pub, pe = JsonFast.decode(r[12])
            if pe then return nil, pe end
            job.publication = pub
        end
        job.selected_chapters, job.completed, job.failed = {}, {}, {}
        for _, it in ipairs(by_job[r[1]] or {}) do
            local entry, ee = JsonFast.decode(it[6])
            if ee then return nil, ee end
            job.selected_chapters[#job.selected_chapters + 1] = entry
            if it[3] == "DONE" then job.completed[it[2]] = it[4] end
            if it[3] == "FAILED" and it[7] then job.failed[it[2]] = it[7] end
            if (tonumber(it[5]) or 0) > 0 then
                job.attempts = job.attempts or {}
                job.attempts[it[2]] = it[5]
            end
        end
        out[i] = job
    end
    return out
end

local JOB_SELECT = [[SELECT job_id, book_id, book_json, dedup_id, catalog_revision, refresh, refresh_gen, state,
    image_policy, last_error, retry_at, result_json, extra_json FROM download_jobs]]
local ITEM_SELECT = [[SELECT job_id, chapter_key, state, pinned_revision, attempts, entry_json, last_error
    FROM download_job_items]]

-- Jobs newest first, as the services expect them.
function AccountDB:listDownloadJobs()
    local rows, err = self.db:queryAll(JOB_SELECT .. " ORDER BY created_at DESC, rowid DESC;", {})
    if not rows then return nil, err end
    if #rows == 0 then return {} end
    local items, ie = self.db:queryAll(ITEM_SELECT .. " ORDER BY job_id, ordinal;", {})
    if not items then return nil, ie end
    return hydrate_jobs(self, rows, items)
end

function AccountDB:getDownloadJob(job_id)
    local rows, err = self.db:queryAll(JOB_SELECT .. " WHERE job_id = ?;", {tostring(job_id)})
    if not rows then return nil, err end
    if #rows == 0 then return nil end
    local items, ie = self.db:queryAll(ITEM_SELECT .. " WHERE job_id = ? ORDER BY ordinal;", {tostring(job_id)})
    if not items then return nil, ie end
    local jobs, he = hydrate_jobs(self, rows, items)
    if not jobs then return nil, he end
    return jobs[1]
end

-- Delete every job whose id is not in keep_ids (a set). Items go with their job.
function AccountDB:retainDownloadJobs(keep_ids)
    return self.db:transaction(function()
        local rows, err = self.db:queryAll("SELECT job_id FROM download_jobs;", {})
        if not rows then return nil, err end
        for _, r in ipairs(rows) do
            if not keep_ids[r[1]] then
                local ok, e = self.db:run("DELETE FROM download_jobs WHERE job_id = ?;", r[1])
                if not ok then return nil, e end
            end
        end
        return true
    end)
end

-- Chapter removal in one transaction: re-check the library and jobs with check(pubs, jobs), then
-- replace the publications (archiving any in archive_paths) and keep only the listed jobs.
function AccountDB:applyLibraryRemoval(records, keep_job_ids, check, archive_paths)
    local ok, err = self.db:transaction(function()
        local pubs, pe = self:listPublications()
        if not pubs then return nil, pe end
        local jobs, je = self:listDownloadJobs()
        if not jobs then return nil, je end
        if check and not check(pubs, jobs) then return false end
        local rok, re = self:replacePublications(records, nil, archive_paths)
        if not rok then return nil, re end
        rok, re = self:retainDownloadJobs(keep_job_ids)
        if not rok then return nil, re end
        return true
    end)
    if ok then bump_pub_gen(self) end
    return ok, err
end

function AccountDB:saveProgress(progress, outbox)
    local now = self.clock()
    return self.db:transaction(function()
        local ok1, e1 = self.db:run(
            [[INSERT OR REPLACE INTO progress(
                book_id, chapter_key, content_revision, rend_id, publication_rev,
                xpointer, paragraph_digest, chapter_fraction, spine_index, source_url,
                local_seq, updated_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);]],
            tostring(progress.book_id),
            tostring(progress.chapter_key),
            progress.content_revision,
            progress.rend_id,
            progress.publication_revision or progress.publication_rev,
            progress.xpointer,
            progress.paragraph_digest,
            progress.chapter_fraction,
            progress.spine_index and math.floor(progress.spine_index) or nil,
            progress.source_url,
            math.floor(progress.local_seq or 0),
            math.floor(progress.updated_at or now)
        )
        if not ok1 then return nil, e1 end

        if outbox then
            local ok2, e2 = self:saveOutbox(outbox)
            if not ok2 then return nil, e2 end
        end
        return true
    end)
end

function AccountDB:getProgress(book_id)
    local row, err = self.db:queryOne(
        [[SELECT book_id, chapter_key, content_revision, rend_id, publication_rev,
                 xpointer, paragraph_digest, chapter_fraction, spine_index, source_url,
                 local_seq, updated_at
          FROM progress WHERE book_id = ?;]],
        {tostring(book_id)}
    )
    if err or not row then return nil, err end
    return {
        book_id = row[1], chapter_key = row[2], content_revision = row[3], rend_id = row[4],
        publication_revision = row[5], xpointer = row[6], paragraph_digest = row[7],
        chapter_fraction = row[8], spine_index = row[9], source_url = row[10],
        local_seq = row[11], updated_at = row[12],
    }
end

function AccountDB:listProgress()
    local rows, err = self.db:queryAll(
        [[SELECT book_id, chapter_key, content_revision, rend_id, publication_rev,
                 xpointer, paragraph_digest, chapter_fraction, spine_index, source_url,
                 local_seq, updated_at
          FROM progress ORDER BY updated_at DESC;]], {}
    )
    if not rows then return nil, err end
    local out = {}
    for i = 1, #rows do
        local r = rows[i]
        out[i] = {
            book_id = r[1], chapter_key = r[2], content_revision = r[3], rend_id = r[4],
            publication_revision = r[5], xpointer = r[6], paragraph_digest = r[7],
            chapter_fraction = r[8], spine_index = r[9], source_url = r[10],
            local_seq = r[11], updated_at = r[12],
        }
    end
    return out
end

-- The most recently saved breakpoints whose chapter is still in a local EPUB, newest first (the
-- shelf's continue card reads a few). Progress is written with INSERT OR REPLACE, so rowid
-- follows save order across books and breaks equal-second ties.
function AccountDB:listRecentProgress(limit)
    local rows, err = self.db:queryAll(
        [[SELECT book_id, chapter_key, rend_id, publication_rev, updated_at
          FROM progress
          WHERE EXISTS (SELECT 1 FROM publication_renditions r JOIN rendition_chapters c ON c.rend_id = r.rend_id
                        WHERE r.book_id = progress.book_id AND r.archived = 0 AND c.chapter_key = progress.chapter_key)
          ORDER BY updated_at DESC, rowid DESC LIMIT ?;]], {math.max(1, math.floor(tonumber(limit) or 1))}
    )
    if not rows then return nil, err end
    local out = {}
    for i = 1, #rows do
        local r = rows[i]
        out[i] = {book_id = r[1], chapter_key = r[2], rend_id = r[3], publication_revision = r[4], updated_at = r[5]}
    end
    return out
end

-- Outbox & Sync base (preserves account_key ownership binding)
function AccountDB:saveOutbox(item)
    local acct = item.account_key or self.account_key
    if self.account_key and item.account_key and item.account_key ~= self.account_key then
        return nil, {code = "ACCOUNT_MISMATCH", message = "Outbox 紀錄帳號不符", retryable = false}
    end
    return self.db:run(
        [[INSERT OR REPLACE INTO sync_outbox(
            book_id, account_key, event_id, session_gen, chapter_key, source_url, local_seq,
            base_fingerprint, status, attempts, retry_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);]],
        tostring(item.book_id),
        acct,
        tostring(item.event_id),
        math.floor(item.session_generation or item.session_gen or 0),
        tostring(item.chapter_key),
        item.source_url,
        math.floor(item.local_seq or 0),
        item.base_remote_fingerprint or item.base_fingerprint,
        tostring(item.status or "pending"),
        math.floor(item.attempts or 0),
        item.retry_at and math.floor(item.retry_at) or nil
    )
end

function AccountDB:getOutbox(book_id)
    local row, err = self.db:queryOne(
        [[SELECT book_id, account_key, event_id, session_gen, chapter_key, source_url, local_seq,
                 base_fingerprint, status, attempts, retry_at
          FROM sync_outbox WHERE book_id = ?;]],
        {tostring(book_id)}
    )
    if err or not row then return nil, err end
    return {
        book_id = row[1], account_key = row[2] or self.account_key, event_id = row[3],
        session_generation = row[4], chapter_key = row[5], source_url = row[6],
        local_seq = row[7], base_remote_fingerprint = row[8], status = row[9],
        attempts = row[10], retry_at = row[11],
    }
end

function AccountDB:listOutbox()
    local rows, err = self.db:queryAll(
        [[SELECT book_id, account_key, event_id, session_gen, chapter_key, source_url, local_seq,
                 base_fingerprint, status, attempts, retry_at
          FROM sync_outbox ORDER BY book_id ASC;]], {}
    )
    if not rows then return nil, err end
    local out = {}
    for i = 1, #rows do
        local r = rows[i]
        out[i] = {
            book_id = r[1], account_key = r[2] or self.account_key, event_id = r[3],
            session_generation = r[4], chapter_key = r[5], source_url = r[6],
            local_seq = r[7], base_remote_fingerprint = r[8], status = r[9],
            attempts = r[10], retry_at = r[11],
        }
    end
    return out
end

function AccountDB:clearOutbox(book_id)
    return self.db:run("DELETE FROM sync_outbox WHERE book_id = ?;", tostring(book_id))
end

function AccountDB:saveSyncBase(base)
    return self.db:run(
        "INSERT OR REPLACE INTO sync_base(book_id, fingerprint, chapter_key, precision, confirmed_at) VALUES (?, ?, ?, ?, ?);",
        tostring(base.book_id),
        tostring(base.fingerprint or ""),
        tostring(base.chapter_key or ""),
        tostring(base.precision or "chapter"),
        base.confirmed_at and math.floor(base.confirmed_at) or self.clock()
    )
end

function AccountDB:getSyncBase(book_id)
    local row, err = self.db:queryOne(
        "SELECT book_id, fingerprint, chapter_key, precision, confirmed_at FROM sync_base WHERE book_id = ?;",
        {tostring(book_id)}
    )
    if err or not row then return nil, err end
    return {book_id = row[1], fingerprint = row[2], chapter_key = row[3], precision = row[4], confirmed_at = row[5]}
end

local function id_list(rows)
    local out = {}
    for i = 1, #rows do out[i] = rows[i][1] end
    return out
end

function AccountDB:listProgressBookIds()
    local rows, err = self.db:queryAll("SELECT book_id FROM progress ORDER BY book_id;", {})
    if not rows then return nil, err end
    return id_list(rows)
end

function AccountDB:listOutboxBookIds()
    local rows, err = self.db:queryAll("SELECT book_id FROM sync_outbox ORDER BY book_id;", {})
    if not rows then return nil, err end
    return id_list(rows)
end

-- Record one reading observation atomically: the next local_seq is derived from the stored progress
-- and the intent from the stored sync base, inside the same write transaction, so a concurrent
-- save cannot interleave. make_intent(progress, base) returns the outbox row (or nil for none).
function AccountDB:recordReading(position, make_intent)
    return self.db:transaction(function()
        local old, oe = self:getProgress(position.book_id)
        if oe then return nil, oe end
        local base, be = self:getSyncBase(position.book_id)
        if be then return nil, be end
        local p = {}
        for k, v in pairs(position) do p[k] = v end
        p.local_seq = tonumber(position.local_seq) or ((old and tonumber(old.local_seq) or 0) + 1)
        local ok, se = self:saveProgress(p, make_intent and make_intent(p, base or {}) or nil)
        if not ok then return nil, se end
        return p
    end)
end

-- Adopt `base` and clear the outbox in one transaction. With `expected`, only when the pending
-- outbox is still that exact intent (same local_seq and chapter); returns false when it changed.
function AccountDB:confirmSync(book_id, base, expected)
    return self.db:transaction(function()
        if expected then
            local cur, ce = self:getOutbox(book_id)
            if ce then return nil, ce end
            if not cur or cur.local_seq ~= expected.local_seq or cur.chapter_key ~= expected.chapter_key then
                return false
            end
        end
        local row = {book_id = book_id}
        for k, v in pairs(base) do row[k] = v end
        local ok, e = self:saveSyncBase(row)
        if not ok then return nil, e end
        ok, e = self:clearOutbox(book_id)
        if not ok then return nil, e end
        return true
    end)
end

-- Record a common base only while nothing is pending; returns false if an outbox exists.
function AccountDB:saveSyncBaseIfIdle(base)
    return self.db:transaction(function()
        local cur, ce = self:getOutbox(base.book_id)
        if ce then return nil, ce end
        if cur then return false end
        local ok, e = self:saveSyncBase(base)
        if not ok then return nil, e end
        return true
    end)
end

-- Page cache, search history, seen updates
function AccountDB:putCache(cache_key, kind, value, book_id, cached_at)
    local raw, ee = JsonFast.encode(value)
    if not raw then return nil, ee end
    local bid = book_id
    if bid == nil and type(value) == "table" and value.book_id ~= nil then bid = value.book_id end
    local cat_rev
    if tostring(kind) == "detail" and type(value) == "table"
        and type(value.catalog_revision) == "string" and value.catalog_revision ~= "" then
        cat_rev = value.catalog_revision
    end
    return self.db:run(
        "INSERT OR REPLACE INTO page_cache(cache_key, kind, book_id, catalog_revision, value_json, cached_at, byte_size) VALUES (?, ?, ?, ?, ?, ?, ?);",
        tostring(cache_key), tostring(kind), bid and tostring(bid) or nil, cat_rev,
        raw, math.floor(cached_at or self.clock()), #raw
    )
end

-- Narrow scalar lookup of the latest cached detail catalog_revision for book_id (0 JSON decoding).
function AccountDB:getCachedCatalogRevision(book_id)
    local row, err = self.db:queryOne(
        [[SELECT catalog_revision FROM page_cache
          WHERE kind = 'detail' AND book_id = ?
          ORDER BY cached_at DESC, rowid DESC LIMIT 1;]],
        {tostring(book_id)}
    )
    if err then return nil, err end
    return row and row[1] or nil
end

function AccountDB:getCache(cache_key)
    local row, err = self.db:queryOne(
        "SELECT value_json, cached_at, kind, book_id FROM page_cache WHERE cache_key = ?;",
        {tostring(cache_key)}
    )
    if err or not row then return nil, err end
    local val, de = JsonFast.decode(row[1])
    if de then return nil, de end
    return {value = val, fetched_at = row[2], cached_at = row[2], kind = row[3], book_id = row[4]}
end

-- Browsing pages only. Book details stay: offline reading resolves its catalog from them and
-- volume downloads compare their catalog revision with them.
function AccountDB:browseCacheStats()
    local row, err = self.db:queryOne(
        "SELECT COUNT(*), COALESCE(SUM(byte_size), 0) FROM page_cache WHERE kind <> 'detail';", {})
    if err then return nil, err end
    return {count = row and row[1] or 0, bytes = row and row[2] or 0}
end
-- Books with an active publication, split into pinned offline downloads and online preloads.
-- Active offline downloads (pinned) and online preloads: distinct books and EPUB bytes as
-- recorded at registration; `*_unknown` counts files whose size was not recorded.
function AccountDB:publicationHoldings()
    local rows, err = self.db:queryAll(
        [[SELECT p.pinned, COUNT(DISTINCT p.book_id), COALESCE(SUM(r.epub_size), 0),
                 SUM(CASE WHEN r.epub_size IS NULL THEN 1 ELSE 0 END)
          FROM publications p JOIN publication_renditions r ON r.rend_id = p.active_rend_id
          WHERE r.archived = 0 GROUP BY p.pinned;]], {})
    if not rows then return nil, err end
    local out = {pinned_books = 0, preload_books = 0, pinned_bytes = 0, preload_bytes = 0,
        pinned_unknown = 0, preload_unknown = 0}
    for _, r in ipairs(rows) do
        local k = tonumber(r[1]) == 1 and "pinned" or "preload"
        out[k .. "_books"], out[k .. "_bytes"], out[k .. "_unknown"] = r[2], r[3], r[4]
    end
    return out
end
function AccountDB:clearBrowseCache()
    return self.db:run("DELETE FROM page_cache WHERE kind <> 'detail';")
end

-- Tags of the books opened last, the most frequent first (ties: the more recently seen). SQLite reads the
-- one field: the catalogs next to it can hold a thousand entries each.
function AccountDB:frequentTags(limit)
    local rows, err = self.db:queryAll(
        [[SELECT json_extract(value_json, '$.tags') FROM page_cache
          WHERE kind = 'detail' ORDER BY cached_at DESC, rowid DESC LIMIT 20;]], {})
    if not rows then return nil, err end
    local count, order = {}, {}
    for i = 1, #rows do
        local tags = type(rows[i][1]) == "string" and JsonFast.decode(rows[i][1]) or nil
        for _, tag in ipairs(type(tags) == "table" and tags or {}) do
            if type(tag) == "string" and tag ~= "" and #tag <= 48 then
                if not count[tag] then order[#order + 1] = tag; count[tag] = {n = 0, at = #order} end
                count[tag].n = count[tag].n + 1
            end
        end
    end
    table.sort(order, function(a, b)
        if count[a].n ~= count[b].n then return count[a].n > count[b].n end
        return count[a].at < count[b].at
    end)
    for i = #order, math.max(0, tonumber(limit) or 12) + 1, -1 do order[i] = nil end
    return order
end
function AccountDB:getCacheEntry(cache_key)
    local entry, err = self:getCache(cache_key)
    if not entry then return nil, err end
    return {value = entry.value, fetched_at = entry.fetched_at}
end
function AccountDB:putCacheEntry(cache_key, kind, value, fetched_at)
    local ok, err = self:putCache(cache_key, kind, value, nil, fetched_at)
    if not ok or kind ~= "comments" then return ok, err end
    -- One entry per chapter whose comments were opened: only the latest ones are kept.
    return self.db:run([[DELETE FROM page_cache WHERE kind = 'comments' AND cache_key NOT IN (
        SELECT cache_key FROM page_cache WHERE kind = 'comments' ORDER BY cached_at DESC, rowid DESC LIMIT 40);]])
end

function AccountDB:setSearchHistory(list)
    return self.db:transaction(function()
        local ok, de = self.db:run("DELETE FROM search_history;")
        if not ok then return nil, de end
        local now = self.clock()
        local seen, ord = {}, 0
        for _, q in ipairs(list or {}) do
            if type(q) == "string" and #q > 0 and not seen[q] then
                seen[q] = true
                ord = ord + 1
                local iok, ie = self.db:run(
                    "INSERT INTO search_history(ordinal, query, updated_at) VALUES (?, ?, ?);",
                    ord, q, now
                )
                if not iok then return nil, ie end
            end
        end
        return true
    end)
end

function AccountDB:getSearchHistory()
    local rows, err = self.db:queryAll("SELECT query FROM search_history ORDER BY ordinal ASC;", {})
    if not rows then return nil, err end
    local out = {}
    for i = 1, #rows do out[i] = rows[i][1] end
    return out
end

function AccountDB:setSeenUpdate(book_id, marker)
    return self.db:run(
        "INSERT OR REPLACE INTO seen_updates(book_id, marker, updated_at) VALUES (?, ?, ?);",
        tostring(book_id), tostring(marker), self.clock()
    )
end

function AccountDB:getSeenUpdates()
    local rows, err = self.db:queryAll("SELECT book_id, marker FROM seen_updates;", {})
    if not rows then return nil, err end
    local out = {}
    for i = 1, #rows do out[rows[i][1]] = rows[i][2] end
    return out
end

return AccountDB
