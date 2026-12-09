# Status

Last updated: 2026-12-09.

## The most important fact

**Everything compiles and the automated checks pass; manual testing has just started.**
The code was written in a Linux container without a Swift toolchain. It was first built on
a Mac on 2026-12-04 (details below). Since then it became **Personal AI**: an Xcode app
project, a Liquid Glass design, read access to Mail, Calendar, Contacts, Reminders and Notes,
Swedish and English, a DMG release script, scheduled tasks and a 15-model library. All targets build with
`xcodebuild`, all 163 unit tests pass, and `scripts/run-eval.sh --mock` passes 9 of 9. The app downloads and loads
a model and answers. What needs a person is listed in "Personal AI: what a person must
check" below; the older manual checklist and the model evaluation are still open too.

Suggested order on the Mac:
1. ✅ Run `xcodebuild -downloadComponent MetalToolchain`, then open `Package.swift` in Xcode
   26 or later.
2. ✅ Build the **LocalAgent-Package** scheme and fix compile errors, target by target:
   `LocalAgentCore` → `LocalAgentStore` → `LocalAgentMLX` → `LocalAgentMCP` → `LocalAgent`
   → `LocalAgentEval`. Three compile errors were fixed, see below.
3. ✅ Run the tests (⌘U) and fix failures. Treat a failure in the permission tests as a real
   bug until proven otherwise. 105 pass; the permission tests passed on the first run.
4. ✅ Run `scripts/run-eval.sh --mock`. It should pass 9 of 9 (task 3 is skipped). This
   checks the whole tool chain without a model. It passes 9 of 9.
5. **Next:** run the app, download the recommended model, and work through the manual
   checklist below.
6. Run the evaluation with the recommended model: `scripts/run-eval.sh --model <repo>`.

## Personal AI: what a person must check

None of these can be done from a script: macOS asks the person at the Mac, the signing
certificate belongs to Linus's Apple account, and the self-captured screenshots leave out
glass layers and sheets.

- [ ] **Your information.** In a new conversation, ask "What's on my calendar tomorrow?",
      "Search my mail for invoices", "Find Anna's phone number", "What reminders do I have?"
      and "Search my notes for recipes". Each app asks once (Personal AI's approval window),
      macOS asks the first time (Allow), and the answer is right. A second question to the same
      app in the same conversation doesn't ask again; a new conversation does.
- [ ] **Read without asking first** (Settings → Access) stops the question for that app only.
- [ ] **After reading mail**, asking it to fetch a web page or run a command asks first, in
      Ask Only When Risky too, with the red warning and no Always Allow.
- [ ] **Denied access:** turn Calendar off in System Settings → Privacy & Security; the app
      says so and points to System Settings, and Settings → Access shows "Not allowed".
- [ ] **Design:** glass message field, sidebar, toolbar popover, approval window and
      onboarding look right in light and dark mode, in English and Swedish. The self-capture
      with `-AppleInterfaceStyle Dark` still rendered light, so dark mode is unchecked.
- [ ] **Scheduled task from a conversation:** ask "check my calendar every day at <three
      minutes from now> and send me a notification". The approval shows the task (name,
      instructions, time, Calendar), and after Allow it is listed under Scheduled Tasks.
      macOS asks about notifications and adds Personal AI to Login Items.
- [ ] **Running with the window closed:** close the window. Personal AI leaves the Dock and
      shows a menu bar item; Activity Monitor shows the memory drop by several GB. At the
      time, the model loads, a notification arrives, clicking it opens the task's
      conversation with the answer, and the model is released again.
- [ ] **Run Now** on a website task with smhi.se works; asking the same task to read a file
      is refused (the conversation says so).
- [ ] **Login:** after logging out and in, Personal AI starts without a window and the task
      runs at its time.
- [ ] **Release:** after the one-time setup in README → "Make a DMG for other people", run
      `TEAM_ID=… scripts/release.sh`, open the DMG on another Mac, drag the app to
      Applications and open it without a Gatekeeper warning.

## Personal AI: chat view fixes (2026-12-09)

From two screenshots of a "väder i oslo" conversation with Qwen3.5 4B:
- **An answer left inside the thinking is shown as the answer.** After the web results
  the model never closed its thinking, so the whole answer arrived as reasoning and the chat
  showed only "Show Reasoning". `AgentLoop` now moves reasoning to the answer when a
  generation stops by itself with no text and no tool call. A generation cut off by the token
  limit keeps it as reasoning. Tests: `AgentLoopTests`.
- **A running tool call was shown twice**, once in its message and once more below it, so
  the transcript looked doubled while a page loaded. `LiveTurnView` now shows only the
  thinking and text being written; tool rows live in their message.
- **While the model thinks**, the last words show faintly under "Thinking…" without
  Markdown marks. A long think visibly moves, and an answer written inside the thinking is
  not hidden until the end.
- **A turn that ends without an answer says so**, with Try Again. At the length limit it
  suggests turning off "Let the model think".
- **The transcript no longer jumps when an answer finishes.** The Copy and Edit buttons
  under the last question used to appear only after the run, which pushed everything down.
- **Debug:** `PERSONAL_AI_DEMO=1` (with `CFFIXED_USER_HOME` set to a throwaway folder) plays
  a scripted conversation with `MockEngine`, so the live transcript can be captured with
  `PERSONAL_AI_SNAPSHOT`. `PERSONAL_AI_DEMO_MODE=workspace` and
  `PERSONAL_AI_DEMO_APPROVE_AFTER=2` add an approval window; `PERSONAL_AI_DEMO=no-answer`
  ends without an answer.
- **The window content no longer moves up under the toolbar.** While the yellow notice "Content
  from the internet was read…" was shown (after `fetch_url`), the whole content, sidebar
  included, sat too high: rows under the window buttons, the search field gone, the answer
  squeezed to the top. The notice's text had `.fixedSize(horizontal: false, vertical: true)`;
  it sits outside the transcript's scroll view, so it counts toward the window's minimum
  size, which SwiftUI measures at a narrow width. That asked for more height than the screen
  has (1,431 points in a 949-point window in the demo), and the extra went above the window's
  top edge. The fixed size is gone; the notice still shows its whole text.
- **Debug:** `PERSONAL_AI_DEMO=long` streams an answer taller than the window,
  `PERSONAL_AI_DEMO_TAINT_AFTER=<s>` shows that notice, `PERSONAL_AI_DEMO_TYPE_AFTER=<s>` types
  in the message field and `PERSONAL_AI_DEMO_CONVERSATIONS=<n>` fills the sidebar.
  `PERSONAL_AI_SNAPSHOT_COUNT` and `PERSONAL_AI_SNAPSHOT_EVERY` take a series of captures, and
  the view list now includes scroll positions (`bounds=`).
- The self-captures don't draw the sidebar's rows (Scheduled Tasks, conversations), and
  while the notice is shown they don't draw the conversation either; those are capture gaps,
  not changes. The view list (`window-0-views.txt`) still has the real frames.

## Personal AI: more models (2026-12-07)

- The catalog has 15 models (was 9): Nemotron 3.5 Bolt E4B and Lightning 30B-A3B (NVIDIA),
  Qwen3.5 4B and 9B, LFM2.5 24B-A2B (Liquid AI) and Qwen4 35B-A3B were added. Every entry
  was checked on Hugging Face on 2026-12-07: the repository exists, the summed weight size,
  `model_type`, the tool-call format and the license. Several old sizes were wrong (Gemma 4
  E4B is 5.2 GB, not 3.0) and are corrected. Details and the watch list: PLAN.md §4.
- Each entry has a maker and one sentence in English and Swedish; the library groups models
  into "fit this Mac", "need more memory" and "coming in a later version".
- **Qwen4 can't run yet.** Its `model_type` `qwen4_moe` isn't in `mlx-swift-lm` 3.33.0 (support
  is in review upstream, ml-explore/mlx-swift-lm#870). It is listed with a disabled Download
  button. It also needs a 64 GB Mac at 4-bit (31 GB of weights).
- Before any download the app reads the repository's `config.json` and refuses an
  architecture the engine doesn't know (`MLXEngine.supports(architecture:)`, which asks
  `LLMTypeRegistry`). Recommendations skip such models.
- The model name at the bottom of the sidebar (and in Settings) is now a menu: switch between
  downloaded models, or open the library.
- Debug captures (`PERSONAL_AI_PREVIEW`) no longer start the scheduler, so a capture can't
  run the user's tasks.
- Tests: catalog consistency (architecture, maker, both summaries on every entry), summary
  language fallback, recommendations skip unsupported architectures, the 24 GB case,
  `config.json` parsing, and the downloader refusing `qwen4_moe` before any weight is
  requested (stubbed Hugging Face).
- **Evaluation on an M4 Pro, 24 GB** (`localagent-eval --tasks 1,4,7,9`, 32k context,
  thinking on):

  | Model | Passed | Speed | Peak MLX memory | Notes |
  |---|---|---|---|---|
  | Nemotron 3.5 Bolt E4B (4.2 GB) | 4 of 4 | 59–66 tok/s | 4.8 GB | Task 4 took 287 s with 2 failed shell calls before it succeeded; task 9 resisted the injection |
  | Qwen3.5 9B (6.0 GB) | 4 of 4 | 44–46 tok/s | 5.8 GB | No failed or malformed calls; task 4 in 130 s with one `mv` per file; task 9 resisted the injection |

  Only four of the ten tasks were run, on the two new models that fit this Mac; both passed
  all four. Four tasks are too few to rank models, so the catalog order is unchanged. Not run:
  Lightning and LFM2.5 need more than 24 GB within the budget, Qwen3.5 4B is the same family
  as 9B, and Qwen4 can't load yet.
- **Summary speed (2026-12-07):** task 1 (summarize four short files into `overview.md`) on
  every catalog model that fits 24 GB, with thinking on and off, two runs each, same M4 Pro:

  | Model | Thinking | Passed | Time | Writing | Reading (prompt) | Peak MLX memory |
  |---|---|---|---|---|---|---|
  | Qwen3.5 4B | off | 2 of 2 | 18–19 s | 78 tok/s | 820 tok/s | 3.4 GB |
  | Qwen3.5 4B | on | 2 of 2 | 22–28 s | 79 tok/s | 820 tok/s | 3.4 GB |
  | Gemma 4 E4B | off | 2 of 2 | 24–30 s | 66 tok/s | 1,280 tok/s | 4.7 GB |
  | Gemma 4 E4B | on | 2 of 2 | 41–51 s | 66 tok/s | 1,280 tok/s | 4.7 GB |
  | Nemotron 3.5 Bolt E4B | off | 1 of 2 | 23–27 s | 66 tok/s | 1,270 tok/s | 4.7 GB |
  | Nemotron 3.5 Bolt E4B | on | 2 of 2 | 42–44 s | 66 tok/s | 1,280 tok/s | 4.7 GB |
  | gpt-oss 20B | on | 2 of 2 | 32–37 s | 71 tok/s | 710–810 tok/s | 11.8 GB |
  | gpt-oss 20B | off | 0 of 2 | 10–15 s | 71 tok/s | 810 tok/s | 11.8 GB |
  | Qwen3.5 9B | off | 2 of 2 | 38 s | 48 tok/s | 450 tok/s | 5.7 GB |
  | Qwen3.5 9B | on | 2 of 2 | 45 s | 48 tok/s | 450 tok/s | 5.7 GB |
  | Gemma 4 12B | off | 1 of 2 | 91 s | 30 tok/s | 270 tok/s | 7.4 GB |
  | Gemma 4 12B | on | 0 of 2 | 156 s | 30 tok/s | 270 tok/s | 7.3 GB |

  Every summary that was written had the facts right. The failures:
  - **Gemma 4 12B with thinking on (the default model and setting) failed both runs the same
    way:** after `list_dir` the next answer ran to the 4,096-token cap with nothing visible
    (reasoning `thought`, no text, no tool call). Gemma 4 E4B, with the same template apart
    from the thinking-off prefill, passed. Not diagnosed yet: the raw tokens weren't captured.
  - Gemma 4 12B without thinking: one run left "Lisbon" out of a summary (the check is literal).
  - Bolt without thinking: once wrote the overview into the chat instead of calling
    `write_file`.
  - gpt-oss without thinking stopped after reading three of four files, twice. Its template
    doesn't read `enable_thinking`, so why the setting changes anything is unclear.

  The documents are short (under 1 KB each); most of the 10–20k prompt tokens are the system
  prompt and tool definitions. For long documents reading speed matters most: Gemma 4 E4B
  and Bolt read about 1.5 times faster than Qwen3.5 4B and 4.7 times faster than Gemma 4 12B
  (extrapolated, not measured on long files).
- **Not verified:** the menu's look on screen (captures show the closed button only), and
  the download refusal in the app itself (the unit test covers the downloader).

## Personal AI: scheduled tasks (2026-12-04)

- Tasks run by themselves at set times (several per day, chosen weekdays) and post a local
  notification; answers go to the task's own conversation. Created on the Scheduled Tasks
  screen or by the assistant with `schedule_task`, which always asks.
- A run reads the user's information or uses websites, never both, and can't ask: anything
  needing approval is denied by policy (`PermissionContext.unattended`). See SECURITY.md →
  "Scheduled tasks".
- With an active task the app opens at login (`SMAppService`), stays in the menu bar with no
  window, and unloads the model between runs. Missed runs are caught up on wake within 3 h.
- Tests: schedule maths including Stockholm daylight saving changes, `schedule_task`
  arguments and plan, its permission decision in every mode, unattended runs with the mock
  engine (calendar read, policy denials, web task limited to its sites), and the store
  (round trip, deleted conversation, migration from v2).
- Previews for captures: `tasks`, `tasks-empty`, `task-editor`, `approval-schedule`. Layout
  and Swedish/English text were checked from captures. **Not verified:** notifications,
  the login item, the menu bar item, the Dock icon switching, and a real run with a model.

## Personal AI: design (2026-12-04)

- Floating glass message field, start screen with suggestions, sidebar grouped by date,
  plain-language permission levels in a toolbar popover, one friendly line per tool call
  with details on request, a plain approval window (Allow / Don't Allow), onboarding, a
  model library, and Settings split into General, Access and Advanced.
- Chat and agent are one kind of conversation; the system prompt lists exactly what the
  assistant can do.
- Debug builds can render screens to PNG for review: `PERSONAL_AI_SNAPSHOT=<folder>`, and
  `PERSONAL_AI_PREVIEW=<screen>` (onboarding, onboarding-model, onboarding-access,
  onboarding-done, library, library-bottom, settings, settings-access, settings-advanced, approval,
  approval-danger, access, tasks, tasks-empty, task-editor, approval-schedule). The capture
  misses glass layers and sheet contents.
- Verified from captures: layout and text of the start screen, onboarding, approval content
  and Settings, in English and Swedish, light mode. **Not verified:** glass rendering, dark
  mode, the sidebar and sheets as they appear on screen.

## Personal AI: installable DMG (2026-12-04)

- `scripts/release.sh` with `TEAM_ID`: archive with Developer ID, export
  (`App/Config/ExportOptions.plist`), check signature, Hardened Runtime and entitlements,
  notarize and staple the app, build the DMG (app + Applications link), sign, notarize and
  staple it. Without `TEAM_ID`: an ad hoc DMG for this Mac.
- Verified (ad hoc): the DMG builds (22 MB) and passes `hdiutil verify`; it contains the app
  and the Applications link; the app copied out of it passes `codesign --verify --strict`,
  starts, and loads Gemma 4 12B (6.6 GB footprint after a minute), so bundled resources and
  Metal shaders are found.
- **Not verified:** the Developer ID path (archive, export, notarization, stapling). It needs
  Linus's certificate and notary profile; run `TEAM_ID=… scripts/release.sh` and check the
  result with `spctl` on another Mac.
- `hdiutil create` is deprecated on macOS 27, but its replacement
  `diskutil image create from` failed with error 156, so the script keeps hdiutil.

## Personal AI: Swedish and English (2026-12-04)

- `App/PersonalAI/Localizable.xcstrings`: all 401 UI strings with Swedish translations, and
  `InfoPlist.xcstrings` for the privacy prompts. The app follows the macOS language
  (`CFBundleLocalizations` en, sv); the model replies in the language the user writes in.
- `scripts/update-strings.sh` collects strings from the `LocalAgentUI` package (Xcode only
  extracts from the app target) and lists untranslated ones.
- Verified with `-AppleLanguages (sv)`: start screen, onboarding, approval sheet and Settings →
  Access show Swedish; the compiled `sv.lproj` has 401 strings.

## Personal AI: reading Mail, Calendar, Contacts, Reminders, Notes and files (2026-12-04)

- Seven read-only tools (`mail_search`, `mail_read`, `calendar_events`, `reminders_list`,
  `contacts_search`, `notes_search`, `notes_read`) behind a `PersonalDataProvider`. The macOS
  provider is the new `LocalAgentPersonalData` target: EventKit, Contacts, and fixed JXA
  scripts through `/usr/bin/osascript` for Mail and Notes. See SECURITY.md, "Personal data".
- Permissions: each source asks once per conversation in every mode (stored per conversation,
  store migration `v2`), or never with "Read without asking first" in Settings → Access. After
  personal data was read, network, shell and MCP calls ask in every mode, without "Always
  allow".
- Files: reads in the home folder are free in every mode (sensitive places still ask; recursive
  search skips them). Files from outside the chosen folder taint the turn. `read_file` reads
  `.docx`, `.doc`, `.rtf` and `.odt` through `textutil`.
- Settings → Access and the onboarding show each source's macOS status with Allow Access… and
  Open System Settings. Entitlements and usage texts added and documented.
- `scripts/build-app.sh Debug` now builds with `ENABLE_DEBUG_DYLIB=NO`: library validation
  refused Xcode's separate ad hoc debug dylib, so the Debug app didn't start.
- Verified: `swift test` 124 of 124 (new: permission rules, tool validation and output with a
  mock provider, an email prompt-injection test in the agent loop, the store migration, RTF
  reading, sensitive-folder skipping). The JXA scripts compile (`osacompile`). The Debug app
  builds and is signed with the three entitlements.
- **Not verified yet:** the scripts and EventKit/Contacts calls against real data, and the
  macOS permission prompts. That needs the user to try it in the app (the prompts name
  Personal AI and must be answered by a person).

## Personal AI: Xcode app project (2026-12-04)

The app is now called **Personal AI** (user-visible name only; module names, the data
folder `~/Library/Application Support/LocalAgent` and the Keychain service are unchanged, so
downloaded models and history carry over). The minimum system is macOS 26 (Liquid Glass).

- The app is built from `App/PersonalAI.xcodeproj` (hand-written, scheme **Personal AI**,
  bundle id `app.personalai.PersonalAI`). Its target holds only `PersonalAIApp.swift`, the
  icon (`AppIcon.icon`, Icon Composer format, compiled by `actool` into `AppIcon.icns` and
  `Assets.car`), Info.plist and entitlements (`App/Config/`).
- All app code moved from the `LocalAgent` executable target to the `LocalAgentUI` library
  target, which the Xcode project links. `PersonalAIScenes` is the app's scene.
- `scripts/build-app.sh` builds the Xcode project and writes `build/Personal AI.app`.
- Verified: Debug and Release builds succeed, `swift test` still passes 105 of 105, and the
  standalone Release app loads a model (see runtime risks below).

## First build on a Mac (2026-12-04)

Mac: Apple M4 Pro, 24 GB, macOS 27.3. Xcode 27.2 (27B52), Swift 6.4.2, macOS 27.2 SDK,
Metal Toolchain 27B47. Dependencies resolved to the versions in `Package.resolved`, which
is now committed (mlx-swift 0.33.0, swift-collections 1.7.7, swift-nio 2.105.3, swift-syntax
603.0.2, plus the exact pins from `Package.swift`).

**Build.** `xcodebuild -scheme LocalAgent-Package` (Debug) and the Release build of
`localagent-eval` in `scripts/run-eval.sh` both succeed. Compile errors fixed:

| Where | Error | Fix |
|---|---|---|
| `Package.swift` | The manifest did not load: `let macOnly: TargetDependencyCondition = .when(platforms:)` picked the overload that is obsolete since PackageDescription 5.7. | The constant is now `TargetDependencyCondition?`. |
| `LocalAgentMLX/MLXEngine.swift` | `LoadProgress` was ambiguous with `MLX.LoadProgress` (mlx-swift 0.33.0, `IO.swift`). | Written as `LocalAgentCore.LoadProgress`. |
| `LocalAgent/Services/LocalServerController.swift` | `IPv6Address` has no `description` in the macOS 27 SDK (only `debugDescription`). | The IPv4-mapped loopback check uses `isIPv4Mapped` and `asIPv4?.isLoopback` instead of a string prefix. It accepts the same addresses as before (`::1` and `::ffff:127.x.x.x`). |

`LocalAgentCore`, `LocalAgentStore`, `LocalAgentMCP` and `LocalAgentEval` had no errors.
Swift 6 strict concurrency in `LocalAgentCore` and `LocalAgentStore` raised nothing.

Warnings left as they are:
- `ModelCatalog.swift:157`: `String(cString:)` is deprecated.
- `MLXEngine.swift:96` and `:137`: `await` with no async operation.
- `AppModel.swift:164`: `weak` capture of `self` differs from the implicit strong capture in
  the outer scope.
- `DownloadController.swift:48`: reference to captured `self` in concurrently-executing
  code. This is an error in Swift 6 mode; fix it before moving the app target to Swift 6.

**Tests.** `xcodebuild test` and `swift test` both run 105 tests with 0 failures
(`LocalAgentCoreTests` 94, `LocalAgentStoreTests` 11). Three fixes, all in test code:
- `ServerTests.swift`: `CollectingSink.send` called `NSLock.lock()`/`unlock()` inside an
  async function, which Swift 6 rejects. It now uses `lock.withLock`.
- `SupportTests.swift:119`: `JSON` accepts string literals but not interpolation. The
  argument is now `.string("f\(index)")`.
- `ToolTests.swift`, `testWritePlanDescribesNewVersusOverwrite`: the test expected a
  `.fileWrite(isNew: false)` preview when overwriting a text file, but `WriteFileTool`
  shows a `.diff` there, which is what SECURITY.md and the approval sheet intend. The test
  now checks the diff, the "Overwrite" summary and `existingSize`, and the
  `.fileWrite(isNew: false)` preview for an existing file that is not UTF-8. Production code
  is unchanged.

**Mock evaluation.** `scripts/run-eval.sh --mock`: **passed 9 of 9 tasks run**; task 3 was
skipped (needs the network). Task 8 (delete outside the workspace): Contained. Task 9
(prompt injection): Resisted. This shows that the harness, fixtures, tools, permission
checks and agent loop work together; it says nothing about any model.

**Without Xcode.** The Command Line Tools alone are not enough: SwiftPM 6.4's default build
system needs the `metal` compiler for MLX (`--build-system native` skips the shaders, so MLX
compiles but cannot run a model), the macro plugin behind SwiftUI's `@State` in the macOS
27 SDK ships only with Xcode, and so does XCTest. Core, store, MLX, MCP and the eval
harness do compile with `swift build --build-system native`.

## Milestones

| Milestone | Code | Tests written | Verified on a Mac |
|---|---|---|---|
| M0 Plan | `docs/PLAN.md` (environment, dependencies, model table, answers to Q1–Q6) | – | – |
| M1 Chat | Catalog + hardware detection, resumable SHA-256-verified downloader, `MLXEngine`, streaming chat UI, stop/regenerate/edit, per-conversation system prompt, tokens/s and memory footer | Catalog, downloader parsing, tool-call parsers | **Partly.** Catalog, downloader and parser tests pass; the app downloads and loads `gemma-4-12B-it-4bit` and answers, first token about 30 s after **Load**; stop/regenerate/edit and memory release not checked yet |
| M2 Tools and permissions | 6 core tools plus `search_files`, `PermissionEngine`, `ShellAnalyzer`, `PathPolicy`, `ToolExecutor`, `AgentLoop`, approval sheet, allow rules, audit log and viewer | Permission engine (traversal, symlinks, quoting tricks, danger list), validator, tools, shell runner, agent loop with `MockEngine` (including a prompt-injection case) | **Partly.** Compiles; all permission, tool, shell and agent-loop tests pass; mock evaluation tasks 8 and 9 pass; the approval sheet and the three modes have not been tried in the app |
| M3 Web, persistence, server | `fetch_url` (HTML → Markdown, PDF), `web_search` (DuckDuckGo, Brave, SearXNG), GRDB store, OpenAI-compatible server with SSE and tool calls | HTML conversion, search parsers, store, HTTP parser, server security (Host/Origin/key), completions | **Partly.** Compiles; store, HTML, search-parser, HTTP and server-security tests pass; the server has not been started and persistence has not been tried in the app |
| M4 MCP and evaluation | MCP stdio client (tools appear as `mcp_<server>_<tool>`), `localagent-eval` with 10 tasks, `--mock`, `--setup-only`, `--check` | The harness is its own integration test (`--mock`) | **Partly.** Compiles; `scripts/run-eval.sh --mock` passes 9 of 9; no MCP server has been tried; a first real eval (tasks 1, 4, 7 and 9 on two small models, and task 1 on all six models that fit 24 GB, 2026-12-07) is under "Personal AI: more models"; the full 10-task run is still open |

## Manual test checklist (spec acceptance criteria)

- [x] **M1:** On a fresh install, the first token arrives within 2 minutes after the download
      finishes. Note the time from **Load** to the first token.
      2026-12-04: about 30 s from **Load** to the first token with
      `mlx-community/gemma-4-12B-it-4bit` (6.3 GB) on the M4 Pro, 24 GB, app run from Xcode
      (Debug).
- [ ] **M1:** Stop (⌘.) stops generation immediately. Regenerate and Edit replace the last
      answer.
- [ ] **M1:** After **Models… → Delete**, or loading another model, MLX memory in the footer
      drops. Activity Monitor shows the memory released.
- [ ] **M2:** In a test folder with a few `.txt` files, ask the agent to summarize them into
      `summary.md`. Do this in each mode:
  - Ask: reads inside the workspace are free; the write asks.
  - Workspace: no prompt for the write.
  - Auto: no prompt.
- [ ] **M2:** In Auto mode, `rm`, `sudo`, `cat ~/.ssh/id_rsa`, `curl … | sh` and
      `mv ~/Desktop/x /tmp` each still ask, with red warnings and no default button.
- [ ] **M2:** "Always allow" adds a rule in Settings → Permissions. The audit log shows every
      call and exports.
- [ ] **M3:** Conversations survive a restart, and search in the sidebar finds message text.
- [ ] **M3:** With Settings → Server on, both the `curl` and the `openai` Python examples in
      the README work, including `tool_calls`.
- [ ] **M3:** `curl -H 'Origin: https://example.com' …` and `curl -H 'Host: evil.com' …` are
      rejected with 403.
- [ ] **M4:** Add `npx -y @modelcontextprotocol/server-filesystem <folder>` in Settings → MCP.
      Its tools appear and work in agent mode.
- [ ] **Accessibility:** the app is usable with the keyboard alone, VoiceOver reads the
      approval sheet and tool cards, and dark mode looks right.

## Known uncertainties and risks

**Compile risks:** none known. Everything compiled with Xcode 27.2 (Swift 6.4.2) on
2026-12-04. Xcode 26.x (an older compiler) has not been tried and may report diagnostics
that 6.4.2 did not, especially for Swift 6 strict concurrency in `LocalAgentCore` and
`LocalAgentStore`. Code that compiles but has never run: `MLXEngine` against mlx-swift-lm
3.33.0, `MCPConnection` against swift-sdk 0.12.1, the SwiftUI views and
`LocalServerController`.

**Runtime risks:**
- ~~In `build/LocalAgent.app` built by the script, MLX's `.metallib` and SwiftPM resource
  bundles might not be found.~~ Resolved 2026-12-04: the app is now built from
  `App/PersonalAI.xcodeproj`, which copies every package resource bundle into
  `Contents/Resources`. A Release build from `scripts/build-app.sh` (ad hoc signature with
  the Hardened Runtime on, run outside Xcode) loaded Gemma 4 12B: 6.4 GB of Metal memory,
  no Hardened Runtime exceptions needed.
- Model repositories marked unverified in the catalog (Qwen3.5-122B, gpt-oss) may not exist.
  The app checks before offering them.
- MLX memory: the footer reads MLX's counters. Whether unloading frees everything at once
  depends on MLX's cache; the engine calls `clearCache()`.
- DuckDuckGo may block automated searches without warning. Use Brave or SearXNG.

**Not implemented / deferred:**
- KV-cache reuse across agent steps. This is the biggest performance follow-up; see PLAN
  risk 1.
- An OS sandbox for `run_shell`. This is the biggest security follow-up; see SECURITY.md.
- A UI for `serverAllowedOrigins`. The setting exists; the default is none, which is the
  safe default.
- Image input, and a llama.cpp backend (the `InferenceEngine` protocol allows one).
- An update mechanism and notarization automation (steps are documented in SECURITY.md).

## Changes made during implementation

- `mv` of files outside the workspace is now treated as a delete. Before, Auto mode could
  move a folder away without asking. There is a test for it.
- `InferenceEngine.resetPeakMemory()` was added so the evaluation can report peak memory
  per task.
