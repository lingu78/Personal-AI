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
Weight sizes are the summed `.safetensors` files of each repository, checked on Hugging Face
on 2026-12-07 (several earlier estimates were off: Gemma 4 E4B is 5.2 GB, not 3 GB). The app
checks each repo at run time and falls back to the next entry if one is missing.

| Tier (60% budget) | Default | Weights | Alternatives | Evidence |
|---|---|---|---|---|
| 16 GB (9.6 GB) | `mlx-community/gemma-4-12B-it-4bit` | 6.8 GB | Qwen3.5 9B (6.0), Nemotron 3.5 Bolt E4B (4.2), Gemma 4 E4B (5.2), Qwen3.5 4B (3.0); gpt-oss 20B (12.1) on 24 GB Macs | Gemma 4 model card: τ²-bench average 69.0% (12B), Apache-2.0, native function calling. Used in the app in Swedish since 2026-12-04. |
| 32 GB (19.2 GB) | `mlx-community/gemma-4-26b-a4b-it-4bit` | 15.4 GB | Qwen3.8 27B (16.1, dense, slower); Nemotron 3.5 Lightning 30B-A3B (17.8); LFM2.5 24B-A2B (16.7); Qwen3.6 35B-A3B (20.4, needs 36 GB+) | Gemma 4 card: τ² average 68.2% for 26B-A4B, ~4B active parameters, so it is fast. |
| 64 GB (38.4 GB) | `lmstudio-community/Qwen3.6-35B-A3B-MLX-4bit` | 20.4 GB | Qwen4 35B-A3B (31.3, once the engine supports it); Qwen3.8 27B 8-bit (29.5); Gemma 4 31B 8-bit (33.8) | Qwen3.6-35B-A3B card: Terminal-Bench 2.0 51.5, TAU3-Bench 67.2, MCPMark 37.0. 3B active, hybrid attention with a small KV cache. |
| 128 GB (76.8 GB) | `mlx-community/Qwen3.5-122B-A10B-4bit` | 69.6 GB | Qwen4 35B-A3B; Gemma 4 31B 8-bit; Qwen3.6 35B-A3B | Qwen3.5 release (Feb 2026); 10B active; repo checked. |

Below 16 GB the smallest model that fits is used: Qwen3.5 4B on an 8 GB Mac.

**Added on 2026-12-07** (all repositories, sizes, `model_type`, tool-call format and licenses
checked on Hugging Face):
- **Nemotron 3.5 Bolt E4B** (NVIDIA, OpenMDW-1.1): Gemma 4 E4B post-trained for multi-turn
  tool use; Swedish is on the card. Passed tasks 1, 4, 7 and 9 of the evaluation on an
  M4 Pro (see STATUS).
- **Nemotron 3.5 Lightning 30B-A3B** (NVIDIA, OpenMDW-1.1): Mamba-2/attention hybrid with only
  6 attention layers, so the KV cache is tiny. Card languages don't include Swedish.
- **Qwen3.5 4B and 9B** (Apache-2.0): small hybrid-attention models with the Qwen XML tool format.
- **LFM2.5 24B-A2B** (Liquid AI, LFM Open License 1.0): 2B active, always reasons first.
  Card languages don't include Swedish.
- **Qwen4 35B-A3B** (Apache-2.0, released 2026-12-04): listed but not downloadable.
  Its `model_type` `qwen4_moe` is not in `mlx-swift-lm` 3.33.0; support is in review upstream
  (ml-explore/mlx-swift-lm#870, about 8,000 lines, not merged on 2026-12-07). The 4-bit
  text-only build is 31 GB, so it needs a 64 GB Mac; the 3-bit build (24 GB) a 48 GB Mac.
  When `mlx-swift-lm` is upgraded to a release with `qwen4_moe`, it becomes available
  without a catalog change, because the app asks the engine which architectures it knows.

**Architecture check.** Each entry carries its `model_type`. `MLXEngine.supports(architecture:)`
asks `LLMTypeRegistry`; the library greys out unknown ones, the recommendation skips them,
and `ModelDownloader` reads `config.json` (a few kB) before any download and refuses an
unknown architecture. This also protects the "Other model" field, where a user could
otherwise download 20 GB that can't load.

Watch list (not in the catalog):
- **Inkling 2 Mini** (Thinking Machines, Apache-2.0, 17 GB at 4-bit). `mlx-community` and
  `lmstudio-community` builds exist now, but its `model_type` `inkling2_loop` is not in
  `mlx-swift-lm` 3.33.0.
- **Muse Glimmer 30B** (`muse_glimmer`), **GLM-5.3 Flash** (`glm5_next`, 204 GB) and
  **Qwen3.8 Flash-Next** (`qwen4_exp`, 112 GB; merged on `mlx-swift-lm` main after 3.33.0)
  need a newer engine, and the last two are far too large for a Mac anyway.
- **Granite 4.2** (IBM, Apache-2.0) works with the engine but has a large KV cache (5.4 GB per
  32k tokens for the 8B) and doesn't list Swedish. **Phi-4 mini** has no tool-call format
  that `mlx-swift-lm` recognizes, so tool calls would arrive as plain text.

Sources: the model cards on huggingface.co for each repository and its original model
(`google/gemma-4-*`, `Qwen/*`, `nvidia/NVIDIA-Nemotron-3.5-*`, `LiquidAI/LFM2.5-24B-A2B`,
`openai/gpt-oss-20b`), the Hugging Face API (file sizes, `config.json`, `tokenizer_config.json`),
`mlx-swift-lm` 3.33.0 sources (`LLMModelFactory.swift`, `ToolCallFormatInference.swift`) and
its pull requests #818 and #870.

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
