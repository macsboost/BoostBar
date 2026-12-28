import AppKit

// `BoostBar --weather-selftest [--live]`: check the weather gauge's logic and exit (no menu bar item, no windows).
// `BoostBar --selftest`: check the updater's version comparison and notes cleanup, and exit.
if CommandLine.arguments.contains("--selftest") { SelfTest.run() }
// `BoostBar --edition-differences`: print what the App Store edition leaves out (docs/appstore/differences.md), and exit.
if CommandLine.arguments.contains("--edition-differences") { Edition.printAndExit() }
// `BoostBar --measure-ink`: the empty space inside each piece's column, and the gaps you see in a whole bar.
if CommandLine.arguments.contains("--measure-ink") { InkMeasure.run() }

if CommandLine.arguments.contains("--weather-selftest") {
    WeatherSelfTest.run(live: CommandLine.arguments.contains("--live"))
}

// `BoostBar --lights-selftest`: check the holiday lights' patterns, stream parser and layout, and exit.
if CommandLine.arguments.contains("--lights-selftest") { LightsSelfTest.run() }
// `BoostBar --snapshot-lights <dir>`: draw every bulb type in both styles to PNGs, and exit.
if let i = CommandLine.arguments.firstIndex(of: "--snapshot-lights"), i + 1 < CommandLine.arguments.count {
    LightsSelfTest.snapshot(to: CommandLine.arguments[i + 1])
}

// `BoostBar --clipbridge-selftest [vectors.json]`: check ClipBridge's shared test messages (clipbridge/vectors/v1.json,
// which every ClipBridge must reproduce) and a loopback sync between two cores, and exit.
if let i = CommandLine.arguments.firstIndex(of: "--clipbridge-selftest") {
    let a = CommandLine.arguments
    let url = i + 1 < a.count && !a[i + 1].hasPrefix("--") ? URL(fileURLWithPath: a[i + 1])
        : Bundle.main.url(forResource: "ClipBridgeVectors", withExtension: "json")
    var failed = false
    if let u = url, let d = try? Data(contentsOf: u), let v = try? jsonDict(d) {
        let bad = Vectors.check(v)
        print(bad.isEmpty ? "PASS vectors" : "FAIL vectors: " + bad.joined(separator: ", "))
        failed = !bad.isEmpty
    } else {
        print("FAIL vectors: ClipBridgeVectors.json not found")
        failed = true
    }
    let bad = Vectors.loopback()
    print(bad.isEmpty ? "PASS loopback" : "FAIL loopback: " + bad.joined(separator: ", "))
    exit(failed || !bad.isEmpty ? 1 : 0)
}

// `BoostBar --clipboard-stall-test`: a copy that takes 2 s to arrive (like one from the iPhone) must not hold up the main
// thread, which draws the bar and the hover; it starts a second copy of BoostBar with --clipboard-stall-provider.
if let i = CommandLine.arguments.firstIndex(of: "--clipboard-stall-provider"), i + 1 < CommandLine.arguments.count {
    ClipboardWatcher.serveSlowCopy(on: CommandLine.arguments[i + 1])
}
if CommandLine.arguments.contains("--clipboard-stall-test") {
    let bad = ClipboardWatcher.glowTest() + ClipboardWatcher.stallTest(program: Bundle.main.executablePath ?? CommandLine.arguments[0])
    print(bad.isEmpty ? "PASS clipboard stall" : "FAIL clipboard stall: " + bad.joined(separator: "; "))
    exit(bad.isEmpty ? 0 : 1)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)   // menu bar only, no Dock icon
app.run()
