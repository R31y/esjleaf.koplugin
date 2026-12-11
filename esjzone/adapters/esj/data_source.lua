-- ESJ Zone direct on-device implementation of the 4-port DataSource contract.
-- Encapsulates ESJ routes, HTML scraping, CookieJar, and visit_chapter history semantics
-- without exposing client.http or ESJ-specific URL layouts to upper layers.
local DataSource = require("esjzone.ports.data_source")
local Routes = require("esjzone.adapters.esj.routes")

local EsjDataSource = {}
EsjDataSource.__index = EsjDataSource

local function resolve_comment_path(target_ref)
    if type(target_ref) == "string" then
        return Routes.chapterKey(target_ref) or (Routes.bookID(target_ref) and Routes.detail(Routes.bookID(target_ref))) or Routes.path(target_ref)
    end
    if type(target_ref) == "table" then
        local ch = target_ref.chapter_key or target_ref.source_url
        if ch then
            local ck = Routes.chapterKey(ch)
            if ck then return ck end
        end
        if target_ref.book_id then
            local dp = Routes.detail(tostring(target_ref.book_id))
            if dp then return dp end
        end
        local canon = target_ref.canonical_url or target_ref.path
        if canon then
            local bid = Routes.bookID(canon)
            if bid then return Routes.detail(bid) end
            return Routes.path(canon)
        end
    end
    return nil
end

function EsjDataSource.new(opts)
    assert(type(opts) == "table" and opts.client, "EsjDataSource requires an ESJ client")
    local client = opts.client
    local source_id = opts.source_id or "esj"

    local self = setmetatable({
        _source_id = source_id,
        _client = client,
    }, EsjDataSource)

    self.catalog = {
        home = function(_)
            return client:home()
        end,
        list = function(_, filter, cursor)
            return client:list(filter, cursor)
        end,
        search = function(_, query, filter, cursor)
            if type(query) == "table" then
                return client:search(query.query, query, query.cursor or cursor)
            end
            return client:search(query, filter, cursor)
        end,
        detail = function(_, book_ref)
            local id = type(book_ref) == "table" and book_ref.book_id or book_ref
            return client:detail(id)
        end,
        favorites = function(_, cursor)
            local page = type(cursor) == "table" and cursor.page or cursor
            return client:favorites(page)
        end,
        setFavorite = function(_, book_ref, desired)
            local id = type(book_ref) == "table" and book_ref.book_id or book_ref
            return client:setFavorite(id, desired)
        end,
        comments = function(_, target_ref)
            local path = resolve_comment_path(target_ref)
            if not path then return nil, {code = "INVALID_PATH", message = "評論頁面不正確", retryable = false} end
            return client:comments(path)
        end,
        postComment = function(_, target_ref, body, reply_key)
            local path = resolve_comment_path(target_ref)
            if not path then return nil, {code = "INVALID_PATH", message = "評論頁面不正確", retryable = false} end
            return client:postComment(path, body, reply_key)
        end,
    }

    self.content = {
        fetchChapter = function(_, chapter_ref, fetch_opts)
            local o = {}
            for k, v in pairs(fetch_opts or {}) do o[k] = v end
            return client:chapter(chapter_ref, o)
        end,
        fetchAsset = function(_, asset_ref, fetch_opts)
            local url = type(asset_ref) == "table" and asset_ref.url or asset_ref
            return client:asset(url, fetch_opts)
        end,
    }

    self.progress = {
        listHistory = function(_, cursor)
            local page = type(cursor) == "table" and cursor.page or cursor
            return client:history(page)
        end,
        writeProgress = function(_, intent)
            if type(intent) ~= "table" or not (intent.source_url or intent.chapter_key) then
                return nil, {code = "INVALID_INTENT", message = "進度意圖缺少章節識別", retryable = false}
            end
            return client:visitChapter({
                chapter_key = intent.chapter_key,
                source_url = intent.source_url,
            })
        end,
    }

    self.session = {
        login = function(_, email, secret, login_opts)
            -- Client:login expects a strict boolean `remember`; a table is always truthy.
            local remember
            if type(login_opts) == "table" then
                remember = login_opts.remember == true
            else
                remember = login_opts == true
            end
            return client:login(email, secret, remember)
        end,
        importSession = function(_, cookie_header)
            return client:importSession(cookie_header)
        end,
        validate = function(_)
            return client:validateSession()
        end,
        logout = function(_)
            return client:logout()
        end,
        snapshot = function(_)
            return client:snapshot()
        end,
        restore = function(_, snap)
            return client:restore(snap)
        end,
        accountContext = function(_)
            local snap = client:snapshot()
            local acct = snap.account
            if not acct then return nil end
            return {
                source_id = source_id,
                account_key = acct.account_key,
                display_name = acct.display_name or acct.email,
                auth_state = acct.auth_state or "AUTHENTICATED",
                generation = snap.generation or 0,
            }
        end,
    }

    return DataSource.validate(self)
end

function EsjDataSource:sourceId()
    return self._source_id
end

function EsjDataSource:capabilities()
    local caps = self._client.capabilities or {}
    return {
        source_id = self._source_id,
        favorite_write = caps.favorite_write or "unknown",
        password_chapter = caps.password_chapter == "yes",
        anonymous_fetch = caps.anonymous_fetch == "yes",
        progress = {
            precision = "chapter",
            can_read = caps.history_read == "yes",
            can_write = caps.history_write == "visit_chapter",
            write_mechanism = caps.history_write or "unknown",
            readback_required = true,
            fetch_side_effect = caps.chapter_fetch_side_effect or "unknown",
            supports_cas = false,
        },
    }
end

return EsjDataSource
