import AppKit

/// One menu bar item's worth of the strip, when the bar is split into separate items. It paints its span of the
/// `StatusGraphView` (which holds all the state and does all the drawing) and passes the pointer on to it.
///
/// Why split at all: when the menu bar runs out of room beside a notch, macOS hides whole items, leftmost first.
/// As one wide item the bar vanishes entirely; as several, only the pieces that don't fit go.
final class BarSliceView: NSView {
    static let pad: CGFloat = 3
    weak var master: StatusGraphView?
    /// The span of the master strip shown here.
    var range: (minX: CGFloat, maxX: CGFloat) = (0, 0) { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    static func length(for range: (minX: CGFloat, maxX: CGFloat)) -> CGFloat { ceil(range.maxX - range.minX) + pad * 2 }

    // The status button takes the clicks; this view only draws and follows the pointer.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private var offset: CGFloat { Self.pad - range.minX }

    override func draw(_ dirtyRect: NSRect) {
        guard let m = master, let ctx = NSGraphicsContext.current?.cgContext else { return }
        // the master isn't in a window, so it takes the menu bar's light or dark look from here
        if m.appearance?.name != effectiveAppearance.name { m.appearance = effectiveAppearance }
        ctx.saveGState()
        ctx.clip(to: bounds)
        ctx.translateBy(x: offset, y: 0)
        m.drawRange = range.minX...max(range.minX, range.maxX)
        m.draw(NSRect(x: range.minX, y: 0, width: range.maxX - range.minX, height: bounds.height))
        m.drawRange = nil
        ctx.restoreGState()
    }

    /// A rect on the master strip, in screen coordinates (nil when it isn't in this slice or the slice isn't on screen).
    func screenRect(forMaster r: NSRect) -> NSRect? {
        guard let w = window, r.midX >= range.minX - 1, r.midX <= range.maxX + 1 else { return nil }
        return w.convertToScreen(convert(r.offsetBy(dx: offset, dy: 0), to: nil))
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }

    private func report(_ e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        master?.hover(at: NSPoint(x: p.x - offset, y: p.y))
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
    /// `missing` counts items that should be showing but have no window at all (macOS has taken them away).
    static func measure(_ windows: [NSWindow], missing: Int = 0) -> BarFit? {
        guard !windows.isEmpty || missing > 0 else { return nil }
        let notched = NSScreen.screens.filter { $0.auxiliaryTopRightArea != nil }
        guard !notched.isEmpty else { return nil }
        // the display the bar is on; an item macOS has put away may report no screen at all, so fall back to the notched one
        let screen = windows.compactMap(\.screen).first ?? notched[0]
        guard let area = screen.auxiliaryTopRightArea else { return nil }
        // the area is given in the screen's own space on some systems and in global space on others: accept either
        let limit = area.minX >= screen.frame.minX + 1 ? area.minX : area.minX + screen.frame.minX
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
