-- Formal DataSource port contract decoupling UI & Services from any specific site protocol.
-- A direct on-device ESJ adapter and any future R76S/NAS companion service implement
-- this exact 4-port surface (Catalog / Content / Progress / Session).
local DataSource = {}

local REQUIRED = {
    catalog = {"home", "list", "search", "detail", "favorites", "setFavorite", "comments", "postComment"},
    content = {"fetchChapter", "fetchAsset"},
    progress = {"listHistory", "writeProgress"},
    session = {"login", "importSession", "validate", "logout", "snapshot", "restore", "accountContext"},
}

function DataSource.validate(ds)
    assert(type(ds) == "table", "DataSource must be a table")
    assert(type(ds.sourceId) == "function" and type(ds:sourceId()) == "string" and #ds:sourceId() > 0,
        "DataSource:sourceId() must return a non-empty string")
    assert(type(ds.capabilities) == "function" and type(ds:capabilities()) == "table",
        "DataSource:capabilities() must return a capability table")
    for port_name, methods in pairs(REQUIRED) do
        local port = ds[port_name]
        assert(type(port) == "table", "DataSource missing port: " .. port_name)
        for _, fn in ipairs(methods) do
            assert(type(port[fn]) == "function",
                string.format("DataSource.%s missing required method: %s", port_name, fn))
        end
    end
    return ds
end

return DataSource
