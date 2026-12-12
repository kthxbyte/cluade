-- The model should know cheap, current facts about its session (cwd, date,
-- model, git state) without those facts being baked into the system prompt or
-- re-sent every turn. Following the DeepSeek harness's runtime-context
-- projection: emit a <system-reminder> user message only when the facts change,
-- and mark later snapshots as replacing earlier ones. _runtime_body is a seam so
-- the test controls the facts.

package.path = "./?.lua;./?/init.lua;" .. package.path
local json = require("vendor.json")
local Agent = require("agent")

local fail = 0
local function ok(cond, msg)
  if cond then print("  ok  - " .. msg) else print("  FAIL- " .. msg); fail = fail + 1 end
end

local tmp = os.tmpname(); os.remove(tmp)
os.execute("mkdir -p '" .. tmp .. "'")

local current = "Working directory: /a\nDate: 2026-12-11\nModel: test"
Agent._runtime_body = function() return current end

local function stop_chat()
  return { content = "ok", finish_reason = "stop", usage = { total_tokens = 1 } }
end

local function run(session, prompt, chat)
  package.loaded["provider"] = {
    new = function(self, _) return setmetatable({}, { __index = self }) end,
    chat = chat or function() return stop_chat() end,
  }
  local config = { model = "test", base_url = "x", max_steps = 5, sessions_dir = tmp .. "/sessions" }
  local agent = Agent:init(config, tmp)
  local rw, rf = io.write, io.flush
  io.write = function() end; io.flush = function() end
  agent:run(session, prompt)
  io.write, io.flush = rw, rf
end

local function reminders(msgs)
  local list = {}
  for _, m in ipairs(msgs) do
    if m.role == "user" and type(m.content) == "string"
      and m.content:find("<system-reminder>", 1, true) then
      list[#list + 1] = m.content
    end
  end
  return list
end

local session = { id = "t", cwd = tmp, messages = {} }

run(session, "hello")
local r1 = reminders(session.messages)
ok(#r1 == 1, "first run adds one runtime reminder (got " .. #r1 .. ")")
ok(session.runtime_context == current, "first snapshot is stored on the session")
ok(r1[1] and r1[1]:find("describes your current session:", 1, true) ~= nil,
  "first reminder introduces the context")

run(session, "again")
ok(#reminders(session.messages) == 1, "unchanged facts add no reminder")

current = "Working directory: /b\nDate: 2026-12-11\nModel: test"
run(session, "moved")
local r2 = reminders(session.messages)
ok(#r2 == 2, "changed facts add a reminder (got " .. #r2 .. ")")
ok(r2[2] and r2[2]:find("replaces earlier versions", 1, true) ~= nil,
  "later reminder supersedes earlier ones")
ok(r2[2] and r2[2]:find("/b", 1, true) ~= nil, "later reminder carries the new value")

-- Compaction drops the retained reminder from history; the next run must
-- re-emit the facts rather than assume the model still has them.
local step = 0
local function compact_chat()
  step = step + 1
  if step == 1 then
    return {
      content = "", finish_reason = "tool_calls", usage = { total_tokens = 1 },
      tool_calls = { { id = "c1", type = "function",
        ["function"] = { name = "compact", arguments = json.encode({ summary = "sum" }) } } },
    }
  end
  return stop_chat()
end
run(session, "compact now", compact_chat)
ok(session.runtime_context == nil, "compaction clears the retained snapshot")
ok(#reminders(session.messages) == 0, "compaction drops the old reminder from history")

run(session, "next")
ok(#reminders(session.messages) == 1, "next run re-emits after compaction")
ok(session.runtime_context == current, "snapshot restored after compaction")

os.execute("rm -rf '" .. tmp .. "'")
if fail == 0 then print("\nALL PASS") else print("\n" .. fail .. " FAILED"); os.exit(1) end
