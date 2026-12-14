# CogniTerm

[中文](README.md) · **English**

**A macOS terminal where the AI agent and your shell share one execution plane.**

A native macOS terminal that sews the AI agent and the terminal into a single window.
Whatever the agent wants to run ends up in the PTY **you can see and take over**.

> The app interface is currently Chinese only; menu and button names in this document
> are English translations of the in-app labels.

```
macOS 14+ · Xcode 16+ · Swift / SwiftUI · SwiftTerm · ACP · MCP · no Electron · MIT
```

![CogniTerm: sessions and context on the left, the conversation stream on the right (Markdown with actionable code blocks), and the PTY shared by the agent and you at the bottom](docs/images/conversation.png)

---

## Why it exists

Most AI coding tools today have **two execution planes that know nothing about each other**:

- the agent runs commands in the background, and you cannot see what it ran;
- when you hit an error in your terminal, showing it to the AI means copy → switch focus → paste.

These are not layout problems, they are architecture problems. CogniTerm connects them:

| Situation | Other tools | CogniTerm |
|---|---|---|
| the agent wants to run `rm -rf build/` | runs silently in the background, logs afterwards | approval card → after approval the command is **injected into your terminal**; command and output happen in front of you |
| you want to ask the AI about a compile error | select → copy → switch window → paste | select in the terminal → `⌘I` → it enters the composer as a quote block |
| you want to reach a remote machine | open a separate SSH client | open it as a session tab; the agent's commands go to the **active session** (local or remote) |

---

## Core features

| Feature | Description |
|---|---|
| **Agent commands run in your terminal** | the embedded MCP server exposes `run_in_terminal`; after approval, the agent's tool call is written into the active PTY and the output is fed back to the model |
| **Four permission layers** | dsh config mode → app-side `PolicyEngine` (8 risk categories + lexical splitting + saved rules) → approval card → seatbelt sandbox |
| **Native terminal** | SwiftUI + [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm); mouse selection, scrollback and `⌘C/⌘V/⌘A` all behave the way the system does |
| **Multiple sessions** | local shell plus any number of SSH remote sessions, each with its own PTY and canvas; switching does not rebuild the view |
| **Switch models live** | ACP `session/set_config_option`, no session restart required; failures are never optimistically applied |
| **Session replay** | reads dsh's session logs (JSONL) directly and restores tool calls and approvals step by step |
| **Terminal → conversation** | `⌘I` sends the selection, `⌘⇧I` sends the last N lines on screen (as a `>` quote block you can delete as a whole) |
| **Completion sprite** | a hint in the toolbar corner follows the line you are typing (history / current directory / commands just discussed / built-in common commands); inline grey text accepts with `Tab`; clicking a suggestion only types it, never presses Enter; keys that would rewrite the line are downgraded to "most common" instead of guessed |

---

## A few screens

### When the agent wants to run a command, it lays it out first

![Approval card: the agent asks to run a command in the terminal; the card states the target terminal ("local"), the working directory, and what will happen if you allow it](docs/images/approval-card.png)

The approval card puts three things on the card face at once: **what will run**, **which terminal it runs in** (local / `user@host`), and **which directory it runs in**. With multiple sessions, the same agent's command may go to a remote machine — this card is the only visible surface for "where did the command actually go".

There are three buttons, not two: **Cancel** (stops the whole turn), **Reject** (rejects just this one, the agent tries something else), **Allow** (injects into the active PTY and feeds the output back to the model).

### Commands in a reply are one click away

![Assistant reply: rendered Markdown, with Copy / Insert / Run actions in the top-right corner of each code block](docs/images/markdown-blocks.png)

Code blocks carry three actions with deliberately different meanings:

| Action | Behaviour |
|---|---|
| **Copy** | does not touch the terminal, only fills the clipboard |
| **Insert** | types the command but **does not press Enter** — the command lands on the command line and you decide whether to hit ↵; multi-line blocks only get this action, never "Run" |
| **Run** | goes through `RiskEvaluator`; high-risk commands first expand a confirmation bar before anything is typed |

### The completion sprite in the terminal

![The chubby fish on the right of the terminal toolbar expands a suggestion panel: after typing git st, the panel lists git status / git stash push / git stash list, and inline grey text supplies atus](docs/images/pet-panel.png)

It follows the line you are typing, like an input method. Four sources: shell history, the current directory, commands just discussed, and built-in common commands. The most likely suffix appears as **grey text** after the cursor, accepted with a bare `Tab` / `→`; when there are two or more candidates the panel surfaces under the fish, and clicking a candidate **only types it, never presses Enter**.

Conversely, keys such as `Tab` completion, `↑` history and `Ctrl-R` **rewrite the whole line**, so the result cannot be inferred from the byte stream — the sprite always marks them `stale(reason)` and downgrades the suggestion to "most common": **better to show nothing than something wrong**.

---

## Architecture

```
┌─────────────────────────────── CogniTerm.app (SwiftUI) ───────────────────────────────┐
│                                                                                       │
│  ComposerView ──▶ ConversationModel ──▶ SidecarService ──ACP(stdio)──▶ dsh agent loop  │
│       ▲                                     │                              │          │
│       │                        ┌────────────┴────────────┐                 │          │
│       │                        │                         │                 │          │
│  TrajectoryView          PolicyEngine              Seatbelt profile         │          │
│  ApprovalCardView     (risk tags / rules)        sidecar.sb / -writable.sb   │          │
│       ▲                                                                   │          │
│       │                                                        tool call   │          │
│       │                                                                   ▼          │
│  TerminalMCPServer ◀──────────── HTTP /mcp (127.0.0.1 only, ephemeral port) ─────────┘ │
│       │   approval (50s window) → wait for an idle terminal → inject                   │
│       ▼                                                                               │
│  SessionManager ──▶ TerminalSession[]  ──▶ PTY ──▶ zsh / ssh                           │
│       │                  ▲                                                            │
│       └── activeSessionID┘   (the agent's execution plane = the active session)         │
└───────────────────────────────────────────────────────────────────────────────────────┘
```

A few deliberate trade-offs:

- **The agent is a separate process** (`dsh` runs on node and talks over ACP), so a crash does not take the app down, and the sandbox still applies.
- **The approval gate lives in the app**: MCP tools have no approval logic on the dsh side, so the gate must be our own MCP server — a request pops the card on arrival, and only approval writes to the PTY.
- **Reverse requests do not block the framing pump**: tool calls and approvals are two independent flows, kept deadlock-free and callback-free-once with unstructured tasks plus a single resume.
- **The sandbox has two tiers**: read-only uses `sidecar.sb`, `workspace-write` uses `sidecar-writable.sb` (the outer wall backs up the inner one, fine-grained control stays inside).

---

## Quick start

### Download

Don't want to build it yourself? Grab a release from [Releases](https://github.com/Gcsimple/cogniterm/releases/latest)
(about 250 MB, **with the Node and dsh runtime bundled**, nothing else to install). Each release ships
two packages with identical contents:

| Package | How to install |
|---|---|
| `CogniTerm-<version>-macos-arm64.dmg` (recommended) | open the image → drag CogniTerm onto the `Applications` shortcut → eject |
| `CogniTerm-<version>-macos-arm64.zip` | unzip, then drag `CogniTerm.app` into `/Applications` |

Both end up as `/Applications/CogniTerm.app` — **keep only one copy**, since duplicates with the same
bundle id fight over LaunchServices resolution.

Every package comes with a matching `.sha256`. **Verify before installing** (keep both files in the same directory):

```bash
cd ~/Downloads
shasum -a 256 -c CogniTerm-<version>-macos-arm64.dmg.sha256
# or: shasum -a 256 -c CogniTerm-<version>-macos-arm64.zip.sha256
# CogniTerm-<version>-macos-arm64.dmg: OK
```

If you see `FAILED` or `No such file or directory`, do not install — download again and only mount or
unzip once verification passes.

**Gatekeeper limitation**: the packages are **ad-hoc signed and not notarized** (no Developer ID). On first
launch you must right-click → Open in Finder (a double-click is blocked); the system remembers the choice
afterwards. This applies to both DMG and zip. If Gatekeeper reports "damaged and can't be opened", first
confirm the checksum above is `OK`, then clear the quarantine attribute once:

```bash
xattr -dr com.apple.quarantine /Applications/CogniTerm.app
```

This is not a prompt you can sidestep: without notarization there is no "open without a prompt" path, and
managed environments may block the app outright via MDM policy.

### Requirements

- macOS 14 (Sonoma) or newer, Apple Silicon
- **Xcode 16 or newer** (Command Line Tools are not enough; the app target needs the full Xcode)
  - `Packages/SwiftTerm` is a vendored `swift-tools-version:6.0` package that older Xcode cannot resolve;
    the other five local packages are `swift-tools-version:5.9` and are built by the same Swift 6 toolchain.

Node does not need to be installed separately — the runtime is vendored with the app.

### Build and install

```bash
git clone https://github.com/Gcsimple/cogniterm.git
cd cogniterm

# 1) vendor the node + dsh runtime into the app bundle (first time only, about 50 MB)
scripts/vendor-runtime.sh

# 2) build (single artifact: .build/xcode/Build/Products/Debug/CogniTerm.app)
scripts/build-app.sh

# 3) install into /Applications so Finder / Launchpad only see this copy
scripts/install-app.sh --no-build

# 4) launch
open -b com.cogniterm.app
```

The model API key is entered in the app's Settings, stored in the macOS Keychain, and never written to a config file.

Telemetry is **off by default** (Settings → Privacy): while off, usage statistics are not sent and the session log attached to model requests is disabled too; turning it on enables both layers. The switch takes effect after reconnecting — click **Save & Apply** at the bottom.

### Tests

```bash
scripts/run-tests.sh
```

Covers **the five local packages that have tests plus the app target**:

| Target | Coverage |
|---|---|
| `AcpClient` | JSON-RPC framing, session config, permission responses |
| `TerminalCore` | PTY, terminal profiles, SSH target validation |
| `PolicyEngine` | command lexical splitting and risk tags |
| `Persistence` | SwiftData models |
| `SessionLogReader` | dsh session JSONL parsing and replay |
| `App` (CogniTerm) | MCP server, session management, integration and view tests |
| `SwiftTerm` | vendored upstream terminal engine, **no tests in this repository**, not part of `run-tests.sh` |

The test count and results are **whatever `scripts/run-tests.sh` actually prints**; this document deliberately hard-codes no numbers: the script prints each package's `swift test` result and finally runs the app tests with `xcrun xctest`, printing `Executed <N> tests, with 0 failures`. Numbers changing after an Xcode or dependency upgrade is normal.

App tests run as "build the test bundle + run it standalone with `xcrun xctest`", so no app host is required — on a normal machine without a sandbox, `xcodebuild test` works too.

### Demo mode (no API key needed)

Two entry points, same effect:

- the first-launch onboarding → "Start in demo mode"
- sidebar bottom → "Advanced" → "Demo mode"

Demo mode uses `LoopbackTransport` + `DemoPeer`: it does not depend on `App/Resources/runtime`, does not read the Keychain and sends no real model requests, but it exercises the full UI and ACP protocol path — handy for accepting the interface, the approval card and code block actions.

---

## Everyday usage

| Action | Shortcut / location |
|---|---|
| Send the terminal selection to the agent | select text → `⌘I` |
| Send the current screen contents to the agent | `⌘⇧I` |
| New session / SSH connection | `＋` at the top of the terminal panel |
| Switch model | model button at the bottom of the sidebar |
| View / disable / delete approval rules | Settings → Approval & Security |
| Restore / delete a past session | "Recent sessions" row: click to preview the trajectory first, right-click to copy the id or move it to the Trash |
| Reconnect the agent | Settings → Advanced → Reconnect |

The approval card states the target of the command (local / `user@host`) — that is the only visible surface for "this command may go to a remote machine".

---

## Configure a local model (OpenAI-compatible endpoint)

Only two DeepSeek presets are built in, but CogniTerm can attach any **OpenAI-compatible endpoint**: local vLLM / SGLang, or an internal inference gateway.

**How to configure**

1. Settings → Model → "Model endpoints (local deployment / custom gateway)" → `Add endpoint…`
2. Fill in three things:
   - **Base URL** (including `/v1`): `http://localhost:8000/v1`
   - **Route name**: becomes the group title in the model list; lowercase letters / digits / hyphens
   - **API key**: may be left empty for unauthenticated local endpoints (see "placeholder credential" below)
3. Click **Fetch model list from endpoint**: it asks `/v1/models` directly, so don't copy ids by hand. A single wrong letter — including a case mismatch — produces `UNKNOWN_MODEL`; we have been bitten by `qwen3.8-27b` vs `Qwen3.8-27B`.
4. Fill in the context window (a common local 256K value is `262144`): too large and the server returns 400; too small and history is compacted early.
5. Click **Save & Apply** at the bottom: settings that need a reconnect reconnect automatically, and progress and results are shown in the same bar.

**Using it**

- **Switch live inside a session**: sidebar → session config → model; the new endpoint appears as its own group, no restart needed
- **Make it the startup default**: Settings → Model → default model; models from custom endpoints sit next to the built-in presets

**How it works**

The endpoint list is stored in `~/Library/Application Support/CogniTerm/model-endpoints.json` and rendered at launch into a dsh patch overlay passed via `--patch`:

```yaml
- id: llm-pi-ai          # dormant mount in dsh-base: supplying providers registers the route
  config:
    providers:
      local-qwen:        # route name = pi-ai provider key
        api: openai-completions
        baseURL: 'http://localhost:8000/v1'
        apiKeyEnv: COGNITERM_KEY_LOCAL_QWEN
        models: [{ id: 'Qwen3.8-27B', contextWindow: 262144 }]
```

API keys never go into the patch: they live in the Keychain and are injected into the child process environment as environment variables with the same name; the patch only keeps the reference.

**Two pitfalls we actually hit**

- **pi-ai requires credentials even for unauthenticated endpoints.** When the variable is missing the request fails with `PI_AI_ERROR: No API key for provider: local-qwen`, even though the upstream never looks at `Authorization`. So when the field is left empty the app injects the placeholder value `local`.
- **provider is a separate dimension, not part of the model name.** The ACP model option value from dsh-acp is `JSON.stringify([provider, model])`; the same model name may come from different endpoints, so the "default model" stores a `(provider, model)` tuple.

**How to verify (actually run it, don't trust the docs)**

```bash
DSH_COGNITERM_PROVIDER=local-qwen DSH_COGNITERM_MODEL=Qwen3.8-27B \
COGNITERM_KEY_LOCAL_QWEN=local \
dsh headless --patch cogniterm-core.patch.yml --patch user-providers.patch.yml "What is 1+1?"
# → 1+1 equals 2.
```

Removing `DSH_COGNITERM_PROVIDER` falls back to the built-in `deepseek-official` and reports `MISSING_CREDENTIAL` — those two outputs, one positive and one negative, are the evidence that "the provider really was changed".

---

## Project layout

```
App/
├── Sources/
│   ├── Models/       ConversationModel (conversation stream and tool call state)
│   ├── Services/     SidecarService (lifecycle + ACP) / TerminalMCPServer /
│   │                 SessionManager (multi-session + command injection) / KeychainService
│   └── Views/        main split view / trajectory stream / approval card / terminal panel /
│                     sidebar / settings / session replay
├── Resources/        patches (dsh profile overlays), Assets, runtime (vendored)
└── Tests/            App-level tests (MCP server, session management, integration)

Packages/
├── AcpClient/        ACP protocol client: JSON-RPC framing, session config, permission responses
├── TerminalCore/     PTY (with C shim), terminal profiles, SSH target validation
├── PolicyEngine/     command lexical splitting, risk tags, approval rule matching
├── Persistence/      SwiftData models (sessions, bookmarks, rules)
├── SessionLogReader/ dsh session logs (JSONL) parsing and replay
└── SwiftTerm/        vendored terminal engine (upstream + a few necessary changes)

scripts/              the build chain and quality gates (see CONTRIBUTING.md)
                      build-app / install-app / make-release / vendor-runtime /
                      vendor-swiftterm / fetch-runtime / run-tests / check-docs;
                      runtime-versions.env pins versions
docs/                 documentation index, troubleshooting and FAQ, design records
                      (see docs/README.md); releasing.md is the release checklist
```

---

## Documentation

Everything in `docs/` is a design and decision record about **why** things are the way they are, including rejected options and empirical evidence. Start with the [documentation index](docs/README.md), which marks which documents are current and which are historical records.

- [`docs/dsh-as-agentic-core-proposal.md`](docs/dsh-as-agentic-core-proposal.md) — adopting dsh as the agentic core: three route options, profile trimming, decision record
- [`docs/agent-terminal-fusion.md`](docs/agent-terminal-fusion.md) — analysis of the gap between two execution planes and how to stitch them
- [`docs/terminal-interaction-upgrade.md`](docs/terminal-interaction-upgrade.md) — terminal interaction inventory and layered rollout
- [`docs/ssh-remote-support-proposal.md`](docs/ssh-remote-support-proposal.md) — architectural seams for SSH sessions and the option-injection defence

For "it doesn't work" problems see [troubleshooting](docs/troubleshooting.md) and the [FAQ](docs/faq.md).
Version history lives in [`CHANGELOG.md`](CHANGELOG.md).

---

## Known limitations

- **macOS / Apple Silicon only**, with no cross-platform plans.
- **SSH is session transport only**; no RDP / VNC / X11 forwarding.
- **Session-level cwd cannot change**: dsh fixes the working directory at `newSession`, so after `cd` in the terminal the agent does not follow — the UI only hints and offers a one-click pull-back, and never silently changes your context.
- **Credentials only go into the Keychain**: model API keys and SSH passwords (when "save password" is checked) are stored in the macOS Keychain; SSH bookmarks themselves contain no password field, and when no password is saved `ssh` prompts inside the terminal.
- **Past sessions are "preview first, continue later"**: dsh's `session/resume` does not replay messages, so resuming directly restores a context you cannot see. The list therefore reads the local trajectory to render a preview, and only continues in that context after you confirm. The list data does not go through ACP either — `session/list` trims titles and times, titles come from the projcache dsh writes itself, and trajectories are zstd multi-frame archives decompressed frame by frame by the bundled node.
- **Empty sessions are hidden by default**: dsh drops an empty directory for every session created; in practice more than half are empty (69 out of 123), so they are collapsed by default and can be revealed via the switch in "Show all".
- Builds are **ad-hoc signed**; on first launch you must allow them in "System Settings → Privacy & Security".

---

## Contributing

Development setup, build/test commands, the repository map and sensitive-area conventions are in [CONTRIBUTING.md](CONTRIBUTING.md). Before submitting, at minimum run:

```bash
scripts/run-tests.sh
scripts/check-docs.sh
```

CI has two layers: documentation/script static checks on Ubuntu (on every push/PR) and macOS build & test (`workflow_dispatch`, manual for now, not a required check yet).

All participants are expected to follow the [Code of Conduct](CODE_OF_CONDUCT.md).

## Security

Please do not open a public issue for vulnerabilities; disclose privately as described in [SECURITY.md](SECURITY.md). That file also covers the support matrix, sensitive areas and a threat model summary.

## License

[MIT](LICENSE) © 2026 CogniTerm contributors.

Licenses and copyright notices for third-party components are in [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md): SwiftTerm (vendored, with one documented local change), DeepSeek Harness and Node.js (fetched at build time, not committed) are all MIT.
