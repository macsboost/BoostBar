import Foundation

// Holiday lights in step across machines (docs/lights-sync.md, version 2): a steady group clock and a seed. The
// machines of a ClipBridge group share the settings (the switch, pattern, palette, speed and intensity) and one
// clock; each works the same string out for itself from the group's seed, the settings and the group's time. Nothing
// here has a control: it runs in the background over the member sessions ClipBridge already holds (extension messages
// named "boostbar.lights", clipbridge/PROTOCOL.md section 14). A port of the Android reference
// (android/lights/.../Sync.kt): the same structure, the same sums and the same numbers; Windows has LightsSync.cs.
// SyncMath, LightSettings, SharedString, GroupClock and LightsSync know nothing about the app or ClipBridge, so the
// self-test runs them on a pretend network; LightsSyncHost is the app's side.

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

    /// The group's seed: FNV-1a (64-bit) of the ClipBridge group id's UTF-8 bytes. Never sent.
    static func groupSeed(_ groupId: String) -> Int64 {
        var h: UInt64 = 0xCBF2_9CE4_8422_2325
        for b in groupId.utf8 { h ^= UInt64(b); h = h &* 0x100_0000_01B3 }
        return Int64(bitPattern: h)
    }

    /// The engine's seed for one slot of one set of settings (never even).
    static func slotSeed(_ groupSeed: Int64, _ slot: Int64, _ n: Int64) -> Int64 { mix(mix(mix(groupSeed) ^ slot) ^ n) | 1 }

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
    var at: Int64 = 0                // when it takes effect, in milliseconds of group time

    init(n: Int64 = 0, by: String = "", on: Bool = true, pattern: Int = 0, palette: Int = 0, speed: Int = 50, intensity: Int = 70, at: Int64 = 0) {
        self.n = n; self.by = by; self.on = on; self.pattern = pattern; self.palette = palette
        self.speed = speed; self.intensity = intensity; self.at = at
    }

    func newer(than o: LightSettings) -> Bool { n > o.n || (n == o.n && by > o.by) }
    func same(_ o: LightSettings) -> Bool {
        on == o.on && pattern == o.pattern && palette == o.palette && speed == o.speed && intensity == o.intensity
    }
    /// The message (the 64-bit numbers go as whole numbers).
    var body: [String: Any] {
        ["k": "set", "n": NSNumber(value: n), "by": by, "on": on, "pattern": NSNumber(value: pattern), "palette": NSNumber(value: palette),
         "speed": NSNumber(value: speed), "intensity": NSNumber(value: intensity), "at": NSNumber(value: at)]
    }

    /// From a message (or what was kept); nil if it isn't one.
    init?(_ m: [String: Any]) {
        guard let n = SyncMath.num(m["n"]), let by = m["by"] as? String, n >= 1, !by.isEmpty else { return nil }
        func c(_ k: String, _ def: Int64, _ lo: Int, _ hi: Int) -> Int { max(lo, min(hi, Int(truncatingIfNeeded: SyncMath.num(m[k]) ?? def))) }
        self.init(n: n, by: by, on: (m["on"] as? Bool) != false, pattern: c("pattern", 0, 0, 8), palette: c("palette", 0, 0, 11),
                  speed: c("speed", 50, 10, 100), intensity: c("intensity", 70, 10, 100), at: SyncMath.num(m["at"]) ?? 0)
    }
}

/// The string every machine shows: 96 bulbs, started afresh at each slot of group time (or at the moment a change
/// takes effect, for the rest of that slot) and stepped 30 times a second from there.
final class SharedString {
    private let groupSeed: Int64
    private(set) var engine = LightEngine(seed: 1)
    private var slot = Int64.min
    private var start: Int64 = 0
    private var held: LightSettings?
    private var done: Int64 = 0

    init(groupSeed: Int64) { self.groupSeed = groupSeed }

    /// Bring the string to group time. Returns true if it started afresh.
    @discardableResult
    func advance(_ s: LightSettings, groupMs: Int64) -> Bool {
        let sl = SyncMath.floorDiv(groupMs, SyncMath.slotMs)
        let slotStart = sl * SyncMath.slotMs
        let st = s.at > slotStart && s.at <= groupMs ? s.at : slotStart
        let want = (groupMs - st) * SyncMath.steps / 1000
        var fresh = false
        if held == nil || sl != slot || st != start || held!.n != s.n || !held!.same(s) || want < done - SyncMath.steps {
            slot = sl; start = st; held = s; done = 0; fresh = true
            let e = LightEngine(seed: UInt64(bitPattern: SyncMath.slotSeed(groupSeed, sl, s.n)))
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

    /// A fixed group and fixed moments, with the numbers every platform must get.
    static func vector(pattern: Int, n: Int64, at: Int64, groupMs: Int64) -> Int {
        let sh = SharedString(groupSeed: SyncMath.groupSeed("00112233445566778899aabbccddeeff"))
        sh.advance(LightSettings(n: n, by: "a", on: true, pattern: pattern, palette: 0, speed: 50, intensity: 70, at: at), groupMs: groupMs)
        return sh.engine.checksum
    }
}

/// The group's clock. It starts as this machine's own clock; then the machine follows the connected member that
/// leads back to the lowest machine id (the root), so everyone ends on the root's time. A machine that leaves takes
/// nothing with it: the others keep their corrections, so group time never jumps.
final class GroupClock {
    static let maxRank = 6

    final class Peer {
        let id: String
        var root: String
        var rank = 0
        var via = ""
        var samples: [(rtt: Double, off: Double)] = []     // the round trip, and the offset this machine would need to match it
        init(_ id: String) { self.id = id; root = id }
        func best() -> Double? { samples.min { $0.rtt < $1.rtt }?.off }
    }

    let me: String
    private(set) var offset = 0.0                       // group time = this machine's clock + offset
    private(set) var root: String
    private(set) var rank = 0
    private(set) var via = ""
    private var peers: [String: Peer] = [:]
    private var target: Double?
    private var announced = 0.0                         // the offset the others last heard

    init(me: String) { self.me = me; root = me }

    /// Rounded half up, as Java's Math.round.
    func group(_ localMs: Int64) -> Int64 { localMs + Int64((offset + 0.5).rounded(.down)) }

    /// A clock check to send. `fresh` asks a follower to measure again (this clock just moved).
    func request(_ localMs: Int64, fresh: Bool = false) -> [String: Any] {
        announced = offset
        var m: [String: Any] = ["k": "time", "a": NSNumber(value: localMs), "g": NSNumber(value: group(localMs)), "root": root,
                                "rank": NSNumber(value: rank), "via": via]
        if fresh { m["new"] = true }
        return m
    }

    private func num(_ v: Any?) -> Int64 { SyncMath.num(v) ?? 0 }

    private func note(_ from: String, _ m: [String: Any]) {
        let p = peers[from] ?? Peer(from)
        peers[from] = p
        let r = (m["root"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? from
        let v = m["via"] as? String ?? ""
        if r != p.root || v != p.via || (m["new"] as? Bool) == true { p.samples.removeAll() }      // its clock may have moved
        p.root = r; p.rank = Int(truncatingIfNeeded: num(m["rank"])); p.via = v
    }

    /// A check arrived: the answer to send back. `again` says to send that member a check of our own now.
    func onRequest(_ from: String, _ m: [String: Any], _ localMs: Int64) -> (reply: [String: Any], again: Bool) {
        note(from, m)
        let changed = choose()
        let reply: [String: Any] = ["k": "time_ok", "a": NSNumber(value: num(m["a"])), "g": NSNumber(value: group(localMs)), "root": root,
                                    "rank": NSNumber(value: rank), "via": via]
        return (reply, changed || ((m["new"] as? Bool) == true && via == from))
    }

    /// An answer arrived. Returns true if who this machine follows changed (tell the others).
    func onReply(_ from: String, _ m: [String: Any], _ localMs: Int64) -> Bool {
        let a = num(m["a"]), rtt = localMs - a
        if rtt < 0 || rtt > 10_000 { return false }
        note(from, m)
        guard let p = peers[from] else { return false }
        p.samples.append((rtt: Double(rtt), off: Double(num(m["g"])) - (Double(a) + Double(rtt) / 2.0)))
        while p.samples.count > 5 { p.samples.removeFirst() }
        return choose()
    }

    func peerUp(_ id: String) { if peers[id] == nil { peers[id] = Peer(id) } }
    func peerDown(_ id: String) -> Bool { peers.removeValue(forKey: id); return choose() }

    /// Pick whom to follow. A member that follows this machine counts only as itself.
    @discardableResult
    private func choose() -> Bool {
        var bestRoot = me, bestRank = 0, bestVia = ""
        for p in peers.values {
            let own = p.via == me || p.rank + 1 > Self.maxRank
            let r = own ? p.id : p.root
            let k = own ? 1 : p.rank + 1
            if r < bestRoot || (r == bestRoot && !bestVia.isEmpty && k < bestRank) { bestRoot = r; bestRank = k; bestVia = p.id }
        }
        let changed = bestRoot != root || bestVia != via
        root = bestRoot; rank = bestRank; via = bestVia
        target = via.isEmpty ? nil : peers[via]?.best()
        return changed
    }

    /// Move toward the followed clock: corrections under a tenth of a second glide in, larger ones (machines
    /// meeting for the first time) are taken at once. Returns true when the clock has moved enough that followers
    /// should hear.
    func tick(_ dtMs: Double) -> Bool {
        if let t = target {
            let diff = t - offset
            if abs(diff) < 100 { offset += diff * min(1.0, dtMs / 1500.0) } else { offset = t }
            if abs(t - offset) < 1 { offset = t }
        }
        return abs(offset - announced) > 10 && (target == nil || abs(target! - offset) < 1)
    }
}

/// One machine's part in keeping the lights in step. The app gives it: a way to send a small message to one member
/// or to all (peer nil), this machine's clock, and what to do when the shared settings change.
final class LightsSync {
    static let checkMs: Int64 = 600_000
    static let ns = "boostbar.lights"

    let me: String
    let clock: GroupClock
    let string: SharedString
    private let nowMs: () -> Int64
    private let send: (_ peer: String?, _ body: [String: Any]) -> Void
    private let apply: (LightSettings) -> Void
    private(set) var cur: LightSettings                 // in effect now (n 0: none yet)
    private(set) var next: LightSettings?               // waiting for its moment
    private var peers = Set<String>()
    private var checks: [String: Int64] = [:]           // member -> when the next clock check is due
    private var burst: [String: Int] = [:]              // member -> quick checks still to send
    private var pending: LightSettings?                 // a change made here, not yet sent
    private var pendingSince: Int64 = 0, pendingTouched: Int64 = 0
    private var lastTick: Int64 = 0
    private var seen: LightSettings?                    // this machine's own settings when last looked at
    private(set) var met = false                        // has had another machine to keep in step with

    init(me: String, groupId: String, nowMs: @escaping () -> Int64, send: @escaping (_ peer: String?, _ body: [String: Any]) -> Void,
         apply: @escaping (LightSettings) -> Void, saved: LightSettings? = nil) {
        self.me = me; self.nowMs = nowMs; self.send = send; self.apply = apply
        clock = GroupClock(me: me)
        string = SharedString(groupSeed: SyncMath.groupSeed(groupId))
        cur = saved ?? LightSettings()
    }

    var latest: LightSettings { next ?? cur }
    /// Show the shared string (rather than this machine's own)?
    var active: Bool { met && cur.n > 0 }
    func groupNow() -> Int64 { clock.group(nowMs()) }

    /// The shared string at this moment.
    func engine() -> LightEngine { string.advance(cur, groupMs: groupNow()); return string.engine }

    func peerUp(_ id: String, mine: LightSettings?) {
        if id == me { return }
        let first = peers.insert(id).inserted
        met = true
        clock.peerUp(id)
        if first || (burst[id] ?? 0) == 0 { burst[id] = 3; checks[id] = nowMs() }
        if latest.n == 0, let m = mine {
            cur = LightSettings(n: 1, by: me, on: m.on, pattern: m.pattern, palette: m.palette, speed: m.speed, intensity: m.intensity, at: groupNow())
        }
        if latest.n > 0 { send(id, latest.body) }
    }

    func peerDown(_ id: String) {
        peers.remove(id); checks.removeValue(forKey: id); burst.removeValue(forKey: id)
        if clock.peerDown(id) { announce() }
    }

    private func announce() { let t = nowMs(); send(nil, clock.request(t, fresh: true)) }

    func onMessage(_ from: String, _ m: [String: Any]) {
        if from == me { return }
        switch m["k"] as? String ?? "" {
        case "time":
            let (reply, again) = clock.onRequest(from, m, nowMs())
            send(from, reply)
            if again { burst[from] = max(burst[from] ?? 0, 2); checks[from] = nowMs() }
        case "time_ok":
            if clock.onReply(from, m, nowMs()) { announce() }
        case "set":
            guard let s = LightSettings(m) else { return }
            if s.newer(than: latest) {
                let g = groupNow()
                pending = nil
                // its moment has come, or is so far off that the clocks can't have agreed yet: take it now (the
                // string itself still starts at that moment on every machine)
                if s.at <= g || s.at > g + 5000 { next = nil; take(s) } else { next = s }
            } else if latest.newer(than: s) {
                send(from, latest.body)
            }
        default:
            break                                        // a newer machine's message: ignored
        }
    }

    private func take(_ s: LightSettings) { cur = s; if s.by != me { seen = s; apply(s) } }

    /// This machine's own settings, whenever they may have changed. A change goes out once it has rested a quarter
    /// of a second (a slider being dragged sends at most three a second).
    func local(on: Bool, pattern: Int, palette: Int, speed: Int, intensity: Int) {
        let l = LightSettings(n: 0, by: me, on: on, pattern: pattern, palette: palette, speed: max(10, min(100, speed)),
                              intensity: max(10, min(100, intensity)), at: 0)
        let was = seen
        seen = l
        guard let w = was, !w.same(l) else { return }      // only a change made on this machine counts
        if latest.n == 0 && !met { return }
        if latest.same(l) { pending = nil; return }
        if pending == nil { pendingSince = nowMs() }
        pending = l; pendingTouched = nowMs()
    }

    /// Call often (every frame, or ten times a second).
    func tick() {
        let t = nowMs()
        let dt = lastTick == 0 ? 0.0 : Double(max(0, min(2000, t - lastTick)))
        lastTick = t
        if clock.tick(dt) { announce() }
        for id in peers {
            guard let due = checks[id], t >= due else { continue }
            send(id, clock.request(t))
            let left = (burst[id] ?? 0) - 1
            if left > 0 { burst[id] = left; checks[id] = t + 1000 } else { burst[id] = 0; checks[id] = t + Self.checkMs }
        }
        if let p = pending, t - pendingTouched >= 250 || t - pendingSince >= 333 {
            pending = nil
            let s = LightSettings(n: latest.n + 1, by: me, on: p.on, pattern: p.pattern, palette: p.palette, speed: p.speed,
                                  intensity: p.intensity, at: groupNow() + SyncMath.leadMs)
            next = s
            if !peers.isEmpty { send(nil, s.body) }
        }
        if let nx = next, groupNow() >= nx.at { next = nil; take(nx) }
    }
}

/// The app's side: makes a LightsSync for the ClipBridge group this Mac is in, hands it the member sessions' messages
/// and this Mac's light settings, writes the group's settings into the lights, and shows the shared string.
/// Everything runs on the main thread; the ClipBridge host hands it the core's callbacks there.
final class LightsSyncHost {
    static let shared = LightsSyncHost()

    /// No setting for this: a hidden default (`defaults write com.macsboost.boostbar lights.sync -bool false` stops it).
    var allowed: () -> Bool = { UserDefaults.standard.object(forKey: "lights.sync") as? Bool ?? true }
    /// Set by the ClipBridge host: this Mac's member id, the id of the group it is in (nil when ClipBridge is not
    /// running or there is no group), and a way to send a body to one member (or to all with nil).
    var me: () -> String = { "" }
    var groupId: () -> String? = { nil }
    var send: ((_ body: [String: Any], _ to: String?) -> Void)?
    /// An incoming change was written into the lights' settings: bring the lights and the bar in line.
    var onApplied: (() -> Void)?

    private(set) var sync: LightsSync?
    private var syncGroup = ""
    private var kept = ""
    private var timer: Timer?
    private static let key = "lights.syncSettings"

    /// Called by the ClipBridge host once it has an engine: look at things ten times a second (the overlay also
    /// ticks every frame while it animates), so clock checks and changes go out while the lights are idle or off.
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
        let s = LightsSync(me: id, groupId: gid, nowMs: { Int64(Date().timeIntervalSince1970 * 1000) },
                           send: { [weak self] peer, body in self?.send?(body, peer) },
                           // written at once (so it is not taken for a change made here); the lights re-apply
                           // afterwards, never from inside the overlay's step
                           apply: { [weak self] st in
                               LightsSyncHost.toPrefs(st)
                               DispatchQueue.main.async { self?.onApplied?() }
                           },
                           saved: saved)
        // what was kept is what this Mac last showed: a change made here since (while apart) counts as a change
        if let sv = saved { s.local(on: sv.on, pattern: sv.pattern, palette: sv.palette, speed: sv.speed, intensity: sv.intensity) }
        sync = s; syncGroup = gid; kept = saved.map { "\($0.n)/\($0.by)" } ?? ""
    }

    func peerUp(_ peer: String) {
        refresh()
        sync?.peerUp(peer, mine: LightPrefs.enabled ? Self.fromPrefs() : nil)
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
        s.local(on: l.on, pattern: l.pattern, palette: l.palette, speed: l.speed, intensity: l.intensity)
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
                      speed: percent(LightPrefs.speed), intensity: percent(LightPrefs.intensity), at: 0)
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
    }
}
