-- A full-file rewrite on a device that loses power mid-write can truncate the
-- session file and lose the history. save writes to a sibling temp file and
-- renames it into place, so a reader sees either the old or the new file, never
-- a partial one. load_session also heals an orphan tool call on the way in, so
-- a legacy/corrupt session is usable before its first run.

package.path = "./?.lua;./?/init.lua;" .. package.path
local json = require("vendor.json")
local Store = require("store")

local fail = 0
local function ok(cond, msg)
  if cond then print("  ok  - " .. msg) else print("  FAIL- " .. msg); fail = fail + 1 end
end

local tmp = os.tmpname(); os.remove(tmp)
local sessions = tmp .. "/sessions"
os.execute("mkdir -p '" .. sessions .. "'")

local function read_file(p)
  local f = io.open(p, "r"); if not f then return nil end
  local c = f:read("*a"); f:close(); return c
end

local function write_file(p, c)
  local f = io.open(p, "w"); f:write(c); f:close()
end

-- 1. A save round-trips and leaves no temporary sibling behind.
do
  Store.save_session(sessions, "s1", {
    id = "s1", cwd = tmp, title = "kept",
    messages = { { role = "user", content = "hi" } },
  })
  local raw = read_file(sessions .. "/s1.json")
  ok(raw ~= nil, "session file written")
  local parsed = json.decode(raw)
  ok(parsed.title == "kept", "saved content round-trips")

  local residue = false
  local f = io.popen('ls -1 "' .. sessions .. '" 2>/dev/null')
  if f then
    for entry in f:lines() do
      if entry:find(".tmp.", 1, true) then residue = true end
    end
    f:close()
  end
  ok(not residue, "no temp file left after save")
end

-- 2. Overwriting an existing session replaces it atomically (content swaps).
do
  Store.save_session(sessions, "s1", { id = "s1", cwd = tmp, messages = {} })
  local parsed = json.decode(read_file(sessions .. "/s1.json"))
  ok(#parsed.messages == 0, "second save replaced the first")
end

-- 3. load_session heals an orphan tool call.
do
  local orphan = {
    id = "s2", cwd = tmp,
    messages = {
      { role = "system", content = "sys" },
      { role = "assistant", content = "", tool_calls = {
        { id = "c1", type = "function", ["function"] = { name = "read", arguments = "{}" } } } },
    },
  }
  write_file(sessions .. "/s2.json", json.encode(orphan))
  local loaded = Store.load_session(sessions, "s2")
  ok(loaded ~= nil, "orphan session loads")
  local repaired = loaded.messages[3]
  ok(repaired and repaired.role == "tool" and repaired.tool_call_id == "c1",
    "load_session inserts the missing tool result")
  ok(repaired and json.decode(repaired.content).status == "error",
    "inserted result is an error payload")
end

-- 4. A complete session loads unchanged.
do
  local complete = {
    id = "s3", cwd = tmp,
    messages = {
      { role = "assistant", content = "", tool_calls = {
        { id = "c1", type = "function", ["function"] = { name = "read", arguments = "{}" } } } },
      { role = "tool", tool_call_id = "c1", content = '{"status":"ok"}' },
    },
  }
  write_file(sessions .. "/s3.json", json.encode(complete))
  local loaded = Store.load_session(sessions, "s3")
  ok(#loaded.messages == 2, "complete session not lengthened (got " .. #loaded.messages .. ")")
end

os.execute("rm -rf '" .. tmp .. "'")
if fail == 0 then print("\nALL PASS") else print("\n" .. fail .. " FAILED"); os.exit(1) end
