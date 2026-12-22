-- Tool params come from the model, so a path with a quote/space or a glob /
-- include value carrying shell metacharacters must be treated as data. None of
-- these may reach the shell unescaped.

package.path = "./?.lua;./?/init.lua;" .. package.path
local T = require("tools")

local fail = 0
local function ok(cond, msg)
  if cond then print("  ok  - " .. msg) else print("  FAIL- " .. msg); fail = fail + 1 end
end

local function exists(path)
  local f = io.open(path, "r")
  if f then f:close(); return true end
  return false
end

local function count(out)
  if not out or out == "(no matches)" then return 0 end
  local n = 0
  for _ in out:gmatch("[^\n]+") do n = n + 1 end
  return n
end

local base = os.tmpname()
os.remove(base)
local weird = base .. [[/my "dir" x]]        -- space + double quote in the name
os.execute("mkdir -p '" .. weird .. "'")

-- write: a missing parent directory is created with its name intact.
do
  local path = weird .. [[/new "sub" dir/a.txt]]     -- does not exist yet
  local r = T.execute(base, "write", { filePath = path, content = "hello" })
  ok(r.status == "ok", "write into a dir with a space and a quote succeeds")
  local f = io.open(path, "r")
  local body = f and f:read("*a") or nil
  if f then f:close() end
  ok(body == "hello", "the file has the written content")
end

-- glob: a relative pattern resolves in a directory whose name has a space.
do
  os.execute("printf 'x marks\\n' > '" .. weird .. "/x.lua'")
  os.execute("printf 'x marks\\n' > '" .. weird .. "/y.lua'")
  os.execute("printf 'no match here\\n' > '" .. weird .. "/z.md'")
  local r = T.execute(base, "glob", { pattern = "*.lua", path = weird })
  ok(count(r.output) == 2, "glob finds both .lua files in a dir with a space")
end

-- glob: a pattern carrying a shell separator must not run anything.
do
  local marker = base .. "/pwned-glob"
  T.execute(base, "glob", { pattern = base .. "/*.lua; touch " .. marker })
  ok(not exists(marker), "glob pattern with ';' does not run a shell command")
end

-- glob: params.path carrying a shell separator must not run anything.
do
  local marker = base .. "/pwned-path"
  T.execute(base, "glob", { pattern = "*.lua", path = weird .. "; touch " .. marker .. "; echo " })
  ok(not exists(marker), "glob path with ';' does not run a shell command")
end

-- grep: an include value carrying a shell separator must not run anything.
do
  local marker = base .. "/pwned-grep"
  T.execute(base, "grep", {
    pattern = "hello", path = weird,
    include = '*.txt"; touch ' .. marker .. '; echo "',
  })
  ok(not exists(marker), "grep include with quotes does not run a shell command")
end

-- grep: a plain include filter still restricts the search.
do
  local r = T.execute(base, "grep", { pattern = "x", path = weird, include = "*.md" })
  ok(count(r.output) == 0, "grep include *.md ignores the .lua files")
  local r2 = T.execute(base, "grep", { pattern = "x", path = weird, include = "*.lua" })
  ok(count(r2.output) > 0, "grep include *.lua matches the .lua files")
end

-- bash: a workdir carrying a single quote survives the nested escaping of
-- `cd '<dir>'` inside `timeout N sh -c '<...>'` (quote -> '\'' -> double escape).
local qdir = base .. "/it's here"
os.execute("mkdir -p '" .. qdir:gsub("'", "'\\''") .. "'")
do
  local r = T.execute(base, "bash", { command = "pwd", workdir = qdir })
  ok(r.status == "ok", "bash in a dir with a single quote succeeds")
  ok(tostring(r.output):find("it's here", 1, true) ~= nil,
    "pwd reports the quoted workdir (" .. tostring(r.output) .. ")")
end

-- background jobs: the same quote must survive the job launcher's own
-- sh -c '<cd ...>' wrapping.
do
  local r = T.execute(base, "bash", {
    command = "echo quoted-ok", workdir = qdir, run_in_background = true,
  })
  ok(r.status == "ok", "a background job in a dir with a single quote starts")
  local id = tostring(r.output):match("(job%-%d+)")
  ok(id ~= nil, "the job start output carries a job id (" .. tostring(r.output) .. ")")
  if id then
    local o = T.execute(base, "job_output", { job_id = id, wait = 5 })
    ok(tostring(o.output):find("quoted-ok", 1, true) ~= nil,
      "the job ran in the quoted workdir (" .. tostring(o.output) .. ")")
    ok(tostring(o.output):find("[status: exited 0]", 1, true) ~= nil,
      "the job exited cleanly (" .. tostring(o.output) .. ")")
  end
  T._reset_jobs()
end

os.execute('rm -rf "' .. base .. '"')

if fail == 0 then print("\nALL PASS") else print("\n" .. fail .. " FAILED"); os.exit(1) end
