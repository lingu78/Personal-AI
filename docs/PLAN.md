# LocalAgent: M0 plan and decisions

Status: written 2026-12-03. The owner asked the team to proceed without waiting for
approval ("don't ask, build it as well as you can"). Every decision below was taken
autonomously and is open for revision. Items marked **UNVERIFIED** could not be
checked from the build environment (see section 1).

## 1. Environment report

| Item | Finding |
|---|---|
| Build host for this session | Linux cloud container (Ubuntu 24.04, x86_64, 4 vCPU, 15 GB RAM). **Not a Mac.** |
| `sw_vers`, `xcodebuild`, `uname -m` on the target Mac | Not available: no Mac is attached to the session. |
| Swift toolchain in the container | None. `download.swift.org` is blocked by the session's network policy, so Swift could not be installed. |
| `huggingface.co` | Blocked by the session's network policy. Model availability was verified indirectly (see section 4). |
| GitHub (git over HTTPS) | Reachable. Dependency sources were cloned and read directly. |

Consequence: **no code in this repository has been compiled yet.** All code was written
against the real source of each dependency (cloned at the versions pinned in
`Package.swift`), but the first compile happens on the owner's Mac. Expect a short
round of compile fixes.

Requirements for the Mac: Apple Silicon, macOS 15 or newer, **Xcode 26 or newer**
(`mlx-swift-lm` 3.x declares `swift-tools-version: 6.2`). Xcode 26 ships the Metal
toolchain as a separate download; see README.

## 2. Dependencies (pinned, exact versions)

| Package | Version | Why | Alternatives rejected |
|---|---|---|---|
| `ml-explore/mlx-swift-lm` | 3.33.0 | Apple's in-process LLM runtime for Apple Silicon. Holds the LLM code now (moved out of `mlx-swift-examples` in 3.x). Ships tool-call parsers for 15+ families, reasoning routing, KV-cache quantization, wired-memory policies. | llama.cpp (kept possible behind `InferenceEngine`). |
| `huggingface/swift-transformers` | 1.4.0 | Tokenizers + Jinja chat templates. The only tokenizer integration `mlx-swift-lm` documents. | — |
| `groue/GRDB.swift` | 7.12.1 | SQLite persistence. See Q4. | SwiftData |
| `scinfu/SwiftSoup` | 2.14.5 | HTML parsing for `fetch_url` (HTML to markdown) and the DuckDuckGo result page. Pure Swift. | `NSAttributedString(html:)` (main-thread WebKit, poor output) |
| `modelcontextprotocol/swift-sdk` | 0.12.1 | Official MCP SDK (spec 2025-11-25), client + stdio transport. | Hand-rolled JSON-RPC |
| `gonzalezreal/swift-markdown-ui` | 2.4.1 | Markdown rendering with code blocks in SwiftUI. Stable (maintenance mode). | `AttributedString(markdown:)` (no block-level rendering); `textual` 0.5 (pre-1.0) |

Deliberately **not** used:
- `swift-huggingface` / `MLXHuggingFace` macros: we need pause/resume and checksum
  verification, so the downloader is our own (`ModelDownloader`). Avoiding the macros also
  avoids Xcode's "trust macro" prompt and the swift-syntax build.
- An HTTP server framework (Hummingbird, FlyingFox): the local server is localhost-only
  with a tiny surface (2 endpoints). A ~300-line parser on top of `Network.framework`
  keeps the dependency tree small and gives full control over `Host`/`Origin` checks.
  The parser and router are pure Swift and unit tested.

## 3. Architecture

```
LocalAgent (SwiftUI app, macOS)          localagent-eval (CLI, macOS)
  ├─ AppModel / ChatUI / ApprovalUI / Settings
  ├─ LocalServerController (Network.framework glue)
  │
  ├─ LocalAgentStore  (GRDB: conversations, messages, tool calls, settings, allow rules)
  ├─ LocalAgentMLX    (MLXEngine: InferenceEngine)
  ├─ LocalAgentMCP    (MCP stdio client -> AgentTool)
  └─ LocalAgentCore   (no Apple-only deps; builds on Linux)
       ├─ Inference/     InferenceEngine protocol, MockEngine, ToolCallParsers (per family)
       ├─ Agent/         AgentLoop (model -> tool calls -> permission -> execute -> repeat)
       ├─ Tools/         AgentTool protocol, ToolRegistry, built-in tools
       ├─ Permissions/   PermissionEngine (single choke point), PathPolicy, ShellAnalyzer, AuditLog
       ├─ Models/        ModelCatalog (bundled JSON), HardwareInfo, ModelDownloader, SHA-256
       ├─ Web/           HTMLToMarkdown, SearchProvider (DuckDuckGo, Brave, SearXNG)
       └─ Server/        HTTP parser, OpenAI-compatible handler (SSE + tools)
```

Rules that shape the code:
- `AgentTool.plan(...)` has no side effects and returns the exact actions (canonical paths,
  full command, URL, diff). `PermissionEngine.evaluate(...)` decides on the plan.
  `AgentTool.execute(plan:)` only runs a plan that the `ToolExecutor` received from
  the engine as allowed. The `ToolExecutor` is the only code path that calls `execute`.
- Tool output from files, web and MCP is wrapped as untrusted before it reaches the model.
- Concurrency: `MLXEngine` is an actor and serializes generations. Cancellation of the
  consuming task cancels MLX generation (MLX cancels its task in `onTermination`).

## 4. Model recommendations (December 2026)

Budget rule from the spec: weights + KV cache + ~1 GB overhead ≤ 60% of unified memory.
Weight sizes are estimates (4-bit MLX ≈ 0.56 bytes/parameter, 8-bit ≈ 1.06).
The app checks each repo on Hugging Face at first run and falls back to the next entry
if one is missing.

| Tier (60% budget) | Default | Est. weights | Alternatives | Evidence |
|---|---|---|---|---|
| 16 GB (9.6 GB) | `mlx-community/gemma-4-12B-it-4bit` | ~7 GB | `mlx-community/gemma-4-e4b-it-4bit` (~3 GB, weaker: τ² 42.2%) | Gemma 4 model card: τ²-bench average 69.0% (12B), Apache-2.0, native function calling. Repo referenced in `mlx-swift-lm` sources. |
| 32 GB (19.2 GB) | `mlx-community/gemma-4-26b-a4b-it-4bit` | ~15 GB | `mlx-community/Qwen3.8-27B-4bit` (dense, slower, newer); `lmstudio-community/Qwen3.6-35B-A3B-MLX-4bit` (~20 GB, slightly over budget) | Gemma 4 card: τ² average 68.2% for 26B-A4B, ~4B active parameters, so it is fast. Repo referenced in `mlx-swift-lm`. |
| 64 GB (38.4 GB) | `lmstudio-community/Qwen3.6-35B-A3B-MLX-4bit` | ~20 GB | `mlx-community/Qwen3.8-27B-8bit` (~29 GB dense); `mlx-community/gemma-4-31b-it-8bit` (~33 GB) | Qwen3.6-35B-A3B card: Terminal-Bench 2.0 51.5, TAU3-Bench 67.2, MCPMark 37.0 (vs Gemma-4-31B 42.9 / 67.5 / 18.1 in the same table). 3B active, hybrid attention with a small KV cache, so 128k context fits. |
| 128 GB (76.8 GB) | `mlx-community/Qwen3.5-122B-A10B-4bit` **UNVERIFIED repo** | ~69 GB | `mlx-community/gemma-4-31b-it-8bit`; `mlx-community/gpt-oss-120b-MXFP4-Q8` **UNVERIFIED** | Qwen3.5 release (Feb 2026); 10B active. Architecture `qwen3_5_moe` is supported by `mlx-swift-lm`. Tool-use scores not collected in this session. |

Watch list (not defaults):
- **Inkling 2 Mini** (Thinking Machines, 2026-11-20, ~26B, Apache-2.0). Developer-reported
  agentic results are strong, and `mlx-swift-lm` already has its tool format, but only
  third-party MLX quants exist. Add to the catalog once an `mlx-community` build exists.
- **Qwen3.8-27B** (2026-08-14): newest Qwen dense model, Artificial Analysis index on par
  with Inkling 2 Mini. Dense 27B decodes ~3-4x slower than the MoE models above on the
  same Mac, which hurts multi-step agent loops. Kept as an alternative.
- The Qwen3.8 license file was not readable from this environment. Verify it before
  making Qwen3.8 a default.

Sources: Gemma 4 model card (ai.google.dev/gemma/docs/core/model_card_4), Qwen3.6-35B-A3B
model card (huggingface.co/Qwen/Qwen3.6-35B-A3B), QwenLM/Qwen3.8 README (GitHub),
`mlx-swift-lm` 3.33.0 sources (`LLMModelFactory.swift`, `ToolCallFormat.swift`).

## 5. Answers to the spec's M0 questions

**Q1. MLX Swift package and version; is the API stable?**
`mlx-swift-lm` 3.33.0 (with `mlx-swift` 0.33.x). The project ships a new minor version
every 1-3 weeks and 3.0 broke the 2.x API (tokenizer/downloader decoupling). The core calls
we use (`LLMModelFactory.loadContainer(from:using:)`, `ModelContainer.prepare/generate`,
`Generation` events, `Chat.Message`) are documented and look settled, but the package
should be pinned exactly and upgraded deliberately. All MLX use is isolated in
`LocalAgentMLX/MLXEngine.swift` (~300 lines), so an upgrade touches one file.

**Q2. Models per tier and tool-calling evidence.** See section 4. The evidence is
vendor-reported (τ²/TAU3, MCPMark, Terminal-Bench). There is no independent BFCL v4 number
for these exact checkpoints. The M4 evaluation harness is the real test.

**Q3. Search without a paid key.**
- Default: **DuckDuckGo HTML endpoint** (`html.duckduckgo.com`), no key. Risks: DuckDuckGo's
  terms prohibit disrupting the service, and its Duck.ai terms explicitly prohibit automated
  querying. Low-volume, user-initiated searches are a grey area, not clearly permitted. It also
  serves bot challenges without warning. Treated as best-effort, with a clear error message.
- **Brave Search API**: the free tier was removed in Feb 2026. Now a card is required, with
  $5/month credit (~1,000 queries), and AI use is allowed on the Search plan.
- **SearXNG**: any instance URL the user controls (`format=json`). Zero cost, but needs a
  self-hosted instance, because public instances usually disable JSON.
- The provider sits behind `SearchProvider` and can be switched in Settings. Recommendation
  for real use: Brave.

**Q4. GRDB or SwiftData?** **GRDB.** Plain SQL schema with explicit migrations, works
from Swift packages without Xcode model tooling, value-type records that are `Sendable`
(fits Swift 6 actors), and testable with in-memory databases. SwiftData is macOS-only in
practice, couples models to `@Model` classes on the main actor, and has had migration
issues. The audit log is a separate append-only JSONL file (`O_APPEND`), which makes
"open and export" trivial.

**Q5. Realistic minimum Mac.** For a good *agent* experience: **Apple Silicon with 32 GB**
(M2 Pro/M3 Pro/M4 Pro or better), which runs a ~26B MoE at good speed. 16 GB machines
can chat and do simple tool calls with a 12B model, but multi-step reliability drops
noticeably. 24 GB machines get the 16 GB model with a longer context. Memory bandwidth
matters as much as size: base M-series chips decode ~2x slower than Pro/Max.

**Q6. Top risks the owner may not have considered.**
1. **Prompt processing (prefill) dominates agent loops.** Each agent step re-sends the whole
   conversation including tool output. At 10-30k tokens of context, prefill on an M4 Pro
   costs ~10-30 s per step unless the KV cache is reused across steps. The M1-M3 engine is
   stateless (re-prefills); cache reuse (`ChatSession`-style prefix reuse) is the most
   important performance follow-up. Measure it in M4.
2. **Heuristic shell analysis is bypassable.** The danger list catches obvious and many
   obfuscated forms, but a determined injection can hide intent (e.g. writing a script
   file, then running it). Real containment needs an OS sandbox for `run_shell`
   (`sandbox-exec` profile or Apple's Containerization framework). This prototype runs
   unsandboxed, as the spec allows.
3. **Dependency and model churn.** `mlx-swift-lm` breaks APIs across majors and ships
   weekly; recommended models change quarterly; Hugging Face repo names are not stable.
   Mitigations: exact pins, single adapter file, catalog JSON with runtime availability checks.
4. (Also) Memory pressure: a model at 60% of RAM plus Xcode/browser can push the Mac into
   swap, and then tokens/s collapses. The app shows memory use and can unload.

## 6. Milestones (as executed)

- M0: this document.
- M1: package, core types, model catalog + downloader, MLX engine, chat UI with streaming/stop.
- M2: tools, permission engine (tests first), agent loop, approval UI, audit log.
- M3: web search, GRDB persistence, OpenAI-compatible local server.
- M4: MCP stdio client, evaluation harness (`localagent-eval`) with 10 tasks.

Each milestone is committed separately. Status per milestone is in `docs/STATUS.md`.

## 7. Decisions taken without the owner (please review)

1. Default permission mode for new conversations: **Workspace**.
2. Any network request to a host not yet approved in the conversation prompts **in every
   mode** (spec 7: "sending data to a host the user has not approved"). The configured
   search provider's host counts as approved. "Allow always" on a host creates a global rule.
3. Reads outside the workspace prompt in Ask and Workspace modes. Reads of sensitive paths
   (`~/.ssh`, keychains, browser profiles, credential files) prompt in every mode.
4. Writes into the app's own data directory (settings, allow rules, audit log) are
   **denied**, not prompted, so tool output can never change permissions.
5. App and glue targets compile in Swift 5 language mode; the core and store targets
   compile in Swift 6 mode. Reason: the first compile happens blind on the owner's Mac,
   and strict-concurrency errors in UI glue would block testing. Tighten later.
6. Thinking/reasoning is on by default (better tool use), shown collapsed in the UI, and
   can be turned off in Settings.
