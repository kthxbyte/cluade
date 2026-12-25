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
