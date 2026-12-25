// The standalone app's own things, which BoostBar has its own versions of: About, and looking for a newer ClipBridge.
import AppKit

enum About {
    static var version: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0" }

    /// MacsBoost's About page in the browser: Shop at Amazon, and Buy Mac an Energy Drink.
    static func open() {
        if let u = URL(string: "https://biz-cord.com/boostbar/about.html?ref=clipbridge&app=ClipBridge&from=app&platform=mac&v=\(version)") { NSWorkspace.shared.open(u) }
    }
}

/// ClipBridge's releases are tags named clipbridge-v<version> in BoostBar's repository. GitHub's "latest release" there
/// is always BoostBar's, so this reads the tags. It asks at start and once a day, sends nothing but the request, and
/// never installs by itself: a newer version shows in the menu and opens its download page.
final class Updates {
    static let tags = URL(string: "https://api.github.com/repos/macsboost/BoostBar/git/matching-refs/tags/clipbridge-v")!
    private(set) var newer: String?
    private var timer: Timer?

    func start() {
        check()
        timer = Timer.scheduledTimer(withTimeInterval: 86400, repeats: true) { [weak self] _ in self?.check() }
    }

    /// The highest clipbridge-v version in GitHub's answer.
    static func newest(_ answer: Data) -> String? {
        guard let list = (try? JSONSerialization.jsonObject(with: answer)) as? [[String: Any]] else { return nil }
        let mark = "refs/tags/clipbridge-v"
        return list.compactMap { $0["ref"] as? String }.filter { $0.hasPrefix(mark) }.map { String($0.dropFirst(mark.count)) }
            .filter { v in !v.isEmpty && v.allSatisfy { $0.isASCII && ($0.isNumber || $0 == ".") } }
            .max { isNewer($1, than: $0) }
    }

    static func isNewer(_ a: String, than b: String) -> Bool { a.compare(b, options: .numeric) == .orderedDescending }

    /// `done` is called on the main thread with the newer version, nil when up to date, or the reason it couldn't tell.
    func check(done: ((String?, String?) -> Void)? = nil) {
        var r = URLRequest(url: Self.tags, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        r.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        r.setValue("ClipBridge/\(About.version)", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: r) { data, resp, err in
            DispatchQueue.main.async {
                guard err == nil, (resp as? HTTPURLResponse)?.statusCode == 200, let data else { done?(nil, "GitHub could not be reached. Try again later."); return }
                if let v = Self.newest(data), Self.isNewer(v, than: About.version) { self.newer = v } else { self.newer = nil }
                done?(self.newer, nil)
            }
        }.resume()
    }

    func openDownload(_ v: String) { NSWorkspace.shared.open(URL(string: "https://github.com/macsboost/BoostBar/releases/tag/clipbridge-v\(v)")!) }

    /// Check for Updates… in the menu: always says what it found.
    func ask() {
        check { v, problem in
            NSApp.activate(ignoringOtherApps: true)
            let a = NSAlert()
            if let v {
                a.messageText = "ClipBridge \(v) is available"
                a.informativeText = "You have \(About.version). Download it, quit ClipBridge, and put the new one in Applications in its place. Your machines stay paired."
                a.addButton(withTitle: "Open Download Page"); a.addButton(withTitle: "Later")
                if a.runModal() == .alertFirstButtonReturn { self.openDownload(v) }
            } else {
                a.messageText = problem == nil ? "You're up to date" : "Couldn't check for updates"
                a.informativeText = problem ?? "ClipBridge \(About.version) is the newest version."
                a.runModal()
            }
        }
    }

    static func selfTest() -> [String] {
        let s = #"[{"ref":"refs/tags/clipbridge-v0.5.0"},{"ref":"refs/tags/clipbridge-v0.10.1"},{"ref":"refs/tags/clipbridge-v0.9.9"},{"ref":"refs/tags/clipbridge-vnext"}]"#
        var bad: [String] = []
        if newest(Data(s.utf8)) != "0.10.1" { bad.append("newest version") }
        if newest(Data("[]".utf8)) != nil { bad.append("no versions") }
        if isNewer("0.5.0", than: "0.5.0") || !isNewer("0.10.0", than: "0.9.0") { bad.append("version order") }
        return bad
    }
}
