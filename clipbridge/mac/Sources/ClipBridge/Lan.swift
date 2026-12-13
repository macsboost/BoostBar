// Local network transport: UDP beacon plus TCP. Mirrors clipbridge/linux/clipbridge/lan.py.
// Beacon (19 bytes): "CBR1" | type (1 group, 2 invite) | tag (8) | tcp port (u16 BE) | instance (4)
import Foundation

final class Lan: Transport {
    static let mcast = "239.255.77.66"
    static let port: UInt16 = 47866
    let engine: Engine
    private let instance = C.random(4)
    private var tcp: Int32 = -1
    private var udp: Int32 = -1
    private(set) var tcpPort: UInt16 = 0
    private var active: [String: Any] = [:]         // "ip:port" -> "up" or time of last failure
    private var waiters: [(Data, (String, UInt16) -> Void)] = []
    private let lock = NSLock()

    init(engine: Engine) {
        self.engine = engine
        var one: Int32 = 1
        tcp = socket(AF_INET, SOCK_STREAM, 0)
        setsockopt(tcp, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        if !bind(tcp, Lan.port) { _ = bind(tcp, 0) }
        listen(tcp, 16)
        var a = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = getsockname(tcp, $0, &len) } }
        tcpPort = UInt16(bigEndian: a.sin_port)
        engine.listenPort = Int(tcpPort)

        udp = socket(AF_INET, SOCK_DGRAM, 0)
        setsockopt(udp, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(udp, SOL_SOCKET, SO_REUSEPORT, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(udp, SOL_SOCKET, SO_BROADCAST, &one, socklen_t(MemoryLayout<Int32>.size))
        var loop: UInt8 = 1, ttl: UInt8 = 1
        setsockopt(udp, IPPROTO_IP, IP_MULTICAST_LOOP, &loop, 1)
        setsockopt(udp, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, 1)
        _ = bind(udp, Lan.port)
        var mreq = ip_mreq()
        inet_pton(AF_INET, Lan.mcast, &mreq.imr_multiaddr)
        mreq.imr_interface.s_addr = INADDR_ANY
        setsockopt(udp, IPPROTO_IP, IP_ADD_MEMBERSHIP, &mreq, socklen_t(MemoryLayout<ip_mreq>.size))

        engine.transports.append(self)
        spawn { self.acceptLoop() }
        spawn { self.listenLoop() }
        spawn { while true { self.sendBeacons(); Thread.sleep(forTimeInterval: self.engine.hold != nil ? 1 : 2) } }
    }

    private func bind(_ fd: Int32, _ port: UInt16) -> Bool {
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = port.bigEndian
        a.sin_addr.s_addr = INADDR_ANY
        return withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        } == 0
    }

    func groupChanged() { sendBeacons() }
    func inviteChanged() { sendBeacons() }

    private func packet(_ typ: UInt8, _ tag: Data) -> Data {
        Data("CBR1".utf8) + Data([typ]) + tag + C.u16be(tcpPort) + instance
    }

    private func sendBeacons() {
        var pkts: [Data] = []
        if let secret = engine.groupSecret(), engine.store.bool("enabled") {
            pkts.append(packet(1, C.groupTag(secret, C.window())))
        }
        if let inv = engine.inviteOpen() { pkts.append(packet(2, C.inviteTag(inv.key))) }
        if let h = engine.hold { pkts.append(packet(3, Data([engine.holdFlag()]) + h.sid)) }   // 0.4.21: pairing screen open
        for p in pkts {
            for dest in [Lan.mcast, "255.255.255.255"] {
                var a = sockaddr_in()
                a.sin_family = sa_family_t(AF_INET)
                a.sin_port = Lan.port.bigEndian
                inet_pton(AF_INET, dest, &a.sin_addr)
                p.withUnsafeBytes { buf in
                    withUnsafePointer(to: &a) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            _ = sendto(udp, buf.baseAddress, p.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
            }
        }
    }

    private func listenLoop() {
        var buf = [UInt8](repeating: 0, count: 64)
        while true {
            var from = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(udp, &buf, 64, 0, $0, &len) }
            }
            if n < 0 { Thread.sleep(forTimeInterval: 1); continue }
            guard n == 19, Data(buf[0..<4]) == Data("CBR1".utf8), Data(buf[15..<19]) != instance else { continue }
            let typ = buf[4], tag = Data(buf[5..<13])
            let port = UInt16(buf[13]) << 8 | UInt16(buf[14])
            var ipbuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            inet_ntop(AF_INET, &from.sin_addr, &ipbuf, socklen_t(INET_ADDRSTRLEN))
            let ip = String(cString: ipbuf)
            if typ == 3 {
                engine.holdSeen(flag: tag[tag.startIndex], sid: Data(tag.dropFirst()), ip: ip, port: port)
            } else if typ == 2 {
                engine.codeSeen(Data(buf[15..<19]))
                lock.lock(); let ws = waiters; lock.unlock()
                for w in ws where w.0 == tag { w.1(ip, port) }
            } else if typ == 1, let secret = engine.groupSecret(), engine.store.bool("enabled") {
                let w = C.window()
                if tag == C.groupTag(secret, w) || tag == C.groupTag(secret, w - 1) || tag == C.groupTag(secret, w + 1) {
                    maybeConnect(ip, port)
                }
            }
        }
    }

    private func maybeConnect(_ ip: String, _ port: UInt16) {
        let key = "\(ip):\(port)"
        lock.lock()
        if let st = active[key] {
            if st is String || (st as? Double).map({ now() - $0 < 10 }) == true { lock.unlock(); return }

        }
        lock.unlock()
        if engine.networkLink(to: key) { return }          // already connected to that address, whoever dialed
        lock.lock(); active[key] = "up"; lock.unlock()
        spawn {
            if let p = TcpPipe.connect(ip, port) { p.remoteListen = key; self.engine.handlePipe(p, initiator: true) }
            self.lock.lock(); self.active[key] = now(); self.lock.unlock()
        }
    }

    /// A member connected to us and said where it listens: don't dial it while that connection lives.
    func peerListening(_ ip: String, _ port: UInt16, _ s: Session) {
        s.remoteListen = "\(ip):\(port)"
    }

    /// Add by IP address.
    func connect(ip: String, port: UInt16 = Lan.port) { maybeConnect(ip, port) }

    private func acceptLoop() {
        while true {
            var a = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let fd = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(tcp, $0, &len) } }
            if fd < 0 { Thread.sleep(forTimeInterval: 0.5); continue }
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            inet_ntop(AF_INET, &a.sin_addr, &buf, socklen_t(buf.count))
            let ip = String(cString: buf)
            if blocked(ip) { Darwin.close(fd); continue }
            spawn {
                if !self.engine.handlePipe(TcpPipe(fd: fd), initiator: false) { self.failed(ip) }
            }
        }
    }

    // The port may be forwarded from the internet (PortMap.swift): a connection that does not become a member session
    // counts as a failure, and an address with 5 failures in 10 minutes is refused for that long.
    private var fails: [String: [Date]] = [:]

    private func blocked(_ ip: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let f = (fails[ip] ?? []).filter { Date().timeIntervalSince($0) < 600 }
        fails[ip] = f
        return f.count >= 5
    }

    private func failed(_ ip: String) {
        lock.lock(); fails[ip, default: []].append(Date()); lock.unlock()
        if blocked(ip) { engine.log(["what": "refused", "src": "network", "note": "\(ip): 5 failed connections, refusing it for 10 minutes"]) }
    }

    func findInvite(_ ikey: Data, timeout: TimeInterval) -> Pipe? { findInvite(ikey, timeout: timeout, address: nil) }

    func dial(_ ip: String, _ port: UInt16) -> Pipe? { TcpPipe.connect(ip, port) }

    func findInvite(_ ikey: Data, timeout: TimeInterval, address: (String, UInt16)?) -> Pipe? {
        if let a = address { return TcpPipe.connect(a.0, a.1) }
        let tag = C.inviteTag(ikey)
        let sem = DispatchSemaphore(value: 0)
        let l = NSLock()
        var found: (String, UInt16)?
        lock.lock()
        waiters.append((tag, { ip, port in
            l.lock(); let first = found == nil; if first { found = (ip, port) }; l.unlock()
            if first { sem.signal() }
        }))
        lock.unlock()
        let ok = sem.wait(timeout: .now() + timeout) == .success
        lock.lock(); waiters.removeAll { $0.0 == tag }; lock.unlock()
        l.lock(); let where_ = found; l.unlock()
        guard ok, let w = where_ else { return nil }
        return TcpPipe.connect(w.0, w.1)
    }
}
