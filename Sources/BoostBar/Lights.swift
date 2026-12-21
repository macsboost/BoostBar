import Foundation
import Compression

// Holiday lights: the settings, the pattern engine, the gauge driver and the stream parser.
// Everything here is plain Foundation (no AppKit, no sockets), so `BoostBar --lights-selftest` can check it.
//
// The patterns are a port of the Santa picks page on macsboost.com (santa/index.html): one strand of bulbs treated as a
// 1-D strip of LEDs, each pattern setting every bulb's colour and brightness. They were written for that page, after
// the effects in Dave Plummer's NightDriverStrip (Dave's Garage); none of his code is used.

struct LRGB: Equatable {
    var r: Double, g: Double, b: Double       // 0...255
    init(_ r: Double, _ g: Double, _ b: Double) { self.r = r; self.g = g; self.b = b }
    static func hsv(_ h: Double, _ s: Double, _ v: Double) -> LRGB {
        func f(_ n: Double) -> Double { let k = (n + h * 6).truncatingRemainder(dividingBy: 6); return v - v * s * max(0, min(k, 4 - k, 1)) }
        return LRGB(f(5) * 255, f(3) * 255, f(1) * 255)
    }
    /// An RGBW bulb: the part all three channels share is shown by a warm-white emitter instead.
    var rgbw: LRGB { let w = min(r, g, b); return LRGB(r - w + w, g - w + w * 0.77, b - w + w * 0.43) }
}

enum LightPattern: String, CaseIterable {
    case cycle, twinkle, chase, meteor, scroll, stars, flicker, alternate, steady
    var title: String {
        switch self {
        case .cycle: return "Show (cycles through them all)"
        case .twinkle: return "Twinkle"
        case .chase: return "Marquee chase"
        case .meteor: return "Meteors"
        case .scroll: return "Color scroll"
        case .stars: return "Color stars"
        case .flicker: return "Candle flicker"
        case .alternate: return "Old-school blink"
        case .steady: return "Steady on"
        }
    }
}

enum LightPalette: String, CaseIterable {
    case classic, redgreen, candy, warm, icy, bluesilver, macsboost, rainbow, red, green, blue, cool
    var title: String {
        switch self {
        case .classic: return "Classic C9 bulbs"
        case .redgreen: return "Red & green"
        case .candy: return "Candy cane"
        case .warm: return "Warm white"
        case .icy: return "Icy blue"
        case .bluesilver: return "Blue & silver"
        case .macsboost: return "MacsBoost green"
        case .rainbow: return "Rainbow (RGB)"
        case .red: return "Red"
        case .green: return "Green"
        case .blue: return "Blue"
        case .cool: return "Cool white"
        }
    }
    /// nil is the rainbow: a hue per bulb, drifting.
    var colors: [LRGB]? {
        switch self {
        case .classic: return [LRGB(255, 36, 36), LRGB(40, 210, 70), LRGB(40, 110, 255), LRGB(255, 140, 20), LRGB(255, 214, 40)]
        case .redgreen: return [LRGB(255, 30, 40), LRGB(30, 220, 70)]
        case .candy: return [LRGB(255, 28, 40), LRGB(255, 255, 255)]
        case .warm: return [LRGB(255, 196, 110)]
        case .icy: return [LRGB(150, 220, 255), LRGB(60, 140, 255), LRGB(230, 245, 255)]
        case .bluesilver: return [LRGB(40, 90, 255), LRGB(215, 225, 240)]
        case .macsboost: return [LRGB(116, 251, 76), LRGB(86, 190, 55), LRGB(230, 255, 220)]
        case .rainbow: return nil
        case .red: return [LRGB(255, 30, 36)]
        case .green: return [LRGB(30, 220, 70)]
        case .blue: return [LRGB(40, 100, 255)]
        case .cool: return [LRGB(225, 238, 255)]
        }
    }
}

enum BulbType: Int, CaseIterable {
    case c9, c7, mini, led, globe, icicle, strip
    var title: String {
        switch self {
        case .c9: return "C9 (big outdoor bulbs)"
        case .c7: return "C7 (candle bulbs)"
        case .mini: return "Mini lights"
        case .led: return "5 mm LEDs"
        case .globe: return "G40 globes"
        case .icicle: return "Icicle lights"
        case .strip: return "LED strip"
        }
    }
}

/// What sets the bulbs' colours: a built-in pattern, a stream of frames over the network, or one of the meters.
enum LightSource: Int, CaseIterable {
    case pattern, stream, gauge, dmx
    var title: String { ["A pattern", "A light stream over the network (Plummer-compatible)", "A gauge", "DMX over IP (Art-Net and sACN)"][rawValue] }
}

enum GaugeMode: Int, CaseIterable {
    case bargraph, vu, intensity, speed, colour
    var title: String {
        ["Bargraph along the string", "VU meter from the middle", "The pattern's intensity", "The pattern's speed", "Colour, cold blue to hot red"][rawValue]
    }
}

/// The lights' settings (UserDefaults-backed, like `Prefs`).
enum LightPrefs {
    private static let d = UserDefaults.standard
    private static func b(_ k: String, _ def: Bool) -> Bool { d.object(forKey: k) as? Bool ?? def }
    private static func i(_ k: String, _ def: Int) -> Int { d.object(forKey: k) as? Int ?? def }
    private static func f(_ k: String, _ def: Double) -> Double { d.object(forKey: k) as? Double ?? def }

    /// The switch is in the bar (and so the lights can be hung at all).
    /// Until the user chooses, they are up in December (if `decemberAuto`) and down the rest of the year.
    static var enabled: Bool {
        get { d.object(forKey: "lights.enabled") as? Bool ?? (decemberAuto && Calendar.current.component(.month, from: Date()) == 12) }
        set { d.set(newValue, forKey: "lights.enabled") }
    }
    /// The switch's position.
    static var on: Bool { get { b("lights.on", true) } set { d.set(newValue, forKey: "lights.on") } }
    /// 0 = a toggle lever, 1 = a decorator rocker.
    static var switchStyle: Int { get { i("lights.switchStyle", 0) } set { d.set(newValue, forKey: "lights.switchStyle") } }
    /// 0 = the switch turns the lights on and off, 1 = it hangs them and takes them down.
    static var switchMode: Int { get { i("lights.switchMode", 1) } set { d.set(newValue, forKey: "lights.switchMode") } }
    static var type: BulbType { get { BulbType(rawValue: i("lights.type", 0)) ?? .c9 } set { d.set(newValue.rawValue, forKey: "lights.type") } }
    /// 0 = realistic, 1 = 8-bit retro.
    static var retro: Bool { get { b("lights.retro", false) } set { d.set(newValue, forKey: "lights.retro") } }
    static var pattern: LightPattern {
        get { LightPattern(rawValue: d.string(forKey: "lights.pattern") ?? "") ?? .cycle } set { d.set(newValue.rawValue, forKey: "lights.pattern") }
    }
    static var palette: LightPalette {
        get { LightPalette(rawValue: d.string(forKey: "lights.palette") ?? "") ?? .classic } set { d.set(newValue.rawValue, forKey: "lights.palette") }
    }
    /// 10...100, as on the Santa page.
    static var intensity: Double { get { f("lights.intensity", 70) } set { d.set(newValue, forKey: "lights.intensity") } }
    static var speed: Double { get { f("lights.speed", 50) } set { d.set(newValue, forKey: "lights.speed") } }
    /// How solid the glass is, 0...100 (lower lets the desktop show through the bulbs).
    static var glass: Double { get { f("lights.glass", 85) } set { d.set(newValue, forKey: "lights.glass") } }
    static var glow: Double { get { f("lights.glow", 70) } set { d.set(newValue, forKey: "lights.glow") } }
    static var rgbw: Bool { get { b("lights.rgbw", false) } set { d.set(newValue, forKey: "lights.rgbw") } }
    /// The string along the screen's own edge: 0 = none, 1 = along the top, 2 = all the way round.
    static var edge: Int {
        get { d.object(forKey: "lights.edge") as? Int ?? [1, 2, 0][max(0, min(2, i("lights.placement", b("lights.perimeter", false) ? 1 : 0)))] }
        set { d.set(newValue, forKey: "lights.edge") }
    }
    /// A string along the top of each app window as well (on its own, or with the screen's).
    static var onWindows: Bool {
        get { d.object(forKey: "lights.onWindows") as? Bool ?? true }
        set { d.set(newValue, forKey: "lights.onWindows") }
    }
    /// Snow has its own switch (Settings and the menu) instead of following the light switch.
    static var snowOwnSwitch: Bool { get { b("lights.snowOwnSwitch", false) } set { d.set(newValue, forKey: "lights.snowOwnSwitch") } }
    /// Snow's own switch, used when `snowOwnSwitch` is on.
    static var snowOn: Bool { get { b("lights.snowOn", true) } set { d.set(newValue, forKey: "lights.snowOn") } }
    /// Whether snow may fall: with its own switch, that switch alone (lights or not); otherwise the lights have to be
    /// up and switched on, so the light switch turns the snow off too.
    static var snowActive: Bool { snowOn && (snowOwnSwitch || (enabled && on)) }
    /// Keep the lights in step with the other machines of the ClipBridge group (LightsSync.swift). Read ten times a
    /// second, so a change takes effect at once.
    static var sync: Bool { get { b("lights.sync", true) } set { d.set(newValue, forKey: "lights.sync") } }

    /// Once per install: strings along the top of each app window became the default in 1.3.163, so they come on once
    /// for everyone (even where they had been turned off). After that the user's choice stands.
    ///
    /// Also once per install, the first time BoostBar runs in a December: light snow, switched on. After that the
    /// snow settings are the user's and nothing changes them again.
    static func migrate() {
        if !d.bool(forKey: "lights.onWindowsDefaulted") {
            d.set(true, forKey: "lights.onWindows")
            d.set(true, forKey: "lights.onWindowsDefaulted")
        }
        // snow piling up became the default in 1.3.164: on once for everyone, then the user's choice stands
        if !d.bool(forKey: "lights.snowPilesDefaulted") {
            d.set(true, forKey: "lights.snowPiles")
            d.set(true, forKey: "lights.snowPilesDefaulted")
        }
        // 1.3.165: the Snow tick is snow's off, so the amount list has no Off; an amount of Off becomes Snow unticked
        if !d.bool(forKey: "lights.snowOffMoved") {
            if let n = d.object(forKey: "lights.snow") as? Int, n == 0 {
                d.set(false, forKey: "lights.snowOn")
                d.set(1, forKey: "lights.snow")
            }
            d.set(true, forKey: "lights.snowOffMoved")
        }
        if !d.bool(forKey: "lights.decemberSnowSet"), Calendar.current.component(.month, from: Date()) == 12 {
            d.set(1, forKey: "lights.snow")
            d.set(true, forKey: "lights.snowOn")
            d.set(true, forKey: "lights.decemberSnowSet")
        }
    }
    /// The screen-edge choice the way the scene takes it: 0 = top, 1 = all round, 2 = no edge string.
    static var placement: Int { [2, 0, 1][max(0, min(2, edge))] }
    /// In December the lights go up without being asked (until the user says otherwise).
    static var decemberAuto: Bool { get { b("lights.decemberAuto", true) } set { d.set(newValue, forKey: "lights.decemberAuto") } }
    /// How see-through the whole string is, 0 (solid) to 90.
    static var transparency: Double { get { f("lights.transparency", 0) } set { d.set(newValue, forKey: "lights.transparency") } }
    /// No wire or sockets: just the bulbs, poking in flush from the edge.
    static var flush: Bool { get { b("lights.flush", false) } set { d.set(newValue, forKey: "lights.flush") } }
    /// The strings the user hung themselves: "display,x0,y0,x1,y1" (fractions of that display), separated by ";".
    static var strings: [LightString] {
        get { (d.string(forKey: "lights.strings") ?? "").split(separator: ";").compactMap { LightString(String($0)) } }
        set { d.set(newValue.map(\.text).joined(separator: ";"), forKey: "lights.strings") }
    }
    static var size: Double { get { f("lights.size", 100) } set { d.set(newValue, forKey: "lights.size") } }
    static var spacing: Double { get { f("lights.spacing", 100) } set { d.set(newValue, forKey: "lights.spacing") } }
    static var swag: Double { get { f("lights.swag", 14) } set { d.set(newValue, forKey: "lights.swag") } }
    /// Filament glow: how long a bulb's afterglow lasts when it goes off, 0 to 1 second (0: bulbs switch at once).
    static var filament: Double { get { max(0, min(1, f("lights.filament", 0.25))) } set { d.set(newValue, forKey: "lights.filament") } }
    static var allDisplays: Bool { get { b("lights.allDisplays", true) } set { d.set(newValue, forKey: "lights.allDisplays") } }
    static var hideFromCapture: Bool { get { b("lights.hideFromCapture", false) } set { d.set(newValue, forKey: "lights.hideFromCapture") } }
    static var overFullScreen: Bool { get { b("lights.overFullScreen", false) } set { d.set(newValue, forKey: "lights.overFullScreen") } }

    static var source: LightSource { get { LightSource(rawValue: i("lights.source", 0)) ?? .pattern } set { d.set(newValue.rawValue, forKey: "lights.source") } }
    static var gaugeMode: GaugeMode { get { GaugeMode(rawValue: i("lights.gaugeMode", 0)) ?? .bargraph } set { d.set(newValue.rawValue, forKey: "lights.gaugeMode") } }
    /// -1 = whatever the boost gauge reads; otherwise a `BoostMetric` raw value.
    static var gaugeMetric: Int { get { i("lights.gaugeMetric", -1) } set { d.set(newValue, forKey: "lights.gaugeMetric") } }

    static var streamPort: Int { get { i("lights.streamPort", 49152) } set { d.set(newValue, forKey: "lights.streamPort") } }
    static var streamLAN: Bool { get { b("lights.streamLAN", false) } set { d.set(newValue, forKey: "lights.streamLAN") } }
    /// The byte order of the numbers in a frame's header. Little-endian is what the ESP32 strips and their senders use.
    static var streamBigEndian: Bool { get { b("lights.streamBigEndian", false) } set { d.set(newValue, forKey: "lights.streamBigEndian") } }
    /// A stream with a different bulb count: false = one to one from the first bulb, true = stretched to fit.
    static var streamStretch: Bool { get { b("lights.streamStretch", false) } set { d.set(newValue, forKey: "lights.streamStretch") } }

    /// The DMX universe the first bulb is in; -1 = the lowest one heard.
    static var dmxUniverse: Int { get { i("lights.dmxUniverse", -1) } set { d.set(newValue, forKey: "lights.dmxUniverse") } }
    /// Four DMX channels a bulb (red, green, blue, white) instead of three.
    static var dmxRGBW: Bool { get { b("lights.dmxRGBW", false) } set { d.set(newValue, forKey: "lights.dmxRGBW") } }
    /// The snow the weather calls for, 0 (none) to 3 (heavy): by how fast it is coming down (water equivalent), medium
    /// when the report gives no rate, and light for sleet.
    static func snowFor(snowing: Bool, sleet: Bool, rateMMH: Double?) -> Int {
        if sleet { return 1 }
        guard snowing else { return 0 }
        guard let r = rateMMH, r > 0 else { return 2 }
        return r >= 2.5 ? 3 : (r >= 0.5 ? 2 : 1)
    }
    /// Also send the bulbs' colours to the computer's RGB hardware through OpenRGB's SDK server.
    static var openRGB: Bool { get { b("lights.openRGB", false) } set { d.set(newValue, forKey: "lights.openRGB") } }
    /// Where OpenRGB's SDK server is: "host:port".
    static var openRGBAddress: String { get { d.string(forKey: "lights.openRGBAddress") ?? "127.0.0.1:6742" } set { d.set(newValue, forKey: "lights.openRGBAddress") } }
    /// 0 = off, 1 = light, 2 = medium, 3 = heavy, 4 = whatever the weather is doing.
    /// Untouched, Light in December and Use the weather otherwise; the first December writes Light once (see `migrate`).
    static var snow: Int { get { i("lights.snow", Calendar.current.component(.month, from: Date()) == 12 ? 1 : 4) } set { d.set(newValue, forKey: "lights.snow") } }
    /// The weather's wind blows the falling snow (when the weather gauge is on).
    static var snowWind: Bool { get { b("lights.snowWind", true) } set { d.set(newValue, forKey: "lights.snowWind") } }
    /// How fast the snow drifts sideways, in points a second, for a wind of `speedMS` metres a second blowing from
    /// `fromDeg` (compass degrees), with north at the top of the screen: a west wind carries it right. Only the
    /// east-west part of the wind shows, and it is capped so the snow still falls.
    static func snowDrift(speedMS: Double, fromDeg: Double) -> Double {
        max(-120, min(120, -sin(fromDeg * .pi / 180) * speedMS * 12))
    }
    /// The screen-edge string hangs in front of everything. Off: it hangs on the desktop, behind windows (and, on the
    /// Mac, behind the desktop's icons and widgets).
    static var foreground: Bool { get { b("lights.foreground", true) } set { d.set(newValue, forKey: "lights.foreground") } }
    /// Where the screen-edge string hangs: 0 = foreground (over everything), 1 = mid (behind app windows, in front
    /// of the desktop's icons and widgets), 2 = background (on the desktop itself, behind those too).
    static var layer: Int {
        get { max(0, min(2, d.object(forKey: "lights.layer") as? Int ?? (foreground ? 0 : 2))) }
        set { d.set(newValue, forKey: "lights.layer") }
    }
    /// The bulbs swing: each is a little pendulum that windows being dragged, the pointer and the Mac's own motion push.
    static var physics: Bool { get { b("lights.physics", true) } set { d.set(newValue, forKey: "lights.physics") } }
    /// The MacBook's motion sensor leans and sways the bulbs (where it has one).
    static var tilt: Bool { get { b("lights.tilt", true) } set { d.set(newValue, forKey: "lights.tilt") } }
    /// The MacBook's motion sensor moves the snow too: tilting it sends the falling snow and the drifts downhill, as
    /// on Android, and a shake throws the flakes about and knocks snow off the drifts (where it has the sensor).
    static var snowTilt: Bool { get { b("lights.snowTilt", true) } set { d.set(newValue, forKey: "lights.snowTilt") } }
    /// Whether this Mac has the motion sensor (looked up once).
    static let hasTiltSensor: Bool = {
        #if APPSTORE
        return false
        #else
        return ShakeDetector.hasSensor
        #endif
    }()
    /// Hidden-wire bulbs hang at a slant and swing like the wired ones: with the tilt on, where the Mac has the
    /// sensor, or else with the swinging on. Otherwise they stick straight in.
    static var flushSways: Bool { physics && (hasTiltSensor ? tilt : true) }
    /// Icicle lights drip: every moving pattern runs down all the drops, instead of along the string drop by drop.
    static var drip: Bool { get { b("lights.drip", true) } set { d.set(newValue, forKey: "lights.drip") } }
    /// How fast icicle lights drip: 0 = off, 1 = low, 2 = medium, 3 = high. (Before this there was only the Drip tick
    /// box: ticked counts as medium, unticked as off.)
    static var dripSpeed: Int {
        get { max(0, min(3, d.object(forKey: "lights.dripSpeed") as? Int ?? (drip ? 2 : 0))) }
        set { d.set(newValue, forKey: "lights.dripSpeed") }
    }
    /// The delay from one icicle bulb to the next, in seconds, for a drip speed (0 = no drip).
    static func dripDelay(_ speed: Int) -> Double { [0, 0.2, 0.12, 0.06][max(0, min(3, speed))] }
    static var snowWisps: Bool { get { b("lights.snowWisps", true) } set { d.set(newValue, forKey: "lights.snowWisps") } }
    static var snowPiles: Bool { get { b("lights.snowPiles", true) } set { d.set(newValue, forKey: "lights.snowPiles") } }
}

/// A string of lights the user hung: two ends, as fractions of a display's width and height.
struct LightString: Equatable {
    var display = 0
    var x0 = 0.0, y0 = 0.0, x1 = 0.0, y1 = 0.0
    init(display: Int, x0: Double, y0: Double, x1: Double, y1: Double) { self.display = display; self.x0 = x0; self.y0 = y0; self.x1 = x1; self.y1 = y1 }
    init?(_ text: String) {
        let p = text.split(separator: ",").compactMap { Double($0) }
        guard p.count == 5 else { return nil }
        display = Int(p[0]); x0 = p[1]; y0 = p[2]; x1 = p[3]; y1 = p[4]
    }
    var text: String { String(format: "%d,%.4f,%.4f,%.4f,%.4f", display, x0, y0, x1, y1) }
}

/// A small seeded generator (xorshift64), the same on the Mac and on Windows, so a pattern run can be compared.
struct LRand {
    var s: UInt64
    mutating func next() -> Double {
        s ^= s << 13; s ^= s >> 7; s ^= s << 17
        return Double(s >> 11) / 9007199254740992.0
    }
}

final class LightEngine {
    struct Led { var c = LRGB(255, 255, 255); var b = 0.0; var d = 0.0; var k = LRGB(255, 255, 255) }

    private(set) var leds: [Led] = []
    var pattern = LightPattern.cycle { didSet { if pattern != oldValue { restart() } } }
    var palette = LightPalette.classic
    /// 0.1 ... 1
    var intensity = 0.7
    var speed = 0.5
    private(set) var t = 0.0
    private var cur: LightPattern?
    private var curAt = 0.0
    private var meteors: [(p: Double, c: Int)] = []
    private var rng: LRand
    static let order: [LightPattern] = [.twinkle, .chase, .meteor, .scroll, .stars, .alternate, .flicker]
    static let showSeconds = 18.0

    init(seed: UInt64 = 0x9E3779B97F4A7C15) { rng = LRand(s: seed) }

    var count: Int { leds.count }
    /// Which way the pattern on the bulbs now travels along the string: -1 towards the first bulb (the marquee chase
    /// and the colour scroll), +1 away from it (the meteors, and the rest, which don't travel).
    var travel: Int { showing == .chase || showing == .scroll ? -1 : 1 }
    /// The pattern on the bulbs right now (the Show's current one).
    var showing: LightPattern { pattern == .cycle ? (cur ?? .twinkle) : pattern }

    func resize(_ n: Int) {
        guard n != leds.count else { return }
        while leds.count < n { var l = Led(); l.c = colorAt(leds.count); leds.append(l) }
        if leds.count > n { leds.removeLast(leds.count - n) }
        meteors = []
    }

    func restart() { cur = nil; for i in leds.indices { leds[i].d = 0; leds[i].b = 0 } }

    func colorAt(_ i: Int) -> LRGB {
        if let p = palette.colors { return p[((i % p.count) + p.count) % p.count] }
        return LRGB.hsv((Double(i) / 14 + t * 0.05).truncatingRemainder(dividingBy: 1), 1, 1)
    }

    private func R() -> Double { rng.next() }

    func step(_ dt: Double) {
        t += dt
        var pat = pattern
        if pat == .cycle {
            if cur == nil || t - curAt > Self.showSeconds {
                let i = cur.flatMap { Self.order.firstIndex(of: $0) } ?? -1
                cur = Self.order[(i + 1) % Self.order.count]; curAt = t
            }
            pat = cur ?? .twinkle
        }
        let n = leds.count, sp = speed, inten = intensity
        guard n > 0 else { return }
        switch pat {
        case .cycle, .steady:
            for i in 0..<n { leds[i].c = colorAt(i); leds[i].b = 1 }
        case .alternate:
            let ph = Int(floor(t * (0.6 + 2.4 * sp))) & 1
            for i in 0..<n { leds[i].c = colorAt(i); leds[i].b = (i & 1) == ph ? 1 : 0.06 }
        case .chase:        // theater marquee: every third bulb lit, marching along
            let off = Int(floor(t * (2 + 12 * sp)))
            for i in 0..<n { leds[i].c = colorAt((i + off) / 3); leds[i].b = (i + off) % 3 == 0 ? 1 : 0.08 }
        case .scroll:       // the palette marching round the strand, in blocks of the same colour
            let off = t * (1 + 9 * sp)
            for i in 0..<n {
                leds[i].c = palette.colors != nil ? colorAt(Int(floor((Double(i) + off) / 2)))
                    : LRGB.hsv(((Double(i) + off) / 24).truncatingRemainder(dividingBy: 1), 1, 1)
                leds[i].b = 1
            }
        case .twinkle:      // bulbs come on in a colour, hold, then fade out; about a quarter to half of them lit
            let want = Double(n) * (0.18 + 0.32 * inten), rate = 0.6 + 2.4 * sp
            var lit = 0.0
            for l in leds where l.d > 0 { lit += 1 }
            for i in 0..<n {
                if leds[i].d > 0 {
                    leds[i].d -= dt * rate * 0.5; leds[i].b = min(1, leds[i].d * 2.2)
                    if leds[i].d <= 0 { leds[i].d = 0; leds[i].b = 0 }
                } else if lit < want && R() < dt * rate * 0.9 {
                    leds[i].d = 1; leds[i].b = 1; leds[i].c = colorAt(Int(floor(R() * 7))); lit += 1
                } else { leds[i].b = 0; leds[i].c = colorAt(i) }
            }
        case .stars:        // pops of white that settle into a colour and fade
            let rate = 0.6 + 2.6 * sp
            for i in 0..<n {
                if leds[i].d > 0 {
                    leds[i].d -= dt * rate * 0.6
                    let age = 1 - leds[i].d
                    leds[i].c = age < 0.12 ? LRGB(255, 255, 255) : leds[i].k
                    leds[i].b = max(0, leds[i].d)
                } else if R() < dt * rate * (0.03 + 0.06 * inten) {
                    leds[i].d = 1; leds[i].k = colorAt(Int(floor(R() * 7)))
                } else { leds[i].b = 0; leds[i].c = colorAt(i) }
            }
        case .flicker:      // candles: warm, uneven, never quite out
            for i in 0..<n {
                let fi = Double(i)
                leds[i].c = palette.colors != nil && palette != .classic ? colorAt(i) : LRGB(255, 160 + 40 * sin(fi), 70)
                let nz = sin(t * (3 + 9 * sp) + fi * 1.7) * 0.5 + sin(t * (5 + 13 * sp) + fi * 4.1) * 0.3 + (R() - 0.5) * 0.25
                leds[i].b = max(0.25, min(1, 0.72 + 0.3 * nz))
            }
        case .meteor:       // a few meteors circling the strand, their tails breaking up as they fade
            if meteors.count != 3 { meteors = (0..<3).map { (p: Double($0) * Double(n) / 3, c: $0) } }
            let fade = pow(0.08, dt * (0.8 + 2 * sp))
            for i in 0..<n where R() < 0.6 { leds[i].b *= fade }
            for m in meteors.indices {
                meteors[m].p = (meteors[m].p + dt * (6 + 40 * sp)).truncatingRemainder(dividingBy: Double(n))
                for k in 0..<2 {
                    let i = ((Int(floor(meteors[m].p)) - k) % n + n) % n
                    leds[i].c = colorAt(meteors[m].c); leds[i].b = 1
                }
            }
        }
    }

    /// A number that changes when any bulb does (for comparing a run between the Mac and Windows).
    var checksum: Int {
        var s = 0
        for (i, l) in leds.enumerated() {
            s = (s &* 31 &+ Int((l.b * 100).rounded()) &+ Int(l.c.r.rounded()) &* 3 &+ Int(l.c.g.rounded()) &* 5 &+ Int(l.c.b.rounded()) &* 7 &+ i) % 1_000_000_007
        }
        return s
    }
}

/// A meter's reading (0...1) shown on the string.
final class GaugeDriver {
    private(set) var level = 0.0
    private(set) var peak = 0.0
    private var peakAge = 0.0

    /// Fast up (about 100 ms), slower down (about 400 ms); the peak bulb hangs for a moment and then sinks.
    func feed(_ v: Double, dt: Double) {
        let x = max(0, min(1, v))
        let k = 1 - exp(-dt / (x > level ? 0.1 : 0.4))
        level += (x - level) * k
        if level >= peak { peak = level; peakAge = 0 } else {
            peakAge += dt
            if peakAge > 1.2 { peak = max(level, peak - dt * 0.5) }
        }
    }

    static func heat(_ x: Double) -> LRGB { LRGB.hsv((1 - max(0, min(1, x))) * 0.62, 1, 1) }

    static func barColor(_ f: Double) -> LRGB {
        f < 0.6 ? LRGB(40, 210, 70) : (f < 0.85 ? LRGB(255, 214, 40) : LRGB(255, 36, 36))
    }

    func fill(_ leds: inout [LightEngine.Led], mode: GaugeMode) {
        let n = leds.count
        guard n > 0 else { return }
        switch mode {
        case .bargraph:
            let lit = level * Double(n), pk = min(n - 1, Int(peak * Double(n)))
            for i in 0..<n {
                let f = Double(i) / Double(max(1, n - 1))
                leds[i].c = Self.barColor(f)
                leds[i].b = Double(i) < lit ? 1 : (Double(i) < lit + 1 ? max(0.05, lit - floor(lit)) : 0.05)
                if i == pk, peak > level + 0.02 { leds[i].c = LRGB(255, 255, 255); leds[i].b = 1 }
            }
        case .vu:
            let half = Double(n) / 2
            for i in 0..<n {
                let dist = abs(Double(i) + 0.5 - half) / half
                leds[i].c = Self.barColor(dist)
                leds[i].b = dist <= level ? 1 : 0.05
            }
        case .colour:
            let c = Self.heat(level)
            for i in 0..<n { leds[i].c = c; leds[i].b = 0.35 + 0.65 * level }
        case .intensity, .speed:
            break       // these drive the pattern engine instead
        }
    }
}

// MARK: - OpenRGB

/// The part of the OpenRGB SDK's network protocol the lights use, as a client (see OpenRGB's OpenRGBSDK.md): every
/// packet is "ORGB", the device index, the packet ID and the data size (each four bytes, low byte first), then the data.
/// BoostBar asks for protocol version 0, the plainest form of a device's description, and reads only its name and how
/// many LEDs it has.
enum OpenRGBProto {
    static let requestCount: UInt32 = 0, requestData: UInt32 = 1, setName: UInt32 = 50, listUpdated: UInt32 = 100
    static let updateLEDs: UInt32 = 1050, setCustomMode: UInt32 = 1100
    struct Device: Equatable { var name: String; var leds: Int }

    static func le(_ v: UInt32, _ n: Int = 4) -> [UInt8] { (0..<n).map { UInt8(truncatingIfNeeded: v >> UInt32(8 * $0)) } }

    static func packet(device: Int, id: UInt32, data: [UInt8] = []) -> [UInt8] {
        Array("ORGB".utf8) + le(UInt32(device)) + le(id) + le(UInt32(data.count)) + data
    }

    /// UpdateLEDs data: its own size, the number of colours, then red, green, blue and a spare byte for each.
    static func ledData(_ rgb: [UInt8]) -> [UInt8] {
        let n = rgb.count / 3
        var o = le(UInt32(4 + 2 + 4 * n)) + le(UInt32(n), 2)
        for i in 0..<n { o += [rgb[3 * i], rgb[3 * i + 1], rgb[3 * i + 2], 0] }
        return o
    }

    /// A device's description (protocol 0) down to what the lights need. nil if it doesn't read as one.
    static func parseController(_ d: [UInt8]) -> Device? {
        var at = 0
        func u16() -> Int? { guard at + 2 <= d.count else { return nil }; at += 2; return Int(d[at - 2]) | Int(d[at - 1]) << 8 }
        func skip(_ n: Int) -> Bool { guard n >= 0, at + n <= d.count else { return false }; at += n; return true }
        func str() -> String? {
            guard let n = u16(), at + n <= d.count else { return nil }
            let s = String(decoding: d[at..<(at + max(0, n - 1))], as: UTF8.self)
            at += n
            return s
        }
        guard skip(8), let name = str(), str() != nil, str() != nil, str() != nil, str() != nil, let modes = u16(), skip(4) else { return nil }
        for _ in 0..<modes { guard str() != nil, skip(36), let n = u16(), skip(4 * n) else { return nil } }
        guard let zones = u16() else { return nil }
        for _ in 0..<zones { guard str() != nil, skip(16), let m = u16(), skip(m) else { return nil } }
        guard let leds = u16() else { return nil }
        for _ in 0..<leds { guard str() != nil, skip(4) else { return nil } }
        guard let colors = u16(), at + 4 * colors <= d.count else { return nil }
        return Device(name: name, leds: colors)
    }

    /// A made-up device's description, for the self-test.
    static func sampleController(name: String, leds: Int) -> [UInt8] {
        func s(_ t: String) -> [UInt8] { le(UInt32(t.utf8.count + 1), 2) + Array(t.utf8) + [0] }
        var o = le(0) + le(0) + s(name) + s("A test device") + s("1.0") + s("123") + s("HID: test")
        o += le(1, 2) + le(0) + s("Direct") + [UInt8](repeating: 0, count: 36) + le(0, 2)
        o += le(1, 2) + s("Strip") + [UInt8](repeating: 0, count: 16) + le(0, 2)
        o += le(UInt32(leds), 2)
        for i in 0..<leds { o += s("LED \(i)") + le(0) }
        return o + le(UInt32(leds), 2) + [UInt8](repeating: 0, count: 4 * leds)
    }

    /// The string of bulbs spread over a device with `count` LEDs: red, green, blue for each, all dark when off.
    static func colors(for leds: [LightEngine.Led], count: Int, on: Bool, scale: Double) -> [UInt8] {
        var o = [UInt8](repeating: 0, count: 3 * max(0, count))
        guard on, !leds.isEmpty, count > 0 else { return o }
        for j in 0..<count {
            let l = leds[min(leds.count - 1, j * leds.count / count)], k = max(0, min(1, l.b)) * scale
            o[3 * j] = UInt8(max(0, min(255, l.c.r * k))); o[3 * j + 1] = UInt8(max(0, min(255, l.c.g * k))); o[3 * j + 2] = UInt8(max(0, min(255, l.c.b * k)))
        }
        return o
    }
}

// MARK: - DMX over IP

/// One universe of DMX levels from the network: an Art-Net ArtDmx packet (UDP 6454) or an sACN / E1.31 data packet
/// (UDP 5568).
struct DMXPacket: Equatable {
    var universe: Int
    var data: [UInt8]
    private static let artID: [UInt8] = [65, 114, 116, 45, 78, 101, 116, 0]     // "Art-Net" and a zero
    private static let acnID: [UInt8] = Array("ASC-E1.17".utf8)

    static func parse(_ b: [UInt8]) -> DMXPacket? {
        if b.count >= 18, Array(b[0..<8]) == artID {
            guard b[8] == 0x00, b[9] == 0x50 else { return nil }        // only ArtDmx (OpCode 0x5000, low byte first)
            let len = min(512, Int(b[16]) << 8 | Int(b[17]), b.count - 18)
            return DMXPacket(universe: Int(b[14]) | Int(b[15] & 0x7F) << 8, data: Array(b[18..<(18 + len)]))
        }
        if b.count >= 126, b[0] == 0, b[1] == 0x10, Array(b[4..<13]) == acnID {
            // root vector 4 (data), framing vector 2 (DMP), DMP vector 2 (set property), start code 0 (levels)
            guard Array(b[18..<22]) == [0, 0, 0, 4], Array(b[40..<44]) == [0, 0, 0, 2], b[117] == 2, b[125] == 0 else { return nil }
            let len = min(512, max(0, (Int(b[123]) << 8 | Int(b[124])) - 1), b.count - 126)
            return DMXPacket(universe: Int(b[113]) << 8 | Int(b[114]), data: Array(b[126..<(126 + len)]))
        }
        return nil
    }

    static func artNet(universe: Int, data: [UInt8]) -> [UInt8] {
        artID + [0x00, 0x50, 0, 14, 0, 0, UInt8(universe & 255), UInt8(universe >> 8 & 0x7F), UInt8(data.count >> 8), UInt8(data.count & 255)] + data
    }

    static func sacn(universe: Int, data: [UInt8]) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: 126)
        b[1] = 0x10; b.replaceSubrange(4..<13, with: acnID); b[21] = 4; b[43] = 2; b[108] = 100
        b[113] = UInt8(universe >> 8 & 255); b[114] = UInt8(universe & 255)
        b[117] = 2; b[118] = 0xa1; b[122] = 1; b[123] = UInt8((data.count + 1) >> 8); b[124] = UInt8((data.count + 1) & 255)
        return b + data
    }
}

/// The universes heard so far, and the bulbs they light: three channels a bulb (170 bulbs to a universe) or four with
/// white (128), each universe carrying on where the one before stopped.
struct DMXState {
    var universes: [Int: [UInt8]] = [:]
    mutating func take(_ p: DMXPacket) { universes[p.universe] = p.data }
    /// The universe the first bulb is in: the one asked for, or the lowest heard.
    func first(_ asked: Int) -> Int { asked >= 0 ? asked : (universes.keys.min() ?? 0) }

    func fill(_ leds: inout [LightEngine.Led], first: Int, rgbw: Bool) {
        let cpb = rgbw ? 4 : 3, per = 512 / cpb
        for i in leds.indices {
            let o = (i % per) * cpb
            guard let u = universes[first + i / per], o + cpb <= u.count else { leds[i].b = 0; continue }
            var r = Double(u[o]), g = Double(u[o + 1]), b = Double(u[o + 2])
            if rgbw { let w = Double(u[o + 3]); r = min(255, r + w); g = min(255, g + w * 0.77); b = min(255, b + w * 0.43) }
            let top = max(r, g, b)
            if top <= 0 { leds[i].b = 0; continue }
            leds[i].c = LRGB(r / top * 255, g / top * 255, b / top * 255)
            leds[i].b = top / 255
        }
    }
}

// MARK: - The Plummer-compatible stream

/// One frame of colours from the network: the format NightDriverStrip accepts on TCP port 49152 (see the
/// NightDriverServer README). Header: WORD command (3), WORD channel, DWORD LED count, 64-bit seconds, 64-bit
/// microseconds; then three bytes (R, G, B) per LED. A compressed frame wraps that: DWORD 0x44415645, DWORD compressed
/// length, DWORD original length, DWORD 0x12345678, then a zlib stream.
struct StreamFrame: Equatable {
    var channel: Int
    var seconds: UInt64
    var micros: UInt64
    var rgb: [UInt8]
    var count: Int { rgb.count / 3 }
}

enum StreamError: Error, Equatable {
    case badCommand(UInt16)
    case tooManyLEDs(Int)
    case badCompressedFrame
}

struct StreamParser {
    static let command: UInt16 = 3
    static let compressedTag: UInt32 = 0x4441_5645
    static let maxLEDs = 8192
    static let headerBytes = 24

    var bigEndian: Bool
    private var buf: [UInt8] = []
    /// The last bad header reads as a valid one in the other byte order (so the byte-order switch is probably wrong).
    private(set) var looksSwapped = false

    init(bigEndian: Bool) { self.bigEndian = bigEndian }

    private func u16(_ at: Int) -> UInt16 {
        bigEndian ? UInt16(buf[at]) << 8 | UInt16(buf[at + 1]) : UInt16(buf[at + 1]) << 8 | UInt16(buf[at])
    }
    private func u32(_ at: Int) -> UInt32 {
        var v: UInt32 = 0
        for i in 0..<4 { v = v << 8 | UInt32(buf[at + (bigEndian ? i : 3 - i)]) }
        return v
    }
    private func u64(_ at: Int) -> UInt64 {
        var v: UInt64 = 0
        for i in 0..<8 { v = v << 8 | UInt64(buf[at + (bigEndian ? i : 7 - i)]) }
        return v
    }

    /// Bytes from the socket in, whole frames out. Throws on anything that isn't a frame (the connection is dropped).
    mutating func feed(_ bytes: [UInt8]) throws -> [StreamFrame] {
        buf.append(contentsOf: bytes)
        var out: [StreamFrame] = []
        var at = 0
        defer { if at > 0 { buf.removeFirst(min(at, buf.count)) } }
        while buf.count - at >= 4 {
            let left = buf.count - at
            let tag = u32(at)
            if tag == Self.compressedTag {
                if left < 16 { break }
                let comp = Int(u32(at + 4)), orig = Int(u32(at + 8))
                let most = Self.headerBytes + 3 * Self.maxLEDs
                guard comp > 0, comp <= most + 1024, orig >= Self.headerBytes, orig <= most else { throw StreamError.badCompressedFrame }
                if left < 16 + comp { break }
                guard let raw = Self.inflate(Array(buf[(at + 16)..<(at + 16 + comp)]), size: orig) else { throw StreamError.badCompressedFrame }
                var inner = StreamParser(bigEndian: bigEndian)
                let frames = try inner.feed(raw)
                guard frames.count == 1 else { throw StreamError.badCompressedFrame }
                out.append(frames[0])
                at += 16 + comp
                continue
            }
            let cmd = u16(at)
            guard cmd == Self.command else {
                looksSwapped = cmd == 0x0300 || tag == 0x4556_4144
                throw StreamError.badCommand(cmd)
            }
            if left < Self.headerBytes { break }
            let count = Int(u32(at + 4))
            guard count <= Self.maxLEDs else {
                looksSwapped = count & 0xFFFF == 0      // a small count read backwards has its low half empty
                throw StreamError.tooManyLEDs(count)
            }
            if left < Self.headerBytes + 3 * count { break }
            out.append(StreamFrame(channel: Int(u16(at + 2)), seconds: u64(at + 8), micros: u64(at + 16),
                                   rgb: Array(buf[(at + Self.headerBytes)..<(at + Self.headerBytes + 3 * count)])))
            at += Self.headerBytes + 3 * count
        }
        return out
    }

    /// A zlib stream (two header bytes, deflate data, four checksum bytes) back to its bytes.
    static func inflate(_ z: [UInt8], size: Int) -> [UInt8]? {
        guard z.count > 6, size > 0 else { return nil }
        var out = [UInt8](repeating: 0, count: size)
        let n = z.withUnsafeBufferPointer { src -> Int in
            compression_decode_buffer(&out, size, src.baseAddress! + 2, z.count - 2, nil, COMPRESSION_ZLIB)
        }
        return n == size ? out : nil
    }

    /// The reverse (used by the self-test and the test sender): deflate with a zlib header and an Adler-32 checksum.
    static func deflate(_ raw: [UInt8]) -> [UInt8]? {
        let cap = raw.count + 1024
        var out = [UInt8](repeating: 0, count: cap)
        let n = compression_encode_buffer(&out, cap, raw, raw.count, nil, COMPRESSION_ZLIB)
        guard n > 0 else { return nil }
        var a: UInt32 = 1, b: UInt32 = 0
        for x in raw { a = (a + UInt32(x)) % 65521; b = (b + a) % 65521 }
        let adler = b << 16 | a
        return [0x78, 0x9C] + out[0..<n] + [UInt8(adler >> 24), UInt8(adler >> 16 & 255), UInt8(adler >> 8 & 255), UInt8(adler & 255)]
    }

    /// A frame's bytes (for the self-test and the test sender).
    static func encode(_ f: StreamFrame, bigEndian: Bool, compressed: Bool = false) -> [UInt8] {
        func put(_ v: UInt64, _ n: Int) -> [UInt8] { (0..<n).map { UInt8(truncatingIfNeeded: v >> UInt64(8 * (bigEndian ? n - 1 - $0 : $0))) } }
        let raw = put(UInt64(command), 2) + put(UInt64(f.channel), 2) + put(UInt64(f.count), 4) + put(f.seconds, 8) + put(f.micros, 8) + f.rgb
        guard compressed, let z = deflate(raw) else { return raw }
        return put(UInt64(compressedTag), 4) + put(UInt64(z.count), 4) + put(UInt64(raw.count), 4) + put(0x1234_5678, 4) + z
    }
}

extension StreamFrame {
    /// When to show it: at its timestamp, or now if it has none or its clock is more than two seconds from ours.
    func due(now: Double) -> Double {
        if seconds == 0 && micros == 0 { return now }
        let ts = Double(seconds) + Double(micros) / 1_000_000
        return abs(ts - now) > 2 ? now : ts
    }

    /// The frame on a string of `n` bulbs: colour and brightness per bulb.
    func fill(_ leds: inout [LightEngine.Led], stretch: Bool) {
        let n = leds.count, m = count
        guard n > 0 else { return }
        for i in 0..<n {
            let j = stretch && m > 0 ? min(m - 1, i * m / n) : i
            guard j < m else { leds[i].b = 0; continue }
            let r = Double(rgb[3 * j]), g = Double(rgb[3 * j + 1]), b = Double(rgb[3 * j + 2])
            let top = max(r, g, b)
            if top <= 0 { leds[i].b = 0; continue }
            leds[i].c = LRGB(r / top * 255, g / top * 255, b / top * 255)
            leds[i].b = top / 255
        }
    }
}
