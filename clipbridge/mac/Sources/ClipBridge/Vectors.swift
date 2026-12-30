// Checks clipbridge/vectors/v1.json, the test messages every platform's core must reproduce.
import Foundation

enum Vectors {
    static func check(_ v: [String: Any]) -> [String] {
        var bad: [String] = []
        func eq(_ name: String, _ got: String, _ want: Any?) { if got != strv(want) { bad.append(name) } }
        func d(_ a: Any?) -> [String: Any] { (a as? [String: Any]) ?? [:] }
        func H(_ a: Any?) -> Data { C.unhex(strv(a)) }
        var K: [String: C.Key] = [:]
        for (n, e) in d(v["keys"]) {
            guard let k = C.Key(raw: H(d(e)["priv"])) else { bad.append("key " + n); continue }
            K[n] = k
            eq("pub " + n, C.hex(k.pub), d(e)["pub"])
        }
        guard let sA = K["signA"], let aA = K["agreeA"], let sB = K["signB"], let aB = K["agreeB"],
              let eI = K["ephI"], let eR = K["ephR"], let eS = K["ephSeal"] else { return bad + ["keys missing"] }
        let h = d(v["hkdf"])
        eq("hkdf", C.hex(C.hkdf(H(h["ikm"]), salt: H(h["salt"]), info: H(h["info"]), intv(h["len"]))), h["out"])
        eq("dh", C.hex((try? eI.dh(eR.pub)) ?? Data()), d(v["dh"])["out"])
        eq("dh other side", C.hex((try? eR.dh(eI.pub)) ?? Data()), d(v["dh"])["out"])
        let idA = C.memberId(sA.pub, aA.pub), idB = C.memberId(sB.pub, aB.pub)
        eq("member id A", idA, d(v["member_id"])["A"])
        eq("member id B", idB, d(v["member_id"])["B"])
        let t = d(v["tags"])
        let secret = H(t["group_secret"]), w = UInt64(intv(t["window"]))
        eq("group tag", C.hex(C.groupTag(secret, w)), t["group_tag"])
        eq("group ble uuid", C.groupBleUUID(secret, w), t["group_ble_uuid"])
        let i = d(v["invite"])
        eq("code", C.normalizeCode(strv(i["code_typed"])), i["code"])
        let ik = C.inviteKey(strv(i["code_typed"]))
        eq("invite key", C.hex(ik), i["key"])
        eq("invite tag", C.hex(C.inviteTag(ik)), i["tag"])
        eq("invite ble uuid", C.inviteBleUUID(ik), i["ble_uuid"])
        let a = d(v["aead"])
        let ctr = UInt64(intv(a["counter"]))
        eq("aead seal", C.hex((try? C.seal(H(a["key"]), ctr, H(a["plain"]), aad: H(a["aad"]))) ?? Data()), a["boxed"])
        eq("aead open", C.hex((try? C.open(H(a["key"]), ctr, H(a["boxed"]), aad: H(a["aad"]))) ?? Data()), a["plain"])
        let hv = d(v["hold"])
        let hk = (hv["keys"] as? [Int]) ?? []
        if hk.count == 2 {
            let pw = Hold.candidates(hk, intv(hv["ms"]))
            eq("hold pw0", String(decoding: pw[0], as: UTF8.self), hv["pw0"])
            eq("hold pw1", String(decoding: pw[1], as: UTF8.self), hv["pw1"])
            if Hold.macKeys[0x03] != intv(hv["mac_f"]) || Hold.macKeys[0x26] != intv(hv["mac_j"]) { bad.append("hold mac keys") }
            eq("hold gen", C.hex(Mod.bytes(Hold.generator(pw[0]))), hv["gen"])
            let sj = Hold.Speke(pw[0], priv: H(hv["privJ"])), sv = Hold.Speke(pw[0], priv: H(hv["privV"]))
            eq("hold pubJ", C.hex(sj.pub), hv["pubJ"])
            eq("hold pubV", C.hex(sv.pub), hv["pubV"])
            eq("hold z", C.hex((try? sj.shared(sv.pub)) ?? Data()), hv["z"])
            eq("hold z other side", C.hex((try? sv.shared(sj.pub)) ?? Data()), hv["z"])
            let k = Hold.key(H(hv["transcript"]), 1, 0, H(hv["z"]))
            eq("hold key", C.hex(k), hv["key"])
            eq("hold tags", C.hex(Hold.tag(k, "V")) + C.hex(Hold.tag(k, "J")), strv(hv["tagV"]) + strv(hv["tagJ"]))
            eq("hold invite key", C.hex(Hold.inviteKey(k)), hv["invite_key"])
            if (try? sv.shared(Data(repeating: 0, count: 256))) != nil { bad.append("hold rejects 0") }
            eq("hold presence", Hold.presenceUUID(1, H(hv["sidB"])), hv["presence"])
            eq("hold pair", Hold.pairUUID(H(hv["sidA"]), H(hv["sidB"])), hv["pair"])
            if Hold.parsePresence(strv(hv["presence"]))?.1 != H(hv["sidB"]) { bad.append("hold parse presence") }
            let h1 = d(v["hold_one"]), p1 = Hold.candidates([intv(h1["key"])], intv(h1["ms"]))
            eq("hold one pw0", String(decoding: p1[0], as: UTF8.self), h1["pw0"])
            eq("hold one pw1", String(decoding: p1[1], as: UTF8.self), h1["pw1"])
            eq("hold one gen", C.hex(Mod.bytes(Hold.generator(p1[0]))), h1["gen"])
        } else { bad.append("hold vectors missing") }
        let s = d(v["sign"])
        if !C.verify(sA.pub, H(s["msg"]), H(s["sig"])) { bad.append("verify") }
        if C.verify(sB.pub, H(s["msg"]), H(s["sig"])) { bad.append("verify rejects") }
        if !C.verify(sA.pub, H(s["msg"]), sA.sign(H(s["msg"]))) { bad.append("sign then verify") }
        let se = d(v["session"])
        let nI = H(se["nI"]), nR = H(se["nR"])
        let th = C.sha256(Data("CB1 session".utf8) + eI.pub + nI + eR.pub + nR)
        eq("session th", C.hex(th), se["th"])
        let shared = (try? eI.dh(eR.pub)) ?? Data()
        let k = C.hkdf(shared, salt: secret, info: th, 64)
        eq("session kI", C.hex(k.subdata(in: 0..<32)), se["kI"])
        eq("session kR", C.hex(k.subdata(in: 32..<64)), se["kR"])
        eq("session frame", C.hex(Data([0x10]) + ((try? C.seal(k.subdata(in: 0..<32), 1, H(se["frame_plain"]))) ?? Data())), se["frame"])
        let p = d(v["pairing"])
        let commit = C.sha256(eI.pub + nI)
        eq("pair commit", C.hex(commit), p["commit"])
        eq("pair proof", C.hex(C.hmac256(ik, Data("CB1 pair".utf8) + commit)), p["proof"])
        let pth = C.sha256(Data("CB1 pairing".utf8) + commit + eR.pub + nR + eI.pub + nI)
        eq("pair th", C.hex(pth), p["th"])
        let pk = C.hkdf(shared, salt: ik, info: pth, 64)
        eq("pair kJ", C.hex(pk.subdata(in: 0..<32)), p["kJ"])
        eq("pair kV", C.hex(pk.subdata(in: 32..<64)), p["kV"])
        eq("pair sas", C.sas(pth, sA.pub, sB.pub), p["sas"])
        // December 2026: the number in key pairing (PROTOCOL.md section 6a)
        let pkv = d(v["pair_key"])
        let kc = keyCommit(eI.pub, nI, sA.pub)
        eq("pair key commit", C.hex(kc), pkv["commit"])
        eq("pair key proof", C.hex(C.hmac256(ik, Data("CB1 key".utf8) + kc)), pkv["proof"])
        let kth = keyTh(H(pkv["sidJ"]), H(pkv["sidV"]), kc, eR.pub, nR, sB.pub, eI.pub, nI, sA.pub)
        eq("pair key th", C.hex(kth), pkv["th"])
        let kk = C.hkdf(shared, salt: ik, info: kth, 64)
        eq("pair key kJ", C.hex(kk.subdata(in: 0..<32)), pkv["kJ"])
        eq("pair key kV", C.hex(kk.subdata(in: 32..<64)), pkv["kV"])
        eq("pair key sas", C.sas(kth, sA.pub, sB.pub), pkv["sas"])
        eq("pair key signed", C.hex(Data("CB1 key J".utf8) + kth) + C.hex(Data("CB1 key V".utf8) + kth),
           strv(pkv["signed_J"]) + strv(pkv["signed_V"]))
        let sl = d(v["sealed"])
        eq("seal_to", C.hex((try? C.sealTo(aA, idA, aB.pub, idB, H(sl["plain"]), eph: eS)) ?? Data()), sl["boxed"])
        eq("open_from", C.hex((try? C.openFrom(aB, idB, aA.pub, idA, H(sl["boxed"]))) ?? Data()), sl["plain"])
        let hp = d(v["http"])
        eq("http message", String(decoding: C.httpSigMessage(strv(hp["method"]), strv(hp["path"]), intv(hp["time"]), H(hp["body"])), as: UTF8.self), hp["message"])
        let sm = d(v["summary"])
        let got = C.textSummary(strv(sm["text"]))
        if got["chars"] != intv(sm["chars"]) || got["words"] != intv(sm["words"]) || got["lines"] != intv(sm["lines"]) { bad.append("summary") }
        return bad
    }

    /// Two engines in one process over the loopback interface: pair, copy both ways, refuse an outsider.
    static func loopback() -> [String] {
        final class Clip: ClipboardWriter {
            var text: String?
            weak var engine: Engine?
            func writeText(_ s: String) { text = s; engine?.localChangeStarted(); engine?.clipboardChanged(s) }
            var image: Data?
            func writeFiles(_ d: Data) { image = d }
            func willWrite(_ meta: [String: Any], from: String) {}
            func writeRich(_ r: RichText) { text = r.text }
            func writeOffer(_ meta: [String: Any], _ manifest: Data) { image = manifest }
            func writeImage(_ d: Data, mime: String) { image = d; engine?.localChangeStarted(); engine?.clipboardImage(d, mime: mime, width: 4032, height: 3024) }
        }
        final class UI: EngineUI {
            var sas = ""
            func stateChanged() {}
            func transfer(_ t: Transfer) {}
            func joinRequest(peer: [String: Any], sas: String, respond: @escaping (Bool) -> Void) { self.sas = sas; respond(true) }
            func log(_ line: [String: Any]) {}
            func removedFromGroup() {}
        }
        func wait(_ cond: () -> Bool, _ secs: Double = 8) -> Bool {
            let end = Date().addingTimeInterval(secs)
            while Date() < end { if cond() { return true }; Thread.sleep(forTimeInterval: 0.02) }
            return false
        }
        var bad: [String] = []
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("clipbridge-selftest-\(UUID().uuidString)")
        func make(_ name: String) -> (Engine, Clip, UI) {
            let clip = Clip(), ui = UI()
            let e = Engine(store: Store(dir: tmp.appendingPathComponent(name), name: name, platform: "mac", keychain: false), clip: clip, ui: ui)
            clip.engine = e
            keep.append(clip); keep.append(ui)
            return (e, clip, ui)
        }
        let (a, ca, ua) = make("alpha"), (b, cb, _) = make("bravo")
        // in-memory pipe pair standing in for a connection
        func pair() -> (QueuePipe, QueuePipe) {
            var x: QueuePipe!, y: QueuePipe!
            x = QueuePipe(kind: "network") { f in y.feed(f) }
            y = QueuePipe(kind: "network") { f in x.feed(f) }
            return (x, y)
        }
        let code = a.startInvite()
        let (j, v) = pair()
        spawn { a.handlePipe(v, initiator: false) }
        var seen = ""
        if !b.joinWithPipe(j, ikey: C.inviteKey(code), onSas: { s, _ in seen = s }) { bad.append("pairing") }
        if seen.count != 6 || seen != ua.sas { bad.append("matching number") }
        let (s1, s2) = pair()
        spawn { a.handlePipe(s1, initiator: true) }
        spawn { b.handlePipe(s2, initiator: false) }
        if !wait({ a.hasSession(b.meId) && b.hasSession(a.meId) }) { bad.append("session") }
        ca.text = "hello"; a.clipboardChanged("hello")
        if !wait({ cb.text == "hello" }) { bad.append("copy a to b") }
        let big = String(repeating: "0123456789abcdef\n", count: 60000)
        cb.text = big; b.clipboardChanged(big)
        if !wait({ ca.text == big }, 20) { bad.append("large copy b to a") }
        let photo = C.random(3 * 1024 * 1024)
        ca.image = photo
        a.clipboardImage(photo, mime: "image/jpeg", width: 4032, height: 3024)
        if !wait({ cb.image == photo }, 20) { bad.append("picture a to b") }
        if !wait({ b.lastCopy?.kind == "image" && b.lastCopy?.width == 4032 }) { bad.append("picture summary") }     // noted just after the write
        // December 2026: a picture over 32 MB goes as a file, sent when pasted (an offer of "Picture.png")
        cb.image = nil
        let huge = C.random(Limits.picturePush + 1024)
        a.localChangeStarted()
        a.clipboardImage(huge, mime: "image/png", width: 9000, height: 9000)
        if !wait({ cb.image.map { String(decoding: $0, as: UTF8.self).contains("Picture.png") } ?? false }, 20) { bad.append("big picture sent as a file") }
        if let r = a.speedTest(b.meId, kind: "network") {
            if r.up == nil || r.down == nil || r.pingMs == nil || r.upSize != 10 * 1024 * 1024 { bad.append("speed test") }
        } else { bad.append("speed test") }
        a.store.set("route_mode", "bluetooth")
        if a.route(b.meId) != nil { bad.append("bluetooth only") }
        a.store.set("route_mode", "auto")
        // December 2026: a copy that didn't go across is said so. The link goes; a copy made in the next moments names
        // bravo once the grace is over (5 s, shortened here); looking at it ends it; and when the link is back the
        // copy catches up and nothing is wrong any more.
        a.notDeliveredGrace = 0.4
        func said() -> String { a.notDelivered().map { $0.direction + " " + $0.peers.map { $0.name + ": " + $0.why }.joined(separator: ", ") } ?? "" }
        func unlink(_ p: QueuePipe, _ q: QueuePipe) {
            p.close(); q.close()
            if !wait({ !a.hasSession(b.meId) && !b.hasSession(a.meId) }) { bad.append("the link didn't end") }
        }
        func link() -> (QueuePipe, QueuePipe) {
            let (p, q) = pair()
            spawn { a.handlePipe(p, initiator: true) }
            spawn { b.handlePipe(q, initiator: false) }
            return (p, q)
        }
        unlink(s1, s2)
        ca.text = "while bravo was away"; a.clipboardChanged("while bravo was away")
        if said() != "" { bad.append("didn't go across, said too early: " + said()) }
        if !wait({ said() == "out bravo: gone" }, 3) { bad.append("didn't go across isn't said: " + said()) }
        let (s3, s4) = link()
        if !wait({ cb.text == "while bravo was away" }) { bad.append("catching up when the link is back") }
        if !wait({ said() == "" }, 3) { bad.append("it arrived, and didn't go across is still said") }
        unlink(s3, s4)
        ca.text = "away again"; a.clipboardChanged("away again")
        if !wait({ said() == "out bravo: gone" }, 3) { bad.append("didn't go across isn't said the second time: " + said()) }
        a.notDeliveredSeen()
        if said() != "" { bad.append("looked at, and still said") }
        let (s5, s6) = link()
        if !wait({ cb.text == "away again" && a.hasSession(b.meId) && b.hasSession(a.meId) }) { bad.append("linked again") }
        // December 2026 (PROTOCOL.md section 9b): a copy older than the 2 minutes (half a second here) isn't sent when
        // the link is back. Bravo is only told that it exists; nothing is written there until Get is pressed.
        let window = a.catchUpWindow
        a.catchUpWindow = 0.5; b.catchUpWindow = 0.5
        a.resumeItself()         // this test copies often enough to trip the breaker, which would hold the copy a moment
        unlink(s5, s6)
        ca.text = "made a while ago"; a.clipboardChanged("made a while ago")
        Thread.sleep(forTimeInterval: 0.8)
        _ = link()
        if !wait({ b.olderOffer() != nil }) { bad.append("an older copy isn't told") }
        if let o = b.olderOffer() {
            if o.name != "alpha" || o.kind != "text" || o.size != "made a while ago".utf8.count || o.age < 0.5 {
                bad.append("older copy, the offer: \(o.name) \(o.kind) \(o.size) \(o.age)")
            }
        }
        Thread.sleep(forTimeInterval: 0.3)
        if cb.text == "made a while ago" { bad.append("an older copy arrived by itself") }
        let got = b.getOlder()
        if !got.hasPrefix("Getting it from alpha") { bad.append("get older said: " + got) }
        if !wait({ cb.text == "made a while ago" }) { bad.append("get older didn't bring the copy") }
        if !wait({ b.olderOffer() == nil }, 3) { bad.append("the older copy is still offered after Get") }
        a.catchUpWindow = window; b.catchUpWindow = window
        if !wait({ a.hasSession(b.meId) && b.hasSession(a.meId) }) { bad.append("linked after get older") }
        // an outsider with its own group is refused
        let (o, _, _) = make("outsider")
        o.createGroup()
        let (o1, o2) = pair()
        spawn { a.handlePipe(o2, initiator: false) }
        if (try? sessionHandshake(o1, initiator: true, meId: o.meId, sign: o.store.sign, groupSecret: o.groupSecret()!, lookup: o.lookupSignPub)) != nil {
            bad.append("outsider got in")
        }
        // IPv6 (PROTOCOL.md section 3): the address rules, then two engines with no IPv4 at all, on ::1
        if NetAddr.parseHostPort("[2001:db8::20]:47866")?.0 != "2001:db8::20" || NetAddr.parseHostPort("[fd00::5]:1")?.1 != 1
            || NetAddr.parseHostPort("10.0.0.7:47866")?.0 != "10.0.0.7" || NetAddr.parseHostPort("[fe80::1]:47866") != nil
            || NetAddr.parseHostPort("[::1]:47866") != nil || NetAddr.parseHostPort("192.0.0.4:47866") != nil
            || NetAddr.parseHostPort("[2001:db8::20]47866") != nil || NetAddr.norm("::ffff:192.168.1.5") != "192.168.1.5"
            || NetAddr.bare("fe80::1%en0") != "fe80::1" || NetAddr.hostPort("2001:db8::5", 1) != "[2001:db8::5]:1" {
            bad.append("IPv6 address rules")
        }
        let (x, cx, _) = make("ipv6-x"), (y, cy, _) = make("ipv6-y")
        let lx = Lan(engine: x, loopbackOnly: true, ipv4: false)
        let ly = Lan(engine: y, loopbackOnly: true, ipv4: false)
        keep.append(lx); keep.append(ly)
        let code6 = x.startInvite()
        if let p6 = ly.findInvite(C.inviteKey(code6), timeout: 5, address: ("::1", lx.tcpPort)),
           y.joinWithPipe(p6, ikey: C.inviteKey(code6), onSas: { _, _ in }) {
            x.store.set("enabled", true); y.store.set("enabled", true)
            if !wait({ x.hasSession(y.meId) && y.hasSession(x.meId) }, 4) { ly.connect(ip: "::1", port: lx.tcpPort) }
            if !wait({ x.hasSession(y.meId) && y.hasSession(x.meId) }, 10) { bad.append("IPv6 member session") }
            else {
                cx.text = "over IPv6"; x.clipboardChanged("over IPv6")
                if !wait({ cy.text == "over IPv6" }) { bad.append("IPv6 copy x to y") }
                Thread.sleep(forTimeInterval: 1.6)
                cy.text = "and back"; y.clipboardChanged("and back")
                if !wait({ cx.text == "and back" }) { bad.append("IPv6 copy y to x") }
            }
        } else {
            bad.append("IPv6 pairing over ::1")
        }
        bad += keyNumber(tmp)
        bad += oneKey(make("one-p").0, make("one-q").0)
        try? FileManager.default.removeItem(at: tmp)
        return bad
    }

    /// The number exchange of key pairing (PROTOCOL.md section 6a, 0.5.5) over in-memory pipes: both sides show the same
    /// number, a bare 27 from the path doesn't count and the joiner's own does, and a side that shows one signing key and
    /// then signs with another (which is how the number could be chosen before) is caught, on either side.
    private static func keyNumber(_ tmp: URL) -> [String] {
        final class Box { let l = NSLock(); var s = "", ok = false, done = false
            func set(_ f: (Box) -> Void) { l.lock(); f(self); l.unlock() }
            var text: String { l.lock(); defer { l.unlock() }; return s }
            var isDone: Bool { l.lock(); defer { l.unlock() }; return done }
            var isOk: Bool { l.lock(); defer { l.unlock() }; return ok } }
        func wait(_ cond: () -> Bool, _ secs: Double) -> Bool {
            let end = Date().addingTimeInterval(secs)
            while Date() < end { if cond() { return true }; Thread.sleep(forTimeInterval: 0.02) }
            return false
        }
        func pair() -> (QueuePipe, QueuePipe) {
            var x: QueuePipe!, y: QueuePipe!
            x = QueuePipe(kind: "network") { f in y.feed(f) }
            y = QueuePipe(kind: "network") { f in x.feed(f) }
            return (x, y)
        }
        func store(_ name: String) -> Store {
            Store(dir: tmp.appendingPathComponent(name), name: name, platform: "mac", keychain: false)
        }
        var bad: [String] = []
        let sj = store("key-j"), sv = store("key-v"), sx = store("key-x")
        let ikey = C.random(32), sidJ = C.random(7), sidV = C.random(7)
        // honest on both sides: the same number
        let (x1, y1) = pair()
        let hv = KeyInviter(y1, ikey, sidJ, sidV, sv.me, sv.sign)
        let hj = KeyJoiner(x1, ikey, sidJ, sidV, sj.me, sj.sign)
        let shown = Box()
        spawn {
            let n = (try? hv.start()) ?? "failed"
            shown.set { $0.s = n }
        }
        let nj = (try? hj.start()) ?? ""
        if !wait({ !shown.text.isEmpty }, 5) || nj.count != 6 || nj != shown.text {
            bad.append("key number: the two numbers differ (\(nj) and \(shown.text))")
            return bad
        }
        // a bare 27 from the path doesn't count; the joiner's own does
        y1.feed(Data([0x27]))
        let bundle: [String: Any] = ["group_id": "g", "secret": "s", "members": [[String: Any]](), "removed": [String: Any]()]
        if hv.approve(bundle, timeout: 1) { bad.append("key number: a bare 27 counted") }
        let got27 = Box()
        spawn {
            let ok = hv.approve(bundle, timeout: 3)
            got27.set { $0.ok = ok; $0.done = true }
        }
        let f25 = try? x1.recv(3)
        let joined = try? hj.finish(timeout: 3)
        if f25?.first != 0x25 || strv(joined?["group_id"]) != "g" { bad.append("key number: the joiner didn't get the group") }
        if !wait({ got27.isDone }, 5) || !got27.isOk { bad.append("key number: the joiner's own 27 didn't count") }
        // an inviter that holds the invite key, shows one signing key in 4D and signs with another in 24
        let (x2, y2) = pair()
        let errJ = Box()
        spawn {
            var said = "no error"
            do { _ = try KeyJoiner(x2, ikey, sidJ, sidV, sj.me, sj.sign).start() } catch { said = "\(error)" }
            let w = said
            errJ.set { $0.s = w }
        }
        do {
            let f = Data(try y2.recv(5))
            guard f.count == 65, f.first == 0x4F else { throw ProtoError("no 4F") }
            let commit = f.subdata(in: 1..<33)
            let e = C.Key(), n = C.random(16)
            try y2.send(Data([0x4D]) + e.pub + n + sv.sign.pub)
            let r = Data(try y2.recv(5))
            guard r.count == 147, r.first == 0x4E else { throw ProtoError("no 4E") }
            let eJ = r.subdata(in: 1..<66), nJ = r.subdata(in: 66..<82), spJ = r.subdata(in: 82..<147)
            let th = keyTh(sidJ, sidV, commit, e.pub, n, sv.sign.pub, eJ, nJ, spJ)
            let k = C.hkdf(try e.dh(eJ), salt: ikey, info: th, 64)
            _ = try y2.recv(5)
            var mine = sx.me                                                // another identity, well signed
            mine["sig"] = C.b64(sx.sign.sign(Data("CB1 key V".utf8) + th))
            try y2.send(Data([0x24]) + C.seal(k.subdata(in: 32..<64), 0, jsonData(mine)))
        } catch { bad.append("key number, an inviter that changes its key: \(error)") }
        if !wait({ !errJ.text.isEmpty }, 5) || errJ.text != "not the identity it showed first" {
            bad.append("key number: an inviter that changed its signing key wasn't refused (\(errJ.text))")
        }
        // a joiner that commits to one signing key and signs with another
        let (x3, y3) = pair()
        let errV = Box()
        spawn {
            var said = "no error"
            do { _ = try KeyInviter(y3, ikey, sidJ, sidV, sv.me, sv.sign).start() } catch { said = "\(error)" }
            let w = said
            errV.set { $0.s = w }
        }
        do {
            let e = C.Key(), n = C.random(16)
            let commit = keyCommit(e.pub, n, sj.sign.pub)
            try x3.send(Data([0x4F]) + commit + C.hmac256(ikey, Data("CB1 key".utf8) + commit))
            let r = Data(try x3.recv(5))
            guard r.count == 147, r.first == 0x4D else { throw ProtoError("no 4D") }
            let eV = r.subdata(in: 1..<66), nV = r.subdata(in: 66..<82), spV = r.subdata(in: 82..<147)
            try x3.send(Data([0x4E]) + e.pub + n + sj.sign.pub)
            let th = keyTh(sidJ, sidV, commit, eV, nV, spV, e.pub, n, sj.sign.pub)
            let k = C.hkdf(try e.dh(eV), salt: ikey, info: th, 64)
            var mine = sx.me
            mine["sig"] = C.b64(sx.sign.sign(Data("CB1 key J".utf8) + th))
            try x3.send(Data([0x24]) + C.seal(k.subdata(in: 0..<32), 0, jsonData(mine)))
        } catch { bad.append("key number, a joiner that changes its key: \(error)") }
        if !wait({ !errV.text.isEmpty }, 5) || errV.text != "not the identity it committed to" {
            bad.append("key number: a joiner that changed its signing key wasn't refused (\(errV.text))")
        }
        // without the invite key nothing is answered, and a caller with the earlier exchange is told apart
        let firsts: [(Data, String)] = [(Data([0x4F]) + Data(count: 64), "wrong key"), (Data([0x21]) + Data(count: 64), pairOlder)]
        for (first, why) in firsts {
            let (x4, y4) = pair()
            try? x4.send(first)
            var said = "no error"
            do { _ = try KeyInviter(y4, ikey, sidJ, sidV, sv.me, sv.sign).start() } catch { said = "\(error)" }
            if said != why { bad.append("key number: a first frame \(first[0]) gave \"\(said)\"") }
        }
        return bad
    }

    /// One-key pairing (PROTOCOL.md section 6a) between two fresh engines on ::1: another key misses, a "no" on either
    /// machine lets nobody in, and two yeses to the same number pair them.
    private static func oneKey(_ p: Engine, _ q: Engine) -> [String] {
        let lp = Lan(engine: p, loopbackOnly: true, ipv4: false), lq = Lan(engine: q, loopbackOnly: true, ipv4: false)
        keep.append(lp); keep.append(lq)
        final class Seen { let l = NSLock(); var r = ["", ""], n = ["", ""]
            func set(_ f: (Seen) -> Void) { l.lock(); f(self); l.unlock() }
            var both: Bool { l.lock(); defer { l.unlock() }; return !r[0].isEmpty && !r[1].isEmpty } }
        func hold(_ kp: [Int], _ kq: [Int], _ yesP: Bool = true, _ yesQ: Bool = true) -> (String, Seen) {
            let s = Seen()
            if p.hold == nil { p.openHold() }
            if q.hold == nil { q.openHold() }
            guard let hp = p.hold, let hq = q.hold else { return ("not open", s) }
            p.holdSeen(flag: 0, sid: hq.sid, ip: "::1", port: lq.tcpPort)
            q.holdSeen(flag: 0, sid: hp.sid, ip: "::1", port: lp.tcpPort)
            p.holdRelease(keys: kp, ms: 1500, ask: { _, n, respond in s.set { $0.n[0] = n }; respond(yesP) }) { r, _ in s.set { $0.r[0] = r } }
            q.holdRelease(keys: kq, ms: 1690, ask: { _, n, respond in s.set { $0.n[1] = n }; respond(yesQ) }) { r, _ in s.set { $0.r[1] = r } }
            let end = Date().addingTimeInterval(20)
            while !s.both && Date() < end { Thread.sleep(forTimeInterval: 0.02) }
            return (s.r.joined(separator: " "), s)
        }
        var bad: [String] = []
        func check(_ what: String, _ got: String, _ want: String) { if got != want { bad.append("one key, \(what): \(got)") } }
        // December 2026: a machine up to 0.5.2 calls with the first exchange (0x41). It is answered 44 and nothing more:
        // the number that exchange led to could be steered. This machine's page says the other one has an older version;
        // no number is shown, nobody is in a group, and the pairing screen stays open.
        if p.hold == nil { p.openHold() }
        if q.hold == nil { q.openHold() }
        if let hp = p.hold, let hq = q.hold {
            p.holdSeen(flag: 0, sid: hq.sid, ip: "::1", port: lq.tcpPort)
            q.holdSeen(flag: 0, sid: hp.sid, ip: "::1", port: lp.tcpPort)
            let s = Seen()
            p.holdRelease(keys: [0x06], ms: 1500, ask: { _, n, respond in s.set { $0.n[0] = n }; respond(true) }) { r, note in
                s.set { $0.r[0] = r; $0.r[1] = note }
            }
            var caller: QueuePipe!, called: QueuePipe!
            caller = QueuePipe(kind: "network") { f in called.feed(f) }
            called = QueuePipe(kind: "network") { f in caller.feed(f) }
            let old: QueuePipe = caller, here: QueuePipe = called
            spawn { p.handlePipe(here, initiator: false) }
            try? old.send(Data([0x41]) + Data(count: 2 * Hold.size))
            if (try? old.recv(5)) != Data([0x44]) { bad.append("one key, an older version: 0x41 wasn't answered 44") }
            let end = Date().addingTimeInterval(20)
            while !s.both && Date() < end { Thread.sleep(forTimeInterval: 0.02) }
            s.set {
                if $0.r[0] != "miss" || !$0.r[1].contains("older version") { bad.append("one key, an older version: \($0.r[0]) \($0.r[1])") }
                if $0.n != ["", ""] { bad.append("one key, an older version: a number was shown") }
            }
            if !p.members().isEmpty || p.hold == nil { bad.append("one key, an older version: in a group, or the pairing screen closed") }
        } else { bad.append("one key, an older version: not open") }
        let miss = hold([0x06], [0x07])
        check("another key", miss.0, "miss miss")
        if miss.1.n != ["", ""] { bad.append("one key: a number shown on a miss") }
        check("one against two", hold([0x06], [0x06, 0x07]).0, "miss refused")
        check("no here", hold([0x06], [0x06], false, true).0, "closed closed")
        check("no there", hold([0x06], [0x06], true, false).0, "closed closed")
        if !p.members().isEmpty || !q.members().isEmpty { bad.append("one key: someone got in after a no") }
        var ok = hold([0x06], [0x06])
        if ok.0 == "miss miss" {                    // a busy machine can miss the few seconds this has: again, as a person would
            let why = (p.logSnapshot() + q.logSnapshot()).filter { strv($0["what"]) == "hold pairing" }.suffix(2).map { strv($0["note"]) }
            print("one key, the same key: missed once (\(why.joined(separator: "; "))), trying again")
            ok = hold([0x06], [0x06])
        }
        check("the same key", ok.0, "paired paired")
        if ok.1.n[0].count != 6 || ok.1.n[0] != ok.1.n[1] { bad.append("one key: the numbers differ") }
        if p.members().count != 1 || q.members().count != 1 { bad.append("one key: not in one group") }
        return bad
    }

    private static var keep: [AnyObject] = []
}
