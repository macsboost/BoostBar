// Local network transport: UDP beacon plus TCP, over IPv4 and IPv6. Mirrors clipbridge/linux/clipbridge/lan.py.
// Beacon (19 bytes): "CBR1" | type (1 group, 2 invite, 3 pairing screen) | tag (8) | tcp port (u16 BE) | instance (4)
// Sent every 2 s to 239.255.77.66 and broadcast, and to ff02::7766 on every interface with an IPv6 link-local address
// (plus ff02::1 every 10 s). Every beacon heard is answered with ours sent straight back (PROTOCOL.md section 3, IPv6).
// While there are beacons to send the machine is announced on Bonjour too, which is how an iPhone finds it (Bonjour.swift).
import Foundation

/// Socket addresses as text, both families.
enum NetAddr {
    /// "a.b.c.d", or IPv6 text with its interface for link-local ("fe80::1%en0"); IPv4-mapped IPv6 as IPv4.
    static func string(_ st: inout sockaddr_storage) -> String? {
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let len = socklen_t(st.ss_len)
        let r = withUnsafePointer(to: &st) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getnameinfo($0, len, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            }
        }
        return r == 0 ? norm(String(cString: host)) : nil
    }

    static func norm(_ ip: String) -> String {
        if ip.hasPrefix("::ffff:"), ip.contains(".") { return String(ip.dropFirst(7)) }
        return ip
    }
    /// Without the interface: failures are counted per address.
    static func bare(_ ip: String) -> String { ip.split(separator: "%", maxSplits: 1).first.map(String.init) ?? ip }
    static func isV6(_ ip: String) -> Bool { ip.contains(":") }
    /// 192.0.0.0/24: 464XLAT stand-in addresses on IPv6-only networks. Beacons come from them; TCP can't reach them.
    static func isXlat(_ ip: String) -> Bool { ip.hasPrefix("192.0.0.") }
    static func hostPort(_ ip: String, _ port: UInt16) -> String { isV6(ip) ? "[\(ip)]:\(port)" : "\(ip):\(port)" }

    /// (ip, port) from "a.b.c.d:port" or "[v6]:port" in a `where` note, or nil. Link-local, loopback and multicast IPv6
    /// are refused (they mean nothing off one interface), and so is 192.0.0.0/24.
    static func parseHostPort(_ a: String) -> (String, UInt16)? {
        guard a.count < 64 else { return nil }
        if a.hasPrefix("[") {
            guard let close = a.range(of: "]:") else { return nil }
            let host = String(a[a.index(after: a.startIndex)..<close.lowerBound])
            guard let port = UInt16(a[close.upperBound...]), port > 0, !host.isEmpty else { return nil }
            var in6 = in6_addr()
            guard inet_pton(AF_INET6, host, &in6) == 1 else { return nil }
            let b = withUnsafeBytes(of: &in6) { Array($0) }
            if b[0] == 0xfe && (b[1] & 0xc0) == 0x80 { return nil }          // link-local
            if b[0] == 0xff { return nil }                                   // multicast
            if b.dropLast().allSatisfy({ $0 == 0 }) { return nil }          // :: and ::1
            return (host, port)
        }
        let p = a.split(separator: ":", omittingEmptySubsequences: false)
        guard p.count == 2, !p[0].isEmpty, let port = UInt16(p[1]), port > 0 else { return nil }
        let host = String(p[0])
        if isXlat(host) { return nil }
        return (host, port)
    }
}

final class Lan: Transport {
    static let mcast = "239.255.77.66"
    static let mcast6 = "ff02::7766"
    static let allNodes = "ff02::1"
    static let port: UInt16 = 47866
    /// An IPv6 address waits if the same machine's IPv4 beacon came this recently (IPv4 is preferred while it works).
    static let preferV4: TimeInterval = 6
    let engine: Engine
    private let instance = C.random(4)
    private let loopbackOnly: Bool
    private let ipv4: Bool
    private var tcps: [Int32] = []
    private var udp: Int32 = -1
    private var udp6: Int32 = -1
    private(set) var tcpPort: UInt16 = 0
    private var active: [String: Any] = [:]         // key(ip, port) -> "up" or time it ended
    private var failedAt: [String: TimeInterval] = [:]   // key(ip, port) -> time a connection to it failed
    private var heard: [Data: [String: (ip: String, port: UInt16, at: TimeInterval)]] = [:]   // instance -> key -> when
    private var answered: [String: TimeInterval] = [:]  // sender address -> when we last answered its beacon
    private var waiters: [(Data, (String, UInt16) -> Void)] = []
    private var ifaces6: [String: UInt32] = [:]     // interface name -> index, joined to ff02::7766
    private var ifacesAt: TimeInterval = 0
    private var allNodesAt: TimeInterval = 0
    private var xlatLogged: TimeInterval = 0
    private let lock = NSLock()
    private var bonjour: Bonjour?
    private var lookUntil: TimeInterval = 0         // an iPhone looks for machines on Bonjour until then
    /// An iPhone may not send or hear multicast and broadcast (without a permission Apple gives app by app), so it doesn't
    /// try. The simulator lets it, and the tests' machines are heard that way.
    #if os(iOS) && !targetEnvironment(simulator)
    static let casts = false
    #else
    static let casts = true
    #endif

    static func key(_ ip: String, _ port: UInt16) -> String { NetAddr.hostPort(ip, port) }

    /// `loopbackOnly` keeps everything on 127.0.0.1 and ::1 and `ipv4: false` leaves IPv4 out (the self-test).
    init(engine: Engine, loopbackOnly: Bool = false, ipv4: Bool = true) {
        self.engine = engine
        self.loopbackOnly = loopbackOnly
        self.ipv4 = ipv4
        open()
        engine.transports.append(self)
    }

    /// Counts the times the sockets were opened: a thread of an earlier opening ends when this has moved on.
    private var opened = 0
    private var isOpen = false

    /// Closes every socket and ends their threads. An iPhone app does this when it leaves the screen, because iOS takes
    /// the sockets of a suspended app without saying so. start() opens them again.
    func stop() {
        lock.lock()
        guard isOpen else { lock.unlock(); return }
        isOpen = false; opened += 1
        let all = tcps + [udp, udp6].filter { $0 >= 0 }
        tcps = []; udp = -1; udp6 = -1
        active = [:]; ifaces6 = [:]; heard = [:]
        let b = bonjour; bonjour = nil; lookUntil = 0
        lock.unlock()
        b?.stop()
        engine.listenPort = nil
        for fd in all { shutdown(fd, SHUT_RDWR); Darwin.close(fd) }
    }

    func start() { if !isOpen { open() } }

    private func current(_ n: Int) -> Bool { lock.lock(); defer { lock.unlock() }; return opened == n && isOpen }

    private func open() {
        var one: Int32 = 1
        // TCP on both families, one socket each, same port (PROTOCOL.md section 3, IPv6)
        var port = Lan.port
        if ipv4 {
            let t = socket(AF_INET, SOCK_STREAM, 0)
            setsockopt(t, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
            if !bind4(t, port) { _ = bind4(t, 0) }
            listen(t, 16)
            port = boundPort(t)
            tcps.append(t)
        }
        let t6 = socket(AF_INET6, SOCK_STREAM, 0)
        if t6 >= 0 {
            setsockopt(t6, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(t6, IPPROTO_IPV6, IPV6_V6ONLY, &one, socklen_t(MemoryLayout<Int32>.size))
            if bind6(t6, port) || (!ipv4 && bind6(t6, 0)) {
                listen(t6, 16)
                if !ipv4 { port = boundPort(t6) }
                tcps.append(t6)
            } else {
                Darwin.close(t6)            // the IPv4 port is taken on IPv6: IPv4 only
            }
        }
        tcpPort = port
        engine.listenPort = Int(tcpPort)

        if ipv4 {
            udp = socket(AF_INET, SOCK_DGRAM, 0)
            setsockopt(udp, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(udp, SOL_SOCKET, SO_REUSEPORT, &one, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(udp, SOL_SOCKET, SO_BROADCAST, &one, socklen_t(MemoryLayout<Int32>.size))
            var loop: UInt8 = 1, ttl: UInt8 = 1
            setsockopt(udp, IPPROTO_IP, IP_MULTICAST_LOOP, &loop, 1)
            setsockopt(udp, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, 1)
            var a = sockaddr_in()
            a.sin_family = sa_family_t(AF_INET)
            a.sin_port = Lan.port.bigEndian
            a.sin_addr.s_addr = INADDR_ANY
            _ = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(udp, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            var mreq = ip_mreq()
            inet_pton(AF_INET, Lan.mcast, &mreq.imr_multiaddr)
            mreq.imr_interface.s_addr = loopbackOnly ? inet_addr("127.0.0.1") : INADDR_ANY
            if Lan.casts { setsockopt(udp, IPPROTO_IP, IP_ADD_MEMBERSHIP, &mreq, socklen_t(MemoryLayout<ip_mreq>.size)) }
        }
        let u6 = socket(AF_INET6, SOCK_DGRAM, 0)
        if u6 >= 0 {
            setsockopt(u6, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(u6, SOL_SOCKET, SO_REUSEPORT, &one, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(u6, IPPROTO_IPV6, IPV6_V6ONLY, &one, socklen_t(MemoryLayout<Int32>.size))
            var hops: Int32 = 1, loop: UInt32 = 1
            setsockopt(u6, IPPROTO_IPV6, IPV6_MULTICAST_HOPS, &hops, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(u6, IPPROTO_IPV6, IPV6_MULTICAST_LOOP, &loop, socklen_t(MemoryLayout<UInt32>.size))
            var a = sockaddr_in6()
            a.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            a.sin6_family = sa_family_t(AF_INET6)
            a.sin6_port = Lan.port.bigEndian
            a.sin6_addr = in6addr_any
            let ok = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(u6, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) } } == 0
            if ok { udp6 = u6 } else { Darwin.close(u6) }
        }
        join6()

        // (not in the self-test, whose machines are on the loopback)
        let b = loopbackOnly ? nil : Bonjour(port: Lan.port, found: { [weak self] ip in self?.ask(ip) },
                                             changed: { [weak self] in self?.networkOffChanged() },
                                             log: { [weak self] in self?.engine.log(["what": "network", "note": $0]) })
        lock.lock(); isOpen = true; let n = opened; bonjour = b; lock.unlock()
        for t in tcps { spawn { self.acceptLoop(t, n) } }
        if udp >= 0 { let u = udp; spawn { self.listenLoop(u, n) } }
        if udp6 >= 0 { let u = udp6; spawn { self.listenLoop(u, n) } }
        spawn {
            while self.current(n) {
                if now() - self.ifacesAt >= 30 { self.join6() }
                self.sendBeacons()
                Thread.sleep(forTimeInterval: self.engine.hold != nil ? 1 : 2)
            }
        }
    }

    private func bind4(_ fd: Int32, _ port: UInt16) -> Bool {
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = port.bigEndian
        a.sin_addr.s_addr = loopbackOnly ? inet_addr("127.0.0.1") : INADDR_ANY
        return withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        } == 0
    }

    private func bind6(_ fd: Int32, _ port: UInt16) -> Bool {
        var a = sockaddr_in6()
        a.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        a.sin6_family = sa_family_t(AF_INET6)
        a.sin6_port = port.bigEndian
        a.sin6_addr = loopbackOnly ? in6addr_loopback : in6addr_any
        return withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
        } == 0
    }

    private func boundPort(_ fd: Int32) -> UInt16 {
        var st = sockaddr_storage()
        var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
        _ = withUnsafeMutablePointer(to: &st) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
        if st.ss_family == sa_family_t(AF_INET6) {
            return withUnsafePointer(to: &st) { $0.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { UInt16(bigEndian: $0.pointee.sin6_port) } }
        }
        return withUnsafePointer(to: &st) { $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt16(bigEndian: $0.pointee.sin_port) } }
    }

    // MARK: IPv6 interfaces
    /// Interfaces that are up, can multicast and have an IPv6 link-local address (the loopback in the self-test).
    static func interfaces6(loopback: Bool) -> [String: UInt32] {
        var out: [String: UInt32] = [:]
        var ifa: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifa) == 0, let first = ifa else { return out }
        defer { freeifaddrs(ifa) }
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let f = Int32(bitPattern: p.pointee.ifa_flags)
            guard let a = p.pointee.ifa_addr, a.pointee.sa_family == UInt8(AF_INET6), f & IFF_UP != 0 else { continue }
            let isLoop = f & IFF_LOOPBACK != 0
            if isLoop != loopback { continue }
            if !isLoop && f & IFF_MULTICAST == 0 { continue }
            if !isLoop && (f & IFF_POINTOPOINT != 0 || Lan.notLocal(String(cString: p.pointee.ifa_name))) { continue }
            let linkLocal = a.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { s -> Bool in
                var ad = s.pointee.sin6_addr
                let b = withUnsafeBytes(of: &ad) { Array($0) }
                return b[0] == 0xfe && (b[1] & 0xc0) == 0x80
            }
            if !linkLocal && !isLoop { continue }
            let name = String(cString: p.pointee.ifa_name)
            let idx = if_nametoindex(name)
            if idx != 0 { out[name] = idx }
        }
        return out
    }

    /// Interfaces that are never a local network to find machines on: Apple's peer-to-peer Wi-Fi (awdl, llw: steady
    /// traffic there slows Wi-Fi), VPN and tunnel interfaces, and cellular data.
    static func notLocal(_ name: String) -> Bool {
        ["awdl", "llw", "utun", "ipsec", "gif", "stf", "ppp", "pdp_ip", "anpi"].contains { name.hasPrefix($0) }
    }

    private func join6() {
        ifacesAt = now()
        guard udp6 >= 0 else { return }
        let found = Lan.interfaces6(loopback: loopbackOnly)
        lock.lock(); let old = ifaces6; lock.unlock()
        for (name, idx) in found where old[name] == nil {
            guard Lan.casts else { continue }
            var m = ipv6_mreq()
            inet_pton(AF_INET6, Lan.mcast6, &m.ipv6mr_multiaddr)
            m.ipv6mr_interface = idx
            setsockopt(udp6, IPPROTO_IPV6, IPV6_JOIN_GROUP, &m, socklen_t(MemoryLayout<ipv6_mreq>.size))
        }
        lock.lock(); ifaces6 = found; lock.unlock()
        if Set(found.keys) != Set(old.keys) {
            engine.log(["what": "network", "note": "IPv6 beacons on " + (found.isEmpty ? "no interface" : found.keys.sorted().joined(separator: ", "))])
        }
    }

    func groupChanged() { spawn { self.sendBeacons() } }

    /// A nudge (Engine.nudge): beacons now, and the 10 s pause before redialing an address whose connection just ended
    /// or failed is lifted, so a member's next beacon or answer is dialed at once.
    func callOut() {
        lock.lock(); active = active.filter { $0.value is String }; lock.unlock()
        spawn { self.sendBeacons() }
    }
    func inviteChanged() { spawn { self.sendBeacons() } }

    private func packet(_ typ: UInt8, _ tag: Data) -> Data {
        Data("CBR1".utf8) + Data([typ]) + tag + C.u16be(tcpPort) + instance
    }

    private func packets() -> [Data] {
        var pkts: [Data] = []
        if let secret = engine.groupSecret(), engine.store.bool("enabled") {
            pkts.append(packet(1, C.groupTag(secret, C.window())))
        }
        if let inv = engine.inviteOpen() { pkts.append(packet(2, C.inviteTag(inv.key))) }
        if let h = engine.hold { pkts.append(packet(3, Data([engine.holdFlag()]) + h.sid)) }   // 0.4.21: pairing screen open
        return pkts
    }

    private func send(_ fd: Int32, _ p: Data, _ st: inout sockaddr_storage) {
        let len = socklen_t(st.ss_family == sa_family_t(AF_INET6) ? MemoryLayout<sockaddr_in6>.size : MemoryLayout<sockaddr_in>.size)
        p.withUnsafeBytes { buf in
            withUnsafePointer(to: &st) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = sendto(fd, buf.baseAddress, p.count, 0, $0, len) }
            }
        }
    }

    private static func v4(_ ip: String) -> sockaddr_storage {
        var st = sockaddr_storage()
        withUnsafeMutablePointer(to: &st) {
            $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { a in
                a.pointee.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                a.pointee.sin_family = sa_family_t(AF_INET)
                a.pointee.sin_port = Lan.port.bigEndian
                inet_pton(AF_INET, ip, &a.pointee.sin_addr)
            }
        }
        return st
    }

    private static func v6(_ ip: String, scope: UInt32) -> sockaddr_storage {
        var st = sockaddr_storage()
        withUnsafeMutablePointer(to: &st) {
            $0.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { a in
                a.pointee.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
                a.pointee.sin6_family = sa_family_t(AF_INET6)
                a.pointee.sin6_port = Lan.port.bigEndian
                a.pointee.sin6_scope_id = scope
                inet_pton(AF_INET6, ip, &a.pointee.sin6_addr)
            }
        }
        return st
    }

    private func sendBeacons() {
        let pkts = packets()
        lock.lock(); let b = bonjour, look = now() < lookUntil; lock.unlock()
        b?.want(announce: !pkts.isEmpty, look: look)
        if pkts.isEmpty { return }
        #if os(iOS)
        // the machines Bonjour knows, again: a pairing screen counts as open for 5 s after its last beacon
        if look { b?.addresses().prefix(64).forEach { ask($0) } }
        #endif
        guard Lan.casts else { return }
        if udp >= 0 {
            var dests = [Lan.v4(Lan.mcast)]
            if !loopbackOnly { dests.append(Lan.v4("255.255.255.255")) }
            for p in pkts { for i in dests.indices { send(udp, p, &dests[i]) } }
        }
        if udp6 >= 0 {
            lock.lock()
            let ifs = ifaces6
            var groups = [Lan.mcast6]
            if now() - allNodesAt >= 10 { allNodesAt = now(); groups.append(Lan.allNodes) }
            lock.unlock()
            for (_, idx) in ifs {
                for g in groups {
                    var st = Lan.v6(g, scope: idx)
                    for p in pkts { send(udp6, p, &st) }
                }
            }
        }
    }

    /// Our beacons to one address, which answers straight back if ClipBridge is there.
    private func ask(_ ip: String) {
        lock.lock(); let on = isOpen, u4 = udp, u6 = udp6; lock.unlock()
        guard on else { return }
        let p = ip.split(separator: "%", maxSplits: 1).map(String.init)
        let v6 = NetAddr.isV6(ip), fd = v6 ? u6 : u4
        guard fd >= 0 else { return }
        var to = v6 ? Lan.v6(p[0], scope: p.count > 1 ? if_nametoindex(p[1]) : 0) : Lan.v4(ip)
        for k in packets() { send(fd, k, &to) }
    }

    private func networkOffChanged() {
        lock.lock(); let b = bonjour; lock.unlock()
        engine.networkOff = b?.denied ?? false
        engine.ui?.stateChanged()
    }

    #if os(iOS)
    /// Looks for machines on Bonjour for the next 15 s. Called again and again while one is being looked for.
    func lookFor() {
        lock.lock(); let new = now() >= lookUntil; lookUntil = now() + 15; lock.unlock()
        if new { spawn { self.sendBeacons() } }
    }

    private var askedAt: TimeInterval = 0
    private var pairingAt: [String: TimeInterval] = [:]      // addresses that said they are on their pairing page
    /// An iPhone app may neither send nor hear broadcasts without a permission Apple gives app by app, but it may send
    /// to one address at a time. So the beacon goes to each address next to ours (at most the 254 that share its first
    /// three numbers), and every ClipBridge there answers straight back (PROTOCOL.md section 3, answer straight back).
    /// About 5 KB, spread over a second, and at most once in 10 s: used only while a machine is being looked for, and after
    /// Bonjour had its chance. It finds machines on networks that drop multicast, and Linux without Avahi.
    /// The pairing page: a machine that answered from its own is asked again every 2 s, or it would leave the radar
    /// after 5 (it answers at most once in 2 s, and the addresses around are asked only every 10).
    func askAgain() {
        lock.lock()
        let fd = udp, ok = isOpen && fd >= 0
        let ips = pairingAt.filter { now() - $0.value < 9 }.map { $0.key }
        lock.unlock()
        guard ok else { return }
        for ip in ips.prefix(32) where !ip.contains(":") {
            var to = Lan.v4(ip)
            for k in packets() { send(fd, k, &to) }
        }
    }

    func askAround() {
        let pkts = packets()
        lock.lock()
        let fd = udp, t = now(), ok = isOpen && fd >= 0 && !pkts.isEmpty && t - askedAt >= 10
        if ok { askedAt = t }
        let n = opened
        lock.unlock()
        guard ok else { return }
        let mine = PortMap.localAddresses()
        spawn {
            for ip in mine.prefix(2) {
                let p = ip.split(separator: ".")
                guard p.count == 4 else { continue }
                for h in 1...254 where String(h) != p[3] {
                    guard self.current(n) else { return }
                    var to = Lan.v4("\(p[0]).\(p[1]).\(p[2]).\(h)")
                    for k in pkts { self.send(fd, k, &to) }
                    if h % 8 == 0 { Thread.sleep(forTimeInterval: 0.03) }
                }
            }
        }
        engine.log(["what": "network", "note": "asked the addresses around \(mine.prefix(2).joined(separator: ", "))"])
    }
    #endif

    /// Our beacons sent straight back to a machine whose beacon we heard, to port 47866, at most once in 2 s per
    /// address. Reaches machines whose multicast doesn't: an Android phone's hotspot interface is hidden from its apps.
    private func answer(_ fd: Int32, _ from: sockaddr_storage, _ ip: String) {
        let t = now()
        lock.lock()
        if let last = answered[ip], t - last < 2 { lock.unlock(); return }
        answered[ip] = t
        if answered.count > 256 { answered = answered.filter { t - $0.value < 60 } }
        lock.unlock()
        var to = from
        withUnsafeMutablePointer(to: &to) { p in
            if p.pointee.ss_family == sa_family_t(AF_INET6) {
                p.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_port = Lan.port.bigEndian }
            } else {
                p.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_port = Lan.port.bigEndian }
            }
        }
        for p in packets() { send(fd, p, &to) }
    }

    private func listenLoop(_ fd: Int32, _ opening: Int) {
        var buf = [UInt8](repeating: 0, count: 64)
        while current(opening) {
            var from = sockaddr_storage()
            var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let n = withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buf, 64, 0, $0, &len) }
            }
            if n < 0 { Thread.sleep(forTimeInterval: 1); continue }
            guard n == 19, Data(buf[0..<4]) == Data("CBR1".utf8), Data(buf[15..<19]) != instance else { continue }
            guard let ip = NetAddr.string(&from) else { continue }
            let typ = buf[4], tag = Data(buf[5..<13]), inst = Data(buf[15..<19])
            let port = UInt16(buf[13]) << 8 | UInt16(buf[14])
            answer(fd, from, ip)
            #if os(iOS)
            if typ != 1 { lock.lock(); pairingAt[ip] = now(); lock.unlock() }
            #endif
            if typ == 3 {
                // The self-test's machines listen on ::1 only, but their beacons come from this device's other addresses too.
                if loopbackOnly && !["127.0.0.1", "::1"].contains(NetAddr.bare(ip)) { continue }
                engine.holdSeen(flag: tag[tag.startIndex], sid: Data(tag.dropFirst()), ip: ip, port: port)
            } else if typ == 2 {
                engine.codeSeen(inst)
                lock.lock(); let ws = waiters; lock.unlock()
                for w in ws where w.0 == tag { w.1(ip, port) }
            } else if typ == 1, let secret = engine.groupSecret(), engine.store.bool("enabled") {
                let w = C.window()
                if tag == C.groupTag(secret, w) || tag == C.groupTag(secret, w - 1) || tag == C.groupTag(secret, w + 1) {
                    lock.lock()
                    heard[inst, default: [:]][Lan.key(ip, port)] = (ip, port, now())
                    if heard.count > 64 { let old = now() - 120; heard = heard.filter { ($0.value.values.map { $0.at }.max() ?? 0) > old } }
                    lock.unlock()
                    maybeConnect(ip, port, inst: inst)
                }
            }
        }
    }

    private func maybeConnect(_ ip: String, _ port: UInt16, inst: Data? = nil) {
        if NetAddr.isXlat(ip) {
            lock.lock(); let say = now() - xlatLogged > 60; if say { xlatLogged = now() }; lock.unlock()
            if say { engine.log(["what": "network", "note": "not dialing \(ip): a stand-in address on an IPv6-only network; its IPv6 address is used"]) }
            return
        }
        let key = Lan.key(ip, port)
        lock.lock()
        if let st = active[key] {
            if st is String || (st as? Double).map({ now() - $0 < 10 }) == true { lock.unlock(); return }
        }
        let others = inst.flatMap { heard[$0] } ?? [:]
        let fails = failedAt
        let act = active
        lock.unlock()
        if engine.networkLink(to: key) { return }          // already connected to that address, whoever dialed
        let t = now()
        for (k, v) in others where k != key {
            if (act[k] as? String) == "up" || engine.networkLink(to: k) { return }   // linked at its other address
            if NetAddr.isV6(ip) && !NetAddr.isV6(v.ip) && !NetAddr.isXlat(v.ip) && t - v.at < Lan.preferV4 && t - (fails[k] ?? 0) > 30 { return }
        }
        lock.lock(); active[key] = "up"; lock.unlock()
        spawn {
            if let p = TcpPipe.connect(ip, port) {
                p.remoteListen = key
                self.engine.handlePipe(p, initiator: true)
            } else {
                self.lock.lock(); self.failedAt[key] = now(); self.lock.unlock()
            }
            self.lock.lock(); self.active[key] = now(); self.lock.unlock()
        }
    }

    /// A member connected to us and said where it listens: don't dial it while that connection lives.
    func peerListening(_ ip: String, _ port: UInt16, _ s: Session) {
        s.remoteListen = Lan.key(NetAddr.norm(ip), port)
    }

    /// Add by IP address, or an address from a `where` note.
    func connect(ip: String, port: UInt16 = Lan.port) { maybeConnect(ip, port) }

    private func acceptLoop(_ tcp: Int32, _ opening: Int) {
        while current(opening) {
            var st = sockaddr_storage()
            var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let fd = withUnsafeMutablePointer(to: &st) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(tcp, $0, &len) } }
            if fd < 0 { Thread.sleep(forTimeInterval: 0.5); continue }
            let ip = NetAddr.bare(NetAddr.string(&st) ?? "")
            if blocked(ip) { Darwin.close(fd); continue }
            spawn {
                if !self.engine.handlePipe(TcpPipe(fd: fd), initiator: false) { self.failed(ip) }
            }
        }
    }

    // The port may be forwarded from the internet (PortMap.swift): a connection that does not become a member session
    // counts as a failure, and an address with 5 failures in 10 minutes is refused for the 10 minutes after the fifth,
    // closed on arrival with no handshake. Then it starts again from none. (Until Dec 21 the 10 minutes slid along
    // with the oldest failure, so after the first block every try 30 s apart got in and was refused again.)
    private var fails: [String: [Date]] = [:]
    private var refusedUntil: [String: Date] = [:]

    func blocked(_ ip: String) -> Bool {
        #if targetEnvironment(simulator)
        return false            // the tests' machines all have one address
        #else
        lock.lock(); defer { lock.unlock() }
        guard let until = refusedUntil[ip] else { return false }
        if Date() < until { return true }
        refusedUntil[ip] = nil
        return false
        #endif
    }

    private func failed(_ ip: String) {
        let now = Date()
        lock.lock()
        var f = (fails[ip] ?? []).filter { now.timeIntervalSince($0) < 600 }
        f.append(now)
        let block = f.count >= 5
        if block { refusedUntil[ip] = now.addingTimeInterval(600); f = [] }
        fails[ip] = f
        lock.unlock()
        if block { engine.log(["what": "refused", "src": "network", "note": "\(ip): 5 failed connections, refusing it for 10 minutes"]) }
    }

    func findInvite(_ ikey: Data, timeout: TimeInterval) -> Pipe? { findInvite(ikey, timeout: timeout, address: nil) }

    func dial(_ ip: String, _ port: UInt16) -> Pipe? { TcpPipe.connect(ip, port) }

    func findInvite(_ ikey: Data, timeout: TimeInterval, address: (String, UInt16)?) -> Pipe? {
        if let a = address { return TcpPipe.connect(a.0, a.1) }
        let tag = C.inviteTag(ikey)
        let sem = DispatchSemaphore(value: 0)
        let l = NSLock()
        var found: [(String, UInt16)] = []
        lock.lock()
        waiters.append((tag, { ip, port in
            if NetAddr.isXlat(ip) { return }
            l.lock(); let first = found.isEmpty; if !found.contains(where: { $0 == (ip, port) }) { found.append((ip, port)) }; l.unlock()
            if first { sem.signal() }
        }))
        lock.unlock()
        let ok = sem.wait(timeout: .now() + timeout) == .success
        if ok { Thread.sleep(forTimeInterval: 0.3) }       // the same beacon may come on the other family too
        lock.lock(); waiters.removeAll { $0.0 == tag }; lock.unlock()
        l.lock(); let cands = found.sorted { !NetAddr.isV6($0.0) && NetAddr.isV6($1.0) }; l.unlock()   // IPv4 first
        guard ok else { return nil }
        for c in cands { if let p = TcpPipe.connect(c.0, c.1) { return p } }
        return nil
    }
}
