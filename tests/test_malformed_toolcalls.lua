-- A provider response with a malformed tool_call -- no `function` object, or
-- `arguments` that decode to something other than a table -- must not crash the
-- run. Every call still gets a role="tool" result (an orphan tool_call makes
-- the API reject the next replay), and nothing prompts the user for a call that
-- has no name to allow.

package.path = "./?.lua;./?/init.lua;" .. package.path
local json = require("vendor.json")
local Agent = require("agent")

local fail = 0
local function ok(cond, msg)
  if cond then print("  ok  - " .. msg) else print("  FAIL- " .. msg); fail = fail + 1 end
end

local real_write = io.write
local function silence() io.write = function() end end
local function restore_io() io.write = real_write end

-- Records whether a permission prompt was attempted.
local prompted = false
Agent._read_line = function() prompted = true; return "n" end

-- Run one agent step (max_steps=1) against a canned assistant response.
local function run_step(tool_calls, input)
  package.loaded["provider"] = {
    new = function()
      return {
        chat = function()
          return { content = "", tool_calls = tool_calls, finish_reason = "tool_calls" }
        end,
      }
    end,
  }
  local cfg = { model = "m", max_steps = 1, system_prompt = "s",
                sessions_dir = os.tmpname() }
  local a = Agent:init(cfg, "/tmp")
  a._augmentations = function() return "" end
  local session = { id = "test", messages = {}, cwd = "/tmp" }
  prompted = false
  silence()
  local good, err = pcall(function() a:run(session, input or "hi") end)
  restore_io()
  return good, err, session.messages or {}
end

local function tool_results_for(messages, id)
  local found = {}
  for _, m in ipairs(messages) do
    if m.role == "tool" and m.tool_call_id == id then found[#found + 1] = m end
  end
  return found
end

local function decoded_error(messages, id)
  local res = tool_results_for(messages, id)[1]
  if not res then return nil end
  local okd, parsed = pcall(json.decode, res.content)
  if not okd or type(parsed) ~= "table" then return nil end
  return parsed
end

-- 1. tool_call with no `function` object.
do
  local good, err, msgs = run_step({ { id = "call_1", type = "function" } })
  ok(good, "missing function object does not crash the run" ..
    (good and "" or (" (" .. tostring(err) .. ")")))
  local parsed = decoded_error(msgs, "call_1")
  ok(parsed ~= nil, "the call still gets a tool result")
  ok(parsed and parsed.status == "error", "the result is an error")
  ok(not prompted, "a nameless call never prompts for permission")
end

-- 2. tool_call whose `arguments` decode to a bare number (valid JSON, not a table).
do
  local good, err, msgs = run_step({
    { id = "call_2", type = "function", ["function"] = { name = "read", arguments = "42" } },
  })
  ok(good, "non-table JSON arguments do not crash the run" ..
    (good and "" or (" (" .. tostring(err) .. ")")))
  ok(decoded_error(msgs, "call_2") ~= nil, "the call still gets a tool result")
end

-- 3. tool_call whose `arguments` decode to a bare string.
do
  local good, err, msgs = run_step({
    { id = "call_3", type = "function", ["function"] = { name = "bash", arguments = '"ls"' } },
  })
  ok(good, "string-valued arguments do not crash the run" ..
    (good and "" or (" (" .. tostring(err) .. ")")))
  ok(decoded_error(msgs, "call_3") ~= nil, "the call still gets a tool result")
end

-- 4. tool_call that is not a table at all.
do
  local good, err, msgs = run_step({ "garbage" })
  ok(good, "a non-table tool_call does not crash the run" ..
    (good and "" or (" (" .. tostring(err) .. ")")))
  local tool_msgs = 0
  for _, m in ipairs(msgs) do if m.role == "tool" then tool_msgs = tool_msgs + 1 end end
  ok(tool_msgs == 1, "the malformed call is answered with an error result")
end

-- 5. Regression: a well-formed call still executes normally.
do
  local path = os.tmpname()
  local f = io.open(path, "w"); f:write("needle\n"); f:close()
  local good, err, msgs = run_step({
    { id = "call_ok", type = "function",
      ["function"] = { name = "read", arguments = json.encode({ filePath = path }) } },
  }, "read it")
  os.remove(path)
  ok(good, "a well-formed tool_call still runs" ..
    (good and "" or (" (" .. tostring(err) .. ")")))
  local parsed = decoded_error(msgs, "call_ok")
  ok(parsed and parsed.status == "ok", "the well-formed call returns status ok")
  ok(parsed and parsed.output and parsed.output:find("needle", 1, true) ~= nil,
    "the well-formed call returns the file content")
end

if fail == 0 then print("\nALL PASS") else print("\n" .. fail .. " FAILED"); os.exit(1) end
