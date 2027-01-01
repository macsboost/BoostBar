import AppKit

/// `BoostBar --selftest`: checks the version comparison and the release-notes cleanup the updater relies on, then exits
/// (0 = all passed). Run by CI on every build.
enum SelfTest {
    static func run() -> Never {
        var checks = 0, failures = 0
        func expect(_ ok: Bool, _ what: String) {
            checks += 1
            if !ok { failures += 1; print("FAIL \(what)") }
        }
        let newer: [(String, String, Bool)] = [
            ("1.3.148", "1.3.147", true), ("1.3.147", "1.3.148", false), ("1.3.147", "1.3.147", false),
            ("1.10.0", "1.9.9", true), ("2.0", "1.99.99", true), ("1.3", "1.3.0", false), ("1.3.0.1", "1.3", true),
            ("1.3.148-beta", "1.3.147", true), ("1.3.147", "1.3.147-beta", false), ("v1.3.148", "1.3.147", false),
        ]
        for (a, b, want) in newer { expect(Updater.isVersion(a, newerThan: b) == want, "isVersion(\(a), newerThan: \(b)) should be \(want)") }

        let notes: [(String?, String)] = [
            (nil, ""),
            ("## What's Changed\n* Fix by @someone in https://github.com/x/y/pull/1\n\n**Full Changelog**: https://x", "Fix by @someone in"),
            ("Santa season: a **hat** on the [eyes](https://x.com).\n\nSecond paragraph.", "Santa season: a hat on the eyes."),
            ("- one\n- two", "one two"),
        ]
        for (body, want) in notes { expect(Updater.plainNotes(body) == want, "plainNotes(\(body ?? "nil")) = \"\(Updater.plainNotes(body))\", wanted \"\(want)\"") }
        expect(Updater.plainNotes(String(repeating: "word ", count: 200)).count <= 281, "plainNotes is capped")

        // Keep Awake comes back after a restart of BoostBar: on stays on, a timer keeps what it has left, and a timer
        // that ran out in the meantime (or Keep Awake turned off) stays off.
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        expect(SleepManager.resume(on: false, until: nil, now: t0) == .off, "Keep Awake off stays off")
        expect(SleepManager.resume(on: false, until: t0.addingTimeInterval(600), now: t0) == .off, "off stays off even with a time saved")
        expect(SleepManager.resume(on: true, until: nil, now: t0) == .untilTurnedOff, "Keep Awake on comes back on")
        expect(SleepManager.resume(on: true, until: t0.addingTimeInterval(600), now: t0) == .forSeconds(600), "a timer keeps its time left")
        expect(SleepManager.resume(on: true, until: t0.addingTimeInterval(-5), now: t0) == .off, "a timer that ran out stays off")
        expect(SleepManager.resume(on: true, until: t0, now: t0) == .off, "a timer ending now is off")

        print(failures == 0 ? "self-test: all \(checks) checks passed" : "self-test: \(failures) of \(checks) checks FAILED")
        exit(failures == 0 ? 0 : 1)
    }
}
