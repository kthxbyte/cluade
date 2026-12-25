local Attachments = {}

Attachments.MAX_IMAGE_BYTES = 20 * 1024 * 1024
Attachments.MAX_DOCUMENT_CHARS = 40000
Attachments.PDF_TIMEOUT_S = 30
local SNIFF_BYTES = 8192
local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local PNG_SIG = string.char(137, 80, 78, 71, 13, 10, 26, 10)
local JPEG_SIG = string.char(255, 216, 255)
local GIF87 = "GIF87a"
local GIF89 = "GIF89a"

local function _shell_escape(s)
  return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

local function _replace_once(text, needle, replacement)
  local start = text:find(needle, 1, true)
  if not start then return text end
  return text:sub(1, start - 1) .. replacement .. text:sub(start + #needle)
end

local function _format_size(size)
  if size < 1024 then return tostring(size) .. " B" end
  if size < 1024 * 1024 then return string.format("%.1f KB", size / 1024) end
  return string.format("%.1f MB", size / (1024 * 1024))
end

local function _base64_encode(data)
  local out = {}
  local i, n = 1, #data
  while i <= n do
    local a = string.byte(data, i) or 0
    local b = string.byte(data, i + 1)
    local c = string.byte(data, i + 2)
    local triple = a * 65536 + (b or 0) * 256 + (c or 0)
    local x1 = math.floor(triple / 262144) % 64
    local x2 = math.floor(triple / 4096) % 64
    local x3 = math.floor(triple / 64) % 64
    local x4 = triple % 64
    out[#out + 1] = B64:sub(x1 + 1, x1 + 1)
    out[#out + 1] = B64:sub(x2 + 1, x2 + 1)
    out[#out + 1] = b and B64:sub(x3 + 1, x3 + 1) or "="
    out[#out + 1] = c and B64:sub(x4 + 1, x4 + 1) or "="
    i = i + 3
  end
  return table.concat(out)
end
Attachments._base64_encode = _base64_encode

local function _valid_utf8(s)
  local i, n = 1, #s
  while i <= n do
    local b = string.byte(s, i)
    if b < 0x80 then
      i = i + 1
    elseif b >= 0xC2 and b <= 0xDF then
      if i + 1 > n then return false end
      local b2 = string.byte(s, i + 1)
      if b2 < 0x80 or b2 > 0xBF then return false end
      i = i + 2
    elseif b >= 0xE0 and b <= 0xEF then
      if i + 2 > n then return false end
      local b2, b3 = string.byte(s, i + 1, i + 2)
      if b2 < 0x80 or b2 > 0xBF or b3 < 0x80 or b3 > 0xBF then return false end
      if b == 0xE0 and b2 < 0xA0 then return false end
      if b == 0xED and b2 >= 0xA0 then return false end
      i = i + 3
    elseif b >= 0xF0 and b <= 0xF4 then
      if i + 3 > n then return false end
      local b2, b3, b4 = string.byte(s, i + 1, i + 3)
      if b2 < 0x80 or b2 > 0xBF or b3 < 0x80 or b3 > 0xBF
        or b4 < 0x80 or b4 > 0xBF then return false end
      if b == 0xF0 and b2 < 0x90 then return false end
      if b == 0xF4 and b2 > 0x8F then return false end
      i = i + 4
    else
      return false
    end
  end
  return true
end
Attachments._valid_utf8 = _valid_utf8

local function _utf8_truncate(s, max_chars)
  local chars, i, n = 0, 1, #s
  while i <= n and chars < max_chars do
    local b = string.byte(s, i)
    local len = 1
    if b >= 0xC2 and b <= 0xDF then len = 2
    elseif b >= 0xE0 and b <= 0xEF then len = 3
    elseif b >= 0xF0 and b <= 0xF4 then len = 4 end
    chars = chars + 1
    i = i + len
  end
  if i <= n then
    local cut = s:sub(1, i - 1)
    local last_nl = nil
    local search = 1
    while true do
      local pos = cut:find("\n", search, true)
      if not pos then break end
      last_nl = pos
      search = pos + 1
    end
    if last_nl then cut = cut:sub(1, last_nl - 1) end
    return cut, true
  end
  return s, false
end
Attachments._utf8_truncate = _utf8_truncate

local function _utf8_count(s)
  local count, i, n = 0, 1, #s
  while i <= n do
    local b = string.byte(s, i)
    local len = 1
    if b >= 0xC2 and b <= 0xDF then len = 2
    elseif b >= 0xE0 and b <= 0xEF then len = 3
    elseif b >= 0xF0 and b <= 0xF4 then len = 4 end
    count = count + 1
    i = i + len
  end
  return count
end

local function _read_prefix(path, limit)
  local f, err = io.open(path, "rb")
  if not f then return nil, err or "cannot read file" end
  local data = f:read(limit)
  f:close()
  if data == nil then data = "" end
  return data
end

local function _read_all(path)
  local f, err = io.open(path, "rb")
  if not f then return nil, err or "cannot read file" end
  local data = f:read("*a")
  f:close()
  if data == nil then data = "" end
  return data
end

local function _image_mime(data)
  if #data >= 8 and data:sub(1, 8) == PNG_SIG then return "image/png" end
  if #data >= 3 and data:sub(1, 3) == JPEG_SIG then return "image/jpeg" end
  if #data >= 6 and (data:sub(1, 6) == GIF87 or data:sub(1, 6) == GIF89) then
    return "image/gif"
  end
  if #data >= 12 and data:sub(1, 4) == "RIFF" and data:sub(9, 12) == "WEBP" then
    return "image/webp"
  end
  return nil
end

function Attachments._canonical(path)
  local f = io.popen("readlink -f " .. _shell_escape(path) .. " 2>/dev/null")
  if not f then return path end
  local out = f:read("*l")
  f:close()
  if out and #out > 0 then return out end
  return path
end

local function _absolutize_cwd(cwd)
  local base = cwd
  if type(base) ~= "string" or base == "" then base = "." end
  if base:sub(1, 1) == "/" then return base end
  local resolved = Attachments._canonical(base)
  if type(resolved) == "string" and resolved:sub(1, 1) == "/" then return resolved end
  local f = io.popen("pwd 2>/dev/null")
  if f then
    local out = f:read("*l")
    f:close()
    if out and out:sub(1, 1) == "/" then return out end
  end
  return base
end

function Attachments.resolve_path(raw, cwd)
  if type(raw) ~= "string" or raw == "" then return nil end
  if raw == "~" then
    raw = os.getenv("HOME") or raw
  elseif raw:sub(1, 2) == "~/" then
    raw = (os.getenv("HOME") or "~") .. raw:sub(2)
  end
  local p = raw
  if p:sub(1, 1) ~= "/" then
    local base = _absolutize_cwd(cwd)
    p = base .. "/" .. p
  end
  local segs = {}
  for seg in p:gmatch("[^/]+") do
    if seg == ".." then
      if #segs > 0 then table.remove(segs) end
    elseif seg ~= "." then
      segs[#segs + 1] = seg
    end
  end
  return "/" .. table.concat(segs, "/")
end

function Attachments._stat(path)
  local q = _shell_escape(path)
  local cmd = "if [ ! -e " .. q .. " ]; then printf 'MISSING'; "
    .. "elif [ ! -f " .. q .. " ]; then printf 'NOTREG'; "
    .. "else stat -c '%Y %s' " .. q .. " 2>/dev/null; fi"
  local f = io.popen(cmd)
  if not f then return nil, nil, "cannot stat" end
  local out = (f:read("*a") or ""):gsub("%s+$", "")
  f:close()
  if out == "" or out == "MISSING" then return nil, nil, "no such file" end
  if out == "NOTREG" then return nil, nil, "not a regular file" end
  local mtime, size = out:match("^(%-?%d+)%s+(%d+)$")
  if not mtime then return nil, nil, "cannot stat" end
  return tonumber(mtime), tonumber(size), nil
end

local function _load_image_part(raw_path, path, mime, mtime, size)
  if size > Attachments.MAX_IMAGE_BYTES then
    return nil, raw_path .. ": image is " .. _format_size(size)
      .. ", over the " .. _format_size(Attachments.MAX_IMAGE_BYTES) .. " limit"
  end
  local data, rerr = _read_all(path)
  if not data then return nil, raw_path .. ": " .. tostring(rerr) end
  size = #data
  if size > Attachments.MAX_IMAGE_BYTES then
    return nil, raw_path .. ": image is " .. _format_size(size)
      .. ", over the " .. _format_size(Attachments.MAX_IMAGE_BYTES) .. " limit"
  end
  local part = {
    type = "image_url",
    image_url = { url = "data:" .. mime .. ";base64," .. _base64_encode(data) },
    cluade_attachment = { path = path, mime = mime, size = size, mtime = mtime },
  }
  local notice = raw_path .. " (" .. mime .. ", " .. _format_size(size) .. ")"
  return { raw_path = raw_path, path = path, kind = "image", mime = mime,
    size = size, mtime = mtime, notice = notice, parts = { part } }
end

function Attachments._run_pdftotext(path)
  if os.execute("command -v pdftotext >/dev/null 2>&1") ~= 0 then
    return nil, "PDF support requires `pdftotext` (poppler-utils) to be installed"
  end
  local q = _shell_escape(path)
  local cmd = "pdftotext -layout " .. q .. " -"
  if os.execute("command -v timeout >/dev/null 2>&1") == 0 then
    cmd = "timeout " .. Attachments.PDF_TIMEOUT_S .. " " .. cmd
  end
  local errf = os.tmpname()
  local f = io.popen("( " .. cmd .. "\n) 2>" .. _shell_escape(errf)
    .. "; printf '\\n__PDF_EXIT__%s' \"$?\"")
  if not f then
    os.remove(errf)
    return nil, "pdftotext failed to execute"
  end
  local out = f:read("*a") or ""
  f:close()
  local code = out:match("__PDF_EXIT__(%d+)%s*$")
  out = out:gsub("\n?__PDF_EXIT__%d+%s*$", "")
  local err = ""
  local ef = io.open(errf, "r")
  if ef then err = (ef:read("*a") or ""):gsub("%s+$", ""); ef:close() end
  os.remove(errf)
  if code ~= "0" then
    local detail = (err ~= "" and err or out):gsub("^%s+", "")
    if #detail > 300 then detail = detail:sub(1, 300) end
    return nil, "pdftotext failed (" .. tostring(code) .. ")"
      .. (detail ~= "" and (": " .. detail) or "")
  end
  if not _valid_utf8(out) then
    return nil, "pdftotext produced invalid UTF-8 output"
  end
  return out
end

local function _document_part(raw_path, path, text, truncated, kind_label, mtime, size)
  local body = "[attached document: " .. (path:match("([^/]+)$") or path) .. "]\n" .. text
  if truncated then
    body = body .. "\n... [truncated at " .. Attachments.MAX_DOCUMENT_CHARS .. " characters]"
  end
  local notice = raw_path .. " (" .. kind_label .. ", " .. _utf8_count(text) .. " chars)"
  return { raw_path = raw_path, path = path, kind = "document",
    mime = kind_label == "pdf text" and "application/pdf" or "text/plain",
    size = size, mtime = mtime,
    notice = notice, parts = { { type = "text", text = body } } }
end

local function _load_text_part(raw_path, path, mtime, size)
  local max_bytes = Attachments.MAX_DOCUMENT_CHARS * 4 + 4
  local raw, err = _read_prefix(path, max_bytes)
  if not raw then return nil, raw_path .. ": " .. tostring(err) end
  if raw:find("\0", 1, true) then
    return nil, raw_path .. ": unsupported binary file "
      .. "(only images, text files and PDFs can be attached)"
  end
  if not _valid_utf8(raw) then
    local fixed
    if #raw == max_bytes then
      for drop = 1, 3 do
        local cut = raw:sub(1, #raw - drop)
        if _valid_utf8(cut) then fixed = cut; break end
      end
    end
    raw = fixed
    if not raw then
      return nil, raw_path .. ": not valid UTF-8 text (use an image or a PDF)"
    end
  end
  local text, truncated = _utf8_truncate(raw, Attachments.MAX_DOCUMENT_CHARS)
  return _document_part(raw_path, path, text, truncated, "text", mtime, size)
end

local function _load_pdf_part(raw_path, path, mtime, size)
  local out, err = Attachments._run_pdftotext(path)
  if not out then return nil, raw_path .. ": " .. tostring(err) end
  if not _valid_utf8(out) then
    return nil, raw_path .. ": PDF text is not valid UTF-8"
  end
  local text, truncated = _utf8_truncate(out, Attachments.MAX_DOCUMENT_CHARS)
  return _document_part(raw_path, path, text, truncated, "pdf text", mtime, size)
end

function Attachments._load_one(raw_path, cwd)
  local path = Attachments.resolve_path(raw_path, cwd)
  if not path then return nil, raw_path .. ": invalid path" end
  local mtime, size, serr = Attachments._stat(path)
  if not mtime then return nil, raw_path .. ": " .. tostring(serr) end
  local head, rerr = _read_prefix(path, SNIFF_BYTES)
  if not head then return nil, raw_path .. ": " .. tostring(rerr) end
  local mime = _image_mime(head)
  if mime then return _load_image_part(raw_path, path, mime, mtime, size) end
  if head:sub(1, 5) == "%PDF-" then return _load_pdf_part(raw_path, path, mtime, size) end
  if head:find("\0", 1, true) then
    return nil, raw_path .. ": unsupported binary file "
      .. "(only images, text files and PDFs can be attached)"
  end
  return _load_text_part(raw_path, path, mtime, size)
end

function Attachments.load(paths, cwd)
  local loaded = {}
  for _, raw in ipairs(paths or {}) do
    local item, err = Attachments._load_one(raw, cwd)
    if not item then return nil, err end
    loaded[#loaded + 1] = item
  end
  return loaded
end

function Attachments.load_image(raw_path, cwd, display)
  local path = Attachments.resolve_path(raw_path, cwd)
  if not path then return nil, raw_path .. ": invalid path" end
  local mtime, size, serr = Attachments._stat(path)
  if not mtime then return nil, raw_path .. ": " .. tostring(serr) end
  local head, rerr = _read_prefix(path, SNIFF_BYTES)
  if not head then return nil, raw_path .. ": " .. tostring(rerr) end
  local mime = _image_mime(head)
  if not mime then
    return nil, (display or raw_path)
      .. " is not an image file (PNG, JPEG, GIF and WebP are supported)"
  end
  local item, err = _load_image_part(raw_path, path, mime, mtime, size)
  if not item then return nil, err end
  if display and display ~= item.raw_path then
    return {
      raw_path = display,
      path = item.path,
      kind = item.kind,
      mime = item.mime,
      size = item.size,
      mtime = item.mtime,
      notice = _replace_once(item.notice, item.raw_path, display),
      parts = item.parts,
    }
  end
  return item
end

function Attachments.default_question(items)
  local images, docs = 0, 0
  for _, item in ipairs(items or {}) do
    if item.kind == "image" then images = images + 1 else docs = docs + 1 end
  end
  if images > 0 and docs > 0 then return "Describe the attached files." end
  if images > 0 then
    return images == 1 and "Describe the attached image."
      or "Describe the attached images."
  end
  return docs == 1 and "Summarize the attached document."
    or "Summarize the attached documents."
end

local function _read_token(text)
  if text:sub(1, 1) ~= "@" then return nil, 0 end
  local i = 2
  local quote = text:sub(i, i)
  if quote == '"' or quote == "'" then
    i = i + 1
    local chars = {}
    while i <= #text do
      local ch = text:sub(i, i)
      if ch == "\\" and i < #text then
        chars[#chars + 1] = text:sub(i + 1, i + 1)
        i = i + 2
      elseif ch == quote then
        return table.concat(chars), i
      else
        chars[#chars + 1] = ch
        i = i + 1
      end
    end
    return table.concat(chars), i
  end
  local start = i
  while i <= #text and not text:sub(i, i):match("%s") do i = i + 1 end
  local token = text:sub(start, i - 1)
  if token == "" then return nil, 0 end
  return token, i - 1
end

function Attachments.parse_prefix(text)
  local paths = {}
  local rest = tostring(text or ""):gsub("^%s+", "")
  while rest:sub(1, 1) == "@" do
    local token, consumed = _read_token(rest)
    if not token then break end
    paths[#paths + 1] = token
    rest = rest:sub(consumed + 1):gsub("^%s+", "")
  end
  return paths, rest
end

function Attachments.prepare_input(text, cwd, vision_enabled)
  local paths, question = Attachments.parse_prefix(text)
  if #paths == 0 then
    return { question = text, attachment_parts = nil, notices = {} }
  end
  local loaded, err = Attachments.load(paths, cwd)
  if not loaded then return nil, err end
  if not vision_enabled then
    for _, item in ipairs(loaded) do
      if item.kind == "image" then
        return nil, "image attachments are disabled: this profile does not "
          .. "report image input support — set `vision = true` to enable them"
      end
    end
  end
  if question == "" then question = Attachments.default_question(loaded) end
  local parts, notices = {}, {}
  for _, item in ipairs(loaded) do
    for _, part in ipairs(item.parts) do parts[#parts + 1] = part end
    notices[#notices + 1] = item.notice
  end
  return { question = question, attachment_parts = parts, notices = notices }
end

function Attachments.hydrate_reference(meta)
  if type(meta) ~= "table" or type(meta.path) ~= "string" then
    return nil, "missing metadata"
  end
  local mtime, size, err = Attachments._stat(meta.path)
  if not mtime then return nil, err or "missing" end
  if meta.size ~= nil and size ~= meta.size then return nil, "changed" end
  if meta.mtime ~= nil and mtime ~= meta.mtime then return nil, "changed" end
  local head, herr = _read_prefix(meta.path, SNIFF_BYTES)
  if not head then return nil, herr or "unreadable" end
  local mime = _image_mime(head)
  if not mime then return nil, "changed" end
  if meta.mime and mime ~= meta.mime then return nil, "changed" end
  if size and size > Attachments.MAX_IMAGE_BYTES then return nil, "too large" end
  local data, derr = _read_all(meta.path)
  if not data then return nil, derr or "unreadable" end
  if #data > Attachments.MAX_IMAGE_BYTES then return nil, "too large" end
  return "data:" .. mime .. ";base64," .. _base64_encode(data)
end

return Attachments
