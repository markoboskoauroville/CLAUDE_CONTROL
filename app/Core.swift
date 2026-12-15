// Core.swift: the one logic of Claude Control, used by the menu-bar app and by the CLI (`claudectl`, which runs this same binary).
// Marko, 16.11.2026: "a menu bar item ... as soon as any of Claude's code sessions are running ... I can pause all the tasks
// which are happening and also resume them. Play pause button, simple."
// Marko, 5.12.2026: "Claude Control should recognize all sessions running and I can pause individual session or pause all."
//
// v8 (5.12.2026). What is paused is read from `ps` every time (a process in state T), never only from the state file.
// A session is: the `claude` root, everything below it, and the shell above it on the same terminal (the "guard").
// PAUSE of a session: guard first (so the shell never sees its job stop, never takes the terminal back and never echoes
// mouse reports at a prompt), then the tree, children first, the root last. RESUME: root first, then the tree, the guard last.
// The state file (~/Library/Application Support/Claude Control/paused.json) only remembers WHO asked (Marko's click, his
// own command, or an agent) and since when; a resume also continues every stopped process it finds, state file or not.
import Foundation

struct Proc { let pid: Int32; let ppid: Int32; let pgid: Int32; let tpgid: Int32; let stat: String; let tty: String; let cmd: String
    var stopped: Bool { stat.hasPrefix("T") } }
struct Stopped: Codable { var pid: Int32; var ppid: Int32; var depth: Int; var cmd: String; var root: Bool; var guardShell: Bool? }
struct SessionPause: Codable { var root: Int32; var name: String; var since: Double; var by: String; var items: [Stopped] }
struct PauseState: Codable { var version: Int; var sessions: [SessionPause] }
struct LegacyState: Codable { var since: Double; var items: [Stopped] }
struct Tool: Codable { var name: String; var pause: ToolAction; var resume: ToolAction; var status: ToolAction }
struct ToolAction: Codable { var cmd: [String]?; var method: String?; var url: String?; var jsonField: String?; var pausedWhen: String? }
struct ToolState { let name: String; let state: String }     // "paused" | "running" | "unreachable"

/// One Claude Code session as `ps` shows it now.
struct Session {
    let pid: Int32
    let name: String
    let folder: String
    let tty: String
    let procs: Int            // processes in the tree, the root included
    let stoppedProcs: Int     // of them in state T (the guard shell counted when it is stopped)
    let state: String         // "running" | "paused" (asked for, in the state file) | "stopped" (in state T, nobody asked here)
    let by: String?           // "marko" | "agent" for paused
    let since: Double?        // when the pause was asked, or when the stop was first seen
    let detached: Bool        // it has a terminal but is not that terminal's foreground job: it needs `fg` in its tab
    let typing: Bool          // the terminal that last received typing
    let sid: String           // Claude Code's session id (the conversation), "" when unknown
    let status: String        // Claude Code's own word: busy | idle | ...
    let soft: String          // the clean pause: "" | "asked" | "holding"
    var isStopped: Bool { state != "running" }
    var isPaused: Bool { isStopped || !soft.isEmpty }
}

enum Core {
    /// CLAUDECTL_TESTDIR: tests only. Only `claude`-named processes whose argv0 lives under that folder count, and all state lives there.
    static let testDir = ProcessInfo.processInfo.environment["CLAUDECTL_TESTDIR"]
    static var supportDir: URL {
        if let t = testDir { return URL(fileURLWithPath: t) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Claude Control")
    }
    static var stateURL: URL { supportDir.appendingPathComponent("paused.json") }
    static var seenURL: URL { supportDir.appendingPathComponent("seen.json") }
    static var toolsURL: URL {
        if let t = testDir { return URL(fileURLWithPath: t).appendingPathComponent("tools.json") }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/claude-control/tools.json")
    }
    static var namesDir: URL {
        if let t = testDir { return URL(fileURLWithPath: t).appendingPathComponent("sessions") }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/sessions")
    }
    static func envSeconds(_ key: String, _ d: Double) -> Double { Double(ProcessInfo.processInfo.environment[key] ?? "") ?? d }
    static let warnAfter: Double = 600                                               // "!" on a pause Marko asked for: 10 minutes
    static var orphanAfter: Double { envSeconds("CLAUDECTL_ORPHAN_AFTER", 60) }      // a stop nobody asked for is continued after this
    static var agentLimit: Double { envSeconds("CLAUDECTL_AGENT_LIMIT", 600) }       // a pause an agent asked for ends by itself after this
    static let lock = NSLock()                                                       // one pause/resume/watchdog at a time in this process

    // ------------------------------------------------------------ processes
    @discardableResult
    static func sh(_ exe: String, _ args: [String], timeout: Double = 8) -> (Int32, String) {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
        p.standardOutput = out; p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return (127, "") }
        var killed = false
        let t = DispatchWorkItem { killed = true; p.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: t)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit(); t.cancel()
        return (killed ? 124 : p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// nil when `ps` itself failed: the caller must then change nothing (a failed look is not "no sessions").
    static func processes() -> [Proc]? {
        let (rc, text) = sh("/bin/ps", ["-axww", "-o", "pid=,ppid=,pgid=,tpgid=,stat=,tty=,command="])
        guard rc == 0 else { return nil }
        var list: [Proc] = []
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 6, omittingEmptySubsequences: true)
            guard parts.count == 7, let pid = Int32(parts[0]), let pp = Int32(parts[1]) else { continue }
            list.append(Proc(pid: pid, ppid: pp, pgid: Int32(parts[2]) ?? 0, tpgid: Int32(parts[3]) ?? 0, stat: String(parts[4]),
                             tty: String(parts[5]), cmd: String(parts[6]).trimmingCharacters(in: .whitespaces)))
        }
        return list.isEmpty ? nil : list
    }

    static func argv0(_ cmd: String) -> String { String(cmd.split(separator: " ", maxSplits: 1).first ?? "") }

    /// A Claude Code CLI: argv0 is a file named exactly `claude` (not inside an .app), or node running @anthropic-ai/claude-code.
    static func isClaude(_ p: Proc) -> Bool {
        let a = argv0(p.cmd)
        let base = (a as NSString).lastPathComponent
        if let t = testDir { return base == "claude" && a.hasPrefix(t) }
        if p.cmd.contains(".app/") { return false }
        if base == "claude" { return true }
        if base == "node" && p.cmd.contains("@anthropic-ai/claude-code") { return true }
        return false
    }
    static let shells: Set<String> = ["zsh", "bash", "sh", "fish", "dash", "ksh", "tcsh", "csh"]
    static func isShell(_ p: Proc) -> Bool {
        var a = argv0(p.cmd)
        if a.hasPrefix("-") { a.removeFirst() }
        return shells.contains((a as NSString).lastPathComponent)
    }

    /// Never stopped, with everything below them: this app, the CLI, the voice server, Macro Recorder's app, Talk Mode, Voice to Text,
    /// Firefox, Tailscale, Connection Keeper.
    static let protectedWords = ["claude control", "claudecontrol", "claudectl", "mantra_voice", "voice engine", "macro recorder", "macrorecorder",
                                 "talk mode", "talkmode", "voice to text", "firefox", "tailscale", "connection keeper", "connection-keeper",
                                 "connectionkeeper", "chatd.py", "hammerspoon"]
    static func isProtected(_ p: Proc, voicePids: Set<Int32>) -> Bool {
        if p.pid == getpid() || voicePids.contains(p.pid) { return true }
        let c = p.cmd.lowercased()
        return protectedWords.contains { c.contains($0) }
    }
    /// v14: lsof is asked every 30 s, or at once when a process it named is gone (the voice server is never stopped, so a
    /// restarted one must be known soon; its command line is protected by name as well).
    private static let voiceLock = NSLock()
    private static var voiceSeen: (at: Double, pids: Set<Int32>) = (-100, [])
    static func voiceServerPids() -> Set<Int32> {
        if testDir != nil { return [] }
        voiceLock.lock(); defer { voiceLock.unlock() }
        let now = ProcessInfo.processInfo.systemUptime
        if now - voiceSeen.at < 30, voiceSeen.pids.allSatisfy({ kill($0, 0) == 0 || errno == EPERM }) { return voiceSeen.pids }
        let (_, o) = sh("/usr/sbin/lsof", ["-ti", "tcp:8837", "-sTCP:LISTEN"], timeout: 4)
        voiceSeen = (now, Set(o.split(separator: "\n").compactMap { Int32($0) }))
        return voiceSeen.pids
    }

    /// One session's processes. `members`: the root (depth 0) and everything below it, protected subtrees left out.
    /// `guardShell`: the shell right above the root on the same terminal.
    struct Tree {
        let root: Proc
        let members: [(Proc, Int)]
        let guardShell: Proc?
        var anyStopped: Bool { members.contains { $0.0.stopped } || (guardShell?.stopped ?? false) }
        /// The session itself stands still: its root or the shell above it. A stopped child alone is that child's own business.
        var frozen: Bool { root.stopped || (guardShell?.stopped ?? false) }
        var detached: Bool { root.tty != "??" && root.tpgid > 0 && root.tpgid != root.pgid && !(guardShell?.stopped ?? false) }
    }
    static func scan() -> [Tree]? {
        guard let all = processes() else { return nil }
        var kids: [Int32: [Proc]] = [:]
        for p in all { kids[p.ppid, default: []].append(p) }
        let voice = voiceServerPids()
        let byPid = Dictionary(all.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        func hasClaudeAncestor(_ p: Proc) -> Bool {       // a forked copy of claude below a claude is part of that session, not a new one
            var q = byPid[p.ppid], hops = 0
            while let x = q, hops < 64 { if isClaude(x) { return true }; q = byPid[x.ppid]; hops += 1 }
            return false
        }
        let roots = all.filter { isClaude($0) && !isProtected($0, voicePids: voice) && !hasClaudeAncestor($0) }
        var trees: [Tree] = []
        for r in roots {
            var seen = Set<Int32>(), members: [(Proc, Int)] = []
            func walk(_ p: Proc, _ d: Int) {
                if seen.contains(p.pid) || isProtected(p, voicePids: voice) { return }
                seen.insert(p.pid); members.append((p, d))
                for c in kids[p.pid] ?? [] { walk(c, d + 1) }
            }
            walk(r, 0)
            var g: Proc? = nil
            if r.tty != "??", let par = byPid[r.ppid], par.pid > 1, par.tty == r.tty, isShell(par), !isProtected(par, voicePids: voice) { g = par }
            trees.append(Tree(root: r, members: members, guardShell: g))
        }
        return trees.sorted { $0.root.pid < $1.root.pid }
    }
    static func ownSessionRoot() -> Int32? {              // the session this CLI was started from, if any
        guard let all = processes() else { return nil }
        let byPid = Dictionary(all.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        var q = byPid[getpid()], hops = 0
        while let x = q, hops < 64 { if isClaude(x) { return x.pid }; q = byPid[x.ppid]; hops += 1 }
        return nil
    }

    // ------------------------------------------------------------ names and folders
    static func sessionFile(_ pid: Int32) -> [String: Any]? {
        guard let d = try? Data(contentsOf: namesDir.appendingPathComponent("\(pid).json")) else { return nil }
        return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
    }
    static func cwd(_ pid: Int32) -> String {
        if testDir != nil { return "test" }
        let (_, o) = sh("/usr/sbin/lsof", ["-a", "-d", "cwd", "-p", String(pid), "-Fn"], timeout: 4)
        for l in o.split(separator: "\n") where l.hasPrefix("n") { return String(l.dropFirst()) }
        return "?"
    }
    static func nameAndFolder(_ pid: Int32) -> (String, String) {
        let j = sessionFile(pid)
        let folder = (j?["cwd"] as? String) ?? cwd(pid)
        if let n = j?["name"] as? String, !n.trimmingCharacters(in: .whitespaces).isEmpty { return (n, folder) }
        return ("\((folder as NSString).lastPathComponent) \(pid)", folder)
    }
    static func ttyTyped(_ tty: String) -> Double {       // when the terminal last handed typing to a reader
        guard tty != "??" else { return 0 }
        var st = stat()
        guard stat("/dev/" + tty, &st) == 0 else { return 0 }
        return Double(st.st_atimespec.tv_sec)
    }

    // ------------------------------------------------------------ state file (who asked, since when)
    static func loadState() -> PauseState {
        guard let d = try? Data(contentsOf: stateURL) else { return PauseState(version: 2, sessions: []) }
        if let s = try? JSONDecoder().decode(PauseState.self, from: d) { return s }
        if let l = try? JSONDecoder().decode(LegacyState.self, from: d) {          // v1-v7: one list for everything
            let root = l.items.first { $0.root }?.pid ?? l.items.first?.pid ?? 0
            return PauseState(version: 2, sessions: [SessionPause(root: root, name: "", since: l.since, by: "marko", items: l.items)])
        }
        return PauseState(version: 2, sessions: [])
    }
    static func saveState(_ s: PauseState) {
        try? FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        if s.sessions.isEmpty { try? FileManager.default.removeItem(at: stateURL); return }
        if let d = try? JSONEncoder().encode(s) { try? d.write(to: stateURL, options: .atomic) }
    }
    static func loadSeen() -> [String: Double] {
        guard let d = try? Data(contentsOf: seenURL) else { return [:] }
        return (try? JSONDecoder().decode([String: Double].self, from: d)) ?? [:]
    }
    static func saveSeen(_ s: [String: Double]) {
        try? FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        if s.isEmpty { try? FileManager.default.removeItem(at: seenURL); return }
        if let d = try? JSONEncoder().encode(s) { try? d.write(to: seenURL, options: .atomic) }
    }
    static func pidAlive(_ pid: Int32) -> Bool { kill(pid, 0) == 0 || errno == EPERM }

    // ------------------------------------------------------------ pause / resume of sessions
    /// Stops the given sessions (nil = all). The pids are written to the state file BEFORE the signal goes out.
    @discardableResult
    static func pauseSessions(only: Set<Int32>? = nil, by: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        voiceLock.lock(); voiceSeen.at = -100; voiceLock.unlock()          // v14: before anything is stopped the voice server is looked up afresh
        guard let first = scan() else { return 0 }
        var st = loadState()
        var count = 0
        let now = Date().timeIntervalSince1970
        for t0 in first where only == nil || only!.contains(t0.root.pid) {
            let root = t0.root.pid
            if !st.sessions.contains(where: { $0.root == root }) {
                st.sessions.append(SessionPause(root: root, name: nameAndFolder(root).0, since: now, by: by, items: []))
            }
            func idx() -> Int { st.sessions.firstIndex { $0.root == root }! }
            if let g = t0.guardShell, !g.stopped, !st.sessions[idx()].items.contains(where: { $0.pid == g.pid }) {
                st.sessions[idx()].items.append(Stopped(pid: g.pid, ppid: g.ppid, depth: -1, cmd: String(g.cmd.prefix(300)), root: false, guardShell: true))
                saveState(st)
                if kill(g.pid, SIGSTOP) == 0 { count += 1 }
                usleep(60_000)
            }
            for pass in 0..<4 {
                guard let t = (pass == 0 ? first : scan())?.first(where: { $0.root.pid == root }) else { break }
                let known = Set(st.sessions[idx()].items.map { $0.pid })
                let fresh = t.members.filter { !known.contains($0.0.pid) && !$0.0.stopped }.sorted { $0.1 > $1.1 }   // children before parents
                if fresh.isEmpty { break }
                for (p, d) in fresh {
                    st.sessions[idx()].items.append(Stopped(pid: p.pid, ppid: p.ppid, depth: d, cmd: String(p.cmd.prefix(300)), root: d == 0, guardShell: nil))
                }
                saveState(st)
                for (p, _) in fresh where kill(p.pid, SIGSTOP) == 0 { count += 1 }
                if pass < 3 { usleep(150_000) }
            }
        }
        saveState(st)
        return count
    }

    /// Continues the given sessions (nil = all): what the state file lists AND every stopped process `ps` shows in their
    /// trees, so a lost or stale state file never leaves a session frozen. Returns (signals sent, notes for the person).
    @discardableResult
    static func resumeSessions(only: Set<Int32>? = nil) -> (Int, [String]) {
        lock.lock(); defer { lock.unlock() }
        var st = loadState()
        let trees = scan()
        var n = 0
        var guards: [Int32] = []
        var done = Set<Int32>()
        func cont(_ pid: Int32) { if !done.contains(pid), kill(pid, SIGCONT) == 0 { n += 1 }; done.insert(pid) }
        let liveRoots = Set((trees ?? []).map { $0.root.pid })
        for s in st.sessions where only == nil || only!.contains(s.root) {
            for i in s.items.filter({ $0.guardShell != true }).sorted(by: { $0.depth < $1.depth }) { cont(i.pid) }      // parents first
            guards += s.items.filter { $0.guardShell == true }.map { $0.pid }
        }
        for t in trees ?? [] where only == nil || only!.contains(t.root.pid) {
            for (p, _) in t.members.sorted(by: { $0.1 < $1.1 }) where p.stopped { cont(p.pid) }
            if let g = t.guardShell, g.stopped { guards.append(g.pid) }
        }
        if !guards.isEmpty { usleep(200_000); for g in guards { cont(g) } }          // the shell last: its job is running again when it looks
        // the entries leave the state file once the signals went out; with ps unreadable only the named or dead ones leave
        st.sessions.removeAll { s in (only == nil || only!.contains(s.root)) }
        if trees != nil { st.sessions.removeAll { !liveRoots.contains($0.root) } }
        saveState(st)
        var seen = loadSeen()
        for pid in done { seen[String(pid)] = nil; seen[String(pid) + ".told"] = nil }
        if only == nil { seen = [:] }
        saveSeen(seen)
        // the truth afterwards
        var notes: [String] = []
        usleep(250_000)
        for t in scan() ?? [] where only == nil || only!.contains(t.root.pid) {
            if t.detached {
                quietTerminal(t.root.tty)
                notes.append("\(nameAndFolder(t.root.pid).0): its terminal went back to the shell. Type fg in that tab to bring it back.")
            } else if t.anyStopped {
                notes.append("\(nameAndFolder(t.root.pid).0): still stopped after the signal.")
            }
        }
        return (n, notes)
    }

    /// A session whose terminal went back to the shell left mouse and focus reporting switched on, so every mouse move is
    /// printed at the prompt. Output side only, and only for such a terminal: switch those reports off. Claude Code switches
    /// its own modes on again when it is brought back with `fg`.
    static func quietTerminal(_ tty: String) {
        guard tty != "??", !tty.contains("/"), !tty.contains(".") else { return }
        let fd = open("/dev/" + tty, O_WRONLY | O_NOCTTY | O_NONBLOCK)
        guard fd >= 0 else { return }
        let seq = Array("\u{1b}[?1000l\u{1b}[?1002l\u{1b}[?1003l\u{1b}[?1006l\u{1b}[?1004l".utf8)
        _ = seq.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        close(fd)
    }

    // ------------------------------------------------------------ the list, from ps
    static func sessions(_ given: [Tree]? = nil) -> [Session]? {
        guard let trees = given ?? scan() else { return nil }
        let st = loadState(), seen = loadSeen()
        let newest = trees.map { ttyTyped($0.root.tty) }.max() ?? 0
        let now = Date().timeIntervalSince1970
        return trees.map { t in
            let (name, folder) = nameAndFolder(t.root.pid)
            let entry = st.sessions.first { $0.root == t.root.pid }
            let stoppedN = t.members.filter { $0.0.stopped }.count + ((t.guardShell?.stopped ?? false) ? 1 : 0)
            let state = t.frozen ? (entry != nil ? "paused" : "stopped") : (entry != nil && t.anyStopped ? "paused" : "running")
            let typed = ttyTyped(t.root.tty)
            var by: String? = nil, since: Double? = nil
            if state == "paused" { by = entry?.by; since = entry?.since }
            if state == "stopped" { since = seen[String(t.root.pid)] }
            let typing = typed > 0 && typed == newest && now - typed < 900
            let j = sessionFile(t.root.pid)
            let sid = (j?["sessionId"] as? String) ?? ""
            return Session(pid: t.root.pid, name: name, folder: folder, tty: t.root.tty, procs: t.members.count, stoppedProcs: stoppedN,
                           state: state, by: by, since: since, detached: t.detached, typing: typing,
                           sid: sid, status: (j?["status"] as? String) ?? "", soft: Reg.softState(sid))
        }
    }

    /// Run every few seconds by the app (and by `claudectl watchdog`): keeps the files true and ends stops nobody asked for.
    /// Returns the notices to show.
    static func watchdog(_ given: [Tree]? = nil) -> [String] {
        guard let trees = given ?? scan() else { return [] }          // ps failed: touch nothing
        var notes: [String] = []
        var toResume: [(Int32, String)] = []
        lock.lock()
        var st = loadState()
        let seen = loadSeen()
        let now = Date().timeIntervalSince1970
        let live = Set(trees.map { $0.root.pid })
        let before = st.sessions.count
        // an entry leaves only when ps shows its session gone, or running again in every process
        // (not in its first seconds: a pause in another process writes the entry before it sends the signals)
        st.sessions.removeAll { s in
            if !live.contains(s.root) { return true }
            return now - s.since > 5 && !(trees.first { $0.root.pid == s.root }?.anyStopped ?? false)
        }
        if st.sessions.count != before { saveState(st) }
        var newSeen: [String: Double] = [:]
        for t in trees where t.anyStopped {
            let key = String(t.root.pid), name = nameAndFolder(t.root.pid).0
            if let e = st.sessions.first(where: { $0.root == t.root.pid }) {
                if e.by != "marko", now - e.since > agentLimit {
                    toResume.append((t.root.pid, "\(name) was paused by an agent for over \(Int(agentLimit / 60)) min. Claude Control resumed it."))
                }
                continue
            }
            guard t.frozen else { continue }
            let first = seen[key] ?? now
            newSeen[key] = first
            if t.detached {
                if seen[key + ".told"] == nil {
                    quietTerminal(t.root.tty)
                    notes.append("\(name) is suspended in its terminal, not by Claude Control. Type fg in that tab to bring it back.")
                }
                newSeen[key + ".told"] = 1
            } else if seen[key + ".tried"] != nil {
                newSeen[key + ".tried"] = 1                      // one try per stop: something else holds it, say so once and leave it
            } else if now - first > orphanAfter {
                newSeen[key + ".tried"] = 1
                toResume.append((t.root.pid, "\(name) was stopped for over \(Int(orphanAfter)) s and nobody had paused it here. Claude Control resumed it."))
            }
        }
        if newSeen != seen { saveSeen(newSeen) }
        lock.unlock()
        for (pid, note) in toResume {
            let (_, more) = resumeSessions(only: [pid])
            notes.append(note); notes += more
        }
        return notes
    }

    // ------------------------------------------------------------ the registered tools (Macro Recorder, ...)
    /// Queen is retired (Marko, 5.12.2026): an entry with that name is ignored, its API is never called.
    static func loadTools() -> [Tool] {
        guard let d = try? Data(contentsOf: toolsURL) else { return [] }
        return ((try? JSONDecoder().decode([Tool].self, from: d)) ?? []).filter { !$0.name.lowercased().contains("queen") }
    }
    static func run(_ a: ToolAction) -> String? {
        if let c = a.cmd, let exe = c.first {
            let path = exe.hasPrefix("/") ? exe : "/usr/bin/env"
            let (rc, o) = sh(path, exe.hasPrefix("/") ? Array(c.dropFirst()) : c, timeout: 8)
            return rc == 0 ? o : nil
        }
        if let u = a.url {
            let (rc, o) = sh("/usr/bin/curl", ["-s", "-f", "-m", "5", "-X", a.method ?? "GET", u], timeout: 8)
            return rc == 0 ? o : nil
        }
        return nil
    }
    static func toolState(_ t: Tool) -> ToolState {
        guard let o = run(t.status) else { return ToolState(name: t.name, state: "unreachable") }
        if let f = t.status.jsonField {
            if let j = try? JSONSerialization.jsonObject(with: Data(o.utf8)) as? [String: Any], let b = j[f] as? Bool {
                return ToolState(name: t.name, state: b ? "paused" : "running")
            }
            return ToolState(name: t.name, state: "unreachable")
        }
        let want = t.status.pausedWhen ?? "paused"
        return ToolState(name: t.name, state: o.trimmingCharacters(in: .whitespacesAndNewlines) == want ? "paused" : "running")
    }
    static func toolStates() -> [ToolState] { loadTools().map(toolState) }

    /// Every tool gets its call at the same time, on its own thread: a tool that does not answer delays nobody.
    static func toolsDo(_ pause: Bool) -> () -> [String] {
        let tools = loadTools()
        let group = DispatchGroup()
        var results = [String?](repeating: nil, count: tools.count)
        let l = NSLock()
        for (i, t) in tools.enumerated() {
            DispatchQueue.global().async(group: group) {
                let ok = run(pause ? t.pause : t.resume) != nil
                l.lock(); results[i] = "\(t.name): " + (ok ? (pause ? "paused" : "resumed") : "NOT REACHED"); l.unlock()
            }
        }
        return {
            _ = group.wait(timeout: .now() + 10)
            l.lock(); defer { l.unlock() }
            return results.enumerated().map { $0.element ?? "\(tools[$0.offset].name): NO ANSWER" }
        }
    }

    // ------------------------------------------------------------ all together
    static func pauseAll(by: String) -> String {
        let tools = toolsDo(true)
        let n = pauseSessions(by: by)
        return (["Claude sessions: \(n) process(es) stopped"] + tools()).joined(separator: "\n")
    }
    static func resumeAll() -> String {
        let (n, notes) = resumeSessions()
        let tools = toolsDo(false)
        return (["Claude sessions: \(n) process(es) continued"] + notes + tools()).joined(separator: "\n")
    }

    /// pid, or a part of the name (case ignored). More than one match is an error, so nothing is paused by a guess.
    static func find(_ what: String) -> (Session?, String) {
        guard let ss = sessions() else { return (nil, "ps did not answer") }
        if let pid = Int32(what) { if let s = ss.first(where: { $0.pid == pid }) { return (s, "") } }
        let w = what.lowercased()
        let exact = ss.filter { $0.name.lowercased() == w }
        let m = exact.isEmpty ? ss.filter { $0.name.lowercased().contains(w) } : exact
        if m.count == 1 { return (m[0], "") }
        if m.isEmpty { return (nil, "no session \"\(what)\". Sessions: " + ss.map { "\($0.pid) \($0.name)" }.joined(separator: ", ")) }
        return (nil, "\"\(what)\" fits \(m.count) sessions: " + m.map { "\($0.pid) \($0.name)" }.joined(separator: ", "))
    }

    static func clock(_ t: Double) -> String {
        let f = DateFormatter(); f.dateFormat = "HH:mm"
        return f.string(from: Date(timeIntervalSince1970: t))
    }
    static func summary(_ ss: [Session]) -> String {
        let p = ss.filter { $0.isStopped }.count
        if ss.isEmpty { return "CLAUDE no session" }
        return "CLAUDE \(ss.count) session\(ss.count == 1 ? "" : "s")" + (p > 0 ? " · \(p) paused" : " · all running")
    }
    static func line(_ s: Session) -> String {
        let w: String = s.state == "running" ? "RUNNING" : (s.state == "paused" ? "PAUSED " : "STOPPED")
        var l = "  \(w) pid \(s.pid)  \(s.name)  \(s.folder)  (\(s.procs) process\(s.procs == 1 ? "" : "es")"
        if s.stoppedProcs > 0 { l += ", \(s.stoppedProcs) stopped" }
        l += ")"
        if s.state == "paused" {
            l += "  paused by " + (s.by ?? "?")
            if let t = s.since { l += " since " + clock(t) }
        }
        if s.state == "stopped" {
            l += "  NOT paused here"
            if let t = s.since { l += ", seen stopped since " + clock(t) }
        }
        if s.soft == "holding" { l += "  HELD AT A STEP (clean pause)" }
        if s.soft == "asked" { l += "  clean pause asked: holds at its next step" }
        if s.state == "running" && s.soft.isEmpty && !s.status.isEmpty { l += "  " + (s.status == "busy" ? "working" : (s.status == "idle" ? "waiting for you" : s.status)) }
        if s.detached { l += "  NEEDS fg IN ITS TAB" }
        if s.typing { l += "  (last typed in)" }
        return l
    }
    static func statusText() -> String {
        guard let ss = sessions() else { return "UNKNOWN: ps did not answer" }
        var out = [summary(ss)]
        for s in ss { out.append(line(s)) }
        for t in toolStates() { out.append("  \(t.state.uppercased())  \(t.name)") }
        let now = Date().timeIntervalSince1970
        for s in ss where s.state == "paused" {
            if let since = s.since, now - since > warnAfter {
                out.append("WARNING: \(s.name) paused for \(Int((now - since) / 60)) min. API connections may time out; the session will retry or report errors.")
            }
        }
        return out.joined(separator: "\n")
    }
    static func listJSON() -> String {
        let arr: [[String: Any]] = (sessions() ?? []).map { s in
            var d: [String: Any] = ["pid": Int(s.pid), "name": s.name, "folder": s.folder, "tty": s.tty, "state": s.state,
                                    "processes": s.procs, "stopped": s.stoppedProcs, "needs_fg": s.detached, "last_typed_in": s.typing,
                                    "session_id": s.sid, "status": s.status, "clean_pause": s.soft]
            if let b = s.by { d["by"] = b }
            if let t = s.since { d["since"] = Int(t) }
            return d
        }
        guard let d = try? JSONSerialization.data(withJSONObject: arr, options: [.prettyPrinted, .sortedKeys]) else { return "[]" }
        return String(decoding: d, as: UTF8.self)
    }
}

enum CLI {
    static let words = ["pause", "resume", "status", "list", "watchdog", "sessions", "reopen", "park", "forget", "mark-restart", "command"]
    static func run(_ a: [String]) -> Int32 {
        let by = Core.ownSessionRoot() != nil ? "agent" : "marko"       // typed by him in a plain terminal, or run by a session
        let target = a.dropFirst(2).first { !$0.hasPrefix("--") }
        switch a[1] {
        case "pause" where a.contains("--clean"):        // held by the hook at the next step, nothing frozen
            guard Reg.hookInstalled else { print("the clean pause needs the PreToolUse hook in ~/.claude/settings.json"); return 1 }
            if let t = target {
                let (s, err) = Core.find(t)
                guard let s else { print(err); return 1 }
                guard !s.sid.isEmpty else { print("\(s.name): no session id known"); return 1 }
                Reg.softSet(s.sid); print("\(s.name): clean pause asked, it holds at its next step")
            } else { Reg.softSet(nil); print("clean pause asked for every session: each holds at its next step") }
        case "pause":
            if let t = target {
                let (s, err) = Core.find(t)
                guard let s else { print(err); return 1 }
                let n = Core.pauseSessions(only: [s.pid], by: by)
                print("\(s.name) (pid \(s.pid)): \(n) process(es) stopped")
            } else { print(Core.pauseAll(by: by)) }
        case "resume":
            if let t = target {
                let (s, err) = Core.find(t)
                guard let s else { print(err); return 1 }
                if !s.sid.isEmpty { Reg.softClear(s.sid) }
                let (n, notes) = Core.resumeSessions(only: [s.pid])
                print((["\(s.name) (pid \(s.pid)): \(n) process(es) continued"] + notes).joined(separator: "\n"))
            } else { Reg.softClear(nil); print(Core.resumeAll()) }
        case "status": print(Core.statusText())
        case "sessions":                                   // what can be brought back, and what was closed
            let reg = Core.scan().map { Reg.sync($0) } ?? Reg.load()
            let r = Reg.resumable(reg), c = Reg.closed(reg)
            print("TO BRING BACK: \(r.count)"); for e in r { print(Reg.line(e)) }
            print("CLOSED: \(c.count)"); for e in c { print(Reg.line(e)) }
        case "reopen":                                     // claudectl reopen [all | part of a name | session id]
            let reg = Core.scan().map { Reg.sync($0) } ?? Reg.load()
            var list = Reg.resumable(reg)
            if let t = target, t != "all" {
                let w = t.lowercased()
                list = reg.filter { $0.state != "live" && ($0.id == t || $0.name.lowercased().contains(w)) }
            }
            if list.isEmpty { print("nothing to bring back"); return 1 }
            for n in Reg.reopen(list) { print(n) }
            print("\(list.count) session(s) sent to iTerm")
        case "park":                                       // stop every session, keep them to be continued (no shutdown from here)
            if by == "agent" { print("park is Marko's: a session does not stop the others"); return 1 }
            let (n, left) = Reg.park()
            print("\(n) session(s) stopped and kept. Bring them back with: claudectl reopen all")
            for l in left { print("still running: \(l)") }
        case "mark-restart":                               // what the app does when macOS shuts down (tests: CLAUDECTL_TESTDIR)
            Reg.markShutdown(); print("every open session is kept to be resumed")
        case "command":                                    // the exact line RESUME SESSIONS writes into iTerm, per session
            let reg = Core.scan().map { Reg.sync($0) } ?? Reg.load()
            for e in reg where e.state != "ended" { print("\(e.state)  \(e.name)\n  " + Reg.command(e)) }
        case "forget":
            let reg = Reg.load()
            Reg.setState(Set(reg.filter { $0.state != "live" }.map { $0.id }), nil); print("forgotten")
        case "list":
            if a.contains("--json") { print(Core.listJSON()) }
            else if let ss = Core.sessions() { print(Core.summary(ss)); for s in ss { print(Core.line(s)) } }
            else { print("UNKNOWN: ps did not answer"); return 1 }
        case "watchdog": for n in Core.watchdog() { print(n) }
        default: print("claudectl pause [pid|name] [--clean] | resume [pid|name] | status | list [--json] | sessions | reopen [all|name|id] | park | forget")
        }
        return 0
    }
}
