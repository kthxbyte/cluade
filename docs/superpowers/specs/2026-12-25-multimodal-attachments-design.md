# Multimodal attachments + endpoint capability probing — design

Status: proposed (awaiting spec review)
Date: 2026-12-25

## Intent / why

cluade currently accepts only text prompts and text tool results. Users need to
ask about screenshots, diagrams, photos and PDFs without manually converting or
uploading them elsewhere. We add local file attachments to prompts, a read-only
`view_image` tool the model can call, and an endpoint capability probe so image
support is enabled only when the active model reports it. Text documents and
PDFs are extracted locally and always work.

## Goals

- Leading `@path` tokens on a prompt (REPL and `--prompt`) attach local files:
  images become OpenAI-compatible base64 `image_url` content parts, UTF-8 text
  files are embedded as text, and PDFs are extracted with `pdftotext`.
- Multiple leading attachments, quoted paths with spaces, and a default question
  when only attachments are given.
- One capability probe against `/v1/models` reports vision support and the model
  context window; explicit `vision = true|false` and explicit `context_limit` in
  config always win; unknown/failed probes stay safe.
- `view_image` is offered only to vision-capable runs, stays inside the working
  directory, and makes the image visible to the model on the following turn.
- Token estimates, compaction, session titles, session listing and search are
  content-aware and never count or expose base64 payloads.
- Session persistence stays lightweight: image parts are saved as file
  references and rehydrated on load; missing or changed files degrade to a
  visible text placeholder.
- Lua 5.1, no new runtime dependencies, existing string-content sessions and
  prompts remain compatible.

## Non-goals / anti-goals

- No image resizing, compression, EXIF stripping, OCR, HEIC/AVIF/SVG support.
- No audio/video attachments, remote URLs, clipboard or drag-and-drop.
- No copying attachments into a dedicated attachment store.
- No new provider transport; `provider.lua` keeps sending OpenAI-compatible
  chat bodies over curl, with only a sanitization pass to withhold internal
  attachment metadata from the wire.
- No extra LLM calls for titling, descriptions or summarization beyond the
  existing compaction/title mechanisms.
- No probe retries and no fatal errors from capability discovery.

## Constraints

- Lua 5.1 (no bitwise operators/bit32); base64 must be implemented in pure Lua.
- Shelling out to existing tools (`curl`, `pdftotext`, `stat`, `timeout` when
  available) is acceptable, following existing cluade patterns.
- `--subagent` and `--plan` read-only rules keep working; `view_image` is
  read-only and only appears when vision is enabled.
- The persistent config whitelist must not start writing auto-learned values to
  disk as if they were explicit user settings.
- Existing sessions with plain string `content` and old config files without
  `vision` must keep working without migration steps.

## Approaches considered

- **Internal normalized format + provider conversion**: store attachments
  separately and build wire content parts inside `provider.lua`. Keeps session
  JSON small naturally, but touches the central message contract, compaction and
  tests, with more regression risk.
- **Inline helpers in existing modules**: put everything in `agent.lua`/`store.lua`/
  `tools.lua`. Fewer files, but those files are already large and content-shape
  logic would be duplicated and hard to test in isolation.
- **Small modules + standard in-memory parts + persistence transform (CHOSEN)**:
  add focused `content.lua`, `attachments.lua`, `capabilities.lua`; keep
  in-memory and wire history in standard OpenAI content parts; `store.lua`
  transforms image data URLs to references on save and rehydrates on load.

## The design (decided)

### 1. `content.lua`

Pure helpers for message content that can be a string or a list of parts.

- `text_of(content)`: returns a plain-text view. Strings pass through unchanged;
  lists join non-empty text parts with `\n` and replace media parts with short
  placeholders: `[image attached]`, `[audio attached]`, `[file attached]`,
  `[attached content]`. Non-table/scalar parts are handled defensively. Never
  reads or copies a base64 data URL.
- `image_count(content)`: number of image parts (`image_url`, `image`, `input_image`).
- `has_image(content)`: `image_count(content) > 0`.

### 2. `attachments.lua`

Constants: `MAX_IMAGE_BYTES = 20 * 1024 * 1024`, `MAX_DOCUMENT_CHARS = 40000`,
PDF timeout 30 seconds, sniff prefix 8192 bytes.

- `parse_prefix(text)` → `paths, rest`: consumes only a leading run of `@path`
  tokens; supports `@"my file.png"` / `@'my file.png'` with backslash escapes;
  a non-leading `@` stays in the question.
- Path resolution: expand a leading `~/` against `HOME`, resolve relative paths
  against `cwd`, normalize `.`/`..` and duplicate slashes, keep absolute paths.
- `load(paths, cwd)` → list of attachments or raises/returns an error string:
  - Image detection by magic bytes: PNG, JPEG, GIF, WebP. Reject files over
    20 MB. Base64-encode with a pure-Lua RFC 4648 encoder. Part:
    `{type="image_url", image_url={url="data:<mime>;base64,<data>"},
      cluade_attachment={path=<abs>, mime=<mime>, size=<bytes>, mtime=<mtime>}}`.
  - Text files: reject NUL-containing binaries and invalid UTF-8. Read up to
    40,000 characters (UTF-8 code points) plus lookahead; truncate at a newline
    boundary when possible; append `\n... [truncated at 40000 characters]`.
    Body: `[attached document: <name>]\n<text>`.
  - PDFs (`%PDF-` prefix): run `pdftotext -layout <path> -` (bounded with
    `timeout` when available; seam for tests). Missing binary or non-zero exit is
    an attachment error; otherwise same document body/truncation.
  - Each attachment returns `{raw_path, path, kind, mime, size, mtime, notice,
    parts}`; notices name the path, kind/mime and size or extracted char count.
- `load_image(raw_path, cwd, display?)`: reuse the image loader for `view_image`;
  error if the file is not a supported image; optional display path for notices.
- `default_question(attachments)`: singular/plural defaults for images, documents
  and mixed batches (`Describe the attached image.`, etc.).
- `prepare_input(text, cwd, vision_enabled)`: the single prompt-entry helper. It
  parses the prefix; with no paths it returns `{question=text,
  attachment_parts=nil, notices={}}`. With paths it loads them, rejects any image
  when vision is not explicitly enabled (`vision = true` guidance error), builds
  the question (defaulting when empty), and returns `{question, attachment_parts,
  notices}` where `attachment_parts` contains only media parts (the text part is
  added by `Agent:run`). Any attachment error aborts the whole batch before
  touching the session.

### 3. `capabilities.lua`

One bounded GET to `<base_url>/models` (Bearer `api_key` when present, timeout
about 2 seconds, never raises).

- `fetch_model_entry(config)` returns the entry whose `id == config.model`, or
  `nil` for any failure/unknown/missing entry.
- `vision_from_entry(entry)` recognizes `architecture.input_modalities`,
  top-level `input_modalities`, `modalities`/`capabilities` dictionaries or
  lists, `vision`, and `supports_vision`; returns `true`, `false`, or `nil` when
  the entry says nothing. Image tokens include `image`, `images`, `vision`,
  `image_url`, `image-input`, `image_input`.
- `window_from_entry(entry)` reads positive `context_length` or
  `max_context_length`; otherwise 0.
- `with_known_info(config)`:
  - `vision`: `nil` (absent) means probe; an explicit `true`/`false` from config
    is never overridden. A probed unknown/unreachable answer disables images
    (`false`).
  - `context_limit`: absent/nil means probe; an explicit configured number in
    config (including a `200000` written by older versions) always wins. If the
    endpoint reports no window, the existing agent/status fallback `200000`
    applies. To enable window autodetection users remove `context_limit` from
    their config.
  - Results are cached per model in runtime fields; switching models with
    `/model` clears only non-explicit learned values and probes once again.
  - Config tracking: `Store.load_config` omits `context_limit` from defaults,
    detects whether home/project config files explicitly set `vision` or
    `context_limit`, and stores runtime-only flags (`_vision_explicit`,
    `_context_limit_explicit`) that are never persisted. `Store.save_config`
    persists `vision`/`context_limit` only when explicitly configured, never the
    auto-learned runtime values.
- `cluade.lua` calls `capabilities.with_known_info(config)` after resolving the
  active model and before `Agent:init`; `commands.lua` calls it after `/model`
  changes the route.

### 4. Prompt entry and REPL UX

- Both `--prompt` and the interactive line path call
  `attachments.prepare_input(line, cwd, config.vision == true)`:
  - Error → print `[cluade] cannot attach: <error>`; no session message, no model
    call, no status line.
  - Success with attachments → print `[cluade] attached <notice>` per file, then
    call `agent:run(session, question, attachment_parts)`.
  - Plain prompts keep passing only the string so existing behavior/session
    format is unchanged.
- `/help` mentions `@file` attachments; README documents syntax, limits,
  `vision`, `context_limit` auto/fallback, `pdftotext`, and `view_image`.

### 5. Agent and tools

- `Agent:run(session, input, attachment_parts?)`: when `attachment_parts` is
  present, the user message content is
  `[{"type":"text","text":input}, ...attachment_parts]`; otherwise string
  `input`. The message is appended after the existing system and repair steps,
  exactly like a normal prompt.
- `view_image` tool:
  - `DEFS.view_image` takes required `path`; description tells the model to load
    a PNG/JPEG/GIF/WebP image so it can see it on the next turn.
  - `DEFAULT_PERMISSIONS.view_image = "allow"`; executor in `EXECUTORS`.
  - `Tools.execute_view_image(cwd, params)` resolves and validates the path:
    it must exist, be a regular supported image, respect the 20 MB cap, and stay
    within `cwd` after canonical/symlink resolution. Returns
    `{status="ok", output="attached image <notice>", attachments={part}}` or
    `{status="error", error=...}`; never raises.
  - `Agent._tool_names(config)` includes `view_image` only when
    `config.vision == true`, in normal and plan toolsets, and in subagent runs
    when the inherited config reports vision (it is read-only).
  - In the run loop, the serialized `role="tool"` JSON omits the internal
    `attachments` field (and metadata never reaches the wire). After recording a
    successful tool result that carries attachments, append:
    `{role="user", content=[{"type":"text","text"="[context:attachment] view_image loaded <path>"}, ...parts]}`.
- `provider.lua` sanitizes outgoing messages before encoding: for each content
  part, strip the internal `cluade_attachment` metadata (leaving `type` and
  `image_url`/`text`). Standard string messages and tool messages are untouched.

### 6. Tokens and compaction

- `Agent._msg_tokens(message)` replaces raw JSON byte counting: it encodes a copy
  of the message with `content` replaced by `Content.text_of(content)` (preserving
  other fields such as tool calls/reasoning) and adds `768` per image part. The
  duplicated estimate in `_estimate_total` calls the same helper.
- `Agent._span_for_summary` keeps string-content messages byte-identical to
  today; for list-content messages it serializes a copy whose content is
  `text_of(content)`, so base64 never enters the summary request.
- `Agent._retain_start` continues to use `_msg_tokens`, so retaining/trimming
  respects the corrected image estimate.
- Title backfill at the end of `Agent:run` uses `Content.text_of` on the first
  user message.
- `Store.title_snippet` accepts either a string or content parts (delegating to
  `Content.text_of`); `list_sessions` and `search_sessions` use the textual view
  only and ignore image parts/attachment metadata.

### 7. Session persistence and rehydration

- In memory, image parts carry both a data URL and `cluade_attachment` metadata
  `{path, mime, size, mtime}` (path absolute, stat captured at load/attach time).
- `Store.save_session` serializes a deep-enough copy without mutating the live
  session: for each part with `cluade_attachment`, replace
  `image_url.url` with `""` and keep the metadata; text/document parts stay
  inline; `attachment_warnings` is never persisted.
- `Store.load_session` runs `repair_tool_history`, then rehydrates images: if the
  file still exists as a regular file with matching `size` and `mtime`, read it,
  base64-encode and restore the data URL; otherwise replace the part with
  `{"type":"text","text":"[image unavailable: <path> (missing or changed)]"}`
  and append a warning to `session.attachment_warnings` (not persisted).
- `cluade.lua` (`--continue`/`--resume`) and `commands.lua` (`/resume`) print
  those warnings to the user; the model sees the placeholder text in history.
- Saving a session loaded from disk re-strips the newly rehydrated data URL via
  metadata, so repeated save/load cycles stay lightweight.
- Old sessions with plain string content load unchanged; missing metadata on an
  image part leaves the part untouched.

### 8. Error handling

- Attachment load failures (missing/non-regular file, unsupported binary, invalid
  UTF-8, oversized image, PDF tool absent/failing) abort the prompt with a clear
  message and leave session state untouched.
- `view_image` reports all failures as tool error results; the loop continues.
- Capability probe failure degrades to vision disabled and unknown window; it
  never interrupts startup or model switches.
- Image rejections by the provider surface through the existing provider error
  path without new retries.
- Session rehydration never raises: unreadable/changed files become placeholders
  plus warnings; corrupt session handling remains unchanged.

### 9. Tests and documentation

New Lua 5.1 test scripts following the existing `ok()` style and seam stubbing:

- `test_content.lua`: text/image counting for strings, parts, malformed parts;
  placeholder output; no data-URL copying.
- `test_attachments.lua`: prefix parser (multiple/quoted/non-leading); base64
  known vector; image magic/size cap; UTF-8 rejection/truncation; PDF seam;
  default questions; `prepare_input` vision gating/errors; `load_image`.
- `test_capabilities.lua`: `vision_from_entry`/`window_from_entry` variants;
  explicit override; probe updates; fallback on failures; model-switch refresh;
  config explicit flags and save whitelist behavior.
- `test_multimodal_session.lua`: save strips data URL without mutating live;
  load rehydrates; missing/changed placeholder and warnings; title/list/search
  use text only; old string sessions still load.
- `test_multimodal_agent.lua`: provider stub captures wire messages without
  metadata; prompt with parts reaches provider; token estimate ignores base64
  and charges 768/image; summary span omits base64; `view_image` gating in
  normal/plan/subagent; tool result envelope omits attachments and injects the
  following user image message; save/load round-trip preserves image.
- Update any existing tests affected by config defaults/tool inventories, and
  run the full `run_tests.sh` suite.

README and `/help` document syntax, supported formats/limits, config knobs,
`pdftotext` requirement, session persistence behavior and `view_image`.

## Out of scope

Image resizing/compression/EXIF stripping, HEIC/AVIF/SVG, OCR, audio/video,
remote URLs, clipboard/drag-and-drop, copying attachments into a managed store,
MCP, probe retries, and new provider transports.
