package.path = "./?.lua;./?/init.lua;" .. package.path
local Capabilities = require("capabilities")
local Store = require("store")
local json = require("vendor.json")

local fail = 0
local function ok(cond, msg)
  if cond then print("  ok  - " .. msg) else print("  FAIL- " .. msg); fail = fail + 1 end
end

ok(Capabilities.vision_from_entry({ architecture = { input_modalities = { "text", "image" } } }) == true,
  "architecture input_modalities image")
ok(Capabilities.vision_from_entry({ input_modalities = { "text" } }) == false,
  "input_modalities without image is a known no")
ok(Capabilities.vision_from_entry({ capabilities = { "completion", "vision" } }) == true,
  "capabilities list vision")
ok(Capabilities.vision_from_entry({ modalities = { vision = false } }) == false,
  "modalities dict vision false")
ok(Capabilities.vision_from_entry({ vision = true }) == true, "vision flag true")
ok(Capabilities.vision_from_entry({ supports_vision = false }) == false, "supports_vision false")
ok(Capabilities.vision_from_entry({}) == nil, "empty entry is unknown")
ok(Capabilities.vision_from_entry({ capabilities = { image_input = true } }) == true,
  "capabilities dict image_input true")
ok(Capabilities.vision_from_entry({ modalities = { image_input = false } }) == false,
  "modalities dict image_input false")
ok(Capabilities.window_from_entry({ context_length = 128000 }) == 128000, "context_length")
ok(Capabilities.window_from_entry({ max_context_length = 64000 }) == 64000, "max_context_length")
ok(Capabilities.window_from_entry({ meta = { n_ctx = 32000 } }) == 32000, "meta.n_ctx")
ok(Capabilities.window_from_entry({}) == 0, "unknown window is 0")

local real_fetch = Capabilities._fetch
local body = '{"data":[{"id":"m","context_length":128000,"input_modalities":["text","image"]}]}'
Capabilities._fetch = function() return body end
local entry = Capabilities.fetch_model_entry({ base_url = "http://x", model = "m" })
ok(entry and entry.id == "m", "fetch_model_entry matches the active model")
Capabilities._fetch = function() return "not json" end
ok(Capabilities.fetch_model_entry({ base_url = "http://x", model = "m" }) == nil,
  "bad JSON is unknown")
Capabilities._fetch = real_fetch

Capabilities._fetch = function() return body end
local cfg = { base_url = "http://x", model = "m", _vision_explicit = false,
  _context_limit_explicit = false }
Capabilities.with_known_info(cfg)
ok(cfg.vision == true and cfg.context_limit == 128000,
  "probe fills unset vision and window")
local explicit = { base_url = "http://x", model = "m", vision = false,
  context_limit = 5000, _vision_explicit = true, _context_limit_explicit = true }
Capabilities.with_known_info(explicit)
ok(explicit.vision == false and explicit.context_limit == 5000,
  "explicit vision and context_limit are never overridden")

Capabilities._fetch = function() return body end
local null_cfg = { base_url = "http://x", model = "m",
  vision = json.null, context_limit = json.null }
Capabilities.with_known_info(null_cfg)
ok(null_cfg._vision_explicit == false and null_cfg._context_limit_explicit == false
  and null_cfg.vision == true and null_cfg.context_limit == 128000,
  "json.null config capabilities count as absent and are probed")

Capabilities._fetch = function() return nil end
local failed = { base_url = "http://x", model = "m", _vision_explicit = false,
  _context_limit_explicit = false }
Capabilities.with_known_info(failed)
ok(failed.vision == false, "unknown vision disables images")
ok(failed.context_limit == nil, "unknown window leaves context_limit unset")

Capabilities._fetch = function(config)
  if config.model == "m1" then
    return '{"data":[{"id":"m1","input_modalities":["image"],"context_length":1000}]}'
  end
  return '{"data":[{"id":"m2","input_modalities":["text"],"context_length":2000}]}'
end
local switched = { base_url = "http://x", model = "m1", _vision_explicit = false,
  _context_limit_explicit = false }
Capabilities.with_known_info(switched)
switched.model = "m2"
Capabilities.with_known_info(switched)
ok(switched.vision == false and switched.context_limit == 2000,
  "model switch clears learned values and re-probes")
Capabilities._fetch = real_fetch

local save_home = os.tmpname(); os.remove(save_home); os.execute("mkdir -p '" .. save_home .. "'")
Store.save_config(save_home, { model = "m", vision = true,
  context_limit = 1000, _vision_explicit = true, _context_limit_explicit = true })
local sf = assert(io.open(save_home .. "/.cluade/config.json", "r"))
local saved_body = sf:read("*a"); sf:close()
ok(saved_body:find('"vision":true', 1, true) ~= nil, "explicit vision is saved")
Store.save_config(save_home, { model = "m", vision = true, context_limit = 1000,
  _vision_explicit = false, _context_limit_explicit = false })
sf = assert(io.open(save_home .. "/.cluade/config.json", "r"))
saved_body = sf:read("*a"); sf:close()
ok(saved_body:find('"vision"', 1, true) == nil
  and saved_body:find('"context_limit"', 1, true) == nil,
  "auto-learned values are not persisted")
os.execute("rm -rf '" .. save_home .. "'")

local empty = os.tmpname(); os.remove(empty); os.execute("mkdir -p '" .. empty .. "'")
local lua = "package.path='./?.lua;./?/init.lua;'..package.path;"
  .. "local c=require('store').load_config('" .. empty .. "/proj');"
  .. "io.write(tostring(c._context_limit_explicit)..','..tostring(c._vision_explicit)..','..tostring(c.context_limit))"
local cmd = "env -u OPENAI_API_KEY -u ANTHROPIC_API_KEY -u DEEPSEEK_API_KEY "
  .. "HOME='" .. empty .. "' lua5.1 -e \"" .. lua .. "\""
local f = io.popen(cmd); local out = f:read("*a") or ""; f:close()
os.execute("rm -rf '" .. empty .. "'")
ok(out == "false,false,nil", "fresh config has no explicit vision/window (got " .. out .. ")")

local exp_root = os.tmpname(); os.remove(exp_root)
os.execute("mkdir -p '" .. exp_root .. "/.cluade' '" .. exp_root .. "/proj/.cluade'")
local hf = assert(io.open(exp_root .. "/.cluade/config.json", "w"))
hf:write('{"vision":false}'); hf:close()
local pf = assert(io.open(exp_root .. "/proj/.cluade/config.json", "w"))
pf:write('{"context_limit":5000}'); pf:close()
local exp_script = exp_root .. "/probe.lua"
local es = assert(io.open(exp_script, "w"))
es:write("package.path='./?.lua;./?/init.lua;'..package.path\n"
  .. "local c=require('store').load_config('" .. exp_root .. "/proj')\n"
  .. "local cap=require('capabilities')\n"
  .. "cap._fetch=function() error('must not probe explicit config') end\n"
  .. "cap.with_known_info(c)\n"
  .. "io.write(tostring(c._vision_explicit)..','..tostring(c._context_limit_explicit)"
  .. "..','..tostring(c.vision)..','..tostring(c.context_limit))")
es:close()
local exp_cmd = "env -u OPENAI_API_KEY -u ANTHROPIC_API_KEY -u DEEPSEEK_API_KEY "
  .. "HOME='" .. exp_root .. "' lua5.1 '" .. exp_script .. "'"
local ef = io.popen(exp_cmd); local exp_out = ef:read("*a") or ""; ef:close()
os.execute("rm -rf '" .. exp_root .. "'")
ok(exp_out == "true,true,false,5000",
  "explicit vision/window from config survive probing (got " .. exp_out .. ")")

local null_root = os.tmpname(); os.remove(null_root)
os.execute("mkdir -p '" .. null_root .. "/proj/.cluade'")
pf = assert(io.open(null_root .. "/proj/.cluade/config.json", "w"))
pf:write('{"vision":null,"context_limit":null}'); pf:close()
local null_script = null_root .. "/probe.lua"
local ns = assert(io.open(null_script, "w"))
ns:write("package.path='./?.lua;./?/init.lua;'..package.path\n"
  .. "local c=require('store').load_config('" .. null_root .. "/proj')\n"
  .. "local before=((c.vision==nil) and 'nil' or type(c.vision))..','"
  .. "..tostring(c._vision_explicit)..','..tostring(c.context_limit)\n"
  .. "local cap=require('capabilities')\n"
  .. "cap._fetch=function()\n"
  .. "  return '{\"data\":[{\"id\":\"'..c.model..'\",\"context_length\":128000,"
  .. "\"input_modalities\":[\"text\",\"image\"]}]}'\n"
  .. "end\n"
  .. "cap.with_known_info(c)\n"
  .. "io.write(before..'|'..tostring(c.vision)..','..tostring(c.context_limit))")
ns:close()
local null_cmd = "env -u OPENAI_API_KEY -u ANTHROPIC_API_KEY -u DEEPSEEK_API_KEY "
  .. "HOME='" .. null_root .. "' lua5.1 '" .. null_script .. "'"
local nf = io.popen(null_cmd); local null_out = nf:read("*a") or ""; nf:close()
os.execute("rm -rf '" .. null_root .. "'")
ok(null_out == "nil,false,nil|true,128000",
  "null capability values are treated as absent and probed (got " .. null_out .. ")")

local false_home = os.tmpname(); os.remove(false_home)
os.execute("mkdir -p '" .. false_home .. "'")
Store.save_config(false_home, { model = "m", vision = false, _vision_explicit = true,
  context_limit = json.null, _context_limit_explicit = true })
local ff = assert(io.open(false_home .. "/.cluade/config.json", "r"))
local false_body = ff:read("*a"); ff:close()
os.execute("rm -rf '" .. false_home .. "'")
ok(false_body:find('"vision":false', 1, true) ~= nil
  and false_body:find('"context_limit"', 1, true) == nil,
  "explicit vision=false is saved and json.null is not persisted")

if fail == 0 then print("\nALL PASS") else print("\n" .. fail .. " FAILED"); os.exit(1) end
