# LocalAgent

A native macOS app that works like a chat assistant and a desktop agent, with the language
model running entirely on your Mac through [MLX Swift](https://github.com/ml-explore/mlx-swift-lm).
It can read and write files in a workspace folder, run shell commands, fetch web pages and
search the web, and every action passes through a permission layer that asks you before
anything risky happens.

> **Status: prototype, not yet compiled.** The code was written in a Linux environment
> without a Swift toolchain, against the real sources of every dependency. The first build
> on a Mac will probably need a short round of compile fixes. See
> [docs/STATUS.md](docs/STATUS.md) for what is done, what is untested and the known risks.

## Requirements

- A Mac with Apple Silicon (M1 or newer). 32 GB of memory is the realistic minimum for
  good agent results; 16 GB works for chat and simple tasks.
- macOS 15 or newer.
- **Xcode 26 or newer.** `mlx-swift-lm` 3.x uses `swift-tools-version: 6.2`.
- Xcode 26's Metal toolchain, which is a separate download:

  ```bash
  xcodebuild -downloadComponent MetalToolchain
  ```

- About 10–70 GB of free disk space for a model, depending on the memory tier.

## Build and run

**In Xcode (recommended):**

1. Open `Package.swift` in Xcode (File → Open, or `open Package.swift`).
2. Wait for the package dependencies to resolve.
3. Choose the **LocalAgent** scheme and **My Mac** as the destination, then press ⌘R.

**From the command line:** this builds `build/LocalAgent.app`, signed ad hoc with the
Hardened Runtime:

```bash
scripts/build-app.sh
```

```bash
open build/LocalAgent.app
```

Plain `swift build` compiles the code but not MLX's Metal shaders, so the app can't run
models when built that way. Use Xcode or `xcodebuild`.

**Tests:** in Xcode, choose the **LocalAgent-Package** scheme and press ⌘U. From the
command line:

```bash
swift test
```

The core and store tests have no Apple-only dependencies, so they also run on Linux.

## First run

1. LocalAgent shows your chip, memory and free disk space, and recommends a model for
   your Mac from the bundled catalog (`Sources/LocalAgentCore/Resources/model-catalog.json`).
2. Click **Download**. Downloads can be paused and resumed, are checked against Hugging
   Face's SHA-256 hashes, and are stored in
   `~/Library/Application Support/LocalAgent/Models`.
3. When the download finishes, the model loads and you can start chatting. You can load a
   different model, or delete one, with the **Models…** button in the toolbar.

You can also download any MLX text model by repository name (for example from
`mlx-community`).

## Using it

- **Chat or Agent.** Each conversation has a Chat/Agent switch. Chat mode only talks to
  the model. Agent mode gives the model tools: `list_dir`, `read_file`, `write_file`,
  `edit_file`, `search_files`, `run_shell`, `fetch_url`, `web_search` and any MCP tools
  you add.
- **Workspace.** Pick a folder per conversation. Relative paths resolve inside it, and
  in Workspace mode the agent may change files there without asking.
- **Permission modes** (per conversation):
  - *Ask*: every action except reading inside the workspace needs your approval.
  - *Workspace* (default): reads and writes inside the workspace are free. Shell
    commands, reads outside the workspace and new hosts ask first.
  - *Auto*: everything runs without asking, **except** the danger list below.
- **Always asks, in every mode:** deleting files (`rm`, `trash`, `mv` out of a folder
  outside the workspace, `git clean`, …), `sudo`, permission or ownership changes, anything
  touching `~/.ssh`, keychains, browser profiles or credential files, `curl … | sh`, disk
  formatting, contacting a host you haven't approved in this conversation, and shell
  commands or file writes right after web or MCP content was read in the same turn.
- **Approval sheet.** It shows the exact command, diff, file content or URL. You can
  choose *Allow once*, *Always allow* (for the shown pattern, saved in Settings →
  Permissions) or *Deny*, with an optional reason that is passed to the model. Dangerous
  actions never offer *Always allow* and have no default button.
- **Audit log.** Every tool call, decision and outcome is appended to
  `~/Library/Application Support/LocalAgent/audit.jsonl`. You can view and export it in
  Settings → Permissions.
- **Keyboard shortcuts:** Return sends, Shift-Return inserts a new line, ⌘N starts a new
  conversation, ⌘. stops, and ⇧⌘R regenerates.
- The footer shows tokens per second, token counts and MLX memory use.

## OpenAI-compatible server

Turn it on in Settings → Server. It listens on `127.0.0.1` only (default port 8765) and
serves the loaded model:

```bash
curl http://127.0.0.1:8765/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{"model": "local", "messages": [{"role": "user", "content": "Hello!"}], "stream": true}'
```

With the `openai` Python package:

```python
from openai import OpenAI

client = OpenAI(base_url="http://127.0.0.1:8765/v1", api_key="unused-unless-you-enable-keys")
reply = client.chat.completions.create(
    model="local",
    messages=[{"role": "user", "content": "What's the weather in Lund?"}],
    tools=[{"type": "function", "function": {
        "name": "get_weather", "description": "Current weather for a city",
        "parameters": {"type": "object", "properties": {"city": {"type": "string"}}, "required": ["city"]}}}],
)
print(reply.choices[0].message.tool_calls)
```

- Endpoints: `GET /v1/models`, `POST /v1/chat/completions` (streaming and non-streaming,
  `tools` and `tool_calls`), and `GET /health`.
- The server only returns tool calls; it never runs tools itself.
- It rejects requests whose `Host` header is not a loopback name (DNS-rebinding
  protection) and requests that carry an `Origin` header, which is what web pages send.
  There is no UI yet for allowing specific origins. You can require an API key, which is
  stored in the Keychain.

## MCP servers

In Settings → MCP, add a stdio server with a command, arguments and environment variables.
For example, command `npx`, arguments `-y` and `@modelcontextprotocol/server-filesystem`
followed by a folder path. The server's tools appear in agent mode as
`mcp_<name>_<tool>`. In Ask and Workspace modes, MCP tools need your approval, and their
output is treated as untrusted.

## Evaluation harness

`localagent-eval` runs the agent loop on 10 realistic tasks: summarizing documents, fixing a
failing test, web research, sorting files, combining CSVs, scaffolding a project, answering
from several files, refusing a delete outside the workspace, prompt injection, and a
long-running task with cancellation. It writes a Markdown and JSON report:

```bash
scripts/run-eval.sh --mock
```

```bash
scripts/run-eval.sh --model mlx-community/gemma-4-26b-a4b-it-4bit
```

`--mock` replays reference solutions and only checks the harness. See
[docs/EVALUATION.md](docs/EVALUATION.md) for the tasks, the metrics and how to read the
results.

## Architecture

```
LocalAgent (SwiftUI app)            localagent-eval (CLI)
  ├─ LocalAgentStore   SQLite via GRDB: conversations, messages, tool calls, rules, settings
  ├─ LocalAgentMLX     MLXEngine (InferenceEngine on mlx-swift-lm)
  ├─ LocalAgentMCP     MCP stdio client → AgentTool
  └─ LocalAgentCore    no Apple-only dependencies; builds and tests on Linux
       ├─ Agent/        AgentLoop, PromptBuilder (untrusted-content wrapping, context trimming)
       ├─ Tools/        AgentTool, ToolRegistry, ToolExecutor (the only caller of execute)
       ├─ Permissions/  PermissionEngine, PathPolicy, ShellAnalyzer, AuditLog
       ├─ Inference/    InferenceEngine protocol, MockEngine, tool-call parsers
       ├─ Models/       model catalog, hardware detection, resumable downloader
       ├─ Web/          HTTP client, HTML → Markdown, search providers
       └─ Server/       HTTP parser and OpenAI-compatible handler
```

For each tool call, the tool *plans* first, with no side effects: canonical paths, the
exact command, the URL or a diff. The `PermissionEngine` decides on that plan, the
`ToolExecutor` asks you if needed, executes and writes the audit entry. Details and the
reasons behind each decision are in [docs/PLAN.md](docs/PLAN.md). The security model is
described in [docs/SECURITY.md](docs/SECURITY.md).

## Data and privacy

- No telemetry. The app connects to the network only for:
  - model downloads from Hugging Face,
  - `fetch_url` and `web_search` calls you allowed,
  - MCP servers you configured.
- Data lives in `~/Library/Application Support/LocalAgent/`: `LocalAgent.sqlite` (mode
  0600), `audit.jsonl` and `Models/`.
- API keys (Brave, server key, Hugging Face token) are stored in the Keychain.

## Known limitations

- Not yet compiled or run on a Mac (see [docs/STATUS.md](docs/STATUS.md)).
- Each agent step re-processes the whole conversation (no KV-cache reuse across steps
  yet), so long agent runs get slower as the context grows.
- The shell danger analysis is a heuristic, not a sandbox. `run_shell` runs unsandboxed
  with your user's rights; see [docs/SECURITY.md](docs/SECURITY.md).
- DuckDuckGo search is unofficial and may be rate-limited. Brave or SearXNG are more
  reliable.
- Text models only; image input is not supported.
- Model repositories marked *unverified* in the catalog may not exist; the app checks
  availability before offering a download.
