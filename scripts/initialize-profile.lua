-- Change only the ESJ development profile that run-emulator explicitly owns.
require("setupkoenv")
local profile = assert(arg[1])
assert(os.getenv("KO_HOME") == profile, "profile and KO_HOME must match")
local marker = assert(io.open(profile .. "/.esjzone-dev-profile", "rb"), "unowned profile")
marker:close()
local settings = require("luasettings"):open(profile .. "/settings.reader.lua")
local paths = settings:readSetting("extra_plugin_paths", {})
if type(paths) == "string" then paths = {paths} end
assert(type(paths) == "table", "invalid existing extra_plugin_paths; refused to replace it")
local plugin_dir, found = profile .. "/plugins", false
for _, path in ipairs(paths) do if path == plugin_dir then found = true end end
if not found then paths[#paths + 1] = plugin_dir end
settings:saveSetting("extra_plugin_paths", paths)
settings:flush()
print("Development profile plugin path initialized")
