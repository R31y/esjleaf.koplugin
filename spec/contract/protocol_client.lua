-- Actual LuaSocket HTTP, real Client code, synthetic loopback server only.
-- Harness supplies ESJ_SOURCE_DIR, ESJ_TEST_ORIGIN, and ESJ_EVIDENCE_DIR.
require("setupkoenv")
local root=assert(os.getenv("ESJ_SOURCE_DIR"))
local origin=assert(os.getenv("ESJ_TEST_ORIGIN"))
assert(origin:match("^http://127%.0%.0%.1:%d+$"),"loopback mock origin required")
package.path=root.."/?.lua;"..package.path
G_reader_settings=require("luasettings"):open(assert(os.getenv("ESJ_EVIDENCE_DIR")).."/settings.protocol.lua")
local Http=require("esjleaf.infra.http")
local Client=require("esjleaf.adapters.esj.client")
local Codec=require("esjleaf.infra.codec")
local http=Http.new{origin=origin,test_mode=true,min_interval=0.01}
local client=Client.new{http=http}
local account,e=client:login("fake@example.invalid","mock-password",false)
assert(account,e and e.code)
local authenticated_snapshot=client:snapshot()
assert(authenticated_snapshot.password==nil and authenticated_snapshot.remember==false)
local restored=Client.new{http=Http.new{origin=origin,test_mode=true,min_interval=0.01}}
assert(restored:restore(authenticated_snapshot))
assert(restored:validateSession(),"saved session did not validate")
local cursor,books,seen=nil,0,{}
repeat
    local favorites,fe=client:favorites(cursor)
    assert(favorites,fe and fe.code)
    for _,book in ipairs(favorites.items) do assert(not seen[book.book_id],"duplicate fixture book"); seen[book.book_id]=true; books=books+1 end
    cursor=favorites.next_cursor
until not cursor
assert(books==6,"favorites did not traverse three pages")
assert(client:setFavorite("1",false),"favorite removal did not read back")
assert(client:detail("1").is_favorite==false)
assert(client:setFavorite("1",true),"favorite restore did not read back")
local home=assert(client:home())
assert(#home.sections==4,"home semantic sections differ")
assert(home.sections[1].title=="熱門推薦" and home.sections[2].title=="上週最熱門")
assert(#assert(client:search("中文 #&",{},"2")).items==3,"unicode search/paging failed")
local rejected=Client.new{http=Http.new{origin=origin,test_mode=true,min_interval=0.01}}
local bad,bad_error=rejected:login("fake@example.invalid","wrong-password",false)
assert(not bad and bad_error.code=="AUTH_REJECTED","HTTP200 business failure was accepted")
local entry={book_id="1",chapter_key="/forum/1/4.html",title="合成密碼章"}
local wrong,we=client:chapter(entry,{password="wrong"})
assert(not wrong and we.code=="PASSWORD_REJECTED",we and we.code)
local correct,ce=client:chapter(entry,{password="open-sesame"})
assert(correct,ce and ce.code)
assert(correct.xhtml:find("合成章節",1,true))
assert(client:visitChapter{chapter_key="/forum/1/2.html",title="合成章二"})
assert(assert(restored:history()).items[1].chapter_key=="/forum/1/2.html","independent client failed server-side readback")
assert(restored:logout())
local signed_out,so=restored:validateSession()
assert(not signed_out and so.code=="AUTH_REQUIRED","local logout reused credentials")
local function control(data)
    local r,re=http:request{path="/__control",method="POST",body=Codec.encode(data),headers={["Content-Type"]="application/json"}}
    assert(r,re and re.code)
end
control{fault="rate"}
local limited,le=client:home()
assert(not limited and le.code=="RATE_LIMITED" and le.retry_after==1,le and le.code)
local still_limited,sle=client:home()
assert(not still_limited and sle.code=="RATE_LIMITED","Retry-After cooldown was ignored")
-- Fault-injection administration is test-only; advance the local retry gate.
http.retry_until=os.time()-1
control{fault="server"}
local unavailable,se=client:home()
assert(not unavailable and se.code=="SERVER_ERROR",se and se.code)
control{fault="challenge"}
local challenged,che=client:home()
assert(not challenged and che.code=="CHALLENGE_REQUIRED",che and che.code)
control{expire=true}
local expired,ex=client:history()
assert(not expired and ex.code=="AUTH_REQUIRED",ex and ex.code)
assert(client.account and client.account.account_key==account.account_key and client.account.auth_state=="EXPIRED","expiry lost offline account identity")
assert(#client.http.jar:snapshot()==0,"expired credentials were retained")
local relogged,rle=client:login("fake@example.invalid","mock-password",false)
assert(relogged and relogged.account_key==account.account_key and relogged.auth_state=="AUTHENTICATED",rle and rle.code)
print("PASS L2 protocol client: login/restore/logout, three favorites pages, favorite readback, home/search, password unlock, independent history readback, rate/server/challenge/expiry")
