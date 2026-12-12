local json = require("vendor.json")

local Store = {}

-- Heal a replayed history: every assistant tool_call needs a matching
-- role="tool" result or the API rejects the request and the model is left with
-- an action it started but never saw finish. Insert a synthetic error result for
-- any unanswered call. Idempotent. Lives here (Store requires only json) so both
-- session load and the agent can share one definition.
function Store.repair_tool_history(messages)
  local out = {}
  local i = 1
  while i <= #messages do
    local m = messages[i]
    out[#out + 1] = m
    local calls = (m.role == "assistant") and m.tool_calls
    if type(calls) == "table" and #calls > 0 then
      local wanted = {}
      for _, tc in ipairs(calls) do
        if tc.id then wanted[#wanted + 1] = tc.id end
      end
      local seen = {}
      local j = i + 1
      while j <= #messages and messages[j].role == "tool" do
        out[#out + 1] = messages[j]
        if messages[j].tool_call_id then seen[messages[j].tool_call_id] = true end
        j = j + 1
      end
      for _, id in ipairs(wanted) do
        if not seen[id] then
          out[#out + 1] = {
            role = "tool",
            tool_call_id = id,
            content = json.encode({
              status = "error",
              error = "tool call was interrupted before a result was recorded; "
                .. "its outcome is unknown. Verify external state before retrying.",
            }),
          }
        end
      end
      i = j
    else
      i = i + 1
    end
  end
  return out
end

local function _mkdir(path)
  os.execute('mkdir -p "' .. path .. '" 2>/dev/null')
end

local function _read_file(path)
  local f = io.open(path, "r")
  if not f then return nil end
  local content = f:read("*a")
  f:close()
  return content
end

-- Write via a sibling temp file and rename, so a crash mid-write leaves the old
-- file intact instead of a truncated one. Same-directory temp keeps the rename
-- on one filesystem (atomic) rather than crossing into /tmp.
local function _write_file(path, content)
  local dir = path:match("^(.*)/")
  if dir then _mkdir(dir) end
  local tmp = path .. ".tmp." .. tostring(os.time()) .. "-" .. tostring(math.random(100000, 999999))
  local f = io.open(tmp, "w")
  if not f then return nil, "cannot write " .. path end
  local wrote, werr = f:write(content)
  f:close()
  if not wrote then
    os.remove(tmp)
    return nil, tostring(werr or ("cannot write " .. path))
  end
  local renamed, rerr = os.rename(tmp, path)
  if not renamed then
    os.remove(tmp)
    return nil, tostring(rerr or ("cannot write " .. path))
  end
  return true
end

local function _merge_config(base, override)
  if not override then return base end
  for k, v in pairs(override) do
    if type(v) == "table" and type(base[k]) == "table" then
      _merge_config(base[k], v)
    else
      base[k] = v
    end
  end
  return base
end

function Store.load_config(project_dir)
  local home = os.getenv("HOME") or os.getenv("USERPROFILE") or "/tmp"
  local defaults = {
    base_url = "https://api.deepseek.com/v1",
    model = "deepseek-v4-pro",
    api_key = "",
    max_steps = 100,   -- safety backstop only; loop detection is the real guard
    max_tokens = 131072,
    request_timeout = 600,
    request_retries = 2,   -- retries after the first attempt for transient failures
    context_limit = 200000,
    compact_threshold = 0.85,
    -- No permissions default here: tools.lua's DEFAULT_PERMISSIONS is the single
    -- source of truth. A config.json may override per-tool levels (applied in
    -- Agent:init); absent that, the tool defaults stand.
  }

  local home_config_path = home .. "/.cluade/config.json"
  local home_raw = _read_file(home_config_path)
  if home_raw then
    local ok, parsed = pcall(json.decode, home_raw)
    if ok then _merge_config(defaults, parsed) end
  end

  local project_config_path = project_dir .. "/.cluade/config.json"
  local proj_raw = _read_file(project_config_path)
  if proj_raw then
    local ok, parsed = pcall(json.decode, proj_raw)
    if ok then _merge_config(defaults, parsed) end
  end

  -- DEEPSEEK_API_KEY is honored too: DeepSeek is cluade's default provider, so
  -- its conventional env var must work like OPENAI_/ANTHROPIC_API_KEY.
  local env_key = os.getenv("OPENAI_API_KEY") or os.getenv("ANTHROPIC_API_KEY")
    or os.getenv("DEEPSEEK_API_KEY")
  if env_key and #env_key > 0 then
    defaults.api_key = env_key
  end

  return defaults
end

-- The persistent config keys. Everything else on a live config table is a
-- runtime-only flag (quiet, subagent, ephemeral, sessions_dir, show_tools_json,
-- plan) that must never be written back to disk.
local CONFIG_KEYS = {
  "base_url", "model", "api_key", "max_steps", "max_tokens", "request_timeout",
  "context_limit", "compact_threshold", "permissions", "system_prompt", "host",
}

-- Persist the config whitelist to ~/.cluade/config.json. Returns ok, err.
function Store.save_config(home, config)
  local out = {}
  for _, k in ipairs(CONFIG_KEYS) do
    if config[k] ~= nil then out[k] = config[k] end
  end
  return _write_file(home .. "/.cluade/config.json", json.encode(out) .. "\n")
end

function Store.load_session(sessions_dir, id)
  local path = sessions_dir .. "/" .. id .. ".json"
  local raw = _read_file(path)
  if not raw then return nil, "session not found: " .. id end
  local ok, parsed = pcall(json.decode, raw)
  if not ok then return nil, "corrupt session: " .. parsed end
  -- Heal an interrupted write's orphan tool calls before the session is replayed.
  if type(parsed.messages) == "table" then
    parsed.messages = Store.repair_tool_history(parsed.messages)
  end
  return parsed
end

function Store.save_session(sessions_dir, id, data)
  _mkdir(sessions_dir)
  local path = sessions_dir .. "/" .. id .. ".json"
  local body = json.encode(data)
  return _write_file(path, body)
end

function Store.list_sessions(sessions_dir)
  local cmd = 'ls -t "' .. sessions_dir .. '"/*.json 2>/dev/null'
  local f = io.popen(cmd)
  if not f then return {} end
  local sessions = {}
  local home = os.getenv("HOME") or os.getenv("USERPROFILE") or "/tmp"
  for line in f:lines() do
    local id = line:match("([^/]+)%.json$")
    if id and id ~= "last_session" then
      local raw = _read_file(line)
      if raw then
        local ok, parsed = pcall(json.decode, raw)
        if ok then
          local msgs = parsed.messages or {}
          -- Skip empty sessions (none should be persisted now, but legacy ones
          -- may exist). A title is the stored one, else a first-user snippet.
          if #msgs > 0 then
            local title = parsed.title
            if not title then
              for _, m in ipairs(msgs) do
                if m.role == "user" then title = Store.title_snippet(m.content); break end
              end
            end
            sessions[#sessions + 1] = {
              id = id,
              created = parsed.created or "",
              messages = #msgs,
              cwd = parsed.cwd or "",
              title = title,
            }
          end
        end
      end
    end
  end
  f:close()
  return sessions
end

function Store.get_last_session_id(home_dir)
  local path = home_dir .. "/.cluade/last_session"
  local raw = _read_file(path)
  return raw and raw:match("^%s*(.-)%s*$")
end

function Store.set_last_session_id(home_dir, id)
  _mkdir(home_dir .. "/.cluade")
  _write_file(home_dir .. "/.cluade/last_session", id)
end

function Store.make_session_id()
  return os.date("%Y%m%d-%H%M%S") .. "-" .. tostring(math.random(1000, 9999))
end

-- A one-line title snippet from arbitrary text: first line, trimmed, truncated
-- to 50 chars (+ ellipsis) if longer. Returns nil for empty/non-string input.
-- Used as the session-title fallback and to label untitled sessions in listings.
function Store.title_snippet(text)
  if type(text) ~= "string" then return nil end
  local line = (text:match("^[^\n]*") or ""):gsub("^%s+", ""):gsub("%s+$", "")
  if #line == 0 then return nil end
  if #line > 50 then line = line:sub(1, 50) .. "..." end
  return line
end

function Store.new_session_data(cwd)
  local home = os.getenv("HOME") or os.getenv("USERPROFILE") or "/tmp"
  return {
    id = Store.make_session_id(),
    cwd = cwd,
    created = os.date("%Y-%m-%d %H:%M:%S"),
    messages = {},
  }
end

return Store
