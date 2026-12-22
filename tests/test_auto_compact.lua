-- When the context crosses compact_threshold cluade no longer just warns: it
-- prunes old tool results, then asks the model for a checkpoint summary of the
-- oldest span and replaces that span with a system checkpoint, keeping a recent
-- tail verbatim. The summary request is bounded and never splits a tool pair.
-- Auto-compaction is skippable with auto_compact = false.

package.path = "./?.lua;./?/init.lua;" .. package.path
local json = require("vendor.json")
local Agent = require("agent")

local fail = 0
local function ok(cond, msg)
  if cond then print("  ok  - " .. msg) else print("  FAIL- " .. msg); fail = fail + 1 end
end

local base = os.tmpname(); os.remove(base)
os.execute("mkdir -p '" .. base .. "'")

local function stub_llm(reply, err)
  local calls = {}
  return { calls = calls, chat = function(self, req, tools, opts)
    calls[#calls + 1] = { req = req, tools = tools, opts = opts }
    if err then return nil, err end
    return { content = reply, finish_reason = "stop" }
  end }
end

-- Count plain-text occurrences (no Lua pattern escaping: the needle may hold '-').
local function count_of(hay, needle)
  local n, pos = 0, 1
  while true do
    local s, e = hay:find(needle, pos, true)
    if not s then break end
    n = n + 1
    pos = e + 1
  end
  return n
end

-- 1. _retain_start: retain 0 keeps only the last message; a bigger budget keeps
--    more; a cut that lands on a tool result moves back to its assistant call.
do
  local m = {
    { role = "system", content = "s" },
    { role = "user", content = "u1" },
    { role = "assistant", content = "a1" },
    { role = "user", content = "u2" },
    { role = "assistant", content = "a2" },
  }
  ok(Agent._retain_start(m, 0) == 5, "retain 0 keeps only the last message")
  ok(Agent._retain_start(m, 1e9) == 2, "a huge budget keeps everything after the system")

  local pair = {
    { role = "system", content = "s" },
    { role = "user", content = "u1" },
    { role = "assistant", content = "", tool_calls = { { id = "c1", type = "function",
      ["function"] = { name = "read", arguments = "{}" } } } },
    { role = "tool", tool_call_id = "c1", content = "{\"status\":\"ok\",\"output\":\"x\"}" },
  }
  ok(Agent._retain_start(pair, 0) == 3, "a cut on a tool result moves back to its assistant call")
end

-- 2. compact_history produces a checkpoint system message plus the retained
--    tail, from a real summary call.
do
  local agent = Agent:init({ model = "test", base_url = "x", max_steps = 3,
    context_limit = 200000, sessions_dir = base .. "/s" }, base)
  local pad = string.rep("x", 2000)   -- old turns must outweigh the checkpoint to pass the shrink check
  local messages = {
    { role = "system", content = "BASE PROMPT" },
    { role = "user", content = "first old message " .. pad },
    { role = "assistant", content = "old answer " .. pad },
    { role = "user", content = "second old message " .. pad },
    { role = "assistant", content = "second old answer " .. pad },
    { role = "user", content = "recent question " .. pad },
    { role = "assistant", content = "recent answer" },
  }
  local before = Agent._messages_tokens(messages)
  local llm = stub_llm("SUMMARY TEXT")
  local new, err = agent:compact_history(llm, messages, { retain_tokens = 0 })
  ok(new ~= nil, "compaction returns a new list (" .. tostring(err) .. ")")
  ok(new and new[1].role == "system", "the first message is the system checkpoint")
  local sys = new and new[1].content or ""
  ok(sys:find("BASE PROMPT", 1, true) ~= nil, "the base prompt survives")
  ok(sys:find(Agent.COMPACT_PREAMBLE, 1, true) ~= nil, "the checkpoint preamble is present")
  ok(sys:find("<compacted-summary>\nSUMMARY TEXT\n</compacted-summary>", 1, true) ~= nil,
    "the summary is wrapped in compacted-summary tags")
  ok(new and #new == 2 and new[2].content == "recent answer", "only the last message is retained verbatim")
  ok(new and Agent._messages_tokens(new) < before, "the new history is smaller")
  ok(#llm.calls == 1, "exactly one summary call was made")
  local req = llm.calls[1].req
  ok(req[1].role == "system" and req[1].content:find("CONTEXT CHECKPOINT COMPACTION", 1, true) ~= nil,
    "the summary request carries the checkpoint instructions")
  ok(req[2].content:find("first old message", 1, true) ~= nil, "the span is sent to the summarizer")
  ok(llm.calls[1].tools == nil, "the summary request sends no tools")
end

-- 3. Failures: a failed or empty summary leaves the history alone.
do
  local agent = Agent:init({ model = "test", base_url = "x", max_steps = 3,
    context_limit = 200000, sessions_dir = base .. "/s" }, base)
  local messages = {
    { role = "system", content = "BASE" },
    { role = "user", content = "u1" }, { role = "assistant", content = "a1" },
    { role = "user", content = "u2" }, { role = "assistant", content = "a2" },
  }
  local new, err = agent:compact_history(stub_llm(nil, "boom"), messages, { retain_tokens = 0 })
  ok(new == nil and tostring(err):find("summary request failed", 1, true) ~= nil, "a failed request is reported")
  local new2, err2 = agent:compact_history(stub_llm("   "), messages, { retain_tokens = 0 })
  ok(new2 == nil and tostring(err2):find("empty", 1, true) ~= nil, "an empty summary is refused")
  local tiny = {
    { role = "system", content = "S" },
    { role = "user", content = "u1" }, { role = "assistant", content = "a1" },
  }
  local new3, err3 = agent:compact_history(stub_llm("x"), tiny, { retain_tokens = 0 })
  ok(new3 == nil and tostring(err3):find("no compactable history", 1, true) ~= nil,
    "a too-short history is not compacted")
end

-- 4. The run loop compacts by threshold; auto_compact = false only warns.
do
  local function run_once(auto_compact)
    local step, saw_summary_call = 0, 0
    local summary_reqs = {}
    package.loaded["provider"] = {
      new = function(self, _) return setmetatable({}, { __index = self }) end,
      chat = function(_, messages, tools, opts)
        if tools == nil then
          saw_summary_call = saw_summary_call + 1
          summary_reqs[#summary_reqs + 1] = messages
          return { content = "CHECKPOINT BODY", finish_reason = "stop" }
        end
        step = step + 1
        if step == 1 then
          return { content = "", finish_reason = "tool_calls", usage = { total_tokens = 1 },
            tool_calls = { { id = "c1", type = "function",
              ["function"] = { name = "bash", arguments = json.encode({ command = "echo hi" }) } } } }
        end
        return { content = "done", finish_reason = "stop", usage = { total_tokens = 1 } }
      end,
    }
    local config = { model = "test", base_url = "x", max_steps = 3, context_limit = 500,
      compact_threshold = 0.5, sessions_dir = base .. "/s" }
    if auto_compact ~= nil then config.auto_compact = auto_compact end
    local agent = Agent:init(config, base)
    local session = { id = "t", cwd = base, messages = {} }
    local rw, rf = io.write, io.flush
    io.write = function() end; io.flush = function() end
    agent:run(session, "go " .. string.rep("x", 2000))
    io.write, io.flush = rw, rf
    return session, saw_summary_call, summary_reqs
  end

  local session, calls = run_once(nil)
  ok(calls == 1, "the run made one checkpoint summary call (" .. calls .. ")")
  ok(session.messages[1].content:find("<compacted-summary>\nCHECKPOINT BODY\n</compacted-summary>", 1, true) ~= nil,
    "the session's system message is the checkpoint")
  local filler = false
  for _, m in ipairs(session.messages) do
    if type(m.content) == "string" and m.content:find("xxxxxxxx", 1, true) then filler = true end
  end
  ok(not filler, "the long old prompt was dropped from the live history")

  local session2, calls2 = run_once(false)
  ok(calls2 == 0, "auto_compact = false makes no summary call")
  local keeper = false
  for _, m in ipairs(session2.messages) do
    if type(m.content) == "string" and m.content:find("xxxxxxxx", 1, true) then keeper = true end
  end
  ok(keeper, "with auto_compact = false the old prompt is kept")
end

-- 5. Config defaults exist.
do
  local Store = require("store")
  local cfg = Store.load_config(base)
  ok(cfg.auto_compact ~= nil, "auto_compact has a default")
  ok(cfg.compact_retain_ratio ~= nil, "compact_retain_ratio has a default")
  ok(cfg.compact_max_tokens ~= nil, "compact_max_tokens has a default")
end

-- 6. _span_for_summary stays inside its budget, caps oversized messages and
--    notes how many messages it had to drop.
do
  ok(Agent._span_for_summary({}, 1000) == "", "an empty span serializes to the empty string")

  local many = {}
  for i = 1, 40 do
    many[i] = { role = "user", content = "message " .. i .. " " .. string.rep("z", 300) }
  end
  local budget = 5000
  local out = Agent._span_for_summary(many, budget)
  ok(#out <= budget + 200, "a long span stays inside the budget (#out=" .. #out .. ")")
  ok(out:find("earlier messages omitted for length", 1, true) ~= nil,
    "dropped messages are noted in the span")

  local big = { { role = "user", content = string.rep("q", 6000) } }
  local capped = Agent._span_for_summary(big, 100000)
  ok(#capped <= 4000 + 200, "an oversized message is capped (#capped=" .. #capped .. ")")
  ok(capped:find("... [truncated]", 1, true) ~= nil, "the cap is marked as truncated")
end

-- 7. A summary that would not shrink the history is refused.
do
  local agent = Agent:init({ model = "test", base_url = "x", max_steps = 3,
    context_limit = 200000, sessions_dir = base .. "/s" }, base)
  local tiny_messages = {
    { role = "system", content = "S" },
    { role = "user", content = "u1" }, { role = "assistant", content = "a1" },
    { role = "user", content = "u2" }, { role = "assistant", content = "a2" },
  }
  local new, err = agent:compact_history(
    stub_llm("a very long summary " .. string.rep("y", 500)), tiny_messages, { retain_tokens = 0 })
  ok(new == nil, "a summary longer than the history is refused")
  ok(tostring(err):find("would not shrink", 1, true) ~= nil,
    "the refusal reports that it would not shrink")
end

-- 8. Two compactions in a row replace the checkpoint instead of stacking it, and
--    the earlier summary is handed to the second summarizer call.
do
  local agent = Agent:init({ model = "test", base_url = "x", max_steps = 3,
    context_limit = 200000, sessions_dir = base .. "/s" }, base)
  local pad = string.rep("x", 2000)
  local messages = {
    { role = "system", content = "BASE PROMPT" },
    { role = "user", content = "old one " .. pad },
    { role = "assistant", content = "old answer one " .. pad },
    { role = "user", content = "old two " .. pad },
    { role = "assistant", content = "old answer two " .. pad },
    { role = "user", content = "recent question " .. pad },
    { role = "assistant", content = "recent answer" },
  }
  local first = "FIRST-EPOCH-CHECKPOINT"
  local second = "SECOND-EPOCH-CHECKPOINT"
  local llm1 = stub_llm(first)
  local new1, err1 = agent:compact_history(llm1, messages, { retain_tokens = 0 })
  ok(new1 ~= nil, "the first compaction succeeds (" .. tostring(err1) .. ")")
  ok(llm1.calls[1].opts.thinking == false, "the summary request asks for no thinking")

  -- A second compaction over the checkpointed history plus newer turns.
  local more = { new1[1] }
  for i = 2, #new1 do more[#more + 1] = new1[i] end
  more[#more + 1] = { role = "user", content = "newer question " .. pad }
  more[#more + 1] = { role = "assistant", content = "newer answer " .. pad }
  more[#more + 1] = { role = "assistant", content = "latest answer" }
  local llm2 = stub_llm(second)
  local new2, err2 = agent:compact_history(llm2, more, { retain_tokens = 0 })
  ok(new2 ~= nil, "the second compaction succeeds (" .. tostring(err2) .. ")")
  local sys2 = new2 and new2[1].content or ""
  ok(sys2:find(second, 1, true) ~= nil, "the new system carries the second summary")
  ok(sys2:find(first, 1, true) == nil, "the stale checkpoint is not stacked in the system")
  ok(sys2:find("BASE PROMPT", 1, true) ~= nil, "the base prompt still survives")
  ok(llm2.calls[1].req[2].content:find(first, 1, true) ~= nil,
    "the second summarizer request carries the earlier summary")
  local joined = sys2 .. "\n" .. llm2.calls[1].req[2].content
  local total = count_of(joined, first)
  ok(total == 1, "the first summary appears exactly once overall (got " .. total .. ")")
end

-- 9. A summary cut off at the output cap is refused rather than checkpointed.
do
  local agent = Agent:init({ model = "test", base_url = "x", max_steps = 3,
    context_limit = 200000, sessions_dir = base .. "/s" }, base)
  local pad = string.rep("x", 2000)
  local messages = {
    { role = "system", content = "BASE" },
    { role = "user", content = "u1 " .. pad },
    { role = "assistant", content = "a1 " .. pad },
    { role = "user", content = "u2 " .. pad },
    { role = "assistant", content = "a2 " .. pad },
    { role = "assistant", content = "tail" },
  }
  local llm = {
    calls = {},
    chat = function(self, req, tools, opts)
      self.calls[#self.calls + 1] = { req = req, tools = tools, opts = opts }
      return { content = "cut ...", finish_reason = "length" }
    end,
  }
  local new, err = agent:compact_history(llm, messages, { retain_tokens = 0 })
  ok(new == nil, "a truncated summary does not produce a checkpoint")
  ok(tostring(err):find("truncated", 1, true) ~= nil,
    "the refusal says the summary was truncated (" .. tostring(err) .. ")")
end

-- 10. A refused auto-compaction backs off instead of re-asking every step.
do
  local summary_calls, step = 0, 0
  package.loaded["provider"] = {
    new = function(self, _) return setmetatable({}, { __index = self }) end,
    chat = function(_, messages, tools, opts)
      if tools == nil then
        summary_calls = summary_calls + 1
        return nil, "boom"
      end
      step = step + 1
      if step <= 2 then
        return { content = "", finish_reason = "tool_calls", usage = { total_tokens = 1 },
          tool_calls = { { id = "c" .. step, type = "function",
            ["function"] = { name = "bash", arguments = json.encode({ command = "echo hi" }) } } } }
      end
      return { content = "done", finish_reason = "stop", usage = { total_tokens = 1 } }
    end,
  }
  local config = { model = "test", base_url = "x", max_steps = 3, context_limit = 500,
    compact_threshold = 0.5, sessions_dir = base .. "/s" }
  local agent = Agent:init(config, base)
  local session = { id = "t", cwd = base, messages = {} }
  local rw, rf = io.write, io.flush
  io.write = function() end; io.flush = function() end
  agent:run(session, "go " .. string.rep("x", 6000))
  io.write, io.flush = rw, rf
  ok(summary_calls == 1, "a refused compaction is not retried every step (got "
    .. summary_calls .. ")")
end

os.execute("rm -rf '" .. base .. "'")
if fail == 0 then print("\nALL PASS") else print("\n" .. fail .. " FAILED"); os.exit(1) end
