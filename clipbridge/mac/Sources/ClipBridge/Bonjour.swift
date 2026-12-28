// Bonjour, as an address book only (PROTOCOL.md section 3, Bonjour). A machine announces "_clipbridge._udp" while it sends
// beacons: a random name and the beacon port, nothing else. An iPhone, which may neither send nor hear multicast itself
// without a permission Apple gives app by app, looks for that and sends its ordinary beacon to each address it finds.
// Nothing learned here is believed: who the other machine is shows only in the beacon's tag and the session after it.
import Foundation
import dnssd
#if os(macOS)
import AppKit
#endif

final class Bonjour {
    static let type = "_clipbridge._udp"
    /// New at each start, so it says nothing about the machine.
    let name = "cb-" + C.random(4).map { String(format: "%02x", $0) }.joined()
    private let port: UInt16
    private let found: (String) -> Void             // an address, link-local ones with their interface ("fe80::1%en0")
    private let changed: () -> Void                 // `denied` changed
    private let log: (String) -> Void
    private let queue = DispatchQueue(label: "clipbridge.bonjour")     // every call and every answer happens here
    private let lock = NSLock()
    private var _denied = false

    /// One question or announcement running in the system's Bonjour service.
    private final class Op {
        unowned let owner: Bonjour
        let key: String                             // what it is about: the machine's name and the interface
        var ref: DNSServiceRef?
        let began = now()
        init(_ o: Bonjour, _ key: String = "") { owner = o; self.key = key }
        var me: UnsafeMutableRawPointer { Unmanaged.passUnretained(self).toOpaque() }
        static func of(_ p: UnsafeMutableRawPointer?) -> Op { Unmanaged<Op>.fromOpaque(p!).takeUnretainedValue() }
        /// After this, on the same queue, no answer comes any more.
        func end() { if let r = ref { DNSServiceRefDeallocate(r); ref = nil } }
    }

    private var announcing: Op?, looking: Op?
    private var asking: [String: Op] = [:]          // machine and interface -> its address being asked for
    private var known: [String: Set<String>] = [:]  // machine and interface -> addresses
    private var waitUntil: TimeInterval = 0
    private var deniedAt: TimeInterval?
    private var said = Set<String>()

    init(port: UInt16, found: @escaping (String) -> Void, changed: @escaping () -> Void = {}, log: @escaping (String) -> Void = { _ in }) {
        self.port = port; self.found = found; self.changed = changed; self.log = log
    }

    /// The person has not let this app use the local network (iOS and macOS 15 on): it finds nothing and nobody finds it.
    var denied: Bool { lock.lock(); defer { lock.unlock() }; return _denied }

    /// Called every second or two: what should be running now. Starts what isn't, again after a failure too.
    func want(announce: Bool, look: Bool) {
        queue.async { [self] in
            if !announce { announcing?.end(); announcing = nil }
            if !look { stopLooking() }
            if now() >= waitUntil {
                if announce && announcing == nil { startAnnouncing() }
                if look && looking == nil { startLooking() }
            }
            // refusals come at once: one that has run this long was let
            if let since = deniedAt {
                let ok = [announcing, looking].contains { $0.map { now() - $0.began > 2 } ?? false }
                if ok || (!announce && !look) { deniedAt = nil; tell(false) } else if now() - since > 4 { tell(true) }
            }
        }
    }

    /// Takes the announcement back and stops looking. On return nothing more is reported.
    func stop() {
        queue.sync { announcing?.end(); announcing = nil; stopLooking() }
    }

    /// The addresses of the machines there now.
    func addresses() -> [String] { queue.sync { Set(known.values.flatMap { $0 }).sorted() } }

    private func tell(_ d: Bool) {
        lock.lock(); let was = _denied; _denied = d; lock.unlock()
        if was != d { log(d ? "Local Network is off for this app" : "Local Network is allowed"); changed() }
    }

    private func say(_ s: String) { if said.insert(s).inserted { log(s) } }

    private func run(_ op: Op, _ err: DNSServiceErrorType, _ what: String) -> Bool {
        if err == 0, let r = op.ref, DNSServiceSetDispatchQueue(r, queue) == 0 { return true }
        op.end()
        failed(err, what)
        return false
    }

    private func failed(_ err: DNSServiceErrorType, _ what: String) {
        let refused = Int(err) == -65570                // kDNSServiceErr_PolicyDenied
        if refused, deniedAt == nil { deniedAt = now() }
        waitUntil = now() + (refused ? 3 : 10)
        say("Bonjour: \(what) failed (\(err)\(refused ? ", Local Network not allowed" : ""))")
    }

    // MARK: announcing
    private func startAnnouncing() {
        let op = Op(self)
        let err = DNSServiceRegister(&op.ref, 0, 0, name, Bonjour.type, nil, nil, port.bigEndian, 0, nil, { _, _, err, _, _, _, p in
            let op = Op.of(p), o = op.owner
            guard o.announcing === op else { return }
            if err != 0 { op.end(); o.announcing = nil; o.failed(err, "announcing") } else { o.say("announced on Bonjour") }
        }, op.me)
        announcing = run(op, err, "announcing") ? op : nil
    }

    // MARK: looking
    private func startLooking() {
        let op = Op(self)
        let err = DNSServiceBrowse(&op.ref, 0, 0, Bonjour.type, nil, { _, flags, iface, err, name, type, domain, p in
            let op = Op.of(p), o = op.owner
            guard o.looking === op else { return }
            if err != 0 { o.stopLooking(); o.failed(err, "looking"); return }
            guard let name, let type, let domain else { return }
            let n = String(cString: name)
            if n == o.name { return }                   // this machine
            o.seen(n, String(cString: type), String(cString: domain), iface, there: flags & 2 != 0)     // kDNSServiceFlagsAdd
        }, op.me)
        looking = run(op, err, "looking") ? op : nil
    }

    private func stopLooking() {
        looking?.end(); looking = nil
        asking.values.forEach { $0.end() }
        asking = [:]; known = [:]
    }

    private func seen(_ name: String, _ type: String, _ domain: String, _ iface: UInt32, there: Bool) {
        let key = "\(name)|\(iface)"
        asking.removeValue(forKey: key)?.end()
        guard there else { known[key] = nil; return }
        var buf = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
        if iface != 0, if_indextoname(iface, &buf) != nil, Lan.notLocal(String(cString: buf)) { return }
        guard asking.count < 64 else { return }
        let op = Op(self, key)
        let err = DNSServiceResolve(&op.ref, 0, iface, name, type, domain, { _, _, iface, err, _, host, _, _, _, p in
            let op = Op.of(p), o = op.owner
            guard o.asking[op.key] === op else { return }
            op.end(); o.asking[op.key] = nil
            guard err == 0, let host else { return }
            o.address(op.key, String(cString: host), iface)
        }, op.me)
        if run(op, err, "asking for a machine") { asking[key] = op }
    }

    private func address(_ key: String, _ host: String, _ iface: UInt32) {
        let op = Op(self, key)
        // (3: IPv4 and IPv6. It goes on running, so an address that changes is told too.)
        let err = DNSServiceGetAddrInfo(&op.ref, 0, iface, 3, host, { _, flags, iface, err, _, addr, _, p in
            let op = Op.of(p), o = op.owner
            guard o.asking[op.key] === op, err == 0, let addr else { return }
            var st = sockaddr_storage()
            memcpy(&st, addr, min(Int(addr.pointee.sa_len), MemoryLayout<sockaddr_storage>.size))
            if st.ss_family == sa_family_t(AF_INET6) {
                withUnsafeMutablePointer(to: &st) { $0.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { a in
                    if a.pointee.sin6_scope_id == 0, a.pointee.sin6_addr.__u6_addr.__u6_addr8.0 == 0xfe { a.pointee.sin6_scope_id = iface }
                } }
            }
            guard let ip = NetAddr.string(&st), !NetAddr.isXlat(ip) else { return }
            if flags & 2 != 0 {
                if o.known[op.key, default: []].insert(ip).inserted { o.found(ip) }
            } else { o.known[op.key]?.remove(ip) }
        }, op.me)
        if run(op, err, "asking for an address") { asking[key] = op }
    }

    /// `ClipBridge --bonjour-check` and the iPhone's self-test: one announces, another finds it through the system's
    /// Bonjour service and gets an address. What went wrong, if anything.
    static func check(_ secs: TimeInterval = 15) -> (bad: [String], addresses: [String]) {
        let a = Bonjour(port: Lan.port, found: { _ in }, log: { print("  one:", $0) })
        let b = Bonjour(port: Lan.port, found: { _ in }, log: { print("  other:", $0) })
        defer { a.stop(); b.stop() }
        let end = now() + secs
        while now() < end {
            a.want(announce: true, look: false); b.want(announce: false, look: true)
            Thread.sleep(forTimeInterval: 0.5)
            if a.denied || b.denied { return (["Local Network is not allowed here"], []) }
            let ips = b.from(a.name)
            if !ips.isEmpty {
                a.stop()                                // the announcement goes when it stops
                let gone = now() + 5
                while now() < gone { if b.from(a.name).isEmpty { return ([], ips) }; Thread.sleep(forTimeInterval: 0.2) }
                return (["still announced after stopping"], ips)
            }
        }
        return (["not found in \(Int(secs)) s"], [])
    }
    private func from(_ n: String) -> [String] { queue.sync { Set(known.filter { $0.key.hasPrefix(n + "|") }.values.flatMap { $0 }).sorted() } }
}

#if os(macOS)
/// macOS 15 asks the person whether an app may use the local network. Said no, ClipBridge finds nobody and says why.
enum LocalNetwork {
    static let off = "Local Network is off for this app, so it can't find your machines. Turn it on in System Settings, Privacy & Security, Local Network."
    static func open() {
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork") { NSWorkspace.shared.open(u) }
    }
}
#endif
