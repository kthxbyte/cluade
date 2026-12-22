-- bash accepts a timeout (seconds). A command killed by timeout reports
-- [timed out after Ns] instead of [exit code: 124], and the agent is not
-- wedged for the full sleep.

package.path = "./?.lua;./?/init.lua;" .. package.path
local T = require("tools")

local fail = 0
local function ok(cond, msg)
  if cond then print("  ok  - " .. msg) else print("  FAIL- " .. msg); fail = fail + 1 end
end

local base = os.tmpname(); os.remove(base)
os.execute("mkdir -p '" .. base .. "'")

local have_timeout = (os.execute("command -v timeout >/dev/null 2>&1") == 0)
ok(type(T.BASH_TIMEOUT_DEFAULT) == "number", "the default timeout is exposed")
ok(T.BASH_TIMEOUT_DEFAULT == 120, "the default timeout is 120s")

-- A short timeout kills a sleeping command and says so.
if have_timeout then
  local t0 = os.time()
  local r = T.execute(base, "bash", { command = "sleep 5", timeout = 1 })
  local elapsed = os.time() - t0
  ok(r.status == "ok", "a timed-out command is still a normal tool result")
  ok(r.output:find("[timed out after 1s]", 1, true) ~= nil,
    "the result announces the timeout (" .. r.output .. ")")
  ok(r.output:find("[exit code: 124]", 1, true) == nil, "no raw 124 exit marker is shown")
  ok(elapsed < 4, "the command was actually killed early (" .. elapsed .. "s)")
end

-- A non-zero exit that is not a timeout still reports [exit code: N].
do
  local r = T.execute(base, "bash", { command = "echo hi; exit 3", timeout = 10 })
  ok(r.status == "ok" and r.output:find("hi", 1, true) ~= nil, "output is kept")
  ok(r.output:find("[exit code: 3]", 1, true) ~= nil, "a normal failure reports its exit code")
  ok(r.output:find("timed out", 1, true) == nil, "no timeout marker for a plain failure")
end

-- A fast command under a generous timeout is untouched.
do
  local r = T.execute(base, "bash", { command = "printf ok", timeout = 5 })
  ok(r.output == "ok", "a fast command returns verbatim")
end

-- The default (no param) applies the 120s timeout, still fast for echo.
do
  local r = T.execute(base, "bash", { command = "echo default" })
  -- echo's own trailing newline comes back verbatim.
  ok(r.output == "default\n", "a command without timeout still runs")
end

-- The description advertises the parameter.
do
  local defs = T.get_definitions({ "bash" })
  local props = defs[1]["function"].parameters.properties
  ok(props.timeout ~= nil, "the bash schema exposes timeout")
end

os.execute("rm -rf '" .. base .. "'")
if fail == 0 then print("\nALL PASS") else print("\n" .. fail .. " FAILED"); os.exit(1) end
