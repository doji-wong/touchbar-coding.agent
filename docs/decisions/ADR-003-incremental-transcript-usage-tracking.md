# ADR-003: Incremental Local Transcript Parsing for Usage Tracking

## Status
Accepted

## Date
2026-11-27

## Context
Users want to tap the Touch Bar mascot to check their active model, context window utilization, and rolling 5-hour / 7-day usage with reset countdowns (`↻`). Coding agent transcripts can grow to tens of megabytes over long sessions, and users may have dozens of recent sessions across multiple agents.

## Decision
Parse local agent transcripts and databases directly on disk (`Sources/Details.swift`) using two caching layers:
1. **`TranscriptReader` (active session details)**: Tracks the byte offset (`FileHandle.seek(toOffset:)`) and incomplete trailing line buffer per transcript file, reading only newly appended bytes on each update. Resets cleanly if a file is truncated.
2. **`UsageScanner` (rolling 5h / 7d usage)**: Scans recent transcript files modified within the last 7 days, caching parsed events keyed by `(mtime, size)` and throttling full scans to at most once every 5 seconds.

## Alternatives Considered

### Querying provider web/billing APIs
- Pros: Authoritative server-side quota figures.
- Cons: Requires storing API keys or OAuth cookies for every provider, introduces network latency/failures, and breaks offline or privacy-conscious workflows.
- Rejected: Local transcript parsing requires zero credentials and works completely offline.

### Re-reading full JSONL files on every tick
- Pros: Simpler implementation with no offset state.
- Cons: O(file size) memory and CPU on every poll; causes Touch Bar lag during long agent sessions.
- Rejected: Incremental byte-offset reading keeps updates O(new bytes).

## Consequences
- Zero credentials, zero network calls, and instant offline usage views.
- Rolling 5-hour and 7-day windows are estimates derived from local transcripts unless the agent explicitly logs rate-limit metadata (as Codex does).
- Schema changes in an agent's local transcript format require updating the corresponding parser branch in `Sources/Details.swift`.
