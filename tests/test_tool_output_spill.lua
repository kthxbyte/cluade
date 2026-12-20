-- Large bash output is bounded and spilled to a workspace-relative file that
-- the read tool can open, instead of flooding the context.

package.path = "./?.lua;./?/init.lua;" .. package.path
local T = require("tools")

local fail = 0
local function ok(cond, msg)
  if cond then print("  ok  - " .. msg) else print("  FAIL- " .. msg); fail = fail + 1 end
end

local base = os.tmpname()
os.remove(base)
os.execute('mkdir -p "' .. base .. '"')

-- Small output passes through untouched and creates no spill.
do
  local r = T.execute(base, "bash", { command = "printf 'hello world'" })
  ok(r.status == "ok", "small command succeeds")
  ok(r.output == "hello world", "small output is kept verbatim")
  local p = io.popen('ls -1 "' .. base .. '/.cluade/spill" 2>/dev/null')
  local listing = p and p:read("*a") or ""
  if p then p:close() end
  ok(listing == "", "small output does not create a spill file")
end

-- Large output is bounded, points at the spill, and the spill is complete.
local first_path
do
  local r = T.execute(base, "bash", {
    command = "python3 -c \"print('x' * 20000); import sys; sys.stderr.write('TAIL-ERROR')\"",
  })
  ok(r.status == "ok", "large command succeeds")
  ok(#r.output < 12000, "large output is bounded (got " .. #r.output .. " bytes)")
  local path = r.output:match("(%.cluade/spill/[^%s;]+%.log)")
  first_path = path
  ok(path ~= nil, "large output names the spill file")
  local f = path and io.open(base .. "/" .. path, "r")
  local spilled = f and f:read("*a") or ""
  if f then f:close() end
  ok(spilled:match("^x+\n?TAIL%-ERROR$") ~= nil and #spilled >= 20000,
    "spill file holds the full output (" .. #spilled .. " bytes)")
  ok(r.output:find("TAIL-ERROR", 1, true) ~= nil,
    "bounded output still shows the tail of the output")
  ok(r.output:find("read it with the read tool", 1, true) ~= nil,
    "bounded output tells the model how to read the spill")
  if path then
    local read_back = T.execute(base, "read", { filePath = path })
    ok(read_back.status == "ok" and read_back.output:find("x", 1, true) ~= nil,
      "read tool can open the spilled path")
  end
  local gi = io.open(base .. "/.cluade/spill/.gitignore", "r")
  local gi_body = gi and gi:read("*a") or ""
  if gi then gi:close() end
  ok(gi_body:find("*", 1, true) ~= nil, "spill directory ignores itself in git")
end

-- A second spill does not overwrite the first.
do
  local r = T.execute(base, "bash", { command = "python3 -c \"print('z' * 20000)\"" })
  local path = r.output:match("(%.cluade/spill/[^%s;]+%.log)")
  ok(path ~= nil and path ~= first_path, "a second spill gets its own file")
  if path and first_path then
    local a = io.open(base .. "/" .. first_path, "r")
    if a then a:close() end
    ok(a ~= nil, "the first spill file is still present")
  end
end

os.execute('rm -rf "' .. base .. '"')

if fail == 0 then print("\nALL PASS") else print("\n" .. fail .. " FAILED"); os.exit(1) end
