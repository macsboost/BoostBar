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
        // December 2026 (section 6b): Pair with one machine ready
        let po = d(v["pair_one"])
        let oc = oneCommit(eI.pub, nI, sA.pub)
        eq("pair one commit", C.hex(oc), po["commit"])
        let oth = oneTh(H(po["sidJ"]), H(po["sidV"]), oc, eR.pub, nR, sB.pub, eI.pub, nI, sA.pub)
        eq("pair one th", C.hex(oth), po["th"])
        let ok1 = C.hkdf(shared, salt: Data(count: 32), info: oth, 64)
        eq("pair one kJ", C.hex(ok1.subdata(in: 0..<32)), po["kJ"])
        eq("pair one kV", C.hex(ok1.subdata(in: 32..<64)), po["kV"])
        eq("pair one sas", C.sas(oth, sA.pub, sB.pub), po["sas"])
        eq("pair one signed", C.hex(Data("CB1 one J".utf8) + oth) + C.hex(Data("CB1 one V".utf8) + oth), strv(po["signed_J"]) + strv(po["signed_V"]))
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
        bad += oneKey(make("one-p").0, make("one-q").0)
        bad += pairOne((1...8).map { make("pair-\($0)").0 })
        try? FileManager.default.removeItem(at: tmp)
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

    /// December 2026 (PROTOCOL.md section 6b): with one machine ready, Pair on one goes straight to the number. Fresh
    /// engines on ::1 each time: two yeses to the same number pair them, and a "no" on either machine lets nobody in.
    private static func pairOne(_ e: [Engine]) -> [String] {
        final class Seen { let l = NSLock(); var r = ["", ""], n = ["", ""]
            func set(_ f: (Seen) -> Void) { l.lock(); f(self); l.unlock() }
            var both: Bool { l.lock(); defer { l.unlock() }; return !r[0].isEmpty && !r[1].isEmpty } }
        func press(_ p: Engine, _ q: Engine, _ yesP: Bool = true, _ yesQ: Bool = true) -> (String, Seen) {
            let s = Seen()
            let lp = Lan(engine: p, loopbackOnly: true, ipv4: false), lq = Lan(engine: q, loopbackOnly: true, ipv4: false)
            keep.append(lp); keep.append(lq)
            p.openHold(); q.openHold()
            guard let hp = p.hold, let hq = q.hold else { return ("not open", s) }
            p.holdListen(ask: { _, n, respond in s.set { $0.n[0] = n }; respond(yesP) }) { r, _ in s.set { $0.r[0] = r } }
            q.holdListen(ask: { _, n, respond in s.set { $0.n[1] = n }; respond(yesQ) }) { r, _ in s.set { $0.r[1] = r } }
            p.holdSeen(flag: 0, sid: hq.sid, ip: "::1", port: lq.tcpPort)
            q.holdSeen(flag: 0, sid: hp.sid, ip: "::1", port: lp.tcpPort)
            if p.holdOne() == nil || q.holdOne() == nil { return ("no Pair offered", s) }
            p.holdPairOne(ask: { _, n, respond in s.set { $0.n[0] = n }; respond(yesP) }) { r, _ in s.set { $0.r[0] = r } }
            let end = Date().addingTimeInterval(20)
            while !s.both && Date() < end { Thread.sleep(forTimeInterval: 0.02) }
            return (s.r.joined(separator: " "), s)
        }
        var bad: [String] = []
        guard e.count == 8 else { return ["pair one: engines"] }
        func check(_ what: String, _ got: String, _ want: String) { if got != want { bad.append("pair one, \(what): \(got)") } }
        let ok = press(e[0], e[1])
        check("both say yes", ok.0, "paired paired")
        if ok.1.n[0].count != 6 || ok.1.n[0] != ok.1.n[1] { bad.append("pair one: the numbers differ") }
        let ga = strv(e[0].group?["id"]), gb = strv(e[1].group?["id"])
        if ga.isEmpty || ga != gb || e[0].members().count != 1 || e[1].members().count != 1 { bad.append("pair one: not in one group") }
        check("no here", press(e[2], e[3], false, true).0, "closed closed")
        check("no there", press(e[4], e[5], true, false).0, "closed closed")
        if e[2...5].contains(where: { !$0.members().isEmpty }) { bad.append("pair one: someone got in after a no") }
        if e[2...5].contains(where: { $0.hold != nil }) { bad.append("pair one: a pairing screen stayed open after a no") }
        // Anyone on the network can call and hang up: that costs a try and Pair for that machine, but the pairing screen
        // stays open and no number is shown. The stranger uses the first machine's screen id, as its beacon gives it.
        let a = e[6], b = e[7], s = Seen()
        let la = Lan(engine: a, loopbackOnly: true, ipv4: false), lb = Lan(engine: b, loopbackOnly: true, ipv4: false)
        keep.append(la); keep.append(lb)
        a.openHold(); b.openHold()
        if let ha = a.hold, let hb = b.hold {
            b.holdListen(ask: { _, n, respond in s.set { $0.n[1] = n }; respond(true) }) { r, _ in s.set { $0.r[1] = r } }
            let call = Data([0x4a, 0]) + ha.sid + hb.sid
            b.holdSeen(flag: 0, sid: ha.sid, ip: "::1", port: la.tcpPort)
            if let pipe = la.dial("::1", lb.tcpPort) {
                let got = (try? pipe.send(call)) != nil ? (try? pipe.recv(5)).map { Data($0) } : nil
                pipe.close()
                if got != Data([0x4b]) { bad.append("pair one, a call that hangs up: not answered") }
                let end = Date().addingTimeInterval(20)
                while s.r[1].isEmpty && Date() < end { Thread.sleep(forTimeInterval: 0.02) }
                check("a call that hangs up", s.r[1], "miss")
                if !s.n[1].isEmpty { bad.append("pair one: a number shown for a call that hung up") }
                if b.hold !== hb || hb.tries != Hold.tries - 1 { bad.append("pair one: a call that hung up closed the screen, or cost no try") }
                b.holdSeen(flag: 0, sid: ha.sid, ip: "::1", port: la.tcpPort)
                if b.holdOne() != nil { bad.append("pair one: Pair still offered after a call that hung up") }
                if let again = la.dial("::1", lb.tcpPort) {
                    let said = (try? again.send(call)) != nil ? (try? again.recv(5)).map { Data($0) } : nil
                    again.close()
                    if said != Data([0x44]) { bad.append("pair one: a second call from it was answered") }
                } else { bad.append("pair one: the second call didn't connect") }
            } else { bad.append("pair one: the stranger didn't connect") }
        } else { bad.append("pair one: not open") }
        a.closeHold(); b.closeHold()
        return bad
    }

    private static var keep: [AnyObject] = []
}
