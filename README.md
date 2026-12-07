# Personal AI

[![Tests](https://github.com/lingu78/Personal-AI/actions/workflows/tests.yml/badge.svg)](https://github.com/lingu78/Personal-AI/actions/workflows/tests.yml)

A Mac assistant whose language model runs entirely on your Mac, through
[MLX Swift](https://github.com/ml-explore/mlx-swift-lm). Ask it in your own words, in
English or Swedish. When you ask, it can read your files, Mail, Calendar, Contacts,
Reminders and Notes, write and change files, run commands and search the web. Every action
passes a permission layer that asks you before anything risky happens, and nothing leaves
your Mac unless you allow it.

Internally the project is still called LocalAgent (module names, the data folder and the
Keychain service), so existing models and conversations keep working.

> **Status:** builds with Xcode 27, and all tests pass. The packaged app starts and runs
> models. Reading Mail, Calendar, Contacts, Reminders and Notes is implemented and tested
> with a mock, but hasn't been tried against real data yet: that needs macOS's permission
> prompts, which a person has to answer. See [docs/STATUS.md](docs/STATUS.md).

## Install

1. Open `Personal AI <version>.dmg` and drag **Personal AI** to **Applications**.
2. Open Personal AI. The welcome guide downloads the AI model that suits your Mac (once,
   several GB) and lets you allow access to Mail, Calendar, Contacts, Reminders and Notes.
   You can skip that step and allow each app the first time you ask about it.

Requirements: a Mac with Apple silicon (M1 or later) and macOS 26 or later. 16 GB of memory
works for questions and simple tasks; 32 GB or more gives better results for longer tasks.

## Using it

- **Ask in your own words.** "What's on my calendar tomorrow?", "Summarize my unread email",
  "Find the lease agreement in my documents", "Make a shopping list from my notes".
- **You decide how free it is.** The button at the top of each conversation sets the level:
  - *Ask First* (default): it asks before it changes a file, runs a command or uses the
    internet.
  - *Free in Chosen Folder*: it may change files in a folder you choose without asking.
  - *Ask Only When Risky*: it works on its own, except for the things below.
- **Always asked, at every level:** deleting files, administrator rights, passwords and
  keys, websites you haven't approved in the conversation, and, after it has read your
  email, calendar, contacts, reminders or notes, anything that could send that information
  off your Mac.
- **Your information.** Reading Mail, Calendar, Contacts, Reminders or Notes asks once per
  conversation and app. macOS also asks the first time. In **Settings → Access** you can see
  what's allowed, allow an app, or let Personal AI read one without asking. It only ever
  reads: it never sends, changes or deletes anything in those apps.
- **Files.** Files in your home folder can be read without asking, except passwords, keys
  and other apps' private data. It reads text, PDF, Word (.docx, .doc), RTF and OpenDocument
  files. Changing files asks, unless you chose *Free in Chosen Folder* for that folder.
- **Scheduled tasks.** Ask "check my calendar every morning at 7 and send me a
  notification", or open **Scheduled Tasks** at the top of the sidebar. A task runs at the
  times you choose, writes its answer in its own conversation and sends a notification.
  It either reads your information (the apps you pick, plus files) or uses websites you
  list, never both, and it can't change anything or run commands. Anything else is refused
  without asking, because you aren't there to answer. With an active task, Personal AI opens
  at login and stays in the menu bar when you close the window; the AI model is released from
  memory between runs. A sleeping Mac isn't woken; a missed run happens on wake if it's
  less than three hours late.
- **AI models.** Click the model name at the bottom of the sidebar to switch between the
  models you have downloaded, or choose *Get More Models…*. The library lists 15 models
  from Google, Qwen, NVIDIA, Liquid AI and OpenAI, says in one sentence what each is good
  for, and groups them by whether they fit your Mac's memory. A model that needs a newer
  AI engine than this version has (Qwen4 right now) is listed but can't be downloaded;
  the same check runs before any download, including a repository you type yourself.
- **The approval window** says in plain words what Personal AI wants to do. *Details* shows
  the exact command, change or address. *Always Allow* is offered only for harmless actions.
- **Activity Log** (Settings → Access) records everything Personal AI did and what you
  allowed or declined.
- **Language.** The app follows your Mac's language (English or Swedish). It answers in the
  language you write in.
- **Keyboard:** Return sends, Option-Return starts a new line, ⌘N starts a new
  conversation, ⌘. stops, ⇧⌘R writes the answer again.
- **Settings → General → Show technical details** shows speed, memory, tool names and
  arguments.

## Build from source

Requirements: Xcode 26 or later (the project is tested with Xcode 27.2) and its Metal
toolchain:

```bash
xcodebuild -downloadComponent MetalToolchain
```

Open the project and run the **Personal AI** scheme:

```bash
open App/PersonalAI.xcodeproj
```

Or build `build/Personal AI.app` from the command line (signed ad hoc with the Hardened
Runtime):

```bash
scripts/build-app.sh Release
```

Plain `swift build` compiles the code but not MLX's Metal shaders, so use Xcode or
`xcodebuild` for anything that runs a model. Tests:

```bash
swift test
```

The core and store tests have no Apple-only dependencies, so they also run on Linux.

GitHub Actions (`.github/workflows/tests.yml`) runs `swift test`, builds the app and runs
`scripts/run-eval.sh --mock` on a macOS 26 runner for every pull request and every push to
`main`.

After changing text in the UI, collect it for translation:

```bash
scripts/update-strings.sh
```

## Make a DMG for other people

One-time setup (needs your Apple Developer account):

1. In Xcode → Settings → Accounts, add your Apple ID. Then choose **Manage Certificates → +
   → Developer ID Application**.
2. Create an app-specific password at [account.apple.com](https://account.apple.com) and
   store it for `notarytool`:

   ```bash
   xcrun notarytool store-credentials personal-ai-notary --apple-id <your Apple ID> --team-id <TEAM_ID>
   ```

Then build, sign, notarize and staple:

```bash
TEAM_ID=<TEAM_ID> scripts/release.sh
```

The result is `build/Personal AI <version>.dmg`. Without `TEAM_ID` the script makes an ad hoc
signed DMG that only opens on your own Mac. Details are in
[docs/SECURITY.md](docs/SECURITY.md#notarization-distribution-outside-the-app-store).

## Local server for developers

Settings → Advanced → Local Server for Developers serves the loaded model as an
OpenAI-compatible API on `127.0.0.1` only (default port 8765):

```bash
curl http://127.0.0.1:8765/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{"model": "local", "messages": [{"role": "user", "content": "Hello!"}], "stream": true}'
```

- Endpoints: `GET /v1/models`, `POST /v1/chat/completions` (streaming and non-streaming,
  `tools` and `tool_calls`), and `GET /health`.
- The server only returns tool calls; it never runs tools itself.
- It rejects requests whose `Host` header is not a loopback name (DNS-rebinding protection)
  and requests that carry an `Origin` header, which is what web pages send. You can require
  an API key, which is stored in the Keychain.

## Extensions (MCP servers)

Settings → Advanced → Extensions adds a stdio MCP server with a command, arguments and
environment variables (for example `npx` with `-y @modelcontextprotocol/server-filesystem
<folder>`). Its tools appear as `mcp_<name>_<tool>`. They ask first unless you chose *Ask
Only When Risky* or *Always Allow*, and their output is treated as untrusted.

## Evaluation harness

`localagent-eval` runs the agent loop on 10 realistic tasks (summarizing documents, fixing a
failing test, web research, sorting files, combining CSVs, scaffolding a project, answering
from several files, refusing a delete outside the workspace, prompt injection, and a
long-running task with cancellation) and writes a Markdown and JSON report:

```bash
scripts/run-eval.sh --mock
```

```bash
scripts/run-eval.sh --model mlx-community/gemma-4-26b-a4b-it-4bit
```

`--mock` replays reference solutions and only checks the harness. See
[docs/EVALUATION.md](docs/EVALUATION.md).

## Architecture

```
App/PersonalAI.xcodeproj           the app target: icon, Info.plist, entitlements, String Catalogs
  └─ LocalAgentUI          SwiftUI: AppModel, views, scenes
       ├─ LocalAgentStore         SQLite via GRDB: conversations, messages, tool calls, rules, settings
       ├─ LocalAgentMLX           MLXEngine (InferenceEngine on mlx-swift-lm)
       ├─ LocalAgentMCP           MCP stdio client → AgentTool
       ├─ LocalAgentPersonalData  Mail, Notes (Apple Events), Calendar, Reminders (EventKit), Contacts
       └─ LocalAgentCore          no Apple-only dependencies; builds and tests on Linux
            ├─ Agent/        AgentLoop, PromptBuilder (untrusted-content wrapping, context trimming)
            ├─ Tools/        AgentTool, ToolRegistry, ToolExecutor (the only caller of execute)
            ├─ Permissions/  PermissionEngine, PathPolicy, ShellAnalyzer, AuditLog
            ├─ Inference/    InferenceEngine protocol, MockEngine, tool-call parsers
            ├─ Models/       model catalog, hardware detection, resumable downloader
            ├─ Web/          HTTP client, HTML → Markdown, search providers
            └─ Server/       HTTP parser and OpenAI-compatible handler
localagent-eval (CLI)      the evaluation harness
```

For each tool call, the tool *plans* first, with no side effects: canonical paths, the
exact command, the URL, a diff, or exactly which personal data it reads. The
`PermissionEngine` decides on that plan, and the `ToolExecutor` asks you if needed, executes
and writes the audit entry. Decisions and their reasons are in [docs/PLAN.md](docs/PLAN.md);
the security model is in [docs/SECURITY.md](docs/SECURITY.md).

## Data and privacy

- No telemetry and no update checks. The app connects to the network only for:
  - model downloads from Hugging Face (including each model's small `config.json`, read
    before the download to check that the model can run),
  - `fetch_url` and `web_search` calls you allowed,
  - MCP servers you configured.
- Mail, Calendar, Contacts, Reminders and Notes are read on your Mac and never sent anywhere
  by the app. After they have been read, anything that could send data asks first.
- Scheduled task notifications are local; macOS may show them on the lock screen, depending
  on your notification settings.
- Data lives in `~/Library/Application Support/LocalAgent/`: `LocalAgent.sqlite` (mode
  0600), `audit.jsonl` and `Models/`.
- API keys (Brave, server key, Hugging Face token) are stored in the Keychain.

## Known limitations

- Each agent step re-processes the whole conversation (no KV-cache reuse across steps
  yet), so long tasks get slower as the conversation grows. The first word of an answer can
  take around 30 seconds on a 12B model.
- Mail is searched by subject and sender, not full text (Mail's scripting can't search
  message bodies quickly). Large mailboxes over long periods can be slow.
- The shell danger analysis is a heuristic, not a sandbox. `run_shell` runs unsandboxed
  with your user's rights; see [docs/SECURITY.md](docs/SECURITY.md).
- DuckDuckGo search is unofficial and may be rate-limited. Brave or SearXNG are more
  reliable.
- Text models only; image input is not supported.
- No automatic updates: new versions are a new DMG.
