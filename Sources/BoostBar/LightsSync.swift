import Foundation

// Holiday lights in step across machines (docs/lights-sync.md, version 3: UTC time only). Every machine works the
// string out for itself from UTC time and the settings (the switch, pattern, palette, speed and intensity, plus the bulb
// type and glow); there is no
// seed and no clock to share, so machines with the same settings show the same lights whether or not they have met. The
// machines of a ClipBridge group share only the settings. Its one control is Settings ▸ Lights ▸ Sync (on unless turned
// off); it runs in the background over the member sessions ClipBridge already holds (extension messages named
// "boostbar.lights", clipbridge/PROTOCOL.md section 14). A port of the Android reference (android/lights/.../Sync.kt):
// the same structure, the same sums and the same numbers; Windows has LightsSync.cs. SyncMath, LightSettings,
// SharedString and LightsSync know nothing about the app or ClipBridge, so the self-test runs them on a pretend
// network; LightsSyncHost is the app's side.

/// The sums every platform shares. All 64-bit arithmetic wraps.
enum SyncMath {
    static let bulbs = 96
    static let steps: Int64 = 30                // steps a second
    static let slotMs: Int64 = 126_000          // one full Show: 7 patterns of 18 seconds
    static let dt = 1.0 / 30
    static let leadMs: Int64 = 300              // a change takes effect this far ahead, so every machine switches together

    /// splitmix64.
    static func mix(_ x: Int64) -> Int64 {
        var z = UInt64(bitPattern: x) &+ 0x9E37_79B9_7F4A_7C15
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return Int64(bitPattern: z ^ (z >> 31))
    }

    /// The engine's seed for one slot of UTC time (never even). Nothing else goes in.
    static func slotSeed(_ slot: Int64) -> Int64 { mix(slot) | 1 }

    /// Division rounding down (Swift's rounds toward zero).
    static func floorDiv(_ a: Int64, _ b: Int64) -> Int64 {
        let q = a / b
        return (a % b != 0 && ((a < 0) != (b < 0))) ? q - 1 : q
    }

    /// A whole number from a message: an integer (or a number's whole part), or digits in a string; not a boolean.
    static func num(_ v: Any?) -> Int64? {
        if let n = v as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
            return n.int64Value
        }
        if let s = v as? String { return Int64(s) }
        return nil
    }

    /// UTC milliseconds since 1970: the only clock.
    static func utcMs() -> Int64 { Int64((Date().timeIntervalSince1970 * 1000).rounded(.down)) }
}

/// The settings the machines share. Speed and intensity are whole percents (10...100) so every platform holds the
/// same number.
struct LightSettings {
    var n: Int64 = 0                 // the change number; the newest wins, then the larger machine id
    var by = ""
    var on = true
    var pattern = 0                  // LightPattern, by position
    var palette = 0                  // LightPalette, by position
    var speed = 50
    var intensity = 70
    var at: Int64 = 0                // when it takes effect, UTC milliseconds
    /// The bulb's look, shared too: BulbType by position and the glow (0...100). -1 = not sent (an older build): each
    /// machine keeps its own. Placement, bulb size, spacing and the machine's own strings are never shared.
    var bulb = -1
    var glow = -1

    init(n: Int64 = 0, by: String = "", on: Bool = true, pattern: Int = 0, palette: Int = 0, speed: Int = 50, intensity: Int = 70, at: Int64 = 0,
         bulb: Int = -1, glow: Int = -1) {
        self.n = n; self.by = by; self.on = on; self.pattern = pattern; self.palette = palette
        self.speed = speed; self.intensity = intensity; self.at = at; self.bulb = bulb; self.glow = glow
    }

    func newer(than o: LightSettings) -> Bool { n > o.n || (n == o.n && by > o.by) }
    func same(_ o: LightSettings) -> Bool {
        on == o.on && pattern == o.pattern && palette == o.palette && speed == o.speed && intensity == o.intensity
            && bulb == o.bulb && glow == o.glow
    }
    /// The message (the 64-bit numbers go as whole numbers).
    var body: [String: Any] {
        var b: [String: Any] = ["k": "set", "n": NSNumber(value: n), "by": by, "on": on, "pattern": NSNumber(value: pattern),
                                "palette": NSNumber(value: palette), "speed": NSNumber(value: speed),
                                "intensity": NSNumber(value: intensity), "at": NSNumber(value: at)]
        if bulb >= 0 { b["bulb"] = NSNumber(value: bulb) }
        if glow >= 0 { b["glow"] = NSNumber(value: glow) }
        return b
    }

    /// From a message (or what was kept); nil if it isn't one.
    init?(_ m: [String: Any]) {
        guard let n = SyncMath.num(m["n"]), let by = m["by"] as? String, n >= 1, !by.isEmpty else { return nil }
        func c(_ k: String, _ def: Int64, _ lo: Int, _ hi: Int) -> Int { max(lo, min(hi, Int(truncatingIfNeeded: SyncMath.num(m[k]) ?? def))) }
        self.init(n: n, by: by, on: (m["on"] as? Bool) != false, pattern: c("pattern", 0, 0, 8), palette: c("palette", 0, 0, 11),
                  speed: c("speed", 50, 10, 100), intensity: c("intensity", 70, 10, 100), at: SyncMath.num(m["at"]) ?? 0,
                  bulb: m["bulb"] == nil ? -1 : c("bulb", 0, 0, 6), glow: m["glow"] == nil ? -1 : c("glow", 70, 0, 100))
    }
}

/// The string every machine shows: 96 bulbs, started afresh at each slot of UTC time (or, for the rest of that slot,
/// at the moment a change took effect) and stepped 30 times a second from there. A pure function of the time and the
/// settings.
final class SharedString {
    private(set) var engine = LightEngine(seed: 1)
    private var slot = Int64.min
    private var start: Int64 = 0
    private var held: LightSettings?
    private var done: Int64 = 0

    /// Bring the string to UTC time t. Returns true if it started afresh.
    @discardableResult
    func advance(_ s: LightSettings, t: Int64) -> Bool {
        let sl = SyncMath.floorDiv(t, SyncMath.slotMs)
        let slotStart = sl * SyncMath.slotMs
        let st = s.at > slotStart && s.at <= t ? s.at : slotStart
        let want = (t - st) * SyncMath.steps / 1000
        var fresh = false
        if held == nil || sl != slot || st != start || !held!.same(s) || want < done - SyncMath.steps {
            slot = sl; start = st; held = s; done = 0; fresh = true
            let e = LightEngine(seed: UInt64(bitPattern: SyncMath.slotSeed(sl)))
            e.resize(SyncMath.bulbs)
            e.pattern = LightPattern.allCases[max(0, min(8, s.pattern))]
            e.palette = LightPalette.allCases[max(0, min(11, s.palette))]
            e.speed = Double(max(10, min(100, s.speed))) / 100.0
            e.intensity = Double(max(10, min(100, s.intensity))) / 100.0
            engine = e
        }
        while done < want { engine.step(SyncMath.dt); done += 1 }
        return fresh
    }

    /// Fixed settings at fixed moments, with the numbers every platform must get.
    static func vector(pattern: Int, at: Int64, t: Int64) -> Int {
        let sh = SharedString()
        sh.advance(LightSettings(n: 1, by: "a", on: true, pattern: pattern, palette: 0, speed: 50, intensity: 70, at: at), t: t)
        return sh.engine.checksum
    }
}

/// One machine's part in keeping the lights in step. The app gives it: a way to send a small message to one member
/// or to all (peer nil), the UTC clock, and what to do when the shared settings change. Only settings are ever sent;
/// nothing at all while nothing changes.
final class LightsSync {
    static let ns = "boostbar.lights"

    let me: String
    let string = SharedString()
    private let nowMs: () -> Int64
    private let send: (_ peer: String?, _ body: [String: Any]) -> Void
    private let apply: (LightSettings) -> Void
    private(set) var cur: LightSettings                 // in effect now (n 0: none yet)
    private(set) var next: LightSettings?               // waiting for its moment
    private var peers = Set<String>()
    private var pending: LightSettings?                 // a change made here, not yet sent
    private var pendingSince: Int64 = 0, pendingTouched: Int64 = 0
    private var seen: LightSettings?                    // this machine's own settings when last looked at
    private(set) var met = false                        // has had another machine to keep in step with

    init(me: String, nowMs: @escaping () -> Int64, send: @escaping (_ peer: String?, _ body: [String: Any]) -> Void,
         apply: @escaping (LightSettings) -> Void, saved: LightSettings? = nil) {
        self.me = me; self.nowMs = nowMs; self.send = send; self.apply = apply
        cur = saved ?? LightSettings()
    }

    var latest: LightSettings { next ?? cur }
    /// Show the shared string (rather than this machine's own)?
    var active: Bool { met && cur.n > 0 }

    /// The shared string at this moment.
    func engine() -> LightEngine { string.advance(cur, t: nowMs()); return string.engine }

    func peerUp(_ id: String, mine: LightSettings?) {
        if id == me { return }
        peers.insert(id)
        met = true
        if latest.n == 0, let m = mine {
            cur = LightSettings(n: 1, by: me, on: m.on, pattern: m.pattern, palette: m.palette, speed: m.speed, intensity: m.intensity, at: nowMs(),
                                bulb: m.bulb, glow: m.glow)
        }
        if latest.n > 0 { send(id, latest.body) }
    }

    func peerDown(_ id: String) { peers.remove(id) }

    func onMessage(_ from: String, _ m: [String: Any]) {
        // anything but settings (version 2's clock checks from an older build) is ignored
        guard from != me, m["k"] as? String == "set", let s = LightSettings(m) else { return }
        if s.newer(than: latest) {
            let t = nowMs()
            pending = nil
            // its moment has come, or is so far off that a clock must be wrong: take it now (the string itself
            // still starts at that moment on every machine)
            if s.at <= t || s.at > t + 5000 { next = nil; take(s) } else { next = s }
        } else if latest.newer(than: s) {
            send(from, latest.body)
        }
    }

    private func take(_ s: LightSettings) { cur = s; if s.by != me { seen = s; apply(s) } }

    /// This machine's own settings, whenever they may have changed. A change goes out once it has rested a quarter
    /// of a second (a slider being dragged sends at most three a second).
    func local(on: Bool, pattern: Int, palette: Int, speed: Int, intensity: Int, bulb: Int = -1, glow: Int = -1) {
        let l = LightSettings(n: 0, by: me, on: on, pattern: pattern, palette: palette, speed: max(10, min(100, speed)),
                              intensity: max(10, min(100, intensity)), at: 0, bulb: bulb, glow: glow)
        let was = seen
        seen = l
        guard let w = was, !w.same(l) else { return }      // only a change made on this machine counts
        if latest.n == 0 && !met { return }
        if latest.same(l) { pending = nil; return }
        if pending == nil { pendingSince = nowMs() }
        pending = l; pendingTouched = nowMs()
    }

    /// Call often (every frame, or a few times a second).
    func tick() {
        let t = nowMs()
        if let p = pending, t - pendingTouched >= 250 || t - pendingSince >= 333 {
            pending = nil
            let s = LightSettings(n: latest.n + 1, by: me, on: p.on, pattern: p.pattern, palette: p.palette, speed: p.speed,
                                  intensity: p.intensity, at: t + SyncMath.leadMs, bulb: p.bulb, glow: p.glow)
            next = s
            if !peers.isEmpty { send(nil, s.body) }
        }
        if let nx = next, t >= nx.at { next = nil; take(nx) }
    }
}

/// The app's side: makes a LightsSync for the ClipBridge group this Mac is in, hands it the member sessions' messages
/// and this Mac's light settings, writes the group's settings into the lights, and shows the shared string.
/// Everything runs on the main thread; the ClipBridge host hands it the core's callbacks there.
final class LightsSyncHost {
    static let shared = LightsSyncHost()

    /// Settings ▸ Lights ▸ Sync (`LightPrefs.sync`). Looked at every tick: turned off,
    /// the sync goes at once and this Mac shows its own lights; turned on, it rejoins the members already linked.
    var allowed: () -> Bool = { LightPrefs.sync }
    /// Set by the ClipBridge host: this Mac's member id, the id of the group it is in (nil when ClipBridge is not
    /// running or there is no group), the group's other members, whether one has a session up now, and a way to send
    /// a body to one member (or to all with nil).
    var me: () -> String = { "" }
    var groupId: () -> String? = { nil }
    var others: () -> [String] = { [] }
    var linked: (_ peer: String) -> Bool = { _ in false }
    var send: ((_ body: [String: Any], _ to: String?) -> Void)?
    /// An incoming change was written into the lights' settings: bring the lights and the bar in line.
    var onApplied: (() -> Void)?

    private(set) var sync: LightsSync?
    private var syncGroup = ""
    private var kept = ""
    private var timer: Timer?
    private static let key = "lights.syncSettings"

    /// Called by the ClipBridge host once it has an engine: look at things ten times a second (the overlay also
    /// ticks every frame while it animates), so changes go out while the lights are idle or off.
    func attach() {
        UserDefaults.standard.removeObject(forKey: "lights.syncState")        // version 1's, no longer read
        guard timer == nil else { return }
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in self?.tick() }
        t.tolerance = 0.05
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// A LightsSync for the group this Mac is in now: none without a group, a new one when the group changes.
    private func refresh() {
        let id = me()
        guard allowed(), !id.isEmpty, let gid = groupId(), !gid.isEmpty else { sync = nil; syncGroup = ""; return }
        if let s = sync, s.me == id, syncGroup == gid { return }
        let saved = Self.load(gid)
        let s = LightsSync(me: id, nowMs: { SyncMath.utcMs() },
                           send: { [weak self] peer, body in self?.send?(body, peer) },
                           // written at once (so it is not taken for a change made here); the lights re-apply
                           // afterwards, never from inside the overlay's step
                           apply: { [weak self] st in
                               LightsSyncHost.toPrefs(st)
                               DispatchQueue.main.async { self?.onApplied?() }
                           },
                           saved: saved)
        // what was kept is what this Mac last showed: a change made here since (while apart) counts as a change
        if let sv = saved { s.local(on: sv.on, pattern: sv.pattern, palette: sv.palette, speed: sv.speed, intensity: sv.intensity, bulb: sv.bulb, glow: sv.glow) }
        sync = s; syncGroup = gid; kept = saved.map { "\($0.n)/\($0.by)" } ?? ""
        // the members already linked (the group just came, or the setting was turned back on): their sessions are
        // up, so no peer-up will come for them
        for peer in others() where linked(peer) { s.peerUp(peer, mine: mine()) }
    }

    private func mine() -> LightSettings? { LightPrefs.enabled ? Self.fromPrefs() : nil }

    /// For Settings: the sync can only work with ClipBridge running in a group that has another machine in it.
    var hasGroup: Bool { !(groupId() ?? "").isEmpty && !others().isEmpty }

    func peerUp(_ peer: String) {
        refresh()
        sync?.peerUp(peer, mine: mine())
        keep()
    }

    func peerDown(_ peer: String) {
        refresh()
        sync?.peerDown(peer)
        keep()
    }

    func receive(_ peer: String, _ body: [String: Any]) {
        refresh()
        sync?.onMessage(peer, body)
        keep()
    }

    /// Ten times a second, and every frame the lights draw.
    func tick() {
        refresh()
        guard let s = sync else { return }
        let l = Self.fromPrefs()
        s.local(on: l.on, pattern: l.pattern, palette: l.palette, speed: l.speed, intensity: l.intensity, bulb: l.bulb, glow: l.glow)
        s.tick()
        keep()
    }

    /// Showing the shared string: allowed, ClipBridge running with a group, and in step with another member.
    var active: Bool { sync?.active ?? false }

    /// Fills the string from the shared one (bulb i shows shared bulb i mod 96). False when not in step with anybody.
    func fill(_ leds: inout [LightEngine.Led]) -> Bool {
        guard let s = sync, s.active else { return false }
        let src = s.engine().leds
        guard !src.isEmpty else { return false }
        for i in leds.indices { leds[i] = src[i % src.count] }
        return true
    }

    /// The newest settings are kept, so the change number survives a restart.
    private func keep() {
        guard let s = sync else { return }
        let l = s.latest
        guard l.n > 0, "\(l.n)/\(l.by)" != kept else { return }
        kept = "\(l.n)/\(l.by)"
        var b = l.body
        b["group"] = syncGroup
        if let data = try? JSONSerialization.data(withJSONObject: b), let text = String(data: data, encoding: .utf8) {
            UserDefaults.standard.set(text, forKey: Self.key)
        }
    }

    private static func load(_ gid: String) -> LightSettings? {
        guard let text = UserDefaults.standard.string(forKey: key), let data = text.data(using: .utf8),
              let b = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], b["group"] as? String == gid else { return nil }
        return LightSettings(b)
    }

    /// A setting of 0...100 as the whole percent the machines share.
    static func percent(_ v: Double) -> Int { v.isFinite ? max(10, min(100, Int(v.rounded()))) : 50 }

    static func fromPrefs() -> LightSettings {
        LightSettings(n: 0, by: "", on: LightPrefs.on, pattern: LightPattern.allCases.firstIndex(of: LightPrefs.pattern) ?? 0,
                      palette: LightPalette.allCases.firstIndex(of: LightPrefs.palette) ?? 0,
                      speed: percent(LightPrefs.speed), intensity: percent(LightPrefs.intensity), at: 0,
                      bulb: LightPrefs.type.rawValue, glow: max(0, min(100, Int(LightPrefs.glow.rounded()))))
    }

    /// Only what differs is written.
    static func toPrefs(_ s: LightSettings) {
        if LightPrefs.on != s.on { LightPrefs.on = s.on }
        let p = LightPattern.allCases[max(0, min(LightPattern.allCases.count - 1, s.pattern))]
        if LightPrefs.pattern != p { LightPrefs.pattern = p }
        let c = LightPalette.allCases[max(0, min(LightPalette.allCases.count - 1, s.palette))]
        if LightPrefs.palette != c { LightPrefs.palette = c }
        if percent(LightPrefs.speed) != s.speed { LightPrefs.speed = Double(s.speed) }
        if percent(LightPrefs.intensity) != s.intensity { LightPrefs.intensity = Double(s.intensity) }
        // the bulb's look, when the sender shares it (placement, size, spacing and own strings stay this Mac's)
        if s.bulb >= 0, let b = BulbType(rawValue: s.bulb), LightPrefs.type != b { LightPrefs.type = b }
        if s.glow >= 0, Int(LightPrefs.glow.rounded()) != s.glow { LightPrefs.glow = Double(s.glow) }
    }
}
