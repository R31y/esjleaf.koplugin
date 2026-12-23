local M = { origin = "https://www.esjzone.cc" }
function M.encode(value)
    return (tostring(value or ""):gsub("([^%w%-%.%_%~])", function(c)
        return string.format("%%%02X", c:byte())
    end))
end
function M.path(url)
    if type(url) ~= "string" or url:find("[%z\r\n\\]") then return nil end
    local path = url
    if url:sub(1, #M.origin) == M.origin then
        local rest = url:sub(#M.origin + 1)
        if rest:sub(1,1) ~= "/" then return nil end
        path = rest
    end
    if path:sub(1,1) ~= "/" or path:sub(1,2) == "//" then return nil end
    path = path:match("^([^#]*)")
    if path:find("%.%.") or path:lower():find("%%2e") or path:lower():find("%%2f") then return nil end
    return path
end
function M.bookID(url) local p=M.path(url); return p and p:match("^/detail/(%d+)%.html$") end
function M.chapterKey(url) local p=M.path(url); return p and p:match("^(/forum/%d+/%d+%.html)$") end
function M.detail(id)
    if type(id) ~= "string" or not id:match("^%d+$") then return nil end
    return "/detail/" .. id .. ".html"
end
function M.list(opts, cursor)
    opts = opts or {}
    local category, sort = tostring(opts.category or 0), tostring(opts.sort or 1)
    if not category:match("^[0-3]$") or not sort:match("^[1-8]$") then return nil end
    local page = tostring(cursor or 1)
    if not page:match("^%d+$") or tonumber(page) < 1 then return nil end
    return "/list-" .. category .. sort .. "/" .. page .. ".html"
end
function M.search(query, opts, cursor)
    if type(query) ~= "string" or query:match("^%s*$") then return nil end
    local list = M.list(opts, cursor)
    if not list then return nil end
    return (list:gsub("^/list%-", "/tags-"):gsub("/(%d+)%.html$", function(page)
        return "/" .. M.encode(query) .. "/" .. page .. ".html"
    end))
end
-- The site shows this picture for books without a cover.
function M.isPlaceholderCover(url) return url:find(M.origin.."/assets/img/empty.",1,true)==1 end
return M
