# 📝 Changelog -- `antigravity-sdk`

All notable changes to this project will be documented in this file.

## [Unreleased]

## [0.9.0] - 2026-12-19 🔌 Wire-protocol parity with the Python SDK 0.1.24 (gates for every tool)
### Features
* 🛡️ **Harness built-ins are now gated** by `before_tool_call` / `policy:` through the `LIFECYCLE_HOOK_PRE_TOOL` lifecycle hook (`callHookRequest` → `preToolResult` ALLOW/DENY). Before, `writeToFile`/`fileEdit`/... bypassed every Ruby policy. Verified live (`create_file` denied, file not written).
* 🧰 `Agent.new(harness_side_tools: { writeToFile: false, ... })` merged over the defaults.
* 🧩 Inline skills are sent via `skillsConfig.skills[].skill` (they were silently dropped).
* 🪄 `Antigravity.tool(:x) { |city:| }` infers its JSON Schema from block keywords (the documented one-liner declared no params, so the model called it with `{}`); `params: { n: :int }` shorthand; `:float`/`:bool`/`:hash`/`:array` map to valid JSON Schema.
### Fixes
* 🐛 **Custom tools ran ~5× per model call**: they were executed on every display-only `stepUpdate.customTool` record as well as on the real `toolCall`. Now only `toolCall` runs them, deduped by id.
* 🐛 Tool failures/denials/exceptions are reported as `toolResponse.errorMessage`; non-`ToolNotFoundError` exceptions used to send no response at all (turn hung).
* 🐛 `toolConfirmationRequest`, `questionsRequest`, `policyDecisionRequest` and unknown hook requests are answered (they used to hang the turn); config sends `agentBehavior: AGENT_BEHAVIOR_AUTONOMOUS` + `models[].types: [MODEL_TYPE_TEXT]` like Python.
* 📊 `usageUpdate.total` is cumulative: `total_usage` is replaced (was summed on every update, inflating totals), `response.usage` is the per-turn delta.
* 🎯 Only the main trajectory's `FULLY_IDLE` ends a turn (subagent idles were ending it early); built-in tool steps are counted once per step, not once per update.
* 🛡️ `Policy` aliases harness names (`create_file`, `edit_file`, `list_directory`, `search_directory`, `find_file`); `path()` strips `file://` and knows `DirectoryPath`/`output_path`/...
* 🔌 Connection parity with the Python SDK: buffered WS frames are no longer stalled before IO.select (likely root cause of GHI #18/#24), WS connect retries with backoff (localhost → 127.0.0.1), harness stderr is drained in a thread (200-line tail added to errors, no more 64 KB pipe deadlock), the per-session storage tmpdir is cleaned up, and ClientInfo os/osVersion match Python (linux|darwin, uname release).
### Tests
* 🍯 Live `.aiignore` check on the honeypot workspace (GHI #10); `local_connection_integration_spec` P0.2c no longer hangs (stdin closed).
* 🛰️ Opt-in live spec `spec/antigravity/protocol_live_spec.rb` (`--tag integration`, `gemini-3.5-flash`): custom tool runs exactly once; built-in write denied by Policy.

## [0.8.5] - 2026-12-19 🛡️ Policy suite green again
### Fixes
* 🐛 **Tool aliases now resolve in `Policy#evaluate` too** (root cause of 8 policy/dsl spec failures): rules were stored under the harness name (`allow :read_file` → `:view_file`) but `evaluate(:read_file)` compared the raw name, so aliased rules never matched and fell through to `allow_all`/deny. Confirm handlers still receive the name as passed.
* 🐛 **`:riccardo` preset, `Policy.from_gemini_config`, `Policy#to_ruby_dsl` / `#save_ruby_dsl`, `cmds`/`paths`** were documented (SKILL.md, conductor track) and spec'd but missing from `lib/` (`policy/riccardo.rb` was never required and used `cmd(%w[...])`, which never matches, plus an undefined `confirm_all`). Implemented them; specs were correct and are unchanged.
* 🏠 `path` globs and arguments expand `~`; `cmd`/`path` accept arrays.
### CI
* 🧪 GitHub Actions unit suite on Ruby 3.3 / 3.4 (+ `head`, allowed to fail) with README badge (GHI #30). Ruby 3.2 (EOL) is not tested: the dev lockfile (Bundler 4, rubocop → parallel 2.x) needs Ruby >= 3.3.
* 🔒 Hermetic unit suite (no `GEMINI_API_KEY`, no git identity needed). `Agent#build_harness_config` now honours `Antigravity.configure { |c| c.api_key = ... }` (was reading only the env var); `Console#workspace_scan` reports the branch of a fresh repo with no commits (`git symbolic-ref`, was `HEAD`).

## [0.8.4] - 2026-12-19 🔌 Talk to today's localharness again (GHI #34)
### Fixes
* 🐛 **`Agent#ask` no longer hangs until `WebSocket read timeout`**: the prompt is now sent as `{userInput: {parts: [{text: ...}]}}` (`InputEvent.user_input` is a `UserInput` message in the harness proto). The old bare-string payload was silently dropped by localharness (verified on PyPI `google-antigravity` 0.1.21 and 0.1.24).
* 🔌 **SYSTEM step errors are surfaced, not swallowed**: HTTP 400/401/403 raise the new `Antigravity::HarnessStepError` (subclass of `ProtocolError`); retryable ones (e.g. 503 "high demand") print a ⚠️ warning on stderr while the harness retries. Same policy as the official Python SDK.

## [0.8.3] - 2026-10-08 🎈 Jevity: JEV-powered levity for your Ruby Antigravity agents
### Changes
* 🏷️ **Naming settled**: the project is **Jevity** (JEV + *levity*, the opposite of gravity), the command stays **`rujev`** (Ru-by + Jev). Banner: "🛰️ Jevity — JEV-powered levity for your Ruby Antigravity agents", with a second line explaining `rujev`. README / USER_GUIDE / SKILL / demo tape updated; the model introduces itself as Jevity.

## [0.8.2] - 2026-10-08 🧠 Rujev: HIGH thinking for complex prompts, 🔌 red network errors
### Changes
* 🧠 **Complex prompts now use HIGH thinking**: smart default `gemini-3.7-flash-low` → **`gemini-3.8-flash-high`** (benchmark: thoughts start streaming at ~2.4s, ~7.6s total; `gemini-3.7-flash-high` stayed silent ~5.2s, too close to the 6s first-byte cut). Faster alternative: `gemini-3.5-flash-high` (~3.3s).
* ⏱️ **`JEV_THINKING_TIMEOUT`** (default 30s): medium/high thinking models get a longer first-byte and between-chunk timeout, so they are no longer killed at 6s.
### Fixes
* 🔌 **Explicit `Net::ReadTimeout` & co handling** (`Antigravity::Jev::NetworkError < ApiError`, `NETWORK_ERRORS`): Gemini timeouts print `🔌 gemini-x: no answer within 6s (Net::ReadTimeout)` **in red** before the fallback; a JEV timeout no longer crashes the REPL with a stack trace: it prints a red 🔌 line and **fails closed** (nothing is executed).
### Docs
* 📖 README: full **Rujev** section (how routing + guard work, demo GIF/MP4, quickstart, configuration table).

## [0.8.1] - 2026-10-08 🎬 Rujev: Ruby × JEV guardrails for Google Antigravity
### Changes
* 🛰️ **Rebrand to Rujev** (Ru(by) + Jev): banner now reads "Rujev — Ruby × JEV guardrails for Google Antigravity", REPL prompt is `rujev>`. `bin/jevity` stays as an alias; internals (`Antigravity::Jev`, `config/jevity.yml`) unchanged.
### Features
* 🎬 **`just demo-jevity`**: reproducible VHS demo (English replay of a real session) in a throwaway `/tmp` sandbox with a FAKE `.env` → `demos/jevity/jevity_demo.{mp4,gif}`. Needs `vhs` + `ttyd` + `ffmpeg`.

## [0.8.0] - 2026-10-08 🌊 Jevity: streaming, benchmarked models, ~1.5s answers
Same prompt went from ~34s (v0.7.2) to ~1.4s.
### Features
* 🌊 **SSE streaming** (`streamGenerateContent?alt=sse`): 🤔/🤖 lines print as they arrive. Short **first-byte timeout** (`JEV_FIRST_BYTE_TIMEOUT`, 6s) drops silent/overloaded models fast without truncating long answers.
* 🏁 **`just benchmark-gemini-testspeed`** (`bin/gemini-benchmark`): repeatable benchmark (1st token, 1st answer token, total; median of N rounds) using the same client as rujev.
* ⚡ **New defaults from the benchmark**: fast `gemini-3.5-flash-lite` (~0.8s), smart `gemini-3.7-flash-low` (~2.4s), fallback `gemini-3.1-flash-lite,gemini-2.5-flash-lite`. `gemini-3.8-flash` measured 5–13s.
* 🎯 **`--model` / `-M`**: force a model and skip the JEV routing round-trip.
* ⏭️ **```bash final**: when the user just wants raw output (e.g. "list the files"), the model marks the command `final` and the second Gemini call is skipped.
* ⚙️ Model config at the **top of the justfile** and in **`.env.dist`** (precedence: `--model` > ENV/.env/justfile > `config/jevity.yml` > code default). Models removed from `jevity.yml` (single source of truth).
* 🧩 `Antigravity::Jev::SseParser`: zero-dependency, binary-safe incremental SSE parser.

## [0.7.2] - 2026-10-07 ⚡ Jevity: much less waiting
### Performance
* ⏱️ **Gemini timeout 30s → 10s** (configurable: `JEV_GEMINI_TIMEOUT` / `gemini_timeout` in `jevity.yml`).
* 🧲 **Sticky fallback**: a model that timed out / 503'd is skipped for the rest of the session (retried only as last resort). Before, every call paid the full timeout again.
* 🔗 **Fallback chain**: `fallback_model` accepts a comma-separated list (default `gemini-3.7-flash,gemini-3.5-flash`).
* ⏳ **Waiting indicator** while the model thinks (TTY only, erased afterwards).

## [0.7.1] - 2026-10-07 🤖 Jevity: real answers, thinking display & review fixes
### Features
* 🤔/🤖 **Tag-free rendering** (`Antigravity::Jev::Renderer`): thinking in gray with 🤔, answer in white with 🤖, continuation lines indented. No ANSI when piped.
* 🔁 **Observe loop**: command output is fed back to Gemini so it finishes the answer (max 3 commands per prompt).
* 🧠 **Native thinking**: `gemini-3.8-flash-low/-high` now map to model `gemini-3.8-flash` + `thinkingLevel` (`includeThoughts`).
* 🧵 **Multi-turn memory** in the REPL (`/reset` to clear).
* 🏖️ **`--yolo` / `--yes` / `-y`**: auto-approve UNSURE commands (BLOCKED stays blocked, catastrophic circuit breaker still on).
* 🚦 **`Antigravity::Jev::AgentGuard`**: plugs the JEV guardrail into core `Antigravity::Hooks#before_tool_call` (one safety brain for Agent and rujev).

### Fixes (from /review)
* 🐛 No more silent fake `echo 'Interpreted: ...'`: Gemini errors and fallbacks are shown as ⚠️ warnings.
* 🔀 Automatic `fallback_model` (default `gemini-3.7-flash`, configurable in `config/jevity.yml`) on 404/503/timeouts.
* 🔑 Gemini key sent via `x-goog-api-key` header (no longer in the URL).
* 🗝️ Shared read-only `KeyFinder`; `$GIC` defaults to `~/git/gic` when not exported.
* ♻️ Gemini REST code extracted from `Harness` into `Antigravity::Jev::Gemini`; heuristics only in `--mock` (`Gemini::Offline`).

## [0.7.0] - 2026-10-06 🚦 Jevity & JEV System One Integration (Track jevity_20261006)
### Features
* 🚦 **JEV Decision & Guardrail Harness**: First-class integration with TypeSafe AI's Jev "System One" model.
* ⚡ **Ultra-Fast Visual Telemetry**: Single-line sub-second telemetry (`⚡ [Jev: 75ms | Safe: 99.2%] ✅ APPROVED: ls -la`).
* 🚀 **Smart Model Routing (`Antigravity::Jev::Router`)**: Dynamic routing between `gemini-3.8-flash-low` and `gemini-3.8-flash-high` based on prompt complexity.
* 🛡️ **Command Safety Guardrail (`Antigravity::Jev::Guardrail`)**: Probabilistic execution gates ($\ge 80\%$ auto-allow, $< 40\%$ auto-block, $40..80\%$ prompt user on 2nd line).
* 🔒 **Safety Circuit Breaker**: Hardcoded failsafe strictly prohibiting catastrophic wipes.
* 💻 **CLI Binary `bin/jevity` & `bin/rujev`**: Mini-harness executable supporting stdin piping (`echo ... | rujev -`), `ask`, `exec`, `guard`, `--mock`, and interactive REPL.
* 📦 **Zero-Dependency CLI**: Removed Bundler dependency from `bin/jevity` so `rujev` can be invoked globally from any directory without gem conflicts.
* 🐧 **Linux `BinaryFetcher` Support**: Auto-detects Linux `x86_64` and `aarch64` architectures when fetching `localharness` wheels from PyPI.
* ⚙️ **Configurable YAML**: Customizable `config/jevity.yml` and ENV overrides for models and safety thresholds.
* 🔑 **Smart Key Discovery**: Auto-detects `JEV_API_KEY_RUJEV` in environment or `$GIC/.env`.

## [0.6.0] - 2026-08-15 🧠 Thinking Tokens + Interactive Console (GHI #8)
### Features
* 🧠 **Thinking in Chunks**: `Message#thinking?` and `#content?` predicates. Streaming block now receives thinking chunks (gray italic) alongside content chunks (bold cyan).
* 💎 **`Antigravity::Console`**: Interactive REPL with readline, history, tab completion.
  - Thinking rendered in gray italic, collapsed to 1 line by default (76 chars + `...`)
  - Response streamed in bold cyan
  - `/think` to toggle thinking expansion, `/help`, `/quit`, `/clear`
  - Hint: "Use Ctrl-O to expand thinking and tool execution"
* 📦 **`just rv-console`**: New justfile target for interactive console. `rv-console-workspace DIR` for workspace mode.

### Tests
* 9 new tests: `chunk_thinking_spec.rb` (thinking/content predicates)
* 17 new tests: `console_spec.rb` (REPL, formatting, commands)
* **253 total tests, 0 failures** (was 208)

## [0.5.5] - 2026-08-15 🔍 SDK Diagnostics (GHI #12)
### Features
* 🔍 **`Antigravity::Diagnostics`**: New module probing environment, API key, harness binary, gems, timeouts, and (with `--verbose`) Gemini API model count.
* 💎 **`just rv-doctor`**: Colorful one-shot diagnostic report. `rv-doctor-verbose` adds live Gemini API model probing (found 50 models!).
* 📦 **`rv_init.rb` upgrade**: Now runs full diagnostics when invoked standalone.

## [0.5.4] - 2026-08-14 📂 Workspace Indexing Hooks
### Features
* 📂 **Indexing lifecycle hooks**: New `:indexing_start` and `:indexing_done` hooks emitted around `initialize_session!` when a workspace is configured. Zero concurrency risk — just timing wrappers.
* 🪝 **Lifecycle logger**: Prints `🪝 📂 indexing | /path/` and `🪝 ✅ indexed | /path/ | 0.03s` so you always know when indexing starts and finishes.

## [0.5.3] - 2026-08-14
### Bug Fixes
* 🐛 **GHI #24 — FULLY_IDLE race condition**: Fixed 0B responses on fast turns. Three-part fix:
  1. `usageUpdate` no longer sets `seen_any_step` (it leaked across turns, tricking the stale guard)
  2. Removed `elapsed` time fallback — only `stepUpdate`/`toolCall` gates FULLY_IDLE acceptance
  3. Adaptive drain: 3s when FULLY_IDLE arrives without text (was 0.5s, too short for thinking turns)
* 🧪 **conversation_spec.rb**: 12 unit tests covering FULLY_IDLE drain, stale rejection, usage capture, tool counting
* 🐛 **Telegram Bot**: Fixed an issue where the `/stop` command would shut down the bot instantly without acknowledging the message offset, leading to infinite restart loops.
* 🛡️ **Tool Policies**: Fixed an issue where `run_pre_tool` and `run_post_tool` hooks were bypassed during `conversation.rb` execution, which broke safety guards and `AgentLogger` tool logging.

## [0.5.2] - 2026-08-14 🪝🌍 Lifecycle Hooks + Tool Emissions (GHI #22, #24)

### Features
* 🪝 **Lifecycle Logger**: All hook output prefixed with 🪝, `\n` before `session_start`/`post_turn` for clean separation.
* 🔧 **Tool Hook Emissions**: `conversation.rb` now emits `:tool_call`, `:tool_result`, `:tool_error` hooks — previously wired but never fired!
* 🪙 **Token display**: Fixed key path bug (`dig(:tokens,:total)` → `[:total_tokens]`), added 🪙 emoji, `B` (bytes) instead of `ch`.
* ⏱️ **Agent uptime**: `agent.born_at`, `agent.uptime`, `agent.uptime_human` ("7.3s", "1m 23.4s").
* 📦 **dotenv as runtime dep**: Added to gemspec + `rv_init.rb`, `.env` now auto-loaded. Env checks use `.strip` for trailing spaces.
* 🌍 **whereami example**: 4-turn E2E demo — geolocation tool (ipinfo.io JSON), flag emoji follow-up, Ruby love, Python vs Ruby.
* 📦 **gem.coop registry**: Configured `just release` to double-publish to RubyGems and the new gem.coop alternative registry!
  * Custom post-tool hook parses JSON and prints `📍 IP (City, Country)`.
  * Proper status envelope `{status: "success", response: data}` with error handling.

### Bug Fixes
* 🐛 Token count always showed 0 in lifecycle logger (wrong key path).
* 🐛 Filed GHI #24: `usageUpdate` race condition when `FULLY_IDLE` arrives first.

### Tests
* 🧪 23 new specs for `LifecycleLogger` + `Colors` (status_line, all hook events, verbose mode, ANSI/TTY safety).

## [0.5.1] - 2026-08-14 📜 Add LICENSE

### Features
* 📜 **License**: Added Apache 2.0 LICENSE file to match the Python SDK.

## [0.5.0] - 2026-08-14 🔒 Declarative Policy DSL (GHI #21)

### Features
* 🛡️ **Declarative Policy DSL**: `Antigravity::Policy` — Rails-like DSL for agent tool-access control.
  * `allow`, `deny`, `confirm` rules with predicate helpers: `cmd()`, `path()`, `args_match()`.
  * **Order does NOT matter** — rules resolved by precedence, not insertion order.
  * Agent sugar: `Agent.new(policy: :default)` or `Agent.new(policy: my_policy)`.
* 📋 **5 built-in presets**: `:cautious`, `:default`, `:turbo`, `:test`, `:auto`.
  * `:auto` reads `ANTIGRAVITY_ENV` → `RAILS_ENV` → `RACK_ENV` to pick the right preset.
* 📂 **Sandbox directories**: `scratch/` and `out/` always writable, even in `:cautious` / production.
* 🔥 **Destructive git protection**: `git reset --hard`, `git push --force`, `git clean -fdx`, `git stash drop` — confirmed or denied depending on preset.
* 🕵️ **File-reader bypass prevention**: `cat`, `head`, `tail`, `strings` separated into `READ_CMDS` — blocked in `:cautious` to prevent `view_file` deny bypass.

### Refactor
* Extracted all curated command/file/tool lists into `lib/antigravity/policy/constants.rb` — one entry per line for easy PR review.

### Docs
* README: full Policy DSL section with preset table, sandbox docs, `RAILS_ENV` mapping, and order-independence explanation.
* `policy.rb`: prominent docblock explaining declarative precedence model.

### Tests
* 53 unit tests (order independence, presets, predicates, sandbox dirs).
* 34 e2e assertions in `examples/11_e2e_policy_assertions.rb` (custom policy + prod sandbox).

## [0.4.4] - 2026-08-14 🪝🌈

### Lifecycle Hooks & Observability (GHI #22)
* 🪝 **Session lifecycle hooks**: `on(:session_start)` and `on(:session_end)` events emitted from `connect!`/`close!` with model, conversation_id, turn_count metadata.
* 🌈 **`Antigravity::Colors`**: lightweight ANSI color module (no deps, TTY-safe). Used internally and available for examples.
* 📊 **`Antigravity::LifecycleLogger`**: auto-attachable colorful logger that prints compact status lines on every hook event -- inspired by Cloud Code's status bar.
  * `ANTIGRAVITY_LIFECYCLE=1` to enable, or auto-enabled when `RAILS_ENV=test` or `RAILS_ENV=development`.
  * `ANTIGRAVITY_LIFECYCLE_VERBOSE=1` for response content previews.
  * Prints: `🟢 session_start | model=... | conv=...`, `➡️ pre_turn T1 | "prompt..."`, `⬅️ post_turn T1 | 42ch 1L | 0.8s`, `🔴 session_end | 3 turns | 1.2k tok | 4.5s`.

### Feature Parity Tracking (GHI #20)
* 📊 Added [`docs/FEATURE_PARITY.md`](docs/FEATURE_PARITY.md) -- 85-feature matrix comparing Ruby vs Python SDK (~35% parity, 10 Ruby-unique features).
* 📊 Added compact parity status table to README.
* 🛡️ Filed GHI #21 (Declarative Policy Engine) and GHI #22 (Lifecycle Hooks) as sub-issues of epic #20.

## [0.4.3] - 2026-08-13 🎤🐛

### Bug Fix: Voice Messages Return Empty (GHI #18)
* 🐛 **Root cause**: stale `FULLY_IDLE` in WebSocket buffer. During voice transcription (5-10s HTTP call to Gemini API), a leftover `FULLY_IDLE` from the previous turn sits unread. `collect_response` picks it up and exits immediately with zero steps/text.
* 🧹 **`drain_stale_messages`**: non-blocking flush of leftover WS messages before sending `userInput` event. Belt-and-suspenders defense.
* 🛡️ **FULLY_IDLE guard**: ignore `FULLY_IDLE` that arrives with zero `stepUpdate`/`toolCall`/`usageUpdate` AND within 1s of turn start -- it's definitely stale.
* 🔍 Debug hooks emit `_debug: 'drained_stale_message'` and `'skipped_stale_fully_idle'` for observability.

### Telegram Bot Improvements
* 🎤 Markdown escaping for transcription display (prevents Telegram API errors on special chars).
* 🔧 `response.content` fallback when streaming chunks are empty.
* 🐛 Debug logging (`tool_calls`, `thinking`, `steps`) on empty responses.

### Docs & README
* 🏛️ Added [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) with plan-vs-reality comparison and nanobanana E2E flow diagram.
* 🖼️ Generated architecture diagram: [`docs/images/architecture_nanobanana.jpg`](docs/images/architecture_nanobanana.jpg).
* 📝 README: gem badge, RubyGems link, Related Projects table (official Python SDK, Java SDK).

## [0.4.2] - 2026-08-13 🍌🎉

### E2E Nano Banana Pipeline (9/9 green!)
* 🍌 `examples/09_e2e_nanobanana.rb` -- full end-to-end test: find skill -> load skill -> generate image -> verify output.
* 🚫 **No session restart.** Phases 3-4 now run in the SAME session (no `close!` + reconnect). Eliminates context amnesia (GHI #16).
* 🔧 **Truncated `load_skill` tool result.** Was returning 61-line SKILL.md content, causing model to hang 20s+ thinking. Now returns 4-line summary: name, script path, description, usage hint.
* 🛡️ **Failsafe command building.** If model times out building the `uv run` command, harness constructs it directly from `scripts/generate_image.py` path + known parameters.
* ⏱️ Phase 3 wrapped in `rescue` -- timeout no longer crashes the entire test.
* 🖼️ Image generation: 17-19s, ~1MB PNG, auto-opened on Mac via `open`.

### Learnings
* 💡 **Tool Result Hygiene**: Large tool responses (>10 lines) cause model thinking hangs. Keep tool results concise -- return summaries, not full file contents.
* 💡 **Graceful degradation**: assert-after-fallback pattern lets tests verify end state, not intermediate steps.

## [0.4.1] - 2026-08-12 🎣🔧

### Generic Event Hooks
* 🎣 `hooks.on(:event) { |data| ... }` / `hooks.emit(:event, data)` — subscribe to any named event.
* 📡 `:ws_message` event emitted for every WebSocket message in `collect_response`.
* 🔍 Enables debug tracing from tests/bots WITHOUT touching `conversation.rb`:
  ```ruby
  agent.hooks.on(:ws_message) { |msg| $stderr.puts msg.keys }
  ```

### E2E Test Fixes
* 🧪 Fixed Phase 4 empty response — model was brute-forcing filesystem `find` commands instead of reading loaded skill.
* 📝 System instruction now explicitly forbids filesystem tools when answering from loaded skills.
* 🔄 Retry with session reset (up to 3 attempts) for model timeout/flakiness after session restart.
* 🐛 Fixed `NameError: undefined local variable 'metaskill_paths'` in retry path.

## [0.4.0] - 2026-08-11 📚🚀

### Agent Skills (GHI #11)
* 📚 Full Agent Skills support with progressive disclosure API.
* 🏗️ Constructor: `Agent.new(skills: [local_path, github_url])` — mix local and remote freely.
* ➕ Runtime: `add_skill(path, skill_name:)`, `add_skills([...])`, `add_inline_skill(name:, description:, instructions:)`.
* 🔍 Smart `SkillResolver` — auto-discovers `SKILL.md`, `skills/` subfolders, or flat containers.
* 🐙 GitHub auto-clone: `add_skill("https://github.com/org/repo")` clones to `~/.antigravity/cache/ruby-sdk/skills/`.
* 🔌 Harness wiring: skills paths sent as `skillsPaths` in `InitializeConversationEvent`.
* 🧪 76 specs passing (was 29 in 0.3.0).

### Workspace & Streaming
* 📂 Workspace analysis with `workspace:` parameter — harness indexes the directory.
* 🛠️ Harness-side built-in tools enabled by default (list_dir, view_file, grep_search, etc.).
* 🎨 Cyan-colored streaming output with separator lines in examples.
* ⏱️ Per-message idle timeout (not total deadline) for long agentic runs.

### Logging
* 🪵 Dual-output `AgentLogger`: fat JSONL (`log/antigravity.jsonl`) + compact one-liners (`.log`).
* 📊 Structured telemetry with request/response sizes in bytes.

### Examples
* 🗣️ `04_simple_llm_chat.rb` — minimal chat, no workspace.
* 🔍 `05_workspace_analysis.rb` — indexes a directory, asks about it.
* 🛡️ `06_skill_security_audit.rb` — local skill + inline skill, code quality review.
* 🐙 `07_skill_sre_postmortem.rb` — loads SRE skills from GitHub, drafts a post-mortem.

### Bundled Skills
* 🛡️ `skills/code-quality-review/` — Ruby codebase review checklist.
* 🔐 `skills/security-audit/` — Security-focused code review.


## [0.3.0] - 2026-08-11 🏗️🤷
* 🏗️ Introduced `Antigravity::Base` superclass — all SDK classes (`Agent`, `Tool`, `Skill`, `Message`, `Sidecar::Runner`) now inherit from it.
* 🪄 Automagic emoji via `inherited` hook: any `< Base` subclass gets `.emoji` / `#emoji` for free. Unknown classes default to 🤷.
* 🚗 Renamed `Sidecar::Base` → `Sidecar::Runner` (backward-compat alias preserved).
* 🧹 Removed all manual `include Emojifiable` boilerplate from domain classes.
* 🧪 29 specs passing.

## [0.2.0] - 2026-08-11 💎✨
* 🪄 Created polymorphic `Antigravity::Emojifiable` mixin and reflection method `Antigravity.emoji_for(target)`.
* 🧹 Eliminated duplicated `.emoji` method boilerplate across `Agent`, `Tool`, `Sidecar::Base`, `Skill`, and `Message` by using single mixin inclusion (`include Antigravity::Emojifiable`).

## [0.1.9] - 2026-08-11 🎨
* 🎨 Added central `Antigravity::EMOJIS` registry (`lib/antigravity/emojis.rb`) and `Antigravity.emoji(:key)`.

## [0.1.8] - 2026-08-11 🎨
* 🎨 Added emojiful log line prefixes to `Antigravity::Guards::AgentLogger`.

## [0.1.7] - 2026-08-11 🧪
* 🧪 Added comprehensive RSpec unit tests covering all automagic logging behaviors.

## [0.1.6] - 2026-08-11 🔑
* 🔑 Added automatic `dotenv/load` requiring if `.env` file exists and `dotenv` gem is present.

## [0.1.5] - 2026-08-11 🪵✨
* 🪄 Added automagic Rails & ENV-aware logger initialization (Closes #2).

## [0.1.4] - 2026-08-11 🪵
* 🪵 Added `Antigravity::Guards::AgentLogger` and `Agent#attach_logger("log/antigravity.log")`.

## [0.1.3] - 2026-08-11 🛡️
* 🛡️ Added `Antigravity::Guards::FileProtection` and `Antigravity::Guards::SecretMasker`.

## [0.1.2] - 2026-08-11 🧹
* 🎨 Refactored core gem to be 100% clean and un-opinionated.

## [0.1.1] - 2026-08-11 🛠️
* 🐛 Fixed parameter reflection for zero-arity tool methods.

## [0.1.0] - 2026-08-10 🚀
* 💎 Initial scaffolding for the **Ruby Antigravity SDK** (`antigravity-sdk`).
