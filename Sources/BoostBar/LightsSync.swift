import Foundation

// Holiday lights in step across machines. The machines of a ClipBridge group send each other the recipe (the switch,
// pattern, palette, speed and intensity, a seed and the moment the pattern started) and keep a shared clock; each
// works the same string out for itself. Nothing here has a control: it runs in the background over the member
// sessions ClipBridge already holds (extension messages named "boostbar.lights", clipbridge/PROTOCOL.md section 14).
// The same on Windows (LightsSync.cs) and Android (lights/Shared.kt); the self-test's numbers must agree on all three.

/// The lights a group of machines share: the recipe, not the bulbs.
struct LightsState: Equatable {
    var n = 0                   // the change number; the newest change wins, then the larger machine id
    var by = ""                 // the machine that made the change; its clock is the group's clock
    var on = true               // the light switch
    var pattern = 0             // LightPattern, by position
    var palette = 0             // LightPalette, by position
    var speed = 0.5             // 0.1 ... 1
    var intensity = 0.7         // 0.1 ... 1
    var seed = 1                // below 2^48, so it survives any JSON reader
    var t0 = 0                  // when the pattern started, in milliseconds on the group's clock

    func newer(than o: LightsState) -> Bool { n > o.n || (n == o.n && by > o.by) }
    /// The same settings (what a machine shows), whoever made them and whatever the seed.
    func same(_ o: LightsState) -> Bool {
        on == o.on && pattern == o.pattern && palette == o.palette && abs(speed - o.speed) < 0.005 && abs(intensity - o.intensity) < 0.005
    }

    var body: [String: Any] {
        ["k": "state", "n": n, "by": by, "on": on, "pattern": pattern, "palette": palette,
         "speed": speed, "intensity": intensity, "seed": seed, "t0": t0]
    }

    init() {}
    init(n: Int, by: String, on: Bool = true, pattern: Int, palette: Int, speed: Double, intensity: Double, seed: Int, t0: Int) {
        self.n = n; self.by = by; self.on = on; self.pattern = pattern; self.palette = palette
        self.speed = speed; self.intensity = intensity; self.seed = seed; self.t0 = t0
    }
    /// From a message body (or what was saved); nil if it isn't one.
    init?(_ b: [String: Any]) {
        func int(_ k: String) -> Int? { (b[k] as? NSNumber).map { Int(truncatingIfNeeded: $0.int64Value) } }
        func dbl(_ k: String) -> Double? { (b[k] as? NSNumber)?.doubleValue }
        guard let n = int("n"), n > 0, let by = b["by"] as? String, let on = b["on"] as? Bool, let p = int("pattern"), let c = int("palette"),
              let sp = dbl("speed"), let i = dbl("intensity"), let seed = int("seed"), let t0 = int("t0") else { return nil }
        self.init(n: n, by: by, on: on, pattern: max(0, min(LightPattern.allCases.count - 1, p)), palette: max(0, min(LightPalette.allCases.count - 1, c)),
                  speed: max(0.1, min(1, sp)), intensity: max(0.1, min(1, i)), seed: seed, t0: t0)
    }
}

/// The shared string: always `bulbs` bulbs, stepped `steps` times a second from the moment the pattern started, and
/// started afresh with a new seed every `epochMs`, so a machine that joins late never has far to catch up.
final class SharedString {
    static let bulbs = 96
    static let steps = 30
    static let epochMs = 600_000
    static let dt = 1.0 / 30

    private(set) var engine = LightEngine(seed: 1)
    private var key: LightsState?
    private var epoch = -1
    private var done = 0

    /// Bring the string to the group's time. True if it started afresh (a new recipe or a new ten minutes).
    @discardableResult
    func advance(_ s: LightsState, groupNowMs: Int) -> Bool {
        let elapsed = max(0, groupNowMs - s.t0)
        let e = elapsed / Self.epochMs
        let want = (elapsed - e * Self.epochMs) * Self.steps / 1000
        var recipe = s; recipe.n = 0; recipe.by = ""; recipe.on = true      // only what the bulbs depend on
        var fresh = false
        if recipe != key || e != epoch || want < done - Self.steps {         // also if the clock was set back by over a second
            key = recipe; epoch = e; done = 0; fresh = true
            let en = LightEngine(seed: Self.seedFor(s.seed, e))
            en.resize(Self.bulbs)
            en.pattern = LightPattern.allCases[max(0, min(LightPattern.allCases.count - 1, s.pattern))]
            en.palette = LightPalette.allCases[max(0, min(LightPalette.allCases.count - 1, s.palette))]
            en.speed = max(0.1, min(1, s.speed)); en.intensity = max(0.1, min(1, s.intensity))
            engine = en
        }
        while done < want { engine.step(Self.dt); done += 1 }
        return fresh
    }

    /// The seed for the e-th ten minutes of a recipe (arithmetic wraps at 64 bits, and the seed is never even).
    static func seedFor(_ seed: Int, _ e: Int) -> UInt64 {
        (UInt64(bitPattern: Int64(seed)) &+ UInt64(bitPattern: Int64(e)) &* 0x9E3779B97F4A7C15) | 1
    }

    /// A fixed recipe at fixed moments, with the numbers every platform must get.
    static func vector(pattern: Int, afterMs: Int) -> Int {
        let s = LightsState(n: 1, by: "a", pattern: pattern, palette: 0, speed: 0.5, intensity: 0.7, seed: 42, t0: 1_000_000)
        let sh = SharedString(); sh.advance(s, groupNowMs: s.t0 + afterMs)
        return sh.engine.checksum
    }
}

/// Keeps this machine's lights in step with the other machines of its ClipBridge group. Everything runs on the main
/// thread; the ClipBridge host hands it the member sessions' messages there.
final class LightsSync {
    static let shared = LightsSync()
    static let ns = "boostbar.lights"

    /// No setting for this: a hidden default (`defaults write com.macsboost.boostbar lights.sync -bool false` stops it).
    var allowed: () -> Bool = { UserDefaults.standard.object(forKey: "lights.sync") as? Bool ?? true }
    /// Set by the ClipBridge host: send a body to one member (or to all with nil), this machine's member id, and
    /// whether ClipBridge is running here.
    var send: ((_ body: [String: Any], _ to: String?) -> Void)?
    var me: () -> String = { "" }
    var linked: () -> Bool = { false }
    /// An incoming change was written into the lights' settings: bring the lights and the bar in line.
    var onApplied: (() -> Void)?
    /// The lights' settings, and where the held state is kept (the self-test puts its own in).
    var read: () -> LightsState = { LightsSync.fromPrefs() }
    var write: (LightsState) -> Void = { LightsSync.toPrefs($0) }
    var hasLights: () -> Bool = { LightPrefs.enabled }
    var load: () -> String? = { UserDefaults.standard.string(forKey: "lights.syncState") }
    var save: (String) -> Void = { UserDefaults.standard.set($0, forKey: "lights.syncState") }
    var clock: () -> Int = { Int(Date().timeIntervalSince1970 * 1000) }

    private(set) var held = LightsState()
    private var loaded = false
    private var samples: [String: [(rtt: Int, off: Int)]] = [:]
    private var pingsDue: [String: Int] = [:]
    private var pingedAllAt = 0
    private var timer: Timer?
    private let string = SharedString()

    /// Showing the shared string: allowed, ClipBridge running, and a state held (made or received once a member came up).
    var active: Bool { allowed() && linked() && held.n > 0 }

    /// Called by the ClipBridge host once it has an engine: load the held state and tick once a second.
    func attach() {
        loadHeld()
        guard timer == nil else { return }
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        t.tolerance = 0.2
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func loadHeld() {
        guard !loaded else { return }
        loaded = true
        if let text = load(), let data = text.data(using: .utf8),
           let b = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let s = LightsState(b) { held = s }
    }

    private func keep(_ s: LightsState) {
        held = s
        if let data = try? JSONSerialization.data(withJSONObject: s.body), let text = String(data: data, encoding: .utf8) { save(text) }
    }

    // MARK: the messages

    /// A member's session is up: tell it what we hold, and set the clocks.
    func peerUp(_ peer: String) {
        guard allowed() else { return }
        loadHeld()
        if held.n == 0, hasLights() {          // the first member to come up: our own lights become the group's
            var s = read(); s.n = 1; s.by = me(); s.seed = Self.newSeed(); s.t0 = clock()
            keep(s)
        }
        if held.n > 0 { send?(held.body, peer) }
        if (pingsDue[peer] ?? 0) == 0 { ping(peer); pingsDue[peer] = 2 }     // three pings, about a second apart
    }

    func receive(_ peer: String, _ b: [String: Any]) {
        guard allowed() else { return }
        loadHeld()
        switch b["k"] as? String ?? "" {
        case "state":
            guard let s = LightsState(b) else { return }
            if s.newer(than: held) {
                keep(s)
                if !read().same(s) { write(s) }
                onApplied?()
            } else if held.n > 0, held.newer(than: s) {
                send?(held.body, peer)          // it has an older one: ours
            }
        case "ping":
            guard let a = (b["a"] as? NSNumber)?.int64Value else { return }
            send?(["k": "pong", "a": Int(a), "b": clock()], peer)
        case "pong":
            guard let a = (b["a"] as? NSNumber)?.int64Value, let t = (b["b"] as? NSNumber)?.int64Value else { return }
            let now = clock(), rtt = now - Int(a)
            guard rtt >= 0, rtt < 10_000 else { return }
            samples[peer, default: []].append((rtt: rtt, off: Int(t) - (Int(a) + now) / 2))
            if samples[peer]!.count > 6 { samples[peer]!.removeFirst() }
        default:
            break                               // a newer machine's message: ignored
        }
    }

    private func ping(_ peer: String?) { send?(["k": "ping", "a": clock()], peer) }

    /// Once a second: the pings still due, one to everybody every five minutes, and any change made here.
    func tick() {
        guard allowed(), linked() else { return }
        for (p, n) in pingsDue where n > 0 { ping(p); pingsDue[p] = n - 1 }
        let now = clock()
        if now - pingedAllAt > 300_000 { pingedAllAt = now; ping(nil) }
        check()
    }

    /// The lights' settings changed here (not by an incoming state): a new state, sent to everybody.
    func check() {
        guard allowed(), held.n > 0 else { return }
        let cur = read()
        guard !cur.same(held) else { return }
        var s = cur; s.n = held.n + 1; s.by = me(); s.seed = Self.newSeed(); s.t0 = clock()
        keep(s)
        send?(s.body, nil)
    }

    // MARK: the clock and the string

    /// How far a member's clock is ahead of ours, from the exchange with the smallest round trip of the last few.
    func offset(_ peer: String) -> Int {
        if peer == me() { return 0 }
        return samples[peer]?.min { $0.rtt < $1.rtt }?.off ?? 0
    }

    /// Now on the clock of the machine that made the held state.
    var groupNow: Int { clock() + offset(held.by) }

    /// Fills the string from the shared one (bulb i shows shared bulb i mod 96). False when not in step with anybody.
    func fill(_ leds: inout [LightEngine.Led]) -> Bool {
        guard active else { return false }
        string.advance(held, groupNowMs: groupNow)
        let src = string.engine.leds
        guard !src.isEmpty else { return false }
        for i in leds.indices { leds[i] = src[i % src.count] }
        return true
    }

    /// The shared string's bulbs now (for the self-test).
    func sharedChecksum() -> Int { string.advance(held, groupNowMs: groupNow); return string.engine.checksum }

    static func newSeed() -> Int { Int.random(in: 1..<(1 << 48)) }

    static func fromPrefs() -> LightsState {
        var s = LightsState()
        s.on = LightPrefs.on
        s.pattern = LightPattern.allCases.firstIndex(of: LightPrefs.pattern) ?? 0
        s.palette = LightPalette.allCases.firstIndex(of: LightPrefs.palette) ?? 0
        s.speed = max(0.1, min(1, LightPrefs.speed / 100))
        s.intensity = max(0.1, min(1, LightPrefs.intensity / 100))
        return s
    }

    static func toPrefs(_ s: LightsState) {
        LightPrefs.on = s.on
        LightPrefs.pattern = LightPattern.allCases[max(0, min(LightPattern.allCases.count - 1, s.pattern))]
        LightPrefs.palette = LightPalette.allCases[max(0, min(LightPalette.allCases.count - 1, s.palette))]
        LightPrefs.speed = s.speed * 100
        LightPrefs.intensity = s.intensity * 100
    }
}
