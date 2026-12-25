local Content = {}

local IMAGE_TYPES = { image_url = true, image = true, input_image = true }
local AUDIO_TYPES = { audio_url = true, audio = true, input_audio = true }
local FILE_TYPES = { file = true, input_file = true }

local function _collect(content, include_placeholders)
  local pieces = {}
  for _, part in ipairs(content) do
    if type(part) == "string" then
      pieces[#pieces + 1] = part
    elseif type(part) == "table" then
      local kind = part.type
      if kind == "text" then
        pieces[#pieces + 1] = tostring(part.text or "")
      elseif include_placeholders then
        if IMAGE_TYPES[kind] then
          pieces[#pieces + 1] = "[image attached]"
        elseif AUDIO_TYPES[kind] then
          pieces[#pieces + 1] = "[audio attached]"
        elseif FILE_TYPES[kind] then
          pieces[#pieces + 1] = "[file attached]"
        else
          pieces[#pieces + 1] = "[attached content]"
        end
      end
    elseif include_placeholders then
      pieces[#pieces + 1] = tostring(part)
    end
  end
  local out = {}
  for _, p in ipairs(pieces) do
    if p ~= "" then out[#out + 1] = p end
  end
  return table.concat(out, "\n")
end

function Content.text_of(content)
  if type(content) == "string" then return content end
  if type(content) == "table" then return _collect(content, true) end
  if content == nil then return "" end
  return tostring(content)
end

function Content.text_only(content)
  if type(content) == "string" then return content end
  if type(content) == "table" then return _collect(content, false) end
  if content == nil then return "" end
  return tostring(content)
end

function Content.image_count(content)
  if type(content) ~= "table" then return 0 end
  local count = 0
  for _, part in ipairs(content) do
    if type(part) == "table" and IMAGE_TYPES[part.type] then
      count = count + 1
    end
  end
  return count
end

function Content.has_image(content)
  return Content.image_count(content) > 0
end

return Content
