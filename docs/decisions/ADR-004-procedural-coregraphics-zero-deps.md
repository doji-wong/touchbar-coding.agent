# ADR-004: Procedural CoreGraphics Rendering and Zero-Dependency Build

## Status
Accepted

## Date
2026-11-27

## Context
The app renders 30fps animated mascots (multiple agent styles, idle/working/waiting/done states, confetti, sparks, flags, and a compact menu-bar icon) inside a 30pt-tall Touch Bar canvas. We want fast local builds, minimal binary size, and zero external package or Xcode project maintenance overhead.

## Decision
1. Render all mascots, animations, usage gauges, and the app icon procedurally in Swift using CoreGraphics (`Sources/Mascot.swift`, `Sources/Details.swift`, `scripts/make-icon.swift`) on a normalized coordinate grid driven by `(mood, elapsedTime)`.
2. Build the macOS `.app` bundle directly with a single `swiftc -O` invocation (`build.sh`) linking only system libraries (`-framework Cocoa -lsqlite3`), with no Xcode project, CocoaPods, or SwiftPM dependencies.

## Alternatives Considered

### Pre-rendered sprite sheets / Lottie / GIFs
- Pros: Easier for visual designers to author in external tools.
- Cons: Requires asset pipelines, larger bundle size, third-party runtime dependencies (e.g., Lottie), and harder dynamic theming across 7 mascot styles and accent colors.
- Rejected: Procedural vector/pixel drawing stays crisp at any Retina scale and keeps animation state directly coupled to `StatusModel`.

### SwiftPM / Xcode project with third-party packages
- Pros: Standard IDE project structure and dependency management.
- Cons: Slower clone-to-run workflow and unnecessary tooling overhead for a 4-file utility app.
- Rejected: `./build.sh` compiles in seconds on any Mac with Xcode Command Line Tools.

## Consequences
- Anyone can clone and build with `./install.sh` using only Apple's Command Line Tools — no Xcode IDE or package downloads required.
- Adding or tweaking animations requires editing Swift drawing code rather than swapping image assets.
- Binary footprint and memory usage remain minimal for an always-on menu bar app.
