import AppKit

/// Drawn inside the NSStatusItem button. Each segment can be turned on/off:
///  [●] [ upload ↑ | download ↓ ] ▲ 12 KB/s   8.4W   ● ●
///                                ▼ 340 KB/s   OUT   ● ●   ← disk LEDs
final class StatusGraphView: NSView {
    enum AwakeState { case normal, keepAwake, lidAwake }
    enum Target: Equatable { case network(String?), battery, disk(String), cpu, gpu, memory, thermal, boost, alerts, weather, lightSwitch, snowSwitch, clipbridge }

    /// The reorderable pieces of the status item.
    enum Segment: String, CaseIterable { case eyes, network, battery, disks, cpu, gpu, memory, thermal, boost, weather, clipbridge, lights }
    static let defaultOrder: [Segment] = [.eyes, .network, .battery, .cpu, .gpu, .memory, .disks, .weather, .boost, .thermal, .clipbridge, .lights]

    /// Left-to-right order of the segments (drag one to change it).
    var order: [Segment] = StatusGraphView.defaultOrder

    // MARK: Fitting beside the notch

    /// How far the bar has been squeezed to fit: 0 is as set up; 1 drops the stacked labels; 2 also swaps dials, charts
    /// and per-core bars for slim single bars; each step past 2 hides one more piece, starting from the left.
    var compact = 0
    static let compactStyleSteps = 2
    private var cpuStyleNow: Int { compact >= 2 ? 2 : cpuStyle }
    private var gpuStyleNow: Int { compact >= 2 ? 2 : gpuStyle }
    private var memoryStyleNow: Int { compact >= 2 ? 2 : memoryStyle }

    /// The width the bar would need at another step (the layout is left as it was).
    func width(compact c: Int, height h: CGFloat) -> CGFloat {
        let was = compact
        compact = c
        let w = layoutSegments(height: h)
        compact = was
        layoutSegments(height: h)
        return w
    }

    // MARK: Split into separate menu bar items

    /// Each visible piece's span along the strip, its stacked label included (left to right).
    private(set) var extents: [(seg: Segment, minX: CGFloat, maxX: CGFloat)] = []
    /// Where the alert badge and the keep-awake dot end (they sit ahead of the first piece).
    private(set) var leadEnd: CGFloat = 0

    typealias Span = (minX: CGFloat, maxX: CGFloat)
    static let cutSlack: CGFloat = 12
    /// Where a split bar was last broken: the first piece of the right-hand item (nil when everything was in it).
    private var cutKnown = false
    private var cutSeg: Segment?

    /// How wide the bar may be and still show: the room from its right edge to the notch, less what is kept clear.
    /// A split bar's right-hand item is held to it. Nil when it isn't known yet; infinite on a display without a notch.
    var splitBudget: CGFloat?
    /// The pieces the user dragged to the left of the notch: they stay in the left half whatever room there is. Kept
    /// as the leading pieces of the order (a piece ahead of one of these sits left too).
    var leftSet: Set<Segment> = []
    /// During a drag: is the pointer left of the notch (true), right of it (false), or is there no notch (nil)?
    var dragSide: (() -> Bool?)?
    /// The left set changed (during a drag, and tidied when it ends).
    var onLeftSetChanged: ((Set<Segment>) -> Void)?

    /// Lay a split bar out as one item anyway: its halves were seen sitting side by side right of the notch, where the
    /// gap macOS puts between two items would show between them.
    var joinWhole = false

    /// The strip cut in two for a split bar, left to right. The break falls between two pieces, as far left as the
    /// room beside the notch allows, so the right-hand half (the one macOS keeps) holds all it can and the left
    /// only the overflow; when everything fits there is no left half. Until the room is known, it breaks near the
    /// middle. The alert badge and the keep-awake dot ride at the front of the right-hand half.
    func slots(totalWidth: CGFloat) -> [(id: String, spans: [Span])] {
        guard let first = extents.first, let last = extents.last else { return [("right", [(0, totalWidth)])] }
        let lead: [Span] = leadEnd > Self.pad ? [(Self.pad, leadEnd - 1)] : []
        // the two halves were seen side by side right of the notch, so the whole bar fits there as one item
        if joinWhole { return [("right", lead + [(first.minX, last.maxX)])] }
        guard extents.count > 1 else { return [("right", lead + [(first.minX, last.maxX)])] }
        let leadWidth = lead.first.map { $0.maxX - $0.minX } ?? 0
        var cut = 1
        if let budget = splitBudget {
            // what the right-hand item would measure holding pieces i… (see BarSliceView.length)
            func rightLength(_ i: Int) -> CGFloat {
                ceil(last.maxX - extents[i].minX + leadWidth) + (lead.isEmpty ? 0 : BarSliceView.gap) + BarSliceView.pad * 2
            }
            // the first piece of the right-hand item: 0 when everything fits; the last piece when not even it does
            var chosen = (0..<extents.count).first(where: { rightLength($0) <= budget }) ?? extents.count - 1
            // The pieces change width as they run (a longer network figure, another digit of temperature, the alert
            // badge), so a bar that only just fits would otherwise pass a piece back and forth between the two items,
            // and every pass makes macOS lay the menu bar out again. Giving a piece up is immediate; taking one back
            // waits until there are 12 points to spare.
            // (Not during a drag or straight after one: the remembered break is a piece, and once pieces have been
            // reordered it no longer marks the same place, which left a piece dropped first on the right stuck on the left.)
            if cutKnown, dragging == nil, let prev = cutSeg == nil ? 0 : extents.firstIndex(where: { $0.seg == cutSeg }), prev > chosen {
                chosen = (chosen...prev).first(where: { rightLength($0) + Self.cutSlack <= budget }) ?? prev
            }
            // pieces dragged to the left of the notch stay there; the last piece always stays on the right
            if budget.isFinite, let lastLeft = extents.lastIndex(where: { leftSet.contains($0.seg) }) {
                chosen = max(chosen, min(lastLeft + 1, extents.count - 1))
            }
            cutKnown = true
            cutSeg = chosen == 0 ? nil : extents[chosen].seg
            if chosen == 0 { return [("right", lead + [(first.minX, last.maxX)])] }
            cut = chosen
        } else {
            var best = CGFloat.greatestFiniteMagnitude
            for i in 1..<extents.count {
                let left = extents[i - 1].maxX - first.minX, right = last.maxX - extents[i].minX + leadWidth
                if abs(left - right) < best { best = abs(left - right); cut = i }
            }
        }
        return [("left", [(first.minX, extents[cut - 1].maxX)]), ("right", lead + [(extents[cut].minX, last.maxX)])]
    }

    /// When the view isn't in a window itself (it is being drawn in slices), these stand in for it.
    var toScreen: ((NSRect) -> NSRect?)?
    /// Told what needs repainting (nil for everything).
    var onInvalidate: ((NSRect?) -> Void)?
    /// Only what falls in this span is drawn (set while one slice is being painted).
    var drawRange: ClosedRange<CGFloat>?
    /// The whole span a slice is painting. A piece whose middle is outside it belongs to another slice, and its edge
    /// (the Santa hat's brim, a bar's plate) must not show here.
    var sliceSpan: Span?

    /// Does a module fall in what is being drawn? Counted 3 points wider each side: a module's outline can sit just
    /// outside its rect, and the area AppKit clears for a neighbour's repaint is rounded out to whole pixels, so a
    /// module right next to the repainted one is drawn again too (clipped to the cleared area).
    private func vis(_ r: NSRect) -> Bool {
        guard !r.isEmpty else { return false }
        if let s = sliceSpan, r.midX < s.minX || r.midX > s.maxX { return false }
        guard let d = drawRange else { return true }
        return r.maxX + 3 > d.lowerBound && r.minX - 3 < d.upperBound
    }

    // A rect passed here repaints only the modules it touches: draw(_:) skips the rest, and in a split bar the rect
    // is handed to the slices as a rect too (see BarSliceView.setNeedsDisplay(forMaster:)). AppKit may set
    // needsDisplay itself while taking a rect; that must not turn into a whole-bar repaint.
    private var invalidatingRect = false
    override var needsDisplay: Bool { didSet { if needsDisplay, !invalidatingRect { onInvalidate?(nil) } } }
    override func setNeedsDisplay(_ invalidRect: NSRect) {
        invalidatingRect = true
        super.setNeedsDisplay(invalidRect)
        invalidatingRect = false
        onInvalidate?(invalidRect)
    }

    private func screen(_ r: NSRect) -> NSRect? {
        if let toScreen { return toScreen(r) }
        guard let win = window else { return nil }
        return win.convertToScreen(convert(r, to: nil))
    }

    /// The pointer is at `p` (in this view's coordinates); used by the slices, which get the mouse events themselves.
    func hover(at p: NSPoint) { watchPointer(); onHover?(target(at: p)) }
    func hoverEnded() { onExit?() }

    private func shows(_ seg: Segment) -> Bool {
        switch seg {
        case .eyes: return showEyes
        case .network: return showNetwork
        case .battery: return showsBattery
        case .disks: return showsDisks
        case .cpu: return showCPU
        case .gpu: return showGPU
        case .memory: return showMemory
        case .thermal: return showThermal
        case .boost: return showBoost
        case .weather: return showWeather
        case .lights: return showLights
        case .clipbridge: return showClip
        }
    }
    /// How many pieces are switched on (squeezed out or not).
    var enabledSegmentCount: Int { order.filter(shows).count }
    var onClick: (() -> Void)?
    var onEyesClick: (() -> Void)?
    /// Clicking the weather piece opens the radar window.
    var onWeatherClick: (() -> Void)?
    /// The holiday lights' wall switch (see LightSwitchArt): shown, its position, and toggle or decorator.
    /// The piece is shown when either switch is: the light switch (lights hung) and, with snow on its own switch, a
    /// snow switch right beside it.
    var showLights = false
    var showLightSwitch = true
    var showSnowSwitch = false
    var lightsOn = false
    var snowOn = false
    var lightsDecorator = false
    private(set) var lightsRect = NSRect.zero
    private(set) var lightSwitchRect = NSRect.zero
    private(set) var snowSwitchRect = NSRect.zero
    var onLightsClick: (() -> Void)?
    /// ClipBridge's paperclip: shown, how it looks, and what a click does (opens its Settings tab).
    var showClip = false
    /// "ready", "alone" (no other machine linked), "paused" or "off".
    var clipState = "ready"
    /// Green while the clipboard holds a copy from another machine.
    var clipGlow = false
    /// How the other machines are linked: "network" (the clip rests white), "bluetooth" alone (blue), or nil.
    var clipLink: String?
    /// December 2026: the last copy didn't go across: an amber "!" stands in the clip's place.
    var clipMissed = false
    /// December 2026: a transfer fills the clip from the bottom (nil: none, or its bar is shown beside the clip).
    var clipFill: (fraction: Double, direction: String)?
    /// During a transfer, when Settings shows it in the bar: how far along, "send" or "recv", "active", "done",
    /// "failed" or "cancelled", and bytes a second.
    var clipBar: (fraction: Double, direction: String, state: String, rate: Double)?
    /// The transfer bar beside the clip: its width, and the gap between them.
    static let clipBarWidth: CGFloat = 38, clipBarGap: CGFloat = 3
    private(set) var clipRect = NSRect.zero
    var onClipClick: (() -> Void)?
    var onSnowClick: (() -> Void)?
    var onDragBegan: (() -> Void)?
    var onReorder: (([Segment]) -> Void)?
    private var dragging: Segment?
    var isDragging: Bool { dragging != nil }

    struct LED { let key: String; let color: NSColor }

    // Content
    var up: [Double] = []
    var down: [Double] = []
    var upText = "0.0 KB/s"
    /// One graph per connection (LAN, Wi‑Fi, …). Two or more rows → separate graphs; otherwise
    /// the single combined graph above is drawn.
    struct NetRow: Equatable { let id: String; let symbol: String; let up: [Double]; let down: [Double]; let upText: String; let downText: String }
    var netRows: [NetRow] = []
    /// TMOG-style stacked labels (NET / BAT / HDD) in front of each piece; the eyes get none.
    var verticalLabels = false
    private var labelRects: [(text: String, rect: NSRect)] = []
    static let labelWidth: CGFloat = 7
    static let labelFont = NSFont.systemFont(ofSize: 7, weight: .heavy)
    private var netRowRects: [(id: String, rect: NSRect)] = []
    private static let linkIconWidth: CGFloat = 13
    var downText = "0.0 KB/s"
    var awake: AwakeState = .normal
    private var showsAwakeDot: Bool {
        switch awake {
        case .normal: return false
        case .keepAwake, .lidAwake: return !showEyes   // the bloodshot eyes already say it
        }
    }
    var battery: BatteryReading?
    var leds: [LED] = []
    var litKeys: Set<String> = []

    // Appearance
    var upColor: NSColor = .white
    var downColor: NSColor = .white

    // Which segments to show
    var showNetwork = true
    var showBattery = false
    var showDisks = true
    var showEyes = false
    var showCPU = false
    /// CPU load 0…1 (all cores together) and per core; style 0 = half-round boost gauge, 1 = a bar per core.
    var cpu: Double = 0
    var cpuCores: [Double] = []
    var cpuStyle = 0
    /// A translucent plate behind a meter so it stands out on a busy bar: level below 0 dark, above 0 light, 0 none;
    /// an optional tint colours it. The network graph, CPU meter and GPU meter each have one.
    struct Plate: Equatable { var level: Double = 0; var tint: NSColor? = nil }
    var cpuPlate = Plate(), gpuPlate = Plate(), netPlate = Plate()
    var cpuBackdrop: Double { get { cpuPlate.level } set { cpuPlate.level = newValue } }
    /// Spectrum analyzer peak markers, one per core (empty = none).
    var cpuPeaks: [Double] = []
    private(set) var cpuRect = NSRect.zero
    private static let gaugeWidth: CGFloat = 27
    /// GPU tile: recent utilization 0…1 (oldest first, one point a second) and the share of memory the GPU has in use.
    var showGPU = false
    var gpu: [Double] = []
    var gpuMemory: Double = 0
    /// 0 = history chart with a memory strip, 1 = the same half-round boost gauge as the CPU's; and the gauge's reading.
    var gpuStyle = 0
    /// Name each boost gauge inside its dial, faintly: CPU, GPU, MEM, or the extra gauge's reading.
    var gaugeLabels = false
    /// The single-bar styles' colour when the user picks one (nil = automatic: by load, or by memory pressure).
    var cpuBarColor: NSColor?, gpuBarColor: NSColor?, memBarColor: NSColor?
    var gpuLevel: Double = 0
    private(set) var gpuRect = NSRect.zero
    static let gpuGraphPoints = 30

    /// Memory tile: the share of memory in use over the last half minute (oldest first), coloured by the kernel's
    /// pressure level (1 normal, 2 elevated, 4 critical), with swap in use beside it.
    var showMemory = false
    var memory: [Double] = []
    var memoryPressure = 1
    var memorySwap: Double = 0
    /// 0 = history chart with a swap strip, 1 = boost gauge, 2 = a single slim bar; and the gauge's reading.
    var memoryStyle = 0
    var memoryLevel: Double = 0
    var memPlate = Plate()
    private(set) var memoryRect = NSRect.zero

    /// Temperature readout: two short lines ("62°" over "2.4k" fan, "GPU 55°" or "CPU"), coloured by heat (0…1),
    /// and an optional sparkline of the last half minute (0…1).
    var showThermal = false
    var thermalTop = "--°"
    var thermalBottom = "CPU"
    var thermalHeat: Double = 0
    var thermalSpark: [Double] = []
    private(set) var thermalRect = NSRect.zero
    private static let sparkWidth: CGFloat = 16

    /// The extra boost gauge: reads whatever the user picks (memory, network, battery watts, temperature, fan,
    /// CPU, GPU, or just for show); its short name for the stacked label.
    var showBoost = false
    var boostLevel: Double = 0
    var boostLabel = "BST"
    var boostPlate = Plate()
    private(set) var boostRect = NSRect.zero

    /// Weather tile: a glyph (an SF Symbol name) and one short reading ("72°", "4mi", "TOR"). The glyph always shows
    /// the worst thing happening; `weatherDot` marks that something lesser is also active (see the hover panel);
    /// `weatherDim` greys the tile when its reading is stale. Only urgent rungs carry a tint.
    var showWeather = false
    var weatherSymbol = "cloud.fill"
    var weatherText = "--°"
    var weatherTint: NSColor?
    var weatherDot = false
    var weatherDim = false
    private(set) var weatherRect = NSRect.zero
    private static let weatherGlyphWidth: CGFloat = 15
    private static let weatherFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
    private static let batteryFont = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .medium)
    private static let batterySmallFont = NSFont.systemFont(ofSize: 8.5, weight: .heavy)
    private static let thermalSmallFont = NSFont.systemFont(ofSize: 8, weight: .heavy)

    // MARK: Symbol bitmaps

    /// The screen scale to rasterize at: this view's window's, or (drawn through a split bar's slices) theirs.
    var sliceScale: CGFloat = 2
    private var drawScale: CGFloat { window?.backingScaleFactor ?? sliceScale }
    /// SF Symbols tinted one color and rasterized once, by name, size, weight, screen scale and color (which
    /// follows the bar's light or dark look). Drawing a symbol image re-rasterizes its vector glyph every time.
    private static var symbolBitmaps: [String: NSImage] = [:]

    private func symbolBitmap(_ name: String, fallback: String, pointSize: CGFloat, weight: NSFont.Weight, color: NSColor) -> NSImage? {
        let scale = drawScale
        var rgba = (r: CGFloat(0), g: CGFloat(0), b: CGFloat(0), a: CGFloat(0))
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let c = color.usingColorSpace(.sRGB) ?? color
            c.getRed(&rgba.r, green: &rgba.g, blue: &rgba.b, alpha: &rgba.a)
        }
        let key = String(format: "%@|%.1f|%.2f|%.1f|%.3f,%.3f,%.3f,%.3f", name, pointSize, weight.rawValue, scale, rgba.r, rgba.g, rgba.b, rgba.a)
        if let img = Self.symbolBitmaps[key] { return img }
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil) ?? NSImage(systemSymbolName: fallback, accessibilityDescription: nil)
        else { return nil }
        let sym = base.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)) ?? base
        let sz = sym.size
        guard sz.width > 0, sz.height > 0,
              let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(ceil(sz.width * scale)), pixelsHigh: Int(ceil(sz.height * scale)),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        // the size in points must be set before the context is made from it, or the context draws at one pixel per
        // point and the symbol comes out a fraction of its size in the lower-left corner
        rep.size = sz
        guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        let r = NSRect(origin: .zero, size: sz)
        sym.draw(in: r)
        NSColor(srgbRed: rgba.r, green: rgba.g, blue: rgba.b, alpha: rgba.a).set()
        r.fill(using: .sourceAtop)
        NSGraphicsContext.restoreGraphicsState()
        let img = NSImage(size: sz)
        img.addRepresentation(rep)
        if Self.symbolBitmaps.count > 48 { Self.symbolBitmaps.removeAll() }
        Self.symbolBitmaps[key] = img
        return img
    }

    /// A small red badge at the left end while an alert (Settings ▸ Alerts) is tripped.
    var alertBadge = false
    private(set) var alertRect = NSRect.zero
    private static let badgeWidth: CGFloat = 9

    /// Disk LED size: 0 = small (two rows), 1 = medium, 2 = large
    var ledSize = 0

    // Googly eyes
    var eyeSize = 1            // 0 small, 1 medium, 2 large
    /// The mood the eyes are showing (lids, slant, pupil size, props); plain by default.
    var eyeFace = EyeFace()
    var singleEye = false
    var bloodshot = false
    var pirate = false
    /// Eyelashes: 0 none, 1 natural, 2 fake.
    var lashes = 0
    /// Santa hat on the eyes: 0 in December, 1 always, 2 never. The eyes keep their size: the white fur brim sits
    /// across the top of them like a hat pulled down, and the red tail hangs down beside the last eye to a pom.
    var santaMode = 2
    /// Whether the hat is on (worked out at each layout, so the layout and the drawing agree).
    private(set) var santaOn = false
    /// How far the pom has swung from hanging straight down (radians, + away from the eyes). EyesAnimator swings it.
    var santaSwing: CGFloat = 0
    static func santaWanted(_ mode: Int) -> Bool {
        mode == 1 || (mode == 0 && Calendar.current.component(.month, from: Date()) == 12)
    }
    /// The pom may swing this far toward the eyes (over them) and this far away (there is a neighbour that side).
    static let santaSwingRange: ClosedRange<CGFloat> = -1.3...0.35
    /// The hat's measurements for these eyes, in this view's coordinates: the brim, where the tail hangs from, how
    /// long it is and the pom's radius.
    private func santaParts() -> (brim: NSRect, pivot: NSPoint, length: CGFloat, pom: CGFloat)? {
        guard santaOn, let first = eyeRects.first, let last = eyeRects.last else { return nil }
        let h = laidOutHeight > 0 ? laidOutHeight : bounds.height
        let pom = max(2.2, eyeDims.width * 0.22), bh = max(3, (first.height * 0.26).rounded())
        let top = min(first.maxY + 1, h - 0.5)
        let brim = NSRect(x: first.minX - 1, y: top - bh, width: last.maxX - first.minX + 2, height: bh)
        return (brim, NSPoint(x: last.maxX + pom * 0.6, y: top - bh * 0.35), min(first.height * 0.62, h * 0.5), pom)
    }
    /// Where the tail hangs from, on screen, with its length and the pom's radius: for swinging the pom.
    func santaOnScreen() -> (pivot: CGPoint, length: CGFloat, pom: CGFloat)? {
        guard let s = santaParts(), let r = screen(NSRect(x: s.pivot.x, y: s.pivot.y, width: 0, height: 0)) else { return nil }
        return (r.origin, s.length, s.pom)
    }
    var pupilOffsets: [CGPoint] = []
    /// Set while the pupils ride the internal wheel (circle-to-spin); nil = normal.
    var wheelAngle: CGFloat?
    var eyesClosed = false

    // Hover callbacks (point is in this view's coordinates)
    var onHover: ((Target?) -> Void)?
    var onExit: (() -> Void)?

    static let chargeColor = NSColor.systemGreen
    static let dischargeColor = NSColor.systemOrange

    private static let pad: CGFloat = 3
    private static let dotWidth: CGFloat = 6
    private static let graphWidth: CGFloat = 30
    /// Room for the speed text: measured from the widest reading ("▲ 888 MB/s"), so no slack is left after it
    /// (a fixed 58 pt left a visibly bigger gap before the next piece than between the others).
    var netUnit: NetworkMonitor.Unit = .auto
    var netBits = false
    /// Network display: 0 = graph and numbers, 1 = graph only, 2 = numbers only.
    var netDisplay = 0
    /// 0 graph and numbers, 1 graph only, 2 numbers only, 3 a slim bar (upload up, download down from a middle line).
    private var netShowsGraph: Bool { netDisplay == 0 || netDisplay == 1 }
    private var netShowsText: Bool { netDisplay == 0 || netDisplay == 2 }
    private var netSlim: Bool { netDisplay == 3 }
    private static let slimBarWidth: CGFloat = 6
    /// Width of one network block: the graph, the numbers, or both with a gap between.
    private var netBlockWidth: CGFloat {
        if netSlim { return Self.slimBarWidth }
        return (netShowsGraph ? Self.graphWidth : 0) + (netShowsGraph && netShowsText ? 4 : 0) + (netShowsText ? netTextWidth : 0)
    }
    /// Text widths, measured once per string and font: layout runs every second and measuring text is the costly part.
    private static var textWidths: [String: CGFloat] = [:]
    static func textWidth(_ s: String, _ font: NSFont) -> CGFloat {
        let key = "\(font.fontName)|\(font.pointSize)|\(s)"
        if let w = textWidths[key] { return w }
        let w = NSAttributedString(string: s, attributes: [.font: font]).size().width
        if textWidths.count > 400 { textWidths.removeAll() }
        textWidths[key] = w
        return w
    }

    /// Room for the speed text: measured from the widest typical reading in the chosen unit, so no slack is left.
    private var netTextWidth: CGFloat {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .medium)
        let u = netBits ? "b/s" : "B/s"
        let samples: [String]
        switch netUnit {
        case .auto, .kilo: samples = ["888 K\(u)"]
        case .mega: samples = ["88.88 M\(u)"]
        }
        let w = samples.flatMap { ["▲ " + $0, "▼ " + $0] }.map { Self.textWidth($0, font) }.max() ?? 50
        return ceil(w)
    }
    /// Just wide enough for the widest watts reading, so no slack pads either side of it.
    private static let batteryWidth: CGFloat = {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .medium)
        let w = ["88.8W", "188W"].map { NSAttributedString(string: $0, attributes: [.font: font]).size().width }.max() ?? 26
        let l = NSAttributedString(string: "IDLE", attributes: [.font: NSFont.systemFont(ofSize: 8.5, weight: .heavy)]).size().width
        return ceil(max(w, l)) + 1
    }()
    private static let iconWidth: CGFloat = 20
    private static let ledDiameters: [CGFloat] = [7, 11, 15]
    private static let eyeSizes: [NSSize] = [NSSize(width: 9, height: 13), NSSize(width: 12, height: 17), NSSize(width: 15, height: 20)]

    private var showsBattery: Bool { showBattery && battery != nil }
    private var showsDisks: Bool { showDisks && !leds.isEmpty }
    private var showsAnything: Bool { showNetwork || showsBattery || showsDisks || showEyes || showCPU || showGPU || showMemory || showThermal || showBoost || showWeather || showLights || showClip }

    /// Segment rects in this view's coordinates.
    private(set) var networkRect = NSRect.zero
    private(set) var batteryRect = NSRect.zero
    private(set) var diskRect = NSRect.zero
    private(set) var eyesRect = NSRect.zero
    private var ledRects: [(key: String, rect: NSRect)] = []
    private var eyeRects: [NSRect] = []

    private var eyeDims: NSSize { Self.eyeSizes[min(max(eyeSize, 0), 2)] }
    private var pupilRadius: CGFloat { eyeDims.width * 0.27 }

    /// How far a pupil may move from the eye's center (points).
    var pupilTravel: CGSize {
        CGSize(width: eyeDims.width / 2 - pupilRadius - 1, height: eyeDims.height / 2 - pupilRadius - 1)
    }

    /// Screen-space centers of each eye, for aiming the pupils at the mouse.
    func eyeCentersOnScreen() -> [CGPoint]? {
        guard !eyeRects.isEmpty else { return nil }
        let pts = eyeRects.compactMap { r in screen(r).map { CGPoint(x: $0.midX, y: $0.midY) } }
        return pts.count == eyeRects.count ? pts : nil
    }

    private var laidOutHeight: CGFloat = -1

    /// The space you see between neighbouring pieces, the same for every pair.
    static let pieceGap: CGFloat = 4

    /// How much each piece leaves empty inside its own column on the left and right, as it is drawn now (negative:
    /// a plate or a gauge's dome reaches past it). Measured with `BoostBar --measure-ink`, which CI runs on every
    /// build and which fails if a gap in its sample bar strays from pieceGap.
    func air(_ seg: Segment) -> (l: CGFloat, r: CGFloat) {
        let labelled = verticalLabels && compact < 1 && seg != .eyes && seg != .lights
        func gauge(_ p: Plate) -> (CGFloat, CGFloat) { p.level != 0 ? (-1.25, -1.25) : (0.5, 0.5) }
        func chart(_ p: Plate) -> (CGFloat, CGFloat) { p.level != 0 ? (-1.5, -1.5) : (0.5, 1.5) }
        var a: (l: CGFloat, r: CGFloat)
        switch seg {
        case .eyes: a = Self.santaWanted(santaMode) ? (-1.5, 3) : (0, 0)   // the pom keeps a little room to swing
        case .network:
            let plate = netPlate.level != 0
            switch netDisplay {
            case 3: a = (0.5, 0.5)
            case 2: a = (0.5, 1)
            case 1: a = plate ? (-1.5, -1.5) : (0, 0)
            default: a = (plate ? -1.5 : 0, 1)
            }
        case .battery: a = (0.75, 1.25)
        case .disks: a = (0.25, 1.25)
        case .cpu: a = cpuStyleNow == 2 ? (0.5, 0.5) : cpuStyleNow == 1 ? chart(cpuPlate) : gauge(cpuPlate)
        case .gpu: a = gpuStyleNow == 2 ? (0.5, 0.5) : gpuStyleNow == 1 ? gauge(gpuPlate) : chart(gpuPlate)
        case .memory: a = memoryStyleNow == 2 ? (0.5, 0.5) : memoryStyleNow == 1 ? gauge(memPlate) : chart(memPlate)
        case .thermal: a = (1.25, 1.25)
        case .boost: a = gauge(boostPlate)
        case .weather: a = (1, 1)
        case .clipbridge: a = (0.25, clipBar == nil ? 0.25 : 0)
        case .lights: a = (1, 0)
        }
        if labelled { a.l = labelAir(labelText(seg)) }     // the stacked label comes first
        return a
    }

    private func labelText(_ seg: Segment) -> String {
        switch seg {
        case .network: return "NET"
        case .battery: return "BAT"
        case .disks: return "HDD"
        case .cpu: return "CPU"
        case .gpu: return "GPU"
        case .memory: return "MEM"
        case .thermal: return "TMP"
        case .boost: return boostLabel
        case .weather: return "WX"
        case .clipbridge: return "CLP"
        case .eyes, .lights: return ""
        }
    }

    /// The stacked label's letters are centred in its column (drawVerticalLabel): the air on its left is where the
    /// leftmost ink of any letter falls, from the letters' own outlines.
    private func labelAir(_ text: String) -> CGFloat {
        let font = Self.labelFont, attrs: [NSAttributedString.Key: Any] = [.font: font]
        var least = Self.labelWidth
        for ch in text {
            let w = NSAttributedString(string: String(ch), attributes: attrs).size().width
            var u = Array(String(ch).utf16), g = [CGGlyph](repeating: 0, count: u.count)
            guard CTFontGetGlyphsForCharacters(font as CTFont, &u, &g, u.count) else { continue }
            let ink = CTFontGetBoundingRectsForGlyphs(font as CTFont, .horizontal, g, nil, 1)
            least = min(least, (Self.labelWidth - w) / 2 + ink.minX)
        }
        return least
    }

    /// Lays out the segments and returns the total width the status item needs.
    @discardableResult
    func layoutSegments(height h: CGFloat) -> CGFloat {
        laidOutHeight = h
        var x = Self.pad
        alertRect = .zero; memoryRect = .zero; thermalRect = .zero; boostRect = .zero; weatherRect = .zero; clipRect = .zero; lightsRect = .zero; lightSwitchRect = .zero; snowSwitchRect = .zero
        if alertBadge {
            alertRect = NSRect(x: x, y: 0, width: Self.badgeWidth, height: h)
            x += Self.badgeWidth + 1
        }
        if showsAwakeDot || !showsAnything { x += Self.dotWidth }
        leadEnd = x
        extents = []
        netRowRects = []
        labelRects = []
        networkRect = .zero; batteryRect = .zero; diskRect = .zero; eyesRect = .zero; ledRects = []; eyeRects = []
        cpuRect = .zero; gpuRect = .zero
        if !showsAnything { return x + Self.iconWidth + Self.pad }

        var first = true
        var prev: Segment?
        var segStart = x
        // every pair of neighbours gets the same space you can see (Self.pieceGap), whatever each piece leaves empty
        // inside its own column (see air(_:)); each piece starts on a whole point, so it stays sharp
        func gap(_ seg: Segment) {
            if !first, let p = prev { x = (x + max(1, Self.pieceGap - air(p).r - air(seg).l)).rounded() }
            first = false; segStart = x
        }
        // squeezed past the slim bars: the leftmost pieces give way, one per step (the last one always stays)
        let enabled = order.filter(shows)
        let dropped = Set(enabled.prefix(min(max(0, compact - Self.compactStyleSteps), max(0, enabled.count - 1))))
        func label(_ text: String) {
            guard verticalLabels, compact < 1 else { return }
            labelRects.append((text, NSRect(x: x, y: 0, width: Self.labelWidth, height: h)))
            x += Self.labelWidth + 2
        }

        for seg in order {
            if dropped.contains(seg) { continue }
            let before = x
            defer { if x != before { prev = seg; extents.append((seg, segStart, x)) } }
            switch seg {
            case .eyes:
                if showEyes {
                    gap(.eyes)
                    let e = eyeDims
                    // lashes need a little room: beside the outer corners, and above (the eyes sit a touch lower and shorter)
                    let lp: CGFloat = lashes == 0 ? 0 : ceil(e.width * (lashes == 2 ? 0.36 : 0.2))
                    let lv: CGFloat = lashes == 0 ? 0 : (lashes == 2 ? 3 : 2)
                    let eh = min(e.height, h - 2 - lv)
                    let count = singleEye ? 1 : 2
                    for i in 0..<count {
                        eyeRects.append(NSRect(x: x + lp + CGFloat(i) * (e.width + 1), y: (h - eh) / 2 - lv / 2, width: e.width, height: eh))
                    }
                    // the Santa hat's tail and pom hang beside the last eye: room for them, and for the pom to swing out a little
                    santaOn = Self.santaWanted(santaMode)
                    var sr: CGFloat = 0
                    if let s = santaParts() { sr = max(0, ceil(s.pom * 0.6 + s.length * sin(Self.santaSwingRange.upperBound) + s.pom + 0.5) - lp) }
                    eyesRect = NSRect(x: x, y: 0, width: CGFloat(count) * e.width + CGFloat(count - 1) + lp * 2 + sr, height: h)
                    x = eyesRect.maxX
                }
            case .network:
                if showNetwork {
                    gap(.network)
                    label("NET")
                    if netRows.count >= 2 {
                        let start = x
                        for (i, row) in netRows.enumerated() {
                            // slim bars stand side by side without the link icons (hovering says which is which)
                            if i > 0 { x += netSlim ? 2 : 5 }
                            let r = NSRect(x: x, y: 0, width: (netSlim ? 0 : Self.linkIconWidth) + netBlockWidth, height: h)
                            netRowRects.append((row.id, r))
                            x = r.maxX
                        }
                        networkRect = NSRect(x: start, y: 0, width: x - start, height: h)
                    } else {
                        networkRect = NSRect(x: x, y: 0, width: netBlockWidth, height: h)
                        x = networkRect.maxX
                    }
                }
            case .battery:
                if showsBattery {
                    gap(.battery)
                    label("BAT")
                    batteryRect = NSRect(x: x, y: 0, width: batteryTextWidth, height: h)
                    x = batteryRect.maxX
                }
            case .cpu:
                if showCPU {
                    gap(.cpu)
                    label("CPU")
                    let n = max(cpuCores.count, 1)
                    let w = cpuStyleNow == 1 ? CGFloat(n) * Self.cpuBarPitch(n) + 1 : cpuStyleNow == 2 ? 6 : Self.gaugeWidth
                    cpuRect = NSRect(x: x, y: 0, width: w, height: h)
                    x = cpuRect.maxX
                }
            case .gpu:
                if showGPU {
                    gap(.gpu)
                    label("GPU")
                    gpuRect = NSRect(x: x, y: 0, width: gpuStyleNow == 1 ? Self.gaugeWidth : gpuStyleNow == 2 ? 6 : gpuChartWidth, height: h)
                    x = gpuRect.maxX
                }
            case .memory:
                if showMemory {
                    gap(.memory)
                    label("MEM")
                    let w: CGFloat = memoryStyleNow == 1 ? Self.gaugeWidth : memoryStyleNow == 2 ? 6 : gpuChartWidth
                    memoryRect = NSRect(x: x, y: 0, width: w, height: h)
                    x = memoryRect.maxX
                }
            case .thermal:
                if showThermal {
                    gap(.thermal)
                    label("TMP")
                    let f = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .medium)
                    let tw = max(Self.textWidth(thermalTop, f), Self.textWidth(thermalBottom, Self.thermalSmallFont), Self.textWidth("88°", f))
                    let spark = thermalSpark.isEmpty ? 0 : Self.sparkWidth + 3
                    thermalRect = NSRect(x: x, y: 0, width: spark + ceil(tw) + 1, height: h)
                    x = thermalRect.maxX
                }
            case .lights:
                if showLights {
                    gap(.lights)
                    // the two plates sit shoulder to shoulder (each plate is a point narrower than its column)
                    let w = LightSwitchArt.width
                    lightSwitchRect = showLightSwitch ? NSRect(x: x, y: 0, width: w, height: h) : .zero
                    let sx = showLightSwitch ? x + w - 1 : x
                    snowSwitchRect = showSnowSwitch ? NSRect(x: sx, y: 0, width: w, height: h) : .zero
                    // not a plain union: an empty rect still counts as the bar's left end in one
                    lightsRect = snowSwitchRect.isEmpty ? lightSwitchRect
                        : lightSwitchRect.isEmpty ? snowSwitchRect : lightSwitchRect.union(snowSwitchRect)
                    x = lightsRect.maxX
                }
            case .clipbridge:
                if showClip {
                    gap(.clipbridge)
                    label("CLP")
                    clipRect = NSRect(x: x, y: 0, width: 8 + (clipBar == nil ? 0 : Self.clipBarGap + Self.clipBarWidth), height: h)   // the clip's own ink is 8 wide
                    x = clipRect.maxX
                }
            case .weather:
                if showWeather {
                    gap(.weather)
                    label("WX")
                    let tw = max(Self.textWidth(weatherText, Self.weatherFont), Self.textWidth("88°", Self.weatherFont))
                    weatherRect = NSRect(x: x, y: 0, width: Self.weatherGlyphWidth + 2 + ceil(tw), height: h)
                    x = weatherRect.maxX
                }
            case .boost:
                if showBoost {
                    gap(.boost)
                    label(boostLabel)
                    boostRect = NSRect(x: x, y: 0, width: Self.gaugeWidth, height: h)
                    x = boostRect.maxX
                }
            case .disks:
                if showsDisks {
                    gap(.disks)
                    label("HDD")
                    // Small LEDs stack in two rows when there are several drives; medium/large use one row.
                    let dia = Self.ledDiameters[min(max(ledSize, 0), 2)]
                    let cell = dia + 2
                    let rows = (ledSize == 0 && leds.count > 1) ? 2 : 1
                    let cols = Int(ceil(Double(leds.count) / Double(rows)))
                    diskRect = NSRect(x: x, y: 0, width: CGFloat(cols) * cell, height: h)
                    for (i, led) in leds.enumerated() {
                        let col = i / rows, row = i % rows
                        let cy: CGFloat = rows == 1 ? h / 2 : (row == 0 ? h / 2 + 4.5 : h / 2 - 4.5)
                        let rect = NSRect(x: x + CGFloat(col) * cell + 0.5, y: cy - dia / 2, width: dia, height: dia)
                        ledRects.append((led.key, rect))
                    }
                    x = diskRect.maxX
                }
            }
        }
        return x + Self.pad
    }

    func target(at p: NSPoint) -> Target? {
        if eyesRect.contains(p) { return nil }   // the eyes have no hover
        if networkRect.insetBy(dx: -2, dy: 0).contains(p) {
            if let row = netRowRects.first(where: { $0.rect.insetBy(dx: -3, dy: 0).contains(p) }) { return .network(row.id) }
            return .network(nil)
        }
        if batteryRect.insetBy(dx: -2, dy: 0).contains(p) { return .battery }
        if cpuRect.insetBy(dx: -2, dy: 0).contains(p) { return .cpu }
        if gpuRect.insetBy(dx: -2, dy: 0).contains(p) { return .gpu }
        if memoryRect.insetBy(dx: -2, dy: 0).contains(p) { return .memory }
        if thermalRect.insetBy(dx: -2, dy: 0).contains(p) { return .thermal }
        if boostRect.insetBy(dx: -2, dy: 0).contains(p) { return .boost }
        if weatherRect.insetBy(dx: -2, dy: 0).contains(p) { return .weather }
        if clipRect.insetBy(dx: -2, dy: 0).contains(p) { return .clipbridge }
        if alertRect.insetBy(dx: -2, dy: 0).contains(p) { return .alerts }
        if diskRect.insetBy(dx: -2, dy: 0).contains(p) {
            // nearest LED to the pointer
            return ledRects.min(by: { hypot($0.rect.midX - p.x, $0.rect.midY - p.y) < hypot($1.rect.midX - p.x, $1.rect.midY - p.y) })
                .map { .disk($0.key) }
        }
        return nil
    }

    /// Screen rect of a segment (for anchoring the hover panel).
    func screenRect(for t: Target) -> NSRect? {
        let r: NSRect
        switch t {
        case .network(let id): r = netRowRects.first(where: { $0.id == id })?.rect ?? networkRect
        case .battery: r = batteryRect
        case .cpu: r = cpuRect
        case .gpu: r = gpuRect
        case .memory: r = memoryRect
        case .thermal: r = thermalRect
        case .boost: r = boostRect
        case .weather: r = weatherRect
        case .alerts: r = alertRect
        case .lightSwitch: r = lightSwitchRect
        case .snowSwitch: r = snowSwitchRect
        case .clipbridge: r = clipRect
        case .disk(let k): r = ledRects.first(where: { $0.key == k })?.rect.insetBy(dx: -4, dy: -8) ?? diskRect
        }
        guard !r.isEmpty else { return nil }
        return screen(r)
    }

    func rect(of seg: Segment) -> NSRect {
        switch seg {
        case .eyes: return eyesRect
        case .network: return networkRect
        case .battery: return batteryRect
        case .disks: return diskRect
        case .cpu: return cpuRect
        case .gpu: return gpuRect
        case .memory: return memoryRect
        case .thermal: return thermalRect
        case .boost: return boostRect
        case .weather: return weatherRect
        case .lights: return lightsRect
        case .clipbridge: return clipRect
        }
    }

    func segment(at p: NSPoint) -> Segment? {
        order.first { !rect(of: $0).isEmpty && rect(of: $0).insetBy(dx: -2, dy: 0).contains(p) }
    }

    // MARK: Click to open the menu, drag a segment to reorder

    // Clicks are routed here by the app's event monitor (see AppDelegate), so the status
    // button never swallows them. Hover tracking areas still work with hitTest = nil.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    // A press is followed by a timer that reads the pointer and the mouse button directly, instead of by a loop that
    // waits for drag events. macOS 27 manages menu bar items itself and no longer reliably hands a status item its
    // mouse-down, drag and mouse-up events (a click can arrive only once the button is already up), so nothing here
    // depends on which of those events turn up, or when.
    private struct Press { var start: NSPoint; var mouse: NSPoint; var seg: Segment?; var dragged = false }
    private var press: Press?
    private var pressTimer: Timer?
    private var hoverPoll: Timer?
    private var wasDown = false
    private var handledUntil = Date.distantPast
    /// Screen position minus window position, learned from hover events (used if the window's own frame can't be trusted).
    private var hoverOffset: NSPoint?
    /// Asked before a press seen by polling starts (the app says no while its menu is open).
    var canBeginPress: (() -> Bool)?
    /// Split around the notch, this view isn't in a window: the app maps a point on screen to this strip through
    /// whichever of its two items is under it (nil when neither is).
    var screenToStrip: ((NSPoint) -> NSPoint?)?
    /// The order changed in the middle of a drag (a split bar lays its two items out again).
    var onDragMoved: (() -> Void)?

    private var leftDown: Bool { NSEvent.pressedMouseButtons & 1 != 0 }

    /// The pointer in this view's coordinates.
    private func pointerInView() -> NSPoint? {
        if let map = screenToStrip { return map(NSEvent.mouseLocation) }
        guard let w = window else { return nil }
        let m = NSEvent.mouseLocation
        if let o = hoverOffset { return convert(NSPoint(x: m.x - o.x, y: m.y - o.y), from: nil) }
        return convert(w.convertPoint(fromScreen: m), from: nil)
    }

    /// Which of the two switches is under the pointer (the nearer one, so the seam between them never misses).
    private func switchAt(_ p: NSPoint) -> Target? {
        guard showLights, lightsRect.insetBy(dx: -2, dy: 0).contains(p) else { return nil }
        if snowSwitchRect.isEmpty { return lightSwitchRect.isEmpty ? nil : .lightSwitch }
        if lightSwitchRect.isEmpty { return .snowSwitch }
        return abs(p.x - snowSwitchRect.midX) < abs(p.x - lightSwitchRect.midX) ? .snowSwitch : .lightSwitch
    }

    private func click(_ seg: Segment?, at p: NSPoint? = nil) {
        if seg == .eyes, let open = onEyesClick { open(); return }
        if seg == .weather, let open = onWeatherClick { open(); return }
        if seg == .clipbridge, let open = onClipClick { open(); return }
        if seg == .lights {
            let which = p.flatMap(switchAt) ?? (showLightSwitch ? .lightSwitch : .snowSwitch)
            if which == .snowSwitch, let flip = onSnowClick { flip(); return }
            if which == .lightSwitch, let flip = onLightsClick { flip(); return }
        }
        onClick?()
    }

    /// A mouse-down (or, on macOS 27, possibly an already finished click) on the status item, from the app's event
    /// monitor or the status button's action.
    func trackMouse(from event: NSEvent) { trackMouse(at: convert(event.locationInWindow, from: nil)) }

    /// The same, for a point already on this strip (a split bar's items map their own clicks to it).
    func trackMouse(at p: NSPoint) {
        guard Date() >= handledUntil else { return }          // the timer already dealt with this press
        guard canBeginPress?() ?? true else { return }
        if leftDown { beginPress(at: p); return }
        guard press == nil else { return }
        handledUntil = Date().addingTimeInterval(0.35)
        click(segment(at: p), at: p)
    }

    /// The button went down over the bar, noticed without an event (see `pollHover` and the app's global monitor).
    func pointerPressed() {
        guard press == nil, Date() >= handledUntil, leftDown, !NSEvent.modifierFlags.contains(.command),
              canBeginPress?() ?? true, let p = pointerInView(), bounds.insetBy(dx: 0, dy: -4).contains(p) else { return }
        beginPress(at: p)
    }

    private func beginPress(at p: NSPoint) {
        guard press == nil else { return }
        press = Press(start: p, mouse: NSEvent.mouseLocation, seg: segment(at: p))
        let t = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.tickPress() }
        t.tolerance = (1.0 / 60) * 0.1
        RunLoop.main.add(t, forMode: .common)
        pressTimer = t
    }

    private func tickPress() {
        guard var s = press else { pressTimer?.invalidate(); pressTimer = nil; return }
        if leftDown {
            // Where the pointer is on the strip: through the split bar's items when it's over one (the gap between
            // them doesn't count), otherwise as moved on screen since the press, whatever the status window reports.
            let mapped = screenToStrip?(NSEvent.mouseLocation)
            let p = NSPoint(x: mapped?.x ?? (s.start.x + NSEvent.mouseLocation.x - s.mouse.x), y: s.start.y)
            if !s.dragged, let seg = s.seg, visibleSegmentCount > 1, abs(p.x - s.start.x) > 3 {
                s.dragged = true
                press = s
                dragging = seg
                onDragBegan?()
                NSCursor.closedHand.push()
            }
            guard s.dragged, let seg = s.seg else { return }

            // Place the dragged piece by the pointer: count how many other visible pieces
            // have their middle to the left of the pointer.
            let visible = order.filter { !rect(of: $0).isEmpty }
            let others = visible.filter { $0 != seg }
            var index = others.filter { rect(of: $0).midX < p.x }.count
            // Which side of the notch the pointer is on decides which half the piece belongs to, and it stays there
            // after the drop. Over neither half's own area (left of the notch with nothing there yet, or the gap
            // beside it), the piece goes to the boundary: last on the left, or first on the right.
            var sideChanged = false
            if let left = dragSide?() {
                let wasLeft = leftSet.contains(seg)
                if left != wasLeft {
                    if left { leftSet.insert(seg) } else { leftSet.remove(seg) }
                    sideChanged = true
                    onLeftSetChanged?(leftSet)
                }
                if mapped == nil, left || sideChanged {
                    index = (others.lastIndex { leftSet.contains($0) } ?? -1) + 1
                }
            }
            var newVisible = others
            newVisible.insert(seg, at: index)
            let hidden = order.filter { !visible.contains($0) }
            let newOrder = newVisible + hidden
            if newOrder != order || sideChanged {
                order = newOrder
                layoutSegments(height: bounds.height)
                onDragMoved?()
                if sideChanged {
                    // the piece jumped across the notch: measure the rest of the drag from where it landed
                    s.start.x = rect(of: seg).midX
                    s.mouse = NSEvent.mouseLocation
                    press = s
                }
            }
            display()   // the status button may be running its own tracking loop, which holds back normal redraws
            if window == nil { needsDisplay = true }      // split: repaint through the two items
            return
        }

        pressTimer?.invalidate(); pressTimer = nil
        press = nil
        wasDown = false
        handledUntil = Date().addingTimeInterval(0.35)   // a click event that arrives late for this press is ignored
        if s.dragged {
            NSCursor.pop()
            dragging = nil
            cutKnown = false
            // tidy the left set: it is the leading pieces up to the last one placed there
            let visible = order.filter { !rect(of: $0).isEmpty }
            if let last = visible.lastIndex(where: { leftSet.contains($0) }) {
                let tidy = leftSet.union(visible.prefix(last + 1))
                if tidy != leftSet { leftSet = tidy; onLeftSetChanged?(leftSet) }
            }
            display()
            if window == nil { needsDisplay = true }
            onReorder?(order)
        } else {
            click(s.seg, at: s.start)
        }
    }

    /// While the pointer is over the bar, watch the button itself: this is what notices a press when no event does.
    private func watchPointer() {
        guard hoverPoll == nil else { return }
        wasDown = leftDown   // a button already held on the way in is not a press on the bar
        let t = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.pollHover() }
        t.tolerance = (1.0 / 30) * 0.1
        RunLoop.main.add(t, forMode: .common)
        hoverPoll = t
    }

    /// A pointer move anywhere on screen. After a long rest macOS can stop sending the bar its own "pointer entered"
    /// events until something is clicked, so a move over the bar starts the hover from here too.
    func pointerMovedAnywhere() {
        guard hoverPoll == nil, press == nil, window != nil || screenToStrip != nil,
              let p = pointerInView(), bounds.contains(p) else { return }
        watchPointer()
        onHover?(target(at: p))
    }

    private func pollHover() {
        guard let p = pointerInView(), bounds.insetBy(dx: -6, dy: -6).contains(p) || press != nil else {
            hoverPoll?.invalidate(); hoverPoll = nil
            onExit?()       // in case the window's own "pointer left" never came
            return
        }
        let down = leftDown
        if down, !wasDown { pointerPressed() }
        wasDown = down
        // The hover goes by where the pointer is, not only by mouse events: a resting pointer gets no events, and a
        // panel that failed to open (or was closed behind the bar's back) is tried again.
        if press == nil, !down { onHover?(target(at: p)) }
    }

    private var visibleSegmentCount: Int { order.filter { !rect(of: $0).isEmpty }.count }

    // MARK: Hover tracking

    private var tracking: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                               owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }

    override func mouseEntered(with event: NSEvent) { report(event) }
    override func mouseMoved(with event: NSEvent) { report(event) }
    override func mouseExited(with event: NSEvent) { onExit?() }

    private func report(_ event: NSEvent) {
        // If the status window's frame doesn't agree with where the pointer really is, go by the events instead.
        if let w = window {
            let m = NSEvent.mouseLocation, viaWindow = w.convertPoint(fromScreen: m), l = event.locationInWindow
            hoverOffset = hypot(viaWindow.x - l.x, viaWindow.y - l.y) > 40 ? NSPoint(x: m.x - l.x, y: m.y - l.y) : nil
        }
        watchPointer()
        onHover?(target(at: convert(event.locationInWindow, from: nil)))
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        MainWatch.shared.doing("bar drawing")        // named for the main-thread watchdog (ClipBridge's log)
        defer { MainWatch.shared.done() }
        // Only the modules that touch the dirty rect are drawn (a slice sets drawRange itself).
        let ownRange = drawRange == nil
        if ownRange { drawRange = dirtyRect.minX...max(dirtyRect.minX, dirtyRect.maxX) }
        defer { if ownRange { drawRange = nil } }
        let h = bounds.height
        // The layout is worked out when something changes it (the app lays the bar out each second and on every
        // setting change); a redraw only lays out again if the height has changed since.
        if laidOutHeight != h { layoutSegments(height: h) }
        let label = NSColor.labelColor
        let mid = h / 2

        let lead = alertBadge ? Self.badgeWidth + 1 : 0
        if alertBadge, vis(alertRect) { drawAlertBadge(in: alertRect) }
        if showsAwakeDot, vis(NSRect(x: Self.pad + lead, y: 0, width: 4, height: h)) {
            let color: NSColor = (awake == .lidAwake) ? .systemOrange : .systemYellow
            color.setFill()
            NSBezierPath(ovalIn: NSRect(x: Self.pad + lead, y: mid - 2, width: 4, height: 4)).fill()
        }

        if !showsAnything {
            drawIdleIcon(x: Self.pad + lead + Self.dotWidth, h: h, label: label)
            return
        }

        if let d = dragging {
            let r = rect(of: d).insetBy(dx: -2, dy: 1)
            NSColor.controlAccentColor.withAlphaComponent(0.35).setFill()
            NSBezierPath(roundedRect: r, xRadius: 4, yRadius: 4).fill()
        }

        let font = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .medium)
        for (text, r) in labelRects where vis(r) { drawVerticalLabel(text, in: r, color: label) }
        if showCPU, vis(cpuRect) {
            switch cpuStyleNow {
            case 1: drawCPUBars(in: cpuRect, label: label)
            case 2: drawSingleBar(in: cpuRect, value: cpu, plate: cpuPlate, color: cpuBarColor)
            default: drawGauge(in: cpuRect, value: cpu, plate: cpuPlate, name: "CPU")
            }
        }
        if showGPU, vis(gpuRect) {
            switch gpuStyleNow {
            case 1: drawGauge(in: gpuRect, value: gpuLevel, plate: gpuPlate, name: "GPU")
            case 2: drawSingleBar(in: gpuRect, value: gpu.last ?? 0, plate: gpuPlate, color: gpuBarColor)
            default: drawGPUChart(in: gpuRect)
            }
        }
        if showMemory, vis(memoryRect) {
            switch memoryStyleNow {
            case 1: drawGauge(in: memoryRect, value: memoryLevel, plate: memPlate, name: "MEM")
            case 2: drawMemoryBar(in: memoryRect)
            default: drawMemoryChart(in: memoryRect)
            }
        }
        if showThermal, vis(thermalRect) { drawThermal(in: thermalRect, label: label, font: font) }
        if showBoost, vis(boostRect) { drawGauge(in: boostRect, value: boostLevel, plate: boostPlate, name: boostLabel) }
        if showWeather, vis(weatherRect) { drawWeather(in: weatherRect, label: label) }
        if showClip, vis(clipRect) { drawClip(in: clipRect, label: label) }
        if showLights, vis(lightsRect) {
            if !lightSwitchRect.isEmpty { LightSwitchArt.draw(in: lightSwitchRect, on: lightsOn, decorator: lightsDecorator) }
            if !snowSwitchRect.isEmpty { LightSwitchArt.draw(in: snowSwitchRect, on: snowOn, decorator: lightsDecorator, snow: true) }
        }
        if showNetwork, vis(networkRect) {
            if netRowRects.isEmpty {
                if netSlim { drawNetworkBar(in: networkRect, up: up.last ?? 0, down: down.last ?? 0) }
                else { drawNetwork(in: networkRect, up: up, down: down, upText: upText, downText: downText, label: label, font: font) }
            } else if netSlim {
                for (row, r) in zip(netRows, netRowRects.map(\.rect)) { drawNetworkBar(in: r, up: row.up.last ?? 0, down: row.down.last ?? 0) }
            } else {
                for (row, r) in zip(netRows, netRowRects.map(\.rect)) {
                    if let tinted = symbolBitmap(row.symbol, fallback: "network", pointSize: 9, weight: .semibold, color: label.withAlphaComponent(0.85)) {
                        let sz = tinted.size
                        tinted.draw(in: NSRect(x: r.minX + (Self.linkIconWidth - 2 - sz.width) / 2, y: (r.height - sz.height) / 2,
                                               width: sz.width, height: sz.height))
                    }
                    var g = r
                    g.origin.x += Self.linkIconWidth
                    g.size.width -= Self.linkIconWidth
                    drawNetwork(in: g, up: row.up, down: row.down, upText: row.upText, downText: row.downText, label: label, font: font)
                }
            }
        }
        if showsBattery, vis(batteryRect), let b = battery { drawBattery(b, in: batteryRect, label: label, font: font) }
        if showsDisks, vis(diskRect) { drawDisks(label: label) }
        if showEyes, vis(eyesRect) { drawEyes(); drawLashes(); drawEyepatch(); drawSantaHat() }
    }

    /// The Santa hat: a sliver of red crown above the brim where the bar has room, the red tail over and down beside
    /// the last eye to its pom, and the fluffy white brim across the top of the eyes.
    private func drawSantaHat() {
        guard let s = santaParts(), let first = eyeRects.first, let last = eyeRects.last else { return }
        let lift = min(eyeFace.lift, bounds.height - first.maxY)
        let brim = s.brim.offsetBy(dx: 0, dy: lift), pivot = NSPoint(x: s.pivot.x, y: s.pivot.y + lift)
        let top = brim.maxY, ceilY = bounds.height
        let red = NSColor(srgbRed: 0.83, green: 0.07, blue: 0.10, alpha: 1), dark = NSColor(srgbRed: 0.45, green: 0.02, blue: 0.05, alpha: 1)
        let edge = NSColor(white: 0.35, alpha: 0.55)
        // the crown: what shows of it over the brim
        if top < ceilY - 0.75 {
            let crown = NSBezierPath()
            crown.move(to: NSPoint(x: brim.minX + 1, y: top - 1))
            crown.curve(to: NSPoint(x: brim.maxX - 0.5, y: top - 1),
                        controlPoint1: NSPoint(x: brim.minX + brim.width * 0.2, y: top + (ceilY - top) * 2.2),
                        controlPoint2: NSPoint(x: brim.maxX - brim.width * 0.1, y: top + (ceilY - top) * 2.0))
            crown.close()
            red.setFill(); crown.fill()
        }
        // the tail: from the crown, over the end of the brim and down to the pom, wherever it has swung to
        let a = max(Self.santaSwingRange.lowerBound, min(Self.santaSwingRange.upperBound, santaSwing))
        let c = NSPoint(x: pivot.x + s.length * sin(a), y: pivot.y - s.length * cos(a))
        let tail = NSBezierPath()
        tail.move(to: NSPoint(x: last.midX + last.width * 0.15, y: top - 0.8))
        tail.curve(to: c, controlPoint1: NSPoint(x: pivot.x + 0.5, y: min(top + 0.8, ceilY - 0.6)),
                   controlPoint2: NSPoint(x: pivot.x + (c.x - pivot.x) * 0.4, y: pivot.y + (c.y - pivot.y) * 0.4))
        tail.lineCapStyle = .round; tail.lineJoinStyle = .round
        let tw = max(2, brim.height * 0.62)
        dark.setStroke(); tail.lineWidth = tw + 0.8; tail.stroke()
        red.setStroke(); tail.lineWidth = tw; tail.stroke()
        // the brim: a row of puffs
        let d = brim.height + 0.6, n = max(3, Int((brim.width / (brim.height * 0.8)).rounded()))
        let puffs = NSBezierPath()
        for k in 0..<n {
            let cx = brim.minX + d / 2 + (brim.width - d) * CGFloat(k) / CGFloat(n - 1)
            puffs.appendOval(in: NSRect(x: cx - d / 2, y: brim.midY - d / 2 + (k % 2 == 0 ? 0 : 0.35), width: d, height: d))
        }
        puffs.windingRule = .nonZero
        edge.setStroke(); puffs.lineWidth = 1; puffs.stroke()
        NSGraphicsContext.saveGraphicsState()
        puffs.addClip()
        NSGradient(starting: .white, ending: NSColor(white: 0.84, alpha: 1))?.draw(in: brim.insetBy(dx: -1, dy: -1), angle: -90)
        NSGraphicsContext.restoreGraphicsState()
        // the pom
        let pom = NSBezierPath(ovalIn: NSRect(x: c.x - s.pom, y: c.y - s.pom, width: s.pom * 2, height: s.pom * 2))
        edge.setStroke(); pom.lineWidth = 1; pom.stroke()
        NSGradient(starting: .white, ending: NSColor(white: 0.82, alpha: 1))?.draw(in: pom, angle: -90)
    }

    private func drawEyes() {
        let patched = pirate && eyeRects.count > 1 ? 0 : -1   // pirate: patch over the left eye
        let face = eyeFace
        for (i, r0) in eyeRects.enumerated() {
            if i == patched { continue }
            let r = r0.offsetBy(dx: 0, dy: min(face.lift, bounds.height - r0.maxY))
            let eye = NSBezierPath(ovalIn: r.insetBy(dx: 0.5, dy: 0.5))
            if face.smile && !eyesClosed {
                // happy: closed, arched eyes
                NSGradient(starting: .white, ending: NSColor(white: 0.86, alpha: 1))?.draw(in: eye, angle: -90)
                let arc = NSBezierPath()
                arc.move(to: NSPoint(x: r.minX + 2, y: r.midY - r.height * 0.08))
                arc.curve(to: NSPoint(x: r.maxX - 2, y: r.midY - r.height * 0.08),
                          controlPoint1: NSPoint(x: r.minX + r.width * 0.3, y: r.midY + r.height * 0.3),
                          controlPoint2: NSPoint(x: r.maxX - r.width * 0.3, y: r.midY + r.height * 0.3))
                arc.lineWidth = max(1.4, r.width * 0.13)
                arc.lineCapStyle = .round
                NSColor.black.setStroke()
                arc.stroke()
            } else if eyesClosed {
                NSColor(white: 0.85, alpha: 1).setFill()
                eye.fill()
                let lid = NSBezierPath()
                lid.move(to: NSPoint(x: r.minX + 1.5, y: r.midY))
                lid.curve(to: NSPoint(x: r.maxX - 1.5, y: r.midY),
                          controlPoint1: NSPoint(x: r.minX + r.width * 0.3, y: r.midY - r.height * 0.18),
                          controlPoint2: NSPoint(x: r.maxX - r.width * 0.3, y: r.midY - r.height * 0.18))
                lid.lineWidth = 1.2
                NSColor.black.setStroke()
                lid.stroke()
            } else {
                // white of the eye with a soft shade toward the bottom (pinkish when bloodshot)
                if bloodshot {
                    NSGradient(starting: NSColor(srgbRed: 1, green: 0.95, blue: 0.94, alpha: 1),
                               ending: NSColor(srgbRed: 0.98, green: 0.72, blue: 0.72, alpha: 1))?.draw(in: eye, angle: -90)
                    drawVeins(in: r, clip: eye, seed: i)
                } else {
                    NSGradient(starting: .white, ending: NSColor(white: 0.82, alpha: 1))?.draw(in: eye, angle: -90)
                }
                let pr = pupilRadius * face.pupilScale
                func pupil(at c: NSPoint, squash: CGFloat = 1) {
                    if face.symbol == 1 {
                        // a heart
                        let s = pr * 1.25
                        let h = NSBezierPath()
                        h.move(to: NSPoint(x: c.x, y: c.y - s))
                        h.curve(to: NSPoint(x: c.x - s, y: c.y + s * 0.25), controlPoint1: NSPoint(x: c.x - s * 0.5, y: c.y - s * 0.55), controlPoint2: NSPoint(x: c.x - s, y: c.y - s * 0.15))
                        h.curve(to: NSPoint(x: c.x, y: c.y + s * 0.45), controlPoint1: NSPoint(x: c.x - s, y: c.y + s * 0.95), controlPoint2: NSPoint(x: c.x - s * 0.15, y: c.y + s * 0.95))
                        h.curve(to: NSPoint(x: c.x + s, y: c.y + s * 0.25), controlPoint1: NSPoint(x: c.x + s * 0.15, y: c.y + s * 0.95), controlPoint2: NSPoint(x: c.x + s, y: c.y + s * 0.95))
                        h.curve(to: NSPoint(x: c.x, y: c.y - s), controlPoint1: NSPoint(x: c.x + s, y: c.y - s * 0.15), controlPoint2: NSPoint(x: c.x + s * 0.5, y: c.y - s * 0.55))
                        NSColor(srgbRed: 0.93, green: 0.11, blue: 0.24, alpha: 1).setFill()
                        h.fill()
                        return
                    }
                    if face.symbol == 2 {
                        let f = NSFont.systemFont(ofSize: pr * 3.2, weight: .heavy)
                        let t = NSAttributedString(string: "$", attributes: [.font: f, .foregroundColor: NSColor(srgbRed: 0.1, green: 0.55, blue: 0.16, alpha: 1)])
                        let sz = t.size()
                        t.draw(at: NSPoint(x: c.x - sz.width / 2, y: c.y - sz.height / 2))
                        return
                    }
                    let w = pr * 2 * squash
                    NSColor.black.setFill()
                    NSBezierPath(ovalIn: NSRect(x: c.x - w / 2, y: c.y - pr, width: w, height: pr * 2)).fill()
                    NSColor.white.withAlphaComponent(0.9 * squash).setFill()
                    let g = max(pr * 0.35, 0.8)
                    NSBezierPath(ovalIn: NSRect(x: c.x - pr * 0.45 * squash, y: c.y + pr * 0.15, width: g * squash, height: g)).fill()
                }
                if let wheel = wheelAngle {
                    // four pupils on a wheel turning about a vertical axis through the middle of both eyes: the ones
                    // on the near side show through the whites and slide from one eye into the other
                    NSGraphicsContext.saveGraphicsState()
                    eye.addClip()
                    let span = eyesRect.width / 2 + 1
                    for k in 0..<4 {
                        let a = wheel + CGFloat(k) * .pi / 2
                        let depth = cos(a)
                        guard depth > 0 else { continue }      // round the back of the wheel
                        let x = eyesRect.midX + span * sin(a)
                        pupil(at: NSPoint(x: x, y: r.midY - pr * 0.15), squash: max(0.35, depth))
                    }
                    NSGraphicsContext.restoreGraphicsState()
                } else {
                    let off = i < pupilOffsets.count ? pupilOffsets[i] : .zero
                    pupil(at: face.symbol != 0 ? NSPoint(x: r.midX, y: r.midY) : NSPoint(x: r.midX + off.x, y: r.midY + off.y))
                }
                // a one-eye squint (skeptical) closes this eye's lids further than the mood's own
                let sq: CGFloat = eyeRects.count > 1 ? (i == 0 ? face.squintL : face.squintR) : max(face.squintL, face.squintR)
                let lt = max(face.lidTop, sq * 0.62), lb = max(face.lidBottom, sq * 0.42)
                if lt > 0.01 || lb > 0.01 {
                    // lids: the upper one can slant (toward the middle when angry, toward the outside when sad)
                    NSGraphicsContext.saveGraphicsState()
                    eye.addClip()
                    let lidFill = NSColor(white: bloodshot ? 0.74 : 0.78, alpha: 1)
                    if lt > 0.01 {
                        // which side of this eye faces the other eye
                        let innerIsRight = eyeRects.count > 1 ? i == 0 : true
                        let slant = eyeRects.count > 1 ? face.slant : 0
                        let inner = max(0, lt + slant), outer = max(0, lt - slant * 0.6)
                        let yL = r.maxY - r.height * (innerIsRight ? outer : inner)
                        let yR = r.maxY - r.height * (innerIsRight ? inner : outer)
                        let lid = NSBezierPath()
                        lid.move(to: NSPoint(x: r.minX, y: r.maxY + 1)); lid.line(to: NSPoint(x: r.maxX, y: r.maxY + 1))
                        lid.line(to: NSPoint(x: r.maxX, y: yR)); lid.line(to: NSPoint(x: r.minX, y: yL)); lid.close()
                        lidFill.setFill(); lid.fill()
                        let edge = NSBezierPath()
                        edge.move(to: NSPoint(x: r.minX, y: yL)); edge.line(to: NSPoint(x: r.maxX, y: yR))
                        edge.lineWidth = abs(slant) > 0.05 ? 1.5 : 1
                        NSColor.black.setStroke(); edge.stroke()
                    }
                    if lb > 0.01 {
                        let y = r.minY + r.height * lb
                        lidFill.setFill()
                        NSBezierPath(rect: NSRect(x: r.minX, y: r.minY - 1, width: r.width, height: y - r.minY + 1)).fill()
                        let edge = NSBezierPath()
                        edge.move(to: NSPoint(x: r.minX, y: y)); edge.line(to: NSPoint(x: r.maxX, y: y))
                        edge.lineWidth = 1
                        NSColor.black.setStroke(); edge.stroke()
                    }
                    NSGraphicsContext.restoreGraphicsState()
                }
            }
            (bloodshot && !eyesClosed ? NSColor(srgbRed: 0.6, green: 0.05, blue: 0.08, alpha: 1)
                                      : NSColor.black.withAlphaComponent(0.85)).setStroke()
            eye.lineWidth = 1
            eye.stroke()
        }
        if face.sweat >= 0, let r = eyeRects.last {
            // a sweat drop sliding down beside the eye
            let w = max(2.6, r.width * 0.26), hgt = w * 1.5
            let x = r.maxX - w * 0.55, y = r.maxY - hgt * 0.6 - face.sweat * r.height * 0.45
            let d = NSBezierPath()
            d.move(to: NSPoint(x: x + w / 2, y: y + hgt))
            d.curve(to: NSPoint(x: x + w / 2, y: y), controlPoint1: NSPoint(x: x + w * 1.25, y: y + hgt * 0.35), controlPoint2: NSPoint(x: x + w, y: y))
            d.curve(to: NSPoint(x: x + w / 2, y: y + hgt), controlPoint1: NSPoint(x: x, y: y), controlPoint2: NSPoint(x: x - w * 0.25, y: y + hgt * 0.35))
            NSColor(srgbRed: 0.35, green: 0.72, blue: 1, alpha: CGFloat(1 - max(0, face.sweat - 0.7) / 0.3)).setFill()
            d.fill()
            NSColor(srgbRed: 0.1, green: 0.35, blue: 0.75, alpha: 0.8).setStroke()
            d.lineWidth = 0.5
            d.stroke()
        }
    }

    /// Eyelashes fanning off each eye's outer corner. They ride on the upper lid: lower with a drooping lid, sweep
    /// down on a blink. Natural is three short ones; fake is five long curled ones on a heavier liner.
    private func drawLashes() {
        guard lashes > 0 else { return }
        let fake = lashes == 2
        let patched = pirate && eyeRects.count > 1 ? 0 : -1
        let face = eyeFace
        NSColor.labelColor.setStroke()
        for (i, r0) in eyeRects.enumerated() {
            if i == patched { continue }
            let r = r0.offsetBy(dx: 0, dy: min(face.lift, bounds.height - r0.maxY))
            let rx = Double(r.width) / 2 - 0.5, ry = Double(r.height) / 2 - 0.5
            let cx = Double(r.midX), cy = Double(r.midY)
            let sides: [Double] = eyeRects.count > 1 ? [i == 0 ? -1 : 1] : [-1, 1]
            let sq = Double(eyeRects.count > 1 ? (i == 0 ? face.squintL : face.squintR) : max(face.squintL, face.squintR))
            let top = max(Double(face.lidTop), sq * 0.62)
            let slant = eyeRects.count > 1 ? Double(face.slant) : 0
            let lid = top > 0.01 ? max(0, top - slant * 0.6) : 0        // how far the lid is down at the outer corner
            // where the lashes root, in degrees round the rim from the top toward the outer side
            var lo: Double, hi: Double, curl: Double, tilt = 0.0
            var n = fake ? 5 : 3, liner = fake
            if eyesClosed { lo = 100; hi = 142; curl = -0.4; n = 3; liner = false }
            else if face.smile { lo = 72; hi = 104; curl = 0.35; n = 3; liner = false }
            else if lid > 0.02 {
                let tc = Foundation.acos(max(-0.99, min(0.99, 1 - 2 * lid))) * 180 / Double.pi
                // they stay put until the lid comes down to them, then ride it
                hi = max(tc, fake ? 90 : 80); lo = hi - (fake ? 64 : 40); curl = fake ? 0.45 : 0.4; tilt = -30 * lid
            } else { lo = fake ? 26 : 40; hi = fake ? 90 : 80; curl = fake ? 0.45 : 0.4 }
            let length = rx * (fake ? 0.8 : 0.42)
            for side in sides {
                func rim(_ deg: Double, _ k: Double = 1) -> NSPoint {
                    let a = deg * Double.pi / 180
                    return NSPoint(x: cx + side * Foundation.sin(a) * rx * k, y: cy + Foundation.cos(a) * ry * k)
                }
                if liner {
                    let p = NSBezierPath()
                    for s in 0...12 {
                        let pt = rim(lo - 8 + (hi - lo + 12) * Double(s) / 12, 1.04)
                        if s == 0 { p.move(to: pt) } else { p.line(to: pt) }
                    }
                    p.lineWidth = CGFloat(max(1.0, rx * 0.15)); p.lineCapStyle = .round; p.lineJoinStyle = .round
                    p.stroke()
                }
                for k in 0..<n {
                    let deg = lo + (hi - lo) * Double(k) / Double(n - 1)
                    let root = rim(deg)
                    let dir = (90 - deg + tilt) * Double.pi / 180
                    let p = NSBezierPath()
                    p.move(to: root)
                    for s in 1...8 {
                        let t = Double(s) / 8, a = dir + curl * t
                        p.line(to: NSPoint(x: Double(root.x) + side * Foundation.cos(a) * length * t, y: Double(root.y) + Foundation.sin(a) * length * t))
                    }
                    p.lineWidth = CGFloat(fake ? max(0.9, rx * 0.16) : max(0.7, rx * 0.11))
                    p.lineCapStyle = .round; p.lineJoinStyle = .round
                    p.stroke()
                }
            }
        }
    }

    /// Black eyepatch over the left eye, with its strap running up and across.
    private func drawEyepatch() {
        guard pirate, eyeRects.count > 1 else { return }
        let r = eyeRects[0]
        let other = eyeRects[eyeRects.count - 1]
        let strap = NSBezierPath()
        // strap: from the far left edge, over the patch, and up past the other eye
        strap.move(to: NSPoint(x: r.minX - 2, y: r.minY + r.height * 0.15))
        strap.line(to: NSPoint(x: r.midX, y: r.midY))
        strap.curve(to: NSPoint(x: other.maxX + 2, y: other.maxY + 1),
                    controlPoint1: NSPoint(x: r.maxX + 1, y: r.maxY - 1),
                    controlPoint2: NSPoint(x: other.midX, y: other.maxY + 1))
        strap.lineWidth = max(1, r.width * 0.1)
        strap.lineCapStyle = .round
        NSColor.black.setStroke()
        strap.stroke()

        let patch = NSBezierPath(ovalIn: r.insetBy(dx: -0.5, dy: r.height * 0.06))
        NSGradient(starting: NSColor(white: 0.22, alpha: 1), ending: NSColor(white: 0.02, alpha: 1))?.draw(in: patch, angle: -90)
        NSColor(white: 0.55, alpha: 0.6).setStroke()
        patch.lineWidth = 0.6
        patch.stroke()
    }

    /// Thin red veins creeping in from the rim toward the iris.
    private func drawVeins(in r: NSRect, clip: NSBezierPath, seed: Int) {
        NSGraphicsContext.saveGraphicsState()
        clip.addClip()
        let red = NSColor(srgbRed: 0.85, green: 0.07, blue: 0.10, alpha: 0.85)
        red.setStroke()
        // Fixed angles per eye so the veins don't flicker between frames.
        let angles: [CGFloat] = seed % 2 == 0 ? [0.25, 1.9, 3.3, 4.6, 5.6] : [0.9, 2.6, 3.9, 5.0, 6.0]
        let c = NSPoint(x: r.midX, y: r.midY)
        for (k, a) in angles.enumerated() {
            let edge = NSPoint(x: c.x + cos(a) * r.width / 2, y: c.y + sin(a) * r.height / 2)
            let inner = NSPoint(x: c.x + cos(a) * r.width * 0.17, y: c.y + sin(a) * r.height * 0.17)
            let wiggle: CGFloat = (k % 2 == 0 ? 1 : -1) * r.width * 0.12
            let v = NSBezierPath()
            v.move(to: edge)
            v.curve(to: inner,
                    controlPoint1: NSPoint(x: (edge.x * 2 + inner.x) / 3 - sin(a) * wiggle, y: (edge.y * 2 + inner.y) / 3 + cos(a) * wiggle),
                    controlPoint2: NSPoint(x: (edge.x + inner.x * 2) / 3 + sin(a) * wiggle, y: (edge.y + inner.y * 2) / 3 - cos(a) * wiggle))
            v.lineWidth = 0.6
            v.stroke()
            // a small fork on alternate veins
            if k % 2 == 0 {
                let mid = NSPoint(x: (edge.x + inner.x) / 2, y: (edge.y + inner.y) / 2)
                let f = NSBezierPath()
                f.move(to: mid)
                f.line(to: NSPoint(x: mid.x + cos(a + 0.9) * r.width * 0.14, y: mid.y + sin(a + 0.9) * r.height * 0.14))
                f.lineWidth = 0.45
                f.stroke()
            }
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    /// Shown when every piece is switched off: BoostBar's bolt with its two googly eyes (the app icon, simplified to the
    /// menu bar's one colour so it reads at 16 points).
    private func drawIdleIcon(x: CGFloat, h: CGFloat, label: NSColor) {
        let side: CGFloat = 16
        let img = NSImage(size: NSSize(width: side, height: side), flipped: false) { _ in
            guard let cg = NSGraphicsContext.current?.cgContext else { return false }
            label.setFill()
            label.setStroke()
            // the bolt, top right to the tip at the bottom
            let bolt = NSBezierPath()
            let pts: [NSPoint] = [NSPoint(x: 8.6, y: 16), NSPoint(x: 3.4, y: 7), NSPoint(x: 7.9, y: 7), NSPoint(x: 5.6, y: 0),
                                  NSPoint(x: 13.6, y: 9.8), NSPoint(x: 9.9, y: 9.8), NSPoint(x: 13.2, y: 16)]
            bolt.move(to: pts[0])
            for p in pts.dropFirst() { bolt.line(to: p) }
            bolt.close()
            bolt.fill()
            // the eyes: cut a hole for each, then a ring and a pupil looking up and right
            let eyes = [NSPoint(x: 4.6, y: 12.4), NSPoint(x: 11.0, y: 12.8)], r: CGFloat = 2.9
            cg.saveGState()
            cg.setBlendMode(.clear)
            for c in eyes { NSBezierPath(ovalIn: NSRect(x: c.x - r - 0.7, y: c.y - r - 0.7, width: 2 * r + 1.4, height: 2 * r + 1.4)).fill() }
            cg.restoreGState()
            for c in eyes {
                let ring = NSBezierPath(ovalIn: NSRect(x: c.x - r + 0.5, y: c.y - r + 0.5, width: 2 * r - 1, height: 2 * r - 1))
                ring.lineWidth = 1
                ring.stroke()
                NSBezierPath(ovalIn: NSRect(x: c.x - 0.6, y: c.y - 0.6, width: 2, height: 2)).fill()
            }
            return true
        }
        img.draw(in: NSRect(x: x + (Self.iconWidth - side) / 2, y: (h - side) / 2, width: side, height: side))
    }

    /// The battery readout is exactly as wide as what it shows right now ("8.4W" over "OUT", "42W" over "IN", …).
    private var batteryTextWidth: CGFloat {
        guard let b = battery else { return Self.batteryWidth }
        let top = b.direction == .idle ? (b.externalConnected ? (b.systemWatts.map(BatteryMonitor.formatWatts) ?? "0.0W") : "0.0W")
                                       : BatteryMonitor.formatWatts(b.watts)
        let bottom = b.direction == .charging ? "IN" : b.direction == .discharging ? "OUT" : (b.externalConnected ? "AC" : "IDLE")
        // A slot as wide as "8.8W" and "OUT" at least: crossing 10 W ("9.9W" to "10W") or swapping IN and OUT used
        // to change the bar's width by a few points, and every change makes macOS lay out the menu bar again.
        let w = max(Self.textWidth(top, Self.batteryFont), Self.textWidth(bottom, Self.batterySmallFont),
                    Self.textWidth("8.8W", Self.batteryFont), Self.textWidth("OUT", Self.batterySmallFont))
        return ceil(w) + 1
    }

    // MARK: CPU

    private static func cpuBarPitch(_ cores: Int) -> CGFloat { cores > 12 ? 2 : cores > 8 ? 3 : 4 }

    /// Is the menu bar light (dark text) right now? It follows the wallpaper, not just Light/Dark mode.
    private var barIsLight: Bool { effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) != .darkAqua }
    /// What a meter is drawn against: the bar, or its plate once that is strong enough to take over.
    private func onLight(_ p: Plate) -> Bool { p.level > 0.35 ? true : p.level < -0.35 ? false : barIsLight }
    private func ink(_ p: Plate) -> NSColor {
        let light = onLight(p)
        return light == barIsLight ? .labelColor : (light ? NSColor(white: 0.1, alpha: 1) : NSColor(white: 0.95, alpha: 1))
    }

    /// Boost-gauge colours: green, lime, yellow, orange, red — as on the X1 sim's loading gauge. On a light
    /// background they're deepened so the yellow and lime still read against white.
    private func boostColor(_ x: Double, onLight: Bool) -> NSColor {
        let stops: [(Double, [Double])] = [(0, [62, 220, 64]), (0.28, [196, 236, 34]), (0.45, [250, 214, 20]),
                                           (0.66, [250, 128, 22]), (0.82, [236, 34, 40]), (1, [236, 30, 42])]
        var i = 1
        while i < stops.count - 1 && stops[i].0 < x { i += 1 }
        let (a, ca) = stops[i - 1], (b, cb) = stops[i]
        let k = min(1, max(0, (x - a) / (b - a)))
        var c = (0..<3).map { (ca[$0] + (cb[$0] - ca[$0]) * k) / 255 }
        if onLight { c = [c[0] * 0.80, c[1] * 0.66, c[2] * 0.62] }
        return NSColor(srgbRed: c[0], green: c[1], blue: c[2], alpha: 1)
    }

    /// The plate's colour: black or white at the slider's strength, or — with a tint — that colour deepened on the
    /// dark side and paled on the light side, so whatever is picked the meter on it stays readable.
    private func plateColor(_ p: Plate) -> NSColor {
        let dark = p.level < 0, strength = CGFloat(min(1, abs(p.level)))
        guard let tint = p.tint?.usingColorSpace(.sRGB) else {
            return (dark ? NSColor.black : NSColor.white).withAlphaComponent(strength * 0.7)
        }
        let mixed = tint.blended(withFraction: dark ? 0.5 : 0.7, of: dark ? .black : .white) ?? tint
        return mixed.withAlphaComponent(min(1, strength * 0.7 + 0.2))
    }

    /// The rounded plate every chart-style meter sits on (network graph, CPU bars, GPU chart).
    private func fillPlate(_ p: Plate, around g: NSRect) {
        guard p.level != 0 else { return }
        plateColor(p).setFill()
        NSBezierPath(roundedRect: g.insetBy(dx: -1.5, dy: -1.5), xRadius: 3, yRadius: 3).fill()
    }

    /// The tiny half-round boost gauge: a crescent that thickens toward full boost, cut by gaps, lit up to the
    /// needle and dim beyond it; the needle and hub take the menu bar's text colour.
    private func drawGauge(in r: NSRect, value: Double, plate: Plate, name: String) {
        let x = min(1, max(0, value))
        let light = onLight(plate), meterInk = ink(plate)
        let c = NSPoint(x: r.midX, y: r.midY - 5.5)
        let R = min(r.width / 2 - 0.5, r.height - 8)
        if plate.level != 0 {
            // a dome: round over the top of the dial, with a short rounded foot under the needle's hub
            let pr = R + 1.6, foot: CGFloat = 3.4
            let dome = NSBezierPath()
            dome.move(to: NSPoint(x: c.x - pr, y: c.y))
            dome.appendArc(withCenter: c, radius: pr, startAngle: 180, endAngle: 0, clockwise: true)
            dome.line(to: NSPoint(x: c.x + pr, y: c.y - foot + 2))
            dome.appendArc(withCenter: NSPoint(x: c.x + pr - 2, y: c.y - foot + 2), radius: 2, startAngle: 0, endAngle: 270, clockwise: true)
            dome.line(to: NSPoint(x: c.x - pr + 2, y: c.y - foot))
            dome.appendArc(withCenter: NSPoint(x: c.x - pr + 2, y: c.y - foot + 2), radius: 2, startAngle: 270, endAngle: 180, clockwise: true)
            dome.close()
            plateColor(plate).setFill()
            dome.fill()
        }
        // from 9 o'clock over the top to 3 o'clock
        func ang(_ t: Double) -> CGFloat { CGFloat(180 - 180 * t) }
        let gaps = [0.16, 0.36, 0.56, 0.74, 0.88]
        let n = 60
        for i in 0..<n {
            let t0 = Double(i) / Double(n), t1 = Double(i + 1) / Double(n), tm = (t0 + t1) / 2
            if gaps.contains(where: { abs(tm - $0) < 0.02 }) { continue }
            let w = 1.6 + 3.4 * CGFloat(pow(tm, 1.35))
            let p = NSBezierPath()
            p.appendArc(withCenter: c, radius: R, startAngle: ang(t0), endAngle: ang(t1) - 0.6, clockwise: true)
            p.appendArc(withCenter: c, radius: R - w, startAngle: ang(t1) - 0.6, endAngle: ang(t0), clockwise: false)
            p.close()
            if tm <= x + 0.002 { boostColor(tm, onLight: light).setFill() } else { meterInk.withAlphaComponent(light ? 0.2 : 0.24).setFill() }
            p.fill()
        }
        if gaugeLabels {
            // what the dial reads: under the arc and behind the needle, in the unlit arc's ink
            let para = NSMutableParagraphStyle()
            para.alignment = .center
            NSAttributedString(string: String(name.prefix(3)), attributes: [
                .font: NSFont.systemFont(ofSize: 5.2, weight: .heavy), .kern: 0.2,
                .foregroundColor: meterInk.withAlphaComponent(light ? 0.2 : 0.24), .paragraphStyle: para,   // as the unlit arc
            ]).draw(in: NSRect(x: c.x - R, y: c.y - 1.6, width: R * 2, height: 8))     // low, just above the hub
        }
        // needle
        let a = ang(x) * .pi / 180
        let len = R - 1.5
        let tip = NSPoint(x: c.x + cos(a) * len, y: c.y + sin(a) * len)
        let side = NSPoint(x: -sin(a) * 1.1, y: cos(a) * 1.1)
        let needle = NSBezierPath()
        needle.move(to: NSPoint(x: c.x + side.x, y: c.y + side.y))
        needle.line(to: tip)
        needle.line(to: NSPoint(x: c.x - side.x, y: c.y - side.y))
        needle.close()
        meterInk.setFill()
        needle.fill()
        NSBezierPath(ovalIn: NSRect(x: c.x - 1.8, y: c.y - 1.8, width: 3.6, height: 3.6)).fill()
    }

    /// One slim bar in the boost colours (the GPU's single-bar style), the same size as the memory meter's.
    private func drawSingleBar(in r: NSRect, value: Double, plate: Plate, color: NSColor?) {
        let light = onLight(plate), meterInk = ink(plate)
        let g = NSRect(x: r.minX + 0.5, y: 3, width: r.width - 1, height: r.height - 6)
        fillPlate(plate, around: g)
        meterInk.withAlphaComponent(0.14).setFill()
        NSBezierPath(rect: g).fill()
        let v = min(1, max(0, value))
        (color ?? boostColor(v, onLight: light)).setFill()
        NSBezierPath(rect: NSRect(x: g.minX, y: g.minY, width: g.width, height: max(1, g.height * CGFloat(v)))).fill()
    }

    /// One slim vertical bar per core, like TMOG's CPU meter.
    private func drawCPUBars(in r: NSRect, label: NSColor) {
        let cores = cpuCores.isEmpty ? [cpu] : cpuCores
        let pitch = Self.cpuBarPitch(cores.count)
        let light = onLight(cpuPlate), meterInk = ink(cpuPlate)
        let g = NSRect(x: r.minX, y: 3, width: r.width, height: r.height - 6)
        fillPlate(cpuPlate, around: g)
        for (i, v) in cores.enumerated() {
            let slot = NSRect(x: g.minX + CGFloat(i) * pitch + 0.5, y: g.minY, width: pitch - 1, height: g.height)
            meterInk.withAlphaComponent(0.14).setFill()
            NSBezierPath(rect: slot).fill()
            let hgt = max(1, slot.height * CGFloat(min(1, max(0, v))))
            boostColor(v, onLight: light).setFill()
            NSBezierPath(rect: NSRect(x: slot.minX, y: slot.minY, width: slot.width, height: hgt)).fill()
            if i < cpuPeaks.count, cpuPeaks[i] > v + 0.03 {
                // the peak-hold cap: a thin line left at the top of the last surge
                let py = slot.minY + slot.height * CGFloat(min(1, cpuPeaks[i]))
                meterInk.withAlphaComponent(0.9).setFill()
                NSBezierPath(rect: NSRect(x: slot.minX, y: min(slot.maxY, py) - 1, width: slot.width, height: 1)).fill()
            }
        }
    }

    // MARK: GPU

    /// Amber for the GPU's load, teal for its memory — deepened on a light background, like the boost colours.
    static let gpuColor = NSColor(srgbRed: 0.98, green: 0.70, blue: 0.16, alpha: 1)
    static let gpuMemoryColor = NSColor(srgbRed: 0.36, green: 0.79, blue: 0.65, alpha: 1)

    /// As wide as the CPU's spectrum analyzer on this Mac, so the two plates match.
    private var gpuChartWidth: CGFloat {
        let n = cpuCores.isEmpty ? ProcessInfo.processInfo.activeProcessorCount : cpuCores.count
        return max(24, CGFloat(n) * Self.cpuBarPitch(n) + 1)
    }

    /// The CPU meter's twin: a scrolling chart of the last half minute of GPU load, and — one bar's gap to its
    /// right, the same spacing as the CPU's bars — a slim strip that fills with the memory the GPU has in use.
    private func drawGPUChart(in r: NSRect) {
        let light = onLight(gpuPlate), meterInk = ink(gpuPlate)
        let gpuInk = light ? NSColor(srgbRed: 0.76, green: 0.45, blue: 0.04, alpha: 1) : Self.gpuColor
        let memInk = light ? NSColor(srgbRed: 0.06, green: 0.50, blue: 0.40, alpha: 1) : Self.gpuMemoryColor
        let g = NSRect(x: r.minX, y: 3, width: r.width, height: r.height - 6)
        fillPlate(gpuPlate, around: g)
        let n = cpuCores.isEmpty ? ProcessInfo.processInfo.activeProcessorCount : cpuCores.count
        let stripW = max(2, Self.cpuBarPitch(n) - 1)
        let right = g.maxX - 1.5                                    // where the CPU's last bar ends
        let strip = NSRect(x: right - stripW, y: g.minY, width: stripW, height: g.height)
        let chart = NSRect(x: g.minX + 0.5, y: g.minY, width: strip.minX - 1 - (g.minX + 0.5), height: g.height)
        meterInk.withAlphaComponent(0.14).setFill()
        NSBezierPath(rect: chart).fill()
        NSBezierPath(rect: strip).fill()
        let count = Self.gpuGraphPoints
        var vals = Array(gpu.suffix(count))
        if vals.count < count { vals = Array(repeating: 0, count: count - vals.count) + vals }
        let step = chart.width / CGFloat(count - 1)
        let pts = vals.enumerated().map { i, v in
            NSPoint(x: chart.minX + CGFloat(i) * step, y: chart.minY + (chart.height - 1) * CGFloat(min(1, max(0, v))) + 0.5)
        }
        let area = NSBezierPath()
        area.move(to: NSPoint(x: chart.minX, y: chart.minY))
        pts.forEach { area.line(to: $0) }
        area.line(to: NSPoint(x: chart.maxX, y: chart.minY))
        area.close()
        gpuInk.withAlphaComponent(0.45).setFill()
        area.fill()
        let line = NSBezierPath()
        line.move(to: pts[0])
        pts.dropFirst().forEach { line.line(to: $0) }
        line.lineWidth = 1
        line.lineJoinStyle = .round
        gpuInk.setStroke()
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: chart).addClip()
        line.stroke()
        NSGraphicsContext.restoreGraphicsState()
        let m = CGFloat(min(1, max(0, gpuMemory)))
        if m > 0 {
            memInk.setFill()
            NSBezierPath(rect: NSRect(x: strip.minX, y: strip.minY, width: strip.width, height: max(1, strip.height * m))).fill()
        }
    }

    // MARK: Memory

    /// Green / yellow / red, like Activity Monitor's memory-pressure graph; deepened on a light background.
    func pressureColor(_ level: Int, onLight light: Bool) -> NSColor {
        switch level {
        case 4...: return light ? NSColor(srgbRed: 0.80, green: 0.12, blue: 0.14, alpha: 1) : NSColor(srgbRed: 0.98, green: 0.26, blue: 0.24, alpha: 1)
        case 2...3: return light ? NSColor(srgbRed: 0.78, green: 0.56, blue: 0.02, alpha: 1) : NSColor(srgbRed: 0.99, green: 0.80, blue: 0.16, alpha: 1)
        default: return light ? NSColor(srgbRed: 0.12, green: 0.58, blue: 0.22, alpha: 1) : NSColor(srgbRed: 0.33, green: 0.86, blue: 0.40, alpha: 1)
        }
    }
    static let swapColor = NSColor(srgbRed: 0.72, green: 0.52, blue: 0.98, alpha: 1)

    /// The GPU chart's twin: memory in use over the last half minute, coloured by pressure, with swap beside it.
    private func drawMemoryChart(in r: NSRect) {
        let light = onLight(memPlate), meterInk = ink(memPlate)
        let fill = pressureColor(memoryPressure, onLight: light)
        let swapInk = light ? NSColor(srgbRed: 0.45, green: 0.25, blue: 0.80, alpha: 1) : Self.swapColor
        let g = NSRect(x: r.minX, y: 3, width: r.width, height: r.height - 6)
        fillPlate(memPlate, around: g)
        let n = cpuCores.isEmpty ? ProcessInfo.processInfo.activeProcessorCount : cpuCores.count
        let stripW = max(2, Self.cpuBarPitch(n) - 1)
        let strip = NSRect(x: g.maxX - 1.5 - stripW, y: g.minY, width: stripW, height: g.height)
        let chart = NSRect(x: g.minX + 0.5, y: g.minY, width: strip.minX - 1 - (g.minX + 0.5), height: g.height)
        meterInk.withAlphaComponent(0.14).setFill()
        NSBezierPath(rect: chart).fill()
        NSBezierPath(rect: strip).fill()
        let count = Self.gpuGraphPoints
        var vals = Array(memory.suffix(count))
        if vals.count < count { vals = Array(repeating: vals.first ?? 0, count: count - vals.count) + vals }
        let step = chart.width / CGFloat(count - 1)
        let pts = vals.enumerated().map { i, v in
            NSPoint(x: chart.minX + CGFloat(i) * step, y: chart.minY + (chart.height - 1) * CGFloat(min(1, max(0, v))) + 0.5)
        }
        let area = NSBezierPath()
        area.move(to: NSPoint(x: chart.minX, y: chart.minY))
        pts.forEach { area.line(to: $0) }
        area.line(to: NSPoint(x: chart.maxX, y: chart.minY))
        area.close()
        fill.withAlphaComponent(0.5).setFill()
        area.fill()
        let line = NSBezierPath()
        line.move(to: pts[0])
        pts.dropFirst().forEach { line.line(to: $0) }
        line.lineWidth = 1
        line.lineJoinStyle = .round
        fill.setStroke()
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: chart).addClip()
        line.stroke()
        NSGraphicsContext.restoreGraphicsState()
        let m = CGFloat(min(1, max(0, memorySwap)))
        if m > 0 {
            swapInk.setFill()
            NSBezierPath(rect: NSRect(x: strip.minX, y: strip.minY, width: strip.width, height: max(1, strip.height * m))).fill()
        }
    }

    /// One slim bar: memory in use, coloured by pressure.
    private func drawMemoryBar(in r: NSRect) {
        let light = onLight(memPlate), meterInk = ink(memPlate)
        let g = NSRect(x: r.minX + 0.5, y: 3, width: r.width - 1, height: r.height - 6)
        fillPlate(memPlate, around: g)
        meterInk.withAlphaComponent(0.14).setFill()
        NSBezierPath(rect: g).fill()
        let v = CGFloat(min(1, max(0, memory.last ?? 0)))
        (memBarColor ?? pressureColor(memoryPressure, onLight: light)).setFill()
        NSBezierPath(rect: NSRect(x: g.minX, y: g.minY, width: g.width, height: max(1, g.height * v))).fill()
    }

    // MARK: Temperature

    /// Label colour up to 70 °C-ish, then warming through amber to red (heat is 0…1 over 70…100 °C).
    private func heatColor(_ x: Double, base: NSColor) -> NSColor {
        if x <= 0 { return base }
        return boostColor(0.45 + 0.55 * min(1, x), onLight: barIsLight)
    }

    private func drawThermal(in r: NSRect, label: NSColor, font: NSFont) {
        var t = r
        let color = heatColor(thermalHeat, base: label)
        if !thermalSpark.isEmpty {
            let s = NSRect(x: r.minX, y: 4, width: Self.sparkWidth, height: r.height - 8)
            label.withAlphaComponent(0.12).setFill()
            NSBezierPath(roundedRect: s.insetBy(dx: -1, dy: -1), xRadius: 2, yRadius: 2).fill()
            let vals = thermalSpark.suffix(30)
            if vals.count > 1 {
                let step = s.width / CGFloat(vals.count - 1)
                let p = NSBezierPath()
                for (i, v) in vals.enumerated() {
                    let pt = NSPoint(x: s.minX + CGFloat(i) * step, y: s.minY + s.height * CGFloat(min(1, max(0, v))))
                    i == 0 ? p.move(to: pt) : p.line(to: pt)
                }
                p.lineWidth = 1
                p.lineJoinStyle = .round
                color.setStroke()
                p.stroke()
            }
            t.origin.x += Self.sparkWidth + 3
            t.size.width -= Self.sparkWidth + 3
        }
        let mid = r.height / 2
        let para = NSMutableParagraphStyle()
        para.alignment = .center
        NSAttributedString(string: thermalTop, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: para])
            .draw(in: NSRect(x: t.minX, y: mid - 0.5, width: t.width, height: 11))
        NSAttributedString(string: thermalBottom, attributes: [.font: NSFont.systemFont(ofSize: 8, weight: .heavy),
                                                               .foregroundColor: label.withAlphaComponent(0.85), .paragraphStyle: para])
            .draw(in: NSRect(x: t.minX, y: mid - 11, width: t.width, height: 11))
    }

    // MARK: Weather

    /// The colour an urgent rung tints the tile, chosen to read on a light or a dark menu bar.
    func weatherColor(_ t: WeatherTint) -> NSColor? {
        let light = barIsLight
        switch t {
        case .plain: return nil
        case .red: return light ? NSColor(srgbRed: 0.82, green: 0.08, blue: 0.1, alpha: 1) : NSColor(srgbRed: 1, green: 0.33, blue: 0.3, alpha: 1)
        case .yellow: return light ? NSColor(srgbRed: 0.72, green: 0.47, blue: 0, alpha: 1) : NSColor(srgbRed: 1, green: 0.84, blue: 0.2, alpha: 1)
        case .amber: return light ? NSColor(srgbRed: 0.8, green: 0.36, blue: 0, alpha: 1) : NSColor(srgbRed: 1, green: 0.62, blue: 0.2, alpha: 1)
        case .blue: return light ? NSColor(srgbRed: 0.05, green: 0.38, blue: 0.85, alpha: 1) : NSColor(srgbRed: 0.45, green: 0.75, blue: 1, alpha: 1)
        }
    }

    /// The paperclip: white while another machine is linked by the network, blue when the only links are Bluetooth,
    /// dim with none, green while a copy from another machine is ready to paste, struck through while paused. With
    /// "Show transfer progress in the menu bar" on, a transfer's bar sits beside it, filling left to right, with the
    /// speed under it.
    ///
    /// December 2026: the first of these shows. Paused: dim, with the slash. The last copy didn't go across: an amber
    /// "!" in the clip's place. A transfer: the dim clip fills from the bottom, green for one coming here and the
    /// bar's ink for one going out. A copy ready to paste: the heavy green clip. Then the link, as before.
    private func drawClip(in r: NSRect, label: NSColor) {
        // the clip's 18-point box has 5 points of air each side: start the ink at the piece's left edge
        let at = NSPoint(x: r.minX - 5, y: (r.height - 18) / 2)
        let light = barIsLight, dim = label.withAlphaComponent(0.45)
        if clipState == "paused" {
            ClipArt.paperclip(at: at, color: dim, slashed: true)
        } else if clipMissed {
            ClipArt.bang(at: at, color: ClipArt.amber(light: light))
        } else if let f = clipFill {
            ClipArt.paperclip(at: at, color: dim, slashed: false)
            ClipArt.ready(at: at, color: f.direction == "send" ? label : ClipArt.green(light: light), upTo: CGFloat(f.fraction))
        } else if clipGlow {
            ClipArt.ready(at: at, color: ClipArt.green(light: light))
        } else {
            let color = clipState != "ready" ? dim
                : clipLink == "bluetooth" ? NSColor(srgbRed: 0.24, green: 0.76, blue: 1, alpha: 1) : label
            ClipArt.paperclip(at: at, color: color, slashed: false)
        }
        guard let b = clipBar else { return }
        let bad = b.state == "failed" || b.state == "cancelled"
        // the bar in the upper half, the speed under it
        let f = NSRect(x: r.minX + 8 + Self.clipBarGap, y: r.midY + 1, width: Self.clipBarWidth, height: 6)
        (bad ? NSColor.systemRed : label.withAlphaComponent(0.6)).setStroke()
        let frame = NSBezierPath(roundedRect: f.insetBy(dx: 0.5, dy: 0.5), xRadius: 2, yRadius: 2)
        frame.lineWidth = 1
        frame.stroke()
        let w = (f.width - 3) * CGFloat(max(0, min(1, b.fraction)))
        if w > 0.5 {
            (bad ? NSColor.systemRed : NSColor.controlAccentColor).setFill()
            NSBezierPath(roundedRect: NSRect(x: f.minX + 1.5, y: f.minY + 1.5, width: w, height: f.height - 3), xRadius: 1, yRadius: 1).fill()
        }
        let speed = Self.clipRateText(b.rate) as NSString
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 7.5, weight: .semibold),
                                                    .foregroundColor: bad ? NSColor.systemRed : label.withAlphaComponent(0.85)]
        let sz = speed.size(withAttributes: attrs)
        speed.draw(at: NSPoint(x: f.midX - sz.width / 2, y: r.midY - 1 - sz.height), withAttributes: attrs)
    }

    /// A transfer's speed, short: "640 kB/s", "12.4 MB/s".
    static func clipRateText(_ bytesPerSecond: Double) -> String {
        let v = max(0, bytesPerSecond)
        if v >= 1_000_000 { return String(format: v >= 100_000_000 ? "%.0f MB/s" : "%.1f MB/s", v / 1_000_000) }
        return String(format: "%.0f kB/s", v / 1000)
    }

    private func drawWeather(in r: NSRect, label: NSColor) {
        let fade: CGFloat = weatherDim ? 0.45 : 1
        let color = (weatherTint ?? label).withAlphaComponent(fade)
        let g = NSRect(x: r.minX, y: 0, width: Self.weatherGlyphWidth, height: r.height)
        if let tinted = symbolBitmap(weatherSymbol, fallback: "cloud.fill", pointSize: 11, weight: .medium, color: color.withAlphaComponent(1)) {
            // keep the glyph inside its column whatever the symbol's shape
            var sz = tinted.size
            let k = min(1, g.width / max(sz.width, 1), (r.height - 4) / max(sz.height, 1))
            sz = NSSize(width: sz.width * k, height: sz.height * k)
            tinted.draw(in: NSRect(x: g.midX - sz.width / 2, y: (r.height - sz.height) / 2, width: sz.width, height: sz.height),
                        from: .zero, operation: .sourceOver, fraction: fade)
        }
        if weatherDot {
            let d = NSRect(x: g.maxX - 4, y: r.height / 2 + 4, width: 4, height: 4)
            NSColor.systemOrange.setFill()
            NSBezierPath(ovalIn: d).fill()
        }
        let t = NSAttributedString(string: weatherText, attributes: [.font: Self.weatherFont, .foregroundColor: color])
        let ts = t.size()
        t.draw(at: NSPoint(x: g.maxX + 2, y: (r.height - ts.height) / 2))
    }

    // MARK: Alerts

    private func drawAlertBadge(in r: NSRect) {
        let d: CGFloat = 9
        let c = NSRect(x: r.midX - d / 2, y: r.midY - d / 2, width: d, height: d)
        NSColor.systemRed.setFill()
        NSBezierPath(ovalIn: c).fill()
        let para = NSMutableParagraphStyle()
        para.alignment = .center
        NSAttributedString(string: "!", attributes: [.font: NSFont.systemFont(ofSize: 7.5, weight: .black), .foregroundColor: NSColor.white,
                                                     .paragraphStyle: para])
            .draw(in: NSRect(x: c.minX, y: c.minY + 0.2, width: c.width, height: c.height))
    }

    /// Letters stacked top to bottom, centred in the column, like TMOG's "CPU".
    private func drawVerticalLabel(_ text: String, in r: NSRect, color: NSColor) {
        let font = Self.labelFont
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color.withAlphaComponent(0.92)]
        let letters = text.map(String.init)
        let step: CGFloat = min(7, (r.height - 1) / CGFloat(max(letters.count, 1)))
        let cap = font.capHeight
        let top = r.midY + step * CGFloat(letters.count - 1) / 2
        for (i, ch) in letters.enumerated() {
            let s = NSAttributedString(string: ch, attributes: attrs)
            let w = s.size().width
            let baseline = top - CGFloat(i) * step - cap / 2
            s.draw(at: NSPoint(x: r.midX - w / 2, y: baseline + font.descender))
        }
    }

    /// White traces would vanish on a light menu bar: there they're drawn in the bar's own text colour instead.
    private func traceColor(_ c: NSColor, onLight: Bool, ink: NSColor) -> NSColor {
        guard onLight, let s = c.usingColorSpace(.sRGB), s.redComponent > 0.9, s.greenComponent > 0.9, s.blueComponent > 0.9 else { return c }
        return ink
    }

    /// No internet (Settings ▸ Network & Disks ▸ Glow red…): the network meter gets a red frame with a glow.
    var noInternet = false { didSet { if noInternet != oldValue { needsDisplay = true; onInvalidate?(nil) } } }

    /// The red frame and glow around a network graph, bar or numbers. It stays within the meter's own box (the frame
    /// on the graph's edge, the glow in the 3 points above and below and 2 at the sides), so nothing moves.
    private func drawNoInternet(around g: NSRect) {
        guard noInternet else { return }
        let red = barIsLight ? NSColor(srgbRed: 0.86, green: 0.05, blue: 0.08, alpha: 1) : NSColor(srgbRed: 1, green: 0.23, blue: 0.19, alpha: 1)
        let frame = NSBezierPath(roundedRect: g.insetBy(dx: 0.5, dy: 0.5), xRadius: 1.5, yRadius: 1.5)
        frame.lineWidth = 1
        // the glow only outside the meter, so the graph inside stays as clear as ever (most of all on the slim bar,
        // which is 6 points wide)
        NSGraphicsContext.saveGraphicsState()
        let outside = NSBezierPath(rect: g.insetBy(dx: -2, dy: -3))
        outside.append(NSBezierPath(rect: g).reversed)
        outside.windingRule = .evenOdd
        outside.addClip()
        let glow = NSShadow()
        glow.shadowColor = red
        glow.shadowBlurRadius = 3
        glow.shadowOffset = .zero
        glow.set()
        red.setStroke()
        frame.stroke(); frame.stroke()      // twice: a fuller glow
        NSGraphicsContext.restoreGraphicsState()
        // the red frame itself, sharp, on the meter's edge
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: g).addClip()
        red.setStroke()
        frame.stroke()
        NSGraphicsContext.restoreGraphicsState()
    }

    private func drawNetwork(in r: NSRect, up: [Double], down: [Double], upText: String, downText: String,
                             label: NSColor, font: NSFont) {
        // the numbers sit on the bar itself; the graph sits on its plate, the same one the CPU and GPU charts use
        let upColor = traceColor(self.upColor, onLight: barIsLight, ink: .labelColor)
        let downColor = traceColor(self.downColor, onLight: barIsLight, ink: .labelColor)
        let g = NSRect(x: r.minX, y: 3, width: Self.graphWidth, height: r.height - 6)
        let mid = g.midY
        if netShowsGraph {
            let plateInk = ink(netPlate)
            let upColor = traceColor(self.upColor, onLight: onLight(netPlate), ink: plateInk)
            let downColor = traceColor(self.downColor, onLight: onLight(netPlate), ink: plateInk)
            fillPlate(netPlate, around: g)
            plateInk.withAlphaComponent(0.14).setFill()
            NSBezierPath(rect: g).fill()
            let half = g.height / 2 - 0.5
            let n = max(up.count, 1)
            let barW = g.width / CGFloat(n)
            let floorScale = 2_000.0   // don't amplify idle noise below ~2 KB/s
            let maxUp = max(up.max() ?? 0, floorScale)
            let maxDown = max(down.max() ?? 0, floorScale)

            upColor.setFill()
            for (i, v) in up.enumerated() where v > 0 {
                let bh = max(CGFloat(v / maxUp) * half, 0.5)
                NSBezierPath(rect: NSRect(x: g.minX + CGFloat(i) * barW, y: mid + 0.5, width: barW, height: bh)).fill()
            }
            downColor.setFill()
            for (i, v) in down.enumerated() where v > 0 {
                let bh = max(CGFloat(v / maxDown) * half, 0.5)
                NSBezierPath(rect: NSRect(x: g.minX + CGFloat(i) * barW, y: mid - 0.5 - bh, width: barW, height: bh)).fill()
            }
            plateInk.withAlphaComponent(0.35).setFill()
            NSBezierPath(rect: NSRect(x: g.minX, y: mid - 0.5, width: g.width, height: 1)).fill()
            drawNoInternet(around: g)
        } else {
            drawNoInternet(around: NSRect(x: r.minX, y: 3, width: r.width, height: r.height - 6))      // numbers only
        }
        guard netShowsText else { return }

        let tx = netShowsGraph ? g.maxX + 4 : r.minX
        func line(_ arrow: String, _ color: NSColor, _ text: String) -> NSAttributedString {
            let s = NSMutableAttributedString(string: arrow, attributes: [.font: font, .foregroundColor: color])
            s.append(NSAttributedString(string: " " + text, attributes: [.font: font, .foregroundColor: label]))
            return s
        }
        line("▲", upColor, upText).draw(at: NSPoint(x: tx, y: mid - 0.5))
        line("▼", downColor, downText).draw(at: NSPoint(x: tx, y: mid - 11))
    }

    /// The network as one slim bar: a black line across the middle, upload growing up from it and download down,
    /// each on a logarithmic scale from 1 KB/s (nothing) to 1 GB/s (the full half).
    private func drawNetworkBar(in r: NSRect, up: Double, down: Double) {
        let plateInk = ink(netPlate), light = onLight(netPlate)
        let g = NSRect(x: r.minX + 0.5, y: 3, width: r.width - 1, height: r.height - 6)
        fillPlate(netPlate, around: g)
        plateInk.withAlphaComponent(0.14).setFill()
        NSBezierPath(rect: g).fill()
        func level(_ v: Double) -> CGFloat { CGFloat(min(1, max(0, log10(max(v, 1000) / 1000) / 6))) }
        let mid = g.midY, half = g.height / 2 - 0.5
        let lu = level(up), ld = level(down)
        if lu > 0 {
            traceColor(upColor, onLight: light, ink: plateInk).setFill()
            NSBezierPath(rect: NSRect(x: g.minX, y: mid + 0.5, width: g.width, height: max(1, half * lu))).fill()
        }
        if ld > 0 {
            traceColor(downColor, onLight: light, ink: plateInk).setFill()
            let bh = max(1, half * ld)
            NSBezierPath(rect: NSRect(x: g.minX, y: mid - 0.5 - bh, width: g.width, height: bh)).fill()
        }
        NSColor.black.setFill()
        NSBezierPath(rect: NSRect(x: g.minX, y: mid - 0.5, width: g.width, height: 1)).fill()
        drawNoInternet(around: g)
    }

    private func drawBattery(_ b: BatteryReading, in r: NSRect, label: NSColor, font: NSFont) {
        let mid = r.height / 2
        let top: String, bottom: String, color: NSColor
        switch b.direction {
        case .charging:    top = BatteryMonitor.formatWatts(b.watts); bottom = "IN";  color = Self.chargeColor
        case .discharging: top = BatteryMonitor.formatWatts(b.watts); bottom = "OUT"; color = Self.dischargeColor
        case .idle:
            top = b.externalConnected ? (b.systemWatts.map(BatteryMonitor.formatWatts) ?? "0.0W") : "0.0W"
            bottom = b.externalConnected ? "AC" : "IDLE"
            color = b.externalConnected ? .labelColor : .secondaryLabelColor   // plugged in: full-strength text
        }
        let para = NSMutableParagraphStyle()
        para.alignment = .center
        NSAttributedString(string: top, attributes: [.font: font, .foregroundColor: label, .paragraphStyle: para])
            .draw(in: NSRect(x: r.minX, y: mid - 0.5, width: r.width, height: 11))
        NSAttributedString(string: bottom, attributes: [.font: NSFont.systemFont(ofSize: b.externalConnected && b.direction == .idle ? 8.5 : 8, weight: .heavy),
                                                        .foregroundColor: color, .paragraphStyle: para])
            .draw(in: NSRect(x: r.minX, y: mid - 11, width: r.width, height: 11))
    }

    private func drawDisks(label: NSColor) {
        for (i, entry) in ledRects.enumerated() {
            let led = leds[i]
            let on = litKeys.contains(entry.key)
            drawDomedLED(entry.rect, color: led.color, on: on)
        }
    }

    /// A domed LED: lit, it's a bright lens with a hot spot and a wider glow; dark,
    /// a dim glassy dome with a small highlight.
    private func drawDomedLED(_ r: NSRect, color: NSColor, on: Bool) {
        let base = color.usingColorSpace(.sRGB) ?? color
        func mix(_ f: CGFloat, _ other: NSColor) -> NSColor { base.blended(withFraction: f, of: other) ?? base }
        let path = NSBezierPath(ovalIn: r)
        let spot = NSPoint(x: -0.3, y: 0.38)                      // the light comes from the upper left
        if on {
            NSGraphicsContext.saveGraphicsState()
            let glow = NSShadow()
            glow.shadowColor = base.withAlphaComponent(1)
            glow.shadowBlurRadius = 4.5
            glow.set()
            base.setFill()
            path.fill()
            path.fill()                                           // twice: a stronger halo
            NSGraphicsContext.restoreGraphicsState()
            NSGradient(colorsAndLocations: (mix(0.85, .white), 0), (mix(0.3, .white), 0.3), (base, 0.62), (mix(0.3, .black), 1))?
                .draw(in: path, relativeCenterPosition: spot)
        } else {
            NSGradient(colorsAndLocations: (mix(0.45, .black).withAlphaComponent(0.85), 0), (mix(0.68, .black).withAlphaComponent(0.85), 0.55),
                       (mix(0.85, .black).withAlphaComponent(0.9), 1))?
                .draw(in: path, relativeCenterPosition: spot)
        }
        NSColor.black.withAlphaComponent(on ? 0.25 : 0.45).setStroke()
        path.lineWidth = 0.5
        path.stroke()
        // the specular highlight on the dome
        let d = r.width
        NSColor.white.withAlphaComponent(on ? 0.8 : 0.4).setFill()
        NSBezierPath(ovalIn: NSRect(x: r.minX + d * 0.22, y: r.minY + d * 0.58, width: d * 0.3, height: d * 0.2)).fill()
    }
}
