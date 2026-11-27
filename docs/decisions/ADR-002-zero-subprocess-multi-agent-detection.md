# ADR-002: Zero-Subprocess Multi-Agent Detection

## Status
Accepted

## Date
2026-11-27

## Context
Developers frequently switch between multiple CLI and IDE coding agents (Antigravity, Claude Code, OpenAI Codex, T3 Code, Cursor, OpenCode, Windsurf, and Aider). Requiring manual hook installation for every agent creates setup friction, and many agents do not expose a uniform hook API.

At the same time, the app ticks at 30fps and polls session state every 400ms. Spawning shell subprocesses (`ps`, `pgrep`, `lsof`) on a tight loop would waste CPU, drain battery, and cause visible frame stutters on the Touch Bar.

## Decision
Implement a two-tier, zero-subprocess detection architecture in `Sources/Detector.swift` and `Sources/main.swift`:
1. **Environment Discovery (`AgentEnvironmentScanner`)**:
   - Scans known filesystem footprints every 30 seconds to detect installed agents.
   - Scans live GUI apps via `NSWorkspace.shared.runningApplications` and CLI processes via Darwin `libproc` (`proc_listallpids`, `proc_name`, `sysctl KERN_PROCARGS2`, and `proc_pidinfo` for Aider working directories) every 3 seconds — with zero subprocess spawning.
   - Defaults to **Auto-Detect (Installed & Active)** mode, with a menu-bar override to toggle individual sources manually.
2. **Hybrid Session State Ingestion**:
   - Prefer low-latency hook state files when available (Antigravity and Claude Code).
   - Fall back to direct local transcript monitoring (`.jsonl` mtime/tail parsing), SQLite reads (OpenCode), IDE state files (T3 Code, Windsurf), and live process inspection (Aider).

## Alternatives Considered

### Hook-only architecture
- Pros: Instant event-driven state transitions with minimal polling.
- Cons: Requires per-agent hook scripts and config patching; impossible for agents that do not support lifecycle hooks.
- Rejected: Limits the app to 1–2 agents and increases installation fragility.

### Shell subprocess polling (`ps aux` / `lsof`)
- Pros: Quick to prototype in Swift via `Process`.
- Cons: High fork/exec overhead, battery drain, and latency spikes on a 30fps UI loop.
- Rejected: Native `libproc` and `NSWorkspace` calls provide the same signal in microseconds.

## Consequences
- Users get out-of-the-box detection across 8 coding agents with negligible CPU overhead.
- Hook-enabled agents still get instant transitions (including `waiting` / "Needs you" prompts), while non-hook agents work automatically with no extra configuration.
- Adding a new agent only requires registering its footprint/process signature in `DetectionSource` and a lightweight reader in `StatusModel`.
