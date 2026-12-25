package.path = "./?.lua;./?/init.lua;" .. package.path
local Store = require("store")
local A = require("attachments")
local json = require("vendor.json")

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
assert(Store.save_session(tmp .. "/sessions", "mm_resaved", loaded))
local rsf = assert(io.open(tmp .. "/sessions/mm_resaved.json", "r"))
local rsbody = rsf:read("*a"); rsf:close()
ok(not rsbody:find(A._base64_encode(png), 1, true),
  "re-saved valid session stores no image base64")
ok(rsbody:find('"cluade_attachment"', 1, true) ~= nil,
  "re-saved valid session keeps attachment metadata")
local reloaded_mm = assert(Store.load_session(tmp .. "/sessions", "mm_resaved"))
ok(reloaded_mm.messages[2].content[2].image_url.url == data_url
  and reloaded_mm.attachment_warnings == nil,
  "re-saved valid session rehydrates its image")

local null_session = Store.new_session_data(tmp)
null_session.id = "nulls"
null_session.messages = { { role = "user", content = "null round trip" } }
null_session.extra = { empty = json.null, keep = "value" }
assert(Store.save_session(tmp .. "/sessions", null_session.id, null_session))
local nf = assert(io.open(tmp .. "/sessions/nulls.json", "r"))
local nbody = nf:read("*a"); nf:close()
ok(nbody:find('"empty":null', 1, true) ~= nil and nbody:find('"empty":{}', 1, true) == nil,
  "json.null is saved as null, not an empty table")
local null_loaded = assert(Store.load_session(tmp .. "/sessions", "nulls"))
ok(null_loaded.extra and null_loaded.extra.empty == json.null,
  "json.null round-trips through save and load")

local stale = {
  id = "stale",
  title = "stale",
  messages = { { role = "user", content = "plain" } },
  attachment_warnings = { "stale warning" },
}
local sf = assert(io.open(tmp .. "/sessions/stale.json", "w"))
sf:write(json.encode(stale)); sf:close()
local stale_loaded = assert(Store.load_session(tmp .. "/sessions", "stale"))
ok(stale_loaded.attachment_warnings == nil, "stale attachment_warnings are cleared on load")

local nometa = Store.new_session_data(tmp)
nometa.id = "nometa"
local remote_url = "https://example.test/image.png"
nometa.messages = { { role = "user", content = {
  { type = "text", text = "remote image" },
  { type = "image_url", image_url = { url = remote_url } },
} } }
assert(Store.save_session(tmp .. "/sessions", nometa.id, nometa))
local nometa_loaded = assert(Store.load_session(tmp .. "/sessions", "nometa"))
local nometa_part = nometa_loaded.messages[1].content[2]
ok(nometa_part.type == "image_url" and nometa_part.image_url.url == remote_url
  and nometa_loaded.attachment_warnings == nil,
  "metadata-less image part is left untouched")

local badmeta = Store.new_session_data(tmp)
badmeta.id = "badmeta"
badmeta.messages = { { role = "user", content = {
  { type = "text", text = "bad metadata" },
  { type = "image_url", image_url = { url = remote_url }, cluade_attachment = "not-a-table" },
} } }
local ok_bad_save = pcall(Store.save_session, tmp .. "/sessions", badmeta.id, badmeta)
local bad_loaded = Store.load_session(tmp .. "/sessions", "badmeta")
local bad_part = bad_loaded and bad_loaded.messages[1].content[2]
ok(ok_bad_save and bad_part and bad_part.type == "image_url"
  and bad_part.image_url.url == remote_url and bad_loaded.attachment_warnings == nil,
  "malformed attachment metadata does not crash and is left untouched")

local nullmeta = Store.new_session_data(tmp)
nullmeta.id = "nullmeta"
nullmeta.messages = { { role = "user", content = {
  { type = "text", text = "null metadata" },
  { type = "image_url", image_url = { url = remote_url }, cluade_attachment = json.null },
} } }
assert(Store.save_session(tmp .. "/sessions", nullmeta.id, nullmeta))
local nullmeta_loaded = assert(Store.load_session(tmp .. "/sessions", "nullmeta"))
local nullmeta_part = nullmeta_loaded.messages[1].content[2]
ok(nullmeta_part.type == "image_url" and nullmeta_part.image_url.url == remote_url
  and nullmeta_part.cluade_attachment == json.null
  and nullmeta_loaded.attachment_warnings == nil,
  "null attachment metadata keeps the image part intact across save/load")
local nmf = assert(io.open(tmp .. "/sessions/nullmeta.json", "r"))
local nmbody = nmf:read("*a"); nmf:close()
ok(nmbody:find('"cluade_attachment":null', 1, true) ~= nil
  and nmbody:find('"url":"' .. remote_url .. '"', 1, true) ~= nil,
  "null attachment metadata is stored without blanking image_url")

local nullurl = Store.new_session_data(tmp)
nullurl.id = "nullurl"
nullurl.messages = { { role = "user", content = {
  { type = "image_url", image_url = json.null,
    cluade_attachment = { path = png_path, mime = "image/png", size = size, mtime = mtime } },
} } }
assert(Store.save_session(tmp .. "/sessions", nullurl.id, nullurl))
ok(json.null.url == nil, "saving does not mutate the shared json.null sentinel")
local nullurl_loaded = assert(Store.load_session(tmp .. "/sessions", "nullurl"))
local nullurl_part = nullurl_loaded.messages[1].content[1]
ok(nullurl_part.type == "image_url" and nullurl_part.image_url.url == data_url
  and json.null.url == nil,
  "restoring a null image_url rehydrates without mutating json.null")

local ok_badmsgs, saved_badmsgs = pcall(
  Store.save_session, tmp .. "/malformed", "badmsgs",
  { id = "badmsgs", messages = "not a table" })
ok(ok_badmsgs and saved_badmsgs, "malformed session messages do not crash save")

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
assert(Store.save_session(tmp .. "/sessions", "gone_resaved", gone))
local gf = assert(io.open(tmp .. "/sessions/gone_resaved.json", "r"))
local gbody = gf:read("*a"); gf:close()
ok(gbody:find('"attachment_warnings"', 1, true) == nil,
  "attachment_warnings is not persisted")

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
local mm_text_hit = false
for _, hit in ipairs(Store.search_sessions(tmp .. "/sessions", "look at this", 5)) do
  if hit.id == "mm" and hit.role == "user" then mm_text_hit = true end
end
ok(mm_text_hit, "search matches text inside multimodal content arrays")
ok(#Store.search_sessions(tmp .. "/sessions", "data:image", 5) == 0,
  "search never matches image payloads")
local legacy_token = A._base64_encode(png):sub(1, 8)
local legacy_session = {
  id = "legacy",
  title = "legacy",
  messages = { { role = "user", content = {
    { type = "text", text = "legacy intro" },
    { type = "image_url", image_url = { url = data_url } },
  } } },
}
local lf = assert(io.open(tmp .. "/sessions/legacy.json", "w"))
lf:write(json.encode(legacy_session)); lf:close()
ok(#Store.search_sessions(tmp .. "/sessions", legacy_token, 5) == 0,
  "search does not match legacy image payload base64")

os.execute("rm -rf '" .. tmp .. "'")
if fail == 0 then print("\nALL PASS") else print("\n" .. fail .. " FAILED"); os.exit(1) end
