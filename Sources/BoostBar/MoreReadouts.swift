import Foundation
import Network
import IOKit

// Extra lines for the hover panels: this Mac's address and VPN, latency, the apps using the network and the GPU, and
// Bluetooth devices' batteries. Everything here is measured only while a panel that shows it is open: each `lines`
// call starts a fresh reading in the background if the last one is stale, and returns what is known so far.

/// This Mac's address on the network, and whether a VPN is up. Read from the interface list; nothing is sent.
enum NetAddresses {
    struct Info { var ip: String?; var interface: String?; var vpn: String? }

    static func read() -> Info {
        var info = Info()
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let start = first else { return info }
        defer { freeifaddrs(first) }
        var best = 99
        for p in sequence(first: start, next: { $0.pointee.ifa_next }) {
            let a = p.pointee
            guard let sa = a.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET), (a.ifa_flags & UInt32(IFF_UP)) != 0,
                  (a.ifa_flags & UInt32(IFF_LOOPBACK)) == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host), name = String(cString: a.ifa_name)
            if ip.hasPrefix("169.254.") { continue }
            // a tunnel with an IPv4 address of its own is a VPN (macOS keeps empty utun interfaces around; those have none)
            if name.hasPrefix("utun") || name.hasPrefix("ipsec") || name.hasPrefix("ppp") || name.hasPrefix("tun") || name.hasPrefix("tap") {
                if info.vpn == nil { info.vpn = "\(name), \(ip)" }
                continue
            }
            // en0 before en1 …, and those before bridges and the rest
            let rank = name.hasPrefix("en") ? (Int(name.dropFirst(2)) ?? 9) : 50
            if rank < best { best = rank; info.ip = ip; info.interface = name }
        }
        return info
    }

    static var line: String {
        let i = read()
        var parts = [i.ip.map { "This Mac: \($0)" } ?? "This Mac: no address"]
        parts.append(i.vpn.map { "VPN on (\($0))" } ?? "VPN off")
        return parts.joined(separator: "  ·  ")
    }
}

/// How long a connection to biz-cord.com takes to open: one TCP handshake, which is about what a ping measures.
/// Probed every 5 seconds while the network panel is open; nothing is sent otherwise.
final class LatencyProbe {
    static let shared = LatencyProbe()
    static let host = "biz-cord.com"
    private var samples: [Double?] = []          // milliseconds; nil = no answer
    private var lastProbe = Date.distantPast
    private var lastTouch = Date.distantPast
    private var probing = false
    private let queue = DispatchQueue(label: "boostbar.latency")

    var line: String {
        let now = Date()
        // a panel reopened after a while starts a fresh run
        if now.timeIntervalSince(lastTouch) > 120 { samples.removeAll() }
        lastTouch = now
        if !probing, now.timeIntervalSince(lastProbe) >= 5 { probe() }
        let got = samples.compactMap { $0 }
        guard let last = samples.last else { return "Latency: measuring…" }
        let lost = samples.count - got.count
        guard let ms = last else { return "Latency: no answer from \(Self.host) (\(lost) of \(samples.count) lost)" }
        var s = String(format: "Latency: %.0f ms", ms)
        if got.count > 1 { s += String(format: " (average %.0f", got.reduce(0, +) / Double(got.count)) + (lost > 0 ? ", \(lost) of \(samples.count) lost)" : ")") }
        return s + " to \(Self.host)"
    }

    private func probe() {
        probing = true
        lastProbe = Date()
        let c = NWConnection(host: NWEndpoint.Host(Self.host), port: 443, using: .tcp)
        let began = DispatchTime.now()
        final class Once { var done = false }
        let once = Once()
        let queue = self.queue
        let finish: (Double?) -> Void = { [weak self] ms in
            // always called on `queue`
            guard !once.done else { return }
            once.done = true
            c.cancel()
            DispatchQueue.main.async {
                guard let self else { return }
                self.samples.append(ms)
                if self.samples.count > 20 { self.samples.removeFirst(self.samples.count - 20) }
                self.probing = false
            }
        }
        c.stateUpdateHandler = { state in
            switch state {
            case .ready: finish(Double(DispatchTime.now().uptimeNanoseconds - began.uptimeNanoseconds) / 1_000_000)
            case .failed, .cancelled: finish(nil)
            default: break
            }
        }
        c.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 3) { finish(nil) }
    }
}

#if !APPSTORE
/// The apps moving the most data right now, from macOS's own `nettop` (two readings a second apart, compared).
/// Run only while the network panel is open, at most every 4 seconds.
final class NetTop {
    static let shared = NetTop()
    private(set) var entries: [(name: String, down: Double, up: Double)] = []
    private var measured = false
    private var running = false
    private var lastRun = Date.distantPast

    /// "name.pid" → (bytes in, bytes out), from one block of nettop's CSV.
    static func parse(_ text: String) -> [[String: (Double, Double)]] {
        var blocks: [[String: (Double, Double)]] = []
        var inCol = 2, outCol = 3
        for raw in text.split(separator: "\n") {
            let f = raw.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            if let i = f.firstIndex(of: "bytes_in"), let o = f.firstIndex(of: "bytes_out") {      // a header starts a new reading
                inCol = i; outCol = o
                blocks.append([:])
                continue
            }
            guard !blocks.isEmpty, f.count > max(inCol, outCol), f.count > 1, let i = Double(f[inCol]), let o = Double(f[outCol]) else { continue }
            // some macOS versions print the header once only: a process seen a second time starts the next reading
            if blocks[blocks.count - 1][f[1]] != nil { blocks.append([:]) }
            blocks[blocks.count - 1][f[1]] = (i, o)
        }
        return blocks
    }

    /// The busiest apps between two readings, as bytes a second.
    static func top(_ blocks: [[String: (Double, Double)]], seconds: Double, count: Int = 5) -> [(name: String, down: Double, up: Double)] {
        guard blocks.count >= 2, let a = blocks.first, let b = blocks.last else { return [] }
        // The first reading is each process's total so far. The second is either the new total (never smaller) or, on
        // some macOS versions, just what moved since the first. Totals that went down mean it is the second kind.
        var totalA = 0.0, totalB = 0.0
        for (key, now) in b { if let before = a[key] { totalA += before.0 + before.1; totalB += now.0 + now.1 } }
        let changes = totalB < totalA
        var out: [(name: String, down: Double, up: Double)] = []
        for (key, now) in b {
            guard let before = a[key] else { continue }
            let down = (changes ? now.0 : max(0, now.0 - before.0)) / seconds, up = (changes ? now.1 : max(0, now.1 - before.1)) / seconds
            guard down + up >= 1 else { continue }
            // "Google Chrome H.1234" → the name without the process number
            let name = key.split(separator: ".").dropLast().joined(separator: ".")
            out.append((name.isEmpty ? key : name, down, up))
        }
        return Array(out.sorted { $0.down + $0.up > $1.down + $1.up }.prefix(count))
    }

    func lines(_ rate: (Double) -> String) -> [String] {
        if !running, Date().timeIntervalSince(lastRun) >= 4 { run() }
        guard measured else { return ["Top apps: measuring…"] }
        guard !entries.isEmpty else { return [] }
        let items = entries.map { "\($0.name.count > 20 ? String($0.name.prefix(19)) + "…" : $0.name) ▼\(rate($0.down)) ▲\(rate($0.up))" }
        var out = ["Top apps: " + items.prefix(2).joined(separator: "  ·  ")]
        if items.count > 2 { out.append("      " + items.dropFirst(2).prefix(3).joined(separator: "  ·  ")) }
        return out
    }

    private func run() {
        running = true
        lastRun = Date()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            // -P per process, -x raw numbers, -L 2 two readings, -s 1 a second apart, -J only the columns we use
            let r = Shell.run("/usr/bin/nettop", ["-P", "-x", "-L", "2", "-s", "1", "-J", "bytes_in,bytes_out"])
            let top = NetTop.top(NetTop.parse(r.out), seconds: 1)
            DispatchQueue.main.async {
                guard let self else { return }
                self.entries = top
                self.measured = r.status == 0
                self.running = false
            }
        }
    }
}

/// Bluetooth devices' battery levels, from macOS's own report (`system_profiler`). Read only while the battery panel
/// is open, at most once a minute, since it takes a second or so.
final class BluetoothBatteries {
    static let shared = BluetoothBatteries()
    private(set) var devices: [String] = []
    private var running = false
    private var lastRun = Date.distantPast

    /// "AirPods Pro: left 80%, right 75%, case 40%" / "MX Master 3: 60%" for each connected device that reports one.
    static func parse(_ data: Data) -> [String] {
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [] }
        var out: [String] = []
        for controller in (o["SPBluetoothDataType"] as? [[String: Any]]) ?? [] {
            for entry in (controller["device_connected"] as? [[String: Any]]) ?? [] {
                for (name, v) in entry {
                    guard let p = v as? [String: Any] else { continue }
                    func level(_ k: String) -> String? { p[k] as? String }
                    var parts: [String] = []
                    if let m = level("device_batteryLevelMain") { parts.append(m) }
                    if let l = level("device_batteryLevelLeft") { parts.append("left \(l)") }
                    if let r = level("device_batteryLevelRight") { parts.append("right \(r)") }
                    if let c = level("device_batteryLevelCase") { parts.append("case \(c)") }
                    if !parts.isEmpty { out.append("\(name): \(parts.joined(separator: ", "))") }
                }
            }
        }
        return out.sorted()
    }

    var lines: [String] {
        if !running, Date().timeIntervalSince(lastRun) >= 60 { run() }
        return devices
    }

    private func run() {
        running = true
        lastRun = Date()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let r = Shell.run("/usr/sbin/system_profiler", ["SPBluetoothDataType", "-json"])
            let list = BluetoothBatteries.parse(Data(r.out.utf8))
            DispatchQueue.main.async { self?.devices = list; self?.running = false }
        }
    }
}
#endif

/// The apps keeping the GPU busiest. macOS has no public per-app GPU figure; this reads the running total of GPU time
/// each app's graphics connection reports in the I/O registry (Apple silicon) and compares two readings. If the
/// numbers aren't there, it says nothing.
final class GPUTop {
    static let shared = GPUTop()
    private var last: (at: TimeInterval, time: [Int32: Double])?
    private var names: [Int32: String] = [:]
    private(set) var entries: [ProcessPeek.Entry] = []
    private var lastRead: TimeInterval = 0

    /// GPU nanoseconds used so far, by process.
    private func read() -> [Int32: Double] {
        var out: [Int32: Double] = [:]
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &it) == KERN_SUCCESS else { return out }
        defer { IOObjectRelease(it) }
        while case let accel = IOIteratorNext(it), accel != 0 {
            defer { IOObjectRelease(accel) }
            var kids: io_iterator_t = 0
            guard IORegistryEntryGetChildIterator(accel, kIOServicePlane, &kids) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(kids) }
            while case let client = IOIteratorNext(kids), client != 0 {
                defer { IOObjectRelease(client) }
                // "pid 1234, Safari"
                guard let creator = IORegistryEntryCreateCFProperty(client, "IOUserClientCreator" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String,
                      let usage = IORegistryEntryCreateCFProperty(client, "AppUsage" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [[String: Any]] else { continue }
                let bits = creator.split(separator: ",", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                guard let first = bits.first, first.hasPrefix("pid "), let pid = Int32(first.dropFirst(4)) else { continue }
                if bits.count > 1 { names[pid] = bits[1] }
                let ns = usage.reduce(0.0) { $0 + (($1["accumulatedGPUTime"] as? NSNumber)?.doubleValue ?? 0) }
                out[pid, default: 0] += ns
            }
        }
        return out
    }

    /// Share of one second of GPU time each app used since the last look (1.0 = the GPU flat out for that app).
    func lines(_ appLines: (String, [ProcessPeek.Entry], (Double) -> String) -> [String]) -> [String] {
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastRead >= 2 {
            lastRead = now
            let t = read()
            if let l = last, now - l.at > 0.5, now - l.at < 30 {
                let span = (now - l.at) * 1_000_000_000
                entries = t.compactMap { pid, ns -> ProcessPeek.Entry? in
                    guard let before = l.time[pid], ns > before else { return nil }
                    let share = (ns - before) / span
                    return share >= 0.005 ? ProcessPeek.Entry(name: names[pid] ?? "pid \(pid)", value: min(share, 1)) : nil
                }.sorted { $0.value > $1.value }.prefix(5).map { $0 }
            }
            last = (now, t)
        }
        return appLines("Top apps", entries, { String(format: "%.0f%%", $0 * 100) })
    }
}
