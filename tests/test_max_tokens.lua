-- When the model hits its output cap it returns finish_reason "length" (some
-- providers say "max_tokens") with a truncated assistant message and no tool
-- calls. Re-requesting the same truncated history only burns tokens until a
-- backstop fires, so the loop must end the turn and tell the user how to
-- continue -- the same "max-tokens is terminal" behavior the DeepSeek harness
-- implements.

package.path = "./?.lua;./?/init.lua;" .. package.path
local Agent = require("agent")

local fail = 0
local function ok(cond, msg)
  if cond then print("  ok  - " .. msg) else print("  FAIL- " .. msg); fail = fail + 1 end
end

local function run_with(finish)
  local tmp = os.tmpname(); os.remove(tmp)
  os.execute("mkdir -p '" .. tmp .. "'")

  local calls = 0
  package.loaded["provider"] = {
    new = function(self, _) return setmetatable({}, { __index = self }) end,
    chat = function(_, _)
      calls = calls + 1
      return { content = "partial answer", finish_reason = finish, usage = { total_tokens = 1 } }
    end,
  }

  local config = { model = "test", base_url = "x", max_steps = 5, sessions_dir = tmp .. "/sessions" }
  local agent = Agent:init(config, tmp)
  local session = { id = "t", cwd = tmp, messages = {} }

  local out = {}
  local real_write, real_flush = io.write, io.flush
  io.write = function(s) out[#out + 1] = tostring(s) end
  io.flush = function() end
  agent:run(session, "go")
  io.write, io.flush = real_write, real_flush

  os.execute("rm -rf '" .. tmp .. "'")
  return calls, table.concat(out), session
end

for _, finish in ipairs({ "length", "max_tokens" }) do
  local calls, text = run_with(finish)
  ok(calls == 1, "finish_reason=" .. finish .. " stops the turn after one request (got " .. calls .. ")")
  ok(text:find("token limit", 1, true) ~= nil,
    "finish_reason=" .. finish .. " reports the output-limit stop")
  ok(text:find("continue", 1, true) ~= nil,
    "finish_reason=" .. finish .. " tells the user how to continue")
end

if fail == 0 then print("\nALL PASS") else print("\n" .. fail .. " FAILED"); os.exit(1) end
