// The number row on the pairing screen (December 2026): the ten number keys drawn like the phone's, lighting up the
// ones held on this keyboard, so a person pairing with a phone presses the same keys it shows. Any other key held
// (desktop to desktop any two of the 48 keys work) shows as an extra key at the end. Display only: the keys are read
// by the pairing window, in front only.
import AppKit

final class HoldKeysView: NSView {
    /// Scan code → label of the keys held on this keyboard now.
    var held: [Int: String] = [:] { didSet { needsDisplay = true } }

    static let digits: [(Int, String)] = [(0x02, "1"), (0x03, "2"), (0x04, "3"), (0x05, "4"), (0x06, "5"),
                                          (0x07, "6"), (0x08, "7"), (0x09, "8"), (0x0A, "9"), (0x0B, "0")]
    /// The Mac's numeric keypad digits (kVK_ANSI_Keypad0 to 9): they don't count, so the window says so.
    static let macKeypad: Set<UInt16> = [0x52, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5B, 0x5C]

    private let cap: CGFloat = 30, gap: CGFloat = 5, h: CGFloat = 34

    override var intrinsicContentSize: NSSize { NSSize(width: 400, height: h + 2) }
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let amber = NSColor(srgbRed: 1, green: 179 / 255, blue: 0, alpha: 1)
        let caps = Self.digits.map { ($0.1, held[$0.0] != nil) }
        let digitCodes = Set(Self.digits.map { $0.0 })
        let extra = held.filter { !digitCodes.contains($0.key) }.sorted { $0.key < $1.key }.prefix(2)
        var x: CGFloat = 1
        func draw(_ label: String, _ lit: Bool) {
            let r = NSRect(x: x, y: 1, width: cap, height: h)
            let p = NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6)
            (lit ? amber : NSColor.quaternaryLabelColor).setFill()
            p.fill()
            (lit ? amber.shadow(withLevel: 0.3) ?? amber : NSColor.separatorColor).setStroke()
            p.lineWidth = 1
            p.stroke()
            let a: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 15, weight: .semibold),
                                                    .foregroundColor: lit ? NSColor.black : NSColor.labelColor]
            let s = label as NSString
            let sz = s.size(withAttributes: a)
            s.draw(at: NSPoint(x: r.midX - sz.width / 2, y: r.midY - sz.height / 2), withAttributes: a)
            x += cap + gap
        }
        for c in caps { draw(c.0, c.1) }
        if !extra.isEmpty { x += 8 }
        for e in extra { draw(e.value, true) }
    }
}
