// StatusBand.swift (v16). Marko, 16.11.2026: "I need to have some status line actually what's going on. Not only in UI, it needs
// to be always present ... right on the menu bar ... the same font and the same style as our voice to text and the same VU meter".
// The same look as Voice to Text (Mantra)'s display (BandField in MANTRA_VOICE_TO_TEXT mac/Sources/Pill.swift, v28-v35): monospaced
// semibold 9.5 pt words on a 55 % black rounded band, 16 pt wider than the words, and under it the hairline VU meter (2 pt rounded
// track at 18 %, green, orange above -12 dB, red above -3 dB, floor -54 dB, a peak hold that falls back slowly; the microphone is
// mono = ONE bar, no L/R labels: MANTRA_MANIFEST vu-meter-mono-stereo.md). One mark more: a small padlock left of the word while
// Space Bar Mode holds Macro Recorder's lock ("keyboard and mouse are off"), so he sees why other automation waits.
// Kept as its own file so Voice to Text can adopt it as the shared module at its next update (one module everywhere; Voice to
// Text's behaviour is not changed now).
import AppKit

final class StatusBand: NSView {
    static let floorDB: Float = -54
    var segments: [(String, NSColor)] = [] { didSet { needsDisplay = true } }    // coloured parts of one line
    var word: String { get { segments.map { $0.0 }.joined() } set { segments = [(newValue, wordColor)] } }
    var wordColor: NSColor = .white { didSet { if segments.count == 1 { segments = [(segments[0].0, wordColor)] } } }
    var locked = false { didSet { if locked != oldValue { needsDisplay = true } } }
    /// v13: a single play or pause is drawn as a shape in the ring; the alarm turns the ring red instead of adding "!"
    enum Symbol { case play, pause }
    var symbol: Symbol? = nil { didSet { needsDisplay = true } }
    var alarm = false { didSet { if alarm != oldValue { needsDisplay = true } } }
    var meterDB: Float? {
        didSet {
            if let db = meterDB { peak = max(db, peak - 0.35) } else { peak = StatusBand.floorDB }
            needsDisplay = true
        }
    }
    private var peak: Float = StatusBand.floorDB
    override var isFlipped: Bool { true }
    override func hitTest(_ p: NSPoint) -> NSView? { nil }      // the status item's button takes the click

    private var font: NSFont { .monospacedSystemFont(ofSize: 9.5, weight: .semibold) }
    var wantedWidth: CGFloat {
        let t = (word as NSString).size(withAttributes: [.font: font]).width
        // v12: a copper ring round the symbol, no pipes: a single symbol sits in a circle, longer words in a pill
        if symbol != nil && !locked { return 20 }
        return max(20, ceil(t) + 16 + (locked ? 12 : 0))
    }
    /// the copper of the COPPER skin (MANTRA_MANIFEST kits/audio-skins, accent #e8a07a), as on his other menu-bar icons
    static let copper = NSColor(red: 0xe8 / 255.0, green: 0xa0 / 255.0, blue: 0x7a / 255.0, alpha: 1)
    private func x(_ db: Float, _ track: NSRect) -> CGFloat {
        track.minX + CGFloat(max(0, min(1, (db - StatusBand.floorDB) / -StatusBand.floorDB))) * track.width
    }
    override func draw(_ r: NSRect) {
        guard !segments.isEmpty else { return }
        // v12 (Marko, 15.12.2026: "The green thing, green play or whatever pause ... needs just to have circle around it in a copper
        // color. So circle it and remove pipes."): no pipes, no dark band; a 1.5 pt copper ring.
        // v13 (Marko, 15.12.2026: "everything must be 100% centered, vertical and horizontal ... even one pixel off is not
        // acceptable"): the play and pause are DRAWN shapes, never typed glyphs (a typed glyph sits off-centre in every font;
        // skill align): the triangle is centred by its area centroid (w/3 from its flat side), the pause bars by their box, all
        // on whole pixels of a 2x screen. The ring is a circle of 18 pt in a 20 pt square, its centre the band's centre.
        let band = bounds
        let cx = band.midX, cy = band.midY
        let alarmRed = NSColor(red: 1, green: 0.35, blue: 0.31, alpha: 1)
        let ringColour = alarm ? alarmRed : StatusBand.copper
        if let sym = symbol {
            let d: CGFloat = 18
            let ring = NSBezierPath(ovalIn: NSRect(x: cx - d / 2 + 0.75, y: cy - d / 2 + 0.75, width: d - 1.5, height: d - 1.5))
            ring.lineWidth = 1.5; ringColour.setStroke(); ring.stroke()
            let colour = segments.first?.1 ?? .white
            colour.setFill()
            switch sym {
            case .play:
                let th: CGFloat = 8, tw: CGFloat = 7          // pointing right; centroid at tw/3 from the flat side
                let left = cx - tw / 3, top = cy - th / 2
                let t = NSBezierPath()
                t.move(to: NSPoint(x: left, y: top)); t.line(to: NSPoint(x: left, y: top + th)); t.line(to: NSPoint(x: left + tw, y: cy)); t.close()
                t.fill()
            case .pause:
                let bw: CGFloat = 2.5, gap: CGFloat = 2, bh: CGFloat = 8
                let x0 = cx - (bw * 2 + gap) / 2
                NSBezierPath(roundedRect: NSRect(x: x0, y: cy - bh / 2, width: bw, height: bh), xRadius: 0.5, yRadius: 0.5).fill()
                NSBezierPath(roundedRect: NSRect(x: x0 + bw + gap, y: cy - bh / 2, width: bw, height: bh), xRadius: 0.5, yRadius: 0.5).fill()
            }
            return
        }
        // longer words ("❚❚ 2/3", "⟲ 1"): a copper pill, the words centred on it by their cap height
        let pill = NSBezierPath(roundedRect: band.insetBy(dx: 1.75, dy: 1.75), xRadius: (band.height - 3.5) / 2, yRadius: (band.height - 3.5) / 2)
        pill.lineWidth = 1.5; ringColour.setStroke(); pill.stroke()
        var left: CGFloat = 0
        if locked, let img = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: "keyboard and mouse are off") {
            let cfg = img.withSymbolConfiguration(.init(pointSize: 8, weight: .bold))?.tinted(NSColor(red: 0.91, green: 0.45, blue: 0.23, alpha: 1))
            let s = cfg?.size ?? .zero
            cfg?.draw(in: NSRect(x: 8, y: cy - s.height / 2, width: s.width, height: s.height))
            left = 8 + s.width + 3
        }
        let att = NSMutableAttributedString()
        for (t, c) in segments { att.append(NSAttributedString(string: t, attributes: [.font: font, .foregroundColor: c])) }
        let sz = att.size()
        let x0 = left > 0 ? left : (band.width - sz.width) / 2
        // flipped view: the cap height's middle on cy
        let capMid = font.ascender - font.capHeight / 2
        att.draw(at: NSPoint(x: (x0 * 2).rounded() / 2, y: ((cy - capMid) * 2).rounded() / 2))
        guard meterDB != nil else { return }      // Claude Control v7: no meter, no hairline, only the symbol
        // the hairline meter on the bottom edge (flipped view: bottom = maxY)
        let track = NSRect(x: band.minX + 7, y: band.maxY - 3, width: max(0, band.width - 14), height: 2)
        guard track.width > 4 else { return }
        NSColor(white: 1, alpha: 0.18).setFill()
        NSBezierPath(roundedRect: track, xRadius: 1, yRadius: 1).fill()
        guard let db = meterDB, db > StatusBand.floorDB else { return }
        let end = x(db, track), x12 = x(-12, track), x3 = x(-3, track)
        let green = NSColor(red: 0.2, green: 0.82, blue: 0.48, alpha: 1), red = NSColor(red: 1, green: 0.35, blue: 0.31, alpha: 1)
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: NSRect(x: track.minX, y: track.minY, width: end - track.minX, height: track.height), xRadius: 1, yRadius: 1).addClip()
        green.setFill(); NSRect(x: track.minX, y: track.minY, width: min(end, x12) - track.minX, height: track.height).fill()
        if end > x12 { NSColor.orange.setFill(); NSRect(x: x12, y: track.minY, width: min(end, x3) - x12, height: track.height).fill() }
        if end > x3 { red.setFill(); NSRect(x: x3, y: track.minY, width: end - x3, height: track.height).fill() }
        NSGraphicsContext.restoreGraphicsState()
        let px = x(peak, track)
        (peak > -3 ? red : peak > -12 ? NSColor.orange : green).setFill()
        NSRect(x: min(px, track.maxX - 2), y: track.minY, width: 2, height: track.height).fill()
    }
}

extension NSImage {
    func tinted(_ c: NSColor) -> NSImage {
        let i = NSImage(size: size, flipped: false) { r in self.draw(in: r); c.set(); r.fill(using: .sourceAtop); return true }
        return i
    }
}
