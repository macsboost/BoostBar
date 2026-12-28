// The paperclip in Control Center: white, or green when a computer has a copy for this phone. iOS draws it from a small
// program of its own (Control/), so what both need is here: what the app last knew, and a quick question to the machines.
import AppIntents
import Foundation
import Security
import WidgetKit

/// A copy made on another machine and not used here yet. Never the content.
struct WaitingCopy: Codable { let id: String, origin: String, from: String, at: TimeInterval }

enum Paperclip {
    static let group = "group.com.macsboost.clipbridge"
    static let kind = "com.macsboost.clipbridge.paperclip"
    static let kept = UserDefaults(suiteName: group)

    // MARK: what the app leaves for it
    /// This phone's identity, the group's secret, and where the machines were last. In the Keychain, for the app and its
    /// control only, and only on this phone.
    struct Known: Codable, Equatable {
        struct Machine: Codable, Equatable { let id: String, name: String, signPub: Data, addresses: [String] }
        let me: String, sign: Data, secret: Data, machines: [Machine]
        // for Send to ClipBridge in the share sheet, which links as this phone does: its other key, and what the store keeps
        var agree = Data(), state = Data()
    }

    private static var item: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: kind, kSecAttrAccount as String: "known",
         kSecAttrAccessGroup as String: group]
    }

    /// Nil when it worked.
    static func save(_ k: Known?) -> OSStatus? {
        guard let k, let d = try? JSONEncoder().encode(k) else { SecItemDelete(item as CFDictionary); return nil }
        var s = SecItemUpdate(item as CFDictionary, [kSecValueData as String: d] as CFDictionary)
        if s == errSecItemNotFound {
            s = SecItemAdd(item.merging([kSecValueData as String: d, kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]) { a, _ in a } as CFDictionary, nil)
        }
        return s == errSecSuccess ? nil : s
    }

    static func known() -> Known? {
        var out: CFTypeRef?
        guard SecItemCopyMatching(item.merging([kSecReturnData as String: true]) { a, _ in a } as CFDictionary, &out) == errSecSuccess,
              let d = out as? Data else { return nil }
        return try? JSONDecoder().decode(Known.self, from: d)
    }

    static var waiting: WaitingCopy? {
        get {
            guard let d = kept?.data(forKey: "waiting"), let w = try? JSONDecoder().decode(WaitingCopy.self, from: d), good(w) else { return nil }
            return w
        }
        set { kept?.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: "waiting") }
    }

    /// Still worth a green paperclip: under 2 minutes old and not used yet.
    private static func good(_ w: WaitingCopy) -> Bool { now() - w.at < Limits.catchUp && w.id != kept?.string(forKey: "handled") }

    /// The app is linked itself, and hears of copies as they are made. It says so every few seconds.
    static var appAwake: Bool { now() - (kept?.double(forKey: "awake") ?? 0) < 12 }

    /// Send to ClipBridge links as this phone, and a machine keeps one link per phone. It asks the app to let go of its
    /// own, says every few seconds that it is still at it, and says when it is done.
    static let sharingCall = "com.macsboost.clipbridge.sharing" as CFString
    static var sharing: Bool {
        get { now() - (kept?.double(forKey: "sharing") ?? 0) < 12 }
        set { if newValue { kept?.set(now(), forKey: "sharing") } else { kept?.removeObject(forKey: "sharing") } }
    }
    /// The app is awake and in the middle of a transfer, which it doesn't let go of.
    static var moving: Bool { appAwake && now() - (kept?.double(forKey: "moving") ?? 0) < 12 }
    static func callApp() { CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName(sharingCall), nil, nil, true) }

    static func clear() {
        _ = save(nil)
        for k in ["waiting", "handled", "awake", "ctr", "origin", "justTapped"] { kept?.removeObject(forKey: k) }
        if let u = logURL { try? FileManager.default.removeItem(at: u) }
    }

    // MARK: the color
    /// Whether the paperclip is green. While the app sleeps nobody tells this phone about a copy, so the machines are
    /// asked now, for at most `secs`.
    static func look(_ why: String, _ secs: TimeInterval = 2.5) -> Bool {
        let t0 = now()
        func say(_ green: Bool, _ how: String) -> Bool {
            log("\(green ? "green" : "white"): \(how), \(Int((now() - t0) * 1000)) ms; \(why)")
            return green
        }
        // iOS draws it again as soon as a tap is done, and the app has just asked everyone.
        let tapped = kept?.double(forKey: "justTapped") ?? 0
        kept?.removeObject(forKey: "justTapped")
        if now() - tapped < 1.5 { return say(waiting != nil, "just tapped") }
        if appAwake { return say(waiting != nil, "the app is awake") }
        if let w = waiting { return say(true, "a copy from \(w.from) was here already") }
        guard let k = known() else { return say(false, "not paired, or the pairing can't be read here") }
        let a = ask(k, secs)
        if let w = a.found { waiting = w }
        return say(a.found != nil, "asked \(k.machines.count), \(a.answered) answered" + (a.found.map { ", \($0.from) has a copy" } ?? "") + (a.why.isEmpty ? "" : " (\(a.why))"))
    }

    /// Asks every machine at the same time. Done at the first copy, when all have answered, or when time is up.
    private static func ask(_ k: Known, _ secs: TimeInterval) -> (found: WaitingCopy?, answered: Int, why: String) {
        let c = NSCondition()
        var found: WaitingCopy?, answered = Set<String>(), left = 0, why = "", over = false
        for m in k.machines { for a in m.addresses {
            guard let hp = NetAddr.parseHostPort(a) else { continue }
            c.lock(); left += 1; c.unlock()
            spawn {
                var w: WaitingCopy?, ok = false, err = ""
                do { w = try askOne(k, hp.0, hp.1, secs + 3); ok = true } catch { err = "\(m.name): \(error)" }
                c.lock()
                if let w, found == nil { found = w }
                if ok { answered.insert(m.id) } else { why = err }
                left -= 1
                let late = over && w != nil
                c.broadcast(); c.unlock()
                // Too late for this drawing, on slow Wi-Fi: remembered, and drawn again.
                if late, waiting == nil {
                    waiting = w
                    log("green after all: \(w!.from) has a copy, and answered late")
                    if #available(iOS 18.0, *) { ControlCenter.shared.reloadControls(ofKind: kind) }
                }
            }
        } }
        let end = Date().addingTimeInterval(secs)
        c.lock(); defer { c.unlock() }
        while found == nil && left > 0 && answered.count < k.machines.count { if !c.wait(until: end) { break } }
        over = found == nil
        return (found, answered.count, answered.count < k.machines.count ? why : "")
    }

    /// An ordinary member's connection (PROTOCOL.md sections 5 and 7) that hangs up as soon as it knows. The other
    /// machine offers its newest copy after our hello, if it is newer than what this phone had; its first message says
    /// whose it is and when it was made. The content isn't waited for.
    private static func askOne(_ k: Known, _ ip: String, _ port: UInt16, _ secs: TimeInterval) throws -> WaitingCopy? {
        guard let p = TcpPipe.connect(ip, port, timeout: 2) else { throw ProtoError("no connection") }
        defer { p.close() }
        guard let sign = C.Key(raw: k.sign) else { throw ProtoError("no key") }
        let s = try sessionHandshake(p, initiator: true, meId: k.me, sign: sign, groupSecret: k.secret) { id in k.machines.first { $0.id == id }?.signPub }
        try s.sendJSON(["t": "hello", "ctr": kept?.integer(forKey: "ctr") ?? 0, "origin": kept?.string(forKey: "origin") ?? "", "os": "ios"])
        try s.sendJSON(["t": "probe", "n": "paperclip", "want": 0])
        var end = now() + secs, answered = false
        while now() < end {
            let got: Incoming
            do { got = try s.recv(max(0.02, end - now())) } catch { if answered { return nil }; throw error }
            guard case .json(let m) = got else { continue }
            switch strv(m["t"]) {
            case "probe_ack" where strv(m["n"]) == "paperclip":
                answered = true
                end = min(end, now() + 0.25)        // the offer is sent by a thread of its own, just before or after this
            case "start":
                // (larger files are fetched in the app only)
                guard ["text", "rich", "image", "files"].contains(strv(m["kind"])), strv(m["origin"]) != k.me else { return nil }
                let from = k.machines.first { $0.id == strv(m["origin"]) } ?? k.machines.first { $0.id == s.peerId }
                let w = WaitingCopy(id: strv(m["id"]), origin: strv(m["origin"]), from: from?.name ?? "a computer", at: Double(intv(m["ts"])) / 1000)
                return good(w) ? w : nil
            default: break
            }
        }
        return nil
    }

    // MARK: its log, which the app takes into its own
    private static var logURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)?.appendingPathComponent("paperclip.jsonl")
    }

    static func log(_ note: String) {
        guard let u = logURL else { return }
        let fd = Darwin.open(u.path, O_WRONLY | O_APPEND | O_CREAT, 0o600)
        guard fd >= 0 else { return }
        (jsonData(["time": Engine.stamp.string(from: Date()), "what": "paperclip", "note": note]) + Data("\n".utf8)).withUnsafeBytes { _ = Darwin.write(fd, $0.baseAddress, $0.count) }
        Darwin.close(fd)
    }

    static func takeLog() -> [[String: Any]] {
        guard let u = logURL, let d = try? Data(contentsOf: u) else { return [] }
        try? FileManager.default.removeItem(at: u)
        return d.split(separator: 10).compactMap { try? jsonDict(Data($0)) }
    }
}

/// The tap. iOS runs a LiveActivityIntent in the app, started in the background if need be, and not in the control: only
/// the app has the links and may touch the clipboard.
@available(iOS 18.0, *)
struct TapPaperclip: SetValueIntent, LiveActivityIntent {
    static var title: LocalizedStringResource = "Tap the Paperclip"
    static var isDiscoverable = false
    @Parameter(title: "A copy is waiting") var value: Bool

    func perform() async throws -> some IntentResult {
        #if CONTROL
        Paperclip.log("a tap ran in the control instead of the app: nothing was done")
        #else
        _ = await Phone.shared.paperclipTapped(green: !value)      // iOS hands over the state it changes to
        Paperclip.kept?.set(now(), forKey: "justTapped")
        #endif
        return .result()
    }
}
