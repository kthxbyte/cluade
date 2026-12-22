-- The REPL "/" commands live in commands.lua so they can be tested without a
-- terminal. This covers the seven commands extracted from cluade.lua, with their
-- exact output and state effects.

package.path = "./?.lua;./?/init.lua;" .. package.path
local Store = require("store")
local Commands = require("commands")

local fail = 0
local function ok(cond, msg)
  if cond then print("  ok  - " .. msg) else print("  FAIL- " .. msg); fail = fail + 1 end
end

local base = os.tmpname(); os.remove(base)
os.execute("mkdir -p '" .. base .. "/sessions'")
local sessions_dir = base .. "/sessions"

local function run(line, session, config)
  config = config or { model = "m1" }
  local buf = {}
  local status = Commands.handle(line, {
    config = config, sessions_dir = sessions_dir, session = session,
    out = function(s) buf[#buf + 1] = s end,
  })
  return status, table.concat(buf, "\n"), config
end

local session = Store.new_session_data(base)
session.messages = { { role = "user", content = "hello" } }
session.model = "m1"

-- Unknown line / non-command lines fall through to the agent.
do
  local status = run("plain text", session)
  ok(status == nil, "a non-command line returns nil")
end

-- /help
do
  local status, out = run("/help", session)
  ok(status == "continue", "/help continues the REPL")
  ok(out:find("/resume", 1, true) ~= nil and out:find("/model", 1, true) ~= nil,
    "/help lists the commands")
end

-- /exit
do
  local status = run("/exit", session)
  ok(status == "exit", "/exit ends the REPL")
end

-- /sessions and /resume
do
  Store.save_session(sessions_dir, session.id, session)
  local _, out = run("/sessions", session)
  ok(out:find(session.id, 1, true) ~= nil, "/sessions lists the saved session")
  local other = Store.new_session_data(base)
  other.messages = { { role = "user", content = "other session" } }
  other.title = "Other"
  Store.save_session(sessions_dir, other.id, other)
  local resumed = Store.new_session_data(base)
  local status, rout = run("/resume " .. other.id, resumed)
  ok(status == "continue" and rout:find("Resumed session", 1, true) ~= nil,
    "/resume loads the session")
  ok(#resumed.messages == 1 and resumed.messages[1].content == "other session",
    "/resume copies the messages into the live session")
  local _, missout = run("/resume nope", resumed)
  ok(missout:find("not found", 1, true) ~= nil, "/resume of a missing id reports it")
end

-- /new
do
  local s = Store.new_session_data(base)
  s.messages = { { role = "user", content = "x" } }
  local status, out = run("/new", s)
  ok(status == "continue" and out:find("New session", 1, true) ~= nil, "/new starts a session")
  ok(#s.messages == 0, "/new clears the messages in memory")
end

-- /name
do
  local s = Store.new_session_data(base)
  s.messages = { { role = "user", content = "x" } }
  Store.save_session(sessions_dir, s.id, s)
  local status, out = run("/name My title", s)
  ok(status == "continue" and out:find("Session titled: My title", 1, true) ~= nil, "/name sets the title")
  ok(s.title == "My title", "the title lands on the session")
  local loaded = Store.load_session(sessions_dir, s.id)
  ok(loaded.title == "My title", "a content-bearing session is saved with its title")
end

-- /model
do
  local s = Store.new_session_data(base)
  s.messages = { { role = "user", content = "x" } }
  local config = { model = "m1" }
  local status, out = run("/model m2", s, config)
  ok(status == "continue" and out:find("Model set to: m2", 1, true) ~= nil, "/model sets the model")
  ok(config.model == "m2" and s.model == "m2", "the model is set on config and session")
  ok(s.messages[#s.messages].content:find("model changed", 1, true) ~= nil,
    "/model appends the model-switch notice to a session with history")
end

os.execute("rm -rf '" .. base .. "'")
if fail == 0 then print("\nALL PASS") else print("\n" .. fail .. " FAILED"); os.exit(1) end
