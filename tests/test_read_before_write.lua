-- With observe_writes on, write/edit on an existing file require a prior read
-- in this process, and fail when the file changed since that read (compared by
-- stat mtime+size). Creating a new file is always allowed. The registry is
-- in-memory and cleared by _reset_observed.

package.path = "./?.lua;./?/init.lua;" .. package.path
local T = require("tools")
local Agent = require("agent")

local fail = 0
local function ok(cond, msg)
  if cond then print("  ok  - " .. msg) else print("  FAIL- " .. msg); fail = fail + 1 end
end

local base = os.tmpname(); os.remove(base)
os.execute("mkdir -p '" .. base .. "'")

local function put(name, content)
  local path = base .. "/" .. name
  local f = io.open(path, "w"); f:write(content); f:close()
  return path
end

-- 1. Creating a new file needs no prior read.
T.set_observe_writes(true); T._reset_observed()
do
  local r = T.execute(base, "write", { filePath = base .. "/new.txt", content = "fresh" })
  ok(r.status == "ok", "writing a new file is allowed without a read")
  local r2 = T.execute(base, "write", { filePath = base .. "/new.txt", content = "again" })
  ok(r2.status == "ok", "writing what this process just wrote is allowed")
end

-- 2. Overwriting an existing unseen file is refused.
do
  local path = put("seen.txt", "one")
  local r = T.execute(base, "write", { filePath = path, content = "two" })
  ok(r.status == "error", "an unseen existing file is protected")
  ok(r.error:find('cannot modify "' .. path .. '": file has not been read', 1, true) ~= nil,
    "the error says to read the file first (" .. tostring(r.error) .. ")")
  local e = T.execute(base, "edit", { filePath = path, oldString = "one", newString = "two" })
  ok(e.status == "error" and e.error:find("file has not been read", 1, true) ~= nil,
    "edit is gated the same way")
  local f = io.open(path, "r"); local body = f:read("*a"); f:close()
  ok(body == "one", "the refused write left the file untouched")
end

-- 3. read → write and read → edit are allowed; the version refreshes.
do
  local path = put("flow.txt", "alpha\n")
  local rd = T.execute(base, "read", { filePath = path })
  ok(rd.status == "ok", "the read succeeds")
  local w = T.execute(base, "write", { filePath = path, content = "beta\n" })
  ok(w.status == "ok", "write after read is allowed")
  local e = T.execute(base, "edit", { filePath = path, oldString = "beta", newString = "gamma" })
  ok(e.status == "ok", "edit after the write (version refreshed) is allowed")
  local f = io.open(path, "r"); local body = f:read("*a"); f:close()
  ok(body == "gamma\n", "the edit landed")
end

-- 4. An external change between read and write is detected.
do
  local path = put("change.txt", "start\n")
  T.execute(base, "read", { filePath = path })
  local f = io.open(path, "a"); f:write("someone else appended\n"); f:close()
  local w = T.execute(base, "write", { filePath = path, content = "mine\n" })
  ok(w.status == "error", "a changed file is refused")
  ok(w.error:find("file changed since it was last read", 1, true) ~= nil,
    "the error says to re-read (" .. tostring(w.error) .. ")")
  local rd = T.execute(base, "read", { filePath = path })
  ok(rd.status == "ok", "re-reading works")
  local w2 = T.execute(base, "write", { filePath = path, content = "mine\n" })
  ok(w2.status == "ok", "after re-reading the write is allowed")
end

-- 5. A failed edit does not invalidate the observation.
do
  local path = put("miss.txt", "hello\n")
  T.execute(base, "read", { filePath = path })
  local bad = T.execute(base, "edit", { filePath = path, oldString = "nope", newString = "x" })
  ok(bad.status == "error" and bad.error:find("oldString not found", 1, true) ~= nil, "a missing oldString errors")
  local good = T.execute(base, "edit", { filePath = path, oldString = "hello", newString = "bye" })
  ok(good.status == "ok", "the observation still holds after a failed edit")
end

-- 6. Off by default at the tool level, on through Agent:init(config.observe_writes).
do
  T.set_observe_writes(false); T._reset_observed()
  local path = put("off.txt", "x")
  local r = T.execute(base, "write", { filePath = path, content = "y" })
  ok(r.status == "ok", "with the guard off, write needs no read")
  T._reset_observed()
  Agent:init({ model = "m", base_url = "x", max_steps = 2, observe_writes = true,
    sessions_dir = base .. "/s" }, base)
  local r2 = T.execute(base, "write", { filePath = path, content = "z" })
  ok(r2.status == "error" and r2.error:find("file has not been read", 1, true) ~= nil,
    "Agent:init turns the guard on from config")
  T.set_observe_writes(false); T._reset_observed()
end

os.execute("rm -rf '" .. base .. "'")
if fail == 0 then print("\nALL PASS") else print("\n" .. fail .. " FAILED"); os.exit(1) end
