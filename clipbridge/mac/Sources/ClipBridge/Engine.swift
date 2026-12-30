// The ClipBridge core: group membership, the sync rules, transfers and their progress.
// Mirrors clipbridge/linux/clipbridge/engine.py function for function.
import Foundation

enum Limits {
    static let network = 128 * 1024 * 1024          // largest copy sent on the network at once (December 2026: fixed, no setting)
    /// December 2026: one picture up to this goes at once, as a picture; a bigger one, or several pictures in one copy,
    /// go as files (sent at once up to eagerFiles in all, otherwise sent when pasted), so nothing big is pushed unasked.
    static let picturePush = 32 * 1024 * 1024
    static let pictureExt = ["image/png": "png", "image/jpeg": "jpg", "image/gif": "gif"]
    static let networkMax = 1024 * 1024 * 1024      // largest copy a member accepts on the network, whatever the sender chose
    static let routeModes = ["auto", "network", "bluetooth"]
    static let speedTestBytes = 64 * 1024
    static let speedMax = 16 * 1024 * 1024
    /// Speed test per path: first size, the smaller size used when the first would take too long, that limit in
    /// seconds, and the piece size.
    static let speedPlans: [String: (big: Int, small: Int, limit: Double, piece: Int)] = [
        "network": (10 * 1024 * 1024, 1024 * 1024, 20, 256 * 1024), "bluetooth": (256 * 1024, 64 * 1024, 60, 4 * 1024)]
    static let speedCheckAfter = 2.0
    static let bluetooth = 4 * 1024 * 1024
    static let bluetoothFiles = 1024 * 1024         // 0.4.14: files over Bluetooth (about 15 KB/s): 1 MB is about a minute
    // 0.4.15
    static let eagerFiles = 8 * 1024 * 1024         // files up to this size in all are sent at once; more are sent when pasted
    static let eagerFileCount = 500
    static let eagerRemote = 256 * 1024 * 1024      // files from an iPhone are read at once: Apple's copy of them doesn't last
    static let offerMax = 64 * 1024 * 1024 * 1024   // most that one paste may fetch
    static let offerFileCount = 20000
    static let catchUp: TimeInterval = 120     // a copy made this recently is sent to a member that (re)connects: 2 minutes from the copy
    static let manifestMax = 64 * 1024 * 1024       // 0.4.20: room for a list of several hundred thousand files
    static let richMax = 2 * 1024 * 1024            // formatting (HTML and RTF together) beyond this is left out
    static let richBluetooth = 32 * 1024            // formatted text bigger than this goes as plain text over Bluetooth
    static let fetchStall: TimeInterval = 30        // a fetch attempt with nothing arriving for this long is tried again
    static let offerWindow: TimeInterval = 900      // 0.4.16: an offer can be started, and a fetch can resume, for 15 min
    static let appleFresh: TimeInterval = 3600      // 0.4.16: Macs seen sharing Apple's clipboard this lately count as linked
    static let appleKinds: Set<String> = ["text", "rich", "image", "files"]
    static let fetchChunk = 256 * 1024
    static let bluetoothSeconds = 60.0
    static let defaultBleRate = 20_000.0
    static let keepDefault = 120        // how long a copy stays available to a machine that reconnects (0.4.11: 2 min, as Apple)
    static let keepMax = 900
    static let invite: TimeInterval = 120
    static let inviteTries = 5
    static func chunk(_ kind: String) -> Int { kind == "bluetooth" ? 2 * 1024 : 32 * 1024 }
    static func order(_ kind: String) -> Int { ["network": 0, "bluetooth": 1][kind] ?? 9 }
}

let imageMimes: Set<String> = ["image/png", "image/jpeg", "image/gif", "image/heic"]     // HEIC since 0.5.4: sent as it is

/// One line for the hover and the log: what a copy was, never what it said.
func describe(kind: String, size: Int, mime: String, s: [String: Int]) -> String {
    if kind == "files" {
        let n = s["lines"] ?? 0                     // a files copy carries its count in "count" and in "lines"
        return "\(n) \(n == 1 ? "file" : "files"), \(human(Double(size)))"
    }
    if kind == "offer" {                            // 0.4.15: files sent when pasted; "total" is their size
        let n = s["lines"] ?? 0
        return "\(n) \(n == 1 ? "file" : "files"), \(human(Double(s["total"] ?? 0))), sent when pasted"
    }
    if kind == "rich" {
        return "formatted text, \(human(Double(size))), \(s["chars"] ?? 0) characters, \(s["words"] ?? 0) words, \(s["lines"] ?? 0) lines"
    }
    if kind == "image" {
        let fmt = ["image/png": "PNG", "image/jpeg": "JPEG", "image/gif": "GIF", "image/heic": "HEIC"][mime] ?? "image"
        return "image (\(fmt)), \(human(Double(size))), \(s["width"] ?? 0) × \(s["height"] ?? 0)"
    }
    return "\(kind), \(human(Double(size))), \(s["chars"] ?? 0) characters, \(s["words"] ?? 0) words, \(s["lines"] ?? 0) lines"
}

func imageKey(_ w: Int, _ h: Int) -> String { "img:\(w)x\(h)" }

/// The same text with or without its formatting: a key from the plain text's hash.
func textKey(_ meta: [String: Any]) -> String? {
    if strv(meta["kind"]) == "text" { return "txt:" + strv(meta["sha256"]) }
    if strv(meta["kind"]) == "rich", !strv(meta["tsha"]).isEmpty { return "txt:" + strv(meta["tsha"]) }
    return nil
}

/// Other marks a copy leaves, besides its hash, for recognising it when it comes back.
func echoKeys(_ meta: [String: Any], _ data: Data) -> [String] {
    var keys: [String] = []
    let kind = strv(meta["kind"])
    if kind == "image" { keys.append(imageKey(intv(meta["width"]), intv(meta["height"]))) }
    if let t = textKey(meta) { keys.append(t) }
    if kind == "offer", let m = parseManifest(data) { keys += topLevel(m.files, m.dirs).map { "fname:" + $0 } }
    if kind == "files", let u = unpackBundle(data) {
        keys += topLevel(u.files.map { ManifestFile(name: $0.name, size: $0.data.count, mtime: $0.mtime) }, u.dirs).map { "fname:" + $0 }
    }
    return keys
}

/// Files this machine offered: sent when another machine pastes them. Kept on disk, so a restart can still serve.
final class Offer {
    let files: [DiskFile], total: Int, at: Date
    var last: Date?
    init(files: [DiskFile], at: Date = Date(), last: Date? = nil) {
        self.files = files; total = files.reduce(0) { $0 + $1.size }; self.at = at; self.last = last
    }
    var alive: Bool { Date().timeIntervalSince(max(at, last ?? at)) <= Limits.offerWindow }
    var json: [String: Any] {
        ["files": files.map { [$0.name, $0.url.path, $0.size, $0.mtime] as [Any] }, "at": at.timeIntervalSince1970,
         "last": (last ?? at).timeIntervalSince1970]
    }
    static func from(_ d: [String: Any]) -> Offer? {
        guard let list = d["files"] as? [[Any]] else { return nil }
        let files = list.compactMap { e -> DiskFile? in
            guard e.count == 4, let n = e[0] as? String, let p = e[1] as? String else { return nil }
            return DiskFile(name: n, url: URL(fileURLWithPath: p), size: intv(e[2]), mtime: intv(e[3]))
        }
        return Offer(files: files, at: Date(timeIntervalSince1970: (d["at"] as? Double) ?? 0),
                     last: Date(timeIntervalSince1970: (d["last"] as? Double) ?? 0))
    }
}

/// A fetch of offered files running here, over all its attempts.
final class FetchJob {
    let files: [ManifestFile], pl: Placer, tr: Transfer, origin: String
    var have: [Int], state: [String], notes: [String?], tries: [Int]
    var last = Date()
    let lock = NSLock()
    init(files: [ManifestFile], pl: Placer, tr: Transfer, origin: String) {
        self.files = files; self.pl = pl; self.tr = tr; self.origin = origin
        have = Array(repeating: 0, count: files.count); state = Array(repeating: "todo", count: files.count)
        notes = Array(repeating: nil, count: files.count); tries = Array(repeating: 0, count: files.count)
    }
    var todo: Bool { state.contains("todo") }
}

/// One attempt of a fetch: a request on one connection, and what comes back.
final class Attempt {
    let session: Session, job: FetchJob
    let ev = DispatchSemaphore(value: 0)
    var end: String?, cur: (Int, FileHandle)?, last = Date()
    init(session: Session, job: FetchJob) { self.session = session; self.job = job }
}

/// Two Macs Apple's clipboard links: when last seen, how long it takes, misses since.
struct ApplePair { var seen: Double, delay: Double, misses: Int, at: Double }

func nowMs() -> Int { Int(Date().timeIntervalSince1970 * 1000) }
func now() -> TimeInterval { Date().timeIntervalSince1970 }
func spawn(_ f: @escaping () -> Void) { Thread.detachNewThread(f) }

final class Recv {
    let meta: [String: Any], session: Session, tr: Transfer
    var buf = Data()
    let started = Date()
    var asked = false           // December 2026: the person here pressed Get for it (section 9b)
    init(meta: [String: Any], session: Session, tr: Transfer) { self.meta = meta; self.session = session; self.tr = tr }
}

final class PeerState {
    var path: String
    var done = 0
    var state = "active"
    var note: String?
    var size: Int?              // 0.4.15: when this member gets a different size (plain text in place of formatted)
    init(path: String, size: Int? = nil) { self.path = path; self.size = size }
}

final class Transfer {
    let id: String, direction: String, kind: String, size: Int
    let summary: [String: Int]
    let mime: String
    var peers: [String: PeerState] = [:]
    let started = now()
    var finished: TimeInterval?
    var samples: [(Double, Int)] = []
    var state = "active"        // active | done | failed | cancelled
    var cancelled = false
    private let lock = NSLock()

    init(id: String, direction: String, meta: [String: Any]) {
        self.id = id; self.direction = direction
        kind = strv(meta["kind"]); size = intv(meta["size"])
        summary = ["chars": intv(meta["chars"]), "words": intv(meta["words"]), "lines": intv(meta["lines"]),
                   "width": intv(meta["width"]), "height": intv(meta["height"]), "total": intv(meta["total"])]
        mime = strv(meta["mime"])
    }

    var doneBytes: Int { peers.values.reduce(0) { $0 + $1.done } }
    var totalBytes: Int { peers.isEmpty ? size : peers.values.reduce(0) { $0 + ($1.size ?? size) } }
    var fraction: Double { totalBytes == 0 ? 1 : min(1, Double(doneBytes) / Double(totalBytes)) }

    func rate(over: Double = 1.0) -> Double {
        lock.lock(); defer { lock.unlock() }
        guard samples.count >= 2, let last = samples.last else { return 0 }
        var first = samples[0]
        for s in samples.reversed() { first = s; if last.0 - s.0 >= over { break } }
        return last.0 > first.0 ? Double(last.1 - first.1) / (last.0 - first.0) : 0
    }

    func avgRate() -> Double {
        let dur = (finished ?? now()) - started
        return dur > 0 ? Double(doneBytes) / dur : 0
    }

    func secondsLeft() -> Double? {
        let r = rate(over: 2.0) > 0 ? rate(over: 2.0) : avgRate()
        return r > 0 ? Double(totalBytes - doneBytes) / r : nil
    }

    func sample() {
        lock.lock(); defer { lock.unlock() }
        samples.append((now() - started, doneBytes))
        if samples.count > 2400 { samples.removeFirst(1200) }
    }

    func samplesCopy() -> [(Double, Int)] { lock.lock(); defer { lock.unlock() }; return samples }
}

protocol EngineUI: AnyObject {
    func stateChanged()
    func transfer(_ t: Transfer)
    func joinRequest(peer: [String: Any], sas: String, respond: @escaping (Bool) -> Void)
    func log(_ line: [String: Any])
    func removedFromGroup()
}

protocol ClipboardWriter: AnyObject {
    func writeText(_ s: String)
    func writeImage(_ data: Data, mime: String)
    func writeFiles(_ bundle: Data)                 // 0.4.14: a files bundle (see packFiles)
    func writeRich(_ r: RichText)                   // 0.4.15: text with its formatting
    func writeOffer(_ meta: [String: Any], _ manifest: Data)   // 0.4.15: files to fetch when the user pastes
    func willWrite(_ meta: [String: Any], from: String)       // 0.4.18: whose copy the next write is, for the paste notice
    func cameFrom(_ name: String)                   // Dec 2026: the copy Apple's clipboard brought was made on that machine
    func again()                                    // Dec 2026: the copy on the clipboard was made again: its 2 minutes start afresh
}
extension ClipboardWriter { func cameFrom(_ name: String) {}; func again() {} }

protocol Transport: AnyObject {
    func groupChanged()
    func inviteChanged()
    func findInvite(_ ikey: Data, timeout: TimeInterval) -> Pipe?
    func dial(_ ip: String, _ port: UInt16) -> Pipe?     // 0.4.21: pairing by holding keys (network only)
}
extension Transport { func dial(_ ip: String, _ port: UInt16) -> Pipe? { nil } }

/// 0.4.21: the pairing screen is open (pairing by holding keys).
final class HoldState {
    struct Peer { var ip: String?; var port: UInt16; let flag: UInt8; let sid: Data; var at: TimeInterval; var ble: Bool; var rssi: Double? }
    /// A machine that pressed with us and whose key and hold match ours: its connection, ready for the numbers.
    struct Fit {
        let pipe: Pipe, ikey: Data, role: String, flag: UInt8, send: Data, recv: Data, old: Bool
        var one: (Data, Data)? = nil            // December 2026 (section 6b): the screen ids (joiner's, inviter's); no invite key
    }
    final class Attempt {
        let cands: [Data], down: TimeInterval, up: TimeInterval
        var ask: Engine.AskNumber?                        // (var since December 2026: Pair wraps it, section 6b)
        let cond = NSCondition()                          // guards the four below
        var open = true, out: [Data: String] = [:], fits: [Fit] = [], fit: Fit?
        var wait = Hold.laterSecs, near: Data?
        init(_ c: [Data], ms: Int, ask: Engine.AskNumber?) { cands = c; up = HoldState.clock(); down = up - Double(ms) / 1000; self.ask = ask }
        // December 2026 (section 6b): Pair with one machine ready. No key: never open to the calls of a key press.
        var one: Data?, calling = false, taken = false
        var done: ((String, String) -> Void)?
        init(one sid: Data, calling: Bool, ask: Engine.AskNumber?, done: ((String, String) -> Void)?) {
            cands = []; up = HoldState.clock(); down = up; self.ask = ask
            open = false; one = sid; self.calling = calling; self.done = done
        }
        var isOpen: Bool { cond.lock(); defer { cond.unlock() }; return open }
    }
    static func clock() -> TimeInterval { ProcessInfo.processInfo.systemUptime }
    let sid = C.random(7)
    var tries = Hold.tries, wrong: [Data: Int] = [:]
    var used = HoldState.clock()
    var peers: [Data: Peer] = [:]
    var attempt: Attempt?
    var busy = false
    var pair: String?, role: String?
    var codes: [Data: TimeInterval] = [:]       // machines on the network showing an invite code, for the radar
    /// December 2026: how the pairing screen shows a number when the other machine's person presses Pair.
    var listen: (done: (String, String) -> Void, ask: Engine.AskNumber)?
    /// December 2026: machines Pair failed with before a number was shown: the keys only, from then on.
    var oneOff: Set<Data> = []
}

/// 0.4.21: one machine on the radar. kind: "member" (dim on the pairing screen), "ready" (another pairing screen),
/// "code" (a machine showing a code). link: "network" if linked that way at all, else "bluetooth", or nil (not linked).
struct RadarBlip { let key: String, label: String, radius: CGFloat, kind: String, link: String? }

struct Invite { let code: String; let key: Data; let until: TimeInterval; var tries = 0 }

struct LastCopy {
    let at: TimeInterval, direction: String, peers: [String], paths: [String], kind: String, size: Int
    let chars: Int, words: Int, lines: Int, secs: Double, rate: Double
    let mime: String, width: Int, height: Int
    var total = 0
    var note = ""                       // "not on the clipboard: ..." when a received copy could not be put there
    var summary: [String: Int] { ["chars": chars, "words": words, "lines": lines, "width": width, "height": height, "total": total] }
}

final class Engine {
    let store: Store
    weak var clip: ClipboardWriter?
    weak var ui: EngineUI?
    let lock = NSRecursiveLock()
    private let writeLock = NSLock()      // clipboard writes, so an older copy never lands after a newer one
    private var localPending = 0          // clipboard changes on this machine reported but not yet taken in
    private var deferred: (key: (Int, String), meta: [String: Any], data: Data)?   // an incoming write waiting for those
    let me: [String: Any]
    var meId: String { strv(me["id"]) }
    private(set) var sessions: [String: [Session]] = [:]
    private(set) var transfers: [String: Transfer] = [:]
    private var recvs: [String: Recv] = [:]
    private var offers: [String: Offer] = [:]       // 0.4.15: copy id -> files offered here
    private var fetches: [String: Attempt] = [:]    // fetch attempt id -> an attempt running here
    private var jobs: [String: FetchJob] = [:]      // 0.4.16: transfer id -> a fetch running here
    private var recent: [[String: Any]] = []        // 0.4.16: files received lately, for reuse when the same files come again
    private(set) var applePairs: [String: ApplePair] = [:]   // 0.4.16: "id|id" (sorted) -> Macs Apple's clipboard links
    private var expects: [String: (keys: [String], from: String, via: String, at: Date, ctr: Int, origin: String)] = [:]
    private var appleOK: [String: Set<String>] = [:]          // copy id -> Macs that said Apple's clipboard brought it
    private var appliedFrom: [String: (String, Date)] = [:]   // echo key -> origin and time of copies applied here
    private var serving: [String: Transfer] = [:]   // fetch id -> the transfer of a fetch we are answering
    private var outCurrent: Transfer?
    private var latest: (meta: [String: Any], data: Data, at: TimeInterval)?
    // December 2026 (PROTOCOL.md section 9a): one copy goes round once, whatever else syncs the clipboards.
    /// What else is known of `latest`: when it was last seen on a clipboard here, its marks, and when it was written here.
    private var latestMore = LatestMore()
    private struct LatestMore {
        var seen: TimeInterval = 0
        var marks = Set<String>()
        var loose = Set<String>()
        var look: [UInt8]? = nil
        var wrote: TimeInterval = 0
    }
    private var seenMarks: [String: Int] = [:]              // mark -> when (ms), of the last copies; memory only
    private var seenRemote: [String: TimeInterval] = [:]    // keyed marks other members told of -> when heard
    private var replaced: [String: TimeInterval] = [:]      // mark -> when a copy stopped being the newest, for a moment
    private var copyIds: [String: TimeInterval] = [:]       // the ids of the last copies -> when
    private var memberSince: [String: Int] = [:]            // member -> when it joined while this machine ran (ms)
    private var againTimes: (id: String, at: [TimeInterval]) = ("", [])
    private var autoSent: [TimeInterval] = []               // times of copies made here by themselves (the breaker)
    private var slowedUntil: TimeInterval = 0
    private var recvTimes: [String: [TimeInterval]] = [:]   // origin -> times of copies written from it (the breaker)
    private var held: (key: (Int, String), meta: [String: Any], data: Data)?    // a copy the breaker holds back
    private var offerHeld: (() -> Void)?                     // ... and one made here that waits to be sent
    private var offerHeldAt: (Int, String) = (0, "")         // ... and the newest copy here when it began to wait
    private var otherHere = false                           // the clipboard here holds something that was not sent
    static let sameSeconds: TimeInterval = 120, looseSeconds: TimeInterval = 10, staleSeconds: TimeInterval = 1.5
    static let seenMax = 50, seenSeconds: TimeInterval = 86400
    static let againGap: TimeInterval = 5, againMax = 3
    static let burstSent = 5, burstSentSecs: TimeInterval = 3, burstPause: TimeInterval = 30
    static let burstRecv = 5, burstRecvSecs: TimeInterval = 2, burstHold: TimeInterval = 1
    static let speakStep: TimeInterval = 0.3
    private var bleTesting = 0              // Bluetooth speed tests running here: no dialing unknown devices meanwhile
    static let repeatSeconds: TimeInterval = 30     // the same content from another machine this soon isn't written again
    private var applied: (Int, String) = (0, "")
    /// 0.5.4: earlier numbers of the newest copy ("ctr origin"): the same copy came again before it was written.
    private var also: Set<String> = []
    private func isNewest(_ key: (Int, String)) -> Bool { applied == key || also.contains("\(key.0) \(key.1)") }
    private var wrote: [String: TimeInterval] = [:]
    private(set) var lastCopy: LastCopy?
    // December 2026: where the last copy made here didn't get to, and a copy that was coming here and broke off
    // (see notDelivered). Under `lock`.
    private var und: (id: String, at: TimeInterval, kind: String, size: Int, to: [String: (why: String, at: TimeInterval)], seen: Bool)?
    private var undIn: (id: String, at: TimeInterval, from: String, kind: String, size: Int, seen: Bool)?
    private var unlinked: [String: TimeInterval] = [:]      // member id -> when its last link went
    /// A transfer that broke, or a member that just went, has this long to come right before it counts.
    var notDeliveredGrace: TimeInterval = 5
    // December 2026 (PROTOCOL.md section 9b): copies older than 2 minutes, fetched by hand. Under `lock`.
    // `olderHeld`: what other members said they still hold (member id -> the note); `olderAsked`: copy id -> the
    // member it was asked from; `olderTold`: this machine's copy that members were told about, and which members.
    private var olderHeld: [String: [String: Any]] = [:]
    private var olderAsked: [String: String] = [:]
    private var olderTold: (id: String, who: Set<String>) = ("", [])
    static let olderMax: TimeInterval = 3600        // an older copy can be fetched by hand for an hour
    static let olderKinds: Set<String> = ["text", "rich", "image", "files"]
    static let olderFields = ["id", "ctr", "origin", "kind", "size", "ts", "chars", "words", "lines", "mime", "width", "height", "count"]
    /// A copy this new is sent by itself to a member that links: 2 minutes. A test makes it short.
    var catchUpWindow: TimeInterval = Limits.catchUp
    var bleRate: [String: Double] = [:]
    #if os(iOS)
    static let myOS = "ios"
    #else
    static let myOS = "mac"
    #endif
    private var asleep = false                  // between dropLinks and callMembers (iPhone): no network links
    var peerOS: [String: String] = [:]          // peer id -> "mac", "windows" or "linux", from its hello
    private var bleDev: [String: BleDial] = [:] // Bluetooth device we may connect to -> dialing state
    private var bleMemberDrop = Date.distantPast // 0.4.13: when a member's Bluetooth link last ended
    private var nudged = Date.distantPast        // when a copy or another use last called the members (nudge)
    private var nudgedUnknown = Date.distantPast // ... and last gave resting unknown Bluetooth devices an extra try
    private var bleLinks: [String: [Date]] = [:] // peer id -> times a Bluetooth link to it was made
    var lastSpeedNote: String?                  // why the last speed test did not run, for the window
    private var roleOverride: [String: (central: String, until: Date?)] = [:]   // peer -> who connects (testing)
    struct BleDial { var mid: String?; var next = Date.distantPast; var fails = 0; var seen = Date(); var why: String? }
    /// An unknown Bluetooth device gets this many tries, then this long (seconds) left alone (PROTOCOL.md section 6).
    static let unknownTries = 3
    static let unknownRest = 600
    private var probes: [String: DispatchSemaphore] = [:]
    private var speedRuns: [String: SpeedRun] = [:]      // speed tests this machine runs
    private var speedIn: [String: (Int, Int)] = [:]      // another machine's sending test: bytes so far, size
    private var speedStop: Set<String> = []              // tests another machine asked us to stop sending

    final class SpeedRun {
        let size: Int
        let t0 = Date()
        var bytes = 0
        var samples: [(Double, Int)] = [(0, 0)]
        var stop = false
        let done = DispatchSemaphore(value: 0)
        var finished = false
        init(size: Int) { self.size = size }
    }

    struct SpeedResult {
        var pingMs: Double?
        var up: Double?, down: Double?
        var upSize = 0, downSize = 0
        var fallback = false
    }
    private(set) var invite: Invite?
    private(set) var hold: HoldState?
    var portmap: PortMapper?        // the router forward (PortMap.swift), set by the shell
    /// iOS or macOS doesn't let this app use the local network: the person said no, or hasn't answered (set by Lan).
    var networkOff = false
    private var whereSent: [String: AnyHashable]?
    var transports: [Transport] = []
    private(set) var logLines: [[String: Any]] = []
    var logURL: URL?
    var showContent = false
    var listenPort: Int?           // set by the network transport; told to members so they don't dial back
    var watchOnly = false

    init(store: Store, clip: ClipboardWriter?, ui: EngineUI?) {
        self.store = store; self.clip = clip; self.ui = ui
        me = store.me
        spawn { [weak self] in while let s = self { s.keepalive(); Thread.sleep(forTimeInterval: 2.5) } }
        spawn { [weak self] in while self != nil { Thread.sleep(forTimeInterval: 30); self?.whereTick() } }
    }

    // MARK: Bluetooth trace (runs on both machines during a Bluetooth speed test)
    private var traceUntil = Date.distantPast
    private var traceCount = 0
    static let traceMax = 6000

    var tracing: Bool { Date() < traceUntil && traceCount < Engine.traceMax }

    /// One line of the Bluetooth trace, written only while a trace runs.
    func trace(_ where_: String, _ detail: String) {
        guard tracing else { return }
        traceCount += 1
        log(["what": "ble trace", "src": where_, "note": detail])
    }

    func setTrace(_ secs: Double, _ why: String) {
        let on = secs > 0
        traceUntil = on ? Date().addingTimeInterval(secs) : .distantPast
        if on { traceCount = 0 }
        lock.lock(); let ble = sessions.values.flatMap { $0 }.filter { $0.kind == "bluetooth" }; lock.unlock()
        for s in ble { s.tracer = on ? { [weak self] w, d in self?.trace(w, d) } : nil }
        log(["what": "ble trace", "src": "trace", "note": (on ? "on: " : "off: ") + why
             + ble.map { "; link to \(nameOf($0.peerId)) \($0.counters())" }.joined()])
    }

    static let keepaliveAfter: TimeInterval = 10   // seconds of silence on a Bluetooth link before sending a ping
    static let oneWayAfter: TimeInterval = 5       // seconds after that ping went out with no answer: one-way link
    static let deadAfter: TimeInterval = 40        // seconds of silence before the link is dropped, whatever else
    static let stuckAfter: TimeInterval = 120      // ... even while the ping still waits behind a long send

    /// Bluetooth can stop carrying data, in one direction or both, without either side being told. A quiet link
    /// gets a ping; a link that doesn't answer is closed, so it is made again and the status shown is true.
    private func keepalive() {
        lock.lock(); let ble = sessions.values.flatMap { $0 }; lock.unlock()      // 0.4.21: network links too (sleep leaves them dead)
        let now = Date()
        for s in ble {
            let quiet = now.timeIntervalSince(s.lastRecv)
            let sendingPing = s.lastPing > s.pingDone && s.lastPing > s.lastRecv
            if quiet > Engine.stuckAfter || (quiet > Engine.deadAfter && !sendingPing) {
                log(["what": s.kind, "peer": s.peerId, "note": String(format: "no answer for %.0f s, reconnecting (%@)", quiet, s.counters())])
                s.close()
            } else if s.pingDone > s.lastRecv && now.timeIntervalSince(s.pingDone) > Engine.oneWayAfter {
                log(["what": s.kind, "peer": s.peerId, "note": String(format: "one-way link: no answer to a ping sent %.0f s ago, reconnecting (%@)",
                                                                          now.timeIntervalSince(s.pingDone), s.counters())])
                s.close()
                // A Bluetooth link that went one-way: trace the next one piece by piece, so the log shows where it stops
                if s.kind == "bluetooth" && !tracing { spawn { self.setTrace(90, "after a one-way Bluetooth link") } }
            } else if quiet > Engine.keepaliveAfter && now.timeIntervalSince(s.lastPing) > Engine.keepaliveAfter {
                s.lastPing = now
                spawn { if (try? s.sendJSON(["t": "probe", "n": "keepalive", "want": 0])) != nil { s.pingDone = Date() } }
            }
        }
    }

    // MARK: A copy (or unlocking, waking, opening the paperclip) is the moment a lost link matters
    static let nudgeGap: TimeInterval = 10          // at most one nudge in this many seconds
    static let nudgeQuiet: TimeInterval = 3         // a link silent this long is asked whether it is still there
    static let nudgeAnswer: TimeInterval = 2        // how long its answer, and the network's, are waited for
    static let nudgeUnknownGap: TimeInterval = 120  // a resting unknown Bluetooth device gets one extra try this often

    /// Something the person did means a link is about to be needed (PROTOCOL.md section 3, reconnecting on use).
    /// Nothing happens when every member is linked and no link has gone quiet. Otherwise, at most once in nudgeGap:
    /// the network first (beacons now, the redial pause lifted, the missing members' last addresses dialed, quiet
    /// links pinged); nudgeAnswer later a quiet link that didn't answer is closed and remade over the network; and
    /// nudgeAnswer after that, Bluetooth only for members still not linked at all (their devices' waits cleared, and
    /// at most once in nudgeUnknownGap one more try for resting unknown devices).
    @discardableResult
    func nudge(_ why: String) -> Bool {
        let now = Date()
        lock.lock()
        guard group != nil, store.bool("enabled"), now.timeIntervalSince(nudged) >= Engine.nudgeGap else { lock.unlock(); return false }
        let missing = members().map { strv($0["id"]) }.filter { mid in !(sessions[mid] ?? []).contains { now.timeIntervalSince($0.lastRecv) < 20 } }
        let quiet = sessions.values.flatMap { $0 }.filter { now.timeIntervalSince($0.lastRecv) > Engine.nudgeQuiet }
        if missing.isEmpty && quiet.isEmpty { lock.unlock(); return false }
        nudged = now
        lock.unlock()
        var parts: [String] = []
        if !missing.isEmpty { parts.append("\(missing.count) member\(missing.count == 1 ? "" : "s") not linked, calling now") }
        if !quiet.isEmpty { parts.append("checking \(quiet.count) quiet link\(quiet.count == 1 ? "" : "s")") }
        log(["what": "nudge", "note": "\(why): " + parts.joined(separator: ", ")])
        transports.compactMap { $0 as? Lan }.forEach { $0.callOut() }
        missing.forEach { dialWhere($0) }
        let asked = Date()
        for s in quiet {
            s.lastPing = asked
            spawn { if (try? s.sendJSON(["t": "probe", "n": "keepalive", "want": 0])) != nil { s.pingDone = Date() } }
        }
        spawn { [weak self] in self?.nudgeAfter(quiet, asked: asked) }
        return true
    }

    private func nudgeAfter(_ quiet: [Session], asked: Date) {
        Thread.sleep(forTimeInterval: Engine.nudgeAnswer)
        for s in quiet where s.lastRecv < asked {
            log(["what": s.kind, "peer": s.peerId, "note": "no answer to a check made on use, reconnecting"])
            s.close()
            if s.kind == "network" { dialWhere(s.peerId) }
        }
        Thread.sleep(forTimeInterval: Engine.nudgeAnswer)
        let now = Date()
        lock.lock()
        let still = Set(members().map { strv($0["id"]) }.filter { mid in !(sessions[mid] ?? []).contains { now.timeIntervalSince($0.lastRecv) < 20 } })
        if still.isEmpty { lock.unlock(); return }
        for (k, d) in bleDev where d.mid.map({ still.contains($0) }) == true && d.next > now {
            bleDev[k]?.next = .distantPast; bleDev[k]?.fails = 0; bleDev[k]?.why = nil
        }
        let extra = now.timeIntervalSince(nudgedUnknown) >= Engine.nudgeUnknownGap
        if extra {
            nudgedUnknown = now
            for (k, d) in bleDev where d.mid == nil && d.next > now { bleDev[k]?.next = .distantPast; bleDev[k]?.why = nil }
        }
        lock.unlock()
        log(["what": "nudge", "note": "\(still.count) member\(still.count == 1 ? "" : "s") still off the network: Bluetooth may try now"
             + (extra ? " (one more try for resting unknown devices)" : "")])
    }

    /// 0.4.21: the machine woke from sleep. Its links are dead though nothing says so yet: drop them all, so they
    /// are made again from the next beacon or Bluetooth scan (about 2 seconds) instead of after the keepalive gives up.
    func woke() {
        lock.lock(); let all = sessions.values.flatMap { $0 }; lock.unlock()
        log(["what": "woke", "note": "woke from sleep: reconnecting \(all.count) link\(all.count == 1 ? "" : "s")"])
        all.forEach { $0.close() }
        transports.forEach { $0.groupChanged() }
    }

    /// An iPhone app leaving the screen: iOS is about to suspend it, which leaves its links dead. Closed now, so the
    /// members know at once, and made again by callMembers.
    /// Network links only: iOS keeps Bluetooth links of a suspended app going.
    func dropLinks(_ why: String) {
        lock.lock(); asleep = true; let all = sessions.values.flatMap { $0 }.filter { $0.kind == "network" }; lock.unlock()
        if !all.isEmpty { log(["what": "links closed", "note": why]) }
        forget(all)
    }

    /// Closes these links and takes them off the list at once. Left to their own threads they stayed listed until those
    /// noticed, seconds later on a busy phone, and the next press of the button trusted a link that was gone.
    func forget(_ gone: [Session]) {
        gone.forEach { $0.close() }
        var down: [String] = []
        lock.lock()
        for s in gone {
            guard var l = sessions[s.peerId], l.contains(where: { $0 === s }) else { continue }
            l.removeAll { $0 === s }
            sessions[s.peerId] = l.isEmpty ? nil : l
            if l.isEmpty { down.append(s.peerId); olderHeld[s.peerId] = nil }
        }
        lock.unlock()
        down.forEach { onPeerDown?($0) }
    }

    /// Beacons now, and every member without a network link dialed at the addresses of its last `where` note.
    /// Like nudge, without its once-in-10-seconds limit: for the moment an iPhone app is started to do one thing.
    func callMembers() {
        lock.lock(); asleep = false; lock.unlock()
        transports.compactMap { $0 as? Lan }.forEach { $0.callOut() }
        for m in members() where !hasSession(strv(m["id"]), kind: "network") { dialWhere(strv(m["id"])) }
    }

    // MARK: Bluetooth: who connects to whom
    /// Which side of a Bluetooth link to this member should do the connecting. A Mac can't ask for a faster
    /// connection and Windows can, so a Mac lets a Windows or Linux machine connect to it; otherwise the member
    /// with the smaller id connects.
    func prefersMeCentral(_ mid: String) -> Bool {
        if roleFixed(mid), let o = roleOverride[mid] { return o.central == meId }
        // An iPhone always connects: while its app is in the background only Apple devices can see it advertise.
        if Engine.myOS == "ios" { return true }
        let po = osOf(mid)
        if Engine.myOS != "mac" && po == "mac" { return true }
        if Engine.myOS == "mac", let po = po, po != "mac" { return false }
        return meId < mid
    }

    static let yieldSeconds: TimeInterval = 20      // how long the side that shouldn't connect waits for the other

    /// A member's OS: from its hello, else from its member entry. Call with the lock held.
    func osOf(_ mid: String) -> String? {
        if let o = peerOS[mid] { return o }
        let p = strv(group.flatMap { gMembers($0)[mid] }?["platform"])
        return ["mac", "windows", "linux", "ios", "android"].contains(p) ? p : nil
    }

    /// 0.4.13: a Mac never connects to a Windows or Linux machine over Bluetooth (unless the role is set for
    /// testing). Windows as the receiving side backs up its notifications, so those links always went one-way
    /// after 15-20 s, again and again; the PC connects to the Mac instead. Call with the lock held.
    func macLeavesBleTo(_ mid: String) -> Bool {
        guard Engine.myOS == "mac", !roleFixed(mid), let o = osOf(mid) else { return false }
        return o != "mac"
    }

    /// For the hover panel: a member this Mac waits for over Bluetooth.
    func waitsForBle(_ mid: String) -> Bool { lock.lock(); defer { lock.unlock() }; return macLeavesBleTo(mid) }

    /// Asked by the Bluetooth transport before it connects to a machine advertising our group: whether to connect
    /// now. Spaces out attempts after short-lived links, doesn't dial a member we already have a live link to,
    /// and lets the preferred side connect first. Logs only when the answer changes.
    /// Call with the lock held.
    private func allBleLinked(_ now: Date) -> Bool {
        let ms = members()
        return !ms.isEmpty && ms.allSatisfy { m in
            (sessions[strv(m["id"])] ?? []).contains { now.timeIntervalSince($0.lastRecv) < 20 } }      // Bluetooth or network
    }

    /// Asked about once a second by the Bluetooth transport while a connection it started is still being set up:
    /// false cancels it. A device not yet known to be a member is given up once every member is linked, or while a
    /// Bluetooth speed test runs, so it doesn't take radio time from the links in use.
    /// Whether this Bluetooth device is known to be a member (from an earlier link).
    func bleKnown(_ dev: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return bleDev[dev]?.mid != nil
    }

    func bleKeepDialing(_ dev: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if bleDev[dev]?.mid != nil { return true }
        return !(bleTesting > 0 || allBleLinked(Date()))
    }

    func bleMayDial(_ dev: String) -> Bool {
        let now = Date()
        lock.lock()
        var d = bleDev[dev] ?? BleDial()
        let why: String, text: String
        if now < d.next {
            why = "wait"; text = String(format: "waiting %.0f s before connecting again", d.next.timeIntervalSince(now))
        } else if let mid = d.mid, (sessions[mid] ?? []).contains(where: { $0.kind == "bluetooth" && now.timeIntervalSince($0.lastRecv) < 20 }) {
            why = "linked"; text = "already linked"
        } else if let mid = d.mid, (sessions[mid] ?? []).contains(where: { $0.kind == "network" && now.timeIntervalSince($0.lastRecv) < 20 }) {
            // The network already links this member: Bluetooth is only the fallback. (Links made anyway went
            // one-way and were remade every 15 to 20 s on the phone's hotspot, Dec 20.)
            why = "net"; text = "not connecting: the network links us, Bluetooth is the fallback"
        } else if d.mid == nil, allBleLinked(now) {
            why = "unknown"; text = "not trying an unknown device: every member is already linked"
        } else if d.mid == nil, bleTesting > 0 {
            why = "unknown"; text = "not trying an unknown device during a Bluetooth speed test"
        } else if d.mid == nil, now.timeIntervalSince(bleMemberDrop) < Engine.yieldSeconds {
            why = "unknown"; text = "not trying an unknown device for \(Int(Engine.yieldSeconds)) s after a member's link ended"
        } else if let mid = d.mid, macLeavesBleTo(mid) {
            why = "pc"; text = "not connecting: \(osOf(mid) == "linux" ? "Linux" : "Windows") machines connect to this Mac"
        } else if let mid = d.mid, !prefersMeCentral(mid), roleFixed(mid) {
            why = "yield"; text = "the other side connects (Bluetooth role set for testing)"
        } else if let mid = d.mid, !prefersMeCentral(mid), now.timeIntervalSince(d.seen) < Engine.yieldSeconds {
            why = "yield"; text = "leaving it \(Int(Engine.yieldSeconds)) s to connect to us first"
        } else {
            why = "dial"; text = "connecting"
        }
        let changed = why != d.why
        d.why = why
        bleDev[dev] = d
        let mid = d.mid
        lock.unlock()
        if changed {
            var l: [String: Any] = ["what": "bluetooth", "note": "device \(dev.suffix(8)): \(text)"]
            if let m = mid { l["peer"] = m }
            log(l)
        }
        return why == "dial"
    }

    /// Told by the Bluetooth transport when a link it made ends (or never got going).
    func bleDialDone(_ dev: String, pipe: Pipe?, started: Date) {
        let now = Date()
        let mid = (pipe as? QueuePipe)?.peerId
        let lasted = now.timeIntervalSince(started)
        lock.lock()
        var d = bleDev[dev] ?? BleDial()
        if let m = mid { d.mid = m }
        var wait: Int
        var rest = false
        // a link that got going and lasted resets the wait; a slow failure counts as a failure
        if mid != nil && lasted >= 10 { d.fails = 0; wait = 1 } else { d.fails += 1; wait = min(30, 1 << min(d.fails, 5)) }
        // A device not known to be a member that made no link 3 times is left alone for 10 minutes, then tried again
        // only if it is still advertising (an entry not seen for 90 s is forgotten). Without this a device that never
        // answers, such as a member's second advertisement, was dialled for 15 s of every 30 for as long as any member
        // was away (Dec 21).
        if d.mid == nil && mid == nil && d.fails >= Engine.unknownTries { wait = Engine.unknownRest; d.fails = 0; rest = true }
        d.next = now.addingTimeInterval(TimeInterval(wait)); d.seen = now; d.why = nil
        bleDev[dev] = d
        lock.unlock()
        var l: [String: Any] = ["what": "bluetooth", "note": rest
            ? String(format: "device %@: no link made after %d tries, leaving it alone for %d minutes", String(dev.suffix(8)), Engine.unknownTries, Engine.unknownRest / 60)
            : String(format: "device %@: %@ after %.1f s, next try in %d s", String(dev.suffix(8)), mid == nil ? "no link made" : "link ended", lasted, wait)]
        if let m = mid { l["peer"] = m }
        log(l)
    }

    // MARK: Bluetooth roles, for testing (PROTOCOL.md: ble_role)
    func roleFixed(_ mid: String) -> Bool {
        guard let o = roleOverride[mid] else { return false }
        return o.until.map { Date() < $0 } ?? true
    }

    /// Which member connects over Bluetooth to `mid`: a member id, or "" for automatic; secs 0 = until changed.
    /// Both machines are told, the link in the wrong role is closed, and the side that should connect dials at once.
    func setBleRole(_ mid: String, central: String, secs: Double = 0, afterTest: Bool = false) {
        lock.lock()
        let all = sessions[mid] ?? []
        lock.unlock()
        if let s = all.first(where: { $0.kind == "network" }) ?? all.first(where: { $0.kind == "bluetooth" }) {
            var msg: [String: Any] = ["t": "ble_role", "central": central, "secs": secs]
            if afterTest { msg["after_test"] = true }
            try? s.sendJSON(msg)
        }
        applyRole(mid, central: central, secs: secs, why: "set here")
    }

    private func applyRole(_ mid: String, central: String, secs: Double, why: String) {
        lock.lock()
        if central.isEmpty { roleOverride.removeValue(forKey: mid) }
        else { roleOverride[mid] = (central, secs > 0 ? Date().addingTimeInterval(secs) : nil) }
        for k in bleDev.keys { bleDev[k]?.next = .distantPast; bleDev[k]?.fails = 0; bleDev[k]?.seen = Date(); bleDev[k]?.why = nil }
        let wrong = central.isEmpty ? [] : (sessions[mid] ?? []).filter { $0.kind == "bluetooth" && $0.initiator != (central == meId) }
        lock.unlock()
        let who = central.isEmpty ? "automatic" : (central == meId ? "this machine connects" : "\(nameOf(mid)) connects")
        log(["what": "bluetooth", "peer": mid, "note": "Bluetooth role: \(who)" + (!central.isEmpty && secs > 0 ? " for \(Int(secs)) s" : "") + " (\(why))"])
        for x in wrong {
            log(["what": "bluetooth", "peer": mid, "note": "closing the Bluetooth link to swap roles"])
            x.close()
        }
    }

    var bleRoleSetting: String {
        let v = strv(store.get("ble_role"))
        return ["auto", "me", "other"].contains(v) ? v : "auto"
    }

    /// The testing menu's Bluetooth role, for every member: "auto", "me" (this machine connects) or "other".
    func setBleRoleSetting(_ v: String) {
        store.set("ble_role", v)
        for m in members() {
            let id = strv(m["id"])
            setBleRole(id, central: v == "auto" ? "" : (v == "me" ? meId : id))
        }
    }

    /// Bluetooth speed test with the current roles, then with the other member connecting, then automatic again.
    func speedTestBothRoles(_ mid: String,
                            progress: @escaping (String, Int, Int, Double, Double, String) -> Void = { _, _, _, _, _, _ in },
                            cancelled: @escaping () -> Bool = { false }) -> [(who: String, result: SpeedResult?)] {
        var out: [(who: String, result: SpeedResult?)] = []
        guard let s = sessionFor(mid, "bluetooth") else { return out }
        let firstMe = s.initiator
        for (i, meConnects) in [firstMe, !firstMe].enumerated() {
            let who = (meConnects ? strv(me["name"]) : nameOf(mid)) + " connects"
            if i == 1 {
                if cancelled() { break }
                progress("ping", 0, 0, 0, 0, "swapping roles: \(who)")
                setBleRole(mid, central: meConnects ? meId : mid, secs: 180)
                let t0 = Date()
                var up = false
                while Date().timeIntervalSince(t0) < 30 && !cancelled() {
                    if let x = sessionFor(mid, "bluetooth"), x.initiator == meConnects { up = true; break }
                    Thread.sleep(forTimeInterval: 0.5)
                }
                if !up {
                    out.append((who, nil))
                    lastSpeedNote = "\(who.replacingOccurrences(of: " connects", with: "")) couldn't connect within 30 s"
                    break
                }
                Thread.sleep(forTimeInterval: 2)
            }
            out.append((who, speedTest(mid, kind: "bluetooth", progress: progress, cancelled: cancelled, checkStable: false)))
        }
        // 0.4.14: a Bluetooth test always ends in automatic roles, here and on the other machine (a testing role
        // left on had the laptop forcing its own role on every reconnect)
        if bleRoleSetting != "auto" { store.set("ble_role", "auto") }
        setBleRole(mid, central: "", afterTest: true)
        let fmt = { (v: Double?) in v.map { String(format: "%.1f KB/s", $0 / 1024) } ?? "failed" }
        log(["what": "speed test", "src": "bluetooth", "peer": mid, "note": "both roles: " + out.map { o in
            o.result.map { "\(o.who): \(strv(me["name"])) sends \(fmt($0.up)), receives \(fmt($0.down))" } ?? "\(o.who): not tested"
        }.joined(separator: " · ")])
        return out
    }

    /// The menu's Bluetooth trace item: five minutes of trace on this machine, or off.
    func traceToggle() {
        if tracing { setTrace(0, "stopped from the menu") } else { setTrace(300, "started from the menu for 5 minutes") }
    }

    // MARK: reachable from other networks (0.4.11)
    var reachableEnabled: Bool { (store.get("reachable") as? Bool) ?? true }

    func setReachable(_ on: Bool) { store.set("reachable", on); portmap?.poke() }

    func reachChanged(_ pm: PortMapper) {
        let lp = listenPort.map { String($0) } ?? "47866"
        let note: String
        switch pm.state {
        case "ok": note = "reachable from other networks at \(pm.address ?? "") (\(pm.how ?? ""))"
        case "manual": note = "the router did not forward a port: forward TCP \(lp) to this machine by hand"
        case "shared": note = "not reachable from other networks: the router's address \(pm.publicIP ?? "") is shared by the internet provider or by another router"
        case "trying": note = "asking the router to forward a port"
        default: note = "reachable from other networks: off"
        }
        log(["what": "reachable", "note": note])
        sendWhere()
        ui?.stateChanged()
    }

    /// For the menu.
    var reachText: String {
        guard reachableEnabled, let pm = portmap else { return "Off" }
        switch pm.state {
        case "ok": return "Yes, at \(pm.address ?? "")"
        case "trying": return "Asking the router…"
        case "manual": return "Router won't forward: forward TCP \(listenPort.map { String($0) } ?? "47866") to this Mac"
        case "shared": return "No: the internet address is shared (provider or second router)"
        default: return "Off"
        }
    }

    /// The `where` note: where members can reach this machine directly (PROTOCOL.md section 8).
    func myWhere() -> [String: Any] {
        // IPv4 (up to 8) first, then up to 4 IPv6 as [addr]:port, which receivers from before IPv6 drop
        let lan = listenPort.map { p in PortMap.localAddresses().prefix(8).map { "\($0):\(p)" } + PortMap.localAddresses6().map { "[\($0)]:\(p)" } } ?? []
        var w: [String: Any] = ["t": "where", "lan": lan, "pub": NSNull()]
        if reachableEnabled, let a = portmap?.address { w["pub"] = a }
        return w
    }

    private func whereKey(_ w: [String: Any]) -> [String: AnyHashable] {
        ["lan": (w["lan"] as? [String]) ?? [], "pub": (w["pub"] as? String) ?? ""]
    }

    // MARK: extensions (PROTOCOL.md section 14)
    /// Small messages of another feature of the app that hosts ClipBridge, carried on the member sessions: a name
    /// saying whose they are and a small body. Members that don't know the name ignore them.
    var onExt: ((_ peer: String, _ ns: String, _ body: [String: Any]) -> Void)?
    /// A member's session is up and it has said hello.
    var onPeerUp: ((_ peer: String) -> Void)?
    /// A member's last session has gone.
    var onPeerDown: ((_ peer: String) -> Void)?

    /// Send an extension message to one member, or to every connected member. One link per member (the network's
    /// before Bluetooth). Bodies are kept small: nothing over 1024 bytes is sent.
    func sendExt(_ ns: String, _ body: [String: Any], to peer: String? = nil) {
        guard JSONSerialization.isValidJSONObject(body), let raw = try? JSONSerialization.data(withJSONObject: body), raw.count <= 1024 else { return }
        lock.lock()
        let lists = peer.map { [sessions[$0] ?? []] } ?? Array(sessions.values)
        lock.unlock()
        let msg: [String: Any] = ["t": "ext", "ns": ns, "b": body]
        for l in lists {
            if let s = l.first(where: { $0.kind == "network" }) ?? l.first { spawn { try? s.sendJSON(msg) } }
        }
    }

    private func sendWhere() {
        let w = myWhere()
        whereSent = whereKey(w)
        lock.lock(); let targets = sessions.values.compactMap { $0.first }; lock.unlock()
        for s in targets { try? s.sendJSON(w) }
    }

    private func gotWhere(_ mid: String, _ m: [String: Any]) {
        func ok(_ a: String) -> Bool { NetAddr.parseHostPort(a) != nil }
        let good = ((m["lan"] as? [String]) ?? []).filter(ok)
        let lan = Array(good.filter { !$0.hasPrefix("[") }.prefix(8)) + Array(good.filter { $0.hasPrefix("[") }.prefix(4))
        let pub = (m["pub"] as? String).flatMap { ok($0) ? $0 : nil }
        var addrs = (store.get("addrs") as? [String: Any]) ?? [:]
        let old = addrs[mid] as? [String: Any]
        if (old?["lan"] as? [String]) != lan || (old?["pub"] as? String) != pub {
            let all = lan + (pub.map { [$0] } ?? [])
            log(["what": "where", "peer": mid, "note": "reachable at " + (all.isEmpty ? "no address" : all.joined(separator: ", "))])
        }
        var e: [String: Any] = ["lan": lan, "at": Int(Date().timeIntervalSince1970)]
        if let p = pub { e["pub"] = p }
        addrs[mid] = e
        store.set("addrs", addrs)
        if !hasSession(mid, kind: "network") { dialWhere(mid) }
    }

    /// The address a machine was paired at, until its first `where` note: where beacons don't get through (an iPhone, some
    /// guest Wi-Fi) there is no other way to call it back.
    private func remember(_ mid: String, _ pipe: Pipe) {
        guard let p = pipe as? TcpPipe, let ip = p.peerIP else { return }
        let a = p.remoteListen ?? Lan.key(ip, Lan.port)
        var addrs = (store.get("addrs") as? [String: Any]) ?? [:]
        guard NetAddr.parseHostPort(a) != nil else { return }
        addrs[mid] = ["lan": [a], "at": Int(Date().timeIntervalSince1970)] as [String: Any]
        store.set("addrs", addrs)
    }

    /// Tries a member's addresses from its last `where` note: local IPv4, then local IPv6, then the public one.
    private func dialWhere(_ mid: String) {
        guard let lan = transports.compactMap({ $0 as? Lan }).first,
              let a = ((store.get("addrs") as? [String: Any]) ?? [:])[mid] as? [String: Any] else { return }
        let local = (a["lan"] as? [String]) ?? []
        for addr in local.filter({ !$0.hasPrefix("[") }) + local.filter({ $0.hasPrefix("[") }) + ((a["pub"] as? String).map { [$0] } ?? []) {
            if let hp = NetAddr.parseHostPort(addr) { lan.connect(ip: hp.0, port: hp.1) }
        }
    }

    /// Every 30 s: send the `where` note again if this machine's addresses changed, and dial members that have no
    /// network connection at the addresses they last gave.
    private func whereTick() {
        guard group != nil else { return }
        if whereKey(myWhere()) != whereSent ?? [:] { sendWhere() }
        for m in members() where !hasSession(strv(m["id"]), kind: "network") { dialWhere(strv(m["id"])) }
    }

    var keepSeconds: TimeInterval {
        let v = intv(store.get("keep_time"))      // 0.4.11: a new name, so every machine starts again at 2 minutes
        return TimeInterval(max(30, min(Limits.keepMax, v == 0 ? Limits.keepDefault : v)))
    }

    // MARK: group
    var group: [String: Any]? { store.get("group") as? [String: Any] }
    func groupSecret() -> Data? { group.flatMap { C.unb64(strv($0["secret"])) } }
    private func gMembers(_ g: [String: Any]) -> [String: [String: Any]] { (g["members"] as? [String: [String: Any]]) ?? [:] }
    private func gRemoved(_ g: [String: Any]) -> [String: Any] { (g["removed"] as? [String: Any]) ?? [:] }

    func members() -> [[String: Any]] {
        guard let g = group else { return [] }
        let rem = gRemoved(g)
        return gMembers(g).values.filter { rem[strv($0["id"])] == nil && strv($0["id"]) != meId }
            .sorted { strv($0["name"]) < strv($1["name"]) }
    }

    func lookupSignPub(_ mid: String) -> Data? {
        guard let g = group, gRemoved(g)[mid] == nil, let m = gMembers(g)[mid] else { return nil }
        return C.unb64(strv(m["sign_pub"]))
    }

    func createGroup() {
        lock.lock()
        if group == nil {
            store.set("group", ["id": C.hex(C.random(16)), "secret": C.b64(C.random(32)), "members": [meId: me],
                                "removed": [String: Any](), "ctr": 0] as [String: Any])
        }
        lock.unlock()
        groupDidChange()
    }

    func leaveGroup() {
        lock.lock()
        store.set("group", nil)
        let all = sessions.values.flatMap { $0 }
        sessions = [:]
        lock.unlock()
        all.forEach { $0.close() }
        groupDidChange()
    }

    func removeMember(_ mid: String) {
        lock.lock()
        guard var g = group, mid != meId else { lock.unlock(); return }
        var rem = gRemoved(g)
        rem[mid] = nowMs()
        g["removed"] = rem
        store.set("group", g)
        let gone = sessions.removeValue(forKey: mid) ?? []
        lock.unlock()
        broadcastMembers(also: gone)
        gone.forEach { $0.close() }
        groupDidChange()
    }

    private func bundle() -> [String: Any] {
        guard let g = group else { return [:] }
        return ["t": "members", "group_id": strv(g["id"]), "members": Array(gMembers(g).values), "removed": gRemoved(g)]
    }

    func mergeMembers(_ msg: [String: Any], from: String?) {
        var changed = false, removedMe = false
        var drop: [Session] = []
        lock.lock()
        guard var g = group, strv(msg["group_id"]) == strv(g["id"]) else { lock.unlock(); return }
        var mem = gMembers(g), rem = gRemoved(g)
        for e in (msg["members"] as? [[String: Any]]) ?? [] {
            let id = strv(e["id"])
            guard let sp = C.unb64(strv(e["sign_pub"])), let ap = C.unb64(strv(e["agree_pub"])),
                  id == C.memberId(sp, ap), mem[id] == nil else { continue }
            mem[id] = ["id": id, "sign_pub": strv(e["sign_pub"]), "agree_pub": strv(e["agree_pub"]),
                       "name": strv(e["name"]), "platform": strv(e["platform"]), "added": intv(e["added"])]
            if memberSince[id] == nil { memberSince[id] = nowMs() }
            changed = true
        }
        for (mid, ts) in (msg["removed"] as? [String: Any]) ?? [:] where rem[mid] == nil {
            rem[mid] = intv(ts)
            changed = true
        }
        if changed {
            g["members"] = mem; g["removed"] = rem
            store.set("group", g)
        }
        removedMe = rem[meId] != nil
        for mid in rem.keys { drop += sessions.removeValue(forKey: mid) ?? [] }
        lock.unlock()
        drop.forEach { $0.close() }
        if removedMe {
            leaveGroup()
            ui?.removedFromGroup()
        } else if changed {
            broadcastMembers(skip: from)
            groupDidChange()
        }
    }

    private func broadcastMembers(skip: String? = nil, also: [Session] = []) {
        guard group != nil else { return }
        let msg = bundle()
        lock.lock()
        let targets = also + sessions.filter { $0.key != skip }.compactMap { $0.value.first }
        lock.unlock()
        for s in targets { try? s.sendJSON(msg) }
    }

    private func groupDidChange() {
        transports.forEach { $0.groupChanged() }
        ui?.stateChanged()
    }

    // MARK: pairing
    @discardableResult
    func startInvite() -> String {
        if group == nil { createGroup() }
        let code = C.newCode()
        invite = Invite(code: code, key: C.inviteKey(code), until: now() + Limits.invite)
        inviteDidChange()
        return code
    }

    func cancelInvite() {
        invite = nil
        inviteDidChange()
    }

    func inviteOpen() -> Invite? {
        if let inv = invite, now() > inv.until {
            invite = nil
            inviteDidChange()
        }
        return invite
    }

    private func inviteDidChange() {
        transports.forEach { $0.inviteChanged() }
        ui?.stateChanged()
    }

    // MARK: pairing by holding keys (0.4.21); hold.py is the reference
    /// Shown with the 6-digit number: whose group it will be.
    func holdNote() -> String {
        guard let f = hold?.attempt?.fit else { return "" }
        if f.role == "J" { return f.flag == 1 ? "This machine joins the other one's group." : "" }
        let names = members().map { strv($0["name"]) }.filter { !$0.isEmpty }
        return names.isEmpty ? "" : "It joins your group: " + names.joined(separator: ", ") + "."
    }

    /// The pairing screen has been open with nothing pressed for too long: the shell closes it.
    var holdIdle: Bool { hold.map { !$0.busy && HoldState.clock() - $0.used > Hold.idleSecs } ?? false }

    func openHold() { hold = HoldState(); inviteDidChange() }
    func closeHold() { hold = nil; inviteDidChange() }

    /// 1 when this machine is in a group with other machines (it then brings the other one in).
    func holdFlag() -> UInt8 { members().isEmpty ? 0 : 1 }

    /// A machine whose pairing screen is open: from a network beacon (with its address) or a Bluetooth
    /// advertisement (without). Counted once whichever way it was seen.
    func holdSeen(flag: UInt8, sid: Data, ip: String? = nil, port: UInt16 = 0, rssi: Double? = nil) {
        guard let h = hold, sid != h.sid else { return }
        lock.lock()
        let old = h.peers[sid]
        let new = old == nil || now() - old!.at >= Hold.readySecs
        h.peers[sid] = HoldState.Peer(ip: ip ?? old?.ip, port: ip != nil ? port : (old?.port ?? 0), flag: flag, sid: sid, at: now(),
                                      ble: (old?.ble ?? false) || ip == nil, rssi: rssi ?? old?.rssi)
        lock.unlock()
        if new { ui?.stateChanged() }
    }

    func codeSeen(_ instance: Data) {
        guard let h = hold else { return }
        lock.lock(); h.codes[instance] = now(); lock.unlock()
    }

    /// What the radar shows. The distance comes from the last ping, or for machines not yet paired from the
    /// Bluetooth signal strength; failing both, from how the machine is linked.
    func radar(pairing: Bool) -> [RadarBlip] {
        var out: [RadarBlip] = []
        for m in linkInfo() {
            let ble = m.links.contains { $0.kind == "bluetooth" }, net = m.links.contains { $0.kind == "network" }
            let rtt = m.links.compactMap { $0.rttMs }.min()
            let r = rtt.map { Hold.radius(pingMs: $0) } ?? (ble ? 0.34 : net ? 0.62 : 0.94)
            out.append(RadarBlip(key: m.id, label: m.name, radius: r, kind: "member", link: net ? "network" : ble ? "bluetooth" : nil))
        }
        if pairing, let h = hold {
            for p in holdReady() {
                out.append(RadarBlip(key: C.hex(p.sid), label: "ready to pair", radius: p.rssi.map { Hold.radius(rssi: $0) } ?? 0.5,
                                     kind: "ready", link: p.rssi != nil ? "bluetooth" : "network"))
            }
            lock.lock(); let codes = h.codes; lock.unlock()
            for (k, at) in codes where now() - at < Hold.readySecs {
                out.append(RadarBlip(key: C.hex(k), label: "showing a code", radius: 0.55, kind: "code", link: "network"))
            }
        }
        return out
    }

    /// The Bluetooth service id to advertise while the pairing screen is open.
    func holdBleUUID() -> String? {
        guard let h = hold else { return nil }
        return h.pair ?? Hold.presenceUUID(holdFlag(), h.sid)
    }

    /// The id this machine answers as the inviter while a try runs (so it waits for the joiner to speak).
    func holdInviterUUID() -> String? { hold.flatMap { $0.role == "V" ? $0.pair : nil } }

    /// The other machines on their pairing screen right now that this one could pair with: two machines that are both in
    /// a group with others can't.
    func holdReady() -> [HoldState.Peer] {
        guard let h = hold else { return [] }
        let mine = holdFlag()
        lock.lock(); defer { lock.unlock() }
        return h.peers.values.filter { now() - $0.at < Hold.readySecs && !(mine == 1 && $0.flag == 1) }
    }

    /// V (lets the other one in) or J, towards one other machine; nil when the two can't pair.
    private func holdRole(_ h: HoldState, _ flag: UInt8, _ sid: Data) -> String? {
        let mine = holdFlag()
        if mine == 1 && flag == 1 { return nil }
        return (mine != flag ? mine == 1 : sid.lexicographicallyPrecedes(h.sid)) ? "V" : "J"
    }

    /// Shows a peer's name and the 6-digit number, and answers whether this machine's person says they match.
    typealias AskNumber = (_ peer: [String: Any], _ number: String, _ respond: @escaping (Bool) -> Void) -> Void

    /// The key was just let go. `done(result, note)` is called once, from another thread, with result "paired", "miss" (try
    /// again: note says why), "closed" (the pairing screen is over) or "refused" (nothing tried). A key is easy to guess, so
    /// after a match `ask` is called on BOTH machines, from another thread, and neither pairs before its own person has
    /// said the numbers match.
    func holdRelease(keys keysIn: [Int], ms: Int, ask: AskNumber? = nil, done: @escaping (String, String) -> Void) {
        guard let h = hold else { return done("refused", "The pairing screen is closed.") }
        if h.busy { return }
        h.used = HoldState.clock()
        let keys = Array(Set(keysIn)).sorted()
        if keys.count == 2, Set(keys).isSubset(of: Hold.keys) { return done("refused", "Use one key: the same one on both machines.") }
        guard keys.count == 1, Set(keys).isSubset(of: Hold.keys) else { return done("refused", "Use a number key on the top row.") }
        guard ms >= Hold.minMs else { return done("refused", "Hold the key a little longer, then let go of both together.") }
        let ready = holdReady()
        guard !ready.isEmpty else {
            lock.lock(); let both = h.peers.values.contains { now() - $0.at < Hold.readySecs }; lock.unlock()
            return done("refused", both ? "Both machines are already in a group with other machines." : "No other machine is on its pairing screen.")
        }
        let att = HoldState.Attempt(Hold.candidates(keys, ms), ms: ms, ask: ask)
        // Bluetooth: one pair at a time, the machine heard loudest
        if let p = ready.filter({ $0.ble }).max(by: { ($0.rssi ?? -999) < ($1.rssi ?? -999) }) {
            h.pair = Hold.pairUUID(h.sid, p.sid); h.role = holdRole(h, p.flag, p.sid)
            if p.ip == nil { att.wait = Hold.waitSecs + Hold.bleExtra }
            att.near = p.sid
        }
        h.attempt = att; h.busy = true
        inviteDidChange()                                   // Bluetooth: advertise and scan for the pair's id
        spawn { self.holdRound(h, att, ready, done) }
    }

    /// One press: finds which machine pressed with us, checks the number with the person, and pairs.
    private func holdRound(_ h: HoldState, _ att: HoldState.Attempt, _ ready: [HoldState.Peer], _ done: @escaping (String, String) -> Void) {
        func finish(_ result: String, _ why: String, _ note: String? = nil) {
            h.busy = false; h.attempt = nil
            h.pair = nil; h.role = nil
            h.used = HoldState.clock()
            inviteDidChange()
            if result != "paired" { log(["what": "hold pairing", "note": why]) }
            if (result == "paired" || result == "closed") && hold === h { closeHold() }
            done(result, note ?? why)
        }
        lock.lock(); let calls = ready.filter { h.wrong[$0.sid, default: 0] < Hold.peerTries }; lock.unlock()
        guard !calls.isEmpty else {
            att.cond.lock(); att.open = false; att.cond.unlock()
            return finish("closed", "too many misses", "Didn't pair. Open Pair again on both machines, or use a code.")
        }
        for p in calls.filter({ holdRole(h, $0.flag, $0.sid) == "J" }).prefix(Hold.crowd) {
            spawn { self.holdCall(h, att, p, alone: calls.count == 1) }
        }
        let end = att.up + max(Hold.gatherSecs, att.wait > Hold.laterSecs ? att.wait + 1 : 0)
        att.cond.lock()
        while HoldState.clock() < end && !calls.allSatisfy({ att.out[$0.sid] != nil }) {
            _ = att.cond.wait(until: Date().addingTimeInterval(max(0.01, min(0.25, end - HoldState.clock()))))
        }
        att.open = false
        let fits = att.fits, out = att.out
        att.cond.unlock()
        let only = fits.count == 1
        let agreed = fits.map { holdVerdict($0, only, att.wait) }
        guard only, agreed[0] == true else {
            fits.forEach { $0.pipe.close() }
            if h.tries <= 0 { return finish("closed", "too many wrong attempts", "Too many wrong tries here. Use a code instead.") }
            if fits.count > 1 || (only && agreed[0] == false) {
                return finish("miss", "more than one machine fits", "Someone nearby pressed the same key. Try another number.")
            }
            if only || out.values.contains("miss") {
                return finish("miss", "no match", "Didn't match. Press the same key on both at the same moment, and let go together.")
            }
            return finish("miss", "nobody pressed with us", "The other machine didn't press at the same time. Press both together.")
        }
        let f = fits[0]
        att.fit = f
        do {
            let name = try (f.role == "J" ? holdJoined(f, att) : holdAdmitted(f, att))
            finish("paired", name)
        } catch {
            f.pipe.close()
            finish("closed", "\(error)", "Not paired: the numbers were not confirmed on both machines. Open the pairing screen again to start over.")
        }
    }

    /// Notes how one machine turned out, once for each press. False when it came too late.
    @discardableResult
    private func holdOut(_ h: HoldState, _ att: HoldState.Attempt, _ sid: Data, _ what: String, _ fit: HoldState.Fit? = nil) -> Bool {
        att.cond.lock(); defer { att.cond.unlock() }
        guard att.open, att.out[sid] == nil else { return false }
        att.out[sid] = what
        if let f = fit { att.fits.append(f) }
        if what == "miss" { lock.lock(); h.wrong[sid, default: 0] += 1; h.tries -= 1; lock.unlock() }
        att.cond.broadcast()
        return true
    }

    /// J's side towards one machine: connects over every transport at once and keeps whichever comes first.
    private func holdCall(_ h: HoldState, _ att: HoldState.Attempt, _ peer: HoldState.Peer, alone: Bool) {
        let end = att.up + att.wait
        func connect() -> Pipe? {
            let sem = DispatchSemaphore(value: 0), l = NSLock()
            var got: Pipe?, over = false
            let take: (Pipe) -> Void = { p in
                l.lock(); let first = got == nil && !over; if first { got = p }; l.unlock()
                if first { sem.signal() } else { p.close() }
            }
            for t in transports {
                if let ip = peer.ip, t is Lan {
                    spawn {
                        while HoldState.clock() < end && att.isOpen {
                            l.lock(); let stop = got != nil || over; l.unlock()
                            if stop { return }
                            if let p = t.dial(ip, peer.port) { return take(p) }
                            Thread.sleep(forTimeInterval: 0.3)
                        }
                    }
                }
                if let b = t as? Ble, att.near == peer.sid {
                    let id = Hold.pairUUID(h.sid, peer.sid)
                    spawn { if let p = b.findHold(id, timeout: max(0.5, end - HoldState.clock())) { take(p) } }
                }
            }
            _ = sem.wait(timeout: .now() + max(0.5, end - HoldState.clock() + 0.5))
            l.lock(); defer { l.unlock() }
            over = true
            return got
        }
        guard var pipe = connect() else { return }
        var what = "gone", fit: HoldState.Fit?
        do { (what, fit) = try holdAsk(att, h, pipe, peer) } catch is OldHold {
            // up to 0.5.2: it knows only the older exchange, and only with one machine about
            pipe.close()
            guard alone, let again = connect() else { return }
            pipe = again
            do {
                fit = HoldState.Fit(pipe: pipe, ikey: try holdJoin(pipe, att.cands), role: "J", flag: peer.flag, send: Data(), recv: Data(), old: true)
                what = "fit"
            } catch { what = "miss" }
        } catch {}
        if !holdOut(h, att, peer.sid, what, fit) || fit == nil { pipe.close() }
    }

    /// The machine called while pairing closed the connection without a word: a version up to 0.5.2.
    private struct OldHold: Error {}

    private static func holdAge(_ att: HoldState.Attempt) -> Data {
        let ms = UInt32(max(0, min(4e9, (HoldState.clock() - att.down) * 1000)))
        return Data([UInt8(ms >> 24), UInt8(ms >> 16 & 255), UInt8(ms >> 8 & 255), UInt8(ms & 255)])
    }

    /// Whether the other key went down at about the same moment as ours: it says how long ago it was.
    private static func holdTogether(_ att: HoldState.Attempt, _ age: Data) -> Bool {
        guard age.count == 4 else { return false }
        let ms = age.reduce(0.0) { $0 * 256 + Double($1) }
        return abs(HoldState.clock() - ms / 1000 - att.down) * 1000 <= Hold.togetherMs
    }

    private func holdAsk(_ att: HoldState.Attempt, _ h: HoldState, _ pipe: Pipe, _ peer: HoldState.Peer) throws -> (String, HoldState.Fit?) {
        let mine = att.cands.map { Hold.Speke($0) }
        let body = Data([holdFlag()]) + h.sid + peer.sid + mine[0].pub + mine[1].pub
        try pipe.send(Data([0x45]) + body)
        guard let a = try? pipe.recv(att.wait + 3) else { throw OldHold() }
        let r = Data(a)
        if r == Data([0x44]) { return ("gone", nil) }
        guard r.count == 1 + 2 * Hold.size + 64, r[0] == 0x46 else { throw ProtoError("unexpected answer") }
        let their = [r.subdata(in: 1..<1 + Hold.size), r.subdata(in: 1 + Hold.size..<1 + 2 * Hold.size)]
        let tr = body + their[0] + their[1]
        for i in 0..<2 {
            for j in 0..<2 {
                let k = Hold.key(tr, i, j, try mine[i].shared(their[j]))
                let at = 1 + 2 * Hold.size + (2 * i + j) * 16
                guard Hold.tag(k, "V") == r.subdata(in: at..<at + 16) else { continue }
                let ks = Hold.togetherKeys(k)
                try pipe.send(Data([0x47, UInt8(i), UInt8(j)]) + Hold.tag(k, "J") + C.seal(ks.j, 0, Self.holdAge(att)))
                let b = Data(try pipe.recv(5))
                guard b.first == 0x48, Self.holdTogether(att, try C.open(ks.v, 0, Data(b.dropFirst()))) else {
                    try? pipe.send(Data([0x44]))
                    return ("miss", nil)
                }
                return ("fit", HoldState.Fit(pipe: pipe, ikey: Hold.inviteKey(k), role: "J", flag: peer.flag, send: ks.j, recv: ks.v, old: false))
            }
        }
        try? pipe.send(Data([0x44]))
        return ("miss", nil)
    }

    /// V's side: a pipe whose first frame is 0x45, from a machine that let go of its key just now.
    func handleHoldCall(_ pipe: Pipe, _ firstIn: Data) {
        let first = Data(firstIn), end = HoldState.clock() + Hold.laterSecs
        func no() { try? pipe.send(Data([0x44])); pipe.close() }
        guard first.count == 16 + 2 * Hold.size, let h = hold else { return no() }
        let flag = first[1], sid = first.subdata(in: 2..<9)
        lock.lock(); let ignored = h.wrong[sid, default: 0] >= Hold.peerTries; lock.unlock()
        guard first.subdata(in: 9..<16) == h.sid, holdRole(h, flag, sid) == "V", !ignored else { return no() }
        while h.attempt == nil && HoldState.clock() < end && hold === h { Thread.sleep(forTimeInterval: 0.02) }  // our own key may come up a moment after theirs
        guard let att = h.attempt, att.isOpen else { return no() }
        var what = "gone", fit: HoldState.Fit?
        do {
            let their = [first.subdata(in: 16..<16 + Hold.size), first.subdata(in: 16 + Hold.size..<16 + 2 * Hold.size)]
            let mine = att.cands.map { Hold.Speke($0) }
            let tr = Data(first.dropFirst()) + mine[0].pub + mine[1].pub
            var ks: [[Data]] = [[], []]
            var tags = Data()
            for i in 0..<2 { for j in 0..<2 { let k = Hold.key(tr, i, j, try mine[j].shared(their[i])); ks[i].append(k); tags += Hold.tag(k, "V") } }
            try pipe.send(Data([0x46]) + mine[0].pub + mine[1].pub + tags)
            let r = Data(try pipe.recv(5))
            what = "miss"
            if r.count == 39, r[0] == 0x47, r[1] < 2, r[2] < 2 {
                let k = ks[Int(r[1])][Int(r[2])], two = Hold.togetherKeys(k)
                if r.subdata(in: 3..<19) == Hold.tag(k, "J") {
                    if Self.holdTogether(att, try C.open(two.j, 0, r.subdata(in: 19..<39))) {
                        try pipe.send(Data([0x48]) + C.seal(two.v, 0, Self.holdAge(att)))
                        fit = HoldState.Fit(pipe: pipe, ikey: Hold.inviteKey(k), role: "V", flag: flag, send: two.v, recv: two.j, old: false)
                        what = "fit"
                    } else { try pipe.send(Data([0x44])) }
                }
            }
        } catch {}
        if !holdOut(h, att, sid, what, fit) || fit == nil { pipe.close() }
    }

    /// Tells the other side whether it is the only one that fits here, and hears the same. True when both say so, false when
    /// either has more than one, nil when it is gone (or found the moment didn't match).
    private func holdVerdict(_ f: HoldState.Fit, _ only: Bool, _ wait: TimeInterval) -> Bool? {
        if f.old { return only ? true : nil }
        guard let box = try? C.seal(f.send, 1, Data([only ? 1 : 2])), (try? f.pipe.send(Data([0x49]) + box)) != nil,
              let a = try? f.pipe.recv(wait + Hold.gatherSecs + 2) else { return nil }
        let r = Data(a)
        guard r.first == 0x49, let said = try? C.open(f.recv, 1, Data(r.dropFirst())) else { return nil }
        return only && said == Data([1])
    }

    private func holdJoined(_ f: HoldState.Fit, _ att: HoldState.Attempt) throws -> String {
        guard joinWithPipe(f.pipe, ikey: f.ikey, onSas: { _, _ in }, confirm: { sas, who in self.askNumber(att.ask, who, sas) }, one: f.one) else {
            throw ProtoError("joining failed")
        }
        let names = members().map { strv($0["name"]) }.filter { !$0.isEmpty }
        return names.isEmpty ? "the other machine" : names.joined(separator: ", ")
    }

    private func holdAdmitted(_ f: HoldState.Fit, _ att: HoldState.Attempt) throws -> String {
        if group == nil { createGroup() }
        let hs: PairingInviter
        if let one = f.one {                    // December 2026 (section 6b)
            hs = OneInviter(f.pipe, sidJ: one.0, sidV: one.1, me, store.sign)
        } else {
            hs = PairingInviter(f.pipe, f.ikey, me, store.sign)
        }
        _ = try hs.start()
        guard askNumber(att.ask, hs.peer, hs.sas) else {
            hs.decline()
            throw ProtoError("the numbers were not confirmed here")
        }
        guard admit(hs, f.pipe, timeout: Hold.confirmSecs + 10) else {      // the joiner answers once its person confirms
            removeMember(strv(hs.peer["id"]))
            throw ProtoError("the numbers were not confirmed on the other machine")
        }
        f.pipe.close()
        let name = strv(hs.peer["name"])
        return name.isEmpty ? "the other machine" : name
    }

    // MARK: December 2026 (section 6b): only one machine is ready: Pair, then the number
    // With exactly one other machine on its pairing screen, and that on both screens, the person presses Pair on
    // either one. Both show the 6-digit number at once and both people must say it matches; the key press, which
    // only ever served to pick the right machine out of several, is skipped. Over the network only: a machine seen
    // by Bluetooth alone keeps the keys.

    /// The pairing screen says how it shows a number when the OTHER machine's person presses Pair: `ask` and `done` as
    /// for holdRelease. Without this, Pair from the other machine is refused and its page shows the keys.
    func holdListen(ask: @escaping AskNumber, done: @escaping (String, String) -> Void) {
        hold?.listen = (done: done, ask: ask)
    }

    /// The one machine Pair would pair with, or nil: exactly one other machine is ready, it was seen on the network,
    /// and nothing is being tried.
    func holdOne() -> HoldState.Peer? {
        guard let h = hold, !h.busy else { return nil }
        let ready = holdReady()
        guard ready.count == 1, ready[0].ip != nil else { return nil }
        // (off as well for a machine Pair failed with before a number was shown: the keys only)
        lock.lock(); let ignored = h.wrong[ready[0].sid, default: 0] >= Hold.peerTries || h.oneOff.contains(ready[0].sid); lock.unlock()
        return ignored ? nil : ready[0]
    }

    private func oneFinish(_ h: HoldState, _ done: ((String, String) -> Void)?, _ result: String, _ why: String, _ note: String? = nil) {
        h.busy = false; h.attempt = nil
        h.pair = nil; h.role = nil
        h.used = HoldState.clock()
        inviteDidChange()
        if result != "paired" { log(["what": "hold pairing", "note": why]) }
        if (result == "paired" || result == "closed") && hold === h { closeHold() }
        done?(result, note ?? why)
    }

    /// A second machine became ready while Pair was under way.
    private struct Crowd: Error {}

    /// Both sides, once Pair was asked and answered: the number, both people, and the group.
    private func onePair(_ h: HoldState, _ att: HoldState.Attempt, _ pipe: Pipe, _ peer: HoldState.Peer, _ done: ((String, String) -> Void)?) {
        let role = holdRole(h, peer.flag, peer.sid)
        let sids = role == "J" ? (h.sid, peer.sid) : (peer.sid, h.sid)
        let f = HoldState.Fit(pipe: pipe, ikey: Data(), role: role ?? "", flag: peer.flag, send: Data(), recv: Data(), old: false, one: sids)
        att.fit = f
        final class Shown { let l = NSLock(); var number = false, crowd = false }     // what this machine's person was shown
        let shown = Shown()
        if let ask = att.ask {
            att.ask = { [weak self] p, sas, respond in
                // a second machine may have become ready while the exchange ran: then no number is shown
                guard let self, self.holdReady().count == 1 else {
                    shown.l.lock(); shown.crowd = true; shown.l.unlock()
                    return respond(false)
                }
                shown.l.lock(); shown.number = true; shown.l.unlock()
                ask(p, sas, respond)
            }
        }
        do {
            guard role != nil, holdReady().count == 1 else { throw Crowd() }
            let name = try (role == "J" ? holdJoined(f, att) : holdAdmitted(f, att))
            oneFinish(h, done, "paired", name)
        } catch {
            pipe.close()
            let keys = " Press the same number key on both instead."
            shown.l.lock(); let number = shown.number, crowd = shown.crowd; shown.l.unlock()
            if error is Crowd || (crowd && !number) {
                return oneFinish(h, done, "miss", "a second machine became ready", "Another machine is ready too." + keys)
            }
            lock.lock()
            h.wrong[peer.sid, default: 0] += 1; h.tries -= 1
            h.oneOff.insert(peer.sid)
            let spent = h.tries <= 0
            lock.unlock()
            if !number && !spent {
                // nothing was shown here, so nothing was refused by a person: the screen stays open (anyone on the
                // network can make a call fail), and Pair is off for that machine
                return oneFinish(h, done, "miss", "Pair failed before a number: \(error)", "Pair didn't work." + keys)
            }
            oneFinish(h, done, "closed", "\(error)", "Not paired: the numbers were not confirmed on both machines. Open the pairing screen again to start over.")
        }
    }

    /// Pair was pressed here. `done(result, note)` and `ask` as for holdRelease.
    func holdPairOne(ask: @escaping AskNumber, done: @escaping (String, String) -> Void) {
        guard let h = hold else { return done("refused", "The pairing screen is closed.") }
        lock.lock()                                         // one try at a time: checked and taken together
        if h.busy { lock.unlock(); return }
        guard let peer = holdOne() else {
            lock.unlock()
            return done("refused", "Press the same number key on both machines instead.")
        }
        let att = HoldState.Attempt(one: peer.sid, calling: true, ask: ask, done: done)
        h.attempt = att; h.busy = true
        h.used = HoldState.clock()
        lock.unlock()
        inviteDidChange()
        spawn { self.oneCall(h, att, peer, done) }
    }

    private func oneCall(_ h: HoldState, _ att: HoldState.Attempt, _ peer: HoldState.Peer, _ done: @escaping (String, String) -> Void) {
        let keys = "The other machine didn't answer Pair. Press the same number key on both instead."
        var found: Pipe?
        var end = HoldState.clock() + Hold.waitSecs
        while found == nil && HoldState.clock() < end && !att.taken {
            if let ip = peer.ip {
                for t in transports {
                    if let p = t.dial(ip, peer.port) { found = p; break }
                }
            }
            if found == nil { Thread.sleep(forTimeInterval: 0.3) }
        }
        if att.taken {                                      // the other person pressed Pair too, and theirs goes ahead
            found?.close()
            return
        }
        guard let pipe = found else { return oneFinish(h, done, "miss", "could not connect for Pair", keys) }
        var r = Data()                                      // stays empty when closed without a word: a version that doesn't know Pair
        if (try? pipe.send(Data([0x4a, holdFlag()]) + h.sid + peer.sid)) != nil, let a = try? pipe.recv(5) { r = Data(a) }
        if r != Data([0x4b]) {
            pipe.close()
            // Pair may have been pressed on both at the same moment: then the larger screen id's call goes ahead, and
            // it reaches this machine within a moment of refusing ours
            end = HoldState.clock() + 2.0
            while h.sid.lexicographicallyPrecedes(peer.sid) && !att.taken && HoldState.clock() < end {
                Thread.sleep(forTimeInterval: 0.02)
            }
            att.calling = false
            if att.taken { return }
            return oneFinish(h, done, "miss", "Pair was not answered", keys)
        }
        att.calling = false
        if att.taken {                                      // (their call was taken while ours was being answered)
            pipe.close()
            return
        }
        onePair(h, att, pipe, peer, done)
    }

    /// A pipe whose first frame is 0x4a: the other machine's person pressed Pair, and says this is the only machine it
    /// sees. Answered only when this one sees only that machine too.
    func handleOneCall(_ pipe: Pipe, _ firstIn: Data) {
        let first = Data(firstIn)
        func no() { try? pipe.send(Data([0x44])); pipe.close() }
        guard first.count == 16, pipe.kind == "network", let h = hold else { return no() }     // 16 bytes, and over the network only
        let flag = first[1], sid = first.subdata(in: 2..<9)
        lock.lock(); let ignored = h.wrong[sid, default: 0] >= Hold.peerTries || h.oneOff.contains(sid); lock.unlock()
        guard first.subdata(in: 9..<16) == h.sid, holdRole(h, flag, sid) != nil, !ignored else { return no() }
        let ready = holdReady()
        // the only machine seen here, and in a group or not as its beacon says
        guard ready.count == 1, ready[0].sid == sid, ready[0].flag == flag else { return no() }
        let peer = ready[0]
        let done: ((String, String) -> Void)?, ask: AskNumber?
        lock.lock()                                         // one try at a time: checked and taken together
        if h.busy {
            // Pair was pressed on both at the same moment: the larger screen id's call goes ahead
            guard let mine = h.attempt, mine.one == sid, mine.calling, !mine.taken, h.sid.lexicographicallyPrecedes(sid) else {
                lock.unlock()
                return no()
            }
            mine.taken = true
            done = mine.done; ask = mine.ask
        } else {
            guard let l = h.listen else {                   // this screen can't show a number unasked
                lock.unlock()
                return no()
            }
            done = l.done; ask = l.ask
        }
        let att = HoldState.Attempt(one: sid, calling: false, ask: ask, done: nil)
        h.attempt = att; h.busy = true
        h.used = HoldState.clock()
        lock.unlock()
        inviteDidChange()
        guard (try? pipe.send(Data([0x4b]))) != nil else {
            pipe.close()
            return oneFinish(h, done, "miss", "the caller went away")
        }
        onePair(h, att, pipe, peer, done)
    }

    /// One-key pairing: whether this machine's person says the other machine shows the same number.
    private func askNumber(_ ask: AskNumber?, _ peer: [String: Any], _ sas: String) -> Bool {
        guard let ask else { return false }
        let done = DispatchSemaphore(value: 0), l = NSLock()
        var answer: Bool?
        ask(peer, sas) { yes in
            l.lock(); if answer == nil { answer = yes }; l.unlock()
            done.signal()
        }
        _ = done.wait(timeout: .now() + Hold.confirmSecs)
        l.lock(); defer { l.unlock() }
        return answer ?? false
    }

    /// The exchange of 0.4.23 to 0.5.2, with one machine about: no check of when the key went down.
    private func holdJoin(_ pipe: Pipe, _ cands: [Data]) throws -> Data {
        let mine = cands.map { Hold.Speke($0) }
        try pipe.send(Data([0x41]) + mine[0].pub + mine[1].pub)
        let r = try expect(pipe, 0x42, 2 * Hold.size + 64)
        let their = [r.subdata(in: r.startIndex..<r.startIndex + Hold.size),
                     r.subdata(in: r.startIndex + Hold.size..<r.startIndex + 2 * Hold.size)]
        let tags = r.subdata(in: r.startIndex + 2 * Hold.size..<r.endIndex)
        let tr = mine[0].pub + mine[1].pub + their[0] + their[1]
        for i in 0..<2 {
            for j in 0..<2 {
                let k = Hold.key(tr, i, j, try mine[i].shared(their[j]))
                let at = tags.startIndex + (2 * i + j) * 16
                if Hold.tag(k, "V") == tags.subdata(in: at..<at + 16) {
                    try pipe.send(Data([0x43, UInt8(i), UInt8(j)]) + Hold.tag(k, "J"))
                    return Hold.inviteKey(k)
                }
            }
        }
        try? pipe.send(Data([0x44]))
        throw ProtoError("the keys or the timing didn't match")
    }

    /// The same older exchange, called by a machine up to 0.5.2: a pipe whose first frame is 0x41. It doesn't say who it is,
    /// so it is answered only while one other machine is about.
    func handleHoldPipe(_ pipe: Pipe) {
        let end = HoldState.clock() + Hold.waitSecs + Hold.bleExtra
        guard let h = hold else { pipe.close(); return }
        while h.attempt == nil && HoldState.clock() < end && hold === h { Thread.sleep(forTimeInterval: 0.05) }     // our own key may come up a moment after theirs
        let ready = holdReady()
        guard let att = h.attempt, att.isOpen, ready.count == 1, holdRole(h, ready[0].flag, ready[0].sid) == "V" else { pipe.close(); return }
        var fit: HoldState.Fit?
        do {
            let r = try expect(pipe, 0x41, 2 * Hold.size)
            let their = [r.subdata(in: r.startIndex..<r.startIndex + Hold.size), r.subdata(in: r.startIndex + Hold.size..<r.endIndex)]
            let mine = att.cands.map { Hold.Speke($0) }
            let tr = their[0] + their[1] + mine[0].pub + mine[1].pub
            var ks: [[Data]] = [[], []]
            var tags = Data()
            for i in 0..<2 { for j in 0..<2 { let k = Hold.key(tr, i, j, try mine[j].shared(their[i])); ks[i].append(k); tags += Hold.tag(k, "V") } }
            try pipe.send(Data([0x42]) + mine[0].pub + mine[1].pub + tags)
            let c = [UInt8](try pipe.recv(hsTimeout))
            if c.count == 19, c[0] == 0x43, c[1] < 2, c[2] < 2, Data(c[3...]) == Hold.tag(ks[Int(c[1])][Int(c[2])], "J") {
                fit = HoldState.Fit(pipe: pipe, ikey: Hold.inviteKey(ks[Int(c[1])][Int(c[2])]), role: "V", flag: ready[0].flag, send: Data(), recv: Data(), old: true)
            }
        } catch {}
        if !holdOut(h, att, ready[0].sid, fit == nil ? "miss" : "fit", fit) || fit == nil { pipe.close() }
    }

    @discardableResult
    private func admit(_ hs: PairingInviter, _ pipe: Pipe, timeout: TimeInterval = 10) -> Bool {
        lock.lock()
        var g = group ?? [:]
        var mem = gMembers(g), rem = gRemoved(g)
        let pid = strv(hs.peer["id"])
        mem[pid] = hs.peer
        rem.removeValue(forKey: pid)
        g["members"] = mem; g["removed"] = rem
        store.set("group", g)
        lock.unlock()
        var b = bundle()
        b["secret"] = strv(g["secret"])
        let got = hs.approve(b, timeout: timeout)
        if timeout > 10 && !got { return false }
        lock.lock(); if memberSince[strv(hs.peer["id"])] == nil { memberSince[strv(hs.peer["id"])] = nowMs() }; lock.unlock()
        log(["what": "member added", "src": pipe.kind, "note": strv(hs.peer["name"])])
        #if os(iOS)
        remember(pid, pipe)         // a phone that let a computer in calls it: the computer may never hear the phone's beacon
        #endif
        broadcastMembers()
        groupDidChange()
        return true
    }

    /// Inviter side: a pipe whose first frame is 0x21. Blocks until done.
    func handlePairingPipe(_ pipe: Pipe) {
        guard let inv = inviteOpen() else { pipe.close(); return }
        let hs = PairingInviter(pipe, inv.key, me, store.sign)
        do {
            _ = try hs.start()
        } catch {
            if "\(error)".contains("wrong code"), invite != nil {
                invite!.tries += 1
                if invite!.tries >= Limits.inviteTries { cancelInvite() }
            }
            log(["what": "refused", "src": pipe.kind, "note": "pairing: \(error)"])
            pipe.close()
            return
        }
        let done = DispatchSemaphore(value: 0)
        var ok = false
        if let ui = ui {
            ui.joinRequest(peer: hs.peer, sas: hs.sas) { answer in ok = answer; done.signal() }
            _ = done.wait(timeout: .now() + Limits.invite + 60)
        }
        if ok {
            admit(hs, pipe)
            cancelInvite()
        } else {
            hs.decline()
        }
        pipe.close()
    }

    /// Joiner side. `onSas` lets the shell show the number. Blocks until decided. With `confirm` (one-key pairing)
    /// nothing is joined unless it returns true. `one`: the two screen ids (joiner's, inviter's) for section 6b,
    /// where there is no invite key.
    func joinWithPipe(_ pipe: Pipe, ikey: Data, onSas: (String, [String: Any]) -> Void,
                      confirm: ((String, [String: Any]) -> Bool)? = nil, one: (Data, Data)? = nil) -> Bool {
        let hs: PairingJoiner
        if let one {
            hs = OneJoiner(pipe, sidJ: one.0, sidV: one.1, me, store.sign)
        } else {
            hs = PairingJoiner(pipe, ikey, me, store.sign)
        }
        defer { pipe.close() }
        do {
            let sas = try hs.start()
            onSas(sas, hs.peer)
            if let confirm, !confirm(sas, hs.peer) { throw ProtoError("the numbers were not confirmed here") }
            let b = try hs.finish()
            var mem: [String: [String: Any]] = [:]
            for e in (b["members"] as? [[String: Any]]) ?? [] { mem[strv(e["id"])] = e }
            mem[meId] = me
            store.set("group", ["id": strv(b["group_id"]), "secret": strv(b["secret"]), "members": mem,
                                "removed": (b["removed"] as? [String: Any]) ?? [:], "ctr": 0] as [String: Any])
            log(["what": "joined group", "src": pipe.kind, "note": strv(hs.peer["name"])])
            remember(strv(hs.peer["id"]), pipe)
            groupDidChange()
            return true
        } catch {
            log(["what": "join failed", "src": pipe.kind, "note": "\(error)"])
            return false
        }
    }

    /// Finds the inviting machine on every transport and joins. Returns "ok", "not found" or "failed".
    /// `confirm` as in joinWithPipe.
    func join(code: String, timeout: TimeInterval = 10, onSas: (String, [String: Any]) -> Void,
              confirm: ((String, [String: Any]) -> Bool)? = nil) -> String {
        let ikey = C.inviteKey(code)
        let found = DispatchSemaphore(value: 0)
        let l = NSLock()
        var winner: Pipe?
        for t in transports {
            spawn {
                guard let p = t.findInvite(ikey, timeout: timeout) else { return }
                l.lock()
                let first = winner == nil
                if first { winner = p }
                l.unlock()
                if first { found.signal() } else { p.close() }
            }
        }
        _ = found.wait(timeout: .now() + timeout + 1)
        l.lock(); let pipe = winner; l.unlock()
        guard let p = pipe else { return "not found" }
        return joinWithPipe(p, ikey: ikey, onSas: onSas, confirm: confirm) ? "ok" : "failed"
    }

    // MARK: sessions
    /// Run by a transport for every new connection. Blocks for the life of the connection.
    /// Returns whether the connection became a member session or a pairing attempt (the network transport counts
    /// the others against the address, since the port may be forwarded from the internet).
    @discardableResult
    func handlePipe(_ pipeIn: Pipe, initiator: Bool) -> Bool {
        var pipe = pipeIn
        if !initiator {
            guard let first = try? pipe.recv(hsTimeout) else {
                if pipe.kind == "bluetooth" {       // 0.4.13: say so, so a stalled connection shows in the log
                    log(["what": "refused", "src": pipe.kind, "note": String(format: "nothing received within %.0f s of the connection", hsTimeout)])
                }
                pipe.close(); return false
            }
            let replay = ReplayPipe(pipe, first: first)
            if first.first == 0x21 { handlePairingPipe(replay); return true }
            if first.first == 0x41 { handleHoldPipe(replay); return true }      // pairing by holding a key, up to 0.5.2
            if first.first == 0x4a { handleOneCall(pipe, first); return true }  // December 2026: Pair with one machine ready (section 6b)
            if first.first == 0x45 { handleHoldCall(pipe, first); return true } // and since
            pipe = replay
        }
        guard let secret = groupSecret() else { pipe.close(); return false }
        do {
            let s = try sessionHandshake(pipe, initiator: initiator, meId: meId, sign: store.sign, groupSecret: secret,
                                         lookup: lookupSignPub)
            (pipeIn as? QueuePipe)?.peerId = s.peerId      // tells the transport which member was at the other end
            runSession(s)
            return true
        } catch {
            log(["what": "refused", "src": pipe.kind, "note": "\(error)"])
            pipe.close()
            return false
        }
    }

    private func initiatorId(_ s: Session) -> String { s.initiator ? meId : s.peerId }

    private func runSession(_ s: Session) {
        lock.lock()
        if asleep && s.kind == "network" { lock.unlock(); s.close(); return }    // it was being made as the app went to sleep
        var lst = sessions[s.peerId] ?? []
        var loser: Session?
        if let twin = lst.first(where: { $0.kind == s.kind }) {
            if s.kind == "bluetooth" {
                // A link not heard from for 10 s is replaced; otherwise the link whose connecting side is the
                // preferred one stays (see prefersMeCentral), and between equals the older one.
                let me = prefersMeCentral(s.peerId)
                let pref = { (x: Session) in x.initiator == me }
                loser = Date().timeIntervalSince(twin.lastRecv) > 10 || (pref(s) && !pref(twin)) ? twin : s
            } else if twin.initiator && s.initiator {
                // Both are ours: we reached it at two of its addresses. It decides (it closes the one it got second). If
                // both sides chose, each could close a different one, and then neither link was left.
            } else {
                loser = initiatorId(twin) <= initiatorId(s) ? s : twin
            }
        }
        if loser !== s && s.kind == "bluetooth" {
            bleLinks[s.peerId] = (bleLinks[s.peerId] ?? []).filter { Date().timeIntervalSince($0) < 300 } + [Date()]
        }
        if loser !== s {
            lst.append(s)
            lst.sort { (Limits.order($0.kind), initiatorId($0)) < (Limits.order($1.kind), initiatorId($1)) }
            sessions[s.peerId] = lst
        }
        lock.unlock()
        if loser === s { s.close(); return }
        loser?.close()
        var cl: [String: Any] = ["what": "connected", "src": s.kind, "peer": s.peerId]
        if s.kind == "bluetooth" { cl["note"] = s.initiator ? "we connected to it" : "it connected to us" }
        log(cl)
        if s.kind == "network" && bleRoleSetting != "auto" {      // a fixed testing role survives restarts
            let v = bleRoleSetting, pid = s.peerId
            spawn { self.setBleRole(pid, central: v == "me" ? self.meId : pid) }
        }
        ui?.stateChanged()
        var reason = ""
        do {
            try s.sendJSON(bundle())
            var hello: [String: Any] = ["t": "hello", "ctr": applied.0, "origin": applied.1, "os": Engine.myOS]
            if let p = listenPort { hello["port"] = p }
            try s.sendJSON(hello)
            try s.sendJSON(myWhere())
            sendSeen(s)
            lock.lock(); let pairs = pairsJSON(); lock.unlock()
            if !pairs.isEmpty { try s.sendJSON(["t": "apple_pairs", "pairs": pairs]) }
            if s.kind == "bluetooth" {
                if tracing { s.tracer = { [weak self] w, d in self?.trace(w, d) } }
                if s.initiator { probe(s) }
            }
            while true {
                switch try s.recv(nil) {
                case .json(let m): onJSON(s, m)
                case .chunk(let tid, let data): onChunk(s, tid, data)
                }
            }
        } catch {
            reason = "\(error)"
        }
        lock.lock()
        let listed = (sessions[s.peerId] ?? []).contains { $0 === s }      // not after forget(), which has said so already
        if var l = sessions[s.peerId] {
            l.removeAll { $0 === s }
            sessions[s.peerId] = l.isEmpty ? nil : l
        }
        let down = listed && sessions[s.peerId] == nil
        if down {
            unlinked[s.peerId] = now()
            olderHeld[s.peerId] = nil       // it is told again when it links, if the copy is still there
        }
        if s.kind == "bluetooth" { bleMemberDrop = Date() }
        let dead = recvs.filter { $0.value.session === s }.map { $0.key }
        lock.unlock()
        dead.forEach { failRecv($0, note: "connection lost") }
        s.close()
        log(["what": "disconnected", "src": s.kind, "peer": s.peerId, "note": reason + (s.kind == "bluetooth" ? " (\(s.counters()))" : "")])
        ui?.stateChanged()
        if down { onPeerDown?(s.peerId) }
    }

    /// Whether a live network connection already goes to the member listening at this "ip:port".
    func networkLink(to key: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return sessions.values.contains { $0.contains { $0.kind == "network" && ($0.remoteListen == key || ($0.pipe as? TcpPipe)?.remoteListen == key) } }
    }

    func isLive(_ s: Session) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return (sessions[s.peerId] ?? []).contains { $0 === s }
    }

    func hasSession(_ mid: String, kind: String? = nil) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return (sessions[mid] ?? []).contains { kind == nil || $0.kind == kind }
    }

    var routeMode: String {
        let m = strv(store.get("route_mode"))
        return Limits.routeModes.contains(m) ? m : "auto"
    }

    /// The largest copy sent on the network at once. December 2026: fixed at 128 MB (it was a setting).
    var networkLimit: Int { Limits.network }

    /// The path a copy to this member takes: the fastest one connected, or only the one the user chose.
    func route(_ mid: String) -> String? {
        lock.lock(); let ss = sessions[mid] ?? []; lock.unlock()
        let mode = routeMode
        if mode == "network" || mode == "bluetooth" { return ss.contains { $0.kind == mode } ? mode : nil }
        if mode == "auto", let s = ss.first { return s.kind }
        return nil
    }

    func sessionFor(_ mid: String, _ kind: String) -> Session? {
        lock.lock(); defer { lock.unlock() }
        return sessions[mid]?.first { $0.kind == kind }
    }

    /// Round trip of one small message, in milliseconds, or nil.
    func ping(_ s: Session, timeout: TimeInterval = 10) -> Double? {
        let n = C.hex(C.random(4))
        let sem = DispatchSemaphore(value: 0)
        lock.lock(); probes[n] = sem; lock.unlock()
        let t0 = Date()
        var ok = false
        if (try? s.sendJSON(["t": "probe", "n": n, "want": 0])) != nil { ok = sem.wait(timeout: .now() + timeout) == .success }
        lock.lock(); probes.removeValue(forKey: n); lock.unlock()
        return ok ? Date().timeIntervalSince(t0) * 1000 : nil
    }

    /// Tests this member's connection of the given kind: ping, then sending, then receiving. Blocks.
    /// `progress(phase, done, total, rate, elapsed, note)` is called about five times a second; phase is
    /// "ping", "up" or "down" and rate is bytes per second over the last second. Nil with no such connection.
    func speedTest(_ mid: String, kind: String,
                   progress: @escaping (String, Int, Int, Double, Double, String) -> Void = { _, _, _, _, _, _ in },
                   cancelled: @escaping () -> Bool = { false }, checkStable: Bool = true) -> SpeedResult? {
        lastSpeedNote = nil
        guard let s = sessionFor(mid, kind), Limits.speedPlans[kind] != nil else { return nil }
        if kind == "bluetooth" && checkStable {
            lock.lock(); let n = (bleLinks[mid] ?? []).filter { Date().timeIntervalSince($0) < 60 }.count; lock.unlock()
            if n >= 3 {
                let note = "not tested: the Bluetooth link to \(nameOf(mid)) reconnected \(n) times in the last minute. Try again when it has settled."
                lastSpeedNote = note
                log(["what": "speed test", "src": kind, "peer": mid, "note": note])
                return nil
            }
        }
        if kind == "bluetooth" {                    // trace this machine and the other one while the test runs
            setTrace(300, "Bluetooth speed test with \(nameOf(mid))")
            try? s.sendJSON(["t": "trace", "secs": 300])
            lock.lock(); bleTesting += 1; lock.unlock()
            defer {
                lock.lock(); bleTesting -= 1; lock.unlock()
                try? s.sendJSON(["t": "trace", "secs": 0])
                setTrace(0, "speed test finished")
            }
            return runSpeedTest(s, mid, kind, progress, cancelled)
        }
        return runSpeedTest(s, mid, kind, progress, cancelled)
    }

    private func runSpeedTest(_ s: Session, _ mid: String, _ kind: String,
                              _ progress: @escaping (String, Int, Int, Double, Double, String) -> Void,
                              _ cancelled: @escaping () -> Bool) -> SpeedResult {
        let plan = Limits.speedPlans[kind]!
        var res = SpeedResult()
        progress("ping", 0, 0, 0, 0, "measuring the round trip")
        res.pingMs = ping(s)
        progress("ping", 0, 0, 0, 0, res.pingMs.map { String(format: "round trip %.0f ms", $0) } ?? "no answer")
        for d in ["up", "down"] {
            if cancelled() || !isLive(s) { continue }
            var size = plan.big
            var r = speedRun(s, d, size, plan.piece, plan.limit, true, progress, cancelled)
            if r == -1 {
                res.fallback = true
                size = plan.small
                r = speedRun(s, d, size, plan.piece, plan.limit * 3, false, progress, cancelled)
            }
            let v: Double? = r > 0 ? r : nil
            if d == "up" { res.up = v; res.upSize = size } else { res.down = v; res.downSize = size }
        }
        if kind == "bluetooth", let up = res.up { bleRate[mid] = up }
        let fmt = { (v: Double?) -> String in
            guard let v = v else { return "failed" }
            return v >= 1_048_576 ? String(format: "%.2f MB/s", v / 1_048_576) : String(format: "%.1f KB/s", v / 1024)
        }
        var ping = res.pingMs.map { String(format: "ping %.0f ms", $0) } ?? "ping failed"
        if kind == "bluetooth", let p = res.pingMs { ping += " (\(bleGrade(p)) link)" }
        log(["what": "speed test", "src": kind, "peer": mid,
             "note": "\(ping), sending \(fmt(res.up)), receiving \(fmt(res.down))" + (res.fallback ? " (slow link: smaller test)" : "")])
        return res
    }

    /// One direction. Returns bytes per second, -1 when the first size would take longer than `limit`, 0 when it
    /// failed or was stopped.
    private func speedRun(_ s: Session, _ direction: String, _ size: Int, _ piece: Int, _ limit: Double, _ mayFallBack: Bool,
                          _ progress: (String, Int, Int, Double, Double, String) -> Void, _ cancelled: () -> Bool) -> Double {
        let tid = C.random(8), h = C.hex(tid)
        let st = SpeedRun(size: size)
        lock.lock(); speedRuns[h] = st; lock.unlock()
        var result = 0.0
        defer {
            st.stop = true
            lock.lock(); speedRuns.removeValue(forKey: h); lock.unlock()
            if result <= 0 { try? s.sendJSON(["t": "speed_stop", "id": h]) }
        }
        guard (try? s.sendJSON(["t": "speed", "id": h, "dir": direction, "size": size, "piece": piece])) != nil else { return 0 }
        if direction == "up" {
            spawn {
                var i = 0
                let zeros = Data(count: piece)
                while i < size && !st.stop {
                    let n = min(piece, size - i)
                    if (try? s.sendChunk(tid, n == piece ? zeros : Data(count: n))) == nil { st.stop = true; return }
                    i += n
                }
            }
        }
        while true {
            let finished = st.done.wait(timeout: .now() + 0.2) == .success
            let el = Date().timeIntervalSince(st.t0)
            lock.lock(); let done = st.bytes; let smp = st.samples; lock.unlock()
            let old = smp.last { el - $0.0 >= 1.0 } ?? smp[0]
            let rate = el > old.0 ? Double(done - old.1) / (el - old.0) : 0
            progress(direction, done, size, rate, el, "")
            if s.kind == "bluetooth" {
                trace("speed", String(format: "%@ %d of %d B at %.1f s, %.1f KB/s over the last second", direction, done, size, el, rate / 1024))
            }
            if finished { result = el > 0 ? Double(size) / el : 0; return result }
            if cancelled() || !isLive(s) { return 0 }
            if mayFallBack && el > Limits.speedCheckAfter && done > 0 && el * Double(size) / Double(done) > limit {
                progress(direction, done, size, rate, el, "slow link: trying a smaller test")
                result = -1
                return -1
            }
            if (done == 0 && el > 15) || el > max(limit * 3, 30) { return 0 }
        }
    }

    private func speedServe(_ s: Session, _ h: String, _ size: Int, _ piece: Int) {
        let tid = C.unhex(h)
        var i = 0
        while i < size {
            lock.lock(); let stop = speedStop.contains(h); lock.unlock()
            if stop { break }
            let n = min(piece, size - i)
            if (try? s.sendChunk(tid, Data(count: n))) == nil { break }
            i += n
        }
        lock.lock(); speedStop.remove(h); lock.unlock()
    }

    // MARK: receiving
    private func onJSON(_ s: Session, _ m: [String: Any]) {
        let id = strv(m["id"])
        switch strv(m["t"]) {
        case "members":
            mergeMembers(m, from: s.peerId)
        case "where":
            gotWhere(s.peerId, m)
        case "ack":                                 // 0.4.9: the receiver's counter, so a copy dropped as old isn't repeated
            lock.lock(); bumpCtr(intv(m["ctr"])); let tr = transfers[id]; lock.unlock()
            // December 2026: it had this copy already, so there is nothing more to send it
            if strv(m["what"]) == "dropped as repeat", let tr = tr, tr.direction == "send" { tr.peers[s.peerId]?.state = "have" }
        case "again":
            gotAgain(s, m)
        case "seen":
            gotSeen(m)
        case "older":                               // December 2026 (section 9b)
            gotOlder(s, m)
        case "get":
            spawn { self.serveGet(s, m) }
        case "hello":
            if ["mac", "windows", "linux", "ios", "android"].contains(strv(m["os"])) { lock.lock(); peerOS[s.peerId] = strv(m["os"]); lock.unlock() }
            s.lastPing = Date()                     // 0.4.21: a first ping now, so the radar has a distance at once
            spawn { if (try? s.sendJSON(["t": "probe", "n": "keepalive", "want": 0])) != nil { s.pingDone = Date() } }
            lock.lock(); let leave = s.kind == "bluetooth" && s.initiator && macLeavesBleTo(s.peerId); lock.unlock()
            if leave {                              // 0.4.13: we found out who this is; let the PC connect to us instead
                log(["what": "bluetooth", "peer": s.peerId, "note": "this Mac connected to a PC: closing so the PC connects to us"])
                s.close()
                return
            }
            lock.lock(); bumpCtr(intv(m["ctr"])); lock.unlock()      // learn the group's copy counter (a new member starts at 0)
            if s.kind == "network", let ip = s.pipe.peerIP, intv(m["port"]) > 0 {
                for t in transports { (t as? Lan)?.peerListening(ip, UInt16(intv(m["port"])), s) }
            }
            lock.lock(); let lat = latest; lock.unlock()
            // newer, or made on the same counter while apart: the receiver keeps whichever was made later
            if let lat = lat, let fp = forPath(lat.meta, lat.data, s.kind),
               intv(lat.meta["ctr"]) > intv(m["ctr"]) || (intv(lat.meta["ctr"]) == intv(m["ctr"]) && strv(lat.meta["origin"]) != strv(m["origin"])) {
                if Double(nowMs() - intv(lat.meta["ts"])) < catchUpWindow * 1000 {
                    spawn { self.sendToSession(s, fp.0, fp.1, nil) }
                } else {
                    // December 2026 (section 9b): too old to be sent by itself; it is only told that the copy exists
                    tellOlder(s, lat.meta, fits: fp.1.count <= limitFor(s.peerId, s.kind))
                }
            }
            onPeerUp?(s.peerId)
        case "ext":                                 // another feature's small message (section 14)
            if let b = m["b"] as? [String: Any], !strv(m["ns"]).isEmpty { onExt?(s.peerId, strv(m["ns"]), b) }
        case "fetch":                               // a member pasted files we offered (0.4.16: resumable)
            spawn { self.serveFetch(s, m) }
        case "fstart", "ffile", "fdone", "fsame", "fskip", "fend":
            fetchMsg(s, strv(m["t"]), m)
        case "fcancel":
            fetchMsg(s, "fcancel", m)
            lock.lock(); let tr = serving[strv(m["fid"])]; lock.unlock()
            tr?.cancelled = true
        case "apple_pairs":                         // 0.4.16
            mergePairs((m["pairs"] as? [String: Any]) ?? [:])
        case "expect":
            gotExpect(s, m)
        case "expect_ok":
            lock.lock(); appleOK[strv(m["id"]), default: []].insert(s.peerId); lock.unlock()
        case "start":
            let size = intv(m["size"])
            var limit = s.kind == "network" ? Limits.networkMax : (strv(m["kind"]) == "files" ? Limits.bluetoothFiles : Limits.bluetooth)
            if strv(m["kind"]) == "offer" { limit = s.kind == "network" ? Limits.manifestMax : 0 }   // 0.4.15: network only
            let okKind = ["text", "files", "rich", "offer"].contains(strv(m["kind"]))
                || (strv(m["kind"]) == "image" && imageMimes.contains(strv(m["mime"])))
            if size > limit || !okKind {
                try? s.sendJSON(["t": "cancel", "id": id])
                return
            }
            // December 2026 (section 9b): a copy the person here pressed Get for; one nobody asked for is refused
            lock.lock(); let wasAsked = (m["asked"] as? Bool) == true && olderAsked[id] == s.peerId; lock.unlock()
            if !wasAsked, let said = m["asked"], !(said is NSNull), (said as? Bool) != false {
                try? s.sendJSON(["t": "cancel", "id": id])
                return
            }
            if !wasAsked && haveIt(s, m) { return }
            // The same copy offered by a second member while it still arrives from the first (catch-up from two at
            // once): the first goes on. Replacing it mid-way made the first one's end check a half-filled copy.
            lock.lock()
            if let cur = recvs[id], cur.session !== s, Date().timeIntervalSince(cur.started) < 30 { lock.unlock(); return }
            lock.unlock()
            let tr = Transfer(id: id, direction: "recv", meta: m)
            tr.peers[s.peerId] = PeerState(path: s.kind)
            lock.lock()
            let rc = Recv(meta: m, session: s, tr: tr)
            rc.asked = wasAsked
            recvs[id] = rc
            transfers[id] = tr
            lock.unlock()
            tr.sample()
            ui?.transfer(tr)
        case "end":
            lock.lock(); let mine = recvs[id]?.session === s; lock.unlock()
            if mine { finishRecv(id) }      // only the session the copy comes from ends it
        case "cancel":
            lock.lock(); let has = recvs[id]?.session === s; let tr = transfers[id]; lock.unlock()
            if has { failRecv(id, note: "cancelled", state: "cancelled") }
            if let tr = tr, tr.direction == "send", tr.peers[s.peerId]?.state != "have" { tr.peers[s.peerId]?.state = "cancelled" }
        case "speed":
            let h = strv(m["id"]), size = max(0, min(intv(m["size"]), Limits.speedMax))
            let piece = max(512, min(intv(m["piece"]) == 0 ? 2048 : intv(m["piece"]), 256 * 1024))
            guard h.count == 16 else { return }
            if strv(m["dir"]) == "up" {
                lock.lock(); speedIn[h] = (0, size); lock.unlock()
            } else {
                spawn { self.speedServe(s, h, size, piece) }
            }
        case "ble_role":
            let c = strv(m["central"])
            if c.isEmpty && (m["after_test"] as? Bool) == true && bleRoleSetting != "auto" {
                store.set("ble_role", "auto")      // 0.4.14: the test the other machine ran is over: back to automatic
                log(["what": "bluetooth", "peer": s.peerId, "note": "Bluetooth role setting back to automatic after a speed test"])
            }
            if c.isEmpty || c == meId || c == s.peerId {
                applyRole(s.peerId, central: c, secs: max(0, min((m["secs"] as? NSNumber)?.doubleValue ?? 0, 3600)),
                          why: "asked by \(nameOf(s.peerId))")
            }
        case "trace":
            let secs = max(0, min((m["secs"] as? NSNumber)?.doubleValue ?? 0, 300))
            setTrace(secs, secs > 0 ? "asked by \(nameOf(s.peerId))" : "\(nameOf(s.peerId)) finished its test")
        case "speed_got":
            lock.lock()
            if let st = speedRuns[strv(m["id"])] {
                st.bytes = intv(m["bytes"])
                st.samples.append((Date().timeIntervalSince(st.t0), st.bytes))
                if st.bytes >= st.size && !st.finished { st.finished = true; st.done.signal() }
            }
            lock.unlock()
        case "speed_stop":
            lock.lock(); speedStop.insert(strv(m["id"])); speedIn.removeValue(forKey: strv(m["id"])); lock.unlock()
        case "probe":
            let want = max(0, min(intv(m["want"]), Limits.speedTestBytes))
            try? s.sendJSON(["t": "probe_ack", "n": strv(m["n"]), "pad": String(repeating: "0", count: want)])
        case "probe_ack":
            lock.lock(); let sem = probes[strv(m["n"])]; lock.unlock()
            sem?.signal()
            if strv(m["n"]) == "keepalive" && s.pingDone != .distantPast {      // also the radar's distance
                s.rttMs = Date().timeIntervalSince(s.pingDone) * 1000
            }
            if let p = s.probe, p.0 == strv(m["n"]) {
                let dt = Date().timeIntervalSince(p.1)
                if dt > 0 { bleRate[s.peerId] = Double(p.2) / dt }
                s.probe = nil
            }
        default:
            break
        }
    }

    private func onChunk(_ s: Session, _ tidRaw: Data, _ data: Data) {
        let tid = C.hex(tidRaw)
        lock.lock()
        if var inc = speedIn[tid] {                       // another machine's sending test
            inc.0 += data.count
            if inc.0 >= inc.1 { speedIn.removeValue(forKey: tid) } else { speedIn[tid] = inc }
            lock.unlock()
            try? s.sendJSON(["t": "speed_got", "id": tid, "bytes": inc.0])
            return
        }
        if let st = speedRuns[tid] {                      // our receiving test
            st.bytes += data.count
            st.samples.append((Date().timeIntervalSince(st.t0), st.bytes))
            if st.bytes >= st.size && !st.finished { st.finished = true; st.done.signal() }
            lock.unlock()
            return
        }
        if let a = fetches[tid] {                         // files being fetched for a paste, written as they arrive
            lock.unlock()
            if a.session === s && a.end == nil { fetchChunk(a, data) }
            return
        }
        guard let r = recvs[tid], r.session === s else { lock.unlock(); return }
        r.buf.append(data)
        let n = r.buf.count
        lock.unlock()
        if n > r.tr.size { failRecv(tid, note: "too long"); return }
        r.tr.peers[s.peerId]?.done = n
        r.tr.sample()
        ui?.transfer(r.tr)
    }

    private func failRecv(_ tid: String, note: String, state: String = "failed") {
        lock.lock(); let r = recvs.removeValue(forKey: tid); lock.unlock()
        guard let r = r else { return }
        r.tr.state = state
        r.tr.finished = now()
        ui?.transfer(r.tr)
        log(["what": state, "src": r.session.kind, "peer": r.session.peerId, "size": r.tr.size, "note": note])
        if state == "failed" { undBroke(r.meta, r.session.peerId) }
    }

    private func finishRecv(_ tid: String) {
        lock.lock(); let rr = recvs.removeValue(forKey: tid); lock.unlock()
        guard let r = rr else { return }
        let tr = r.tr, s = r.session
        tr.finished = now()
        guard r.buf.count == tr.size, C.hex(C.sha256(r.buf)) == strv(r.meta["sha256"]) else {
            tr.state = "failed"
            ui?.transfer(tr)
            log(["what": "failed", "src": s.kind, "peer": s.peerId, "size": tr.size, "note": "hash mismatch"])
            undBroke(r.meta, s.peerId)
            return
        }
        let what = r.asked ? applyAsked(r.meta, r.buf, path: s.kind, peer: s.peerId, tr: tr)
                           : apply(r.meta, r.buf, path: s.kind, peer: s.peerId, tr: tr)
        tr.state = "done"
        tr.peers[s.peerId]?.state = "done"
        ui?.transfer(tr)
        lock.lock(); let ac = applied.0; lock.unlock()
        try? s.sendJSON(["t": "ack", "id": tid, "what": what, "ctr": ac])
    }

    /// Whether a copy from another member comes after the newest one here. Order is (ctr, origin), except that between
    /// two copies with the same counter (made on two machines while they were apart) the one made later wins, so a
    /// copy just made here isn't replaced by an older one when the link comes back. Call with the lock held.
    /// The counter and origin of the newest copy taken in here, as `hello` says them.
    var newest: (ctr: Int, origin: String) { lock.lock(); defer { lock.unlock() }; return applied }

    private func beatsApplied(_ meta: [String: Any]) -> Bool {
        let key = (intv(meta["ctr"]), strv(meta["origin"]))
        if key == applied { return false }
        if let lm = latest?.meta, key.0 == applied.0, intv(lm["ctr"]) == applied.0, strv(lm["origin"]) == applied.1 {
            let ta = intv(meta["ts"]), tb = intv(lm["ts"])
            if ta != tb { return ta > tb }
        }
        return key > applied
    }

    /// Applies a complete, verified copy from another member. Returns what was done.
    private func apply(_ meta: [String: Any], _ data: Data, path: String, peer: String, tr: Transfer?) -> String {
        let key = (intv(meta["ctr"]), strv(meta["origin"]))
        let sha = strv(meta["sha256"])
        var what = "applied"
        var learn: (String, Double)?
        var again = false, hold = false
        lock.lock()
        if !beatsApplied(meta) {
            what = (latest.map { strv($0.meta["sha256"]) == sha } ?? false) ? "dropped as echo" : "dropped as old"
        } else if abs(nowMs() - intv(meta["ts"])) > Int(keepSeconds * 1000) {
            what = "dropped as old"
        } else if let l = latest, !otherHere, sameStillCounts, !latestMore.marks.isDisjoint(with: copyMarks(meta, data)) || twin(meta, data) {
            // December 2026 (section 9a): the same copy again, from any machine and however much later. It is still this
            // machine's newest, so nothing is written, shown or announced; it takes the new number.
            what = "dropped as repeat"
            if latestSource == "apple remote" && osOf(key.1) == "mac" && strv(l.meta["origin"]) != key.1 && now() - l.at < Engine.repeatSeconds {
                learn = (key.1, now() - l.at)
            }
            also.insert("\(applied.0) \(applied.1)")      // a write of it that still waits goes ahead under the new number
            applied = key
            bumpCtr(key.0)
            if strv(l.meta["sha256"]) == sha {          // the very same bytes: it is that copy now, made again
                latest = (meta, l.data, now())
                latestMore.seen = now()
                again = true
            }
        } else {
            applied = key
            bumpCtr(key.0)
            setLatest(meta, data, source: path, look: nil, wrote: true)
            wrote[sha] = now()
            for k in echoKeys(meta, data) + [sha] { wrote[k] = now(); appliedFrom[k] = (key.1, Date()) }
            expects.removeValue(forKey: strv(meta["id"]))
        }
        lock.unlock()
        if what == "dropped as repeat" { clip?.cameFrom(nameOf(key.1)) }     // Apple's clipboard, or something else, was first
        if let l = learn { pairSeen(l.0, meId, l.1) }       // Apple's clipboard brought it here before ClipBridge did
        if again { clip?.again() }
        let isText = strv(meta["kind"]) == "text"
        let text = isText ? String(decoding: data, as: UTF8.self) : ""
        if what == "applied" && !watchOnly {
            writeLock.lock()
            lock.lock()
            let current = isNewest(key), pending = localPending > 0
            if current && pending { deferred = (key, meta, data) } else if current { hold = burst(key, meta, data) }
            lock.unlock()
            if !current { what = "dropped as old" }          // a newer copy was applied while this one waited
            else if !pending && !hold { write(meta, data) }
            // else: a copy just made on this machine is being taken in; it decides (see finishLocal)
            writeLock.unlock()
        }
        if what == "applied" && !watchOnly {
            setLastCopy(meta, "received", [peer], [path], tr)
        }
        let dur = tr.flatMap { t in t.finished.map { $0 - t.started } } ?? 0
        var line: [String: Any] = ["what": what, "src": path, "peer": peer, "size": data.count, "sha": String(sha.prefix(12)),
                                   "ctr": key.0, "secs": (dur * 1000).rounded() / 1000,
                                   "rate": dur > 0 ? Int(Double(data.count) / dur) : 0]
        line["kind"] = strv(meta["kind"])
        if showContent && isText { line["content"] = text }
        log(line)
        return what
    }

    private func write(_ meta: [String: Any], _ data: Data) {
        clip?.willWrite(meta, from: nameOf(strv(meta["origin"])))
        switch strv(meta["kind"]) {
        case "text": clip?.writeText(String(decoding: data, as: UTF8.self))
        case "files": clip?.writeFiles(data)
        case "rich":
            if let u = unpackRich(data) { clip?.writeRich(u) }
        case "offer":
            if sessionFor(strv(meta["origin"]), "network") == nil {
                log(["what": "note", "peer": strv(meta["origin"]), "note": "files offered for pasting can't be fetched: no network link to that machine"])
            } else {
                clip?.writeOffer(meta, data)
            }
        default: clip?.writeImage(data, mime: strv(meta["mime"]))
        }
    }

    /// The clipboard watcher calls this the moment it sees a change, before reading it. Each call is matched by one
    /// clipboardChanged or clipboardImage call.
    func localChangeStarted() { lock.lock(); localPending += 1; lock.unlock() }

    /// A reported local change turned out not to be a new copy: write any incoming copy that waited for it.
    private func finishLocal() {
        lock.lock()
        localPending = max(0, localPending - 1)
        let d = localPending == 0 ? deferred : nil
        if d != nil { deferred = nil }
        lock.unlock()
        guard let w = d else { return }
        writeLock.lock()
        lock.lock(); let ok = isNewest(w.key) && localPending == 0; lock.unlock()
        if ok { write(w.meta, w.data) }
        writeLock.unlock()
    }

    private func bumpCtr(_ seen: Int) {
        if var g = group, seen > intv(g["ctr"]) {
            g["ctr"] = seen
            store.set("group", g)
        }
    }

    // MARK: sending
    /// Called by the shell's clipboard watcher for every text change it sees.
    func clipboardChanged(_ text: String?, secret: Bool = false, source: String = "this machine",
                          extra: [String: Any] = [:], how: How = How()) {
        guard let text = text else {
            lock.lock(); otherHere = true; lock.unlock()        // something is here that ClipBridge doesn't carry
            olderGone()
            finishLocal()
            log(["what": "seen", "src": source, "note": "no text or picture"].merging(extra) { _, b in b })
            return
        }
        var summary: [String: Any] = [:]
        for (k, v) in C.textSummary(text) { summary[k] = v }
        offer(kind: "text", data: Data(text.utf8), summary: summary, secret: secret, source: source, extra: extra,
              content: showContent && !secret ? text : nil, how: how)
    }

    /// Called by the shell's clipboard watcher for a change that holds a picture and no text.
    func clipboardImage(_ data: Data, mime: String, width: Int, height: Int, source: String = "this machine",
                        extra: [String: Any] = [:], how: How = How()) {
        guard imageMimes.contains(mime), !data.isEmpty else {
            finishLocal()
            log(["what": "seen", "src": source, "note": "picture in a format not sent (\(mime))"].merging(extra) { a, _ in a })
            return
        }
        if data.count > Limits.picturePush {
            clipboardPictures([(data, mime)], source: source, extra: extra)
            return
        }
        offer(kind: "image", data: data, summary: ["mime": mime, "width": width, "height": height], secret: false,
              source: source, extra: extra, content: nil, how: how)
    }

    /// Where pictures copied here are kept as files while they are offered: beside the store, one folder per copy.
    var copiedDir: URL { store.dir.appendingPathComponent("Copied", isDirectory: true) }

    /// Removes the files of pictures copied here longer ago than `olderThan` seconds (offers last 15 minutes after
    /// their last progress; a day leaves room for a fetch that keeps going).
    func cleanCopied(olderThan: TimeInterval = 86400) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: copiedDir.path) else { return }
        for n in names {
            let u = copiedDir.appendingPathComponent(n)
            if let d = (try? fm.attributesOfItem(atPath: u.path))?[.modificationDate] as? Date, Date().timeIntervalSince(d) > olderThan {
                try? fm.removeItem(at: u)
            }
        }
    }

    /// December 2026: one big picture, or several pictures copied together, go as files: written here as
    /// "Picture.png" (or "Picture 1.png", "Picture 2.jpg", ...) and copied like files on disk, so they are sent at once
    /// when small and when pasted otherwise (PROTOCOL.md sections 9 and 11; nothing new on the wire).
    func clipboardPictures(_ pics: [(Data, String)], source: String = "this machine", extra: [String: Any] = [:]) {
        let ok = pics.filter { !$0.0.isEmpty && imageMimes.contains($0.1) }
        guard !ok.isEmpty else {
            finishLocal()
            log(["what": "seen", "src": source, "note": "no picture in a format that is sent"].merging(extra) { a, _ in a })
            return
        }
        cleanCopied()
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"; f.locale = Locale(identifier: "en_US_POSIX")
        let folder = copiedDir.appendingPathComponent(f.string(from: Date()) + "-" + C.hex(C.random(3)), isDirectory: true)
        var urls: [URL] = []
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for (i, p) in ok.enumerated() {
                let name = (ok.count == 1 ? "Picture" : "Picture \(i + 1)") + "." + (Limits.pictureExt[p.1] ?? "png")
                let u = folder.appendingPathComponent(name)
                try p.0.write(to: u)
                urls.append(u)
            }
        } catch {
            finishLocal()
            log(["what": "seen", "src": source, "note": "the picture could not be kept to send: \(error.localizedDescription)"].merging(extra) { a, _ in a })
            return
        }
        var x = extra
        x["note"] = ok.count > 1 ? "\(ok.count) pictures sent as files" : "picture sent as a file: over \(human(Double(Limits.picturePush)))"
        clipboardPaths(urls, source: source, extra: x)
    }

    var plainOnly: Bool { store.bool("plain_only") }
    /// 0.4.20: files sent when pasted, with no limit on their size or number (the receiving disk still has to fit them)
    var unlimitedFiles: Bool { store.bool("unlimited_files") }

    /// 0.4.18: the paste notice: "every" paste (the default), only "slow" ones (a transfer still running after 1 s), or "off".
    var pasteNotice: String { let v = strv(store.get("paste_notice")); return ["every", "slow", "off"].contains(v) ? v : "every" }

    /// 0.4.15: a text copy that also has formatting. Formatting that is too big, or switched off, is left out and
    /// the copy goes as plain text.
    func clipboardRich(_ text: String, html: Data?, rtf: Data?, source: String = "this machine", extra: [String: Any] = [:],
                       how: How = How()) {
        let more = (html?.count ?? 0) + (rtf?.count ?? 0)
        if more == 0 || more > Limits.richMax || plainOnly {
            clipboardChanged(text, source: source, extra: extra, how: how)
            return
        }
        var summary: [String: Any] = [:]
        for (k, v) in C.textSummary(text) { summary[k] = v }
        summary["tsha"] = C.hex(C.sha256(Data(text.utf8)))
        offer(kind: "rich", data: packRich(RichText(text: text, html: html, rtf: rtf)), summary: summary, secret: false,
              source: source, extra: extra, content: showContent ? text : nil, how: how)
    }

    /// 0.4.15: called by the shell's clipboard watcher for a copy of files and folders on disk. A small copy is sent
    /// at once; a bigger one is offered, and sent to a machine when it is pasted there.
    func clipboardPaths(_ urls: [URL], source: String = "this machine", extra: [String: Any] = [:], eagerMax: Int = Limits.eagerFiles,
                        how: How = How()) {
        let w = walkPaths(urls)
        let total = w.files.reduce(0) { $0 + $1.size }
        var x = extra
        if let n = w.note { x["note"] = n }
        if w.files.isEmpty && w.dirs.isEmpty {
            if x["note"] == nil { x["note"] = "no files to send" }
            clipboardChanged(nil, source: source, extra: x)
            return
        }
        if total <= min(eagerMax, networkLimit) && w.files.count <= Limits.eagerFileCount {
            var loaded: [FileEntry] = []
            for f in w.files {
                if let d = try? Data(contentsOf: f.url, options: .mappedIfSafe) { loaded.append(FileEntry(name: f.name, data: d, mtime: f.mtime)) }
            }
            if showContent { x["names"] = w.files.prefix(10).map { $0.name }.joined(separator: ", ") }
            offer(kind: "files", data: packFiles(loaded, dirs: w.dirs), summary: ["count": loaded.count, "lines": loaded.count],
                  secret: false, source: source, extra: x, content: nil, how: how)
            return
        }
        if !unlimitedFiles && (total > Limits.offerMax || w.files.count > Limits.offerFileCount) {
            x["note"] = "too much to copy: \(w.files.count) files, \(human(Double(total)))"
            clipboardChanged(nil, source: source, extra: x)
            return
        }
        if showContent { x["names"] = w.files.prefix(10).map { $0.name }.joined(separator: ", ") }
        let man = makeManifest(w.files.map { ManifestFile(name: $0.name, size: $0.size, mtime: $0.mtime) }, dirs: w.dirs)
        let off = Offer(files: w.files)
        offer(kind: "offer", data: man, summary: ["count": w.files.count, "lines": w.files.count, "total": total], secret: false,
              source: source, extra: x, content: nil, how: how) { meta in       // called with the lock held
            self.loadSide()
            self.offers[strv(meta["id"])] = off
            self.pruneOffers()
        }
    }

    /// 0.4.14: called by the shell's clipboard watcher for a copy of files (folders are left out by the watcher).
    func clipboardFiles(_ files: [FileEntry], source: String = "this machine", extra: [String: Any] = [:]) {
        let total = files.reduce(0) { $0 + $1.data.count }
        var x = extra
        x["files"] = files.count
        if showContent { x["names"] = files.prefix(10).map { $0.name }.joined(separator: ", ") }
        guard !files.isEmpty, total <= networkLimit else {
            finishLocal()
            log(["what": "seen", "src": source, "size": total,
                 "note": files.isEmpty ? "no files to send" : "files too big: \(human(Double(total))), more than the largest copy on the network"]
                .merging(x) { a, _ in a })
            return
        }
        offer(kind: "files", data: packFiles(files, dirs: []), summary: ["count": files.count, "lines": files.count], secret: false,
              source: source, extra: x, content: nil)
    }

    /// How a clipboard change comes to the engine. `look`: a picture's small grey version, when the shell made one.
    /// `force`: a person pressed a button to send this, so it goes even when it is the newest copy again. `auto`: a phone
    /// found it on its clipboard, with nobody having said it is new.
    struct How { var look: [UInt8]? = nil; var force = false; var auto = false; var held = false }

    private func offer(kind: String, data: Data, summary: [String: Any], secret: Bool, source: String,
                       extra: [String: Any], content: String?, how: How = How(), after: (([String: Any]) -> Void)? = nil) {
        nudge("a copy")
        let sha = C.hex(C.sha256(data))
        var base: [String: Any] = ["src": source, "kind": kind, "size": data.count, "sha": String(sha.prefix(12))]
        if kind == "files" || kind == "offer" { base["files"] = intv(summary["count"]) }
        var keyMeta = summary
        keyMeta["kind"] = kind
        keyMeta["sha256"] = sha
        let tkey = textKey(keyMeta)
        base.merge(extra) { a, _ in a }
        if let c = content { base["content"] = c }
        let t = now()
        let ikey = kind == "image" ? imageKey(intv(summary["width"]), intv(summary["height"])) : nil
        lock.lock()
        wrote = wrote.filter { t - $0.value <= keepSeconds }
        var w = wrote[sha]
        // A picture can come back re-encoded by Apple's clipboard sync, so the same size in pixels from another
        // device counts as an echo.
        if w == nil, let k = ikey, source != "this machine" { w = wrote[k] }
        if w == nil, let k = tkey { w = wrote[k] }      // the same text with or without its formatting
        lock.unlock()
        if let w = w, t - w < 1.5 || source != "this machine" {
            finishLocal()
            if source == "apple remote" { appleBrought([sha] + echoKeys(keyMeta, data)) }
            log(base.merging(["what": "dropped as echo"]) { _, b in b })
            return
        }
        if secret {
            lock.lock(); otherHere = true; lock.unlock()
            olderGone()
            finishLocal()
            base.removeValue(forKey: "sha")
            log(base.merging(["what": "skipped as secret"]) { _, b in b })
            return
        }
        if data.isEmpty { finishLocal(); return }
        if watchOnly || group == nil || store.bool("paused") || !store.bool("enabled") {
            lock.lock(); otherHere = true; lock.unlock()
            finishLocal()
            log(base.merging(["what": "seen"]) { _, b in b })
            return
        }
        var look = how.look
        if look == nil && kind == "image" { look = pictureLook(data) }
        if !how.force {
            var why = notNew(keyMeta, data, look, source, how.auto)
            if why == nil && source == "apple remote" {
                // Apple's clipboard brought this to every Mac at once: the first in a fixed order passes it on, the
                // others wait their turn and stand down when it arrives from that one.
                let place = macPlace()
                if place > 0 {
                    Thread.sleep(forTimeInterval: Double(place) * Engine.speakStep)
                    why = notNew(keyMeta, data, look, source, how.auto)
                }
            }
            if let why {
                finishLocal()
                if source == "apple remote" { appleBrought([sha] + echoKeys(keyMeta, data)) }
                log(base.merging(["what": "the same copy again, not sent", "note": why]) { _, b in b })
                return
            }
            if !how.held && breaker() {
                finishLocal()
                var again = how
                again.held = true
                again.look = look
                holdOffer { [weak self] in
                    self?.localChangeStarted()
                    self?.offer(kind: kind, data: data, summary: summary, secret: secret, source: source, extra: extra,
                                content: content, how: again, after: after)
                }
                log(base.merging(["what": "held", "note": "the clipboard here keeps changing: the newest copy goes in a moment"]) { _, b in b })
                return
            }
        }
        lock.lock()
        // A new copy made here: newer than anything applied so far, so a waiting incoming write is dropped.
        localPending = max(0, localPending - 1)
        deferred = nil
        offerHeld = nil                     // anything the breaker made wait is older than this
        var g = group ?? [:]
        let ctr = max(intv(g["ctr"]), applied.0) + 1
        g["ctr"] = ctr
        store.set("group", g)
        var meta: [String: Any] = ["id": C.hex(C.random(8)), "ctr": ctr, "origin": meId, "kind": kind,
                                   "size": data.count, "sha256": sha, "ts": nowMs()]
        meta.merge(summary) { a, _ in a }
        applied = (ctr, meId)
        setLatest(meta, data, source: source, look: look, wrote: false)
        for k in echoKeys(meta, data) { wrote[k] = t }
        after?(meta)
        if let prev = outCurrent, prev.state == "active" { prev.cancelled = true }
        lock.unlock()
        sendCopy(meta, data, base)
    }

    private func limitFor(_ mid: String, _ path: String) -> Int {
        switch path {
        case "network": return networkLimit
        default: return Limits.bluetooth
        }
    }

    /// What to send for this copy on this kind of connection, or nil when it can't go. Formatted text that is big
    /// goes as its plain text over Bluetooth; an offer of files needs the network.
    private func forPath(_ meta: [String: Any], _ data: Data, _ path: String) -> ([String: Any], Data)? {
        if path == "network" { return (meta, data) }
        let kind = strv(meta["kind"])
        if kind == "offer" { return nil }
        var m = meta, d = data
        if kind == "rich" && data.count > Limits.richBluetooth {
            guard let u = unpackRich(data) else { return nil }
            d = Data(u.text.utf8)
            m.removeValue(forKey: "tsha")
            m["kind"] = "text"; m["size"] = d.count; m["sha256"] = C.hex(C.sha256(d))
        }
        if d.count > (kind == "files" ? Limits.bluetoothFiles : Limits.bluetooth) { return nil }
        return (m, d)
    }

    private func sendCopy(_ meta: [String: Any], _ data: Data, _ base: [String: Any]) {
        let tr = Transfer(id: strv(meta["id"]), direction: "send", meta: meta)
        var plan: [([String: Any], String, [String: Any], Data)] = []
        let cid = strv(meta["id"])
        lock.lock(); und = (cid, now(), strv(meta["kind"]), intv(meta["size"]), [:], false); lock.unlock()
        let expected = applePlan(meta)       // Macs that Apple's clipboard should reach: mid -> the Mac it comes from
        for (mid, via) in expected { sendExpect(mid, via, meta, data) }
        for m in members() {
            let mid = strv(m["id"])
            if route(mid) == nil, expected[mid] == nil {
                lock.lock(); let went = unlinked[mid] ?? 0; lock.unlock()
                if now() - went < Limits.catchUp { undAdd(cid, mid, "gone") }      // it was here a moment ago: the person counts on it
            }
            guard let path = route(mid), expected[mid] == nil else { continue }
            guard let fp = forPath(meta, data, path), !(path == "network" && data.count > limitFor(mid, path)) else {
                log(["what": "too big for \(path)", "peer": mid, "src": strv(base["src"]), "size": data.count])
                undAdd(cid, mid, path == "network" ? "over the limit" : strv(meta["kind"]) == "offer" ? "needs the network" : "too big for bluetooth")
                // December 2026: it still learns the copy's number, so its next copy isn't taken for an old one
                if let ses = sessionFor(mid, path) { try? ses.sendJSON(olderNote(meta, get: false)) }
                continue
            }
            tr.peers[mid] = PeerState(path: path, size: fp.1.count)
            plan.append((m, path, fp.0, fp.1))
        }
        if !expected.isEmpty { spawn { self.awaitApple(meta, data, base, expected, tr) } }
        if plan.isEmpty {
            if expected.isEmpty {
                log(base.merging(["what": "no one reachable"]) { _, b in b })
                setLastCopy(meta, "not sent", [], [], tr)
            }
            return
        }
        lock.lock()
        transfers[tr.id] = tr
        outCurrent = tr
        if transfers.count > 20 {
            for old in transfers.values.sorted(by: { $0.started < $1.started }).prefix(transfers.count - 20) {
                transfers.removeValue(forKey: old.id)
            }
        }
        lock.unlock()
        tr.sample()
        ui?.transfer(tr)
        let group = DispatchGroup()
        for (m, path, pm, pd) in plan {
            let mid = strv(m["id"])
            group.enter()
            spawn {
                let s = self.sessionFor(mid, path)
                if let s = s { self.sendToSession(s, pm, pd, tr) } else { tr.peers[mid]?.state = "failed"; self.undAdd(cid, mid, "failed") }
                group.leave()
            }
        }
        spawn {
            group.wait()
            tr.finished = now()
            let states = Set(tr.peers.values.map { $0.state })
            tr.state = tr.cancelled ? "cancelled" : (states.contains("done") || states.contains("have") ? "done" : "failed")
            tr.sample()
            self.ui?.transfer(tr)
            let dur = tr.finished! - tr.started
            var line = base
            line["what"] = tr.state == "done" ? "sent" : tr.state
            line["ctr"] = intv(meta["ctr"])
            line["secs"] = (dur * 1000).rounded() / 1000
            line["rate"] = dur > 0 ? Int(Double(tr.doneBytes) / dur) : 0
            line["to"] = tr.peers.mapValues { "\($0.path):\($0.state)" + ($0.note.map { " (\($0))" } ?? "") }
            self.log(line)
            self.setLastCopy(meta, "sent", Array(tr.peers.keys), tr.peers.values.map { $0.path }, tr)
        }
    }

    private func sendToSession(_ s: Session, _ meta: [String: Any], _ data: Data, _ tr: Transfer?) {
        let peer = tr?.peers[s.peerId]
        guard s.claimCopy(strv(meta["id"])) else {
            // already going on this connection (a catch-up got there first): the copy arrives once, from that send
            if let peer { peer.done = data.count; peer.state = "done" }
            return
        }
        let t0 = now()
        do {
            var start = meta
            start["t"] = "start"
            try s.sendJSON(start)
            let step = Limits.chunk(s.kind)
            let tid = C.unhex(strv(meta["id"]))
            var i = 0
            while i < data.count {
                if peer?.state == "have" { undDone(strv(meta["id"]), s.peerId); return }
                if let tr = tr, tr.cancelled || peer?.state == "cancelled" {
                    try s.sendJSON(["t": "cancel", "id": strv(meta["id"])])
                    peer?.state = "cancelled"
                    return
                }
                let end = min(data.count, i + step)
                try s.sendChunk(tid, data.subdata(in: i..<end))
                i = end
                if let tr = tr {
                    peer?.done = i
                    tr.sample()
                    ui?.transfer(tr)
                }
            }
            try s.sendJSON(["t": "end", "id": strv(meta["id"])])
            if peer?.state != "have" {
                peer?.done = data.count
                peer?.state = "done"
            }
            undDone(strv(meta["id"]), s.peerId)
            let dt = now() - t0
            if s.kind == "bluetooth", data.count >= 8192, dt > 0 {
                let r = Double(data.count) / dt
                bleRate[s.peerId] = bleRate[s.peerId].map { 0.5 * $0 + 0.5 * r } ?? r
            }
        } catch {
            peer?.state = "failed"
            undAdd(strv(meta["id"]), s.peerId, "failed")
        }
    }

    // MARK: December 2026: saying when a copy didn't go across
    // One fact for the shells, so that a paste of old content on another machine never comes as a surprise: the last
    // copy made here didn't reach a member the person counts on, or a copy that was coming here broke off. Nothing
    // of this goes between machines. The same rules in all four cores:
    //   too big for bluetooth / needs the network / over the limit: this core didn't send it on that link. At once.
    //   failed: the transfer broke.          gone: no link now, but one in the 2 minutes before the copy.
    //     Both can come right by themselves (the link returns and the copy catches up), so they count only after
    //     5 seconds, and stop counting when the copy does arrive.
    //   A member not linked for longer, a secret copy, a cancelled one and the same copy again never count.
    //   It ends with the next copy made here or arriving, when the shell says the person has looked, or 2 minutes
    //   after the copy.
    struct NotDelivered {
        struct Peer { let id: String, name: String, why: String }
        let direction: String               // "out": the last copy made here. "in": a copy that was coming here
        let id: String, kind: String, size: Int, at: TimeInterval
        let peers: [Peer]                   // for "in": the one machine it was coming from, why "broke off"
    }
    static let notDeliveredHeals: Set<String> = ["failed", "gone"]

    private func undAdd(_ cid: String, _ mid: String, _ why: String) {
        lock.lock()
        guard var u = und, u.id == cid, mid != meId, u.to[mid]?.why != why else { lock.unlock(); return }
        u.to[mid] = (why, now())
        u.seen = false
        und = u
        lock.unlock()
        log(["what": "didn't go across", "peer": mid, "note": why])
        undTell(later: Engine.notDeliveredHeals.contains(why))
    }

    private func undDone(_ cid: String, _ mid: String) {
        lock.lock()
        var gone = false
        if var u = und, u.id == cid, u.to[mid] != nil { u.to[mid] = nil; und = u; gone = true }
        lock.unlock()
        if gone { ui?.stateChanged() }
    }

    private func undBroke(_ meta: [String: Any], _ mid: String) {
        lock.lock(); undIn = (strv(meta["id"]), now(), mid, strv(meta["kind"]), intv(meta["size"]), false); lock.unlock()
        undTell(later: true)
    }

    /// The shells draw from stateChanged: now, or when the 5 seconds are up.
    private func undTell(later: Bool) {
        if later {
            DispatchQueue.global().asyncAfter(deadline: .now() + notDeliveredGrace + 0.05) { [weak self] in self?.ui?.stateChanged() }
        } else { ui?.stateChanged() }
    }

    /// For the shells (the "!" in place of the paperclip, and the hover's first line): nil, or where the last copy made
    /// here didn't get to, or the machine a copy was coming from when it broke off.
    func notDelivered() -> NotDelivered? {
        let t = now()
        lock.lock(); defer { lock.unlock() }
        if let u = und, !u.seen, t - u.at < Limits.catchUp, let g = group {
            let known = gMembers(g), grace = notDeliveredGrace
            var shown: [(id: String, why: String, at: TimeInterval)] = []
            for (mid, e) in u.to where known[mid] != nil {
                if !Engine.notDeliveredHeals.contains(e.why) || t - e.at >= grace { shown.append((mid, e.why, e.at)) }
            }
            shown.sort { $0.at != $1.at ? $0.at < $1.at : $0.id < $1.id }
            let peers = shown.map { NotDelivered.Peer(id: $0.id, name: nameOf($0.id), why: $0.why) }
            if !peers.isEmpty { return NotDelivered(direction: "out", id: u.id, kind: u.kind, size: u.size, at: u.at, peers: peers) }
        }
        if let i = undIn, !i.seen, t - i.at >= notDeliveredGrace, t - i.at < Limits.catchUp {
            return NotDelivered(direction: "in", id: i.id, kind: i.kind, size: i.size, at: i.at,
                                peers: [NotDelivered.Peer(id: i.from, name: nameOf(i.from), why: "broke off")])
        }
        return nil
    }

    /// The person has looked (the hover opened): the "!" goes, until there is something new to say.
    func notDeliveredSeen() {
        lock.lock(); und?.seen = true; undIn?.seen = true; lock.unlock()
        ui?.stateChanged()
    }

    // MARK: 0.4.16: Macs that share Apple's clipboard get one copy between them
    private var latestSource = ""
    var appleShares = false

    private func pairKey(_ a: String, _ b: String) -> String { [a, b].sorted().joined(separator: "|") }

    /// Call with the lock held.
    private func pairsJSON() -> [String: Any] {
        applePairs.mapValues { ["seen": $0.seen, "delay": $0.delay, "misses": $0.misses, "at": $0.at] as [String: Any] }
    }

    private func mergePairs(_ pairs: [String: Any]) {
        lock.lock(); defer { lock.unlock() }
        for (k, v) in pairs {
            guard let d = v as? [String: Any], k.split(separator: "|").count == 2 else { continue }
            let at = (d["at"] as? NSNumber)?.doubleValue ?? 0
            let cur = applePairs[k]
            if cur == nil || at > cur!.at {
                var p = ApplePair(seen: (d["seen"] as? NSNumber)?.doubleValue ?? 0, delay: (d["delay"] as? NSNumber)?.doubleValue ?? 2,
                                  misses: intv(d["misses"]), at: at)
                if let c = cur { p.seen = max(p.seen, c.seen) }
                applePairs[k] = p
            }
        }
    }

    /// Records that Apple's clipboard linked two Macs (or missed one), and tells every member.
    private func pairEvent(_ a: String, _ b: String, delay: Double? = nil, miss: Bool = false) {
        let k = pairKey(a, b), t = now()
        lock.lock()
        var p = applePairs[k] ?? ApplePair(seen: 0, delay: 2, misses: 0, at: 0)
        if miss { p.misses += 1 } else {
            p.seen = t; p.misses = 0
            if let d = delay { p.delay = 0.5 * p.delay + 0.5 * max(0, min(d, 30)) }
        }
        p.at = t
        applePairs[k] = p
        let ss = sessions.values.compactMap { $0.first }
        lock.unlock()
        let msg: [String: Any] = ["t": "apple_pairs", "pairs": [k: ["seen": p.seen, "delay": p.delay, "misses": p.misses, "at": p.at]]]
        for x in ss { try? x.sendJSON(msg) }
    }

    private func pairSeen(_ a: String, _ b: String, _ delay: Double) {
        guard a != b else { return }
        lock.lock(); let new = applePairs[pairKey(a, b)] == nil; lock.unlock()
        pairEvent(a, b, delay: delay)
        if new { log(["what": "apple sync", "peer": a, "note": "\(nameOf(a)) and \(nameOf(b)) share Apple's clipboard"]) }
    }

    /// Call with the lock held.
    private func pairActive(_ k: String) -> Bool {
        guard let p = applePairs[k] else { return false }
        return now() - p.seen <= Limits.appleFresh && p.misses < 2
    }

    /// Members Apple's clipboard links with this machine now, for the hover panel.
    func appleLinked() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return applePairs.keys.filter { pairActive($0) }.compactMap { k -> String? in
            let p = k.split(separator: "|").map(String.init)
            return p.contains(meId) ? (p[0] == meId ? p[1] : p[0]) : nil
        }
    }

    /// Which Macs get this copy from Apple's clipboard instead: [mid: the Mac it comes from]. Macs Apple has been seen
    /// linking lately form a set; one Mac in each set gets the copy (this one when it is in the set, else the one with
    /// the best connection) and the rest get a short note to expect it.
    private func applePlan(_ meta: [String: Any]) -> [String: String] {
        // December 2026: every Mac gets each copy directly; Apple's clipboard isn't counted on to carry one.
        guard appleShares, Limits.appleKinds.contains(strv(meta["kind"])) else { return [:] }
        lock.lock()
        var macs = members().map { strv($0["id"]) }.filter { osOf($0) == "mac" }
        lock.unlock()
        macs = macs.filter { route($0) != nil }
        if Engine.myOS == "mac" { macs.append(meId) }
        var parent: [String: String] = [:]
        for x in macs { parent[x] = x }
        func find(_ x: String) -> String { var y = x; while parent[y] != y { y = parent[y]! }; return y }
        lock.lock()
        for k in applePairs.keys where pairActive(k) {
            let p = k.split(separator: "|").map(String.init)
            if parent[p[0]] != nil && parent[p[1]] != nil { parent[find(p[0])] = find(p[1]) }
        }
        lock.unlock()
        var sets: [String: [String]] = [:]
        for x in macs { sets[find(x), default: []].append(x) }
        var out: [String: String] = [:]
        for group in sets.values where group.count >= 2 {
            let relay: String
            if group.contains(meId) { relay = meId } else {
                func rank(_ x: String) -> (Int, Double) {
                    let path = route(x) ?? ""
                    return (Limits.order(path), sessionFor(x, path)?.rttMs ?? 999)
                }
                relay = group.min { rank($0) < rank($1) }!
            }
            for x in group where x != relay && x != meId { out[x] = relay }
        }
        return out
    }

    private func sendExpect(_ mid: String, _ via: String, _ meta: [String: Any], _ data: Data) {
        guard let path = route(mid), let s = sessionFor(mid, path) else { return }
        let keys = Array(Set([strv(meta["sha256"])] + echoKeys(meta, data))).sorted()
        try? s.sendJSON(["t": "expect", "id": strv(meta["id"]), "ctr": intv(meta["ctr"]), "origin": strv(meta["origin"]),
                         "kind": strv(meta["kind"]), "keys": keys, "via": via])
    }

    /// A member says Apple's clipboard should bring this copy here: its marks are kept, so when it arrives it is
    /// recognised (not sent on as a new copy) and reported.
    private func gotExpect(_ s: Session, _ m: [String: Any]) {
        let keys = ((m["keys"] as? [Any]) ?? []).prefix(16).map { strv($0) }
        let t = Date()
        lock.lock()
        expects = expects.filter { t.timeIntervalSince($0.value.at) < 60 }
        expects[strv(m["id"])] = (keys, s.peerId, strv(m["via"]), t, intv(m["ctr"]), strv(m["origin"]))
        for k in keys { wrote[k] = now() }
        lock.unlock()
    }

    /// Apple's clipboard brought a copy here that ClipBridge knows: report it, and learn which Macs Apple links.
    private func appleBrought(_ keys: [String]) {
        let ks = Set(keys)
        lock.lock()
        let hit = expects.first { !ks.isDisjoint(with: $0.value.keys) }
        if let h = hit {
            expects.removeValue(forKey: h.key)
            let key = (h.value.ctr, h.value.origin)
            if key > applied { applied = key; bumpCtr(key.0) }
        }
        let src = keys.compactMap { appliedFrom[$0] }.first
        let otherMacs = members().map { strv($0["id"]) }.filter { osOf($0) == "mac" }
        let srcMac = src.map { osOf($0.0) == "mac" } ?? false
        let from = hit.flatMap { sessions[$0.value.from]?.first }
        lock.unlock()
        if let who = hit.map({ $0.value.origin }) ?? src.map({ $0.0 }) { clip?.cameFrom(nameOf(who)) }
        if let h = hit {
            try? from?.sendJSON(["t": "expect_ok", "id": h.key])
            pairSeen(h.value.via, meId, Date().timeIntervalSince(h.value.at))
            log(["what": "delivered by Apple", "peer": h.value.via, "note": "from \(nameOf(h.value.via))"])
        } else if let src = src, Date().timeIntervalSince(src.1) < 30 {
            // Which Mac did Apple bring it from? The one it was copied on, if that is a Mac; else, when this group has
            // only one other Mac, that one. (With more, copies made on a Mac teach it.)
            let via = srcMac ? src.0 : (otherMacs.count == 1 ? otherMacs[0] : nil)
            if let v = via, v != meId { pairSeen(v, meId, Date().timeIntervalSince(src.1)) }
        }
    }

    /// Waits for each Mac to say Apple's clipboard brought the copy; any that hasn't gets it directly.
    private func awaitApple(_ meta: [String: Any], _ data: Data, _ base: [String: Any], _ expected: [String: String], _ tr: Transfer) {
        let cid = strv(meta["id"]), t0 = Date()
        let relays = Set(expected.values)
        while relays.contains(where: { $0 != meId && tr.peers[$0]?.state == "active" }) && Date().timeIntervalSince(t0) < 60 {
            Thread.sleep(forTimeInterval: 0.1)
        }
        let start = Date()
        var waits: [String: Double] = [:]
        lock.lock()
        for (mid, via) in expected {
            let d = applePairs[pairKey(mid, via)]?.delay ?? 2
            let relayOK = via == meId || tr.peers[via]?.state == "done"
            waits[mid] = relayOK ? min(8, max(2, 2 * d + 0.5)) : 0
        }
        lock.unlock()
        var pending = expected
        while !pending.isEmpty {
            lock.lock(); let got = appleOK[cid] ?? []; lock.unlock()
            for mid in pending.keys where got.contains(mid) {
                pending.removeValue(forKey: mid)
                log(base.merging(["what": "sent", "peer": mid, "note": "delivered by Apple from \(nameOf(expected[mid] ?? ""))"]) { _, b in b })
            }
            for (mid, via) in pending where Date().timeIntervalSince(start) >= (waits[mid] ?? 0) {
                pending.removeValue(forKey: mid)
                let why: String
                if via != meId && tr.peers[via]?.state != "done" { why = "\(nameOf(via)) didn't get it" } else {
                    why = "Apple's clipboard missed it"
                    pairEvent(mid, via, miss: true)
                }
                var ok = false
                if let path = route(mid), let s = sessionFor(mid, path), let fp = forPath(meta, data, path) {
                    tr.peers[mid] = PeerState(path: path, size: fp.1.count)
                    sendToSession(s, fp.0, fp.1, tr)
                    ok = tr.peers[mid]?.state == "done"
                }
                log(base.merging(["what": ok ? "sent" : "failed", "peer": mid, "note": "\(why): sent directly"]) { _, b in b })
            }
            if !pending.isEmpty { Thread.sleep(forTimeInterval: 0.1) }
        }
        lock.lock(); appleOK.removeValue(forKey: cid); lock.unlock()
    }

    // MARK: 0.4.15/0.4.16: files sent when pasted, resumable
    private var sideLoaded = false

    private func sideURL(_ name: String) -> URL { store.dir.appendingPathComponent(name) }

    /// Offers made here, and files received lately, survive a restart for their 15 minutes. Call with the lock held.
    private func loadSide() {
        if sideLoaded { return }
        sideLoaded = true
        if let d = try? Data(contentsOf: sideURL("offers.json")), let o = try? jsonDict(d) {
            for (k, v) in o { if let x = v as? [String: Any], let off = Offer.from(x) { offers[k] = off } }
        }
        if let d = try? Data(contentsOf: sideURL("recent.json")), let a = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] {
            recent = a
        }
        pruneOffers()
    }

    /// Call with the lock held.
    private func pruneOffers() {
        offers = offers.filter { $0.value.alive }
        recent = recent.filter { now() - (($0["at"] as? Double) ?? 0) <= Limits.offerWindow && FileManager.default.fileExists(atPath: strv($0["path"])) }
        saveSide()
    }

    /// Call with the lock held.
    private func saveSide() {
        try? jsonData(offers.mapValues { $0.json }).write(to: sideURL("offers.json"), options: .atomic)
        try? jsonData(recent).write(to: sideURL("recent.json"), options: .atomic)
    }

    /// A member pasted files this machine offered: send what it still needs, from where it stopped. Each file is
    /// checked against what was copied; a changed one is skipped, the rest still go.
    private func serveFetch(_ s: Session, _ m: [String: Any]) {
        let oid = strv(m["id"]), fid = strv(m["fid"])
        guard fid.count == 16 else { return }
        func refuse(_ note: String) {
            try? s.sendJSON(["t": "fcancel", "fid": fid, "note": note])
            log(["what": "fetch refused", "src": s.kind, "peer": s.peerId, "note": note])
        }
        lock.lock(); loadSide(); let off = offers[oid]; lock.unlock()
        if s.kind != "network" { refuse("files are only sent over the network"); return }
        guard let o = off, o.alive else { refuse("that copy is no longer available"); return }
        var need: [(Int, Int, String?)] = []
        if let list = m["need"] as? [[Any]] {
            for n in list where n.count >= 2 { need.append((intv(n[0]), intv(n[1]), n.count > 2 ? n[2] as? String : nil)) }
        } else {
            need = o.files.indices.map { ($0, 0, nil) }
        }
        need = need.filter { $0.0 >= 0 && $0.0 < o.files.count }
        lock.lock(); o.last = Date(); saveSide(); lock.unlock()
        let left = need.reduce(0) { $0 + max(0, o.files[$1.0].size - $1.1) }
        let tr = Transfer(id: fid, direction: "send", meta: ["kind": "files", "size": left, "lines": need.count, "count": need.count])
        let peer = PeerState(path: s.kind)
        tr.peers[s.peerId] = peer
        lock.lock(); transfers[fid] = tr; serving[fid] = tr; lock.unlock()
        ui?.transfer(tr)
        let act = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .userInitiated], reason: "ClipBridge is sending files")
        defer { ProcessInfo.processInfo.endActivity(act) }
        var note: String?, skipped = 0, lastSave = Date()
        let tid = C.unhex(fid)
        do {
            try s.sendJSON(["t": "fstart", "fid": fid])
            for (i, off, want) in need {
                if tr.cancelled { note = "cancelled"; break }
                let f = o.files[i]
                let v = try? f.url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                let mt = v?.contentModificationDate.map { Int($0.timeIntervalSince1970 * 1000) } ?? -1
                var h: StreamHash? = off > 0 ? fileHash(f.url, off) : StreamHash()
                if v?.fileSize != f.size || mt != f.mtime || off < 0 || off > f.size || h == nil || (off > 0 && h?.hex() != want) {
                    skipped += 1
                    try s.sendJSON(["t": "fskip", "fid": fid, "i": i, "note": "\(f.name) changed after it was copied"])
                    continue
                }
                if off == f.size && f.size > 0 { try s.sendJSON(["t": "fsame", "fid": fid, "i": i]); continue }
                guard let r = try? FileHandle(forReadingFrom: f.url) else {
                    skipped += 1
                    try s.sendJSON(["t": "fskip", "fid": fid, "i": i, "note": "\(f.name) could not be read"])
                    continue
                }
                defer { try? r.close() }
                try s.sendJSON(["t": "ffile", "fid": fid, "i": i, "off": off])
                try r.seek(toOffset: UInt64(off))
                var at = off, short = false
                while at < f.size && !tr.cancelled {
                    guard let d = try r.read(upToCount: min(Limits.fetchChunk, f.size - at)), !d.isEmpty else { short = true; break }
                    try s.sendChunk(tid, d)
                    h?.update(d)
                    at += d.count
                    peer.done += d.count
                    tr.sample()
                    ui?.transfer(tr)
                    if Date().timeIntervalSince(lastSave) > 60 { lastSave = Date(); lock.lock(); o.last = lastSave; saveSide(); lock.unlock() }
                }
                if tr.cancelled { note = "cancelled"; break }
                if short {
                    skipped += 1
                    try s.sendJSON(["t": "fskip", "fid": fid, "i": i, "note": "\(f.name) changed after it was copied"])
                    continue
                }
                try s.sendJSON(["t": "fdone", "fid": fid, "i": i, "sha256": h?.hex() ?? ""])
            }
            if let n = note { try s.sendJSON(["t": "fcancel", "fid": fid, "note": n]) } else { try s.sendJSON(["t": "fend", "fid": fid]) }
        } catch {
            if note == nil { note = "could not send: \(error)" }
        }
        lock.lock(); o.last = Date(); saveSide(); serving.removeValue(forKey: fid); lock.unlock()
        tr.finished = now()
        tr.state = tr.cancelled ? "cancelled" : (note != nil ? "failed" : "done")
        peer.state = tr.state
        tr.sample()
        ui?.transfer(tr)
        let dur = (tr.finished ?? now()) - tr.started
        var line: [String: Any] = ["what": note == nil ? "files sent" : "files not sent", "src": s.kind, "peer": s.peerId,
                                   "size": peer.done, "files": need.count, "secs": (dur * 1000).rounded() / 1000,
                                   "rate": dur > 0 ? Int(Double(peer.done) / dur) : 0]
        if skipped > 0 { line["skipped"] = skipped }
        if let n = note { line["note"] = n }
        log(line)
        if note == nil { setLastCopy(["kind": "files", "size": peer.done, "lines": need.count], "sent", [s.peerId], [s.kind], tr) }
    }

    /// A file received lately with the same name, size and date: its path and the bytes we have.
    private func reuse(_ f: ManifestFile) -> (URL, Int)? {
        lock.lock(); defer { lock.unlock() }
        loadSide()
        for e in recent.reversed() where strv(e["rel"]) == f.name && intv(e["size"]) == f.size && intv(e["mtime"]) == f.mtime {
            let p = strv(e["path"])
            if let sz = (try? FileManager.default.attributesOfItem(atPath: p))?[.size] as? Int { return (URL(fileURLWithPath: p), min(sz, f.size)) }
        }
        return nil
    }

    private func remember(_ f: ManifestFile, _ u: URL) {
        lock.lock(); defer { lock.unlock() }
        recent.removeAll { strv($0["path"]) == u.path }
        recent.append(["rel": f.name, "size": f.size, "mtime": f.mtime, "path": u.path, "at": now()])
        if recent.count > 5000 { recent.removeFirst(recent.count - 5000) }
    }

    /// Fetches offered files from the machine that copied them into the folder `dest` (empty), under their exact
    /// names; anything the disk refuses goes into a .zip in its place. Interruptions are retried, resuming where they
    /// stopped, for up to 15 minutes without progress. Blocks until done. Returns the top-level files and folders,
    /// or nil and why not. `only`: just that file, for the preview; it shows no transfer.
    func fetchOffer(_ meta: [String: Any], _ manifest: Data, into dest: URL,
                    only: Int? = nil, started: ((Transfer) -> Void)? = nil) -> (urls: [URL]?, note: String?) {
        guard let man = parseManifest(manifest) else { return (nil, "the list of files could not be read") }
        let origin = strv(meta["origin"])
        let total = man.files.reduce(0) { $0 + $1.size }
        let xid = C.hex(C.random(8))
        let tr = Transfer(id: xid, direction: "recv", meta: ["kind": "files", "size": total, "lines": man.files.count, "count": man.files.count])
        let peer = PeerState(path: "network")
        tr.peers[origin] = peer
        let pl: Placer
        do { pl = try Placer(dest) } catch { return (nil, "could not write the files: \(error)") }
        if only == nil { for d in man.dirs { pl.addDir(d) } }
        let job = FetchJob(files: man.files, pl: pl, tr: tr, origin: origin)
        var reused = 0
        for (i, f) in man.files.enumerated() {
            guard let got = reuse(f) else { continue }
            do {
                do { try FileManager.default.linkItem(at: got.0, to: pl.staging(i)) } catch { try FileManager.default.copyItem(at: got.0, to: pl.staging(i)) }
                job.have[i] = got.1
                reused += got.1
            } catch {}
        }
        peer.done = job.have.reduce(0, +)
        if let o = only { for i in job.files.indices where i != o { job.state[i] = "left" } }
        lock.lock(); jobs[xid] = job; if only == nil { transfers[xid] = tr }; lock.unlock()
        ui?.transfer(tr)
        started?(tr)
        let act = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .userInitiated], reason: "ClipBridge is receiving files")
        defer { ProcessInfo.processInfo.endActivity(act) }
        var note: String?, attempts = 0
        while job.todo {
            if tr.cancelled { note = "cancelled here"; break }
            if Date().timeIntervalSince(job.last) > Limits.offerWindow { note = "nothing arrived for \(Int(Limits.offerWindow / 60)) minutes"; break }
            guard let s = sessionFor(origin, "network") else {
                peer.note = "waiting for \(nameOf(origin)), canceled in \(max(1, Int((Limits.offerWindow - Date().timeIntervalSince(job.last)) / 60) + 1)) min"
                ui?.transfer(tr)
                Thread.sleep(forTimeInterval: 1)
                continue
            }
            let needed = job.files.indices.filter { job.state[$0] == "todo" }.reduce(0) { $0 + job.files[$1].size - job.have[$1] }
            if let free = (try? dest.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage,
               free < Int64(needed) + 64 * 1024 * 1024 {
                peer.note = "paused: not enough room on this disk for \(human(Double(needed)))"
                ui?.transfer(tr)
                Thread.sleep(forTimeInterval: 5)
                continue
            }
            attempts += 1
            peer.note = attempts > 1 ? "reconnected, resuming" : nil
            let fid = C.hex(C.random(8))
            var need: [[Any]] = []
            for i in job.files.indices where job.state[i] == "todo" {
                var h: StreamHash?
                if job.have[i] > 0 { h = fileHash(pl.staging(i), job.have[i]); if h == nil { job.have[i] = 0 } }
                need.append([i, job.have[i], h.map { $0.hex() as Any } ?? NSNull()])
            }
            let a = Attempt(session: s, job: job)
            lock.lock(); fetches[fid] = a; lock.unlock()
            do {
                try s.sendJSON(["t": "fetch", "id": strv(meta["id"]), "fid": fid, "need": need])
                while a.ev.wait(timeout: .now() + 0.5) == .timedOut {
                    lock.lock()
                    let alive = (sessions[origin] ?? []).contains { $0 === s }
                    let quiet = Date().timeIntervalSince(a.last)
                    lock.unlock()
                    if tr.cancelled { try? s.sendJSON(["t": "fcancel", "fid": fid]); break }
                    if !alive { a.end = "connection lost"; break }
                    if quiet > Limits.fetchStall {
                        try? s.sendJSON(["t": "fcancel", "fid": fid])
                        a.end = "nothing arrived for \(Int(Limits.fetchStall)) s"
                        break
                    }
                }
            } catch {
                a.end = "\(error)"
            }
            lock.lock(); fetches.removeValue(forKey: fid); lock.unlock()
            job.lock.lock(); if let c = a.cur { try? c.1.close(); a.cur = nil }; job.lock.unlock()
            if let end = a.end, end != "ok", job.todo {
                if end.contains("no longer available") || end.contains("only sent over the network") { note = end; break }
                peer.note = "interrupted (\(end)), reconnecting"
                ui?.transfer(tr)
                log(["what": "fetch interrupted", "peer": origin, "note": end, "done": job.have.reduce(0, +), "size": total])
                Thread.sleep(forTimeInterval: 1)
            }
        }
        lock.lock(); jobs.removeValue(forKey: xid); lock.unlock()
        let tops = pl.close()
        let done = job.files.indices.filter { job.state[$0] == "done" }
        let skipped = job.files.indices.filter { job.state[$0] == "skip" }.map { "\(job.files[$0].name): \(job.notes[$0] ?? "skipped")" }
        for i in job.files.indices {             // what is here now can be used again if the same files come again
            let f = job.files[i]
            if job.state[i] == "left" { continue }
            let u: URL? = job.state[i] == "todo" ? pl.staging(i)
                : (pl.created.contains(f.name) ? f.name.split(separator: "/").reduce(dest) { $0.appendingPathComponent(String($1)) } : nil)
            if let u = u, FileManager.default.fileExists(atPath: u.path), job.state[i] == "done" || job.have[i] > 0 { remember(f, u) }
        }
        lock.lock(); pruneOffers(); lock.unlock()
        let ok = note == nil && (!done.isEmpty || man.files.isEmpty)
        tr.finished = now()
        tr.state = ok ? "done" : (tr.cancelled ? "cancelled" : "failed")
        peer.state = tr.state
        peer.note = nil
        tr.sample()
        ui?.transfer(tr)
        let got = done.reduce(0) { $0 + job.files[$1].size }
        let dur = (tr.finished ?? now()) - tr.started
        var line: [String: Any] = ["what": only != nil ? "picture fetched to show" : ok ? "files fetched" : "fetch failed", "src": "network", "peer": origin, "size": got,
                                   "files": done.count, "secs": (dur * 1000).rounded() / 1000, "rate": dur > 0 ? Int(Double(got) / dur) : 0]
        if let n = note { line["note"] = n }
        if reused > 0 { line["reused"] = reused }
        if attempts > 1 { line["attempts"] = attempts }
        if !skipped.isEmpty { line["skipped"] = skipped.joined(separator: "; ") }
        if !pl.zipped.isEmpty { line["zipped"] = pl.zipped.map { "\($0.0) -> \($0.1.lastPathComponent)" }.joined(separator: "; ") }
        log(line)
        guard ok else { return (nil, note ?? "nothing arrived") }
        if only != nil { return (tops, nil) }
        setLastCopy(["kind": "files", "size": got, "lines": done.count], "received", [origin], ["network"], tr)
        return (tops, nil)
    }

    /// Messages of a fetch attempt running here.
    private func fetchMsg(_ s: Session, _ t: String, _ m: [String: Any]) {
        lock.lock(); let a = fetches[strv(m["fid"])]; lock.unlock()
        guard let a = a, a.session === s else { return }
        let job = a.job, pl = job.pl
        a.last = Date()
        if t == "fend" { a.end = "ok"; a.ev.signal(); return }
        if t == "fcancel" { a.end = strv(m["note"]).isEmpty ? "cancelled on the other machine" : strv(m["note"]); a.ev.signal(); return }
        if t == "fstart" { return }
        let i = intv(m["i"])
        job.lock.lock()
        guard i >= 0 && i < job.files.count && job.state[i] == "todo" else { job.lock.unlock(); return }
        let f = job.files[i]
        if let c = a.cur { try? c.1.close(); a.cur = nil }
        var endNow = false
        switch t {
        case "ffile":
            let off = intv(m["off"])
            if off != job.have[i] { if off != 0 { endNow = true; break }; job.have[i] = 0 }
            let u = pl.staging(i)
            if off == 0 { FileManager.default.createFile(atPath: u.path, contents: nil) }
            if let fh = try? FileHandle(forWritingTo: u) {
                try? fh.truncate(atOffset: UInt64(off))
                try? fh.seek(toOffset: UInt64(off))
                a.cur = (i, fh)
            } else { endNow = true }
        case "fdone", "fsame":
            var ok = job.have[i] == f.size
            if ok && f.size == 0 { FileManager.default.createFile(atPath: pl.staging(i).path, contents: nil) }
            if ok && t == "fdone" { ok = fileHash(pl.staging(i), f.size)?.hex() == strv(m["sha256"]) }
            if ok {
                job.state[i] = "done"
                do { try pl.addFile(f.name, temp: pl.staging(i), mtime: f.mtime) } catch { job.state[i] = "skip"; job.notes[i] = "could not be written: \(error)" }
            } else {
                job.tries[i] += 1
                job.have[i] = 0
                if job.tries[i] >= 2 { job.state[i] = "skip"; job.notes[i] = "did not arrive whole" }
            }
        case "fskip":
            job.state[i] = "skip"
            job.notes[i] = strv(m["note"]).isEmpty ? "skipped" : strv(m["note"])
            job.have[i] = 0
            try? FileManager.default.removeItem(at: pl.staging(i))
        default: break
        }
        job.last = Date()
        let sum = job.have.reduce(0, +)
        job.lock.unlock()
        if endNow { a.end = "out of step"; a.ev.signal(); return }
        job.tr.peers[job.origin]?.done = sum
        ui?.transfer(job.tr)
    }

    private func fetchChunk(_ a: Attempt, _ data: Data) {
        let job = a.job
        job.lock.lock()
        guard let c = a.cur else { job.lock.unlock(); return }
        let i = c.0
        if job.have[i] + data.count > job.files[i].size {
            job.lock.unlock()
            a.end = "more arrived than was offered"; a.ev.signal(); return
        }
        do { try c.1.write(contentsOf: data) } catch {
            job.lock.unlock()
            a.end = "could not write: \(error)"; a.ev.signal(); return
        }
        job.have[i] += data.count
        a.last = Date(); job.last = a.last
        let sum = job.have.reduce(0, +)
        job.lock.unlock()
        job.tr.peers[job.origin]?.done = sum
        job.tr.sample()
        ui?.transfer(job.tr)
    }

    /// Whether a file or folder of this name was part of a copy sent or received here within the keep time.
    func recentlyHandledFile(_ name: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return wrote["fname:" + name].map { now() - $0 <= keepSeconds } ?? false
    }

    func cancelTransfer(_ tid: String) {
        lock.lock(); let tr = transfers[tid]; let r = recvs[tid]; let streaming = jobs[tid] != nil || serving[tid] != nil; lock.unlock()
        guard let t = tr, t.state == "active" else { return }
        if streaming { t.cancelled = true; return }
        if t.direction == "send" {
            t.cancelled = true
        } else if let r = r {
            try? r.session.sendJSON(["t": "cancel", "id": tid])
            failRecv(tid, note: "cancelled here", state: "cancelled")
        }
    }

    /// Measures a Bluetooth link's speed with one padded message.
    func probe(_ s: Session, size: Int = 8192) {
        let n = C.hex(C.random(4))
        s.probe = (n, Date(), size)
        try? s.sendJSON(["t": "probe", "n": n, "pad": String(repeating: "0", count: size)])
    }

    // MARK: status for the shell
    /// The clipboard watcher: a received copy was not put on the clipboard, and why.
    func notWritten(_ why: String) {
        log(["what": "note", "note": why])
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {       // after apply() has noted the copy
            if self.lastCopy?.direction == "received" { self.lastCopy?.note = "not kept: something was copied here" }
        }
    }

    private func setLastCopy(_ meta: [String: Any], _ direction: String, _ peers: [String], _ paths: [String], _ tr: Transfer?) {
        let secs = tr.flatMap { t in t.finished.map { $0 - t.started } } ?? 0
        lastCopy = LastCopy(at: now(), direction: direction, peers: peers, paths: Array(Set(paths)).sorted(),
                            kind: strv(meta["kind"]), size: intv(meta["size"]), chars: intv(meta["chars"]),
                            words: intv(meta["words"]), lines: intv(meta["lines"]), secs: secs, rate: tr?.avgRate() ?? 0,
                            mime: strv(meta["mime"]), width: intv(meta["width"]), height: intv(meta["height"]),
                            total: intv(meta["total"]))
        ui?.stateChanged()
    }

    func activeTransfer() -> Transfer? {
        lock.lock(); defer { lock.unlock() }
        return transfers.values.filter { $0.state == "active" }.max { $0.started < $1.started }
    }

    /// Each member and its live links, for the hover panel.
    func linkInfo() -> [(id: String, name: String, os: String?, links: [Session])] {
        let ms = members()
        lock.lock(); defer { lock.unlock() }
        return ms.map { m in
            let id = strv(m["id"])
            return (id, strv(m["name"]), peerOS[id], (sessions[id] ?? []).sorted { Limits.order($0.kind) < Limits.order($1.kind) })
        }
    }

    func recentTransfers() -> [Transfer] { lock.lock(); defer { lock.unlock() }; return Array(transfers.values) }

    /// "off" | "paused" | "alone" (no member reachable) | "ready"
    func status() -> String {
        if !store.bool("enabled") || group == nil { return "off" }
        if store.bool("paused") { return "paused" }
        return members().contains { route(strv($0["id"])) != nil } ? "ready" : "alone"
    }

    func nameOf(_ mid: String) -> String {
        if let g = group, let m = gMembers(g)[mid] { return strv(m["name"]) }
        return String(mid.prefix(8))
    }

    static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS"
        return f
    }()

    func log(_ fields: [String: Any]) {
        var line: [String: Any] = ["time": Engine.stamp.string(from: Date()), "machine": strv(me["name"])]
        line.merge(fields) { _, b in b }
        if let h = line["sha"] as? String, !h.isEmpty { line["sha"] = String(keyed("log:" + h).prefix(12)) }   // a short text could be guessed from the plain one
        if let p = line["peer"] as? String { line["peer_name"] = nameOf(p) }
        lock.lock()
        logLines.append(line)
        if logLines.count > 5000 { logLines.removeFirst(1000) }
        lock.unlock()
        if let url = logURL, let d = try? JSONSerialization.data(withJSONObject: line) {
            // In one piece and always at the end: two threads logging at once used to write over each other's lines.
            let fd = Darwin.open(url.path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
            if fd >= 0 {
                (d + Data("\n".utf8)).withUnsafeBytes { _ = Darwin.write(fd, $0.baseAddress, $0.count) }
                Darwin.close(fd)
            }
        }
        ui?.log(line)
    }

    func logSnapshot() -> [[String: Any]] { lock.lock(); defer { lock.unlock() }; return logLines }

    #if targetEnvironment(simulator)
    /// For the iPhone's tests: time passes, so the copy held here gets older.
    func age(_ secs: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        guard var l = latest else { return }
        l.meta["ts"] = intv(l.meta["ts"]) - Int(secs * 1000)
        l.at -= secs
        latest = l
        latestMore.seen -= secs
    }
    #endif
}

/// How fast a Bluetooth link is running, from the round trip of a small message (about one connection interval:
/// 18 ms at 15 ms and 63-70 ms at 60 ms in tests). The same on every system.
func bleGrade(_ pingMs: Double) -> String { pingMs < 30 ? "fast" : pingMs <= 50 ? "ok" : "slow" }

// MARK: December 2026: one copy goes round once (PROTOCOL.md section 9a)
extension Engine {
    /// A mark made with the group's secret: outside the group it means nothing and can't be tested against guesses.
    func keyed(_ mark: String) -> String {
        String(C.hex(C.hmac256(groupSecret() ?? Data("no group".utf8), Data(mark.utf8))).prefix(32))
    }

    /// A computer sees when its clipboard changes; a phone doesn't, so there the same copy again counts for 2 minutes only.
    fileprivate var sameStillCounts: Bool {
        #if os(iOS)
        return now() - latestMore.seen < Engine.sameSeconds
        #else
        return true
        #endif
    }

    /// This is the newest copy now. Call with the lock held.
    /// 0.5.4: a picture from another machine that is the newest picture in other bytes, within 10 s of it: two machines
    /// were handed the same picture by another system (two Macs by Apple's clipboard) and both sent it. Counts only when
    /// the size is the same and both small grey versions are there and alike. Lock held.
    fileprivate func twin(_ meta: [String: Any], _ data: Data) -> Bool {
        guard let l = latest, strv(meta["kind"]) == "image", strv(l.meta["kind"]) == "image",
              strv(l.meta["origin"]) != strv(meta["origin"]), now() - l.at < Engine.looseSeconds,
              let was = latestMore.look, intv(meta["width"]) > 0,
              intv(meta["width"]) == intv(l.meta["width"]), intv(meta["height"]) == intv(l.meta["height"]),
              let look = pictureLook(data) else { return false }
        return looksAlike(look, was)
    }

    fileprivate func setLatest(_ meta: [String: Any], _ data: Data, source: String, look: [UInt8]?, wrote: Bool) {
        let t = now()
        let marks = copyMarks(meta, data)
        if latest != nil {
            for m in latestMore.marks.subtracting(marks) { replaced[m] = t }
            replaced = replaced.filter { t - $0.value < Engine.looseSeconds }
        }
        var lk = look
        if lk == nil && strv(meta["kind"]) == "image" { lk = pictureLook(data) }
        latest = (meta, data, t)
        also = []
        latestSource = source
        latestMore = LatestMore(seen: t, marks: marks, loose: Set(echoKeys(meta, data)), look: lk, wrote: wrote ? t : 0)
        otherHere = false
        undIn = nil                                         // whatever was coming here and broke off is behind this copy now
        if strv(meta["origin"]) != meId { und = nil }       // and so is a copy made here that didn't get everywhere
        if olderTold.id != strv(meta["id"]) { olderTold = ("", []) }    // the older copy members were told about isn't the newest any more
        copyIds[strv(meta["id"])] = t
        if copyIds.count > Engine.seenMax, let old = copyIds.min(by: { $0.value < $1.value }) { copyIds.removeValue(forKey: old.key) }
        let ts = intv(meta["ts"]) == 0 ? nowMs() : intv(meta["ts"])
        for m in marks { seenMarks[m] = ts }
        if seenMarks.count > Engine.seenMax * 3 {
            for (m, _) in seenMarks.sorted(by: { $0.value < $1.value }).prefix(seenMarks.count - Engine.seenMax * 3) { seenMarks.removeValue(forKey: m) }
        }
    }

    /// Whether this content is the newest copy. Exact marks always count; the looser ones (a picture's size and look,
    /// files' names) only where another system may have changed the bytes. Call with the lock held.
    fileprivate func sameCopy(_ meta: [String: Any], _ data: Data, _ look: [UInt8]?, loose: Bool, needLook: Bool) -> Bool {
        guard let l = latest else { return false }
        if !latestMore.marks.isDisjoint(with: copyMarks(meta, data)) { return true }
        let kind = strv(meta["kind"]), was = strv(l.meta["kind"]), files = ["files", "offer"]
        guard loose, kind == was || (files.contains(kind) && files.contains(was)) else { return false }
        if kind == "image" {
            guard intv(meta["width"]) > 0, intv(meta["width"]) == intv(l.meta["width"]), intv(meta["height"]) == intv(l.meta["height"]) else { return false }
            // a change made on this machine may be another picture of that size: then both small grey versions must be there
            guard let a = look, let b = latestMore.look else { return !needLook }
            return looksAlike(a, b)
        }
        return echoKeys(meta, data).contains { $0.hasPrefix("fname:") && latestMore.loose.contains($0) }
    }

    /// Why a clipboard change isn't a new copy, or nil when it is one. `newestOnly`: only the group's newest copy counts;
    /// an earlier one is taken for copied again (a phone's own clipboard when its app opens, December 29, 2026).
    fileprivate func notNew(_ meta: [String: Any], _ data: Data, _ look: [UInt8]?, _ source: String, _ auto: Bool, newestOnly: Bool = false) -> String? {
        let t = now(), marks = copyMarks(meta, data), mine = source == "this machine" && !auto
        var why: String?
        var again: [String: Any]?
        lock.lock()
        let ids = members().map { strv($0["id"]) }
        if let l = latest, t - latestMore.seen < Engine.sameSeconds,
           sameCopy(meta, data, look, loose: !mine || t - latestMore.wrote < Engine.looseSeconds, needLook: source == "this machine") {
            latestMore.seen = t
            why = "the newest copy again"
            let id = strv(l.meta["id"])
            if strv(l.meta["origin"]) == meId && mine {
                let ts = againTimes.id == id ? againTimes.at.filter { t - $0 < Engine.sameSeconds } : []
                if ts.count < Engine.againMax && t - max(ts.max() ?? 0, l.at) >= Engine.againGap {
                    againTimes = (id, ts + [t])
                    var m = l.meta
                    m["ts"] = nowMs()
                    latest = (m, l.data, t)
                    again = ["t": "again", "id": id, "ts": intv(m["ts"])]
                }
            }
        }
        // another system's sync delivered a copy that was replaced a moment ago, late
        let stale = mine ? Engine.staleSeconds : Engine.looseSeconds
        if why == nil, !newestOnly, marks.contains(where: { t - (replaced[$0] ?? 0) < stale }) { why = "an earlier copy coming round" }
        if why == nil && auto && !newestOnly {
            let ms = nowMs(), day = Int(Engine.seenSeconds * 1000)
            if marks.contains(where: { ms - (seenMarks[$0] ?? 0) < day || t - (seenRemote[keyed($0)] ?? 0) < Engine.seenSeconds }) {
                why = "an earlier copy coming round"
            }
        }
        lock.unlock()
        if let a = again {
            for mid in ids { if let p = route(mid), let s = sessionFor(mid, p) { try? s.sendJSON(a) } }
            clip?.again()
        }
        return why
    }

    /// For a shell that asks before it sends by itself (the phone): why this isn't a new copy, or nil when it is one.
    /// `round`: the clipboard says the content came from another device, so a copy the group has seen in the last day is
    /// one coming round. Without it only the group's newest copy counts: the phone's clipboard is taken for the last
    /// thing copied, and an earlier copy found there was copied again (PROTOCOL.md section 9a, Sending, rule 3).
    func knownCopy(kind: String, data: Data, summary: [String: Any] = [:], round: Bool = true) -> String? {
        var meta = summary
        meta["kind"] = kind
        meta["sha256"] = C.hex(C.sha256(data))
        return notNew(meta, data, kind == "image" ? pictureLook(data) : nil, "this machine", true, newestOnly: !round)
    }

    /// Copies made here by themselves, too many too fast: for a while they go out at most one a second, the newest one
    /// each time. Returns whether this one must wait.
    fileprivate func breaker() -> Bool {
        let t = now()
        var note: String?
        lock.lock()
        autoSent = autoSent.filter { t - $0 < Engine.burstSentSecs }
        if t >= slowedUntil && autoSent.count >= Engine.burstSent {
            slowedUntil = t + Engine.burstPause
            note = "ClipBridge slowed itself for \(Int(Engine.burstPause)) s: the clipboard here changed \(Engine.burstSent + 1) times in \(Int(Engine.burstSentSecs)) seconds"
        }
        let wait = t < slowedUntil && (autoSent.last.map { t - $0 < Engine.burstHold } ?? false)
        if !wait { autoSent.append(t) }
        lock.unlock()
        if let n = note {
            log(["what": "slowed", "note": n])
            ui?.stateChanged()
        }
        return wait
    }

    /// For the hover: whether the breaker is on now.
    var slowedItself: Bool { lock.lock(); defer { lock.unlock() }; return now() < slowedUntil }

    func resumeItself() {
        lock.lock(); slowedUntil = 0; autoSent = []; lock.unlock()
        ui?.stateChanged()
    }

    /// A copy the breaker made wait: only the newest waiting one goes, after a moment.
    fileprivate func holdOffer(_ f: @escaping () -> Void) {
        lock.lock(); let first = offerHeld == nil; offerHeld = f; offerHeldAt = applied; lock.unlock()
        guard first else { return }
        spawn {
            Thread.sleep(forTimeInterval: Engine.burstHold)
            self.lock.lock()
            let g = self.offerHeld
            self.offerHeld = nil
            let stale = self.offerHeldAt != self.applied
            self.lock.unlock()
            if g != nil && stale {          // a newer copy came from another machine meanwhile: this one is older
                self.log(["what": "not sent", "note": "it waited, and a newer copy arrived meanwhile"])
            } else {
                g?()
            }
        }
    }

    /// Too many copies from one machine in a moment: they are held, and only the last one is written. Call with the lock held.
    fileprivate func burst(_ key: (Int, String), _ meta: [String: Any], _ data: Data) -> Bool {
        let t = now()
        let ts = (recvTimes[key.1] ?? []).filter { t - $0 < Engine.burstRecvSecs } + [t]
        recvTimes[key.1] = ts
        guard ts.count > Engine.burstRecv else { return false }
        let first = held == nil
        held = (key, meta, data)
        guard first else { return true }
        log(["what": "held", "peer": key.1, "note": "more than \(Engine.burstRecv) copies in \(Int(Engine.burstRecvSecs)) s: only the last one is written"])
        spawn {
            Thread.sleep(forTimeInterval: Engine.burstHold)
            self.writeLock.lock()
            self.lock.lock()
            let h = self.held
            self.held = nil
            var ok = false
            if let h = h { ok = self.isNewest(h.key) && self.localPending == 0 }
            self.lock.unlock()
            if ok, let h = h { self.write(h.meta, h.data) }
            self.writeLock.unlock()
        }
        return true
    }

    /// This Mac's place among the Macs linked now, in a fixed order (by id): 0 speaks first.
    fileprivate func macPlace() -> Int {
        lock.lock()
        var macs = members().map { strv($0["id"]) }.filter { osOf($0) == "mac" }
        lock.unlock()
        macs = macs.filter { route($0) != nil } + [meId]
        return macs.sorted().firstIndex(of: meId) ?? 0
    }

    /// Whether a copy from the group goes on the clipboard for this device only, so Apple's own clipboard doesn't carry
    /// it on (section 9a). An iPhone or iPad: always. A Mac: when the copy was made on an Apple device (Apple has it
    /// already), when another Mac is the one that hands copies to Apple, or when that is switched off. One Mac, the first
    /// linked one in a fixed order, hands on copies from the other systems, so that an iPhone whose ClipBridge isn't open
    /// still gets them.
    func appleLocal(_ meta: [String: Any]) -> Bool {
        #if os(iOS)
        return true
        #else
        if (store.get("apple_pass") as? Bool) == false { return true }
        lock.lock(); let o = osOf(strv(meta["origin"])); lock.unlock()
        if o == "mac" || o == "ios" { return true }
        return macPlace() != 0
        #endif
    }

    /// The watcher found ClipBridge's own tag on a clipboard change it didn't make (another system's sync carried it
    /// here): true when it is a copy this group already has, and then there is nothing more to do.
    func clipboardTagged(_ id: String) -> Bool {
        lock.lock()
        let known = copyIds[id] != nil
        if known, let l = latest, strv(l.meta["id"]) == id { latestMore.seen = now() }
        lock.unlock()
        if known {
            finishLocal()
            log(["what": "the same copy again, not sent", "note": "it carries this group's tag"])
        }
        return known
    }

    /// A copy is announced whose bytes are this machine's newest copy already: it says so, and the body isn't sent.
    fileprivate func haveIt(_ s: Session, _ m: [String: Any]) -> Bool {
        lock.lock()
        guard let l = latest, !otherHere, sameStillCounts, !strv(m["sha256"]).isEmpty, strv(l.meta["sha256"]) == strv(m["sha256"]), beatsApplied(m),
              abs(nowMs() - intv(m["ts"])) <= Int(keepSeconds * 1000) else { lock.unlock(); return false }
        also.insert("\(applied.0) \(applied.1)")
        applied = (intv(m["ctr"]), strv(m["origin"]))
        bumpCtr(applied.0)
        var meta = m
        meta.removeValue(forKey: "t")
        latest = (meta, l.data, now())
        latestMore.seen = now()
        let ctr = applied.0
        lock.unlock()
        let id = strv(m["id"])
        try? s.sendJSON(["t": "ack", "id": id, "what": "dropped as repeat", "ctr": ctr])
        try? s.sendJSON(["t": "cancel", "id": id])
        log(["what": "dropped as repeat", "src": s.kind, "peer": s.peerId, "size": intv(m["size"]), "sha": String(strv(m["sha256"]).prefix(12)),
             "ctr": ctr, "kind": strv(m["kind"]), "note": "have it: not sent again"])
        clip?.again()
        return true
    }

    /// The machine that made the newest copy copied the same thing again: its 2 minutes start afresh here.
    fileprivate func gotAgain(_ s: Session, _ m: [String: Any]) {
        lock.lock()
        guard let l = latest, strv(l.meta["id"]) == strv(m["id"]), strv(l.meta["origin"]) == s.peerId else { lock.unlock(); return }
        var meta = l.meta
        meta["ts"] = nowMs()
        latest = (meta, l.data, now())
        latestMore.seen = now()
        lock.unlock()
        log(["what": "again", "peer": s.peerId, "note": "the same copy was made again: its time starts afresh"])
        clip?.again()
    }

    /// The marks of the last copies, for a member that was away: only copies made since it joined.
    fileprivate func sendSeen(_ s: Session) {
        lock.lock()
        let since = memberSince[s.peerId] ?? 0, ms = nowMs(), day = Int(Engine.seenSeconds * 1000)
        let marks = seenMarks.filter { $0.value > since && ms - $0.value < day }.keys.map { keyed($0) }
        lock.unlock()
        if !marks.isEmpty { try? s.sendJSON(["t": "seen", "marks": Array(marks.prefix(Engine.seenMax * 3))]) }
    }

    fileprivate func gotSeen(_ m: [String: Any]) {
        let t = now()
        lock.lock()
        for k in ((m["marks"] as? [String]) ?? []).prefix(Engine.seenMax * 3) where k.count <= 64 { seenRemote[k] = t }
        if seenRemote.count > 1000 {
            for (k, _) in seenRemote.sorted(by: { $0.value < $1.value }).prefix(500) { seenRemote.removeValue(forKey: k) }
        }
        lock.unlock()
    }
}

// MARK: December 2026: a copy older than 2 minutes, fetched by hand (PROTOCOL.md section 9b)
// Everything that happens by itself keeps its 2 minutes. A member that links later is only told that a copy exists
// (kind, size, which machine, when), never its content; the person there can press Get, and only then is it sent.

/// For the shells: an older copy another machine still holds and this one can fetch. `ts` in ms, `age` in seconds.
struct OlderOffer {
    let id: String, from: String, name: String, kind: String
    let size: Int, ts: Int
    let age: TimeInterval
}

extension Engine {
    fileprivate func olderNote(_ meta: [String: Any], get: Bool) -> [String: Any] {
        var note: [String: Any] = [:]
        for k in Engine.olderFields { if let v = meta[k] { note[k] = v } }
        note["t"] = "older"
        note["get"] = get
        return note
    }

    /// This machine's own newest copy is too old to be sent by itself: say that it exists, if it is still on the
    /// clipboard here, under an hour old, and was made after that member joined.
    fileprivate func tellOlder(_ s: Session, _ meta: [String: Any], fits: Bool) {
        let cid = strv(meta["id"]), ts = intv(meta["ts"])
        let age = Double(nowMs() - ts)
        lock.lock()
        let mine = strv(meta["origin"]) == meId && !otherHere
        let since = memberSince[s.peerId] ?? 0
        lock.unlock()
        if !mine || age >= Engine.olderMax * 1000 || ts <= since { return }
        let get = fits && Engine.olderKinds.contains(strv(meta["kind"]))
        try? s.sendJSON(olderNote(meta, get: get))
        guard get else { return }
        lock.lock()
        if olderTold.id != cid { olderTold = (cid, []) }
        olderTold.who.insert(s.peerId)
        lock.unlock()
        log(["what": "older copy", "peer": s.peerId, "src": s.kind, "size": intv(meta["size"]), "kind": strv(meta["kind"]),
             "note": "told that it can be fetched"])
    }

    /// The clipboard here moved on to something that isn't shared: the members told about the older copy are told it
    /// can't be fetched any more. Call without the lock.
    fileprivate func olderGone() {
        lock.lock()
        let told = olderTold
        olderTold = ("", [])
        lock.unlock()
        if told.id.isEmpty || told.who.isEmpty { return }
        spawn {
            for mid in told.who {
                guard let path = self.route(mid), let ses = self.sessionFor(mid, path) else { continue }
                try? ses.sendJSON(["t": "older", "id": told.id, "gone": true])
            }
        }
    }

    fileprivate func gotOlder(_ s: Session, _ m: [String: Any]) {
        let cid = strv(m["id"])
        if (m["gone"] as? Bool) == true {
            lock.lock()
            if let had = olderHeld[s.peerId], strv(had["id"]) == cid { olderHeld[s.peerId] = nil }
            olderAsked[cid] = nil
            lock.unlock()
            ui?.stateChanged()
            return
        }
        let ctr = intv(m["ctr"]), ts = intv(m["ts"]), size = intv(m["size"])
        let age = Double(nowMs() - ts)
        let kind = strv(m["kind"])
        lock.lock()
        bumpCtr(ctr)                                // its number counts even when the copy never comes
        var ok = (m["get"] as? Bool) == true && cid.count == 16 && strv(m["origin"]) == s.peerId
        if !Engine.olderKinds.contains(kind) { ok = false }
        if age < 0 || age >= Engine.olderMax * 1000 { ok = false }
        if size <= 0 || size > Limits.networkMax { ok = false }
        if let l = latest, strv(l.meta["id"]) == cid { ok = false }
        if ok {
            var note: [String: Any] = [:]
            for k in Engine.olderFields { if let v = m[k] { note[k] = v } }
            olderHeld[s.peerId] = note
        } else {
            olderHeld[s.peerId] = nil               // a newer copy there that can't be fetched: the one before it is gone
        }
        lock.unlock()
        if ok {
            log(["what": "older copy", "peer": s.peerId, "src": s.kind, "size": size, "kind": kind, "note": "can be fetched with Get"])
        }
        ui?.stateChanged()
    }

    /// For the shells: nil, or the newest older copy another machine still holds and this one can fetch. Not while
    /// this machine has a copy made after it, and only while that machine is linked.
    func olderOffer() -> OlderOffer? {
        lock.lock(); defer { lock.unlock() }
        let ms = nowMs()
        var latTs = 0
        if let l = latest { latTs = intv(l.meta["ts"]) }
        var best: OlderOffer?
        for (mid, o) in olderHeld {
            let ts = intv(o["ts"])
            if ts <= latTs || Double(ms - ts) >= Engine.olderMax * 1000 || sessions[mid] == nil { continue }
            if let b = best, b.ts >= ts { continue }
            best = OlderOffer(id: strv(o["id"]), from: mid, name: nameOf(mid), kind: strv(o["kind"]), size: intv(o["size"]),
                              ts: ts, age: max(0, Double(ms - ts) / 1000))
        }
        return best
    }

    /// Get was pressed: ask the machine that holds the older copy for it. Returns what to tell the person.
    /// It sends on a connection: not for the main thread.
    func getOlder() -> String {
        guard let o = olderOffer() else { return "That copy is no longer there." }
        guard let path = route(o.from), let ses = sessionFor(o.from, path) else { return "\(o.name) isn't connected now." }
        lock.lock(); olderAsked[o.id] = o.from; lock.unlock()
        log(["what": "get", "peer": o.from, "src": ses.kind, "size": o.size, "kind": o.kind, "note": "asked for an older copy"])
        try? ses.sendJSON(["t": "get", "id": o.id])
        return "Getting it from \(o.name)\u{2026}"
    }

    /// A member's person pressed Get for this machine's older copy: send it, if it is still the newest copy here, still
    /// on the clipboard and under an hour old. Otherwise say it has gone.
    fileprivate func serveGet(_ s: Session, _ m: [String: Any]) {
        let cid = strv(m["id"])
        lock.lock()
        let lat = latest
        var ok = false
        if let l = lat {
            ok = strv(l.meta["id"]) == cid && strv(l.meta["origin"]) == meId && !otherHere
            if Double(nowMs() - intv(l.meta["ts"])) >= Engine.olderMax * 1000 { ok = false }
            if !Engine.olderKinds.contains(strv(l.meta["kind"])) { ok = false }
            if store.bool("paused") || !store.bool("enabled") { ok = false }
        }
        lock.unlock()
        var fp: ([String: Any], Data)?
        if ok, let l = lat { fp = forPath(l.meta, l.data, s.kind) }
        guard let send = fp, send.1.count <= limitFor(s.peerId, s.kind) else {
            log(["what": "get refused", "peer": s.peerId, "src": s.kind, "note": ok ? "too big for this link" : "that copy is no longer here"])
            try? s.sendJSON(["t": "older", "id": cid, "gone": true])
            return
        }
        let pm = send.0, pd = send.1
        log(["what": "get", "peer": s.peerId, "src": s.kind, "size": pd.count, "kind": strv(pm["kind"]),
             "note": "sending an older copy that was asked for"])
        do {
            var start = pm
            start["t"] = "start"
            start["asked"] = true
            try s.sendJSON(start)
            let step = Limits.chunk(s.kind)
            let tid = C.unhex(strv(pm["id"]))
            var i = 0
            while i < pd.count {
                let end = min(pd.count, i + step)
                try s.sendChunk(tid, pd.subdata(in: i..<end))
                i = end
            }
            try s.sendJSON(["t": "end", "id": strv(pm["id"])])
        } catch {}
    }

    /// A copy the person here asked for with Get: it goes on the clipboard whatever its age and place in the order
    /// (they chose it). It becomes this machine's newest copy; the order's number only ever goes up.
    fileprivate func applyAsked(_ asked: [String: Any], _ data: Data, path: String, peer: String, tr: Transfer?) -> String {
        var meta = asked
        meta.removeValue(forKey: "asked")
        let key = (intv(meta["ctr"]), strv(meta["origin"]))
        let sha = strv(meta["sha256"])
        lock.lock()
        olderAsked[strv(meta["id"])] = nil
        olderHeld[peer] = nil
        if beatsApplied(meta) { applied = key }
        bumpCtr(key.0)
        setLatest(meta, data, source: path, look: nil, wrote: true)
        for k in echoKeys(meta, data) + [sha] { wrote[k] = now(); appliedFrom[k] = (key.1, Date()) }
        let pending = localPending > 0
        lock.unlock()
        // a copy just made on this machine is being taken in: it stays on the clipboard
        if !watchOnly && !pending {
            writeLock.lock()
            write(meta, data)
            writeLock.unlock()
        }
        setLastCopy(meta, "received", [peer], [path], tr)
        let dur = tr.flatMap { t in t.finished.map { $0 - t.started } } ?? 0
        log(["what": "applied", "src": path, "peer": peer, "size": data.count, "sha": String(sha.prefix(12)), "ctr": key.0,
             "secs": (dur * 1000).rounded() / 1000, "kind": strv(meta["kind"]), "note": "an older copy, fetched with Get"])
        return "applied"
    }
}
