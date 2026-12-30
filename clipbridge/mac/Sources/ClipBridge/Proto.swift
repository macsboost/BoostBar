// Pipes, the member session and the pairing handshake. Mirrors clipbridge/linux/clipbridge/proto.py.
// Everything is written as blocking calls run on background threads, the same shape on every platform.
import Foundation

let maxFrame = 1 << 20
let hsTimeout: TimeInterval = 15

struct PipeClosed: Error, CustomStringConvertible {
    let description: String
    init(_ s: String) { description = s }
}

protocol Pipe: AnyObject {
    var kind: String { get }
    var peerIP: String? { get }
    func send(_ b: Data) throws
    func recv(_ timeout: TimeInterval?) throws -> Data
    func close()
}

extension Pipe { var peerIP: String? { nil } }

func jsonData(_ obj: Any) -> Data { (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8) }

func jsonDict(_ d: Data) throws -> [String: Any] {
    guard let o = try JSONSerialization.jsonObject(with: d) as? [String: Any] else { throw ProtoError("not an object") }
    return o
}

func intv(_ a: Any?) -> Int {
    if let n = a as? NSNumber { return n.intValue }
    if let s = a as? String { return Int(s) ?? 0 }
    return 0
}

func strv(_ a: Any?) -> String { (a as? String) ?? "" }

final class TcpPipe: Pipe {
    let kind = "network"
    private let fd: Int32
    private let wl = NSLock()
    private var closed = false

    let peerIP: String?
    var remoteListen: String?          // Lan.key(ip, port) this connection was dialed to

    init(fd: Int32) {
        self.fd = fd
        var st = sockaddr_storage()
        var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let ok = withUnsafeMutablePointer(to: &st) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(fd, $0, &len) } } == 0
        peerIP = ok ? NetAddr.string(&st) : nil
        var one: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    /// A TCP connection to an IPv4 or IPv6 address given as text; an IPv6 link-local address carries its interface
    /// ("fe80::1%en0"), which getaddrinfo turns into the scope id.
    static func connect(_ ip: String, _ port: UInt16, timeout: TimeInterval = 5) -> TcpPipe? {
        var hints = addrinfo()
        hints.ai_flags = AI_NUMERICHOST | AI_NUMERICSERV
        hints.ai_socktype = SOCK_STREAM
        hints.ai_family = AF_UNSPEC
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(ip, String(port), &hints, &res) == 0, let ai = res else { return nil }
        defer { freeaddrinfo(res) }
        let fd = socket(ai.pointee.ai_family, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        if Darwin.connect(fd, ai.pointee.ai_addr, ai.pointee.ai_addrlen) != 0 { Darwin.close(fd); return nil }
        var none = timeval(tv_sec: 0, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &none, socklen_t(MemoryLayout<timeval>.size))
        let p = TcpPipe(fd: fd)
        p.remoteListen = Lan.key(ip, port)
        return p
    }

    func send(_ b: Data) throws {
        wl.lock(); defer { wl.unlock() }
        let all = C.u32be(UInt32(b.count)) + b
        try all.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
            var off = 0
            while off < all.count {
                let n = Darwin.send(fd, p.baseAddress! + off, all.count - off, 0)
                if n <= 0 { throw PipeClosed("send failed") }
                off += n
            }
        }
    }

    private func read(_ n: Int) throws -> Data {
        var buf = [UInt8](repeating: 0, count: n)
        var got = 0
        while got < n {
            let r = buf.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress! + got, n - got, 0) }
            if r == 0 { throw PipeClosed("eof") }
            if r < 0 { throw PipeClosed(errno == EAGAIN ? "timeout" : "recv failed") }
            got += r
        }
        return Data(buf)
    }

    func recv(_ timeout: TimeInterval?) throws -> Data {
        let t = timeout ?? 0
        var tv = timeval(tv_sec: Int(t), tv_usec: Int32((t - floor(t)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let n = Int(C.readU32(try read(4)))
        if n > maxFrame { throw PipeClosed("frame too big") }
        return n == 0 ? Data() : try read(n)
    }

    func close() {
        wl.lock(); defer { wl.unlock() }
        if closed { return }
        closed = true
        shutdown(fd, SHUT_RDWR)
        Darwin.close(fd)
    }
}

/// A pipe fed by callbacks (Bluetooth pieces). `out` is called with each frame to send.
class QueuePipe: Pipe {
    let kind: String
    var peerId: String?                // set once the handshake says which member is at the other end
    private let out: (Data) throws -> Void
    private var q: [Data?] = []
    private let cond = NSCondition()
    private(set) var closed = false

    init(kind: String, out: @escaping (Data) throws -> Void) {
        self.kind = kind
        self.out = out
    }

    func feed(_ frame: Data) {
        cond.lock(); q.append(frame); cond.signal(); cond.unlock()
    }

    func send(_ b: Data) throws {
        if closed { throw PipeClosed("closed") }
        try out(b)
    }

    func recv(_ timeout: TimeInterval?) throws -> Data {
        cond.lock(); defer { cond.unlock() }
        let end = timeout.map { Date().addingTimeInterval($0) }
        while q.isEmpty {
            if let e = end {
                if !cond.wait(until: e) && q.isEmpty { throw PipeClosed("timeout") }
            } else {
                cond.wait()
            }
        }
        guard let f = q.removeFirst() else {
            q.insert(nil, at: 0)
            throw PipeClosed("closed")
        }
        return f
    }

    func close() {
        cond.lock()
        if !closed { closed = true; q.append(nil); cond.broadcast() }
        cond.unlock()
        didClose()
    }

    func didClose() {}
}

/// Turns a byte stream back into length-prefixed frames.
final class Deframer {
    private var buf = Data()

    func push(_ data: Data) throws -> [Data] {
        buf.append(data)
        var out: [Data] = []
        while buf.count >= 4 {
            let n = Int(C.readU32(buf))
            if n > maxFrame { throw ProtoError("frame too big") }
            if buf.count < 4 + n { break }
            out.append(Data(buf.subdata(in: (buf.startIndex + 4)..<(buf.startIndex + 4 + n))))
            buf = Data(buf.subdata(in: (buf.startIndex + 4 + n)..<buf.endIndex))
        }
        return out
    }
}

func frame(_ b: Data) -> Data { C.u32be(UInt32(b.count)) + b }

/// A pipe with one frame pushed back onto the front.
final class ReplayPipe: Pipe {
    private let p: Pipe
    private var first: Data?
    var kind: String { p.kind }
    var peerIP: String? { p.peerIP }
    init(_ p: Pipe, first: Data) { self.p = p; self.first = first }
    func send(_ b: Data) throws { try p.send(b) }
    func recv(_ timeout: TimeInterval?) throws -> Data {
        if let f = first { first = nil; return f }
        return try p.recv(timeout)
    }
    func close() { p.close() }
}

enum Incoming {
    case json([String: Any])
    case chunk(Data, Data)
}

/// A short label for a frame in the Bluetooth trace: the message type, or the piece size.
func describePlain(_ plain: Data) -> String {
    if plain.first == UInt8(ascii: "J"), let s = String(data: plain.dropFirst(), encoding: .utf8),
       let r = s.range(of: "\"t\":\""), let e = s[r.upperBound...].firstIndex(of: "\"") {
        return "msg " + String(s[r.upperBound..<e])
    }
    return plain.first == UInt8(ascii: "J") ? "msg ?" : "data \(max(0, plain.count - 9)) B"
}

/// An authenticated, encrypted connection to one member.
final class Session {
    let pipe: Pipe
    let peerId: String
    let initiator: Bool
    private let ks: Data, kr: Data
    private var ns: UInt64 = 1, nr: UInt64 = 1
    private let wl = NSLock()
    var probe: (String, Date, Int)?
    private(set) var sentBytes = 0, recvBytes = 0
    var tracer: ((String, String) -> Void)?
    var remoteListen: String?          // "ip:port" the member at the other end listens on, from its hello      // set while a Bluetooth trace runs: tracer(where, detail)
    private(set) var lastRecv = Date()
    var lastPing = Date()
    var pingDone = Date.distantPast    // when the last keepalive ping actually went out
    var rttMs: Double?                 // round trip of the last keepalive ping, for the hover panel
    private var copies = Set<String>() // ids of the copies started on this connection
    private let cl = NSLock()

    /// True the first time a copy is started on this connection, false after: a late hello's catch-up must not send
    /// again a copy already going, or the receiver gets both mixed into one and refuses it as too long.
    func claimCopy(_ id: String) -> Bool {
        cl.lock(); defer { cl.unlock() }
        return copies.insert(id).inserted
    }

    func counters() -> String {
        String(format: "in %d B, out %d B, last heard %.0f s ago", recvBytes, sentBytes, Date().timeIntervalSince(lastRecv))
    }

    init(pipe: Pipe, peerId: String, kSend: Data, kRecv: Data, initiator: Bool) {
        self.pipe = pipe; self.peerId = peerId; ks = kSend; kr = kRecv; self.initiator = initiator
    }

    var kind: String { pipe.kind }

    func sendJSON(_ obj: [String: Any]) throws { try sendPlain(Data("J".utf8) + jsonData(obj)) }
    func sendChunk(_ tid: Data, _ data: Data) throws { try sendPlain(Data("C".utf8) + tid + data) }

    private func sendPlain(_ plain: Data) throws {
        wl.lock(); defer { wl.unlock() }
        let n = ns
        ns += 1
        let f = Data([0x10]) + (try C.seal(ks, n, plain))
        let t0 = Date()
        do {
            try pipe.send(f)
        } catch {
            tracer?("frame out", String(format: "#%llu %@ %d B FAILED after %.0f ms", n, describePlain(plain), f.count, Date().timeIntervalSince(t0) * 1000))
            // Part of the frame may be on the wire: the stream can't be trusted any more, so the connection ends
            // (and is made again) instead of jamming silently.
            pipe.close()
            throw error
        }
        sentBytes += f.count
        tracer?("frame out", String(format: "#%llu %@ %d B sent in %.1f ms", n, describePlain(plain), f.count, Date().timeIntervalSince(t0) * 1000))
    }

    func recv(_ timeout: TimeInterval?) throws -> Incoming {
        let f = try pipe.recv(timeout)
        let gap = Date().timeIntervalSince(lastRecv)
        lastRecv = Date()
        recvBytes += f.count
        guard f.first == 0x10 else { throw ProtoError("unexpected frame") }
        let plain = Data(try C.open(kr, nr, Data(f.dropFirst())))
        nr += 1
        tracer?("frame in", String(format: "#%llu %@ %d B, %.0f ms after the last", nr - 1, describePlain(plain), f.count, gap * 1000))
        if plain.first == UInt8(ascii: "J") { return .json(try jsonDict(Data(plain.dropFirst()))) }
        if plain.first == UInt8(ascii: "C"), plain.count >= 9 {
            return .chunk(plain.subdata(in: 1..<9), plain.subdata(in: 9..<plain.count))
        }
        throw ProtoError("bad payload")
    }

    func close() { pipe.close() }
}

func expect(_ pipe: Pipe, _ typ: UInt8, _ length: Int? = nil, timeout: TimeInterval = hsTimeout) throws -> Data {
    let f = Data(try pipe.recv(timeout))
    guard f.first == typ, length == nil || f.count == 1 + length! else {
        throw ProtoError("expected frame \(typ)")
    }
    return Data(f.dropFirst())
}

/// 0.4.13: a failed handshake says which step it stalled at and after how long ("refused: timeout" alone didn't).
func sessionHandshake(_ pipe: Pipe, initiator: Bool, meId: String, sign: C.Key, groupSecret: Data,
                      lookup: (String) -> Data?) throws -> Session {
    let t0 = Date()
    var step = initiator ? "sending our key (frame 1)" : "waiting for its key (frame 1)"
    do {
        return try sessionHandshakeSteps(pipe, initiator: initiator, meId: meId, sign: sign, groupSecret: groupSecret,
                                         lookup: lookup) { step = $0 }
    } catch let err as ProtoError where "\(err)".contains("not a member") {
        throw err
    } catch {
        throw ProtoError(String(format: "%@ at step: %@, after %.1f s", "\(error)", step, Date().timeIntervalSince(t0)))
    }
}

private func sessionHandshakeSteps(_ pipe: Pipe, initiator: Bool, meId: String, sign: C.Key, groupSecret: Data,
                                   lookup: (String) -> Data?, at: (String) -> Void) throws -> Session {
    let e = C.Key()
    let n = C.random(16)
    let eI: Data, nI: Data, eR: Data, nR: Data, peerE: Data
    if initiator {
        try pipe.send(Data([0x01]) + e.pub + n)
        at("waiting for its key (frame 2)")
        let r = try expect(pipe, 0x02, 81)
        eI = e.pub; nI = n; eR = r.subdata(in: 0..<65); nR = r.subdata(in: 65..<81); peerE = eR
    } else {
        let r = try expect(pipe, 0x01, 81)
        at("sending our key (frame 2)")
        try pipe.send(Data([0x02]) + e.pub + n)
        eI = r.subdata(in: 0..<65); nI = r.subdata(in: 65..<81); eR = e.pub; nR = n; peerE = eI
    }
    let th = C.sha256(Data("CB1 session".utf8) + eI + nI + eR + nR)
    guard let shared = try? e.dh(peerE) else { throw ProtoError("bad key") }
    let k = C.hkdf(shared, salt: groupSecret, info: th, 64)
    let kI = k.subdata(in: 0..<32), kR = k.subdata(in: 32..<64)
    let mine = Data((initiator ? "CB1 auth I" : "CB1 auth R").utf8)
    let theirs = Data((initiator ? "CB1 auth R" : "CB1 auth I").utf8)
    let kSend = initiator ? kI : kR, kRecv = initiator ? kR : kI
    let auth = jsonData(["id": meId, "sig": C.b64(sign.sign(mine + th))])
    at("sending our proof (frame 3)")
    try pipe.send(Data([0x03]) + C.seal(kSend, 0, auth))
    at("waiting for its proof (frame 3)")
    let boxed = try expect(pipe, 0x03)
    guard let plain = try? C.open(kRecv, 0, boxed), let peer = try? jsonDict(plain),
          let sig = C.unb64(strv(peer["sig"])) else { throw ProtoError("not a member of this group") }
    let pid = strv(peer["id"])
    guard pid != meId, let pub = lookup(pid), C.verify(pub, theirs + th, sig) else {
        throw ProtoError("not a member of this group")
    }
    return Session(pipe: pipe, peerId: pid, kSend: kSend, kRecv: kRecv, initiator: initiator)
}

/// Validates a member entry received during pairing and returns it without the signature.
func checkEntry(_ e: [String: Any], signed: Data) throws -> [String: Any] {
    guard let sp = C.unb64(strv(e["sign_pub"])), let ap = C.unb64(strv(e["agree_pub"])), sp.count == 65, ap.count == 65,
          strv(e["id"]) == C.memberId(sp, ap), let sig = C.unb64(strv(e["sig"])), C.verify(sp, signed, sig) else {
        throw ProtoError("bad identity")
    }
    return ["id": strv(e["id"]), "sign_pub": strv(e["sign_pub"]), "agree_pub": strv(e["agree_pub"]),
            "name": String(strv(e["name"]).prefix(64)), "platform": String(strv(e["platform"]).prefix(16)),
            "added": intv(e["added"])]
}

class PairingJoiner {
    let pipe: Pipe, ikey: Data, me: [String: Any], sign: C.Key
    var sas = ""
    var peer: [String: Any] = [:]
    fileprivate var kV = Data()

    init(_ pipe: Pipe, _ ikey: Data, _ me: [String: Any], _ sign: C.Key) {
        self.pipe = pipe; self.ikey = ikey; self.me = me; self.sign = sign
    }

    func start() throws -> String {
        let e = C.Key(), n = C.random(16)
        let commit = C.sha256(e.pub + n)
        try pipe.send(Data([0x21]) + commit + C.hmac256(ikey, Data("CB1 pair".utf8) + commit))
        let r = try expect(pipe, 0x22, 81)
        let eV = r.subdata(in: 0..<65), nV = r.subdata(in: 65..<81)
        try pipe.send(Data([0x23]) + e.pub + n)
        let th = C.sha256(Data("CB1 pairing".utf8) + commit + eV + nV + e.pub + n)
        let k = C.hkdf(try e.dh(eV), salt: ikey, info: th, 64)
        let kJ = k.subdata(in: 0..<32)
        kV = k.subdata(in: 32..<64)
        var mine = me
        mine["sig"] = C.b64(sign.sign(Data("CB1 pair J".utf8) + th))
        try pipe.send(Data([0x24]) + C.seal(kJ, 0, jsonData(mine)))
        let p = try jsonDict(try C.open(kV, 0, try expect(pipe, 0x24)))
        peer = try checkEntry(p, signed: Data("CB1 pair V".utf8) + th)
        sas = C.sas(th, C.unb64(strv(me["sign_pub"])) ?? Data(), C.unb64(strv(peer["sign_pub"])) ?? Data())
        return sas
    }

    func finish(timeout: TimeInterval = 180) throws -> [String: Any] {
        let f = Data(try pipe.recv(timeout))
        guard f.first == 0x25 else { throw ProtoError("declined") }
        let bundle = try jsonDict(try C.open(kV, 1, Data(f.dropFirst())))
        try? pipe.send(Data([0x27]))
        return bundle
    }
}

class PairingInviter {
    let pipe: Pipe, ikey: Data, me: [String: Any], sign: C.Key
    var sas = ""
    var peer: [String: Any] = [:]
    fileprivate var kV = Data()

    init(_ pipe: Pipe, _ ikey: Data, _ me: [String: Any], _ sign: C.Key) {
        self.pipe = pipe; self.ikey = ikey; self.me = me; self.sign = sign
    }

    func start() throws -> String {
        let r = try expect(pipe, 0x21, 64)
        let commit = r.subdata(in: 0..<32), proof = r.subdata(in: 32..<64)
        guard proof == C.hmac256(ikey, Data("CB1 pair".utf8) + commit) else { throw ProtoError("wrong code") }
        let e = C.Key(), n = C.random(16)
        try pipe.send(Data([0x22]) + e.pub + n)
        let r2 = try expect(pipe, 0x23, 81)
        let eJ = r2.subdata(in: 0..<65), nJ = r2.subdata(in: 65..<81)
        guard C.sha256(eJ + nJ) == commit else { throw ProtoError("commit mismatch") }
        let th = C.sha256(Data("CB1 pairing".utf8) + commit + e.pub + n + eJ + nJ)
        let k = C.hkdf(try e.dh(eJ), salt: ikey, info: th, 64)
        let kJ = k.subdata(in: 0..<32)
        kV = k.subdata(in: 32..<64)
        let p = try jsonDict(try C.open(kJ, 0, try expect(pipe, 0x24)))
        peer = try checkEntry(p, signed: Data("CB1 pair J".utf8) + th)
        var mine = me
        mine["sig"] = C.b64(sign.sign(Data("CB1 pair V".utf8) + th))
        try pipe.send(Data([0x24]) + C.seal(kV, 0, jsonData(mine)))
        sas = C.sas(th, C.unb64(strv(peer["sign_pub"])) ?? Data(), C.unb64(strv(me["sign_pub"])) ?? Data())
        return sas
    }

    /// Send the group. True once the joiner says it has it (in one-key pairing, only after its person confirms).
    @discardableResult
    func approve(_ bundle: [String: Any], timeout: TimeInterval = 10) -> Bool {
        guard let boxed = try? C.seal(kV, 1, jsonData(bundle)) else { return false }
        try? pipe.send(Data([0x25]) + boxed)
        return (try? expect(pipe, 0x27, 0, timeout: timeout)) != nil
    }

    func decline() { try? pipe.send(Data([0x26])) }
}

// MARK: December 2026: the number in key pairing (PROTOCOL.md section 6a)
// The 6-digit number is made from the two signing keys. Here both are fixed before the joiner opens its commitment
// (its own is inside the commitment, the inviter's comes in 4D), so neither side can choose a key afterwards to make
// the number come out as it likes. The joiner's "received" is sealed, so nobody on the path can say it.

/// Why key pairing failed when the other machine knows only the earlier exchanges.
let pairOlder = "the other machine has an older version"

/// Whether two byte strings are the same, without stopping at the first byte that differs.
func sameBytes(_ a: Data, _ b: Data) -> Bool {
    let x = [UInt8](a), y = [UInt8](b)
    guard x.count == y.count else { return false }
    var diff: UInt8 = 0
    for i in 0..<x.count { diff |= x[i] ^ y[i] }
    return diff == 0
}

func keyCommit(_ ePub: Data, _ n: Data, _ signPub: Data) -> Data {
    C.sha256(Data("CB1 key commit".utf8) + ePub + n + signPub)
}

func keyTh(_ sidJ: Data, _ sidV: Data, _ commit: Data, _ eV: Data, _ nV: Data, _ spV: Data, _ eJ: Data, _ nJ: Data, _ spJ: Data) -> Data {
    var all = Data("CB1 pairing key".utf8)
    for part in [sidJ, sidV, commit, eV, nV, spV, eJ, nJ, spJ] { all.append(part) }
    return C.sha256(all)
}

/// Joiner side after the key check. Call start(), show .sas, then finish() which blocks until the inviter approves.
final class KeyJoiner: PairingJoiner {
    let sids: (Data, Data)
    private var kJ = Data()

    init(_ pipe: Pipe, _ ikey: Data, _ sidJ: Data, _ sidV: Data, _ me: [String: Any], _ sign: C.Key) {
        sids = (sidJ, sidV)
        super.init(pipe, ikey, me, sign)
    }

    override func start() throws -> String {
        let e = C.Key(), n = C.random(16)
        guard let spJ = C.unb64(strv(me["sign_pub"])) else { throw ProtoError("bad identity") }
        let commit = keyCommit(e.pub, n, spJ)
        try pipe.send(Data([0x4F]) + commit + C.hmac256(ikey, Data("CB1 key".utf8) + commit))
        // a version that expects the earlier exchange hangs up here
        guard let r = try? expect(pipe, 0x4D, 65 + 16 + 65) else { throw ProtoError(pairOlder) }
        let eV = r.subdata(in: 0..<65), nV = r.subdata(in: 65..<81), spV = r.subdata(in: 81..<146)
        try pipe.send(Data([0x4E]) + e.pub + n + spJ)
        let th = keyTh(sids.0, sids.1, commit, eV, nV, spV, e.pub, n, spJ)
        let k = C.hkdf(try e.dh(eV), salt: ikey, info: th, 64)
        kJ = k.subdata(in: 0..<32)
        kV = k.subdata(in: 32..<64)
        var mine = me
        mine["sig"] = C.b64(sign.sign(Data("CB1 key J".utf8) + th))
        try pipe.send(Data([0x24]) + C.seal(kJ, 0, jsonData(mine)))
        let p = try jsonDict(try C.open(kV, 0, try expect(pipe, 0x24)))
        let entry = try checkEntry(p, signed: Data("CB1 key V".utf8) + th)
        guard let shown = C.unb64(strv(entry["sign_pub"])), sameBytes(shown, spV) else {
            throw ProtoError("not the identity it showed first")
        }
        peer = entry
        sas = C.sas(th, spJ, spV)
        return sas
    }

    override func finish(timeout: TimeInterval = 180) throws -> [String: Any] {
        let f = Data(try pipe.recv(timeout))
        guard f.first == 0x25 else { throw ProtoError("declined") }
        let bundle = try jsonDict(try C.open(kV, 1, Data(f.dropFirst())))
        try pipe.send(Data([0x27]) + C.seal(kJ, 1, Data()))       // sealed: only the joiner itself can say "received"
        return bundle
    }
}

/// Inviter side after the key check. start(), show .sas and .peer, then approve(bundle) or decline().
final class KeyInviter: PairingInviter {
    let sids: (Data, Data)
    private var kJ = Data()

    init(_ pipe: Pipe, _ ikey: Data, _ sidJ: Data, _ sidV: Data, _ me: [String: Any], _ sign: C.Key) {
        sids = (sidJ, sidV)
        super.init(pipe, ikey, me, sign)
    }

    override func start() throws -> String {
        let f = Data(try pipe.recv(hsTimeout))
        if f.first == 0x21 { throw ProtoError(pairOlder) }
        guard f.first == 0x4F, f.count == 65 else { throw ProtoError("expected frame 0x4f") }
        let commit = f.subdata(in: 1..<33), proof = f.subdata(in: 33..<65)
        guard sameBytes(proof, C.hmac256(ikey, Data("CB1 key".utf8) + commit)) else { throw ProtoError("wrong key") }
        let e = C.Key(), n = C.random(16)
        guard let spV = C.unb64(strv(me["sign_pub"])) else { throw ProtoError("bad identity") }
        try pipe.send(Data([0x4D]) + e.pub + n + spV)
        let r = try expect(pipe, 0x4E, 65 + 16 + 65)
        let eJ = r.subdata(in: 0..<65), nJ = r.subdata(in: 65..<81), spJ = r.subdata(in: 81..<146)
        guard sameBytes(keyCommit(eJ, nJ, spJ), commit) else { throw ProtoError("commit mismatch") }
        let th = keyTh(sids.0, sids.1, commit, e.pub, n, spV, eJ, nJ, spJ)
        let k = C.hkdf(try e.dh(eJ), salt: ikey, info: th, 64)
        kJ = k.subdata(in: 0..<32)
        kV = k.subdata(in: 32..<64)
        let p = try jsonDict(try C.open(kJ, 0, try expect(pipe, 0x24)))
        let entry = try checkEntry(p, signed: Data("CB1 key J".utf8) + th)
        guard let committed = C.unb64(strv(entry["sign_pub"])), sameBytes(committed, spJ) else {
            throw ProtoError("not the identity it committed to")
        }
        peer = entry
        var mine = me
        mine["sig"] = C.b64(sign.sign(Data("CB1 key V".utf8) + th))
        try pipe.send(Data([0x24]) + C.seal(kV, 0, jsonData(mine)))
        sas = C.sas(th, spJ, spV)
        return sas
    }

    /// As in section 6, but only a 27 sealed with the joiner's key counts.
    @discardableResult
    override func approve(_ bundle: [String: Any], timeout: TimeInterval = 10) -> Bool {
        guard let boxed = try? C.seal(kV, 1, jsonData(bundle)), (try? pipe.send(Data([0x25]) + boxed)) != nil,
              let f = try? pipe.recv(timeout) else { return false }
        let r = Data(f)
        guard r.first == 0x27, let plain = try? C.open(kJ, 1, Data(r.dropFirst())) else { return false }
        return plain.isEmpty
    }
}
