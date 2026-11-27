import Cocoa
import Darwin

/// All coding agent sources the Touch Bar can monitor (CLI/terminal and IDE).
enum DetectionSource: String, CaseIterable, Hashable {
    case antigravity = "antigravity"
    case claudeCode = "claude_code"
    case codex = "codex"
    case t3Code = "t3_code"
    case cursor = "cursor"
    case openCode = "opencode"
    case windsurf = "windsurf"
    case aider = "aider"

    var title: String {
        switch self {
        case .antigravity: return "Antigravity (CLI / IDE)"
        case .claudeCode: return "Claude Code (CLI / Desktop)"
        case .codex: return "OpenAI Codex (CLI)"
        case .t3Code: return "T3 Code (App)"
        case .cursor: return "Cursor (IDE / Agent)"
        case .openCode: return "OpenCode (CLI)"
        case .windsurf: return "Windsurf (IDE / Cascade)"
        case .aider: return "Aider (CLI)"
        }
    }

    var primaryAgent: CodingAgent {
        switch self {
        case .antigravity: return .gemini
        case .claudeCode: return .claude
        case .codex: return .codex
        case .t3Code: return .claude
        case .cursor: return .cursor
        case .openCode: return .opencode
        case .windsurf: return .windsurf
        case .aider: return .aider
        }
    }
}

enum DetectionMode: String {
    case auto = "auto"
    case custom = "custom"
}

enum SourcePresence: Equatable {
    case running
    case installed
    case notFound

    var badge: String {
        switch self {
        case .running: return "Running"
        case .installed: return "Detected"
        case .notFound: return "Not found"
        }
    }
}

/// Automatically discovers which coding agents are installed and/or actively running
/// across both GUI IDEs and CLI/terminal sessions with zero subprocess overhead.
final class AgentEnvironmentScanner {
    private var lastInstallScan: Double = 0
    private var lastRunningScan: Double = 0
    private(set) var installed: Set<DetectionSource> = []
    private(set) var running: Set<DetectionSource> = []
    private(set) var runningAiderPIDs: [pid_t] = []

    func refreshIfNeeded(force: Bool = false) {
        let now = CACurrentMediaTime()
        if force || now - lastInstallScan >= 30 || lastInstallScan == 0 {
            lastInstallScan = now
            installed = Self.scanInstalled()
        }
        if force || now - lastRunningScan >= 3 || lastRunningScan == 0 {
            lastRunningScan = now
            let (runSet, aiderPids) = Self.scanRunning()
            running = runSet
            runningAiderPIDs = aiderPids
            if !runSet.isEmpty {
                installed.formUnion(runSet)
            }
        }
    }

    func presence(for source: DetectionSource) -> SourcePresence {
        refreshIfNeeded()
        if running.contains(source) { return .running }
        if installed.contains(source) { return .installed }
        return .notFound
    }

    func activeSources(mode: DetectionMode, custom: Set<DetectionSource>) -> Set<DetectionSource> {
        refreshIfNeeded()
        switch mode {
        case .auto:
            let detected = installed.union(running)
            // Always keep antigravity as a fallback if nothing at all is detected yet.
            return detected.isEmpty ? [.antigravity] : detected
        case .custom:
            return custom
        }
    }

    // MARK: - Installation / footprint discovery

    private static func scanInstalled() -> Set<DetectionSource> {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        var out: Set<DetectionSource> = []

        func existsAny(_ paths: [String]) -> Bool {
            paths.contains { fm.fileExists(atPath: $0) }
        }

        if existsAny([
            "\(home)/.gemini/antigravity-cli",
            "\(home)/.gemini/antigravity",
            "\(home)/.gemini/antigravity-ide",
            "\(home)/.gemini/antigravitybar",
            "/Applications/Antigravity.app",
        ]) { out.insert(.antigravity) }

        if existsAny([
            "\(home)/.claude",
            "/Applications/Claude.app",
        ]) { out.insert(.claudeCode) }

        if existsAny([
            "\(home)/.codex",
            "/Applications/Codex.app",
        ]) { out.insert(.codex) }

        if existsAny([
            "\(home)/.t3",
            "\(home)/Library/Application Support/t3code-v2",
            "\(home)/Library/Application Support/T3 Code",
            "\(home)/Library/Application Support/t3-code",
            "/Applications/T3 Code.app",
            "/Applications/T3 Code (Nightly).app",
        ]) { out.insert(.t3Code) }

        if existsAny([
            "\(home)/.cursor",
            "\(home)/Library/Application Support/Cursor",
            "/Applications/Cursor.app",
        ]) { out.insert(.cursor) }

        if existsAny([
            "\(home)/.local/share/opencode",
            "\(home)/.opencode",
            "\(home)/.config/opencode",
        ]) { out.insert(.openCode) }

        if existsAny([
            "\(home)/.codeium/windsurf",
            "\(home)/Library/Application Support/Windsurf",
            "\(home)/Library/Application Support/Windsurf - Next",
            "/Applications/Windsurf.app",
        ]) { out.insert(.windsurf) }

        if existsAny([
            "\(home)/.aider",
            "\(home)/.aider.conf.yml",
            "\(home)/.aider.history",
            "\(home)/.local/bin/aider",
            "/opt/homebrew/bin/aider",
            "/usr/local/bin/aider",
        ]) { out.insert(.aider) }

        return out
    }

    // MARK: - Live IDE & CLI process discovery (no shell spawning)

    private static func scanRunning() -> (Set<DetectionSource>, [pid_t]) {
        var out: Set<DetectionSource> = []
        var aiderPids: [pid_t] = []

        // 1. GUI IDEs and desktop apps via NSWorkspace
        for app in NSWorkspace.shared.runningApplications {
            let bid = (app.bundleIdentifier ?? "").lowercased()
            let name = (app.localizedName ?? "").lowercased()
            if bid.hasPrefix("com.google.antigravity") || name == "antigravity" {
                out.insert(.antigravity)
            } else if bid == "com.todesktop.230313mzl4w4u92" || name == "cursor" {
                out.insert(.cursor)
            } else if bid.contains("t3code") || name.contains("t3 code") {
                out.insert(.t3Code)
            } else if bid == "com.anthropic.claudefordesktop" {
                out.insert(.claudeCode)
            } else if bid == "com.openai.codex" {
                out.insert(.codex)
            } else if bid.hasPrefix("com.exafunction.windsurf") || name == "windsurf" {
                out.insert(.windsurf)
            }
        }

        // 2. CLI/terminal processes via libproc (proc_listallpids + proc_name)
        let pidCount = proc_listallpids(nil, 0)
        if pidCount > 0 {
            var pids = [pid_t](repeating: 0, count: Int(pidCount) + 64)
            let bytes = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
            let actual = Int(bytes) / MemoryLayout<pid_t>.stride
            var nameBuf = [CChar](repeating: 0, count: 256)
            for i in 0..<actual {
                let pid = pids[i]
                guard pid > 1 else { continue }
                let len = proc_name(pid, &nameBuf, UInt32(nameBuf.count))
                guard len > 0 else { continue }
                let procName = String(cString: nameBuf).lowercased()
                switch procName {
                case "claude":
                    out.insert(.claudeCode)
                case "codex":
                    out.insert(.codex)
                case "agy", "antigravity":
                    out.insert(.antigravity)
                case "cursor-agent":
                    out.insert(.cursor)
                case "opencode":
                    out.insert(.openCode)
                case "aider":
                    out.insert(.aider)
                    aiderPids.append(pid)
                default:
                    if procName.hasPrefix("python"), processArgsContain(pid: pid, needle: "aider") {
                        out.insert(.aider)
                        aiderPids.append(pid)
                    }
                }
            }
        }

        return (out, aiderPids)
    }

    private static func processArgsContain(pid: pid_t, needle: String) -> Bool {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4, size < 65536 else { return false }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0 else { return false }
        let str = String(decoding: buf.prefix(min(size, 512)), as: UTF8.self).lowercased()
        return str.contains(needle)
    }

    /// Returns the current working directory of a running process (used for Aider CLI).
    static func workingDirectory(of pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.stride)
        let ret = proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size)
        guard ret == size else { return nil }
        return withUnsafePointer(to: &info.pvi_cdir.vip_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { cstr in
                let s = String(cString: cstr)
                return s.isEmpty ? nil : s
            }
        }
    }
}
