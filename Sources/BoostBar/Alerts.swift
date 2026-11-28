import AppKit
import UserNotifications

/// Things worth a heads-up: each watches one reading against a threshold the user sets in Settings ▸ Alerts.
/// When one trips, the eyes react (each alert has its own mood), a small red badge appears in the menu bar until it
/// clears, and — if switched on — macOS shows a notification (at most once every 15 minutes per alert).
enum AlertKind: String, CaseIterable {
    case cpu, memory, heat, battery, disk, network

    var title: String {
        switch self {
        case .cpu: return "CPU stays busy"
        case .memory: return "Memory pressure"
        case .heat: return "Running hot"
        case .battery: return "Battery low"
        case .disk: return "Startup disk almost full"
        case .network: return "Network spike"
        }
    }

    /// How the eyes take it.
    var emotion: Emotion {
        switch self {
        case .cpu: return .angry
        case .memory: return .alarmed
        case .heat: return .sweating
        case .battery: return .sad
        case .disk: return .alarmed
        case .network: return .startled
        }
    }

    var defaultOn: Bool { self != .network }

    /// The threshold's default, in the unit Settings shows (%, °C, MB/s).
    var defaultThreshold: Double {
        switch self {
        case .cpu: return 90
        case .memory: return 1        // 0 = elevated or critical, 1 = critical only
        case .heat: return 95
        case .battery: return 15
        case .disk: return 10
        case .network: return 50
        }
    }
}

extension Prefs {
    static func alertOn(_ k: AlertKind) -> Bool {
        UserDefaults.standard.object(forKey: "alert.\(k.rawValue)") as? Bool ?? k.defaultOn
    }
    static func setAlertOn(_ k: AlertKind, _ v: Bool) { UserDefaults.standard.set(v, forKey: "alert.\(k.rawValue)") }
    static func alertThreshold(_ k: AlertKind) -> Double {
        UserDefaults.standard.object(forKey: "alert.\(k.rawValue).threshold") as? Double ?? k.defaultThreshold
    }
    static func setAlertThreshold(_ k: AlertKind, _ v: Double) { UserDefaults.standard.set(v, forKey: "alert.\(k.rawValue).threshold") }
    /// How long the CPU must stay above its threshold, in seconds.
    static var alertCPUSeconds: Double {
        get { UserDefaults.standard.object(forKey: "alert.cpu.seconds") as? Double ?? 60 }
        set { UserDefaults.standard.set(newValue, forKey: "alert.cpu.seconds") }
    }
    static var alertBadge: Bool {
        get { UserDefaults.standard.object(forKey: "alert.badge") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "alert.badge") }
    }
    static var alertEyes: Bool {
        get { UserDefaults.standard.object(forKey: "alert.eyes") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "alert.eyes") }
    }
    static var alertNotify: Bool {
        get { UserDefaults.standard.object(forKey: "alert.notify") as? Bool ?? false }
        set { UserDefaults.standard.set(newValue, forKey: "alert.notify") }
    }
}

/// What the alerts look at, gathered once a second.
struct AlertInputs {
    var cpu: Double
    var memory: MemoryMonitor.Pressure
    var cpuTemp: Double?
    var batteryPercent: Int?
    var onCharger: Bool
    var disk: (name: String, freeFraction: Double, free: Int64)?
    var netBytesPerSecond: Double
}

final class AlertCenter {
    /// The alerts that are tripped right now, with a line saying why.
    private(set) var active: [(kind: AlertKind, message: String)] = []
    /// Called when an alert trips (for the eyes), and whenever the active list changes (for the badge).
    var onRaise: ((AlertKind) -> Void)?
    var onChange: (() -> Void)?

    private var over: [AlertKind: TimeInterval] = [:]
    private var lastNotified: [AlertKind: TimeInterval] = [:]
    private var authorized = false

    var isEmpty: Bool { active.isEmpty }

    static func temperatureText(_ c: Double) -> String {
        Prefs.fahrenheit ? String(format: "%.0f °F", c * 9 / 5 + 32) : String(format: "%.0f °C", c)
    }

    private static func seconds(_ s: Double) -> String {
        s < 60 ? "\(Int(s)) s" : s.truncatingRemainder(dividingBy: 60) == 0 ? "\(Int(s / 60)) min" : String(format: "%.1f min", s / 60)
    }

    func evaluate(_ i: AlertInputs) {
        let now = ProcessInfo.processInfo.systemUptime
        var next: [(AlertKind, String)] = []
        func held(_ k: AlertKind, _ tripped: Bool, for secs: Double) -> Bool {
            if tripped { if over[k] == nil { over[k] = now } } else { over[k] = nil }
            return tripped && now - (over[k] ?? now) >= secs
        }
        let wasOn = Set(active.map { $0.kind })

        for k in AlertKind.allCases where Prefs.alertOn(k) {
            let t = Prefs.alertThreshold(k)
            switch k {
            case .cpu:
                // once tripped it holds until the load drops 10 points under the threshold
                let limit = wasOn.contains(.cpu) ? t - 10 : t
                if held(k, i.cpu * 100 >= limit, for: wasOn.contains(.cpu) ? 0 : Prefs.alertCPUSeconds) {
                    next.append((k, String(format: "CPU above %.0f%% for over %@", t, Self.seconds(Prefs.alertCPUSeconds))))
                }
            case .memory:
                let hit = t < 0.5 ? i.memory != .normal : i.memory == .critical
                if held(k, hit, for: 5) { next.append((k, "Memory pressure is \(i.memory.name.lowercased())")) }
            case .heat:
                guard let c = i.cpuTemp else { over[k] = nil; continue }
                let limit = wasOn.contains(.heat) ? t - 5 : t
                if held(k, c >= limit, for: wasOn.contains(.heat) ? 0 : 10) { next.append((k, "CPU at \(Self.temperatureText(c))")) }
            case .battery:
                guard let p = i.batteryPercent else { over[k] = nil; continue }
                let limit = wasOn.contains(.battery) ? t + 2 : t
                if held(k, !i.onCharger && Double(p) <= limit, for: 0) { next.append((k, "Battery at \(p)% — time to plug in")) }
            case .disk:
                guard let d = i.disk else { continue }
                let limit = wasOn.contains(.disk) ? t + 1 : t
                if held(k, d.freeFraction * 100 <= limit, for: 0) {
                    next.append((k, String(format: "%@: %.0f%% free (%@)", d.name, d.freeFraction * 100, DiskMonitor.formatBytes(d.free))))
                }
            case .network:
                let limit = (wasOn.contains(.network) ? t / 2 : t) * 1_000_000
                if held(k, i.netBytesPerSecond >= limit, for: wasOn.contains(.network) ? 0 : 3) {
                    next.append((k, "Network at \(NetworkMonitor.format(i.netBytesPerSecond, bits: Prefs.useBits))"))
                }
            }
        }
        for k in AlertKind.allCases where !Prefs.alertOn(k) { over[k] = nil }

        let nowOn = Set(next.map { $0.0 })
        let changed = nowOn != wasOn || zip(active.map { $0.message }, next.map { $0.1 }).contains { $0 != $1 }
        active = next.map { (kind: $0.0, message: $0.1) }
        for (k, msg) in next where !wasOn.contains(k) {
            onRaise?(k)
            notify(k, msg, now: now)
        }
        if changed { onChange?() }
    }

    // MARK: Notifications

    /// Asks macOS for permission to show notifications (Settings ▸ Alerts ▸ Notify); the answer is remembered by macOS.
    func requestPermission(_ done: @escaping (Bool) -> Void) {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { ok, _ in
            DispatchQueue.main.async { self.authorized = ok; done(ok) }
        }
    }

    private func notify(_ k: AlertKind, _ msg: String, now: TimeInterval) {
        guard Prefs.alertNotify else { return }
        if let t = lastNotified[k], now - t < 15 * 60 { return }
        lastNotified[k] = now
        let c = UNMutableNotificationContent()
        c.title = "BoostBar — \(k.title)"
        c.body = msg
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "boostbar.alert.\(k.rawValue)", content: c, trigger: nil))
    }
}
