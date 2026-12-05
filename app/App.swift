// Claude Control (Mantra): one play/pause button in the menu bar for every Claude Code session and every tool that runs for it.
// Marko, 16.11.2026: "Please build a menu bar item which is going to be run as soon as any of Claude's code sessions are running,
// which is called Claude Control. And I can pause all the tasks which are happening and also resume them. Play pause button, simple."
import AppKit

let VERSION = 6
let APP_NAME = "Claude Control (Mantra)"

@main
struct Main {
    static func main() {
        let a = CommandLine.arguments
        if a.count > 1, ["pause", "resume", "status"].contains(a[1]) { CLI.run(a); exit(0) }      // claudectl: the same logic, no window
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
    private var paused = false
    private var since: Double?
    private var emptySince: Date?
    private var busy = false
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
            let lines = [self.stateLines()[0]]
            return HoverCard.Content(name: "Claude Control (Mantra)", what: "Pauses and resumes all Claude Code sessions and tools",
                state: self.sessionsPaused ? "CLAUDE PAUSED" : (self.sessions.isEmpty ? "NO CLAUDE SESSION" : "CLAUDE RUNNING"),
                stateColor: self.sessionsPaused ? .systemOrange : .systemGreen, lines: lines)
        }
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in self?.refresh() }
        Updater.checkAtStart()
    }

    // a left click is the one play/pause; right click or option-click: only Restart and Quit (v6, 5.12.2026)
    @objc func clicked(_ s: NSStatusBarButton) {
        let e = NSApp.currentEvent
        if e?.type == .rightMouseUp || e?.modifierFlags.contains(.option) == true { showMenu(); return }
        toggle()
    }

    func toggle() { sessionsPaused ? doResume() : doPause() }
    var sessionsPaused: Bool { sessions.contains { $0.paused } || (sessionsStateFile && !sessions.isEmpty) }
    private var sessionsStateFile = false
    @objc func doPause() { work { _ = Core.pauseAll() } }
    @objc func doResume() { work { _ = Core.resumeAll() } }
    private func work(_ f: @escaping () -> Void) {
        guard !busy else { return }
        busy = true
        DispatchQueue.global().async { f(); DispatchQueue.main.async { self.busy = false; self.refresh() } }
    }

    func stateLines() -> [String] {
        let n = sessions.count
        var l = ["Claude: " + (n == 0 ? "NO SESSION" : (sessionsPaused ? "PAUSED" : "RUNNING") + " (\(n) session\(n == 1 ? "" : "s"))")]
        for t in tools { l.append("\(t.name): \(t.state.uppercased())") }
        if paused, let sc = since { l.append("Paused \(Int(Date().timeIntervalSince1970 - sc) / 60) min") }
        return l
    }
    private func showMenu() {
        let m = NSMenu()
        let r = NSMenuItem(title: "Restart (picks up a new update)", action: #selector(restart), keyEquivalent: "r"); r.target = self; m.addItem(r)
        let q = NSMenuItem(title: "Quit", action: #selector(quit), keyEquivalent: "q"); q.target = self; m.addItem(q)
        item.menu = m
        item.button?.performClick(nil)
        item.menu = nil
    }
    @objc func restart() {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 1; open -a '/Applications/\(APP_NAME).app'"]
        try? p.run()
        NSApp.terminate(nil)
    }
    @objc func quit() { NSApp.terminate(nil) }

    // every 3 s, in the background: who runs, what is paused; quits 60 s after the last session, never while paused
    private func refresh() {
        DispatchQueue.global(qos: .utility).async {
            let s = Core.sessions(), t = Core.toolStates(), pausedNow = Core.isPaused(), since = Core.pausedSince()
            DispatchQueue.main.async {
                if self.busy { return }
                self.sessions = s; self.tools = t; self.since = since; self.sessionsStateFile = pausedNow
                self.paused = pausedNow || t.contains { $0.state == "paused" }
                if s.isEmpty && pausedNow { Core.saveState(nil); self.paused = t.contains { $0.state == "paused" } }  // the paused sessions are gone
                self.draw()
                if s.isEmpty && !self.paused {
                    if self.emptySince == nil { self.emptySince = Date() }
                    else if Date().timeIntervalSince(self.emptySince!) > 60 { NSApp.terminate(nil) }
                } else { self.emptySince = nil }
            }
        }
    }

    private func draw() {
        let n = sessions.count
        let long = paused && since.map { Date().timeIntervalSince1970 - $0 > Core.warnAfter } == true
        let green = NSColor(red: 0.2, green: 0.82, blue: 0.48, alpha: 1), amber = NSColor(red: 1, green: 0.72, blue: 0.2, alpha: 1)
        let seg: [(String, NSColor)]
        if n == 0 { seg = [("CLAUDE NO SESSION", NSColor(white: 0.7, alpha: 1))] }
        else if sessionsPaused { seg = [("CLAUDE ❚❚ PAUSED" + (long ? " !" : ""), amber)] }
        else { seg = [("CLAUDE ▶ RUNNING", green)] }
        band.segments = seg
        guard let button = item.button else { return }
        let w = band.wantedWidth
        if abs(item.length - (w + 6)) > 0.5 { item.length = w + 6 }
        let h = max(18, button.bounds.height - 4)
        band.frame = NSRect(x: 3, y: (button.bounds.height - h) / 2, width: w, height: h)
        button.toolTip = sessionsPaused ? "Paused. Click to resume." : "Click to pause Claude."
    }
}
