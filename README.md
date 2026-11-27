# Touch Bar Coding Agent

A native macOS Touch Bar companion that brings live status animations, model & token usage, and quick-switch controls for your AI coding agents right to your MacBook Touch Bar.

Originally started for a single CLI agent, it now automatically discovers and monitors **8 CLI and IDE coding agents** — **Antigravity**, **Claude Code**, **OpenAI Codex**, **T3 Code**, **Cursor**, **OpenCode**, **Windsurf**, and **Aider** — with dynamic per-agent mascots, incremental transcript parsing, and zero external dependencies.

## Supported Coding Agents

| Agent | Environment | Detection Method | Usage & Context View | Default Mascot |
| --- | --- | --- | --- | --- |
| **Antigravity** | CLI / IDE | Hooks (`~/.gemini/config/hooks.json`) + transcripts | Yes (5h & 7d + context gauge) | Gemini Sparkle |
| **Claude Code** | CLI / Desktop | Hooks (`~/.claude/claudebar/sessions`) + transcripts | Yes (5h & 7d + context gauge) | Claude Code Mascot |
| **OpenAI Codex** | CLI | Transcripts (`~/.codex`) + process scan | Yes (5h & 7d + context gauge) | Codex Mascot |
| **T3 Code** | Desktop App | Local app state + orchestrated agent transcripts | Via underlying agent | Claude Code Mascot |
| **Cursor** | IDE / `cursor-agent` | IDE/process scan + agent transcripts | Yes (session details) | Cursor Mascot |
| **OpenCode** | CLI | Local SQLite DB (`~/.local/share/opencode/opencode.db`) | Session activity | Cursor Mascot |
| **Windsurf** | IDE / Cascade | IDE/process scan + Cascade activity | Session activity | Codex Mascot |
| **Aider** | CLI | Live process (`libproc`) + working directory | Session activity | Codex Mascot |

## What It Shows

- **Local-time greetings** — pops up with a time-aware greeting (*Good morning!*, *Good afternoon!*, *Good evening!*, *Good night!*) on launch, after waking from sleep, or after an idle period.
- **Ready** — idling and looking around while waiting for your next prompt.
- **Building** — animated working state with sparks, bricks, and rotating status verbs while an agent thinks or executes tools.
- **Needs you** — shrugging with a floating `?` when an agent pauses to ask for your input.
- **Done** — celebrating with confetti and waving a checkered flag when a turn completes.
- **Auto screenshot step-aside** — automatically minimizes when macOS screenshot UI (`⌘⇧3`, `⌘⇧4`, `⌘⇧5`, `⌘⇧6`) appears so native screenshot controls stay accessible, without requiring Screen Recording permission.

## Touch Bar Interactions

- **Tap** the mascot to toggle the **Usage View**: active model, context window gauge, **5-hour & 7-day rolling usage with reset countdowns (`↻`)**, and session info matching the active agent or pinned mascot.
- **Tap the `MODEL ▸` chip** while the Usage View is open to cycle through recently used models for that agent.
- **Hold** the mascot (`0.45s`) to bring the active coding agent's terminal or IDE window to the front.

## Quick Start

**Requirements:** macOS 10.15+ on a Touch Bar MacBook, Xcode Command Line Tools (`swiftc`), and `python3` (used by `install.sh` to update hook JSON).

```bash
git clone https://github.com/doji-wong/touchbar-coding.agent.git
cd touchbar-coding.agent
./install.sh
```

To launch automatically at login:

```bash
./install.sh --login
```

> **Note:** The current compiled `.app` bundle is still built at `build/Touchbar Antigravity.app` (`com.touchbarantigravity.app`) for backward compatibility with existing LaunchAgents and hook setups.

## Commands

| Command | Description |
| --- | --- |
| `./install.sh` | Build the app, install Antigravity hooks (optional for other agents), and launch it |
| `./install.sh --login` | Same as above, plus register a LaunchAgent to start automatically at login |
| `./build.sh` | Recompile `build/Touchbar Antigravity.app` after editing Swift sources |
| `open "build/Touchbar Antigravity.app"` | Start the app manually |
| `./install.sh --uninstall` | Remove hooks, unload LaunchAgent, stop the app, and clean up `~/.gemini/antigravitybar` |

## Menu Bar Controls

Click the mascot icon in the macOS menu bar to configure behavior:

- **Show / Hide on Touch Bar** — manually present or minimize the Touch Bar strip.
- **Show usage / switch model** — open the usage view or cycle models from the menu bar.
- **Keep on Touch Bar / Pop up when status changes** — control persistence and auto-popup behavior.
- **Detect agents** — choose **Auto-Detect (Installed & Active)** (default) to automatically monitor any installed or running agent, or toggle individual sources manually. Each entry shows a live badge (`Running`, `Detected`, or `Not found`).
- **Mascot style** — choose **Auto (Match Active Agent)** to dynamically switch mascots as you switch tools, or pin a specific style (*Gemini Sparkle*, *Gemini Minimal*, *Gemini Pixel*, *Claude Code*, *Codex*, or *Cursor*).
- **Preview animation** — trigger *Idle*, *Building*, *Needs you*, *Done + flag*, or *Local-time greeting* on demand.

## Architecture

The app is a lightweight, zero-dependency Cocoa menu-bar accessory (`LSUIElement = true`) compiled directly with `swiftc` against `Cocoa` and `sqlite3`:

```text
Sources/
├── main.swift       # Private DFRFoundation Touch Bar host, StatusModel polling, menu bar UI
├── Detector.swift   # Zero-subprocess installed/running agent discovery (NSWorkspace + libproc)
├── Details.swift    # Incremental JSONL/SQLite transcript reader & 5h/7d usage aggregator
└── Mascot.swift     # Procedural 30fps CoreGraphics mascot & animation renderer
hooks/
└── antigravitybar-hook.sh  # Lightweight shell hook for instant Antigravity state transitions
scripts/
└── make-icon.swift  # Generates AppIcon.icns during build
docs/decisions/      # Architecture Decision Records (ADRs)
```

### Architecture Decision Records (ADRs)

Key technical decisions and trade-offs are documented in `docs/decisions/`:

- [ADR-001: Private DFRFoundation Touch Bar Integration](docs/decisions/ADR-001-private-dfrfoundation-touchbar.md)
- [ADR-002: Zero-Subprocess Multi-Agent Detection](docs/decisions/ADR-002-zero-subprocess-multi-agent-detection.md)
- [ADR-003: Incremental Local Transcript Parsing for Usage Tracking](docs/decisions/ADR-003-incremental-transcript-usage-tracking.md)
- [ADR-004: Procedural CoreGraphics Rendering and Zero-Dependency Build](docs/decisions/ADR-004-procedural-coregraphics-zero-deps.md)
