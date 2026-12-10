import Foundation
import Network

/// Whether this Mac has a working network path, kept current by the system. It sends nothing itself: macOS already
/// knows when Wi-Fi or Ethernet comes and goes. The About window uses it to skip the web page when offline; the
/// network may still not reach the internet (a captive portal), so the page load itself is the real test.
enum Online {
    private(set) static var up = true
    private static let monitor: NWPathMonitor = {
        let m = NWPathMonitor()
        m.pathUpdateHandler = { p in DispatchQueue.main.async { up = p.status == .satisfied } }
        m.start(queue: .global(qos: .utility))
        return m
    }()
    static func watch() { _ = monitor }
}
