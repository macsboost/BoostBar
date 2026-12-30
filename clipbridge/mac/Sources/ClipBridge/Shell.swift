// The menu bar shell: paperclip, transfer bar, hover panel, menu, pairing prompts and the log window.
import AppKit
import LocalAuthentication

func human(_ n: Double) -> String {
    if n < 1024 { return String(format: "%.0f bytes", n) }
    if n < 1024 * 1024 { return String(format: "%.1f KB", n / 1024) }
    return String(format: "%.1f MB", n / 1024 / 1024)
}

func ago(_ t: TimeInterval) -> String {
    let d = max(0, now() - t)
    let f = DateFormatter()
    f.dateFormat = "h:mm a"
    let when = f.string(from: Date(timeIntervalSince1970: t))
    if d < 60 { return "just now, \(when)" }
    if d < 3600 { return "\(Int(d / 60)) min ago, \(when)" }
    return when
}

/// December 2026: the hover's first line when the last copy didn't go across: the reason, and what to do. Machines
/// with the same reason share a sentence; two reasons at most, then "and N more". The same words on every system
/// (BoostBar's shell has the same function).
func clipNotDeliveredText(_ n: Engine.NotDelivered) -> String {
    guard let first = n.peers.first else { return "" }
    if n.direction == "in" { return "A copy from \(first.name) broke off before it arrived. Copy it again there." }
    let size = human(Double(n.size))
    var order: [String] = []
    for p in n.peers where !order.contains(p.why) { order.append(p.why) }
    var out: [String] = []
    for why in order.prefix(2) {
        let who = n.peers.filter { $0.why == why }.map { $0.name }
        let many = who.count > 1
        let tail: String
        switch why {
        case "too big for bluetooth": tail = "\(size) is too big for Bluetooth. Put both on the same network."
        case "needs the network": tail = "files this size need the network. Put both on the same network."
        case "over the limit": tail = "\(size) is over the copy limit. Raise it in ClipBridge's settings."
        case "failed": tail = "the transfer broke off. Copy it again."
        case "gone": tail = many ? "they aren't connected now. They get the copy if they are back within 2 minutes."
            : "it isn't connected now. It gets the copy if it is back within 2 minutes."
        default: tail = why + "."
        }
        out.append("Didn't reach \(who.joined(separator: ", ")): \(tail)")
    }
    if order.count > 2 { out.append("and \(order.count - 2) more") }
    return out.joined(separator: " ")
}

/// December 2026: a copy made more than 2 minutes ago on another machine can be fetched by hand (Engine.olderOffer):
/// the hover's line for it, "Copied 6 min ago on Office PC". `age` in seconds. The same words on every system
/// (BoostBar's shell and the iPhone app have the same function).
func clipOlderText(name: String, age: Double) -> String {
    "Copied \(max(1, Int(age / 60))) min ago on \(name)"
}

/// ... and the menu item that fetches it: "Get the copy from Office PC (6 min ago)".
func clipOlderMenuText(name: String, age: Double) -> String {
    "Get the copy from \(name) (\(max(1, Int(age / 60))) min ago)"
}

/// December 2026: the line above the radar: how many machines are linked, and who is missing ("Shop PC away",
/// "Shop PC and Den Mac away", "Shop PC and 2 more away"). `machines` is each member's name and whether it is linked.
func clipLinkedText(_ machines: [(name: String, linked: Bool)]) -> String {
    if machines.isEmpty { return "On" }
    let up = machines.filter { $0.linked }.count
    let away = machines.filter { !$0.linked }.map { $0.name }
    var s = "On \u{00B7} \(up) of \(machines.count) linked"
    if !away.isEmpty && up > 0 {
        s += " \u{00B7} " + (away.count <= 2 ? away.joined(separator: " and ") : "\(away[0]) and \(away.count - 1) more") + " away"
    }
    return s
}

enum Art {
    /// The paperclip, standing upright, in an 18-point box at `origin` (drawn on a 24-point grid).
    static func paperclip(at origin: NSPoint, color: NSColor, slashed: Bool) {
        let ctx = NSGraphicsContext.current!.cgContext
        ctx.saveGState()
        ctx.translateBy(x: origin.x, y: origin.y)
        ctx.scaleBy(x: 18.0 / 24.0, y: 18.0 / 24.0)
        ctx.translateBy(x: 0, y: -0.9)                // the clip spans y 4.5 to 21.25: centre it in the box
        let p = CGMutablePath()                       // drawn with y up: the long outer loop, then the inner one
        p.move(to: CGPoint(x: 8, y: 17))
        p.addLine(to: CGPoint(x: 8, y: 8.5))
        p.addArc(center: CGPoint(x: 12, y: 8.5), radius: 4, startAngle: .pi, endAngle: 0, clockwise: false)
        p.addLine(to: CGPoint(x: 16, y: 18.5))
        p.addArc(center: CGPoint(x: 13.25, y: 18.5), radius: 2.75, startAngle: 0, endAngle: .pi, clockwise: false)
        p.addLine(to: CGPoint(x: 10.5, y: 9.5))
        p.addArc(center: CGPoint(x: 12, y: 9.5), radius: 1.5, startAngle: .pi, endAngle: 0, clockwise: false)
        p.addLine(to: CGPoint(x: 13.5, y: 16))
        ctx.addPath(p)
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(1.8)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.strokePath()
        ctx.restoreGState()
        if slashed {
            ctx.setStrokeColor(NSColor.systemRed.cgColor)
            ctx.setLineWidth(1.6)
            ctx.move(to: CGPoint(x: origin.x + 2, y: origin.y + 2))
            ctx.addLine(to: CGPoint(x: origin.x + 16, y: origin.y + 16))
            ctx.strokePath()
        }
    }

    // December 2026: the paperclip's other drawings, in the same box and on the same grid as the wire above.
    // Green is "paste works now"; amber is "the last copy didn't go across". Each has a tone for a light menu bar.
    static func green(light: Bool) -> NSColor {
        light ? NSColor(srgbRed: 31 / 255, green: 157 / 255, blue: 58 / 255, alpha: 1) : NSColor(srgbRed: 48 / 255, green: 209 / 255, blue: 88 / 255, alpha: 1)
    }
    static func amber(light: Bool) -> NSColor {
        light ? NSColor(srgbRed: 194 / 255, green: 94 / 255, blue: 0, alpha: 1) : NSColor(srgbRed: 1, green: 159 / 255, blue: 10 / 255, alpha: 1)
    }

    /// The heavy clip: the outline filled, the inner loop left open (see-through, not painted in the bar's colour).
    /// With `upTo` under 1 only that much of it shows, from the bottom (a transfer filling the clip).
    static func ready(at origin: NSPoint, color: NSColor, upTo fraction: CGFloat = 1) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let f = max(0, min(1, fraction))
        let cg = color.cgColor
        ctx.saveGState()
        ctx.translateBy(x: origin.x, y: origin.y)
        ctx.scaleBy(x: 18.0 / 24.0, y: 18.0 / 24.0)
        ctx.translateBy(x: 0, y: -0.9)
        ctx.clip(to: CGRect(x: 0, y: 0, width: 24, height: 3.6 + 18.55 * f))     // the ink spans y 3.6 to 22.15
        ctx.setAlpha(cg.alpha)                        // the fill and its outline overlap: drawn solid, faded as one
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        let solid = cg.copy(alpha: 1) ?? cg
        let p = CGMutablePath()                       // the outer loop, closed across the top of the slot
        p.move(to: CGPoint(x: 8, y: 17))
        p.addLine(to: CGPoint(x: 8, y: 8.5))
        p.addArc(center: CGPoint(x: 12, y: 8.5), radius: 4, startAngle: .pi, endAngle: 0, clockwise: false)
        p.addLine(to: CGPoint(x: 16, y: 18.5))
        p.addArc(center: CGPoint(x: 13.25, y: 18.5), radius: 2.75, startAngle: 0, endAngle: .pi, clockwise: false)
        p.addLine(to: CGPoint(x: 10.5, y: 17))
        p.closeSubpath()
        ctx.addPath(p)
        ctx.setFillColor(solid)
        ctx.setStrokeColor(solid)
        ctx.setLineWidth(1.8)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.drawPath(using: .fillStroke)
        let cut = CGMutablePath()                     // the inner loop, taken out again
        cut.move(to: CGPoint(x: 10.5, y: 16.3))
        cut.addLine(to: CGPoint(x: 10.5, y: 9.5))
        cut.addArc(center: CGPoint(x: 12, y: 9.5), radius: 1.5, startAngle: .pi, endAngle: 0, clockwise: false)
        cut.addLine(to: CGPoint(x: 13.5, y: 16))
        ctx.addPath(cut)
        ctx.setBlendMode(.destinationOut)
        ctx.setStrokeColor(CGColor(gray: 0, alpha: 1))
        ctx.setLineWidth(1.5)
        ctx.strokePath()
        ctx.endTransparencyLayer()
        ctx.restoreGState()
    }

    /// The "!" that stands in the clip's place, as tall as the clip, when the last copy didn't go across.
    static func bang(at origin: NSPoint, color: NSColor) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        ctx.translateBy(x: origin.x, y: origin.y)
        ctx.scaleBy(x: 18.0 / 24.0, y: 18.0 / 24.0)
        ctx.translateBy(x: 0, y: -0.9)
        ctx.setStrokeColor(color.cgColor)
        ctx.setFillColor(color.cgColor)
        ctx.setLineWidth(4)
        ctx.setLineCap(.round)
        ctx.move(to: CGPoint(x: 12, y: 20))
        ctx.addLine(to: CGPoint(x: 12, y: 11))
        ctx.strokePath()
        ctx.fillEllipse(in: CGRect(x: 9.75, y: 3.65, width: 4.5, height: 4.5))
        ctx.restoreGState()
    }

    /// Status item image: the paperclip, then (during a transfer) the optional time left.
    /// December 2026: the first of these shows. Paused: dim, with the slash. `missed` (the last copy didn't go
    /// across): an amber "!" in the clip's place. A running transfer (`bar`): the dim clip fills from the bottom, green
    /// for one coming here and the bar's ink for one going out; this replaces the bar that stood beside the clip.
    /// `glow` (a copy ready to paste): the heavy green clip. Then linked or not, as before.
    static func statusImage(state: String, bar: (fraction: Double, direction: String, state: String)?, time: String?, glow: Bool = false,
                            missed: Bool = false) -> NSImage {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        let timeW: CGFloat = time.map { ($0 as NSString).size(withAttributes: [.font: font]).width + 4 } ?? 0
        let size = NSSize(width: 20 + timeW, height: 18)
        return NSImage(size: size, flipped: false) { _ in
            let base = NSColor.labelColor, dim = NSColor.labelColor.withAlphaComponent(0.45)
            let light = NSAppearance.currentDrawing().bestMatch(from: [.aqua, .darkAqua]) != .darkAqua
            let at = NSPoint(x: 1, y: 0)
            if state == "paused" {
                paperclip(at: at, color: dim, slashed: true)
            } else if missed {
                bang(at: at, color: amber(light: light))
            } else if let b = bar, b.state == "active" {
                paperclip(at: at, color: dim, slashed: false)
                ready(at: at, color: b.direction == "send" ? base : green(light: light), upTo: CGFloat(b.fraction))
            } else if glow {
                ready(at: at, color: green(light: light))
            } else {
                paperclip(at: at, color: state == "ready" ? base : dim, slashed: false)
            }
            if let t = time {
                (t as NSString).draw(at: NSPoint(x: 21, y: 2), withAttributes: [.font: font, .foregroundColor: base])
            }
            return true
        }
    }

    /// December 2026, for `--selftest`: each state draws, the heavy clip's inner loop is see-through, and the "!"
    /// has nothing of the clip's left side. Points are on the clip's 24-point grid, y down.
    static func selfTest() -> [String] {
        var bad: [String] = []
        let scale: CGFloat = 4
        func alpha(_ img: NSImage, _ gx: CGFloat, _ gy: CGFloat) -> CGFloat {
            guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(img.size.width * scale), pixelsHigh: Int(img.size.height * scale),
                                             bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                             bytesPerRow: 0, bitsPerPixel: 0) else { return -1 }
            rep.size = img.size
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            img.draw(in: NSRect(origin: .zero, size: img.size))
            NSGraphicsContext.restoreGraphicsState()
            // the clip's box starts 1 point in; the grid is 0.75 point a unit; the bitmap's rows count from the top
            let x = Int((1 + gx * 0.75) * scale), y = Int(gy * 0.75 * scale)
            return rep.colorAt(x: x, y: y)?.alphaComponent ?? -1
        }
        let wire = statusImage(state: "ready", bar: nil, time: nil)
        if alpha(wire, 8, 12) < 0.5 { bad.append("icon: the wire's left side") }
        if alpha(wire, 12, 12) > 0.05 { bad.append("icon: the wire is open inside") }
        let heavy = statusImage(state: "ready", bar: nil, time: nil, glow: true)
        if alpha(heavy, 8, 12) < 0.5 || alpha(heavy, 12, 12) < 0.5 { bad.append("icon: the heavy clip is filled") }
        let l = alpha(heavy, 10.5, 12), r = alpha(heavy, 13.5, 12)
        if l < 0 || l > 0.05 || r < 0 || r > 0.05 { bad.append("icon: the heavy clip's inner loop is see-through") }
        let bang = statusImage(state: "ready", bar: nil, time: nil, glow: true, missed: true)
        if alpha(bang, 8, 12) != 0 { bad.append("icon: the ! has nothing of the clip") }
        if alpha(bang, 12, 10) < 0.5 || alpha(bang, 12, 19) < 0.5 { bad.append("icon: the !") }
        let half = statusImage(state: "ready", bar: (0.5, "recv", "active"), time: nil)
        if alpha(half, 12, 18) < 0.5 || alpha(half, 12, 10) > 0.05 { bad.append("icon: half filled") }
        for img in [statusImage(state: "alone", bar: nil, time: nil), statusImage(state: "paused", bar: nil, time: nil, glow: true, missed: true),
                    statusImage(state: "ready", bar: (1, "send", "active"), time: "12s"), statusImage(state: "ready", bar: (0.5, "send", "failed"), time: nil)] {
            if alpha(img, 8, 12) < 0.2 { bad.append("icon: a state's clip") }
        }
        return bad
    }

    /// December 2026, for `--selftest`: the words for a copy that didn't go across, and the line above the radar.
    static func wordsSelfTest() -> [String] {
        var bad: [String] = []
        func said(_ why: [(String, String)], _ size: Int, _ direction: String = "out") -> String {
            clipNotDeliveredText(Engine.NotDelivered(direction: direction, id: "c", kind: "files", size: size, at: 0,
                                                     peers: why.map { Engine.NotDelivered.Peer(id: $0.0, name: $0.0, why: $0.1) }))
        }
        func check(_ got: String, _ want: String) { if got != want { bad.append("words: " + got) } }
        let mb62 = 6_501_171, mb300 = 300 * 1_048_576
        check(said([("Shop PC", "too big for bluetooth")], mb62), "Didn't reach Shop PC: 6.2 MB is too big for Bluetooth. Put both on the same network.")
        check(said([("Shop PC", "needs the network")], mb62), "Didn't reach Shop PC: files this size need the network. Put both on the same network.")
        check(said([("Shop PC", "over the limit")], mb300), "Didn't reach Shop PC: \(human(Double(mb300))) is over the copy limit. Raise it in ClipBridge's settings.")
        check(said([("Shop PC", "failed")], mb62), "Didn't reach Shop PC: the transfer broke off. Copy it again.")
        check(said([("Shop PC", "gone")], mb62), "Didn't reach Shop PC: it isn't connected now. It gets the copy if it is back within 2 minutes.")
        check(said([("Shop PC", "broke off")], mb62, "in"), "A copy from Shop PC broke off before it arrived. Copy it again there.")
        check(said([("Shop PC", "failed"), ("Den Mac", "gone"), ("Phone", "failed")], mb62),
              "Didn't reach Shop PC, Phone: the transfer broke off. Copy it again. Didn't reach Den Mac: it isn't connected now. It gets the copy if it is back within 2 minutes.")
        check(said([("A", "failed"), ("B", "gone"), ("C", "over the limit"), ("D", "needs the network")], mb62).hasSuffix(" and 2 more") ? "ok" : "no", "ok")
        check(said([("A", "gone"), ("B", "gone")], mb62), "Didn't reach A, B: they aren't connected now. They get the copy if they are back within 2 minutes.")
        check(said([], mb62), "")
        check(clipLinkedText([]), "On")
        check(clipLinkedText([("Shop PC", true), ("Den Mac", true)]), "On \u{00B7} 2 of 2 linked")
        check(clipLinkedText([("Shop PC", false), ("Den Mac", true), ("Phone", true)]), "On \u{00B7} 2 of 3 linked \u{00B7} Shop PC away")
        check(clipLinkedText([("Shop PC", false), ("Den Mac", false), ("Phone", true)]), "On \u{00B7} 1 of 3 linked \u{00B7} Shop PC and Den Mac away")
        check(clipLinkedText([("Shop PC", false), ("Den Mac", false), ("Phone", false), ("Pad", true)]), "On \u{00B7} 1 of 4 linked \u{00B7} Shop PC and 2 more away")
        check(clipLinkedText([("Shop PC", false)]), "On \u{00B7} 0 of 1 linked")
        // an older copy that can be fetched by hand: whole minutes, never less than 1
        check(clipOlderText(name: "Office PC", age: 6 * 60 + 40), "Copied 6 min ago on Office PC")
        check(clipOlderText(name: "Office PC", age: 125), "Copied 2 min ago on Office PC")
        check(clipOlderText(name: "Den Mac", age: 20), "Copied 1 min ago on Den Mac")
        check(clipOlderText(name: "Den Mac", age: 3599), "Copied 59 min ago on Den Mac")
        check(clipOlderMenuText(name: "Office PC", age: 6 * 60 + 40), "Get the copy from Office PC (6 min ago)")
        check(clipOlderMenuText(name: "Den Mac", age: 0), "Get the copy from Den Mac (1 min ago)")
        return bad
    }
}

/// The hover panel (0.4.21): a radar of the machines in range and the last transfer, or a small panel with a pie of
/// a transfer's progress. Shown on hover, and kept open by a left click on the paperclip.
/// 0.4.18: the paste notice under the paperclip: what was pasted, from where, and for files sent when pasted, a live
/// progress bar with a × to cancel.
final class NoticeView: NSView {
    weak var shell: Shell?
    var info: PasteInfo?
    var shownAt = Date(), endedAt: Date?
    var hovering = false
    override var isFlipped: Bool { true }
    var closeRect: NSRect { NSRect(x: bounds.width - 24, y: 6, width: 18, height: 18) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach { removeTrackingArea($0) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if closeRect.insetBy(dx: -4, dy: -4).contains(p) { shell?.closeNotice(cancel: true) }
    }

    var wantedSize: NSSize {
        var h: CGFloat = 60
        if info?.detail != nil { h += 17 }
        if info?.transfer != nil { h += 40 }
        return NSSize(width: 340, height: max(h, info?.thumb != nil ? 76 : 0))
    }

    override func draw(_ dirty: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
        guard let info = info else { return }
        var x: CGFloat = 12
        if let t = info.thumb {
            t.draw(in: NSRect(x: 10, y: 10, width: 56, height: 56), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            x = 76
        }
        let w = bounds.width - x - 30
        func text(_ s: String, _ y: CGFloat, _ font: NSFont, _ color: NSColor) {
            let st = NSMutableParagraphStyle(); st.lineBreakMode = .byTruncatingMiddle
            (s as NSString).draw(in: NSRect(x: x, y: y, width: w, height: 17), withAttributes: [.font: font, .foregroundColor: color, .paragraphStyle: st])
        }
        let tr = info.transfer
        let state = tr?.state ?? "done"
        let head = tr == nil ? "Ready to paste from \(info.from)"
            : state == "active" ? "Pasting from \(info.from)" : state == "done" ? "Pasted from \(info.from)" : "Paste stopped"
        text(head, 10, .systemFont(ofSize: 12, weight: .semibold), .labelColor)
        text(info.title, 28, .systemFont(ofSize: 12), .labelColor)
        var y: CGFloat = 46
        if let d = info.detail { text(d, y, .systemFont(ofSize: 11), .secondaryLabelColor); y += 17 }
        // the close button
        let c = closeRect
        NSColor.tertiaryLabelColor.setStroke()
        let xp = NSBezierPath(); xp.lineWidth = 1.5
        xp.move(to: NSPoint(x: c.minX + 5, y: c.minY + 5)); xp.line(to: NSPoint(x: c.maxX - 5, y: c.maxY - 5))
        xp.move(to: NSPoint(x: c.maxX - 5, y: c.minY + 5)); xp.line(to: NSPoint(x: c.minX + 5, y: c.maxY - 5))
        xp.stroke()
        // the bar: full for a quick paste, live for files sent when pasted
        let frac = tr?.fraction ?? 1
        let bar = NSRect(x: x, y: y + 2, width: bounds.width - x - 12, height: 6)
        NSColor.black.withAlphaComponent(0.15).setFill()
        NSBezierPath(roundedRect: bar, xRadius: 3, yRadius: 3).fill()
        (state == "failed" || state == "cancelled" ? NSColor.systemRed : NSColor.controlAccentColor).setFill()
        NSBezierPath(roundedRect: NSRect(x: bar.minX, y: bar.minY, width: max(6, bar.width * CGFloat(frac)), height: bar.height), xRadius: 3, yRadius: 3).fill()
        guard let t = tr else { return }
        var line: String
        if state == "active" {
            line = "\(human(Double(t.doneBytes))) of \(human(Double(t.totalBytes)))  ·  \(human(t.rate()))/s"
            if let left = t.secondsLeft() { line += "  ·  about \(Int(left.rounded())) s left" }
        } else if state == "done" {
            line = String(format: "Done: %@ in %.0f s", human(Double(t.doneBytes)), max(1, (t.finished ?? now()) - t.started))
        } else {
            line = state == "cancelled" ? "Cancelled" : "Stopped"
        }
        text(line, y + 14, .monospacedDigitSystemFont(ofSize: 11, weight: .regular), .secondaryLabelColor)
        if let n = t.peers.values.compactMap({ $0.note }).first, state == "active" { text(n, y + 30, .systemFont(ofSize: 11), .systemOrange) }
    }
}

/// 0.4.21: the radar: the machines in range with a phosphor sweep. The distance from the middle is the last ping, or
/// for machines not yet paired the Bluetooth signal strength; the angle is fixed per machine and means nothing. On the
/// pairing screen, machines that could pair are bright and machines already in the group dim.
final class RadarView: NSView {
    weak var engine: Engine?
    var pairing = false
    var centerLabel = "this Mac"
    override var isFlipped: Bool { true }
    private var angle: CGFloat = 0
    private var lastFrame = Date()
    private var lit: [String: Date] = [:]
    private var timer: Timer?
    // December 2026, the same on every system: green is the network (also with Bluetooth beside it), blue is Bluetooth
    // alone, yellow is a machine that isn't paired. The beam keeps its own light blue.
    static let blue = NSColor(srgbRed: 0.24, green: 0.76, blue: 1, alpha: 1)
    static let green = NSColor(srgbRed: 0.24, green: 0.82, blue: 0.35, alpha: 1)
    static let amber = NSColor(srgbRed: 1, green: 0.86, blue: 0.16, alpha: 1)
    static let turn: CGFloat = 2                    // seconds for one turn of the beam
    /// December 2026: like a real radar, a dot changes only when the beam passes it. What was painted at the last pass:
    private var shown: [String: Blip] = [:]
    private var ghosts: [String: (r: CGFloat, at: Date)] = [:]      // where a dot was before it moved, fading for one turn
    private var gone: [String: Date] = [:]                          // a machine that left, fading out after the beam passed
    private var seeded = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if timer == nil, window != nil {
            timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.step() }
        }
    }

    /// `ring` (December 2026): linked by Bluetooth alone. Drawn as a ring, the network as a filled dot, so the
    /// difference doesn't rest on colour alone.
    private struct Blip { let key: String, label: String, a: CGFloat, r: CGFloat, color: NSColor, cap: CGFloat, away: Bool, ring: Bool }

    private func blips() -> [Blip] {
        guard let e = engine else { return [] }
        return e.radar(pairing: pairing).map { b in
            var h: UInt32 = 2166136261
            for c in b.key.utf8 { h = (h ^ UInt32(c)) &* 16777619 }
            let color = b.kind != "member" ? Self.amber : b.link == "bluetooth" ? Self.blue : Self.green
            return Blip(key: b.key, label: b.label, a: CGFloat(h % 3600) / 3600 * 2 * .pi, r: b.radius, color: color,
                        cap: pairing && b.kind == "member" ? 0.22 : 1, away: b.link == nil,
                        ring: b.kind == "member" && b.link == "bluetooth")
        }
    }

    private func step() {
        // (off screen the scope keeps nothing: when it shows again it starts from what is true then)
        guard let w = window, w.isVisible, !isHidden else { lastFrame = Date(); seeded = false; return }
        let dt = CGFloat(min(0.1, Date().timeIntervalSince(lastFrame)))
        lastFrame = Date()
        let a0 = angle, t = Date()
        angle += dt * 2 * .pi / Self.turn               // one turn in 2 s
        func passed(_ a: CGFloat) -> Bool {
            let d = (a - a0).truncatingRemainder(dividingBy: 2 * .pi)
            return (d < 0 ? d + 2 * .pi : d) <= angle - a0
        }
        let live = blips()
        if !seeded { seeded = true; shown = [:]; ghosts = [:]; gone = [:]; for b in live { shown[b.key] = b } }
        for b in live where passed(b.a) {               // painted as the beam crosses it: the place, the color, the name
            if let old = shown[b.key], abs(old.r - b.r) > 0.02 { ghosts[b.key] = (old.r, t) }
            shown[b.key] = b
            gone[b.key] = nil
            if !b.away { lit[b.key] = t }
        }
        let keys = Set(live.map { $0.key })
        for (k, b) in shown where !keys.contains(k) {
            if let g = gone[k] { if t.timeIntervalSince(g) > Double(Self.turn) { shown[k] = nil; gone[k] = nil; ghosts[k] = nil } }
            else if passed(b.a) { gone[k] = t }         // it left: not painted again, and fades out over one turn
        }
        ghosts = ghosts.filter { t.timeIntervalSince($0.value.at) < Double(Self.turn) }
        if angle > 2 * .pi * 1000 { angle = angle.truncatingRemainder(dividingBy: 2 * .pi) }
        needsDisplay = true
    }

    /// What the scope shows now: every dot as it was when the beam last passed it.
    private func painted() -> [Blip] { shown.values.sorted { $0.key < $1.key } }

    /// December 2026, the pairing screen: a name on a dark tag, so it reads over the sweep: beside the dot, else
    /// under or over it (only under it when `side` is 0), inside the radar and off the other names and dots; if nothing
    /// is free, moved down.
    private func tag(_ text: String, x: CGFloat, y: CGFloat, side: CGFloat, color: NSColor, in r: NSRect, _ tags: inout [NSRect]) {
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        para.alignment = .center
        let at: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: color, .paragraphStyle: para]
        let w = min((text as NSString).size(withAttributes: at).width.rounded(.up) + 16, r.width - 8), h: CGFloat = 21
        func place(_ tx: CGFloat, _ ty: CGFloat) -> NSRect {
            NSRect(x: max(r.minX + 4, min(tx, r.maxX - 4 - w)), y: max(r.minY + 2, min(ty, r.maxY - 2 - h)), width: w, height: h)
        }
        var spots: [NSRect] = []
        if side == 0 {
            spots = [place(x - w / 2, y)]
        } else {
            if x + side + w <= r.maxX - 4 { spots.append(place(x + side, y - h / 2)) }
            if x - side - w >= r.minX + 4 { spots.append(place(x - side - w, y - h / 2)) }
            for sy in [y + 8, y - 8 - h] {
                for sx in [x - w / 2, x - 14, x + 14 - w] { spots.append(place(sx, sy)) }
            }
        }
        var t = spots[0]
        if let free = spots.first(where: { s in !tags.contains { $0.intersects(s) } }) {
            t = free
        } else if side == 0 {
            return                                            // this machine's own name: only where there's room
        } else {
            while let hit = tags.first(where: { $0.intersects(t) && $0.maxY + 2 + h <= r.maxY }) { t.origin.y = hit.maxY + 2 }
        }
        tags.append(t)
        NSColor(srgbRed: 14 / 255, green: 14 / 255, blue: 18 / 255, alpha: 0.88).setFill()
        NSBezierPath(roundedRect: t, xRadius: 5, yRadius: 5).fill()
        (text as NSString).draw(in: t.insetBy(dx: 4, dy: 2), withAttributes: at)
    }

    override func draw(_ dirty: NSRect) {
        let r = bounds, white = NSColor.white
        NSColor.white.withAlphaComponent(0.06).setFill()
        NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6).fill()
        let c = NSPoint(x: r.midX, y: r.midY), R = min(r.width, r.height) / 2 - 6
        NSColor.white.withAlphaComponent(0.13).setStroke()
        // range rings where a machine answers in 1, 10 and 100 ms (Hold.radius(pingMs:)), and the rim
        for k in [0.18, 0.49, 0.80, 1.0] as [CGFloat] {
            let p = NSBezierPath(ovalIn: NSRect(x: c.x - R * k, y: c.y - R * k, width: 2 * R * k, height: 2 * R * k)); p.lineWidth = 1; p.stroke()
        }
        let ticks = NSBezierPath()                       // a mark every 30 degrees round the rim
        for i in 0..<12 {
            let a = CGFloat(i) * .pi / 6
            ticks.move(to: NSPoint(x: c.x + (R - 4) * cos(a), y: c.y + (R - 4) * sin(a)))
            ticks.line(to: NSPoint(x: c.x + R * cos(a), y: c.y + R * sin(a)))
        }
        NSColor.white.withAlphaComponent(0.3).setStroke()
        ticks.lineWidth = 1; ticks.stroke()
        NSColor.white.withAlphaComponent(0.13).setStroke()
        if !pairing {
            let ra: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 8), .foregroundColor: white.withAlphaComponent(0.32)]
            for (k, name) in [(0.18, "1 ms"), (0.49, "10 ms"), (0.80, "100 ms")] as [(CGFloat, String)] {
                (name as NSString).draw(at: NSPoint(x: c.x + 3, y: c.y - R * k - 10), withAttributes: ra)
            }
        }
        let cross = NSBezierPath()
        cross.move(to: NSPoint(x: c.x - R, y: c.y)); cross.line(to: NSPoint(x: c.x + R, y: c.y))
        cross.move(to: NSPoint(x: c.x, y: c.y - R)); cross.line(to: NSPoint(x: c.x, y: c.y + R))
        cross.lineWidth = 1; cross.stroke()
        // phosphor: the beam's wake fades over about two and a half seconds
        let steps = 48, span = CGFloat(300.0 / 48.0) * .pi / 180
        for i in stride(from: steps - 1, through: 0, by: -1) {
            let age = CGFloat(i) * span / (2 * .pi / Self.turn)
            let al = 0.55 * exp(-age * 1.1)
            if al < 0.01 { continue }
            let p = NSBezierPath()
            p.move(to: c)
            p.appendArc(withCenter: c, radius: R, startAngle: (angle - CGFloat(i + 1) * span) * 180 / .pi,
                        endAngle: (angle - CGFloat(i) * span) * 180 / .pi + 0.6, clockwise: false)
            p.close()
            Self.blue.withAlphaComponent(al).setFill()
            p.fill()
        }
        if pairing {          // the pairing screen is for reading the names: the wake is turned down behind them
            NSColor(srgbRed: 32 / 255, green: 32 / 255, blue: 36 / 255, alpha: 0.47).setFill()
            NSBezierPath(ovalIn: NSRect(x: c.x - R, y: c.y - R, width: 2 * R, height: 2 * R)).fill()
        }
        let beam = NSBezierPath()
        beam.move(to: c); beam.line(to: NSPoint(x: c.x + R * cos(angle), y: c.y + R * sin(angle)))
        NSColor(srgbRed: 0.59, green: 0.88, blue: 1, alpha: 0.95).setStroke()
        beam.lineWidth = 1.5; beam.stroke()
        white.setFill()
        NSBezierPath(ovalIn: NSRect(x: c.x - 3.5, y: c.y - 3.5, width: 7, height: 7)).fill()
        var tags: [NSRect] = []
        if pairing {
            // the dots first: no name covers one
            tags = [NSRect(x: c.x - 6, y: c.y - 6, width: 12, height: 12)] + painted().map {
                NSRect(x: c.x + R * $0.r * cos($0.a) - 6, y: c.y + R * $0.r * sin($0.a) - 6, width: 12, height: 12)
            }
        } else {
            (centerLabel as NSString).draw(at: NSPoint(x: c.x - 18, y: c.y + 6),
                                           withAttributes: [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: white.withAlphaComponent(0.55)])
        }
        for b in painted() {
            let p = NSPoint(x: c.x + R * b.r * cos(b.a), y: c.y + R * b.r * sin(b.a))
            let age = lit[b.key].map { Date().timeIntervalSince($0) } ?? 99
            // brightest as the beam crosses it, then fading to a quarter until the next pass
            var k = (b.away ? 0.25 : max(0.25, 1 - 0.75 * CGFloat(age) / Self.turn)) * b.cap
            if pairing { k = b.away ? 0.5 : b.cap < 1 ? 0.6 : 1 }        // steady dots
            if let g = gone[b.key] { k *= max(0, 1 - CGFloat(Date().timeIntervalSince(g)) / Self.turn) }
            if let old = ghosts[b.key] {                                  // where it was before: a fading ghost
                let q = NSPoint(x: c.x + R * old.r * cos(b.a), y: c.y + R * old.r * sin(b.a))
                b.color.withAlphaComponent(0.3 * max(0, 1 - CGFloat(Date().timeIntervalSince(old.at)) / Self.turn)).setFill()
                NSBezierPath(ovalIn: NSRect(x: q.x - 3, y: q.y - 3, width: 6, height: 6)).fill()
            }
            if b.ring && !b.away {
                b.color.withAlphaComponent(k).setStroke()
                let o = NSBezierPath(ovalIn: NSRect(x: p.x - 3.6, y: p.y - 3.6, width: 7.2, height: 7.2))
                o.lineWidth = 1.8
                o.stroke()
            } else {
                (b.away ? NSColor.white : b.color).withAlphaComponent(k).setFill()
                NSBezierPath(ovalIn: NSRect(x: p.x - 4.5, y: p.y - 4.5, width: 9, height: 9)).fill()
            }
            if !b.away && age < 0.4 && b.cap == 1 {                       // a ring flares as the beam passes
                let g = 4.5 + CGFloat(age) * 22
                b.color.withAlphaComponent(0.5 * (1 - CGFloat(age) / 0.4)).setStroke()
                NSBezierPath(ovalIn: NSRect(x: p.x - g, y: p.y - g, width: 2 * g, height: 2 * g)).stroke()
            }
            if pairing {
                tag(b.away ? "\(b.label): away" : b.label, x: p.x, y: p.y, side: 10,
                    color: b.cap == 1 ? Self.amber : b.away ? NSColor(white: 0.75, alpha: 1) : white, in: r, &tags)
                continue
            }
            let label = (b.away ? "\(b.label): away" : b.label) as NSString
            let la: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11),
                                                    .foregroundColor: white.withAlphaComponent((b.away ? 0.4 : 0.45 + 0.5 * k) * (b.cap < 1 ? 0.6 : 1))]
            let lw = label.size(withAttributes: la).width
            let lx = p.x + 8 + lw > r.maxX - 4 ? p.x - 8 - lw : p.x + 8
            label.draw(at: NSPoint(x: lx, y: p.y - 7), withAttributes: la)
        }
        if pairing { tag(centerLabel, x: c.x, y: c.y + 8, side: 0, color: white, in: r, &tags) }
    }
}

final class HoverView: NSView {
    weak var shell: Shell?
    var pinned = false
    override var isFlipped: Bool { true }

    // 0.4.21: BoostBar's hover look (dark HUD, 400 wide, 13 pt semibold title, dim lines). Two faces: the radar, with
    // a phosphor sweep, the machines in range and the last transfer's stats; and, while a transfer runs, a small panel
    // with a pie of its progress, where it comes from and its stats.
    static let width: CGFloat = 400, compactWidth: CGFloat = 320
    private static let radarH: CGFloat = 190
    let radar = RadarView()
    private var timer: Timer?
    private var transfer: Transfer? {
        guard let e = shell?.engine else { return nil }
        if let t = e.activeTransfer() { return t }
        return e.recentTransfers().filter { t in
            guard let f = t.finished else { return false }
            return now() - f < 3 && f - t.started > 0.3
        }.max { ($0.finished ?? 0) < ($1.finished ?? 0) }
    }

    /// The rows a status line and the menu use.
    func lines() -> [String] { [title(), subtitle()] }

    private func title() -> String {
        guard let e = shell?.engine else { return "ClipBridge" }
        if let t = transfer {
            let who = t.peers.keys.map { e.nameOf($0) }.sorted().joined(separator: ", ")
            let verb = t.direction == "send" ? (t.state == "active" ? "Sending to" : "Sent to")
                : (t.state == "active" ? "Pasting from" : t.state == "done" ? "Pasted from" : "Paste from")
            return "\(verb) \(who.isEmpty ? "another machine" : who)" + (t.state == "failed" ? ": stopped" : t.state == "cancelled" ? ": cancelled" : "")
        }
        return "ClipBridge"
    }

    private func subtitle() -> String {
        guard let sh = shell else { return "" }
        let e = sh.engine
        if let t = transfer { return sh.transferTitle(t) }
        var s: String
        let info = e.linkInfo()
        switch e.status() {
        case "off": s = "Off: no machines yet. Add one in Settings."
        case "paused": s = "Paused"
        default: s = clipLinkedText(info.map { (name: $0.name, linked: !$0.links.isEmpty) })     // and who is away
        }
        if e.networkOff { s = "Local Network is off for ClipBridge" }
        if let inv = e.inviteOpen() { s += " \u{00B7} code \(inv.code.prefix(4)) \(inv.code.suffix(4))" }
        return s
    }

    private func stats() -> [(String, String)] {
        guard let e = shell?.engine else { return [] }
        if let t = transfer {
            let via = Set(t.peers.values.map { $0.path == "bluetooth" ? "Bluetooth" : "network" }).sorted().joined(separator: " + ")
            var out = [("Size", "\(human(Double(t.doneBytes))) of \(human(Double(t.totalBytes)))")]
            if t.state == "active" {
                out.append(("Speed", "\(human(t.rate()))/s"))
                if let n = t.peers.values.compactMap({ $0.note }).first(where: { $0.hasPrefix("waiting") }) { out.append(("Paused", n)) }
            else { out.append(("Left", t.secondsLeft().map { $0 < 1 ? "almost done" : "\(Int($0.rounded())) s" } ?? "working it out")) }
            } else {
                out.append(("Speed", "avg \(human(t.avgRate()))/s"))
                out.append(("Took", String(format: "%.1f s", max(0.1, (t.finished ?? now()) - t.started))))
            }
            out.append(("Via", via.isEmpty ? "network" : via))
            return out
        }
        guard let lc = e.lastCopy else { return [("Last transfer", "none yet")] }
        let who = lc.peers.map { e.nameOf($0) }.joined(separator: ", ")
        var out = [("Last transfer", "\(lc.direction == "received" ? "from" : "to") \(who.isEmpty ? "nobody" : who), \(shortAgo(lc.at))"),
                   ("What", describe(kind: lc.kind, size: lc.size, mime: lc.mime, s: lc.summary))]
        if !lc.note.isEmpty { out.append(("Clipboard", lc.note)) }
        if lc.secs > 0 {
            out.append(("Took", String(format: "%.2f s by %@", lc.secs, lc.paths.map { $0 == "bluetooth" ? "Bluetooth" : "network" }.joined(separator: " + "))))
            out.append(("Speed", "\(human(lc.rate))/s"))
        }
        return out
    }

    private func shortAgo(_ t: TimeInterval) -> String {
        let d = max(0, now() - t)
        return d < 60 ? "just now" : d < 3600 ? "\(Int(d / 60)) min ago" : "\(Int(d / 3600)) h ago"
    }

    // December 2026: why the last copy didn't go across comes first, above the line about the links. Read here by
    // the person (the pointer on the paperclip, or the panel kept open), the "!" in the bar goes
    // (Engine.notDeliveredSeen); the words stay until the panel closes.
    private var missedHeld: String?
    private var missed: [String] = []
    private static let missedRow: CGFloat = 15
    func forgetMissed() { missedHeld = nil; missed = [] }

    private func readMissed() {
        guard let sh = shell else { missed = []; return }
        var text = sh.engine.notDelivered().map { clipNotDeliveredText($0) }
        if sh.looking {
            if text != nil { missedHeld = text; sh.engine.notDeliveredSeen() } else { text = missedHeld }
        }
        guard let t = text, !t.isEmpty else { missed = []; return }
        let at: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11)]
        var out: [String] = [], line = ""
        for word in t.split(separator: " ").map({ String($0) }) {
            let next = line.isEmpty ? word : line + " " + word
            if !line.isEmpty && (next as NSString).size(withAttributes: at).width > Self.width - 32 {
                out.append(line)
                line = word
            } else { line = next }
        }
        if !line.isEmpty { out.append(line) }
        missed = out
    }

    // December 2026: a copy made more than 2 minutes ago on another machine (Engine.olderOffer): a line under the one
    // about the links, with a Get button (reachable while the panel is kept open; the menu has the same). For a few
    // seconds after Get, what the engine answered stands there. The clipboard and the paperclip don't change.
    private var olderLine: String?
    private var olderCanGet = false
    private var olderSaid: (text: String, until: TimeInterval)?
    private var getRect = NSRect.zero
    private static let olderRow: CGFloat = 18
    private var olderH: CGFloat { olderLine == nil ? 0 : Self.olderRow }

    private func readOlder() {
        olderCanGet = false
        if let said = olderSaid, now() < said.until { olderLine = said.text; return }
        olderSaid = nil
        guard let o = shell?.engine.olderOffer() else { olderLine = nil; return }
        olderLine = clipOlderText(name: o.name, age: o.age)
        olderCanGet = true
    }

    /// What Get answered ("Getting it from Office PC…"), shown for a few seconds. Main thread.
    func say(_ text: String) { olderSaid = (text, now() + 4); needsDisplay = true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        guard olderCanGet, getRect.insetBy(dx: -4, dy: -4).contains(p), let e = shell?.engine else {
            super.mouseDown(with: event)
            return
        }
        olderCanGet = false
        spawn {                                 // the engine sends on a connection: not on the main thread
            let said = e.getOlder()
            DispatchQueue.main.async { self.say(said) }
        }
    }

    var wantedSize: NSSize {
        if transfer != nil { return NSSize(width: Self.compactWidth, height: 104) }
        readMissed()
        readOlder()
        let rows = CGFloat(stats().count)
        return NSSize(width: Self.width, height: 14 + 20 + 18 + 8 + Self.radarH + 10 + rows * 17 + 12 + (pinned ? 16 : 0)
                                                 + CGFloat(missed.count) * Self.missedRow + olderH)
    }

    private var radarRect: NSRect {
        NSRect(x: 16, y: 14 + 20 + 18 + 8 + CGFloat(missed.count) * Self.missedRow + olderH, width: bounds.width - 32, height: Self.radarH)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if radar.superview == nil { addSubview(radar) }
        radar.engine = shell?.engine
        if timer == nil {        // the stats and the panel's face change while it is open
            timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                if self?.window?.isVisible == true { self?.needsDisplay = true }
            }
        }
    }

    // MARK: drawing
    override func draw(_ dirty: NSRect) {
        let white = NSColor.white, dim = NSColor.white.withAlphaComponent(0.6)
        if let t = transfer { radar.isHidden = true; drawCompact(t); return }
        (title() as NSString).draw(at: NSPoint(x: 16, y: 12), withAttributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: white])
        var ty: CGFloat = 34
        for line in missed {
            (line as NSString).draw(at: NSPoint(x: 16, y: ty), withAttributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: white.withAlphaComponent(0.9)])
            ty += Self.missedRow
        }
        (subtitle() as NSString).draw(at: NSPoint(x: 16, y: ty), withAttributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: dim])
        getRect = .zero
        if let line = olderLine {                       // December 2026: an older copy, and its Get button
            let oy = ty + 16
            let la: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: white.withAlphaComponent(0.9)]
            (line as NSString).draw(at: NSPoint(x: 16, y: oy), withAttributes: la)
            if olderCanGet {
                let lw = (line as NSString).size(withAttributes: la).width
                let g = NSRect(x: 16 + lw + 8, y: oy - 1, width: 34, height: 16)
                white.withAlphaComponent(0.5).setStroke()
                let box = NSBezierPath(roundedRect: g.insetBy(dx: 0.5, dy: 0.5), xRadius: 4, yRadius: 4)
                box.lineWidth = 1
                box.stroke()
                let ga: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: white]
                let gs = ("Get" as NSString).size(withAttributes: ga)
                ("Get" as NSString).draw(at: NSPoint(x: g.midX - gs.width / 2, y: g.midY - gs.height / 2), withAttributes: ga)
                getRect = g
            }
        }
        let r = radarRect
        radar.engine = shell?.engine
        if radar.frame != r { radar.frame = r }
        if let p = shell?.clip.shownPreview {            // Dec 28, 2026: a copy that arrived in the last 2 minutes
            radar.isHidden = true
            shell?.clip.wantFirstPicture()
            PreviewDrawing.draw(p, in: r, engine: shell?.engine)
        } else { radar.isHidden = false }
        var y = r.maxY + 10
        drawStats(stats(), x: 16, y: &y, width: bounds.width - 32)
        if pinned {
            ("Click the paperclip again to close" as NSString).draw(at: NSPoint(x: 16, y: y + 2), withAttributes: [
                .font: NSFont.systemFont(ofSize: 10), .foregroundColor: white.withAlphaComponent(0.35)])
        }
    }

    private func drawStats(_ rows: [(String, String)], x: CGFloat, y: inout CGFloat, width: CGFloat) {
        let la: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.white.withAlphaComponent(0.45)]
        let va: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular), .foregroundColor: NSColor.white.withAlphaComponent(0.85)]
        for (l, v) in rows {
            (l as NSString).draw(at: NSPoint(x: x, y: y), withAttributes: la)
            let s = v as NSString
            let w = min(s.size(withAttributes: va).width, width - 90)
            s.draw(with: NSRect(x: x + width - w, y: y, width: w, height: 16), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: va)
            y += 17
        }
    }

    private func drawCompact(_ t: Transfer) {
        let white = NSColor.white
        let c = NSPoint(x: 12 + 40, y: bounds.midY), R: CGFloat = 34
        NSColor.white.withAlphaComponent(0.12).setFill()
        NSBezierPath(ovalIn: NSRect(x: c.x - R, y: c.y - R, width: 2 * R, height: 2 * R)).fill()
        let f = CGFloat(max(0, min(1, t.fraction)))
        if f > 0 {
            let p = NSBezierPath()
            p.move(to: c)
            // flipped view: start at the top and go clockwise on screen
            p.appendArc(withCenter: c, radius: R, startAngle: -90, endAngle: -90 + 360 * f, clockwise: false)
            p.close()
            (t.state == "failed" || t.state == "cancelled" ? NSColor.systemRed : NSColor(srgbRed: 0.24, green: 0.76, blue: 1, alpha: 0.9)).setFill()
            p.fill()
        }
        let pct = "\(Int((f * 100).rounded()))%" as NSString
        let pa: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold), .foregroundColor: white]
        let ps = pct.size(withAttributes: pa)
        pct.draw(at: NSPoint(x: c.x - ps.width / 2, y: c.y - ps.height / 2), withAttributes: pa)
        let x: CGFloat = 104, w = bounds.width - x - 12
        let ta: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: white]
        let sa: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: white.withAlphaComponent(0.6)]
        (title() as NSString).draw(with: NSRect(x: x, y: 10, width: w, height: 18), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: ta)
        (subtitle() as NSString).draw(with: NSRect(x: x, y: 28, width: w, height: 16), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: sa)
        var y: CGFloat = 46
        drawStats(stats(), x: x, y: &y, width: w)
    }
}

final class Shell: NSObject, EngineUI, NSMenuDelegate {
    static let showNote = Notification.Name("com.macsboost.clipbridge-beta.show")
    let engine: Engine
    let clip: ClipboardWatcher = { ClipboardWatcher.cleanReceived(olderThan: 0); return ClipboardWatcher() }()
    var lan: Lan!
    var ble: Ble!
    var portmap: PortMapper!
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    private let hover = HoverView()
    private let notice = NoticeView()
    private let noticePanel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    private let menu = NSMenu()
    private var dirty = true
    private var hovering = false
    private var autoShown = false
    private var logWindow: NSWindow?
    private var logText: NSTextView?
    private var notePanel: NSPanel?
    private var noteLabel: NSTextField?

    init(store: Store, dir: URL) {
        engine = Engine(store: store, clip: clip, ui: nil)
        super.init()
        engine.ui = self
        engine.logURL = dir.appendingPathComponent("log.jsonl")
        clip.engine = engine
        lan = Lan(engine: engine)
        ble = Ble(engine: engine)
        portmap = PortMapper(engine: engine, port: lan.tcpPort)
        engine.portmap = portmap
        // 0.4.21: after sleep every link is dead though nothing says so yet: drop them so they are made again at once
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { [weak self] _ in
            guard let self else { return }
            let e = self.engine
            spawn { Thread.sleep(forTimeInterval: 1); e.woke() }       // a moment for the network to come back
        }
        // unlocking means a copy may be coming: call any member that isn't linked, the network first
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"),
                                                            object: nil, queue: nil) { [weak self] _ in
            guard let e = self?.engine else { return }
            spawn { e.nudge("unlocked") }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { [weak self] _ in
            self?.portmap.remove()                      // take the router forward away on quit
        }
        clip.start()

        menu.delegate = self
        if let b = item.button {               // as in BoostBar: a right click opens the menu, a left click keeps the panel open
            b.addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
            b.target = self
            b.action = #selector(buttonDown(_:))
            b.sendAction(on: [.leftMouseDown, .rightMouseDown])
        }
        hover.shell = self
        notice.shell = self
        noticePanel.contentView = notice
        noticePanel.isOpaque = false
        noticePanel.backgroundColor = .clear
        noticePanel.hasShadow = true
        noticePanel.level = .statusBar
        clip.onPaste = { [weak self] info in self?.showNotice(info) }
        let fx = NSVisualEffectView()                    // 0.4.21: BoostBar's dark hover panel
        fx.material = .hudWindow
        fx.blendingMode = .behindWindow
        fx.state = .active
        fx.wantsLayer = true
        fx.layer?.cornerRadius = 12
        fx.layer?.masksToBounds = true
        hover.autoresizingMask = [.width, .height]
        fx.addSubview(hover)
        panel.contentView = fx
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in self?.tick() }
        DistributedNotificationCenter.default().addObserver(forName: Shell.showNote, object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            if intv(self.engine.store.get("display_level")) < 2 { self.engine.store.set("display_level", 2) }
            self.dirty = true
            self.showLog()
        }
        engine.log(["what": "started", "note": "ClipBridge \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"), macOS \(ProcessInfo.processInfo.operatingSystemVersionString)"])
        updates.start()
    }

    // MARK: engine callbacks (any thread)
    func stateChanged() { dirty = true }
    func transfer(_ t: Transfer) { dirty = true }
    func removedFromGroup() { DispatchQueue.main.async { self.info("This Mac was removed from the group.") } }

    func log(_ line: [String: Any]) {
        DispatchQueue.main.async { self.appendLog(line) }
    }

    func joinRequest(peer: [String: Any], sas: String, respond: @escaping (Bool) -> Void) {
        DispatchQueue.main.async {
            let a = NSAlert()
            a.messageText = "\(strv(peer["name"])) wants to join"
            a.informativeText = "Check that it shows the same number:\n\n\(sas.prefix(3)) \(sas.suffix(3))"
            a.addButton(withTitle: "Approve")
            a.addButton(withTitle: "Don't Allow")
            NSApp.activate(ignoringOtherApps: true)
            respond(a.runModal() == .alertFirstButtonReturn)
        }
    }

    // MARK: bar
    private func shownTransfer() -> Transfer? {
        if let t = engine.activeTransfer() { return now() - t.started > 0.3 ? t : nil }
        return engine.recentTransfers().filter { t in
            guard let f = t.finished else { return false }
            return now() - f < 1.0 && f - t.started > 0.3
        }.max { ($0.finished ?? 0) < ($1.finished ?? 0) }
    }

    /// What a transfer carries, for the hover panel: the paste notice's name for it when it has one.
    func transferTitle(_ t: Transfer) -> String {
        if let i = notice.info, i.transfer === t { return i.title }
        return describe(kind: t.kind, size: t.size, mime: t.mime, s: t.summary)
    }

    // MARK: 0.4.18: the paste notice
    func showNotice(_ info: PasteInfo) {
        let mode = engine.pasteNotice
        if mode == "off" || (mode == "slow" && info.transfer == nil) { return }
        notice.info = info
        notice.shownAt = Date()
        notice.endedAt = nil
        noticeTick()
    }

    func closeNotice(cancel: Bool) {
        if cancel, let t = notice.info?.transfer, t.state == "active" { engine.cancelTransfer(t.id); return }
        notice.info = nil
        noticePanel.orderOut(nil)
    }

    /// Shows, updates or hides the notice: a quick paste for 1.5 s; a transfer while it runs (with "only transfers over
    /// 1 second", once it has run that long), then 2 s after it is done, or 5 s after it stopped. Hovering keeps it.
    private func noticeTick() {
        guard let info = notice.info else { return }
        let t = info.transfer
        if let t = t, t.state != "active" {
            if notice.endedAt == nil {
                notice.endedAt = Date()
                if engine.pasteNotice == "slow" && !noticePanel.isVisible { closeNotice(cancel: false); return }
            }
        } else if t == nil && notice.endedAt == nil {
            notice.endedAt = notice.shownAt
        }
        let hold: TimeInterval = t == nil ? 1.5 : (t?.state == "done" ? 2 : 5)
        if let e = notice.endedAt, Date().timeIntervalSince(e) > hold, !notice.hovering { closeNotice(cancel: false); return }
        if engine.pasteNotice == "slow" && t?.state == "active" && Date().timeIntervalSince(notice.shownAt) < 1 { return }
        let size = notice.wantedSize
        var frame = NSRect(origin: .zero, size: size)
        if item.isVisible, let b = item.button, let w = b.window {
            let f = w.convertToScreen(b.convert(b.bounds, to: nil))
            var x = f.midX - size.width / 2
            if let s = w.screen { x = max(s.visibleFrame.minX + 4, min(x, s.visibleFrame.maxX - size.width - 4)) }
            let below = panel.isVisible ? panel.frame.minY : f.minY
            frame.origin = NSPoint(x: x, y: below - size.height - 6)
        } else if let s = NSScreen.main {                // the paperclip is hidden: the right end of the menu bar
            frame.origin = NSPoint(x: s.visibleFrame.maxX - size.width - 8, y: s.visibleFrame.maxY - size.height - 6)
        }
        noticePanel.setFrame(frame, display: true)
        notice.needsDisplay = true
        if !noticePanel.isVisible { noticePanel.orderFrontRegardless() }
    }

    private var glowing = false
    private var lastImage = ""
    /// The person is looking at the hover panel (not one a transfer opened by itself).
    var looking: Bool { hovering || hover.pinned }

    private func tick() {
        noticeTick()
        let g = clip.glows
        if g != glowing { glowing = g; dirty = true }
        let active = engine.activeTransfer()
        if active == nil && !dirty && !hovering && !hover.pinned { return }
        dirty = false
        let st = engine.status()
        let level = intv(engine.store.get("display_level"))
        // "Nothing in the bar" hides the paperclip. With no group yet it stays, so the menu is reachable; opening
        // the app again brings it back (see main.swift).
        item.isVisible = level >= 2 || engine.group == nil
        let show = level >= 2 ? shownTransfer() : nil
        var time: String?
        if level >= 3, let t = show, t.state == "active", let left = t.secondsLeft() { time = "\(Int(left))s" }
        let state = st == "off" ? "alone" : st
        // December 2026: the "!" when the last copy didn't go across; a transfer fills the clip (over about 28
        // pixels: the image is made again only when that has moved by one, and this runs 10 times a second)
        let missed = engine.notDelivered() != nil
        let fill = show.map { "\(Int($0.fraction * 28))|\($0.direction)|\($0.state)" } ?? ""
        let key = "\(state)|\(glowing)|\(missed)|\(time ?? "")|" + fill
        if key != lastImage {
            lastImage = key
            item.button?.image = Art.statusImage(state: state, bar: show.map { ($0.fraction, $0.direction, $0.state) }, time: time, glow: glowing, missed: missed)
        }
        item.button?.setAccessibilityLabel(missed ? "ClipBridge, the last copy didn't go across" : accessibility(show))
        // hover panel
        let wantPanel = hovering || hover.pinned || (level >= 4 && active != nil && now() - (active?.started ?? 0) > 0.3)
        if wantPanel { autoShown = !hovering; showPanel() } else if panel.isVisible { panel.orderOut(nil); hover.forgetMissed() }
        if let inv = engine.inviteOpen() {
            note("Invite code\n\(inv.code.prefix(4)) \(inv.code.suffix(4))\n\(Int(inv.until - now())) s left. Type it on the other machine.", key: "invite")
        } else if noteKey == "invite" {
            closeNote()
        }
    }

    private func accessibility(_ t: Transfer?) -> String {
        guard let t = t, t.state == "active" else { return "ClipBridge, \(engine.status())" }
        let who = t.peers.keys.map { engine.nameOf($0) }.joined(separator: ", ")
        return "ClipBridge, \(t.direction == "send" ? "sending to" : "receiving from") \(who), \(Int(t.fraction * 100)) percent"
            + (t.secondsLeft().map { ", \(Int($0)) seconds left" } ?? "")
    }

    private func showPanel() {
        guard let b = item.button, let w = b.window else { return }
        let size = hover.wantedSize
        let f = w.convertToScreen(b.convert(b.bounds, to: nil))
        var x = f.midX - size.width / 2
        if let s = w.screen { x = max(s.visibleFrame.minX + 4, min(x, s.visibleFrame.maxX - size.width - 4)) }
        panel.setFrame(NSRect(x: x, y: f.minY - size.height - 4, width: size.width, height: size.height), display: true)
        hover.needsDisplay = true
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    @objc func mouseEntered(with event: NSEvent) { hovering = true; dirty = true }
    @objc func mouseExited(with event: NSEvent) { hovering = false; dirty = true }

    // MARK: clicks and menu
    @objc private func buttonDown(_ sender: Any?) {
        let e = NSApp.currentEvent
        if e?.type == .rightMouseDown || e?.modifierFlags.contains(.control) == true { openMenu(); return }
        hover.pinned.toggle()
        dirty = true
    }

    private func openMenu() {
        hover.pinned = false
        item.button?.action = nil              // the menu takes this click, not buttonDown
        item.menu = menu
        item.button?.performClick(nil)
    }

    func menuDidClose(_ menu: NSMenu) {
        item.menu = nil
        item.button?.action = #selector(buttonDown(_:))
    }

    private func header(_ t: String) -> NSMenuItem {           // BoostBar's section header
        let i = NSMenuItem(title: t.uppercased(), action: nil, keyEquivalent: "")
        i.attributedTitle = NSAttributedString(string: t.uppercased(), attributes: [
            .font: NSFont.systemFont(ofSize: 10, weight: .semibold), .foregroundColor: NSColor.secondaryLabelColor])
        i.isEnabled = false
        return i
    }

    private func mi(_ title: String, _ sel: Selector?, on: Bool = false, indent: Int = 0, rep: Any? = nil, tag: Int = 0) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: sel, keyEquivalent: "")
        it.target = self
        it.state = on ? .on : .off
        it.indentationLevel = indent
        it.representedObject = rep
        it.tag = tag
        if sel == nil { it.isEnabled = false }
        return it
    }

    private func sub(_ title: String, _ items: [NSMenuItem], indent: Int = 0) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        it.indentationLevel = indent
        let m = NSMenu()
        items.forEach { m.addItem($0) }
        it.submenu = m
        return it
    }

    /// The ClipBridge block, laid out as a section of BoostBar's right-click menu: a header, one line per member,
    /// the everyday switches, and everything else under "ClipBridge Settings". At integration BoostBar adds these
    /// same items to its own menu; the standalone app adds About, updates and Quit below them.
    func clipBridgeMenuItems() -> [NSMenuItem] {
        let e = engine
        var out: [NSMenuItem] = [header("ClipBridge")]
        // December 2026: why the last copy didn't go across, first
        if let n = e.notDelivered() { out.append(mi(clipNotDeliveredText(n), nil, indent: 1)) }
        let info = e.linkInfo()
        switch e.status() {
        case "off": out.append(mi("Off: no group yet", nil, indent: 1))
        case "paused": out.append(mi("Paused", nil, indent: 1))
        default:
            if info.isEmpty { out.append(mi("On: no other machines yet", nil, indent: 1)) }
            for m in info.prefix(6) {
                let how = m.links.isEmpty ? "not connected" : m.links.map { $0.kind == "network" ? "network" : "Bluetooth" }.joined(separator: " + ")
                out.append(mi("\(m.name): \(how)", nil, indent: 1))
            }
        }
        if let lc = e.lastCopy {
            let who = lc.peers.map { e.nameOf($0) }.joined(separator: ", ")
            out.append(mi("Last: \(lc.direction == "received" ? "from" : "to") \(who.isEmpty ? "nobody" : who), \(ago(lc.at))", nil, indent: 1))
        }
        // 0.4.21: four things here; every setting is in the Settings window (a tab of its own in BoostBar)
        if e.networkOff { out.append(mi("Local Network Is Off: Open Settings…", #selector(openLocalNetwork))) }
        // December 2026: a copy made more than 2 minutes ago on another machine is fetched from here
        if let o = e.olderOffer() { out.append(mi(clipOlderMenuText(name: o.name, age: o.age), #selector(getOlder))) }
        out.append(mi("Pause ClipBridge", #selector(togglePause), on: e.store.bool("paused")))
        out.append(mi("Add a Machine…", #selector(pairByHolding)))
        out.append(mi("ClipBridge Settings…", #selector(openSettings)))
        return out
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === self.menu { let e = engine; spawn { e.nudge("the menu was opened") } }
        hovering = false
        panel.orderOut(nil)
        hover.forgetMissed()
        menu.removeAllItems()
        clipBridgeMenuItems().forEach { menu.addItem($0) }
        if menu === self.menu { engine.notDeliveredSeen() }     // read in the menu: the "!" goes
        menu.addItem(.separator())
        if let v = updates.newer { menu.addItem(mi("ClipBridge \(v) is available…", #selector(openUpdate))) }
        menu.addItem(mi("About ClipBridge", #selector(openAbout)))
        menu.addItem(mi("Check for Updates…", #selector(checkUpdates)))
        menu.addItem(mi("Quit ClipBridge", #selector(quit)))
    }

    @objc private func openLocalNetwork() { LocalNetwork.open() }
    /// December 2026: Get was chosen for an older copy. The engine sends on a connection, so not on the main thread;
    /// what it answers shows in the hover for a few seconds.
    @objc private func getOlder() {
        let e = engine
        spawn {
            let said = e.getOlder()
            DispatchQueue.main.async { self.hover.say(said); self.dirty = true }
        }
    }
    @objc private func setPasteNotice(_ s: NSMenuItem) { engine.store.set("paste_notice", (s.representedObject as? String) ?? "every") }
    @objc private func toggleFormatting() { engine.store.set("plain_only", !engine.plainOnly) }
    @objc private func toggleUnlimited() { engine.store.set("unlimited_files", !engine.unlimitedFiles) }
    @objc private func togglePause() { engine.store.set("paused", !engine.store.bool("paused")); dirty = true }
    @objc private func toggleWatch() { engine.watchOnly.toggle(); dirty = true }
    @objc private func toggleContent() { engine.showContent.toggle() }
    @objc private func toggleTrace() { engine.traceToggle(); dirty = true }
    @objc private func setRoute(_ s: NSMenuItem) { engine.store.set("route_mode", s.representedObject as? String ?? "auto"); dirty = true }

    private var speedWindow: SpeedWindow?

    @objc func speedTest() {
        if speedWindow == nil { speedWindow = SpeedWindow(engine: engine) }
        speedWindow?.show()
    }

    @objc private func setKeep(_ s: NSMenuItem) { engine.store.set("keep_time", s.tag) }
    @objc private func setLevel(_ s: NSMenuItem) { engine.store.set("display_level", s.tag); dirty = true }
    let updates = Updates()
    @objc func openAbout() { About.open() }
    @objc func checkUpdates() { updates.ask() }
    @objc private func openUpdate() { if let v = updates.newer { updates.openDownload(v) } }
    @objc private func quit() { NSApp.terminate(nil) }
    @objc private func cancelTransfer(_ s: NSMenuItem) { if let id = s.representedObject as? String { engine.cancelTransfer(id) } }

    private var holdWindow: HoldWindow?
    private var settingsWindow: SettingsWindow?

    /// 0.4.21: every setting, in cards (the same cards make ClipBridge's tab in BoostBar's Settings).
    @objc func openSettings() {
        if settingsWindow == nil { settingsWindow = SettingsWindow(shell: self) }
        settingsWindow?.show()
    }

    func removeMember(id: String) {
        if confirm("Remove \(engine.nameOf(id)) from the group?", "It will be refused by every other machine from now on.") {
            spawn { self.engine.removeMember(id) }
        }
    }

    func setLevel(_ n: Int) { engine.store.set("display_level", n); dirty = true }
    func refresh() { dirty = true }

    /// 0.4.21: the pairing screen. Like Add a Machine, it asks for Touch ID or the password first.
    @objc func pairByHolding() {
        let open = { DispatchQueue.main.async {
            if let w = self.holdWindow, w.isOpen { w.front(); return }
            let w = HoldWindow(engine: self.engine) { [weak self] in self?.dirty = true }
            w.onShowCode = { [weak self] in self?.addMachine() }
            w.onTypeCode = { [weak self] in self?.joinGroup() }
            self.holdWindow = w
        } }
        let ctx = LAContext()
        var err: NSError?
        if ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) {
            ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "pair a machine with ClipBridge") { ok, _ in if ok { open() } }
        } else {
            open()
        }
    }

    @objc func addMachine() {
        let ctx = LAContext()
        var err: NSError?
        let start = { DispatchQueue.main.async { _ = self.engine.startInvite(); self.dirty = true } }
        if ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) {
            ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "add a machine to your ClipBridge group") { ok, _ in
                if ok { start() }
            }
        } else {
            start()
        }
    }

    @objc private func removeMember(_ s: NSMenuItem) {
        guard let id = s.representedObject as? String else { return }
        if confirm("Remove \(engine.nameOf(id)) from the group?", "It will be refused by every other machine from now on.") {
            spawn { self.engine.removeMember(id) }
        }
    }

    @objc func leaveGroup() {
        if confirm("Leave the group?", "This Mac stops sharing its clipboard. The other machines keep theirs.") {
            spawn { self.engine.leaveGroup() }
        }
    }

    @objc func joinGroup() {
        let a = NSAlert()
        a.messageText = "Join a group"
        a.informativeText = "On a machine already in the group choose Add a Machine, then type its code here."
        let code = NSTextField(frame: NSRect(x: 0, y: 30, width: 260, height: 24))
        code.placeholderString = "Invite code"
        let ip = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        ip.placeholderString = "Optional: that machine's IP address"
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 54))
        box.addSubview(code); box.addSubview(ip)
        a.accessoryView = box
        a.addButton(withTitle: "Join")
        a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = code
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn, C.normalizeCode(code.stringValue).count == 8 else { return }
        let c = code.stringValue, addr = ip.stringValue.trimmingCharacters(in: .whitespaces)
        note("Looking for the other machine…", key: "join")
        spawn {
            let onSas: (String, [String: Any]) -> Void = { sas, peer in
                DispatchQueue.main.async {
                    self.note("Joining \(strv(peer["name"]))\n\(sas.prefix(3)) \(sas.suffix(3))\nCheck this number on that machine, then press Approve there.", key: "join")
                }
            }
            var res: String
            if !addr.isEmpty {
                if let p = self.lan.findInvite(C.inviteKey(c), timeout: 5, address: (addr, Lan.port)) {
                    res = self.engine.joinWithPipe(p, ikey: C.inviteKey(c), onSas: onSas) ? "ok" : "failed"
                } else { res = "not found" }
            } else {
                res = self.engine.join(code: c, onSas: onSas)
            }
            DispatchQueue.main.async {
                self.closeNote()
                self.info(["ok": "Joined.",
                           "failed": "Joining did not complete: it was declined, timed out, or the numbers did not match.",
                           "not found": "No machine with that code was found. If both machines are on the same network, this network may block machines from talking to each other. Try Bluetooth range or a phone hotspot."][res] ?? res)
            }
        }
    }

    @objc private func toggleReachable() { engine.setReachable(!engine.reachableEnabled); dirty = true }

    // MARK: small windows
    private var noteKey = ""

    private func note(_ text: String, key: String) {
        if notePanel == nil {
            let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 130), styleMask: [.titled, .closable, .utilityWindow, .nonactivatingPanel],
                            backing: .buffered, defer: false)
            p.title = "ClipBridge"
            p.level = .floating
            p.isReleasedWhenClosed = false
            let l = NSTextField(wrappingLabelWithString: "")
            l.frame = NSRect(x: 16, y: 12, width: 328, height: 106)
            l.alignment = .center
            l.font = .systemFont(ofSize: 15, weight: .medium)
            p.contentView?.addSubview(l)
            p.center()
            // Closed with its close button while it shows the invite code: the code is withdrawn (as on Windows).
            // Without this the next tick found the invitation still open and brought the panel straight back.
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: p, queue: .main) { [weak self] _ in
                guard let self else { return }
                if self.noteKey == "invite" { self.engine.cancelInvite() }
                self.noteKey = ""
            }
            notePanel = p
            noteLabel = l
        }
        noteKey = key
        noteLabel?.stringValue = text
        if notePanel?.isVisible == false { notePanel?.orderFrontRegardless() }
    }

    private func closeNote() { noteKey = ""; notePanel?.orderOut(nil) }

    private func info(_ text: String) {
        let a = NSAlert()
        a.messageText = "ClipBridge"
        a.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }

    private func confirm(_ title: String, _ text: String) -> Bool {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.addButton(withTitle: "OK")
        a.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        return a.runModal() == .alertFirstButtonReturn
    }

    static func format(_ line: [String: Any]) -> String {
        let keys = ["what", "src", "kind", "peer_name", "size", "sha", "ctr", "clip_counter", "counter_after_read", "read_ms", "types",
                    "secs", "rate", "to", "note", "content"]
        let t = strv(line["time"])
        return String(t.suffix(12)) + "  " + keys.compactMap { k in line[k].map { "\(k)=\($0)" } }.joined(separator: "  ")
    }

    private func appendLog(_ line: [String: Any]) {
        guard let tv = logText, let st = tv.textStorage else { return }
        st.append(NSAttributedString(string: Shell.format(line) + "\n", attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular), .foregroundColor: NSColor.labelColor]))
        tv.scrollToEndOfDocument(nil)
    }

    @objc func showLog() {
        if logWindow == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 480), styleMask: [.titled, .closable, .resizable, .miniaturizable],
                             backing: .buffered, defer: false)
            w.title = "ClipBridge Log"
            w.isReleasedWhenClosed = false
            let scroll = NSTextView.scrollableTextView()
            scroll.frame = w.contentView!.bounds
            scroll.autoresizingMask = [.width, .height]
            w.contentView?.addSubview(scroll)
            logText = scroll.documentView as? NSTextView
            logText?.isEditable = false
            w.center()
            logWindow = w
            engine.logSnapshot().suffix(500).forEach { appendLog($0) }
        }
        NSApp.activate(ignoringOtherApps: true)
        logWindow?.makeKeyAndOrderFront(nil)
    }

    @objc func exportLog() {
        let p = NSSavePanel()
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        p.nameFieldStringValue = "clipbridge-log-\(strv(engine.me["name"]).replacingOccurrences(of: " ", with: "_"))-\(f.string(from: Date())).jsonl"
        NSApp.activate(ignoringOtherApps: true)
        guard p.runModal() == .OK, let url = p.url else { return }
        let text = engine.logSnapshot().compactMap { (try? JSONSerialization.data(withJSONObject: $0)).map { String(decoding: $0, as: UTF8.self) } }
            .joined(separator: "\n") + "\n"
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }
}


func rateText(_ v: Double?) -> String {
    guard let v = v, v > 0 else { return "-" }
    return v >= 1_048_576 ? String(format: "%.2f MB/s", v / 1_048_576) : String(format: "%.1f KB/s", v / 1024)
}

/// Live speed test: choose a machine, test the network or Bluetooth link, watch it run.
final class SpeedWindow: NSObject {
    let engine: Engine
    private let win: NSWindow
    private let who = NSPopUpButton()
    private let net = NSButton(title: "Test Network (10 MB)", target: nil, action: nil)
    private let ble = NSButton(title: "Test Bluetooth (256 KB)", target: nil, action: nil)
    private let both = NSButton(title: "Test Both Roles", target: nil, action: nil)
    private let role = NSPopUpButton()
    private let roleKeys = ["auto", "me", "other"]
    private let halt = NSButton(title: "Stop", target: nil, action: nil)
    private let links = NSTextField(labelWithString: "")
    private let status = NSTextField(labelWithString: "")
    private let live = NSTextField(labelWithString: " ")
    private let bar = NSProgressIndicator()
    private let results = NSTextView()
    private var running = false
    private var stop = false
    private var ids: [String] = []

    init(engine: Engine) {
        self.engine = engine
        win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 380), styleMask: [.titled, .closable, .resizable],
                       backing: .buffered, defer: false)
        super.init()
        win.title = "ClipBridge Speed Test"
        win.isReleasedWhenClosed = false
        for (b, sel) in [(net, #selector(testNet)), (ble, #selector(testBle)), (both, #selector(testBoth)), (halt, #selector(doStop))] {
            b.target = self; b.action = sel; b.bezelStyle = .rounded
        }
        who.target = self; who.action = #selector(refresh)
        both.toolTip = "Bluetooth test with the current side connecting, then with the other side connecting"
        role.addItems(withTitles: ["Automatic", "This Mac connects", "The other machine connects"])
        role.selectItem(at: roleKeys.firstIndex(of: engine.bleRoleSetting) ?? 0)
        role.target = self; role.action = #selector(setRole)
        live.font = .monospacedDigitSystemFont(ofSize: 22, weight: .semibold)
        bar.isIndeterminate = false; bar.minValue = 0; bar.maxValue = 1; bar.style = .bar
        results.isEditable = false
        results.font = .systemFont(ofSize: 12)
        let scroll = NSScrollView()
        scroll.documentView = results
        scroll.hasVerticalScroller = true
        results.autoresizingMask = [.width]
        let buttons = NSStackView(views: [net, ble, both, halt])
        let top = NSStackView(views: [NSTextField(labelWithString: "Machine"), who])
        let roleRow = NSStackView(views: [NSTextField(labelWithString: "Bluetooth role (testing)"), role])
        let stack = NSStackView(views: [top, buttons, roleRow, links, status, bar, live, scroll])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        stack.translatesAutoresizingMaskIntoConstraints = false
        win.contentView = NSView()
        win.contentView!.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: win.contentView!.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: win.contentView!.trailingAnchor),
            stack.topAnchor.constraint(equalTo: win.contentView!.topAnchor),
            stack.bottomAnchor.constraint(equalTo: win.contentView!.bottomAnchor),
            bar.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -28),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -28),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 120),
            who.widthAnchor.constraint(greaterThanOrEqualToConstant: 300),
        ])
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self = self, self.win.isVisible, !self.running else { return }
            self.refresh()
        }
    }

    func show() {
        who.removeAllItems()
        ids = engine.members().map { strv($0["id"]) }
        for m in engine.members() { who.addItem(withTitle: strv(m["name"])) }
        refresh()
        win.center()
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    private var mid: String? { who.indexOfSelectedItem >= 0 && who.indexOfSelectedItem < ids.count ? ids[who.indexOfSelectedItem] : nil }

    @objc private func refresh() {
        guard let m = mid else {
            links.stringValue = "No other machine in the group yet."
            net.isEnabled = false; ble.isEnabled = false; both.isEnabled = false; halt.isEnabled = false
            return
        }
        let n = engine.hasSession(m, kind: "network"), b = engine.hasSession(m, kind: "bluetooth")
        links.stringValue = "Network: \(n ? "connected" : "not connected")     Bluetooth: \(b ? "connected" : "not connected")     Copies go by: \((engine.route(m) ?? "nothing").capitalized)"
        net.isEnabled = n && !running
        ble.isEnabled = b && !running
        both.isEnabled = b && !running
        halt.isEnabled = running
    }

    @objc private func setRole() {
        let v = roleKeys[max(0, role.indexOfSelectedItem)]
        spawn { self.engine.setBleRoleSetting(v) }
    }

    @objc private func testBoth() {
        guard let m = mid, !running else { return }
        running = true; stop = false
        refresh()
        let name = engine.nameOf(m)
        spawn {
            let out = self.engine.speedTestBothRoles(m, progress: { phase, done, total, rate, _, note in
                DispatchQueue.main.async {
                    self.status.stringValue = "Bluetooth: \(phase) \(done / 1024) of \(total / 1024) KB" + (note.isEmpty ? "" : "  (\(note))")
                    self.bar.doubleValue = total > 0 ? Double(done) / Double(total) : 0
                    self.live.stringValue = rateText(rate)
                }
            }, cancelled: { self.stop })
            let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
            var lines = ["\(f.string(from: Date()))  Bluetooth, both roles:"]
            for o in out {
                if let r = o.result, let p = r.pingMs {
                    lines.append("    \(o.who): ping \(Int(p)) ms, to \(name) \(rateText(r.up)), from \(name) \(rateText(r.down))")
                } else {
                    lines.append("    \(o.who): " + (self.engine.lastSpeedNote ?? "not tested"))
                }
            }
            DispatchQueue.main.async {
                self.results.textStorage?.append(NSAttributedString(string: lines.joined(separator: "\n") + "\n",
                    attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.labelColor]))
                self.status.stringValue = self.stop ? "Stopped." : "Done."
                self.running = false
                self.refresh()
            }
        }
    }

    @objc private func testNet() { start("network") }
    @objc private func testBle() { start("bluetooth") }
    @objc private func doStop() { stop = true }

    private func start(_ kind: String) {
        guard let m = mid, !running else { return }
        running = true; stop = false
        refresh()
        let name = engine.nameOf(m), title = kind == "network" ? "Network" : "Bluetooth"
        let words = ["ping": "Round trip", "up": "Sending", "down": "Receiving"]
        spawn {
            let r = self.engine.speedTest(m, kind: kind, progress: { phase, done, total, rate, el, note in
                DispatchQueue.main.async {
                    if phase == "ping" {
                        self.status.stringValue = "\(title) to \(name): \(note)"
                        self.bar.doubleValue = 0
                        return
                    }
                    self.status.stringValue = String(format: "%@ to %@: %@ %.2f of %.2f MB, %.1f s", title, name, words[phase] ?? phase,
                                                     Double(done) / 1_048_576, Double(total) / 1_048_576, el) + (note.isEmpty ? "" : "  (\(note))")
                    self.bar.doubleValue = total > 0 ? Double(done) / Double(total) : 0
                    self.live.stringValue = "\(words[phase] ?? phase) \(rateText(rate))"
                }
            }, cancelled: { self.stop })
            let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
            var line = "\(f.string(from: Date()))  \(title) to \(name): "
            if let r = r {
                let sz = { (n: Int) in n >= 1_048_576 ? "\(n / 1_048_576) MB" : "\(n / 1024) KB" }
                line += r.pingMs.map { String(format: "ping %.0f ms, ", $0) } ?? "ping failed, "
                line += "sending \(rateText(r.up)) (\(sz(r.upSize))), receiving \(rateText(r.down)) (\(sz(r.downSize)))"
                if r.fallback { line += ". Slow link: tested with the smaller size." }
                if kind == "bluetooth", let up = r.up, up > 0 { line += String(format: " A 4 MB copy would take about %.0f s.", 4 * 1_048_576 / up) }
            } else {
                line += self.engine.lastSpeedNote ?? "not connected by \(kind)."
            }
            DispatchQueue.main.async {
                self.results.textStorage?.append(NSAttributedString(string: line + "\n", attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.labelColor]))
                self.status.stringValue = self.stop ? "Stopped." : "Done."
                self.running = false
                self.refresh()
            }
        }
    }
}


/// 0.4.21: the pairing screen for pairing by holding keys. It reads keys only while it is in front, so it needs no
/// keyboard permission.
final class HoldWindow: NSObject, NSWindowDelegate {
    private let engine: Engine
    private let changed: () -> Void
    private let win: NSWindow
    private let ready = NSTextField(wrappingLabelWithString: "")
    private let code = NSTextField(labelWithString: "")
    private let result = NSTextField(wrappingLabelWithString: "")
    /// One-key pairing: the 6-digit number and this person's yes or no, shown only while it is asked.
    private let number = NSTextField(labelWithString: "")
    private var asking = NSStackView()
    private let yes = NSButton()
    /// December 2026: with one machine ready, Pair goes straight to the number (PROTOCOL.md section 6b).
    private let pair = NSButton()
    private var respond: ((Bool) -> Void)?
    @objc private func pairOne() {
        pair.isHidden = true
        result.stringValue = "Pairing…"
        engine.holdPairOne(ask: asker(), done: finisher())
    }
    @objc private func numberYes() { answer(true) }
    @objc private func numberNo() { answer(false) }
    private let tracker = Hold.Tracker()
    /// The numeric keypad's digits (kVK_ANSI_Keypad0 to 9): they don't count, so the window says so.
    private static let keypad: Set<UInt16> = [0x52, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5B, 0x5C]
    private let radar = RadarView()
    private var monitor: Any?
    private var timer: Timer?
    private(set) var isOpen = true

    var onShowCode: (() -> Void)?, onTypeCode: (() -> Void)?
    @objc private func showCode() { onShowCode?() }
    @objc private func typeCode() { onTypeCode?() }

    init(engine: Engine, changed: @escaping () -> Void) {
        self.engine = engine
        self.changed = changed
        win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 540), styleMask: [.titled, .closable],
                       backing: .buffered, defer: false)
        super.init()
        win.title = "Add a Machine"
        win.isReleasedWhenClosed = false
        win.delegate = self
        let head = NSTextField(wrappingLabelWithString: "Open Add a Machine on both machines and put them side by side.")
        head.font = .boldSystemFont(ofSize: 16)
        // December 2026: one line and the radar; the number keys are drawn on the phone only.
        let steps = NSTextField(wrappingLabelWithString: "With one other machine ready, press Pair on either one. With several, press the same number key on both at the same moment, hold a second or two, and let go of both together. Then check that both show the same number.")
        steps.font = .systemFont(ofSize: 14)
        ready.font = .systemFont(ofSize: 14, weight: .medium)
        code.font = .systemFont(ofSize: 20, weight: .semibold)
        code.isHidden = true
        result.font = .boldSystemFont(ofSize: 14)
        number.font = .monospacedDigitSystemFont(ofSize: 32, weight: .bold)
        number.isHidden = true
        yes.title = "They Match"; yes.bezelStyle = .rounded; yes.target = self; yes.action = #selector(numberYes)
        let no = NSButton(title: "They Don't", target: self, action: #selector(numberNo))
        pair.title = "Pair"; pair.bezelStyle = .rounded; pair.target = self; pair.action = #selector(pairOne)
        pair.isHidden = true
        for b in [yes, no, pair] { b.refusesFirstResponder = true } // a key still held must not press one
        asking = NSStackView(views: [yes, no])
        asking.isHidden = true
        let other = NSTextField(labelWithString: "Not side by side? Use a code instead:")
        other.font = .systemFont(ofSize: 14)
        let show = NSButton(title: "Show a Code", target: self, action: #selector(showCode))
        let type = NSButton(title: "Type a Code…", target: self, action: #selector(typeCode))
        let codes = NSStackView(views: [show, type])
        radar.engine = engine
        radar.pairing = true                        // 0.4.21: what's in range: pairing screens and codes bright, members dim
        radar.translatesAutoresizingMaskIntoConstraints = false
        let radarBox = NSView()
        radarBox.wantsLayer = true
        radarBox.layer?.backgroundColor = NSColor(srgbRed: 32 / 255, green: 32 / 255, blue: 36 / 255, alpha: 1).cgColor
        radarBox.layer?.cornerRadius = 8
        radarBox.translatesAutoresizingMaskIntoConstraints = false
        radarBox.addSubview(radar)
        NSLayoutConstraint.activate([radarBox.widthAnchor.constraint(equalToConstant: 460), radarBox.heightAnchor.constraint(equalToConstant: 250),
                                     radar.leadingAnchor.constraint(equalTo: radarBox.leadingAnchor, constant: 8),
                                     radar.trailingAnchor.constraint(equalTo: radarBox.trailingAnchor, constant: -8),
                                     radar.topAnchor.constraint(equalTo: radarBox.topAnchor, constant: 8),
                                     radar.bottomAnchor.constraint(equalTo: radarBox.bottomAnchor, constant: -8)])
        let stack = NSStackView(views: [head, steps, radarBox, ready, pair, code, result, number, asking, other, codes])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let v = NSView()
        v.addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: v.leadingAnchor), stack.trailingAnchor.constraint(equalTo: v.trailingAnchor),
                                     stack.topAnchor.constraint(equalTo: v.topAnchor), stack.bottomAnchor.constraint(equalTo: v.bottomAnchor),
                                     ready.widthAnchor.constraint(equalToConstant: 460), head.widthAnchor.constraint(equalToConstant: 460), steps.widthAnchor.constraint(equalToConstant: 460),
                                     result.widthAnchor.constraint(equalToConstant: 460)])
        win.contentView = v
        engine.openHold()
        engine.holdListen(ask: asker(), done: finisher())   // December 2026: Pair pressed on the other machine
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] ev in
            guard let self, ev.window === self.win else { return ev }
            let code = Hold.scan(mac: ev.keyCode)
            if ev.type == .keyDown {
                if Self.keypad.contains(ev.keyCode) { self.result.stringValue = "Use the number keys on the top row, not the keypad." }
                self.tracker.keyDown(code, ev.timestamp)
            } else if let got = self.tracker.keyUp(code, ev.timestamp) { self.release(got.0, got.1) }
            return nil                                       // swallowed: no beep
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick() }
        tick()
        win.center()
        front()
    }

    func front() {
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    private func tick() {
        if engine.holdIdle { win.close(); return }          // left open with nothing pressed
        let n = engine.holdReady().count
        let one = engine.holdOne() != nil
        var t = n == 0 ? "Waiting for the other machine to open its pairing screen…"
            : one ? "1 other machine is ready. Press Pair, here or there."
            : n == 1 ? "1 other machine is ready." : "\(n) other machines are ready. Only the one you press together with counts."
        pair.isHidden = !one || respond != nil
        if let inv = engine.inviteOpen() {
            t = "Type this code on the other machine."
            code.stringValue = "Your code: \(inv.code.prefix(4)) \(inv.code.suffix(4))   (\(Int(inv.until - now())) s left)"
            code.isHidden = false
        } else { code.isHidden = true }
        ready.stringValue = t
    }

    private func release(_ keys: [Int], _ ms: Int) {
        result.stringValue = "Pairing…"
        engine.holdRelease(keys: keys, ms: ms, ask: asker(), done: finisher())
    }

    /// Shows the number, for a key release and for Pair alike (the engine calls from another thread).
    private func asker() -> Engine.AskNumber {
        return { [weak self] peer, sas, respond in
            DispatchQueue.main.async {
                guard let self, self.isOpen else { return respond(false) }
                self.pair.isHidden = true
                self.showNumber(sas, from: strv(peer["name"]), respond)
            }
        }
    }

    /// How a try ended, for a key release and for Pair alike.
    private func finisher() -> (String, String) -> Void {
        return { [weak self] r, note in
            DispatchQueue.main.async {
                guard let self else { return }
                self.respond = nil
                self.number.isHidden = true
                self.asking.isHidden = true
                self.result.stringValue = r == "paired" ? "Paired with \(note)." : note
                self.changed()
                if r == "paired" || r == "closed" {
                    DispatchQueue.main.asyncAfter(deadline: .now() + (r == "paired" ? 1.5 : 2.5)) { self.win.close() }
                }
            }
        }
    }

    /// Both people compare the number, and neither machine pairs before its own person says yes.
    private func showNumber(_ sas: String, from name: String, _ respond: @escaping (Bool) -> Void) {
        self.respond = respond
        let note = engineNote
        result.stringValue = "\(name.isEmpty ? "The other machine" : name) must show this same number now. If it doesn't, press They Don't." + (note.isEmpty ? "" : " " + note)
        yes.isEnabled = false                       // not pressed by habit
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.yes.isEnabled = true }
        number.stringValue = "\(sas.prefix(3)) \(sas.suffix(3))"
        number.isHidden = false
        asking.isHidden = false
    }

    private var engineNote: String { engine.holdNote() }

    private func answer(_ yes: Bool) {
        guard let r = respond else { return }
        respond = nil
        asking.isHidden = true
        result.stringValue = yes ? "Waiting for the other machine to confirm…" : "Not paired."
        r(yes)
    }

    func windowWillClose(_ notification: Notification) {
        isOpen = false
        answer(false)
        timer?.invalidate()
        if let m = monitor { NSEvent.removeMonitor(m) }
        monitor = nil
        engine.closeHold()
        changed()
    }
}


/// 0.4.21: ClipBridge's settings, in titled cards: everyday ones first, troubleshooting last. The same cards become
/// ClipBridge's own tab in BoostBar's Settings window.
final class SettingsWindow: NSObject, NSWindowDelegate {
    private weak var shell: Shell?
    private let win: NSWindow
    private let status = NSTextField(wrappingLabelWithString: "")
    private let machines = NSStackView()
    private var timer: Timer?
    private var memberKey = ""

    init(shell: Shell) {
        self.shell = shell
        win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 640), styleMask: [.titled, .closable, .resizable],
                       backing: .buffered, defer: false)
        super.init()
        win.title = "ClipBridge Settings"
        win.isReleasedWhenClosed = false
        win.delegate = self
        build()
        win.center()
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
        tick()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
    }

    func windowWillClose(_ notification: Notification) { timer?.invalidate(); timer = nil }

    private var e: Engine { shell!.engine }

    // MARK: building blocks
    private func card(_ title: String, _ views: [NSView]) -> NSView {
        let head = NSTextField(labelWithString: title)
        head.font = .systemFont(ofSize: 13, weight: .semibold)
        let inner = NSStackView(views: views)
        inner.orientation = .vertical
        inner.alignment = .leading
        inner.spacing = 8
        inner.translatesAutoresizingMaskIntoConstraints = false
        let box = CardView()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(inner)
        NSLayoutConstraint.activate([
            box.widthAnchor.constraint(equalToConstant: 470),
            inner.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 12),
            inner.trailingAnchor.constraint(lessThanOrEqualTo: box.trailingAnchor, constant: -12),
            inner.topAnchor.constraint(equalTo: box.topAnchor, constant: 10),
            inner.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -10)])
        let v = NSStackView(views: [head, box])
        v.orientation = .vertical
        v.alignment = .leading
        v.spacing = 6
        return v
    }

    private final class Action: NSObject {
        let f: (NSControl) -> Void
        init(_ f: @escaping (NSControl) -> Void) { self.f = f }
        @objc func run(_ s: NSControl) { f(s) }
    }
    private var actions: [Action] = []

    private func wire(_ c: NSControl, _ f: @escaping (NSControl) -> Void) {
        let a = Action(f); actions.append(a); c.target = a; c.action = #selector(Action.run(_:))
    }

    private func check(_ title: String, _ on: Bool, _ set: @escaping (Bool) -> Void) -> NSButton {
        let b = NSButton(checkboxWithTitle: title, target: nil, action: nil)
        b.state = on ? .on : .off
        wire(b) { set(($0 as! NSButton).state == .on) }
        return b
    }

    private func popup(_ label: String, _ items: [(String, Any)], selected: (Any) -> Bool, _ set: @escaping (Any) -> Void) -> NSView {
        let l = NSTextField(labelWithString: label)
        let p = NSPopUpButton()
        for (t, _) in items { p.addItem(withTitle: t) }
        if let i = items.firstIndex(where: { selected($0.1) }) { p.selectItem(at: i) }
        wire(p) { c in let i = (c as! NSPopUpButton).indexOfSelectedItem; if items.indices.contains(i) { set(items[i].1) } }
        let row = NSStackView(views: [l, p])
        row.spacing = 8
        return row
    }

    private func nameField(_ label: String, placeholder: String, _ store: Store) -> NSView {
        let t = NSTextField(string: strv(store.get("univ_name")))
        t.placeholderString = placeholder
        t.widthAnchor.constraint(equalToConstant: 170).isActive = true
        t.cell?.sendsActionOnEndEditing = true
        wire(t) { store.set("univ_name", ($0 as! NSTextField).stringValue.trimmingCharacters(in: .whitespaces)) }
        let row = NSStackView(views: [NSTextField(labelWithString: label), t])
        row.spacing = 8
        return row
    }

    private func button(_ title: String, _ f: @escaping () -> Void) -> NSButton {
        let b = NSButton(title: title, target: nil, action: nil)
        b.bezelStyle = .rounded
        wire(b) { _ in f() }
        return b
    }

    private func row(_ views: [NSView]) -> NSStackView { let r = NSStackView(views: views); r.spacing = 8; return r }

    private func note(_ s: String) -> NSTextField {
        let t = NSTextField(wrappingLabelWithString: s)
        t.textColor = .secondaryLabelColor
        t.font = .systemFont(ofSize: 11)
        t.preferredMaxLayoutWidth = 440
        return t
    }

    // MARK: the cards
    private func build() {
        actions = []
        guard let sh = shell else { return }
        let e = sh.engine
        status.preferredMaxLayoutWidth = 440
        status.font = .systemFont(ofSize: 12)
        machines.orientation = .vertical
        machines.alignment = .leading
        machines.spacing = 6
        let cards: [NSView] = [
            card("ClipBridge \(About.version)", [
                note("Free. If you like it, buy Mac an energy drink to keep the boost coming."),
                row([button("About ClipBridge") { About.open() }, button("Check for Updates…") { [weak self] in self?.shell?.checkUpdates() }])]),
            card("Status", [status,
                            check("Pause ClipBridge", e.store.bool("paused")) { [weak self] on in self?.e.store.set("paused", on); self?.shell?.refresh() },
                            row([button("Add a Machine…") { [weak self] in self?.shell?.pairByHolding() },
                                 button("Speed Test…") { [weak self] in self?.shell?.speedTest() }])]),
            card("Machines", [machines]),
            card("Copying", [
                check("Send formatting with text", !e.plainOnly) { [weak self] on in self?.e.store.set("plain_only", !on) },
                check("Pass copies on to Apple's clipboard, for an iPhone", (e.store.get("apple_pass") as? Bool) != false) { [weak self] on in self?.e.store.set("apple_pass", on) },
                popup("Keep copies for", [("2 minutes (like Apple's own sync)", 120), ("5 minutes", 300), ("15 minutes", 900)],
                      selected: { ($0 as! Int) == Int(e.keepSeconds) }) { [weak self] v in self?.e.store.set("keep_time", v as! Int) },
                popup("Notice", [("Every copy and paste", "every"), ("Only transfers over 1 second", "slow"), ("Off", "off")],
                      selected: { ($0 as! String) == e.pasteNotice }) { [weak self] v in self?.e.store.set("paste_notice", v as! String) },
                note("A copy from another machine turns the paperclip green while it's ready to paste, and for 2 minutes the paperclip's panel shows it."),
                nameField("Name for Universal Clipboard copies", placeholder: "Mac's iPhone", e.store),
                note("Apple's clipboard doesn't say which device a copy came from. With one other Apple device, type its name here.")]),
            card("Big files", [
                check("No size limit for files sent when pasted", e.unlimitedFiles) { [weak self] on in self?.e.store.set("unlimited_files", on) },
                note("Small copies travel as soon as you copy: text, a picture up to 32 MB, files up to 8 MB. Bigger pictures and files wait on this machine until you paste them elsewhere.")]),
            card("Connection", [
                popup("Send by", [("Fastest connection", "auto"), ("Network only", "network"), ("Bluetooth only", "bluetooth")],
                      selected: { ($0 as! String) == e.routeMode }) { [weak self] v in self?.e.store.set("route_mode", v as! String); self?.shell?.refresh() },
                check("Reachable from other networks", e.reachableEnabled) { [weak self] on in self?.e.setReachable(on); self?.shell?.refresh() }]),
            card("Menu bar", [
                popup("Show in the menu bar", [("Nothing", 1), ("Paperclip and progress", 2), ("Paperclip, progress and time left", 3), ("Also open the panel during transfers", 4)],
                      selected: { ($0 as! Int) == max(1, intv(e.store.get("display_level"))) }) { [weak self] v in self?.shell?.setLevel(v as! Int) }]),
            card("Troubleshooting", [
                row([button("Show Log…") { [weak self] in self?.shell?.showLog() }, button("Export Log…") { [weak self] in self?.shell?.exportLog() }]),
                check("Show content in the log", e.showContent) { [weak self] on in self?.e.showContent = on },
                check("Watch only (log copies, send nothing)", e.watchOnly) { [weak self] on in self?.e.watchOnly = on; self?.shell?.refresh() },
                check("Bluetooth trace for 5 minutes", e.tracing) { [weak self] _ in self?.e.traceToggle(); self?.shell?.refresh() }]),
        ]
        let stack = NSStackView(views: cards)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 18
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 20, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(stack)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.documentView = doc
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor), stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
            stack.topAnchor.constraint(equalTo: doc.topAnchor), stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor)])
        win.contentView = scroll
        memberKey = ""
        tick()
    }

    private final class FlippedView: NSView { override var isFlipped: Bool { true } }

    /// A card: a rounded panel like BoostBar's settings cards.
    private final class CardView: NSView {
        override var wantsUpdateLayer: Bool { true }
        override func updateLayer() {
            layer?.cornerRadius = 8
            layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
            layer?.borderColor = NSColor.separatorColor.cgColor
            layer?.borderWidth = 0.5
        }
        override init(frame: NSRect) { super.init(frame: frame); wantsLayer = true }
        required init?(coder: NSCoder) { fatalError() }
    }

    /// The live parts: the status text and the machines list.
    private func tick() {
        guard let sh = shell else { return }
        let e = sh.engine
        var lines: [String] = []
        let info = e.linkInfo()
        switch e.status() {
        case "off": lines.append("Off: no machines yet. Choose Add a Machine to pair one.")
        case "paused": lines.append("Paused: copies stay on this Mac.")
        default: lines.append("On: \(info.filter { !$0.links.isEmpty }.count) of \(info.count) \(info.count == 1 ? "machine" : "machines") linked.")
        }
        if let lc = e.lastCopy {
            let who = lc.peers.map { e.nameOf($0) }.joined(separator: ", ")
            lines.append("Last transfer: \(lc.direction == "received" ? "from" : "to") \(who.isEmpty ? "nobody" : who), \(ago(lc.at)).")
        }
        if e.networkOff { lines.append(LocalNetwork.off) }
        lines.append("Reachable from other networks: \(e.reachText). Bluetooth: \(sh.ble.note).")
        status.stringValue = lines.joined(separator: "\n")
        let key = info.map { "\($0.id)|\($0.name)|\($0.links.map { $0.kind }.sorted())" }.joined(separator: ",") + "|\(e.group != nil)"
        if key == memberKey { return }
        memberKey = key
        machines.arrangedSubviews.forEach { $0.removeFromSuperview() }
        if info.isEmpty {
            machines.addArrangedSubview(note(e.group == nil ? "No machines yet. Choose Add a Machine above." : "No other machines in the group yet."))
        }
        for m in info {
            let how = m.links.isEmpty ? "not linked" : "linked by " + Set(m.links.map { $0.kind == "network" ? "network" : "Bluetooth" }).sorted().joined(separator: " and ")
            let l = NSTextField(labelWithString: "\(m.name): \(how)")
            l.lineBreakMode = .byTruncatingTail
            l.widthAnchor.constraint(equalToConstant: 330).isActive = true
            let id = m.id
            machines.addArrangedSubview(row([l, button("Remove…") { [weak self] in self?.shell?.removeMember(id: id) }]))
        }
        if e.group != nil { machines.addArrangedSubview(button("Leave Group…") { [weak self] in self?.shell?.leaveGroup() }) }
    }
}
