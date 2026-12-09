import AppKit

// `BoostBar --weather-selftest [--live]`: check the weather gauge's logic and exit (no menu bar item, no windows).
// `BoostBar --selftest`: check the updater's version comparison and notes cleanup, and exit.
if CommandLine.arguments.contains("--selftest") { SelfTest.run() }

if CommandLine.arguments.contains("--weather-selftest") {
    WeatherSelfTest.run(live: CommandLine.arguments.contains("--live"))
}

// `BoostBar --lights-selftest`: check the holiday lights' patterns, stream parser and layout, and exit.
if CommandLine.arguments.contains("--lights-selftest") { LightsSelfTest.run() }
// `BoostBar --snapshot-lights <dir>`: draw every bulb type in both styles to PNGs, and exit.
if let i = CommandLine.arguments.firstIndex(of: "--snapshot-lights"), i + 1 < CommandLine.arguments.count {
    LightsSelfTest.snapshot(to: CommandLine.arguments[i + 1])
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)   // menu bar only, no Dock icon
app.run()
