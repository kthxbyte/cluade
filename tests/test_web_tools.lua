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

-- A canned DuckDuckGo result page in the shape the scraper consumes.
local CANNED = [[
<div class="result">
  <a class="result__a" href="#">Lua 5.1 manual</a>
  <a class="result__snippet">Reference manual</a>
  <a href="https://www.lua.org/manual/5.1/"></a>
</div>
]]

-- 1. Query is URL-encoded and results are scraped through the seam.
if type(T._http_get) == "function" then
  local seen_url
  with_stub(function()
    local r = T.execute("/tmp", "web_search", { query = "lua 5.1 & routers" })
    ok(r.status == "ok", "web_search succeeds against the stubbed transport")
    ok(r.output:find("Lua 5.1 manual", 1, true) ~= nil, "the title is extracted")
    ok(r.output:find("https://www.lua.org/manual/5.1/", 1, true) ~= nil, "the link is extracted")
  end, function(url)
    seen_url = url
    return CANNED
  end)
  ok(seen_url == "https://html.duckduckgo.com/html/?q=lua+5.1+%26+routers",
    "the query is URL-encoded (got " .. tostring(seen_url) .. ")")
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
    ok(r.status == "ok" and r.output == "hello world", "web_fetch returns the body")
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
