-- /plan toggles the read-only toolset for the main agent, /goal stores a
-- session goal shown in the augmentations, and /compact asks the agent to call
-- compact now (reusing the model tool, no duplicated summarizer here).

package.path = "./?.lua;./?/init.lua;" .. package.path
local Store = require("store")
local Agent = require("agent")
local Commands = require("commands")

local fail = 0
local function ok(cond, msg)
  if cond then print("  ok  - " .. msg) else print("  FAIL- " .. msg); fail = fail + 1 end
end

local base = os.tmpname(); os.remove(base)
os.execute("mkdir -p '" .. base .. "/sessions'")
local sessions_dir = base .. "/sessions"

local function run(line, session, config, agent)
  config = config or { model = "m1" }
  local buf = {}
  local status = Commands.handle(line, {
    config = config, sessions_dir = sessions_dir, session = session,
    agent = agent, out = function(s) buf[#buf + 1] = s end,
  })
  return status, table.concat(buf, "\n"), config
end

local function has(list, name)
  for _, n in ipairs(list) do if n == name then return true end end
  return false
end

-- /plan toggles config.plan and announces the mode.
do
  local config = { model = "m1" }
  local session = Store.new_session_data(base)
  local status, out = run("/plan", session, config)
  ok(status == "continue" and out:find("Plan mode on", 1, true) ~= nil, "/plan turns plan mode on")
  ok(config.plan == true, "config.plan is true after /plan")
  local _, out2 = run("/plan", session, config)
  ok(out2:find("Plan mode off", 1, true) ~= nil and config.plan == false, "a second /plan toggles it off")
  run("/plan on", session, config)
  ok(config.plan == true, "/plan on forces it on")
  run("/plan off", session, config)
  ok(config.plan == false, "/plan off forces it off")
end

-- Plan mode makes the main agent read-only by toolset.
do
  local names = Agent._tool_names({ plan = true })
  ok(has(names, "read") and has(names, "grep") and has(names, "glob"), "plan keeps the read tools")
  ok(not has(names, "write") and not has(names, "edit") and not has(names, "bash"),
    "plan mode drops write/edit/bash")
  ok(has(names, "compact"), "plan keeps compact: it is context management, not a write")
  ok(has(names, "skill"), "plan keeps skill: loading instructions is not a write")
  local normal = Agent._tool_names({})
  ok(has(normal, "write") and has(normal, "bash"), "without plan the full toolset is intact")
end

-- Plan mode's augmentations drop the nudges that point at tools it removed:
-- the set_title ask and the todo-list block (both tools are gone from the set).
do
  local todos = { todos = { { content = "x", status = "pending" } } }
  local plan_agent = Agent:init(
    { model = "m1", base_url = "x", max_steps = 3, sessions_dir = sessions_dir, plan = true }, base)
  local paug = plan_agent:_augmentations(true, todos)
  ok(paug:find("set_title", 1, true) == nil, "plan mode omits the title nudge")
  ok(paug:find("Current todo list", 1, true) == nil, "plan mode omits the todo list block")
  local normal_agent = Agent:init(
    { model = "m1", base_url = "x", max_steps = 3, sessions_dir = sessions_dir, plan = false }, base)
  local naug = normal_agent:_augmentations(true, todos)
  ok(naug:find("set_title", 1, true) ~= nil, "without plan the title nudge is present")
  ok(naug:find("Current todo list", 1, true) ~= nil, "without plan the todo list block is present")
end

-- /goal stores, shows and clears session.goal; it persists with the session.
do
  local session = Store.new_session_data(base)
  session.messages = { { role = "user", content = "hi" } }
  local config = { model = "m1" }
  local status, out = run("/goal ship the fix", session, config)
  ok(status == "continue" and out:find("Goal set: ship the fix", 1, true) ~= nil, "/goal sets the goal")
  ok(session.goal == "ship the fix", "the goal lands on the session")
  local loaded = Store.load_session(sessions_dir, session.id)
  ok(loaded and loaded.goal == "ship the fix", "a content-bearing session is saved with its goal")
  local _, show = run("/goal", session, config)
  ok(show:find("Goal: ship the fix", 1, true) ~= nil, "/goal alone shows it")
  local _, cleared = run("/goal clear", session, config)
  ok(cleared:find("Goal cleared", 1, true) ~= nil and session.goal == nil, "/goal clear removes it")
  local _, none = run("/goal", session, config)
  ok(none:find("No goal set", 1, true) ~= nil, "/goal reports an empty goal")
end

-- The goal travels with the session: /resume copies the stored one and /new
-- drops it (the same leak class the todos fix closed).
do
  local saved = Store.new_session_data(base)
  saved.messages = { { role = "user", content = "hi" } }
  saved.goal = "ship the fix"
  Store.save_session(sessions_dir, saved.id, saved)
  local live = Store.new_session_data(base)
  run("/resume " .. saved.id, live)
  ok(live.goal == "ship the fix", "/resume copies the stored goal")
  run("/new", live)
  ok(live.goal == nil, "/new clears the goal")
end

-- The goal is shown to the model in the augmentations.
do
  local agent = Agent:init({ model = "m1", base_url = "x", max_steps = 3, sessions_dir = sessions_dir }, base)
  local aug = agent:_augmentations(false, { goal = "ship the fix" })
  ok(aug:find("Current goal", 1, true) ~= nil and aug:find("ship the fix", 1, true) ~= nil,
    "the augmentations name the current goal")
end

-- /compact runs the agent with a prompt that asks for the compact tool.
do
  local session = Store.new_session_data(base)
  session.messages = { { role = "user", content = "hi" } }
  local config = { model = "m1" }
  local seen = {}
  local agent = { run = function(_, s, prompt) seen.session = s; seen.prompt = prompt end }
  local status = run("/compact", session, config, agent)
  ok(status == "continue", "/compact continues the REPL")
  ok(seen.session == session, "/compact runs the agent on the live session")
  ok(seen.prompt and seen.prompt:lower():find("compact", 1, true) ~= nil,
    "the prompt asks the model to call compact")
  ok(Store.load_session(sessions_dir, session.id) ~= nil, "/compact saves the session afterwards")

  local eph = { model = "m1", ephemeral = true }
  local session2 = Store.new_session_data(base)
  session2.messages = { { role = "user", content = "hi" } }
  run("/compact", session2, eph, { run = function() end })
  ok(Store.load_session(sessions_dir, session2.id) == nil, "an ephemeral /compact saves nothing")
end

-- /help lists the new commands.
do
  local _, out = run("/help", Store.new_session_data(base))
  for _, cmd in ipairs({ "/todos", "/plan", "/goal", "/compact" }) do
    ok(out:find(cmd, 1, true) ~= nil, "/help mentions " .. cmd)
  end
end

os.execute("rm -rf '" .. base .. "'")
if fail == 0 then print("\nALL PASS") else print("\n" .. fail .. " FAILED"); os.exit(1) end
