-- A provider context-length rejection is recoverable: compact aggressively
-- (retain nothing), retry the same step once, and never loop. Any other error
-- stays the provider error it was.

package.path = "./?.lua;./?/init.lua;" .. package.path
local json = require("vendor.json")
local Agent = require("agent")

local fail = 0
local function ok(cond, msg)
  if cond then print("  ok  - " .. msg) else print("  FAIL- " .. msg); fail = fail + 1 end
end

-- 1. _is_context_error matches the wordings providers actually send.
do
  ok(Agent._is_context_error("HTTP 400: This model's maximum context length is 65536 tokens. However, you requested 70000 tokens."),
    "OpenAI-style maximum context length")
  ok(Agent._is_context_error("HTTP 400: context_length_exceeded"), "code-style context_length_exceeded")
  ok(Agent._is_context_error("The prompt is too long for this model"), "prompt too long")
  ok(Agent._is_context_error("input exceeds the context window"), "context window wording")
  ok(Agent._is_context_error("Please reduce the length of the messages or completion."),
    "reduce the length of the messages")
  ok(Agent._is_context_error("input token count (250000) exceeds the maximum number of tokens allowed (200000)"),
    "exceeds the maximum number of tokens")
  ok(Agent._is_context_error("Your request exceeded the maximum tokens allowed for this model"),
    "past-tense 'exceeded' is recognised too")
  ok(Agent._is_context_error("prompt length exceed the supported tokens"),
    "bare 'exceed' is recognised too")
  ok(not Agent._is_context_error("HTTP 401: invalid api key"), "an auth error is not a context error")
  ok(not Agent._is_context_error("curl exit 7: couldn't connect"), "a transport error is not a context error")
  ok(not Agent._is_context_error("request took too long"), "timeout prose is not a context error")
  ok(not Agent._is_context_error("too many tokens per minute, slow down"),
    "rate-limit prose is not a context error")
  ok(not Agent._is_context_error(nil), "nil is not a context error")
end

local base = os.tmpname(); os.remove(base)
os.execute("mkdir -p '" .. base .. "'")

local OLD = string.rep("old context ", 400)   -- big enough that the summary shrinks the history
local function seeded_session()
  return { id = "t", cwd = base, messages = {
    { role = "user", content = OLD .. "1" },
    { role = "assistant", content = OLD .. "2" },
    { role = "user", content = OLD .. "3" },
    { role = "assistant", content = OLD .. "4" },
  } }
end

local function run_with(chat_impl, config_extra)
  package.loaded["provider"] = {
    new = function(self, _) return setmetatable({}, { __index = self }) end,
    chat = chat_impl,
  }
  local config = { model = "test", base_url = "x", max_steps = 3, context_limit = 65536,
    sessions_dir = base .. "/s" }
  for k, v in pairs(config_extra or {}) do config[k] = v end
  local agent = Agent:init(config, base)
  local session = seeded_session()
  local rw, rf = io.write, io.flush
  io.write = function() end; io.flush = function() end
  agent:run(session, "now")
  io.write, io.flush = rw, rf
  return session
end

-- 2. A context overflow triggers one compaction and a successful retry.
do
  local chat_calls, summary_calls, retried_messages = 0, 0, nil
  local function chat(_, messages, tools, opts)
    if tools == nil then
      summary_calls = summary_calls + 1
      return { content = "OVERFLOW SUMMARY", finish_reason = "stop" }
    end
    chat_calls = chat_calls + 1
    if chat_calls == 1 then
      return nil, "HTTP 400: This model's maximum context length is 65536 tokens. However, you requested 70000 tokens."
    end
    retried_messages = messages
    return { content = "finished", finish_reason = "stop", usage = { total_tokens = 1 } }
  end
  local session = run_with(chat)
  ok(summary_calls == 1, "one checkpoint summary call was made (" .. summary_calls .. ")")
  ok(chat_calls == 2, "the request was retried once (" .. chat_calls .. ")")
  ok(retried_messages and retried_messages[1].content:find("<compacted-summary>\nOVERFLOW SUMMARY\n</compacted-summary>", 1, true) ~= nil,
    "the retried request carried the checkpoint")
  ok(retried_messages and #retried_messages < 6, "the retried request was much smaller")
  ok(session.messages[1].content:find("OVERFLOW SUMMARY", 1, true) ~= nil,
    "the compacted history was persisted")
  ok(session.steps == 1, "the retry did not consume a step (steps=" .. tostring(session.steps) .. ")")
end

-- 3. overflow_retries = 0 disables the retry.
do
  local chat_calls, summary_calls = 0, 0
  local function chat(_, messages, tools, opts)
    if tools == nil then summary_calls = summary_calls + 1; return { content = "S", finish_reason = "stop" } end
    chat_calls = chat_calls + 1
    return nil, "HTTP 400: context_length_exceeded"
  end
  local session = run_with(chat, { overflow_retries = 0 })
  ok(chat_calls == 1 and summary_calls == 0, "overflow_retries = 0 makes no retry")
  ok(session.messages[1].content:find("<compacted-summary>", 1, true) == nil, "history was not compacted")
end

-- 4. If the summary call fails, the original provider error path stands.
do
  local chat_calls, summary_calls = 0, 0
  local function chat(_, messages, tools, opts)
    if tools == nil then summary_calls = summary_calls + 1; return nil, "summary exploded" end
    chat_calls = chat_calls + 1
    return nil, "HTTP 400: maximum context length exceeded"
  end
  local session = run_with(chat)
  ok(summary_calls == 1, "the summary was attempted once")
  ok(chat_calls == 1, "no retry after the summary failed")
  ok(session.messages[1].content:find("<compacted-summary>", 1, true) == nil, "history untouched")
end

-- 5. Non-context errors are not retried.
do
  local chat_calls = 0
  local function chat(_, messages, tools, opts)
    chat_calls = chat_calls + 1
    return nil, "HTTP 401: invalid api key"
  end
  run_with(chat)
  ok(chat_calls == 1, "a non-context error is not retried")
end

os.execute("rm -rf '" .. base .. "'")
if fail == 0 then print("\nALL PASS") else print("\n" .. fail .. " FAILED"); os.exit(1) end
