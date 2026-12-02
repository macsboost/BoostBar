import Foundation
import IOKit

/// CPU and GPU temperatures and fan speeds, where the Mac shares them without admin rights.
///  · Apple silicon: the die and cluster temperature sensors in the HID event system (the same ones Activity
///    Monitor-style tools read), plus fan speeds from the SMC.
///  · Intel: the SMC's CPU and GPU temperature keys and fan speeds.
/// Read once a second, and only while something uses them (the menu bar readout, a boost gauge, an alert or the
/// eyes). The App Store edition can't reach these in its sandbox, so there it reports nothing and only macOS's
/// own thermal state (nominal … critical) is used.
final class ThermalMonitor {
    struct Fan { let index: Int; var rpm: Double; var min: Double; var max: Double }

    private(set) var cpu: Double?          // °C, hottest CPU sensor
    private(set) var gpu: Double?          // °C, hottest GPU sensor
    private(set) var fans: [Fan] = []
    private(set) var hottest: (name: String, value: Double)?
    private(set) var cpuHistory = History(capacity: 3600)
    private(set) var gpuHistory = History(capacity: 3600)
    private(set) var fanHistory = History(capacity: 3600)
    /// False when no temperature could be read at all (App Store edition, a virtual machine, an unknown Mac).
    private(set) var available = false
    var hasFans: Bool { !fans.isEmpty }
    var fanRPM: Double? { fans.isEmpty ? nil : fans.map(\.rpm).max() }
    var fanFraction: Double? {
        guard let f = fans.max(by: { $0.rpm < $1.rpm }), f.max > 0 else { return nil }
        return min(1, max(0, f.rpm / f.max))
    }

    static var thermalStateName: String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "Nominal"
        case .fair: return "Fair"
        case .serious: return "Serious (macOS is slowing things down)"
        case .critical: return "Critical"
        @unknown default: return "Unknown"
        }
    }

    #if !APPSTORE
    // The sensors are read on a queue of their own: the HID call blocks for a noticeable time and used to hold up the
    // main thread every second. Readings are taken every 3 seconds and published back on the main thread.
    private let smc = SMC()
    private let hid = HIDTemperatures()
    private let queue = DispatchQueue(label: "BoostBar.thermal", qos: .utility)
    private var reading = false
    private var readAt: TimeInterval = -100
    private static let readEvery: TimeInterval = 3
    private typealias Reading = (cpu: Double?, gpu: Double?, hot: (name: String, value: Double)?, fans: [Fan])
    #endif

    init() {
        #if !APPSTORE
        apply(read())          // once at launch, so the app knows straight away whether there are any readings
        readAt = ProcessInfo.processInfo.systemUptime
        #endif
    }

    /// Call once a second: the history takes the latest reading each second; the sensors are read every few seconds.
    func sample() {
        #if !APPSTORE
        let now = ProcessInfo.processInfo.systemUptime
        if !reading, now - readAt >= Self.readEvery {
            reading = true
            readAt = now
            queue.async { [weak self] in
                guard let self else { return }
                let r = self.read()
                DispatchQueue.main.async {
                    self.apply(r)
                    self.reading = false
                }
            }
        }
        #endif
        cpuHistory.append(cpu ?? 0)
        gpuHistory.append(gpu ?? 0)
        fanHistory.append(fanRPM ?? 0)
    }

    #if !APPSTORE
    private func apply(_ r: Reading) {
        cpu = r.cpu; gpu = r.gpu; hottest = r.hot; fans = r.fans
        available = r.cpu != nil || r.gpu != nil || !r.fans.isEmpty
    }

    /// Reads every sensor (on the thermal queue, apart from the first reading at launch).
    private func read() -> Reading {
        var c: Double?, g: Double?, hot: (name: String, value: Double)?, fanList: [Fan] = []
        if let sensors = hid?.read(), !sensors.isEmpty {
            // M1-class: per-cluster sensors ("pACC MTR Temp Sensor3", "GPU MTR Temp Sensor1"); later chips: the die ("PMU tdie4")
            func maxOf(_ f: (String) -> Bool) -> Double? { sensors.filter { f($0.name) }.map(\.value).max() }
            c = maxOf { $0.contains("ACC MTR") } ?? maxOf { $0.contains("tdie") }
            g = maxOf { $0.hasPrefix("GPU") }
            if let h = sensors.filter({ !$0.name.lowercased().contains("battery") && !$0.name.contains("NAND") }).max(by: { $0.value < $1.value }) {
                hot = (name: h.name, value: h.value)
            }
        }
        if let smc {
            if c == nil {
                c = ["TC0D", "TC0E", "TC0F", "TC0P", "TCXC", "TC0H"].compactMap { smc.temperature($0) }.max()
                if let v = c { hot = (name: "CPU", value: v) }
            }
            if g == nil { g = ["TG0D", "TG0P", "TG0H", "TGDD"].compactMap { smc.temperature($0) }.max() }
            fanList = smc.fans()
        }
        return (c, g, hot, fanList)
    }
    #endif
}

#if !APPSTORE
// MARK: - HID temperature sensors (Apple silicon)

/// The temperature sensors IOKit's HID event system publishes on Apple silicon. These calls are in IOKit but not in
/// its public headers, so they're looked up at run time; if any is missing, there are simply no readings.
private final class HIDTemperatures {
    private typealias CreateFn = @convention(c) (CFAllocator?) -> UnsafeMutableRawPointer?
    private typealias SetMatchingFn = @convention(c) (UnsafeMutableRawPointer, CFDictionary) -> Int32
    private typealias CopyServicesFn = @convention(c) (UnsafeMutableRawPointer) -> Unmanaged<CFArray>?
    private typealias CopyPropertyFn = @convention(c) (UnsafeRawPointer, CFString) -> Unmanaged<CFTypeRef>?
    private typealias CopyEventFn = @convention(c) (UnsafeRawPointer, Int64, Int32, Int64) -> UnsafeMutableRawPointer?
    private typealias GetFloatFn = @convention(c) (UnsafeRawPointer, Int32) -> Double

    private let client: UnsafeMutableRawPointer
    private let copyServices: CopyServicesFn
    private let copyProperty: CopyPropertyFn
    private let copyEvent: CopyEventFn
    private let getFloat: GetFloatFn
    private static let temperatureType: Int64 = 15            // kIOHIDEventTypeTemperature
    private static let levelField = Int32(15 << 16)           // IOHIDEventFieldBase(temperature)

    init?() {
        #if arch(arm64)
        guard let lib = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW),
              let create = dlsym(lib, "IOHIDEventSystemClientCreate"),
              let setMatching = dlsym(lib, "IOHIDEventSystemClientSetMatching"),
              let services = dlsym(lib, "IOHIDEventSystemClientCopyServices"),
              let property = dlsym(lib, "IOHIDServiceClientCopyProperty"),
              let event = dlsym(lib, "IOHIDServiceClientCopyEvent"),
              let float = dlsym(lib, "IOHIDEventGetFloatValue") else { return nil }
        let createFn = unsafeBitCast(create, to: CreateFn.self)
        guard let c = createFn(kCFAllocatorDefault) else { return nil }
        client = c
        copyServices = unsafeBitCast(services, to: CopyServicesFn.self)
        copyProperty = unsafeBitCast(property, to: CopyPropertyFn.self)
        copyEvent = unsafeBitCast(event, to: CopyEventFn.self)
        getFloat = unsafeBitCast(float, to: GetFloatFn.self)
        let match = ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5] as CFDictionary
        _ = unsafeBitCast(setMatching, to: SetMatchingFn.self)(client, match)
        #else
        return nil
        #endif
    }

    func read() -> [(name: String, value: Double)] {
        guard let arr = copyServices(client)?.takeRetainedValue() else { return [] }
        var out: [(String, Double)] = []
        for i in 0..<CFArrayGetCount(arr) {
            guard let svc = CFArrayGetValueAtIndex(arr, i) else { continue }
            guard let nameRef = copyProperty(svc, "Product" as CFString)?.takeRetainedValue(), let name = nameRef as? String else { continue }
            guard let ev = copyEvent(svc, Self.temperatureType, 0, 0) else { continue }
            let v = getFloat(ev, Self.levelField)
            Unmanaged<CFTypeRef>.fromOpaque(ev).release()
            if v > 5, v < 130 { out.append((name, v)) }
        }
        return out
    }
}

// MARK: - SMC (fans everywhere, temperatures on Intel)

/// A minimal read-only client for the System Management Controller (the same calls smcFanControl and others use;
/// reading needs no admin rights).
private final class SMC {
    private typealias Bytes32 = (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                                 UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8)
    private struct Vers { var major: UInt8 = 0, minor: UInt8 = 0, build: UInt8 = 0, reserved: UInt8 = 0; var release: UInt16 = 0 }
    private struct PLimit { var version: UInt16 = 0, length: UInt16 = 0; var cpu: UInt32 = 0, gpu: UInt32 = 0, mem: UInt32 = 0 }
    private struct KeyInfo { var dataSize: UInt32 = 0; var dataType: UInt32 = 0; var dataAttributes: UInt8 = 0 }
    /// Mirrors the driver's SMCKeyData_t (80 bytes); `padding` keeps `result` at offset 40 as in C.
    private struct KeyData {
        var key: UInt32 = 0
        var vers = Vers()
        var pLimit = PLimit()
        var keyInfo = KeyInfo()
        var padding: UInt16 = 0
        var result: UInt8 = 0
        var status: UInt8 = 0
        var data8: UInt8 = 0
        var data32: UInt32 = 0
        var bytes: Bytes32 = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    }

    private var conn: io_connect_t = 0
    private var types: [String: (size: UInt32, type: UInt32)] = [:]

    init?() {
        guard MemoryLayout<KeyData>.stride == 80 else { return nil }
        let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard svc != 0 else { return nil }
        defer { IOObjectRelease(svc) }
        var c: io_connect_t = 0
        guard IOServiceOpen(svc, mach_task_self_, 0, &c) == KERN_SUCCESS, c != 0 else { return nil }
        conn = c
    }

    deinit { if conn != 0 { IOServiceClose(conn) } }

    private static func code(_ s: String) -> UInt32 { s.utf8.prefix(4).reduce(0) { $0 << 8 | UInt32($1) } }

    private func call(_ input: inout KeyData) -> KeyData? {
        var output = KeyData()
        var size = MemoryLayout<KeyData>.stride
        let r = IOConnectCallStructMethod(conn, 2, &input, MemoryLayout<KeyData>.stride, &output, &size)
        return r == KERN_SUCCESS && output.result == 0 ? output : nil
    }

    private func read(_ key: String) -> (type: UInt32, bytes: [UInt8])? {
        var info = types[key]
        if info == nil {
            var q = KeyData(); q.key = Self.code(key); q.data8 = 9               // kSMCGetKeyInfo
            guard let o = call(&q), o.keyInfo.dataSize > 0, o.keyInfo.dataSize <= 32 else { return nil }
            info = (o.keyInfo.dataSize, o.keyInfo.dataType)
            types[key] = info
        }
        guard let i = info else { return nil }
        var q = KeyData(); q.key = Self.code(key); q.keyInfo.dataSize = i.size; q.data8 = 5   // kSMCReadKey
        guard let o = call(&q) else { return nil }
        let all = withUnsafeBytes(of: o.bytes) { Array($0) }
        return (i.type, Array(all.prefix(Int(i.size))))
    }

    /// A key's value as a number, for the data types fans and temperatures use.
    func value(_ key: String) -> Double? {
        guard let (type, b) = read(key), !b.isEmpty else { return nil }
        switch type {
        case Self.code("flt "): guard b.count >= 4 else { return nil }
            return Double(Float(bitPattern: UInt32(b[0]) | UInt32(b[1]) << 8 | UInt32(b[2]) << 16 | UInt32(b[3]) << 24))
        case Self.code("sp78"): guard b.count >= 2 else { return nil }
            return Double(Int16(bitPattern: UInt16(b[0]) << 8 | UInt16(b[1]))) / 256
        case Self.code("fpe2"): guard b.count >= 2 else { return nil }
            return Double(UInt16(b[0]) << 8 | UInt16(b[1])) / 4
        case Self.code("ui8 "): return Double(b[0])
        case Self.code("ui16"): guard b.count >= 2 else { return nil }
            return Double(UInt16(b[0]) << 8 | UInt16(b[1]))
        default: return nil
        }
    }

    func temperature(_ key: String) -> Double? {
        guard let v = value(key), v > 5, v < 130 else { return nil }
        return v
    }

    func fans() -> [ThermalMonitor.Fan] {
        guard let n = value("FNum"), n >= 1, n <= 4 else { return [] }
        return (0..<Int(n)).compactMap { i in
            guard let rpm = value("F\(i)Ac"), rpm >= 0, rpm < 20000 else { return nil }
            return .init(index: i, rpm: rpm, min: value("F\(i)Mn") ?? 0, max: value("F\(i)Mx") ?? 0)
        }
    }
}
#endif
