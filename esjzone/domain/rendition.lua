-- Identity of a registered EPUB rendition: its book, revision and spine as stored. Two records with
-- the same signature describe the same file contents; anything else is a different rendition.
local Hash = require("esjzone.infra.hash")

local Rendition = {}

function Rendition.signature(record)
    local parts = {tostring(record.book_id), tostring(record.revision or "")}
    for _, e in ipairs(record.entries or {}) do
        local key = tostring(e.chapter_key)
        parts[#parts + 1] = table.concat({key, tostring(e.title or key), tostring(e.source_url or ""),
            tostring(e.href or ""), tostring(e.content_revision or "")}, "\31")
    end
    return Hash.sha256(table.concat(parts, "\30"))
end

return Rendition
