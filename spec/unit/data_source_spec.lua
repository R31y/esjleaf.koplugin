local DataSource = require("esjzone.ports.data_source")
local EsjDataSource = require("esjzone.adapters.esj.data_source")
local Client = require("esjzone.adapters.esj.client")
local Http = require("esjzone.infra.http")
local Hash = require("esjzone.infra.hash")

return function(t)
    t.test("EsjDataSource satisfies DataSource contract around a REAL Client + fake HTTP", function()
        local seen_urls = {}
        local fake_http = Http.new{
            origin = "https://www.esjzone.cc",
            min_interval = 0,
            transport = function(req)
                seen_urls[#seen_urls + 1] = req.method .. " " .. req.url
                if req.url:find("/tags-", 1, true) or req.url:find("/list-", 1, true) then
                    return {status = 200, headers = {}, body = [[
                        <html><body>
                        <div class="card"><div class="card-title"><a href="/detail/42.html">異世界測試</a></div></div>
                        </body></html>
                    ]]}
                elseif req.url:find("/detail/42.html", 1, true) then
                    return {status = 200, headers = {}, body = [[
                        <html><body>
                        <div class="book-detail"><h2>異世界測試</h2></div>
                        <div id="chapterList"><a href="/forum/42/101.html">第1話</a></div>
                        <form class="commentEditor"><input name="data" value="d1"/></form>
                        <div class="comment" id="comment-1"><div class="comment-author">U1</div><div class="comment-text">評論1</div></div>
                        </body></html>
                    ]]}
                elseif req.url:find("/forum/42/101.html", 1, true) then
                    return {status = 200, headers = {}, body = [[
                        <html><body><h2>第1話</h2><div class="forum-content"><p>測試正文內容</p></div>
                        <form class="commentEditor"><input name="data" value="d2"/></form>
                        <div class="comment" id="comment-2"><div class="comment-author">U1</div><div class="comment-text">章評</div></div>
                        </body></html>
                    ]]}
                elseif req.url:find("img.example.com", 1, true) then
                    return {status = 200, headers = {["content-type"] = "image/png"}, body = "\137PNG\13\10\26\10fake"}
                end
                return {status = 404, headers = {}, body = ""}
            end,
        }
        -- Patch fetchAsset directly on fake_http to avoid real DNS in unit tests while keeping real Client:asset call!
        local asset_urls = {}
        fake_http.fetchAsset = function(_, url)
            asset_urls[#asset_urls + 1] = url
            return {body = "\137PNG\13\10\26\10fake", mime = "image/png"}
        end

        local client = Client.new{http = fake_http}
        client.account = {account_key = "acct-real", display_name = "U1", auth_state = "AUTHENTICATED"}
        client.generation = 5

        local ds = EsjDataSource.new{client = client}
        t.eq(ds:sourceId(), "esj")
        t.eq(ds.http, nil)

        -- Real Client:list(opts, cursor) & Client:search(query, opts, cursor) signature verification!
        local list_res, le = ds.catalog:list({category = 0, sort = 1}, 2)
        t.eq(le, nil)
        t.eq(#list_res.items, 1)
        t.ok(seen_urls[#seen_urls]:find("/list-01/2.html", 1, true))

        local search_res, se = ds.catalog:search("異世界", {category = 0, sort = 1}, 1)
        t.eq(se, nil)
        t.eq(#search_res.items, 1)
        t.ok(seen_urls[#seen_urls]:find("/tags-", 1, true))

        -- Real Client:comments resolves BOTH book DTO (book_id/canonical_url) AND full chapter source_url to site-relative path!
        local c_book, cbe = ds.catalog:comments({book_id = "42", canonical_url = "https://www.esjzone.cc/detail/42.html"})
        t.eq(cbe, nil)
        t.ok(c_book ~= nil)
        t.ok(seen_urls[#seen_urls]:find("/detail/42.html", 1, true))

        local c_ch, cce = ds.catalog:comments({source_url = "https://www.esjzone.cc/forum/42/101.html"})
        t.eq(cce, nil)
        t.ok(c_ch ~= nil)
        t.ok(seen_urls[#seen_urls]:find("/forum/42/101.html", 1, true))

        -- Real Client:asset(url, opts) invoked cleanly through content:fetchAsset!
        local asset, ae = ds.content:fetchAsset({url = "https://img.example.com/1.png"}, {max_bytes = 1024})
        t.eq(ae, nil)
        t.eq(asset.mime, "image/png")
        t.eq(asset_urls[1], "https://img.example.com/1.png")

        -- Real Client:chapter & visitChapter through content & progress ports!
        local ch, che = ds.content:fetchChapter({chapter_key = "/forum/42/101.html", source_url = "https://www.esjzone.cc/forum/42/101.html", title = "第1話"})
        t.eq(che, nil)
        t.ok(ch.xhtml:find("測試正文內容", 1, true))

        local wp, wpe = ds.progress:writeProgress({chapter_key = "/forum/42/101.html", source_url = "https://www.esjzone.cc/forum/42/101.html"})
        t.eq(wpe, nil)
        t.eq(wp, true)

        -- Account context & capabilities
        local ctx = ds.session:accountContext()
        t.eq(ctx.source_id, "esj")
        t.eq(ctx.account_key, "acct-real")
        t.eq(ctx.generation, 5)
        local caps = ds:capabilities()
        t.eq(caps.favorite_write, "unknown")
        t.eq(caps.progress.can_write, true)

        -- Streaming Hash.newSha256 matches one-shot Hash.sha256 across chunked feeds.
        local sh = Hash.newSha256()
        local big = string.rep("streaming-sha256-chunk-", 3000)
        sh:update(big:sub(1, 10000))
        sh:update(big:sub(10001, 40000))
        sh:update(big:sub(40001))
        t.eq(sh:finish(), Hash.sha256(big))

        -- A configured DataSource is authoritative: a missing snapshot fails closed in Sync.
        local Sync = require("esjzone.services.sync")
        local blind = {session = {snapshot = function() return nil end}, progress = {}}
        local s = Sync.new{store = {}, data_source = blind, account_key = "acct-real", generation = 5}
        local obs, oerr = s:observe{book_id = "42", chapter_key = "/forum/42/101.html"}
        t.eq(obs, nil)
        t.eq(oerr.code, "ACCOUNT_CHANGED")

        -- A configured port's write denial holds on the reading-triggered syncBook path too:
        -- zero writes, and the local outbox stays intact.
        local mem = {}
        local mstore = {
            get = function(_, k, d) local v = mem[k]; if v == nil then return d end; return v end,
            put = function(_, k, v) mem[k] = v; return true end,
            remove = function(_, k) mem[k] = nil; return true end,
        }
        local writes, reads = 0, 0
        local denying = {
            capabilities = function() return {progress = {can_write = false}} end,
            session = {snapshot = function() return {generation = 1, account = {account_key = "acct-d", auth_state = "AUTHENTICATED"}} end},
            progress = {
                -- First read: remote behind (forces upload). Any later read would already MATCH the
                -- intent (e.g. another device moved it): a denial must still not clear the outbox.
                listHistory = function()
                    reads = reads + 1
                    return {items = {{book_id = "42", chapter_key = reads == 1 and "/forum/42/1.html" or "/forum/42/2.html"}}}
                end,
                writeProgress = function() writes = writes + 1; return true end,
            },
        }
        local ds_sync = Sync.new{store = mstore, data_source = denying, account_key = "acct-d", generation = 1}
        assert(ds_sync:observe{book_id = "42", chapter_key = "/forum/42/2.html", local_seq = 3})
        local synced, serr = ds_sync:syncBook("42")
        t.eq(synced, nil)
        t.eq(serr.code, "SYNC_UNVERIFIED")
        t.eq(writes, 0)
        t.eq(reads, 1)
        t.ok(mem["outbox/42"] ~= nil)

        -- Incomplete backend adapter rejected by DataSource.validate.
        local ok_bad = pcall(DataSource.validate, {sourceId = function() return "bad" end, capabilities = function() return {} end})
        t.eq(ok_bad, false)
    end)
end
