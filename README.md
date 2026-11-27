# Touchbar Antigravity

A little Gemini Antigravity mascot on your MacBook Touch Bar that shows what Gemini Antigravity is doing!

## What it shows

- **Local-time greetings** — pops up with a time-aware greeting (*Good morning!*, *Good afternoon!*, *Good evening!*, *Good night!*) on launch, after waking from sleep, or when you've been away/idle.
- **Ready** — idling and looking around while waiting for your prompt.
- **Building** — hammering away with sparks and bricks while Antigravity thinks and runs tools.
- **Needs you** — shrugging with a floating `?` when Antigravity asks you a question.
- **Done** — celebrating with confetti and waving a checkered flag when a turn finishes.

## Tap and hold

- **Tap** the mascot to toggle your usage view: model, context window gauge, **5-hour & weekly usage with reset countdowns (`↻`)**, and session info — automatically matching the active coding agent or selected mascot (Antigravity, Claude Code, or Codex).
- **Tap the `MODEL ▸` chip** while usage is open to cycle between models for that coding agent.
- **Hold** the mascot to jump back to your Antigravity session.

## Install

Open Terminal and go to the project folder:
```bash
cd path/to/touchbar-claude
```

Run the installer. It builds the app, sets up the Gemini Antigravity hooks in `~/.gemini/config/hooks.json`, and starts it:
```bash
./install.sh
```

To have it start on its own every time you log in, run this once instead:
```bash
./install.sh --login
```

## Everyday use

You only need to install once. After that:

- **Start it** (for example after restarting your Mac): `open "build/Touchbar Antigravity.app"`
- **After changing the code:** `./build.sh`, then quit Touchbar Antigravity from its menu bar icon and open it again
- **Choose what to detect:** menu bar icon → Detect agents (**Auto-Detect (Installed & Active)** automatically discovers and monitors whichever CLI/terminal and IDE coding agents are installed or running — Antigravity, Claude Code, OpenAI Codex, T3 Code, Cursor, OpenCode, Windsurf, and Aider — or toggle individual sources manually)
- **Switch mascot style:** menu bar icon → Mascot style (**Auto (Match Active Agent)** dynamically switches between Gemini Sparkle, Claude Code Mascot, Codex Mascot, and Cursor Mascot depending on which coding agent is active; or pin any style manually)
- **Preview an animation:** menu bar icon → Preview animation
- **Stop it:** menu bar icon → Quit Touchbar Antigravity

## Uninstall
```bash
./install.sh --uninstall
```
