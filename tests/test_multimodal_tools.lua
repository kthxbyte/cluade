package.path = "./?.lua;./?/init.lua;" .. package.path
local Tools = require("tools")
local Provider = require("provider")
local json = require("vendor.json")

local fail = 0
local function ok(cond, msg)
  if cond then print("  ok  - " .. msg) else print("  FAIL- " .. msg); fail = fail + 1 end
end

local PNG_SIG = string.char(137, 80, 78, 71, 13, 10, 26, 10)
local function write_png(path)
  local fh = assert(io.open(path, "wb"))
  fh:write(PNG_SIG .. "abc")
  fh:close()
end

local base = os.tmpname(); os.remove(base); os.execute("mkdir -p '" .. base .. "'")
local tmp = base .. "/work"
local outside_dir = base .. "/outside"
os.execute("mkdir -p '" .. tmp .. "' '" .. outside_dir .. "'")
local png = tmp .. "/pic.png"
write_png(png)
local outside_png = outside_dir .. "/outside.png"
write_png(outside_png)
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

local outside = Tools.execute(tmp, "view_image", { path = "../outside/outside.png" })
ok(outside.status == "error" and outside.error:find("escapes", 1, true) ~= nil,
  "view_image rejects a real image outside cwd")

os.execute("ln -s '" .. outside_png .. "' '" .. tmp .. "/link.png'")
local via_link = Tools.execute(tmp, "view_image", { path = "link.png" })
ok(via_link.status == "error" and via_link.error:find("escapes", 1, true) ~= nil,
  "view_image rejects a symlink inside cwd that points outside")

local real_cwd = base .. "/realcwd"
local linked_cwd = base .. "/linkedcwd"
os.execute("mkdir -p '" .. real_cwd .. "'")
write_png(real_cwd .. "/inside.png")
os.execute("ln -s '" .. real_cwd .. "' '" .. linked_cwd .. "'")
local link_cwd_res = Tools.execute(linked_cwd, "view_image", { path = "inside.png" })
ok(link_cwd_res.status == "ok" and link_cwd_res.output:find("attached image", 1, true) ~= nil,
  "view_image loads an image through a symlinked cwd")

local root_res = Tools.execute("/", "view_image", { path = png })
ok(root_res.status == "ok" and root_res.output:find("attached image", 1, true) ~= nil,
  "view_image loads an absolute image when cwd is root")

local not_image = Tools.execute(tmp, "view_image", { path = "note.txt" })
ok(not_image.status == "error" and not_image.error:find("not an image", 1, true) ~= nil,
  "view_image rejects non-images")
local missing = Tools.execute(tmp, "view_image", { path = "nope.png" })
ok(missing.status == "error", "view_image reports missing files as tool errors")
local ok_num, num_res = pcall(Tools.execute, tmp, "view_image", 42)
ok(ok_num and type(num_res) == "table" and num_res.status == "error",
  "view_image handles non-table params without crashing")

local rel_view_dir = ".cluade_relview_" .. (os.tmpname():match("([^/]+)$") or "tmp")
os.execute("mkdir -p '" .. rel_view_dir .. "'")
write_png(rel_view_dir .. "/rel.png")
local rel_view = Tools.execute(rel_view_dir, "view_image", { path = "rel.png" })
ok(rel_view.status == "ok" and rel_view.output:find("attached image", 1, true) ~= nil,
  "view_image works with a relative cwd")
os.execute("rm -rf '" .. rel_view_dir .. "'")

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
local nested_null_messages = {
  { role = "user", content = {
    { type = "image_url",
      image_url = { url = "data:image/png;base64,AAAA", detail = json.null },
      meta = json.null,
      cluade_attachment = { path = png, mime = "image/png", size = 1, mtime = 1,
        extra = json.null } },
  } },
}
local nested_wire = Provider._sanitize_messages(nested_null_messages)
ok(nested_wire[1].content[1].image_url.detail == json.null
  and nested_wire[1].content[1].meta == json.null,
  "provider sanitize preserves nested json.null sentinels")
local nested_encoded = json.encode(nested_wire[1].content[1])
ok(nested_encoded:find('"detail":null', 1, true) ~= nil
  and nested_encoded:find('"meta":null', 1, true) ~= nil
  and nested_encoded:find('"meta":{}', 1, true) == nil,
  "nested json.null values encode as null, not empty objects")
ok(nested_wire[1].content[1].cluade_attachment == nil,
  "provider sanitize strips metadata with nested null values")

local ordered_messages = {
  { role = "user", content = {
    { type = "text", text = "hi" },
    { type = "image_url",
      image_url = { url = "data:image/png;base64,AAAA" },
      cluade_attachment = { path = png, mime = "image/png", size = 1, mtime = 1 } },
  } },
  { role = "assistant", tool_calls = {
      { id = "call_1", type = "function", ["function"] = { name = "read", arguments = "{}" } },
    } },
}
local original_round_trip = Provider._round_trip
local captured_body
Provider._round_trip = function(self, body_str, options)
  captured_body = body_str
  return { content = "ok", finish_reason = "stop" }
end
local provider = Provider:new({ model = "m", base_url = "http://x", request_retries = 0 })
local chat_ok, chat_err = pcall(function()
  provider:chat(ordered_messages, nil, {})
end)
Provider._round_trip = original_round_trip
ok(chat_ok, "provider chat with stubbed round trip completes")
ok(captured_body ~= nil and captured_body:find("image_url", 1, true) ~= nil,
  "request body contains the image_url payload")
ok(captured_body ~= nil and captured_body:find('"reasoning_content":""', 1, true) ~= nil,
  "request body contains defaulted reasoning_content")
ok(captured_body ~= nil and captured_body:find("cluade_attachment", 1, true) == nil,
  "request body omits cluade_attachment metadata")

os.execute("rm -rf '" .. base .. "'")
if fail == 0 then print("\nALL PASS") else print("\n" .. fail .. " FAILED"); os.exit(1) end
