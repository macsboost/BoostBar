// The optional biz-cord account: linking, the relay and remote joining. Mirrors clipbridge/linux/clipbridge/relay.py.
import Foundation

struct RelayError: Error, CustomStringConvertible {
    let code: Int, error: String
    var description: String { error }
}

final class RelayClient: Transport, RelayLike {
    let engine: Engine
    private(set) var machines: [String: [String: Any]] = [:]
    private(set) var usage: [String: Any]?
    private var pipes: [String: RelayPipe] = [:]
    private var probes: [String: (DispatchSemaphore, (String) -> Void)] = [:]
    private(set) var linkState: (code: String, url: String)?
    private(set) var error: String?
    private let wake = DispatchSemaphore(value: 0)
    private var busy = 0
    private var refreshed: TimeInterval = 0
    private let lock = NSLock()
    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 45
        return URLSession(configuration: c)
    }()

    init(engine: Engine) {
        self.engine = engine
        engine.relay = self
        engine.transports.append(self)
        spawn { self.loop() }
    }

    var base: String {
        var s = strv(engine.store.get("relay_url"))
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }
    var linked: Bool { engine.store.bool("linked") }

    @discardableResult
    func call(_ method: String, _ path: String, _ obj: [String: Any]? = nil, auth: Bool = true) throws -> [String: Any] {
        guard let url = URL(string: base + path) else { throw RelayError(code: 0, error: "bad url") }
        let body = obj.map { jsonData($0) } ?? Data()
        var req = URLRequest(url: url)
        req.httpMethod = method
        if method == "POST" { req.httpBody = body }
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if auth {
            let t = Int(now())
            let full = url.path + (url.query.map { "?" + $0 } ?? "")
            let sig = engine.store.sign.sign(C.httpSigMessage(method, full, t, body))
            req.setValue(engine.meId, forHTTPHeaderField: "X-CB-Machine")
            req.setValue(String(t), forHTTPHeaderField: "X-CB-Time")
            req.setValue(C.b64(sig), forHTTPHeaderField: "X-CB-Sig")
        }
        let sem = DispatchSemaphore(value: 0)
        var out: (Data?, URLResponse?, Error?) = (nil, nil, nil)
        session.dataTask(with: req) { d, r, e in out = (d, r, e); sem.signal() }.resume()
        sem.wait()
        guard let http = out.1 as? HTTPURLResponse else {
            throw RelayError(code: 0, error: "offline: \(out.2?.localizedDescription ?? "no answer")")
        }
        let d = (out.0.flatMap { try? jsonDict($0) }) ?? [:]
        if let u = d["usage"] as? [String: Any] { usage = u }
        if http.statusCode != 200 {
            if http.statusCode == 401 && auth {
                engine.store.set("linked", false)
                engine.ui?.stateChanged()
            }
            throw RelayError(code: http.statusCode, error: (d["error"] as? String) ?? "http \(http.statusCode)")
        }
        return d
    }

    // MARK: linking
    /// Starts linking; `openURL` opens the browser. Returns the code shown on the web page.
    func link(openURL: (URL) -> Void) throws -> String {
        let me = engine.me
        let r = try call("POST", "/link/start", ["machine_id": engine.meId, "sign_pub": strv(me["sign_pub"]),
                                                 "agree_pub": strv(me["agree_pub"]), "name": strv(me["name"]),
                                                 "platform": strv(me["platform"])], auth: false)
        let code = strv(r["code"]), linkId = strv(r["link_id"])
        linkState = (code, strv(r["url"]))
        engine.ui?.stateChanged()
        if let u = URL(string: strv(r["url"])) { openURL(u) }
        let expires = Double(max(60, intv(r["expires_in"]))), interval = Double(max(1, intv(r["interval"])))
        spawn {
            let end = now() + expires
            while now() < end, self.linkState != nil {
                Thread.sleep(forTimeInterval: interval)
                guard let s = try? self.call("GET", "/link/status?link_id=" + linkId, auth: false) else { continue }
                let st = strv(s["status"])
                if st == "approved" {
                    self.engine.store.set("linked", true)
                    self.engine.log(["what": "linked to account", "src": "relay"])
                    break
                }
                if st == "denied" || st == "expired" { break }
            }
            self.linkState = nil
            self.refresh(force: true)
            self.wake.signal()
            self.engine.ui?.stateChanged()
        }
        return code
    }

    func unlink() {
        _ = try? call("POST", "/unlink", [:])
        engine.store.set("linked", false)
        machines = [:]
        engine.ui?.stateChanged()
    }

    func refresh(force: Bool = false) {
        if !linked || (!force && now() - refreshed < 60) { return }
        refreshed = now()
        do {
            let r = try call("GET", "/machines")
            var m: [String: [String: Any]] = [:]
            for e in (r["machines"] as? [[String: Any]]) ?? [] { m[strv(e["machine_id"])] = e }
            machines = m
            error = nil
        } catch let e {
            error = "\(e)"
        }
        engine.ui?.stateChanged()
    }

    func canReach(_ mid: String) -> Bool { linked && machines[mid] != nil }

    // MARK: sending
    private func sealed(_ member: [String: Any], _ obj: [String: Any]) throws -> Data {
        guard let pub = C.unb64(strv(member["agree_pub"])) else { throw ProtoError("bad member") }
        return try C.sealTo(engine.store.agree, engine.meId, pub, strv(member["id"]), jsonData(obj))
    }

    func sendCopy(member: [String: Any], obj: [String: Any]) throws {
        try call("POST", "/send", ["to": [strv(member["id"])], "kind": "copy", "payload": C.b64(try sealed(member, obj))])
    }

    func sendMembers(_ msg: [String: Any]) {
        guard linked else { return }
        for m in engine.members() where machines[strv(m["id"])] != nil && !engine.hasSession(strv(m["id"])) {
            if let boxed = try? sealed(m, msg) {
                _ = try? call("POST", "/send", ["to": [strv(m["id"])], "kind": "control", "payload": C.b64(Data([0x43]) + boxed)])
            }
        }
    }

    fileprivate func control(_ to: [String], _ payload: Data) throws {
        try call("POST", "/send", ["to": to, "kind": "control", "payload": C.b64(payload)])
    }

    // MARK: polling
    private func needed() -> Bool {
        guard linked, engine.store.bool("enabled") else { return false }
        lock.lock(); let b = busy > 0 || !pipes.isEmpty; lock.unlock()
        if b || engine.inviteOpen() != nil { return true }
        return engine.members().contains { machines[strv($0["id"])] != nil && !engine.hasSession(strv($0["id"])) }
    }

    func groupChanged() { wake.signal() }
    func inviteChanged() { wake.signal() }

    private func loop() {
        while true {
            if !linked { _ = wake.wait(timeout: .now() + 5); continue }
            refresh()
            if !needed() { _ = wake.wait(timeout: .now() + 5); continue }
            do {
                let r = try call("GET", "/inbox?wait=20")
                error = nil
                for m in (r["messages"] as? [[String: Any]]) ?? [] { onMessage(m) }
                let wait = (r["retry_after"] as? NSNumber)?.doubleValue ?? 3
                if wait > 0 { _ = wake.wait(timeout: .now() + wait) }
            } catch let e {
                error = "\(e)"
                _ = wake.wait(timeout: .now() + 10)
            }
        }
    }

    private func onMessage(_ m: [String: Any]) {
        let from = strv(m["from"])
        guard let payload = C.unb64(strv(m["payload"])), !payload.isEmpty else { return }
        let kind = strv(m["kind"])
        if kind == "copy" || payload[0] == 0x43 {
            let boxed = payload[0] == 0x43 ? Data(payload.dropFirst()) : payload
            guard let entry = engine.members().first(where: { strv($0["id"]) == from }),
                  let pub = C.unb64(strv(entry["agree_pub"])),
                  let plain = try? C.openFrom(engine.store.agree, engine.meId, pub, from, boxed),
                  let obj = try? jsonDict(plain) else {
                engine.log(["what": "refused", "src": "relay", "note": "not a member of this group"])
                return
            }
            if strv(obj["t"]) == "copy" && kind == "copy" {
                engine.onRelayCopy(from: from, obj)
            } else if strv(obj["t"]) == "members" {
                engine.mergeMembers(obj, from: from)
            }
            return
        }
        guard payload.count >= 9 else { return }
        let pid = C.hex(payload.subdata(in: 1..<9))
        switch payload[0] {
        case 0x41:
            guard payload.count >= 17, let inv = engine.inviteOpen(), payload.subdata(in: 9..<17) == C.inviteTag(inv.key) else { return }
            lock.lock(); let known = pipes[pid] != nil; lock.unlock()
            if known { return }
            let pipe = RelayPipe(client: self, peer: from, pid: pid)
            lock.lock(); pipes[pid] = pipe; lock.unlock()
            try? control([from], Data([0x42]) + C.unhex(pid))
            spawn {
                guard let first = try? pipe.recv(hsTimeout) else { pipe.close(); return }
                self.engine.handlePairingPipe(ReplayPipe(pipe, first: first))
            }
        case 0x42:
            lock.lock(); let w = probes[pid]; lock.unlock()
            if let w = w { w.1(from); w.0.signal() }
        case 0x40:
            lock.lock(); let p = pipes[pid]; lock.unlock()
            if let p = p, p.peer == from, payload.count >= 13 {
                p.arrived(C.readU32(payload.subdata(in: 9..<13)), payload.subdata(in: 13..<payload.count))
            }
        default:
            break
        }
    }

    func findInvite(_ ikey: Data, timeout: TimeInterval) -> Pipe? {
        guard linked else { return nil }
        refresh(force: true)
        let others = machines.keys.filter { $0 != engine.meId }
        if others.isEmpty { return nil }
        let pid = C.random(8), pidHex = C.hex(pid)
        let sem = DispatchSemaphore(value: 0)
        var from: String?
        lock.lock()
        probes[pidHex] = (sem, { f in if from == nil { from = f } })
        busy += 1
        lock.unlock()
        wake.signal()
        defer { lock.lock(); probes.removeValue(forKey: pidHex); busy -= 1; lock.unlock() }
        guard (try? control(others, Data([0x41]) + pid + C.inviteTag(ikey))) != nil,
              sem.wait(timeout: .now() + timeout) == .success, let f = from else { return nil }
        let pipe = RelayPipe(client: self, peer: f, pid: pidHex)
        lock.lock(); pipes[pidHex] = pipe; lock.unlock()
        return pipe
    }

    fileprivate func pipeClosed(_ pid: String) {
        lock.lock(); pipes.removeValue(forKey: pid); lock.unlock()
        wake.signal()
    }
}

/// An ordered pipe carried as relay control messages: 0x40 | pipe id (8) | seq (u32) | frame.
final class RelayPipe: QueuePipe {
    weak var client: RelayClient?
    let peer: String, pid: String
    private var sseq: UInt32 = 0, rseq: UInt32 = 0
    private var held: [UInt32: Data] = [:]
    private let l = NSLock()

    init(client: RelayClient, peer: String, pid: String) {
        self.client = client; self.peer = peer; self.pid = pid
        weak var me: RelayPipe?
        super.init(kind: "relay") { frame in
            guard let p = me, let c = p.client else { throw PipeClosed("closed") }
            p.l.lock(); let seq = p.sseq; p.sseq += 1; p.l.unlock()
            do {
                try c.control([p.peer], Data([0x40]) + C.unhex(p.pid) + C.u32be(seq) + frame)
            } catch {
                throw PipeClosed("\(error)")
            }
        }
        me = self
    }

    func arrived(_ seq: UInt32, _ frame: Data) {
        l.lock()
        held[seq] = frame
        var ready: [Data] = []
        while let f = held.removeValue(forKey: rseq) { ready.append(f); rseq += 1 }
        l.unlock()
        ready.forEach { feed($0) }
    }

    override func didClose() { client?.pipeClosed(pid) }
}
