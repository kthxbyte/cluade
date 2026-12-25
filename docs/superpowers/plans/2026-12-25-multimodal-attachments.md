# Multimodal Attachments Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add `@path` prompt attachments, endpoint vision/context probing, a vision-gated `view_image` tool, content-aware token/compaction/title handling, and lightweight session attachment persistence to cluade.

**Architecture:** Three small pure-Lua modules (`content.lua`, `attachments.lua`, `capabilities.lua`) own content-part helpers, file loading/encoding, and `/models` probing. In-memory and wire messages use standard OpenAI content parts; `provider.lua` strips internal attachment metadata before sending, `agent.lua` handles token/compaction/injection logic, and `store.lua` stores image references and rehydrates them on load.

**Tech Stack:** Lua 5.1, stdlib only; shell out to existing `curl`, `stat`, `pdftotext`, `timeout`, `readlink` with test seams.

---

### Task 1: Content-part helpers

**Files:**
- Create: `content.lua`
- Test: `tests/test_content.lua`

- [ ] **Step 1: Write the failing test**

Create `tests/test_content.lua`:

```lua
package.path = "./?.lua;./?/init.lua;" .. package.path
local C = require("content")

local fail = 0
local function ok(cond, msg)
  if cond then print("  ok  - " .. msg) else print("  FAIL- " .. msg); fail = fail + 1 end
end

ok(C.text_of("hello") == "hello", "string content passes through")
ok(C.text_of(nil) == "", "nil content is empty")
ok(C.text_of(42) == "42", "scalar content is stringified")
local parts = {
  { type = "text", text = "look" },
  { type = "image_url", image_url = { url = "data:image/png;base64,AAAA" } },
  { type = "text", text = "now" },
}
local text = C.text_of(parts)
ok(text == "look\n[image attached]\nnow", "parts join text and image placeholders")
ok(not text:find("AAAA", 1, true), "text_of never copies a data URL")
ok(C.text_of({ { type = "audio_url" }, { type = "file" }, { type = "weird" } })
  == "[audio attached]\n[file attached]\n[attached content]", "media and unknown placeholders")
ok(C.text_of({ "a", { type = "text", text = "" }, "b" }) == "a\nb",
  "empty text pieces are dropped")
ok(C.text_only(parts) == "look\nnow", "text_only ignores image parts")
ok(C.text_only("plain") == "plain", "text_only accepts strings")
ok(C.image_count(parts) == 1, "image_count counts image parts")
ok(C.image_count("plain") == 0 and C.image_count(nil) == 0,
  "image_count on non-parts is zero")
ok(C.image_count({ { type = "image" }, { type = "input_image" }, { type = "text" } }) == 2,
  "all image part types count")
ok(C.has_image(parts) == true and C.has_image("x") == false, "has_image")

if fail == 0 then print("\nALL PASS") else print("\n" .. fail .. " FAILED"); os.exit(1) end
```

- [ ] **Step 2: Run the test to verify it fails**

Run: `lua5.1 tests/test_content.lua`
Expected: exit non-zero with a module-not-found error for `content`.

- [ ] **Step 3: Implement `content.lua`**

```lua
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
```

- [ ] **Step 4: Run the test to verify it passes**

Run: `lua5.1 tests/test_content.lua`
Expected: `ALL PASS`.

- [ ] **Step 5: Commit**

```bash
git add content.lua tests/test_content.lua
git commit -m "Add content-part helpers"
```

---

### Task 2: Attachment parsing, loading and encoding

**Files:**
- Create: `attachments.lua`
- Test: `tests/test_attachments.lua`

- [ ] **Step 1: Write the failing test**

Create `tests/test_attachments.lua`:

```lua
package.path = "./?.lua;./?/init.lua;" .. package.path
local A = require("attachments")

local fail = 0
local function ok(cond, msg)
  if cond then print("  ok  - " .. msg) else print("  FAIL- " .. msg); fail = fail + 1 end
end

local tmp = os.tmpname(); os.remove(tmp); os.execute("mkdir -p '" .. tmp .. "'")
local function write(name, data)
  local path = tmp .. "/" .. name
  local f = assert(io.open(path, "wb")); f:write(data); f:close()
  return path
end

local paths, rest = A.parse_prefix('@"my file.txt" @other.png explain this')
ok(#paths == 2 and paths[1] == "my file.txt" and paths[2] == "other.png",
  "quoted and bare leading attachments parse")
ok(rest == "explain this", "question text remains")
local p0, r0 = A.parse_prefix("what about @file later")
ok(#p0 == 0 and r0 == "what about @file later", "non-leading @ stays in question")

ok(A._base64_encode("Man") == "TWFu", "base64 known vector")
ok(A._base64_encode("Ma") == "TWE=", "base64 one padding")
ok(A._base64_encode("M") == "TQ==", "base64 two padding")

local txt = write("note.txt", "hello document")
local text_att = assert(A._load_one(txt, tmp))
ok(text_att.kind == "document" and text_att.parts[1].type == "text",
  "text file becomes a text part")
ok(text_att.parts[1].text:find("[attached document: note.txt]\nhello document", 1, true),
  "text body carries document marker")

local png = write("dot.png", string.char(137, 80, 78, 71, 13, 10, 26, 10) .. "abc")
local img = assert(A._load_one(png, tmp))
ok(img.kind == "image" and img.mime == "image/png", "PNG signature detected")
ok(img.parts[1].type == "image_url"
  and img.parts[1].image_url.url:find("^data:image/png;base64,", 1) ~= nil,
  "image becomes a data URL part")
ok(type(img.parts[1].cluade_attachment) == "table"
  and img.parts[1].cluade_attachment.path == png, "image part carries metadata")

local bad, berr = A._load_one(write("bin.dat", "abc\0def"), tmp)
ok(bad == nil and tostring(berr):find("unsupported binary", 1, true) ~= nil,
  "NUL binary is rejected")

local pdf = write("doc.pdf", "%PDF-1.4\nfake")
local real_pdf = A._run_pdftotext
A._run_pdftotext = function(path) return "pdf words " .. path:match("doc%.pdf$") end
local pdf_att, perr = A._load_one(pdf, tmp)
A._run_pdftotext = real_pdf
ok(pdf_att and pdf_att.mime == "application/pdf", "PDF loads via pdftotext seam")
ok(pdf_att and pdf_att.parts[1].text:find("pdf words doc.pdf", 1, true) ~= nil,
  "PDF text is embedded")
A._run_pdftotext = function() return nil, "PDF support requires `pdftotext`" end
local pdf_bad, pdf_err = A._load_one(pdf, tmp)
A._run_pdftotext = real_pdf
ok(pdf_bad == nil and tostring(pdf_err):find("pdftotext", 1, true) ~= nil,
  "missing PDF tool is an attachment error")

local big = write("big.txt", string.rep("a", 40005))
local big_att = assert(A._load_one(big, tmp))
ok(big_att.parts[1].text:find("truncated at 40000 characters", 1, true) ~= nil,
  "documents truncate at 40000 characters")

local img_path = write("tiny.png", string.char(137, 80, 78, 71, 13, 10, 26, 10) .. "x")
local prep_bad, err = A.prepare_input("@tiny.png describe", tmp, false)
ok(prep_bad == nil and tostring(err):find("vision = true", 1, true) ~= nil,
  "image attachment requires vision")
local prep = assert(A.prepare_input("@tiny.png", tmp, true))
ok(#prep.attachment_parts == 1 and prep.question == "Describe the attached image.",
  "default question for an image")
local prep_doc = assert(A.prepare_input("@note.txt summarize", tmp, false))
ok(prep_doc.question == "summarize" and #prep_doc.attachment_parts == 1,
  "documents work without vision")

local notimg, nerr = A.load_image(txt, tmp)
ok(notimg == nil and tostring(nerr):find("not an image", 1, true) ~= nil,
  "load_image rejects non-images")

local loaded = assert(A.load({ txt }, tmp))
ok(#loaded == 1 and loaded[1].kind == "document", "load resolves relative paths")
local ref_meta = { path = png, mime = "image/png", size = img.size, mtime = img.mtime }
local url, rerr = A.hydrate_reference(ref_meta)
ok(url and url:find("^data:image/png;base64,", 1) ~= nil, "hydrate_reference rebuilds data URL")
local _, changed = A.hydrate_reference({ path = png, mime = "image/png", size = 1, mtime = img.mtime })
ok(changed == "changed", "changed size is detected")
local _, missing = A.hydrate_reference({ path = tmp .. "/nope.png", mime = "image/png" })
ok(missing == "no such file", "missing file is detected")

os.execute("rm -rf '" .. tmp .. "'")
if fail == 0 then print("\nALL PASS") else print("\n" .. fail .. " FAILED"); os.exit(1) end
```

- [ ] **Step 2: Run the test to verify it fails**

Run: `lua5.1 tests/test_attachments.lua`
Expected: exit non-zero with module-not-found for `attachments`.

- [ ] **Step 3: Implement `attachments.lua`**

```lua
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
    local nl = cut:match(".*()\n")
    if nl and nl > 0 then cut = cut:sub(1, nl - 1) end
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
  if data == nil then return nil, "cannot read file" end
  return data
end

local function _read_all(path)
  local f, err = io.open(path, "rb")
  if not f then return nil, err or "cannot read file" end
  local data = f:read("*a")
  f:close()
  if data == nil then return nil, "cannot read file" end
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

function Attachments.resolve_path(raw, cwd)
  if type(raw) ~= "string" or raw == "" then return nil end
  if raw == "~" then
    raw = os.getenv("HOME") or raw
  elseif raw:sub(1, 2) == "~/" then
    raw = (os.getenv("HOME") or "~") .. raw:sub(2)
  end
  local p = raw
  if p:sub(1, 1) ~= "/" then p = tostring(cwd or ".") .. "/" .. p end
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

function Attachments._canonical(path)
  local f = io.popen("readlink -f " .. _shell_escape(path) .. " 2>/dev/null")
  if not f then return path end
  local out = f:read("*l")
  f:close()
  if out and #out > 0 then return out end
  return path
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

local function _load_image_part(raw_path, path, mime)
  local mtime, size, err = Attachments._stat(path)
  if not mtime then return nil, raw_path .. ": " .. tostring(err) end
  if size > Attachments.MAX_IMAGE_BYTES then
    return nil, raw_path .. ": image is " .. _format_size(size)
      .. ", over the " .. _format_size(Attachments.MAX_IMAGE_BYTES) .. " limit"
  end
  local data, rerr = _read_all(path)
  if not data then return nil, raw_path .. ": " .. tostring(rerr) end
  if #data > Attachments.MAX_IMAGE_BYTES then
    return nil, raw_path .. ": image is " .. _format_size(#data)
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
  local f = io.popen("( " .. cmd .. "\n) 2>&1; printf '\\n__PDF_EXIT__%s' \"$?\"")
  if not f then return nil, "pdftotext failed to execute" end
  local out = f:read("*a") or ""
  f:close()
  local code = out:match("__PDF_EXIT__(%d+)%s*$")
  out = out:gsub("\n?__PDF_EXIT__%d+%s*$", "")
  if code ~= "0" then
    local detail = out:gsub("^%s+", ""):gsub("%s+$", "")
    if #detail > 300 then detail = detail:sub(1, 300) end
    return nil, "pdftotext failed (" .. tostring(code) .. ")"
      .. (detail ~= "" and (": " .. detail) or "")
  end
  return out
end

local function _document_part(raw_path, path, text, truncated, kind_label)
  local body = "[attached document: " .. (path:match("([^/]+)$") or path) .. "]\n" .. text
  if truncated then
    body = body .. "\n... [truncated at " .. Attachments.MAX_DOCUMENT_CHARS .. " characters]"
  end
  local notice = raw_path .. " (" .. kind_label .. ", " .. _utf8_count(text) .. " chars)"
  return { raw_path = raw_path, path = path, kind = "document",
    mime = kind_label == "pdf text" and "application/pdf" or "text/plain",
    notice = notice, parts = { { type = "text", text = body } } }
end

local function _load_text_part(raw_path, path)
  local max_bytes = Attachments.MAX_DOCUMENT_CHARS * 4 + 4
  local raw, err = _read_prefix(path, max_bytes)
  if not raw then return nil, raw_path .. ": " .. tostring(err) end
  if raw:sub(1, SNIFF_BYTES):find("\0", 1, true) then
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
  return _document_part(raw_path, path, text, truncated, "text")
end

local function _load_pdf_part(raw_path, path)
  local out, err = Attachments._run_pdftotext(path)
  if not out then return nil, raw_path .. ": " .. tostring(err) end
  local text, truncated = _utf8_truncate(out, Attachments.MAX_DOCUMENT_CHARS)
  return _document_part(raw_path, path, text, truncated, "pdf text")
end

function Attachments._load_one(raw_path, cwd)
  local path = Attachments.resolve_path(raw_path, cwd)
  if not path then return nil, raw_path .. ": invalid path" end
  local mtime, size, serr = Attachments._stat(path)
  if not mtime then return nil, raw_path .. ": " .. tostring(serr) end
  local head, rerr = _read_prefix(path, SNIFF_BYTES)
  if not head then return nil, raw_path .. ": " .. tostring(rerr) end
  local mime = _image_mime(head)
  if mime then return _load_image_part(raw_path, path, mime) end
  if head:sub(1, 5) == "%PDF-" then return _load_pdf_part(raw_path, path) end
  if head:find("\0", 1, true) then
    return nil, raw_path .. ": unsupported binary file "
      .. "(only images, text files and PDFs can be attached)"
  end
  return _load_text_part(raw_path, path)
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
  local item, err = Attachments._load_one(raw_path, cwd)
  if not item then return nil, err end
  if item.kind ~= "image" then
    return nil, (display or raw_path)
      .. " is not an image file (PNG, JPEG, GIF and WebP are supported)"
  end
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
```

- [ ] **Step 4: Run the test to verify it passes**

Run: `lua5.1 tests/test_attachments.lua`
Expected: `ALL PASS`.

- [ ] **Step 5: Commit**

```bash
git add attachments.lua tests/test_attachments.lua
git commit -m "Add attachment loading, encoding and prompt parsing"
```

---

### Task 3: Capability probing and config explicitness

**Files:**
- Create: `capabilities.lua`
- Modify: `store.lua`
- Test: `tests/test_capabilities.lua`

- [ ] **Step 1: Write the failing test**

Create `tests/test_capabilities.lua`:

```lua
package.path = "./?.lua;./?/init.lua;" .. package.path
local Capabilities = require("capabilities")
local Store = require("store")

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

if fail == 0 then print("\nALL PASS") else print("\n" .. fail .. " FAILED"); os.exit(1) end
```

- [ ] **Step 2: Run the test to verify it fails**

Run: `lua5.1 tests/test_capabilities.lua`
Expected: exit non-zero with module-not-found for `capabilities` (or failed assertions).

- [ ] **Step 3: Implement `capabilities.lua`**

```lua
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
  if config.api_key and #config.api_key > 0 then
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
    config._vision_explicit = config.vision ~= nil
  end
  if config._context_limit_explicit == nil then
    config._context_limit_explicit = config.context_limit ~= nil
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
```

- [ ] **Step 4: Modify `store.lua` config loading/saving**

At the top of `store.lua`, add:

```lua
local Content = require("content")
local Attachments = require("attachments")
```

In `Store.load_config`, remove the default line `context_limit = 200000,` from `defaults`. Before the home config read, add:

```lua
  local explicit = { vision = false, context_limit = false }
  local function _note_explicit(parsed)
    if type(parsed) == "table" then
      if parsed.vision ~= nil then explicit.vision = true end
      if parsed.context_limit ~= nil then explicit.context_limit = true end
    end
  end
```

In both home and project config branches, call `_note_explicit(parsed)` before `_merge_config(defaults, parsed)`. Before `return defaults`, add:

```lua
  defaults._vision_explicit = explicit.vision
  defaults._context_limit_explicit = explicit.context_limit
```

Add `"vision"` to `CONFIG_KEYS` next to `"context_limit"`, and replace `Store.save_config` with:

```lua
local function _explicit_value(config, key)
  if key == "vision" and config._vision_explicit == false then return nil end
  if key == "context_limit" and config._context_limit_explicit == false then return nil end
  return config[key]
end

function Store.save_config(home, config)
  local out = {}
  for _, k in ipairs(CONFIG_KEYS) do
    local value = _explicit_value(config, k)
    if value ~= nil then out[k] = value end
  end
  return _write_file(home .. "/.cluade/config.json", json.encode(out) .. "\n")
end
```

- [ ] **Step 5: Run the test to verify it passes**

Run: `lua5.1 tests/test_capabilities.lua`
Expected: `ALL PASS`.

- [ ] **Step 6: Commit**

```bash
git add capabilities.lua store.lua tests/test_capabilities.lua
git commit -m "Add endpoint vision and context-window capability probing"
```

---

### Task 4: Session attachment references and content-aware store lookups

**Files:**
- Modify: `store.lua`
- Test: `tests/test_multimodal_session.lua`

- [ ] **Step 1: Write the failing test**

Create `tests/test_multimodal_session.lua`:

```lua
package.path = "./?.lua;./?/init.lua;" .. package.path
local Store = require("store")
local A = require("attachments")

local fail = 0
local function ok(cond, msg)
  if cond then print("  ok  - " .. msg) else print("  FAIL- " .. msg); fail = fail + 1 end
end

local tmp = os.tmpname(); os.remove(tmp); os.execute("mkdir -p '" .. tmp .. "/sessions'")
local png_path = tmp .. "/pic.png"
local png = string.char(137, 80, 78, 71, 13, 10, 26, 10) .. "image-bytes"
local f = assert(io.open(png_path, "wb")); f:write(png); f:close()
local mtime, size = A._stat(png_path)
local data_url = "data:image/png;base64," .. A._base64_encode(png)
local part = {
  type = "image_url",
  image_url = { url = data_url },
  cluade_attachment = { path = png_path, mime = "image/png", size = size, mtime = mtime },
}
local session = Store.new_session_data(tmp)
session.id = "mm"
session.messages = {
  { role = "system", content = "sys" },
  { role = "user", content = { { type = "text", text = "look at this" }, part } },
  { role = "assistant", content = "I see it" },
}
assert(Store.save_session(tmp .. "/sessions", session.id, session))
ok(session.messages[2].content[2].image_url.url == data_url,
  "save does not mutate the live session")
local listed = Store.list_sessions(tmp .. "/sessions")
local raw = listed[1]
ok(raw and raw.title == "look at this", "title fallback uses the text part")
local file = assert(io.open(tmp .. "/sessions/mm.json", "r"))
local body = file:read("*a"); file:close()
ok(not body:find(A._base64_encode(png), 1, true), "session JSON stores no image base64")
ok(body:find('"cluade_attachment"', 1, true) ~= nil, "session JSON keeps metadata")

local loaded = assert(Store.load_session(tmp .. "/sessions", "mm"))
ok(loaded.messages[2].content[2].image_url.url == data_url,
  "load rehydrates the image data URL")
ok(loaded.attachment_warnings == nil, "valid rehydrate has no warnings")

local missing = Store.new_session_data(tmp)
missing.id = "gone"
missing.messages = { { role = "user", content = {
  { type = "text", text = "photo" },
  { type = "image_url", image_url = { url = "" },
    cluade_attachment = { path = tmp .. "/gone.png", mime = "image/png", size = 1, mtime = 1 } },
} } }
assert(Store.save_session(tmp .. "/sessions", missing.id, missing))
local gone = assert(Store.load_session(tmp .. "/sessions", "gone"))
local gone_part = gone.messages[1].content[2]
ok(gone_part.type == "text" and gone_part.text:find("image unavailable", 1, true) ~= nil,
  "missing image becomes a text placeholder")
ok(type(gone.attachment_warnings) == "table" and #gone.attachment_warnings == 1,
  "missing image records a warning")

local f2 = assert(io.open(png_path, "ab")); f2:write("more"); f2:close()
local changed = Store.new_session_data(tmp)
changed.id = "changed"
changed.messages = { { role = "user", content = {
  { type = "text", text = "changed photo" },
  { type = "image_url", image_url = { url = data_url },
    cluade_attachment = { path = png_path, mime = "image/png", size = size, mtime = mtime } },
} } }
assert(Store.save_session(tmp .. "/sessions", changed.id, changed))
local reloaded = assert(Store.load_session(tmp .. "/sessions", "changed"))
local changed_part = reloaded.messages[1].content[2]
ok(changed_part.type == "text" and changed_part.text:find("changed", 1, true) ~= nil,
  "changed file is not rehydrated")
ok(type(reloaded.attachment_warnings) == "table" and #reloaded.attachment_warnings == 1,
  "changed file records a warning")

local hits = Store.search_sessions(tmp .. "/sessions", "I see it", 5)
local found = false
for _, hit in ipairs(hits) do if hit.id == "mm" then found = true end end
ok(found, "search finds text turns of multimodal sessions")
ok(#Store.search_sessions(tmp .. "/sessions", "data:image", 5) == 0,
  "search never matches image payloads")

os.execute("rm -rf '" .. tmp .. "'")
if fail == 0 then print("\nALL PASS") else print("\n" .. fail .. " FAILED"); os.exit(1) end
```

- [ ] **Step 2: Run the test to verify it fails**

Run: `lua5.1 tests/test_multimodal_session.lua`
Expected: fail on image persistence/title/content assertions.

- [ ] **Step 3: Implement persistence and content-aware store helpers in `store.lua`**

Add after `_merge_config` / before `load_session`:

```lua
local function _deep_copy(value)
  if type(value) ~= "table" then return value end
  local out = {}
  for k, v in pairs(value) do out[k] = _deep_copy(v) end
  return out
end

local function _storable_session(data)
  local out = {}
  for k, v in pairs(data) do
    if k ~= "attachment_warnings" then out[k] = _deep_copy(v) end
  end
  for _, m in ipairs(out.messages or {}) do
    if type(m) == "table" and type(m.content) == "table" then
      for _, part in ipairs(m.content) do
        if type(part) == "table" and part.type == "image_url"
          and type(part.cluade_attachment) == "table" then
          if type(part.image_url) ~= "table" then part.image_url = {} end
          part.image_url.url = ""
        end
      end
    end
  end
  return out
end

local function _hydrate_messages(messages)
  local warnings = {}
  for _, m in ipairs(messages or {}) do
    if type(m) == "table" and type(m.content) == "table" then
      local hydrated = {}
      for _, part in ipairs(m.content) do
        if type(part) == "table" and part.type == "image_url"
          and type(part.cluade_attachment) == "table" then
          local url, err = Attachments.hydrate_reference(part.cluade_attachment)
          if url then
            local copy = _deep_copy(part)
            if type(copy.image_url) ~= "table" then copy.image_url = {} end
            copy.image_url.url = url
            hydrated[#hydrated + 1] = copy
          else
            local path = tostring(part.cluade_attachment.path or "?")
            hydrated[#hydrated + 1] = {
              type = "text",
              text = "[image unavailable: " .. path .. " (" .. tostring(err) .. ")]",
            }
            warnings[#warnings + 1] = "image unavailable: " .. path
              .. " (" .. tostring(err) .. ")"
          end
        else
          hydrated[#hydrated + 1] = part
        end
      end
      m.content = hydrated
    end
  end
  return warnings
end
```

Replace `Store.load_session` with:

```lua
function Store.load_session(sessions_dir, id)
  local path = sessions_dir .. "/" .. id .. ".json"
  local raw = _read_file(path)
  if not raw then return nil, "session not found: " .. id end
  local ok, parsed = pcall(json.decode, raw)
  if not ok then return nil, "corrupt session: " .. parsed end
  if type(parsed.messages) == "table" then
    parsed.messages = Store.repair_tool_history(parsed.messages)
    local warnings = _hydrate_messages(parsed.messages)
    if #warnings > 0 then parsed.attachment_warnings = warnings end
  end
  return parsed
end
```

Replace `Store.save_session` body encoding with:

```lua
function Store.save_session(sessions_dir, id, data)
  _mkdir(sessions_dir)
  local path = sessions_dir .. "/" .. id .. ".json"
  local body = json.encode(_storable_session(data))
  return _write_file(path, body)
end
```

Replace `Store.title_snippet` with:

```lua
function Store.title_snippet(text)
  local value = Content.text_of(text)
  if value == "" then return nil end
  local line = (value:match("^[^\n]*") or ""):gsub("^%s+", ""):gsub("%s+$", "")
  if #line == 0 then return nil end
  if #line > 50 then line = line:sub(1, 50) .. "..." end
  return line
end
```

In `Store.search_sessions`, replace the `content` lookup block with:

```lua
          local content = (m.role == "user" or m.role == "assistant") and m.content
          if content ~= nil then
            local text = Content.text_only(content)
            local pos = text:lower():find(needle, 1, true)
            if pos then
              local from = math.max(1, pos - 60)
              local to = math.min(#text, pos + #query + 60)
              snippet = text:sub(from, to):gsub("%s+", " ")
              role = m.role
              break
            end
          end
```

- [ ] **Step 4: Run the test to verify it passes**

Run: `lua5.1 tests/test_multimodal_session.lua`
Expected: `ALL PASS`.

- [ ] **Step 5: Commit**

```bash
git add store.lua tests/test_multimodal_session.lua
git commit -m "Persist image references and rehydrate session attachments"
```

---

### Task 5: `view_image` tool and provider metadata sanitization

**Files:**
- Modify: `tools.lua`
- Modify: `provider.lua`
- Test: `tests/test_multimodal_tools.lua`

- [ ] **Step 1: Write the failing test**

Create `tests/test_multimodal_tools.lua`:

```lua
package.path = "./?.lua;./?/init.lua;" .. package.path
local Tools = require("tools")
local Provider = require("provider")

local fail = 0
local function ok(cond, msg)
  if cond then print("  ok  - " .. msg) else print("  FAIL- " .. msg); fail = fail + 1 end
end

local tmp = os.tmpname(); os.remove(tmp); os.execute("mkdir -p '" .. tmp .. "'")
local png = tmp .. "/pic.png"
local f = assert(io.open(png, "wb"))
f:write(string.char(137, 80, 78, 71, 13, 10, 26, 10) .. "abc"); f:close()
local txt = tmp .. "/note.txt"
local tf = assert(io.open(txt, "wb")); tf:write("plain text"); tf:close()

local defs = Tools.get_definitions({ "view_image" })
ok(#defs == 1 and defs[1]["function"].name == "view_image", "view_image has a definition")
ok(Tools.get_permission("view_image") == "allow", "view_image permission is allow")

local result = Tools.execute(tmp, "view_image", { path = "pic.png" })
ok(result.status == "ok" and result.output:find("attached image", 1, true) ~= nil,
  "view_image loads an image inside cwd")
ok(type(result.attachments) == "table" and #result.attachments == 1
  and result.attachments[1].type == "image_url"
  and type(result.attachments[1].cluade_attachment) == "table",
  "view_image returns image part metadata")
local outside = Tools.execute(tmp, "view_image", { path = "../outside.png" })
ok(outside.status == "error" and outside.error:find("escapes", 1, true) ~= nil,
  "view_image rejects paths outside cwd")
local not_image = Tools.execute(tmp, "view_image", { path = "note.txt" })
ok(not_image.status == "error" and not_image.error:find("not an image", 1, true) ~= nil,
  "view_image rejects non-images")
local missing = Tools.execute(tmp, "view_image", { path = "nope.png" })
ok(missing.status == "error", "view_image reports missing files as tool errors")

local messages = {
  { role = "user", content = {
    { type = "text", text = "hi" },
    { type = "image_url",
      image_url = { url = "data:image/png;base64,AAAA" },
      cluade_attachment = { path = png, mime = "image/png", size = 1, mtime = 1 } },
  } },
  { role = "assistant", content = "ok" },
}
local wire = Provider._sanitize_messages(messages)
ok(wire[1].content[2].cluade_attachment == nil, "provider strips attachment metadata")
ok(wire[1].content[2].image_url.url == "data:image/png;base64,AAAA",
  "provider keeps the image_url payload")
ok(messages[1].content[2].cluade_attachment ~= nil, "sanitize does not mutate live messages")
ok(wire[1].content[1].text == "hi" and wire[2].content == "ok",
  "text and string messages pass through")

os.execute("rm -rf '" .. tmp .. "'")
if fail == 0 then print("\nALL PASS") else print("\n" .. fail .. " FAILED"); os.exit(1) end
```

- [ ] **Step 2: Run the test to verify it fails**

Run: `lua5.1 tests/test_multimodal_tools.lua`
Expected: fail (view_image missing, sanitize missing).

- [ ] **Step 3: Implement in `tools.lua`**

Add at top after existing requires:

```lua
local Attachments = require("attachments")
```

Add `DEFS.view_image` after `DEFS.read`:

```lua
DEFS.view_image = {
  type = "function",
  ["function"] = {
    name = "view_image",
    description = "Load a local image file (PNG, JPEG, GIF or WebP) so you can see it on the next turn. Use this to inspect screenshots, diagrams or photos.",
    parameters = {
      type = "object",
      properties = {
        path = { type = "string", description = "Path to the image file, absolute or relative to the working directory" },
      },
      required = { "path" },
    },
  },
}
```

Add `view_image = "allow",` to `DEFAULT_PERMISSIONS`.

Add before `Tools.execute_read`:

```lua
function Tools.execute_view_image(cwd, params)
  local raw = params and params.path
  if type(raw) ~= "string" or raw == "" then
    return ({ status = "error", error = "missing required param: path" }), 0
  end
  local resolved = Attachments.resolve_path(raw, cwd)
  if not resolved then
    return ({ status = "error", error = "invalid path: " .. raw }), 0
  end
  local cwd_canon = Attachments._canonical(cwd)
  local path_canon = Attachments._canonical(resolved)
  if path_canon ~= cwd_canon
    and path_canon:sub(1, #cwd_canon + 1) ~= cwd_canon .. "/" then
    return ({ status = "error", error = "path escapes the current working directory: " .. raw }), 0
  end
  local attachment, err = Attachments.load_image(raw, cwd, raw)
  if not attachment then
    return ({ status = "error", error = "cannot attach image: " .. tostring(err) }), 0
  end
  local text = "attached image " .. attachment.notice
  return ({ status = "ok", output = text, attachments = { attachment.parts[1] } }),
    math.floor(#text / 3.5)
end
```

Add `view_image = Tools.execute_view_image,` to `EXECUTORS`.

- [ ] **Step 4: Implement sanitization in `provider.lua`**

Add before `HttpProvider:chat`:

```lua
local function _sanitize_part(part)
  if type(part) ~= "table" or part.cluade_attachment == nil then return part end
  local copy = {}
  for k, v in pairs(part) do
    if k ~= "cluade_attachment" then
      if type(v) == "table" then
        local nested = {}
        for nk, nv in pairs(v) do nested[nk] = nv end
        copy[k] = nested
      else
        copy[k] = v
      end
    end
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
```

In `HttpProvider:chat`, change the body creation so messages are sanitized after the thinking block:

```lua
  local body = { model = self._config.model }
  if tools and #tools > 0 then
    body.tools = tools
    body.tool_choice = "auto"
  end
  if self._config.thinking ~= false and options.thinking ~= false then
    body.thinking = { type = "enabled" }
    body.reasoning_effort = self._config.reasoning_effort or "max"
    HttpProvider._ensure_reasoning(messages)
  end
  if options.temperature then body.temperature = options.temperature end
  if options.max_tokens then body.max_tokens = options.max_tokens end
  body.messages = HttpProvider._sanitize_messages(messages)
```

- [ ] **Step 5: Run the test to verify it passes**

Run: `lua5.1 tests/test_multimodal_tools.lua`
Expected: `ALL PASS`.

- [ ] **Step 6: Commit**

```bash
git add tools.lua provider.lua tests/test_multimodal_tools.lua
git commit -m "Add view_image tool and strip attachment metadata before requests"
```

---

### Task 6: Agent multimodal message flow, gating, tokens and compaction

**Files:**
- Modify: `agent.lua`
- Test: `tests/test_multimodal_agent.lua`

- [ ] **Step 1: Write the failing test**

Create `tests/test_multimodal_agent.lua`:

```lua
package.path = "./?.lua;./?/init.lua;" .. package.path

local fail = 0
local function ok(cond, msg)
  if cond then print("  ok  - " .. msg) else print("  FAIL- " .. msg); fail = fail + 1 end
end
local function has(list, value)
  for _, item in ipairs(list) do if item == value then return true end end
  return false
end

local tmp = os.tmpname(); os.remove(tmp); os.execute("mkdir -p '" .. tmp .. "'")
local png_path = tmp .. "/pic.png"
local f = assert(io.open(png_path, "wb"))
f:write(string.char(137, 80, 78, 71, 13, 10, 26, 10) .. "pixels"); f:close()
local A = require("attachments")
local img = assert(A.load_image("pic.png", tmp, "pic.png"))
local image_part = img.parts[1]

local message = { role = "user", content = {
  { type = "text", text = "describe" }, image_part,
} }
local tokens = require("agent")._msg_tokens(message)
ok(tokens < 1000, "image token estimate ignores base64 size (" .. tostring(tokens) .. ")")
local span = require("agent")._span_for_summary({ message }, 100000)
ok(not span:find("base64", 1, true), "summary span omits base64 payloads")
ok(span:find("[image attached]", 1, true) ~= nil, "summary span keeps an image placeholder")

local Agent = require("agent")
ok(has(Agent._tool_names({}), "view_image") == false,
  "view_image hidden without vision")
ok(has(Agent._tool_names({ vision = true }), "view_image"),
  "view_image in normal toolset with vision")
ok(has(Agent._tool_names({ vision = true, plan = true }), "view_image"),
  "view_image in plan toolset with vision")
ok(has(Agent._tool_names({ vision = true, subagent = true }), "view_image"),
  "view_image in subagent toolset with vision")

local snapshots = {}
local step = 0
package.loaded["provider"] = {
  new = function(self, _) return setmetatable({}, { __index = self }) end,
  chat = function(_, messages, tools, opts)
    step = step + 1
    local snap = {}
    for i, m in ipairs(messages) do
      local copy = {}
      for k, v in pairs(m) do
        if k == "content" and type(v) == "table" then
          local parts = {}
          for j, p in ipairs(v) do
            local pc = {}
            for pk, pv in pairs(p) do
              if type(pv) == "table" then
                local sub = {}
                for sk, sv in pairs(pv) do sub[sk] = sv end
                pc[pk] = sub
              else
                pc[pk] = pv
              end
            end
            parts[j] = pc
          end
          copy.content = parts
        else
          copy[k] = v
        end
      end
      snap[i] = copy
    end
    snapshots[step] = snap
    if step == 1 then
      return {
        content = "",
        finish_reason = "tool_calls",
        tool_calls = { {
          id = "c1", type = "function",
          ["function"] = { name = "view_image", arguments = '{"path":"pic.png"}' },
        } },
        usage = { prompt_tokens = 10, completion_tokens = 2, total_tokens = 12 },
      }
    end
    return { content = "done", finish_reason = "stop",
      usage = { prompt_tokens = 20, completion_tokens = 1, total_tokens = 21 } }
  end,
}

local real_write, real_flush = io.write, io.flush
io.write = function() end
io.flush = function() end
local config = {
  model = "m", base_url = "x", max_steps = 3, vision = true,
  sessions_dir = tmp .. "/sessions", context_limit = 100000,
}
local agent = Agent:init(config, tmp)
local session = { id = "mm", messages = {}, cwd = tmp }
agent:run(session, "what is this", { image_part })
io.write, io.flush = real_write, real_flush

ok(step == 2, "two provider steps ran (got " .. step .. ")")
local first_user
for _, m in ipairs(snapshots[1] or {}) do
  if m.role == "user" and type(m.content) == "table" then first_user = m; break end
end
ok(first_user and first_user.content[1].type == "text"
  and first_user.content[1].text == "what is this", "prompt text is the first content part")
ok(first_user and first_user.content[2].type == "image_url",
  "attachment is the second content part")
ok(session.title == "what is this", "title backfill uses the text part")

local tool_msg, injected
for _, m in ipairs(snapshots[2] or {}) do
  if m.role == "tool" and m.tool_call_id == "c1" then tool_msg = m end
  if m.role == "user" and m ~= first_user and type(m.content) == "table"
    and m.content[1] and m.content[1].text
    and m.content[1].text:find("[context:attachment] view_image loaded", 1, true) then
    injected = m
  end
end
ok(tool_msg and not tool_msg.content:find("cluade_attachment", 1, true)
  and not tool_msg.content:find("base64", 1, true),
  "tool result envelope omits attachment data")
ok(injected and injected.content[2] and injected.content[2].type == "image_url",
  "successful view_image injects a following user image part")

os.execute("rm -rf '" .. tmp .. "'")
if fail == 0 then print("\nALL PASS") else print("\n" .. fail .. " FAILED"); os.exit(1) end
```

- [ ] **Step 2: Run the test to verify it fails**

Run: `lua5.1 tests/test_multimodal_agent.lua`
Expected: fail on token/compaction/gating/injection assertions.

- [ ] **Step 3: Modify `agent.lua`**

Add at the top with the other requires:

```lua
local Content = require("content")
```

In `Agent._tool_names`, add `view_image` gated by vision:

```lua
function Agent._tool_names(config)
  config = config or {}
  if config.plan then
    local names = { "read", "grep", "glob", "web_search", "web_fetch", "compact", "session_search", "skill" }
    if config.vision == true then names[#names + 1] = "view_image" end
    return names
  end
  local names = { "read", "write", "edit", "bash", "glob", "grep",
    "web_search", "web_fetch", "compact", "skill", "subagent", "ask", "set_title",
    "todo_write", "job_output", "job_kill", "job_list", "session_search" }
  if config.vision == true then names[#names + 1] = "view_image" end
  local out = {}
  for _, n in ipairs(names) do
    local drop = ((n == "subagent" or n == "ask" or n == "job_output" or n == "job_kill"
      or n == "job_list") and config.subagent)
      or ((n == "set_title" or n == "todo_write") and config.ephemeral)
    if not drop then out[#out + 1] = n end
  end
  return out
end
```

Replace `_msg_tokens` with:

```lua
local function _msg_tokens(m)
  local content = type(m) == "table" and m.content or ""
  local copy = {}
  if type(m) == "table" then
    for k, v in pairs(m) do
      if k ~= "content" then copy[k] = v end
    end
  end
  copy.content = Content.text_of(content)
  return math.floor(#json.encode(copy) / 3.5)
    + Content.image_count(content) * 768
end
Agent._msg_tokens = _msg_tokens
```

Replace the top of `_span_for_summary` so non-string content is rendered as text:

```lua
function Agent._span_for_summary(span, budget_chars)
  local picked, used = {}, 0
  for i = #span, 1, -1 do
    local message = span[i]
    if type(message) == "table" and type(message.content) == "table" then
      local copy = {}
      for k, v in pairs(message) do
        if k ~= "content" then copy[k] = v end
      end
      copy.content = Content.text_of(message.content)
      message = copy
    end
    local text = json.encode(message)
    local room = budget_chars - used
    if room <= 200 then break end
    if #text > 4000 then text = text:sub(1, 4000) .. "... [truncated]" end
    if #text > room then text = text:sub(1, room) .. "... [truncated]" end
    table.insert(picked, 1, text)
    used = used + #text
  end
  local omitted = #span - #picked
  if omitted > 0 then
    table.insert(picked, 1, "[... " .. omitted .. " earlier messages omitted for length]")
  end
  return table.concat(picked, "\n")
end
```

Change `function Agent:run(session, input)` to `function Agent:run(session, input, attachment_parts)` and replace the input append:

```lua
  if input then
    local content = input
    if attachment_parts and #attachment_parts > 0 then
      content = { { type = "text", text = input } }
      for _, part in ipairs(attachment_parts) do
        content[#content + 1] = part
      end
    end
    messages[#messages + 1] = { role = "user", content = content }
  end
```

Replace `_estimate_total` body with:

```lua
  local function _estimate_total()
    local total = 0
    for _, m in ipairs(messages) do
      total = total + _msg_tokens(m)
    end
    return total
  end
```

In the tool loop, replace the `messages[#messages + 1] = { role = "tool", ... }` block with:

```lua
        local result_for_history = result
        if type(result) == "table" and result.attachments ~= nil then
          result_for_history = {}
          for k, v in pairs(result) do
            if k ~= "attachments" then result_for_history[k] = v end
          end
        end
        messages[#messages + 1] = {
          role = "tool",
          tool_call_id = tc_id,
          content = json.encode(result_for_history),
        }
        if type(result) == "table" and result.status ~= "error"
          and type(result.attachments) == "table" and #result.attachments > 0 then
          local parts = {
            { type = "text", text = "[context:attachment] " .. tostring(name)
              .. " loaded " .. tostring(params.path or "") },
          }
          for _, part in ipairs(result.attachments) do
            parts[#parts + 1] = part
          end
          messages[#messages + 1] = { role = "user", content = parts }
        end
```

Replace the title backfill line with:

```lua
      if m.role == "user" then
        session.title = Store.title_snippet(Content.text_of(m.content))
        break
      end
```

- [ ] **Step 4: Run the test to verify it passes**

Run: `lua5.1 tests/test_multimodal_agent.lua`
Expected: `ALL PASS`.

- [ ] **Step 5: Commit**

```bash
git add agent.lua tests/test_multimodal_agent.lua
git commit -m "Wire multimodal content through agent runs and tool results"
```

---

### Task 7: CLI/REPL integration, commands, docs and tests

**Files:**
- Modify: `cluade.lua`
- Modify: `commands.lua`
- Modify: `README.md`
- Test: `tests/test_multimodal_commands.lua`

- [ ] **Step 1: Write the failing test**

Create `tests/test_multimodal_commands.lua`:

```lua
package.path = "./?.lua;./?/init.lua;" .. package.path
local Store = require("store")
local Commands = require("commands")
local Capabilities = require("capabilities")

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

os.execute("rm -rf '" .. tmp .. "'")
if fail == 0 then print("\nALL PASS") else print("\n" .. fail .. " FAILED"); os.exit(1) end
```

- [ ] **Step 2: Run the test to verify it fails**

Run: `lua5.1 tests/test_multimodal_commands.lua`
Expected: fail because commands do not print warnings/re-probe/mention attachments.

- [ ] **Step 3: Update `commands.lua`**

- `/help` line: add `, or @file <question>` (e.g. `... /search <query>, @file <question>`).
- In `/resume`, after copying fields and resolve_model, before `out(c.cyan("Resumed session " .. id))`, add:

```lua
      for _, warning in ipairs(loaded.attachment_warnings or {}) do
        out(c.yellow("[cluade] " .. warning))
      end
```

- In `/model`, after `Store.apply_model` and before `out`, add:

```lua
    require("capabilities").with_known_info(config)
```

- [ ] **Step 4: Update `cluade.lua`**

- Require modules near the top:

```lua
local attachments = require("attachments")
local capabilities = require("capabilities")
```

- Add help example and option text mentioning `@file` (e.g. `cluade "@diagram.png explain this"` and `@path` attachment note).
- After the hostprobe block and before `local agent = Agent:init(config, args.cwd)`, add:

```lua
capabilities.with_known_info(config)
```

- Add warning printer after loading `session` (for `--continue`/`--resume`) and before the prompt branch:

```lua
local function print_attachment_warnings(sess)
  for _, warning in ipairs((sess and sess.attachment_warnings) or {}) do
    print(c.yellow("[cluade] " .. warning))
  end
end
print_attachment_warnings(session)
```

- In the `if args.prompt then` branch, before `agent:run(session, args.prompt)`, use:

```lua
  local prep, perr = attachments.prepare_input(args.prompt, args.cwd, config.vision == true)
  if not prep then
    local msg = "[cluade] cannot attach: " .. tostring(perr)
    if config.quiet then io.stderr:write(msg .. "\n") else print(c.red(msg)) end
  else
    for _, notice in ipairs(prep.notices) do
      local msg = "[cluade] attached " .. notice
      if config.quiet then io.stderr:write(msg .. "\n") else print(c.dim(msg)) end
    end
    agent:run(session, prep.question, prep.attachment_parts)
    if not config.ephemeral then Store.set_last_session_id(home, session.id) end
    if not config.quiet then
      print(c.dim("-- " .. Agent.format_status({
        model = config.model, context_tokens = session.context_tokens,
        context_limit = config.context_limit, completion_tokens = session.completion_tokens,
        cache_hit = session.cache_hit_tokens, cache_miss = session.cache_miss_tokens,
      })))
    end
  end
```

(remove the original `agent:run`/status block in that branch).

- In the interactive loop's non-command branch, replace `agent:run(session, line)` with:

```lua
          local prep, perr = attachments.prepare_input(line, args.cwd, config.vision == true)
          if not prep then
            print(c.red("[cluade] cannot attach: " .. tostring(perr)))
          else
            for _, notice in ipairs(prep.notices) do
              print(c.dim("[cluade] attached " .. notice))
            end
            local t0 = os.time()
            agent:run(session, prep.question, prep.attachment_parts)
            if not config.ephemeral then Store.set_last_session_id(home, session.id) end
            local elapsed = os.time() - t0
            print(c.dim("-- " .. Agent.format_status({
              model = config.model, context_tokens = session.context_tokens,
              context_limit = config.context_limit, completion_tokens = session.completion_tokens,
              cache_hit = session.cache_hit_tokens, cache_miss = session.cache_miss_tokens,
              elapsed = elapsed,
            })))
          end
```

- [ ] **Step 5: Update `README.md`**

Document: `@path` leading attachments (multiple, quoted); images PNG/JPEG/GIF/WebP ≤20 MB as `image_url` parts; UTF-8 text and PDFs (`pdftotext`) capped at 40,000 characters; `vision` config override and `/v1/models` probe; `context_limit` auto-probe when omitted with 200000 fallback (explicit value including existing 200000 wins); `view_image` tool in normal/plan/subagent when vision enabled, cwd-confined; image session references and rehydration placeholders/warnings. Update tool list/help text as needed.

- [ ] **Step 6: Run the test to verify it passes**

Run: `lua5.1 tests/test_multimodal_commands.lua`
Expected: `ALL PASS`.

- [ ] **Step 7: Commit**

```bash
git add cluade.lua commands.lua README.md tests/test_multimodal_commands.lua
git commit -m "Wire multimodal attachments into CLI, REPL and docs"
```

---

### Task 8: Full-suite verification and regression fixes

**Files:**
- Modify: any affected existing tests/docs/config defaults
- Verify: all `tests/test_*.lua`

- [ ] **Step 1: Run the full suite**

Run: `./run_tests.sh`
Expected: all test files pass. If any existing test asserts the old default `context_limit = 200000` in `Store.load_config`, update it to assert the new absent/nil default and fallback behavior (explicit configs still keep their number).

- [ ] **Step 2: Run a smoke check for the new modules**

Run: `lua5.1 -e 'package.path="./?.lua;"..package.path; assert(require("content")); assert(require("attachments")); assert(require("capabilities")); assert(require("tools")); assert(require("store")); assert(require("agent")); assert(require("provider"))'`
Expected: exit 0.

- [ ] **Step 3: Commit any regression fixes**

```bash
git add -A
git commit -m "Fix regressions from multimodal attachments"
```

(If no regressions remain, skip this commit.)
