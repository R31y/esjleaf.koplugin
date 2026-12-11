-- Per-account SQLite repository (<data>/esjzone/accounts/<account_key>/account.sqlite3).
-- Single-writer transactional store for logical publications, immutable renditions,
-- chapter mappings, per-chapter download items, atomic progress+outbox, sync_base,
-- page cache, search history, and account-scoped seen updates.
local Db = require("esjzone.infra.db")
local JsonFast = require("esjzone.infra.json_fast")
local Hash = require("esjzone.infra.hash")

local AccountDB = {}
AccountDB.__index = AccountDB

AccountDB.APP_ID = 0x45534A41 -- "ESJA"
AccountDB.SCHEMA_VERSION = 1

-- Typed methods callable directly on an account SqlStore (see infra/sql_store.lua).
AccountDB.STORE_METHODS = {
    getProgress = true, saveProgress = true, listProgressBookIds = true, recordReading = true,
    getOutbox = true, saveOutbox = true, clearOutbox = true, listOutboxBookIds = true,
    getSyncBase = true, saveSyncBase = true, saveSyncBaseIfIdle = true, confirmSync = true,
    getChapterBlob = true, upsertChapterBlob = true,
    listPublications = true, findPublicationByPath = true, listPublicationBookIds = true,
    commitPublication = true, replacePublications = true,
}

local SCHEMA_SQL = [[
CREATE TABLE IF NOT EXISTS kv (
    key        TEXT PRIMARY KEY,
    value_json TEXT NOT NULL,
    updated_at INTEGER NOT NULL
);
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
    PRIMARY KEY (book_id, chapter_key)
);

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
    cache_key  TEXT PRIMARY KEY,
    kind       TEXT NOT NULL,
    book_id    TEXT,
    value_json TEXT NOT NULL,
    cached_at  INTEGER NOT NULL,
    byte_size  INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_page_cache_kind ON page_cache(kind, cached_at);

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

    return setmetatable({db = db, account_key = owner[1], clock = opts.clock or os.time}, AccountDB)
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

-- Publication records as the services use them: one record per EPUB file (a rendition), with its
-- chapter entries in spine order. Records are listed newest first.
local REND_COLUMNS = [[r.rend_id, r.pub_id, r.book_id, r.revision, r.epub_path, r.title, r.book_title, r.author,
    r.source_url, r.created_at]]

local function short_id(value) return Hash.sha256(value):sub(1, 32) end

local function records_from(self, where, args)
    local rows, err = self.db:queryAll("SELECT " .. REND_COLUMNS .. " FROM publication_renditions r WHERE r.archived = 0"
        .. where .. " ORDER BY r.created_at DESC, r.rowid DESC;", args)
    if not rows then return nil, err end
    if #rows == 0 then return {} end
    local chapters, ce = self.db:queryAll([[SELECT c.rend_id, c.spine_index, c.chapter_key, c.title, c.source_url, c.href,
            c.content_revision FROM rendition_chapters c JOIN publication_renditions r ON r.rend_id = c.rend_id
            WHERE r.archived = 0]] .. where .. " ORDER BY c.rend_id, c.spine_index;", args)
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
        out[i] = {rend_id = r[1], pub_id = r[2], book_id = r[3], revision = r[4], epub_path = r[5], title = r[6],
            book_title = r[7], author = r[8], source_url = r[9], created_at = r[10], completeness = "complete",
            entries = by_rend[r[1]] or {}}
    end
    return out
end

function AccountDB:listPublications(book_id)
    if book_id ~= nil then return records_from(self, " AND r.book_id = ?", {tostring(book_id)}) end
    return records_from(self, "", {})
end

function AccountDB:findPublicationByPath(epub_path)
    local list, err = records_from(self, " AND r.epub_path = ?", {tostring(epub_path)})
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

-- Register a built EPUB. Idempotent per file path. The logical publication is the book's chapter
-- selection, so rebuilding the same selection adds a new rendition to the same publication.
function AccountDB:commitPublication(record)
    if type(record) ~= "table" or not record.book_id or type(record.epub_path) ~= "string"
        or type(record.entries) ~= "table" then
        return nil, {code = "INVALID_PUBLICATION", message = "invalid publication record", retryable = false}
    end
    local existing, xe = self.db:queryOne("SELECT rend_id FROM publication_renditions WHERE epub_path = ?;",
        {record.epub_path})
    if xe then return nil, xe end
    if existing then return true end
    local keys = {tostring(record.book_id)}
    for i, entry in ipairs(record.entries) do keys[i + 1] = tostring(entry.chapter_key) end
    return self:upsertPublication(
        {pub_id = "sel:" .. tostring(record.book_id) .. ":" .. short_id(table.concat(keys, "\n")),
            book_id = record.book_id, kind = "custom_selection"},
        {rend_id = "rend:" .. short_id(record.epub_path), revision = tostring(record.revision or ""),
            epub_path = record.epub_path, title = record.title, book_title = record.book_title, author = record.author,
            source_url = record.source_url},
        record.entries)
end

-- Make the listed records the whole library in one transaction: renditions not listed are removed
-- (their EPUB files are the caller's to delete), new ones are registered. check(current) guards
-- against concurrent changes; when it returns false nothing changes and false is returned.
function AccountDB:replacePublications(records, check)
    return self.db:transaction(function()
        local current, le = self:listPublications()
        if not current then return nil, le end
        if check and not check(current) then return false end
        local keep = {}
        for _, record in ipairs(records) do keep[record.epub_path] = true end
        for _, old in ipairs(current) do
            if not keep[old.epub_path] then
                local ok, e = self.db:run("DELETE FROM publication_renditions WHERE epub_path = ?;", old.epub_path)
                if not ok then return nil, e end
            end
        end
        for i = #records, 1, -1 do
            local ok, e = self:commitPublication(records[i])
            if not ok then return nil, e end
        end
        local ok, e = self.db:run(
            "DELETE FROM publications WHERE pub_id NOT IN (SELECT pub_id FROM publication_renditions);")
        if not ok then return nil, e end
        return true
    end)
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

function AccountDB:getChapterBlob(book_id, chapter_key)
    local row, err = self.db:queryOne(
        [[SELECT content_revision, title, source_url, xhtml_path, assets_json, completeness, updated_at
          FROM chapter_blobs_meta WHERE book_id = ? AND chapter_key = ?;]],
        {tostring(book_id), tostring(chapter_key)}
    )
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

-- Download jobs & per-chapter items (uses ON CONFLICT DO UPDATE so state-only updates
-- with items == nil NEVER cascade-delete existing download_job_items!).
function AccountDB:upsertDownloadJob(job, items)
    local now = self.clock()
    local book_json, be = JsonFast.encode(job.book or {})
    if not book_json then return nil, be end
    return self.db:transaction(function()
        local ok1, e1 = self.db:run(
            [[INSERT INTO download_jobs(
                job_id, book_id, book_json, pub_kind, volume_key, dedup_id, catalog_revision,
                refresh, refresh_gen, state, image_policy, last_error, retry_at, result_rend_id,
                created_at, updated_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(job_id) DO UPDATE SET
                book_id = excluded.book_id,
                book_json = excluded.book_json,
                pub_kind = excluded.pub_kind,
                volume_key = excluded.volume_key,
                dedup_id = excluded.dedup_id,
                catalog_revision = excluded.catalog_revision,
                refresh = excluded.refresh,
                refresh_gen = excluded.refresh_gen,
                state = excluded.state,
                image_policy = excluded.image_policy,
                last_error = excluded.last_error,
                retry_at = excluded.retry_at,
                result_rend_id = excluded.result_rend_id,
                updated_at = excluded.updated_at;]],
            tostring(job.job_id),
            tostring(job.book_id),
            book_json,
            tostring(job.pub_kind or "custom_selection"),
            job.volume_key,
            tostring(job.dedup_id or job.job_id),
            job.catalog_revision,
            job.refresh and 1 or 0,
            math.floor(job.refresh_gen or 0),
            tostring(job.state or "QUEUED"),
            tostring(job.image_policy or "all"),
            job.last_error,
            job.retry_at and math.floor(job.retry_at) or nil,
            job.result_rend_id,
            math.floor(job.created_at or now),
            math.floor(job.updated_at or now)
        )
        if not ok1 then return nil, e1 end

        if items then
            local ok2, e2 = self.db:run("DELETE FROM download_job_items WHERE job_id = ?;", tostring(job.job_id))
            if not ok2 then return nil, e2 end
            for idx, it in ipairs(items) do
                local ok3, e3 = self.db:run(
                    [[INSERT INTO download_job_items(
                        job_id, ordinal, chapter_key, title, source_url, state, pinned_revision, attempts, last_error
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);]],
                    tostring(job.job_id),
                    math.floor(it.ordinal or idx),
                    tostring(it.chapter_key),
                    tostring(it.title or it.chapter_key),
                    it.source_url,
                    tostring(it.state or "PENDING"),
                    it.pinned_revision,
                    math.floor(it.attempts or 0),
                    it.last_error
                )
                if not ok3 then return nil, e3 end
            end
        end
        return true
    end)
end

-- Narrow state transition: touches ONLY state/last_error/retry_at/updated_at (and result_rend_id
-- when explicitly provided). Book metadata, refresh settings, and items are never rewritten.
function AccountDB:updateJobState(job_id, patch)
    patch = patch or {}
    if type(patch.state) ~= "string" or #patch.state == 0 then
        return nil, {code = "INVALID_STATE", message = "下載任務狀態不可為空", retryable = false}
    end
    local ok, err = self.db:run(
        [[UPDATE download_jobs
          SET state = ?, last_error = ?, retry_at = ?, updated_at = ?,
              result_rend_id = COALESCE(?, result_rend_id)
          WHERE job_id = ?;]],
        patch.state, patch.last_error,
        patch.retry_at and math.floor(patch.retry_at) or nil,
        math.floor(patch.updated_at or self.clock()),
        patch.result_rend_id, tostring(job_id)
    )
    if not ok then return nil, err end
    local row, re = self.db:queryOne("SELECT changes();", {})
    if re then return nil, re end
    if not row or row[1] ~= 1 then
        return nil, {code = "NOT_FOUND", message = "找不到下載任務：" .. tostring(job_id), retryable = false}
    end
    return true
end

function AccountDB:nextPendingJobItem(job_id)
    local row, err = self.db:queryOne(
        [[SELECT ordinal, chapter_key, title, source_url, state, pinned_revision, attempts, last_error
          FROM download_job_items WHERE job_id = ? AND state IN ('PENDING', 'RETRY_WAIT', 'WAITING_PASSWORD')
          ORDER BY ordinal ASC LIMIT 1;]],
        {tostring(job_id)}
    )
    if err or not row then return nil, err end
    return {
        ordinal = row[1], chapter_key = row[2], title = row[3], source_url = row[4],
        state = row[5], pinned_revision = row[6], attempts = row[7], last_error = row[8],
    }
end

function AccountDB:markJobItemState(job_id, ordinal, state, pinned_revision, last_error)
    return self.db:run(
        [[UPDATE download_job_items
          SET state = ?, pinned_revision = COALESCE(?, pinned_revision),
              attempts = attempts + 1, last_error = ?
          WHERE job_id = ? AND ordinal = ?;]],
        tostring(state), pinned_revision, last_error, tostring(job_id), math.floor(ordinal)
    )
end

function AccountDB:listDownloadJobs()
    local rows, err = self.db:queryAll(
        [[SELECT job_id, book_id, book_json, pub_kind, volume_key, dedup_id, catalog_revision,
                 refresh, refresh_gen, state, image_policy, last_error, retry_at, result_rend_id,
                 created_at, updated_at
          FROM download_jobs ORDER BY created_at DESC;]], {}
    )
    if not rows then return nil, err end
    local out = {}
    for i = 1, #rows do
        local r = rows[i]
        local book, be = JsonFast.decode(r[3])
        if be then return nil, be end
        local items, ie = self.db:queryAll(
            [[SELECT ordinal, chapter_key, title, source_url, state, pinned_revision, attempts, last_error
              FROM download_job_items WHERE job_id = ? ORDER BY ordinal ASC;]],
            {r[1]}
        )
        if not items then return nil, ie end
        local list = {}
        for j = 1, #items do
            local it = items[j]
            list[j] = {
                ordinal = it[1], chapter_key = it[2], title = it[3], source_url = it[4],
                state = it[5], pinned_revision = it[6], attempts = it[7], last_error = it[8],
            }
        end
        out[i] = {
            job_id = r[1], book_id = r[2], book = book or {}, pub_kind = r[4], volume_key = r[5],
            dedup_id = r[6], catalog_revision = r[7], refresh = r[8] == 1, refresh_gen = r[9],
            state = r[10], image_policy = r[11], last_error = r[12], retry_at = r[13],
            result_rend_id = r[14], created_at = r[15], updated_at = r[16], items = list,
        }
    end
    return out
end

-- Atomic progress + optional outbox commit (eliminates crash split between progress and outbox)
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
    return self.db:run(
        "INSERT OR REPLACE INTO page_cache(cache_key, kind, book_id, value_json, cached_at, byte_size) VALUES (?, ?, ?, ?, ?, ?);",
        tostring(cache_key), tostring(kind), book_id and tostring(book_id) or nil,
        raw, math.floor(cached_at or self.clock()), #raw
    )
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

-- Generic keyed records (JSON values) for state without a dedicated table yet.
-- With max_bytes, an oversized value is reported (TOO_LARGE) without loading it into memory.
function AccountDB:getKv(key, max_bytes)
    max_bytes = math.floor(tonumber(max_bytes) or 2147483647)
    local row, err = self.db:queryOne(
        "SELECT CASE WHEN length(CAST(value_json AS BLOB)) <= ? THEN value_json END FROM kv WHERE key = ?;",
        {max_bytes, tostring(key)})
    if err then return nil, err end
    if not row then return nil end
    if row[1] == nil then return nil, {code = "TOO_LARGE", message = "record exceeds " .. tostring(max_bytes) .. " bytes"} end
    return row[1]
end

function AccountDB:putKv(key, value_json)
    return self.db:run(
        "INSERT INTO kv(key, value_json, updated_at) VALUES (?, ?, ?) ON CONFLICT(key) DO UPDATE SET value_json = excluded.value_json, updated_at = excluded.updated_at;",
        tostring(key), value_json, self.clock()
    )
end

-- Keys starting with `prefix`, sorted. substr() compares bytes, so LIKE wildcards in keys are inert.
function AccountDB:listKvKeys(prefix)
    prefix = tostring(prefix or "")
    local rows, err = self.db:queryAll("SELECT key FROM kv WHERE substr(key, 1, ?) = ? ORDER BY key;", {#prefix, prefix})
    if not rows then return nil, err end
    local out = {}
    for i = 1, #rows do out[i] = rows[i][1] end
    return out
end

function AccountDB:removeKv(key)
    return self.db:run("DELETE FROM kv WHERE key = ?;", tostring(key))
end

return AccountDB
