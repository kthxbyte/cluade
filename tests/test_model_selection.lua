-- A model choice should survive a resume, and a mid-session switch should be
-- visible in history instead of silently making older turns look like they came
-- from the new model. Store owns the session, so the selection helpers live
-- there: apply_model records a change and appends a one-line notice (only when
-- there is history); resolve_model lets a recorded choice win over a config
-- default, while an explicit CLI override wins and is logged.

package.path = "./?.lua;./?/init.lua;" .. package.path
local Store = require("store")

local fail = 0
local function ok(cond, msg)
  if cond then print("  ok  - " .. msg) else print("  FAIL- " .. msg); fail = fail + 1 end
end

-- 1. A changed model is recorded and announced.
do
  local session = { id = "t", messages = { { role = "user", content = "hi" } }, model = "A" }
  local config = { model = "A" }
  local changed = Store.apply_model(session, config, "B")
  ok(changed == true, "apply_model reports the change")
  ok(config.model == "B" and session.model == "B", "config and session carry the new model")
  local last = session.messages[#session.messages]
  ok(last.role == "user" and last.content:find("model changed", 1, true) ~= nil,
    "a model-switch notice is appended")
  ok(last.content:find("A", 1, true) ~= nil and last.content:find("B", 1, true) ~= nil,
    "the notice names the old and new model")
end

-- 2. Re-selecting the same model adds nothing.
do
  local session = { id = "t", messages = { { role = "user", content = "hi" } }, model = "B" }
  local config = { model = "B" }
  local n = #session.messages
  ok(Store.apply_model(session, config, "B") == false, "same model is not a change")
  ok(#session.messages == n, "no notice for an unchanged model")
end

-- 3. A switch on an empty session records the model without a notice.
do
  local session = { id = "t", messages = {}, model = "A" }
  local config = { model = "A" }
  Store.apply_model(session, config, "B")
  ok(session.model == "B" and config.model == "B", "empty session records the model")
  ok(#session.messages == 0, "empty session gets no notice")
end

-- 4. A recorded model wins over a config-file default on resume.
do
  local session = { id = "t", messages = { { role = "user", content = "x" } }, model = "A" }
  local config = { model = "B" }
  Store.resolve_model(session, config, nil)
  ok(config.model == "A" and session.model == "A", "recorded model wins on resume")
  ok(#session.messages == 1, "no notice when the recorded model wins")
end

-- 5. An explicit override wins over the recorded model and is announced.
do
  local session = { id = "t", messages = { { role = "user", content = "x" } }, model = "A" }
  local config = { model = "B" }
  Store.resolve_model(session, config, "B")
  ok(config.model == "B" and session.model == "B", "explicit model overrides the record")
  local last = session.messages[#session.messages]
  ok(#session.messages == 2 and last.content:find("model changed", 1, true) ~= nil,
    "explicit override logs a notice")
end

-- 6. An explicit model on a legacy (unrecorded) session just records it.
do
  local session = { id = "t", messages = {} }
  local config = { model = "C" }
  Store.resolve_model(session, config, "C")
  ok(session.model == "C", "legacy session adopts the explicit model")
  ok(#session.messages == 0, "no notice without history")
end

-- 7. A new session adopts the configured model.
do
  local session = { id = "t", messages = {} }
  local config = { model = "C" }
  Store.resolve_model(session, config, nil)
  ok(session.model == "C", "new session records the configured model")
end

-- 8. The model survives a save/load round-trip.
do
  local tmp = os.tmpname(); os.remove(tmp)
  os.execute("mkdir -p '" .. tmp .. "'")
  Store.save_session(tmp, "m", {
    id = "m", cwd = tmp, model = "D",
    messages = { { role = "user", content = "hi" } },
  })
  local loaded = Store.load_session(tmp, "m")
  ok(loaded and loaded.model == "D", "session model persists across save/load")
  os.execute("rm -rf '" .. tmp .. "'")
end

if fail == 0 then print("\nALL PASS") else print("\n" .. fail .. " FAILED"); os.exit(1) end
