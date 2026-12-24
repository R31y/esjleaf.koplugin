return function(t)
    local Routes=require("esjleaf.adapters.esj.routes")
    local Jar=require("esjleaf.infra.cookiejar")
    local Http=require("esjleaf.infra.http")
    local Client=require("esjleaf.adapters.esj.client")
    local Parser=require("esjleaf.adapters.esj.parsers.pages")
    local Sync=require("esjleaf.services.sync")
    t.test("Account hashing matches SHA256 vectors",function()
        local hash=require("esjleaf.adapters.esj.sha256")
        t.eq(hash(""),"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        t.eq(hash("abc"),"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    end)
    local profile='<html><a href="/my/logout">退出</a><span class="user-name">合成帳號</span><input id="reg-email" value="fake@example.invalid" /></html>'
    local function history(chapter)
        return '<div class="sidebar"><a href="/detail/999.html">不可誤收</a></div><div class="table-responsive"><table><tr><td class="product-title"><a href="/detail/42.html">合成作品</a></td><td class="book-ep"><a href="/forum/99/'..chapter..'.html">合成章節</a></td></tr></table></div>'
    end
    local MemoryStore=require("spec.helpers.memory_store")
    t.test("Unicode search and route boundaries",function()
        t.eq(Routes.search("中文 #&",{},2),"/tags-01/%E4%B8%AD%E6%96%87%20%23%26/2.html")
        t.eq(Routes.bookID("https://evil.invalid/detail/42.html"),nil)
        t.eq(Routes.chapterKey("/forum/99/1.html"),"/forum/99/1.html")
        t.eq(Routes.path("https://www.esjzone.cc.evil.invalid/my/view"),nil)
        t.eq(Routes.path("//evil.invalid/my/view"),nil)
    end)
    t.test("Cookie repeated headers, expiry and path boundaries",function()
        local jar=Jar.new()
        jar:receive({["set-cookie"]="a=one; Path=/; Secure, b=two; Path=/my; Secure; Expires=Wed, 21 Oct 2037 07:28:00 GMT"},"www.esjzone.cc","/my/login")
        t.eq(jar:header("www.esjzone.cc","/my/view",true),"b=two; a=one")
        t.eq(jar:header("www.esjzone.cc","/myth",true),"a=one")
        t.eq(jar:header("evil.invalid","/my",true),"")
        t.eq(jar:header("www.esjzone.cc","/my",false),"")
        jar:set("a=; Max-Age=0; Path=/","www.esjzone.cc","/",os.time())
        t.eq(jar:header("www.esjzone.cc","/",true),"")
        local restored=Jar.new(jar:snapshot()); t.eq(restored:header("www.esjzone.cc","/my",true),"b=two")
    end)
    t.test("TLS DNS SAN matching is strict",function()
        t.ok(Http.hostnameMatches("www.esjzone.cc",{"*.esjzone.cc"}))
        t.ok(not Http.hostnameMatches("a.b.esjzone.cc",{"*.esjzone.cc"}))
        t.ok(not Http.hostnameMatches("esjzone.cc",{"*.esjzone.cc"}))
        t.ok(not Http.hostnameMatches("www.esjzone.cc",{"*.cc"}))
        t.ok(not Http.hostnameMatches("www.esjzone.cc",{"www.esjzone.cc\0.evil"}))
    end)
    t.test("Asset SSRF address gate",function()
        for _,ip in ipairs({"127.0.0.1","10.0.0.1","172.16.0.1","192.168.1.1","169.254.1.1","100.100.100.100","::1","::ffff:127.0.0.1","fe80::1"}) do t.ok(not Http.isPublicAddress(ip)) end
        t.ok(Http.isPublicAddress("8.8.8.8")); t.ok(Http.isPublicAddress("2606:4700::1111"))
    end)
    t.test("Redirects never forward credentials across origin",function()
        local calls=0
        local http=Http.new{transport=function() calls=calls+1; return {status=302,body="",headers={location="https://evil.invalid/"}} end}
        local _,e=http:request{path="/my/profile.html",headers={Authorization="synthetic-secret"}}
        t.eq(e.code,"REDIRECT_REJECTED"); t.eq(calls,1)
    end)
    t.test("Anonymous request has no account cookies",function()
        local captured
        local http=Http.new{transport=function(o) captured=o; return {status=200,body="ok",headers={}} end}
        http.jar:set("auth=fake; Path=/; Secure","www.esjzone.cc","/")
        t.ok(http:request{path="/forum/99/1.html",anonymous=true})
        t.eq(captured.headers.Cookie,nil)
    end)
    t.test("Cloudflare normal script is not a challenge",function()
        local html='<html><script src="/cdn-cgi/challenge-platform/cf-chl-foo"></script>normal</html>'
        local http=Http.new{transport=function() return {status=200,body=html,headers={}} end}
        t.ok(http:request{path="/"})
        http.transport=function() return {status=403,body='<title>Just a moment...</title><form id="challenge-form">cf-chl-</form>',headers={}} end
        local _,e=http:request{path="/"}; t.eq(e.code,"CHALLENGE_REQUIRED")
    end)
    t.test("HTTP 200 is not proof of account identity",function()
        local account=Parser.profile(profile); t.ok(account.account_key:match("^acct%-%x+$"))
        local _,e=Parser.profile('<html><a href="/my/login">登入</a></html>'); t.eq(e.code,"AUTH_REQUIRED")
        _,e=Parser.shelf('<script>location.href="/my/login";</script>',"history"); t.eq(e.code,"AUTH_REQUIRED")
    end)
    t.test("History is scoped to rows and preserves book/forum distinction",function()
        local page=assert(Parser.shelf(history("7"),"history"))
        t.eq(#page.items,1); t.eq(page.items[1].book_id,"42"); t.eq(page.items[1].chapter_key,"/forum/99/7.html")
        t.eq(page.items[1].fingerprint,"/forum/99/7.html")
        local empty=assert(Parser.shelf('<div class="table-responsive">尚無觀看記錄</div>',"history")); t.eq(#empty.items,0)
        local _,e=Parser.shelf('<div class="table-responsive">unexpected markup</div>',"history"); t.eq(e.code,"PARSE_CHANGED")
    end)
    t.test("Detail deduplicates stable URLs and preserves external state",function()
        local html='<div class="book-detail"><h2>合成作品</h2></div><div id="chapterList"><details><summary>卷一</summary><a href="/forum/99/7.html">同名</a><a href="/forum/99/7.html">重複</a><a href="https://external.invalid/a">外鏈</a></details></div>'
        local b=assert(Parser.detail(html,"42")); t.eq(#b.entries,2)
        t.eq(b.entries[1].chapter_key,"/forum/99/7.html"); t.eq(b.entries[2].kind,"external"); t.eq(b.entries[1].volume_title,"卷一")
    end)
    t.test("Chapter sanitizer retains ruby/pre and rejects scripts/events",function()
        local html='<h2>章一</h2><div class="forum-content"><p onclick="steal()">甲 &amp; 乙<ruby>字<rt>zi</rt></ruby></p><script>secret()</script><iframe src="x">secret2</iframe><pre> A\n B</pre><img data-src="https://images.invalid/x.png" onerror="steal()"></div>'
        local c=assert(Parser.chapter(html,{chapter_key="/forum/99/7.html",title="章一"}))
        t.ok(c.xhtml:find("<ruby>",1,true)); t.ok(c.xhtml:find(" A\n B",1,true)); t.ok(not c.xhtml:find("steal",1,true)); t.ok(not c.xhtml:find("secret",1,true))
        t.eq(#c.asset_refs,1); t.eq(c.completeness,"pending_assets")
    end)
    t.test("Password and missing content are explicit errors",function()
        local _,e=Parser.chapter('<div class="forum-content"><span id="oops"></span><input id="pw" name="pw"><button class="btn-send-pw">送出</button></div>',{})
        t.eq(e.code,"PASSWORD_REQUIRED")
        _,e=Parser.chapter('<html>not a chapter</html>',{}); t.eq(e.code,"PARSE_CHANGED")
    end)
    t.test("Unsupported illustrations cannot become complete chapters",function()
        local _,e=Parser.chapter('<div class="forum-content"><p>文字</p><img src="data:image/png;base64,foo" /></div>',{chapter_key="/forum/99/7.html"})
        t.eq(e.code,"UNSUPPORTED_ASSET")
        local chapter=assert(Parser.chapter('<div class="forum-content"><img src="images/p.png" /></div>',{chapter_key="/forum/99/7.html"}))
        t.eq(chapter.asset_refs[1].url,"https://www.esjzone.cc/forum/99/images/p.png")
        t.eq(chapter.completeness,"pending_assets")
    end)
    t.test("Anonymous password transaction never copies account cookies",function()
        local password="wrong"; local count=0
        local http=Http.new{test_mode=true,transport=function(o)
            t.ok((o.headers.Cookie or ""):find("account=",1,true)); count=count+1
            if o.url:find("forum_pw.php",1,true) then
                t.eq(o.headers.Authorization,"synthetic-token")
                if password=="wrong" then return {status=200,body='{"status":206}',headers={}} end
                return {status=200,body='{"status":200,"html":"<p>解鎖合成正文</p>"}',headers={}}
            end
            if o.body then return {status=200,body="<JinJing>synthetic-token</JinJing>",headers={}} end
            return {status=200,body='<div class="forum-content"><div id="oops"></div><input id="pw"/><button class="btn-send-pw"></button></div>',headers={}}
        end}
        http.jar:set("account=synthetic; Secure; Path=/","www.esjzone.cc","/")
        local client=Client.new{http=http}
        local entry={chapter_key="/forum/99/7.html",title="合成密碼章"}
        local _,e=client:chapter(entry,{password=password}); t.eq(e.code,"PASSWORD_REJECTED")
        password="correct"
        local c=assert(client:chapter(entry,{password=password})); t.ok(c.xhtml:find("解鎖合成正文",1,true)); t.eq(count,6)
    end)
    t.test("Native login is token transaction plus profile verification",function()
        local requests={}
        local http=Http.new{transport=function(o)
            requests[#requests+1]=o
            if o.url:match("/my/profile.html$") then return {status=200,body=profile,headers={}} end
            if o.url:match("/inc/mem_login.php$") then return {status=200,body='{"status":200}',headers={["set-cookie"]="auth=fake; Secure; Path=/"}} end
            return {status=200,body=o.body and "<JinJing>synthetic-token</JinJing>" or "login",headers={}}
        end}
        local client=Client.new{http=http}
        local account=assert(client:login("fake@example.invalid","synthetic-password",true)); t.ok(account.account_key)
        t.eq(#requests,4); t.eq(requests[3].headers.Authorization,"synthetic-token")
        local snap=client:snapshot(); t.eq(snap.password,nil); t.eq(snap.remember,true)
        t.ok(client:logout()); t.eq(#client.http.jar:snapshot(),0); t.eq(client.account,nil)
    end)
    t.test("DataSource session login normalizes remember to a strict boolean",function()
        local EsjDataSource=require("esjleaf.adapters.esj.data_source")
        for _,case in ipairs({{opts={remember=true},want=true},{opts={remember=false},want=false},{opts=true,want=true},{opts=nil,want=false}}) do
            local login_body
            local http=Http.new{transport=function(o)
                if o.url:match("/my/profile.html$") then return {status=200,body=profile,headers={}} end
                if o.url:match("/inc/mem_login.php$") then login_body=o.body; return {status=200,body='{"status":200}',headers={["set-cookie"]="auth=fake; Secure; Path=/"}} end
                return {status=200,body=o.body and "<JinJing>synthetic-token</JinJing>" or "login",headers={}}
            end}
            local ds=EsjDataSource.new{client=Client.new{http=http}}
            assert(ds.session:login("fake@example.invalid","synthetic-secret",case.opts))
            t.eq(login_body:find("remember_me=on",1,true)~=nil,case.want)
            t.eq(ds.session:snapshot().remember,case.want)
        end
    end)
    t.test("Chapter fetches stay blocked until the side effect is accepted",function()
        local called=false; local client=Client.new{http=Http.new{transport=function() called=true end}}
        client.capabilities.chapter_fetch_side_effect="unknown"
        local _,e=client:chapter({source_url="/forum/99/7.html"}); t.eq(e.code,"UNSAFE_DOWNLOAD"); t.ok(not called)
        client.capabilities.history_write="unknown"
        _,e=client:visitChapter{source_url="/forum/99/7.html"}; t.eq(e.code,"SYNC_UNVERIFIED"); t.ok(not called)
    end)
    t.test("Sync stores intent first and verifies website before clear",function()
        local store=MemoryStore.new(); local current="/forum/99/1.html"; local writes=0
        local client={history=function() return {items={{book_id="42",chapter_key=current,fingerprint=current}}} end,
            visitChapter=function(_,entry) writes=writes+1; current=entry.chapter_key; return true end}
        local sync=Sync.new{store=store,client=client,account_key="synthetic",generation=1}
        t.ok(sync:recordBase("42",{book_id="42",chapter_key=current}))
        t.ok(sync:observe{book_id="42",chapter_key="/forum/99/2.html",local_seq=7,xpointer="/body/p.2"})
        t.eq(store:getProgress("42").local_seq,7); t.eq(store:getOutbox("42").local_seq,7)
        local result=assert(sync:syncBook("42")); t.eq(result.state,"synced"); t.eq(writes,1); t.eq(store:getOutbox("42"),nil)
    end)
    t.test("Local reading wins over advanced website progress and never chooses the furthest chapter",function()
        local store=MemoryStore.new(); local current="/forum/99/1.html"; local writes=0
        local client={history=function() return {items={{book_id="42",chapter_key=current,fingerprint=current}}} end,
            visitChapter=function(_,entry) writes=writes+1; current=entry.chapter_key; return true end}
        local sync=Sync.new{store=store,client=client,account_key="synthetic",generation=1}
        sync:recordBase("42",{book_id="42",chapter_key=current}); sync:observe{book_id="42",chapter_key="/forum/99/2.html"}
        current="/forum/99/3.html"
        t.eq(assert(sync:syncBook("42")).state,"synced"); t.eq(writes,1); t.eq(current,"/forum/99/2.html")
        sync:observe{book_id="42",chapter_key="/forum/99/1.html"}
        t.eq(assert(sync:syncBook("42")).state,"synced"); t.eq(current,"/forum/99/1.html")
        sync:observe{book_id="42",chapter_key="/forum/99/2.html"}
        client.history=function() return {items={}} end
        t.eq(assert(sync:syncBook("42")).state,"pending_confirmation")
        t.ok(store:getProgress("42")); t.ok(store:getOutbox("42"))
    end)
    t.test("Explicit overwrite resends confirmed local progress without changing its exact position",function()
        local store=MemoryStore.new(); local current="/forum/99/3.html"
        local client={history=function() return {items={{book_id="42",chapter_key=current,fingerprint=current}}} end,
            visitChapter=function(_,entry) current=entry.chapter_key; return true end}
        local sync=Sync.new{store=store,client=client,account_key="synthetic"}
        local position={book_id="42",chapter_key="/forum/99/2.html",local_seq=7,xpointer="exact-position",updated_at=123}
        store:saveProgress(position)
        local function unchanged()
            local saved=store:getProgress("42")
            return saved.xpointer==position.xpointer and saved.local_seq==position.local_seq
                and saved.updated_at==position.updated_at and saved.chapter_key==position.chapter_key
        end
        t.eq(assert(sync:syncBook("42")).state,"idle"); t.eq(current,"/forum/99/3.html")
        t.eq(assert(sync:resolveLocal("42")).state,"synced"); t.eq(current,"/forum/99/2.html")
        t.eq(store:getOutbox("42"),nil); t.ok(unchanged())
        t.eq(position.local_seq,7); t.eq(position.xpointer,"exact-position"); t.eq(position.updated_at,123)
        current="/forum/99/3.html"
        client.visitChapter=function() return true end
        t.eq(assert(sync:resolveLocal("42")).state,"pending_confirmation")
        t.eq(store:getOutbox("42").chapter_key,position.chapter_key)
        t.ok(unchanged())
    end)
    t.test("Explicit overwrite refuses missing or foreign records and preserves newer pending reading",function()
        local store=MemoryStore.new()
        local sync=Sync.new{store=store,client={},account_key="synthetic"}
        local _,e=sync:queueLocal("42"); t.eq(e.code,"NO_LOCAL_PROGRESS")
        store:saveProgress{book_id="42",chapter_key="/forum/99/2.html",local_seq=7}
        local pending={book_id="42",event_id="e",account_key="other",chapter_key="/forum/99/3.html",local_seq=8}
        store:saveOutbox(pending)
        _,e=sync:queueLocal("42"); t.eq(e.code,"ACCOUNT_CHANGED")
        t.eq(store:getOutbox("42").account_key,"other"); t.eq(store:getOutbox("42").local_seq,8)
        pending.account_key="synthetic"; store:saveOutbox(pending)
        t.ok(sync:queueLocal("42"))
        t.eq(store:getOutbox("42").local_seq,8); t.eq(store:getOutbox("42").chapter_key,"/forum/99/3.html")
        store:saveProgress{book_id="42",chapter_key="not-a-chapter"}
        _,e=sync:queueLocal("42"); t.eq(e.code,"INVALID_PROGRESS")
    end)
    t.test("Unknown write response is read back before success",function()
        local store=MemoryStore.new(); local current="/forum/99/1.html"
        local client={history=function() return {items={{book_id="42",chapter_key=current,fingerprint=current}}} end,
            visitChapter=function(_,entry) current=entry.chapter_key; return nil,{code="TIMEOUT"} end}
        local sync=Sync.new{store=store,client=client,account_key="synthetic",generation=1}
        sync:recordBase("42",{book_id="42",chapter_key=current}); sync:observe{book_id="42",chapter_key="/forum/99/2.html"}
        t.eq(assert(sync:syncBook("42")).state,"synced")
    end)
    t.test("Missing sync baseline still uploads actual local progress and confirms it",function()
        local store=MemoryStore.new(); local current="/forum/99/3.html"
        local client={history=function() return {items={{book_id="42",chapter_key=current,fingerprint=current}}} end,
            visitChapter=function(_,entry) current=entry.chapter_key; return true end}
        local sync=Sync.new{store=store,client=client,account_key="synthetic"}
        sync:observe{book_id="42",chapter_key="/forum/99/2.html",xpointer="local-exact"}
        t.eq(assert(sync:syncBook("42")).state,"synced"); t.eq(current,"/forum/99/2.html")
        t.eq(store:getProgress("42").xpointer,"local-exact"); t.eq(store:getOutbox("42"),nil)
    end)
    t.test("A replaced local intent cannot upload the older chapter after a history read",function()
        local store=MemoryStore.new(); local writes=0
        local sync
        local client={history=function()
            sync:observe{book_id="42",chapter_key="/forum/99/3.html",local_seq=2}
            return {items={{book_id="42",chapter_key="/forum/99/1.html",fingerprint="/forum/99/1.html"}}}
        end,visitChapter=function() writes=writes+1 end}
        sync=Sync.new{store=store,client=client,account_key="synthetic"}
        sync:observe{book_id="42",chapter_key="/forum/99/2.html",local_seq=1}
        t.eq(assert(sync:syncBook("42")).state,"pending"); t.eq(writes,0)
        t.eq(store:getOutbox("42").chapter_key,"/forum/99/3.html")
    end)
    t.test("Same-account session renewal resumes confirmed pending progress",function()
        local store=MemoryStore.new(); local client={history=function() return {items={{book_id="42",chapter_key="/forum/99/2.html",fingerprint="/forum/99/2.html"}}} end}
        local first=Sync.new{store=store,client=client,account_key="synthetic",generation=1}
        first:observe{book_id="42",chapter_key="/forum/99/2.html"}
        local second=Sync.new{store=store,client=client,account_key="synthetic",generation=2}
        t.eq(assert(second:syncBook("42")).state,"synced"); t.eq(store:getOutbox("42"),nil)
    end)
    t.test("Same-account renewal preserves failed reads and reconciles website differences using local reading",function()
        local store=MemoryStore.new(); local reads,writes=0,0
        local current="/forum/99/3.html"
        local client={history=function() reads=reads+1; return nil,{code="TIMEOUT"} end,
            visitChapter=function(_,entry) writes=writes+1; current=entry.chapter_key; return true end}
        local first=Sync.new{store=store,client=client,account_key="synthetic",generation=1}
        first:recordBase("42",{book_id="42",chapter_key="/forum/99/1.html"})
        first:observe{book_id="42",chapter_key="/forum/99/2.html"}
        local second=Sync.new{store=store,client=client,account_key="synthetic",generation=2}
        local _,e=second:syncBook("42"); t.eq(e.code,"TIMEOUT")
        t.eq(store:getOutbox("42").session_generation,1)
        client.history=function() reads=reads+1; return {items={{book_id="42",chapter_key=current,fingerprint=current}}} end
        t.eq(assert(second:syncBook("42")).state,"synced"); t.eq(writes,1)
        t.eq(store:getOutbox("42"),nil)
        t.eq(store:getSyncBase("42").chapter_key,"/forum/99/2.html")
        second:observe{book_id="42",chapter_key="/forum/99/1.html"}
        local other=Sync.new{store=store,client=client,account_key="other",generation=3}
        _,e=other:syncBook("42"); t.eq(e.code,"ACCOUNT_CHANGED"); t.eq(reads,3); t.eq(writes,1)
    end)
    t.test("Corrupt outbox is never mistaken for absent pending state",function()
        local removed=false
        local store=MemoryStore.new()
        store.getOutbox=function() return nil,{code="STORAGE_CORRUPT"} end
        store.confirmSync=function() removed=true; return true end
        store.saveSyncBase=function() removed=true; return true end
        local remote={book_id="42",chapter_key="/forum/99/2.html",fingerprint="/forum/99/2.html"}
        local sync=Sync.new{store=store,account_key="fake",client={history=function() return {items={remote}} end}}
        local _,e=sync:syncBook("42"); t.eq(e.code,"STORAGE_CORRUPT")
        _,e=sync:acceptRemote("42",remote); t.eq(e.code,"STORAGE_CORRUPT"); t.ok(not removed)
    end)
    t.test("Old sync closures cannot read or write with a new account client",function()
        local reads,writes=0,0
        local client={snapshot=function() return {account={account_key="account-b"},generation=2} end,
            history=function() reads=reads+1; return {items={}} end,
            visitChapter=function() writes=writes+1; return true end}
        local store=MemoryStore.new()
        local sync=Sync.new{store=store,client=client,account_key="account-a",generation=1}
        local _,e=sync:syncBook("42"); t.eq(e.code,"ACCOUNT_CHANGED")
        _,e=sync:recordBase("42",{book_id="42",chapter_key="/forum/99/1.html"}); t.eq(e.code,"ACCOUNT_CHANGED")
        _,e=sync:rebindPending("42"); t.eq(e.code,"ACCOUNT_CHANGED")
        t.eq(reads,0); t.eq(writes,0)
    end)
    t.test("Expired sessions preserve offline intents without website requests",function()
        local requests=0
        local client={snapshot=function() return {account={account_key="account-a",auth_state="EXPIRED"},generation=1} end,
            history=function() requests=requests+1; return {items={}} end}
        local store=MemoryStore.new()
        local sync=Sync.new{store=store,client=client,account_key="account-a",generation=1}
        t.ok(sync:observe{book_id="42",chapter_key="/forum/99/2.html",local_seq=9})
        t.eq(store:getOutbox("42").local_seq,9)
        local _,e=sync:syncBook("42"); t.eq(e.code,"AUTH_REQUIRED"); t.eq(requests,0)
        t.eq(store:getProgress("42").chapter_key,"/forum/99/2.html")
    end)
    t.test("Home ranks, heading cleanup, bootpag cursors and favorite labels parse",function()
        local home=[[<div class="widget-title"><h3>最新更新（原創）</h3><a href="/list-21/">查看更多</a></div>
<div class="card"><a class="card-img-tiles" href="/detail/1.html"><div class="lazyload" data-src="//img.example/1.jpg"></div></a>
<h5 class="card-title"><a href="/detail/1.html">一</a></h5><div class="card-ep"><a href="/forum/1/2.html">第2话</a></div>
<div class="card-other"><div class="column"><i class="icon-eye"></i> 1,234</div><div class="column"><i class="icon-heart"></i> 56</div></div></div>
<h3 class="widget-title">上週最熱門</h3><section class="widget-categories"><ul><li><a href="/detail/2.html">二</a><span>999</span></li></ul></section>]]
        local h=assert(Parser.home(home))
        t.eq(h.sections[1].title,"最新更新（原創）"); t.eq(h.sections[1].items[1].latest_title,"第2话")
        t.eq(h.sections[1].items[1].views,1234); t.eq(h.sections[1].items[1].likes,56)
        t.eq(h.sections[2].kind,"rank"); t.eq(h.sections[2].items[1].book_id,"2"); t.eq(h.sections[2].items[1].views,999)
        local list=[[<div class="card"><h5 class="card-title"><a href="/detail/3.html">三</a></h5></div>
<script>$('#page-selection').bootpag({ total: 7, page: 2, href: "/tags-11/魔法/{{number}}.html" });</script>]]
        local page=assert(Parser.list(list))
        t.eq(page.page_count,7); t.eq(page.next_cursor,"/tags-11/%E9%AD%94%E6%B3%95/3.html")
        local fav=[[<div class="table-responsive"><table><tr><td><h5 class="product-title"><a href="/detail/4.html">四</a></h5>
<div class="book-ep"><div>最新：<a href="https://mirror.invalid/forum/4/9.html">#9</a></div><div>最後觀看：#8</div></div>
<div class="book-update">更新日期：2026-10-27 22:05</div></td></tr></table></div>
<script>$('#page-selection').bootpag({ total: 1, page: 1, href: "/my/favorite/{{number}}" });</script>]]
        local b=assert(Parser.shelf(fav,"favorite")).items[1]
        t.eq(b.latest_title,"#9"); t.eq(b.last_viewed_title,"#8"); t.eq(b.has_update,true); t.eq(b.updated_at,"2026-10-27")
        -- The same chapter with different spacing is not an update.
        local same=fav:gsub(">#9<",">32. 幸运的一天(7)<"):gsub("#8","32. 幸运的一天　 (7)")
        t.eq(assert(Parser.shelf(same,"favorite")).items[1].has_update,false)
    end)
    t.test("Comments parse with quotes and a post succeeds only after readback",function()
        local function page(comments)
            local html={'<form class="row commentEditor"><input name="content"/><input name="data" value="forum"/><input name="forum_id" value="7"/></form>'}
            for _,c in ipairs(comments) do
                html[#html+1]='<div class="comment" id="comment-'..c[1]..'"><span class="comment-title"><a>'..c[2]..'</a></span>'
                    ..'<span class="comment-meta comment-floor">#'..c[1]..'</span><span class="comment-meta">2026-10-27 12:00</span>'
                    ..(c[4] and '<blockquote><p>'..c[4]..'</p></blockquote>' or '')
                    ..'<p class="comment-text">'..c[3]..'</p><a class="forum_reply" data-comment="'..c[1]..'-9"></a></div>'
            end
            return table.concat(html)
        end
        local parsed=assert(Parser.comments(page{{"1","甲","第一条"},{"2","乙","回复内容","第一条"}}))
        t.eq(#parsed.items,2); t.eq(parsed.fields.forum_id,"7"); t.eq(parsed.items[2].quote,"第一条")
        t.eq(parsed.items[2].reply_key,"2-9"); t.eq(parsed.items[1].author,"甲")
        local comments,posted={{"1","甲","第一条"}},nil
        local http=Http.new{test_mode=true,transport=function(o)
            if o.url:find("forum_reply.php",1,true) then
                posted=o.body; comments[#comments+1]={"2","合成用户","新评论"}
                return {status=200,body='{"msg":""}',headers={}}
            end
            if o.body then return {status=200,body="<JinJing>token</JinJing>",headers={}} end
            return {status=200,body=page(comments),headers={}}
        end}
        local client=Client.new{http=http}; client.account={display_name="合成用户",account_key="acct-x"}
        local after=assert(client:postComment("/forum/99/7.html","新评论\n<b>",nil))
        t.eq(#after.items,2); t.ok(posted:find("forum_id=7",1,true)); t.ok(posted:find("data=forum",1,true))
        t.ok(posted:find("%3Cbr%3E",1,true)); t.ok(posted:find("%26lt%3Bb%26gt%3B",1,true))
        local rejecting=Http.new{test_mode=true,transport=function(o)
            if o.url:find("forum_reply.php",1,true) then return {status=200,body='{"msg":"發言太頻繁"}',headers={}} end
            if o.body then return {status=200,body="<JinJing>token</JinJing>",headers={}} end
            return {status=200,body=page{{"1","甲","第一条"}},headers={}}
        end}
        client=Client.new{http=rejecting}; client.account={display_name="合成用户",account_key="acct-x"}
        local _,e=client:postComment("/detail/99.html","再来一条"); t.eq(e.code,"COMMENT_REJECTED"); t.eq(e.message,"發言太頻繁")
        _,e=client:postComment("/detail/99.html","  "); t.eq(e.code,"INVALID_COMMENT")
    end)
    t.test("A comment POST is never replayed when its readback needs login",function()
        local posts,gets=0,0
        local http=Http.new{test_mode=true,transport=function(o)
            if o.url:find("forum_reply.php",1,true) then posts=posts+1; return {status=200,body='{"msg":""}',headers={}} end
            if o.body then return {status=200,body="<JinJing>token</JinJing>",headers={}} end
            gets=gets+1
            if gets==1 then return {status=200,body='<form class="row commentEditor"><input name="data" value="forum"/></form>',headers={}} end
            return {status=200,body='<script>location.href="/my/login";</script>',headers={}}
        end}
        local client=Client.new{http=http}; client.account={display_name="合成用户",account_key="acct-x"}
        local _,e=client:postComment("/forum/99/7.html","一次")
        t.eq(e.code,"WRITE_UNCERTAIN"); t.eq(posts,1)
    end)
    -- The shapes the real site sends once a session has ended (2026-12-23): the login form or the
    -- forum index with visitor navigation, and no redirect script.
    local visitor='<html><nav><a href="/my/login">登入 / 註冊</a></nav>%s</html>'
    local comments_page='<html><a href="/my/logout">登出</a><form class="row commentEditor"><input name="data" value="forum"/></form>'
        ..'<div class="comment" id="comment-1"><div class="comment-title">讀者</div><div class="comment-text">好看</div></div></html>'
    t.test("An ended session is renewed once and the comments load, whatever visitor page the site sends",function()
        local App=require("esjleaf.services.application")
        for _,body in ipairs({visitor:format('<form class="login-box"></form>'),visitor:format('<h1>論壇</h1>'),
            -- A public book page in its visitor version parses, but is not the reader's own.
            visitor:format('<form class="row commentEditor"></form>')}) do
            local logins,signed_in=0,false
            local http=Http.new{transport=function(o)
                if o.url:match("/inc/mem_login.php$") then logins=logins+1; signed_in=true; return {status=200,body='{"status":200}',headers={}} end
                if o.body then return {status=200,body="<JinJing>synthetic-token</JinJing>",headers={}} end
                if o.url:match("/my/profile.html$") then
                    return {status=200,body='<html><a href="/my/logout">x</a><span class="user-name">A</span><input id="reg-email" value="a@x.invalid"/></html>',headers={}}
                end
                return {status=200,body=signed_in and comments_page or body,headers={}}
            end}
            local client=Client.new{http=http}
            local key=Parser.profile('<html><a href="/my/logout">x</a><input id="reg-email" value="a@x.invalid"/></html>').account_key
            client.account={account_key=key,auth_state="AUTHENTICATED"}
            local kv={}
            local app=App.new{root=".work/app-visitor",client=client,store={get=function(_,k,d) return kv[k] or d end,
                put=function(_,k,v) kv[k]=v; return true end,remove=function(_,k) kv[k]=nil; return true end},
                worker={run=function(_,fn) return fn() end,cancel=function() end}}
            app.credentials=function() return {email="a@x.invalid",password="synthetic",account_key=key} end
            local page,e=app:run("",function(c) return c:comments("/detail/99.html") end)
            t.ok(page,"comments failed: "..tostring(e and e.code)); t.eq(#page.items,1); t.eq(logins,1)
        end
    end)
    t.test("Visitor pages report AUTH_REQUIRED for every read, and a signed-in page that changed does not",function()
        local body=visitor:format("<h1>論壇</h1>")
        local http=Http.new{transport=function() return {status=200,body=body,headers={}} end}
        local entry={chapter_key="/forum/99/7.html",source_url="/forum/99/7.html"}
        for _,read in ipairs({function(c) return c:favorites() end,function(c) return c:history() end,function(c) return c:detail("99") end,
            function(c) return c:comments("/detail/99.html") end,function(c) return c:comments("/forum/99/7.html") end,
            function(c) return c:chapter(entry) end}) do
            -- Signed in, already marked expired, and the worker's client that knows no account.
            for _,state in ipairs({"AUTHENTICATED","EXPIRED",false}) do
                local client=Client.new{http=http}
                client.account=state and {account_key="acct-a",auth_state=state} or nil
                local _,e=read(client); t.eq(e and e.code,"AUTH_REQUIRED")
            end
        end
        body='<html><a href="/my/logout">登出</a><h1>改版了</h1></html>'
        local client=Client.new{http=http}; client.account={account_key="acct-a",auth_state="AUTHENTICATED"}
        local _,e=client:comments("/detail/99.html"); t.eq(e.code,"PARSE_CHANGED")
        t.eq(client.account.auth_state,"AUTHENTICATED")
    end)
    t.test("A saved request time in the future does not hold requests back",function()
        local waited=0
        local http=Http.new{use_http11=true,clock=function() return 100 end,
            on_wait=function(_,_,_,deadline) waited=waited+deadline-100; return true end}
        http.last_request=1e9
        local Http11=require("esjleaf.infra.http11"); local request=Http11.request
        Http11.request=function() return {status=200,body="",headers={}} end
        local ok,e=pcall(function()
            http:request{path="/"}; t.eq(waited,0)
            http:request{path="/"}; t.ok(waited>1 and waited<1.1,"pacing between two requests: "..waited)
        end)
        Http11.request=request
        assert(ok,e)
    end)
    t.test("A rejected automatic renewal reports AUTH_REQUIRED, not a cancellation",function()
        local App=require("esjleaf.services.application")
        local logins=0
        local http=Http.new{transport=function(o)
            if o.url:match("/inc/mem_login.php$") then logins=logins+1; return {status=200,body='{"status":400}',headers={}} end
            return {status=200,body=o.body and "<JinJing>synthetic-token</JinJing>" or "login",headers={}}
        end}
        local client=Client.new{http=http}
        client.account={account_key="acct-a",auth_state="AUTHENTICATED"}
        client.generation=7
        local kv={}
        local session_store={get=function(_,k,d) return kv[k] or d end,put=function(_,k,v) kv[k]=v; return true end,
            remove=function(_,k) kv[k]=nil; return true end}
        local app=App.new{root=".work/app-renew",store=session_store,client=client,
            worker={run=function(_,fn) return fn() end,cancel=function() end}}
        local store=MemoryStore.new()
        app.accountStore=function() return store end
        app.credentials=function() return {email="a@x.invalid",password="changed-elsewhere",account_key="acct-a"} end
        local value,e=app:cached("favorites","nil",function(c) c:_expire(); return nil,{code="AUTH_REQUIRED",message="expired"} end)
        t.eq(value,nil); t.eq(logins,1); t.eq(e and e.code,"AUTH_REQUIRED")
        t.eq(client.account and client.account.account_key,"acct-a")
        -- The persisted session keeps the account and generation, marked expired with no cookies.
        local saved=kv["sessions/current"]
        t.ok(saved and saved.account and saved.account.account_key=="acct-a","session not persisted")
        t.eq(saved.generation,7); t.eq(saved.account.auth_state,"EXPIRED"); t.eq(next(saved.jar or {}),nil)
    end)
end
