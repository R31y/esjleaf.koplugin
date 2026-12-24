-- Bounded single-pass LPeg HTML extractor for ESJ hot paths (detail & chapter).
-- Avoids building a 60k-node DOM tree, strips both <script> and <style>, uses
-- quote-aware bounded tag scanning + O(1) text-range captures, enforces output
-- limits across all returned fields, and rejects truncated target containers.
local Hash = require("esjleaf.infra.hash")
local H = require("esjleaf.adapters.esj.parsers.html")
local Routes = require("esjleaf.adapters.esj.routes")

local ok_lpeg, lpeg = pcall(require, "lpeg")
if not (ok_lpeg and type(lpeg) == "table" and type(lpeg.P) == "function") then
    lpeg = nil
end

local M = {}

local MAX_SOURCE_BYTES = 4 * 1024 * 1024
local MAX_TOKENS = 120000
local MAX_DEPTH = 100
local MAX_OUTPUT_BYTES = 4 * 1024 * 1024
local MAX_TAG_BYTES = 8192
local MAX_ATTRS_PER_TAG = 64

local VOID_TAGS = {
    area = true, base = true, br = true, col = true, embed = true, hr = true,
    img = true, input = true, link = true, meta = true, param = true,
    source = true, track = true, wbr = true,
}

local ALLOWED_CHAPTER_TAGS = {
    p = true, div = true, span = true, br = true, hr = true, em = true, strong = true,
    b = true, i = true, u = true, s = true, ruby = true, rt = true, rp = true,
    pre = true, code = true, blockquote = true, ul = true, ol = true, li = true,
    table = true, thead = true, tbody = true, tr = true, th = true, td = true,
    h1 = true, h2 = true, h3 = true, h4 = true, h5 = true, h6 = true,
    img = true, sup = true, sub = true,
}

local FORBIDDEN_CHAPTER_TAGS = {
    script = true, style = true, iframe = true, object = true, embed = true,
    form = true, input = true, button = true, svg = true, math = true,
}

local EMIT_VOID = {br = true, hr = true, img = true}

function M.available()
    return lpeg ~= nil
end

local function error_changed(message)
    return nil, {code = "PARSE_CHANGED", message = message or "網站結構已改變，無法可靠解析"}
end

local function has_class(class_attr, target)
    if not class_attr or class_attr == "" then return false end
    for token in class_attr:gmatch("%S+") do
        if token == target then return true end
    end
    return false
end

-- Catalogs without <details> mark volumes with text-only <p class="non"> rows: each chapter after
-- such a heading (until the next one) belongs to it. `headings` = {{title, at}} where `at` is the
-- number of catalog entries emitted before the heading. Shared by the LPeg and DOM parsers.
function M.applyHeadingVolumes(entries, headings)
    if #headings == 0 then return end
    local h = 0
    for i = 1, #entries do
        while headings[h + 1] and headings[h + 1].at < i do h = h + 1 end
        if h > 0 then
            entries[i].volume_id = "heading-" .. h
            entries[i].volume_title = headings[h].title
        end
    end
end

local function clean_text(raw)
    return (H.decode(raw or ""):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function strip_label(text, label)
    if text:sub(1, #label) == label then
        text = text:sub(#label + 1):gsub("^%s+", "")
        if text:sub(1, 3) == "：" then text = text:sub(4)
        elseif text:sub(1, 1) == ":" then text = text:sub(2) end
        return text:gsub("^%s+", "")
    end
    return text
end

-- Build LPeg helper patterns once when lpeg is available.
local pat_attr_step, pat_ws_end, pat_self_close, pat_text_run
if lpeg then
    local P, S, C, Cc, Cp = lpeg.P, lpeg.S, lpeg.C, lpeg.Cc, lpeg.Cp
    local ws = S(" \t\r\n")

    -- Match HTML attribute names up to syntax delimiters (supports dots like data-reader.version).
    local attr_name = C((1 - S(" \t\r\n=/>\"'"))^1)
    local dq_val = P('"') * C((1 - P('"'))^0) * P('"')
    local sq_val = P("'") * C((1 - P("'"))^0) * P("'")
    local uq_val = C((1 - S(" \t\r\n>\"'"))^1)
    local attr_val = dq_val + sq_val + uq_val
    pat_attr_step = ws^0 * attr_name * (ws^0 * P("=") * ws^0 * attr_val + Cc("")) * Cp()
    pat_ws_end = ws^0 * P(-1)
    pat_self_close = ws^0 * P("/") * ws^0 * P(-1)
    pat_text_run = C((1 - P("<"))^1) * Cp()
end

local function is_name_start(ch)
    return ch and ((ch >= 97 and ch <= 122) or (ch >= 65 and ch <= 90) or ch == 95)
end

local function is_name_char(ch)
    return ch and ((ch >= 97 and ch <= 122) or (ch >= 65 and ch <= 90)
        or (ch >= 48 and ch <= 57) or ch == 95 or ch == 45 or ch == 58)
end

-- Bounded tag-name scan: never scans or allocates past tag_start + max_tag_bytes - 1.
local function scan_tag_name(source, tag_start, name_start, len, max_tag_bytes)
    local limit_end = math.min(len, tag_start + max_tag_bytes - 1)
    if name_start > limit_end then
        return (limit_end < len) and "too_long" or "none", nil
    end
    if not is_name_start(source:byte(name_start)) then return "none", nil end
    local p = name_start + 1
    while p <= limit_end and is_name_char(source:byte(p)) do
        p = p + 1
    end
    if p > limit_end and limit_end < len then
        return "too_long", nil
    end
    return "ok", p
end

-- Quote-aware bounded tag-end scanner shared by open tags, close tags, declarations,
-- and raw <script>/<style> closers. Enforces exact length <= max_tag_bytes
-- (last permitted byte is tag_start + max_tag_bytes - 1).
local function scan_tag_end(source, tag_start, scan_from, len, max_tag_bytes)
    local limit_end = math.min(len, tag_start + max_tag_bytes - 1)
    local p, quote = scan_from, 0
    while p <= limit_end do
        local ch = source:byte(p)
        if quote ~= 0 then
            if ch == quote then quote = 0 end
        else
            if ch == 34 or ch == 39 then -- '"' or "'"
                quote = ch
            elseif ch == 62 then -- '>'
                return "ok", p
            end
        end
        p = p + 1
    end
    if limit_end < len then
        return "too_long", nil
    end
    return "unterminated", nil
end

-- Monotonic bounded scanner for raw <script>/<style> closing tags.
-- Per HTML5 rawtext end-tag rules, no whitespace is permitted between "</" and tag name.
local function skip_raw_element(source, pos, len, tag_lower, max_tag_bytes)
    local tlen = #tag_lower
    local search_pos = pos
    while search_pos <= len do
        local cs = source:find("</", search_pos, true)
        if not cs then return len + 1, nil end
        local name_start = cs + 2
        if source:sub(name_start, name_start + tlen - 1):lower() == tag_lower then
            local after_name = name_start + tlen
            local nb = source:byte(after_name)
            if nb == 62 or nb == 32 or nb == 9 or nb == 10 or nb == 13 or nb == 47 then
                local status, gt = scan_tag_end(source, cs, after_name, len, max_tag_bytes)
                if status == "ok" then
                    return gt + 1, nil
                elseif status == "too_long" then
                    return nil, {code = "PARSE_TOO_COMPLEX", message = "HTML 原始區塊結束標籤長度超過上限"}
                else
                    return len + 1, nil
                end
            end
        end
        search_pos = cs + 2
    end
    return len + 1, nil
end

-- Strip <!-- ... --> comments linearly (monotonic forward scan, zero backtracking).
local function strip_html_comments_linear(str)
    local out, p, slen = {}, 1, #str
    while p <= slen do
        local cs = str:find("<!--", p, true)
        if not cs then
            out[#out + 1] = str:sub(p)
            break
        end
        if cs > p then out[#out + 1] = str:sub(p, cs - 1) end
        local ce = str:find("-->", cs + 4, true)
        if not ce then
            -- Unclosed comment stays literal as htmlparser.lua's `<!%-%-.-%-%->` requires `-->`.
            out[#out + 1] = str:sub(cs)
            break
        end
        p = ce + 3
    end
    return table.concat(out)
end

-- Single quote-aware bounded scanner for any tag starting at '<' (source:byte(pos) == 60).
local function next_token(source, pos, len, max_tag_bytes)
    local b = source:byte(pos)
    if b ~= 60 then -- not '<': fast LPeg text run
        local text, np = pat_text_run:match(source, pos)
        if text then return "text", text, nil, nil, np end
        return nil
    end

    -- Comment: <!-- ... -->
    if source:sub(pos, pos + 3) == "<!--" then
        local close_s, close_e = source:find("-->", pos + 4, true)
        if close_s then return "comment", nil, nil, nil, close_e + 1 end
        return "comment", nil, nil, nil, len + 1
    end

    local b2 = source:byte(pos + 1)
    if not b2 then return "text", "<", nil, nil, pos + 1 end

    -- Declaration / processing instruction: <! ... > or <? ... >
    if b2 == 33 or b2 == 63 then -- '!' or '?'
        local status, gt = scan_tag_end(source, pos, pos + 2, len, max_tag_bytes)
        if status == "ok" then return "decl", nil, nil, nil, gt + 1 end
        if status == "too_long" then
            return "error", "PARSE_TOO_COMPLEX", "HTML 宣告長度超過上限", nil, pos
        end
        return "decl", nil, nil, nil, len + 1
    end

    -- Closing tag: </name ...>
    if b2 == 47 then -- '/'
        local limit_end = math.min(len, pos + max_tag_bytes - 1)
        local p = pos + 2
        while p <= limit_end do
            local ch = source:byte(p)
            if ch == 32 or ch == 9 or ch == 10 or ch == 13 then p = p + 1 else break end
        end
        local ns, after_name = scan_tag_name(source, pos, p, len, max_tag_bytes)
        if ns == "too_long" then
            return "error", "PARSE_TOO_COMPLEX", "HTML 結束標籤長度超過上限", nil, pos
        elseif ns ~= "ok" then
            return "text", source:sub(pos, pos + 1), nil, nil, pos + 2
        end
        local status, gt = scan_tag_end(source, pos, after_name, len, max_tag_bytes)
        if status == "ok" then return "close", source:sub(p, after_name - 1), nil, nil, gt + 1 end
        if status == "too_long" then
            return "error", "PARSE_TOO_COMPLEX", "HTML 結束標籤長度超過上限", nil, pos
        end
        return "unterminated", nil, nil, nil, len + 1
    end

    -- Opening tag: <name ...>
    local ns, after_name = scan_tag_name(source, pos, pos + 1, len, max_tag_bytes)
    if ns == "too_long" then
        return "error", "PARSE_TOO_COMPLEX", "HTML 標籤長度超過上限", nil, pos
    elseif ns ~= "ok" then
        return "text", "<", nil, nil, pos + 1
    end
    local status, gt = scan_tag_end(source, pos, after_name, len, max_tag_bytes)
    if status == "ok" then return "open", source:sub(pos + 1, after_name - 1), after_name, gt, gt + 1 end
    if status == "too_long" then
        return "error", "PARSE_TOO_COMPLEX", "HTML 標籤長度超過上限", nil, pos
    end
    return "unterminated", nil, nil, nil, len + 1
end

-- Parse attributes from source[bstart .. bend-1] with strict attribute count cap.
-- Recognizes syntactic self-close '/' between attributes (including after boolean
-- attributes like <input disabled/>) while keeping '/' inside unquoted values.
local function parse_attrs_bounded(source, bstart, bend, max_attrs)
    local blen = bend - bstart
    if blen <= 0 then return {}, false, 0 end
    local raw = source:sub(bstart, bend - 1)
    local attrs, count, self_closing = {}, 0, false
    local p, rlen = 1, #raw
    while p <= rlen do
        if pat_ws_end:match(raw, p) then break end
        if pat_self_close:match(raw, p) then
            self_closing = true
            break
        end
        count = count + 1
        if count > max_attrs then
            return nil, {code = "PARSE_TOO_COMPLEX", message = "HTML 標籤屬性數量超過上限"}
        end
        local name, val, next_p = pat_attr_step:match(raw, p)
        if not name or not next_p or next_p <= p then
            return nil, {code = "PARSE_CHANGED", message = "HTML 屬性語法無效"}
        end
        local key = name:lower()
        if attrs[key] == nil then attrs[key] = val end
        p = next_p
    end
    return attrs, self_closing, count
end

local function normalize_cover_url(raw)
    if type(raw) ~= "string" then return nil end
    raw = H.decode(raw):gsub("^%s+", ""):gsub("%s+$", "")
    if raw:sub(1, 2) == "//" then raw = "https:" .. raw
    elseif raw:sub(1, 1) == "/" then raw = Routes.origin .. raw end
    if #raw <= 4096 and raw:match("^https://[%w%.%-]+/") and not raw:find("[%z\r\n%s\\]") then
        return Routes.isPlaceholderCover(raw) and "" or raw
    end
    return nil
end

local function resolve_chapter_img_url(attrs, base_url)
    local url = H.decode(attrs["data-src"] or attrs["data-lazy-src"] or attrs["data-original"] or attrs["data-url"] or attrs.src or "")
    if url:sub(1, 2) == "//" then
        url = "https:" .. url
    elseif url:sub(1, 1) == "/" then
        url = Routes.origin .. url
    end
    if url ~= "" and not url:match("^[%a][%w+.-]*:") then
        local base_path = Routes.chapterKey(base_url or "")
        if base_path then
            local path = base_path:match("^(.*)/[^/]+$") .. "/" .. url
            local segments = {}
            for part in path:gmatch("[^/]+") do
                if part == ".." then
                    if #segments == 0 then return nil end
                    table.remove(segments)
                elseif part ~= "." then
                    segments[#segments + 1] = part
                end
            end
            url = Routes.origin .. "/" .. table.concat(segments, "/")
        end
    end
    if not url:match("^https://[^/%s]+/") then return nil end
    return url
end

-- Only the frame that actually matches `tag` receives explicit_close = true;
-- implicitly unwound inner frames receive explicit_close = false!
local function unwind_to(stack, tag, on_pop)
    local match_idx
    for idx = #stack, 1, -1 do
        if stack[idx].tag == tag then match_idx = idx; break end
    end
    if not match_idx then return false end
    for idx = #stack, match_idx, -1 do
        local frame = stack[idx]
        stack[idx] = nil
        if on_pop then on_pop(frame, idx == match_idx) end
    end
    return true
end

function M.chapter(source, entry, limits)
    if not lpeg then return nil, {code = "DEPENDENCY_MISSING", message = "LPeg unavailable"} end
    if H.loggedOut(source) then return nil, {code = "AUTH_REQUIRED", message = "此章節需要登入"} end
    limits = limits or {}
    local max_bytes = limits.max_source_bytes or MAX_SOURCE_BYTES
    local max_tokens = limits.max_tokens or MAX_TOKENS
    local max_depth = limits.max_depth or MAX_DEPTH
    local max_output = limits.max_output_bytes or MAX_OUTPUT_BYTES
    local max_tag_bytes = limits.max_tag_bytes or MAX_TAG_BYTES
    local max_attrs = limits.max_attrs or MAX_ATTRS_PER_TAG
    if type(source) ~= "string" or #source > max_bytes then
        return nil, {code = "RESPONSE_TOO_LARGE", message = "網頁過大"}
    end
    if source:find("@font-face", 1, true) or source:find("mapping-font", 1, true) then
        return nil, {code = "UNSUPPORTED_FONT", message = "此章節使用待驗證的字體映射"}
    end

    local len = #source
    local pos, tokens = 1, 0
    local stack = {}

    local h2_depth, h2_done, h2_parts = 0, false, {}
    local in_content, content_found, content_closed = false, false, false
    local has_oops, has_pw_input, has_pw_btn = false, false, false
    local skip_depth = 0
    local out, out_bytes = {}, 0
    local refs = {}
    local base_url = entry and (entry.source_url or entry.chapter_key) or ""
    local output_overflow = false

    local function emit(str)
        if #str == 0 then return true end
        out_bytes = out_bytes + #str
        if out_bytes > max_output then
            output_overflow = true
            return false
        end
        out[#out + 1] = str
        return true
    end

    local function pop_frame(frame, explicit_close)
        if frame.is_h2 and not h2_done then
            h2_depth = h2_depth - 1
            if h2_depth == 0 then h2_done = true end
        end
        if frame.is_forbidden then
            skip_depth = skip_depth - 1
        end
        if frame.emitted_close then
            emit(frame.emitted_close)
        end
        if frame.is_content_root then
            in_content = false
            if explicit_close then content_closed = true end
        end
    end

    while pos <= len do
        tokens = tokens + 1
        if tokens > max_tokens then
            return nil, {code = "PARSE_TOO_COMPLEX", message = "章節結構過於複雜，已拒絕截斷解析"}
        end
        local kind, a1, a2, a3, next_pos = next_token(source, pos, len, max_tag_bytes)
        if kind == "error" then
            return nil, {code = a1, message = a2}
        end
        if not kind or not next_pos or next_pos <= pos then break end
        pos = next_pos

        if kind == "unterminated" then
            if in_content then
                return nil, {code = "PARSE_TRUNCATED", message = "章節正文標籤未完整閉合（回應截斷）"}
            end
            break
        elseif kind == "open" then
            local tag = a1:lower()
            local attrs, self_closing, attr_count = parse_attrs_bounded(source, a2, a3, max_attrs)
            if not attrs then return nil, self_closing end
            tokens = tokens + attr_count
            if tokens > max_tokens then
                return nil, {code = "PARSE_TOO_COMPLEX", message = "章節結構過於複雜，已拒絕截斷解析"}
            end
            local is_void = self_closing or VOID_TAGS[tag] == true

            if h2_depth > 0 and not h2_done then h2_parts[#h2_parts + 1] = " " end

            if not is_void and (tag == "script" or tag == "style") then
                local after_raw, raw_err = skip_raw_element(source, pos, len, tag, max_tag_bytes)
                if raw_err then return nil, raw_err end
                pos = after_raw
            else
                if not is_void and #stack >= max_depth then
                    return nil, {code = "PARSE_TOO_COMPLEX", message = "章節巢狀層級超過上限"}
                end

                local starting_content = false
                if not content_found and has_class(attrs.class, "forum-content") then
                    content_found = true
                    in_content = true
                    starting_content = true
                end

                local is_h2 = false
                if not h2_done and tag == "h2" and not is_void then
                    is_h2 = true
                    h2_depth = h2_depth + 1
                end

                local is_forbidden = false
                local emitted_close = nil

                if in_content then
                    if attrs.id == "oops" then has_oops = true end
                    if tag == "input" and attrs.id == "pw" then has_pw_input = true end
                    if has_class(attrs.class, "btn-send-pw") then has_pw_btn = true end

                    if skip_depth == 0 then
                        if FORBIDDEN_CHAPTER_TAGS[tag] then
                            if not is_void then
                                is_forbidden = true
                                skip_depth = skip_depth + 1
                            end
                        elseif tag == "details" then
                            if not emit('<div class="esj-details">') then
                                return nil, {code = "CHAPTER_TOO_LARGE", message = "章節輸出超過容量限制"}
                            end
                            if is_void then
                                if not emit("</div>") then return nil, {code = "CHAPTER_TOO_LARGE", message = "章節輸出超過容量限制"} end
                            else
                                emitted_close = "</div>"
                            end
                        elseif tag == "summary" then
                            if not emit('<p class="esj-summary">▾ ') then
                                return nil, {code = "CHAPTER_TOO_LARGE", message = "章節輸出超過容量限制"}
                            end
                            if is_void then
                                if not emit("</p>") then return nil, {code = "CHAPTER_TOO_LARGE", message = "章節輸出超過容量限制"} end
                            else
                                emitted_close = "</p>"
                            end
                        elseif ALLOWED_CHAPTER_TAGS[tag] then
                            local attr_str = ""
                            if tag == "img" then
                                local url = resolve_chapter_img_url(attrs, base_url)
                                if not url then
                                    refs.error = true
                                else
                                    local alt = H.decode(attrs.alt or "")
                                    refs[#refs + 1] = {url = url, ref = "esj-asset-" .. (#refs + 1), alt = alt}
                                    attr_str = ' src="' .. H.escape(url) .. '" alt="' .. H.escape(alt) .. '"'
                                end
                            elseif tag == "td" or tag == "th" then
                                for _, k in ipairs({"colspan", "rowspan"}) do
                                    local v = attrs[k]
                                    if v and v:match("^%d%d?$") then
                                        attr_str = attr_str .. " " .. k .. '="' .. v .. '"'
                                    end
                                end
                            end
                            if not (tag == "img" and refs.error) then
                                if EMIT_VOID[tag] then
                                    if not emit("<" .. tag .. attr_str .. " />") then
                                        return nil, {code = "CHAPTER_TOO_LARGE", message = "章節輸出超過容量限制"}
                                    end
                                else
                                    if not emit("<" .. tag .. attr_str .. ">") then
                                        return nil, {code = "CHAPTER_TOO_LARGE", message = "章節輸出超過容量限制"}
                                    end
                                    if is_void then
                                        if not emit("</" .. tag .. ">") then
                                            return nil, {code = "CHAPTER_TOO_LARGE", message = "章節輸出超過容量限制"}
                                        end
                                    else
                                        emitted_close = "</" .. tag .. ">"
                                    end
                                end
                            end
                        end
                    end
                end

                if not is_void then
                    stack[#stack + 1] = {
                        tag = tag,
                        is_h2 = is_h2,
                        is_content_root = starting_content,
                        is_forbidden = is_forbidden,
                        emitted_close = emitted_close,
                    }
                elseif starting_content then
                    in_content = false
                    content_closed = true
                end
            end
        elseif kind == "close" then
            if h2_depth > 0 and not h2_done then h2_parts[#h2_parts + 1] = " " end
            local tag = a1:lower()
            unwind_to(stack, tag, pop_frame)
            if output_overflow then
                return nil, {code = "CHAPTER_TOO_LARGE", message = "章節輸出超過容量限制"}
            end
        elseif kind == "text" then
            if h2_depth > 0 and not h2_done then
                h2_parts[#h2_parts + 1] = a1
            end
            if in_content and skip_depth == 0 then
                local escaped = H.escape(H.decode(a1))
                if not emit(escaped) then
                    return nil, {code = "CHAPTER_TOO_LARGE", message = "章節輸出超過容量限制"}
                end
            end
        end
    end

    while #stack > 0 do
        local frame = stack[#stack]
        stack[#stack] = nil
        pop_frame(frame, false)
    end
    if output_overflow then
        return nil, {code = "CHAPTER_TOO_LARGE", message = "章節輸出超過容量限制"}
    end

    if not content_found then
        return error_changed("找不到章節正文；未把整頁當作小說")
    end
    if not content_closed then
        return nil, {code = "PARSE_TRUNCATED", message = "章節正文未完整閉合（回應截斷）"}
    end
    if has_oops and has_pw_input and has_pw_btn then
        return nil, {code = "PASSWORD_REQUIRED", message = "此章節需要密碼"}
    end
    if refs.error then
        return nil, {code = "UNSUPPORTED_ASSET", message = "章節含不支援的插圖來源，未把缺圖內容標為完整"}
    end

    local xhtml = table.concat(out)
    if xhtml:gsub("<[^>]*>", ""):match("^%s*$") and #refs == 0 then
        return nil, {code = "EMPTY_CONTENT", message = "章節正文為空"}
    end
    local h2_title = clean_text(table.concat(h2_parts))
    return {
        chapter_key = entry.chapter_key,
        title = h2_title ~= "" and h2_title or entry.title,
        xhtml = xhtml,
        content_revision = H.digest(xhtml),
        asset_refs = refs,
        completeness = #refs > 0 and "pending_assets" or "complete",
    }
end

function M.detail(source, id, limits)
    if not lpeg then return nil, {code = "DEPENDENCY_MISSING", message = "LPeg unavailable"} end
    limits = limits or {}
    local max_bytes = limits.max_source_bytes or MAX_SOURCE_BYTES
    local max_tokens = limits.max_tokens or MAX_TOKENS
    local max_depth = limits.max_depth or MAX_DEPTH
    local max_output = limits.max_output_bytes or MAX_OUTPUT_BYTES
    local max_tag_bytes = limits.max_tag_bytes or MAX_TAG_BYTES
    local max_attrs = limits.max_attrs or MAX_ATTRS_PER_TAG
    if type(source) ~= "string" or #source > max_bytes then
        return nil, {code = "RESPONSE_TOO_LARGE", message = "網頁過大"}
    end

    local len = #source
    local pos, tokens, elem_index = 1, 0, 0
    local stack = {}

    -- Flat O(1) text log: captures record only start_idx instead of duplicating text per stack frame.
    local text_log = {}
    local function push_text(chunk)
        text_log[#text_log + 1] = chunk
    end

    -- Open-time reserved selector slots (preserves strict document-order & selector priority).
    local title_slots = {}   -- [1]=.book-detail h2, [2]=h2, [3]=h1
    local author_slots = {}  -- [1]=.card-author, [2]=.product-author, [3]=[itemprop=author]
    local status_slots = {}  -- [1]=.card-status, [2]=.book-status, [3]=[itemprop=creativeWorkStatus]
    local fav_slots = {}     -- [1]=.btn-favorite, [2]=#favorite, [3]=#add_favorite
    local desc_slot, ep_slot
    local cover_buckets = {}
    local views, likes
    local tags = {}
    local detail_author, detail_category, detail_updated, detail_status

    local catalog_found, catalog_closed = false, false
    -- Linear forward accumulator for catalog_revision (excludes <script> and <!-- --> cleanly).
    local catalog_digest_parts = {}
    local entries, seen_entries = {}, {}

    local ctx = {
        book_detail = 0,
        ul_book_detail = 0,
        card_img_tiles = 0,
        main_img = 0,
        product_gallery = 0,
        product_thumb = 0,
        product_thumbnail = 0,
        card_ep = 0,
        card_other = 0,
        widget_tags = 0,
        chapter_list = 0,
        in_chapter_a = 0,
    }
    local headings, chapter_a_opened, details_seen = {}, 0, false
    local details_stack = {}

    local function pick_cover(priority, attrs)
        if cover_buckets[priority] then return end
        local raw = attrs["data-src"] or attrs["data-lazy-src"] or attrs["data-original"] or attrs["data-url"] or attrs.src
        local url = normalize_cover_url(raw)
        if url then cover_buckets[priority] = url end
    end

    local function finish_capture(cap, end_log_idx)
        local raw_txt = end_log_idx >= cap.start_idx and table.concat(text_log, "", cap.start_idx, end_log_idx) or ""
        local txt = clean_text(raw_txt)
        if cap.kind == "slot_text" then
            if cap.strip then txt = strip_label(txt, cap.strip) end
            if txt ~= "" then cap.slot.value = txt end
        elseif cap.kind == "col_other" then
            local n = tonumber((txt:gsub("%D", "")))
            if n and cap.icon_kind == "eye" then views = n
            elseif n and cap.icon_kind == "heart" then likes = n end
        elseif cap.kind == "detail_li" then
            if txt:find("作者", 1, true) then
                local a_txt = cap.first_a or ""
                detail_author = a_txt ~= "" and a_txt or strip_label(txt, "作者")
            end
            if txt:find("類型", 1, true) then detail_category = strip_label(txt, "類型") end
            if txt:find("更新日期", 1, true) then detail_updated = strip_label(txt, "更新日期") end
            if txt:find("狀態", 1, true) or txt:find("状态", 1, true) then
                detail_status = strip_label(strip_label(txt, "狀態"), "状态")
            end
        elseif cap.kind == "detail_li_a" then
            if cap.parent_li and not cap.parent_li.first_a then cap.parent_li.first_a = txt end
        elseif cap.kind == "tag_a" then
            tags[#tags + 1] = txt
        elseif cap.kind == "fav" then
            if txt:find("取消", 1, true) or txt:find("已收藏", 1, true) then cap.slot.state = true
            elseif txt:find("收藏", 1, true) then cap.slot.state = false end
        elseif cap.kind == "heading" then
            if chapter_a_opened == cap.anchors_before and txt ~= "" then
                headings[#headings + 1] = {title = txt, at = cap.at}
            end
        elseif cap.kind == "summary" and cap.details_ref and cap.details_ref.title == nil then
            cap.details_ref.title = txt
        elseif cap.kind == "chapter_a" then
            local href = H.decode(cap.href or "")
            local key = Routes.chapterKey(href)
            local name = H.decode(cap.data_title or ""):gsub("^%s+", ""):gsub("%s+$", "")
            if name == "" then name = txt end
            if name ~= "" and not seen_entries[key or href] then
                local entry = {
                    book_id = id,
                    title = name,
                    ordinal = #entries + 1,
                    kind = key and "chapter" or "external",
                    chapter_key = key or ("external:" .. H.digest(href)),
                    source_url = key and (Routes.origin .. key) or href,
                    access_state = key and "unknown" or "external",
                }
                local active_vol = cap.details_ref
                if active_vol then
                    entry.volume_id = active_vol.id
                    entry._details_ref = active_vol
                end
                entries[#entries + 1] = entry
                seen_entries[key or href] = true
            end
        end
    end

    local function pop_frame(frame, explicit_close)
        if frame.ctx_inc then
            for k in pairs(frame.ctx_inc) do ctx[k] = ctx[k] - 1 end
        end
        if frame.is_details then
            details_stack[#details_stack] = nil
        end
        if frame.captures then
            local end_idx = #text_log
            for i = 1, #frame.captures do finish_capture(frame.captures[i], end_idx) end
        end
        if frame.is_chapter_list and explicit_close then
            catalog_closed = true
        end
    end

    while pos <= len do
        tokens = tokens + 1
        if tokens > max_tokens then
            return nil, {code = "PARSE_TOO_COMPLEX", message = "作品詳情結構過於複雜，已拒絕截斷解析"}
        end
        local token_start = pos
        local kind, a1, a2, a3, next_pos = next_token(source, pos, len, max_tag_bytes)
        if kind == "error" then
            return nil, {code = a1, message = a2}
        end
        if not kind or not next_pos or next_pos <= pos then break end
        pos = next_pos

        if kind == "unterminated" then
            if ctx.chapter_list > 0 then
                return nil, {code = "PARSE_TRUNCATED", message = "作品目錄標籤未完整閉合（回應截斷）"}
            end
            break
        elseif kind == "open" then
            local tag = a1:lower()
            local attrs, self_closing, attr_count = parse_attrs_bounded(source, a2, a3, max_attrs)
            if not attrs then return nil, self_closing end
            tokens = tokens + attr_count
            if tokens > max_tokens then
                return nil, {code = "PARSE_TOO_COMPLEX", message = "作品詳情結構過於複雜，已拒絕截斷解析"}
            end
            local is_void = self_closing or VOID_TAGS[tag] == true

            if not is_void and (tag == "script" or tag == "style") then
                if tag == "style" then elem_index = elem_index + 1 end
                local raw_end, raw_err = skip_raw_element(source, pos, len, tag, max_tag_bytes)
                if raw_err then return nil, raw_err end
                -- Match v1: <style> stays in catalog digest with <!-- --> comments stripped; <script> is stripped.
                if tag == "style" and ctx.chapter_list > 0 then
                    catalog_digest_parts[#catalog_digest_parts + 1] = strip_html_comments_linear(source:sub(token_start, raw_end - 1))
                end
                pos = raw_end
            else
                if ctx.chapter_list > 0 then
                    catalog_digest_parts[#catalog_digest_parts + 1] = source:sub(token_start, next_pos - 1)
                end
                elem_index = elem_index + 1
                if not is_void and #stack >= max_depth then
                    return nil, {code = "PARSE_TOO_COMPLEX", message = "作品詳情巢狀層級超過上限"}
                end

                local cls = attrs.class or ""
                local aid = attrs.id or ""

                if has_class(cls, "lazyload") then
                    if ctx.card_img_tiles > 0 then pick_cover(1, attrs) end
                    if ctx.main_img > 0 then pick_cover(2, attrs) end
                end
                if tag == "img" then
                    if ctx.product_gallery > 0 then pick_cover(3, attrs) end
                    if ctx.product_thumb > 0 then pick_cover(4, attrs) end
                    if ctx.product_thumbnail > 0 then pick_cover(5, attrs) end
                    if ctx.card_img_tiles > 0 then pick_cover(6, attrs) end
                end

                if tag == "i" and ctx.card_other > 0 then
                    for idx = #stack, 1, -1 do
                        local caps = stack[idx].captures
                        if caps then
                            for c = 1, #caps do
                                if caps[c].kind == "col_other" and not caps[c].icon_kind then
                                    if cls:find("icon-eye", 1, true) then caps[c].icon_kind = "eye"
                                    elseif cls:find("icon-heart", 1, true) then caps[c].icon_kind = "heart" end
                                end
                            end
                        end
                    end
                end

                push_text(" ")

                -- Evaluate descendant selectors against ANCESTOR ctx BEFORE incrementing for current element!
                local is_details = false
                if tag == "details" and ctx.chapter_list > 0 then details_seen = true end
                if tag == "details" and ctx.chapter_list > 0 and not is_void then
                    is_details = true
                    details_stack[#details_stack + 1] = {id = "volume-" .. elem_index, title = nil}
                end

                local captures
                local start_idx = #text_log + 1
                local function add_cap(cap)
                    cap.start_idx = start_idx
                    captures = captures or {}
                    captures[#captures + 1] = cap
                end
                local function reserve_slot(tbl, key, strip_lbl)
                    if not tbl[key] then
                        local slot = {seen = true, value = nil}
                        tbl[key] = slot
                        add_cap({kind = "slot_text", slot = slot, strip = strip_lbl})
                    end
                end

                -- Document-order reservation at open time for all prioritized selectors (ancestor ctx only).
                if tag == "h2" and ctx.book_detail > 0 then reserve_slot(title_slots, 1) end
                if tag == "h2" then reserve_slot(title_slots, 2) end
                if tag == "h1" then reserve_slot(title_slots, 3) end
                if has_class(cls, "description") and not desc_slot then
                    desc_slot = {seen = true, value = nil}
                    add_cap({kind = "slot_text", slot = desc_slot})
                end
                if has_class(cls, "card-author") then reserve_slot(author_slots, 1, "作者") end
                if has_class(cls, "product-author") then reserve_slot(author_slots, 2, "作者") end
                if attrs.itemprop == "author" then reserve_slot(author_slots, 3, "作者") end
                if has_class(cls, "card-status") then reserve_slot(status_slots, 1) end
                if has_class(cls, "book-status") then reserve_slot(status_slots, 2) end
                if attrs.itemprop == "creativeWorkStatus" then reserve_slot(status_slots, 3) end
                if tag == "a" and ctx.card_ep > 0 and not ep_slot then
                    ep_slot = {seen = true, value = nil}
                    add_cap({kind = "slot_text", slot = ep_slot})
                end
                if has_class(cls, "column") and ctx.card_other > 0 then
                    add_cap({kind = "col_other"})
                end
                if tag == "li" and ctx.ul_book_detail > 0 then
                    add_cap({kind = "detail_li"})
                end
                if tag == "a" and ctx.ul_book_detail > 0 then
                    local parent_li
                    for idx = #stack, 1, -1 do
                        local sc = stack[idx].captures
                        if sc then
                            for c = 1, #sc do
                                if sc[c].kind == "detail_li" then parent_li = sc[c]; break end
                            end
                        end
                        if parent_li then break end
                    end
                    if parent_li then add_cap({kind = "detail_li_a", parent_li = parent_li}) end
                end
                if tag == "a" and ctx.widget_tags > 0 then
                    add_cap({kind = "tag_a"})
                end
                if has_class(cls, "btn-favorite") and not fav_slots[1] then
                    fav_slots[1] = {seen = true, state = nil}
                    add_cap({kind = "fav", slot = fav_slots[1]})
                end
                if aid == "favorite" and not fav_slots[2] then
                    fav_slots[2] = {seen = true, state = nil}
                    add_cap({kind = "fav", slot = fav_slots[2]})
                end
                if aid == "add_favorite" and not fav_slots[3] then
                    fav_slots[3] = {seen = true, state = nil}
                    add_cap({kind = "fav", slot = fav_slots[3]})
                end
                if tag == "summary" and #details_stack > 0 then
                    add_cap({kind = "summary", details_ref = details_stack[#details_stack]})
                end
                if tag == "p" and has_class(cls, "non") and ctx.chapter_list > 0 and ctx.in_chapter_a == 0 then
                    add_cap({kind = "heading", at = #entries, anchors_before = chapter_a_opened})
                end
                if tag == "a" and ctx.chapter_list > 0 then
                    chapter_a_opened = chapter_a_opened + 1
                    add_cap({
                        kind = "chapter_a",
                        href = attrs.href,
                        data_title = attrs["data-title"],
                        details_ref = details_stack[#details_stack],
                    })
                end

                -- Now push ancestor context flags for children of this element.
                local ctx_inc
                local function inc(k)
                    ctx_inc = ctx_inc or {}
                    ctx_inc[k] = true
                    ctx[k] = ctx[k] + 1
                end
                if has_class(cls, "book-detail") then
                    inc("book_detail")
                    if tag == "ul" then inc("ul_book_detail") end
                end
                if has_class(cls, "card-img-tiles") then inc("card_img_tiles") end
                if has_class(cls, "main-img") then inc("main_img") end
                if has_class(cls, "product-gallery") then inc("product_gallery") end
                if has_class(cls, "product-thumb") then inc("product_thumb") end
                if has_class(cls, "product-thumbnail") then inc("product_thumbnail") end
                if has_class(cls, "card-ep") then inc("card_ep") end
                if has_class(cls, "card-other") then inc("card_other") end
                if has_class(cls, "widget-tags") then inc("widget_tags") end
                if tag == "a" and ctx.chapter_list > 0 and not is_void then inc("in_chapter_a") end

                local is_chapter_list = false
                if aid == "chapterList" and not catalog_found then
                    catalog_found = true
                    is_chapter_list = true
                    inc("chapter_list")
                end

                local frame = {
                    tag = tag,
                    ctx_inc = ctx_inc,
                    is_chapter_list = is_chapter_list,
                    is_details = is_details,
                    captures = captures,
                }
                if is_void then
                    pop_frame(frame, true)
                else
                    stack[#stack + 1] = frame
                end
            end
        elseif kind == "close" then
            push_text(" ")
            local tag = a1:lower()
            local was_in_catalog = ctx.chapter_list > 0
            unwind_to(stack, tag, pop_frame)
            -- Include closing tags strictly INSIDE #chapterList (not #chapterList's own closer).
            if was_in_catalog and ctx.chapter_list > 0 then
                catalog_digest_parts[#catalog_digest_parts + 1] = source:sub(token_start, next_pos - 1)
            end
        elseif kind == "text" then
            push_text(a1)
            if ctx.chapter_list > 0 then
                catalog_digest_parts[#catalog_digest_parts + 1] = a1
            end
        elseif kind == "decl" then
            if ctx.chapter_list > 0 then
                catalog_digest_parts[#catalog_digest_parts + 1] = source:sub(token_start, next_pos - 1)
            end
        end
    end

    while #stack > 0 do
        local frame = stack[#stack]
        stack[#stack] = nil
        pop_frame(frame, false)
    end

    -- Stop at the FIRST reserved slot (even if empty/nil) to match DOM H.first(...) priority.
    local function first_val(slots, n)
        for i = 1, n do
            if slots[i] then return slots[i].value end
        end
        return nil
    end

    local title = first_val(title_slots, 3) or ""
    if not catalog_found or title == "" then
        return error_changed("作品詳情或目錄結構已改變")
    end
    if not catalog_closed then
        return nil, {code = "PARSE_TRUNCATED", message = "作品目錄未完整閉合（回應截斷）"}
    end

    for i = 1, #entries do
        local e = entries[i]
        local ref = e._details_ref
        if ref then
            e.volume_title = ref.title or ""
            e._details_ref = nil
        end
    end
    if not details_seen then M.applyHeadingVolumes(entries, headings) end

    local cover_url
    for p = 1, 6 do
        if cover_buckets[p] then cover_url = cover_buckets[p]; break end
    end
    local fav_state
    for p = 1, 3 do
        if fav_slots[p] then fav_state = fav_slots[p].state; break end
    end

    local canonical_url = Routes.origin .. Routes.detail(id)
    local author = detail_author or first_val(author_slots, 3)
    local status = detail_status or first_val(status_slots, 3)
    local latest_title = ep_slot and ep_slot.value or nil
    local summary_text = (desc_slot and desc_slot.value) or ""
    local catalog_revision = Hash.sha256(table.concat(catalog_digest_parts))

    -- Unconditional output-byte enforcement covering ALL returned string values (including empty catalogs).
    local output_bytes = #(tostring(id)) + #canonical_url + #title + #(cover_url or "")
        + #(author or "") + #(status or "") + #(latest_title or "") + #summary_text
        + #(detail_category or "") + #(detail_updated or "") + #catalog_revision
    for i = 1, #tags do output_bytes = output_bytes + #tags[i] end
    for i = 1, #entries do
        local e = entries[i]
        output_bytes = output_bytes + #(tostring(e.book_id or "")) + #(e.title or "")
            + #(e.kind or "") + #(e.chapter_key or "") + #(e.source_url or "")
            + #(e.access_state or "") + #(e.volume_id or "") + #(e.volume_title or "")
        if output_bytes > max_output then
            return nil, {code = "DETAIL_TOO_LARGE", message = "作品詳情輸出超過容量限制"}
        end
    end
    if output_bytes > max_output then
        return nil, {code = "DETAIL_TOO_LARGE", message = "作品詳情輸出超過容量限制"}
    end

    return {
        book_id = id,
        canonical_url = canonical_url,
        title = title,
        cover_url = cover_url,
        author = author,
        status = status,
        latest_title = latest_title,
        views = views,
        likes = likes,
        summary = summary_text,
        category = detail_category,
        updated_at = detail_updated,
        is_favorite = fav_state,
        entries = entries,
        tags = tags,
        catalog_revision = catalog_revision,
    }
end

return M
