import AppKit
import QuartzCore

/// A big, warm, glowing button for the About window's "Shop at Amazon": an orange gradient that breathes a soft glow,
/// a shine that sweeps across it now and then, and a brighter glow under the pointer. With Reduce Motion on it holds a
/// steady glow and nothing moves.
final class GlowButton: NSButton {
    private let face = CAGradientLayer()
    private let shine = CAGradientLayer()
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private var hovering = false { didSet { restyle() } }

    private static let warm: [CGColor] = [NSColor(srgbRed: 1.0, green: 0.78, blue: 0.24, alpha: 1).cgColor,
                                          NSColor(srgbRed: 1.0, green: 0.55, blue: 0.0, alpha: 1).cgColor]
    private static let hot: [CGColor] = [NSColor(srgbRed: 1.0, green: 0.86, blue: 0.40, alpha: 1).cgColor,
                                         NSColor(srgbRed: 1.0, green: 0.62, blue: 0.08, alpha: 1).cgColor]
    private static let glow = NSColor(srgbRed: 1.0, green: 0.62, blue: 0.0, alpha: 1).cgColor

    init(title: String, subtitle: String, target: AnyObject?, action: Selector) {
        super.init(frame: .zero)
        self.title = ""
        self.target = target
        self.action = action
        isBordered = false
        setAccessibilityLabel("\(title). \(subtitle)")
        wantsLayer = true
        guard let root = layer else { return }
        root.masksToBounds = false
        root.cornerRadius = 16
        root.shadowColor = Self.glow
        root.shadowOffset = .zero
        root.shadowRadius = 14
        root.shadowOpacity = 0.75

        face.colors = Self.warm
        // NSButton is flipped, so y 0 is the top: light at the top, deep orange at the bottom
        face.startPoint = CGPoint(x: 0.5, y: 0)
        face.endPoint = CGPoint(x: 0.5, y: 1)
        face.cornerRadius = 16
        face.masksToBounds = true
        face.borderWidth = 1
        face.borderColor = NSColor(white: 1, alpha: 0.55).cgColor
        root.addSublayer(face)

        // a slanted band of light that slides across the face
        shine.colors = [NSColor(white: 1, alpha: 0).cgColor, NSColor(white: 1, alpha: 0.55).cgColor, NSColor(white: 1, alpha: 0).cgColor]
        shine.locations = [0, 0.5, 1]
        shine.startPoint = CGPoint(x: 0, y: 0.15)
        shine.endPoint = CGPoint(x: 1, y: 0.85)
        shine.opacity = 0
        face.addSublayer(shine)

        let ink = NSColor(srgbRed: 0.10, green: 0.06, blue: 0.0, alpha: 1)
        titleLabel.stringValue = title
        titleLabel.font = .systemFont(ofSize: 22, weight: .heavy)
        titleLabel.textColor = ink
        subtitleLabel.stringValue = subtitle
        subtitleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        subtitleLabel.textColor = ink.withAlphaComponent(0.78)
        for l in [titleLabel, subtitleLabel] {
            l.alignment = .center
            l.lineBreakMode = .byTruncatingTail
            addSubview(l)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // the labels are only decoration: every click lands on the button
    override func hitTest(_ point: NSPoint) -> NSView? {
        let p = superview.map { convert(point, from: $0) } ?? point
        return bounds.contains(p) ? self : nil
    }

    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        face.frame = bounds
        shine.frame = CGRect(x: -bounds.width * 0.6, y: 0, width: bounds.width * 0.45, height: bounds.height)
        CATransaction.commit()
        // flipped: the title above, the subtitle under it, the pair centred
        let top = (bounds.height - 30 - 18) / 2
        titleLabel.frame = NSRect(x: 8, y: top, width: bounds.width - 16, height: 30)
        subtitleLabel.frame = NSRect(x: 8, y: top + 30, width: bounds.width - 16, height: 18)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { animate() } else { layer?.removeAllAnimations(); shine.removeAllAnimations() }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override var isHighlighted: Bool { didSet { restyle() } }

    private func restyle() {
        CATransaction.begin(); CATransaction.setAnimationDuration(0.15)
        face.colors = hovering || isHighlighted ? Self.hot : Self.warm
        face.opacity = isHighlighted ? 0.85 : 1
        layer?.shadowOpacity = hovering ? 1 : 0.75
        layer?.shadowRadius = hovering ? 24 : 14
        CATransaction.commit()
        if hovering, !Motion.reduced { sweep(repeating: false) }
    }

    /// The glow breathes and the shine sweeps across every few seconds.
    private func animate() {
        guard let root = layer else { return }
        root.removeAllAnimations()
        shine.removeAllAnimations()
        guard !Motion.reduced else { return }
        let breathe = CABasicAnimation(keyPath: "shadowRadius")
        breathe.fromValue = 10; breathe.toValue = 22
        breathe.duration = 1.3
        breathe.autoreverses = true
        breathe.repeatCount = .infinity
        breathe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        root.add(breathe, forKey: "breathe")
        let pulse = CABasicAnimation(keyPath: "shadowOpacity")
        pulse.fromValue = 0.55; pulse.toValue = 0.95
        pulse.duration = 1.3
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        root.add(pulse, forKey: "pulse")
        sweep(repeating: true)
    }

    private func sweep(repeating: Bool) {
        let travel = bounds.width * 1.8
        let move = CABasicAnimation(keyPath: "transform.translation.x")
        move.fromValue = 0; move.toValue = travel
        move.duration = 0.9
        move.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        let show = CABasicAnimation(keyPath: "opacity")
        show.fromValue = 1; show.toValue = 1
        show.duration = 0.9
        let group = CAAnimationGroup()
        group.animations = [move, show]
        group.duration = repeating ? 3.2 : 0.9
        if repeating { group.repeatCount = .infinity; group.beginTime = CACurrentMediaTime() + 0.6 }
        shine.add(group, forKey: repeating ? "sweep" : "hoverSweep")
    }
}
