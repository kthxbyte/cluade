-- The runtime-context snapshot carries the clock time (HH:MM) next to the date,
-- so the model can reason about how long a session has been running. The
-- re-emission rule is unchanged: a different body replaces the old snapshot.

package.path = "./?.lua;./?/init.lua;" .. package.path
local Agent = require("agent")

local fail = 0
local function ok(cond, msg)
  if cond then print("  ok  - " .. msg) else print("  FAIL- " .. msg); fail = fail + 1 end
end

local base = os.tmpname(); os.remove(base)
os.execute("mkdir -p '" .. base .. "'")

local body = Agent._runtime_body(base, "test-model")
ok(body:find("Working directory: " .. base, 1, true) ~= nil, "the directory is present")
ok(body:find("Date: %d%d%d%d%-%d%d%-%d%d") ~= nil, "the date line keeps its format")
ok(body:find("\nTime: %d%d:%d%d") ~= nil, "a Time: HH:MM line follows the date")
ok(body:find("Model: test-model", 1, true) ~= nil, "the model line is still there")

-- The snapshot changes when the clock text changes (same change detection the
-- run loop uses).
local body2 = Agent._runtime_body(base, "test-model")
ok(body == body2, "two calls within the same minute produce the same snapshot")

os.execute("rm -rf '" .. base .. "'")
if fail == 0 then print("\nALL PASS") else print("\n" .. fail .. " FAILED"); os.exit(1) end
