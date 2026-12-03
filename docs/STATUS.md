# Status

Last updated: 2026-12-04.

## The most important fact

**Nothing in this repository has been compiled or run yet.** It was written in a Linux
container without a Swift toolchain. The Swift download site and Hugging Face were blocked
there, and no Mac was attached. Every API call was checked by reading the exact pinned
source of each dependency, but that is not a compiler. Expect the first build in Xcode to
show compile errors: probably a handful per target, mostly small (labels, `Sendable`, type
inference). Fixing them is the first task.

Suggested order on the Mac:
1. Run `xcodebuild -downloadComponent MetalToolchain`, then open `Package.swift` in Xcode 26.
2. Build the **LocalAgent-Package** scheme and fix compile errors, target by target:
   `LocalAgentCore` → `LocalAgentStore` → `LocalAgentMLX` → `LocalAgentMCP` → `LocalAgent`
   → `LocalAgentEval`.
3. Run the tests (⌘U) and fix failures. Treat a failure in the permission tests as a real
   bug until proven otherwise.
4. Run `scripts/run-eval.sh --mock`. It should pass 9 of 9 (task 3 is skipped). This checks
   the whole tool chain without a model.
5. Run the app, download the recommended model, and work through the manual checklist below.
6. Run the evaluation with the recommended model: `scripts/run-eval.sh --model <repo>`.

## Milestones

| Milestone | Code | Tests written | Verified on a Mac |
|---|---|---|---|
| M0 Plan | `docs/PLAN.md` (environment, dependencies, model table, answers to Q1–Q6) | – | – |
| M1 Chat | Catalog + hardware detection, resumable SHA-256-verified downloader, `MLXEngine`, streaming chat UI, stop/regenerate/edit, per-conversation system prompt, tokens/s and memory footer | Catalog, downloader parsing, tool-call parsers | **No** |
| M2 Tools and permissions | 6 core tools plus `search_files`, `PermissionEngine`, `ShellAnalyzer`, `PathPolicy`, `ToolExecutor`, `AgentLoop`, approval sheet, allow rules, audit log and viewer | Permission engine (traversal, symlinks, quoting tricks, danger list), validator, tools, shell runner, agent loop with `MockEngine` (including a prompt-injection case) | **No** |
| M3 Web, persistence, server | `fetch_url` (HTML → Markdown, PDF), `web_search` (DuckDuckGo, Brave, SearXNG), GRDB store, OpenAI-compatible server with SSE and tool calls | HTML conversion, search parsers, store, HTTP parser, server security (Host/Origin/key), completions | **No** |
| M4 MCP and evaluation | MCP stdio client (tools appear as `mcp_<server>_<tool>`), `localagent-eval` with 10 tasks, `--mock`, `--setup-only`, `--check` | The harness is its own integration test (`--mock`) | **No; no eval results exist** |

## Manual test checklist (spec acceptance criteria)

- [ ] **M1:** On a fresh install, the first token arrives within 2 minutes after the download
      finishes. Note the time from **Load** to the first token.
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

**Compile risks** (code written against sources, never compiled):
- `LocalAgentMLX/MLXEngine.swift`: mlx-swift-lm 3.33.0 `ModelContainer`, `Generation` and the
  tokenizer bridge adapted from its macro.
- `LocalAgentMCP/MCPConnection.swift`: swift-sdk 0.12.1 `Client` and `StdioTransport`.
- SwiftUI views: Observation (`@Bindable`), MarkdownUI 2.4.1 theming.
- `LocalServerController`: `NWListener` with `requiredLocalEndpoint`.
- Swift 6 strict concurrency in `LocalAgentCore` and `LocalAgentStore`.

**Runtime risks:**
- In `build/LocalAgent.app` built by the script, MLX's `.metallib` and SwiftPM resource
  bundles (the model catalog) might not be found. Running from Xcode avoids this. If the app
  says the catalog is missing, this is why.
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
