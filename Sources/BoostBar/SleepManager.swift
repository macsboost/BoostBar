import Foundation
import IOKit.pwr_mgt

/// "Keep Awake": blocks idle sleep with an IOKit power assertion (no admin needed).
/// The assertion ends when the app quits, but Keep Awake itself is remembered: it is saved when turned on and comes
/// back on at the next launch (an update installing itself, a crash, a restart of the Mac), until it is turned off
/// or its time runs out.
final class SleepManager {
    private var systemAssertion: IOPMAssertionID = 0
    private var displayAssertion: IOPMAssertionID = 0
    private var lidAssertion: IOPMAssertionID = 0
    private var networkAssertion: IOPMAssertionID = 0
    private var expiryTimer: Timer?

    /// Lay the assertions down again (a setting changed while Keep Awake is on).
    func reapply() { if isPreventing { applyAssertions() } }

    private(set) var isPreventing = false
    private(set) var until: Date?
    var onChange: (() -> Void)?
    /// Called when the time is up, to end everything that goes with Keep Awake (nil: just `allow`).
    var onExpire: (() -> Void)?

    var keepDisplayAwake = false {
        didSet { if isPreventing { applyAssertions() } }
    }

    func prevent(for duration: TimeInterval?) {
        isPreventing = true
        applyAssertions()
        expiryTimer?.invalidate()
        expiryTimer = nil
        if let duration {
            until = Date().addingTimeInterval(duration)
            let t = Timer(timeInterval: duration, repeats: false) { [weak self] _ in
                guard let self else { return }
                if let f = self.onExpire { f() } else { self.allow() }
            }
            RunLoop.main.add(t, forMode: .common)
            expiryTimer = t
        } else {
            until = nil
        }
        Prefs.keepAwakeOn = true
        Prefs.keepAwakeUntil = until
        onChange?()
    }

    /// Keep Awake is turned off (by hand, or its time ran out): it stays off at the next launch too.
    func allow() {
        expiryTimer?.invalidate()
        expiryTimer = nil
        until = nil
        isPreventing = false
        Prefs.keepAwakeOn = false
        Prefs.keepAwakeUntil = nil
        releaseAssertions()
        onChange?()
    }

    /// BoostBar is quitting: the assertions go, but Keep Awake stays saved and comes back at the next launch.
    func releaseForQuit() {
        expiryTimer?.invalidate()
        expiryTimer = nil
        releaseAssertions()
    }

    /// At launch: turn Keep Awake back on if it was on when BoostBar last stopped, with whatever time it had left.
    func restoreSaved() {
        guard !isPreventing else { return }
        switch Self.resume(on: Prefs.keepAwakeOn, until: Prefs.keepAwakeUntil, now: Date()) {
        case .off:
            Prefs.keepAwakeOn = false
            Prefs.keepAwakeUntil = nil
        case .untilTurnedOff: prevent(for: nil)
        case .forSeconds(let s): prevent(for: s)
        }
    }

    enum Resume: Equatable { case off, untilTurnedOff, forSeconds(TimeInterval) }

    /// What a saved Keep Awake means now: off if it wasn't on or its time ran out while BoostBar wasn't running.
    static func resume(on: Bool, until: Date?, now: Date) -> Resume {
        guard on else { return .off }
        guard let until else { return .untilTurnedOff }
        let left = until.timeIntervalSince(now)
        return left > 1 ? .forSeconds(left) : .off
    }

    private func applyAssertions() {
        releaseAssertions()
        var id: IOPMAssertionID = 0
        if IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                       IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                       "BoostBar: Keep Awake" as CFString, &id) == kIOReturnSuccess {
            systemAssertion = id
        }
        if keepDisplayAwake {
            var did: IOPMAssertionID = 0
            if IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                           IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                           "BoostBar: Keep Display Awake" as CFString, &did) == kIOReturnSuccess {
                displayAssertion = did
            }
        }
        // Keep Wi-Fi going with the lid closed: on the power adapter, this assertion keeps the Mac itself awake when
        // the lid shuts (what `caffeinate -s` does; on battery macOS sleeps on lid close regardless, unless "Stay
        // awake with the lid closed" is on), and the second keeps the network up while it is.
        if Prefs.keepWifiLidClosed {
            var lid: IOPMAssertionID = 0
            if IOPMAssertionCreateWithName(kIOPMAssertionTypePreventSystemSleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                           "BoostBar: Keep Awake (lid closed, on power)" as CFString, &lid) == kIOReturnSuccess { lidAssertion = lid }
            var net: IOPMAssertionID = 0
            if IOPMAssertionCreateWithName("NetworkClientActive" as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                           "BoostBar: Keep Wi-Fi connected" as CFString, &net) == kIOReturnSuccess { networkAssertion = net }
        }
    }

    private func releaseAssertions() {
        if lidAssertion != 0 { IOPMAssertionRelease(lidAssertion); lidAssertion = 0 }
        if networkAssertion != 0 { IOPMAssertionRelease(networkAssertion); networkAssertion = 0 }
        if systemAssertion != 0 { IOPMAssertionRelease(systemAssertion); systemAssertion = 0 }
        if displayAssertion != 0 { IOPMAssertionRelease(displayAssertion); displayAssertion = 0 }
    }
}

#if !APPSTORE
/// "Stay awake with lid closed": wraps `pmset -a disablesleep 0|1`, which needs root.
/// Optionally installs a narrowly-scoped sudoers rule so toggling doesn't ask for a password.
enum LidSleep {
    static let sudoersPath = "/etc/sudoers.d/boostbar"

    /// Reads `SleepDisabled` from `pmset -g`.
    static var isDisabled: Bool {
        let out = Shell.run("/usr/bin/pmset", ["-g"]).out
        for line in out.split(separator: "\n") where line.contains("SleepDisabled") {
            return line.split(whereSeparator: { $0 == " " || $0 == "\t" }).last == "1"
        }
        return false
    }

    static var helperInstalled: Bool { FileManager.default.fileExists(atPath: sudoersPath) }

    /// Call on the main thread (may show the admin password dialog).
    @discardableResult
    static func set(disabled: Bool) -> Bool {
        let v = disabled ? "1" : "0"
        if setQuietly(disabled: disabled) { return true }
        return Shell.runAsAdmin("/usr/bin/pmset -a disablesleep \(v)",
                                prompt: "BoostBar wants to change lid-closed sleep.")
    }

    /// Without asking for a password (only with the password-free rule installed).
    static func setQuietly(disabled: Bool) -> Bool {
        helperInstalled
            && Shell.run("/usr/bin/sudo", ["-n", "/usr/bin/pmset", "-a", "disablesleep", disabled ? "1" : "0"]).status == 0
    }

    static func installHelper() -> Bool {
        let user = NSUserName()
        guard user.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil else { return false }
        let rule = "\(user) ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1\n"
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("boostbar-sudoers-\(UUID().uuidString)")
        do { try rule.write(to: tmp, atomically: true, encoding: .utf8) } catch { return false }
        defer { try? FileManager.default.removeItem(at: tmp) }
        let q = Shell.quote(tmp.path)
        return Shell.runAsAdmin(
            "/usr/sbin/visudo -cf \(q) && /usr/bin/install -m 0440 -o root -g wheel \(q) \(sudoersPath)",
            prompt: "BoostBar wants to allow lid-sleep toggling without a password.")
    }

    static func removeHelper() -> Bool {
        Shell.runAsAdmin("/bin/rm -f \(sudoersPath)", prompt: "BoostBar wants to remove its password-free lid-sleep rule.")
    }
}
#endif
