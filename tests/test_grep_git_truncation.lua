-- glob/grep must not descend into .git, and hitting the result cap is
-- announced instead of silently cutting the list at 100 lines.

package.path = "./?.lua;./?/init.lua;" .. package.path
local T = require("tools")

local fail = 0
local function ok(cond, msg)
  if cond then print("  ok  - " .. msg) else print("  FAIL- " .. msg); fail = fail + 1 end
end

local base = os.tmpname(); os.remove(base)
os.execute("mkdir -p '" .. base .. "/src' '" .. base .. "/.git/objects'")
os.execute("touch '" .. base .. "/src/real.lua' '" .. base .. "/.git/objects/junk.lua'")
os.execute("printf 'needle here\\n' > '" .. base .. "/src/real.lua'")
os.execute("printf 'needle hidden\\n' > '" .. base .. "/.git/objects/junk.lua'")

-- glob ** skips .git
do
  local r = T.execute_glob(base, { pattern = "**/*.lua" })
  ok(r.status == "ok", "glob succeeds")
  ok(r.output:find("real.lua", 1, true) ~= nil, "the real match is listed")
  ok(r.output:find(".git", 1, true) == nil, "nothing under .git is listed")
end

-- grep skips .git
do
  local r = T.execute_grep(base, { pattern = "needle" })
  ok(r.status == "ok", "grep succeeds")
  ok(r.output:find("real.lua", 1, true) ~= nil, "the real match is listed")
  ok(r.output:find("junk.lua", 1, true) == nil, "no match from .git is listed")
end

-- A short result (well under the cap) carries no truncation notice.
do
  local g = T.execute_glob(base, { pattern = "**/*.lua" })
  ok(g.output:find("truncated", 1, true) == nil, "glob under the cap has no notice")
  local r = T.execute_grep(base, { pattern = "needle" })
  ok(r.output:find("truncated", 1, true) == nil, "grep under the cap has no notice")
end

-- The .git exclusion looks at the path column only: a match whose CONTENT
-- mentions /.git/ must still be reported.
do
  os.execute("printf 'local p = \"/.git/objects\"  needle_ref\\n' > '" .. base .. "/src/ref.lua'")
  local r = T.execute_grep(base, { pattern = "needle_ref" })
  ok(r.status == "ok", "grep with a /.git/ literal in the content succeeds")
  ok(r.output:find("ref.lua", 1, true) ~= nil, "a match whose content contains /.git/ is reported")
  -- The .git-exclusion assertions above still hold with the extra file around.
  local r2 = T.execute_grep(base, { pattern = "needle" })
  ok(r2.output:find("junk.lua", 1, true) == nil, "still no match from .git is listed")
end

-- Hitting the cap is announced (glob).
do
  os.execute("mkdir -p '" .. base .. "/many' && cd '" .. base .. "/many' && for i in $(seq 1 205); do : > f$i.txt; done")
  local r = T.execute_glob(base, { pattern = base .. "/many/*.txt" })
  ok(r.output:find("(truncated at " .. T.SEARCH_LIMIT .. " results; refine the pattern or path)", 1, true) ~= nil,
    "glob announces the cap")
  local n = 0
  for _ in r.output:gmatch("[^\n]+") do n = n + 1 end
  ok(n <= T.SEARCH_LIMIT + 1, "glob returns at most the cap plus the notice (" .. n .. ")")
end

-- Hitting the cap is announced (grep).
do
  local f = io.open(base .. "/many/big.txt", "w")
  for i = 1, 205 do f:write("needle line " .. i .. "\n") end
  f:close()
  local r = T.execute_grep(base, { pattern = "needle line", path = base .. "/many" })
  ok(r.output:find("(truncated at " .. T.SEARCH_LIMIT .. " results; refine the pattern or path)", 1, true) ~= nil,
    "grep announces the cap")
end

os.execute("rm -rf '" .. base .. "'")
if fail == 0 then print("\nALL PASS") else print("\n" .. fail .. " FAILED"); os.exit(1) end
