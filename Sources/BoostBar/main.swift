import AppKit

// `BoostBar --weather-selftest [--live]`: check the weather gauge's logic and exit (no menu bar item, no windows).
if CommandLine.arguments.contains("--weather-selftest") {
    WeatherSelfTest.run(live: CommandLine.arguments.contains("--live"))
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)   // menu bar only, no Dock icon
app.run()
