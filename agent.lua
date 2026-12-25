local json = require("vendor.json")
local Content = require("content")
local Store = require("store")
local c = require("colors")
local LoopDetect = require("loopdetect")
local dangercheck = require("dangercheck")

local Agent = {}

-- Smart bash gate: even when bash is otherwise allowed, escalate a catastrophic
-- command to a prompt. Only applies to an allowed bash call; never downgrades
-- deny, never touches a tool already set to ask, never gates non-bash tools.
-- Returns: effective_permission, flag_reason (reason is nil unless escalated).
-- Shared with Store (the single definition) so a loaded session is healed before
-- its first run, not only on the next replay.
Agent.repair_tool_history = Store.repair_tool_history

-- Old tool results are the cheapest context to give back: when the context is
-- over its threshold every role="tool" history entry over PRUNE_THRESHOLD keeps
-- its head and tail, deterministically, with no model call. When the entry is
-- the JSON result envelope the cut goes on `output` so the message stays valid
-- JSON. The marker makes a second pass a no-op.
Agent.PRUNE_THRESHOLD = 8192
Agent.PRUNE_HEAD = 4096
Agent.PRUNE_TAIL = 1024
Agent.PRUNE_MARK = "\n\n[... tool result middle pruned ...]\n\n"

local function _prune_text(text)
  if type(text) ~= "string" or #text <= Agent.PRUNE_THRESHOLD then return text, false end
  if text:find(Agent.PRUNE_MARK, 1, true) then return text, false end
  return text:sub(1, Agent.PRUNE_HEAD) .. Agent.PRUNE_MARK .. text:sub(-Agent.PRUNE_TAIL), true
end

function Agent.prune_tool_results(messages)
  local pruned = 0
  for _, m in ipairs(messages) do
    if m.role == "tool" and type(m.content) == "string"
      and #m.content > Agent.PRUNE_THRESHOLD then
      local ok, parsed = pcall(json.decode, m.content)
      if ok and type(parsed) == "table" and type(parsed.output) == "string" then
        local cut, did = _prune_text(parsed.output)
        if did then
          parsed.output = cut
          m.content = json.encode(parsed)
          pruned = pruned + 1
        end
      else
        local cut, did = _prune_text(m.content)
        if did then
          m.content = cut
          pruned = pruned + 1
        end
      end
    end
  end
  return pruned
end

-- Render a tool call for --show-tools-json: "<name> <raw arguments>". The
-- arguments string is shown verbatim (it's the JSON the model emitted), so a
-- malformed or oddly-shaped payload is visible before cluade parses it.
function Agent._format_tool_json(tc)
  local fn = (type(tc) == "table" and tc["function"]) or {}
  local name = fn.name or "?"
  local args = fn.arguments
  if type(args) ~= "string" then
    args = (args == nil) and "{}" or json.encode(args)
  end
  return name .. " " .. args
end

-- The green on-execution label: tool name + its parameters. skill shows its
-- skill name; compact omits its (long) summary; everything else shows the raw
-- argument JSON, truncated to keep the label to one tidy line.
function Agent._tool_label(name, params, args_str)
  if name == "skill" and type(params) == "table" and params.name then
    return "using skill: " .. params.name
  end
  if name == "compact" then
    return "using tool: compact"
  end
  if name == "ask" then
    return "using tool: ask"
  end
  local args = (type(args_str) == "string") and args_str or json.encode(params or {})
  if #args > 200 then args = args:sub(1, 200) .. "..." end
  return "using tool: " .. name .. " " .. args
end

-- Pretty-print a decoded value as indented JSON (pure Lua, no external tools).
-- Scalars delegate to json.encode (consistent escaping); objects indent with
-- sorted keys for deterministic output; arrays put one element per line. Used
-- only for the decoded debug layer -- the raw-body layer stays literal.
function Agent._pretty_json(v, indent)
  if type(v) ~= "table" then return json.encode(v) end
  if next(v) == nil then return json.encode(v) end   -- empty {} or []
  indent = indent or ""
  local child = indent .. "  "
  local n = 0
  for _ in pairs(v) do n = n + 1 end
  local parts = {}
  if n == #v then
    for i = 1, n do parts[i] = child .. Agent._pretty_json(v[i], child) end
    return "[\n" .. table.concat(parts, ",\n") .. "\n" .. indent .. "]"
  end
  local keys = {}
  for k in pairs(v) do keys[#keys + 1] = k end
  table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
  for _, k in ipairs(keys) do
    parts[#parts + 1] = child .. json.encode(tostring(k)) .. ": " .. Agent._pretty_json(v[k], child)
  end
  return "{\n" .. table.concat(parts, ",\n") .. "\n" .. indent .. "}"
end

-- Build the --show-tools-json debug block for a response, in three layers:
--   [raw response body]   the literal wire bytes (when captured by the provider)
--   [tool_calls decoded]  the full decoded structure, pretty-printed (envelope + all)
--   [tool-call json] ...  one compact "<name> <args>" line per call
function Agent._format_tools_debug(response)
  local out = {}
  if response.raw_body then
    out[#out + 1] = "[raw response body]\n" .. response.raw_body
  end
  if response.tool_calls then
    local header = "[tool_calls decoded]"
    if response.reasoning_content and #response.reasoning_content > 0 then
      header = '[tool_calls decoded - reasoning: "' .. response.reasoning_content .. '"]'
    end
    out[#out + 1] = header .. "\n" .. Agent._pretty_json(response.tool_calls)
    for _, tc in ipairs(response.tool_calls) do
      out[#out + 1] = "[tool-call json] " .. Agent._format_tool_json(tc)
    end
  end
  return table.concat(out, "\n")
end

-- The toolset for a run. A subagent never receives the `subagent` tool, so
-- recursion is capped at depth 1 by construction (no counter needed). Plan mode
-- (--plan, the REPL /plan command, or a plan subagent) is read-only by toolset:
-- no write, edit or bash. A build subagent keeps the full set (minus subagent)
-- so it can create/edit/delete files unattended.
function Agent._tool_names(config)
  config = config or {}
  if config.plan then
    local names = { "read", "grep", "glob", "web_search", "web_fetch", "compact", "session_search", "skill" }
    if config.vision == true then names[#names + 1] = "view_image" end
    return names
  end
  local names = { "read", "write", "edit", "bash", "glob", "grep",
    "web_search", "web_fetch", "compact", "skill", "subagent", "ask", "set_title",
    "todo_write", "job_output", "job_kill", "job_list", "session_search" }
  if config.vision == true then names[#names + 1] = "view_image" end
  -- `subagent`/`ask` need a human, so they're dropped in an unattended --subagent
  -- run; the job tools belong to this process's registry, absent in a child;
  -- `set_title`/`todo_write` write to a persisted session, so they're dropped in
  -- any ephemeral run (--subagent or --no-session).
  local out = {}
  for _, n in ipairs(names) do
    local drop = ((n == "subagent" or n == "ask" or n == "job_output" or n == "job_kill"
      or n == "job_list") and config.subagent)
      or ((n == "set_title" or n == "todo_write") and config.ephemeral)
    if not drop then out[#out + 1] = n end
  end
  return out
end

-- Resolve the effective permission for a tool call. `subagent` is true in
-- unattended --subagent mode, where the single rule is: no human to approve, so
-- anything that would prompt is refused. A dangercheck hit (normally an "ask")
-- becomes a hard "deny"; any base "ask" becomes "deny". "allow" stays "allow",
-- so the knife still cuts -- write/edit and ordinary bash run unattended.
function Agent._effective_perm(base, name, params, subagent)
  if base == "allow" and name == "bash" and type(params) == "table" and params.command then
    local reason = dangercheck.match(params.command)
    if reason then return (subagent and "deny" or "ask"), reason end
  end
  if subagent and base == "ask" then
    return "deny", "no human to approve in --subagent mode"
  end
  return base, nil
end

-- The claim-free fallback base. In normal operation the host-fitted prompt in
-- config.system_prompt (built by hostprobe at first run / drift) is used
-- instead; this stands in only when a config has none (e.g. tests, old config).
local SYSTEM_PROMPT = require("hostprobe").BASE

-- Render the one-line run status from real usage figures. context_tokens is the
-- latest prompt_tokens (actual window occupancy); completion_tokens is the
-- session's cumulative output; the cache ratio and elapsed are shown only when
-- available. ASCII separators keep it legible on a serial console.
function Agent.format_status(o)
  local limit = o.context_limit or 200000
  local ctx = o.context_tokens or 0
  local pct = math.floor(ctx / limit * 100 * 10) / 10
  local parts = {
    o.model or "?",
    string.format("ctx %d/%d (%.1f%%)", ctx, limit, pct),
    string.format("%d out", o.completion_tokens or 0),
  }
  local hit, miss = o.cache_hit or 0, o.cache_miss or 0
  if hit + miss > 0 then
    parts[#parts + 1] = string.format("cache %d%%", math.floor(hit / (hit + miss) * 100 + 0.5))
  end
  if o.elapsed then parts[#parts + 1] = o.elapsed .. "s" end
  return table.concat(parts, " - ")
end

function Agent:init(config, cwd)
  self.config = config
  self.cwd = cwd
  self.tools = require("tools")
  -- Apply config-provided permissions as overrides on top of the tool defaults.
  -- Only the tools named in config change; everything else keeps tools.lua's
  -- defaults. (cluade.lua's --yes runs after this, so it still wins.)
  if type(config.permissions) == "table" then
    self.tools.set_permissions(config.permissions)
  end
  if config.observe_writes ~= nil then
    self.tools.set_observe_writes(config.observe_writes)
  end
  if config.sessions_dir then self.tools.set_sessions_dir(config.sessions_dir) end
  return self
end

-- Terminal-mode seams (overridable in tests). The real versions shell out to
-- stty against the controlling terminal so a permission prompt is always
-- canonical + echoed, even when the interactive REPL has left the terminal in
-- raw (-icanon -echo) mode. The prior mode is captured and restored exactly, so
-- one-shot mode (already cooked) is unaffected and the terminal is never left
-- in raw mode after a prompt.
function Agent._tty_save()
  local f = io.popen("stty -g 2>/dev/null </dev/tty")
  if not f then return nil end
  local saved = f:read("*l")
  f:close()
  if saved and #saved > 0 then return saved end
  return nil
end

function Agent._tty_cooked()
  os.execute("stty icanon echo 2>/dev/null </dev/tty")
end

function Agent._tty_restore(saved)
  os.execute("stty " .. saved .. " 2>/dev/null </dev/tty")
end

function Agent._read_line()
  return io.read("*l")
end

function Agent:prompt_yes_no(question)
  local saved = Agent._tty_save()
  if saved then Agent._tty_cooked() end
  io.write(question .. " [y/N] ")
  io.flush()
  local answer = Agent._read_line()
  if saved then Agent._tty_restore(saved) end
  return (answer and answer:lower():match("^y")) and true or false
end

-- Separates the persistent base of the system message (SYSTEM_PROMPT, or a
-- compaction summary) from the per-turn augmentations rebuilt below. Anything
-- from this marker onward is regenerated each run, so it never accumulates.
local AUGMENT_MARK = "\n\n-- cluade session context (rebuilt each turn) --\n\n"

-- Steps an open todo list may stay unchanged before the model is nudged to
-- reconcile it. A seam: tests lower it.
Agent.TODO_NUDGE_STEPS = 16

-- One "[status] content" line per item. Public and guarded: session.todos can
-- come from a hand-edited or corrupt session file, so a missing status or
-- content must render as a placeholder instead of raising. Shared by the
-- per-turn augmentations, the run-loop nudge and the REPL /todos command.
function Agent._todo_lines(todos)
  local lines = {}
  for _, t in ipairs(todos or {}) do
    lines[#lines + 1] = "[" .. tostring(t.status or "pending") .. "] " .. tostring(t.content or "")
  end
  return table.concat(lines, "\n")
end

-- The per-turn additions to the system message: the available-skills list, the
-- ./CLAUDE.md instructions, and the session goal/todo list when set. Recomputed
-- fresh every turn so they appear exactly once regardless of how many turns or
-- resumes a session has had. `session` is optional (older callers pass none).
function Agent:_augmentations(want_title, session)
  local parts = {}
  local skills = self.tools._scan_skills and self.tools._scan_skills() or {}
  if #skills > 0 then
    local lines = {}
    for _, s in ipairs(skills) do
      lines[#lines + 1] = "- " .. s.name .. ": " .. (s.description:sub(1, 80))
    end
    parts[#parts + 1] = "Available skills (use skill() to load):\n" .. table.concat(lines, "\n")
  end
  local instructions = self:_read_instructions()
  if instructions then parts[#parts + 1] = instructions end
  if session and type(session.goal) == "string" and #session.goal > 0 then
    parts[#parts + 1] = "Current goal (keep working toward it until the user changes or clears it):\n"
      .. session.goal
  end
  -- Plan mode removes set_title and todo_write from the toolset, so nudging the
  -- model toward them would point at tools it does not have.
  local plan = self.config and self.config.plan
  local ephemeral = self.config and self.config.ephemeral
  if not plan and not ephemeral and session and type(session.todos) == "table" and #session.todos > 0 then
    parts[#parts + 1] = "Current todo list (update it with todo_write, passing the complete replacement array):\n"
      .. Agent._todo_lines(session.todos)
  end
  if want_title and not plan then
    parts[#parts + 1] = "Name this session: once its purpose is clear (after a message or two), call set_title once with a concise 3-6 word title. Decide it yourself; don't ask."
  end
  return table.concat(parts, "\n\n")
end

-- Per-file precedence follows opencode: AGENTS.md (the cross-tool standard)
-- first, CLAUDE.md as the Claude-Code-compatible fallback, GEMINI.md last.
-- Returns name, content for the first non-empty file present in `dir`, else nil.
function Agent._first_instr_in(dir)
  for _, name in ipairs({ "AGENTS.md", "CLAUDE.md", "GEMINI.md" }) do
    local f = io.open(dir .. "/" .. name, "r")
    if f then
      local content = f:read("*a")
      f:close()
      if content and #content > 0 then return name, content end
    end
  end
  return nil
end

-- True if `dir` is a git root (a .git directory, or a .git file for worktrees).
function Agent._has_git(dir)
  local f = io.open(dir .. "/.git/HEAD", "r")        -- normal repo (.git is a dir)
  if f then f:close(); return true end
  f = io.open(dir .. "/.git", "r")                   -- worktree (.git is a file)
  if f then f:close(); return true end
  return false
end

-- Resolve a path to absolute so the parent-walk is well defined. cluade usually
-- gets cwd from $PWD (already absolute); this only shells out for a relative one.
function Agent._abspath(p)
  if p:sub(1, 1) == "/" then return p end
  local f = io.popen("cd '" .. p:gsub("'", "'\\''") .. "' 2>/dev/null && pwd -P")
  local r = f and f:read("*l")
  if f then f:close() end
  return (r and #r > 0) and r or p
end

-- The global instruction directory (~/.cluade), a base layer applied across all
-- projects. A seam so tests can point it elsewhere.
function Agent:_user_dir()
  local home = os.getenv("HOME") or os.getenv("USERPROFILE")
  return home and (home .. "/.cluade") or nil
end

-- Project instructions, opencode-style: a global ~/.cluade file (if any) as a
-- base, then the nearest instruction file found walking up from cwd to the git
-- root (or filesystem root). Global is concatenated ahead of local so a project
-- file overrides personal defaults. Returns the combined block, or nil.
function Agent:_read_instructions()
  local parts = {}

  local gdir = self:_user_dir()
  if gdir then
    local gname, gcontent = Agent._first_instr_in(gdir)
    if gname then
      parts[#parts + 1] = "Global user instructions (from " .. gdir .. "/" .. gname .. "):\n" .. gcontent
    end
  end

  local cwd = Agent._abspath(self.cwd)
  local dir = cwd
  while dir do
    local name, content = Agent._first_instr_in(dir)
    if name then
      local where = (dir == cwd) and ("./" .. name) or (dir .. "/" .. name)
      parts[#parts + 1] = "User instructions (from " .. where .. "):\n" .. content
      break                                          -- nearest match wins
    end
    if Agent._has_git(dir) then break end            -- don't ascend past the repo root
    local parent = dir:match("^(.*)/[^/]+$")
    if not parent or parent == dir then break end
    dir = (parent == "") and "/" or parent
  end

  if #parts == 0 then return nil end
  return table.concat(parts, "\n\n")
end

-- Run one git subcommand in `dir`, returning trimmed stdout ("" on failure).
function Agent._git(dir, args)
  local f = io.popen("git -C '" .. dir:gsub("'", "'\\''") .. "' " .. args .. " 2>/dev/null")
  if not f then return "" end
  local out = f:read("*a") or ""
  f:close()
  return (out:gsub("%s+$", ""))
end

-- Cheap, current session facts for the runtime-context reminder. Deterministic
-- seams (`_abspath`, `_has_git`, `_git`) keep it testable. The snapshot includes
-- the clock time, so it is no longer day-granular; the run loop still diffs it
-- against `session.runtime_context`, so a reminder is only re-emitted when the
-- clock text (or another fact) changes.
function Agent._runtime_body(cwd, model)
  local dir = Agent._abspath(cwd)
  local lines = {
    "Working directory: " .. dir,
    "Date: " .. os.date("%Y-%m-%d"),
    "Time: " .. os.date("%H:%M"),
  }
  if model and #model > 0 then lines[#lines + 1] = "Model: " .. model end
  if Agent._has_git(dir) then
    local branch = Agent._git(dir, "rev-parse --abbrev-ref HEAD")
    if branch ~= "" and branch ~= "HEAD" then
      local dirty = Agent._git(dir, "status --porcelain")
      lines[#lines + 1] = "Git: on branch " .. branch
        .. (#dirty > 0 and " (uncommitted changes)" or " (clean)")
    end
  end
  return table.concat(lines, "\n")
end

-- Wrap the facts as a user-role <system-reminder>. A later snapshot says it
-- replaces earlier ones, so the old reminder can stay in history without
-- rewriting the prefix (KV-cache friendly).
function Agent._runtime_message(body, had_previous)
  local intro = had_previous
    and "The following information describes your current session. It replaces earlier versions of this context, including any retained in conversation summaries."
    or "The following information describes your current session:"
  local escaped = body:gsub("</system%-reminder%s*>", "<\\/system-reminder>")
  return "<system-reminder>\n" .. intro .. "\n\n" .. escaped .. "\n</system-reminder>"
end

-- === history compaction ===
-- Automatic compaction: the oldest span is summarized by the model in a separate
-- request and replaced by a system checkpoint; the newest tail is retained
-- verbatim. Deterministic seams (_retain_start, _span_for_summary) keep it
-- testable without a provider.
Agent.COMPACT_PREAMBLE = "This is an automatically generated checkpoint condensing an earlier span of the conversation to free up context. Treat the captured context as established background and build on it without restating it. Continue the task directly from the messages that follow, without acknowledging this checkpoint."
Agent.COMPACT_SYSTEM_PROMPT = table.concat({
  "You are performing a CONTEXT CHECKPOINT COMPACTION. Create a handoff summary for another LLM that will resume the task.",
  "- Current progress and key decisions made",
  "- Important context, constraints, or user preferences",
  "- What remains to be done (clear next steps)",
  "- Any critical data, examples, or references needed to continue",
  "Be concise, structured, and focused on helping the next LLM seamlessly continue the work.",
  "- Output only the checkpoint text: do not call any tool.",
  "- If the conversation contains an earlier <compacted-summary> block, preserve facts that are still true and merge newer information into this summary instead of copying it forward.",
}, "\n")

local function _msg_tokens(m)
  local content = type(m) == "table" and m.content or ""
  local copy = {}
  if type(m) == "table" then
    for k, v in pairs(m) do
      if k ~= "content" then copy[k] = v end
    end
  end
  copy.content = Content.text_of(content)
  return math.floor(#json.encode(copy) / 3.5)
    + Content.image_count(content) * 768
end
Agent._msg_tokens = _msg_tokens

function Agent._messages_tokens(messages)
  local total = 0
  for _, m in ipairs(messages) do total = total + _msg_tokens(m) end
  return total
end

-- Index of the first message to keep verbatim so the tail fits in
-- `retain_tokens`. Never leaves a role="tool" message without the assistant
-- tool_calls that produced it: a cut on a tool result moves back to that call.
function Agent._retain_start(messages, retain_tokens)
  local i = #messages
  local acc = 0
  while i > 1 and acc + _msg_tokens(messages[i]) <= retain_tokens do
    acc = acc + _msg_tokens(messages[i])
    i = i - 1
  end
  local start = i + 1
  if start > #messages then start = #messages end
  while start > 2 and messages[start].role == "tool" do
    start = start - 1
  end
  return start
end

-- Serialize the span for the summarizer within `budget_chars`, newest messages
-- first, capping any single message, and noting how many were left out. Keeps
-- the summary request itself inside the context window.
function Agent._span_for_summary(span, budget_chars)
  local picked, used = {}, 0
  for i = #span, 1, -1 do
    local message = span[i]
    if type(message) == "table" and type(message.content) == "table" then
      local copy = {}
      for k, v in pairs(message) do
        if k ~= "content" then copy[k] = v end
      end
      copy.content = Content.text_of(message.content)
      message = copy
    end
    local text = json.encode(message)
    local room = budget_chars - used
    if room <= 200 then break end
    if #text > 4000 then text = text:sub(1, 4000) .. "... [truncated]" end
    if #text > room then text = text:sub(1, room) .. "... [truncated]" end
    table.insert(picked, 1, text)
    used = used + #text
  end
  local omitted = #span - #picked
  if omitted > 0 then
    table.insert(picked, 1, "[... " .. omitted .. " earlier messages omitted for length]")
  end
  return table.concat(picked, "\n")
end

-- Providers report an over-window request in prose, not a stable code. These
-- patterns cover the common wordings (OpenAI, DeepSeek, Anthropic, Gemini,
-- gateways) and require context/prompt wording: a bare "too long" or "too many
-- tokens" is timeout or rate-limit prose, which compaction cannot fix.
local CONTEXT_ERROR_PATTERNS = {
  "context[%s_%-]*length", "context[%s_%-]*window", "maximum context", "max context",
  "prompt[%s_]+is[%s_]+too[%s_]+long", "prompt[%s_]+too[%s_]+long",
  "input[%s_]+is[%s_]+too[%s_]+long", "input[%s_]+too[%s_]+long",
  "request[%s_]+is[%s_]+too[%s_]+long",
  "exceed%a*[%s_]+the[%s_]+maximum[%s_]+number[%s_]+of[%s_]+tokens",
  "exceed%a*[%s_]+the[%s_]+maximum[%s_]+tokens",
  "exceed%a*[%s_]+the[%s_]+max[%s_]+tokens",
  "exceed%a*[%s_]+the[%s_]+allowed[%s_]+tokens",
  "exceed%a*[%s_]+the[%s_]+supported[%s_]+tokens",
  "reduce[%s_]+the[%s_]+length[%s_]+of[%s_]+the[%s_]+messages",
}

function Agent._is_context_error(err)
  if type(err) ~= "string" then return false end
  local s = err:lower()
  for _, p in ipairs(CONTEXT_ERROR_PATTERNS) do
    if s:find(p) then return true end
  end
  return false
end

-- Summarize messages[2 .. start-1] into a checkpoint spliced into the system
-- message and keep messages[start..#] verbatim. Returns new_messages, or nil,
-- reason when there is nothing to compact, the summary call failed, or the
-- result would not shrink the history.
function Agent:compact_history(llm, messages, opts)
  opts = opts or {}
  local config = self.config
  local limit = config.context_limit or 200000
  local retain_tokens = opts.retain_tokens
    or math.floor(limit * (opts.retain_ratio or config.compact_retain_ratio or 0.16))
  if #messages < 4 then return nil, "no compactable history yet" end
  local start = Agent._retain_start(messages, retain_tokens)
  local span = {}
  for i = 2, start - 1 do span[#span + 1] = messages[i] end
  if #span == 0 then return nil, "no compactable history yet" end

  -- A previous checkpoint lives in the persistent base (before the augmentation
  -- marker). Collapse it down to the original base prompt so repeated
  -- compactions replace the old checkpoint instead of stacking them, and hand
  -- the old summary to the summarizer so still-true facts can be merged.
  local sys = messages[1].content
  local mark = sys:find(AUGMENT_MARK, 1, true)
  local base = mark and sys:sub(1, mark - 1) or sys
  local earlier = base:match("<compacted%-summary>%s*(.-)%s*</compacted%-summary>")
  if earlier then
    local p = base:find(Agent.COMPACT_PREAMBLE, 1, true)
    if p then
      base = (base:sub(1, p - 1):gsub("%s+$", ""))
    else
      base = (base:gsub("<compacted%-summary>.-</compacted%-summary>", ""):gsub("%s+$", ""))
    end
  end

  local budget = math.floor(limit * 0.5 * 3.5) - #(earlier or "")
  if budget < 1000 then budget = 1000 end
  local user_content = "Conversation span to condense (one JSON message per line):\n\n"
    .. Agent._span_for_summary(span, budget) .. "\n\nProduce the checkpoint summary now."
  if earlier then
    user_content = "Earlier checkpoint summary (merge facts that are still true into the new summary instead of copying them forward):\n<compacted-summary>\n"
      .. earlier .. "\n</compacted-summary>\n\n" .. user_content
  end
  local req = {
    { role = "system", content = Agent.COMPACT_SYSTEM_PROMPT },
    { role = "user", content = user_content },
  }
  local resp, err = llm:chat(req, nil, {
    max_tokens = config.compact_max_tokens or 2048,
    timeout = config.request_timeout or 600,
    -- The summary is a plain handoff note: thinking tokens would only eat into
    -- the budget and can push the summary itself past max_tokens.
    thinking = false,
  })
  if not resp then return nil, "summary request failed: " .. tostring(err) end
  if resp.finish_reason == "length" or resp.finish_reason == "max_tokens" then
    return nil, "the summary was truncated"
  end
  local summary = (resp.content or ""):gsub("^%s+", ""):gsub("%s+$", "")
  if #summary == 0 then return nil, "summary was empty" end

  local new_system = base .. "\n\n" .. Agent.COMPACT_PREAMBLE
    .. "\n<compacted-summary>\n" .. summary .. "\n</compacted-summary>"
  local aug = self:_augmentations(opts.want_title, opts.session)
  if #aug > 0 then new_system = new_system .. AUGMENT_MARK .. aug end
  local new_messages = { { role = "system", content = new_system } }
  for i = start, #messages do new_messages[#new_messages + 1] = messages[i] end
  if Agent._messages_tokens(new_messages) >= Agent._messages_tokens(messages) then
    return nil, "the summary would not shrink the context"
  end
  return new_messages
end

function Agent:run(session, input, attachment_parts)
  local provider = require("provider")
  local HttpProvider = provider
  local llm = HttpProvider:new(self.config)

  -- Quiet (--subagent) mode: route all progress chatter to stderr and emit only
  -- the final assistant message to stdout, so a parent can capture the result
  -- cleanly. Done by swapping io.write/io.flush for the duration of the run and
  -- restoring them before printing the captured answer to the real stdout.
  local quiet = self.config.quiet
  local _real_write, _real_flush = io.write, io.flush
  if quiet then
    io.write = function(...) return io.stderr:write(...) end
    io.flush = function() return io.stderr:flush() end
  end
  local last_content = nil

  local messages = {}
  for _, m in ipairs(session.messages) do
    messages[#messages + 1] = m
  end

  if #messages == 0 then
    messages[1] = { role = "system", content = self.config.system_prompt or SYSTEM_PROMPT }
  end

  -- Heal any orphan tool_calls a prior interrupted write left in the history
  -- before the provider replays it.
  messages = Agent.repair_tool_history(messages)

  -- Rebuild the system message fresh: keep its persistent base (everything
  -- before the marker, i.e. SYSTEM_PROMPT or a compaction summary) and re-add
  -- the per-turn augmentations. Appending unconditionally would duplicate the
  -- skills list and ./CLAUDE.md instructions on every turn of a resumed session.
  local content = messages[1].content
  local mark = content:find(AUGMENT_MARK, 1, true)
  local base = mark and content:sub(1, mark - 1) or content
  local aug = self:_augmentations((not self.config.ephemeral) and (not session.title or session.title == ""), session)
  messages[1].content = (#aug > 0) and (base .. AUGMENT_MARK .. aug) or base

  if input then
    local content = input
    if attachment_parts and #attachment_parts > 0 then
      content = { { type = "text", text = input } }
      for _, part in ipairs(attachment_parts) do
        content[#content + 1] = part
      end
    end
    messages[#messages + 1] = { role = "user", content = content }
  end

  -- Runtime context: current cheap facts, emitted only when they differ from the
  -- last snapshot so an unchanged turn leaves the prefix untouched.
  if self.config.runtime_context ~= false then
    local body = Agent._runtime_body(self.cwd, self.config.model)
    if body and #body > 0 and body ~= session.runtime_context then
      messages[#messages + 1] = {
        role = "user",
        content = Agent._runtime_message(body, session.runtime_context ~= nil),
      }
      session.runtime_context = body
    end
  end

  local tool_names = Agent._tool_names(self.config)
  local tool_defs = self.tools.get_definitions(tool_names)
  local total_tokens = 0
  -- Real usage from the provider payload: the latest prompt_tokens is the actual
  -- context occupancy; completion/cache totals accumulate across the run.
  local last_prompt_tokens = nil
  local completion_total, cache_hit_total, cache_miss_total = 0, 0, 0

  local function _estimate_total()
    local total = 0
    for _, m in ipairs(messages) do
      total = total + _msg_tokens(m)
    end
    return total
  end

  local stopped_reason = "limit"
  local last_step = 0
  local detector = LoopDetect.new()
  local todo_steps = 0
  -- Context size at which auto-compaction last refused. A refusal (the summary
  -- call failed, or would not shrink the history) is not worth re-asking on
  -- every step: skip until the context has grown by 10%.
  local compact_refused_at = nil
  for step = 1, self.config.max_steps do
    last_step = step
    io.write(c.step("[step " .. step .. "] thinking..."))
    io.flush()

    local t0 = os.time()
    local response, err
    local overflow_left = tonumber(self.config.overflow_retries)
    if overflow_left == nil then overflow_left = 1 end
    repeat
      response, err = llm:chat(messages, tool_defs, { timeout = self.config.request_timeout or 600, max_tokens = self.config.max_tokens or 131072 })
      local retry = false
      if not response and Agent._is_context_error(err) and overflow_left > 0 then
        overflow_left = overflow_left - 1
        -- Maximum reduction: keep only the last message, summarize the rest.
        local new, cerr = self:compact_history(llm, messages, {
          retain_tokens = 0,
          session = session,
          want_title = (not self.config.ephemeral) and (not session.title or session.title == ""),
        })
        if new then
          messages = new
          last_prompt_tokens = nil
          session.runtime_context = nil
          io.write(c.yellow("\n[context overflow: compacted the history, retrying]") .. "\n")
          retry = true
        else
          io.write(c.yellow("\n[context overflow: could not compact the history: "
            .. tostring(cerr) .. "]") .. "\n")
        end
      end
      if not retry then break end
    until false
    local elapsed = os.time() - t0

    if not response then
      io.write("\n" .. c.red("[provider error: " .. err .. "]") .. "\n")
      stopped_reason = "error"
      break
    end

    if response.usage then
      local u = response.usage
      total_tokens = total_tokens + (u.total_tokens or u.completion_tokens or 0)
      if u.prompt_tokens then last_prompt_tokens = u.prompt_tokens end
      completion_total = completion_total + (u.completion_tokens or 0)
      cache_hit_total = cache_hit_total + (u.prompt_cache_hit_tokens or 0)
      cache_miss_total = cache_miss_total + (u.prompt_cache_miss_tokens or 0)
    end

    messages[#messages + 1] = {
      role = "assistant",
      content = response.content or "",
    }
    if response.reasoning_content then
      messages[#messages].reasoning_content = response.reasoning_content
    end
    if response.tool_calls then
      messages[#messages].tool_calls = response.tool_calls
    end

    if response.reasoning_content then
      io.write("\n" .. c.dim("[reasoned for " .. elapsed .. "s, " .. #response.reasoning_content .. " chars]") .. "\n")
    else
      io.write("\n" .. c.dim("[took " .. elapsed .. "s]") .. "\n")
    end
    if response.content and #response.content > 0 then
      last_content = response.content
      io.write("\n" .. response.content .. "\n")
      io.flush()
    end

    if response.tool_calls and #response.tool_calls > 0 then
      if self.config.show_tools_json then
        io.write(c.step(Agent._format_tools_debug(response)) .. "\n")
      end
      local pending_attachment_parts = {}
      for _, tc in ipairs(response.tool_calls) do
        -- A provider can emit a tool_call that is not a table, carries no
        -- `function` object, or whose arguments decode to something other than
        -- a table. None of that may crash the run: the call is answered with an
        -- error result so the history stays replayable.
        local fn = (type(tc) == "table" and type(tc["function"]) == "table") and tc["function"] or {}
        local tc_id = (type(tc) == "table") and tc.id or nil
        local name = fn.name
        local malformed = nil
        if type(name) ~= "string" or name == "" then
          malformed = "malformed tool call: missing function name"
          name = ""
        end
        local base_perm = self.tools.get_permission(name)
        local params = {}
        local args_str = fn.arguments
        if type(args_str) == "string" then
          local ok, parsed = pcall(json.decode, args_str)
          if not ok then
            io.write(string.format("\n" .. c.error("[tool param parse error: %s]") .. "\n", tostring(parsed)))
          elseif type(parsed) == "table" then
            for k, v in pairs(parsed) do params[k] = v end
          end
        elseif type(args_str) == "table" then
          for k, v in pairs(args_str) do params[k] = v end
        end

        -- Smart bash gate may escalate an allowed-but-dangerous command to a prompt
        -- (attended) or a hard deny (unattended --subagent mode).
        local perm, flagged = Agent._effective_perm(base_perm, name, params, self.config.subagent)

        local result = nil
        if malformed then
          io.write(string.format("\n" .. c.error("[rejected: %s]") .. "\n", malformed))
          result = { status = "error", error = malformed }
        elseif perm == "deny" then
          io.write(string.format("\n" .. c.error("[denied: %s]") .. "\n", name))
          result = { status = "error", error = "tool '" .. name .. "' is denied" }
        elseif perm == "ask" then
          local prompt = name
          if name == "bash" then
            prompt = "bash: " .. (params.command and params.command:sub(1, 80) or "?")
            if flagged then prompt = prompt .. c.yellow("  [flagged: " .. flagged .. "]") end
          elseif name == "write" then
            prompt = "write: " .. (params.filePath or "?")
          end
          if not self:prompt_yes_no("Allow " .. prompt .. "?") then
            result = { status = "error", error = "user denied " .. name }
          end
        end

        if not result then
          local label = Agent._tool_label(name, params, args_str)
          io.write(string.format(c.green("\n[%s]") .. "\n", label))
          result = self.tools.execute(self.cwd, name, params)
          io.write(result.output or tostring(result.error))
          io.write("\n")
        end

        local result_for_history = result
        if type(result) == "table" and result.attachments ~= nil then
          result_for_history = {}
          for k, v in pairs(result) do
            if k ~= "attachments" then result_for_history[k] = v end
          end
        end
        messages[#messages + 1] = {
          role = "tool",
          tool_call_id = tc_id,
          content = json.encode(result_for_history),
        }
        if type(result) == "table" and result.status ~= "error"
          and type(result.attachments) == "table" and #result.attachments > 0 then
          pending_attachment_parts[#pending_attachment_parts + 1] = {
            type = "text",
            text = "[context:attachment] " .. tostring(name)
              .. " loaded " .. tostring(params.path or ""),
          }
          for _, part in ipairs(result.attachments) do
            pending_attachment_parts[#pending_attachment_parts + 1] = part
          end
        end

        -- Normalized signature: use the parsed params (key order canonicalized)
        -- when available, else fall back to the raw arg string so a call whose
        -- args failed to parse keeps its own identity.
        local sig = LoopDetect.signature(name, next(params) and params or args_str)
        detector:record_call(sig)
        detector:record_result(result.status == "error")

        if name == "compact" and result.status == "compacted" then
          local base_prompt = self.config.system_prompt or SYSTEM_PROMPT
          local compact_msg = base_prompt .. "\n\n[Session compressed. Summary of prior work:\n"
            .. result.summary .. "\nCurrent state preserved: open files, decisions, next steps.]"
          -- Re-add the per-turn augmentations so the steps remaining in this run
          -- still see the ./CLAUDE.md instructions and skills list. Using the
          -- marker keeps the next turn's rebuild idempotent (no duplication).
          local aug = self:_augmentations((not self.config.ephemeral) and (not session.title or session.title == ""), session)
          if #aug > 0 then compact_msg = compact_msg .. AUGMENT_MARK .. aug end
          local new_messages = {
            { role = "system", content = compact_msg },
          }
          new_messages[#new_messages + 1] = messages[#messages - 1]
          new_messages[#new_messages + 1] = messages[#messages]
          messages = new_messages
          -- The retained reminder was just dropped from history; re-emit it on
          -- the next run so the model does not lose the session facts. The
          -- measured prompt size describes the pre-compaction history too.
          session.runtime_context = nil
          last_prompt_tokens = nil
          io.write(c.step("[Compacted: context freed for next task]") .. "\n")
        end

        if name == "set_title" and result.status == "titled" then
          -- Set-once: the first title (model's, or a later snippet) sticks.
          if not session.title or session.title == "" then session.title = result.title end
        end

        if name == "todo_write" and type(result.todos) == "table" then
          session.todos = result.todos
          todo_steps = 0
        end
      end

      if #pending_attachment_parts > 0 then
        messages[#messages + 1] = { role = "user", content = pending_attachment_parts }
      end

      local action, reason = detector:check()
      if action == "warn" then
        local msg
        if reason == "repeat" then
          msg = "[cluade] You have called the same tool with identical arguments "
            .. detector.repeat_threshold .. " times in a row. This looks like a loop."
            .. " Change your approach, or stop if the task is already complete."
        else
          msg = "[cluade] The last " .. detector.error_threshold
            .. " tool calls all returned errors. Reconsider your approach, or stop if you cannot proceed."
        end
        messages[#messages + 1] = { role = "user", content = msg }
        io.write(c.yellow("\n[loop guard: warned the model (" .. reason .. ")]") .. "\n")
      elseif action == "stop" then
        stopped_reason = "loop"
        io.write("\n")
        break
      end
    elseif response.finish_reason == "stop" then
      io.write("\n")
      stopped_reason = "done"
      break
    elseif response.finish_reason == "length" or response.finish_reason == "max_tokens" then
      -- The reply was truncated at the output cap. Re-requesting the same
      -- truncated history only burns tokens, so end the turn and let the user
      -- decide to continue (max-tokens is terminal, as in dsh).
      io.write("\n")
      stopped_reason = "max_tokens"
      break
    end

    local context_limit = self.config.context_limit or 200000
    local threshold = self.config.compact_threshold or 0.85
    local est = last_prompt_tokens or _estimate_total()
    if est > context_limit * threshold then
      local pruned = Agent.prune_tool_results(messages)
      if pruned > 0 then
        est = _estimate_total()
        io.write(c.step(string.format(
          "[pruned %d old tool results: context now ~%d tokens]", pruned, est)) .. "\n")
      end
      local backed_off = compact_refused_at and est < compact_refused_at * 1.1
      if est > context_limit * threshold and not backed_off
        and self.config.auto_compact ~= false then
        local before = Agent._messages_tokens(messages)
        local new, cerr = self:compact_history(llm, messages, {
          session = session,
          want_title = (not self.config.ephemeral) and (not session.title or session.title == ""),
        })
        if new then
          messages = new
          last_prompt_tokens = nil
          session.runtime_context = nil
          compact_refused_at = nil
          local after = Agent._messages_tokens(messages)
          io.write(c.step(string.format(
            "[auto-compact: context reduced from ~%d to ~%d tokens]", before, after)) .. "\n")
        else
          compact_refused_at = est
          io.write(c.step(string.format("[auto-compact skipped: %s]", tostring(cer))) .. "\n")
        end
        est = Agent._messages_tokens(messages)
      end
      if est > context_limit * threshold then
        io.write(string.format("\n" .. c.step("[context at %d%% (%d/%d). Consider compacting.]") .. "\n",
          math.floor(est / context_limit * 100), est, context_limit))
      end
    end

    -- A todo list with open items that the model has not touched for a while
    -- drifts out of date: remind it to reconcile the list, in band, so the
    -- reminder never leaves the history and stays replayable.
    if not self.config.plan and not self.config.ephemeral
      and type(session.todos) == "table" and #session.todos > 0 then
      local open = false
      for _, t in ipairs(session.todos) do
        if t.status ~= "completed" then open = true end
      end
      if open then
        todo_steps = todo_steps + 1
        if todo_steps >= Agent.TODO_NUDGE_STEPS then
          todo_steps = 0
          messages[#messages + 1] = { role = "user", content =
            "<system-reminder>\nAn open task list has remained unchanged while the work continued. "
            .. "Reconcile it with actual progress before proceeding when the list is still useful. "
            .. "Invoke `todo_write` with `todos` set to the entire replacement array: move finished work "
            .. "to `completed` as soon as it finishes, mark work currently underway `in_progress`, and "
            .. "leave later work `pending`. Rebuild the array when its items no longer match the task. "
            .. "If tracking adds no value, clear the recorded list with `todos: []`. Keep this "
            .. "maintenance note out of the response to the user.\n\nCurrent todo list:\n"
            .. Agent._todo_lines(session.todos) .. "\n</system-reminder>" }
          io.write(c.step("[todo nudge: list unchanged for " .. Agent.TODO_NUDGE_STEPS .. " steps]") .. "\n")
        end
      else
        todo_steps = 0
      end
    end
  end

  if stopped_reason == "limit" then
    io.write(c.yellow(string.format(
      "\n[reached the safety backstop of %d steps. Task may be incomplete -- send 'continue' to resume.]",
      self.config.max_steps)) .. "\n")
  elseif stopped_reason == "loop" then
    io.write(c.yellow(
      "\n[stopped: the model appears stuck (repeated the same action or errored repeatedly). send 'continue' to resume.]") .. "\n")
  elseif stopped_reason == "max_tokens" then
    io.write(c.yellow(
      "\n[stopped: the model hit its output token limit; the reply was truncated. send 'continue' to keep going, or raise max_tokens.]") .. "\n")
  end

  -- Restore real output and emit only the final answer to stdout (quiet mode).
  if quiet then
    io.write, io.flush = _real_write, _real_flush
    if last_content then _real_write(last_content .. "\n") end
  end

  -- Repair once more before persisting: a run that ends between appending an
  -- assistant tool_calls message and recording its results must not leave an
  -- orphan on disk for the next resume to replay.
  messages = Agent.repair_tool_history(messages)
  local new_messages = {}
  for _, m in ipairs(messages) do
    new_messages[#new_messages + 1] = m
  end
  session.messages = new_messages
  session.steps = last_step
  session.total_tokens = total_tokens
  -- Prefer the provider's measured prompt size; fall back to the char estimate
  -- only when usage carried no prompt_tokens.
  session.context_tokens = last_prompt_tokens or _estimate_total()
  session.completion_tokens = completion_total
  session.cache_hit_tokens = cache_hit_total
  session.cache_miss_tokens = cache_miss_total
  -- Backfill a title from the first user message if nothing titled this session.
  if not self.config.ephemeral and (not session.title or session.title == "") then
    for _, m in ipairs(session.messages) do
      if m.role == "user" then session.title = Store.title_snippet(m.content); break end
    end
  end
  -- Ephemeral (--subagent) runs leave no trace on disk.
  if not self.config.ephemeral then
    Store.save_session(self.config.sessions_dir, session.id, session)
  end
end

return Agent
