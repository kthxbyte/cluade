-- REPL slash-commands. Extracted from cluade.lua so the command logic is
-- testable without a terminal: handle() takes the live state in `ctx` and
-- returns "continue", "exit", or nil when the line is not a command.

local Store = require("store")
local c = require("colors")
local Capabilities = require("capabilities")
-- agent.lua never requires commands.lua, so this is not a cycle.
local Agent = require("agent")

local Commands = {}

-- ctx = { config, sessions_dir, session, agent, out }
function Commands.handle(line, ctx)
  local out = ctx.out or print
  local config, sessions_dir, session = ctx.config, ctx.sessions_dir, ctx.session

  if line == "/help" then
    out(c.dim("Commands: /help /exit /sessions /resume <id> /new /name <title> /model <name> /todos /plan /goal /compact /search <query>, or @file <question>"))
    return "continue"
  elseif line == "/exit" then
    out(c.cyan("Exiting..."))
    return "exit"
  elseif line == "/sessions" then
    local sessions = Store.list_sessions(sessions_dir)
    if #sessions == 0 then
      out(c.dim("No sessions found."))
    else
      for _, s in ipairs(sessions) do
        out(string.format("%s  %s  %d msgs  %s", s.id, s.title or "(untitled)", s.messages, s.cwd))
      end
    end
    return "continue"
  elseif line:match("^/resume%s+(.+)$") then
    local id = line:match("^/resume%s+(.+)$")
    local ok, loaded = pcall(function() return Store.load_session(sessions_dir, id) end)
    if not ok or not loaded then
      out(c.red("Session '" .. id .. "' not found."))
    else
      session.id = loaded.id
      session.messages = loaded.messages or {}
      session.cwd = loaded.cwd or session.cwd
      session.title = loaded.title
      session.model = loaded.model
      session.todos = loaded.todos
      session.goal = loaded.goal
      Store.resolve_model(session, config, nil)
      Capabilities.with_known_info(config)
      for _, warning in ipairs(loaded.attachment_warnings or {}) do
        out(c.yellow("[cluade] " .. warning))
      end
      out(c.cyan("Resumed session " .. id))
    end
    return "continue"
  elseif line == "/new" then
    -- Reset in memory only; persists when first used (lazy).
    local new_s = Store.new_session_data(session.cwd or ".")
    session.id = new_s.id
    session.messages = {}
    session.cwd = new_s.cwd
    session.title = nil
    session.todos = nil
    session.goal = nil
    session.model = config.model
    out(c.cyan("New session: " .. new_s.id))
    return "continue"
  elseif line:match("^/name%s+(.+)$") then
    local t = line:match("^/name%s+(.+)$")
    session.title = t
    if #(session.messages or {}) > 0 and not config.ephemeral then
      Store.save_session(sessions_dir, session.id, session)
    end
    out(c.cyan("Session titled: " .. t))
    return "continue"
  elseif line:match("^/model%s+(.+)$") then
    local model = line:match("^/model%s+(.+)$")
    local changed = Store.apply_model(session, config, model)
    if changed and #(session.messages or {}) > 0 and not config.ephemeral then
      Store.save_session(sessions_dir, session.id, session)
    end
    Capabilities.with_known_info(config)
    out(c.cyan("Model set to: " .. model))
    return "continue"
  elseif line == "/todos" then
    if type(session.todos) ~= "table" or #session.todos == 0 then
      out("No todo list.")
    else
      -- The same guarded renderer the agent uses, so a corrupt item in a
      -- hand-edited session file prints a placeholder instead of raising.
      for item in (Agent._todo_lines(session.todos) .. "\n"):gmatch("([^\n]*)\n") do
        out(item)
      end
    end
    return "continue"
  elseif line == "/plan" or line == "/plan on" or line == "/plan off" then
    local on
    if line == "/plan on" then on = true
    elseif line == "/plan off" then on = false
    else on = not config.plan end
    config.plan = on
    if on then
      out("Plan mode on: read-only toolset (write, edit and bash are unavailable).")
    else
      out("Plan mode off: full toolset restored.")
    end
    return "continue"
  elseif line == "/goal" or line:match("^/goal%s+") then
    local arg = (line:match("^/goal%s+(.*)$") or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if arg == "" then
      out(session.goal and ("Goal: " .. session.goal) or "No goal set.")
    elseif arg == "clear" then
      session.goal = nil
      if #(session.messages or {}) > 0 and not config.ephemeral then
        Store.save_session(sessions_dir, session.id, session)
      end
      out("Goal cleared.")
    else
      session.goal = arg
      if #(session.messages or {}) > 0 and not config.ephemeral then
        Store.save_session(sessions_dir, session.id, session)
      end
      out("Goal set: " .. arg)
    end
    return "continue"
  elseif line == "/compact" then
    if not ctx.agent then
      out("Compaction requires an agent run.")
    else
      ctx.agent:run(session,
        "Compact this conversation now: call the compact tool with a concise summary of what was done, decisions made, files changed, and what remains.")
      if not config.ephemeral then
        Store.save_session(sessions_dir, session.id, session)
      end
    end
    return "continue"
  elseif line:match("^/search%s+(.+)$") then
    local q = line:match("^/search%s+(.+)$")
    local hits = Store.search_sessions(sessions_dir, q, 5)
    if #hits == 0 then
      out("No sessions match: " .. q)
    else
      for _, h in ipairs(hits) do
        out(string.format("%s  %s  [%s]  %s", h.id, h.title, h.role, h.snippet))
      end
    end
    return "continue"
  end
  return nil
end

return Commands
