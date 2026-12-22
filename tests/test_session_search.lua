-- Prior sessions are searchable: Store.search_sessions returns the first
-- matching message (or title) per saved session, newest first; the
-- session_search tool exposes it to the model and /search to the user.

package.path = "./?.lua;./?/init.lua;" .. package.path
local Store = require("store")
local T = require("tools")
local Agent = require("agent")
local Commands = require("commands")

local fail = 0
local function ok(cond, msg)
  if cond then print("  ok  - " .. msg) else print("  FAIL- " .. msg); fail = fail + 1 end
end

local base = os.tmpname(); os.remove(base)
os.execute("mkdir -p '" .. base .. "/sessions'")
local sessions_dir = base .. "/sessions"

local function has(list, name)
  for _, n in ipairs(list) do if n == name then return true end end
  return false
end

-- Fixtures: content-bearing sessions.
Store.save_session(sessions_dir, "s3", {
  id = "s3", cwd = "/z", created = "2026-12-03 10:00:00", title = "Quotes",
  messages = {
    { role = "user", content = 'he said "hola" loudly' },
    { role = "assistant", content = "la ruta es C:\\Users\\x en windows" },
  },
})
Store.save_session(sessions_dir, "s1", {
  id = "s1", cwd = "/x", created = "2026-12-01 10:00:00", title = "Firewall setup",
  messages = {
    { role = "user", content = "como configuro las rutas de firewall en el router" },
    { role = "assistant", content = "usa iptables con la cadena FORWARD" },
  },
})
Store.save_session(sessions_dir, "s2", {
  id = "s2", cwd = "/y", created = "2026-12-02 10:00:00",
  messages = {
    { role = "user", content = "receta de sopa de verduras" },
    { role = "assistant", content = "hierve las verduras" },
  },
})

-- 1. Store.search_sessions.
do
  local hits = Store.search_sessions(sessions_dir, "firewall")
  ok(#hits == 1, "one session matches firewall (got " .. #hits .. ")")
  ok(hits[1].id == "s1", "the match names the session")
  ok(hits[1].title == "Firewall setup", "the match carries the title")
  ok(hits[1].role == "user", "the match names the message role")
  ok(hits[1].snippet:find("firewall", 1, true) ~= nil, "the snippet contains the match")
  ok(Store.search_sessions(sessions_dir, "FIREWALL")[1] ~= nil, "the search is case-insensitive")
  ok(Store.search_sessions(sessions_dir, "iptables")[1].role == "assistant",
    "assistant messages are searched too")
  local soup = Store.search_sessions(sessions_dir, "sopa")
  ok(#soup == 1 and soup[1].id == "s2", "the other session matches its own text")
  ok(#Store.search_sessions(sessions_dir, "zzz") == 0, "no match returns nothing")
  ok(#Store.search_sessions(sessions_dir, "") == 0, "an empty query returns nothing")
  ok(#Store.search_sessions(sessions_dir, "a", 1) <= 1, "limit caps the results")
  -- JSON-escaped characters in the query (quotes, backslashes) still match:
  -- the raw-bytes prefilter must look for the escaped form too.
  local quoted = Store.search_sessions(sessions_dir, 'said "hola"')
  ok(#quoted == 1 and quoted[1].id == "s3", "a quoted query matches")
  ok(quoted[1].snippet:find('said "hola"', 1, true) ~= nil,
    "the quoted snippet contains the match")
  local winpath = Store.search_sessions(sessions_dir, "C:\\Users\\x")
  ok(#winpath == 1 and winpath[1].id == "s3", "a backslash query matches")
end

-- 2. Toolset and the session_search tool.
do
  ok(has(Agent._tool_names({}), "session_search"), "session_search is in the normal toolset")
  ok(has(Agent._tool_names({ subagent = true, plan = true }), "session_search"),
    "a plan subagent can search prior sessions")
  ok(T.get_permission("session_search") == "allow", "session_search defaults to allow")
end

do
  T.set_sessions_dir(sessions_dir)
  local r = T.execute(base, "session_search", { query = "firewall" })
  ok(r.status == "ok", "session_search succeeds")
  ok(r.output:find("s1", 1, true) ~= nil and r.output:find("Firewall setup", 1, true) ~= nil,
    "the tool output names the session and its title")
  ok(r.output:find("rutas de firewall", 1, true) ~= nil,
    "the matching snippet is shown")
  local miss = T.execute(base, "session_search", { query = "zzz" })
  ok(miss.status == "ok" and miss.output == "(no matching sessions)", "no match is reported")
  local bad = T.execute(base, "session_search", {})
  ok(bad.status == "error", "a missing query is an error")
end

-- 3. Agent:init propagates config.sessions_dir to the tools.
do
  local agent = Agent:init({ model = "m", base_url = "x", max_steps = 2,
    sessions_dir = sessions_dir }, base)
  local r = T.execute(base, "session_search", { query = "sopa" })
  ok(r.status == "ok" and r.output:find("s2", 1, true) ~= nil,
    "the tool uses the sessions dir from the config")
end

-- 4. /search prints matching sessions.
do
  local buf = {}
  local status = Commands.handle("/search firewall", {
    config = { model = "m" }, sessions_dir = sessions_dir,
    session = Store.new_session_data(base),
    out = function(s) buf[#buf + 1] = s end,
  })
  local out = table.concat(buf, "\n")
  ok(status == "continue", "/search continues the REPL")
  ok(out:find("s1", 1, true) ~= nil and out:find("Firewall setup", 1, true) ~= nil,
    "/search prints the matching session")
  buf = {}
  Commands.handle("/search zzz", {
    config = { model = "m" }, sessions_dir = sessions_dir,
    session = Store.new_session_data(base), out = function(s) buf[#buf + 1] = s end,
  })
  ok(table.concat(buf, "\n"):find("No sessions match", 1, true) ~= nil, "/search reports no match")
  buf = {}
  Commands.handle("/help", {
    config = { model = "m" }, sessions_dir = sessions_dir,
    session = Store.new_session_data(base), out = function(s) buf[#buf + 1] = s end,
  })
  ok(table.concat(buf, "\n"):find("/search", 1, true) ~= nil, "/help mentions /search")
end

os.execute("rm -rf '" .. base .. "'")
if fail == 0 then print("\nALL PASS") else print("\n" .. fail .. " FAILED"); os.exit(1) end
