# CLAUDE.md

Guidance for working on **Personal AI** (internally LocalAgent): a native macOS (SwiftUI, Swift 6
toolchain, macOS 26+, Liquid Glass) assistant that runs the model locally with MLX Swift. Only
the user-visible name is Personal AI; module names, `~/Library/Application Support/LocalAgent`
and the Keychain service stay `LocalAgent` so existing models and history keep working.

Read `docs/PLAN.md` for decisions and their reasons, `docs/STATUS.md` for what works and
what is unverified, and `docs/SECURITY.md` for the threat model.

## Commands

```bash
open App/PersonalAI.xcodeproj                 # the app; Run in Xcode (scheme "Personal AI")
swift test                                    # core + store tests (also run on Linux)
swift test --filter PermissionEngineTests     # one test class
scripts/build-app.sh [Debug|Release]          # "build/Personal AI.app", ad hoc + Hardened Runtime
scripts/release.sh                            # signed, notarized DMG (see docs/SECURITY.md)
scripts/update-strings.sh                     # collect UI strings into Localizable.xcstrings
scripts/run-eval.sh --mock                    # build localagent-eval and validate the harness
scripts/run-eval.sh --model <repo> --tasks 1,9
```

- The app and the eval CLI must be built with Xcode or `xcodebuild`. Plain `swift build`
  cannot compile MLX's Metal shaders.
- Xcode 26+ is required (swift-tools-version 6.2), plus
  `xcodebuild -downloadComponent MetalToolchain`.
- `App/PersonalAI.xcodeproj` is hand-written (objectVersion 77, a synchronized `App/PersonalAI`
  folder, a local package reference to `..`). Its app target only holds `PersonalAIApp.swift`,
  the icon (`AppIcon.icon`, Icon Composer format) and the String Catalogs; all app code lives
  in the `LocalAgentUI` package target. Info.plist and entitlements are in `App/Config/`.

## Layout

| Target | Language mode | Notes |
|---|---|---|
| `LocalAgentCore` | Swift 6 | Agent loop, tools, permissions, catalog, downloader, web, server logic. **No AppKit, SwiftUI, Network.framework or MLX**: must build on Linux. Use `#if canImport(Darwin)` for macOS-only pieces (PDFKit, URLSession streaming) with a Linux fallback that throws. |
| `LocalAgentStore` | Swift 6 | GRDB persistence. Migrations are append-only (`v1`, `v2`, …); never edit a shipped migration. |
| `LocalAgentMLX` | Swift 5 | The only file that touches `mlx-swift-lm`. Upgrades of MLX happen here. |
| `LocalAgentMCP` | Swift 5 | MCP stdio client; MCP tools become `AgentTool`s. |
| `LocalAgentPersonalData` | Swift 5 | macOS-only `PersonalDataProvider`: EventKit, Contacts, and fixed read-only JXA scripts (`osascript`) for Mail and Notes. Model input goes in as a JSON argument, never into script text. |
| `LocalAgentUI` | Swift 5 | SwiftUI app: `AppModel` (`@Observable`, main actor), views, `PersonalAIScenes`. Linked by the Xcode app target. |
| `LocalAgentEval` | Swift 5 | `localagent-eval`: 10 tasks, fixtures, checks, report. |

The glue targets use Swift 5 mode on purpose (see PLAN §7.5). Don't switch them to Swift 6
without building on a Mac.

## Rules that must not be broken

These come from the product spec. A change that weakens one of them is a bug, even if
tests pass.

1. **One choke point.** Every tool call goes `AgentTool.plan` → `PermissionEngine.evaluate` →
   approval (if asked) → `AgentTool.execute` → audit entry, all inside `ToolExecutor.run`.
   Nothing else calls `execute`. `plan` has no side effects and must describe everything
   `execute` will do (canonical paths, exact command, URL, diff). `execute` must not do more
   than its plan.
2. **Canonicalize before checking.** Paths go through `PathPolicy.canonicalize` (resolves
   `~`, `..` and symlinks, including dangling ones) before any permission decision.
   `PathPolicy.isInside` matches whole components (`/ws` does not contain `/ws-other`).
3. **Always ask, in every mode, Auto included:**
   - deletes (`rm`, `trash`, `git clean`, `mv` of files outside the workspace, overwriting
     non-empty files outside the workspace),
   - `sudo` and other privilege escalation,
   - `chmod`/`chown`/ACL changes,
   - `~/.ssh`, keychains, browser profiles and credential files,
   - `curl … | sh` patterns,
   - disk formatting,
   - hosts not approved in the conversation, and private-network hosts,
   - commands the analyzer cannot parse.

   Dangerous actions never get an "Always allow" rule. Allow rules match simple commands
   only, token by token.
4. **Untrusted content.** File, shell, web and MCP output reaches the model wrapped by
   `PromptBuilder.toolMessageContent` as `<untrusted_content>`, and wrapper tags inside the
   content are neutralized. Web, MCP and personal data results (and files from outside the
   chosen folder) set `taintsTurn`. After that, shell
   commands and file writes in Workspace mode need approval for the rest of the turn.
   Tool output can never change permissions, rules or settings.
5. **LocalAgent's own data is off limits.** Writes to `~/Library/Application Support/LocalAgent`
   (database, audit log, models) are denied outright, not prompted.
6. **Shell hygiene.** `run_shell` uses a scrubbed environment (`ProcessRunner.scrubbedEnvironment`;
   nothing inherited from the app except `USER`), its own process group, a timeout that
   kills the group, and an output cap that keeps the head and tail.
7. **Local server.** It binds to `127.0.0.1` only, rejects non-loopback `Host` headers and
   any `Origin` that is not explicitly allowed, rejects CORS preflight, compares API keys
   in constant time, and never executes tools.
8. **No telemetry.** The only network traffic is: model downloads, `fetch_url`/`web_search`
   calls the user allowed, and user-configured MCP servers. Don't add analytics, crash
   reporters or update checks.
9. **No secrets in code or settings files.** API keys go in the Keychain (`KeychainStore`).
10. **No force-unwraps in production paths** without a comment saying why they can't fail.
11. **Hardened Runtime, no App Sandbox** (needed for general file and shell access).
    Don't add entitlements without documenting them in `docs/SECURITY.md`.

## Conventions

- Dependencies are pinned to exact versions in `Package.swift`. Upgrade deliberately, one
  at a time, and re-read the dependency's changelog. `mlx-swift-lm` breaks APIs between
  majors.
- New tools: implement `AgentTool` in `LocalAgentCore/Tools`, give `plan` precise
  `PlannedAction`s, mark results from outside sources `isUntrusted` (and `taintsTurn`
  for web/MCP), and register the tool in `ToolRegistry.builtIn()`. Add tests for argument
  validation and for the permission decision.
- Personal data (Mail, Calendar, Contacts, Reminders, Notes) is read-only. Each source asks
  once per conversation in every mode; after it was read, network, shell and MCP calls ask in
  every mode (`DangerKind.personalDataInTurn`). Don't add tools that write to these apps
  without a new design review.
- Scheduled tasks run without the user (`PermissionContext.unattended`: anything that would
  ask is denied by policy in `ToolExecutor`). `schedule_task` always asks, in every mode, with
  no "Always allow". A run gets only read tools or only web tools (`ScheduledRun`), never
  writes, `run_shell`, MCP or `schedule_task`; don't widen that without a design review.
- New danger patterns: add them to `ShellAnalyzer` with a test in `PermissionEngineTests`
  showing that the command asks even in Auto mode.
- Model catalog (`Resources/model-catalog.json`): check each entry on Hugging Face before
  adding it (the repository exists, the summed `.safetensors` size, `model_type` from
  `config.json`, the license on the original model card, and a tool-call format that
  `mlx-swift-lm` recognizes). Every entry needs `architecture`, `maker` and an `en` and `sv`
  `summary` (tests enforce this). A model whose architecture the pinned `mlx-swift-lm`
  doesn't know is shown as "coming in a later version" and can't be downloaded.
- Keep `MockEngine` able to script any new `GenerationEvent`, so the agent loop stays
  testable without a model.
- Languages: English (source) and Swedish, following the macOS language. UI text goes through
  `Text("literal")`, `LocalizedStringKey` parameters or `String(localized:)`; the catalogs are
  `App/PersonalAI/Localizable.xcstrings` and `InfoPlist.xcstrings` (usage descriptions). After
  changing UI text run `scripts/update-strings.sh` and translate what it lists. The core keeps
  English (audit log, model-facing text); `Views/Presentation.swift` maps it to UI wording.
- UI: every control needs an accessibility label when its text isn't self-explanatory. Use
  semantic colors so dark mode works. Keyboard shortcuts for primary actions.
- In the main window, text outside a scroll view (the message field area, the sidebar's bottom
  bar, toolbars) must not use `.fixedSize(horizontal: false, vertical: true)`: it raises the
  window's minimum height, and on a full-height window the content then moves up under the
  toolbar. Inside scroll views, sheets and popovers it is fine.
- Errors shown to users say what happened and what to do; errors returned to the model say
  how to fix the call.
- Update `docs/STATUS.md` when a milestone item changes state. Report eval results as
  they are, including failures.

## Tests

- `Tests/LocalAgentCoreTests`: permission engine (traversal, symlinks, quoting tricks,
  danger list), argument validation, tool-call parsers (fixtures in `Fixtures/`), catalog
  selection, tools and shell runner, agent loop (with `MockEngine`), HTTP parser and server
  security, support code.
- `Tests/LocalAgentStoreTests`: persistence.
- The eval harness (`--mock`) is the integration check for the whole tool chain.
- CI: `.github/workflows/tests.yml` runs `swift test`, `scripts/build-app.sh Release` and
  `scripts/run-eval.sh --mock` (which exits non-zero if a reference solution fails) on every
  pull request and push to `main`. Work on a branch and open a pull request against `main`.
