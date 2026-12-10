import Foundation
import Network

/// Whether this Mac has a working network path, kept current by the system. It sends nothing itself: macOS already
/// knows when Wi-Fi or Ethernet comes and goes. The About window uses it to skip the web page when offline; the
/// network may still not reach the internet (a captive portal), so the page load itself is the real test.
enum Online {
    private(set) static var up = true
    private static let monitor: NWPathMonitor = {
        let m = NWPathMonitor()
        m.pathUpdateHandler = { p in DispatchQueue.main.async { up = p.status == .satisfied; InternetCheck.shared.pathChanged() } }
        m.start(queue: .global(qos: .utility))
        return m
    }()
    static func watch() { _ = monitor }
}

/// Whether the internet is really reachable, for the network meter's red glow (Settings ▸ Network & Disks, off by
/// default). No network at all is known from the system for free. With a network, a tiny request (the headers of
/// biz-cord.com's robots.txt, nothing downloaded, redirects refused) is made when the network changes and then
/// every 5 minutes, or every minute while it is failing. One failure is tried again 10 seconds later before the
/// meter turns red, so a single dropped request doesn't flash it.
final class InternetCheck: NSObject, URLSessionTaskDelegate {
    static let shared = InternetCheck()
    static let url = URL(string: "https://biz-cord.com/robots.txt")!

    private(set) var noInternet = false
    private(set) var since: Date?
    var onChange: (() -> Void)?

    private var enabled = false
    private var timer: Timer?
    private var failures = 0
    private var checking = false
    private var lastPathUp = true
    private lazy var session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 8
        c.timeoutIntervalForResource = 10
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.waitsForConnectivity = false
        return URLSession(configuration: c, delegate: self, delegateQueue: .main)
    }()

    func setEnabled(_ on: Bool) {
        guard on != enabled else { return }
        enabled = on
        timer?.invalidate(); timer = nil
        if on { failures = 0; lastPathUp = Online.up; check() } else { set(false) }
    }

    /// The system's network path changed (called by the app when it notices): look again now.
    func pathChanged() {
        guard enabled, Online.up != lastPathUp else { return }
        lastPathUp = Online.up
        failures = 0
        check()
    }

    private func schedule(_ seconds: TimeInterval) {
        timer?.invalidate()
        let t = Timer(timeInterval: seconds, repeats: false) { [weak self] _ in self?.check() }
        t.tolerance = seconds * 0.1
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func check() {
        guard enabled, !checking else { return }
        guard Online.up else { set(true); schedule(60); return }      // no network at all: nothing to ask
        checking = true
        var req = URLRequest(url: Self.url)
        req.httpMethod = "HEAD"
        session.dataTask(with: req) { [weak self] _, response, _ in
            guard let self else { return }
            self.checking = false
            guard self.enabled else { return }
            let ok = (response as? HTTPURLResponse).map { $0.statusCode == 200 && $0.url?.host == Self.url.host } ?? false
            if ok {
                self.failures = 0
                self.set(false)
                self.schedule(300)
            } else {
                self.failures += 1
                if self.failures >= 2 { self.set(true) }
                self.schedule(self.failures < 2 ? 10 : 60)
            }
        }.resume()
    }

    private func set(_ down: Bool) {
        guard down != noInternet else { return }
        noInternet = down
        since = down ? Date() : nil
        onChange?()
    }

    /// A redirect means something in the way (a sign-in page): don't follow it; it counts as no internet.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
