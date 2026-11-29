import AppKit

/// One of the two menu bar items a split bar is shown as. It paints its spans of the `StatusGraphView` (which holds
/// all the state and does all the drawing) side by side, and passes the pointer on to it.
///
/// Why split at all: when the menu bar runs out of room beside a notch, macOS hides whole items, leftmost first.
/// As one wide item the bar vanishes entirely; in two, the right-hand half stays.
final class BarSliceView: NSView {
    static let pad: CGFloat = 3
    static let gap: CGFloat = 3
    weak var master: StatusGraphView?
    /// The spans of the master strip shown here, in the order they are laid out.
    var spans: [StatusGraphView.Span] = [] { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    static func length(for spans: [StatusGraphView.Span]) -> CGFloat {
        ceil(spans.reduce(0) { $0 + $1.maxX - $1.minX }) + gap * CGFloat(max(0, spans.count - 1)) + pad * 2
    }

    // The status button takes the clicks; this view only draws and follows the pointer.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Each span with where its left edge sits in this view.
    private var placed: [(span: StatusGraphView.Span, x: CGFloat)] {
        var x = Self.pad
        return spans.map { s in defer { x += s.maxX - s.minX + Self.gap }; return (s, x) }
    }

    func shows(_ r: NSRect) -> Bool { spans.contains { r.maxX >= $0.minX && r.minX <= $0.maxX } }

    override func draw(_ dirtyRect: NSRect) {
        guard let m = master, let ctx = NSGraphicsContext.current?.cgContext else { return }
        // the master isn't in a window, so it takes the menu bar's light or dark look from here
        if m.appearance?.name != effectiveAppearance.name { m.appearance = effectiveAppearance }
        for p in placed {
            ctx.saveGState()
            ctx.clip(to: NSRect(x: p.x - 1, y: 0, width: p.span.maxX - p.span.minX + 2, height: bounds.height))
            ctx.translateBy(x: p.x - p.span.minX, y: 0)
            m.drawRange = p.span.minX...max(p.span.minX, p.span.maxX)
            m.draw(NSRect(x: p.span.minX, y: 0, width: p.span.maxX - p.span.minX, height: bounds.height))
            m.drawRange = nil
            ctx.restoreGState()
        }
    }

    /// A rect on the master strip, in screen coordinates (nil when it isn't in this item or the item isn't on screen).
    func screenRect(forMaster r: NSRect) -> NSRect? {
        guard let w = window, let p = placed.first(where: { r.midX >= $0.span.minX - 1 && r.midX <= $0.span.maxX + 1 }) else { return nil }
        return w.convertToScreen(convert(r.offsetBy(dx: p.x - p.span.minX, dy: 0), to: nil))
    }

    /// A point in this view, on the master strip (nil in the padding between spans).
    func masterPoint(_ q: NSPoint) -> NSPoint? {
        guard let p = placed.first(where: { q.x >= $0.x - 2 && q.x <= $0.x + $0.span.maxX - $0.span.minX + 2 }) else { return nil }
        return NSPoint(x: q.x - p.x + p.span.minX, y: q.y)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }

    private func report(_ e: NSEvent) {
        if let p = masterPoint(convert(e.locationInWindow, from: nil)) { master?.hover(at: p) } else { master?.hover(at: NSPoint(x: -100, y: 0)) }
    }
    override func mouseEntered(with event: NSEvent) { report(event) }
    override func mouseMoved(with event: NSEvent) { report(event) }
    override func mouseExited(with event: NSEvent) { master?.hoverEnded() }
}

/// Where the bar sits against the notch: what "does it fit?" is decided from.
struct BarFit {
    /// The left edge of the leftmost BoostBar item, and where the notch ends (screen x).
    var leftX: CGFloat
    var limitX: CGFloat
    /// At least one of BoostBar's items isn't where it can be seen (pushed under the notch or off the screen).
    var hidden: Bool
    /// Clear space to the left of the bar: up to the notch, or to another app's menu bar item if one is in between.
    var spare: CGFloat

    /// Measures the given status-item windows. Nil when there is nothing to fit against (no notch on that display).
    /// Where the notch ends on the display these windows are on (screen x); nil if that display has no notch.
    static func notchEdge(for windows: [NSWindow]) -> (screen: NSScreen, x: CGFloat)? {
        let notched = NSScreen.screens.filter { $0.auxiliaryTopRightArea != nil }
        guard !notched.isEmpty else { return nil }
        // an item macOS has put away may report no screen at all, so fall back to the notched display
        let screen = windows.compactMap(\.screen).first ?? notched[0]
        guard let area = screen.auxiliaryTopRightArea else { return nil }
        // the area is given in the screen's own space on some systems and in global space on others: accept either
        return (screen, area.minX >= screen.frame.minX + 1 ? area.minX : area.minX + screen.frame.minX)
    }

    /// `missing` counts items that should be showing but have no window at all (macOS has taken them away).
    static func measure(_ windows: [NSWindow], missing: Int = 0) -> BarFit? {
        guard !windows.isEmpty || missing > 0 else { return nil }
        guard let (screen, limit) = notchEdge(for: windows) else { return nil }
        var hidden = missing > 0
        var left = CGFloat.greatestFiniteMagnitude
        for w in windows {
            let f = w.frame
            if f.minX < limit - 0.5 || f.maxX > screen.frame.maxX + 1 || f.minX < screen.frame.minX { hidden = true } else { left = min(left, f.minX) }
        }
        if left == .greatestFiniteMagnitude { left = limit }

        // other apps' menu bar items between the notch and the bar (positions only: this needs no permission)
        var edge = limit
        let mine = Int(ProcessInfo.processInfo.processIdentifier)
        let top = NSScreen.screens.first?.frame.maxY ?? screen.frame.maxY          // CG's y runs down from the main display's top
        let bandTop = top - screen.frame.maxY
        if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for info in list {
                guard (info[kCGWindowLayer as String] as? Int) == 25, (info[kCGWindowOwnerPID as String] as? Int) != mine,
                      let b = info[kCGWindowBounds as String] as? [String: Any],
                      let x = (b["X"] as? NSNumber)?.doubleValue, let y = (b["Y"] as? NSNumber)?.doubleValue,
                      let wd = (b["Width"] as? NSNumber)?.doubleValue, let ht = (b["Height"] as? NSNumber)?.doubleValue else { continue }
                guard ht < 60, wd < 600, y >= Double(bandTop) - 2, y < Double(bandTop) + 50 else { continue }
                let r = CGFloat(x + wd)
                if r > edge, r <= left + 1, CGFloat(x) >= limit - 1 { edge = r }
            }
        }
        return BarFit(leftX: left, limitX: limit, hidden: hidden, spare: max(0, left - edge))
    }
}
