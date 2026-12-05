// Claude Control (Mantra): one play/pause button in the menu bar for every Claude Code session and every tool that runs for it.
// Marko, 16.11.2026: "Please build a menu bar item which is going to be run as soon as any of Claude's code sessions are running,
// which is called Claude Control. And I can pause all the tasks which are happening and also resume them. Play pause button, simple."
import AppKit

let VERSION = 8
let APP_NAME = "Claude Control (Mantra)"

@main
struct Main {
    static func main() {
        let a = CommandLine.arguments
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
            return HoverCard.Content(name: "Claude Control (Mantra)", what: "Pauses and resumes Claude Code sessions, one or all. Right click: the list.",
                state: self.sessions.isEmpty ? "NO CLAUDE SESSION" : (self.anyStopped ? "CLAUDE PAUSED" : "CLAUDE RUNNING"),
                stateColor: self.anyStopped ? .systemOrange : .systemGreen, lines: self.stateLines())
        }
        refresh()        // the first look is also the self-check: sessions found stopped with nobody having asked are named and continued
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in self?.refresh() }
        Updater.checkAtStart()
    }

    // a left click is the one play/pause for all; right click or option-click: the sessions, each with its own pause, then Restart and Quit
    @objc func clicked(_ s: NSStatusBarButton) {
        let e = NSApp.currentEvent
        if e?.type == .rightMouseUp || e?.modifierFlags.contains(.option) == true { showMenu(); return }
        toggle()
    }

    var anyStopped: Bool { sessions.contains { $0.isStopped } }
    func toggle() { anyStopped ? doResume() : doPause() }
    @objc func doPause() { work { _ = Core.pauseAll(by: "marko") } }
    @objc func doResume() { work { self.say(Core.resumeSessions().1); _ = Core.toolsDo(false)() } }
    @objc func oneSession(_ m: NSMenuItem) {
        let pid = Int32(m.tag)
        guard let s = sessions.first(where: { $0.pid == pid }) else { return }
        if s.isStopped { work { self.say(Core.resumeSessions(only: [pid]).1) } }
        else { work { _ = Core.pauseSessions(only: [pid], by: "marko") } }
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

    func label(_ s: Session) -> String {
        let now = Date().timeIntervalSince1970
        var l = s.name + "  ·  " + (s.folder as NSString).lastPathComponent + "  ·  "
        switch s.state {
        case "paused":
            l += "PAUSED"
            if let t = s.since { l += " \(Int((now - t) / 60)) min" }
            if s.by == "agent" { l += " (by an agent)" }
        case "stopped":
            l += "STOPPED, not paused here"
            if let t = s.since { l += " (seen \(Int((now - t) / 60)) min)" }
        default: l += "RUNNING"
        }
        l += "  ·  \(s.procs) process\(s.procs == 1 ? "" : "es")"
        if s.detached { l += "  ·  needs fg in its tab" }
        if s.typing { l += "  ·  YOU LAST TYPED HERE" }
        return l
    }
    func stateLines() -> [String] {
        var l = [Core.summary(sessions)]
        for s in sessions.prefix(6) { l.append((s.isStopped ? "❚❚ " : "▶ ") + label(s)) }
        for t in tools where t.state == "paused" { l.append("\(t.name): PAUSED") }
        l += notices.prefix(1)
        return l
    }
    private func showMenu() {
        let m = NSMenu()
        m.autoenablesItems = false
        let head = NSMenuItem(title: Core.summary(sessions), action: nil, keyEquivalent: ""); head.isEnabled = false; m.addItem(head)
        for s in sessions {
            let i = NSMenuItem(title: (s.isStopped ? "Resume  ❚❚  " : "Pause  ▶  ") + label(s), action: #selector(oneSession(_:)), keyEquivalent: "")
            i.target = self; i.tag = Int(s.pid); m.addItem(i)
        }
        m.addItem(.separator())
        let pa = NSMenuItem(title: "Pause all", action: #selector(doPause), keyEquivalent: ""); pa.target = self
        pa.isEnabled = sessions.contains { !$0.isStopped }; m.addItem(pa)
        let ra = NSMenuItem(title: "Resume all", action: #selector(doResume), keyEquivalent: ""); ra.target = self
        ra.isEnabled = anyStopped; m.addItem(ra)
        if !notices.isEmpty {
            m.addItem(.separator())
            for n in notices { let i = NSMenuItem(title: n, action: nil, keyEquivalent: ""); i.isEnabled = false; m.addItem(i) }
        }
        m.addItem(.separator())
        let r = NSMenuItem(title: "Restart (picks up a new update; a pause stays)", action: #selector(restart), keyEquivalent: "r"); r.target = self; m.addItem(r)
        let q = NSMenuItem(title: anyStopped ? "Resume all and quit" : "Quit", action: #selector(quit), keyEquivalent: "q"); q.target = self; m.addItem(q)
        item.menu = m
        item.button?.performClick(nil)
        item.menu = nil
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
            let notes = self.busy ? [] : Core.watchdog()
            let s = Core.sessions()
            let held = !Core.loadState().sessions.isEmpty
            self.say(notes)
            DispatchQueue.main.async {
                self.refreshing = false
                guard let s, !self.busy else { return }
                self.sessions = s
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
        let n = sessions.count, p = sessions.filter { $0.isStopped }.count
        let now = Date().timeIntervalSince1970
        var alarm = false
        for s in sessions {
            if s.state == "stopped" || s.detached { alarm = true }
            if s.state == "paused", let since = s.since, now - since > Core.warnAfter { alarm = true }
        }
        let green = NSColor(red: 0.2, green: 0.82, blue: 0.48, alpha: 1), amber = NSColor(red: 1, green: 0.72, blue: 0.2, alpha: 1)
        let seg: [(String, NSColor)]
        if n == 0 { seg = [("▶", NSColor(white: 0.7, alpha: 1))] }
        else if p == 0 { seg = [("▶" + (alarm ? "!" : ""), green)] }
        else if p == n { seg = [("❚❚" + (alarm ? "!" : ""), amber)] }
        else { seg = [("❚❚ \(p)/\(n)" + (alarm ? "!" : ""), amber)] }       // some paused, some running
        band.segments = seg
        guard let button = item.button else { return }
        let w = band.wantedWidth
        if abs(item.length - (w + 6)) > 0.5 { item.length = w + 6 }
        let h = max(18, button.bounds.height - 4)
        band.frame = NSRect(x: 3, y: (button.bounds.height - h) / 2, width: w, height: h)
        button.toolTip = Core.summary(sessions) + (p > 0 ? ". Click to resume all." : ". Click to pause all.") + " Right click: each session."
    }
}
