package.path = "./?.lua;./?/init.lua;" .. package.path
local Store = require("store")
local Commands = require("commands")
local Capabilities = require("capabilities")
local json = require("vendor.json")

local fail = 0
local function ok(cond, msg)
  if cond then print("  ok  - " .. msg) else print("  FAIL- " .. msg); fail = fail + 1 end
end

local tmp = os.tmpname(); os.remove(tmp); os.execute("mkdir -p '" .. tmp .. "/sessions'")
local sessions_dir = tmp .. "/sessions"

local session = Store.new_session_data(tmp)
session.id = "warn"
session.messages = { { role = "user", content = "hi" } }
local loaded = {
  id = "warn",
  messages = { { role = "user", content = "hi" } },
  cwd = tmp,
  attachment_warnings = { "image unavailable: /tmp/x.png (missing)" },
}
local real_load = Store.load_session
Store.load_session = function() return loaded end
local buf = {}
local status = Commands.handle("/resume warn", {
  config = { model = "m" }, sessions_dir = sessions_dir, session = session,
  out = function(line) buf[#buf + 1] = line end,
})
Store.load_session = real_load
local out = table.concat(buf, "\n")
ok(status == "continue" and out:find("image unavailable", 1, true) ~= nil,
  "/resume prints attachment warnings")
ok(out:find("[cluade] image unavailable", 1, true) ~= nil,
  "/resume warning includes the [cluade] prefix")

local real_fetch = Capabilities._fetch
local probed = nil
Capabilities._fetch = function(config)
  probed = config.model
  return '{"data":[{"id":"m2","input_modalities":["image"],"context_length":4096}]}'
end
local cfg = { model = "m1", base_url = "http://x", _vision_explicit = false,
  _context_limit_explicit = false }
buf = {}
status = Commands.handle("/model m2", {
  config = cfg, sessions_dir = sessions_dir, session = Store.new_session_data(tmp),
  out = function(line) buf[#buf + 1] = line end,
})
Capabilities._fetch = real_fetch
ok(status == "continue" and probed == "m2" and cfg.vision == true
  and cfg.context_limit == 4096, "/model re-probes capabilities for the new model")

buf = {}
Commands.handle("/help", {
  config = {}, sessions_dir = sessions_dir, session = session,
  out = function(line) buf[#buf + 1] = line end,
})
ok(table.concat(buf, "\n"):find("@file", 1, true) ~= nil, "/help mentions @file attachments")

local resume_loaded = {
  id = "resume-model",
  messages = { { role = "user", content = "hi" } },
  cwd = tmp,
  model = "m2",
}
local real_resume_load = Store.load_session
local real_resume_fetch = Capabilities._fetch
local probed_resume = nil
Store.load_session = function() return resume_loaded end
Capabilities._fetch = function(config)
  probed_resume = config.model
  return '{"data":[{"id":"m2","input_modalities":["image"],"context_length":8192}]}'
end
local cfg_resume = { model = "m1", base_url = "http://x",
  _vision_explicit = false, _context_limit_explicit = false }
local resume_buf = {}
local resume_status
local resume_call_ok, resume_call_err = pcall(function()
  resume_status = Commands.handle("/resume resume-model", {
    config = cfg_resume, sessions_dir = sessions_dir,
    session = Store.new_session_data(tmp),
    out = function(line) resume_buf[#resume_buf + 1] = line end,
  })
end)
Store.load_session = real_resume_load
Capabilities._fetch = real_resume_fetch
if not resume_call_ok then print("    error: " .. tostring(resume_call_err)) end
ok(resume_call_ok and resume_status == "continue" and probed_resume == "m2"
  and cfg_resume.vision == true and cfg_resume.context_limit == 8192,
  "/resume re-probes capabilities for the loaded session's model")

local function sh_quote(s)
  return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

local function write_file(path, content)
  local f = assert(io.open(path, "w"))
  f:write(content)
  f:close()
end

local function read_file(path)
  local f = io.open(path, "r")
  if not f then return "" end
  local content = f:read("*a") or ""
  f:close()
  return content
end

local function env_prefix(home)
  return "env -u OPENAI_API_KEY -u ANTHROPIC_API_KEY -u DEEPSEEK_API_KEY HOME="
    .. sh_quote(home) .. " "
end

local function make_cli_home(name)
  local home = tmp .. "/" .. name
  os.execute("mkdir -p " .. sh_quote(home .. "/.cluade/sessions"))
  write_file(home .. "/.cluade/config.json", json.encode({
    base_url = "http://127.0.0.1:1/v1",
    model = "m",
    vision = false,
    context_limit = 1000,
    api_key = "",
    request_retries = 0,
  }) .. "\n")
  return home
end

local miss_home = make_cli_home("cli_missing")
local miss_out = miss_home .. "/stdout.txt"
local miss_err = miss_home .. "/stderr.txt"
local miss_path = tmp .. "/no-such-file.png"
local miss_status = os.execute(env_prefix(miss_home) .. "lua5.1 cluade.lua "
  .. sh_quote("@" .. miss_path) .. " >" .. sh_quote(miss_out)
  .. " 2>" .. sh_quote(miss_err))
local miss_combined = read_file(miss_out) .. "\n" .. read_file(miss_err)
ok(miss_status ~= 0, "one-shot attachment failure exits non-zero")
ok(miss_combined:find("cannot attach", 1, true) ~= nil,
  "one-shot attachment failure reports cannot attach")
ok(#Store.list_sessions(miss_home .. "/.cluade/sessions") == 0,
  "one-shot attachment failure does not create a session")

local quiet_home = make_cli_home("cli_quiet")
local quiet_missing_img = tmp .. "/gone-quiet.png"
local quiet_sid = "quietwarn"
write_file(quiet_home .. "/.cluade/sessions/" .. quiet_sid .. ".json", json.encode({
  id = quiet_sid,
  cwd = tmp,
  created = "2026-01-01 00:00:00",
  messages = {
    { role = "system", content = "sys" },
    { role = "user", content = {
      { type = "text", text = "earlier" },
      { type = "image_url", image_url = { url = "" },
        cluade_attachment = { path = quiet_missing_img, mime = "image/png",
          size = 1, mtime = 1 } },
    } },
    { role = "assistant", content = "ok" },
  },
}) .. "\n")
write_file(quiet_home .. "/.cluade/last_session", quiet_sid)
local quiet_text_path = tmp .. "/quiet-note.txt"
write_file(quiet_text_path, "quiet attachment text")
local quiet_out = quiet_home .. "/stdout.txt"
local quiet_err = quiet_home .. "/stderr.txt"
local quiet_prompt = '@"' .. quiet_text_path .. '" describe'
os.execute(env_prefix(quiet_home) .. "lua5.1 cluade.lua --quiet -c "
  .. sh_quote(quiet_prompt) .. " >" .. sh_quote(quiet_out)
  .. " 2>" .. sh_quote(quiet_err))
local quiet_stdout = read_file(quiet_out)
local quiet_stderr = read_file(quiet_err)
ok(quiet_stdout:find("image unavailable", 1, true) == nil,
  "quiet-mode attachment warnings stay off stdout")
ok(quiet_stderr:find("[cluade] image unavailable", 1, true) ~= nil,
  "quiet-mode attachment warnings go to stderr with prefix")

local text_home = make_cli_home("cli_text")
local text_path = tmp .. "/cli-note.txt"
write_file(text_path, "attached body text")
local text_out = text_home .. "/stdout.txt"
local text_err = text_home .. "/stderr.txt"
local text_prompt = '@"' .. text_path .. '" describe it'
local text_status = os.execute(env_prefix(text_home) .. "lua5.1 cluade.lua "
  .. sh_quote(text_prompt) .. " >" .. sh_quote(text_out)
  .. " 2>" .. sh_quote(text_err))
local text_sid = Store.get_last_session_id(text_home)
local text_session_file = text_sid and (text_home .. "/.cluade/sessions/" .. text_sid .. ".json")
local text_raw = text_session_file and read_file(text_session_file) or ""
ok(text_status == 0, "one-shot text attachment exits cleanly after provider failure")
ok(text_sid ~= nil and text_sid ~= "", "one-shot text attachment updates last_session")
ok(text_raw:find("[attached document:", 1, true) ~= nil
  and text_raw:find("attached body text", 1, true) ~= nil,
  "one-shot session stores the text attachment in history")
ok(text_raw:find(";base64,", 1, true) == nil,
  "text attachment session stores no base64 payload")
ok((read_file(text_out) .. read_file(text_err)):find("provider error", 1, true) ~= nil,
  "one-shot text attachment reaches the provider error path")

os.execute("rm -rf '" .. tmp .. "'")
if fail == 0 then print("\nALL PASS") else print("\n" .. fail .. " FAILED"); os.exit(1) end
