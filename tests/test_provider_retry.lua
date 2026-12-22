-- Provider requests on a constrained device cross flaky links, so a transient
-- failure (connect reset, timeout, HTTP 429/5xx) should not end the turn. The
-- harness classifies failures and retries only the transient ones, leaving an
-- auth/validation error (HTTP 4xx) immediate. _round_trip and _sleep are seams
-- so the test drives the attempt sequence without curl or real waiting.

package.path = "./?.lua;./?/init.lua;" .. package.path
local Provider = require("provider")

local fail = 0
local function ok(cond, msg)
  if cond then print("  ok  - " .. msg) else print("  FAIL- " .. msg); fail = fail + 1 end
end

Provider._sleep = function() end

local function new_with_seq(seq, retries)
  local calls = 0
  Provider._round_trip = function(_, _)
    calls = calls + 1
    local r = seq[calls] or seq[#seq]
    return r[1], r[2], r[3]
  end
  local p = Provider:new({ model = "m", base_url = "http://x", request_retries = retries })
  return p, function() return calls end
end

-- 1. Two transient failures then success: three attempts, success returned.
do
  local p, calls = new_with_seq({
    { nil, "request failed (HTTP 503, curl exit 0: )", true },
    { nil, "request failed (HTTP 503, curl exit 0: )", true },
    { { content = "ok" } },
  }, 2)
  local resp, err = p:chat({ { role = "user", content = "hi" } }, {}, {})
  ok(resp and resp.content == "ok", "success after transient failures is returned")
  ok(err == nil, "no error on success")
  ok(calls() == 3, "attempted 3 times (got " .. calls() .. ")")
end

-- 2. A non-retryable failure ends immediately.
do
  local p, calls = new_with_seq({
    { nil, "HTTP 401: bad key", false },
    { { content = "should not be reached" } },
  }, 3)
  local resp, err = p:chat({ { role = "user", content = "hi" } }, {}, {})
  ok(resp == nil and err == "HTTP 401: bad key", "non-retryable error returned")
  ok(calls() == 1, "non-retryable failure is not retried (got " .. calls() .. " attempts)")
end

-- 3. Exhausting the retry budget returns the last error.
do
  local p, calls = new_with_seq({
    { nil, "request failed (HTTP 503, curl exit 0: )", true },
  }, 2)
  local resp, err = p:chat({ { role = "user", content = "hi" } }, {}, {})
  ok(resp == nil and err ~= nil, "exhausted retries return an error")
  ok(calls() == 3, "1 attempt + 2 retries (got " .. calls() .. ")")
end

-- 4. Classification: only transient HTTP/curl failures are retryable.
ok(Provider._retryable_http(429) == true, "HTTP 429 is retryable")
ok(Provider._retryable_http(503) == true, "HTTP 503 is retryable")
ok(Provider._retryable_http(400) == false, "HTTP 400 is not retryable")
ok(Provider._retryable_http(401) == false, "HTTP 401 is not retryable")
ok(Provider._retryable_curl(28) == true, "curl exit 28 (timeout) is retryable")
ok(Provider._retryable_curl(56) == true, "curl exit 56 (reset) is retryable")
ok(Provider._retryable_curl(22) == false, "curl exit 22 (HTTP error) is not retryable")

-- 5. The thinking block rides on the request body by default and a per-call
--    `thinking = false` drops it (the compaction summarizer asks for that).
do
  local captured
  Provider._round_trip = function(_, body_str)
    captured = body_str
    return { content = "ok" }
  end
  local p = Provider:new({ model = "m", base_url = "http://x", request_retries = 0 })
  p:chat({ { role = "user", content = "hi" } }, {}, {})
  ok(captured and captured:find('"thinking"', 1, true) ~= nil,
    "a normal request body carries the thinking block")
  p:chat({ { role = "user", content = "hi" } }, {}, { thinking = false })
  ok(captured and captured:find('"thinking"', 1, true) == nil,
    "thinking = false removes the thinking block from the body")
  ok(captured and captured:find('"reasoning_effort"', 1, true) == nil,
    "thinking = false also drops reasoning_effort")
end

if fail == 0 then print("\nALL PASS") else print("\n" .. fail .. " FAILED"); os.exit(1) end
