import Foundation
import CoreGraphics

/// How the string looks (as opposed to what it is showing).
struct LightLook: Equatable {
    var type = BulbType.c9
    var retro = false
    /// 0...1: how solid the glass is.
    var glass = 0.85
    /// 0...1
    var glow = 0.7
    var rgbw = false
    var size = 1.0
    var spacing = 1.0
    var swag = 14.0
    /// 0 = along the top of the screen, 1 = around the whole screen, 2 = only the spans it is given (app windows).
    var placement = 0
    /// No wire or sockets: just the bulbs, poking in flush from the edge.
    var flush = false
    /// Hidden-wire bulbs that still hang at a slant and swing, each turning about its socket just past the edge.
    var flushSways = false
    var perimeter: Bool { get { placement == 1 } set { placement = newValue ? 1 : 0 } }

    static var current: LightLook {
        LightLook(type: LightPrefs.type, retro: LightPrefs.retro, glass: LightPrefs.glass / 100, glow: LightPrefs.glow / 100,
                  rgbw: LightPrefs.rgbw, size: LightPrefs.size / 100, spacing: LightPrefs.spacing / 100, swag: LightPrefs.swag,
                  placement: LightPrefs.placement, flush: LightPrefs.flush, flushSways: LightPrefs.flush && LightPrefs.flushSways)
    }
}

/// One display's string of lights, drawn in software into thin strips along the screen's edges.
///
/// Coordinates are the screen's own, in points, from its top-left corner with y running down. Each strip is a small
/// premultiplied RGBA buffer; a window shows it (or, for a snapshot, it is pasted onto a picture). The realistic style
/// draws at the display's pixel scale; the 8-bit style draws one buffer pixel per `retroPx` points and is shown with
/// hard pixel edges, like the Santa picks page this is ported from.
final class LightScene {
    struct Bulb { var x: Double; var y: Double; var angle: Double }
    /// A string between two points (the top of an app window, or one the user hung), sagging `sag` points in the middle.
    /// `tag` names the app window it hangs on (0 for a string the user hung): strings with a tag can be moved without redrawing.
    struct Span: Equatable { var x0: Double; var y0: Double; var x1: Double; var y1: Double; var sag: Double; var tag = 0
        /// Windows in front of this one (left, top, right, bottom): the string is cut away where they are.
        var holes: [[Double]] = []
    }
    struct Px { var dx: Int32; var dy: Int32; var cov: UInt8; var shade: UInt8; var core: UInt8; var spec: UInt8 }

    final class Strip {
        var x: Double, y: Double                            // points, screen-local
        let w: Double, h: Double
        let pw: Int, ph: Int
        var buf: [UInt8]
        var cache: [UInt8]?
        /// The wire alone (the sockets are drawn each frame while the bulbs swing).
        var wireCache: [UInt8]?
        var holes: [[Double]] = []
        /// Part of the string round the screen's edge (not one on a window or one hung by hand).
        var edge = false
        /// A string hung by hand: it goes on the same layer as the screen's own string.
        var mine = false
        /// On the back layer when the lights hang behind the windows: the screen's string and the ones hung by hand.
        var back: Bool { edge || mine }
        init(x: Double, y: Double, w: Double, h: Double, scale: Double) {
            self.x = x; self.y = y; self.w = w; self.h = h
            pw = max(1, Int((w * scale).rounded(.up))); ph = max(1, Int((h * scale).rounded(.up)))
            buf = [UInt8](repeating: 0, count: pw * ph * 4)
        }
    }

    static let retroPx = 3.0
    let look: LightLook
    let width: Double, height: Double
    /// Buffer pixels per point.
    let scale: Double
    private(set) var bulbs: [Bulb] = []
    private(set) var wires: [[(x: Double, y: Double)]] = []
    private(set) var strips: [Strip] = []
    private var body: [[Px]] = []
    private var socket: [[Px]] = []
    /// Bulbs with the same tilt share a sprite.
    private var sprite: [Int] = []
    /// Each bulb's own string: where it starts among the bulbs and how many it has (a string is reeled in on its own).
    private var runStart: [Int] = []
    private var runLen: [Int] = []
    private var liftCount = 0
    /// Icicles that drip: each drop follows one point of the pattern, and whatever happens there starts at the drop's
    /// top bulb and runs down it, `dripDelay` seconds a bulb (0: no drip). `dripClock` is the time now. Set by whoever
    /// renders.
    var dripDelay = 0.0, dripClock = 0.0
    private var dripBase: [Int] = [], dripRow: [Int] = []
    /// What each drop's point of the pattern has shown lately, oldest first.
    private var dripHist: [[(t: Double, l: LightEngine.Led)]] = []
    static let icicleDrops = [3, 5, 2, 4, 6, 3, 4]
    /// What a drop's history showed at time `at` (its oldest if nothing is that old).
    static func dripSample(_ h: [(t: Double, l: LightEngine.Led)], at: Double) -> LightEngine.Led {
        var pick = h.first?.l ?? LightEngine.Led()
        for s in h where s.t <= at + 1e-9 { pick = s.l }
        return pick
    }

    /// The LEDs as the bulbs show them with the drip on: each icicle bulb shows its drop's point of the pattern as it
    /// was `row` bulbs' delay ago, so every change runs from the top of the drop to its tip. nil without the drip.
    private func dripLeds(_ leds: [LightEngine.Led], n: Int) -> [LightEngine.Led]? {
        guard dripDelay > 0, !leds.isEmpty, look.type == .icicle, liftCount > 0, dropOf.count == liftCount, dripRow.count == liftCount else {
            dripHist = []; return nil
        }
        let drops = (dropOf.last ?? 0) + 1
        if dripHist.count != drops { dripHist = Array(repeating: [], count: drops) }
        let deepest = Double(Self.icicleDrops.max() ?? 6)
        for d in 0..<drops {
            let now = leds[(d * leds.count / drops) % leds.count]
            var h = dripHist[d]
            if let last = h.last, dripClock - last.t < 0.004 { h[h.count - 1].l = now } else { h.append((dripClock, now)) }
            // keep only what the lowest bulb can still be showing
            while h.count > 2, h[1].t <= dripClock - dripDelay * deepest - 0.05 { h.removeFirst() }
            dripHist[d] = h
        }
        var out = (0..<n).map { leds[$0 % leds.count] }
        for i in 0..<liftCount { out[i] = Self.dripSample(dripHist[dropOf[i]], at: dripClock - Double(dripRow[i]) * dripDelay) }
        return out
    }
    private var liftWires = 0
    /// The screen's own string and the ones hung by hand come first: this many bulbs and wires. A strip draws only its
    /// own kind (those, or the strings on windows), because the two can sit on different layers.
    private var edgeBulbs = 0, edgeWires = 0

    // Swinging: each bulb is a little pendulum about its socket, with its own weight (so its own pace). `swing` is how
    // far it has turned from the way it hangs at rest.
    static let swingQuantum = 0.035
    private(set) var swing: [Double] = []
    private var swingV: [Double] = []
    private var swingKey: [Int] = []
    private var swingPace: [Double] = []
    /// How strongly bulb i tugs bulb i + 1 through the wire (0: they aren't on the same wire; less across a hook).
    private var swingLink: [Double] = []
    private var bulbTag: [Int] = []
    /// The angle each bulb's pendulum hangs at when still (an icicle's is its stretch of cord, straight down).
    private var swingBase: [Double] = []
    /// Which drop each icicle bulb is on.
    private var dropOf: [Int] = []

    /// Icicle drops hang as chains: each bulb's stretch of cord turns by that bulb's swing, so the cord bends and
    /// everything below moves with it. Where each bulb's knot on the cord is, and where the bulb is.
    private func hungDrops() -> (node: [(x: Double, y: Double)], bulb: [(x: Double, y: Double)]) {
        var node = [(x: Double, y: Double)](repeating: (0, 0), count: liftCount), at = node
        for i in 0..<liftCount {
            let line = wires[dropOf[i]], j = dripRow[i]
            let above = line[j], rest = line[j + 1], from = j == 0 ? above : node[i - 1]
            let len = rest.y - above.y, ca = cos(swing[i]), sa = sin(swing[i])
            node[i] = (from.x - sa * len, from.y + ca * len)
            let ox = bulbs[i].x - rest.x, oy = bulbs[i].y - rest.y
            at[i] = (node[i].x + ox * ca - oy * sa, node[i].y + ox * sa + oy * ca)
        }
        return (node, at)
    }

    /// Each drop's cord as it hangs now.
    private func dropLines(_ node: [(x: Double, y: Double)]) -> [[(x: Double, y: Double)]] {
        var lines = (0..<max(0, liftWires - 1)).map { [wires[$0][0]] }
        for i in 0..<liftCount where dropOf[i] < lines.count { lines[dropOf[i]].append(node[i]) }
        return lines
    }
    private var chained: Bool { look.type == .icicle && canSwing && liftCount > 0 && swing.count == bulbs.count && dropOf.count == liftCount }
    private var shp = LightScene.shape(.c9)
    private var known: [Int: Int] = [:]
    /// The sprite each bulb is drawn with this frame (its resting one unless it has swung).
    private var cur: [Int] = []
    /// Rigid looks don't swing: the 8-bit style, the LED tape and bulbs set flush in the screen's edge.
    /// (Hidden-wire bulbs swing only when they are set to: see `LightLook.flushSways`.)
    var canSwing: Bool { !look.retro && look.type != .strip && (!look.flush || look.flushSways) }

    /// What pushes the bulbs this step.
    struct Push {
        /// How far "down" has turned (radians): the Mac is tilted.
        var lean = 0.0
        /// The Mac's sideways acceleration, in g.
        var shake = 0.0
        /// The pointer, in this screen's points from its top-left corner, and its speed in points a second.
        var px = -1e9, py = -1e9, pvx = 0.0, pvy = 0.0
        /// A window being dragged: the strings on it are carried along with this acceleration (points/s²).
        var tag = 0, ax = 0.0, ay = 0.0
    }

    /// One small step of a damped pendulum driven by `drive` (rad/s²), resting at `rest`.
    static func swingAdvance(theta: inout Double, omega: inout Double, pace: Double, damping: Double, rest: Double, drive: Double, dt: Double) {
        omega += (-pace * pace * (theta - rest) - 2 * damping * pace * omega + drive) * dt
        theta += omega * dt
    }

    private func setUpSwing(edge: Int) {
        let n = bulbs.count
        swing = [Double](repeating: 0, count: n); swingV = swing
        swingKey = Array(0..<n); bulbTag = [Int](repeating: 0, count: n); swingLink = [Double](repeating: 0, count: n)
        let pace: Double
        switch look.type {
        case .c9: pace = 8.5
        case .c7: pace = 9.5
        case .globe: pace = 7.5
        case .led: pace = 13
        case .icicle: pace = 8.5      // a whole drop swings, not one small bulb
        default: pace = 12
        }
        // hidden wires: no wire to see carry a swing along, so neighbours give each other only a weak tug
        defer { if look.flush { for i in swingLink.indices { swingLink[i] *= 0.3 } } }
        swingBase = bulbs.map(\.angle)
        if look.type == .icicle { for i in 0..<min(edge, n) { swingBase[i] = 0 } }
        swingPace = (0..<n).map { i in let h = sin(Double(i) * 78.233) * 43758.5453; return pace * (0.88 + 0.24 * (h - floor(h))) }
        if look.type == .icicle {
            for i in 0..<max(0, edge - 1) where i + 1 < dripRow.count && dripRow[i + 1] == dripRow[i] + 1 { swingLink[i] = 2 }
        } else {
            // the top string hangs from a hook every seventh bulb: a swing passes a hook only weakly
            let top = bulbs.prefix(edge).prefix { $0.angle < 1 }.count
            for i in 0..<max(0, edge - 1) { swingLink[i] = i + 1 < top && (i % 7 == 0 || (i + 1) % 7 == 0) ? 0.3 : 1 }
        }
        for (pi, part) in parts.enumerated() {
            for k in 0..<part.count {
                let i = part.start + k
                swingKey[i] = (1 << 50) + ((part.tag != 0 ? part.tag : 1_000_000_000 + pi) << 12) + k
                bulbTag[i] = part.tag
                if k + 1 < part.count { swingLink[i] = 1 }
            }
        }
    }

    /// Moves the bulbs on by `dt` seconds. Returns false once every bulb hangs still.
    func swingStep(_ dt: Double, _ e: Push) -> Bool {
        let n = swing.count
        guard canSwing, n > 0, n == bulbs.count else { return false }
        let span = min(dt, 0.064), steps = max(1, Int((span / 0.008).rounded(.up))), h = span / Double(steps)
        let lc = (shp.sh + shp.len * 0.55) * look.size, reach = max(9, shp.len * look.size * 0.75)
        let pointer = e.px > -1e8 && e.pvx * e.pvx + e.pvy * e.pvy > 900
        var drive = [Double](repeating: 0, count: n)
        let hung = chained ? hungDrops().bulb : nil
        for _ in 0..<steps {
            for i in 0..<n {
                let phi = swingBase[i] + swing[i], c = cos(phi), s = sin(phi), w = swingPace[i]
                var d = w * w * e.shake * c * 0.9
                if e.tag != 0, bulbTag[i] == e.tag { d += (e.ax * c + e.ay * s) * w * w / 1600 * 0.6 }
                if i > 0, swingLink[i - 1] > 0 { d += 30 * swingLink[i - 1] * (swing[i - 1] - swing[i]) }
                if i + 1 < n, swingLink[i] > 0 { d += 30 * swingLink[i] * (swing[i + 1] - swing[i]) }
                drive[i] = d
                if pointer {
                    // the pointer brushing the glass carries it along
                    var bx = bulbs[i].x, by = bulbs[i].y, gs = s, gc = c
                    if let hung, i < hung.count { bx = hung[i].x; by = hung[i].y; gs = sin(bulbs[i].angle + swing[i]); gc = cos(bulbs[i].angle + swing[i]) }
                    let dx = e.px - (bx - gs * lc), dy = e.py - (by + gc * lc), d2 = dx * dx + dy * dy
                    if d2 < reach * reach {
                        let along = max(-22, min(22, (-e.pvx * c - e.pvy * s) / lc))
                        swingV[i] += (along - swingV[i]) * min(1, 10 * h) * (1 - d2.squareRoot() / reach)
                    }
                }
            }
            for i in 0..<n {
                Self.swingAdvance(theta: &swing[i], omega: &swingV[i], pace: swingPace[i], damping: 0.085, rest: e.lean * cos(swingBase[i]), drive: drive[i], dt: h)
                // a hidden-wire bulb turns only so far, so the base of its glass never pulls out of its hole
                let most = look.flush ? 0.45 : 1
                if swing[i] > most { swing[i] = most; swingV[i] *= -0.3 } else if swing[i] < -most { swing[i] = -most; swingV[i] *= -0.3 }
            }
        }
        var active = false
        for i in 0..<n where abs(swing[i] - e.lean * cos(swingBase[i])) > 0.004 || abs(swingV[i]) > 0.04 { active = true; break }
        if !active { for i in 0..<n { swing[i] = e.lean * cos(swingBase[i]); swingV[i] = 0 } }
        return active
    }

    // Filament glow: an incandescent bulb doesn't switch, its filament heats and cools. Each bulb keeps its filament's
    // heat (0 cold, 1 full); light goes with roughly the heat to the 3.5th power, so a bulb lights with a quick S-shaped
    // rise, drops fast when switched off and then leaves a dim tail that reddens as the filament cools.
    /// The afterglow, in seconds (0: no filament), and the time now. Set by whoever renders.
    var filament = 0.0, filamentClock = 0.0
    private var filHeat: [Double] = [], filHot: [Double] = []
    private var filAt = -1.0
    static let filamentPower = 3.5

    /// Hanging, taking down and the switch's sweep ease in and out: a string starts moving gently, picks up speed and
    /// settles into place, rather than starting and stopping dead. Same start, end and duration as going straight.
    static func ease(_ t: Double) -> Double {
        let x = max(0, min(1, t))
        return x * x * (3 - 2 * x)
    }
    /// LEDs have no filament.
    var hasFilament: Bool { look.type != .led && look.type != .strip }

    /// One small step of a filament's heat toward `target`: heating fast with the surge a cold filament draws, cooling
    /// by radiation (quick while hot, slow as it cools). `fade` is the afterglow: the light is down to 5% after it.
    static func filamentStep(_ heat: Double, _ target: Double, _ h: Double, _ fade: Double) -> Double {
        if target > heat { return min(target, heat + (target - heat) * (1 + 4 * (1 - heat)) / (fade * 0.165) * h) }
        return max(target, heat - ((pow(heat, 4) - pow(target, 4)) + 0.3 * (heat - target)) / (fade * 0.68) * h)
    }

    /// The bulbs' brightness and colour as their filaments show them.
    private func applyFilament(_ col: inout [LRGB], _ br: inout [Double]) {
        let n = br.count
        guard filament > 0.004, hasFilament, n > 0 else { filHeat = []; filHot = []; filAt = -1; return }
        let dt = filAt < 0 ? 0 : max(0, min(0.1, filamentClock - filAt))
        filAt = filamentClock
        let p = Self.filamentPower
        if filHeat.count != n {
            filHeat = br.map { pow(max(0, min(1, $0)), 1 / p) }
            filHot = filHeat
        }
        let steps = dt > 0 ? max(1, Int((dt / 0.004).rounded(.up))) : 0, h = steps > 0 ? dt / Double(steps) : 0
        for i in 0..<n {
            let target = pow(max(0, min(1, br[i])), 1 / p)
            var heat = filHeat[i]
            for _ in 0..<steps { heat = Self.filamentStep(heat, target, h, filament) }
            filHeat[i] = heat
            if target > 0.05 { filHot[i] = target }
            br[i] = pow(heat, p)
            // a filament below its running heat glows redder: orange, then deep red
            let rel = max(0, min(1, heat / max(filHot[i], 0.05)))
            if rel < 0.999 { col[i] = LRGB(col[i].r, col[i].g * pow(rel, 0.9), col[i].b * pow(rel, 2.4)) }
        }
    }

    /// Carries the filaments' heat over from the scene this one replaces (the bulbs are the same ones).
    func adoptFilament(from old: LightScene) {
        guard !old.filHeat.isEmpty, old.filHeat.count == old.swingKey.count, swingKey.count == bulbs.count else { return }
        var have: [Int: Int] = [:]
        for (i, k) in old.swingKey.enumerated() { have[k] = i }
        filHeat = (0..<bulbs.count).map { have[swingKey[$0]].map { old.filHeat[$0] } ?? 0 }
        filHot = (0..<bulbs.count).map { have[swingKey[$0]].map { old.filHot[$0] } ?? 1 }
        filAt = old.filAt
    }

    /// Every bulb back to hanging still (swinging was switched off).
    func stillSwing() {
        guard swing.contains(where: { $0 != 0 }) else { return }
        for i in swing.indices { swing[i] = 0; swingV[i] = 0 }
        lastSig = -1
    }

    /// Carries the swinging over from the scene this one replaces (a window moved; the bulbs are the same ones), and
    /// its sprites if it looks the same.
    func adoptSwing(from old: LightScene) {
        guard canSwing, old.canSwing, !old.swing.isEmpty, swing.count == bulbs.count else { return }
        if old.look == look, old.scale == scale {
            known = old.known; body = old.body; socket = old.socket; glowOff = old.glowOff
            sprite = bulbs.map { spriteFor($0.angle) }
        }
        var have: [Int: Int] = [:]
        for (i, k) in old.swingKey.enumerated() { have[k] = i }
        for (i, k) in swingKey.enumerated() { if let j = have[k] { swing[i] = old.swing[j]; swingV[i] = old.swingV[j] } }
    }
    /// Each extra string's pieces: its bulbs, its wire and its strip.
    private var parts: [(tag: Int, start: Int, count: Int, wire: Int, strip: Int?)] = []
    private var kernel: [UInt8] = []
    private var kr = 0
    private var glowOff: [(x: Double, y: Double)] = []
    private var lastSig = -1
    private var lift = 0.0
    /// Snow sitting on the sockets, 0...3 (drawn into the cached wire).
    var cap = 0 { didSet { if cap != oldValue { for s in strips { s.cache = nil; s.wireCache = nil }; lastSig = -1 } } }

    // MARK: Layout

    struct Shape { var sw: Double; var sh: Double; var len: Double; var r: (Double) -> Double; var gap: Double; var glow: Double }

    static func shape(_ t: BulbType) -> Shape {
        func flame(_ R: Double) -> (Double) -> Double {
            { s in s < 0.32 ? R * (max(0, 1 - pow(1 - s / 0.32, 2))).squareRoot() : R * pow(max(0, cos((s - 0.32) / 0.68 * .pi / 2)), 0.8) }
        }
        switch t {
        case .c9: return Shape(sw: 5.6, sh: 5, len: 17, r: flame(5.4), gap: 34, glow: 1)
        case .c7: return Shape(sw: 4.6, sh: 4, len: 12.5, r: flame(4.2), gap: 28, glow: 0.8)
        case .mini, .icicle:
            return Shape(sw: 3, sh: 3.5, len: 8.5, r: { s in s < 0.6 ? 1.9 : 1.9 * pow(max(0, 1 - (s - 0.6) / 0.4), 0.6) }, gap: t == .icicle ? 17 : 20, glow: 0.55)
        case .led:
            return Shape(sw: 3.6, sh: 2.5, len: 6.5, r: { s in s < 0.12 ? 3.0 : (s < 0.6 ? 2.4 : 2.4 * (max(0, 1 - pow((s - 0.6) / 0.4, 2))).squareRoot()) }, gap: 18, glow: 0.6)
        case .globe: return Shape(sw: 5, sh: 4, len: 14, r: { s in 7 * (max(0, 1 - pow(2 * s - 1, 2))).squareRoot() }, gap: 44, glow: 1.15)
        case .strip: return Shape(sw: 0, sh: 0, len: 4.4, r: { _ in 2.2 }, gap: 11, glow: 0.5)
        }
    }

    /// Where the bulbs go on a screen `w` by `h` points whose usable area runs from `top` to `bottom`.
    static func layout(w: Double, top: Double, bottom: Double, look: LightLook) -> (bulbs: [Bulb], wires: [[(x: Double, y: Double)]]) {
        let sh = shape(look.type)
        var gap = sh.gap * look.spacing * max(0.6, look.size)
        if look.retro { gap = max(gap, (look.type == .strip ? 4 : (look.type == .mini || look.type == .icicle || look.type == .led ? 6 : 10)) * retroPx) }
        let m = 6.0, inset = look.retro ? 0 : sh.sh * look.size
        // flush: each bulb's socket sits just off the screen, so only the glass pokes in
        let y0 = look.flush ? top - inset : top + 5
        let topN = max(4, Int((w - 2 * m) / gap)), per = 7
        var bulbs: [Bulb] = [], wires: [[(x: Double, y: Double)]] = []
        func tilt(_ k: Int) -> Double {
            guard !look.retro, look.type != .strip, !look.flush || look.flushSways else { return 0 }
            let h = sin(Double(k) * 12.9898) * 43758.5453
            return ((h - floor(h) - 0.5) * 4).rounded() * 0.11
        }
        if look.type == .icicle {
            let drops = icicleDrops
            var main: [(x: Double, y: Double)] = []
            for k in 0...topN {
                let x = m + (w - 2 * m) * Double(k) / Double(topN), y = y0 + look.swag * 0.25 * sin(.pi * Double(k % per) / Double(per))
                main.append((x, y))
                let n = drops[k % drops.count]
                var line: [(x: Double, y: Double)] = [(x, y)]
                for j in 0..<n {
                    let side = j % 2 == 0 ? -1.0 : 1.0
                    let by = y + 7 + Double(j) * 11 * max(0.7, look.size)
                    bulbs.append(Bulb(x: x + (look.retro ? 0 : side * 1.5), y: by, angle: look.retro ? 0 : side * -0.55))
                    line.append((x, by))
                }
                wires.append(line)
            }
            wires.append(main)
            return (bulbs, wires)
        }
        let swag = look.type == .strip || look.flush ? 0 : look.swag
        for k in 0...topN {
            let x = m + (w - 2 * m) * Double(k) / Double(topN)
            bulbs.append(Bulb(x: x, y: y0 + swag * sin(.pi * Double(k % per) / Double(per)), angle: tilt(k)))
        }
        if look.perimeter {
            let sideN = max(3, Int((bottom - top - 2 * m) / gap)), H = bottom - top - 2 * m
            for k in 1..<sideN { bulbs.append(Bulb(x: look.flush ? w + inset : w - m - 3, y: top + m + H * Double(k) / Double(sideN), angle: .pi / 2 + tilt(k + 100))) }
            for k in stride(from: topN, through: 0, by: -1) { bulbs.append(Bulb(x: m + (w - 2 * m) * Double(k) / Double(topN), y: look.flush ? bottom + inset : bottom - m, angle: .pi + tilt(k + 200))) }
            for k in stride(from: sideN - 1, through: 1, by: -1) { bulbs.append(Bulb(x: look.flush ? -inset : m + 3, y: top + m + H * Double(k) / Double(sideN), angle: 1.5 * .pi + tilt(k + 300))) }
        }
        // an LED strip is a flat tape: it runs through the middle of its LEDs
        let mid = look.type == .strip && !look.retro ? sh.len / 2 * look.size : 0
        var line = bulbs.map { (x: $0.x - sin($0.angle) * mid, y: $0.y + cos($0.angle) * mid) }
        if look.perimeter, let f = line.first { line.append(f) }
        wires.append(line)
        return (bulbs, wires)
    }

    init(width: Double, height: Double, top: Double, bottom: Double, pixelScale: Double, look: LightLook, spans: [Span] = []) {
        self.look = look; self.width = width; self.height = height
        scale = look.retro ? 1 / Self.retroPx : pixelScale
        let l = look.placement == 2 ? (bulbs: [Bulb](), wires: [[(x: Double, y: Double)]]()) : Self.layout(w: width, top: top, bottom: bottom, look: look)
        bulbs = l.bulbs; wires = l.wires
        let sh = Self.shape(look.type)
        if look.type == .icicle {
            liftCount = bulbs.count; liftWires = wires.count
            var k = 0
            while dripBase.count < liftCount {        // drop k's bulbs, top to bottom; the drops scattered along the string
                for j in 0..<Self.icicleDrops[k % Self.icicleDrops.count] where dripBase.count < liftCount { dripBase.append(k * 37); dripRow.append(j); dropOf.append(k) }
                k += 1
            }
        }
        runStart = [Int](repeating: 0, count: bulbs.count); runLen = [Int](repeating: bulbs.count, count: bulbs.count)
        let glowR = (5 + 14 * look.glow) * look.size * sh.glow
        let reach = max(glowR + (sh.sh + sh.len) * look.size * 0.6, (sh.sh + sh.len) * look.size) + 6
        let lowest = max(0, (l.bulbs.prefix { $0.angle < 1 }.map(\.y).max() ?? top) - top)
        let topH = min(bottom - top, (look.perimeter ? max(lowest, look.swag + 5) : lowest) + reach + 4)
        lift = topH + 20
        if look.placement != 2 { strips.append(Strip(x: 0, y: top, w: width, h: topH, scale: scale)); strips[0].edge = true }
        // the extra strings: bulbs along each one, a wire, and a strip of its own just big enough for it
        var gap = sh.gap * look.spacing * max(0.6, look.size)
        if look.retro { gap = max(gap, (look.type == .strip ? 4 : (look.type == .mini || look.type == .icicle || look.type == .led ? 6 : 10)) * Self.retroPx) }
        let drop = look.retro ? 0 : sh.sh * look.size
        // the strings hung by hand first, so they count with the screen's own string (they share its layer)
        let spans = spans.filter { $0.tag == 0 } + spans.filter { $0.tag != 0 }
        var backBulbs = l.bulbs.count, backWires = l.wires.count
        for (si, sp) in spans.enumerated() {
            let len = ((sp.x1 - sp.x0) * (sp.x1 - sp.x0) + (sp.y1 - sp.y0) * (sp.y1 - sp.y0)).squareRoot()
            guard len > gap * 0.8 else { continue }
            let n = max(1, Int(len / gap)), start = bulbs.count
            var line: [(x: Double, y: Double)] = []
            for k in 0...n {
                let t = Double(k) / Double(n)
                let x = sp.x0 + (sp.x1 - sp.x0) * t, y = sp.y0 + (sp.y1 - sp.y0) * t + (look.flush || look.type == .strip ? 0 : sp.sag * 4 * t * (1 - t))
                var tilt = 0.0
                if !look.retro, look.type != .strip, !look.flush || look.flushSways {
                    let h = sin(Double(k + si * 37) * 12.9898) * 43758.5453
                    tilt = ((h - floor(h) - 0.5) * 4).rounded() * 0.11
                }
                bulbs.append(Bulb(x: x, y: look.flush ? y - drop : y + 2, angle: tilt))
                line.append((x, y + (look.flush ? 0 : 2) + (look.type == .strip && !look.retro ? sh.len / 2 * look.size : 0)))
            }
            wires.append(line)
            runStart.append(contentsOf: [Int](repeating: start, count: n + 1)); runLen.append(contentsOf: [Int](repeating: n + 1, count: n + 1))
            // a window's string keeps its whole strip even where it hangs off the screen, so it can slide back on as it is
            let free = sp.tag != 0
            let x0 = free ? min(sp.x0, sp.x1) - reach : max(0, min(sp.x0, sp.x1) - reach), x1 = free ? max(sp.x0, sp.x1) + reach : min(width, max(sp.x0, sp.x1) + reach)
            let y0 = free ? min(sp.y0, sp.y1) - 4 : max(0, min(sp.y0, sp.y1) - 4)
            let y1 = (free ? max(sp.y0, sp.y1) : min(height, max(sp.y0, sp.y1))) + (look.flush ? 0 : sp.sag) + reach + 6
            var stripAt: Int?
            if x1 - x0 > 2, y1 - y0 > 2 {
                strips.append(Strip(x: x0, y: y0, w: x1 - x0, h: y1 - y0, scale: scale)); stripAt = strips.count - 1
                strips[strips.count - 1].holes = sp.holes; strips[strips.count - 1].mine = sp.tag == 0
            }
            if sp.tag == 0 { backBulbs = bulbs.count; backWires = wires.count }
            parts.append((sp.tag, start, n + 1, wires.count - 1, stripAt))
        }
        if look.perimeter {
            let side = 6 + reach + 6
            let midY = top + topH, midH = max(1, bottom - top - topH - side)
            strips.append(Strip(x: width - side, y: midY, w: side, h: midH, scale: scale))
            strips.append(Strip(x: 0, y: bottom - side, w: width, h: side, scale: scale))
            strips.append(Strip(x: 0, y: midY, w: side, h: midH, scale: scale))
            for s in strips.suffix(3) { s.edge = true }
        }
        setUpSwing(edge: l.bulbs.count)
        edgeBulbs = backBulbs; edgeWires = backWires
        if !look.retro {
            buildSprites(sh)
            kr = max(1, Int((glowR * scale).rounded(.up)))
            let d = 2 * kr + 1
            kernel = [UInt8](repeating: 0, count: d * d)
            for y in 0..<d { for x in 0..<d {
                let dist = (Double((x - kr) * (x - kr) + (y - kr) * (y - kr))).squareRoot() / Double(kr)
                kernel[y * d + x] = UInt8(max(0, min(255, pow(max(0, 1 - dist), 2.2) * 255)))
            } }
        }
    }

    /// Each bulb's glass and socket as lists of pixels around its centre (it has its own tilt, so its own list).
    private func buildSprites(_ sh: Shape) {
        shp = sh
        for b in bulbs { sprite.append(spriteFor(b.angle)) }
    }

    /// The sprite for a bulb turned to `angle`, drawn the first time it is wanted.
    private func spriteFor(_ angle: Double) -> Int {
        let key = Int((angle * 1000).rounded())
        if let have = known[key] { return have }
        known[key] = body.count
        let sh = shp, S = scale, k = look.size
        let maxR = (0...20).map { sh.r(Double($0) / 20) }.max() ?? 1
        do {
            let ca = cos(angle), sa = sin(angle)
            let ext = Int((((sh.sh + sh.len) * k + 2) * S).rounded(.up))
            var glass: [Px] = [], sock: [Px] = []
            for py in -ext...ext { for px in -ext...ext {
                var covB = 0, covS = 0
                var shade = 0.0, core = 0.0, spec = 0.0
                for sy in 0..<2 { for sx in 0..<2 {
                    let dx = (Double(px) + 0.25 + 0.5 * Double(sx)) / S / k, dy = (Double(py) + 0.25 + 0.5 * Double(sy)) / S / k
                    let u = dx * ca + dy * sa, v = -dx * sa + dy * ca
                    if v >= 0, v < sh.sh, abs(u) <= sh.sw / 2 { covS += 1; shade += 0.85 - 0.5 * pow(2 * u / max(0.1, sh.sw), 2); continue }
                    let s = (v - sh.sh) / sh.len
                    guard s >= 0, s <= 1 else { continue }
                    let rr = look.type == .strip ? 2.2 : sh.r(s)
                    guard rr > 0.05, abs(u) <= rr else { continue }
                    let x = u / max(rr, maxR * 0.45)
                    covB += 1
                    shade += 1 - 0.4 * x * x - 0.12 * s
                    core += max(0, 1 - (x * x * 1.6 + pow((s - 0.45) * 1.7, 2)))
                    spec += exp(-(pow((u / maxR + 0.4) / 0.2, 2) + pow((s - 0.27) / 0.13, 2)))
                } }
                if covB > 0 {
                    let n = Double(covB)
                    glass.append(Px(dx: Int32(px), dy: Int32(py), cov: UInt8(covB * 255 / 4), shade: UInt8(max(0, min(255, shade / n * 255))),
                                    core: UInt8(max(0, min(255, core / n * 255))), spec: UInt8(max(0, min(255, spec / n * 255)))))
                } else if covS > 0 {
                    sock.append(Px(dx: Int32(px), dy: Int32(py), cov: UInt8(covS * 255 / 4), shade: UInt8(max(0, min(255, shade / Double(covS) * 255))), core: 0, spec: 0))
                }
            } }
            body.append(glass); socket.append(sock)
            let gv = (sh.sh + sh.len * 0.45) * k * S
            glowOff.append((-sa * gv, ca * gv))
        }
        return body.count - 1
    }

    // MARK: Drawing into a strip

    @inline(__always) private static func over(_ p: UnsafeMutablePointer<UInt8>, _ r: Double, _ g: Double, _ b: Double, _ a: Double) {
        let ia = 1 - a
        p[0] = UInt8(max(0, min(255, r * a + Double(p[0]) * ia)))
        p[1] = UInt8(max(0, min(255, g * a + Double(p[1]) * ia)))
        p[2] = UInt8(max(0, min(255, b * a + Double(p[2]) * ia)))
        p[3] = UInt8(max(0, min(255, 255 * a + Double(p[3]) * ia)))
    }

    private func drawWire(_ st: Strip, _ p: UnsafeMutablePointer<UInt8>, _ pts: [(x: Double, y: Double)]) {
        guard pts.count > 1, !look.flush else { return }
        let S = scale
        if look.retro {
            for i in 0..<(pts.count - 1) {
                var x0 = Int(((pts[i].x - st.x) * S).rounded()), y0 = Int(((pts[i].y - st.y) * S).rounded())
                let x1 = Int(((pts[i + 1].x - st.x) * S).rounded()), y1 = Int(((pts[i + 1].y - st.y) * S).rounded())
                let dx = abs(x1 - x0), dy = -abs(y1 - y0), sx = x0 < x1 ? 1 : -1, sy = y0 < y1 ? 1 : -1
                var e = dx + dy, guardN = 0
                while guardN < 20000 {
                    guardN += 1
                    if x0 >= 0, y0 >= 0, x0 < st.pw, y0 < st.ph { let q = p + (y0 * st.pw + x0) * 4; q[0] = 14; q[1] = 44; q[2] = 20; q[3] = 255 }
                    if x0 == x1 && y0 == y1 { break }
                    let e2 = 2 * e
                    if e2 >= dy { e += dy; x0 += sx }
                    if e2 <= dx { e += dx; y0 += sy }
                }
            }
            return
        }
        // an LED strip's wire is the tape itself: wide, flat and dark
        let tape = look.type == .strip
        let half = (tape ? 2.9 * look.size : 0.8) * S
        for i in 0..<(pts.count - 1) {
            let ax = (pts[i].x - st.x) * S, ay = (pts[i].y - st.y) * S, bx = (pts[i + 1].x - st.x) * S, by = (pts[i + 1].y - st.y) * S
            let minX = max(0, Int(min(ax, bx) - half - 1)), maxX = min(st.pw - 1, Int(max(ax, bx) + half + 2))
            let minY = max(0, Int(min(ay, by) - half - 1)), maxY = min(st.ph - 1, Int(max(ay, by) + half + 2))
            guard minX <= maxX, minY <= maxY else { continue }
            let vx = bx - ax, vy = by - ay, len2 = max(0.0001, vx * vx + vy * vy)
            for y in minY...maxY { for x in minX...maxX {
                let px = Double(x) + 0.5 - ax, py = Double(y) + 0.5 - ay
                let t = max(0, min(1, (px * vx + py * vy) / len2))
                let d = ((px - t * vx) * (px - t * vx) + (py - t * vy) * (py - t * vy)).squareRoot()
                let c = max(0, min(1, half + 0.5 - d))
                if c > 0 { Self.over(p + (y * st.pw + x) * 4, tape ? 34 : 18, tape ? 36 : 52.2, tape ? 40 : 27, c * (tape ? 0.95 : 0.9)) }
            } }
        }
    }

    // The 8-bit bulbs: rows from the wire outwards; s = socket, b = glass, h = highlight.
    private static func retroMap(_ t: BulbType) -> (rows: [String], glowV: Int, glow: Double) {
        switch t {
        case .c9: return ([".sss.", ".sss.", ".bhb.", "bhbbb", "bbbbb", ".bbb.", "..b.."], 4, 1)
        case .c7: return ([".sss.", ".bhb.", ".bbb.", ".bbb.", "..b.."], 2, 0.8)
        case .mini, .icicle: return (["s", "h", "b", "b"], 2, 0.55)
        case .led: return (["sss", "bhb", "bbb"], 1, 0.6)
        case .globe: return ([".sss.", ".bbb.", "bhbbb", "bhbbb", "bbbbb", ".bbb."], 3, 1.15)
        case .strip: return (["hb", "bb"], 0, 0.45)
        }
    }
    /// The Santa page's dithered halo round each 8-bit bulb. Off: on a desktop it was too much, so the bulbs alone light up.
    static let retroHalo = false
    private static let bayer: [Double] = [0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5].map { (Double($0) + 0.5) / 16 }
    @inline(__always) private static func q(_ v: Double) -> Double { (max(0, min(255, v)) / 51).rounded() * 51 }

    private func drawRetro(_ st: Strip, _ p: UnsafeMutablePointer<UInt8>, x: Double, y: Double, angle: Double, col: LRGB, br: Double, inten: Double, socketOnly: Bool, glassOnly: Bool) {
        let map = Self.retroMap(look.type)
        let cx = Int(((x - st.x) * scale).rounded()), cy = Int(((y - st.y) * scale).rounded())
        let turn = ((Int((angle / (.pi / 2)).rounded()) % 4) + 4) % 4     // 0 down, 1 left, 2 up, 3 right
        func o(_ u: Int, _ v: Int) -> (Int, Int) { turn == 0 ? (u, v) : (turn == 1 ? (-v, u) : (turn == 2 ? (-u, -v) : (v, -u))) }
        if cx < -16 || cy < -16 || cx > st.pw + 16 || cy > st.ph + 16 { return }
        if !socketOnly, Self.retroHalo {
            // glow: a dithered halo, wider and brighter with intensity
            let R = (2 + 9 * look.glow) * br * map.glow
            if R > 1 {
                let g = o(0, map.glowV - (look.flush ? map.rows.filter { $0.contains("s") }.count : 0)), gx = cx + g.0, gy = cy + g.1, ir = Int(R.rounded(.up))
                for dy in -ir...ir { for dx in -ir...ir {
                    let d2 = Double(dx * dx + dy * dy)
                    if d2 > R * R { continue }
                    let px = gx + dx, py = gy + dy
                    if px < 0 || py < 0 || px >= st.pw || py >= st.ph { continue }
                    let f = (1 - d2.squareRoot() / R) * br * (0.45 + 0.55 * inten)
                    if f > Self.bayer[((py & 3) << 2) | (px & 3)] {
                        let t = p + (py * st.pw + px) * 4
                        t[0] = UInt8(min(255, Double(t[0]) + col.r * 0.55)); t[1] = UInt8(min(255, Double(t[1]) + col.g * 0.55)); t[2] = UInt8(min(255, Double(t[2]) + col.b * 0.55))
                        t[3] = max(t[3], max(t[0], max(t[1], t[2])))
                    }
                } }
            }
        }
        let lit = 0.18 + 0.82 * br, ga = look.glass
        let skip = look.flush ? map.rows.filter { $0.contains("s") }.count : 0
        for (v, row) in map.rows.enumerated() {
            let chars = Array(row)
            for (ci, ch) in chars.enumerated() where ch != "." {
                if look.flush, ch == "s" { continue }
                let d = o(ci - chars.count / 2, v - skip), px = cx + d.0, py = cy + d.1
                if px < 0 || py < 0 || px >= st.pw || py >= st.ph { continue }
                let t = p + (py * st.pw + px) * 4
                if ch == "s" {
                    if glassOnly { continue }
                    let snowy = cap > 0 && v == 0 && turn == 0
                    t[0] = snowy ? 240 : 18; t[1] = snowy ? 246 : 58; t[2] = snowy ? 255 : 26; t[3] = 255
                } else {
                    if socketOnly { continue }
                    let add = ch == "h" ? 120 * br : 0
                    let emit = ga + (1 - ga) * br * 0.8, ia = 1 - ga
                    t[0] = UInt8(min(255, Self.q(col.r * lit + add) * emit + Double(t[0]) * ia))
                    t[1] = UInt8(min(255, Self.q(col.g * lit + add) * emit + Double(t[1]) * ia))
                    t[2] = UInt8(min(255, Self.q(col.b * lit + add) * emit + Double(t[2]) * ia))
                    t[3] = UInt8(min(255, 255 * ga + Double(t[3]) * ia))
                    t[3] = max(t[3], max(t[0], max(t[1], t[2])))
                }
            }
        }
    }

    private func drawSocket(_ st: Strip, _ p: UnsafeMutablePointer<UInt8>, _ i: Int, x: Double, y: Double) {
        if look.flush { return }
        let cx = Int(((x - st.x) * scale).rounded()), cy = Int(((y - st.y) * scale).rounded())
        let brass = look.type == .globe
        var top = Int32.max
        for s in socket[cur[i]] { top = min(top, s.dy) }
        for s in socket[cur[i]] {
            let px = cx + Int(s.dx), py = cy + Int(s.dy)
            if px < 0 || py < 0 || px >= st.pw || py >= st.ph { continue }
            let sh = Double(s.shade) / 255
            let snowy = cap > 0 && abs(bulbs[i].angle) < 0.8 && Int(s.dy - top) < cap
            if snowy { Self.over(p + (py * st.pw + px) * 4, 244, 248, 255, Double(s.cov) / 255) } else {
                Self.over(p + (py * st.pw + px) * 4, (brass ? 150 : 30) * sh, (brass ? 120 : 82) * sh, (brass ? 60 : 40) * sh, Double(s.cov) / 255)
            }
        }
    }

    private func drawGlass(_ st: Strip, _ p: UnsafeMutablePointer<UInt8>, _ i: Int, x: Double, y: Double, col: LRGB, br: Double, inten: Double, glowPass: Bool) {
        let cx = Int(((x - st.x) * scale).rounded()), cy = Int(((y - st.y) * scale).rounded())
        let g = glowOff[cur[i]]
        let reach = kr + Int(g.x.magnitude + g.y.magnitude) + 4
        if cx < -reach || cy < -reach || cx > st.pw + reach || cy > st.ph + reach { return }
        if glowPass {
            guard br > 0.02, look.glow > 0.01 else { return }
            let gx = cx + Int(g.x.rounded()), gy = cy + Int(g.y.rounded()), d = 2 * kr + 1
            let amp = br * (0.45 + 0.55 * inten) * (0.35 + 0.65 * look.glow)
            let ar = Int(col.r * amp * 0.62), ag = Int(col.g * amp * 0.62), ab = Int(col.b * amp * 0.62)
            let y0 = max(0, gy - kr), y1 = min(st.ph - 1, gy + kr), x0 = max(0, gx - kr), x1 = min(st.pw - 1, gx + kr)
            if y0 <= y1, x0 <= x1 {
                kernel.withUnsafeBufferPointer { kp in
                    for yy in y0...y1 {
                        var t = p + (yy * st.pw + x0) * 4
                        var ki = (yy - gy + kr) * d + (x0 - gx + kr)
                        for _ in x0...x1 {
                            let k = Int(kp[ki])
                            if k > 0 {
                                let r = min(255, Int(t[0]) + (ar * k) >> 8), g = min(255, Int(t[1]) + (ag * k) >> 8), b = min(255, Int(t[2]) + (ab * k) >> 8)
                                t[0] = UInt8(r); t[1] = UInt8(g); t[2] = UInt8(b)
                                t[3] = UInt8(max(Int(t[3]), max(r, max(g, b))))
                            }
                            t += 4; ki += 1
                        }
                    }
                }
            }
            return
        }
        let lit = 0.16 + 0.84 * br, ga = look.glass
        let emit = ga + (1 - ga) * br * 0.85
        for s in body[cur[i]] {
            let px = cx + Int(s.dx), py = cy + Int(s.dy)
            if px < 0 || py < 0 || px >= st.pw || py >= st.ph { continue }
            let cov = Double(s.cov) / 255, sh = Double(s.shade) / 255, hot = Double(s.core) / 255 * br * 0.78, sp = Double(s.spec) / 255 * (55 + 120 * br)
            var r = col.r * lit * sh, g = col.g * lit * sh, b = col.b * lit * sh
            r += (255 - r) * hot + sp; g += (255 - g) * hot + sp; b += (255 - b) * hot + sp
            let t = p + (py * st.pw + px) * 4
            let a = cov * ga, ia = 1 - a, e = cov * emit
            let nr = min(255, r * e + Double(t[0]) * ia), ng = min(255, g * e + Double(t[1]) * ia), nb = min(255, b * e + Double(t[2]) * ia)
            t[0] = UInt8(nr); t[1] = UInt8(ng); t[2] = UInt8(nb)
            t[3] = UInt8(min(255, max(255 * a + Double(t[3]) * ia, max(nr, max(ng, nb)))))
        }
    }

    // MARK: A frame

    /// Draws the string. `hang` 0...1 is how much of it is up (1 = all of it), `lit` 0...1 how far along the bulbs have
    /// been switched on, `inten` the pattern's intensity. Returns false when nothing changed since the last frame.
    @discardableResult
    func render(leds: [LightEngine.Led], hang: Double, lit: Double, inten: Double, scaleBrightness: Bool) -> Bool {
        let n = bulbs.count
        guard n > 0 else { return false }
        // where each bulb is, what colour and how bright
        var pos = [(x: Double, y: Double, show: Bool)](repeating: (0, 0, true), count: n)
        var col = [LRGB](repeating: LRGB(0, 0, 0), count: n), br = [Double](repeating: 0, count: n)
        let dripped = dripLeds(leds, n: n), src = dripped ?? leds
        let moving = hang < 0.9999
        let gone = 1 - max(0, min(1, hang))
        for i in 0..<n {
            let b = bulbs[i]
            if !moving { pos[i] = (b.x, b.y, true) } else if i < liftCount {
                pos[i] = (b.x, b.y - gone * lift, true)
            } else {
                // reeled in towards its string's first bulb: each one slides along, the loose end sagging behind
                let rs = runStart[i], rn = runLen[i]
                let s = Double(i - rs) - gone * Double(rn)
                if s < 0 { pos[i] = (0, 0, false) } else {
                    let j = rs + min(rn - 1, Int(s)), f = s - Double(j - rs), nb = bulbs[min(rs + rn - 1, j + 1)]
                    let tail = max(0, 1 - Double(rs + rn - 1 - i) / 8)
                    let droop = 12 * look.size * tail * tail * sin(.pi / 2 * min(1, gone * 5))
                    pos[i] = (bulbs[j].x + (nb.x - bulbs[j].x) * f, bulbs[j].y + (nb.y - bulbs[j].y) * f + droop, true)
                }
            }
            let li = leds.isEmpty ? 0 : (dripped != nil ? i : i % leds.count)
            if !leds.isEmpty, Double(i) < lit * Double(n) {
                let l = src[li]
                col[i] = look.rgbw ? l.c.rgbw : l.c
                br[i] = max(0, min(1, l.b)) * (scaleBrightness ? 0.35 + 0.65 * inten : 1)
            } else if !leds.isEmpty { col[i] = look.rgbw ? src[li].c.rgbw : src[li].c }
        }
        applyFilament(&col, &br)
        // a bulb that has swung is drawn with the sprite for where it points now
        var swung = false
        if cur.count != sprite.count { cur = sprite }
        if canSwing, swing.count == n, sprite.count == n {
            for i in 0..<n {
                let q = Int((swing[i] / Self.swingQuantum).rounded())
                if q != 0 { swung = true; cur[i] = spriteFor(bulbs[i].angle + Double(q) * Self.swingQuantum) } else { cur[i] = sprite[i] }
            }
        }
        // icicle drops hang as chains: the bulbs move with the cord, and the cord is drawn bent
        var drops: [[(x: Double, y: Double)]]?
        var shift = [Int](repeating: 0, count: 0)
        if chained, swing.prefix(liftCount).contains(where: { abs($0) > 0.002 }) {
            swung = true
            let hung = hungDrops()
            drops = dropLines(hung.node)
            shift = [Int](repeating: 0, count: liftCount)
            for i in 0..<liftCount {
                let dx = hung.bulb[i].x - bulbs[i].x, dy = hung.bulb[i].y - bulbs[i].y
                pos[i].x += dx; pos[i].y += dy
                shift[i] = Int((dx * 4).rounded()) &* 4099 &+ Int((dy * 4).rounded())
            }
        }
        var sig = moving ? Int(hang * 100_000) : 7
        for i in 0..<n {
            if i < shift.count { sig = (sig &* 131 &+ shift[i]) & 0x7FFF_FFFF_FFFF }
            sig = (sig &* 31 &+ Int(br[i] * 255) &* 65_537 &+ Int(col[i].r) &* 257 &+ Int(col[i].g) &* 17 &+ Int(col[i].b)) & 0x7FFF_FFFF_FFFF
            if swung { sig = (sig &* 131 &+ cur[i]) & 0x7FFF_FFFF_FFFF }
        }
        if sig == lastSig { return false }
        lastSig = sig

        for st in strips {
            let count = st.buf.count
            let eb = edgeBulbs, ew = edgeWires, isEdge = st.back
            func mine(_ i: Int) -> Bool { (i < eb) == isEdge }
            func myWire(_ i: Int) -> Bool { (i < ew) == isEdge }
            if !moving, swung {
                if st.wireCache == nil {
                    var c = [UInt8](repeating: 0, count: count)
                    // (an icicle's drops are left out: their cords bend, so they are drawn each frame)
                    let skip = look.type == .icicle ? max(0, liftWires - 1) : 0
                    c.withUnsafeMutableBufferPointer { cp in for (wi, w) in wires.enumerated() where wi >= skip && myWire(wi) { drawWire(st, cp.baseAddress!, w) } }
                    st.wireCache = c
                }
                st.buf = st.wireCache!
            } else if !moving {
                if st.cache == nil {
                    var c = [UInt8](repeating: 0, count: count)
                    c.withUnsafeMutableBufferPointer { cp in
                        let p = cp.baseAddress!
                        for (wi, w) in wires.enumerated() where myWire(wi) { drawWire(st, p, w) }
                        for i in 0..<n where mine(i) {
                            if look.retro { drawRetro(st, p, x: bulbs[i].x, y: bulbs[i].y, angle: bulbs[i].angle, col: col[i], br: 0, inten: inten, socketOnly: true, glassOnly: false) }
                            else { drawSocket(st, p, i, x: bulbs[i].x, y: bulbs[i].y) }
                        }
                    }
                    st.cache = c
                }
                st.buf = st.cache!
            } else {
                st.buf = [UInt8](repeating: 0, count: count)
            }
            st.buf.withUnsafeMutableBufferPointer { bp in
                let p = bp.baseAddress!
                if moving {
                    for (wi, w) in wires.prefix(liftWires).enumerated() where myWire(wi) {
                        let line = drops != nil && wi < drops!.count ? drops![wi] : w
                        drawWire(st, p, line.map { (x: $0.x, y: $0.y - gone * lift) })
                    }
                    var i = liftCount
                    while i < n {
                        let end = runStart[i] + runLen[i]
                        if mine(i) { drawWire(st, p, (i..<end).filter { pos[$0].show }.map { (x: pos[$0].x, y: pos[$0].y) }) }
                        i = end
                    }
                }
                if !look.retro {
                    if swung, !moving {
                        if look.type == .icicle, isEdge { for line in drops ?? Array(wires.prefix(max(0, liftWires - 1))) { drawWire(st, p, line) } }
                        for i in 0..<n where mine(i) { drawSocket(st, p, i, x: pos[i].x, y: pos[i].y) }
                    }
                    for i in 0..<n where pos[i].show && mine(i) { drawGlass(st, p, i, x: pos[i].x, y: pos[i].y, col: col[i], br: br[i], inten: inten, glowPass: true) }
                }
                for i in 0..<n where pos[i].show && mine(i) {
                    if look.retro {
                        drawRetro(st, p, x: pos[i].x, y: pos[i].y, angle: bulbs[i].angle, col: col[i], br: br[i], inten: inten, socketOnly: false, glassOnly: !moving)
                    } else {
                        if moving { drawSocket(st, p, i, x: pos[i].x, y: pos[i].y) }
                        drawGlass(st, p, i, x: pos[i].x, y: pos[i].y, col: col[i], br: br[i], inten: inten, glowPass: false)
                    }
                }
                // a window in front hides what hangs behind it
                for hole in st.holes where hole.count == 4 {
                    let x0 = max(0, Int(((hole[0] - st.x) * scale).rounded(.down))), x1 = min(st.pw, Int(((hole[2] - st.x) * scale).rounded(.up)))
                    let y0 = max(0, Int(((hole[1] - st.y) * scale).rounded(.down))), y1 = min(st.ph, Int(((hole[3] - st.y) * scale).rounded(.up)))
                    guard x0 < x1, y0 < y1 else { continue }
                    for yy in y0..<y1 { (p + (yy * st.pw + x0) * 4).update(repeating: 0, count: (x1 - x0) * 4) }
                }
            }
        }
        return true
    }

    /// Moves the strings on one app window without redrawing them: a strip's picture is relative to the strip, so only
    /// where it sits changes. Returns false if this scene has no string with that tag.
    func translate(tag: Int, dx: Double, dy: Double) -> Bool {
        var moved = false
        for p in parts where p.tag == tag && tag != 0 {
            for i in p.start..<(p.start + p.count) { bulbs[i].x += dx; bulbs[i].y += dy }
            wires[p.wire] = wires[p.wire].map { (x: $0.x + dx, y: $0.y + dy) }
            if let s = p.strip { strips[s].x += dx; strips[s].y += dy }
            moved = true
        }
        return moved
    }

    /// Forget the last frame (the next `render` draws even if nothing changed).
    func invalidate() { lastSig = -1 }

    func image(_ st: Strip) -> CGImage? {
        guard let provider = CGDataProvider(data: Data(st.buf) as CFData) else { return nil }
        return CGImage(width: st.pw, height: st.ph, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: st.pw * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}
