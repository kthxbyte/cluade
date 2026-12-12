#!/usr/bin/env lua

-- cluade -- a minimal coding agent for OpenWRT / constrained Linux

-- The full path cluade was invoked as. For a symlink (e.g. /usr/local/bin/cluade)
-- this is the LINK's path, not the real file -- so resolve it before deriving the
-- module dir, otherwise `require` looks in the symlink's directory and fails.
local src = debug.getinfo(1, "S").source:match("^@(.*)$") or "cluade.lua"
local script_dir
do
  local sh_quote = "'" .. src:gsub("'", "'\\''") .. "'"
  local f = io.popen("readlink -f " .. sh_quote .. " 2>/dev/null")
  local real = f and f:read("*l")
  if f then f:close() end
  if real and #real > 0 then
    script_dir = real:match("^(.*)/[^/]*$") or "."     -- dir of the resolved file
  else
    script_dir = src:match("^(.*)/[^/]*$") or "."       -- fallback: as-invoked dir
  end
end
if script_dir:sub(1, 1) ~= "/" then
  local f = io.popen("pwd")
  script_dir = f:read("*l") .. "/" .. script_dir
  f:close()
end

package.path = script_dir .. "/?.lua;" .. script_dir .. "/?/init.lua;" .. package.path

-- How to re-invoke cluade itself (interpreter + entry script), used to spawn
-- subagents as child processes. arg[-1] is the interpreter that launched us.
local self_cmd
do
  local interp = (arg and arg[-1]) or "lua5.1"
  local q = function(s) return "'" .. s:gsub("'", "'\\''") .. "'" end
  self_cmd = q(interp) .. " " .. q(script_dir .. "/cluade.lua")
end

local json = require("vendor.json")
local Store = require("store")
local Agent = require("agent")
local hostprobe = require("hostprobe")
local c = require("colors")
local lineedit = require("lineedit")

local function handle_command(line, config, sessions_dir, session)
  if line == "/help" then
    print(c.dim("Commands: /help /exit /sessions /resume <id> /new /name <title> /model <name>"))
    return "continue"
  elseif line == "/exit" then
    print(c.cyan("Exiting..."))
    return "exit"
  elseif line == "/sessions" then
    local sessions = Store.list_sessions(sessions_dir)
    if #sessions == 0 then
      print(c.dim("No sessions found."))
    else
      for _, s in ipairs(sessions) do
        print(string.format("%s  %s  %d msgs  %s", s.id, s.title or "(untitled)", s.messages, s.cwd))
      end
    end
    return "continue"
  elseif line:match("^/resume%s+(.+)$") then
    local id = line:match("^/resume%s+(.+)$")
    local ok, loaded = pcall(function() return Store.load_session(sessions_dir, id) end)
    if not ok or not loaded then
      print(c.red("Session '" .. id .. "' not found."))
    else
      session.id = loaded.id
      session.messages = loaded.messages or {}
      session.cwd = loaded.cwd or session.cwd
      session.title = loaded.title
      session.model = loaded.model
      Store.resolve_model(session, config, nil)
      print(c.cyan("Resumed session " .. id))
    end
    return "continue"
  elseif line == "/new" then
    -- Reset in memory only; persists when first used (lazy).
    local new_s = Store.new_session_data(session.cwd or ".")
    session.id = new_s.id
    session.messages = {}
    session.cwd = new_s.cwd
    session.title = nil
    session.model = config.model
    print(c.cyan("New session: " .. new_s.id))
    return "continue"
  elseif line:match("^/name%s+(.+)$") then
    local t = line:match("^/name%s+(.+)$")
    session.title = t
    if #(session.messages or {}) > 0 and not config.ephemeral then
      Store.save_session(sessions_dir, session.id, session)
    end
    print(c.cyan("Session titled: " .. t))
    return "continue"
  elseif line:match("^/model%s+(.+)$") then
    local model = line:match("^/model%s+(.+)$")
    local changed = Store.apply_model(session, config, model)
    if changed and #(session.messages or {}) > 0 and not config.ephemeral then
      Store.save_session(sessions_dir, session.id, session)
    end
    print(c.cyan("Model set to: " .. model))
    return "continue"
  end
  return nil
end

local function print_help()
  print([[
cluade — minimal coding agent for constrained Linux environments

Usage: cluade [options] [prompt]

Options:
  -m, --model MODEL       LLM model name (default: deepseek-v4-pro)
  --base-url URL           API base URL (default: https://api.deepseek.com/v1)
  --api-key KEY            API key (or set OPENAI_API_KEY env var)
  -c, --continue           Resume the most recent session
  -r, --resume ID          Resume a specific session by ID
  --list-sessions          List saved sessions
  -y, --yes                Auto-approve all permission prompts
  --init                   Initialize a config file
  --show-tools-json        Debug: print raw response body + decoded tool_calls + compact view
  --subagent               Unattended child mode: only the final answer to stdout,
                           no session traces, catastrophic commands hard-denied
  --plan                   With --subagent: read-only toolset (no write/edit/bash)
  --quiet                  Only the final answer to stdout; progress to stderr
  --no-session             Do not persist a session
  -h, --help               Show this help

Examples:
  cluade "write a hello world script"
  cluade -c
  cluade --base-url http://localhost:11434/v1 -m llama3 "explain this code"
  cluade --init
]])
end

local function parse_args(argv)
  local args = { cwd = os.getenv("PWD") or "." }
  local i = 1
  while i <= #argv do
    local a = argv[i]
    if a == "-h" or a == "--help" then
      print_help()
      os.exit(0)
    elseif a == "-m" or a == "--model" then
      i = i + 1; args.model = argv[i]
    elseif a == "--base-url" then
      i = i + 1; args.base_url = argv[i]
    elseif a == "--api-key" then
      i = i + 1; args.api_key = argv[i]
    elseif a == "-c" or a == "--continue" then
      args.continue_session = true
    elseif a == "-r" or a == "--resume" then
      i = i + 1; args.resume = argv[i]
    elseif a == "--list-sessions" then
      args.list_sessions = true
    elseif a == "-y" or a == "--yes" then
      args.yes = true
    elseif a == "--init" then
      args.init = true
    elseif a == "--show-tools-json" then
      args.show_tools_json = true
    elseif a == "--subagent" then
      args.subagent = true
    elseif a == "--plan" then
      args.plan = true
    elseif a == "--quiet" then
      args.quiet = true
    elseif a == "--no-session" then
      args.no_session = true
    elseif a:sub(1, 1) ~= "-" then
      args.prompt = (args.prompt and args.prompt .. " " or "") .. a
    end
    i = i + 1
  end
  return args
end

local function deep_copy(t)
  if type(t) ~= "table" then return t end
  local copy = {}
  for k, v in pairs(t) do copy[k] = deep_copy(v) end
  return copy
end

-- === main ===

local args = parse_args(arg)

local home = os.getenv("HOME") or os.getenv("USERPROFILE") or "/tmp"
local config = Store.load_config(args.cwd)

if args.model then config.model = args.model end
if args.base_url then config.base_url = args.base_url end
if args.api_key then config.api_key = args.api_key end
if args.show_tools_json then config.show_tools_json = true end

-- --subagent is the preset for an unattended child agent: quiet output (final
-- answer to stdout, progress to stderr), no session traces, dangercheck-as-deny.
-- --quiet / --no-session are also usable on their own; --plan makes a subagent
-- read-only.
if args.subagent then config.subagent = true; config.quiet = true; config.ephemeral = true end
if args.plan then config.plan = true end
if args.quiet then config.quiet = true end
if args.no_session then config.ephemeral = true end

require("tools").set_self_cmd(self_cmd)

if args.init then
  config.permissions = config.permissions or { bash = "allow", write = "allow" }
  local pr = hostprobe.probe()
  config.system_prompt = hostprobe.build_prompt(pr)
  config.host = hostprobe.fingerprint(pr)
  Store.save_config(home, config)
  print("written " .. home .. "/.cluade/config.json")
  os.exit(0)
end

local sessions_dir = home .. "/.cluade/sessions"
config.sessions_dir = sessions_dir

if args.list_sessions then
  local sessions = Store.list_sessions(sessions_dir)
  if #sessions == 0 then
    print("No sessions found.")
  else
    for _, s in ipairs(sessions) do
      print(string.format("%s  %s  %d msgs  %s", s.id, s.title or "(untitled)", s.messages, s.cwd))
    end
  end
  os.exit(0)
end

local session
if args.continue_session then
  local last_id = Store.get_last_session_id(home)
  if not last_id then
    print("No previous session to continue.")
    os.exit(1)
  end
  local ok, err = pcall(function() session = Store.load_session(sessions_dir, last_id) end)
  if not ok then
    print("Failed to load session " .. last_id .. ": " .. tostring(err))
    os.exit(1)
  end
  print("continuing session " .. last_id)
elseif args.resume then
  local id = args.resume:gsub("%.json$", "")
  local ok, err = pcall(function() session = Store.load_session(sessions_dir, id) end)
  if not ok or not session then
    print("Failed to load session " .. id .. ": " .. tostring(err or session))
    os.exit(1)
  end
  print("resumed session " .. args.resume)
else
  -- Lazy persistence: build the session in memory now; the file (and the
  -- last_session pointer) are written only once it has a first user message.
  -- agent:run saves it at the end of the first run that produced messages.
  session = Store.new_session_data(args.cwd)
end

-- Resolve the model: a session's recorded choice wins over the config default on
-- resume; an explicit --model overrides it and logs the switch in history.
Store.resolve_model(session, config, args.model)

-- Point "last session" only at a persisted (content-bearing) session: a resumed
-- or continued session already has messages; a brand-new one gets the pointer
-- after its first run (below). Ephemeral runs never update it.
if not config.ephemeral and #(session.messages or {}) > 0 then
  Store.set_last_session_id(home, session.id)
end

-- Calibrate the system prompt to this host before the agent starts. First run
-- (no stored prompt/host) generates and persists it; a later boot on a different
-- host offers to regenerate (prompt-to-regenerate). In non-interactive or
-- --subagent/--quiet runs there is no human to ask and nothing is written on
-- drift -- a one-line notice goes to stderr so stdout stays the clean answer.
do
  local interactive = (os.execute("test -t 0 2>/dev/null") == 0)
    and not config.quiet and not config.subagent
  local ask_fn = interactive and function(q) return Agent.prompt_yes_no(Agent, q) end or nil
  local emit = config.quiet and function(s) io.stderr:write(s .. "\n") end
    or function(s) print(s) end
  local action, msg = hostprobe.resolve(config, hostprobe.probe(), ask_fn)
  -- The fitted prompt is applied in memory for this run regardless. Persisting
  -- it is gated on `interactive`: the spec's anti-goal forbids writing files in
  -- --subagent/--quiet/non-tty runs, so an unattended first run uses the prompt
  -- but leaves no config file behind. (`regenerated` only occurs interactively.)
  if (action == "generated" or action == "regenerated") and interactive then
    Store.save_config(home, config)
    if action == "generated" then
      emit("created " .. home .. "/.cluade/config.json (add your api_key)")
    else
      emit("regenerated system prompt (" .. msg .. ")")
    end
  elseif action == "drift" then
    emit("note: host changed (" .. msg .. "); run --init to regenerate the system prompt")
  end
end

local agent = Agent:init(config, args.cwd)

if args.yes then
  local tools = require("tools")
  tools.set_permissions({ bash = "allow", write = "allow" })
end

if args.prompt then
  agent:run(session, args.prompt)
  if not config.ephemeral then Store.set_last_session_id(home, session.id) end
  -- In quiet mode, stdout must carry only the subagent's answer -- no summary.
  if not config.quiet then
    print(c.dim("-- " .. Agent.format_status({
      model = config.model, context_tokens = session.context_tokens,
      context_limit = config.context_limit, completion_tokens = session.completion_tokens,
      cache_hit = session.cache_hit_tokens, cache_miss = session.cache_miss_tokens,
    })))
  end
else
  print(c.cyan("cluade session " .. session.id .. " -- " .. (config.model or "?")))
  print(c.dim("Type /help for commands, Ctrl+D to exit"))

  local function restore_term()
    os.execute("stty icanon echo 2>/dev/null")
  end

  local interactive = lineedit.init()
  if not interactive then
    print(c.dim("stdin is not a terminal -- line editing disabled"))
  else
    os.execute("stty -icanon -echo 2>/dev/null")
  end

  local ok, err = pcall(function()
    while true do
      local line = lineedit.readline(c.cyan("> "))
      if not line then
        print()
        return
      end
      if #line > 0 then
        lineedit.add_history(line)
        if line:sub(1, 1) == "/" then
          local status = handle_command(line, config, sessions_dir, session)
          if status == "exit" then return end
        else
          local t0 = os.time()
          agent:run(session, line)
          if not config.ephemeral then Store.set_last_session_id(home, session.id) end
          local elapsed = os.time() - t0
          print(c.dim("-- " .. Agent.format_status({
            model = config.model, context_tokens = session.context_tokens,
            context_limit = config.context_limit, completion_tokens = session.completion_tokens,
            cache_hit = session.cache_hit_tokens, cache_miss = session.cache_miss_tokens,
            elapsed = elapsed,
          })))
        end
      end
    end
  end)

  if interactive then
    restore_term()
  end
  if not ok and err then
    print(c.red("Error: " .. tostring(err)))
  end
end
