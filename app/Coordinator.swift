// Coordinator.swift (v15): the Coordinator window. It only SHOWS what `coord` prints (the whole queue, every tab, the last
// decisions) and has three buttons. No queue logic here: the engine is Python (claude-code/tools/coord.py, workq.py,
// smartzone_autoopener.py). Marko, 19.12.2026: "pure mechanical force to run things", no credits for what is linear.
// Look: Mantra COPPER tokens (dark copper, ink text, the copper accent; on is green #33D17A).
import AppKit

final class CoordinatorWindow: NSObject, NSWindowDelegate {
    static let shared = CoordinatorWindow()
    var pauseAll: (() -> Void)?                       // set by the app: the same pause the menu has

    private var win: NSWindow?
    private let text = NSTextView()
    private let note = NSTextField(labelWithString: "")
    private var timer: Timer?
    private var last = ""
    private var loading = false

    private static let bg = NSColor(red: 0x17 / 255, green: 0x14 / 255, blue: 0x11 / 255, alpha: 1)      // --bg #171411
    private static let ink = NSColor(red: 0xf3 / 255, green: 0xec / 255, blue: 0xdf / 255, alpha: 1)     // --ink
    private static let copper = NSColor(red: 0xe9 / 255, green: 0x85 / 255, blue: 0x3b / 255, alpha: 1)  // --ac
    private static let muted = NSColor(red: 0xa5 / 255, green: 0x99 / 255, blue: 0x8a / 255, alpha: 1)   // --mu
    private static let green = NSColor(red: 0x33 / 255, green: 0xd1 / 255, blue: 0x7a / 255, alpha: 1)   // --on

    private static var script: String {
        NSHomeDirectory() + "/Developer/claude-code/tools/coord.py"
    }

    func show() {
        if win == nil { build() }
        NSApp.activate(ignoringOtherApps: true)
        win?.makeKeyAndOrderFront(nil)
        reload()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in self?.reload() }
    }

    private func build() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 600),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        w.title = "Coordinator"
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.appearance = NSAppearance(named: .darkAqua)
        w.backgroundColor = CoordinatorWindow.bg
        w.center()
        let content = NSView(frame: w.contentRect(forFrameRect: w.frame))
        content.wantsLayer = true
        content.layer?.backgroundColor = CoordinatorWindow.bg.cgColor
        w.contentView = content

        let scroll = NSScrollView(frame: NSRect(x: 0, y: 64, width: content.bounds.width, height: content.bounds.height - 64))
        scroll.autoresizingMask = [.width, .height]
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = true
        scroll.backgroundColor = CoordinatorWindow.bg
        text.isEditable = false
        text.isSelectable = true
        text.drawsBackground = true
        text.backgroundColor = CoordinatorWindow.bg
        text.textColor = CoordinatorWindow.ink
        text.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        text.textContainerInset = NSSize(width: 14, height: 12)
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = true
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = false
        text.textContainer?.containerSize = NSSize(width: 4000, height: CGFloat.greatestFiniteMagnitude)
        scroll.documentView = text
        content.addSubview(scroll)

        content.addSubview(button("Wake", #selector(wake), x: 14))
        content.addSubview(button("Close dead tabs", #selector(closeDead), x: 176))
        content.addSubview(button("Pause all", #selector(pause), x: 338))
        note.frame = NSRect(x: 510, y: 22, width: content.bounds.width - 524, height: 20)
        note.autoresizingMask = [.width]
        note.textColor = CoordinatorWindow.muted
        note.font = NSFont.systemFont(ofSize: 12)
        content.addSubview(note)
        win = w
    }

    private func button(_ title: String, _ sel: Selector, x: CGFloat) -> NSButton {
        let b = NSButton(frame: NSRect(x: x, y: 14, width: 150, height: 36))
        b.isBordered = false
        b.wantsLayer = true
        b.layer?.backgroundColor = NSColor(red: 0x28 / 255, green: 0x22 / 255, blue: 0x1c / 255, alpha: 1).cgColor   // --rs
        b.layer?.borderColor = CoordinatorWindow.copper.cgColor
        b.layer?.borderWidth = 1
        b.layer?.cornerRadius = 10
        b.attributedTitle = NSAttributedString(string: title, attributes: [
            .foregroundColor: CoordinatorWindow.ink, .font: NSFont.systemFont(ofSize: 13, weight: .semibold)])
        b.target = self
        b.action = sel
        return b
    }

    /// Runs coord.py off the main thread and hands back what it printed.
    private func run(_ args: [String], _ done: @escaping (String) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            p.arguments = ["python3", CoordinatorWindow.script] + args
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:" + NSHomeDirectory() + "/.local/bin"
            p.environment = env
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = pipe
            var out = ""
            do {
                try p.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                out = String(data: data, encoding: .utf8) ?? ""
            } catch {
                out = "coord could not start: \(error.localizedDescription)"
            }
            DispatchQueue.main.async { done(out) }
        }
    }

    private func reload() {
        if loading { return }
        loading = true
        run([]) { [weak self] out in
            guard let self = self else { return }
            self.loading = false
            if out != self.last {                      // the scroll position stays when nothing changed
                self.last = out
                self.text.string = out
            }
        }
    }

    private func say(_ s: String) {
        note.stringValue = s
        note.textColor = CoordinatorWindow.green
    }

    @objc private func wake() {
        say("waking ...")
        run(["wake"]) { [weak self] out in self?.say("wake: " + String(out.trimmingCharacters(in: .whitespacesAndNewlines).suffix(120))); self?.reload() }
    }

    @objc private func closeDead() {
        say("closing dead tabs ...")
        run(["close-dead", "--do"]) { [weak self] out in self?.say(String(out.trimmingCharacters(in: .whitespacesAndNewlines).prefix(160))); self?.reload() }
    }

    @objc private func pause() {
        pauseAll?()
        say("pause all: asked (see the menu bar band)")
    }

    func windowWillClose(_ notification: Notification) {
        timer?.invalidate()
        timer = nil
    }
}
