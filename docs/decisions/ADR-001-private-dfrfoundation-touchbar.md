# ADR-001: Private DFRFoundation Touch Bar Integration

## Status
Accepted

## Date
2026-11-27

## Context
macOS's public `NSTouchBar` API only displays items while the owning application is the frontmost active app. A coding-agent companion must remain visible on the Touch Bar while the user works in terminals, editors, browsers, and IDEs — without stealing focus or appearing in the Dock.

Additionally, presenting a system-modal Touch Bar overrides system Touch Bar controls, including macOS's built-in screenshot toolbar (`⌘⇧3`, `⌘⇧4`, `⌘⇧5`, `⌘⇧6`). We need to yield the Touch Bar during screenshots without requesting invasive Screen Recording permissions.

## Decision
1. Dynamically load `/System/Library/PrivateFrameworks/DFRFoundation.framework/DFRFoundation` via `dlopen`/`dlsym` and invoke private `NSTouchBar` / `NSTouchBarItem` system-tray selectors (`addSystemTrayItem:`, `presentSystemModalTouchBar:systemTrayItemIdentifier:`, `minimizeSystemModalTouchBar:`, `DFRElementSetControlStripPresenceForIdentifier`) — the same pattern used by Pock and MTMR.
2. Run the app as an accessory (`LSUIElement = true`, `NSApplication.ActivationPolicy.accessory`) with a persistent Control Strip tray item and a 540pt modal bar view.
3. Detect active macOS screenshot UI via `CGWindowListCopyWindowInfo` inspecting only `kCGWindowOwnerName` and `kCGWindowOwnerPID` (never window titles or pixels), stepping the Touch Bar aside while screenshot tools are on screen.

## Alternatives Considered

### Public `NSTouchBar` API only
- Pros: App Store safe, stable across macOS updates.
- Cons: Touch Bar disappears as soon as the user focuses a terminal or IDE, defeating the core purpose of a background status monitor.
- Rejected: Cannot provide persistent cross-app visibility.

### Menu bar text / Notch overlay only
- Pros: No private frameworks required; works on non-Touch Bar Macs.
- Cons: Does not utilize the MacBook Touch Bar hardware, which is the primary surface of this project.
- Rejected: Out of scope for a Touch Bar companion.

## Consequences
- The mascot stays visible globally across all applications and spaces while never stealing keyboard focus.
- Screenshot controls remain usable without granting Screen Recording permission.
- The app cannot be distributed on the Mac App Store and relies on private macOS symbols that could change in future macOS releases (mitigated by graceful `dlsym` guards).
