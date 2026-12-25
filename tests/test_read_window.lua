-- read returns a line window: offset/limit are 1-based lines, the window is
-- capped in bytes, long lines are cut and marked, and the footer tells the
-- model how to continue. A huge file is streamed, never loaded whole.

package.path = "./?.lua;./?/init.lua;" .. package.path
local T = require("tools")

local fail = 0
local function ok(cond, msg)
  if cond then print("  ok  - " .. msg) else print("  FAIL- " .. msg); fail = fail + 1 end
end

local base = os.tmpname(); os.remove(base)
os.execute("mkdir -p '" .. base .. "'")

local function write(name, content)
  local f = io.open(base .. "/" .. name, "w")
  f:write(content); f:close()
  return base .. "/" .. name
end

-- A ten-line file is returned whole, with the end-of-file footer.
do
  local lines = {}
  for i = 1, 10 do lines[i] = "line " .. i end
  write("ten.txt", table.concat(lines, "\n") .. "\n")
  local r = T.execute(base, "read", { filePath = "ten.txt" })
  ok(r.status == "ok", "read succeeds")
  ok(r.output:find("^1: line 1\n", 1) ~= nil, "lines are numbered from 1")
  ok(r.output:find("10: line 10", 1, true) ~= nil, "the last line is present")
  ok(r.output:find("(End of file - total 10 lines)", 1, true) ~= nil,
    "a complete read ends with the EOF footer")
end

-- offset + limit slide the window and the footer points at the next offset.
do
  local r = T.execute(base, "read", { filePath = "ten.txt", offset = 3, limit = 2 })
  ok(r.output:find("3: line 3", 1, true) ~= nil and r.output:find("4: line 4", 1, true) ~= nil,
    "offset=3 limit=2 returns lines 3 and 4")
  ok(r.output:find("2: line 2", 1, true) == nil, "lines before the offset are omitted")
  ok(r.output:find("(Showing lines 3-4 of 10. Use offset=5 to continue.)", 1, true) ~= nil,
    "the footer names the range and the next offset")
end

-- An offset past EOF is an error, not an empty success.
do
  local r = T.execute(base, "read", { filePath = "ten.txt", offset = 11 })
  ok(r.status == "error", "offset past EOF is an error")
  ok(r.error:find('offset 11 is out of range for', 1, true) ~= nil and r.error:find("10 lines", 1, true) ~= nil,
    "the error names the offset and the line count")
end

-- The default window is READ_DEFAULT_LINES and says how to continue.
do
  local lines = {}
  for i = 1, 2000 do lines[i] = "l" .. i end
  write("big.txt", table.concat(lines, "\n") .. "\n")
  local r = T.execute(base, "read", { filePath = "big.txt" })
  ok(r.output:find("(Showing lines 1-500 of 2000. Use offset=501 to continue.)", 1, true) ~= nil,
    "a big file defaults to 500 lines and points at offset 501")
  ok(r.output:find("501: l501", 1, true) == nil, "lines past the window are not sent")
  local r2 = T.execute(base, "read", { filePath = "big.txt", offset = 501, limit = 500 })
  ok(r2.output:find("501: l501", 1, true) ~= nil, "offset=501 continues the read")
  ok(r2.output:find("(Showing lines 501-1000 of 2000. Use offset=1001 to continue.)", 1, true) ~= nil,
    "the second window's footer continues from 1001")
  local r3 = T.execute(base, "read", { filePath = "big.txt", offset = 1501, limit = 500 })
  ok(r3.output:find("(End of file - total 2000 lines)", 1, true) ~= nil,
    "reading past the last line yields the EOF footer")
end

-- A single huge line is cut and marked, so minified files cannot flood the context.
do
  write("one.txt", string.rep("x", 5000))
  local r = T.execute(base, "read", { filePath = "one.txt" })
  ok(r.output:find("... (line truncated to 2000 chars)", 1, true) ~= nil, "a long line is truncated and marked")
  ok(#r.output < 2200, "a single huge line stays bounded (" .. #r.output .. " bytes)")
  ok(r.output:find("(End of file - total 1 lines)", 1, true) ~= nil, "the footer still reports one line")
end

-- The byte cap stops the window early even when limit is larger.
do
  local lines = {}
  for i = 1, 300 do lines[i] = string.rep("y", 500) end
  write("wide.txt", table.concat(lines, "\n") .. "\n")
  local r = T.execute(base, "read", { filePath = "wide.txt", limit = 400 })
  ok(r.output:find("(Output capped. Showing lines 1-", 1, true) ~= nil,
    "the byte cap announces itself as an Output capped footer")
  ok(r.output:find("Use offset=", 1, true) ~= nil, "the capped footer says how to continue")
  ok(#r.output <= 32500, "the byte cap bounds the output (" .. #r.output .. " bytes)")
end

-- An empty file is readable; a missing one errors.
do
  write("empty.txt", "")
  local r = T.execute(base, "read", { filePath = "empty.txt" })
  ok(r.status == "ok" and r.output == "(End of file - total 0 lines)", "an empty file yields the 0-line footer")
  local miss = T.execute(base, "read", { filePath = "nope.txt" })
  ok(miss.status == "error", "a missing file is an error")
end

-- limit is clamped to READ_MAX_LINES.
do
  local lines = {}
  for i = 1, 2500 do lines[i] = "z" .. i end
  write("huge.txt", table.concat(lines, "\n") .. "\n")
  local r = T.execute(base, "read", { filePath = "huge.txt", limit = 9999 })
  ok(r.output:find("(Showing lines 1-2000 of 2500. Use offset=2001 to continue.)", 1, true) ~= nil,
    "limit is clamped to 2000 lines")
end

-- Binary files must not leak raw bytes into a tool result: reject them with a
-- pointed error instead of returning an unreadable blob for the JSON request.
do
  local f = assert(io.open(base .. "/pic.jpg", "wb"))
  f:write(string.char(0xff, 0xd8, 0xff, 0xe0, 0, 0x10) .. "JFIF" .. string.char(0xff, 0xd9))
  f:close()
  local r = T.execute(base, "read", { filePath = "pic.jpg" })
  ok(r.status == "error", "read rejects a binary file")
  ok(tostring(r.error):find("binary", 1, true) ~= nil, "binary error names the problem")
  ok(tostring(r.error):find("view_image", 1, true) ~= nil,
    "binary error points at view_image / attachments")
  ok(not tostring(r.error):find("\255", 1, true), "binary error leaks no raw bytes")

  local nulf = assert(io.open(base .. "/data.bin", "wb"))
  nulf:write("abc\0def"); nulf:close()
  local r2 = T.execute(base, "read", { filePath = "data.bin" })
  ok(r2.status == "error", "read rejects a NUL-containing file")
end

os.execute("rm -rf '" .. base .. "'")
if fail == 0 then print("\nALL PASS") else print("\n" .. fail .. " FAILED"); os.exit(1) end
