// ClipBridge for macOS, the standalone app. ("beta" stays in its id, Keychain name and folder: changing them would
// lose the group of everyone who has it, and BoostBar looks for them.)
//   ClipBridge --selftest [vectors.json]   check the shared test messages and a loopback sync, then exit
//   ClipBridge --bonjour-check             announce on this machine's Bonjour service and find it again, then exit
//   ClipBridge --render DIR                draw the menu bar states to PNGs in DIR, then exit
import AppKit

let args = CommandLine.arguments

func vectorsURL() -> URL? {
    if let i = args.firstIndex(of: "--selftest"), i + 1 < args.count, !args[i + 1].hasPrefix("--") { return URL(fileURLWithPath: args[i + 1]) }
    return Bundle.main.url(forResource: "v1", withExtension: "json")
}

if args.contains("--selftest") {
    var failed = false
    if let u = vectorsURL(), let d = try? Data(contentsOf: u), let v = try? jsonDict(d) {
        let bad = Vectors.check(v)
        print(bad.isEmpty ? "PASS vectors" : "FAIL vectors: " + bad.joined(separator: ", "))
        failed = failed || !bad.isEmpty
    } else {
        print("FAIL vectors: v1.json not found")
        failed = true
    }
    let upd = Updates.selfTest()
    print(upd.isEmpty ? "PASS updates" : "FAIL updates: " + upd.joined(separator: ", "))
    // December 2026: the paperclip's states and the words for a copy that didn't go across
    let art = Art.wordsSelfTest() + Art.selfTest()
    print(art.isEmpty ? "PASS paperclip" : "FAIL paperclip: " + art.joined(separator: ", "))
    failed = failed || !art.isEmpty
    let bad = upd + Vectors.loopback()
    print(bad.isEmpty ? "PASS loopback" : "FAIL loopback: " + bad.joined(separator: ", "))
    exit(failed || !bad.isEmpty ? 1 : 0)
}

if args.contains("--bonjour-check") {
    let r = Bonjour.check()
    print(r.bad.isEmpty ? "PASS bonjour: \(r.addresses.joined(separator: ", "))" : "FAIL bonjour: " + r.bad.joined(separator: ", "))
    exit(r.bad.isEmpty ? 0 : 1)
}

if let i = args.firstIndex(of: "--render"), i + 1 < args.count {
    let dir = URL(fileURLWithPath: args[i + 1])
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let shots: [(String, NSImage)] = [
        ("ready", Art.statusImage(state: "ready", bar: nil, time: nil)),
        ("alone", Art.statusImage(state: "alone", bar: nil, time: nil)),
        ("paused", Art.statusImage(state: "paused", bar: nil, time: nil)),
        ("sending-40", Art.statusImage(state: "ready", bar: (0.4, "send", "active"), time: nil)),
        ("receiving-70-time", Art.statusImage(state: "ready", bar: (0.7, "recv", "active"), time: "12s")),
        ("failed", Art.statusImage(state: "ready", bar: (0.5, "send", "failed"), time: nil)),
        ("ready-glow", Art.statusImage(state: "ready", bar: nil, time: nil, glow: true)),
        ("didnt-go-across", Art.statusImage(state: "ready", bar: nil, time: nil, missed: true)),
    ]
    for (name, img) in shots {
        let scale: CGFloat = 4
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(img.size.width * scale), pixelsHigh: Int(img.size.height * scale),
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = img.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor(white: 0.92, alpha: 1).setFill()
        NSRect(origin: .zero, size: img.size).fill()
        img.draw(in: NSRect(origin: .zero, size: img.size))
        NSGraphicsContext.restoreGraphicsState()
        try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent(name + ".png"))
    }
    print("rendered to \(dir.path)")
    exit(0)
}

// One copy per login.
if let id = Bundle.main.bundleIdentifier,
   NSRunningApplication.runningApplications(withBundleIdentifier: id).contains(where: { $0 != NSRunningApplication.current }) {
    // Already running: ask that copy to show itself (this is how the paperclip comes back after "Nothing in the bar").
    DistributedNotificationCenter.default().postNotificationName(Shell.showNote, object: nil, userInfo: nil, deliverImmediately: true)
    print("ClipBridge is already running for this login.")
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("ClipBridge Beta")
let host = Host.current().localizedName ?? "Mac"
let store = Store(dir: dir, name: "\(NSUserName()) on \(host)", platform: "mac")
let shell = Shell(store: store, dir: dir)
app.run()
