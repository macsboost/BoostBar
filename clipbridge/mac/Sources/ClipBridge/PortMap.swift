// Reachable from other networks (0.4.11): asks the home router to forward ClipBridge's TCP port to this Mac with
// UPnP IGD and then NAT-PMP, and finds the router's public address. Mirrors clipbridge/linux/clipbridge/portmap.py.
// Every request goes to the router on the local network; nothing here talks to the internet.
import Foundation

enum PortMap {
    static let services = ["urn:schemas-upnp-org:service:WANIPConnection:2", "urn:schemas-upnp-org:service:WANIPConnection:1",
                           "urn:schemas-upnp-org:service:WANPPPConnection:1"]
    static let lease = 3600, renew: TimeInterval = 1800, portTries = 10

    /// The router's "public" address is itself private or the provider's shared range (100.64/10): double NAT or
    /// carrier-grade NAT, so a forward on this router does not reach this machine from outside.
    static func shared(_ ip: String) -> Bool {
        let p = ip.split(separator: ".").compactMap { Int($0) }
        guard p.count == 4 else { return true }
        return p[0] == 10 || p[0] == 127 || (p[0] == 172 && (16...31).contains(p[1])) || (p[0] == 192 && p[1] == 168)
            || (p[0] == 100 && (64...127).contains(p[1])) || (p[0] == 169 && p[1] == 254)
    }

    /// This Mac's IPv4 addresses on interfaces that are up (not loopback, not link-local).
    static func localAddresses() -> [String] {
        var out: [String] = []
        var ifa: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifa) == 0, let first = ifa else { return out }
        defer { freeifaddrs(ifa) }
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let f = Int32(bitPattern: p.pointee.ifa_flags)
            guard let a = p.pointee.ifa_addr, a.pointee.sa_family == UInt8(AF_INET),
                  f & IFF_UP != 0, f & IFF_LOOPBACK == 0 else { continue }
            #if os(iOS)
            if Lan.notLocal(String(cString: p.pointee.ifa_name)) { continue }       // cellular data and VPNs: never searched or told
            #endif
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(a, socklen_t(a.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let ip = String(cString: host)
                // 192.0.0.0/24: 464XLAT stand-ins on IPv6-only networks, which no other machine can reach
                if !ip.hasPrefix("169.254.") && !ip.hasPrefix("192.0.0.") && !out.contains(ip) { out.append(ip) }
            }
        }
        return out
    }

    /// This Mac's IPv6 addresses that others on its networks might reach: global and unique-local (not link-local,
    /// loopback, multicast, deprecated or temporary privacy addresses when a stable one exists). At most 4.
    static func localAddresses6() -> [String] {
        var stable: [String] = [], temporary: [String] = []
        var ifa: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifa) == 0, let first = ifa else { return [] }
        defer { freeifaddrs(ifa) }
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let f = Int32(bitPattern: p.pointee.ifa_flags)
            guard let a = p.pointee.ifa_addr, a.pointee.sa_family == UInt8(AF_INET6),
                  f & IFF_UP != 0, f & IFF_LOOPBACK == 0 else { continue }
            #if os(iOS)
            if Lan.notLocal(String(cString: p.pointee.ifa_name)) { continue }       // cellular data and VPNs: never searched or told
            #endif
            let b: [UInt8] = a.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { s in
                var ad = s.pointee.sin6_addr
                return withUnsafeBytes(of: &ad) { Array($0) }
            }
            if (b[0] == 0xfe && (b[1] & 0xc0) == 0x80) || b[0] == 0xff { continue }      // link-local, multicast
            if b[0..<10].allSatisfy({ $0 == 0 }) { continue }                              // ::, ::1, mapped
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(a, socklen_t(a.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = NetAddr.bare(String(cString: host))
            // macOS marks privacy addresses only through an ioctl; a second address on the same /64 is most likely
            // one, so the first seen per prefix counts as stable
            let prefix = b[0..<8]
            if stable.contains(where: { s in PortMap.prefix64(s) == Array(prefix) }) { if !temporary.contains(ip) { temporary.append(ip) } }
            else if !stable.contains(ip) { stable.append(ip) }
        }
        return Array((stable + temporary).prefix(4))
    }

    static func prefix64(_ ip: String) -> [UInt8] {
        var in6 = in6_addr()
        guard inet_pton(AF_INET6, ip, &in6) == 1 else { return [] }
        return Array(withUnsafeBytes(of: &in6) { Array($0) }[0..<8])
    }

    static func defaultGateway() -> String? {
        #if os(macOS)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/sbin/route")
        p.arguments = ["-n", "get", "default"]
        let o = Foundation.Pipe()
        p.standardOutput = o; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        p.waitUntilExit()
        let s = String(data: o.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return firstMatch(s, #"gateway:\s*([\d.]+)"#)
        #else
        return nil              // an iPhone runs no other programs, and doesn't ask the router for a port
        #endif
    }

    static func firstMatch(_ s: String, _ pattern: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]),
              let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)), m.numberOfRanges > 1,
              let r = Range(m.range(at: 1), in: s) else { return nil }
        return String(s[r])
    }

    // MARK: NAT-PMP (RFC 6886)
    static func natpmpMapRequest(_ inPort: UInt16, _ outPort: UInt16, _ lease: UInt32) -> Data {
        var d = Data([0, 2, 0, 0])
        for v in [inPort, outPort] { d.append(UInt8(v >> 8)); d.append(UInt8(v & 0xff)) }
        for i in stride(from: 24, through: 0, by: -8) { d.append(UInt8((lease >> UInt32(i)) & 0xff)) }
        return d
    }

    static func natpmpParseExternal(_ d: Data) -> String? {
        let b = [UInt8](d)
        guard b.count >= 12, b[0] == 0, b[1] == 128, b[2] == 0, b[3] == 0 else { return nil }
        return "\(b[8]).\(b[9]).\(b[10]).\(b[11])"
    }

    static func natpmpParseMap(_ d: Data) -> UInt16? {
        let b = [UInt8](d)
        guard b.count >= 16, b[0] == 0, b[1] == 130, b[2] == 0, b[3] == 0 else { return nil }
        return UInt16(b[10]) << 8 | UInt16(b[11])
    }

    /// Sends one UDP packet and waits for an answer from that host; tries 3 times.
    static func udpAsk(_ host: String, _ port: UInt16, _ pkt: Data, tries: Int = 3) -> Data? {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET); a.sin_port = port.bigEndian
        inet_pton(AF_INET, host, &a.sin_addr)
        for i in 0..<tries {
            var tv = timeval(tv_sec: i + 1, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            _ = pkt.withUnsafeBytes { b in withUnsafePointer(to: &a) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, b.baseAddress, pkt.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } } }
            var buf = [UInt8](repeating: 0, count: 64)
            let n = recv(fd, &buf, buf.count, 0)
            if n > 0 { return Data(buf[0..<n]) }
        }
        return nil
    }

    // MARK: UPnP IGD
    static func ssdpFind() -> String? {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET); a.sin_port = UInt16(1900).bigEndian
        inet_pton(AF_INET, "239.255.255.250", &a.sin_addr)
        for st in ["urn:schemas-upnp-org:device:InternetGatewayDevice:1"] + services {
            let m = Data("M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 2\r\nST: \(st)\r\n\r\n".utf8)
            _ = m.withUnsafeBytes { b in withUnsafePointer(to: &a) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, b.baseAddress, m.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } } }
        }
        let end = Date().addingTimeInterval(2)
        while Date() < end {
            var buf = [UInt8](repeating: 0, count: 2048)
            let n = recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            if let loc = firstMatch(String(decoding: buf[0..<n], as: UTF8.self), #"(?m)^location:\s*(\S+)"#) { return loc }
        }
        return nil
    }

    static func upnpControl(_ xml: String, base: String) -> (String, String)? {
        guard let re = try? NSRegularExpression(pattern: "<service>(.*?)</service>", options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return nil }
        for m in re.matches(in: xml, range: NSRange(xml.startIndex..., in: xml)) {
            guard let r = Range(m.range(at: 1), in: xml) else { continue }
            let svc = String(xml[r])
            if let t = firstMatch(svc, #"<serviceType>\s*(.*?)\s*</serviceType>"#), services.contains(t),
               let c = firstMatch(svc, #"<controlURL>\s*(.*?)\s*</controlURL>"#) {
                let b = firstMatch(xml, #"<URLBase>\s*(.*?)\s*</URLBase>"#) ?? base
                guard let u = URL(string: c, relativeTo: URL(string: b)) else { return nil }
                return (t, u.absoluteString)
            }
        }
        return nil
    }

    static func soapBody(_ service: String, _ action: String, _ args: [(String, String)]) -> String {
        let inner = args.map { "<\($0.0)>\($0.1)</\($0.0)>" }.joined()
        return "<?xml version=\"1.0\"?><s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" "
            + "s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\"><s:Body>"
            + "<u:\(action) xmlns:u=\"\(service)\">\(inner)</u:\(action)></s:Body></s:Envelope>"
    }

    static func http(_ req: URLRequest) -> (Int, String) {
        var out = (0, "")
        let done = DispatchSemaphore(value: 0)
        var r = req
        r.timeoutInterval = 4
        URLSession.shared.dataTask(with: r) { d, resp, _ in
            out = ((resp as? HTTPURLResponse)?.statusCode ?? 0, String(decoding: d ?? Data(), as: UTF8.self))
            done.signal()
        }.resume()
        _ = done.wait(timeout: .now() + 6)
        return out
    }

    static func soap(_ url: String, _ service: String, _ action: String, _ args: [(String, String)]) -> (Int, String) {
        guard let u = URL(string: url) else { return (0, "") }
        var r = URLRequest(url: u)
        r.httpMethod = "POST"
        r.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        r.setValue("\"\(service)#\(action)\"", forHTTPHeaderField: "SOAPAction")
        r.httpBody = Data(soapBody(service, action, args).utf8)
        return http(r)
    }
}

/// Keeps a forward on the router while enabled. `state` for the menu: off, trying, ok, manual, shared.
final class PortMapper {
    private weak var engine: Engine?
    let port: UInt16
    private(set) var state = "off", publicIP: String?, how: String?, external: UInt16 = 0
    private var upnp: (String, String, UInt16)?
    private let wake = DispatchSemaphore(value: 0)

    init(engine: Engine, port: UInt16) {
        self.engine = engine; self.port = port
        spawn { [weak self] in self?.loop() }
    }

    func poke() { wake.signal() }

    var address: String? { state == "ok" ? "\(publicIP ?? ""):\(external)" : nil }

    private func loop() {
        while let e = engine {
            if e.reachableEnabled { refresh() } else if state != "off" { remove(); set("off", nil, nil, 0) }
            _ = wake.wait(timeout: .now() + (state == "ok" ? PortMap.renew : 300))
        }
    }

    private func set(_ st: String, _ ip: String?, _ h: String?, _ ext: UInt16) {
        let changed = st != state || ip != publicIP || ext != external
        state = st; publicIP = ip; how = h; external = ext
        if changed { engine?.reachChanged(self) }
    }

    private func refresh() {
        if state == "off" { set("trying", nil, nil, 0) }
        if let got = tryUPnP() ?? tryNATPMP() {
            set(PortMap.shared(got.0) ? "shared" : "ok", got.0, got.2, got.1)
        } else {
            set("manual", nil, nil, 0)
        }
    }

    private func tryUPnP() -> (String, UInt16, String)? {
        guard let loc = PortMap.ssdpFind(), let lu = URL(string: loc) else { return nil }
        let (code, desc) = PortMap.http(URLRequest(url: lu))
        guard code == 200, let sc = PortMap.upnpControl(desc, base: loc), let host = lu.host else { return nil }
        let (service, url) = sc
        let me = PortMap.localAddresses().first { $0.split(separator: ".").prefix(3) == host.split(separator: ".").prefix(3) }
            ?? PortMap.localAddresses().first ?? ""
        let (c2, x) = PortMap.soap(url, service, "GetExternalIPAddress", [])
        guard c2 == 200, let ip = PortMap.firstMatch(x, #"<NewExternalIPAddress>\s*([\d.]+)\s*</NewExternalIPAddress>"#) else { return nil }
        var lease = PortMap.lease
        for ext in port..<(port + UInt16(PortMap.portTries)) {
            func args(_ l: Int) -> [(String, String)] {
                [("NewRemoteHost", ""), ("NewExternalPort", "\(ext)"), ("NewProtocol", "TCP"), ("NewInternalPort", "\(port)"),
                 ("NewInternalClient", me), ("NewEnabled", "1"), ("NewPortMappingDescription", "ClipBridge"),
                 ("NewLeaseDuration", "\(l)")]
            }
            var (c, r) = PortMap.soap(url, service, "AddPortMapping", args(lease))
            if c != 200, PortMap.firstMatch(r, #"<errorCode>\s*(\d+)\s*</errorCode>"#) == "725" {
                lease = 0                                       // only permanent leases: removed on quit
                (c, r) = PortMap.soap(url, service, "AddPortMapping", args(0))
            }
            if c == 200 { upnp = (service, url, ext); return (ip, ext, "UPnP") }
            if PortMap.firstMatch(r, #"<errorCode>\s*(\d+)\s*</errorCode>"#) != "718" { return nil }   // 718: port taken
        }
        return nil
    }

    private func tryNATPMP() -> (String, UInt16, String)? {
        guard let gw = PortMap.defaultGateway(), let d = PortMap.udpAsk(gw, 5351, Data([0, 0])),
              let ip = PortMap.natpmpParseExternal(d),
              let m = PortMap.udpAsk(gw, 5351, PortMap.natpmpMapRequest(port, port, UInt32(PortMap.lease))),
              let ext = PortMap.natpmpParseMap(m) else { return nil }
        return (ip, ext, "NAT-PMP")
    }

    func remove() {
        if let u = upnp {
            let (service, url, ext) = u
            upnp = nil
            _ = PortMap.soap(url, service, "DeletePortMapping", [("NewRemoteHost", ""), ("NewExternalPort", "\(ext)"), ("NewProtocol", "TCP")])
        } else if how == "NAT-PMP", let gw = PortMap.defaultGateway() {
            _ = PortMap.udpAsk(gw, 5351, PortMap.natpmpMapRequest(port, 0, 0), tries: 1)
        }
    }
}
