-- Deliberately export only a short allowlist. Never crawl user data directories.
local Codec = require("esjzone.infra.codec")
local M = {}
function M.export(status, path)
    local allowed = { plugin_version = tostring(status.plugin_version or "unknown"),
        koreader_version = tostring(status.koreader_version or "unknown"),
        error_code = tostring(status.error_code or "none"),
        sync_state = tostring(status.sync_state or "unknown") }
    for key, value in pairs(allowed) do allowed[key] = value:sub(1, 80):gsub("[^%w%._%- ]", "?") end
    local file, err = io.open(path, "wb")
    if not file then return nil, err end
    file:write(Codec.encode(allowed))
    file:close()
    return true
end
return M
