-- web_search / web_fetch must ride the same curl transport as provider.lua
-- (no LuaSocket / luasec / ltn12 import), URL-encode the query, cap the fetched
-- body, and turn a transport failure into an error result instead of a crash.

package.path = "./?.lua;./?/init.lua;" .. package.path
local T = require("tools")

local fail = 0
local function ok(cond, msg)
  if cond then print("  ok  - " .. msg) else print("  FAIL- " .. msg); fail = fail + 1 end
end

ok(type(T._http_get) == "function", "tools exposes an HTTP seam (_http_get)")

local real_get = T._http_get
local function with_stub(fn, impl)
  T._http_get = impl
  local good, err = pcall(fn)
  T._http_get = real_get
  if not good then print("  FAIL- stubbed case raised: " .. tostring(err)); fail = fail + 1 end
end

-- A canned DuckDuckGo Lite result page (trimmed from a real response): each
-- result is a result-link anchor whose href wraps the target in ?uddg=, then a
-- result-snippet cell, then a link-text cell.
local CANNED = [[
<table>
  <tr>
    <td>1.&nbsp;</td>
    <td>
      <a rel="nofollow" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fwww.lua.org%2Fmanual%2F5.1%2F&amp;rut=142778c5" class='result-link'>Lua 5.1 Reference Manual - contents</a>
    </td>
  </tr>
  <tr>
    <td>&nbsp;&nbsp;&nbsp;</td>
    <td class='result-snippet'>
      <b>Lua</b> <b>5.1</b> Reference Manual. The <b>reference</b> manual is the official definition.
    </td>
  </tr>
  <tr>
    <td>&nbsp;&nbsp;&nbsp;</td>
    <td>
      <span class='link-text'>www.lua.org/manual/5.1/</span>
    </td>
  </tr>
  <tr>
    <td>2.&nbsp;</td>
    <td>
      <a rel="nofollow" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fgithub.com%2Franrhos%2FLua%2DDocuments%2Fblob%2Fmain%2FLua%25205.1%2520Reference%2520Manual.pdf&amp;rut=bee7b7" class='result-link'><span class="result__type">PDF</span> Lua 5.1 Reference Manual.pdf - GitHub</a>
    </td>
  </tr>
  <tr>
    <td>&nbsp;&nbsp;&nbsp;</td>
    <td class='result-snippet'>
      1 - Introduction <b>Lua</b> is an extension programming language.
    </td>
  </tr>
</table>
]]

local EMPTY = [[
<table><tr><td>No results.</td></tr></table>
]]

local function count_links(s)
  return select(2, s:gsub("\n  https?://", ""))
end

-- 1. Query is URL-encoded and results are scraped through the seam.
if type(T._http_get) == "function" then
  local seen_url
  with_stub(function()
    local r = T.execute("/tmp", "web_search", { query = "lua 5.1 & routers" })
    ok(r.status == "ok", "web_search succeeds against the stubbed transport")
    ok(r.output:find("Lua 5.1 Reference Manual - contents", 1, true) ~= nil, "the title is extracted")
    ok(r.output:find("https://www.lua.org/manual/5.1/", 1, true) ~= nil,
      "the uddg-wrapped link is unwrapped to the real URL")
    ok(r.output:find("duckduckgo.com/l/", 1, true) == nil, "no redirect wrapper leaks into the output")
    ok(r.output:find("official definition", 1, true) ~= nil, "the snippet is extracted")
    ok(r.output:find("<b>", 1, true) == nil, "markup is stripped from the text")
    ok(r.output:find("result__type", 1, true) == nil, "inline tags are stripped from the title")
    ok(count_links(r.output) == 2, "both results are reported (got " .. count_links(r.output) .. ")")
  end, function(url)
    seen_url = url
    return CANNED
  end)
  ok(seen_url == "https://lite.duckduckgo.com/lite/?q=lua+5.1+%26+routers",
    "the lite endpoint is queried with an encoded query (got " .. tostring(seen_url) .. ")")
end

-- 1b. A page with no result blocks reports (no results), not garbage.
if type(T._http_get) == "function" then
  with_stub(function()
    local r = T.execute("/tmp", "web_search", { query = "zzz" })
    ok(r.status == "ok" and r.output == "(no results)", "an empty result page yields (no results)")
  end, function() return EMPTY end)
end

-- 2. A transport failure becomes an error result, not a crash.
if type(T._http_get) == "function" then
  with_stub(function()
    local r = T.execute("/tmp", "web_search", { query = "x" })
    ok(r.status == "error", "a failed search reports an error")
    ok(r.error and r.error:find("curl exit 7", 1, true) ~= nil,
      "the transport detail reaches the model (" .. tostring(r.error) .. ")")
  end, function() return nil, "curl exit 7: couldn't connect" end)
end

-- 3. web_fetch returns the body, and a long body is truncated.
if type(T._http_get) == "function" then
  with_stub(function()
    local r = T.execute("/tmp", "web_fetch", { url = "https://example.org/" })
    ok(r.status == "ok" and r.output:find("hello world", 1, true) ~= nil, "web_fetch returns the body")
  end, function() return "hello world" end)

  with_stub(function()
    local r = T.execute("/tmp", "web_fetch", { url = "https://example.org/big" })
    ok(r.status == "ok", "a long fetch still succeeds")
    ok(#r.output < 33000, "a long body is capped (" .. #r.output .. " bytes)")
    ok(r.output:find("[... truncated", 1, true) ~= nil, "the cap is announced")
  end, function() return string.rep("x", 40000) end)

  with_stub(function()
    local r = T.execute("/tmp", "web_fetch", { url = "http://127.0.0.1:1/" })
    ok(r.status == "error", "a failed fetch reports an error")
  end, function() return nil, "curl exit 7: couldn't connect" end)
end

-- 4. The real transport is curl: it fails like curl, and no Lua module is
-- imported (the LuaSocket error text must never appear).
do
  local r = T.execute("/tmp", "web_fetch", { url = "http://127.0.0.1:1/" })
  ok(r.status == "error", "the real fetch to a dead port reports an error")
  local msg = tostring(r.error or "")
  ok(msg:find("socket", 1, true) == nil, "no LuaSocket import is attempted (" .. msg .. ")")
  ok(msg:find("curl", 1, true) ~= nil, "curl is the transport (" .. msg .. ")")
end

if fail == 0 then print("\nALL PASS") else print("\n" .. fail .. " FAILED"); os.exit(1) end
