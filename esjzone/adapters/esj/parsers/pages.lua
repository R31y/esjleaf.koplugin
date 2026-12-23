local H=require("esjzone.adapters.esj.parsers.html")
local Routes=require("esjzone.adapters.esj.routes")
local sha256=require("esjzone.adapters.esj.sha256")
local LpegExtract=require("esjzone.adapters.esj.parsers.lpeg_extract")
local Hash=require("esjzone.infra.hash")
local P={}
local function error_changed(message) return nil,{code="PARSE_CHANGED",message=message or "網站結構已改變，無法可靠解析"} end
local function strip_label(text,label)
    if text:sub(1,#label)==label then
        text=text:sub(#label+1):gsub("^%s+","")
        if text:sub(1,3)=="：" then text=text:sub(4) elseif text:sub(1,1)==":" then text=text:sub(2) end
        return text:gsub("^%s+","")
    end
    return text
end
local function link(root,predicate)
    for _,a in ipairs(root:select("a")) do if predicate(a.attributes.href or "") then return a end end
end
local function cover_url(root,allow_image_fallback)
    local selectors={".card-img-tiles .lazyload",".main-img .lazyload",".product-gallery img",
        ".product-thumb img",".product-thumbnail img",".card-img-tiles img"}
    if allow_image_fallback then selectors[#selectors+1]="img" end
    for _,selector in ipairs(selectors) do
        for _,node in ipairs(root:select(selector)) do
            local a=node.attributes
            local raw=a["data-src"] or a["data-lazy-src"] or a["data-original"] or a["data-url"] or a.src
            if type(raw)=="string" then
                raw=H.decode(raw):gsub("^%s+",""):gsub("%s+$","")
                if raw:sub(1,2)=="//" then raw="https:"..raw
                elseif raw:sub(1,1)=="/" then raw=Routes.origin..raw end
                if #raw<=4096 and raw:match("^https://[%w%.%-]+/") and not raw:find("[%z\r\n%s\\]") then
                    -- "" = known to have no cover (nil = unknown, looked up on the detail page).
                    return Routes.isPlaceholderCover(raw) and "" or raw
                end
            end
        end
    end
end
local function extra_metadata(root,book,allow_image_fallback)
    book.cover_url=cover_url(root,allow_image_fallback)
    local author=H.first(root,".card-author") or H.first(root,".product-author") or H.first(root,"[itemprop='author']")
    if author then
        local text=strip_label(H.text(author),"作者")
        if text~="" then book.author=text end
    end
    local status=H.first(root,".card-status") or H.first(root,".book-status") or H.first(root,"[itemprop='creativeWorkStatus']")
    if status then local text=H.text(status); if text~="" then book.status=text end end
    local ep=H.first(root,".card-ep a")
    if ep then local text=H.text(ep); if text~="" then book.latest_title=text end end
    for _,column in ipairs(root:select(".card-other .column")) do
        local icon=H.first(column,"i"); local n=tonumber((H.text(column):gsub("%D","")))
        local cls=icon and icon.attributes.class or ""
        if n and cls:find("icon-eye",1,true) then book.views=n elseif n and cls:find("icon-heart",1,true) then book.likes=n end
    end
    return book
end
-- The two chapter labels of one shelf row can differ in spacing only: "32. x (7)" and "32. x(7)".
local function same_title(title) return (title:gsub("%s+",""):gsub("\227\128\128","")) end
local function book_from(root)
    local title=H.first(root,".card-title") or H.first(root,".product-title") or root
    local a=link(title,function(h) return Routes.bookID(h) end)
    if not a and title.name=="a" and Routes.bookID(title.attributes.href) then a=title end
    if not a then return nil end
    local id=Routes.bookID(a.attributes.href); local name=H.text(title)
    if name=="" then name=H.text(a) end
    if name=="" then return nil end
    return extra_metadata(root,{book_id=id,canonical_url=Routes.origin..Routes.detail(id),title=name},true)
end
local function page_info(root,page,kind,source)
    page.page_number=1
    -- ESJ paginates with bootpag; read its static options instead of running script.
    local options=source and source:match("bootpag%s*%((%b{})")
    if options then
        local total,current=tonumber(options:match("total:%s*(%d+)")),tonumber(options:match("page:%s*(%d+)"))
        local href=options:match('href:%s*"([^"]+)"') or options:match("href:%s*'([^']+)'")
        if total and current and total<100000 and href and href:find("{{number}}",1,true) then
            page.page_number,page.page_count=current,total
            if current<total then
                href=href:gsub("{{number}}",tostring(current+1)):gsub("[\128-\255]",function(c) return string.format("%%%02X",c:byte()) end)
                page.next_cursor=Routes.path(href)
            end
        end
    end
    for _,a in ipairs(root:select("a")) do
        local href=a.attributes.href or ""; local text=H.text(a)
        local rel=a.attributes.rel or ""
        if (rel=="next" or text=="下一頁" or text=="下一页" or text=="Next" or text=="›" or text=="»")
            and Routes.path(href) then page.next_cursor=Routes.path(href) end
    end
    -- ESJ uses bootpag JS for favorites; the static inline page count is
    -- handled by client using the source, never by executing script.
    page.kind=kind
    return page
end
function P.profile(source)
    if H.loggedOut(source) then return nil,{code="AUTH_REQUIRED",message="會話已過期"} end
    local root,e=H.parse(source); if not root then return nil,e end
    local logout=link(root,function(h) return h=="/my/logout" or h==Routes.origin.."/my/logout" end)
    local email=H.first(root,"input#reg-email")
    local name=H.first(root,".user-name")
    if not logout or not email or not email.attributes.value or email.attributes.value=="" then
        return nil,{code="AUTH_REQUIRED",message="未能從帳號頁確認已登入身分"}
    end
    local identity=H.decode(email.attributes.value):lower()
    local key="acct-"..sha256(Routes.origin.."\n"..identity)
    return {account_key=key,display_name=H.text(name)~="" and H.text(name) or "ESJ 帳號",origin=Routes.origin}
end
function P.shelf(source,kind)
    if H.loggedOut(source) then return nil,{code="AUTH_REQUIRED",message="請先登入 ESJ"} end
    local root,e=H.parse(source); if not root then return nil,e end
    local table_root=H.first(root,".table-responsive")
    if not table_root then return error_changed() end
    local page={items={}}; local seen={}
    for _,row in ipairs(table_root:select("tr")) do
        local b=book_from(row)
        if b and not seen[b.book_id] then
            seen[b.book_id]=true
            local ep=H.first(row,".book-ep")
            local chapter=ep and link(ep,function(h) return Routes.chapterKey(h) end)
            if chapter then
                local key=Routes.chapterKey(chapter.attributes.href)
                b.chapter_key=key; b.source_url=Routes.origin..key; b.chapter_title=H.text(chapter)
                if kind=="history" then b.fingerprint=key; b.precision="chapter"; b.observed_at=os.time()
                else b.latest_chapter_key=key end
            end
            -- Favorites may link mirror domains; their labels are display-only.
            for _,div in ipairs(ep and ep:select("div") or {}) do
                local label=H.text(div)
                for _,prefix in ipairs({"最新：","最後觀看：","最后观看："}) do
                    local value=label:sub(1,#prefix)==prefix and label:sub(#prefix+1):gsub("^%s+","")
                    if value and value~="" then
                        if prefix=="最新：" then b.latest_title=value else b.last_viewed_title=value end
                    end
                end
            end
            if b.last_viewed_title and b.latest_title then b.has_update=same_title(b.last_viewed_title)~=same_title(b.latest_title) end
            local updated=H.text(H.first(row,".book-update")):match("(%d+%-%d+%-%d+)")
            if updated then b.updated_at=updated end
            page.items[#page.items+1]=b
        end
    end
    if #page.items==0 then
        local text=H.text(table_root)
        if not text:match("暫無") and not text:match("暂无") and not text:match("沒有") and not text:match("没有")
            and not text:match("尚無") and not text:match("尚未") and not text:match("No ") then return error_changed("未找到記錄，也未找到明確空清單標記") end
    end
    return page_info(root,page,kind,source)
end
function P.list(source)
    local root,e=H.parse(source); if not root then return nil,e end
    local page={items={}}; local seen={}
    for _,card in ipairs(root:select(".card")) do
        local b=book_from(card)
        if b and not seen[b.book_id] then seen[b.book_id]=true; page.items[#page.items+1]=b end
    end
    if #page.items==0 then
        local text=H.text(H.first(root,".offcanvas-wrapper") or root)
        if not text:match("找不到") and not text:match("沒有符合") and not text:match("没有符合") and not text:match("無搜尋結果") then return error_changed() end
    end
    return page_info(root,page,"list",source)
end
function P.home(source)
    local root,e=H.parse(source); if not root then return nil,e end
    local headings={}
    for _,n in ipairs(root:select(".widget-title")) do headings[#headings+1]=n end
    local cards=root:select(".card"); local sections={}
    for _,heading in ipairs(headings) do
        local text=H.text(heading):gsub("%s*查看更多.*$","")
        if text:find("熱門推薦",1,true) or text:find("上週最熱門",1,true) or text:find("最新更新",1,true) or text:find("最新上架",1,true) then
            local stop=math.huge
            for _,other in ipairs(headings) do if other.index>heading.index and other.index<stop then stop=other.index end end
            local section={title=text,items={}}
            for _,card in ipairs(cards) do
                if card.index>heading.index and card.index<stop then
                    local b=book_from(card); if b then section.items[#section.items+1]=b end
                end
            end
            if #section.items==0 then
                -- Sidebar rankings are plain links with an optional heat count.
                section.kind="rank"
                for _,li in ipairs(root:select(".widget-categories li")) do
                    if li.index>heading.index and li.index<stop then
                        local a=link(li,function(h) return Routes.bookID(h) end)
                        local id=a and Routes.bookID(a.attributes.href)
                        if id and H.text(a)~="" then
                            section.items[#section.items+1]={book_id=id,canonical_url=Routes.origin..Routes.detail(id),
                                title=H.text(a),views=tonumber((H.text(H.first(li,"span")):gsub("%D","")))}
                        end
                    end
                end
            end
            if #section.items>0 then sections[#sections+1]=section end
        end
    end
    if #sections==0 then
        if source:find("/my/login",1,true) and not source:find("/my/logout",1,true) then return nil,{code="AUTH_REQUIRED",message="小說首頁需要登入；匿名首頁是論壇"} end
        return error_changed("未找到可確認語義的首頁推薦區塊")
    end
    return {sections=sections}
end
function P.detailDom(source,id)
    local root,e=H.parse(source); if not root then return nil,e end
    local catalog=H.first(root,"#chapterList")
    local title=H.first(root,".book-detail h2") or H.first(root,"h2") or H.first(root,"h1")
    if not catalog or not title or H.text(title)=="" then return error_changed("作品詳情或目錄結構已改變") end
    local result=extra_metadata(root,{book_id=id,canonical_url=Routes.origin..Routes.detail(id),title=H.text(title),entries={},tags={}},false)
    result.summary=H.text(H.first(root,".description"))
    for _,li in ipairs(root:select("ul.book-detail li")) do
        local text=H.text(li)
        if text:find("作者",1,true) then result.author=H.text(H.first(li,"a")); if result.author=="" then result.author=strip_label(text,"作者") end end
        if text:find("類型",1,true) then result.category=strip_label(text,"類型") end
        if text:find("更新日期",1,true) then result.updated_at=strip_label(text,"更新日期") end
        if text:find("狀態",1,true) or text:find("状态",1,true) then
            result.status=strip_label(strip_label(text,"狀態"),"状态")
        end
    end
    for _,tag in ipairs(root:select(".widget-tags a")) do result.tags[#result.tags+1]=H.text(tag) end
    -- Anchors in document order with tag names compared case-insensitively (as the LPeg extractor).
    local function anchors_in(node,out)
        for _,child in ipairs(node.nodes or {}) do
            if (child.name or ""):lower()=="a" then out[#out+1]=child end
            anchors_in(child,out)
        end
        return out
    end
    -- Attribute names and descendant tags compared case-insensitively, like the LPeg extractor.
    local function attr(node,name)
        for k,v in pairs(node.attributes or {}) do if type(k)=="string" and k:lower()==name then return v end end
    end
    local function first_named(node,name)
        for _,child in ipairs(node.nodes or {}) do
            if (child.name or ""):lower()==name then return child end
            local found=first_named(child,name)
            if found then return found end
        end
    end
    local seen,emitted={},{}
    for _,a in ipairs(anchors_in(catalog,{})) do
        local href=H.decode(attr(a,"href") or ""); local key=Routes.chapterKey(href)
        local name=H.decode(attr(a,"data-title") or ""):gsub("^%s+",""):gsub("%s+$","")
        if name=="" then name=H.text(a) end
        if name~="" and not seen[key or href] then
            local entry={book_id=id,title=name,ordinal=#result.entries+1,kind=key and "chapter" or "external",
                chapter_key=key or ("external:"..H.digest(href)),source_url=key and Routes.origin..key or href,
                access_state=key and "unknown" or "external"}
            local ancestor=a.parent
            while ancestor and ancestor~=catalog do
                if (ancestor.name or ""):lower()=="details" then entry.volume_id="volume-"..ancestor.index; entry.volume_title=H.text(first_named(ancestor,"summary")); break end
                ancestor=ancestor.parent
            end
            result.entries[#result.entries+1]=entry; seen[key or href]=true
            emitted[a]=true
        end
    end
    -- Without <details>, text-only <p class="non"> rows are volume headings (same rule as LPeg).
    local function has_details(node)
        for _,child in ipairs(node.nodes or {}) do
            if (child.name or ""):lower()=="details" or has_details(child) then return true end
        end
        return false
    end
    if not has_details(catalog) then
        local headings,count={},0
        -- in_a: inside a link, where nested links still count but nothing is a heading.
        local function walk(node,in_a)
            for _,child in ipairs(node.nodes or {}) do
                local name=(child.name or ""):lower()
                if name=="a" then
                    if emitted[child] then count=count+1 end
                    walk(child,true)
                elseif in_a then
                    walk(child,true)
                else
                    local class=attr(child,"class") or ""
                    local is_heading=name=="p" and (" "..tostring(class):gsub("%s+"," ").." "):find(" non ",1,true)
                        and #anchors_in(child,{})==0
                    local at=count
                    walk(child,false)
                    -- Recorded when the element ends, like the LPeg extractor: nested headings keep
                    -- the outer (later) one.
                    if is_heading then
                        local text=H.text(child)
                        if text~="" then headings[#headings+1]={title=text,at=at} end
                    end
                end
            end
        end
        walk(catalog,false)
        LpegExtract.applyHeadingVolumes(result.entries,headings)
    end
    local fav=H.first(root,".btn-favorite") or H.first(root,"#favorite") or H.first(root,"#add_favorite")
    if fav then
        local text=H.text(fav)
        if text:find("取消",1,true) or text:find("已收藏",1,true) then result.is_favorite=true
        elseif text:find("收藏",1,true) then result.is_favorite=false end
    end
    result.catalog_revision=Hash.sha256(catalog:getcontent())
    return result
end
function P.detail(source,id)
    if LpegExtract.available() then return LpegExtract.detail(source,id) end
    return P.detailDom(source,id)
end
-- Book and chapter pages embed every comment; client-side paging only hides them.
function P.comments(source)
    if H.loggedOut(source) then return nil,{code="AUTH_REQUIRED",message="請先登入 ESJ"} end
    local root,e=H.parse(source); if not root then return nil,e end
    local form=H.first(root,"form.commentEditor")
    if not form then return error_changed("找不到評論區") end
    local fields={}
    for _,input in ipairs(form:select("input")) do
        local name=input.attributes.name
        if name=="data" or name=="forum_id" then fields[name]=H.decode(input.attributes.value or "") end
    end
    local items={}
    for _,node in ipairs(root:select(".comment")) do
        local id=(node.attributes.id or ""):match("^comment%-(%d+)$")
        if id then
            local metas=node:select(".comment-meta")
            local quote=H.first(node,"blockquote")
            local reply=H.first(node,".forum_reply")
            items[#items+1]={id=id,author=H.text(H.first(node,".comment-title")),floor=H.text(H.first(node,".comment-floor")),
                time=H.text(metas[#metas]),text=H.text(H.first(node,".comment-text")),
                quote=quote and H.text(quote) or nil,reply_key=reply and reply.attributes["data-comment"] or nil}
        end
    end
    return {items=items,fields=fields}
end
local allowed={p=true,div=true,span=true,br=true,hr=true,em=true,strong=true,b=true,i=true,u=true,s=true,
    ruby=true,rt=true,rp=true,pre=true,code=true,blockquote=true,ul=true,ol=true,li=true,table=true,thead=true,
    tbody=true,tr=true,th=true,td=true,h1=true,h2=true,h3=true,h4=true,h5=true,h6=true,img=true,sup=true,sub=true}
local forbidden={script=true,style=true,iframe=true,object=true,embed=true,form=true,input=true,button=true,svg=true,math=true}
local void={br=true,hr=true,img=true}
local function serialize(node,refs,depth,base_url)
    if depth>100 then return "" end
    local tag=node.name:lower(); if forbidden[tag] then return "" end
    local contents={}; local cursor=node._openend+1; local source=node.root._text
    for _,child in ipairs(node.nodes) do
        if child._openstart>=cursor and child._openstart<node._closestart then
            contents[#contents+1]=H.escape(H.decode(source:sub(cursor,child._openstart-1)))
            contents[#contents+1]=serialize(child,refs,depth+1,base_url)
            cursor=child._closeend+1
        end
    end
    if cursor<=node._closestart-1 then contents[#contents+1]=H.escape(H.decode(source:sub(cursor,node._closestart-1))) end
    local inner=table.concat(contents)
    -- Collapsible blocks stay expanded; e-ink has no interactive toggle.
    if tag=="details" then return '<div class="esj-details">'..inner.."</div>" end
    if tag=="summary" then return '<p class="esj-summary">▾ '..inner.."</p>" end
    if not allowed[tag] then return inner end
    local attrs=""
    if tag=="img" then
        local a=node.attributes; local url=H.decode(a["data-src"] or a["data-lazy-src"] or a["data-original"] or a["data-url"] or a.src or "")
        if url:sub(1,2)=="//" then url="https:"..url elseif url:sub(1,1)=="/" then url=Routes.origin..url end
        if url~="" and not url:match("^[%a][%w+.-]*:") then
            local base_path=Routes.chapterKey(base_url or "")
            if base_path then
                local path=base_path:match("^(.*)/[^/]+$").."/"..url
                local segments={}
                for part in path:gmatch("[^/]+") do
                    if part==".." then if #segments==0 then refs.error=true; return "" end; table.remove(segments)
                    elseif part~="." then segments[#segments+1]=part end
                end
                url=Routes.origin.."/"..table.concat(segments,"/")
            end
        end
        if not url:match("^https://[^/%s]+/") then refs.error=true; return "" end
        refs[#refs+1]={url=url,ref="esj-asset-"..(#refs+1),alt=H.decode(a.alt or "")}
        attrs=' src="'..H.escape(url)..'" alt="'..H.escape(H.decode(a.alt or ""))..'"'
    elseif tag=="td" or tag=="th" then
        for _,k in ipairs({"colspan","rowspan"}) do local v=node.attributes[k]; if v and v:match("^%d%d?$") then attrs=attrs.." "..k..'="'..v..'"' end end
    end
    if void[tag] then return "<"..tag..attrs.." />" end
    return "<"..tag..attrs..">"..inner.."</"..tag..">"
end
function P.chapterDom(source,entry)
    if H.loggedOut(source) then return nil,{code="AUTH_REQUIRED",message="此章節需要登入"} end
    local root,e=H.parse(source); if not root then return nil,e end
    local content=H.first(root,".forum-content")
    if not content then return error_changed("找不到章節正文；未把整頁當作小說") end
    if H.first(content,"#oops") and H.first(content,"input#pw") and H.first(content,".btn-send-pw") then return nil,{code="PASSWORD_REQUIRED",message="此章節需要密碼"} end
    if source:find("@font-face",1,true) or source:find("mapping-font",1,true) then return nil,{code="UNSUPPORTED_FONT",message="此章節使用待驗證的字體映射"} end
    local refs={}; local xhtml=serialize(content,refs,0,entry.source_url or entry.chapter_key)
    if refs.error then return nil,{code="UNSUPPORTED_ASSET",message="章節含不支援的插圖來源，未把缺圖內容標為完整"} end
    if xhtml:gsub("<[^>]*>",""):match("^%s*$") and #refs==0 then return nil,{code="EMPTY_CONTENT",message="章節正文為空"} end
    return {chapter_key=entry.chapter_key,title=H.text(H.first(root,"h2"))~="" and H.text(H.first(root,"h2")) or entry.title,
        xhtml=xhtml,content_revision=H.digest(xhtml),asset_refs=refs,completeness=#refs>0 and "pending_assets" or "complete"}
end
function P.chapter(source,entry)
    if LpegExtract.available() then return LpegExtract.chapter(source,entry) end
    return P.chapterDom(source,entry)
end
return P
