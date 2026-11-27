import Cocoa
import QuartzCore
import SQLite3

// MARK: - Private Touch Bar API (the same calls Pock / MTMR use to own the Touch Bar globally)

enum PrivateTouchBar {
    private static let dfr = dlopen("/System/Library/PrivateFrameworks/DFRFoundation.framework/DFRFoundation", RTLD_NOW)

    static func setControlStripPresence(_ id: NSTouchBarItem.Identifier, _ on: Bool) {
        guard let sym = dlsym(dfr, "DFRElementSetControlStripPresenceForIdentifier") else { return }
        typealias F = @convention(c) (CFString, Bool) -> Void
        unsafeBitCast(sym, to: F.self)(id.rawValue as CFString, on)
    }

    static func showCloseBox(_ on: Bool) {
        guard let sym = dlsym(dfr, "DFRSystemModalShowsCloseBoxWhenFrontMost") else { return }
        typealias F = @convention(c) (Bool) -> Void
        unsafeBitCast(sym, to: F.self)(on)
    }

    static func addSystemTrayItem(_ item: NSTouchBarItem) {
        let sel = NSSelectorFromString("addSystemTrayItem:")
        guard let m = class_getClassMethod(NSTouchBarItem.self, sel) else { return }
        typealias F = @convention(c) (AnyClass, Selector, NSTouchBarItem) -> Void
        unsafeBitCast(method_getImplementation(m), to: F.self)(NSTouchBarItem.self, sel, item)
    }

    static func present(_ bar: NSTouchBar, trayId: NSTouchBarItem.Identifier) {
        let sel = NSSelectorFromString("presentSystemModalTouchBar:systemTrayItemIdentifier:")
        guard let m = class_getClassMethod(NSTouchBar.self, sel) else { return }
        typealias F = @convention(c) (AnyClass, Selector, NSTouchBar, NSString) -> Void
        unsafeBitCast(method_getImplementation(m), to: F.self)(NSTouchBar.self, sel, bar, trayId.rawValue as NSString)
    }

    static func minimize(_ bar: NSTouchBar) {
        let sel = NSSelectorFromString("minimizeSystemModalTouchBar:")
        guard let m = class_getClassMethod(NSTouchBar.self, sel) else { return }
        typealias F = @convention(c) (AnyClass, Selector, NSTouchBar) -> Void
        unsafeBitCast(method_getImplementation(m), to: F.self)(NSTouchBar.self, sel, bar)
    }
}

// MARK: - Status model (reads the files the Antigravity hook writes)

final class StatusModel {
    struct Session {
        var id: String
        var state: String
        var since: Double
        var workStart: Double
        var updated: Double
        var tool: String
        var agent: CodingAgent = .gemini
        var isT3Code: Bool = false
    }

    static let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/antigravitybar/sessions")
    static let claudeDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/claudebar/sessions")
    static let doneHold: Double = 60         // wave the flag this long, then go back to idle
    static let staleWorking: Double = 20 * 60
    static let greetingHold: Double = 20     // show local-time greeting for 20s
    static let idleGreetAfter: Double = 15 * 60
    static let greetingCooldown: Double = 30 * 60

    private(set) var mood: Mood = .idle
    private(set) var activeAgent: CodingAgent = .gemini
    private(set) var animStart = CACurrentMediaTime()
    private(set) var sessions: [Session] = []
    private var lastPoll = 0.0
    private var preview: (mood: Mood, until: Double)?
    private var greetingUntil = 0.0
    private var lastGreetingAt = 0.0
    private var lastGreetingPeriod = -1
    private var lastActivityAt = CACurrentMediaTime()
    private var initializedAgent = false
    let envScanner = AgentEnvironmentScanner()
    var onMoodChange: ((Mood) -> Void)?
    var onAgentChange: ((CodingAgent) -> Void)?
    var onGreet: (() -> Void)?

    var detectionMode: DetectionMode = {
        if let raw = UserDefaults.standard.string(forKey: "detectionMode"), let m = DetectionMode(rawValue: raw) { return m }
        return .auto
    }() {
        didSet {
            UserDefaults.standard.set(detectionMode.rawValue, forKey: "detectionMode")
            lastPoll = 0
            detailCache = nil
            selectedModelIndex = 0
        }
    }

    var customDetectionSources: Set<DetectionSource> = {
        if let arr = UserDefaults.standard.stringArray(forKey: "customDetectionSources") {
            return Set(arr.compactMap(DetectionSource.init(rawValue:)))
        }
        return Set(DetectionSource.allCases)
    }() {
        didSet {
            UserDefaults.standard.set(customDetectionSources.map(\.rawValue), forKey: "customDetectionSources")
            lastPoll = 0
            detailCache = nil
            selectedModelIndex = 0
        }
    }

    var activeDetectionSources: Set<DetectionSource> {
        envScanner.activeSources(mode: detectionMode, custom: customDetectionSources)
    }

    func tick() {
        let now = CACurrentMediaTime()
        guard now - lastPoll >= 0.4 else { return }
        lastPoll = now
        let enabled = activeDetectionSources
        sessions = Self.readSessions(enabled: enabled, aiderPids: envScanner.runningAiderPIDs)
        var m = computeMood()
        if let p = preview {
            if now < p.until { m = p.mood } else { preview = nil }
        }
        setMood(m)
        if let a = focusSession?.agent {
            initializedAgent = true
            if a != activeAgent {
                activeAgent = a
                selectedModelIndex = 0
                detailCache = nil
                onAgentChange?(a)
            }
        } else if !initializedAgent {
            initializedAgent = true
            if let recent = usageScanner.models(for: nil, sources: enabled).first,
               let a = CodingAgent(provider: recent.provider),
               a != activeAgent {
                activeAgent = a
                selectedModelIndex = 0
                detailCache = nil
                onAgentChange?(a)
            } else if let runningFirst = DetectionSource.allCases.first(where: { enabled.contains($0) && envScanner.running.contains($0) }),
                      runningFirst.primaryAgent != activeAgent {
                activeAgent = runningFirst.primaryAgent
                selectedModelIndex = 0
                detailCache = nil
                onAgentChange?(activeAgent)
            }
        }
        if m != .idle {
            lastActivityAt = now
            greetingUntil = 0
        } else if preview == nil, now >= greetingUntil {
            let period = Self.timePeriod()
            let periodChanged = lastGreetingPeriod != -1 && period != lastGreetingPeriod
            let idleLongEnough = now - lastActivityAt >= Self.idleGreetAfter && now - lastGreetingAt >= Self.greetingCooldown
            if periodChanged || idleLongEnough {
                triggerGreeting()
            }
        }
    }

    func noteActivity() {
        lastActivityAt = CACurrentMediaTime()
        greetingUntil = 0
    }

    func triggerGreeting(duration: Double = StatusModel.greetingHold) {
        let now = CACurrentMediaTime()
        greetingUntil = now + duration
        lastGreetingAt = now
        lastGreetingPeriod = Self.timePeriod()
        onGreet?()
    }

    private static func timePeriod(for date: Date = Date()) -> Int {
        let h = Calendar.current.component(.hour, from: date)
        if h >= 5 && h < 12 { return 0 }   // morning
        if h >= 12 && h < 17 { return 1 }  // afternoon
        if h >= 17 && h < 22 { return 2 }  // evening
        return 3                           // late night
    }

    static func localGreeting(for date: Date = Date()) -> (title: String, subtitle: String) {
        switch timePeriod(for: date) {
        case 0: return ("Good morning!", "Ready to build something?")
        case 1: return ("Good afternoon!", "What are we working on?")
        case 2: return ("Good evening!", "Ready when you are")
        default: return ("Good night!", "Late night coding? Ready when you are")
        }
    }

    func startPreview(_ m: Mood) {
        preview = (m, CACurrentMediaTime() + (m == .done ? 20 : 12))
        mood = m == .idle ? .working : .idle   // force a change so the animation restarts
        lastPoll = 0
        tick()
    }

    private func setMood(_ m: Mood) {
        guard m != mood else { return }
        mood = m
        animStart = CACurrentMediaTime()
        onMoodChange?(m)
    }

    private static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let isoBasic: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    private static var transcriptSessionCache: [String: (mtime: Date, size: Int, session: Session)] = [:]
    private static var t3Cache: [String: (stamp: Double, sessions: [Session])] = [:]

    private static func parseISODate(_ s: String?) -> Double? {
        guard let s else { return nil }
        return (isoFractional.date(from: s) ?? isoBasic.date(from: s))?.timeIntervalSince1970
    }

    private static func readSessions(enabled: Set<DetectionSource>, aiderPids: [pid_t]) -> [Session] {
        let fm = FileManager.default
        let now = Date().timeIntervalSince1970
        var byId: [String: Session] = [:]

        // 1. Sessions written by hooks (Antigravity & Claude Code)
        var hookDirs: [(URL, CodingAgent)] = []
        if enabled.contains(.antigravity) { hookDirs.append((dir, .gemini)) }
        if enabled.contains(.claudeCode) { hookDirs.append((claudeDir, .claude)) }
        for (hookDir, agent) in hookDirs {
            if let files = try? fm.contentsOfDirectory(atPath: hookDir.path) {
                for f in files where !f.hasPrefix(".") {
                    let url = hookDir.appendingPathComponent(f)
                    guard let s = try? String(contentsOf: url, encoding: .utf8) else { continue }
                    let parts = s.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ", maxSplits: 4).map(String.init)
                    guard parts.count >= 4, let since = Double(parts[1]), let ws = Double(parts[2]), let up = Double(parts[3]) else { continue }
                    if now - up > 12 * 3600 { try? fm.removeItem(at: url); continue }
                    byId[f] = Session(id: f, state: parts[0], since: since, workStart: ws, updated: up, tool: parts.count > 4 ? parts[4] : "", agent: agent)
                }
            }
        }

        // 2. Live activity directly from transcripts (Antigravity, Claude Code, OpenAI Codex, Cursor)
        for s in readTranscriptSessions(now: now, enabled: enabled) {
            if let existing = byId[s.id], existing.updated >= s.updated { continue }
            byId[s.id] = s
        }

        // 3. Live activity from T3 Code (orchestrating Claude Code, Codex, Gemini, etc.)
        if enabled.contains(.t3Code) {
            for s in readT3CodeSessions(now: now) {
                if let existing = byId[s.id], existing.updated >= s.updated { continue }
                byId[s.id] = s
            }
        }

        // 4. OpenCode CLI (SQLite ~/.local/share/opencode/opencode.db)
        if enabled.contains(.openCode) {
            for s in readOpenCodeSessions(now: now) {
                if let existing = byId[s.id], existing.updated >= s.updated { continue }
                byId[s.id] = s
            }
        }

        // 5. Windsurf IDE Cascade activity
        if enabled.contains(.windsurf) {
            for s in readWindsurfSessions(now: now) {
                if let existing = byId[s.id], existing.updated >= s.updated { continue }
                byId[s.id] = s
            }
        }

        // 6. Aider CLI active terminal sessions
        if enabled.contains(.aider) {
            for s in readAiderSessions(now: now, pids: aiderPids) {
                if let existing = byId[s.id], existing.updated >= s.updated { continue }
                byId[s.id] = s
            }
        }

        return Array(byId.values)
    }

    private static func readTranscriptSessions(now: Double, enabled: Set<DetectionSource>) -> [Session] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        var out: [Session] = []

        // A. Gemini Antigravity transcripts
        if enabled.contains(.antigravity) {
            let gemini = home.appendingPathComponent(".gemini")
            for product in ["antigravity-cli", "antigravity", "antigravity-ide"] {
                let brain = gemini.appendingPathComponent("\(product)/brain")
                guard let convs = try? fm.contentsOfDirectory(at: brain, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) else { continue }
                for conv in convs {
                    let tURL = conv.appendingPathComponent(".system_generated/logs/transcript.jsonl")
                    guard let vals = try? tURL.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                          let mtime = vals.contentModificationDate,
                          let fileSize = vals.fileSize else { continue }
                    let mtimeEpoch = mtime.timeIntervalSince1970
                    guard now - mtimeEpoch < 600 else { continue }

                    let key = tURL.path
                    if let cached = transcriptSessionCache[key], cached.mtime == mtime, cached.size == fileSize {
                        var s = cached.session
                        if s.state == "working" && now - mtimeEpoch > 180 { s.state = "idle" }
                        if s.state == "waiting" && now - mtimeEpoch > 600 { s.state = "idle" }
                        out.append(s)
                        continue
                    }

                    guard let lines = readTailLines(path: key, fileSize: fileSize) else { continue }
                    var lastObj: [String: Any]?
                    var lastUserStart: Double = mtimeEpoch
                    for line in lines where !line.isEmpty {
                        guard let obj = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { continue }
                        lastObj = obj
                        if (obj["type"] as? String) == "USER_INPUT", let ts = parseISODate(obj["created_at"] as? String) {
                            lastUserStart = ts
                        }
                    }
                    guard let obj = lastObj, let type = obj["type"] as? String else { continue }

                    var state = "idle"
                    var tool = ""
                    let since = parseISODate(obj["created_at"] as? String) ?? mtimeEpoch

                    switch type {
                    case "USER_INPUT":
                        state = (now - mtimeEpoch < 120) ? "working" : "idle"
                    case "PLANNER_RESPONSE":
                        if let calls = obj["tool_calls"] as? [[String: Any]], !calls.isEmpty {
                            tool = (calls.last?["name"] as? String) ?? ""
                            if tool == "ask_question" || tool == "notify_user" {
                                state = "waiting"
                            } else if now - mtimeEpoch < 180 {
                                state = "working"
                            }
                        } else {
                            state = "done"
                        }
                    case "GENERIC":
                        state = (now - mtimeEpoch < 120) ? "working" : "idle"
                    default:
                        state = "idle"
                    }

                    let sess = Session(id: conv.lastPathComponent, state: state, since: state == "done" ? mtimeEpoch : since, workStart: lastUserStart, updated: mtimeEpoch, tool: tool, agent: .gemini)
                    transcriptSessionCache[key] = (mtime, fileSize, sess)
                    out.append(sess)
                }
            }
        }

        // B. Claude Code transcripts (~/.claude/projects/*/*.jsonl)
        if enabled.contains(.claudeCode) {
            let claudeProjects = home.appendingPathComponent(".claude/projects")
            if let projs = try? fm.contentsOfDirectory(at: claudeProjects, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) {
                for proj in projs {
                    guard let items = try? fm.contentsOfDirectory(at: proj, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey], options: .skipsHiddenFiles) else { continue }
                    for item in items where item.pathExtension == "jsonl" {
                        guard let vals = try? item.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                              let mtime = vals.contentModificationDate,
                              let fileSize = vals.fileSize else { continue }
                        let mtimeEpoch = mtime.timeIntervalSince1970
                        guard now - mtimeEpoch < 600 else { continue }
                        let key = item.path
                        if let cached = transcriptSessionCache[key], cached.mtime == mtime, cached.size == fileSize {
                            var s = cached.session
                            if s.state == "working" && now - mtimeEpoch > 180 { s.state = "idle" }
                            out.append(s)
                            continue
                        }
                        guard let lines = readTailLines(path: key, fileSize: fileSize) else { continue }
                        var lastObj: [String: Any]?
                        var lastUserStart: Double = mtimeEpoch
                        for line in lines where !line.isEmpty {
                            guard let obj = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { continue }
                            if (obj["isSidechain"] as? Bool) == true { continue }
                            let t = obj["type"] as? String
                            if t == "user" || t == "assistant" { lastObj = obj }
                            if t == "user", let msg = obj["message"] as? [String: Any], msg["content"] is String,
                               let ts = parseISODate(obj["timestamp"] as? String) {
                                lastUserStart = ts
                            }
                        }
                        guard let obj = lastObj, let type = obj["type"] as? String else { continue }
                        var state = "idle"
                        var tool = ""
                        if type == "user" {
                            state = (now - mtimeEpoch < 120) ? "working" : "idle"
                        } else if type == "assistant", let msg = obj["message"] as? [String: Any] {
                            if let arr = msg["content"] as? [[String: Any]],
                               let toolUse = arr.last(where: { ($0["type"] as? String) == "tool_use" }) {
                                tool = (toolUse["name"] as? String) ?? ""
                                state = (now - mtimeEpoch < 180) ? "working" : "idle"
                            } else {
                                state = "done"
                            }
                        }
                        let sid = item.deletingPathExtension().lastPathComponent
                        let sess = Session(id: sid, state: state, since: mtimeEpoch, workStart: lastUserStart, updated: mtimeEpoch, tool: tool, agent: .claude)
                        transcriptSessionCache[key] = (mtime, fileSize, sess)
                        out.append(sess)
                    }
                }
            }
        }

        // C. OpenAI Codex CLI transcripts (~/.codex/sessions/**/rollout-*.jsonl)
        if enabled.contains(.codex) {
            let codexSessions = home.appendingPathComponent(".codex/sessions")
            if let en = fm.enumerator(at: codexSessions, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey], options: [.skipsHiddenFiles]) {
                for case let item as URL in en where item.pathExtension == "jsonl" {
                    guard let vals = try? item.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                          let mtime = vals.contentModificationDate,
                          let fileSize = vals.fileSize else { continue }
                    let mtimeEpoch = mtime.timeIntervalSince1970
                    guard now - mtimeEpoch < 600 else { continue }
                    let key = item.path
                    if let cached = transcriptSessionCache[key], cached.mtime == mtime, cached.size == fileSize {
                        var s = cached.session
                        if s.state == "working" && now - mtimeEpoch > 180 { s.state = "idle" }
                        out.append(s)
                        continue
                    }
                    guard let lines = readTailLines(path: key, fileSize: fileSize) else { continue }
                    var state = "idle"
                    var tool = ""
                    var lastUserStart: Double = mtimeEpoch
                    for line in lines where !line.isEmpty {
                        guard let obj = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { continue }
                        let type = obj["type"] as? String
                        let payload = obj["payload"] as? [String: Any] ?? [:]
                        let ptype = payload["type"] as? String
                        if (type == "event_msg" && (ptype == "user_message" || ptype == "task_started" || ptype == "turn_started")) ||
                           (type == "response_item" && ptype == "message" && (payload["role"] as? String) == "user") {
                            if let ts = parseISODate(obj["timestamp"] as? String) { lastUserStart = ts }
                            state = (now - mtimeEpoch < 120) ? "working" : "idle"
                            tool = ""
                        } else if type == "response_item", (ptype == "function_call" || ptype == "custom_tool_call") {
                            tool = (payload["name"] as? String) ?? ""
                            state = (now - mtimeEpoch < 180) ? "working" : "idle"
                        } else if (type == "response_item" && (ptype == "function_call_output" || ptype == "custom_tool_call_output" || ptype == "reasoning")) ||
                                  (type == "event_msg" && ptype == "item_completed") {
                            tool = ""
                            state = (now - mtimeEpoch < 120) ? "working" : "idle"
                        } else if (type == "event_msg" && (ptype == "agent_message" || ptype == "task_complete" || ptype == "turn_complete")) ||
                                  (type == "response_item" && ptype == "message" && (payload["role"] as? String) == "assistant") {
                            tool = ""
                            state = "done"
                        } else if type == "event_msg" && ptype == "turn_aborted" {
                            tool = ""
                            state = "idle"
                        }
                    }
                    let sid = item.deletingPathExtension().lastPathComponent
                    let sess = Session(id: sid, state: state, since: mtimeEpoch, workStart: lastUserStart, updated: mtimeEpoch, tool: tool, agent: .codex)
                    transcriptSessionCache[key] = (mtime, fileSize, sess)
                    out.append(sess)
                }
            }
        }

        // D. Cursor agent transcripts (~/.cursor/projects/*/agent-transcripts/**/*.jsonl)
        if enabled.contains(.cursor) {
            let cursorProjects = home.appendingPathComponent(".cursor/projects")
            if let projs = try? fm.contentsOfDirectory(at: cursorProjects, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) {
                for proj in projs {
                    let tDir = proj.appendingPathComponent("agent-transcripts")
                    guard let en = fm.enumerator(at: tDir, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey], options: [.skipsHiddenFiles]) else { continue }
                    for case let item as URL in en where item.pathExtension == "jsonl" {
                        guard let vals = try? item.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                              let mtime = vals.contentModificationDate,
                              let fileSize = vals.fileSize else { continue }
                        let mtimeEpoch = mtime.timeIntervalSince1970
                        guard now - mtimeEpoch < 600 else { continue }
                        let key = item.path
                        if let cached = transcriptSessionCache[key], cached.mtime == mtime, cached.size == fileSize {
                            var s = cached.session
                            if s.state == "working" && now - mtimeEpoch > 180 { s.state = "idle" }
                            out.append(s)
                            continue
                        }
                        guard let lines = readTailLines(path: key, fileSize: fileSize) else { continue }
                        var lastRole = ""
                        var tool = ""
                        for line in lines where !line.isEmpty {
                            guard let obj = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { continue }
                            if let role = obj["role"] as? String {
                                lastRole = role
                                tool = ""
                                if role == "assistant",
                                   let msg = obj["message"] as? [String: Any],
                                   let arr = msg["content"] as? [[String: Any]],
                                   let tu = arr.last(where: { ($0["type"] as? String) == "tool_use" || ($0["type"] as? String) == "tool-call" }) {
                                    tool = (tu["name"] as? String) ?? (tu["toolName"] as? String) ?? ""
                                }
                            }
                        }
                        var state = "idle"
                        if lastRole == "user" || !tool.isEmpty {
                            state = (now - mtimeEpoch < 150) ? "working" : "idle"
                        } else if lastRole == "assistant" {
                            state = (now - mtimeEpoch < Self.doneHold) ? "done" : "idle"
                        }
                        let sid = "cursor:" + item.deletingPathExtension().lastPathComponent
                        let sess = Session(id: sid, state: state, since: mtimeEpoch, workStart: mtimeEpoch, updated: mtimeEpoch, tool: tool, agent: .cursor)
                        transcriptSessionCache[key] = (mtime, fileSize, sess)
                        out.append(sess)
                    }
                }
            }
        }

        return out
    }

    // MARK: T3 Code SQLite & IndexedDB reader (~/.t3/userdata/statev2.sqlite + t3code-v2 IndexedDB)

    private static func agentFromT3Provider(_ raw: String) -> CodingAgent {
        let s = raw.lowercased()
        if s.contains("claude") || s.contains("anthropic") { return .claude }
        if s.contains("codex") || s.contains("openai") || s.contains("gpt") { return .codex }
        if s.contains("gemini") || s.contains("antigravity") || s.contains("neon") { return .gemini }
        return .claude
    }

    private static func parseT3Timestamp(_ raw: String?) -> Double? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        if let num = Double(raw) {
            return num > 10_000_000_000 ? num / 1000.0 : num
        }
        return parseISODate(raw)
    }

    private static func sqliteTables(_ db: OpaquePointer) -> Set<String> {
        var tables: Set<String> = []
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT name FROM sqlite_master WHERE type='table'", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let c = sqlite3_column_text(stmt, 0) { tables.insert(String(cString: c)) }
            }
        }
        sqlite3_finalize(stmt)
        return tables
    }

    private static func sqliteColumns(_ db: OpaquePointer, table: String) -> Set<String> {
        var cols: Set<String> = []
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "PRAGMA table_info(\(table))", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let c = sqlite3_column_text(stmt, 1) { cols.insert(String(cString: c)) }
            }
        }
        sqlite3_finalize(stmt)
        return cols
    }

    private static func colString(_ stmt: OpaquePointer?, _ idx: Int32) -> String {
        guard let c = sqlite3_column_text(stmt, idx) else { return "" }
        return String(cString: c)
    }

    private static func isT3RunningStatus(_ raw: String) -> Bool {
        let s = raw.lowercased()
        return s == "running" || s == "working" || s == "streaming" || s == "in_progress"
            || s == "pending" || s == "queued" || s == "starting"
    }

    private static func isT3DoneStatus(_ raw: String) -> Bool {
        let s = raw.lowercased()
        return s == "ready" || s == "completed" || s == "done" || s == "succeeded"
    }

    private static func isT3WaitingStatus(_ raw: String) -> Bool {
        let s = raw.lowercased()
        return s == "waiting" || s.contains("approval") || s.contains("input")
    }

    private static func readT3CodeSessions(now: Double) -> [Session] {
        var byId: [String: Session] = [:]
        for s in readT3CodeSQLiteSessions(now: now) {
            byId[s.id] = s
        }
        for s in readT3CodeIndexedDBSessions(now: now) {
            if let existing = byId[s.id], existing.updated > s.updated { continue }
            byId[s.id] = s
        }
        return Array(byId.values)
    }

    private static func readT3CodeSQLiteSessions(now: Double) -> [Session] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let candidates = [
            home.appendingPathComponent(".t3/userdata/statev2.sqlite"),
            home.appendingPathComponent(".t3/userdata/state.sqlite"),
            home.appendingPathComponent("Library/Application Support/T3 Code/userdata/statev2.sqlite"),
            home.appendingPathComponent("Library/Application Support/T3 Code/userdata/state.sqlite"),
            home.appendingPathComponent("Library/Application Support/t3-code/userdata/statev2.sqlite"),
            home.appendingPathComponent("Library/Application Support/t3-code/userdata/state.sqlite"),
        ]

        var out: [Session] = []
        for url in candidates where fm.fileExists(atPath: url.path) {
            // Check both main DB and -wal mtime/size so WAL writes trigger immediate refresh
            let walURL = URL(fileURLWithPath: url.path + "-wal")
            let dbVals = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let walVals = try? walURL.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let mtime = max(
                dbVals?.contentModificationDate?.timeIntervalSince1970 ?? 0,
                walVals?.contentModificationDate?.timeIntervalSince1970 ?? 0
            )
            guard now - mtime < 600 else { continue }
            let stamp = mtime + Double((dbVals?.fileSize ?? 0) + (walVals?.fileSize ?? 0)) * 1e-9

            if let cached = t3Cache[url.path], cached.stamp == stamp {
                for var s in cached.sessions {
                    if s.state == "working" && now - s.updated > 300 { s.state = "idle" }
                    if s.state == "waiting" && now - s.updated > 600 { s.state = "idle" }
                    if now - s.updated < 600 { out.append(s) }
                }
                continue
            }

            var db: OpaquePointer?
            guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
                  let db else {
                if let db { sqlite3_close(db) }
                continue
            }
            defer { sqlite3_close(db) }
            sqlite3_busy_timeout(db, 50)

            let tables = sqliteTables(db)
            var found: [Session] = []

            // 1. T3 Code v2 orchestration tables (statev2.sqlite also keeps empty legacy v1 tables, so check v2 first)
            if tables.contains("orchestration_v2_projection_runs") {
                found.append(contentsOf: queryT3V2Sessions(db: db, tables: tables, now: now, mtime: mtime))
            }

            // 2. Fallback: legacy v1 projection_thread_sessions
            if found.isEmpty, tables.contains("projection_thread_sessions") {
                found.append(contentsOf: queryT3V1Sessions(db: db, tables: tables, now: now, mtime: mtime))
            }

            t3Cache[url.path] = (stamp, found)
            out.append(contentsOf: found)
            break  // prefer statev2.sqlite over legacy state.sqlite when found
        }
        return out
    }

    private static func queryT3V2Sessions(db: OpaquePointer, tables: Set<String>, now: Double, mtime: Double) -> [Session] {
        let rCols = sqliteColumns(db, table: "orchestration_v2_projection_runs")
        guard rCols.contains("thread_id"), rCols.contains("status") else { return [] }

        let hasThreads = tables.contains("orchestration_v2_projection_threads")
        let hasSessions = tables.contains("orchestration_v2_projection_provider_sessions")
        let hasRequests = tables.contains("orchestration_v2_projection_runtime_requests")

        let sCols = hasSessions ? sqliteColumns(db, table: "orchestration_v2_projection_provider_sessions") : []
        let hasProviderInstance = rCols.contains("provider_instance_id")
        let hasRequestedAt = rCols.contains("requested_at")
        let hasCompletedAt = rCols.contains("completed_at")
        let hasOrdinal = rCols.contains("ordinal")

        let latestRunsCTE = """
        WITH latest_runs AS (
            SELECT r1.*
            FROM orchestration_v2_projection_runs r1
            WHERE r1.\(hasOrdinal ? "ordinal" : "rowid") = (
                SELECT MAX(r2.\(hasOrdinal ? "ordinal" : "rowid"))
                FROM orchestration_v2_projection_runs r2
                WHERE r2.thread_id = r1.thread_id
            )
        )
        """

        let sql = """
        \(latestRunsCTE)
        SELECT
            r.thread_id,
            COALESCE(r.status, ''),
            COALESCE(r.provider, ''),
            \(hasProviderInstance ? "COALESCE(r.provider_instance_id, '')" : "''"),
            \(hasRequestedAt ? "COALESCE(CAST(r.requested_at AS TEXT), '')" : "''"),
            \(hasCompletedAt ? "COALESCE(CAST(r.completed_at AS TEXT), '')" : "''"),
            \(hasSessions && sCols.contains("model") ? "COALESCE((SELECT ps.model FROM orchestration_v2_projection_provider_sessions ps WHERE ps.thread_id = r.thread_id ORDER BY ps.updated_at DESC LIMIT 1), '')" : "''"),
            \(hasSessions && sCols.contains("status") ? "COALESCE((SELECT ps.status FROM orchestration_v2_projection_provider_sessions ps WHERE ps.thread_id = r.thread_id ORDER BY ps.updated_at DESC LIMIT 1), '')" : "''"),
            \(hasRequests ? "(SELECT COUNT(*) FROM orchestration_v2_projection_runtime_requests rr WHERE rr.thread_id = r.thread_id AND rr.resolved_at IS NULL AND lower(rr.status) IN ('pending', 'waiting', 'open'))" : "0"),
            \(hasThreads ? "COALESCE((SELECT CAST(t.updated_at AS TEXT) FROM orchestration_v2_projection_threads t WHERE t.thread_id = r.thread_id), '')" : "''")
        FROM latest_runs r
        """

        var found: [Session] = []
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                let tid = colString(stmt, 0)
                guard !tid.isEmpty else { continue }
                let runStatus = colString(stmt, 1).lowercased()
                let provider = colString(stmt, 2)
                let providerInstance = colString(stmt, 3)
                let requestedAt = parseT3Timestamp(colString(stmt, 4))
                let completedAt = parseT3Timestamp(colString(stmt, 5))
                let model = colString(stmt, 6)
                let sessStatus = colString(stmt, 7).lowercased()
                let pendingReq = Int(sqlite3_column_int(stmt, 8))
                let threadUpdated = parseT3Timestamp(colString(stmt, 9))

                let updated = max(completedAt ?? 0, requestedAt ?? 0, threadUpdated ?? 0)
                let effectiveUpdated = updated > 0 ? updated : mtime
                guard now - effectiveUpdated < 600 else { continue }

                let providerHint = [model, providerInstance, provider].first(where: { !$0.isEmpty }) ?? ""
                let agent = agentFromT3Provider(providerHint)

                let state: String
                if pendingReq > 0 || isT3WaitingStatus(runStatus) || isT3WaitingStatus(sessStatus) {
                    state = "waiting"
                } else if isT3RunningStatus(runStatus) || isT3RunningStatus(sessStatus) {
                    state = (now - effectiveUpdated < 300) ? "working" : "idle"
                } else if isT3DoneStatus(runStatus) {
                    let doneAt = completedAt ?? effectiveUpdated
                    state = (now - doneAt < Self.doneHold) ? "done" : "idle"
                } else {
                    state = "idle"
                }

                let workStart = requestedAt ?? effectiveUpdated
                let since = (state == "done") ? (completedAt ?? effectiveUpdated) : workStart
                found.append(Session(
                    id: "t3:\(tid)",
                    state: state,
                    since: since,
                    workStart: workStart,
                    updated: effectiveUpdated,
                    tool: "",
                    agent: agent,
                    isT3Code: true
                ))
            }
        }
        sqlite3_finalize(stmt)
        return found
    }

    private static func queryT3V1Sessions(db: OpaquePointer, tables: Set<String>, now: Double, mtime: Double) -> [Session] {
        let sessionTable = "projection_thread_sessions"
        let sCols = sqliteColumns(db, table: sessionTable)
        guard sCols.contains("thread_id"), sCols.contains("status") else { return [] }

        let threadTable = tables.contains("projection_threads") ? "projection_threads" : nil
        let tCols = threadTable.map { sqliteColumns(db, table: $0) } ?? []

        let hasProvider = sCols.contains("provider_name")
        let hasUpdated = sCols.contains("updated_at")
        let hasActiveTurn = sCols.contains("active_turn_id")
        let joinThreads = threadTable != nil && tCols.contains("thread_id")
        let hasModelSel = joinThreads && tCols.contains("model_selection_json")
        let hasPendingApp = joinThreads && tCols.contains("pending_approval_count")
        let hasPendingInput = joinThreads && tCols.contains("pending_user_input_count")
        let hasThreadUpdated = joinThreads && tCols.contains("updated_at")

        let sql = """
        SELECT
            s.thread_id,
            s.status,
            \(hasProvider ? "COALESCE(s.provider_name, '')" : "''"),
            \(hasUpdated ? "COALESCE(CAST(s.updated_at AS TEXT), '')" : (hasThreadUpdated ? "COALESCE(CAST(t.updated_at AS TEXT), '')" : "''")),
            \(hasActiveTurn ? "COALESCE(s.active_turn_id, '')" : "''"),
            \(hasModelSel ? "COALESCE(t.model_selection_json, '')" : "''"),
            \(hasPendingApp ? "COALESCE(t.pending_approval_count, 0)" : "0"),
            \(hasPendingInput ? "COALESCE(t.pending_user_input_count, 0)" : "0")
        FROM \(sessionTable) s
        \(joinThreads ? "LEFT JOIN \(threadTable!) t ON t.thread_id = s.thread_id" : "")
        """

        var found: [Session] = []
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                let tid = colString(stmt, 0)
                guard !tid.isEmpty else { continue }
                let rawStatus = colString(stmt, 1).lowercased()
                let provider = colString(stmt, 2)
                let updatedStr = colString(stmt, 3)
                let activeTurn = colString(stmt, 4)
                let modelSel = colString(stmt, 5)
                let pendingApp = Int(sqlite3_column_int(stmt, 6))
                let pendingInput = Int(sqlite3_column_int(stmt, 7))

                let updated = parseT3Timestamp(updatedStr) ?? mtime
                guard now - updated < 600 else { continue }

                let agent = agentFromT3Provider(provider.isEmpty ? modelSel : provider)
                let state: String
                if pendingApp > 0 || pendingInput > 0 || isT3WaitingStatus(rawStatus) {
                    state = "waiting"
                } else if isT3RunningStatus(rawStatus) || !activeTurn.isEmpty {
                    state = (now - updated < 180) ? "working" : "idle"
                } else if isT3DoneStatus(rawStatus) {
                    state = (now - updated < Self.doneHold) ? "done" : "idle"
                } else {
                    state = "idle"
                }

                found.append(Session(
                    id: "t3:\(tid)",
                    state: state,
                    since: updated,
                    workStart: updated,
                    updated: updated,
                    tool: "",
                    agent: agent,
                    isT3Code: true
                ))
            }
        }
        sqlite3_finalize(stmt)
        return found
    }

    // MARK: T3 Code Electron IndexedDB LevelDB WAL reader (captures remote/paired & local v2 environments)

    private static func readT3CodeIndexedDBSessions(now: Double) -> [Session] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let dirs = [
            home.appendingPathComponent("Library/Application Support/t3code-v2/IndexedDB/t3code_app_0.indexeddb.leveldb"),
            home.appendingPathComponent("Library/Application Support/T3 Code/IndexedDB/t3code_app_0.indexeddb.leveldb"),
            home.appendingPathComponent("Library/Application Support/t3-code/IndexedDB/t3code_app_0.indexeddb.leveldb"),
        ]

        var out: [Session] = []
        for dir in dirs {
            guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey], options: .skipsHiddenFiles) else { continue }
            for file in files where file.pathExtension == "log" {
                guard let vals = try? file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                      let mtimeDate = vals.contentModificationDate,
                      let fileSize = vals.fileSize else { continue }
                let mtime = mtimeDate.timeIntervalSince1970
                guard now - mtime < 600 else { continue }
                let stamp = mtime + Double(fileSize) * 1e-9

                if let cached = t3Cache[file.path], cached.stamp == stamp {
                    for var s in cached.sessions {
                        if s.state == "working" && now - mtime > 300 { s.state = "idle" }
                        if s.state == "waiting" && now - mtime > 600 { s.state = "idle" }
                        if now - max(s.updated, mtime) < 600 { out.append(s) }
                    }
                    continue
                }

                guard let data = try? Data(contentsOf: file) else { continue }
                let found = parseT3IndexedDBLog(data: data, now: now, mtime: mtime)
                t3Cache[file.path] = (stamp, found)
                out.append(contentsOf: found)
            }
        }
        return out
    }

    private static func decodeLevelDBWALRecords(_ data: Data) -> [Data] {
        let blockSize = 32768
        let n = data.count
        var records: [Data] = []
        var buf = Data()
        var off = 0
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            while off + 7 <= n {
                let rem = blockSize - (off % blockSize)
                if rem < 7 {
                    off += rem
                    continue
                }
                let length = Int(base[off + 4]) | (Int(base[off + 5]) << 8)
                let rtype = base[off + 6]
                off += 7
                if length == 0 && rtype == 0 {
                    off += rem - 7
                    continue
                }
                guard off + length <= n else { break }
                let chunk = Data(bytes: base + off, count: length)
                off += length
                switch rtype {
                case 1: // FULL
                    records.append(chunk)
                    buf.removeAll(keepingCapacity: true)
                case 2: // FIRST
                    buf = chunk
                case 3: // MIDDLE
                    buf.append(chunk)
                case 4: // LAST
                    buf.append(chunk)
                    records.append(buf)
                    buf.removeAll(keepingCapacity: true)
                default:
                    buf.removeAll(keepingCapacity: true)
                }
            }
        }
        return records
    }

    private static func extractBalancedJSON(from data: Data, startingAt start: Int) -> Data? {
        let n = data.count
        guard start >= 0, start < n, data[start] == UInt8(ascii: "{") else { return nil }
        var depth = 0
        var inString = false
        var escaped = false
        for i in start..<n {
            let b = data[i]
            if inString {
                if escaped {
                    escaped = false
                } else if b == UInt8(ascii: "\\") {
                    escaped = true
                } else if b == UInt8(ascii: "\"") {
                    inString = false
                }
            } else {
                if b == UInt8(ascii: "\"") {
                    inString = true
                } else if b == UInt8(ascii: "{") {
                    depth += 1
                } else if b == UInt8(ascii: "}") {
                    depth -= 1
                    if depth == 0 {
                        return data.subdata(in: start..<(i + 1))
                    }
                }
            }
        }
        return nil
    }

    private static func parseT3IndexedDBLog(data: Data, now: Double, mtime: Double) -> [Session] {
        let records = decodeLevelDBWALRecords(data)
        let envMarker = Data("\"environmentId\":\"".utf8)
        let schemaMarker = Data("{\"schemaVersion\":".utf8)
        var latestByEnv: [String: (seq: Int, threads: [[String: Any]])] = [:]

        for rec in records {
            var searchStart = rec.startIndex
            while let range = rec.range(of: schemaMarker, options: [], in: searchStart..<rec.endIndex) {
                searchStart = range.upperBound
                let checkEnd = min(rec.endIndex, range.lowerBound + 64)
                guard rec.range(of: envMarker, options: [], in: range.lowerBound..<checkEnd) != nil,
                      let jsonData = extractBalancedJSON(from: rec, startingAt: range.lowerBound),
                      let root = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
                      let envId = root["environmentId"] as? String,
                      let snapshot = root["snapshot"] as? [String: Any],
                      let threads = snapshot["threads"] as? [[String: Any]] else { continue }
                let seq = (snapshot["snapshotSequence"] as? Int) ?? 0
                if let prev = latestByEnv[envId], prev.seq > seq { continue }
                latestByEnv[envId] = (seq, threads)
            }
        }

        var found: [Session] = []
        for (_, entry) in latestByEnv {
            for t in entry.threads {
                guard let tid = t["id"] as? String, !tid.isEmpty else { continue }
                let status = (t["status"] as? String ?? "").lowercased()
                let activityStatus = (t["activityRunStatus"] as? String ?? "").lowercased()
                let activeRunId = (t["activeRunId"] as? String) ?? ""
                let hasPendingReq = t["pendingRuntimeRequest"] != nil && !(t["pendingRuntimeRequest"] is NSNull)

                let requestedAt = parseT3Timestamp(t["latestRunRequestedAt"] as? String)
                let startedAt = parseT3Timestamp(t["activityRunStartedAt"] as? String)
                    ?? parseT3Timestamp(t["latestRunStartedAt"] as? String)
                    ?? requestedAt
                let completedAt = parseT3Timestamp(t["latestRunCompletedAt"] as? String)
                let updatedAt = parseT3Timestamp(t["updatedAt"] as? String)

                let latestEvent = max(completedAt ?? 0, startedAt ?? 0, requestedAt ?? 0, updatedAt ?? 0)
                let effectiveUpdated = latestEvent > 0 ? latestEvent : mtime
                let isActive = !activeRunId.isEmpty || isT3RunningStatus(status) || isT3RunningStatus(activityStatus)
                guard isActive || now - effectiveUpdated < 600 else { continue }

                let modelSel = t["modelSelection"] as? [String: Any]
                let modelStr = (modelSel?["model"] as? String) ?? ""
                let instanceStr = (modelSel?["instanceId"] as? String) ?? (t["providerInstanceId"] as? String) ?? ""
                let providerHint = !modelStr.isEmpty ? modelStr : instanceStr
                let agent = agentFromT3Provider(providerHint)

                let state: String
                if hasPendingReq || isT3WaitingStatus(status) || isT3WaitingStatus(activityStatus) {
                    state = "waiting"
                } else if isActive {
                    state = (now - mtime < 300) ? "working" : "idle"
                } else if isT3DoneStatus(status) {
                    let doneAt = completedAt ?? effectiveUpdated
                    state = (now - doneAt < Self.doneHold) ? "done" : "idle"
                } else {
                    state = "idle"
                }

                let workStart = startedAt ?? effectiveUpdated
                let since = (state == "done") ? (completedAt ?? effectiveUpdated) : workStart
                let sessUpdated = state == "working" ? max(effectiveUpdated, mtime) : effectiveUpdated
                found.append(Session(
                    id: "t3:\(tid)",
                    state: state,
                    since: since,
                    workStart: workStart,
                    updated: sessUpdated,
                    tool: "",
                    agent: agent,
                    isT3Code: true
                ))
            }
        }
        return found
    }

    // MARK: OpenCode CLI, Windsurf IDE & Aider CLI readers

    private static func readOpenCodeSessions(now: Double) -> [Session] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let dbURL = home.appendingPathComponent(".local/share/opencode/opencode.db")
        guard fm.fileExists(atPath: dbURL.path) else { return [] }
        let walURL = URL(fileURLWithPath: dbURL.path + "-wal")
        let dbVals = try? dbURL.resourceValues(forKeys: [.contentModificationDateKey])
        let walVals = try? walURL.resourceValues(forKeys: [.contentModificationDateKey])
        let mtime = max(
            dbVals?.contentModificationDate?.timeIntervalSince1970 ?? 0,
            walVals?.contentModificationDate?.timeIntervalSince1970 ?? 0
        )
        guard now - mtime < 600 else { return [] }

        let state: String
        if now - mtime < 20 { state = "working" }
        else if now - mtime < Self.doneHold { state = "done" }
        else { state = "idle" }
        return [Session(id: "opencode:active", state: state, since: mtime, workStart: mtime, updated: mtime, tool: "", agent: .opencode)]
    }

    private static func readWindsurfSessions(now: Double) -> [Session] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let candidates = [
            home.appendingPathComponent(".codeium/windsurf/cascade"),
            home.appendingPathComponent("Library/Application Support/Windsurf/User/globalStorage/state.vscdb-wal"),
            home.appendingPathComponent("Library/Application Support/Windsurf - Next/User/globalStorage/state.vscdb-wal"),
        ]
        var latest: Double = 0
        for url in candidates {
            if let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey]),
               let m = vals.contentModificationDate?.timeIntervalSince1970, m > latest {
                latest = m
            }
        }
        guard latest > 0, now - latest < 600 else { return [] }
        let state: String
        if now - latest < 20 { state = "working" }
        else if now - latest < Self.doneHold { state = "done" }
        else { state = "idle" }
        return [Session(id: "windsurf:active", state: state, since: latest, workStart: latest, updated: latest, tool: "", agent: .windsurf)]
    }

    private static func readAiderSessions(now: Double, pids: [pid_t]) -> [Session] {
        guard !pids.isEmpty else { return [] }
        let fm = FileManager.default
        var out: [Session] = []
        for pid in pids {
            var updated = now
            var state = "idle"
            if let cwd = AgentEnvironmentScanner.workingDirectory(of: pid) {
                let hist = URL(fileURLWithPath: cwd).appendingPathComponent(".aider.chat.history.md")
                if fm.fileExists(atPath: hist.path),
                   let vals = try? hist.resourceValues(forKeys: [.contentModificationDateKey]),
                   let m = vals.contentModificationDate?.timeIntervalSince1970 {
                    updated = m
                    if now - m < 25 { state = "working" }
                    else if now - m < Self.doneHold { state = "done" }
                }
            }
            out.append(Session(id: "aider:\(pid)", state: state, since: updated, workStart: updated, updated: updated, tool: "", agent: .aider))
        }
        return out
    }

    private static func readTailLines(path: String, fileSize: Int) -> [Data.SubSequence]? {
        guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? fh.close() }
        let tailBytes: UInt64 = 65536
        let offset = UInt64(fileSize) > tailBytes ? UInt64(fileSize) - tailBytes : 0
        try? fh.seek(toOffset: offset)
        let data = fh.readDataToEndOfFile()
        var lines = data.split(separator: UInt8(ascii: "\n"))
        if offset > 0 && !lines.isEmpty { lines.removeFirst() }
        return lines
    }

    var working: [Session] {
        let now = Date().timeIntervalSince1970
        return sessions.filter { $0.state == "working" && now - $0.updated < Self.staleWorking }
    }
    var waiting: [Session] { sessions.filter { $0.state == "waiting" } }
    var done: [Session] {
        let now = Date().timeIntervalSince1970
        return sessions.filter { $0.state == "done" && now - $0.since < Self.doneHold }
    }

    private func computeMood() -> Mood {
        if !waiting.isEmpty { return .waiting }
        if !working.isEmpty { return .working }
        if !done.isEmpty { return .done }
        return .idle
    }

    // MARK: Details (shown when you hold the mascot)

    private let reader = TranscriptReader()
    private let usageScanner = UsageScanner()
    private var detailCache: (at: Double, agent: CodingAgent, details: SessionDetails?)?
    private var latestTranscriptCache: [CodingAgent: (at: Double, path: String?)] = [:]
    var selectedModelIndex: Int = 0

    var effectiveAgent: CodingAgent {
        mascotStyle.resolvedAgent(active: activeAgent)
    }

    func modelUsages() -> [ModelUsage] {
        let list = usageScanner.models(for: effectiveAgent, sources: activeDetectionSources)
        if !list.isEmpty && selectedModelIndex >= list.count { selectedModelIndex = 0 }
        return list
    }

    func cycleModel() {
        let count = modelUsages().count
        guard count > 1 else { return }
        selectedModelIndex = (selectedModelIndex + 1) % count
    }

    /// The session the bar is currently about: the one driving the mood, else the most recent.
    var focusSession: Session? {
        let group: [Session]
        switch mood {
        case .waiting: group = waiting
        case .working: group = working
        case .done: group = done
        case .idle: group = sessions
        }
        return (group.isEmpty ? sessions : group).max { $0.updated < $1.updated }
    }

    /// Fallback when no hook session metadata is present: find the most recent transcript for the active/selected agent.
    private func latestTranscript(for agent: CodingAgent) -> String? {
        let now = CACurrentMediaTime()
        if let c = latestTranscriptCache[agent], now - c.at < 5 { return c.path }
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        var best: (url: URL, date: Date)?

        switch agent {
        case .gemini:
            let gemini = home.appendingPathComponent(".gemini")
            for product in ["antigravity-cli", "antigravity", "antigravity-ide"] {
                let brain = gemini.appendingPathComponent("\(product)/brain")
                guard let convs = try? fm.contentsOfDirectory(at: brain, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) else { continue }
                for conv in convs {
                    let t = conv.appendingPathComponent(".system_generated/logs/transcript.jsonl")
                    guard let vals = try? t.resourceValues(forKeys: [.contentModificationDateKey]),
                          let mtime = vals.contentModificationDate else { continue }
                    if best == nil || mtime > best!.date { best = (t, mtime) }
                }
            }
        case .claude:
            let claudeProjects = home.appendingPathComponent(".claude/projects")
            if let projs = try? fm.contentsOfDirectory(at: claudeProjects, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) {
                for proj in projs {
                    guard let items = try? fm.contentsOfDirectory(at: proj, includingPropertiesForKeys: [.contentModificationDateKey], options: .skipsHiddenFiles) else { continue }
                    for item in items where item.pathExtension == "jsonl" {
                        guard let vals = try? item.resourceValues(forKeys: [.contentModificationDateKey]),
                              let mtime = vals.contentModificationDate else { continue }
                        if best == nil || mtime > best!.date { best = (item, mtime) }
                    }
                }
            }
        case .codex:
            let codexSessions = home.appendingPathComponent(".codex/sessions")
            if let en = fm.enumerator(at: codexSessions, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]) {
                for case let item as URL in en where item.pathExtension == "jsonl" {
                    guard let vals = try? item.resourceValues(forKeys: [.contentModificationDateKey]),
                          let mtime = vals.contentModificationDate else { continue }
                    if best == nil || mtime > best!.date { best = (item, mtime) }
                }
            }
        case .cursor:
            let cursorProjects = home.appendingPathComponent(".cursor/projects")
            if let projs = try? fm.contentsOfDirectory(at: cursorProjects, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) {
                for proj in projs {
                    let tDir = proj.appendingPathComponent("agent-transcripts")
                    if let en = fm.enumerator(at: tDir, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]) {
                        for case let item as URL in en where item.pathExtension == "jsonl" {
                            guard let vals = try? item.resourceValues(forKeys: [.contentModificationDateKey]),
                                  let mtime = vals.contentModificationDate else { continue }
                            if best == nil || mtime > best!.date { best = (item, mtime) }
                        }
                    }
                }
            }
        case .opencode, .windsurf, .aider:
            break
        }

        latestTranscriptCache[agent] = (now, best?.url.path)
        return best?.url.path
    }

    private static func metaURL(for session: Session) -> URL? {
        switch session.agent {
        case .gemini:
            return dir.deletingLastPathComponent().appendingPathComponent("meta/\(session.id)")
        case .claude:
            return claudeDir.deletingLastPathComponent().appendingPathComponent("meta/\(session.id)")
        case .codex, .cursor, .opencode, .windsurf, .aider:
            return nil
        }
    }

    func detailInfo() -> SessionDetails? {
        let now = CACurrentMediaTime()
        let agent = effectiveAgent
        if let c = detailCache, c.agent == agent, now - c.at < 1 { return c.details }
        var d: SessionDetails?
        if let s = focusSession, s.agent == agent, let meta = Self.metaURL(for: s),
           let lines = try? String(contentsOf: meta, encoding: .utf8).split(separator: "\n").map(String.init),
           let path = lines.first {
            d = reader.details(transcript: path, cwd: lines.count > 1 ? lines[1] : "")
        }
        if d == nil, let path = latestTranscript(for: agent) {
            d = reader.details(transcript: path, cwd: "")
        }
        detailCache = (now, agent, d)
        return d
    }

    // MARK: Jump to the session (tap)

    /// Brings the app running the focus session to the front (Terminal, iTerm, Antigravity, T3 Code...).
    func activateFocusApp() {
        var target: NSRunningApplication?
        if focusSession?.isT3Code == true {
            target = NSRunningApplication.runningApplications(withBundleIdentifier: "com.t3tools.t3code").first
                ?? NSWorkspace.shared.runningApplications.first {
                    ($0.localizedName ?? "").lowercased().contains("t3 code")
                        || ($0.bundleIdentifier ?? "").lowercased().contains("t3code")
                }
        }
        if target == nil, let s = focusSession, let meta = Self.metaURL(for: s) {
            let lines = (try? String(contentsOf: meta, encoding: .utf8))?
                .components(separatedBy: "\n") ?? []
            // Walk up from the first ancestor still alive to the GUI app that owns it.
            let pids = (lines.count > 3 ? lines[3] : "").split(separator: " ").compactMap { pid_t($0) }
            if let live = pids.first(where: { kill($0, 0) == 0 }) { target = Self.guiApp(above: live) }
            if target == nil, lines.count > 2, !lines[2].isEmpty {
                target = NSRunningApplication.runningApplications(withBundleIdentifier: lines[2]).first
            }
        }
        if target == nil {
            let fallbacks: [String]
            switch effectiveAgent {
            case .gemini:
                fallbacks = ["com.google.antigravity", "com.google.antigravity-ide", "com.t3tools.t3code"]
            case .claude:
                fallbacks = ["com.t3tools.t3code", "com.anthropic.claudefordesktop", "com.googlecode.iterm2", "com.apple.Terminal", "com.mitchellh.ghostty", "dev.warp.Warp-Stable", "com.todesktop.230313mzl4w4u92", "com.microsoft.VSCode"]
            case .codex:
                fallbacks = ["com.t3tools.t3code", "com.openai.codex", "com.googlecode.iterm2", "com.apple.Terminal", "com.mitchellh.ghostty", "dev.warp.Warp-Stable", "com.todesktop.230313mzl4w4u92", "com.microsoft.VSCode"]
            case .cursor:
                fallbacks = ["com.todesktop.230313mzl4w4u92"]
            case .windsurf:
                fallbacks = ["com.exafunction.windsurf", "com.exafunction.windsurf-next"]
            case .opencode, .aider:
                fallbacks = ["com.googlecode.iterm2", "com.apple.Terminal", "com.mitchellh.ghostty", "dev.warp.Warp-Stable", "com.todesktop.230313mzl4w4u92", "com.microsoft.VSCode"]
            }
            for bid in fallbacks {
                if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bid).first {
                    target = app
                    break
                }
            }
        }
        target?.activate(options: [.activateIgnoringOtherApps, .activateAllWindows])
    }

    private static func guiApp(above pid: pid_t) -> NSRunningApplication? {
        var p = pid
        for _ in 0..<20 where p > 1 {
            if let app = NSRunningApplication(processIdentifier: p), app.activationPolicy == .regular { return app }
            p = parentPid(p)
        }
        return nil
    }

    private static func parentPid(_ pid: pid_t) -> pid_t {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return 0 }
        return info.kp_eproc.e_ppid
    }

    var mascotStyle: MascotStyle = {
        if let raw = UserDefaults.standard.string(forKey: "mascotStyle"), let s = MascotStyle(rawValue: raw) { return s }
        return .auto
    }() {
        didSet {
            UserDefaults.standard.set(mascotStyle.rawValue, forKey: "mascotStyle")
            selectedModelIndex = 0
            detailCache = nil
        }
    }

    var resolvedMascotStyle: MascotStyle { mascotStyle.resolved(for: activeAgent) }

    // MARK: Text for the bar

    func scene() -> Scene {
        let t = CACurrentMediaTime() - animStart
        let now = Date().timeIntervalSince1970
        let isPreview = preview != nil
        let style = resolvedMascotStyle
        switch mood {
        case .idle:
            if !isPreview && CACurrentMediaTime() < greetingUntil {
                let g = Self.localGreeting()
                return Scene(mood: .idle, t: t, title: g.title, subtitle: g.subtitle, style: style)
            }
            return Scene(mood: .idle, t: t, title: "Ready", subtitle: "Waiting for your prompt", style: style)
        case .waiting:
            let n = waiting.count
            let who = (waiting.first?.agent ?? activeAgent).displayName
            return Scene(mood: .waiting, t: t, title: "Needs you",
                         subtitle: n > 1 ? "\(n) sessions need your attention" : "\(who) is waiting for you", style: style)
        case .working:
            let dots = String(repeating: ".", count: Int(t * 2.5) % 4)
            let w = working.sorted { $0.updated > $1.updated }
            var sub: String
            if let s = w.first, !isPreview {
                sub = "\(Self.label(for: s.tool)) · \(Self.duration(now - s.workStart))"
                if w.count > 1 { sub += " · \(w.count) sessions" }
            } else {
                sub = "Editing files · \(Self.duration(t))"
            }
            // A new spinner verb every few seconds, starting somewhere different each prompt.
            let seed = Int(working.first?.workStart ?? 0) % SpinnerVerbs.all.count
            let verb = SpinnerVerbs.all[(seed + Int(t / 3.2) * 11) % SpinnerVerbs.all.count]  // 11 is coprime with the count, so every verb comes up
            return Scene(mood: .working, t: t, title: verb + dots, subtitle: sub, style: style)
        case .done:
            var sub = "All finished"
            if let s = done.max(by: { $0.since < $1.since }), !isPreview, s.workStart > 0, s.since > s.workStart {
                sub = "Finished in \(Self.duration(s.since - s.workStart))"
            }
            return Scene(mood: .done, t: t, title: "Done!", subtitle: sub, style: style)
        }
    }

    static func label(for tool: String) -> String {
        switch tool {
        case "": return "Thinking"
        case "run_command", "manage_task", "command_status", "send_command_input",
             "Bash", "BashOutput", "KillShell", "shell", "Shell", "exec_command", "write_stdin": return "Running a command"
        case "edit_file", "write_file", "replace_file_content", "multi_replace_file_content", "write_to_file",
             "Edit", "MultiEdit", "Write", "NotebookEdit", "apply_patch", "ApplyPatch", "StrReplace", "Delete": return "Editing files"
        case "read_file", "view_file", "view_file_outline", "view_code_item", "Read", "ReadLints": return "Reading files"
        case "grep_search", "find_by_name", "list_dir", "codebase_search", "Grep", "Glob", "LS", "SemanticSearch": return "Searching the code"
        case "search_web", "read_url_content", "browser_subagent", "WebFetch", "WebSearch": return "Browsing the web"
        case "invoke_subagent", "manage_subagents", "define_subagent", "run_workflow", "swarm", "Task", "Agent": return "Running a subagent"
        case "update_steps", "TodoWrite", "update_plan": return "Planning"
        case "ask_question", "notify_user": return "Asking a question"
        case "call_mcp_tool", "list_resources", "read_resource": return "Using a tool"
        default: return tool.hasPrefix("mcp__") ? "Using a tool" : tool.replacingOccurrences(of: "_", with: " ")
        }
    }

    static func duration(_ s: Double) -> String {
        let s = Int(max(0, s))
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m \(s % 60)s" }
        return "\(s / 3600)h \(s % 3600 / 60)m"
    }
}

// MARK: - Spinner verbs (playful words shown while Antigravity works)

enum SpinnerVerbs {
    // Only words of similar width (about 65-86 pt at the title font), so the subtitle column
    // stays tight: no gap left by one very long word, no tiny ones that look lost.
    static let all = [
        "Forging", "Herding", "Stewing", "Brewing", "Ideating", "Crafting", "Honking",
        "Hustling", "Whirring", "Thinking", "Orbiting", "Doodling", "Noodling", "Hatching",
        "Finagling", "Churning", "Shucking", "Puttering", "Tinkering", "Moseying", "Conjuring",
        "Mustering", "Wrangling", "Pondering", "Crunching", "Cogitating", "Marinating", "Simmering",
    ]
}

// MARK: - Views

final class MascotView: NSView {
    let model: StatusModel
    let compact: Bool
    var onTap: (() -> Void)?
    var onSwitchModel: (() -> Void)?
    var onLongPress: (() -> Void)?
    private var swallowTap = false
    /// Full bar only: show model / context / usage instead of the status text.
    var detailsUntil: Double = 0
    var showingDetails: Bool { !compact && CACurrentMediaTime() < detailsUntil }
    func toggleDetails() { detailsUntil = showingDetails ? 0 : CACurrentMediaTime() + 15 }

    init(model: StatusModel, compact: Bool) {
        self.model = model
        self.compact = compact
        super.init(frame: NSRect(x: 0, y: 0, width: compact ? 46 : MascotView.fullWidth, height: 30))
        wantsLayer = true
        let tap = NSClickGestureRecognizer(target: self, action: #selector(tapped(_:)))
        tap.allowedTouchTypes = .direct
        addGestureRecognizer(tap)
        let hold = NSPressGestureRecognizer(target: self, action: #selector(held(_:)))
        hold.allowedTouchTypes = .direct
        hold.minimumPressDuration = 0.45
        addGestureRecognizer(hold)
    }
    required init?(coder: NSCoder) { fatalError() }

    static let fullWidth: CGFloat = 540
    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: compact ? 46 : Self.fullWidth, height: 30) }

    @objc private func tapped(_ g: NSClickGestureRecognizer) {
        if swallowTap { swallowTap = false; return }   // the finger-up that ended a long press
        if showingDetails {
            let pt = g.location(in: self)
            if pt.x >= 50 && pt.x <= DetailsRenderer.modelChipEndX && model.modelUsages().count > 1 {
                detailsUntil = CACurrentMediaTime() + 15
                onSwitchModel?()
                return
            }
        }
        onTap?()
    }

    @objc private func held(_ g: NSPressGestureRecognizer) {
        guard g.state == .began else { return }
        swallowTap = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.swallowTap = false }
        onLongPress?()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let c = NSGraphicsContext.current?.cgContext else { return }
        if showingDetails {
            Renderer.draw(c, bounds: NSRect(x: 0, y: 0, width: 46, height: bounds.height), scene: model.scene(), compact: true)
            DetailsRenderer.draw(c, bounds: bounds, details: model.detailInfo(), models: model.modelUsages(), selectedIndex: model.selectedModelIndex, agent: model.effectiveAgent)
        } else {
            Renderer.draw(c, bounds: bounds, scene: model.scene(), compact: compact)
        }
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSTouchBarDelegate, NSMenuDelegate {
    let model = StatusModel()
    let trayId = NSTouchBarItem.Identifier("com.touchbarantigravity.tray")
    let mainId = NSTouchBarItem.Identifier("com.touchbarantigravity.main")
    var bar: NSTouchBar!
    var trayView: MascotView!
    var fullView: MascotView!
    var statusItem: NSStatusItem!
    var timer: Timer?
    let statusLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")

    /// Bring the bar back on every status change, Ready included. Closing it with ✕ (or Hide)
    /// still works: it stays closed until Antigravity's status next changes.
    var keepShowing: Bool {
        get { UserDefaults.standard.object(forKey: "keepShowing") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "keepShowing") }
    }
    let keepItem = NSMenuItem(title: "Keep on Touch Bar", action: nil, keyEquivalent: "")
    /// While any screenshot UI is on screen (⌘⇧3 thumbnail, ⌘⇧4 crosshair, ⌘⇧5 toolbar, ⌘⇧6),
    /// the bar steps aside so the Touch Bar shows the screenshot controls (Cancel, Options...).
    private var steppedAside = false
    private var lastScreenshotCheck = 0.0
    private static let screenshotApps: Set<String> = ["com.apple.screencaptureui", "com.apple.screencapture", "com.apple.Screenshot"]

    /// Checks window owners only (no window titles or contents, so no Screen Recording permission).
    private static func screenshotOnScreen() -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return false }
        return list.contains { w in
            let name = (w[kCGWindowOwnerName as String] as? String ?? "").lowercased()
            if name.contains("screencapture") || name == "screenshot" { return true }
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t else { return false }
            return screenshotApps.contains(NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "")
        }
    }

    private func checkScreenshot() {
        let now = CACurrentMediaTime()
        guard now - lastScreenshotCheck > 0.4 else { return }
        lastScreenshotCheck = now
        let on = Self.screenshotOnScreen()
        if on, !steppedAside {
            steppedAside = true
            PrivateTouchBar.minimize(bar)
        } else if !on, steppedAside {
            steppedAside = false
            if keepShowing { showBar() }
        }
    }

    var autoShow: Bool {
        get { UserDefaults.standard.object(forKey: "autoShow") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "autoShow") }
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        let titleFont = NSFont.systemFont(ofSize: 14, weight: .semibold)
        Renderer.workingTitleWidth = SpinnerVerbs.all
            .map { NSAttributedString(string: $0 + "...", attributes: [.font: titleFont]).size().width }
            .max() ?? 82
        fullView = MascotView(model: model, compact: false)
        fullView.widthAnchor.constraint(equalToConstant: MascotView.fullWidth).isActive = true
        trayView = MascotView(model: model, compact: true)
        trayView.widthAnchor.constraint(equalToConstant: 46).isActive = true
        // Tap: toggle Antigravity usage & model details. Long-press: jump to the app running Antigravity.
        trayView.onTap = { [weak self] in
            self?.model.noteActivity()
            self?.showBar()
            self?.fullView.detailsUntil = CACurrentMediaTime() + 15
        }
        trayView.onLongPress = { [weak self] in
            self?.model.noteActivity()
            self?.model.activateFocusApp()
        }
        fullView.onTap = { [weak self] in
            self?.model.noteActivity()
            self?.fullView.toggleDetails()
        }
        fullView.onSwitchModel = { [weak self] in
            self?.model.noteActivity()
            self?.model.cycleModel()
            self?.fullView.needsDisplay = true
        }
        fullView.onLongPress = { [weak self] in
            self?.model.noteActivity()
            self?.model.activateFocusApp()
        }

        bar = NSTouchBar()
        bar.delegate = self
        bar.defaultItemIdentifiers = [mainId]

        let tray = NSCustomTouchBarItem(identifier: trayId)
        tray.view = trayView
        PrivateTouchBar.addSystemTrayItem(tray)
        PrivateTouchBar.setControlStripPresence(trayId, true)
        PrivateTouchBar.showCloseBox(false)   // no ✕: hide the bar from the menu bar icon instead

        setupMenuBar()

        model.onMoodChange = { [weak self] m in
            guard let self, !self.steppedAside else { return }
            if self.keepShowing || (self.autoShow && m != .idle) { self.showBar() }
        }
        model.onAgentChange = { [weak self] _ in
            guard let self else { return }
            self.statusItem.button?.image = Self.menuIcon(style: self.model.resolvedMascotStyle)
        }
        model.onGreet = { [weak self] in
            guard let self, !self.steppedAside else { return }
            self.showBar()
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.model.mood == .idle else { return }
            self.model.triggerGreeting()
        }
        model.tick()
        model.triggerGreeting()
        showBar()

        timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.frame() }
        RunLoop.main.add(timer!, forMode: .common)
    }

    private func frame() {
        model.tick()
        checkScreenshot()
        fullView.needsDisplay = true
        trayView.needsDisplay = true
    }

    @objc func showBar() { PrivateTouchBar.present(bar, trayId: trayId) }
    @objc func hideBar() { PrivateTouchBar.minimize(bar) }

    @objc private func toggleKeep(_ sender: NSMenuItem) {
        keepShowing.toggle()
        sender.state = keepShowing ? .on : .off
        if keepShowing { showBar() }
    }

    func touchBar(_ touchBar: NSTouchBar, makeItemForIdentifier id: NSTouchBarItem.Identifier) -> NSTouchBarItem? {
        guard id == mainId else { return nil }
        let item = NSCustomTouchBarItem(identifier: id)
        item.view = fullView
        return item
    }

    // MARK: Menu bar

    private var styleItems: [NSMenuItem] = []
    private var detectAutoItem: NSMenuItem!
    private var detectSourceItems: [DetectionSource: NSMenuItem] = [:]

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = Self.menuIcon(style: model.resolvedMascotStyle)
        let menu = NSMenu()
        menu.delegate = self
        statusLine.isEnabled = false
        menu.addItem(statusLine)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Show on Touch Bar", action: #selector(showBar), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Show usage / switch model", action: #selector(showUsage), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Hide from Touch Bar", action: #selector(hideBar), keyEquivalent: "").target = self
        keepItem.action = #selector(toggleKeep(_:))
        keepItem.target = self
        keepItem.state = keepShowing ? .on : .off
        menu.addItem(keepItem)
        let auto = menu.addItem(withTitle: "Pop up when status changes", action: #selector(toggleAuto(_:)), keyEquivalent: "")
        auto.target = self
        auto.state = autoShow ? .on : .off
        menu.addItem(.separator())

        let detectMenu = NSMenu()
        detectAutoItem = detectMenu.addItem(withTitle: "Auto-Detect (Installed & Active)", action: #selector(selectAutoDetect), keyEquivalent: "")
        detectAutoItem.target = self
        detectMenu.addItem(.separator())
        for src in DetectionSource.allCases {
            let it = detectMenu.addItem(withTitle: src.title, action: #selector(toggleDetectSource(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = src.rawValue
            detectSourceItems[src] = it
        }
        let dItem = menu.addItem(withTitle: "Detect agents", action: nil, keyEquivalent: "")
        menu.setSubmenu(detectMenu, for: dItem)

        let styleMenu = NSMenu()
        styleItems = MascotStyle.allCases.map { st in
            let it = styleMenu.addItem(withTitle: st.title, action: #selector(selectStyle(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = st.rawValue
            it.state = st == model.mascotStyle ? .on : .off
            return it
        }
        let sItem = menu.addItem(withTitle: "Mascot style", action: nil, keyEquivalent: "")
        menu.setSubmenu(styleMenu, for: sItem)
        let previewMenu = NSMenu()
        for (title, m) in [("Idle", Mood.idle), ("Building", .working), ("Needs you", .waiting), ("Done + flag", .done)] {
            let it = previewMenu.addItem(withTitle: title, action: #selector(preview(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = m.rawValue
        }
        let greetItem = previewMenu.addItem(withTitle: "Local-time greeting", action: #selector(previewGreeting), keyEquivalent: "")
        greetItem.target = self
        let p = menu.addItem(withTitle: "Preview animation", action: nil, keyEquivalent: "")
        menu.setSubmenu(previewMenu, for: p)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Touchbar Antigravity", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        statusItem.menu = menu
    }

    private func refreshDetectMenuItems() {
        model.envScanner.refreshIfNeeded(force: true)
        let active = model.activeDetectionSources
        detectAutoItem.state = model.detectionMode == .auto ? .on : .off
        for src in DetectionSource.allCases {
            guard let it = detectSourceItems[src] else { continue }
            let presence = model.envScanner.presence(for: src)
            it.title = "\(src.title)  ·  \(presence.badge)"
            it.state = active.contains(src) ? .on : .off
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        let s = model.scene()
        statusLine.title = "\(s.title.trimmingCharacters(in: CharacterSet(charactersIn: "."))) — \(s.subtitle)"
        refreshDetectMenuItems()
    }

    @objc private func selectAutoDetect() {
        model.detectionMode = .auto
        refreshDetectMenuItems()
        model.tick()
        fullView.needsDisplay = true
        trayView.needsDisplay = true
    }

    @objc private func toggleDetectSource(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let src = DetectionSource(rawValue: raw) else { return }
        if model.detectionMode == .auto {
            // Seed custom selection from currently auto-detected sources before toggling
            model.customDetectionSources = model.activeDetectionSources
            model.detectionMode = .custom
        }
        if model.customDetectionSources.contains(src) {
            model.customDetectionSources.remove(src)
        } else {
            model.customDetectionSources.insert(src)
        }
        refreshDetectMenuItems()
        model.tick()
        fullView.needsDisplay = true
        trayView.needsDisplay = true
    }

    @objc private func toggleAuto(_ sender: NSMenuItem) {
        autoShow.toggle()
        sender.state = autoShow ? .on : .off
    }

    @objc private func selectStyle(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let st = MascotStyle(rawValue: raw) else { return }
        model.mascotStyle = st
        for it in styleItems { it.state = (it.representedObject as? String == raw) ? .on : .off }
        statusItem.button?.image = Self.menuIcon(style: model.resolvedMascotStyle)
        fullView.needsDisplay = true
        trayView.needsDisplay = true
    }

    @objc private func preview(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let m = Mood(rawValue: raw) else { return }
        showBar()
        model.startPreview(m)
    }

    @objc private func previewGreeting() {
        model.triggerGreeting(duration: 12)
    }

    @objc private func showUsage() {
        showBar()
        if fullView.showingDetails {
            model.cycleModel()
        }
        fullView.detailsUntil = CACurrentMediaTime() + 15
        fullView.needsDisplay = true
    }

    private static func menuIcon(style: MascotStyle) -> NSImage {
        let w: CGFloat = style.isPixel ? 26 : 20
        let img = NSImage(size: NSSize(width: w, height: 18), flipped: true) { r in
            guard let c = NSGraphicsContext.current?.cgContext else { return false }
            Renderer.draw(c, bounds: r.insetBy(dx: 0, dy: 0), scene: Scene(mood: .idle, t: 0, title: "", subtitle: "", style: style), compact: true)
            return true
        }
        return img
    }
}

// `TouchbarAntigravity --version` style CLI flags are not needed; just run the app.
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
