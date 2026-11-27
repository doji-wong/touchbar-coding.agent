import Cocoa
import SQLite3

/// What we know about one session, read from its transcript (.jsonl).
struct SessionDetails {
    var model = ""            // e.g. "gemini-4-neon-medium"
    var effort = ""           // e.g. "medium"
    var contextTokens = 0     // tokens in the context window on the latest request
    var outputTokens = 0      // total tokens written this session
    var prompts = 0           // messages you sent
    var startedAt: Date?
    var project = ""
    var branch = ""
    var contextWindowOverride = 0

    var modelName: String { Self.prettyModel(model) }

    /// Gemini models have a 1M context window; Claude defaults to 200k unless [1m] or >200k; Codex uses reported window or 272k.
    var contextLimit: Int {
        if contextWindowOverride > 0 { return contextWindowOverride }
        if model.hasPrefix("claude") {
            return (model.contains("[1m]") || contextTokens > 200_000) ? 1_000_000 : 200_000
        }
        if model.hasPrefix("gpt-") || model.hasPrefix("o3") || model.hasPrefix("o4") || model.hasPrefix("codex") {
            return contextTokens > 272_000 ? 1_000_000 : 272_000
        }
        return 1_000_000
    }

    static func prettyModel(_ id: String) -> String {
        guard !id.isEmpty else { return "—" }
        var s = id.replacingOccurrences(of: "[1m]", with: "")
        if s.hasPrefix("claude-") {
            s.removeFirst(7)
            let parts = s.split(separator: "-").map(String.init)
            guard let family = parts.first else { return id }
            let version = parts.dropFirst().prefix { $0.allSatisfy(\.isNumber) && $0.count <= 2 }.joined(separator: ".")
            return "Claude " + family.prefix(1).uppercased() + family.dropFirst() + (version.isEmpty ? "" : " " + version)
        }
        if s.lowercased().hasPrefix("gpt-") {
            let parts = s.split(separator: "-").map(String.init)
            if parts.count >= 2 {
                let head = "GPT-" + parts[1]
                let rest = parts.dropFirst(2).map { $0.prefix(1).uppercased() + $0.dropFirst() }
                return ([head] + rest).joined(separator: " ")
            }
        }
        var parts = s.split(separator: "-").map(String.init)
        if let last = parts.last?.lowercased(), ["low", "medium", "high"].contains(last), parts.count > 2 {
            parts.removeLast()
        }
        return parts.map { p in
            p.first?.isNumber == true ? p : p.prefix(1).uppercased() + p.dropFirst()
        }.joined(separator: " ")
    }

    static func extractEffort(_ id: String) -> String {
        let parts = id.split(separator: "-").map(String.init)
        if let last = parts.last?.lowercased(), ["low", "medium", "high"].contains(last), parts.count > 2 {
            return last
        }
        return ""
    }
}

/// Aggregated usage for a single model across the 5-hour and 7-day rolling windows.
struct ModelUsage {
    var id: String
    var provider: String       // "antigravity" or "claude"
    var displayName: String
    var effort: String
    var latestContextTokens: Int
    var contextLimit: Int
    var fiveHourTokens: Int
    var fiveHourOldest: Date?
    var weekTokens: Int
    var weekOldest: Date?
    var outputTokens: Int
    var prompts: Int
    var lastUsed: Date
    var fiveHourPct: Double?
    var fiveHourResetEpoch: Double?
    var weekPct: Double?
    var weekResetEpoch: Double?
}

/// Reads Antigravity transcripts incrementally (only the bytes appended since the last read).
final class TranscriptReader {
    private struct Cache { var offset: UInt64; var details: SessionDetails; var tail: Data }
    private var cache: [String: Cache] = [:]
    private let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private let isoBasic: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    func details(transcript path: String, cwd: String) -> SessionDetails? {
        guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? fh.close() }
        var c = cache[path] ?? Cache(offset: 0, details: SessionDetails(), tail: Data())
        let size = (try? fh.seekToEnd()) ?? 0
        if size < c.offset { c = Cache(offset: 0, details: SessionDetails(), tail: Data()) }
        if size > c.offset {
            try? fh.seek(toOffset: c.offset)
            let chunk = c.tail + (fh.readDataToEndOfFile())
            c.offset = size
            var lines = chunk.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
            c.tail = Data(lines.removeLast())
            for line in lines where !line.isEmpty { apply(Data(line), to: &c.details) }
        }
        if !cwd.isEmpty {
            c.details.project = (cwd as NSString).lastPathComponent
            if c.details.branch.isEmpty { c.details.branch = Self.gitBranch(in: cwd) }
        }
        cache[path] = c
        return c.details
    }

    private func parseDate(_ ts: String) -> Date? {
        isoFractional.date(from: ts) ?? isoBasic.date(from: ts)
    }

    private func apply(_ line: Data, to d: inout SessionDetails) {
        guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
        let type = obj["type"] as? String
        if d.startedAt == nil, let ts = (obj["created_at"] as? String) ?? (obj["timestamp"] as? String) {
            d.startedAt = parseDate(ts)
        }
        if type == "USER_INPUT" {
            d.prompts += 1
            return
        }
        if type == "PLANNER_RESPONSE" {
            if let m = obj["model"] as? String, !m.isEmpty {
                d.model = m
                let eff = SessionDetails.extractEffort(m)
                if !eff.isEmpty { d.effort = eff }
            }
            let inp = (obj["input_tokens"] as? Int) ?? 0
            let cached = (obj["cache_read_tokens"] as? Int) ?? 0
            let ctx = inp + cached
            if ctx > 0 { d.contextTokens = ctx }
            d.outputTokens += (obj["output_tokens"] as? Int) ?? 0
            return
        }
        // Claude Code transcript
        if (obj["isSidechain"] as? Bool) == true { return }
        if type == "user", let msg = obj["message"] as? [String: Any], msg["content"] is String {
            d.prompts += 1
            return
        }
        if type == "assistant", let msg = obj["message"] as? [String: Any] {
            if let m = msg["model"] as? String, !m.isEmpty { d.model = m }
            if let e = obj["effort"] as? String { d.effort = e }
            if let u = msg["usage"] as? [String: Any] {
                let n = { (k: String) in (u[k] as? Int) ?? 0 }
                let ctx = n("input_tokens") + n("cache_read_input_tokens") + n("cache_creation_input_tokens")
                if ctx > 0 { d.contextTokens = ctx }
                d.outputTokens += n("output_tokens")
            }
            return
        }
        // OpenAI Codex CLI transcript
        let payload = obj["payload"] as? [String: Any] ?? [:]
        if type == "session_meta", let cwd = payload["cwd"] as? String, !cwd.isEmpty {
            if d.project.isEmpty { d.project = (cwd as NSString).lastPathComponent }
            if d.branch.isEmpty { d.branch = Self.gitBranch(in: cwd) }
        } else if type == "turn_context" {
            if let m = payload["model"] as? String, !m.isEmpty { d.model = m }
            if let e = payload["effort"] as? String, !e.isEmpty { d.effort = e }
        } else if type == "event_msg" {
            let ptype = payload["type"] as? String
            if ptype == "user_message" {
                d.prompts += 1
            } else if ptype == "token_count", let info = payload["info"] as? [String: Any] {
                if let win = info["model_context_window"] as? Int, win > 0 { d.contextWindowOverride = win }
                if let last = info["last_token_usage"] as? [String: Any] {
                    let inp = (last["input_tokens"] as? Int) ?? 0
                    let cached = (last["cached_input_tokens"] as? Int) ?? 0
                    let out = (last["output_tokens"] as? Int) ?? 0
                    let total = (last["total_tokens"] as? Int) ?? 0
                    let ctx = (total > 0 && inp + out == total) ? inp : (inp + cached)
                    if ctx > 0 { d.contextTokens = ctx }
                }
                if let tot = info["total_token_usage"] as? [String: Any], let out = tot["output_tokens"] as? Int {
                    d.outputTokens = max(d.outputTokens, out)
                }
            }
            return
        }
        // Cursor agent-transcripts JSONL
        if let role = obj["role"] as? String {
            if role == "user" {
                d.prompts += 1
            } else if role == "assistant" {
                if let m = obj["model"] as? String, !m.isEmpty { d.model = m }
                else if let msg = obj["message"] as? [String: Any], let m = msg["model"] as? String, !m.isEmpty { d.model = m }
                else if d.model.isEmpty { d.model = "cursor-agent" }
            }
        }
    }

    private static func gitBranch(in cwd: String) -> String {
        var dir = URL(fileURLWithPath: cwd)
        let fm = FileManager.default
        for _ in 0..<8 {
            let head = dir.appendingPathComponent(".git/HEAD")
            if let s = try? String(contentsOf: head, encoding: .utf8) {
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if t.hasPrefix("ref: refs/heads/") { return String(t.dropFirst(16)) }
                return ""
            }
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path || !fm.fileExists(atPath: parent.path) { break }
            dir = parent
        }
        return ""
    }
}

/// Scans recent Antigravity, Claude Code, and Codex transcripts to aggregate per-model 5h & 7d usage + reset times.
final class UsageScanner {
    private struct RateLimits {
        var fivePct: Double?
        var fiveReset: Double?
        var weekPct: Double?
        var weekReset: Double?
    }
    private struct Event {
        var date: Date
        var model: String
        var provider: String
        var contextTokens: Int
        var contextLimit: Int
        var totalTokens: Int
        var outputTokens: Int
        var isPrompt: Bool
        var rateLimits: RateLimits?
    }
    private struct FileCache { var mtime: Date; var size: UInt64; var events: [Event] }
    private var fileCache: [String: FileCache] = [:]
    private var lastScanAt = 0.0
    private var lastScanSources: Set<DetectionSource> = []
    private var cachedModels: [ModelUsage] = []

    private let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private let isoBasic: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    func models(for agent: CodingAgent? = nil, sources: Set<DetectionSource> = Set(DetectionSource.allCases)) -> [ModelUsage] {
        let all = scanAllModels(sources: sources)
        guard let agent else { return all }
        return all.filter { $0.provider == agent.providerKey }
    }

    private func scanAllModels(sources: Set<DetectionSource>) -> [ModelUsage] {
        let nowMono = CACurrentMediaTime()
        if nowMono - lastScanAt < 5, lastScanSources == sources, !cachedModels.isEmpty { return cachedModels }
        lastScanAt = nowMono
        lastScanSources = sources

        let now = Date()
        let weekCutoff = now.addingTimeInterval(-7 * 86400)
        let fiveHourCutoff = now.addingTimeInterval(-5 * 3600)

        var files: [(URL, String)] = []
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser

        // 1. Gemini Antigravity transcripts
        if sources.contains(.antigravity) || sources.contains(.t3Code) {
            let gemini = home.appendingPathComponent(".gemini")
            for product in ["antigravity-cli", "antigravity", "antigravity-ide"] {
                let brain = gemini.appendingPathComponent("\(product)/brain")
                guard let convs = try? fm.contentsOfDirectory(at: brain, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) else { continue }
                for conv in convs {
                    let t = conv.appendingPathComponent(".system_generated/logs/transcript.jsonl")
                    if let vals = try? t.resourceValues(forKeys: [.contentModificationDateKey]),
                       let mtime = vals.contentModificationDate, mtime >= weekCutoff {
                        files.append((t, "antigravity"))
                    }
                }
            }
        }

        // 2. Claude Code transcripts
        if sources.contains(.claudeCode) || sources.contains(.t3Code) {
            let claudeProjects = home.appendingPathComponent(".claude/projects")
            if let projs = try? fm.contentsOfDirectory(at: claudeProjects, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) {
                for proj in projs {
                    guard let items = try? fm.contentsOfDirectory(at: proj, includingPropertiesForKeys: [.contentModificationDateKey], options: .skipsHiddenFiles) else { continue }
                    for item in items where item.pathExtension == "jsonl" {
                        if let vals = try? item.resourceValues(forKeys: [.contentModificationDateKey]),
                           let mtime = vals.contentModificationDate, mtime >= weekCutoff {
                            files.append((item, "claude"))
                        }
                    }
                }
            }
        }

        // 3. OpenAI Codex CLI transcripts (~/.codex/sessions/**/rollout-*.jsonl)
        if sources.contains(.codex) || sources.contains(.t3Code) {
            let codexSessions = home.appendingPathComponent(".codex/sessions")
            if let en = fm.enumerator(at: codexSessions, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]) {
                for case let item as URL in en where item.pathExtension == "jsonl" {
                    if let vals = try? item.resourceValues(forKeys: [.contentModificationDateKey]),
                       let mtime = vals.contentModificationDate, mtime >= weekCutoff {
                        files.append((item, "codex"))
                    }
                }
            }
        }

        // 4. Cursor agent transcripts (~/.cursor/projects/*/agent-transcripts/**/*.jsonl)
        if sources.contains(.cursor) {
            let cursorProjects = home.appendingPathComponent(".cursor/projects")
            if let projs = try? fm.contentsOfDirectory(at: cursorProjects, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) {
                for proj in projs {
                    let tDir = proj.appendingPathComponent("agent-transcripts")
                    if let en = fm.enumerator(at: tDir, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]) {
                        for case let item as URL in en where item.pathExtension == "jsonl" {
                            if let vals = try? item.resourceValues(forKeys: [.contentModificationDateKey]),
                               let mtime = vals.contentModificationDate, mtime >= weekCutoff {
                                files.append((item, "cursor"))
                            }
                        }
                    }
                }
            }
        }

        var byModel: [String: ModelUsage] = [:]
        var latestCodexLimits: (date: Date, limits: RateLimits)?
        for (url, provider) in files {
            let events = parseFile(url, provider: provider)
            var currentModelForPrompts = ""
            for ev in events where ev.date >= weekCutoff {
                if ev.provider == "codex", let rl = ev.rateLimits,
                   latestCodexLimits == nil || ev.date >= latestCodexLimits!.date {
                    latestCodexLimits = (ev.date, rl)
                }
                if !ev.model.isEmpty { currentModelForPrompts = ev.model }
                let key = ev.model.isEmpty ? currentModelForPrompts : ev.model
                guard !key.isEmpty else { continue }
                let defaultLimit: Int = ev.contextLimit > 0 ? ev.contextLimit
                    : ev.provider == "claude" ? (key.contains("[1m]") ? 1_000_000 : 200_000)
                    : ev.provider == "codex" ? 272_000
                    : 1_000_000
                var u = byModel[key] ?? ModelUsage(
                    id: key,
                    provider: ev.provider,
                    displayName: SessionDetails.prettyModel(key),
                    effort: SessionDetails.extractEffort(key),
                    latestContextTokens: 0,
                    contextLimit: defaultLimit,
                    fiveHourTokens: 0,
                    fiveHourOldest: nil,
                    weekTokens: 0,
                    weekOldest: nil,
                    outputTokens: 0,
                    prompts: 0,
                    lastUsed: .distantPast,
                    fiveHourPct: nil, fiveHourResetEpoch: nil, weekPct: nil, weekResetEpoch: nil
                )
                if ev.isPrompt {
                    u.prompts += 1
                } else {
                    u.weekTokens += ev.totalTokens
                    if u.weekOldest == nil || ev.date < u.weekOldest! { u.weekOldest = ev.date }
                    if ev.date >= fiveHourCutoff {
                        u.fiveHourTokens += ev.totalTokens
                        if u.fiveHourOldest == nil || ev.date < u.fiveHourOldest! { u.fiveHourOldest = ev.date }
                    }
                    u.outputTokens += ev.outputTokens
                    if ev.date >= u.lastUsed {
                        u.lastUsed = ev.date
                        if ev.contextTokens > 0 { u.latestContextTokens = ev.contextTokens }
                        if ev.contextLimit > 0 { u.contextLimit = ev.contextLimit }
                    }
                }
                byModel[key] = u
            }
        }

        // Attach official rate limits per provider if available
        let claudeLimits = readRateLimits(dir: home.appendingPathComponent(".claude/claudebar/status"))
        let agLimits = readRateLimits(dir: home.appendingPathComponent(".gemini/antigravitybar/status"))
        let codexLimits = latestCodexLimits?.limits

        var list = Array(byModel.values)
        for i in list.indices {
            let rl: RateLimits?
            switch list[i].provider {
            case "claude": rl = claudeLimits
            case "antigravity": rl = agLimits
            case "codex": rl = codexLimits
            default: rl = nil
            }
            if let rl {
                list[i].fiveHourPct = rl.fivePct
                list[i].fiveHourResetEpoch = rl.fiveReset
                list[i].weekPct = rl.weekPct
                list[i].weekResetEpoch = rl.weekReset
            }
        }
        list.sort { $0.lastUsed > $1.lastUsed }
        cachedModels = list
        return list
    }

    private func parseDate(_ ts: String) -> Date? {
        isoFractional.date(from: ts) ?? isoBasic.date(from: ts)
    }

    private func parseFile(_ url: URL, provider: String) -> [Event] {
        let path = url.path
        guard let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
              let mtime = vals.contentModificationDate,
              let size = vals.fileSize else { return [] }
        let sz = UInt64(size)
        if let c = fileCache[path], c.mtime == mtime, c.size == sz { return c.events }
        guard let data = try? Data(contentsOf: url) else { return [] }

        var events: [Event] = []
        var codexModel = "codex"
        for line in data.split(separator: UInt8(ascii: "\n")) where !line.isEmpty {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { continue }
            let type = obj["type"] as? String
            let tsStr = (obj["created_at"] as? String) ?? (obj["timestamp"] as? String) ?? ""
            let date = parseDate(tsStr) ?? mtime

            if provider == "antigravity" {
                if type == "USER_INPUT" {
                    events.append(Event(date: date, model: "", provider: provider, contextTokens: 0, contextLimit: 0, totalTokens: 0, outputTokens: 0, isPrompt: true, rateLimits: nil))
                } else if type == "PLANNER_RESPONSE", let m = obj["model"] as? String, !m.isEmpty {
                    let inp = (obj["input_tokens"] as? Int) ?? 0
                    let cached = (obj["cache_read_tokens"] as? Int) ?? 0
                    let out = (obj["output_tokens"] as? Int) ?? 0
                    let ctx = inp + cached
                    events.append(Event(date: date, model: m, provider: provider, contextTokens: ctx, contextLimit: 1_000_000, totalTokens: inp + out, outputTokens: out, isPrompt: false, rateLimits: nil))
                }
            } else if provider == "codex" {
                let payload = obj["payload"] as? [String: Any] ?? [:]
                let ptype = payload["type"] as? String
                if type == "turn_context", let m = payload["model"] as? String, !m.isEmpty {
                    codexModel = m
                } else if type == "event_msg", ptype == "user_message" {
                    events.append(Event(date: date, model: codexModel, provider: provider, contextTokens: 0, contextLimit: 0, totalTokens: 0, outputTokens: 0, isPrompt: true, rateLimits: nil))
                } else if type == "event_msg", ptype == "token_count" {
                    var rl: RateLimits?
                    if let rawRL = payload["rate_limits"] as? [String: Any] {
                        let primary = rawRL["primary"] as? [String: Any]
                        let secondary = rawRL["secondary"] as? [String: Any]
                        let parsed = RateLimits(
                            fivePct: (primary?["used_percent"] as? NSNumber)?.doubleValue,
                            fiveReset: (primary?["resets_at"] as? NSNumber)?.doubleValue,
                            weekPct: (secondary?["used_percent"] as? NSNumber)?.doubleValue,
                            weekReset: (secondary?["resets_at"] as? NSNumber)?.doubleValue
                        )
                        if parsed.fivePct != nil || parsed.weekPct != nil { rl = parsed }
                    }
                    if let info = payload["info"] as? [String: Any],
                       let last = info["last_token_usage"] as? [String: Any] {
                        let inp = (last["input_tokens"] as? Int) ?? 0
                        let cached = (last["cached_input_tokens"] as? Int) ?? 0
                        let out = (last["output_tokens"] as? Int) ?? 0
                        let total = (last["total_tokens"] as? Int) ?? (inp + out)
                        let ctx = (total > 0 && inp + out == total) ? inp : (inp + cached)
                        let win = (info["model_context_window"] as? Int) ?? 0
                        events.append(Event(date: date, model: codexModel, provider: provider, contextTokens: ctx, contextLimit: win, totalTokens: total, outputTokens: out, isPrompt: false, rateLimits: rl))
                    } else if let rl {
                        events.append(Event(date: date, model: codexModel, provider: provider, contextTokens: 0, contextLimit: 0, totalTokens: 0, outputTokens: 0, isPrompt: false, rateLimits: rl))
                    }
                }
            } else if provider == "cursor" {
                if let role = obj["role"] as? String {
                    if role == "user" {
                        events.append(Event(date: date, model: "cursor-agent", provider: provider, contextTokens: 0, contextLimit: 200_000, totalTokens: 0, outputTokens: 0, isPrompt: true, rateLimits: nil))
                    } else if role == "assistant" {
                        let m = (obj["model"] as? String)
                            ?? ((obj["message"] as? [String: Any])?["model"] as? String)
                            ?? "cursor-agent"
                        let u = (obj["usage"] as? [String: Any]) ?? ((obj["message"] as? [String: Any])?["usage"] as? [String: Any]) ?? [:]
                        let inp = (u["input_tokens"] as? Int) ?? 0
                        let out = (u["output_tokens"] as? Int) ?? 0
                        events.append(Event(date: date, model: m.isEmpty ? "cursor-agent" : m, provider: provider, contextTokens: inp, contextLimit: 200_000, totalTokens: inp + out, outputTokens: out, isPrompt: false, rateLimits: nil))
                    }
                }
            } else {
                if (obj["isSidechain"] as? Bool) == true { continue }
                if type == "user", let msg = obj["message"] as? [String: Any], msg["content"] is String {
                    events.append(Event(date: date, model: "", provider: provider, contextTokens: 0, contextLimit: 0, totalTokens: 0, outputTokens: 0, isPrompt: true, rateLimits: nil))
                } else if type == "assistant", let msg = obj["message"] as? [String: Any], let m = msg["model"] as? String, m.hasPrefix("claude") {
                    let u = msg["usage"] as? [String: Any] ?? [:]
                    let n = { (k: String) in (u[k] as? Int) ?? 0 }
                    let inp = n("input_tokens")
                    let cacheRead = n("cache_read_input_tokens")
                    let cacheCreate = n("cache_creation_input_tokens")
                    let out = n("output_tokens")
                    let ctx = inp + cacheRead + cacheCreate
                    let lim = (m.contains("[1m]") || ctx > 200_000) ? 1_000_000 : 200_000
                    events.append(Event(date: date, model: m, provider: provider, contextTokens: ctx, contextLimit: lim, totalTokens: inp + cacheCreate + out, outputTokens: out, isPrompt: false, rateLimits: nil))
                }
            }
        }
        fileCache[path] = FileCache(mtime: mtime, size: sz, events: events)
        return events
    }

    private func readRateLimits(dir: URL) -> RateLimits? {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let jsons = files.filter { $0.pathExtension == "json" }
        func mtime(_ u: URL) -> Date { (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast }
        guard let newest = jsons.max(by: { mtime($0) < mtime($1) }),
              let d = try? Data(contentsOf: newest),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let rl = o["rate_limits"] as? [String: Any] else { return nil }
        let five = rl["five_hour"] as? [String: Any], week = rl["seven_day"] as? [String: Any]
        return RateLimits(
            fivePct: (five?["used_percentage"] as? NSNumber)?.doubleValue,
            fiveReset: (five?["resets_at"] as? NSNumber)?.doubleValue,
            weekPct: (week?["used_percentage"] as? NSNumber)?.doubleValue,
            weekReset: (week?["resets_at"] as? NSNumber)?.doubleValue
        )
    }
}

func compactTokens(_ n: Int) -> String {
    if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
    if n >= 1000 { return "\(Int((Double(n) / 1000).rounded()))k" }
    return "\(n)"
}

enum DetailsRenderer {
    private static let labelFont = NSFont.systemFont(ofSize: 9, weight: .semibold)
    private static let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
    static let modelChipEndX: CGFloat = 178

    static func draw(_ c: CGContext, bounds: CGRect, details d: SessionDetails?, models: [ModelUsage], selectedIndex: Int, agent: CodingAgent) {
        var x = bounds.minX + 54
        let selected: ModelUsage? = models.isEmpty ? nil : models[min(selectedIndex, models.count - 1)]
        let accent = agent.accentColor

        guard selected != nil || d != nil else {
            text("No \(agent.displayName) session yet", NSFont.systemFont(ofSize: 12), .init(white: 1, alpha: 0.6),
                 at: NSPoint(x: x, y: bounds.midY - 8))
            return
        }

        func chip(_ label: String, width: CGFloat, highlight: Bool = false, value: (CGFloat) -> Void) {
            if highlight {
                c.saveGState()
                c.setFillColor(accent.copy(alpha: 0.14) ?? CGColor(gray: 1, alpha: 0.08))
                let bg = CGRect(x: x - 4, y: bounds.minY + 1, width: width - 8, height: bounds.height - 2)
                c.addPath(CGPath(roundedRect: bg, cornerWidth: 4, cornerHeight: 4, transform: nil))
                c.fillPath()
                c.restoreGState()
            }
            text(label, labelFont, NSColor(white: 1, alpha: highlight ? 0.72 : 0.45), at: NSPoint(x: x, y: bounds.minY + 1))
            value(x)
            c.setFillColor(CGColor(gray: 1, alpha: 0.15))
            c.fill(CGRect(x: x + width - 8, y: bounds.minY + 5, width: 1, height: bounds.height - 10))
            x += width
        }
        let vy = bounds.minY + 13

        // 1. Model chip (tap to cycle between models for this agent!)
        let modelTitle: String
        if models.count > 1 {
            modelTitle = "MODEL \(min(selectedIndex, models.count - 1) + 1)/\(models.count) ▸"
        } else {
            let eff = selected?.effort ?? d?.effort ?? ""
            modelTitle = eff.isEmpty ? "MODEL" : "MODEL · \(eff.uppercased())"
        }
        let modelName = selected?.displayName ?? d?.modelName ?? "—"
        chip(modelTitle, width: 124, highlight: models.count > 1) { x in
            text(modelName, valueFont, .white, at: NSPoint(x: x, y: vy), maxWidth: 112)
        }

        // 2. Context chip
        let ctxTok = selected?.latestContextTokens ?? d?.contextTokens ?? 0
        let ctxLim = selected?.contextLimit ?? d?.contextLimit ?? 1_000_000
        chip("CONTEXT", width: 108) { x in
            let pct = Double(ctxTok) / Double(max(1, ctxLim))
            gauge(c, x: x, y: vy + 5, pct: pct, width: 28, accent: accent)
            text("\(compactTokens(ctxTok))/\(compactTokens(ctxLim))", valueFont, .white,
                 at: NSPoint(x: x + 33, y: vy), maxWidth: 66)
        }

        // 3. 5H & Weekly usage with reset remaining
        chip("5H · WEEK (RESET)", width: 186) { x in
            if let s = selected, let five = s.fiveHourPct {
                gauge(c, x: x, y: vy + 5, pct: five / 100, width: 26, accent: accent)
                var str = "\(Int(five.rounded()))%"
                if let r = s.fiveHourResetEpoch { str += " ↻" + resetIn(r) }
                if let w = s.weekPct {
                    str += " · \(Int(w.rounded()))%"
                    if let wr = s.weekResetEpoch { str += " ↻" + resetIn(wr) }
                }
                text(str, valueFont, .white, at: NSPoint(x: x + 31, y: vy), maxWidth: 146)
            } else if let s = selected {
                let fiveReset = s.fiveHourOldest.map { resetIn($0.timeIntervalSince1970 + 5 * 3600) } ?? "—"
                let weekReset = s.weekOldest.map { resetIn($0.timeIntervalSince1970 + 7 * 86400) } ?? "—"
                let pct = min(1.0, Double(s.fiveHourTokens) / 5_000_000.0)
                gauge(c, x: x, y: vy + 5, pct: pct, width: 24, accent: accent)
                let str = "\(compactTokens(s.fiveHourTokens)) ↻\(fiveReset) · \(compactTokens(s.weekTokens)) ↻\(weekReset)"
                text(str, valueFont, .white, at: NSPoint(x: x + 29, y: vy), maxWidth: 148)
            } else if let d {
                text(compactTokens(d.outputTokens) + " out", valueFont, .white, at: NSPoint(x: x, y: vy))
            }
        }

        // 4. Session / prompts chip
        chip("SESSION", width: bounds.maxX - x) { x in
            var parts: [String] = []
            if let d, !d.project.isEmpty, selectedIndex == 0 {
                parts.append(d.project)
            } else if let s = selected, s.prompts > 0 {
                parts.append("\(s.prompts)p")
            }
            if let d, let st = d.startedAt, selectedIndex == 0 {
                let m = Int(Date().timeIntervalSince(st) / 60)
                parts.append(m >= 60 ? "\(m / 60)h\(m % 60)m" : "\(m)m")
            } else if let s = selected {
                let age = max(0, Int(Date().timeIntervalSince(s.lastUsed) / 60))
                parts.append(age < 1 ? "now" : (age >= 60 ? "\(age / 60)h" : "\(age)m"))
            }
            if parts.isEmpty { parts.append("Active") }
            text(parts.joined(separator: " · "), valueFont, .white, at: NSPoint(x: x, y: vy), maxWidth: bounds.maxX - x - 4)
        }
    }

    private static func resetIn(_ epoch: Double) -> String {
        let s = max(0, epoch - Date().timeIntervalSince1970)
        if s >= 86400 {
            let d = Int(s / 86400)
            let h = Int(s.truncatingRemainder(dividingBy: 86400) / 3600)
            return h > 0 ? "\(d)d\(h)h" : "\(d)d"
        }
        if s >= 3600 {
            return "\(Int(s / 3600))h\(Int(s.truncatingRemainder(dividingBy: 3600) / 60))m"
        }
        return "\(Int(s / 60))m"
    }

    static func gauge(_ c: CGContext, x: CGFloat, y: CGFloat, pct: Double, width w: CGFloat = 32, accent: CGColor = CodingAgent.gemini.accentColor) {
        let h: CGFloat = 6
        c.setFillColor(CGColor(gray: 1, alpha: 0.18))
        c.fill(CGRect(x: x, y: y, width: w, height: h))
        let p = min(1, max(0, pct))
        let color: CGColor = p < 0.6 ? accent
            : p < 0.85 ? CGColor(srgbRed: 0.95, green: 0.76, blue: 0.31, alpha: 1)
            : CGColor(srgbRed: 0.91, green: 0.40, blue: 0.36, alpha: 1)
        c.setFillColor(color)
        c.fill(CGRect(x: x, y: y, width: max(1, w * CGFloat(p)), height: h))
    }

    private static func text(_ s: String, _ f: NSFont, _ col: NSColor, at p: NSPoint, maxWidth: CGFloat = .greatestFiniteMagnitude) {
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        let a = NSAttributedString(string: s, attributes: [.font: f, .foregroundColor: col, .paragraphStyle: para])
        if maxWidth < .greatestFiniteMagnitude {
            a.draw(with: NSRect(x: p.x, y: p.y, width: maxWidth, height: f.pointSize + 5), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        } else {
            a.draw(at: p)
        }
    }
}
