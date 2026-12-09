import Foundation
import Network

/// Listens the way a NightDriverStrip does (TCP, port 49152 unless changed), so NightDriverServer, NDSCPP or any other
/// sender written for Dave Plummer's strips can drive the desktop string. Frames are parsed by `StreamParser`; nothing
/// is sent back. The wire format has no sign-in, so the listener is on this computer only unless the local network is
/// chosen, and frame size and connection count are capped.
final class LightStreamServer {
    struct Status {
        var listening = false
        var address = ""
        var clients = 0
        var fps = 0.0
        var leds = 0
        var error: String?
        var looksSwapped = false
    }

    static let maxClients = 4
    private let q = DispatchQueue(label: "com.macsboost.boostbar.lights.stream")
    private let lock = NSLock()
    private var listener: NWListener?
    private var clients: [ObjectIdentifier: NWConnection] = [:]
    private var pending: [(due: Double, frame: StreamFrame)] = []
    private var status = Status()
    private var stamps: [Double] = []
    private var bigEndian = false
    private(set) var lastFrameAt = 0.0
    private var config = ""

    var snapshot: Status { lock.lock(); defer { lock.unlock() }; return status }

    func start(port: Int, lan: Bool, bigEndian: Bool) {
        let key = "\(port)|\(lan)|\(bigEndian)"
        if listener != nil, key == config { return }
        stop()
        config = key
        self.bigEndian = bigEndian
        guard let p = NWEndpoint.Port(rawValue: UInt16(clamping: port)), port > 0 else {
            set { $0.error = "That port can't be used." }
            return
        }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        do {
            let l: NWListener
            if lan { l = try NWListener(using: params, on: p) } else {
                params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: p)
                l = try NWListener(using: params)
            }
            l.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready: self?.set { $0.listening = true; $0.error = nil; $0.address = (lan ? "every address" : "127.0.0.1") + ", port \(port)" }
                case .failed(let e): self?.set { $0.listening = false; $0.error = "Couldn't listen on port \(port): \(e.localizedDescription)" }
                case .waiting(let e): self?.set { $0.listening = false; $0.error = "Waiting for port \(port): \(e.localizedDescription)" }
                default: break
                }
            }
            l.newConnectionHandler = { [weak self] c in self?.accept(c) }
            l.start(queue: q)
            listener = l
        } catch {
            set { $0.listening = false; $0.error = "Couldn't listen on port \(port): \(error.localizedDescription)" }
        }
    }

    func stop() {
        listener?.cancel(); listener = nil; config = ""
        q.async { [weak self] in
            guard let self else { return }
            for c in self.clients.values { c.cancel() }
            self.clients = [:]
        }
        lock.lock(); pending = []; status = Status(); stamps = []; lock.unlock()
    }

    private func set(_ change: (inout Status) -> Void) { lock.lock(); change(&status); lock.unlock() }

    private func accept(_ c: NWConnection) {
        guard clients.count < Self.maxClients else { c.cancel(); return }
        let id = ObjectIdentifier(c)
        clients[id] = c
        set { $0.clients = self.clients.count }
        var parser = StreamParser(bigEndian: bigEndian)
        func drop() {
            c.cancel()
            self.clients[id] = nil
            self.set { $0.clients = self.clients.count }
        }
        func read() {
            c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, done, error in
                guard let self else { return }
                if let data, !data.isEmpty {
                    do {
                        let frames = try parser.feed([UInt8](data))
                        if !frames.isEmpty { self.take(frames) }
                    } catch {
                        let swapped = parser.looksSwapped
                        self.set { $0.error = "A sender was dropped: \(error)"; $0.looksSwapped = swapped }
                        drop(); return
                    }
                }
                if done || error != nil { drop() } else { read() }
            }
        }
        c.stateUpdateHandler = { state in
            if case .failed = state { drop() }
        }
        c.start(queue: q)
        read()
    }

    private func take(_ frames: [StreamFrame]) {
        let now = Date().timeIntervalSince1970
        lock.lock()
        for f in frames where f.channel <= 1 {      // channel 0 (all) and 1 are the desktop string
            pending.append((due: f.due(now: now), frame: f))
            stamps.append(now)
            status.leds = f.count
        }
        if pending.count > 240 { pending.removeFirst(pending.count - 240) }
        stamps.removeAll { now - $0 > 2 }
        status.fps = Double(stamps.count) / 2
        status.looksSwapped = false
        lock.unlock()
    }

    /// The newest frame whose time has come (earlier ones that are also due are skipped).
    func next(now: Double) -> StreamFrame? {
        lock.lock(); defer { lock.unlock() }
        var out: StreamFrame?
        while let first = pending.first, first.due <= now { out = first.frame; pending.removeFirst() }
        if out != nil { lastFrameAt = now }
        if now - (stamps.last ?? 0) > 2 { status.fps = 0 }
        return out
    }
}

/// DMX over IP: listens for Art-Net (UDP 6454) and sACN / E1.31 (UDP 5568, with the multicast groups of universes 1
/// to 8 joined when the local network is allowed). On this computer only unless the local network is chosen.
final class LightDMXServer {
    private let q = DispatchQueue(label: "com.macsboost.boostbar.lights.dmx")
    private let lock = NSLock()
    private var sources: [DispatchSourceRead] = []
    private var state = DMXState()
    private var stamps: [Double] = []
    private var lastAt = 0.0
    private var config: Bool?
    private var error: String?

    var live: Bool { lock.lock(); defer { lock.unlock() }; return Date().timeIntervalSince1970 - lastAt < 5 }

    func fill(_ leds: inout [LightEngine.Led], first: Int, rgbw: Bool) {
        lock.lock(); defer { lock.unlock() }
        state.fill(&leds, first: state.first(first), rgbw: rgbw)
    }

    func start(lan: Bool) {
        if !sources.isEmpty, config == lan { return }
        stop(); config = lan; error = nil
        for port in [UInt16(6454), 5568] {
            let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard fd >= 0 else { error = "Couldn't open a UDP socket."; continue }
            var yes: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr.s_addr = lan ? 0 : inet_addr("127.0.0.1")
            let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            guard bound == 0 else { error = "Couldn't listen on UDP port \(port)."; close(fd); continue }
            if lan, port == 5568 {
                for u in 1...8 {
                    var m = ip_mreq(imr_multiaddr: in_addr(s_addr: inet_addr("239.255.0.\(u)")), imr_interface: in_addr(s_addr: 0))
                    setsockopt(fd, IPPROTO_IP, IP_ADD_MEMBERSHIP, &m, socklen_t(MemoryLayout<ip_mreq>.size))
                }
            }
            let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: q)
            src.setEventHandler { [weak self] in
                var buf = [UInt8](repeating: 0, count: 700)
                let n = recv(fd, &buf, 700, 0)
                guard n > 0, let p = DMXPacket.parse(Array(buf[0..<n])), let self else { return }
                let now = Date().timeIntervalSince1970
                self.lock.lock()
                self.state.take(p); self.lastAt = now; self.stamps.append(now)
                if self.stamps.count > 400 { self.stamps.removeFirst(200) }
                self.lock.unlock()
            }
            src.setCancelHandler { close(fd) }
            src.resume()
            sources.append(src)
        }
    }

    func stop() {
        for s in sources { s.cancel() }
        sources = []; config = nil
        lock.lock(); state = DMXState(); stamps = []; lastAt = 0; lock.unlock()
    }

    var status: String {
        lock.lock(); defer { lock.unlock() }
        if sources.isEmpty { return error ?? "Starting…" }
        let now = Date().timeIntervalSince1970, pps = stamps.filter { now - $0 < 2 }.count / 2
        var out = "Listening for Art-Net (UDP 6454) and sACN (UDP 5568)."
        if state.universes.isEmpty || now - lastAt >= 5 { out += " Nothing heard." } else {
            let list = state.universes.keys.sorted().map(String.init).joined(separator: ", ")
            out += " Hearing universe\(state.universes.count == 1 ? "" : "s") \(list), \(pps) packets a second."
        }
        return error.map { out + " " + $0 } ?? out
    }
}
