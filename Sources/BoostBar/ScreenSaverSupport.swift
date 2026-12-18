import AppKit
import WebKit

/// Screen saver options, edited in BoostBar ▸ Settings ▸ Screen Saver and written to
/// ~/Library/Screen Savers/BoostBar Screen Savers.json, next to the installed savers, where the screen saver host
/// (legacyScreenSaver) can read them. (Its own Options sheet doesn't always appear on macOS 26 and later.)
struct SaverOptions: Codable {
    var count: Int
    var speed: Double = 1
    var flapSpeed: Double = 1
    var stunts: Bool = true
    var stars: Bool = true
    var liveries: [String]
    var oxidation: Double = 0.35
    var tilt: Double? = nil   // degrees; nil = the scene's own default
    var heading: Double? = nil // flock angle, degrees (0 = right, 90 = up); nil = the classic down-left
    var approach: Double? = nil // Flying Cars, Starships: Z-axis angle, degrees (+ toward you, − away); nil = sideways
    var crossing: Bool? = nil // Starlink: crossing orbital lanes (X pattern)
    var lasers: Bool? = nil   // Starlink: laser links between nearby satellites
    var clouds: Bool? = nil   // Flying Cars: daytime sky with clouds
    var roadster: Bool? = nil // Starships: the red roadster with a spacesuited driver
    var roadsterStable: Bool? = nil // …flying level with the ships instead of tumbling
    var closeEncounter: Bool? = nil // Starships: now and then one passes right in front of the camera
    var santa: String? = nil  // Santa (the riders' hats, Santa flying the cars, Starman's hat): "auto" = December only (nil too), "on" = all year
    // Watercraft Racing: who wins ("random", or a racer's number: that racer wins every race), how the winner celebrates,
    // the water (flat, or surf up to MAYHEM's 12 ft), and how the race is shown. The values are the ones
    // Saver/watercraft/saver.js understands (see JetRaceChoices).
    var winner: String? = nil
    var celebration: String? = nil
    var camera: String? = nil
    var follow: String? = nil
    var water: String? = nil
    var board: Bool? = nil
    var captions: Bool? = nil
    var savedAt: Double = 0
}

/// The Watercraft Racing screen saver's choices: the value the race script understands, and the name shown in Settings.
enum JetRaceChoices {
    typealias Choice = (id: String, name: String)
    static let winners: [Choice] = [
        ("random", "Random (a fair race)"), ("16", "Skeeter (#16) always wins"), ("8", "Skison (#8) always wins"), ("3", "Jorge (#3) always wins"),
    ]
    static let celebrations: [Choice] = [
        ("random", "Random"), ("shake", "Stand and shake arms"), ("bow", "Take a bow"), ("bow2", "Formal bow, one arm up"),
        ("backflip", "Backflip off the seat"), ("dab", "Dab"), ("cart", "Shopping cart dance"), ("mower", "Lawn mower"),
        ("sprinkler", "Sprinkler"), ("crane", "Crane kick"),
    ]
    static let cameras: [Choice] = [
        ("director", "Director (cinematic)"), ("chase", "Chase"), ("onboard", "Onboard"), ("side", "Trackside boat"), ("front", "Lead boat"),
        ("heli", "Helicopter"), ("blimp", "Overhead"), ("buoy", "Buoy cam"), ("orbit", "Drone orbit"), ("finish", "Finish line"),
        ("far", "High chase"), ("helmet", "Helmet cam"), ("top", "MACSBOOST Blimp Cam"), ("marquee", "MACSBOOST blimp screen"),
    ]
    static let follows: [Choice] = [
        ("leader", "Race leader"), ("16", "Skeeter (#16)"), ("8", "Skison (#8)"), ("3", "Jorge (#3)"),
    ]
    static let waters: [Choice] = [
        ("mayhem", "Mayhem (12 ft surf)"), ("surf", "Surf (5 ft)"), ("flat", "Flat"), ("random", "Random"),
    ]
    static let santas: [Choice] = [
        ("auto", "Auto (in December)"), ("on", "On"),
    ]
    static func index(_ list: [Choice], _ id: String?) -> Int { list.firstIndex { $0.id == id } ?? 0 }
    static func valid(_ list: [Choice], _ id: String?) -> String { list[index(list, id)].id }
}

enum SaverConfig {
    /// The real home folder (not a container), so the app and the screen saver agree on the path.
    static var realHome: URL {
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir { return URL(fileURLWithPath: String(cString: dir)) }
        return FileManager.default.homeDirectoryForCurrentUser
    }
    static var url: URL { realHome.appendingPathComponent("Library/Screen Savers/BoostBar Screen Savers.json") }

    /// What a saver starts with until its options are first saved: set up the way Mac McAlpine runs them (December 2026).
    static func defaults(for scene: String) -> SaverOptions {
        switch scene {
        case "starships": return SaverOptions(count: 15, speed: 0.97, liveries: [], approach: -40, roadster: true, closeEncounter: true)
        case "starlink": return SaverOptions(count: 35, liveries: ["v15", "v2", "v3", "deploy"], crossing: true, lasers: true)
        case "jetrace": return SaverOptions(count: 3, liveries: [], winner: "random", celebration: "random", camera: "director", follow: "leader", water: "mayhem", board: true, captions: false)
        default: return SaverOptions(count: 16, speed: 0.98, liveries: ["macsboost", "yonder", "xxone"], approach: 75, clouds: true)
        }
    }

    /// The flock's classic direction of travel, down and to the left like the flying bread (~207.5°).
    static let defaultHeading: Double = atan2(-0.52, -1) * 180 / .pi + 360

    /// "208° ↙": a flock angle with an arrow showing which way they fly.
    static func headingText(_ deg: Double) -> String {
        let a = (deg.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360)
        let arrows = ["→", "↗", "↑", "↖", "←", "↙", "↓", "↘"]
        return String(format: "%.0f° ", a) + arrows[Int((a / 45).rounded()) % 8]
    }

    /// "0°", "+45°", "−30°": the Z-axis angle (+ toward you, − away).
    static func approachText(_ deg: Double) -> String {
        let a = deg.rounded()
        return a == 0 ? "0°" : (a > 0 ? "+" : "−") + String(format: "%.0f°", abs(a))
    }

    static func defaultTilt(for scene: String) -> Double {
        switch scene { case "starships": return -11.5; case "starlink": return -66; default: return -32 }
    }

    /// The options file next to the installed savers, as they read it.
    static func fileOptions() -> [String: SaverOptions] {
        guard let d = try? Data(contentsOf: url), let m = try? JSONDecoder().decode([String: SaverOptions].self, from: d) else { return [:] }
        return m
    }

    #if APPSTORE
    /// App Store edition: the options are kept in the app (so they can be set before the Screen Savers folder is
    /// connected) and copied into the options file whenever the folder is connected.
    private static let keptKey = "saverOptions"
    static func all() -> [String: SaverOptions] {
        guard let d = UserDefaults.standard.data(forKey: keptKey),
              let m = try? JSONDecoder().decode([String: SaverOptions].self, from: d) else { return [:] }
        return m
    }
    private static func keep(_ m: [String: SaverOptions]) {
        if let d = try? JSONEncoder().encode(m) { UserDefaults.standard.set(d, forKey: keptKey) }
    }
    /// Just connected: take over options saved by the full version for scenes this app hasn't set, then write them all.
    static func syncAfterConnecting() {
        var m = all()
        for (scene, o) in fileOptions() where m[scene] == nil { m[scene] = o }
        keep(m)
        writeFile(m)
    }
    private static func writeFile(_ m: [String: SaverOptions]) {
        guard SaverFolder.connected, !m.isEmpty else { return }
        if let d = try? JSONEncoder().encode(m) { try? d.write(to: url, options: .atomic) }
    }
    #else
    static func all() -> [String: SaverOptions] { fileOptions() }
    #endif

    static func options(for scene: String) -> SaverOptions { all()[scene] ?? defaults(for: scene) }

    static func save(_ o: SaverOptions, for scene: String) {
        var m = all()
        var o = o
        o.savedAt = Date().timeIntervalSince1970
        m[scene] = o
        #if APPSTORE
        keep(m)
        writeFile(m)
        #else
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let d = try? JSONEncoder().encode(m) { try? d.write(to: url, options: .atomic) }
        #endif
    }

    /// `window.SAVER_CONFIG = …` for a page.
    static func script(for scene: String) -> String {
        let o = options(for: scene)
        if scene == "jetrace" {
            let J = JetRaceChoices.self
            return "window.SAVER_CONFIG={winner:\"\(J.valid(J.winners, o.winner))\",celebration:\"\(J.valid(J.celebrations, o.celebration))\",camera:\"\(J.valid(J.cameras, o.camera))\",follow:\"\(J.valid(J.follows, o.follow))\",water:\"\(J.valid(J.waters, o.water))\",santa:\"\(J.valid(J.santas, o.santa))\",board:\(o.board ?? true),captions:\(o.captions ?? false),preview:false};"
        }
        let livs = o.liveries.map { "\"\($0)\"" }.joined(separator: ",")
        return "window.SAVER_CONFIG={santa:\"\(o.santa == "on" ? "on" : "auto")\",liveries:[\(livs)],count:\(o.count),speed:\(o.speed),flapSpeed:\(o.flapSpeed),stunts:\(o.stunts),stars:\(o.stars),oxidation:\(o.oxidation),crossing:\(o.crossing ?? (scene == "starlink")),lasers:\(o.lasers ?? (scene == "starlink")),clouds:\(o.clouds ?? false),roadster:\(o.roadster ?? (scene == "starships")),roadsterStable:\(o.roadsterStable ?? false),closeEncounter:\(o.closeEncounter ?? false),tilt:\(o.tilt ?? defaultTilt(for: scene)),heading:\(o.heading ?? defaultHeading),approach:\(scene == "starlink" ? 0 : o.approach ?? 0),preview:false};"
    }
}

/// BoostBar's four screen savers: preview, install (direct edition), start. They come in their own download, the
/// screensaver pack: the direct edition installs it; App Store users download it themselves (see SaverFolder).
struct BundledSaver {
    let name: String          // bundle name, as shown in System Settings ▸ Screen Saver
    let scene: String         // "cars" | "starships" | "starlink" | "jetrace"
    static let flyingCars = BundledSaver(name: "BoostBar Flying Cars", scene: "cars")
    static let starships = BundledSaver(name: "BoostBar Starships", scene: "starships")
    static let starlink = BundledSaver(name: "BoostBar Starlink", scene: "starlink")
    static let jetRacers = BundledSaver(name: "BoostBar Watercraft Racing", scene: "jetrace")
    /// Names a saver used to ship under, still installed on Macs that installed it then.
    var formerNames: [String] { scene == "jetrace" ? ["BoostBar Jet Racers"] : [] }
    static let all: [BundledSaver] = [.flyingCars, .starships, .starlink, .jetRacers]

    var about: String {
        switch scene {
        case "starships": return "Starships glide across the screen, flaps beating like wings, Raptors glowing."
        case "starlink": return "Starlink V2 and V3 satellites beat their solar wings like birds; some arrive folded and unfurl their arrays."
        case "jetrace": return "Skeeter, Skison and Jorge race their jet racers round a buoy course off the beach town, in flat water or surf up to MAYHEM's 12 ft. The winner celebrates."
        default: return "X1 SkyRacers in MacsBoost, Yonder 01 and XXONE 51 liveries, fans spinning."
        }
    }

    /// The choice boxes in Settings: liveries for the cars, V2/V3 for Starlink.
    var choices: [(id: String, name: String)] {
        switch scene {
        case "starlink": return [("v15", "Starlink V1.5"), ("v2", "Starlink V2"), ("v3", "Starlink V3"), ("deploy", "V3 deploying")]
        case "cars": return [("macsboost", "MacsBoost"), ("yonder", "Yonder 01"), ("xxone", "XXONE 51")]
        default: return []
        }
    }

    /// The saver's files: the copy installed from the screensaver pack (or, in a development build, one inside the app).
    var bundleURL: URL? {
        if FileManager.default.fileExists(atPath: installedURL.path) { return installedURL }
        #if APPSTORE
        return nil
        #else
        let u = Bundle.main.bundleURL.appendingPathComponent("Contents/Library/Screen Savers/\(name).saver")
        return FileManager.default.fileExists(atPath: u.path) ? u : nil
        #endif
    }

    var installedURL: URL {
        SaverConfig.realHome.appendingPathComponent("Library/Screen Savers/\(name).saver")
    }

    var isInstalled: Bool {
        FileManager.default.fileExists(atPath: installedURL.path)
            || FileManager.default.fileExists(atPath: "/Library/Screen Savers/\(name).saver")
    }

    #if APPSTORE
    /// "Use in System Settings…": the saver is installed by the user (from the download), so pass it the options
    /// and open the screen saver picker.
    func use() {
        guard isInstalled else { SaverPack.explainMissing(self); return }
        SaverConfig.save(SaverConfig.options(for: scene), for: scene)
        Self.openSettings()
    }
    #else
    /// Copies the .saver into ~/Library/Screen Savers (replacing an older copy), saves its options file, and opens
    /// the screen saver picker. macOS has no supported way for an app to choose the screen saver, so that's one click.
    func install() {
        if isInstalled && SaverPack.isInstalled {
            SaverConfig.save(SaverConfig.options(for: scene), for: scene)
            Self.openSettings()
            return
        }
        guard let u = bundleURL else {
            // not on this Mac yet: offer the pack, then come back here
            SaverPack.offer(reason: "\(name) is part of the \(SaverPack.name).") { ok in if ok { self.install() } }
            return
        }
        if u == installedURL { SaverConfig.save(SaverConfig.options(for: scene), for: scene); Self.openSettings(); return }
        let fm = FileManager.default
        let dest = installedURL
        try? fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        let q = Shell.quote
        let ok = Shell.run("/bin/sh", ["-c", "rm -rf \(q(dest.path)) && /usr/bin/ditto \(q(u.path)) \(q(dest.path)) && /usr/bin/xattr -dr com.apple.quarantine \(q(dest.path)) || true"]).status == 0
        if !ok || !fm.fileExists(atPath: dest.path) {
            NSWorkspace.shared.open(u)   // fall back to the Finder install prompt
            return
        }
        removeFormer()
        SaverConfig.save(SaverConfig.options(for: scene), for: scene)
        // the screen saver host caches loaded savers; quit it so the new copy is picked up
        _ = Shell.run("/usr/bin/killall", ["legacyScreenSaver"])
        Self.openSettings()
    }

    private func removeFormer() {
        for old in formerNames {
            try? FileManager.default.removeItem(at: SaverConfig.realHome.appendingPathComponent("Library/Screen Savers/\(old).saver"))
        }
    }

    /// At launch: a saver installed under its old name is swapped for the renamed one (same options, same scene),
    /// so System Settings lists it once, under the new name.
    static func migrateRenamed() {
        let fm = FileManager.default
        for s in all where !s.formerNames.isEmpty {
            let had = s.formerNames.contains { fm.fileExists(atPath: SaverPack.folder.appendingPathComponent("\($0).saver").path) }
            guard had else { continue }
            if !fm.fileExists(atPath: s.installedURL.path) {
                // copy the renamed one in from the app, where an older build still carries it; else the pack update brings it
                let u = Bundle.main.bundleURL.appendingPathComponent("Contents/Library/Screen Savers/\(s.name).saver")
                guard fm.fileExists(atPath: u.path) else { continue }
                let q = Shell.quote, dest = s.installedURL
                _ = Shell.run("/bin/sh", ["-c", "/usr/bin/ditto \(q(u.path)) \(q(dest.path)) && /usr/bin/xattr -dr com.apple.quarantine \(q(dest.path)) || true"])
            }
            if fm.fileExists(atPath: s.installedURL.path) {
                s.removeFormer()
                _ = Shell.run("/usr/bin/killall", ["legacyScreenSaver"])
            }
        }
    }
    #endif

    static func openSettings() {
        // macOS 26 and later keep the screen savers under Wallpaper
        let id = ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26
            ? "com.apple.Wallpaper-Settings.extension" : "com.apple.ScreenSaver-Settings.extension"
        if let u = URL(string: "x-apple.systempreferences:\(id)") { NSWorkspace.shared.open(u) }
    }

    /// Starts whichever screen saver is chosen in System Settings.
    static func startNow() {
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Library/CoreServices/ScreenSaverEngine.app"))
    }
}

/// A window that plays the Flying Cars scene, for a quick look before installing.
final class SaverPreviewWindow: NSObject, NSWindowDelegate {
    static let shared = SaverPreviewWindow()
    private var window: NSWindow?

    func show(_ which: BundledSaver = .flyingCars) {
        guard let saver = which.bundleURL else {
            #if APPSTORE
            SaverPack.explainMissing(which)
            #else
            SaverPack.offer(reason: "\(which.name) is part of the \(SaverPack.name).") { ok in if ok { self.show(which) } }
            #endif
            return
        }
        let html = saver.appendingPathComponent("Contents/Resources/saver.html")
        window?.close()
        let conf = WKWebViewConfiguration()
        conf.userContentController.addUserScript(WKUserScript(
            source: SaverConfig.script(for: which.scene),
            injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 600),
                         styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        w.title = "\(which.name): Preview"
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.backgroundColor = .black
        let web = WKWebView(frame: w.contentView!.bounds, configuration: conf)
        web.autoresizingMask = [.width, .height]
        web.loadFileURL(html, allowingReadAccessTo: html.deletingLastPathComponent())
        w.contentView?.addSubview(web)
        window = w
        NSApp.activate(ignoringOtherApps: true)
        w.center()
        w.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        // stop the WebGL scene
        (window?.contentView?.subviews.first as? WKWebView)?.loadHTMLString("", baseURL: nil)
    }
}
// MARK: - The screensaver pack

#if !APPSTORE
/// The four screen savers live in their own download, the Greatest Thing Since Flying Bread Screensaver Pack, so
/// BoostBar itself stays small. It's offered the first time BoostBar runs, installs from Settings ▸ Screen Saver, keeps
/// itself at BoostBar's version, and one button takes it off the Mac again.
enum SaverPack {
    static let name = "Greatest Thing Since Flying Bread Screensaver Pack"
    /// A zip archive under another extension: Macs on 1.3.114 and earlier update from the first ".zip" in a release, so
    /// BoostBar.zip has to be the only one.
    static let asset = "BoostBar-Screensavers-macOS.saverpack"
    private static let askedKey = "saverPackAsked"
    private(set) static var busy = false

    static var folder: URL { SaverConfig.realHome.appendingPathComponent("Library/Screen Savers") }
    static var isInstalled: Bool { BundledSaver.all.allSatisfy { FileManager.default.fileExists(atPath: $0.installedURL.path) } }
    static var isPartlyInstalled: Bool { BundledSaver.all.contains { FileManager.default.fileExists(atPath: $0.installedURL.path) } }

    /// The oldest installed saver's version, or nil when none is installed.
    static var installedVersion: String? {
        let vs = BundledSaver.all.compactMap { s -> String? in
            Bundle(url: s.installedURL)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        }
        guard !vs.isEmpty else { return nil }
        return vs.min { Updater.isVersion($1, newerThan: $0) }
    }

    static var status: String {
        if busy { return "Downloading the pack…" }
        guard isPartlyInstalled else { return "Not installed. The pack has all four: Flying Cars, Starships, Starlink and Watercraft Racing." }
        let v = installedVersion.map { " (version \($0))" } ?? ""
        return isInstalled ? "✓ Installed\(v) in your Library ▸ Screen Savers folder." : "Partly installed\(v). Install again to get all four."
    }

    /// At launch: the first time, ask; afterwards keep an installed pack at BoostBar's own version, quietly.
    static func checkAtLaunch() {
        let d = UserDefaults.standard
        if isPartlyInstalled {
            d.set(true, forKey: askedKey)
            if let v = installedVersion, v != Updater.currentVersion, Updater.isVersion(Updater.currentVersion, newerThan: v) {
                install(quiet: true) { _ in }
            }
            return
        }
        guard !d.bool(forKey: askedKey) else { return }
        d.set(true, forKey: askedKey)
        PromptQueue.add { done in offer(reason: "Screensavers not detected.") { _ in done() } }
    }

    /// "Do you want to download them?" — Download installs the pack (then calls back true).
    static func offer(reason: String, then done: @escaping (Bool) -> Void) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "\(reason) Do you want to download them?"
        a.informativeText = "The \(name): X1 SkyRacer Flying Cars, Starships, Starlink and Watercraft Racing, as real macOS screen savers. "
            + "It's a separate download so BoostBar stays small. You can install or remove it any time in Settings ▸ Screen Saver."
        a.addButton(withTitle: "Download")
        a.addButton(withTitle: "Not Now")
        guard a.runModal() == .alertFirstButtonReturn else { done(false); return }
        install(quiet: false, then: done)
    }

    /// Downloads the pack for this version of BoostBar, checks every saver is signed by the same team as BoostBar,
    /// and copies them into ~/Library/Screen Savers.
    static func install(quiet: Bool, then done: @escaping (Bool) -> Void) {
        guard !busy else { done(false); return }
        busy = true
        NotificationCenter.default.post(name: .boostBarStateChanged, object: nil)
        if !quiet, let screen = NSScreen.main {
            Toast.shared.show("Downloading the screensaver pack…", symbol: "arrow.down.circle.fill", near: .topRight, on: screen)
        }
        let url = URL(string: "https://github.com/\(Updater.repo)/releases/download/v\(Updater.currentVersion)/\(asset)")!
        URLSession.shared.downloadTask(with: url) { tmp, resp, err in
            let fm = FileManager.default
            let work = fm.temporaryDirectory.appendingPathComponent("BoostBarSavers-\(UUID().uuidString)")
            var problem: String?
            if let tmp, err == nil, (resp as? HTTPURLResponse)?.statusCode ?? 200 < 400 {
                do {
                    try fm.createDirectory(at: work, withIntermediateDirectories: true)
                    let zip = work.appendingPathComponent(asset)
                    try fm.moveItem(at: tmp, to: zip)
                    if Shell.run("/usr/bin/ditto", ["-x", "-k", zip.path, work.path]).status != 0 { problem = "The download couldn't be opened." }
                    for s in BundledSaver.all where problem == nil {
                        let b = work.appendingPathComponent("\(s.name).saver")
                        if !fm.fileExists(atPath: b.path) { problem = "The download is missing \(s.name)." }
                        else if !trusted(b) { problem = "\(s.name) in the download isn't signed by MacsBoost." }
                    }
                    if problem == nil {
                        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                        for s in BundledSaver.all {
                            let q = Shell.quote, src = work.appendingPathComponent("\(s.name).saver"), dest = s.installedURL
                            let r = Shell.run("/bin/sh", ["-c", "rm -rf \(q(dest.path)) && /usr/bin/ditto \(q(src.path)) \(q(dest.path)) && /usr/bin/xattr -dr com.apple.quarantine \(q(dest.path)) 2>/dev/null; test -d \(q(dest.path))"])
                            if r.status != 0 { problem = "Couldn't copy \(s.name) into your Screen Savers folder."; break }
                        }
                    }
                } catch { problem = error.localizedDescription }
            } else {
                problem = err?.localizedDescription ?? "GitHub didn't have the pack for BoostBar \(Updater.currentVersion) (HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0))."
            }
            try? fm.removeItem(at: work)
            DispatchQueue.main.async {
                busy = false
                if problem == nil {
                    for s in BundledSaver.all {
                        for old in s.formerNames { try? fm.removeItem(at: folder.appendingPathComponent("\(old).saver")) }
                    }
                    _ = Shell.run("/usr/bin/killall", ["legacyScreenSaver"])     // pick up the new copies
                    if !quiet, let screen = NSScreen.main {
                        Toast.shared.show("Screensavers installed", symbol: "checkmark.circle.fill", near: .topRight, on: screen)
                    }
                } else if !quiet {
                    Updater.alert("Couldn't install the screensaver pack", problem! + "\n\nYou can try again in Settings ▸ Screen Saver.")
                }
                NotificationCenter.default.post(name: .boostBarStateChanged, object: nil)
                done(problem == nil)
            }
        }.resume()
    }

    /// Settings ▸ Screen Saver ▸ Remove: takes every BoostBar screen saver (and its options file) off this Mac.
    static func remove() {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "Remove the BoostBar screen savers from this Mac?"
        a.informativeText = "This deletes Flying Cars, Starships, Starlink and Watercraft Racing from your Library ▸ Screen Savers folder, with their options. "
            + "If one of them is your screen saver, macOS goes back to one of its own. You can download the pack again any time."
        a.addButton(withTitle: "Remove")
        a.addButton(withTitle: "Cancel")
        a.alertStyle = .warning
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let fm = FileManager.default
        for s in BundledSaver.all {
            for n in [s.name] + s.formerNames { try? fm.removeItem(at: folder.appendingPathComponent("\(n).saver")) }
        }
        try? fm.removeItem(at: SaverConfig.url)
        _ = Shell.run("/usr/bin/killall", ["legacyScreenSaver"])
        if Prefs.cornerSaver != .none { Prefs.cornerSaver = .none }
        NotificationCenter.default.post(name: .boostBarStateChanged, object: nil)
        if let screen = NSScreen.main { Toast.shared.show("Screensavers removed", symbol: "trash.fill", near: .topRight, on: screen) }
    }

    /// Signed, intact, and by the same team as the running BoostBar (an unsigned development build only checks the seal).
    private static func trusted(_ b: URL) -> Bool {
        guard Shell.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", b.path]).status == 0 else { return false }
        func team(_ u: URL) -> String? {
            var code: SecStaticCode?
            guard SecStaticCodeCreateWithPath(u as CFURL, [], &code) == errSecSuccess, let code else { return nil }
            var info: CFDictionary?
            guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
                  let d = info as? [String: Any] else { return nil }
            return d[kSecCodeInfoTeamIdentifier as String] as? String
        }
        guard let mine = team(Bundle.main.bundleURL) else { return true }
        return team(b) == mine
    }
}
#endif
