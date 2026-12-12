-- A history where an assistant message carries tool_calls but some call has no
-- matching role="tool" result is rejected by the API (and leaves the model with
-- an unanswered action). cluade appends the assistant message before running the
-- tools, so an interruption/crash between the two -- or a legacy/corrupt session
-- loaded from disk -- can leave such an orphan. Agent.repair_tool_history heals
-- it by inserting a synthetic error result for each unanswered call, which is
-- exactly what the DeepSeek harness's ToolCallRecovery does before closing a
-- failed step.

package.path = "./?.lua;./?/init.lua;" .. package.path
local json = require("vendor.json")
local Agent = require("agent")

local fail = 0
local function ok(cond, msg)
  if cond then print("  ok  - " .. msg) else print("  FAIL- " .. msg); fail = fail + 1 end
end

local function call(id, name)
  return { id = id, type = "function", ["function"] = { name = name, arguments = "{}" } }
end

-- 1. An orphan assistant tool call gains one synthetic error result.
do
  local fixed = Agent.repair_tool_history({
    { role = "system", content = "sys" },
    { role = "assistant", content = "", tool_calls = { call("c1", "read") } },
  })
  ok(#fixed == 3, "orphan gains one synthetic result (got " .. #fixed .. " messages)")
  ok(fixed[2].role == "assistant", "assistant stays in place")
  ok(fixed[3].role == "tool" and fixed[3].tool_call_id == "c1",
    "synthetic result is a tool message for c1")
  local parsed = json.decode(fixed[3].content)
  ok(parsed.status == "error" and parsed.error ~= nil,
    "synthetic result is a JSON error payload")
end

-- 2. A complete history is left untouched.
do
  local complete = {
    { role = "system", content = "sys" },
    { role = "assistant", content = "", tool_calls = { call("c1", "read") } },
    { role = "tool", tool_call_id = "c1", content = '{"status":"ok"}' },
    { role = "user", content = "next" },
  }
  local fixed = Agent.repair_tool_history(complete)
  ok(#fixed == 4, "complete history unchanged (got " .. #fixed .. " messages)")
end

-- 3. Only the unanswered call in a multi-call batch is synthesized.
do
  local fixed = Agent.repair_tool_history({
    { role = "assistant", content = "", tool_calls = { call("c1", "read"), call("c2", "grep") } },
    { role = "tool", tool_call_id = "c1", content = '{"status":"ok"}' },
  })
  ok(#fixed == 3, "one result added for the missing call (got " .. #fixed .. " messages)")
  ok(fixed[2].tool_call_id == "c1", "existing result preserved first")
  ok(fixed[3].tool_call_id == "c2", "synthetic result covers only c2")
end

-- 4. The repair runs before the provider sees a resumed session's history.
do
  local tmp = os.tmpname(); os.remove(tmp)
  os.execute("mkdir -p '" .. tmp .. "'")

  local captured
  package.loaded["provider"] = {
    new = function(self, _) return setmetatable({}, { __index = self }) end,
    chat = function(_, messages)
      captured = messages
      return { content = "done", finish_reason = "stop", usage = { total_tokens = 1 } }
    end,
  }

  local config = { model = "test", base_url = "x", max_steps = 5, sessions_dir = tmp .. "/sessions" }
  local agent = Agent:init(config, tmp)

  local session = {
    id = "t", cwd = tmp,
    messages = {
      { role = "system", content = "sys" },
      { role = "assistant", content = "", tool_calls = { call("c1", "read") } },
    },
  }

  local real_write, real_flush = io.write, io.flush
  io.write = function() end
  io.flush = function() end
  agent:run(session, "continue")
  io.write, io.flush = real_write, real_flush

  local at
  for i, m in ipairs(captured) do
    if m.role == "assistant" and m.tool_calls then at = i break end
  end
  ok(at ~= nil, "provider received the resumed history")
  ok(at and captured[at + 1] and captured[at + 1].role == "tool"
    and captured[at + 1].tool_call_id == "c1",
    "provider saw a paired tool result for the orphan call")
  ok(session.messages[at + 1] and session.messages[at + 1].role == "tool",
    "the persisted session was repaired too")

  os.execute("rm -rf '" .. tmp .. "'")
end

if fail == 0 then print("\nALL PASS") else print("\n" .. fail .. " FAILED"); os.exit(1) end
