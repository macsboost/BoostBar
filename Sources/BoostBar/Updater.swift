import AppKit
import ServiceManagement
import Security

enum LoginItem {
    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }
    static var needsApproval: Bool { SMAppService.mainApp.status == .requiresApproval }

    static func set(_ enabled: Bool) throws {
        if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
    }
}

/// Checks GitHub Releases for a newer build and can install it in place.
final class Updater {
    static let repo = "macsboost/BoostBar"
    static var releasesPage: URL { URL(string: "https://github.com/\(repo)/releases")! }
    static var repoPage: URL { URL(string: "https://github.com/\(repo)")! }

    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
    }

    #if !APPSTORE
    private struct Release: Decodable {
        struct Asset: Decodable { let name: String; let browser_download_url: String }
        let tag_name: String
        let html_url: String
        let body: String?
        let assets: [Asset]
    }

    private var checking = false

    func check(userInitiated: Bool) {
        guard !checking else { return }
        checking = true
        var req = URLRequest(url: URL(string: "https://api.github.com/repos/\(Self.repo)/releases/latest")!)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("BoostBar/\(Self.currentVersion)", forHTTPHeaderField: "User-Agent")
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.timeoutInterval = 15

        URLSession.shared.dataTask(with: req) { [weak self] data, resp, err in
            DispatchQueue.main.async {
                guard let self else { return }
                self.checking = false
                let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                guard err == nil, status == 200, let data,
                      let release = try? JSONDecoder().decode(Release.self, from: data) else {
                    if userInitiated {
                        Self.alert("Couldn't check for updates", Self.friendly(err, status: status, response: resp as? HTTPURLResponse))
                    }
                    return
                }
                if userInitiated { self.handle(release, userInitiated: true) }
                else { PromptQueue.add { done in self.handle(release, userInitiated: false); done() } }   // in turn with other prompts
            }
        }.resume()
    }

    private func handle(_ release: Release, userInitiated: Bool) {
        let latest = release.tag_name.hasPrefix("v") ? String(release.tag_name.dropFirst()) : release.tag_name
        guard Self.isVersion(latest, newerThan: Self.currentVersion) else {
            if userInitiated { Self.alert("You're up to date", "BoostBar \(Self.currentVersion) is the latest version.") }
            return
        }

        let asset = release.assets.first(where: { $0.name == "BoostBar.zip" })
        let canInstall = asset != nil && Self.canReplaceSelf

        if !userInitiated, Prefs.autoUpdate, canInstall, let asset, let url = URL(string: asset.browser_download_url) {
            install(from: url, quiet: true, version: latest)
            return
        }

        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "BoostBar \(latest) is available"
        var info = "You have \(Self.currentVersion)."
        let notes = Self.plainNotes(release.body)
        if !notes.isEmpty { info += "\n\n" + notes }
        a.informativeText = info
        if canInstall { a.addButton(withTitle: "Install & Relaunch") }
        a.addButton(withTitle: "View Release")
        a.addButton(withTitle: "Later")
        if canInstall {
            a.showsSuppressionButton = true
            a.suppressionButton?.title = "Install future updates automatically"
            a.suppressionButton?.state = Prefs.autoUpdate ? .on : .off
        }

        let r = a.runModal()
        if canInstall { Prefs.autoUpdate = a.suppressionButton?.state == .on }
        if canInstall, r == .alertFirstButtonReturn, let asset, let url = URL(string: asset.browser_download_url) {
            install(from: url, quiet: false, version: latest)
        } else if (canInstall && r == .alertSecondButtonReturn) || (!canInstall && r == .alertFirstButtonReturn) {
            NSWorkspace.shared.open(URL(string: release.html_url) ?? Self.releasesPage)
        }
    }

    /// False when running from a read-only/translocated location (e.g. straight from Downloads).
    static var canReplaceSelf: Bool {
        let dir = Bundle.main.bundleURL.deletingLastPathComponent().path
        return Bundle.main.bundleURL.pathExtension == "app"
            && !dir.contains("/AppTranslocation/")
            && FileManager.default.isWritableFile(atPath: dir)
    }

    /// The download must be Apple-notarized and signed by the same team as the running copy.
    private static func isTrusted(_ app: URL) -> Bool {
        guard Shell.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path]).status == 0,
              Shell.run("/usr/sbin/spctl", ["--assess", "--type", "execute", app.path]).status == 0 else { return false }
        func team(_ u: URL) -> String? {
            var code: SecStaticCode?
            guard SecStaticCodeCreateWithPath(u as CFURL, [], &code) == errSecSuccess, let code else { return nil }
            var info: CFDictionary?
            guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
                  let d = info as? [String: Any] else { return nil }
            return d[kSecCodeInfoTeamIdentifier as String] as? String
        }
        guard let newTeam = team(app) else { return false }
        // An unsigned/ad-hoc dev build has no team; then just require notarization.
        if let mine = team(Bundle.main.bundleURL) { return mine == newTeam }
        return true
    }

    private func install(from url: URL, quiet: Bool, version: String) {
        DispatchQueue.main.async {
            if let screen = NSScreen.main {
                Toast.shared.show(quiet ? "Updating to \(version)…" : "Downloading update \(version)…",
                                  symbol: "arrow.down.circle.fill", near: .topRight, on: screen)
            }
        }
        URLSession.shared.downloadTask(with: url) { tmp, _, err in
            let fm = FileManager.default
            let work = fm.temporaryDirectory.appendingPathComponent("BoostBarUpdate-\(UUID().uuidString)")
            let zip = work.appendingPathComponent("BoostBar.zip")
            let newApp = work.appendingPathComponent("BoostBar.app")
            var ok = false
            if let tmp, err == nil {
                do {
                    try fm.createDirectory(at: work, withIntermediateDirectories: true)
                    try fm.moveItem(at: tmp, to: zip)
                    ok = Shell.run("/usr/bin/ditto", ["-x", "-k", zip.path, work.path]).status == 0
                        && fm.fileExists(atPath: newApp.appendingPathComponent("Contents/MacOS/BoostBar").path)
                        && Self.isTrusted(newApp)
                } catch { ok = false }
            }
            DispatchQueue.main.async {
                guard ok else {
                    try? fm.removeItem(at: work)
                    if quiet { return }   // try again next launch; don't nag
                    Self.alert("Update failed", err.map { Self.friendly($0, status: 0, response: nil) }
                               ?? "The download couldn't be verified as a notarized MacsBoost build.")
                    return
                }
                Self.swapAndRelaunch(newApp: newApp, scratch: work, version: version)
            }
        }.resume()
    }

    /// Written by the swap script when it couldn't replace the app; read (and removed) at the next launch.
    static var failedMarker: URL { FileManager.default.temporaryDirectory.appendingPathComponent("boostbar-update-failed.txt") }

    /// At launch: say so if the last update couldn't be swapped in (the old version was put back and reopened).
    static func reportFailedSwap() {
        guard let v = try? String(contentsOf: failedMarker, encoding: .utf8) else { return }
        try? FileManager.default.removeItem(at: failedMarker)
        let version = v.trimmingCharacters(in: .whitespacesAndNewlines)
        PromptQueue.add { done in
            alert("Update didn't install", "BoostBar \(version) was downloaded, but it couldn't replace this copy, so BoostBar \(currentVersion) "
                + "is still installed. Quit BoostBar, then download \(version) from the releases page and drag it to Applications.")
            done()
        }
    }

    private static func swapAndRelaunch(newApp: URL, scratch: URL, version: String) {
        let dest = Bundle.main.bundleURL.path
        let pid = ProcessInfo.processInfo.processIdentifier
        // With Keep Awake on, the swap runs under caffeinate so the Mac can't fall asleep in the moment between this
        // copy quitting and the new one starting (which turns Keep Awake back on); 15 s covers the new copy's launch.
        let keepAwake = Prefs.keepAwakeOn && FileManager.default.isExecutableFile(atPath: "/usr/bin/caffeinate")
        let script = """
        #!/bin/sh
        while kill -0 \(pid) 2>/dev/null; do sleep 0.3; done
        DEST=\(Shell.quote(dest))
        NEW=\(Shell.quote(newApp.path))
        FAILED=\(Shell.quote(failedMarker.path))
        if mv "$DEST" "$DEST.old" 2>/dev/null; then
          if /usr/bin/ditto "$NEW" "$DEST"; then rm -rf "$DEST.old"; else rm -rf "$DEST"; mv "$DEST.old" "$DEST"; echo \(Shell.quote(version)) > "$FAILED"; fi
        else
          echo \(Shell.quote(version)) > "$FAILED"
        fi
        /usr/bin/xattr -dr com.apple.quarantine "$DEST" 2>/dev/null
        /usr/bin/open "$DEST"
        rm -rf \(Shell.quote(scratch.path))
        rm -f "$0"
        \(keepAwake ? "sleep 15" : "")
        """
        let scriptURL = FileManager.default.temporaryDirectory.appendingPathComponent("boostbar-update-\(pid).sh")
        // (the script removes itself and the download when it's done)
        do {
            try script.write(to: scriptURL, atomically: true, encoding: .utf8)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: keepAwake ? "/usr/bin/caffeinate" : "/bin/sh")
            p.arguments = keepAwake ? ["-i", "-s", "/bin/sh", scriptURL.path] : [scriptURL.path]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run()
        } catch {
            alert("Update failed", error.localizedDescription)
            return
        }
        NSApp.terminate(nil)
    }

    /// Plain words for a failed request: offline, GitHub's rate limit, or the error itself.
    static func friendly(_ err: Error?, status: Int, response: HTTPURLResponse?) -> String {
        if let e = err as? URLError {
            switch e.code {
            case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .timedOut:
                return "This Mac seems to be offline, or GitHub can't be reached. Try again when you're connected."
            default: return e.localizedDescription
            }
        }
        if let err { return err.localizedDescription }
        if status == 403 || status == 429, response?.value(forHTTPHeaderField: "x-ratelimit-remaining") == "0" || status == 429 {
            return "GitHub is limiting how often this Mac can check. Try again in an hour, or open the releases page."
        }
        if status == 404 { return "No releases are published yet." }
        return "GitHub answered with an error (HTTP \(status)). Try again later."
    }

    #endif

    /// The release notes as a short plain paragraph: the first paragraph with words in it, without headings, Markdown
    /// symbols or links (GitHub's generated "Full Changelog" line is skipped).
    static func plainNotes(_ body: String?, limit: Int = 280) -> String {
        guard let body else { return "" }
        let rules: [(String, String)] = [
            (#"!\[[^\]]*\]\([^)]*\)"#, ""),            // images
            (#"\[([^\]]*)\]\([^)]*\)"#, "$1"),         // [text](link) -> text
            (#"https?://\S+"#, ""),                    // bare links
            (#"(?m)^\s*([-*+]|\d+\.)\s+"#, ""),          // list markers
            (#"(?m)^\s*>\s?"#, ""),                    // quotes
            (#"[*_`~]+"#, ""),                          // emphasis, code
            (#"\s+"#, " "),
        ]
        for para in body.replacingOccurrences(of: "\r", with: "").components(separatedBy: "\n\n") {
            var p = para.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("#") }
                .joined(separator: "\n")
            for (pattern, template) in rules {
                p = p.replacingOccurrences(of: pattern, with: template, options: .regularExpression)
            }
            p = p.trimmingCharacters(in: .whitespaces)
            if p.isEmpty || p.lowercased().hasPrefix("full changelog") { continue }
            if p.count > limit { p = String(p.prefix(limit)).trimmingCharacters(in: .whitespaces) + "…" }
            return p
        }
        return ""
    }

    static func isVersion(_ a: String, newerThan b: String) -> Bool {
        func parts(_ s: String) -> [Int] {
            let core = s.split(separator: "-").first.map(String.init) ?? s
            return core.split(separator: ".").map { Int($0) ?? 0 }
        }
        let pa = parts(a), pb = parts(b)
        for i in 0..<max(pa.count, pb.count) {
            let x = i < pa.count ? pa[i] : 0
            let y = i < pb.count ? pb[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    static func alert(_ title: String, _ text: String) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.runModal()
    }
}
