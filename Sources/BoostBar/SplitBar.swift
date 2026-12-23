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
        m.sliceScale = window?.backingScaleFactor ?? 2
        for p in placed {
            // only the part of each span that is dirty: the master then draws just the modules in it
            let local = NSRect(x: p.x - 1, y: 0, width: p.span.maxX - p.span.minX + 2, height: bounds.height).intersection(dirtyRect)
            guard !local.isEmpty else { continue }
            let shift = p.x - p.span.minX
            let lo = max(p.span.minX, local.minX - shift), hi = min(p.span.maxX, local.maxX - shift)
            ctx.saveGState()
            ctx.clip(to: local)
            ctx.translateBy(x: shift, y: 0)
            m.drawRange = lo...max(lo, hi)
            m.drawLeadOnly = m.extents.first.map { p.span.maxX <= $0.minX + 0.01 } ?? false
            m.draw(NSRect(x: lo, y: 0, width: max(0, hi - lo), height: bounds.height))
            m.drawRange = nil
            m.drawLeadOnly = false
            ctx.restoreGState()
        }
    }

    /// Repaints only where a rect on the master strip shows in this item.
    func setNeedsDisplay(forMaster r: NSRect) {
        for p in placed where r.maxX >= p.span.minX - 1 && r.minX <= p.span.maxX + 1 {
            let lo = max(r.minX, p.span.minX - 1), hi = min(r.maxX, p.span.maxX + 1)
            setNeedsDisplay(NSRect(x: lo + p.x - p.span.minX, y: 0, width: hi - lo, height: bounds.height))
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

/// Where the notch is, for working out how much room the bar has.
///
/// macOS 27 looks after overflow itself: items that don't fit beside the notch are put away behind an expand button,
/// and slide out to the left of the notch when it is clicked. So nothing here tries to tell whether an item is
/// "hidden" from where its window is (that reading is stale or misleading while collapsed, and wrong while
/// expanded). The room is simply the distance from the bar's right edge, which stays put, to the notch.
enum BarFit {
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
}

extension BarFit {
    /// Where the notch starts on a display (screen x); nil if it has no notch.
    static func notchStart(on screen: NSScreen) -> CGFloat? {
        guard let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea else { return nil }
        return right.minX >= screen.frame.minX + 1 ? left.maxX : left.maxX + screen.frame.minX
    }

    /// Where the front app's menus end along the menu bar (screen x), read through Accessibility. Nil when that
    /// isn't allowed or the app doesn't answer within a fifth of a second.
    static func frontMenusEnd() -> CGFloat? {
        guard AXIsProcessTrusted(), let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(ax, 0.2)
        var bar: CFTypeRef?
        guard AXUIElementCopyAttributeValue(ax, kAXMenuBarAttribute as CFString, &bar) == .success, let bar,
              CFGetTypeID(bar) == AXUIElementGetTypeID() else { return nil }
        var kids: CFTypeRef?
        guard AXUIElementCopyAttributeValue(bar as! AXUIElement, kAXChildrenAttribute as CFString, &kids) == .success,
              let items = kids as? [AXUIElement] else { return nil }
        var end: CGFloat = 0
        for el in items {
            var p: CFTypeRef?, s: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &p) == .success,
                  AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &s) == .success,
                  let p, let s, CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { continue }
            var pt = CGPoint.zero, sz = CGSize.zero
            AXValueGetValue(p as! AXValue, .cgPoint, &pt)
            AXValueGetValue(s as! AXValue, .cgSize, &sz)
            if sz.width > 0 { end = max(end, pt.x + sz.width) }
        }
        return end > 0 ? end : nil
    }
}

/// The split bar's left half, kept in BoostBar's own small window just left of the notch rather than as a menu bar
/// item, so macOS 27's overflow can't fold it away. It sits above the menu bar, follows the right-hand item up and
/// down (the menu bar hiding itself, full screen), and steps aside when the front app's menus reach it.
final class PinnedHalfWindow: NSPanel {
    let slice = BarSliceView(frame: .zero)
    /// A right-click on it (the menu opens under the right-hand item).
    var onRightClick: (() -> Void)?

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 10, height: 24), styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        isMovable = false
        let host = PinnedHalfHost(frame: contentRect(forFrameRect: frame))
        host.window_ = self
        slice.frame = host.bounds
        slice.autoresizingMask = [.width, .height]
        host.addSubview(slice)
        contentView = host
        setAccessibilityLabel("BoostBar left half")
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Takes the clicks for the pinned half (its slice view only draws). Left presses are caught by the app's own event
/// monitor first, like the menu bar items'; right presses open the menu.
private final class PinnedHalfHost: NSView {
    weak var window_: PinnedHalfWindow?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func rightMouseDown(with event: NSEvent) { window_?.onRightClick?() }
}

/// A running record of how the bar is sitting in the menu bar and why, for working out fitting problems on a Mac
/// that isn't to hand. Kept in memory and in a small file; Settings copies it to the clipboard. A line is written
/// only when something in it has changed.
final class BarLog {
    static let shared = BarLog()
    private var lines: [String] = []
    private var last = ""
    private var repeats = 0
    private let stamp: DateFormatter = { let f = DateFormatter(); f.dateFormat = "MM-dd HH:mm:ss.SSS"; return f }()
    private let url: URL? = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?.appendingPathComponent("BoostBar-bar.log")

    private init() {
        if let url, let old = try? String(contentsOf: url, encoding: .utf8) { lines = Array(old.split(separator: "\n").map(String.init).suffix(1500)) }
    }

    /// Records the state (once per change) under what prompted the look.
    func note(_ why: String, _ state: String) {
        if state == last { repeats += 1; return }
        if repeats > 0 { add("  (unchanged for \(repeats) more checks)") }
        repeats = 0
        last = state
        add("\(why): \(state)")
    }

    /// Records something that happened, whatever the state.
    func event(_ text: String) { add("* \(text)") }

    private func add(_ text: String) {
        lines.append("\(stamp.string(from: Date())) \(text)")
        if lines.count > 3000 { lines.removeFirst(lines.count - 2000) }
        // written out at most every 10 seconds, not on every line
        guard !writePending else { return }
        writePending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in self?.flush() }
    }

    private var writePending = false

    /// Writes the record to its file now.
    func flush() {
        writePending = false
        guard let url else { return }
        let text = lines.suffix(2000).joined(separator: "\n")
        DispatchQueue.global(qos: .utility).async { try? text.write(to: url, atomically: true, encoding: .utf8) }
    }

    /// The most recent part of the record, with what it was running on at the top.
    func report(header: String) -> String { ([header] + lines.suffix(700)).joined(separator: "\n") }
}
