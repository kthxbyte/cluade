-- A long command can run as a background job: bash run_in_background returns a
-- job id; job_output streams the new output and the terminal status; job_list
-- shows every job; job_kill terminates a running one. Logs live in
-- <cwd>/.cluade/jobs, which ignores itself.

package.path = "./?.lua;./?/init.lua;" .. package.path
local T = require("tools")
local Agent = require("agent")

local fail = 0
local function ok(cond, msg)
  if cond then print("  ok  - " .. msg) else print("  FAIL- " .. msg); fail = fail + 1 end
end

local base = os.tmpname(); os.remove(base)
os.execute("mkdir -p '" .. base .. "'")
T._reset_jobs()

local function has(list, name)
  for _, n in ipairs(list) do if n == name then return true end end
  return false
end

-- 1. Schema, permissions and toolset gating.
do
  local defs = T.get_definitions({ "job_output", "job_kill", "job_list" })
  ok(#defs == 3, "the three job tools have definitions")
  ok(T.get_permission("job_output") == "allow" and T.get_permission("job_kill") == "allow",
    "the job tools default to allow")
  ok(type(T.get_definitions({ "bash" })[1]["function"].parameters.properties.run_in_background) == "table",
    "bash advertises run_in_background")
  local normal = Agent._tool_names({})
  ok(has(normal, "job_output") and has(normal, "job_list") and has(normal, "job_kill"),
    "the job tools are in the normal toolset")
  ok(not has(Agent._tool_names({ subagent = true }), "job_output"),
    "subagent runs (ephemeral child process) get no job tools")
end

-- 2. A fast job completes: output, status and exit code.
local job1
do
  local r = T.execute(base, "bash", { command = "echo hello-from-job", run_in_background = true })
  ok(r.status == "ok", "run_in_background starts a job")
  job1 = r.output:match("(job%-%d+)")
  ok(job1 ~= nil and r.output:find("started background job", 1, true) ~= nil,
    "the result names the job (" .. r.output .. ")")
  local out = T.execute(base, "job_output", { job_id = job1, wait = 5 })
  ok(out.status == "ok", "job_output succeeds")
  ok(out.output:find("hello%-from%-job") ~= nil, "the job output is returned")
  ok(out.output:find("%[status: exited 0%]") ~= nil, "the exit status is reported")
  local again = T.execute(base, "job_output", { job_id = job1 })
  ok(again.output:find("(no new output)", 1, true) ~= nil, "a second read returns only new output")
  ok(again.output:find("exited 0", 1, true) ~= nil, "the status is still reported")
  local gi = io.open(base .. "/.cluade/jobs/.gitignore", "r")
  local gib = gi and gi:read("*a") or ""
  if gi then gi:close() end
  ok(gib:find("*", 1, true) ~= nil, "the jobs directory ignores itself in git")
end

-- 3. stderr and a non-zero exit code land in the same log.
do
  local r = T.execute(base, "bash", { command = "echo oops >&2; exit 7", run_in_background = true })
  local id = r.output:match("(job%-%d+)")
  local out = T.execute(base, "job_output", { job_id = id, wait = 5 })
  ok(out.output:find("oops", 1, true) ~= nil, "stderr is captured")
  ok(out.output:find("exited 7", 1, true) ~= nil, "a non-zero exit is reported (" .. out.output .. ")")
end

-- 4. A long job reports running, is listed, and can be killed.
do
  local r = T.execute(base, "bash", { command = "sleep 30", run_in_background = true })
  local id = r.output:match("(job%-%d+)")
  ok(id ~= nil, "the long job started")
  local out = T.execute(base, "job_output", { job_id = id })
  ok(out.output:find("%[status: running%]") ~= nil, "a live job reports running")
  local list = T.execute(base, "job_list", {})
  ok(list.status == "ok" and list.output:find(id, 1, true) ~= nil, "job_list lists the job")
  ok(list.output:find("%[bash%]") ~= nil, "job_list names the kind")
  ok(list.output:find("sleep 30", 1, true) ~= nil, "job_list shows the label")
  local kill = T.execute(base, "job_kill", { job_id = id })
  ok(kill.status == "ok" and kill.output:find("killed", 1, true) ~= nil, "job_kill succeeds")
  local after = T.execute(base, "job_output", { job_id = id })
  ok(after.output:find("%[status: killed%]") ~= nil, "the killed job reports killed")
  local kill2 = T.execute(base, "job_kill", { job_id = id })
  ok(kill2.status == "ok" and kill2.output:find("not running", 1, true) ~= nil,
    "killing a finished job is a no-op with a clear message")
end

-- 5. Unknown job ids are errors.
do
  local out = T.execute(base, "job_output", { job_id = "job-99" })
  ok(out.status == "error" and out.error:find("unknown job", 1, true) ~= nil, "unknown job_output errors")
  local kill = T.execute(base, "job_kill", { job_id = "job-99" })
  ok(kill.status == "error", "unknown job_kill errors")
end

-- 6. A bad workdir is reported as a failed job, not as killed. (Runs before
-- the registry reset: ids restart at job-1 after it, which would reuse a
-- finished job's .exit file and read a stale status.)
do
  local r = T.execute(base, "bash", { command = "ls", workdir = "/nonexistent-workdir-xyz", run_in_background = true })
  local id = r.output:match("(job%-%d+)")
  ok(id ~= nil, "the job still starts")
  local out = T.execute(base, "job_output", { job_id = id, wait = 5 })
  ok(out.output:find("[status: exited 1]", 1, true) ~= nil,
    "a failed cd reports exited 1 (" .. tostring(out.output) .. ")")
end

-- 7. An empty registry lists cleanly.
do
  T._reset_jobs()
  local list = T.execute(base, "job_list", {})
  ok(list.status == "ok" and list.output == "(no background jobs)", "no jobs is reported")
end

-- 8. A reused job id does not inherit the previous run's exit file.
do
  T._reset_jobs()   -- next job is job-1 again
  os.execute("mkdir -p '" .. base .. "/.cluade/jobs'")
  local stale = io.open(base .. "/.cluade/jobs/job-1.exit", "w")
  stale:write("9\n"); stale:close()
  local r = T.execute(base, "bash", { command = "echo fresh", run_in_background = true })
  local id = r.output:match("(job%-%d+)")
  ok(id == "job-1", "the reused id is job-1 (got " .. tostring(id) .. ")")
  local out = T.execute(base, "job_output", { job_id = id, wait = 5 })
  ok(out.output:find("fresh", 1, true) ~= nil, "the new job's output is returned")
  ok(out.output:find("exited 9", 1, true) == nil, "the stale exit code is not inherited (" .. tostring(out.output) .. ")")
  ok(out.output:find("[status: exited 0]", 1, true) ~= nil, "the new job reports its own exit status")
end

os.execute("rm -rf '" .. base .. "'")
if fail == 0 then print("\nALL PASS") else print("\n" .. fail .. " FAILED"); os.exit(1) end
