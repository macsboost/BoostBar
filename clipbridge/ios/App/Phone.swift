// The iPhone around ClipBridge's core: it starts and stops with the screen, holds what other machines send, and
// remembers what it last saw on the clipboard. The core itself is the Mac's (clipbridge/mac/Sources/ClipBridge).
import CoreBluetooth
import ImageIO
import UIKit
import UserNotifications
import WidgetKit

/// A size in words. (The core uses it; each app around the core brings its own.)
func human(_ n: Double) -> String {
    if n < 1024 { return String(format: "%.0f bytes", n) }
    if n < 1024 * 1024 { return String(format: "%.1f KB", n / 1024) }
    return String(format: "%.1f MB", n / 1024 / 1024)
}

/// What a clipboard holds, as far as ClipBridge cares.
enum PhoneClip {
    case text(String)
    case picture(Data, mime: String, width: Int, height: Int)
    case files([URL])               // on this phone's disk, in a folder of ClipBridge's own
    case other(String)              // something this test app doesn't carry: says what
    case locked                     // something is there, and iOS doesn't let this app read it from the background
    case nothing

    /// Tells one content from another. The content itself is never kept.
    var key: String? {
        switch self {
        case .text(let s): return "t:" + C.hex(C.sha256(Data(s.utf8)))
        case .picture(let d, _, _, _): return "p:" + C.hex(C.sha256(d))
        case .files(let u): return "f:" + u.map { "\($0.lastPathComponent)/\(PhoneFiles.size([$0]))" }.sorted().joined(separator: ":")
        default: return nil
        }
    }
    /// A picture shrunk to 16 x 16 grays. The clipboard may hand a picture back as other bytes, and photos from one
    /// camera all have the same size in pixels, so neither its bytes nor its size tells whether it is the same picture.
    var look: Data? {
        guard case .picture(let d, _, _, _) = self, let s = CGImageSourceCreateWithData(d as CFData, nil),
              let i = CGImageSourceCreateThumbnailAtIndex(s, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: 128, kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary) else { return nil }
        var px = [UInt8](repeating: 0, count: 256)
        let ok = px.withUnsafeMutableBytes { b -> Bool in
            guard let c = CGContext(data: b.baseAddress, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 16,
                                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            c.interpolationQuality = .medium
            c.draw(i, in: CGRect(x: 0, y: 0, width: 16, height: 16))
            return true
        }
        return ok ? Data(px) : nil
    }

    static func alike(_ a: Data, _ b: Data) -> Bool {
        a.count == b.count && zip(a, b).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) } < 3 * a.count
    }

    var words: String {
        switch self {
        case .text(let s): return "text, \(s.count) characters"
        case .picture(let d, let m, let w, let h): return "picture, \(w) x \(h), \(m), \(d.count) bytes"
        case .files(let u): return "\(u.count) file\(u.count == 1 ? "" : "s"), \(sizeText(PhoneFiles.size(u)))"
        case .other(let s): return s
        case .locked: return "something iOS doesn't let the app read here"
        case .nothing: return "nothing"
        }
    }
}

/// A copy made on another machine, waiting to be used.
struct OtherCopy { let id: String, origin: String, from: String, at: TimeInterval, clip: PhoneClip }

final class Phone: NSObject, ObservableObject, EngineUI, ClipboardWriter, UNUserNotificationCenterDelegate {
    static let shared = Phone()

    let engine: Engine
    private var lan: Lan?
    private var ble: Ble?
    private let lock = NSRecursiveLock()
    private var incomingNow: OtherCopy?
    private var coming: (id: String, origin: String, ts: TimeInterval, from: String)?
    private var greeted = Set<String>()             // members whose hello has been taken in on a link that is up
    private var sends: [String: Transfer] = [:]
    private var busy = 0                            // actions running
    private(set) var inFront = false
    let launched = Date()

    @Published var lines: [String] = []             // the log, for the page
    @Published var lastResult = ""
    @Published var tick = 0                         // moves when members or links change
    @Published var arrived: CopyPreview?            // the last copy from another machine, shown for 2 minutes
    @Published var mine: CopyPreview?               // Dec 2026: what this phone read from its own clipboard to send, shown for 2 minutes
    @Published var heldUp = false                   // iOS asked "Allow Paste" before the last read (or refused it): the hint shows
    @Published var arrivals = 0
    @Published var offered: Offered?                // files a computer has for this phone, fetched when Get Files is pressed
    @Published var ready: (title: String, at: Date)?        // large files of this phone's, sent when pasted on a computer
    @Published var refused: Int?                    // the clipboard's change count the person said Don't Allow for
    /// Dec 29, 2026: a computer's copy that this phone's copy went across over: the card offers it with Get. `count` is the
    /// clipboard's change count then: the line goes when anything else is copied here.
    @Published var aside: (copy: OtherCopy, at: Date, count: Int)?
    var fromNotice = false                          // opened from "Copy from Office PC": that only gets
    var pairing = false                             // the pairing page is open
    var lastSent = false                            // opening the app just sent something
    var driven = false                              // the random person's test works the app: it says when it is opened

    static let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"

    override private init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("ClipBridge")
        if ProcessInfo.processInfo.arguments.contains("--fresh") {      // the tests start from nothing
            try? FileManager.default.removeItem(at: dir)
            for k in ["seenKey", "seenLook", "seenCount", "handled", "boot", "seenSent"] { UserDefaults.standard.removeObject(forKey: k) }
            Paperclip.clear()
        }
        engine = Engine(store: Store(dir: dir, name: UIDevice.current.name, platform: "ios"), clip: nil, ui: nil)
        super.init()
        engine.logURL = dir.appendingPathComponent("log.jsonl")
        trimLog(engine.logURL!)
        engine.clip = self
        engine.ui = self
        engine.onPeerUp = { [weak self] id in self?.lock.lock(); self?.greeted.insert(id); self?.lock.unlock() }
        engine.onPeerDown = { [weak self] id in self?.lock.lock(); self?.greeted.remove(id); let front = self?.inFront ?? false; self?.lock.unlock(); if front { self?.lookAround() } }
        UNUserNotificationCenter.current().delegate = self
        note("started", "ClipBridge \(Phone.version), iOS \(UIDevice.current.systemVersion), \(Phone.model)")
        takePaperclipLog()
        PhoneFiles.clean()
        // What was on the clipboard at the first start, or before the phone was restarted, isn't sent by opening the app.
        let boot = Phone.bootTime, last = kept.double(forKey: "boot")
        if abs(boot - last) > 60 { kept.set(boot, forKey: "boot"); countAsSeen() }
        if paired && CBManager.authorization == .allowedAlways { startBluetooth() }
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), nil, { _, _, _, _, _ in spawn { Phone.shared.lend() } }, Paperclip.sharingCall, nil, .deliverImmediately)
    }

    private var lent = false
    /// Send to ClipBridge, from the share sheet, is about to link as this phone. The app's own links rest until it is done.
    /// A transfer that is running is not let go of.
    private func lend() {
        guard Paperclip.sharing else { return }             // iOS tells a sleeping app late
        lock.lock()
        if lent { lock.unlock(); return }
        if engine.activeTransfer() != nil { lock.unlock(); Paperclip.kept?.set(now(), forKey: "moving"); return }
        lent = true
        let l = lan
        lock.unlock()
        note("lent", "the links rest while Send to ClipBridge sends")
        l?.stop()
        engine.dropLinks("Send to ClipBridge is sending")
        Paperclip.kept?.removeObject(forKey: "awake")
        while Paperclip.sharing { Thread.sleep(forTimeInterval: 0.3) }
        lock.lock(); lent = false; let on = inFront || busy > 0; lock.unlock()
        if on { wake("Send to ClipBridge is done"); Paperclip.kept?.set(now(), forKey: "awake"); lookAround() }
    }

    static var model: String {
        if let sim = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] { return sim + " simulator" }
        var u = utsname(); uname(&u)
        return withUnsafePointer(to: &u.machine) { $0.withMemoryRebound(to: CChar.self, capacity: 256) { String(cString: $0) } }
    }

    /// The name under the icon, which is also the one in Settings.
    static let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "ClipBridge"

    /// iOS has no question for this. 15 Pro (iPhone16,1 and 16,2), and every iPhone from the 16 on (iPhone17, and up).
    static let hasActionButton: Bool = {
        let n = model.replacingOccurrences(of: "iPhone", with: "").split(separator: " ")[0].split(separator: ",").compactMap { Int($0) }
        return model.hasPrefix("iPhone") && n.count == 2 && (n[0] >= 17 || (n[0] == 16 && n[1] <= 2))
    }()

    private func trimLog(_ u: URL) {
        let n = ((try? FileManager.default.attributesOfItem(atPath: u.path))?[.size] as? Int) ?? 0
        if n > 2_000_000 { try? FileManager.default.removeItem(at: u) }
    }

    private static var bootTime: TimeInterval {
        var t = timeval(), n = MemoryLayout<timeval>.size, mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        return sysctl(&mib, 2, &t, &n, nil, 0) == 0 ? TimeInterval(t.tv_sec) : 0
    }

    var paired: Bool { !engine.members().isEmpty }
    func note(_ what: String, _ text: String) { engine.log(["what": what, "note": text]) }

    /// Takes one machine out of the group: the machines linked now are told, and pass it on.
    func removeMachine(_ id: String) {
        let who = engine.nameOf(id)
        spawn { [self] in
            engine.removeMember(id)
            note("removed", who)
            if !paired { engine.leaveGroup() }      // nobody is left: the phone starts from nothing, as before its first pairing
            show("\(who) was removed.")
        }
    }

    /// Forgets every machine: the phone leaves the group. The others keep each other, and go on listing this phone until it
    /// is removed there. They aren't told to refuse it, so it can be paired again with any of them.
    func forgetAll() {
        spawn { [self] in
            engine.leaveGroup()
            engine.store.set("addrs", nil)
            if let i = incoming() { handled(i) }    // a copy still waiting from one of them
            DispatchQueue.main.async { self.aside = nil }
            note("forgot all", "the phone left the group")
            show("All machines were forgotten.")
            stateChanged()
        }
    }

    // MARK: with the screen
    /// Sockets open and the members called. Safe to call again.
    func wake(_ why: String) {
        lock.lock()
        if lent { lock.unlock(); return }               // it wakes when the share sheet is done
        if let l = lan { l.start() } else { lan = Lan(engine: engine) }
        lock.unlock()
        note("awake", why)
        engine.callMembers()
    }

    private var looking = false
    /// While the app is on screen and a machine isn't linked: its last address is called every 4 s, and the addresses
    /// around this phone are asked, first soon, then less and less often. `always` is the pairing page, where the machine
    /// isn't known yet.
    func lookAround(always: (() -> Bool)? = nil) {
        lock.lock()
        if looking && always == nil { lock.unlock(); return }
        if always == nil { looking = true }
        lock.unlock()
        spawn {
            defer { if always == nil { self.lock.lock(); self.looking = false; self.lock.unlock() } }
            // Bonjour first; the addresses around are asked only if that hasn't linked everyone soon
            var gap: TimeInterval = 10, next = now() + 2.5
            self.lock.lock(); let first = self.lan; self.lock.unlock()
            first?.lookFor()
            while true {
                Thread.sleep(forTimeInterval: 1)
                self.lock.lock(); let front = self.inFront, l = self.lan, lent = self.lent; self.lock.unlock()
                guard front, let l else { return }
                if lent { continue }
                l.lookFor()
                if let always {
                    if !always() { return }
                } else {
                    guard self.engine.members().contains(where: { !self.engine.hasSession(strv($0["id"])) }) else { return }
                    if Int(now()) % 4 == 0 { self.engine.callMembers() }
                }
                if always != nil && Int(now()) % 2 == 0 { l.askAgain() }
                if now() >= next { l.askAround(); next = now() + gap; if always == nil { gap = min(120, gap * 3) } }
            }
        }
    }

    private func rest(_ why: String) {
        lock.lock(); let stay = inFront || busy > 0; let l = lan; lock.unlock()
        if stay { return }
        l?.stop()
        engine.dropLinks(why)
        Paperclip.kept?.removeObject(forKey: "awake")
        tellPaperclip()
    }

    // MARK: the paperclip in Control Center
    private var told: Paperclip.Known?, toldGreen: Bool?

    /// Leaves it what it needs while this app sleeps, and has iOS draw it again when its color changes.
    func tellPaperclip() {
        let me = engine.store.me, addrs = (engine.store.get("addrs") as? [String: Any]) ?? [:]
        var k: Paperclip.Known?
        if paired, let secret = engine.groupSecret() {
            k = Paperclip.Known(me: strv(me["id"]), sign: engine.store.sign.raw, secret: secret, machines: engine.members().compactMap { m -> Paperclip.Known.Machine? in
                guard let pub = C.unb64(strv(m["sign_pub"])) else { return nil }
                let lan = ((addrs[strv(m["id"])] as? [String: Any])?["lan"] as? [String]) ?? []
                return .init(id: strv(m["id"]), name: strv(m["name"]), signPub: pub, addresses: Array(lan.filter { !$0.hasPrefix("[") }.prefix(3) + lan.filter { $0.hasPrefix("[") }.prefix(1)))
            })
            var g = engine.group ?? [:]
            g.removeValue(forKey: "ctr")            // it moves with every copy, and is kept apart
            let state: [String: Any] = ["group": g, "addrs": addrs, "name": strv(me["name"]), "added": intv(me["added"])]
            k?.agree = engine.store.agree.raw
            k?.state = (try? JSONSerialization.data(withJSONObject: state, options: [.sortedKeys])) ?? Data()
        }
        let n = engine.newest
        lock.lock(); defer { lock.unlock() }
        if k != told {
            if let e = Paperclip.save(k) { note("paperclip", "its copy of the pairing couldn't be kept: \(e)") } else { told = k }
        }
        let i = incoming()
        Paperclip.kept?.set(n.ctr, forKey: "ctr"); Paperclip.kept?.set(n.origin, forKey: "origin")
        Paperclip.kept?.set(kept.string(forKey: "handled"), forKey: "handled")
        var w: WaitingCopy?
        if let i { if case .other = i.clip {} else { w = WaitingCopy(id: i.id, origin: i.origin, from: i.from, at: i.at) } }
        Paperclip.waiting = w
        if busy == 0 && toldGreen != (w != nil) {
            toldGreen = w != nil
            if #available(iOS 18.0, *) { ControlCenter.shared.reloadControls(ofKind: Paperclip.kind) }
        }
    }

    private func takePaperclipLog() { for l in Paperclip.takeLog() { engine.log(l) } }

    private var beating = false
    /// While this app is awake the paperclip needn't ask the machines itself.
    private func beat() {
        Paperclip.kept?.set(now(), forKey: "awake")
        lock.lock(); let on = beating; beating = true; lock.unlock()
        if on { return }
        spawn {
            while true {
                Thread.sleep(forTimeInterval: 4)
                self.lock.lock(); let go = self.inFront || self.busy > 0; if !go { self.beating = false }; let lent = self.lent; self.lock.unlock()
                if !go { return }
                if !lent { Paperclip.kept?.set(now(), forKey: "awake") }
            }
        }
    }

    /// Green: the computer's copy, without asking and without reading the phone's clipboard, so iOS has nothing to ask
    /// either. White: Copy Across, which sends the phone's copy when it has a new one (the last copy wins).
    func paperclipTapped(green: Bool) async -> String {
        let route = "the paperclip, \(green ? "green" : "white")"
        var said: String
        if green {
            said = await background { self.fetch(route) }
        } else {
            var mine = PhoneClip.nothing            // unchanged since the last time: no need to read it
            if touched() { mine = await background { self.read(route) } }
            do {
                said = try await across(mine, route: route, putItself: true) { throw BothNew(from: $0) }.message
            } catch let b as BothNew {
                said = "\(b.from) has a new copy too. Tap the paperclip again to get it, or open \(Phone.appName) to choose."
            } catch { said = "Didn't work: \(error)" }
        }
        show(said)
        if !inFront { banner(Phone.appName, said) }
        return said
    }
    private struct BothNew: Error { let from: String }

    private func fetch(_ route: String) -> String {
        let t0 = Date()
        begin(route)
        defer { end() }
        guard paired else { return "Pair with a computer first, in \(Phone.appName)." }
        let n = freshLinks(patience)
        if n > 0 { waitForIncoming(15) }
        guard let i = incoming() else { return n > 0 ? "Nothing new to copy" : "None of your machines answered." }
        if case .other(let what) = i.clip { handled(i); return "\(i.from) copied \(what)." }
        let ok = put(i, route)
        note("paperclip", "got the copy from \(i.from): \(ok), in \(Int(Date().timeIntervalSince(t0) * 1000)) ms")
        return ok ? "From \(i.from)" : "iOS didn't let \(Phone.appName) write the clipboard."
    }

    func cameToFront() {
        lock.lock(); inFront = true; lock.unlock()
        beat()
        takePaperclipLog()
        if engine.activeTransfer() == nil { PhoneFiles.clean() }
        wake("the app is on screen")
        lookAround()
        if let i = incoming() { offer(i, "the app was opened") }    // arrived over Bluetooth while it was closed
        tellPaperclip()
        for (u, kind) in Shared.inbox() {           // large files from the share sheet, which can't stay open for them
            if kind == "files", let urls = try? FileManager.default.contentsOfDirectory(at: u, includingPropertiesForKeys: nil), !urls.isEmpty {
                Task { _ = await self.sendThis(.files(urls), route: "the share sheet"); }
            }
        }
    }

    func leftFront() {
        lock.lock(); inFront = false; lock.unlock()
        var task = UIBackgroundTaskIdentifier.invalid
        task = UIApplication.shared.beginBackgroundTask { UIApplication.shared.endBackgroundTask(task) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
            self.rest("the app left the screen")
            DispatchQueue.main.async { UIApplication.shared.endBackgroundTask(task) }
        }
    }

    func begin(_ why: String) { lock.lock(); busy += 1; lock.unlock(); beat(); wake(why) }
    func end() {
        lock.lock(); busy -= 1; lock.unlock()
        tellPaperclip()
        rest("the action is done")
    }

    /// Bluetooth helps where Wi-Fi keeps machines apart: pairing, text and pictures up to 4 MB. Nothing depends on it.
    var bluetoothOn: Bool { lock.lock(); defer { lock.unlock() }; return ble?.canAdvertise ?? false }

    /// How long a press waits for the first machine: Wi-Fi answers in well under a second or not at all, Bluetooth needs longer.
    var patience: TimeInterval { slowMachine ? 15 : bluetoothOn ? 10 : 5 }
    var slowMachine = false                         // set by the random person's test: GitHub's simulators can stand still

    func startBluetooth() {
        lock.lock(); defer { lock.unlock() }
        if ble == nil { ble = Ble(engine: engine) }
    }

    func allowNotices() { UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { ok, _ in self.note("notices", ok ? "allowed" : "not allowed") } }

    // MARK: what the clipboard last held
    private let kept = UserDefaults.standard

    /// Whether this is what ClipBridge last saw on, or put on, the clipboard.
    func isOld(_ c: PhoneClip) -> Bool {
        switch c {
        case .locked, .other: return !touched()                     // unread, but iOS does tell that it changed
        default: break
        }
        guard let k = c.key else { return true }                    // nothing to send
        // The same text copied once more is a new copy: the person wants it on the computers again. That is only sure
        // when this phone sent it last: a copy from a computer can be put here a second time by Apple's own clipboard,
        // or by a shortcut's Copy to Clipboard.
        if k == kept.string(forKey: "seenKey") { return !(kept.bool(forKey: "seenSent") && touched()) }
        if let a = c.look, let b = kept.data(forKey: "seenLook") { return PhoneClip.alike(a, b) }
        return false
    }

    /// The same content on both sides: Apple's Universal Clipboard brought a Mac's copy here, or took this phone's to a
    /// Mac whose ClipBridge passed it on. There is nothing to ask and nothing to move.
    func same(_ a: PhoneClip, _ b: PhoneClip) -> Bool {
        if let x = a.key, x == b.key { return true }
        if let x = a.look, let y = b.look { return PhoneClip.alike(x, y) }
        return false
    }

    /// Whether the clipboard's content came from another Apple device. (Known from the Mac; whether an iPhone says so too
    /// is one of the things this test app logs.)
    var fromApple: Bool { onMain { UIPasteboard.general.types.contains("com.apple.is-remote-clipboard") } }

    /// `sent`: this phone sent it, and nothing but the person writes the clipboard next.
    func seen(_ c: PhoneClip, sent: Bool = false) {
        guard let k = c.key else { return }
        kept.set(sent, forKey: "seenSent")
        kept.set(k, forKey: "seenKey"); kept.set(c.look, forKey: "seenLook")
        kept.set(onMain { UIPasteboard.general.changeCount }, forKey: "seenCount")
    }

    /// Whatever is on the clipboard now doesn't count as new for opening the app. (Copy Across still sends it.)
    func countAsSeen() { kept.set(onMain { UIPasteboard.general.changeCount }, forKey: "seenCount") }

    /// The kind of thing copied on the phone and not sent yet. iOS tells this without a question.
    var newKind: String? {
        guard touched() else { return nil }
        let pb = UIPasteboard.general
        return pb.hasImages ? (pb.numberOfItems > 1 ? "pictures" : "a new picture") : pb.hasURLs && !pb.hasStrings ? "a new link" : pb.hasStrings ? "new text" : "something new"
    }

    var sendsOnOpening: Bool {
        get { kept.object(forKey: "sendOnOpening") as? Bool ?? true }
        set { kept.set(newValue, forKey: "sendOnOpening") }
    }

    /// Whether opening the app has something of the phone's to send.
    func openingSends() -> Bool {
        lock.lock(); let ok = inFront && busy == 0; lock.unlock()
        return ok && paired && sendsOnOpening && !pairing && touched() && refused != UIPasteboard.general.changeCount
    }

    /// Why nothing was done, in words that help: "Nothing new to copy" alone looked like a fault when there was a copy.
    func whyNothing(_ mine: PhoneClip) -> String {
        if mine.key != nil { return "Nothing new to copy: this phone's copy already went across. Copy it again to send it again." }
        let hidden = onMain { UIApplication.shared.applicationState != .active && (self.kept.object(forKey: "seenCount") as? Int) != UIPasteboard.general.changeCount }
        return hidden ? "Nothing new to copy that iOS shows \(Phone.appName) from here. If you copied something, open \(Phone.appName) and press Copy Across."
                      : "Nothing new to copy"
    }

    /// Whether something was copied on the phone since ClipBridge last looked. iOS tells this without the paste
    /// question. An empty clipboard has nothing to lose.
    func touched() -> Bool {
        onMain {
            let pb = UIPasteboard.general
            return pb.numberOfItems > 0 && (self.kept.object(forKey: "seenCount") as? Int) != pb.changeCount
        }
    }

    func handled(_ i: OtherCopy) {
        kept.set(i.id, forKey: "handled")
        lock.lock(); if incomingNow?.id == i.id { incomingNow = nil }; lock.unlock()
        tellPaperclip()
    }

    /// A copy from another machine that hasn't been used yet and is under 2 minutes old.
    func incoming() -> OtherCopy? {
        lock.lock(); defer { lock.unlock() }
        guard let i = incomingNow, i.id != kept.string(forKey: "handled"), now() - i.at < Limits.catchUp else { return nil }
        return i
    }

    // MARK: ClipboardWriter: a copy from another machine, on a background thread
    func willWrite(_ meta: [String: Any], from: String) {
        coming = (strv(meta["id"]), strv(meta["origin"]), Double(intv(meta["ts"])) / 1000, from)
    }
    func writeText(_ s: String) { came(.text(s)) }
    func writeRich(_ r: RichText) { came(.text(r.text)) }
    func writeImage(_ data: Data, mime: String) {
        let (w, h) = Phone.pixels(data)
        came(.picture(data, mime: mime, width: w, height: h), CopyPreview.picture(data, width: w, height: h, who: ""))
    }

    /// Files up to 8 MB in all are here already. Without a folder among them they are a copy like any other; folders
    /// can't go on an iPhone's clipboard, so those are offered with the question where they should go.
    func writeFiles(_ bundle: Data) {
        guard let u = unpackBundle(bundle), let dir = PhoneFiles.folder("Received") else { return }
        let tops = placeBundle(dir, u.files, u.dirs).tops
        let facts = FileFacts(u.files.map { ($0.name, $0.data.count, $0.mtime) }, dirs: u.dirs)
        let p = CopyPreview(.files(facts), who: "")
        if let i = facts.firstPicture { p.image = CopyPreview.thumb(u.files[i].data) }
        if facts.folders == 0 { came(.files(tops), p); return }
        guard let c = fresh() else { return }
        p.who = c.from
        offer(Offered(id: c.id, from: c.from, origin: c.origin, preview: p, dir: dir, urls: tops))
    }

    /// Larger files: only their names, sizes and dates came. Nothing is fetched before Get Files.
    func writeOffer(_ meta: [String: Any], _ manifest: Data) {
        guard let c = fresh(), let man = parseManifest(manifest) else { return }
        let p = CopyPreview(.files(FileFacts(man.files.map { ($0.name, $0.size, $0.mtime) }, dirs: man.dirs)), who: c.from)
        p.here = false; p.origin = c.origin; p.meta = meta; p.manifest = manifest
        offer(Offered(id: c.id, from: c.from, origin: c.origin, preview: p, dir: nil, urls: []))
    }

    private func offer(_ o: Offered) {
        lock.lock(); incomingNow = nil; let front = inFront; lock.unlock()
        note("offered", "\(o.title), from \(o.from)")
        tellPaperclip()
        DispatchQueue.main.async { self.offered = o; self.arrived = nil; self.arrivals += 1 }
        if !front { banner("Files from \(o.from)", "Open \(Phone.appName) to get them.") }
    }

    /// Whose copy is being handed over; nil for this phone's own, or one already used, which a machine sends again after
    /// a restart.
    private func fresh() -> (id: String, origin: String, ts: TimeInterval, from: String)? {
        guard let c = coming else { return nil }
        coming = nil
        return c.origin == engine.meId || c.id == kept.string(forKey: "handled") ? nil : c
    }

    private func came(_ clip: PhoneClip, _ p: CopyPreview? = nil) {
        guard let c = fresh() else { return }
        var look = p
        if look == nil, case .text(let s) = clip { look = CopyPreview(.text(TextFacts(s)), who: "") }
        look?.who = c.from
        DispatchQueue.main.async { self.arrived = look; self.arrivals += 1; self.aside = nil; if self.offered?.state == .waiting { self.offered = nil } }
        let i = OtherCopy(id: c.id, origin: c.origin, from: c.from, at: c.ts, clip: clip)
        lock.lock()
        incomingNow = i
        let front = inFront, acting = busy > 0
        var wanted = false                          // December 2026: the copy Get on the card asked that machine for
        if let w = olderWanted, w.from == c.origin, Date().timeIntervalSince(w.at) < 60 { wanted = true; olderWanted = nil }
        lock.unlock()
        note("arrived", "\(clip.words), from \(c.from), copied \(String(format: "%.1f", now() - c.ts)) s ago")
        tellPaperclip()
        if wanted { put(i, "Get on the card"); return }     // the person chose it: it goes on the clipboard
        if acting { return }                        // the running action decides
        offer(i, front ? "the app is on screen" : "the app is in the background")
        if !front { notice(i) }
    }

    /// A copy that came by itself, with no button pressed: it goes on the clipboard, unless that would wipe out
    /// something just copied on the phone. Then it waits: Copy on the card takes it, Copy Across sends the phone's.
    private func offer(_ i: OtherCopy, _ why: String) {
        if touched() {
            if engine.osOf(i.origin) == "mac" {     // most likely the same copy, by way of Universal Clipboard: don't bother anyone
                note("waiting", "the copy from \(i.from): the phone has something new too, perhaps this very copy from Apple's clipboard (it says so: \(fromApple))")
                return
            }
            note("waiting", "the copy from \(i.from): the phone has something newer than ClipBridge last saw")
            show("\(i.from) has a copy too. Copy on the card gets it; Copy Across sends this phone's.")
        } else { put(i, why) }
    }

    /// Puts a copy on the clipboard and checks that it got there.
    @discardableResult
    func put(_ i: OtherCopy, _ why: String) -> Bool {
        let ok = write(i.clip, why, tag: i.id)
        if ok { DispatchQueue.main.async { self.mine = nil } }
        if ok { seen(i.clip); handled(i); show("From \(i.from)") }
        return ok
    }

    /// December 2026 (PROTOCOL.md section 9a): a copy from the group goes on the clipboard for this phone only, so that
    /// Apple's Universal Clipboard doesn't carry it back to the Mac it came from, and with the copy's id as one more type.
    func write(_ clip: PhoneClip, _ why: String, tag: String? = nil) -> Bool {
        onMain {
            let pb = UIPasteboard.general, before = pb.changeCount
            let only: [UIPasteboard.OptionsKey: Any] = [.localOnly: true]
            var item: [String: Any] = [:]
            switch clip {
            case .text(let s): item["public.utf8-plain-text"] = s
            case .picture(let d, let mime, _, _): item[["image/png": "public.png", "image/gif": "com.compuserve.gif", "image/heic": "public.heic"][mime] ?? "public.jpeg"] = d
            case .files(let u): pb.setItems(PhoneFiles.items(u), options: only)
            default: return false
            }
            if !item.isEmpty {
                if let t = tag, !t.isEmpty { item["com.macsboost.clipbridge.copy." + t] = Data(t.utf8) }
                pb.setItems([item], options: only)
            }
            let after = pb.changeCount, ok = after != before
            self.note("clipboard write", "\(ok ? "worked" : "REFUSED"), \(Phone.stateName), change count \(before) to \(after); \(why)")
            return ok
        }
    }

    /// Reads the clipboard straight from iOS, and logs what iOS let through. Not on the main thread: it waits for the
    /// answer to "Allow Paste", and for Apple's clipboard to bring a copy from a Mac, and the page would freeze meanwhile.
    func read(_ why: String, quiet: Bool = false) -> PhoneClip {
        let t0 = now(), state = onMain { Phone.stateName }
        let pb = UIPasteboard.general
        let count = pb.changeCount, strings = pb.hasStrings, images = pb.hasImages
        var got = PhoneClip.nothing
        // Several things, or one that is neither text nor a picture, are files.
        if count > 0, (images && pb.numberOfItems > 1) || (!strings && !images && !pb.hasURLs && pb.numberOfItems > 0) {
            let u = PhoneFiles.fromClipboard()
            if !u.isEmpty { got = .files(u) }
        }
        if case .nothing = got, strings { if let s = pb.string, !s.isEmpty { got = .text(s) } }
        if case .nothing = got, images {
            for (t, m) in [("public.heic", "image/heic"), ("public.png", "image/png"), ("public.jpeg", "image/jpeg")] {     // (HEIC as it is, since 0.5.4)
                if let d = pb.data(forPasteboardType: t) { let (w, h) = Phone.pixels(d); got = .picture(d, mime: m, width: w, height: h); break }
            }
            if case .nothing = got, let i = pb.image { got = Phone.jpeg(i) }
        }
        if case .nothing = got, strings || images { got = .locked }
        // A copied link may come as a link only, with no text beside it.
        if case .nothing = got, pb.hasURLs { got = pb.url.map { .text($0.absoluteString) } ?? .locked }
        if case .nothing = got, pb.numberOfItems > 0 {
            note("clipboard read", "neither text nor a picture; the kinds are \(pb.types.prefix(8).joined(separator: ", "))")
            got = .other("something this test app doesn't carry yet")
        }
        let took = now() - t0
        if !quiet {             // a read iOS lets through takes a few milliseconds; one it asks about waits for the person
            let slow = took > 1 || { if case .locked = got { return true } else { return false } }()
            DispatchQueue.main.async { if self.heldUp != slow { self.heldUp = slow } }
        }
        if !quiet { note("clipboard read", "\(got.words); \(state), change count \(count), says it has text: \(strings), picture: \(images), from another Apple device: \(fromApple); took \(Int((now() - t0) * 1000)) ms; \(why)") }
        return got
    }

    func onMain<T>(_ f: @escaping () -> T) -> T { Thread.isMainThread ? f() : DispatchQueue.main.sync(execute: f) }

    static var stateName: String {
        switch UIApplication.shared.applicationState {
        case .active: return "app on screen"
        case .inactive: return "app inactive"
        default: return "app in the background"
        }
    }

    // MARK: pictures
    static func pixels(_ d: Data) -> (Int, Int) {
        guard let s = CGImageSourceCreateWithData(d as CFData, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as? [CFString: Any] else { return (0, 0) }
        return (intv(p[kCGImagePropertyPixelWidth]), intv(p[kCGImagePropertyPixelHeight]))
    }

    /// Any picture as something every machine takes: PNG, JPEG and GIF as they are, the rest (HEIC) as an upright JPEG.
    static func picture(_ d: Data) -> PhoneClip {
        let b = [UInt8](d.prefix(4)), (w, h) = pixels(d)
        if b.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return .picture(d, mime: "image/png", width: w, height: h) }
        if b.starts(with: [0xFF, 0xD8]) { return .picture(d, mime: "image/jpeg", width: w, height: h) }
        if b.starts(with: [0x47, 0x49, 0x46]) { return .picture(d, mime: "image/gif", width: w, height: h) }
        // December 2026 (0.5.4): a HEIC photo goes as it is ("ftyp" and a HEIF brand at the start)
        if d.count > 12, w > 0, String(decoding: d.subdata(in: 4..<8), as: UTF8.self) == "ftyp",
           ["heic", "heix", "hevc", "heim", "heis", "mif1", "msf1"].contains(String(decoding: d.subdata(in: 8..<12), as: UTF8.self)) {
            return .picture(d, mime: "image/heic", width: w, height: h)
        }
        return UIImage(data: d).map { jpeg($0) } ?? .nothing
    }

    static func jpeg(_ i: UIImage) -> PhoneClip {
        let f = UIGraphicsImageRendererFormat()
        f.scale = i.scale; f.opaque = true
        let d = UIGraphicsImageRenderer(size: i.size, format: f).jpegData(withCompressionQuality: 0.9) { _ in i.draw(at: .zero) }
        let (w, h) = pixels(d)
        return .picture(d, mime: "image/jpeg", width: w, height: h)
    }

    // MARK: links and sending, used by an action on a background thread
    private var greetedNow: Set<String> { lock.lock(); defer { lock.unlock() }; return greeted }

    /// Waits until members are linked and have said hello: up to `secs` for the first, then a moment for the others,
    /// longer for those that were there the last time. Returns how many are linked.
    func waitForMembers(_ secs: TimeInterval) -> Int {
        let t0 = now(), all = engine.members().count
        let lately = Set(kept.stringArray(forKey: "linkedLast") ?? [])
        defer { kept.set(Array(greetedNow), forKey: "linkedLast") }
        var called = t0, first: TimeInterval?
        lock.lock(); let l = lan; lock.unlock()
        l?.lookFor()
        while now() - t0 < secs {
            let n = engine.members().filter { greetedNow.contains(strv($0["id"])) && engine.hasSession(strv($0["id"])) }.count
            if n > 0 && first == nil { first = now(); note("linked", String(format: "the first machine after %.0f ms", (now() - t0) * 1000)) }
            if n == all { return n }
            if let f = first, now() - f > (lately.isSubset(of: greetedNow) ? 0.7 : 2) { return n }
            if now() - called > 1 {
                called = now(); engine.callMembers()
                l?.lookFor()                        // it may have a new address
                if now() - t0 > 1.5 { l?.askAround() }
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return greetedNow.filter { engine.hasSession($0) }.count
    }

    private func sessions() -> [Session] { engine.linkInfo().compactMap { $0.links.first } }

    /// Every linked machine answers a ping, so what was said to it, or by it, before has been taken in.
    @discardableResult
    func settle(_ secs: TimeInterval = 3) -> Int {
        let g = DispatchGroup(), l = NSLock()
        var answered: [Session] = []
        let all = sessions()
        for s in all {
            g.enter()
            spawn { if self.engine.ping(s, timeout: secs) != nil { l.lock(); answered.append(s); l.unlock() }; g.leave() }
        }
        _ = g.wait(timeout: .now() + secs + 0.5)
        l.lock(); defer { l.unlock() }
        silent = all.filter { s in !answered.contains { $0 === s } }
        return answered.count
    }
    private var silent: [Session] = []              // links that didn't answer the last settle()

    /// Links left from before may be dead without anyone having said so: the phone slept, or the machine did. A copy
    /// made meanwhile never came over them, and what is waiting here is then older than what the person wants. So each
    /// must answer; one that doesn't is dropped and its machine called again.
    func freshLinks(_ secs: TimeInterval) -> Int {
        let n = waitForMembers(secs)
        if n == 0 { return 0 }
        settle(1.5)
        if silent.isEmpty { return n }
        note("dead links", "\(silent.count) didn't answer, calling again")
        engine.forget(silent)
        engine.callMembers()
        return waitForMembers(secs)
    }

    /// After the links are up: the other machines' newest copy, if they have one, has arrived in full.
    func waitForIncoming(_ secs: TimeInterval) {
        settle()
        Thread.sleep(forTimeInterval: 0.15)         // their copy starts on a thread of its own after our hello
        let end = now() + secs
        while now() < end, let t = engine.activeTransfer(), t.direction == "recv" { Thread.sleep(forTimeInterval: 0.02) }
        Thread.sleep(forTimeInterval: 0.02)
    }

    /// Sends to every linked machine. Returns how many have it.
    func send(_ clip: PhoneClip, _ secs: TimeInterval) -> Int {
        lock.lock(); sends = [:]; lock.unlock()
        let how = Engine.How(force: true)           // the person, or opening the app, said to send it (the caller has checked that it is new)
        func go() {
            engine.localChangeStarted()
            switch clip {
            case .text(let s): engine.clipboardChanged(s, source: "this machine", how: how)
            case .picture(let d, let m, let w, let h): engine.clipboardImage(d, mime: m, width: w, height: h, source: "this machine", how: how)
            case .files(let u): engine.clipboardPaths(u, source: "this machine", how: how)
            default: engine.clipboardChanged(nil)
            }
        }
        func started() -> Bool { lock.lock(); defer { lock.unlock() }; return !sends.isEmpty }
        go()
        if !started() && !engine.linkInfo().allSatisfy({ $0.links.isEmpty }) {
            // The core takes content that arrived within the last 1.5 s for its own echo. Here a person chose to send it.
            Thread.sleep(forTimeInterval: 1.6)
            go()
        }
        let end = now() + secs
        while now() < end {
            lock.lock(); let t = sends.values.first; lock.unlock()
            guard let t else { return 0 }           // no one reachable
            if t.state != "active" {
                settle()                            // the last bytes are out before the links are closed
                return t.peers.values.filter { $0.state == "done" || $0.state == "have" }.count      // "have": it had this copy already
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return 0
    }

    #if targetEnvironment(simulator)
    /// For the tests: time passes.
    func age(_ secs: TimeInterval) {
        engine.age(secs)
        lock.lock()
        if let i = incomingNow { incomingNow = OtherCopy(id: i.id, origin: i.origin, from: i.from, at: i.at - secs, clip: i.clip) }
        lock.unlock()
        onMain { if let a = self.aside { self.aside = (a.copy, a.at.addingTimeInterval(-secs), a.count) } }
        if let w = Paperclip.waiting, incomingNow == nil {       // one the paperclip found by itself
            Paperclip.waiting = WaitingCopy(id: w.id, origin: w.origin, from: w.from, at: w.at - secs)
        }
        else { tellPaperclip() }
    }
    #endif

    // MARK: EngineUI
    func stateChanged() { spawn { self.tellPaperclip() }; DispatchQueue.main.async { self.tick += 1 } }

    /// December 2026 (PROTOCOL.md section 9b): Get beside "Copied 6 min ago on Office PC": that machine is asked for
    /// its copy, and when it arrives it goes on the clipboard. Returns what the core answered, which also shows on the
    /// page. It sends on a connection: not for the main thread.
    private var olderWanted: (from: String, at: Date)?      // under `lock`
    @discardableResult
    func getOlder() -> String {
        if let o = engine.olderOffer() { lock.lock(); olderWanted = (o.from, Date()); lock.unlock() }
        let said = engine.getOlder()
        show(said)
        return said
    }
    /// The card's line for it, or "" when no machine holds an older copy.
    func olderWords() -> String { engine.olderOffer().map { Older.text(name: $0.name, age: $0.age) } ?? "" }

    /// December 2026: why the last copy didn't go across, for the card. The card showing it is the person looking, so
    /// the core is told; the words stay for 2 minutes, or until this phone sends or gets something newer.
    private var didntSaid = ""
    private var didntAt = Date.distantPast
    func didntWords() -> String? {
        if let nd = engine.notDelivered() {
            didntSaid = DidntGo.text(nd); didntAt = Date()
            spawn { self.engine.notDeliveredSeen() }
        }
        if didntSaid.isEmpty || Date().timeIntervalSince(didntAt) >= 120 { return nil }
        if let m = mine, m.at > didntAt { return nil }
        if let a = arrived, a.at > didntAt { return nil }
        return didntSaid
    }
    func transfer(_ t: Transfer) {
        DispatchQueue.main.async { self.tick += 1 }
        if t.direction == "send" { lock.lock(); sends[t.id] = t; lock.unlock() }
    }
    func userNotificationCenter(_ c: UNUserNotificationCenter, didReceive r: UNNotificationResponse, withCompletionHandler done: @escaping () -> Void) {
        fromNotice = true
        done()
    }
    func joinRequest(peer: [String: Any], sas: String, respond: @escaping (Bool) -> Void) { respond(false) }   // the phone shows no codes
    func removedFromGroup() { show("Another machine took this phone out of the group.") }
    func log(_ line: [String: Any]) {
        let t = strv(line["time"]).suffix(12), who = strv(line["peer_name"])
        var s = "\(t)  \(strv(line["what"]))"
        if !who.isEmpty { s += " (\(who))" }
        for k in ["src", "note"] where !strv(line[k]).isEmpty { s += ": " + strv(line[k]) }
        if let k = line["kind"] as? String { s += " \(k), \(intv(line["size"])) bytes" }
        DispatchQueue.main.async {
            self.lines.append(s)
            if self.lines.count > 400 { self.lines.removeFirst(100) }
        }
    }

    func show(_ s: String) { DispatchQueue.main.async { self.lastResult = s } }

    /// Never says what was copied.
    private func notice(_ i: OtherCopy) { banner("Copy from \(i.from)", "Tap to use it.") }

    private func banner(_ title: String, _ body: String) {
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "incoming", content: c, trigger: nil))
    }
}
