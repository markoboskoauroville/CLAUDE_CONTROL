// Claude Control (Mantra): one play/pause button in the menu bar for every Claude Code session and every tool that runs for it.
// Marko, 16.11.2026: "Please build a menu bar item which is going to be run as soon as any of Claude's code sessions are running,
// which is called Claude Control. And I can pause all the tasks which are happening and also resume them. Play pause button, simple."
import AppKit

let VERSION = 16
let APP_NAME = "Claude Control (Mantra)"

@main
struct Main {
    static func main() {
        let a = CommandLine.arguments
        if a.count > 1, a[1] == "hook" { exit(Reg.hook()) }                 // Claude Code's PreToolUse hook: the clean pause
        if a.count > 1, CLI.words.contains(a[1]) { exit(CLI.run(a)) }      // claudectl: the same logic, no window
        if a.count > 1, a[1] == "version" { print("v\(VERSION)"); exit(0) }
        let app = NSApplication.shared
        let d = AppDelegate()
        app.delegate = d
        app.setActivationPolicy(.accessory)          // menu bar only, no Dock icon, no window
        app.run()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var item: NSStatusItem!
    private let band = StatusBand(frame: .zero)
    private var timer: Timer?
    private var sessions: [Session] = []
    private var tools: [ToolState] = []
    private var registry: [Entry] = []            // v9: what can be brought back after a restart, and what was closed
    private var emptySince: Date?
    private var busy = false
    private var refreshing = false
    private var notices: [String] = []            // the last things the watchdog said, shown in the menu and the hover card
    private var visObs: NSKeyValueObservation?

    func applicationDidFinishLaunching(_ n: Notification) {
        let key = "NSStatusItem Preferred Position ClaudeControlBar"
        if UserDefaults.standard.object(forKey: key) == nil { UserDefaults.standard.set(2, forKey: key) }
        UserDefaults.standard.set(true, forKey: "NSStatusItem Visible ClaudeControlBar")
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.autosaveName = "ClaudeControlBar"
        item.isVisible = true
        visObs = item.observe(\.isVisible, options: [.new]) { i, _ in if !i.isVisible { DispatchQueue.main.async { i.isVisible = true } } }
        if let b = item.button {
            b.setAccessibilityLabel("Claude Control (Mantra): play pause")
            b.addSubview(band)
            b.target = self
            b.action = #selector(clicked(_:))
            b.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        HoverCard.attach(to: item) { [weak self] in
            guard let self else { return HoverCard.Content(name: "Claude Control (Mantra)", what: "", state: "") }
            return HoverCard.Content(name: "Claude Control (Mantra)", what: "Click: the sessions, pause and resume, and bringing sessions back after a restart.",
                state: self.sessions.isEmpty ? (self.pending.isEmpty ? "NO CLAUDE SESSION" : "\(self.pending.count) TO BRING BACK") : (self.anyStopped ? "CLAUDE PAUSED" : "CLAUDE RUNNING"),
                stateColor: self.anyStopped ? .systemOrange : .systemGreen, lines: self.stateLines())
        }
        // v11: a restart or shut down keeps every open session to be resumed (the shutdown kills them; that is not "closed")
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willPowerOffNotification, object: nil, queue: nil) { _ in
            Reg.markShutdown()
        }
        refresh()        // the first look is also the self-check: sessions found stopped with nobody having asked are named and continued
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in self?.refresh() }
        Updater.checkAtStart()
    }

    // v9 (Marko, 12.12.2026: "When I press on it, it pauses ... I press and then a new menu opens up"): a click never pauses
    // by itself. It opens the menu; every session has its own submenu, which opens on hover.
    @objc func clicked(_ s: NSStatusBarButton) { showMenu() }

    var anyStopped: Bool { sessions.contains { $0.isPaused } }
    var pending: [Entry] { Reg.resumable(registry) }
    private func session(_ m: NSMenuItem) -> Session? { sessions.first { $0.pid == Int32(m.tag) } }
    private func entry(_ m: NSMenuItem) -> Entry? { registry.first { $0.id == (m.representedObject as? String) } }

    @objc func openCoordinator() {       // v16: the Coordinator is its own app now (Coordinator (Mantra), COORDINATOR_PRIVATE)
        let coord = "/Applications/Coordinator (Mantra).app"
        if FileManager.default.fileExists(atPath: coord) {
            let c = NSWorkspace.OpenConfiguration(); c.arguments = ["--open"]; c.activates = true
            NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: coord), configuration: c) { app, _ in
                DispatchQueue.main.async { if app != nil { NSWorkspace.shared.open(URL(fileURLWithPath: coord)) } }
            }
            return
        }
        CoordinatorWindow.shared.pauseAll = { [weak self] in
            if Reg.hookInstalled { self?.cleanPauseAll() } else { self?.freezeAll() }
        }
        CoordinatorWindow.shared.show()
    }
    @objc func cleanPauseAll() { work { Reg.softSet(nil) } }
    @objc func freezeAll() { work { _ = Core.pauseAll(by: "marko") } }
    @objc func doResume() { work { Reg.softClear(nil); self.say(Core.resumeSessions().1); _ = Core.toolsDo(false)() } }
    @objc func cleanPauseOne(_ m: NSMenuItem) { guard let s = session(m), !s.sid.isEmpty else { return }; work { Reg.softSet(s.sid) } }
    @objc func freezeOne(_ m: NSMenuItem) { guard let s = session(m) else { return }; work { _ = Core.pauseSessions(only: [s.pid], by: "marko") } }
    @objc func resumeOne(_ m: NSMenuItem) {
        guard let s = session(m) else { return }
        work {
            if !s.sid.isEmpty { Reg.softClear(s.sid) }
            if Reg.softState(s.sid) == "holding" || Reg.softState(s.sid) == "asked" { Reg.softClear(nil) }     // it was held by "pause all"
            self.say(Core.resumeSessions(only: [s.pid]).1)
        }
    }
    @objc func reopenOne(_ m: NSMenuItem) { guard let e = entry(m) else { return }; work { self.say(Reg.reopen([e])) } }
    @objc func reopenAll() {
        let l = pending.filter { e in !sessions.contains { $0.sid == e.id } }
        work { self.say(Reg.reopen(l)); if !l.isEmpty { self.say(["RESUME SESSIONS: \(l.count) sent to iTerm: " + l.map { $0.name }.joined(separator: ", ")]) } }
    }
    @objc func forgetOne(_ m: NSMenuItem) { guard let e = entry(m) else { return }; work { Reg.setState([e.id], nil) } }
    @objc func forgetAll() { let ids = Set(registry.filter { $0.state != "live" }.map { $0.id }); work { Reg.setState(ids, nil) } }

    /// "Stop all sessions and shut down": every session is kept to be continued, ended, and then the Mac is shut down.
    @objc func stopAll(_ m: NSMenuItem) {
        let shutdown = m.tag == 1
        NSApp.activate(ignoringOtherApps: true)
        let al = NSAlert()
        al.messageText = shutdown ? "Stop all \(sessions.count) Claude sessions and shut down the Mac?" : "Stop all \(sessions.count) Claude sessions and keep them for later?"
        al.informativeText = "Each session is ended; its conversation is already saved. Next time, open Claude Control and choose \"Bring back all sessions\": each one continues in iTerm. A step that is running right now is cut off and will be checked again when the session continues."
        al.addButton(withTitle: shutdown ? "Stop and shut down" : "Stop and keep")
        al.addButton(withTitle: "Cancel")
        guard al.runModal() == .alertFirstButtonReturn else { return }
        work {
            let (_, left) = Reg.park()
            if !left.isEmpty { self.say(["Still running, the Mac was NOT shut down: " + left.joined(separator: ", ")]); return }
            if shutdown {
                let (rc, _) = Core.sh("/usr/bin/osascript", ["-e", "tell application \"System Events\" to shut down"], timeout: 30)
                if rc != 0 { self.say(["The sessions are stopped and kept, but macOS did not accept the shut down. Shut down from the Apple menu."]) }
            } else { self.say(["All sessions are stopped and kept. Bring them back from this menu."]) }
        }
    }
    private func work(_ f: @escaping () -> Void) {
        guard !busy else { return }
        busy = true
        DispatchQueue.global().async { f(); DispatchQueue.main.async { self.busy = false; self.refresh() } }
    }

    /// A notice: kept for the menu and the hover card, and shown as a macOS notification.
    private func say(_ notes: [String]) {
        guard !notes.isEmpty else { return }
        DispatchQueue.main.async { self.notices = Array((notes + self.notices).prefix(3)) }
        if Core.testDir != nil { return }
        for n in notes {
            NSLog("[Claude Control] %@", n)
            let text = n.replacingOccurrences(of: "\\", with: " ").replacingOccurrences(of: "\"", with: "'")
            Core.sh("/usr/bin/osascript", ["-e", "display notification \"\(text)\" with title \"Claude Control (Mantra)\""], timeout: 5)
        }
    }

    func word(_ s: Session) -> String {
        let now = Date().timeIntervalSince1970
        switch s.state {
        case "paused":
            var l = "FROZEN"
            if let t = s.since { l += " \(Int((now - t) / 60)) min" }
            if s.by == "agent" { l += " (by an agent)" }
            return l
        case "stopped": return "STOPPED, not paused here"
        default:
            if s.soft == "holding" { return "PAUSED at a step" }
            if s.soft == "asked" { return "PAUSE ASKED, holds at its next step" }
            return s.status == "busy" ? "WORKING" : (s.status == "idle" ? "WAITING FOR YOU" : (s.status.isEmpty ? "RUNNING" : s.status.uppercased()))
        }
    }
    func label(_ s: Session) -> String {
        var l = s.name + "  ·  " + (s.folder as NSString).lastPathComponent + "  ·  " + word(s)
        if s.detached { l += "  ·  needs fg in its tab" }
        if s.typing { l += "  ·  YOU LAST TYPED HERE" }
        return l
    }
    func label(_ e: Entry) -> String {
        let how = e.state == "interrupted" ? "cut off by a restart" : (e.state == "parked" ? "stopped and kept" : (e.state == "reopening" ? "opening in iTerm" : "closed"))
        return e.name + "  ·  " + (e.cwd as NSString).lastPathComponent + "  ·  " + how + " " + Core.clock(e.seen) + (e.status == "busy" ? "  ·  was working" : "")
    }
    func stateLines() -> [String] {
        var l = [Core.summary(sessions)]
        for s in sessions.prefix(6) { l.append((s.isPaused ? "❚❚ " : "▶ ") + label(s)) }
        for e in pending.prefix(4) { l.append("⟲ " + label(e)) }
        for t in tools where t.state == "paused" { l.append("\(t.name): PAUSED") }
        l += notices.prefix(1)
        return l
    }
    private func add(_ m: NSMenu, _ title: String, _ sel: Selector?, tag: Int = 0, obj: String? = nil, on: Bool = true) {
        let i = NSMenuItem(title: title, action: sel, keyEquivalent: "")
        i.target = self; i.tag = tag; i.representedObject = obj; i.isEnabled = on && sel != nil
        m.addItem(i)
    }
    private func showMenu() {
        let m = NSMenu()
        m.autoenablesItems = false
        let hook = Reg.hookInstalled
        // v11 (Marko, 13.12.2026): the FIRST item. One click opens every session that was open before the restart, each in
        // its own iTerm tab, in its own folder, with `claude --resume <id> "resume sessions"`: as if we did not restart.
        let back = pending.filter { e in !sessions.contains { $0.sid == e.id } }
        let rs = NSMenuItem(title: back.isEmpty ? "RESUME SESSIONS  (nothing to reopen)" : "RESUME SESSIONS  (\(back.count) to reopen in iTerm)",
                            action: #selector(reopenAll), keyEquivalent: "")
        rs.target = self; rs.isEnabled = !back.isEmpty
        rs.attributedTitle = NSAttributedString(string: rs.title, attributes: [.font: NSFont.boldSystemFont(ofSize: 14)])
        m.addItem(rs)
        for e in back.prefix(12) { add(m, "      " + e.name + "  ·  " + (e.cwd as NSString).lastPathComponent, nil) }
        let day = Date().timeIntervalSince1970 - 12 * 3600
        let done = registry.filter { ($0.reopened ?? 0) > day && ($0.state == "live" || $0.state == "reopening") }
        if !done.isEmpty { add(m, "Reopened " + Core.clock(done.map { $0.reopened! }.max()!) + ": " + done.map { $0.name }.joined(separator: ", "), nil) }
        m.addItem(.separator())
        add(m, "Open Coordinator (Mantra)…  (queue, tabs, decisions)", #selector(openCoordinator))
        add(m, Core.summary(sessions) + (pending.isEmpty ? "" : " · \(pending.count) to bring back"), nil)
        for s in sessions {
            let i = NSMenuItem(title: (s.isPaused ? "❚❚  " : "▶  ") + label(s), action: nil, keyEquivalent: "")
            let sub = NSMenu(); sub.autoenablesItems = false
            let tag = Int(s.pid)
            if s.isPaused { add(sub, "Resume", #selector(resumeOne(_:)), tag: tag) }
            add(sub, hook ? "Pause (finishes its step, then holds)" : "Pause (needs the hook, not installed)", #selector(cleanPauseOne(_:)), tag: tag, on: hook && s.soft.isEmpty && !s.isStopped && !s.sid.isEmpty)
            add(sub, "Freeze now (stops in the middle)", #selector(freezeOne(_:)), tag: tag, on: !s.isStopped)
            sub.addItem(.separator())
            add(sub, "\(s.procs) process\(s.procs == 1 ? "" : "es")  ·  pid \(s.pid)", nil)
            if let p = registry.first(where: { $0.id == s.sid })?.lastPrompt { add(sub, "Last prompt: " + String(p.prefix(90)), nil) }
            i.submenu = sub; m.addItem(i)
        }
        if !sessions.isEmpty {
            m.addItem(.separator())
            add(m, hook ? "Pause all (each finishes its step, then holds)" : "Pause all (needs the hook, not installed)", #selector(cleanPauseAll), on: hook && sessions.contains { !$0.isPaused })
            add(m, "Freeze all now", #selector(freezeAll), on: sessions.contains { !$0.isStopped })
            add(m, "Resume all", #selector(doResume), on: anyStopped)
        }
        if !back.isEmpty {
            m.addItem(.separator())
            add(m, "TO BRING BACK one by one (stopped by a restart, or kept)", nil)
            for e in back { addEntry(m, e) }
        }
        let old = Reg.closed(registry) + registry.filter { $0.state == "reopening" }
        if !old.isEmpty {
            let i = NSMenuItem(title: "Closed sessions", action: nil, keyEquivalent: "")
            let sub = NSMenu(); sub.autoenablesItems = false
            for e in old { addEntry(sub, e) }
            sub.addItem(.separator())
            add(sub, "Forget all closed and kept sessions", #selector(forgetAll))
            i.submenu = sub; m.addItem(.separator()); m.addItem(i)
        }
        if !sessions.isEmpty {
            m.addItem(.separator())
            add(m, "Stop all sessions and keep them for later…", #selector(stopAll(_:)), tag: 0)
            add(m, "Stop all sessions and shut down the Mac…", #selector(stopAll(_:)), tag: 1)
        }
        if !notices.isEmpty {
            m.addItem(.separator())
            for n in notices { add(m, n, nil) }
        }
        m.addItem(.separator())
        let r = NSMenuItem(title: "Restart Claude Control (picks up a new update; a pause stays)", action: #selector(restart), keyEquivalent: "r"); r.target = self; m.addItem(r)
        let q = NSMenuItem(title: sessions.contains { $0.isStopped } ? "Resume all and quit" : "Quit", action: #selector(quit), keyEquivalent: "q"); q.target = self; m.addItem(q)
        item.menu = m
        item.button?.performClick(nil)
        item.menu = nil
    }
    private func addEntry(_ m: NSMenu, _ e: Entry) {
        let i = NSMenuItem(title: "⟲  " + label(e), action: nil, keyEquivalent: "")
        let sub = NSMenu(); sub.autoenablesItems = false
        add(sub, e.status == "busy" && e.state != "ended" ? "Bring back in iTerm and continue the work" : "Bring back in iTerm", #selector(reopenOne(_:)), obj: e.id, on: e.state != "reopening")
        add(sub, "Forget", #selector(forgetOne(_:)), obj: e.id)
        if let p = e.lastPrompt { sub.addItem(.separator()); add(sub, "Last prompt: " + String(p.prefix(90)), nil) }
        i.submenu = sub; m.addItem(i)
    }
    @objc func restart() {       // the state file stays; the next instance reads it, and reads ps for the rest
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 1; open -a '/Applications/\(APP_NAME).app'"]
        try? p.run()
        NSApp.terminate(nil)
    }
    /// Quit never leaves anything stopped behind: everything is continued first.
    @objc func quit() {
        busy = true
        DispatchQueue.global().async {
            _ = Core.resumeAll()
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }

    // every 3 s, in the background: the watchdog, then who runs and what is stopped, read from ps.
    // Quits 60 s after the last session ended; never while ps did not answer, a session exists or the state file holds anything.
    private func refresh() {
        if refreshing { return }
        refreshing = true
        DispatchQueue.global(qos: .utility).async {
            // v14: ps is read once and shown to all three; again only when the watchdog resumed something
            let look = Core.scan()
            let notes = self.busy || look == nil ? [] : Core.watchdog(look)
            let now = notes.isEmpty ? look : Core.scan()
            let s = now.flatMap { Core.sessions($0) }
            let reg = now.map { Reg.sync($0) }                       // the registry is written here, on every change
            let held = !Core.loadState().sessions.isEmpty || !Reg.resumable(reg ?? []).isEmpty
            self.say(notes)
            DispatchQueue.main.async {
                self.refreshing = false
                guard let s, !self.busy else { return }
                self.sessions = s
                if let reg { self.registry = reg }
                if !s.contains(where: { $0.isStopped }) && notes.isEmpty && !self.notices.isEmpty && self.noticeAge > 20 { self.notices = [] }
                self.noticeAge = notes.isEmpty ? self.noticeAge + 1 : 0
                self.draw()
                if s.isEmpty && !held {
                    if self.emptySince == nil { self.emptySince = Date() }
                    else if Date().timeIntervalSince(self.emptySince!) > 60 { NSApp.terminate(nil) }
                } else { self.emptySince = nil }
            }
            let t = Core.toolStates()             // after the sessions are shown: a slow tool delays nothing
            DispatchQueue.main.async { self.tools = t }
        }
    }
    private var noticeAge = 0

    private func draw() {
        let n = sessions.count, p = sessions.filter { $0.isPaused }.count, back = pending.count
        let now = Date().timeIntervalSince1970
        var alarm = false
        for s in sessions {
            if s.state == "stopped" || s.detached { alarm = true }
            if s.state == "paused", let since = s.since, now - since > Core.warnAfter { alarm = true }
        }
        let green = NSColor(red: 0.2, green: 0.82, blue: 0.48, alpha: 1), amber = NSColor(red: 1, green: 0.72, blue: 0.2, alpha: 1)
        let seg: [(String, NSColor)]
        var sym: StatusBand.Symbol? = nil
        if n == 0 { if back > 0 { seg = [("⟲ \(back)", amber)] } else { seg = [("▶", NSColor(white: 0.7, alpha: 1))]; sym = .play } }
        else if p == 0 { seg = [("▶", green)]; sym = .play }
        else if p == n { seg = [("❚❚", amber)]; sym = .pause }
        else { seg = [("❚❚ \(p)/\(n)", amber)] }       // some paused, some running
        band.alarm = alarm                              // v13: the alarm is a red ring, not a "!" that pushes the symbol off centre
        band.symbol = sym
        band.segments = seg
        guard let button = item.button else { return }
        let w = band.wantedWidth
        if abs(item.length - (w + 6)) > 0.5 { item.length = w + 6 }
        let h: CGFloat = 20                                  // v13: whole points, so the centre lands on a whole pixel at 2x
        band.frame = NSRect(x: 3, y: ((button.bounds.height - h) / 2).rounded(.down), width: w, height: h)
        button.toolTip = Core.summary(sessions) + (back > 0 ? ". \(back) to bring back." : ".") + " Click: the menu."
    }
}
