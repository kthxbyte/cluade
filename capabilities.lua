local json = require("vendor.json")
local Capabilities = {}

Capabilities._PROBE_TIMEOUT_S = 2
local IMAGE_VALUES = {
  image = true, images = true, vision = true, image_url = true,
  ["image-input"] = true, image_input = true,
}

local function _shell_escape(s)
  return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

function Capabilities._fetch(config)
  if type(config) ~= "table" or type(config.base_url) ~= "string"
    or config.base_url == "" then return nil end
  local url = config.base_url:gsub("/+$", "") .. "/models"
  local cmd = "curl -sS --http1.1 --max-time " .. Capabilities._PROBE_TIMEOUT_S
    .. " " .. _shell_escape(url)
  if type(config.api_key) == "string" and #config.api_key > 0 then
    cmd = cmd .. " -H " .. _shell_escape("Authorization: Bearer " .. config.api_key)
  end
  local f = io.popen(cmd .. " 2>/dev/null")
  if not f then return nil end
  local body = f:read("*a")
  f:close()
  if not body or body == "" then return nil end
  return body
end

function Capabilities.fetch_model_entry(config)
  if type(config) ~= "table" or type(config.base_url) ~= "string"
    or config.base_url == "" then return nil end
  local body = Capabilities._fetch(config)
  if not body then return nil end
  local ok, parsed = pcall(json.decode, body)
  if not ok or type(parsed) ~= "table" or type(parsed.data) ~= "table" then
    return nil
  end
  for _, entry in ipairs(parsed.data) do
    if type(entry) == "table" and entry.id == config.model then return entry end
  end
  return nil
end

local function _from_modalities(values)
  if type(values) ~= "table" or #values == 0 then return nil end
  for _, value in ipairs(values) do
    local key = tostring(value):lower():gsub("^%s+", ""):gsub("%s+$", "")
    if IMAGE_VALUES[key] then return true end
  end
  return false
end

function Capabilities.vision_from_entry(entry)
  if type(entry) ~= "table" then return nil end
  local architecture = entry.architecture
  if type(architecture) == "table" then
    local found = _from_modalities(architecture.input_modalities)
    if found ~= nil then return found end
  end
  local found = _from_modalities(entry.input_modalities)
  if found ~= nil then return found end
  for _, key in ipairs({ "modalities", "capabilities" }) do
    local value = entry[key]
    if type(value) == "table" then
      for _, flag in ipairs({ "vision", "image", "images" }) do
        if type(value[flag]) == "boolean" then return value[flag] end
      end
      for token in pairs(IMAGE_VALUES) do
        if type(value[token]) == "boolean" then return value[token] end
      end
      found = _from_modalities(value)
      if found ~= nil then return found end
    end
  end
  if type(entry.vision) == "boolean" then return entry.vision end
  if type(entry.supports_vision) == "boolean" then return entry.supports_vision end
  return nil
end

function Capabilities.window_from_entry(entry)
  if type(entry) ~= "table" then return 0 end
  for _, key in ipairs({ "context_length", "max_context_length" }) do
    local value = entry[key]
    if type(value) == "number" and value > 0 then return value end
  end
  if type(entry.meta) == "table" then
    local value = entry.meta.n_ctx
    if type(value) == "number" and value > 0 then return value end
  end
  return 0
end

function Capabilities.with_known_info(config, opts)
  opts = opts or {}
  if type(config) ~= "table" then return config end
  if config._vision_explicit == nil then
    config._vision_explicit = config.vision ~= nil and config.vision ~= json.null
  end
  if config._context_limit_explicit == nil then
    config._context_limit_explicit = config.context_limit ~= nil
      and config.context_limit ~= json.null
  end
  if not opts.force and config._capabilities_model == config.model then
    return config
  end
  local needs_vision = not config._vision_explicit
  local needs_window = not config._context_limit_explicit
  if not needs_vision and not needs_window then
    config._capabilities_model = config.model
    return config
  end
  if needs_vision then config.vision = nil end
  if needs_window then config.context_limit = nil end
  local entry = Capabilities.fetch_model_entry(config)
  if needs_vision then
    local vision = entry and Capabilities.vision_from_entry(entry) or nil
    config.vision = vision == true
  end
  if needs_window and entry then
    local window = Capabilities.window_from_entry(entry)
    if window > 0 then config.context_limit = window end
  end
  config._capabilities_model = config.model
  return config
end

return Capabilities
