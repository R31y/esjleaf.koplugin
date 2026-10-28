local root = assert(arg[1], "repository root required")
package.path = root .. "/?.lua;" .. package.path
local lfs = require("lfs")
local files = {}
local function scan(path)
    for name in lfs.dir(path) do
        if name ~= "." and name ~= ".." then
            local full = path .. "/" .. name
            if lfs.attributes(full, "mode") == "directory" then scan(full)
            elseif name:match("%.lua$") then files[#files + 1] = full end
        end
    end
end
scan(root .. "/spec/unit")
table.sort(files)
local passed, failed = 0, 0
local t = {}
function t.eq(actual, expected) assert(actual == expected, "expected " .. tostring(expected) .. ", got " .. tostring(actual)) end
function t.ok(value, message) assert(value, message or "expected truthy value") end
function t.test(name, fn)
    local ok, err = pcall(fn)
    if ok then passed = passed + 1; print("PASS " .. name)
    else failed = failed + 1; io.stderr:write("FAIL " .. name .. ": " .. tostring(err) .. "\n") end
end
-- Unit suites cannot accidentally open a real socket.
package.preload["socket.http"] = function() error("network forbidden in unit tests") end
package.preload["ssl.https"] = function() error("network forbidden in unit tests") end
for _, file in ipairs(files) do
    local ok, suite = pcall(dofile, file)
    if not ok then failed = failed + 1; io.stderr:write(file .. ": " .. tostring(suite) .. "\n")
    elseif type(suite) == "function" then
        local ran, err = pcall(suite, t)
        if not ran then failed = failed + 1; io.stderr:write(file .. ": " .. tostring(err) .. "\n") end
    else failed = failed + 1; io.stderr:write(file .. ": suite must return function(t)\n") end
end
print(string.format("%d passed, %d failed (%d suites)", passed, failed, #files))
os.exit(failed == 0 and #files > 0 and 0 or 1)
