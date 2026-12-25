local json = require("vendor.json")

local HttpProvider = {}
HttpProvider.__index = HttpProvider

function HttpProvider:new(config)
  local obj = {
    _config = config,
  }
  setmetatable(obj, self)
  return obj
end

-- DeepSeek thinking mode rejects (HTTP 400) any assistant message that carries
-- tool_calls but no reasoning_content when it is replayed in history. The model
-- normally returns reasoning_content, which the agent replays verbatim; this
-- guards the gap where a turn returned none (or a session was resumed from a
-- non-thinking provider) by defaulting it to "" -- an empty string satisfies the
-- API. Scoped to tool-call assistant messages so the non-standard field is never
-- introduced anywhere else. Mutates and returns `messages`.
function HttpProvider._ensure_reasoning(messages)
  for _, m in ipairs(messages) do
    if m.role == "assistant" and m.tool_calls and m.reasoning_content == nil then
      m.reasoning_content = ""
    end
  end
  return messages
end

-- Transient failures worth another attempt: a flaky link on a router should not
-- end the turn. A bad key, malformed request, or unsupported model is not
-- retried. Curl exits 6/7 (resolve/connect), 28 (timeout), 35 (TLS),
-- 52 (empty reply), and 56 (reset) are transport-level failures.
local RETRYABLE_HTTP = { [408] = true, [425] = true, [429] = true, [500] = true, [502] = true, [503] = true, [504] = true }
local RETRYABLE_CURL = { [6] = true, [7] = true, [28] = true, [35] = true, [52] = true, [56] = true }

function HttpProvider._retryable_http(code)
  return code ~= nil and RETRYABLE_HTTP[code] == true
end

function HttpProvider._retryable_curl(code)
  local n = tonumber(code)
  return n ~= nil and RETRYABLE_CURL[n] == true
end

-- Pause between attempts. Lua 5.1 has no timer, so shell out to sleep; a seam so
-- tests never wait.
function HttpProvider._sleep(seconds)
  if seconds and seconds > 0 then
    os.execute("sleep " .. tostring(seconds) .. " 2>/dev/null")
  end
end

local function _copy_value(value)
  if value == json.null then return json.null end
  if type(value) ~= "table" then return value end
  local out = {}
  for k, v in pairs(value) do out[k] = _copy_value(v) end
  return out
end

local function _sanitize_part(part)
  if type(part) ~= "table" or part.cluade_attachment == nil then return part end
  local copy = {}
  for k, v in pairs(part) do
    if k ~= "cluade_attachment" then copy[k] = _copy_value(v) end
  end
  return copy
end

function HttpProvider._sanitize_messages(messages)
  local out = {}
  for i, m in ipairs(messages) do
    if type(m) == "table" and type(m.content) == "table" then
      local copy = {}
      for k, v in pairs(m) do copy[k] = v end
      local content = {}
      for j, part in ipairs(m.content) do content[j] = _sanitize_part(part) end
      copy.content = content
      out[i] = copy
    else
      out[i] = m
    end
  end
  return out
end

function HttpProvider:chat(messages, tools, options)
  options = options or {}
  local body = { model = self._config.model }
  if tools and #tools > 0 then
    body.tools = tools
    body.tool_choice = "auto"
  end
  -- Per-call `thinking = false` wins over the config default: a caller that does
  -- not want reasoning (the compaction summarizer) must not pay for it.
  if self._config.thinking ~= false and options.thinking ~= false then
    body.thinking = { type = "enabled" }
    body.reasoning_effort = self._config.reasoning_effort or "max"
    HttpProvider._ensure_reasoning(messages)
  end
  if options.temperature then body.temperature = options.temperature end
  if options.max_tokens then body.max_tokens = options.max_tokens end
  body.messages = HttpProvider._sanitize_messages(messages)

  local body_str = json.encode(body)

  local retries = self._config.request_retries
  if type(retries) ~= "number" or retries < 0 then retries = 2 end
  local last_err = "request failed"
  for attempt = 0, retries do
    local response, err, retryable = self:_round_trip(body_str, options)
    if response then return response end
    last_err = err or last_err
    if not retryable or attempt == retries then break end
    -- 1s, 2s, 4s, ... capped at 5s.
    self._sleep(math.min(2 ^ attempt, 5))
  end
  return nil, last_err
end

-- One full HTTP exchange: write the body, run curl, split the status marker,
-- capture stderr, and parse. Returns (response) or (nil, error, retryable).
function HttpProvider:_round_trip(body_str, options)
  local url = self._config.base_url:gsub("/+$", "") .. "/chat/completions"

  local tmpf = os.tmpname()
  local f = io.open(tmpf, "w")
  if not f then return nil, "cannot create temp file", false end
  f:write(body_str)
  f:close()

  local esc = function(s) return "'" .. s:gsub("'", "'\\''") .. "'" end
  local errf = os.tmpname()
  -- -sS: silent progress but still print transport errors (to stderr).
  -- --http1.1: avoid curl exit 92 (HTTP/2 PROTOCOL_ERROR) when the server or an
  -- intermediate proxy resets the HTTP/2 stream on long-running requests.
  local cmd = "curl -sS --http1.1 -w '\\n%{http_code}' --max-time " .. (options.timeout or 60)
    .. " -X POST " .. esc(url)
    .. " -H 'Content-Type: application/json'"
    .. " -d @" .. esc(tmpf)
  if self._config.api_key and #self._config.api_key > 0 then
    cmd = cmd .. " -H " .. esc("Authorization: Bearer " .. self._config.api_key)
  end

  -- Capture curl's stderr in a file and its exit code via a trailing stdout
  -- marker: Lua 5.1's popen:close() does not return the child exit status.
  local pf = io.popen(cmd .. " 2>" .. esc(errf) .. "; printf '\\n__CURL_EXIT__%s' \"$?\"")
  if not pf then
    os.remove(tmpf)
    os.remove(errf)
    return nil, "curl execution failed", true
  end
  local output = pf:read("*a") or ""
  pf:close()
  os.remove(tmpf)

  local curl_exit = output:match("__CURL_EXIT__(%d+)%s*$")
  output = output:gsub("\n?__CURL_EXIT__%d+%s*$", "")
  local curl_err = ""
  local ef = io.open(errf, "r")
  if ef then curl_err = (ef:read("*a") or ""):gsub("%s+$", ""); ef:close() end
  os.remove(errf)

  local function _curl_detail()
    local d = "curl exit " .. tostring(curl_exit)
    if curl_err ~= "" then d = d .. ": " .. curl_err end
    return d
  end

  if #output == 0 then
    return nil, "empty response from API (" .. _curl_detail() .. ")",
      HttpProvider._retryable_curl(curl_exit)
  end

  local lines = {}
  for line in output:gmatch("[^\n]+") do lines[#lines + 1] = line end
  local http_code = tonumber(lines[#lines])
  local raw = table.concat(lines, "\n", 1, #lines - 1)

  -- A non-zero curl exit means the transfer failed even if a status line was
  -- already received: a timeout (exit 28) can yield "HTTP 200" with a truncated
  -- or empty body. http_code 0 (and no body) means no transaction completed at
  -- all: connection reset (56), empty reply (52), TLS error (35), connect (7).
  if (curl_exit and curl_exit ~= "0") or not http_code or http_code == 0 then
    return nil, "request failed (HTTP " .. tostring(http_code) .. ", " .. _curl_detail() .. ")",
      HttpProvider._retryable_curl(curl_exit)
  end

  local success, parsed = pcall(json.decode, raw)
  if not success or not parsed then
    local detail = tostring(parsed or "")
    if not success then
      detail = detail .. " | body: " .. raw:sub(1, 300)
    end
    -- A 200 with an unparseable body is usually a truncated response from an
    -- edge proxy; one more attempt is cheap.
    return nil, "failed to parse response (HTTP " .. http_code .. ", " .. _curl_detail() .. "): " .. detail, true
  end

  if http_code ~= 200 then
    local err_msg = parsed and parsed.error and parsed.error.message
    return nil, "HTTP " .. tostring(http_code) .. (err_msg and ": " .. err_msg or ""),
      HttpProvider._retryable_http(http_code)
  end

  local choice = parsed.choices and parsed.choices[1]
  if not choice then
    return nil, "no choices in response", false
  end

  return {
    content = choice.message.content,
    reasoning_content = choice.message.reasoning_content,
    tool_calls = choice.message.tool_calls,
    finish_reason = choice.finish_reason,
    usage = parsed.usage,
    -- Literal wire bytes, surfaced only for the --show-tools-json debug view.
    raw_body = self._config.show_tools_json and raw or nil,
  }
end

return HttpProvider
