-- Web results are external data: both web tools prefix the dsh notice so the
-- model is told not to treat page text as instructions, and web_fetch names
-- the URL it fetched.

package.path = "./?.lua;./?/init.lua;" .. package.path
local T = require("tools")

local fail = 0
local function ok(cond, msg)
  if cond then print("  ok  - " .. msg) else print("  FAIL- " .. msg); fail = fail + 1 end
end

ok(type(T.UNTRUSTED_NOTE) == "string" and T.UNTRUSTED_NOTE:find("untrusted data", 1, true) ~= nil,
  "the notice text is exposed")

local real_get = T._http_get
local function with_stub(fn, impl)
  T._http_get = impl
  local good, err = pcall(fn)
  T._http_get = real_get
  if not good then print("  FAIL- stubbed case raised: " .. tostring(err)); fail = fail + 1 end
end

with_stub(function()
  local r = T.execute("/tmp", "web_fetch", { url = "https://example.org/page" })
  ok(r.status == "ok", "web_fetch succeeds")
  ok(r.output:find("^Fetched https://example%.org/page\n\n") ~= nil, "the output opens with the fetched URL")
  ok(r.output:find(T.UNTRUSTED_NOTE, 1, true) ~= nil, "the untrusted notice is present")
  ok(r.output:find("page body", 1, true) ~= nil, "the body follows the notice")
  local note_pos = r.output:find(T.UNTRUSTED_NOTE, 1, true)
  local body_pos = r.output:find("page body", 1, true)
  ok(note_pos and body_pos and note_pos < body_pos, "the notice precedes the body")
end, function() return "page body" end)

with_stub(function()
  local r = T.execute("/tmp", "web_search", { query = "x" })
  ok(r.status == "ok", "web_search succeeds")
  ok(r.output:find(T.UNTRUSTED_NOTE, 1, true) ~= nil, "web_search carries the notice")
  ok(r.output:find("^" .. T.UNTRUSTED_NOTE) ~= nil, "the notice is the first line of a result list")
end, function()
  return [[<a href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fexample.org%2F&rut=x" class='result-link'>Title</a>
<td class='result-snippet'>Snippet</td>]]
end)

with_stub(function()
  local r = T.execute("/tmp", "web_search", { query = "zzz" })
  ok(r.output == "(no results)", "an empty search has no notice to add")
end, function() return "<table></table>" end)

if fail == 0 then print("\nALL PASS") else print("\n" .. fail .. " FAILED"); os.exit(1) end
