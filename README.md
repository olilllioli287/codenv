# codenv

English · [繁體中文](README.zh-TW.md)

Open five Claude Code terminal tabs, and an hour later it’s hard to tell which one is still working, which one is waiting on you, or how much quota you have left. **codenv** is a native macOS app built around a “commander” for each project: you talk to one commander, and it opens chats, hands out work, and collects the results, while the right panel shows what every chat is doing and how much quota it has used. Every chat is a real Claude Code conversation, and you can still split panes side by side like a terminal when you need to.

> codenv is a personal project and is not affiliated with Anthropic, OpenAI, GitHub, or Google.

<img src="docs/img/commander-layout.png" alt="codenv commander layout: switch projects on the left, the commander chat in the middle, every chat under it in the right panel" width="100%">

<img src="docs/img/relation-graph.png" alt="F6 relationship graph: the commander in the middle, with its areas and chats around it" width="100%">

## What it solves

### Project orchestration and navigation

- **One “commander” per project**: Switch projects from the sidebar (or cycle with `⌃ Tab` / `⌃ ⇧ Tab`). The right panel (Windows / Files / Git / History / Board) lists every chat under that project and supports full-text search across past conversations.
- **Commander delegation**: Commanders can open chats, rename them, switch models, message other chats, and read replies using built-in commands (`codenv-todo new / rename / model / send / last …`, no extra install required). They can also launch Codex or Copilot chats (`--engine`) without using your Claude quota. In unattended mode, new chat creation is capped at 10 per hour; any extras go to a pending-decision list.
- **Relationship graph, “areas,” and timeline**: Group chats into nested areas and view how they relate in the right panel or the full F6 graph. Create a new chat directly by right-clicking in the graph or clicking `＋` in list mode. The right panel’s clock tab shows a message timeline for the current chat—click any tick to jump straight there.
- **Floating terminal (F5)**: Run commands without leaving your chat; closing the terminal leaves the process running.

### Quota, accounts, and models

- **Visible usage and multi-account Claude**: See remaining 5-hour and weekly quotas for Claude and Codex under the input box and in the sidebar footer, plus a “usage sprint” card that nudges you to spend leftover quota before it resets. Under Settings → “Claude Accounts (Claude 帳號)”, you can assign an account per chat, switch accounts manually (copying the conversation and backing up any existing file with the same name), or enable three per-chat auto-switch toggles (off by default): weekly quota exhausted, 5-hour all-model quota exhausted, or daily weekly usage up by 12 percentage points. When triggered, a chat switches to a backup account and automatically switches back once the original recovers and the chat is idle (click “Continue” to resume after switching). Commanders that hit their 5-hour limit resume automatically after reset, and weekly quota limit states persist across app restarts.
- **Auto-detected model menus and local external servers**: Codex and agy (the command-line version of Google Antigravity) chats query their CLIs at launch and once a day for available models and reasoning efforts (with a “Re-detect” button under Settings → Chat), marking removed selected models as deprecated instead of silently replacing them. The Local tab detects local OpenAI-compatible servers and supports file reading plus confirmation-gated file writes/edits and command execution, protected by Claude Code `PreToolUse` hooks and `permissions.deny`.

### Workspace, extras, and reliability

- **Chat controls and layout**: `/mcp` shows each MCP server’s status and errors and lets you reconnect individual servers. Chat content width is configurable (640–1600 px or full width; default 800 px) with horizontal scroll shadows for wide tables. Your own messages include a copy button, `⌃ Enter` lets you interject in a working agy chat, a Settings toggle controls thinking commentary (off by default), and held cross-chat messages appear for manual approval or rejection.
- **Wrap-up countdown**: Next to “present (人在)” in the sidebar, set a countdown before stepping away. Chats receive periodic reminders to wrap up while auto-nudges and auto-resumes pause, and unfinished chats remain listed once time is up until you acknowledge them.
- **Vocabulary learning area**: Open it from the left icon bar for a chat on the left and flashcards on the right, complete with a deck wall, front/back review, rating keys (`←` `↓` `→`), proficiency prefill, and daily new-card rules. New cards auto-pronounce on the front (can be turned off in Settings), and a sample deck is provided when no external source is available.
- **Light on memory, careful with data, and tighter security**: Per-chat MCP modes (full / lite / none) and automatic shutdown for idle chats keep overhead low. Chats are not auto-archived by default (can be enabled in Settings, with unarchive and batch-archive commands available). Drafts, the outbox, and model-switch handoffs are protected so a failure leaves the old chat untouched, and the chat web view automatically reloads if its web process crashes. Link handling, sandboxing, and key-overwrite confirmation are tightened, and secret masking in error reports is expanded.

## Requirements

- macOS 14 or later (Apple Silicon)
- A Windows version is in development and coming later
- [Claude Code](https://claude.com/claude-code) installed and signed in (you should be able to run `claude` in Terminal)
- Optional: Codex CLI, GitHub Copilot CLI, local MLX models

## Installation

1. Download `codenv-<version>.dmg` from [Releases](https://github.com/olilllioli287/codenv/releases/latest) and drag codenv into “Applications.”
2. Follow the first-launch steps below to get past macOS Gatekeeper.

### First launch with a temporary signature

codenv is signed with an ad-hoc (temporary) signature instead of an Apple Developer ID, so macOS blocks it the first time you open it.

1. Open codenv from “Applications” once. macOS will block it and say it cannot verify the app—close that message.
2. **macOS 15 and later** (right-click → “Open” no longer bypasses Gatekeeper): open “System Settings → Privacy & Security,” scroll down to the codenv message, click “Open Anyway,” and confirm with your password. **macOS 14**: right-click (or Control-click) codenv → “Open” → “Open.”
3. Alternatively, run `xattr -cr /Applications/codenv.app` in Terminal, then open it normally.
4. Because it uses a temporary signature, **macOS treats each new version as a different app**. Repeat steps 1–3 after every update, and note that permissions you’ve granted (such as Full Disk Access) may need to be granted again.

## Turning on commanders

The sidebar starts in classic tree view. Go to Settings (⌘ ,) → Appearance (外觀) → Interface → Sidebar (左欄) and choose “Commanders (總指揮)”, then click ＋ next to “Commanders” (or the “New commander” button on the empty state). Give it a name, pick the groups it covers (or create a new group tied to a folder), and choose a single-project or multi-project type.

## Optional helper commands

`codenv-todo` (commander delegation and the shared collaboration board), `codenv-browser` (reads web content from browser panes), and `memory-check` are bundled inside the app, and chats started by codenv already have them on their `PATH`. To use them from your own terminal, open Settings → Data (資料) and click “Install to ~/.local/bin”.

## Features that need extra tools or accounts

codenv started as one person’s daily tool, so a few features rely on extras that aren’t part of the download. None of them are required to chat with Claude Code.

| Feature | What it needs | Without it |
|---|---|---|
| Multi-account agy usage (reading other signed-in agy accounts, including ones kept in containers) | An `agy-swap` helper and container setup on your own machine. The author has also released a standalone agy account-switching tool at [agy-account-swap](https://github.com/olilllioli287/agy-account-swap) (use at your own risk; see that repo’s README for details) | The usage card falls back to the single `agy` account you are signed in with. If `agy` is not installed, agy chats, suggestions, and usage are not available (see the agy section) |
| Extra usage cards (DeepSeek, Qwen, NVIDIA, AI Studio, Kaggle, Groq…) | Your own API keys saved in the macOS Keychain (Settings) | Cards only appear once their keys exist; no key, no card. A few cards also read a small helper script in `~/.local/bin` and may show no data if it is missing |
| Colab status | The official Colab CLI at `~/.local/bin/colab` | No Colab status is shown |
| Command-line tools (`codenv-todo`, `codenv-browser`…) | Nothing—they are bundled inside the app and work in chats | Settings → “Install command-line tools” only adds optional shortcuts under `~/.local/bin` |
| Author-only scripts (shared queue locks, review helpers…) | Not part of codenv | codenv never needs them |

## agy (Google Antigravity CLI) — please read before using

agy chats, gray next-message suggestions, usage checks, and the Board feature that lets Claude hand work to agy all work by having codenv call Google’s `agy`. Google’s official FAQ (<https://antigravity.google/docs/faq/>) draws two distinctions:

1. Using agy’s sign-in to run third-party software (such as Claude Code or OpenCode) violates the Terms of Service and may get your account suspended. codenv does not do this: it never reads or reuses your sign-in and only invokes the official `agy -p`.

   > Using third-party software, tools, or services to access Antigravity is a violation of our Terms of Service … Such actions can result in suspension or termination of your account.

2. `agy -p` is intended for direct scripting and CI. Wrapping agy inside a third-party coding agent or app is “not supported” under consumer plans—and the codenv features above fall into that category.

   > Antigravity CLI headless mode (`agy -p`) is intended for direct scripting and CI workflows. Wrapping `agy` inside third-party coding agents or applications, or automating account rotation, is not supported under consumer plans.

This feature is **on by default**. If codenv detects `agy` installed on your Mac, it shows a one-time reminder card (buttons “Got it” and “Go to Settings”) explaining what codenv uses agy for, that Google’s consumer plans do not support this use, and where to turn it off. You can turn it off at any time under Settings (⌘ ,) → Chat (對話) → agy. Please verify the current situation yourself in related articles and Google’s latest statements; codenv does not guarantee your account will remain safe, you accept the risk, and codenv does not attempt to hide itself.

## Update checks

codenv checks GitHub Releases for a new version 30 seconds after launch, then every 24 hours. You can also check manually via “Check for updates (檢查更新)” in Settings. It sends a plain request to `api.github.com` without any user data or identifier, and you can turn it off with “Automatic update checks (自動檢查更新)” in Settings. The app never replaces itself: when a new version is available, it only displays the release notes, and clicking the button opens the download page.

## Reporting a problem

Open “Report a problem… (回報問題…)” in Settings or the menu to create a report file (zip). You then choose whether to email it to codenvstudio@gmail.com, file a GitHub issue, or just save it; codenv never sends anything by itself. The report **always includes the last 3 days of the event log** (`events.log`), the version, screen information, and your note. Reports started from a browser pane also include a screenshot, which you can uncheck. The event log has no conversation content or full URLs, and before it is added, chat titles, your home folder and username, email addresses, and common sensitive data (such as environment variable / JSON passwords, keys, JWTs, connection strings with credentials, and multi-line private keys) are masked. Masking cannot catch everything (file or project names may remain), so open `events.log` and check it before posting it publicly.

## Building from source

```bash
git clone https://github.com/olilllioli287/codenv.git
cd codenv
./build.sh                                           # build, ad-hoc sign, install to ~/Applications/codenv.app
CODENV_SIGN_IDENTITY="My Certificate" ./build.sh   # sign with your own certificate (permissions survive rebuilds)
```

## Open-source projects used and referenced

- [Claude Code](https://github.com/anthropics/claude-code): the core of the app; each chat is a Claude Code conversation.
- [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm): terminal pane (MIT, stored in `vendor/`; modifications are recorded in `vendor/PATCHES.md`).
- [marked](https://github.com/markedjs/marked), [highlight.js](https://github.com/highlightjs/highlight.js): Markdown rendering and syntax highlighting in the chat interface.
- [Monaco Editor](https://github.com/microsoft/monaco-editor): editor for the coding practice area.
- [Codex CLI](https://github.com/openai/codex), [GitHub Copilot CLI](https://github.com/github/copilot-cli): optional alternative models.
- [mlx-lm](https://github.com/ml-explore/mlx-lm), [mlx-vlm](https://github.com/Blaizzy/mlx-vlm): running local models on Mac.
- [tmux](https://github.com/tmux/tmux): inspiration for the keyboard shortcuts and the “Session → Window → Pane” structure.
- [codenv_old](https://github.com/olilllioli287/codenv_old): predecessor to this app, a work environment assembled with vim and tmux.
- [claude-code-image-shelf](https://github.com/olilllioli287/claude-code-image-shelf): image annotation tool used for image editing in chats.

## License

MIT (see `LICENSE`). Third-party code in `vendor/` and `Resources/` retains its original license.

