import Foundation

/// A repeating timer for an animation that runs at full speed only while something on screen is moving.
///
/// Each step reports whether it moved anything. After `settle` quiet steps in a row the pacer drops to its slow
/// interval (still watching for the next change) or, with no slow interval, stops until `wake()` is called. A
/// step that moves something brings it straight back to full speed. While the screen sleeps it is paused.
/// Every change of pace goes in the bar log (at most one line per pacer every few seconds, with a count of the
/// changes in between), so the behaviour can be checked from a copied log.
final class Pacer {
    let name: String
    /// Seconds between steps while moving, and while watching (nil: stop instead).
    private(set) var fast: TimeInterval
    private(set) var slow: TimeInterval?
    let settle: Int
    private let step: () -> Bool

    private var timer: Timer?
    private var interval: TimeInterval = 0
    private var on = false
    private var paused = false
    private var quiet = 0
    private var loggedAt: TimeInterval = -100
    private var unlogged = 0

    init(_ name: String, fast: TimeInterval, slow: TimeInterval?, settle: Int, step: @escaping () -> Bool) {
        self.name = name; self.fast = fast; self.slow = slow; self.settle = max(1, settle); self.step = step
    }

    var isRunning: Bool { on }
    var isFast: Bool { timer != nil && interval == fast }

    /// Switched on by the module's setting.
    func start() {
        guard !on else { return }
        on = true
        quiet = 0
        if !paused { run(fast) }
    }

    func stop() {
        on = false
        timer?.invalidate(); timer = nil
    }

    /// Changes the speeds (a setting changed); keeps the current pace.
    func setIntervals(fast f: TimeInterval, slow s: TimeInterval?) {
        guard abs(f - fast) > 0.0005 || (s ?? -1) != (slow ?? -1) else { return }
        let wasFast = timer == nil || interval == fast
        fast = f; slow = s
        if on, !paused, timer != nil { run(wasFast || slow == nil ? fast : slow!) }
    }

    /// Something is about to move (a new reading, a mood): full speed now.
    func wake() {
        guard on, !paused else { return }
        quiet = 0
        guard !isFast else { return }
        run(fast)
        note("moving again: \(Self.hz(fast))")
    }

    /// The screen went to sleep (or the session was switched away): no steps at all until `resume`.
    func pause(_ why: String) {
        guard !paused else { return }
        paused = true
        guard on else { return }
        timer?.invalidate(); timer = nil
        BarLog.shared.event("timer \(name): paused (\(why))")
    }

    func resume(_ why: String) {
        guard paused else { return }
        paused = false
        guard on else { return }
        quiet = 0
        run(fast)
        BarLog.shared.event("timer \(name): resumed at \(Self.hz(fast)) (\(why))")
    }

    private func run(_ i: TimeInterval) {
        timer?.invalidate()
        interval = i
        let t = Timer(timeInterval: i, repeats: true) { [weak self] _ in self?.fire() }
        t.tolerance = i * 0.15
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func fire() {
        if step() {
            quiet = 0
            if !isFast { run(fast); note("moving again: \(Self.hz(fast))") }
            return
        }
        guard isFast else { return }
        quiet += 1
        guard quiet >= settle else { return }
        if let s = slow, s > fast + 0.0005 {
            run(s)
            note("nothing moving: slowed to \(Self.hz(s))")
        } else {
            timer?.invalidate(); timer = nil
            note("nothing moving: stopped")
        }
    }

    private func note(_ what: String) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - loggedAt >= 5 else { unlogged += 1; return }
        let extra = unlogged > 0 ? " (\(unlogged) more changes of pace since the last line)" : ""
        BarLog.shared.event("timer \(name): \(what)\(extra)")
        loggedAt = now
        unlogged = 0
    }

    private static func hz(_ i: TimeInterval) -> String { String(format: "%.0f Hz", 1 / i) }
}
