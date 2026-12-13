// Registry.swift (v9): what Claude Control remembers on disk, so a session can be brought back after a restart or a crash.
// Marko, 12.12.2026: "it needs to store the state of Claude, and if everything crashes, if I click on Resume, then it just
// continues where we have left ... as small files as possible ... if I shut down computer by accident, I can just resume
// the last session." and "stop all sessions and close the computer, and then next time I open, resume all session will work."
// and "iTerm is the app where I run Claude Code from, so it should be started and typed commands to resume sessions."
//
// Claude Code itself writes every conversation to ~/.claude/projects/<folder>/<sessionId>.jsonl after every message, and
// `claude --resume <sessionId>` continues it. So this file keeps only a few hundred bytes per session: which conversation,
// which folder, its name, whether it was working, and its last prompt (for the menu).
//   sessions.json   the registry (state: live | ended | interrupted | parked | reopening)
//   soft/all, soft/<sessionId>          a clean pause was asked (the PreToolUse hook holds the session at its next step)
//   soft/wait.<sessionId>               that session is being held right now
import Foundation

struct Entry: Codable, Equatable {
    var id: String            // Claude Code's session id (the conversation)
    var pid: Int32
    var cwd: String
    var name: String
    var args: [String]        // --model X, --add-dir X as it was started (permission flags are never carried over)
    var status: String        // Claude Code's own word: busy | idle | ...
    var seen: Double          // when this app last saw it alive
    var state: String
    var lastPrompt: String?
    var changed: Double?      // Claude Code's updatedAt when the last prompt was read
    var ended: Double?
    var reopened: Double?     // v11: when RESUME SESSIONS last sent it to iTerm
}

enum Reg {
    static var url: URL { Core.supportDir.appendingPathComponent("sessions.json") }
    static var softDir: URL { Core.supportDir.appendingPathComponent("soft") }
    static let lock = NSLock()
    static var lastWrite: Double = 0
    static var pathCache: [String: String] = [:]
    static var lastScan: [String: Double] = [:]
    /// v11: set when macOS says it is shutting down or restarting. Until then the registry stops following ps, so sessions
    /// killed by the shutdown are kept as "interrupted" (to be resumed), never written down as "ended".
    static var frozenUntil: Double = 0

    /// When this Mac was started. A session last seen alive before that died with the machine.
    static let bootTime: Double = {
        if let t = Double(ProcessInfo.processInfo.environment["CLAUDECTL_BOOT"] ?? "") { return t }
        var tv = timeval(); var size = MemoryLayout<timeval>.size
        var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        if sysctl(&mib, 2, &tv, &size, nil, 0) != 0 { return 0 }
        return Double(tv.tv_sec)
    }()

    static func load() -> [Entry] {
        guard let d = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([Entry].self, from: d)) ?? []
    }
    static func save(_ e: [Entry]) {
        try? FileManager.default.createDirectory(at: Core.supportDir, withIntermediateDirectories: true)
        let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
        if let d = try? enc.encode(e) { try? d.write(to: url, options: .atomic) }
        lastWrite = Date().timeIntervalSince1970
    }

    /// --model, --add-dir and --permission-mode as the session was started. Nothing else is carried over, and nothing
    /// that skips permission prompts (bypassPermissions, --dangerously-skip-permissions) is ever carried or added.
    static func flags(_ cmd: String) -> [String] {
        let t = cmd.split(separator: " ").map(String.init)
        var out: [String] = [], i = 1
        while i < t.count {
            if ["--model", "--add-dir", "--permission-mode"].contains(t[i]), i + 1 < t.count, !t[i + 1].hasPrefix("-") {
                if !(t[i] == "--permission-mode" && t[i + 1] == "bypassPermissions") { out += [t[i], t[i + 1]] }
                i += 2; continue
            }
            i += 1
        }
        return out
    }

    /// v11: macOS is shutting down or restarting. Every session alive now, and any that ended in the last 2 minutes (iTerm
    /// may have been closed first), is kept to be resumed; the registry then stops following ps for 5 minutes.
    static func markShutdown() {
        lock.lock(); defer { lock.unlock() }
        let now = Date().timeIntervalSince1970
        frozenUntil = now + 300
        var reg = load()
        for i in reg.indices where reg[i].state == "live" || reg[i].state == "reopening" || (reg[i].state == "ended" && now - reg[i].seen < 120) {
            reg[i].state = "interrupted"; reg[i].ended = now
        }
        save(reg)
    }

    /// Brings the registry level with what runs now. Called every few seconds; writes only when something changed.
    @discardableResult
    static func sync(_ trees: [Core.Tree]) -> [Entry] {
        lock.lock(); defer { lock.unlock() }
        var reg = load()
        if Date().timeIntervalSince1970 < frozenUntil { return reg }       // shutting down: what was open stays as it was
        let before = reg
        let now = Date().timeIntervalSince1970
        var liveIds = Set<String>()
        for t in trees {
            guard let j = Core.sessionFile(t.root.pid), let id = j["sessionId"] as? String, !id.isEmpty else { continue }
            liveIds.insert(id)
            let (name, folder) = Core.nameAndFolder(t.root.pid)
            let status = (j["status"] as? String) ?? ""
            let upd = ((j["updatedAt"] as? Double) ?? 0) / 1000
            let at = reg.firstIndex { $0.id == id }
            var e = at != nil ? reg[at!] : Entry(id: id, pid: t.root.pid, cwd: folder, name: name, args: [], status: status, seen: now,
                                                 state: "live", lastPrompt: nil, changed: nil, ended: nil)
            if e.state == "parked" && e.pid == t.root.pid {          // it was told to stop and has not gone yet
                e.seen = now
            } else {
                let was = e.status
                e.pid = t.root.pid; e.cwd = folder; e.name = name; e.args = flags(t.root.cmd); e.status = status
                e.state = "live"; e.ended = nil; e.seen = now; e.changed = upd
                // the transcript is read only when a new prompt went in (waiting -> working), or when none is known yet (once a minute)
                if (status == "busy" && was != "busy") || (e.lastPrompt == nil && now - (lastScan[id] ?? 0) > 60) {
                    lastScan[id] = now
                    if let p = lastPrompt(id) { e.lastPrompt = p }
                }
            }
            if let at { reg[at] = e } else { reg.append(e) }
        }
        for i in reg.indices {
            if reg[i].state == "live" && !liveIds.contains(reg[i].id) {
                reg[i].state = reg[i].seen < bootTime ? "interrupted" : "ended"
                reg[i].ended = reg[i].seen
            }
            if reg[i].state == "parked" && !liveIds.contains(reg[i].id) && reg[i].ended == nil { reg[i].ended = now }
            if reg[i].state == "reopening" && now - (reg[i].ended ?? 0) > 120 { reg[i].state = "interrupted" }   // it never came up
        }
        // keep: everything alive or waiting to be brought back (30 days), and the 10 newest closed ones
        let month: Double = 30 * 86400
        reg.removeAll { $0.state != "live" && now - $0.seen > month }
        let closed = reg.filter { $0.state == "ended" }.sorted { $0.seen > $1.seen }
        if closed.count > 10 { let drop = Set(closed.dropFirst(10).map { $0.id }); reg.removeAll { drop.contains($0.id) } }
        func bare(_ l: [Entry]) -> [Entry] { l.map { var x = $0; x.seen = 0; return x } }
        if bare(reg) != bare(before) || now - lastWrite > 20 { save(reg) }
        return reg
    }

    /// Sessions that can be brought back: they died with the machine, or were stopped to be continued later.
    static func resumable(_ reg: [Entry]) -> [Entry] { reg.filter { $0.state == "interrupted" || $0.state == "parked" }.sorted { $0.seen > $1.seen } }
    static func closed(_ reg: [Entry]) -> [Entry] { reg.filter { $0.state == "ended" }.sorted { $0.seen > $1.seen } }

    static func setState(_ ids: Set<String>, _ state: String?) {          // nil = forget
        lock.lock(); defer { lock.unlock() }
        var reg = load()
        let now = Date().timeIntervalSince1970
        if let state {
            for i in reg.indices where ids.contains(reg[i].id) { reg[i].state = state; reg[i].ended = now; if state == "reopening" { reg[i].reopened = now } }
        } else { reg.removeAll { ids.contains($0.id) } }
        save(reg)
    }

    // ------------------------------------------------------------ the last prompt, from Claude Code's own transcript
    static func transcript(_ id: String) -> String? {
        if let p = pathCache[id] { return p }
        let base = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects")
        guard let dirs = try? FileManager.default.contentsOfDirectory(atPath: base.path) else { return nil }
        for d in dirs {
            let p = base.appendingPathComponent(d).appendingPathComponent(id + ".jsonl").path
            if FileManager.default.fileExists(atPath: p) { pathCache[id] = p; return p }
        }
        return nil
    }
    static func lastPrompt(_ id: String) -> String? {
        guard let path = transcript(id), let fh = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? fh.close() }
        let size = (try? fh.seekToEnd()) ?? 0
        // a prompt can lie far back behind tool results and pictures: look at the last 1 MB, then 6, then 30
        for take in [UInt64(1_000_000), 6_000_000, 30_000_000] {
            try? fh.seek(toOffset: size > take ? size - take : 0)
            guard let data = try? fh.readToEnd() else { return nil }
            if let p = promptIn(String(decoding: data, as: UTF8.self)) { return p }
            if size <= take { break }
        }
        return nil
    }
    static func promptIn(_ text: String) -> String? {
        for line in text.split(separator: "\n").reversed() {
            guard line.contains("\"type\":\"user\"") else { continue }
            guard let j = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any], (j["type"] as? String) == "user" else { continue }
            if (j["isMeta"] as? Bool) == true || (j["isSidechain"] as? Bool) == true { continue }
            guard let m = j["message"] as? [String: Any] else { continue }
            var s: String? = m["content"] as? String
            if s == nil, let arr = m["content"] as? [[String: Any]] {
                if arr.contains(where: { ($0["type"] as? String) == "tool_result" }) { continue }
                s = arr.first { ($0["type"] as? String) == "text" }?["text"] as? String
            }
            guard var p = s?.trimmingCharacters(in: .whitespacesAndNewlines), !p.isEmpty, !p.hasPrefix("<"), !p.hasPrefix("[") else { continue }
            p = p.replacingOccurrences(of: "\n", with: " ")
            return String(p.prefix(160))
        }
        return nil
    }

    // ------------------------------------------------------------ the clean pause (held by the PreToolUse hook)
    static func softFlag(_ name: String) -> URL { softDir.appendingPathComponent(name) }
    static func softSet(_ sid: String?) {
        try? FileManager.default.createDirectory(at: softDir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: softFlag(sid ?? "all").path, contents: Data())
    }
    /// nil = every flag. One session's flag cannot outlive a "pause all" being lifted.
    static func softClear(_ sid: String?) {
        let fm = FileManager.default
        if let sid { try? fm.removeItem(at: softFlag(sid)); return }
        for f in (try? fm.contentsOfDirectory(atPath: softDir.path)) ?? [] where !f.hasPrefix("wait.") { try? fm.removeItem(at: softFlag(f)) }
    }
    /// "" | "asked" (it will hold at its next step) | "holding" (it stands at a step now)
    static func softState(_ sid: String) -> String {
        let fm = FileManager.default
        guard fm.fileExists(atPath: softFlag("all").path) || (!sid.isEmpty && fm.fileExists(atPath: softFlag(sid).path)) else { return "" }
        return !sid.isEmpty && fm.fileExists(atPath: softFlag("wait." + sid).path) ? "holding" : "asked"
    }
    static var hookInstalled: Bool {
        if Core.testDir != nil { return true }
        let p = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/settings.json")
        guard let s = try? String(contentsOf: p, encoding: .utf8) else { return false }
        return s.contains("MacOS/ClaudeControl' hook")
    }
    /// `ClaudeControl hook`: Claude Code runs it before every tool call. With no flag it returns at once; with a flag it
    /// waits here, so the session stands at a clean point between two steps, with no connection frozen half way.
    static func hook() -> Int32 {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(atPath: softDir.path), items.contains(where: { !$0.hasPrefix("wait.") }) else { return 0 }
        let data = FileHandle.standardInput.readDataToEndOfFile()
        let sid = (((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["session_id"] as? String) ?? ""
        func flagged() -> Bool { fm.fileExists(atPath: softFlag("all").path) || (!sid.isEmpty && fm.fileExists(atPath: softFlag(sid).path)) }
        guard flagged() else { return 0 }
        let w = softFlag("wait." + (sid.isEmpty ? "unknown" : sid))
        fm.createFile(atPath: w.path, contents: Data())
        var n = 0
        while flagged() && n < 86000 { sleep(1); n += 1 }
        try? fm.removeItem(at: w)
        return 0
    }

    // ------------------------------------------------------------ bringing a session back, in iTerm
    static func shq(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    /// v11 (Marko, 13.12.2026: "start everything as we didn't restart"): every session starts with this first prompt;
    /// ~/Developer/claude-code/RESUME_SESSIONS.md tells a session what it means. Given on the command line, never typed
    /// into a running session. The prompt stands right after the id, before --add-dir (which takes several values).
    static let resumePrompt = ProcessInfo.processInfo.environment["CLAUDECTL_RESUME_PROMPT"] ?? "resume sessions"
    static func command(_ e: Entry) -> String {
        var c = "cd \(shq(e.cwd)) && claude --resume \(e.id) \(shq(resumePrompt))"
        for a in e.args { c += " " + (a.hasPrefix("--") ? a : shq(a)) }
        return c
    }
    /// Opens a NEW iTerm tab (a fresh shell, never a running session) and writes the command there. A session whose
    /// conversation is already running is skipped, so a second click never opens a copy. Returns what could not be done.
    /// Tests: CLAUDECTL_TESTDIR prints the command; with CLAUDECTL_ITERM_ECHO=1 too it opens a real tab that only echoes it.
    static func reopen(_ list: [Entry]) -> [String] {
        var notes: [String] = []
        let live = Set((Core.scan() ?? []).compactMap { Core.sessionFile($0.root.pid)?["sessionId"] as? String })
        let echo = Core.testDir != nil && ProcessInfo.processInfo.environment["CLAUDECTL_ITERM_ECHO"] == "1"
        var first = true
        for e in list {
            if live.contains(e.id) { notes.append("\(e.name): already running, not opened again"); continue }
            let text = echo ? "echo " + shq("CLAUDECTL TEST: " + command(e)) : command(e)
            let cmd = text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            if Core.testDir != nil && !echo { print(command(e)); continue }
            if first && Core.sh("/usr/bin/pgrep", ["-x", "iTerm2"]).1.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Core.sh("/usr/bin/open", ["-a", "iTerm"]); sleep(4)                  // iTerm was not running: let it open its first window
            }
            first = false
            let script = """
            tell application "iTerm"
              activate
              if (count of windows) = 0 then
                create window with default profile
              else
                tell current window to create tab with default profile
              end if
              delay 1
              tell current session of current window to write text "\(cmd)"
            end tell
            """
            let (rc, _) = Core.sh("/usr/bin/osascript", ["-e", script], timeout: 30)
            if rc == 0 && echo { print("test tab opened: " + text) }
            else if rc == 0 { setState([e.id], "reopening") }
            else { notes.append("\(e.name): iTerm did not take the command. In a terminal: " + command(e)) }
            usleep(900_000)
        }
        return notes
    }

    /// Stops every session so it can be continued later: each is marked "parked", then asked to end (SIGTERM).
    /// The conversations are already on disk. Returns (sessions stopped, names still alive after 12 s).
    static func park() -> (Int, [String]) {
        guard let trees = Core.scan() else { return (0, ["ps did not answer: nothing was stopped"]) }
        sync(trees)
        softClear(nil)
        _ = Core.resumeSessions()                                   // a frozen process cannot end itself
        var ids = Set<String>(), pids: [(Int32, String)] = []
        for t in trees {
            if let id = Core.sessionFile(t.root.pid)?["sessionId"] as? String { ids.insert(id) }
            pids.append((t.root.pid, Core.nameAndFolder(t.root.pid).0))
        }
        setState(ids, "parked")
        for (p, _) in pids { kill(p, SIGTERM) }
        var left = pids
        for _ in 0..<24 { usleep(500_000); left = left.filter { Core.pidAlive($0.0) }; if left.isEmpty { break } }
        return (pids.count - left.count, left.map { $0.1 })
    }

    static func line(_ e: Entry) -> String {
        let w = e.state == "interrupted" ? "INTERRUPTED" : e.state.uppercased()
        return "  \(w)  \(e.name)  \(e.cwd)  \(e.status == "busy" ? "was working" : "was waiting")  last seen \(Core.clock(e.seen))" + (e.lastPrompt != nil ? "\n      last prompt: \(e.lastPrompt!)" : "")
    }
}
