package.path = "./?.lua;./?/init.lua;" .. package.path

local fail = 0
local function ok(cond, msg)
  if cond then print("  ok  - " .. msg) else print("  FAIL- " .. msg); fail = fail + 1 end
end
local function has(list, value)
  for _, item in ipairs(list) do if item == value then return true end end
  return false
end

local tmp = os.tmpname(); os.remove(tmp); os.execute("mkdir -p '" .. tmp .. "'")
local png_path = tmp .. "/pic.png"
local f = assert(io.open(png_path, "wb"))
f:write(string.char(137, 80, 78, 71, 13, 10, 26, 10) .. "pixels"); f:close()
local A = require("attachments")
local Store = require("store")
local json = require("vendor.json")
local img = assert(A.load_image("pic.png", tmp, "pic.png"))
local image_part = img.parts[1]

local message = { role = "user", content = {
  { type = "text", text = "describe" }, image_part,
} }
local tokens = require("agent")._msg_tokens(message)
local text_tokens = require("agent")._msg_tokens({
  role = "user", content = { { type = "text", text = "describe" } },
})
ok(tokens < 1000, "image token estimate ignores base64 size (" .. tostring(tokens) .. ")")
ok(tokens - text_tokens >= 768,
  "image adds at least 768 tokens over text-only (" .. tostring(tokens - text_tokens) .. ")")
local span = require("agent")._span_for_summary({ message }, 100000)
ok(not span:find("base64", 1, true), "summary span omits base64 payloads")
ok(span:find("[image attached]", 1, true) ~= nil, "summary span keeps an image placeholder")

local Agent = require("agent")
ok(has(Agent._tool_names({}), "view_image") == false,
  "view_image hidden without vision")
ok(has(Agent._tool_names({ vision = true }), "view_image"),
  "view_image in normal toolset with vision")
ok(has(Agent._tool_names({ vision = true, plan = true }), "view_image"),
  "view_image in plan toolset with vision")
ok(has(Agent._tool_names({ vision = true, subagent = true }), "view_image"),
  "view_image in subagent toolset with vision")

local snapshots = {}
local step = 0
package.loaded["provider"] = {
  new = function(self, _) return setmetatable({}, { __index = self }) end,
  chat = function(_, messages, tools, opts)
    step = step + 1
    local snap = {}
    for i, m in ipairs(messages) do
      local copy = {}
      for k, v in pairs(m) do
        if k == "content" and type(v) == "table" then
          local parts = {}
          for j, p in ipairs(v) do
            local pc = {}
            for pk, pv in pairs(p) do
              if type(pv) == "table" then
                local sub = {}
                for sk, sv in pairs(pv) do sub[sk] = sv end
                pc[pk] = sub
              else
                pc[pk] = pv
              end
            end
            parts[j] = pc
          end
          copy.content = parts
        else
          copy[k] = v
        end
      end
      snap[i] = copy
    end
    snapshots[step] = snap
    if step == 1 then
      return {
        content = "",
        finish_reason = "tool_calls",
        tool_calls = { {
          id = "c1", type = "function",
          ["function"] = { name = "view_image", arguments = '{"path":"pic.png"}' },
        } },
        usage = { prompt_tokens = 10, completion_tokens = 2, total_tokens = 12 },
      }
    end
    return { content = "done", finish_reason = "stop",
      usage = { prompt_tokens = 20, completion_tokens = 1, total_tokens = 21 } }
  end,
}

local real_write, real_flush = io.write, io.flush
io.write = function() end
io.flush = function() end
local config = {
  model = "m", base_url = "x", max_steps = 3, vision = true,
  sessions_dir = tmp .. "/sessions", context_limit = 100000,
}
local agent = Agent:init(config, tmp)
local session = { id = "mm", messages = {}, cwd = tmp }
agent:run(session, "what is this", { image_part })
io.write, io.flush = real_write, real_flush

ok(step == 2, "two provider steps ran (got " .. step .. ")")
local first_user
for _, m in ipairs(snapshots[1] or {}) do
  if m.role == "user" and type(m.content) == "table" then first_user = m; break end
end
ok(first_user and first_user.content[1].type == "text"
  and first_user.content[1].text == "what is this", "prompt text is the first content part")
ok(first_user and first_user.content[2].type == "image_url",
  "attachment is the second content part")
ok(session.title == "what is this", "title backfill uses the text part")

local tool_msg, injected
for _, m in ipairs(snapshots[2] or {}) do
  if m.role == "tool" and m.tool_call_id == "c1" then tool_msg = m end
  if m.role == "user" and m ~= first_user and type(m.content) == "table"
    and m.content[1] and m.content[1].text
    and m.content[1].text:find("[context:attachment] view_image loaded", 1, true) then
    injected = m
  end
end
ok(tool_msg and not tool_msg.content:find("cluade_attachment", 1, true)
  and not tool_msg.content:find("base64", 1, true),
  "tool result envelope omits attachment data")
ok(injected and injected.content[2] and injected.content[2].type == "image_url",
  "successful view_image injects a following user image part")

local function snapshot_messages(messages)
  local snap = {}
  for i, m in ipairs(messages) do
    local copy = {}
    for k, v in pairs(m) do
      if k == "content" and type(v) == "table" then
        local parts = {}
        for j, p in ipairs(v) do
          local pc = {}
          for pk, pv in pairs(p) do
            if type(pv) == "table" then
              local sub = {}
              for sk, sv in pairs(pv) do sub[sk] = sv end
              pc[pk] = sub
            else
              pc[pk] = pv
            end
          end
          parts[j] = pc
        end
        copy.content = parts
      else
        copy[k] = v
      end
    end
    snap[i] = copy
  end
  return snap
end

-- Multiple tool calls in one assistant step: attachment injection must follow
-- every tool result, not split the contiguous tool-result block.
local png2_path = tmp .. "/pic2.png"
local f2 = assert(io.open(png2_path, "wb"))
f2:write(string.char(137, 80, 78, 71, 13, 10, 26, 10) .. "morepixels"); f2:close()
local note_path = tmp .. "/note.txt"
local nf = assert(io.open(note_path, "wb")); nf:write("note content"); nf:close()

local snapshots2, steps2 = {}, 0
package.loaded["provider"] = {
  new = function(self, _) return setmetatable({}, { __index = self }) end,
  chat = function(_, messages, tools, opts)
    steps2 = steps2 + 1
    snapshots2[steps2] = snapshot_messages(messages)
    if steps2 == 1 then
      return {
        content = "",
        finish_reason = "tool_calls",
        tool_calls = {
          { id = "m1", type = "function",
            ["function"] = { name = "view_image", arguments = '{"path":"pic.png"}' } },
          { id = "m2", type = "function",
            ["function"] = { name = "read", arguments = '{"filePath":"note.txt"}' } },
          { id = "m3", type = "function",
            ["function"] = { name = "view_image", arguments = '{"path":"pic2.png"}' } },
        },
        usage = { prompt_tokens = 10, completion_tokens = 2, total_tokens = 12 },
      }
    end
    return { content = "done", finish_reason = "stop",
      usage = { prompt_tokens = 20, completion_tokens = 1, total_tokens = 21 } }
  end,
}
io.write = function() end
io.flush = function() end
local agent2 = Agent:init({
  model = "m", base_url = "x", max_steps = 3, vision = true,
  sessions_dir = tmp .. "/sessions", context_limit = 100000,
  runtime_context = false,
}, tmp)
local session2 = { id = "mm2", messages = {}, cwd = tmp }
agent2:run(session2, "compare these", { image_part })
io.write, io.flush = real_write, real_flush

ok(steps2 == 2, "batched run completes in two provider steps")
local snap2 = snapshots2[2] or {}
local assistant_idx, m1_idx, m2_idx, m3_idx, injected_idx
for i, m in ipairs(snap2) do
  if m.role == "assistant" and m.tool_calls then assistant_idx = i end
  if m.role == "tool" and m.tool_call_id == "m1" then m1_idx = i end
  if m.role == "tool" and m.tool_call_id == "m2" then m2_idx = i end
  if m.role == "tool" and m.tool_call_id == "m3" then m3_idx = i end
  if m.role == "user" and type(m.content) == "table" then
    for _, part in ipairs(m.content) do
      if part.type == "text" and type(part.text) == "string"
        and part.text:find("[context:attachment]", 1, true) then
        injected_idx = i
      end
    end
  end
end
ok(assistant_idx and m1_idx == assistant_idx + 1
  and m2_idx == assistant_idx + 2 and m3_idx == assistant_idx + 3,
  "all tool results stay contiguous after the assistant message")
ok(injected_idx == assistant_idx + 4 and #snap2 == assistant_idx + 4,
  "one attachment user message follows all tool results")
local injected2 = injected_idx and snap2[injected_idx]
local parts2 = (injected2 and injected2.content) or {}
ok(#parts2 == 4
  and parts2[1].type == "text"
  and parts2[1].text:find("view_image loaded pic.png", 1, true) ~= nil
  and parts2[2].type == "image_url"
  and parts2[3].type == "text"
  and parts2[3].text:find("view_image loaded pic2.png", 1, true) ~= nil
  and parts2[4].type == "image_url",
  "attachment markers and images follow tool call order")

local repaired = Store.repair_tool_history(session2.messages)
local repaired_err, repaired_m1, repaired_m2, repaired_m3
for _, m in ipairs(repaired) do
  if m.role == "tool" then
    if m.tool_call_id == "m1" then repaired_m1 = true end
    if m.tool_call_id == "m2" then repaired_m2 = true end
    if m.tool_call_id == "m3" then repaired_m3 = true end
    if tostring(m.content):find("interrupted before a result was recorded", 1, true) then
      repaired_err = m.tool_call_id
    end
  end
end
ok(not repaired_err and repaired_m1 and repaired_m2 and repaired_m3,
  "repair_tool_history does not synthesize extra tool results")
local loaded = assert(Store.load_session(tmp .. "/sessions", "mm2"))
local loaded_err
for _, m in ipairs(loaded.messages) do
  if m.role == "tool"
    and tostring(m.content):find("interrupted before a result was recorded", 1, true) then
    loaded_err = m.tool_call_id
  end
end
ok(not loaded_err, "saved session reload keeps the tool batch intact")

-- An error view_image result must not inject a user attachment message.
local snapshots3, steps3 = {}, 0
package.loaded["provider"] = {
  new = function(self, _) return setmetatable({}, { __index = self }) end,
  chat = function(_, messages, tools, opts)
    steps3 = steps3 + 1
    snapshots3[steps3] = snapshot_messages(messages)
    if steps3 == 1 then
      return {
        content = "",
        finish_reason = "tool_calls",
        tool_calls = { {
          id = "e1", type = "function",
          ["function"] = { name = "view_image", arguments = '{"path":"nope.png"}' },
        } },
        usage = { prompt_tokens = 10, completion_tokens = 2, total_tokens = 12 },
      }
    end
    return { content = "done", finish_reason = "stop",
      usage = { prompt_tokens = 20, completion_tokens = 1, total_tokens = 21 } }
  end,
}
io.write = function() end
io.flush = function() end
local agent3 = Agent:init({
  model = "m", base_url = "x", max_steps = 3, vision = true,
  sessions_dir = tmp .. "/sessions", context_limit = 100000,
  runtime_context = false,
}, tmp)
local session3 = { id = "mm3", messages = {}, cwd = tmp }
agent3:run(session3, "look", nil)
io.write, io.flush = real_write, real_flush

local tool3, injected3 = nil, false
for _, m in ipairs(snapshots3[2] or {}) do
  if m.role == "tool" and m.tool_call_id == "e1" then tool3 = m end
  if m.role == "user" and type(m.content) == "table" then
    for _, part in ipairs(m.content) do
      if part.type == "text" and type(part.text) == "string"
        and part.text:find("[context:attachment]", 1, true) then
        injected3 = true
      end
    end
  end
end
local ok_tool3, decoded3 = pcall(json.decode, tool3 and tool3.content or "")
ok(tool3 and ok_tool3 and decoded3.status == "error" and not injected3,
  "error view_image result does not inject a user attachment message")

os.execute("rm -rf '" .. tmp .. "'")
if fail == 0 then print("\nALL PASS") else print("\n" .. fail .. " FAILED"); os.exit(1) end
