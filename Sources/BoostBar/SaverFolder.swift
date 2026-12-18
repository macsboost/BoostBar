#if APPSTORE
import AppKit

/// App Store edition: BoostBar's screen savers can't be installed by an App Store app (rule 2.4.5), so people
/// download them from BoostBar's page and double-click each one. The App Sandbox then still keeps the app out of
/// ~/Library/Screen Savers, where the savers and their options file live, until the person picks that folder once in
/// an Open panel. macOS remembers the choice (a security-scoped bookmark), so it lasts across restarts.
enum SaverFolder {
    private static let bookmarkKey = "saverFolderBookmark"
    private static var scoped: URL?

    /// True while BoostBar can see the Screen Savers folder.
    static var connected: Bool { scoped != nil }

    /// At launch (and after connecting): open the folder chosen before.
    static func restore() {
        guard scoped == nil, let data = UserDefaults.standard.data(forKey: bookmarkKey) else { return }
        var stale = false
        guard let u = try? URL(resolvingBookmarkData: data, options: [.withSecurityScope], relativeTo: nil,
                               bookmarkDataIsStale: &stale) else {
            UserDefaults.standard.removeObject(forKey: bookmarkKey)     // the folder is gone
            return
        }
        guard u.startAccessingSecurityScopedResource() else { return }
        scoped = u
        if stale, let d = try? u.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil) {
            UserDefaults.standard.set(d, forKey: bookmarkKey)
        }
    }

    /// "Connect to Screen Savers…": an Open panel at the Screen Savers folder. Only that folder is accepted.
    static func connect(then done: @escaping (Bool) -> Void) {
        let panel = NSOpenPanel()
        panel.title = "Connect BoostBar to Your Screen Savers"
        panel.message = "Choose the Screen Savers folder in your Library (it's selected for you), then click Connect. "
            + "BoostBar then sees the BoostBar screen savers you installed and passes them your settings. Nothing else is read."
        panel.prompt = "Connect"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.directoryURL = SaverPack.folder
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { r in
            guard r == .OK, let u = panel.url else { done(false); return }
            guard same(u, SaverPack.folder) else {
                Updater.alert("That isn't the Screen Savers folder",
                              "Choose the folder named Screen Savers inside your home folder's Library, where macOS puts the screen savers you install. "
                              + "If it isn't there, install the BoostBar screen savers first: double-click each one in the download.")
                done(false)
                return
            }
            guard let d = try? u.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil) else {
                Updater.alert("Couldn't connect", "macOS didn't let BoostBar keep access to the folder. Please try again.")
                done(false)
                return
            }
            UserDefaults.standard.set(d, forKey: bookmarkKey)
            scoped?.stopAccessingSecurityScopedResource()
            scoped = nil
            restore()
            if connected { SaverConfig.syncAfterConnecting() }
            NotificationCenter.default.post(name: .boostBarStateChanged, object: nil)
            done(connected)
        }
    }

    /// "Disconnect": forget the folder (the savers stay installed).
    static func disconnect() {
        scoped?.stopAccessingSecurityScopedResource()
        scoped = nil
        UserDefaults.standard.removeObject(forKey: bookmarkKey)
        NotificationCenter.default.post(name: .boostBarStateChanged, object: nil)
    }

    private static func same(_ a: URL, _ b: URL) -> Bool {
        func norm(_ u: URL) -> String { u.resolvingSymlinksInPath().standardizedFileURL.path.lowercased() }
        return norm(a) == norm(b)
    }
}

/// App Store edition: the screensaver pack, downloaded and installed by the person (an App Store app may not).
enum SaverPack {
    static let name = "Greatest Thing Since Flying Bread Screensaver Pack"
    static var folder: URL { SaverConfig.realHome.appendingPathComponent("Library/Screen Savers") }
    /// BoostBar's page, where the screen savers are a free download (a disk image: double-click each saver in it).
    static var downloadPage: URL { Edition.fullVersionPage }

    static var isInstalled: Bool { SaverFolder.connected && BundledSaver.all.allSatisfy { FileManager.default.fileExists(atPath: $0.installedURL.path) } }
    static var isPartlyInstalled: Bool { SaverFolder.connected && BundledSaver.all.contains { FileManager.default.fileExists(atPath: $0.installedURL.path) } }

    /// The oldest installed saver's version, or nil when none is installed (or the folder isn't connected).
    static var installedVersion: String? {
        guard SaverFolder.connected else { return nil }
        let vs = BundledSaver.all.compactMap { s -> String? in
            Bundle(url: s.installedURL)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        }
        guard !vs.isEmpty else { return nil }
        return vs.min { Updater.isVersion($1, newerThan: $0) }
    }

    /// The installed savers are older than this BoostBar (a newer download has them up to date).
    static var isOutdated: Bool {
        guard let v = installedVersion else { return false }
        return Updater.isVersion(Updater.currentVersion, newerThan: v)
    }

    static var status: String {
        guard SaverFolder.connected else {
            return "Not connected. The four screen savers are a free download; install them, then connect BoostBar to them below."
        }
        guard isPartlyInstalled else {
            return "Connected, but no BoostBar screen savers are installed yet. Install them from the download, then come back here."
        }
        let v = installedVersion.map { " (version \($0))" } ?? ""
        if !isInstalled { return "Partly installed\(v). Install the rest from the download." }
        return isOutdated ? "✓ Installed\(v). A newer version is in the download." : "✓ Installed\(v) and connected."
    }

    /// A button needed a saver that isn't installed or can't be seen: say what to do.
    static func explainMissing(_ s: BundledSaver) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        if SaverFolder.connected {
            a.messageText = "\(s.name) isn't installed"
            a.informativeText = "It's in the free screen saver download. Double-click it there to install it."
        } else {
            a.messageText = "Connect BoostBar to your screen savers first"
            a.informativeText = "Install the screen savers from the free download (double-click each one), then click Connect to Screen Savers… in Settings ▸ Screen Saver."
        }
        if Edition.linkStyle == 0 { a.addButton(withTitle: "Get the Screen Savers") }
        a.addButton(withTitle: "OK")
        if Edition.linkStyle == 0, a.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(downloadPage) }
        else if Edition.linkStyle != 0 { a.runModal() }
    }

    /// Settings ▸ Screen Saver ▸ Remove: takes every BoostBar screen saver (and its options file) off this Mac.
    static func remove() {
        guard SaverFolder.connected else { return }
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "Remove the BoostBar screen savers from this Mac?"
        a.informativeText = "This deletes Flying Cars, Starships, Starlink and Watercraft Racing from your Library ▸ Screen Savers folder, with their options. "
            + "If one of them is your screen saver, macOS goes back to one of its own. You can download them again any time."
        a.addButton(withTitle: "Remove")
        a.addButton(withTitle: "Cancel")
        a.alertStyle = .warning
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let fm = FileManager.default
        for s in BundledSaver.all {
            for n in [s.name] + s.formerNames { try? fm.removeItem(at: folder.appendingPathComponent("\(n).saver")) }
        }
        try? fm.removeItem(at: SaverConfig.url)
        if Prefs.cornerSaver != .none { Prefs.cornerSaver = .none }
        NotificationCenter.default.post(name: .boostBarStateChanged, object: nil)
        if let screen = NSScreen.main { Toast.shared.show("Screensavers removed", symbol: "trash.fill", near: .topRight, on: screen) }
    }
}
#endif
