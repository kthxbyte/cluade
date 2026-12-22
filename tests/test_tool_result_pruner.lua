-- Two layers keep oversized tool results out of the context:
--  1. Tools.cap_output spills anything over SPILL_THRESHOLD to .cluade/spill and
--     keeps head+tail inline — applied by Tools.execute to every tool but read.
--  2. Agent.prune_tool_results() shrinks old role="tool" history entries over
--     PRUNE_THRESHOLD to head + marker + tail, keeping the JSON envelope valid.

package.path = "./?.lua;./?/init.lua;" .. package.path
local json = require("vendor.json")
local T = require("tools")
local Agent = require("agent")

local fail = 0
local function ok(cond, msg)
  if cond then print("  ok  - " .. msg) else print("  FAIL- " .. msg); fail = fail + 1 end
end

local base = os.tmpname(); os.remove(base)
os.execute("mkdir -p '" .. base .. "'")

-- 1. Tools.cap_output: short text untouched, long text spilled and bounded.
do
  local same, capped = T.cap_output(base, "short")
  ok(same == "short" and capped == false, "short text passes through")

  local long = string.rep("a", 9000) .. "TAIL"
  local cut, did = T.cap_output(base, long)
  ok(did == true, "long text is capped")
  ok(cut:find("bytes omitted; full output saved to", 1, true) ~= nil, "the spill pointer is inline")
  ok(cut:find("read it with the read tool", 1, true) ~= nil, "the pointer says how to read it")
  ok(cut:sub(-4) == "TAIL", "the tail survives")
  local path = cut:match("(%.cluade/spill/[^%s;]+%.log)")
  ok(path ~= nil, "the spill path is named")
  local f = path and io.open(base .. "/" .. path, "r")
  local spilled = f and f:read("*a") or ""
  if f then f:close() end
  ok(spilled == long, "the spill file holds the full text")
end

-- 2. Tools.execute applies the cap to any tool except read.
do
  local fake = T._http_get
  T._http_get = function() return string.rep("w", 20000) end
  local r = T.execute(base, "web_fetch", { url = "https://example.org/" })
  T._http_get = fake
  ok(r.status == "ok" and #r.output < 7000, "web_fetch output is bounded by the shared cap (" .. #r.output .. ")")
  ok(r.output:find("bytes omitted; full output saved to", 1, true) ~= nil,
    "web_fetch uses the shared spill message")
end

-- 3. The pruner rewrites old role="tool" envelopes, keeps JSON valid, is idempotent.
do
  local big = string.rep("b", 12000) .. "TAIL"
  local messages = {
    { role = "system", content = "sys" },
    { role = "user", content = "run it" },
    { role = "assistant", content = "", tool_calls = { { id = "c1", type = "function",
      ["function"] = { name = "read", arguments = "{}" } } } },
    { role = "tool", tool_call_id = "c1", content = json.encode({ status = "ok", output = big }) },
    { role = "tool", tool_call_id = "c2", content = json.encode({ status = "ok", output = "small" }) },
    { role = "assistant", content = "done" },
  }
  local n = Agent.prune_tool_results(messages)
  ok(n == 1, "only the oversized tool result is pruned (got " .. tostring(n) .. ")")
  local okdec, parsed = pcall(json.decode, messages[4].content)
  ok(okdec and type(parsed) == "table", "the pruned envelope is still valid JSON")
  ok(parsed and parsed.output:find(Agent.PRUNE_MARK, 1, true) ~= nil, "the marker sits in the output")
  ok(parsed and parsed.output:sub(1, 4) == "bbbb", "the head survives")
  ok(parsed and parsed.output:sub(-4) == "TAIL", "the tail survives")
  ok(#messages[4].content < 6000, "the pruned entry is bounded (" .. #messages[4].content .. ")")
  ok(messages[5].content == json.encode({ status = "ok", output = "small" }), "small results are untouched")
  ok(Agent.prune_tool_results(messages) == 0, "pruning twice is a no-op")
end

-- 4. Non-JSON tool content is cut raw.
do
  local messages = {
    { role = "tool", tool_call_id = "c1", content = string.rep("q", 10000) .. "END" },
  }
  ok(Agent.prune_tool_results(messages) == 1, "raw content is pruned")
  ok(messages[1].content:find(Agent.PRUNE_MARK, 1, true) ~= nil and messages[1].content:sub(-3) == "END",
    "the raw cut keeps head, marker and tail")
end

-- 5. The run loop prunes before the next request when the context is over threshold.
do
  local file = base .. "/notes.txt"
  local lines = {}
  for i = 1, 200 do lines[i] = string.rep("n", 300) .. i end
  local f = io.open(file, "w"); f:write(table.concat(lines, "\n") .. "\n"); f:close()

  local seen_second_tool
  local step = 0
  package.loaded["provider"] = {
    new = function(self, _) return setmetatable({}, { __index = self }) end,
    chat = function(_, messages)
      step = step + 1
      if step == 1 then
        return { content = "", finish_reason = "tool_calls", usage = { total_tokens = 1 },
          tool_calls = { { id = "c1", type = "function",
            ["function"] = { name = "read", arguments = json.encode({ filePath = file }) } } } }
      end
      for _, m in ipairs(messages) do
        if m.role == "tool" then seen_second_tool = m.content end
      end
      return { content = "ok", finish_reason = "stop", usage = { total_tokens = 1 } }
    end,
  }
  local config = { model = "test", base_url = "x", max_steps = 3, context_limit = 1000,
    compact_threshold = 0.5, sessions_dir = base .. "/sessions" }
  local agent = Agent:init(config, base)
  local rw, rf = io.write, io.flush
  io.write = function() end; io.flush = function() end
  agent:run({ id = "t", cwd = base, messages = {} }, "go")
  io.write, io.flush = rw, rf
  ok(seen_second_tool ~= nil, "the second request carried the tool result")
  -- The tool message is a JSON envelope, so PRUNE_MARK's newlines reach the raw
  -- content \n-escaped; the marker is checked on the decoded output field.
  local seen_ok, seen_parsed = pcall(json.decode, seen_second_tool or "")
  local seen_output = (seen_ok and type(seen_parsed) == "table" and seen_parsed.output)
    or seen_second_tool
  ok(seen_output and seen_output:find(Agent.PRUNE_MARK, 1, true) ~= nil,
    "the old tool result was pruned before the next request")
  ok(seen_second_tool and #seen_second_tool < 8192,
    "the pruned envelope is bounded (" .. #(seen_second_tool or "") .. ")")
end

-- 6. The spill directory keeps only the newest 20 logs.
do
  for i = 1, 21 do T.cap_output(base, i .. string.rep("z", 9000)) end
  local p = io.popen("ls -1 " .. base .. "/.cluade/spill/*.log 2>/dev/null | wc -l")
  local n = tonumber((p and p:read("*l") or "0"):match("%d+")) or 0
  if p then p:close() end
  ok(n <= 20, "the spill dir is pruned to at most 20 logs (got " .. n .. ")")
  ok(n > 0, "pruning keeps the newest spills (got " .. n .. ")")
end

os.execute("rm -rf '" .. base .. "'")
if fail == 0 then print("\nALL PASS") else print("\n" .. fail .. " FAILED"); os.exit(1) end
