-- todo_write replaces the session task list (whole-list, no ids), validates the
-- items, and the run loop applies the result to session.todos. The list is
-- shown back to the model in the per-turn augmentations and re-nudged when it
-- stays open and unchanged. /todos prints it.

package.path = "./?.lua;./?/init.lua;" .. package.path
local json = require("vendor.json")
local T = require("tools")
local Agent = require("agent")
local Commands = require("commands")

local fail = 0
local function ok(cond, msg)
  if cond then print("  ok  - " .. msg) else print("  FAIL- " .. msg); fail = fail + 1 end
end

local base = os.tmpname(); os.remove(base)
os.execute("mkdir -p '" .. base .. "'")

-- 1. The schema and permissions exist.
do
  local defs = T.get_definitions({ "todo_write" })
  ok(#defs == 1, "todo_write has a definition")
  ok(T.get_permission("todo_write") == "allow", "todo_write defaults to allow")
  local props = defs[1]["function"].parameters.properties
  ok(props.todos ~= nil and props.todos.type == "array", "the schema takes a todos array")
end

-- 2. A valid whole-list call returns the new list and a summary.
do
  local r = T.execute(base, "todo_write", { todos = {
    { content = "read the code", status = "completed" },
    { content = "write the fix", status = "in_progress" },
    { content = "run the tests", status = "pending" },
  } })
  ok(r.status == "todos", "a valid call returns status=todos")
  ok(r.output:find("Updated todo list: 1 pending, 1 in progress, 1 completed.", 1, true) ~= nil,
    "the summary counts the states")
  ok(r.output:find("- [in_progress] write the fix", 1, true) ~= nil, "the list is echoed back")
  ok(#r.todos == 3 and r.todos[2].content == "write the fix", "the normalized list rides on the result")
end

-- 3. Validation errors.
do
  local r = T.execute(base, "todo_write", { todos = {
    { content = "a", status = "in_progress" }, { content = "b", status = "in_progress" },
  } })
  ok(r.status == "error" and r.error:find("at most one task may be in_progress (got 2)", 1, true) ~= nil,
    "two in_progress items are rejected")

  r = T.execute(base, "todo_write", { todos = { { content = "", status = "pending" } } })
  ok(r.status == "error" and r.error:find("todos[0].content must be a non-empty string", 1, true) ~= nil,
    "an empty content is rejected")

  r = T.execute(base, "todo_write", { todos = {
    { content = "same", status = "pending" }, { content = "same", status = "completed" } } })
  ok(r.status == "error" and r.error:find('duplicates "same"', 1, true) ~= nil, "duplicates are rejected")

  r = T.execute(base, "todo_write", { todos = { { content = "x", status = "done" } } })
  ok(r.status == "error" and r.error:find("status must be pending, in_progress or completed", 1, true) ~= nil,
    "an unknown status is rejected")

  r = T.execute(base, "todo_write", {})
  ok(r.status == "error" and r.error:find("todos must be an array", 1, true) ~= nil, "a missing list is rejected")
end

-- 4. An empty list clears the task list.
do
  local r = T.execute(base, "todo_write", { todos = {} })
  ok(r.status == "todos" and #r.todos == 0, "an empty list is valid")
  ok(r.output:find("0 pending, 0 in progress, 0 completed", 1, true) ~= nil, "and reports zeroes")
end

-- 5. Toolset: available normally, excluded from ephemeral runs.
do
  local function has(list, name)
    for _, n in ipairs(list) do if n == name then return true end end
    return false
  end
  ok(has(Agent._tool_names({}), "todo_write"), "todo_write is in the normal toolset")
  ok(not has(Agent._tool_names({ ephemeral = true }), "todo_write"),
    "todo_write is excluded from ephemeral runs")
end

-- 6. Augmentations show the list when the session has one.
do
  local agent = Agent:init({ model = "test", base_url = "x", max_steps = 3, sessions_dir = base .. "/s" }, base)
  local session = { id = "t", cwd = base, messages = {},
    todos = { { content = "step one", status = "pending" },
              { content = "step two", status = "in_progress" } } }
  local aug = agent:_augmentations(false, session)
  ok(aug:find("Current todo list", 1, true) ~= nil, "the augmentations name the list")
  ok(aug:find("[pending] step one", 1, true) ~= nil and aug:find("[in_progress] step two", 1, true) ~= nil,
    "each item is listed with its state")
end

-- 7. The run loop applies the result and nudges when the list stays open.
do
  Agent.TODO_NUDGE_STEPS = 1
  local step, saw_nudge = 0, false
  package.loaded["provider"] = {
    new = function(self, _) return setmetatable({}, { __index = self }) end,
    chat = function(_, messages)
      step = step + 1
      if step == 1 then
        return { content = "", finish_reason = "tool_calls", usage = { total_tokens = 1 },
          tool_calls = { { id = "c1", type = "function",
            ["function"] = { name = "todo_write", arguments = json.encode({ todos = {
              { content = "do it", status = "in_progress" } } }) } } } }
      end
      for _, m in ipairs(messages) do
        if m.role == "user" and type(m.content) == "string"
          and m.content:find("An open task list", 1, true) then saw_nudge = true end
      end
      return { content = "ok", finish_reason = "stop", usage = { total_tokens = 1 } }
    end,
  }
  local config = { model = "test", base_url = "x", max_steps = 3, sessions_dir = base .. "/s" }
  local agent = Agent:init(config, base)
  local session = { id = "t", cwd = base, messages = {} }
  local rw, rf = io.write, io.flush
  io.write = function() end; io.flush = function() end
  agent:run(session, "go")
  io.write, io.flush = rw, rf
  ok(type(session.todos) == "table" and #session.todos == 1 and session.todos[1].content == "do it",
    "the tool result lands on session.todos")
  ok(saw_nudge, "an unchanged open list triggers the nudge on the next step")
  local nudge
  for _, m in ipairs(session.messages) do
    if m.role == "user" and type(m.content) == "string"
      and m.content:find("An open task list", 1, true) then nudge = m.content end
  end
  ok(nudge and nudge:find("[in_progress]", 1, true) ~= nil, "the nudge carries the current list")
  Agent.TODO_NUDGE_STEPS = 16
end

-- 8. /todos prints the list.
do
  local session = { id = "t", cwd = base, messages = {}, model = "m",
    todos = { { content = "one", status = "pending" }, { content = "two", status = "completed" } } }
  local buf = {}
  local status = Commands.handle("/todos", { config = { model = "m" }, sessions_dir = base .. "/s",
    session = session, out = function(s) buf[#buf + 1] = s end })
  local out = table.concat(buf, "\n")
  ok(status == "continue", "/todos continues the REPL")
  ok(out:find("[pending] one", 1, true) ~= nil and out:find("[completed] two", 1, true) ~= nil,
    "/todos lists each item")
  buf = {}
  Commands.handle("/todos", { config = { model = "m" }, sessions_dir = base .. "/s",
    session = { id = "t", cwd = base, messages = {} }, out = function(s) buf[#buf + 1] = s end })
  ok(table.concat(buf, "\n"):find("No todo list", 1, true) ~= nil, "/todos reports an empty list")
end

-- 9. /resume carries the saved todo list and /new clears it.
do
  local Store = require("store")
  local sdir = base .. "/sess"
  local with_id, plain_id = "todo_sess", "plain_sess"
  Store.save_session(sdir, with_id, { id = with_id, cwd = base, messages = {},
    todos = { { content = "old task", status = "pending" } } })
  Store.save_session(sdir, plain_id, { id = plain_id, cwd = base, messages = {} })

  local session = { id = "live", cwd = base, messages = {}, model = "m",
    todos = { { content = "leaked task", status = "pending" } } }
  local buf = {}
  local ctx = { config = { model = "m" }, sessions_dir = sdir, session = session,
    out = function(s) buf[#buf + 1] = s end }
  Commands.handle("/resume " .. plain_id, ctx)
  ok(session.todos == nil or #session.todos == 0,
    "resuming a session without todos does not keep the old list")
  session.todos = { { content = "leaked task", status = "pending" } }
  Commands.handle("/resume " .. with_id, ctx)
  ok(type(session.todos) == "table" and #session.todos == 1
    and session.todos[1].content == "old task", "resume copies the saved todo list")
  buf = {}
  Commands.handle("/todos", ctx)
  ok(table.concat(buf, "\n"):find("[pending] old task", 1, true) ~= nil,
    "/todos shows the resumed list")

  buf = {}
  Commands.handle("/new", ctx)
  ok(session.todos == nil or #session.todos == 0, "/new clears the todo list")
  buf = {}
  Commands.handle("/todos", ctx)
  ok(table.concat(buf, "\n"):find("No todo list", 1, true) ~= nil,
    "/todos reports no list after /new")
end

-- 10. One guarded renderer for every surface: a corrupt item (missing status or
--     content) must not crash the augmentations, the nudge or /todos, and the
--     content is printed raw rather than JSON-quoted.
do
  local agent = Agent:init({ model = "test", base_url = "x", max_steps = 3, sessions_dir = base .. "/s" }, base)
  local session = { id = "t", cwd = base, messages = {},
    todos = { { content = "kept" }, { status = "pending" } } }
  local aug = agent:_augmentations(false, session)
  ok(aug:find("[pending] kept", 1, true) ~= nil, "an item with no status renders as pending")
  ok(aug:sub(-10) == "[pending] ", "an item with no content renders as an empty string")

  local buf = {}
  local status = Commands.handle("/todos", { config = { model = "m" }, sessions_dir = base .. "/s",
    session = session, out = function(s) buf[#buf + 1] = s end })
  local printed = table.concat(buf, "\n")
  ok(status == "continue", "/todos survives a corrupt item")
  ok(printed:find("[pending] kept", 1, true) ~= nil, "/todos prints the guarded lines")

  -- The nudge and the augmentation list render identically: raw content, no
  -- JSON quoting around a value that contains a double quote.
  local quoted = { id = "t", cwd = base, messages = {},
    todos = { { content = 'say "hi"', status = "in_progress" } } }
  local aug2 = agent:_augmentations(false, quoted)
  ok(aug2:find('[in_progress] say "hi"', 1, true) ~= nil,
    "the augmentation list prints content unquoted")
  ok(aug2:find('\\"', 1, true) == nil, "the augmentation list never JSON-escapes content")

  Agent.TODO_NUDGE_STEPS = 1
  local step = 0
  package.loaded["provider"] = {
    new = function(self, _) return setmetatable({}, { __index = self }) end,
    chat = function(_, messages)
      step = step + 1
      if step == 1 then
        return { content = "", finish_reason = "tool_calls", usage = { total_tokens = 1 },
          tool_calls = { { id = "c1", type = "function",
            ["function"] = { name = "todo_write", arguments = json.encode({ todos = {
              { content = 'say "hi"', status = "in_progress" } } }) } } } }
      end
      return { content = "ok", finish_reason = "stop", usage = { total_tokens = 1 } }
    end,
  }
  local nudge_agent = Agent:init({ model = "test", base_url = "x", max_steps = 3,
    sessions_dir = base .. "/s" }, base)
  local ns = { id = "t", cwd = base, messages = {} }
  local rw, rf = io.write, io.flush
  io.write = function() end; io.flush = function() end
  nudge_agent:run(ns, "go")
  io.write, io.flush = rw, rf
  local nudge
  for _, m in ipairs(ns.messages) do
    if m.role == "user" and type(m.content) == "string"
      and m.content:find("An open task list", 1, true) then nudge = m.content end
  end
  ok(nudge ~= nil and nudge:find('[in_progress] say "hi"', 1, true) ~= nil,
    "the nudge prints content unquoted, like the augmentation list")
  ok(nudge ~= nil and nudge:find('\\"', 1, true) == nil, "the nudge no longer JSON-quotes content")
  Agent.TODO_NUDGE_STEPS = 16

  -- An ephemeral run has no todo_write, so it must not advertise a list either.
  -- (Agent:init mutates the shared Agent table, so this goes last.)
  local eph = Agent:init({ model = "test", base_url = "x", max_steps = 3,
    sessions_dir = base .. "/s", ephemeral = true }, base)
  ok(eph:_augmentations(false, session):find("Current todo list", 1, true) == nil,
    "an ephemeral run never advertises the todo list")
end

os.execute("rm -rf '" .. base .. "'")
if fail == 0 then print("\nALL PASS") else print("\n" .. fail .. " FAILED"); os.exit(1) end
