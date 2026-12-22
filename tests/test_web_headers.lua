-- web_fetch / web_search present a browser-like request -- a real UA plus the
-- Accept / Sec-CH-UA / Sec-Fetch header set -- so naive bot checkers let the
-- fetch through. Compression is left to curl (--compressed) so the body is only
-- advertised in encodings curl can actually decode.

package.path = "./?.lua;./?/init.lua;" .. package.path
local T = require("tools")

local fail = 0
local function ok(cond, msg)
  if cond then print("  ok  - " .. msg) else print("  FAIL- " .. msg); fail = fail + 1 end
end

-- 1. The curl command carries the whole browser header set, shell-quoted.
local cmd = T._curl_get_cmd and T._curl_get_cmd("https://example.org/", 15)
ok(cmd ~= nil, "tools exposes a curl-command seam (_curl_get_cmd)")
cmd = cmd or ""
ok(cmd:find("Mozilla/5.0 (Windows NT 10.0; Win64; x64)", 1, true) ~= nil,
  "sends a desktop-browser User-Agent")
ok(cmd:find("Edg/159.0.0.0", 1, true) ~= nil, "the UA is the Edge one")
ok(cmd:find("Accept-Language: es-CL,es;q=0.9,en;q=0.8", 1, true) ~= nil, "sends Accept-Language")
ok(cmd:find("Sec-Fetch-Dest: document", 1, true) ~= nil, "sends Sec-Fetch-Dest")
ok(cmd:find("Sec-Fetch-Mode: navigate", 1, true) ~= nil, "sends Sec-Fetch-Mode")
ok(cmd:find("Sec-Fetch-Site: none", 1, true) ~= nil, "sends Sec-Fetch-Site")
ok(cmd:find("Sec-Fetch-User: ?1", 1, true) ~= nil, "sends Sec-Fetch-User")
ok(cmd:find("Upgrade-Insecure-Requests: 1", 1, true) ~= nil, "sends Upgrade-Insecure-Requests")
ok(cmd:find('Sec-CH-UA: "Microsoft Edge";v="159"', 1, true) ~= nil,
  "the quoted Sec-CH-UA value survives shell quoting")
ok(cmd:find("Sec-CH-UA-Mobile: ?0", 1, true) ~= nil, "sends Sec-CH-UA-Mobile")
ok(cmd:find("Sec-CH-UA-Platform: \"Windows\"", 1, true) ~= nil, "sends Sec-CH-UA-Platform")
ok(cmd:find("--compressed", 1, true) ~= nil, "lets curl negotiate compression")
ok(cmd:find("Accept-Encoding:", 1, true) == nil,
  "does not pin Accept-Encoding (curl advertises only what it can decode)")

-- 2. On the wire: a local listener sees the headers and still gets a 200 body.
local function have(prog)
  local p = io.popen("command -v " .. prog .. " 2>/dev/null")
  local out = p and p:read("*l")
  if p then p:close() end
  return out ~= nil and out ~= ""
end

if not have("nc") then
  print("  skip- no nc available; wire-level header check skipped")
else
  local port = 18000 + (os.time() % 5000)
  local respf, reqf = os.tmpname(), os.tmpname()
  local f = io.open(respf, "w")
  f:write("HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello")
  f:close()
  os.execute("( nc -l -p " .. port .. " < " .. respf .. " > " .. reqf .. " 2>/dev/null ) &")
  os.execute("sleep 0.3")

  local r = T.execute("/tmp", "web_fetch", { url = "http://127.0.0.1:" .. port .. "/page" })
  ok(r.status == "ok", "web_fetch succeeds against the local listener")
  ok(r.output:find("hello$") ~= nil, "the response body arrives intact")

  local rf = io.open(reqf, "r")
  local seen = rf and rf:read("*a") or ""
  if rf then rf:close() end
  ok(seen:find("GET /page HTTP/1.1", 1, true) ~= nil, "the listener saw the request")
  ok(seen:find("Edg/159.0.0.0", 1, true) ~= nil, "the listener saw the browser UA")
  ok(seen:find("Sec-Fetch-Mode: navigate", 1, true) ~= nil, "the listener saw Sec-Fetch-Mode")
  ok(seen:find("Sec-Fetch-Dest: document", 1, true) ~= nil, "the listener saw Sec-Fetch-Dest")
  ok(seen:find("Sec-CH-UA:", 1, true) ~= nil, "the listener saw Sec-CH-UA")
  os.remove(respf)
  os.remove(reqf)
end

if fail == 0 then print("\nALL PASS") else print("\n" .. fail .. " FAILED"); os.exit(1) end
