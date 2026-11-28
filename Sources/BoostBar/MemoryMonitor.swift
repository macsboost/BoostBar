import Foundation
import Darwin

/// The Mac's memory, as Activity Monitor breaks it down: app memory, wired, compressed, cached files, free, swap,
/// and the kernel's memory-pressure level. Read from the VM statistics and sysctl; no permission needed.
final class MemoryMonitor {
    enum Pressure: Int { case normal = 1, warning = 2, critical = 4
        var name: String { self == .normal ? "Normal" : self == .warning ? "Elevated" : "Critical" }
    }

    let total = Int64(ProcessInfo.processInfo.physicalMemory)
    private(set) var app: Int64 = 0
    private(set) var wired: Int64 = 0
    private(set) var compressed: Int64 = 0
    private(set) var cached: Int64 = 0
    private(set) var free: Int64 = 0
    private(set) var swapUsed: Int64 = 0
    private(set) var swapTotal: Int64 = 0
    private(set) var pressure = Pressure.normal
    /// The kernel's "memory available" level, 0…100 (100 = plenty); pressure is 100 minus this.
    private(set) var availableLevel = 100

    /// App + wired + compressed, as Activity Monitor's "Memory Used".
    var used: Int64 { app + wired + compressed }
    var usedFraction: Double { total > 0 ? min(1, max(0, Double(used) / Double(total))) : 0 }
    var swapFraction: Double { swapTotal > 0 ? min(1, Double(swapUsed) / Double(swapTotal)) : 0 }

    private(set) var history = History(capacity: 3600)        // bytes used, 1 h at 1 Hz
    private(set) var swapHistory = History(capacity: 3600)

    init() { read() }

    /// Call once a second.
    func sample() {
        read()
        history.append(Double(used))
        swapHistory.append(Double(swapUsed))
    }

    private func read() {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let ok = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count) }
        }
        if ok == KERN_SUCCESS {
            var page: vm_size_t = 0
            host_page_size(mach_host_self(), &page)
            let p = Int64(page)
            let internal = Int64(stats.internal_page_count), purgeable = Int64(stats.purgeable_count)
            app = max(0, internal - purgeable) * p
            wired = Int64(stats.wire_count) * p
            compressed = Int64(stats.compressor_page_count) * p
            cached = (Int64(stats.external_page_count) + purgeable) * p
            free = Int64(stats.free_count) * p
        }
        var swap = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0 {
            swapUsed = Int64(swap.xsu_used); swapTotal = Int64(swap.xsu_total)
        }
        var level: Int32 = 0
        size = MemoryLayout<Int32>.size
        if sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 {
            pressure = Pressure(rawValue: Int(level)) ?? (level >= 4 ? .critical : level >= 2 ? .warning : .normal)
        }
        size = MemoryLayout<Int32>.size
        if sysctlbyname("kern.memorystatus_level", &level, &size, nil, 0) == 0 { availableLevel = Int(min(100, max(0, level))) }
    }
}

/// The busiest of the user's own apps, by memory or by CPU — read from each process's resource usage, which macOS
/// shares without any permission for processes the user owns. (System processes owned by root aren't readable,
/// so they're left out.) Helpers inside an app bundle are counted toward that app ("Google Chrome", not
/// "Google Chrome Helper (Renderer)"). Only sampled while a hover panel that shows them is open.
final class ProcessPeek {
    struct Entry { let name: String; let value: Double }

    private var lastCPU: [pid_t: (time: UInt64, at: TimeInterval)] = [:]
    private var names: [pid_t: String] = [:]
    private let timebase: Double = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return tb.denom > 0 ? Double(tb.numer) / Double(tb.denom) : 1
    }()

    private func pids() -> [pid_t] {
        let n = proc_listallpids(nil, 0)
        guard n > 0 else { return [] }
        var buf = [pid_t](repeating: 0, count: Int(n) + 64)
        let got = buf.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        return got > 0 ? Array(buf.prefix(Int(got))).filter { $0 > 0 } : []
    }

    private func usage(_ pid: pid_t) -> rusage_info_v2? {
        var ri = rusage_info_v2()
        let r = withUnsafeMutablePointer(to: &ri) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) }
        }
        return r == 0 ? ri : nil
    }

    /// "Safari", "Google Chrome", "node" — the outermost app bundle the process lives in, else its own name.
    private func name(_ pid: pid_t) -> String {
        if let n = names[pid] { return n }
        var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        var out = ""
        if proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 {
            let path = String(cString: buf)
            if let r = path.range(of: ".app/") {
                out = String((path[..<r.lowerBound] as Substring).split(separator: "/").last ?? "")
            } else {
                out = (path as NSString).lastPathComponent
            }
        }
        if out.isEmpty {
            var nb = [CChar](repeating: 0, count: 256)
            if proc_name(pid, &nb, UInt32(nb.count)) > 0 { out = String(cString: nb) }
        }
        if out.isEmpty { out = "pid \(pid)" }
        names[pid] = out
        return out
    }

    /// Apps by memory footprint (bytes), biggest first.
    func topMemory(_ n: Int = 5) -> [Entry] {
        var by: [String: Double] = [:]
        for pid in pids() {
            guard let u = usage(pid), u.ri_phys_footprint > 0 else { continue }
            by[name(pid), default: 0] += Double(u.ri_phys_footprint)
        }
        return by.map { Entry(name: $0.key, value: $0.value) }.sorted { $0.value > $1.value }.prefix(n).map { $0 }
    }

    /// Apps by CPU since the last call (1.0 = one core flat out), busiest first. The first call only takes a
    /// baseline and returns nil.
    func topCPU(_ n: Int = 5) -> [Entry]? {
        let now = ProcessInfo.processInfo.systemUptime
        var next: [pid_t: (time: UInt64, at: TimeInterval)] = [:]
        var by: [String: Double] = [:]
        let first = lastCPU.isEmpty
        for pid in pids() {
            guard let u = usage(pid) else { continue }
            let t = u.ri_user_time &+ u.ri_system_time
            next[pid] = (t, now)
            if let prev = lastCPU[pid], now - prev.at > 0.2, t >= prev.time {
                let secs = Double(t - prev.time) * timebase / 1e9
                by[name(pid), default: 0] += secs / (now - prev.at)
            }
        }
        lastCPU = next
        names = names.filter { next[$0.key] != nil }
        if first { return nil }
        return by.filter { $0.value > 0.001 }.map { Entry(name: $0.key, value: $0.value) }
            .sorted { $0.value > $1.value }.prefix(n).map { $0 }
    }

    /// Forget the CPU baseline (the hover closed), so a stale one isn't used later.
    func resetCPU() { lastCPU = [:] }
}
