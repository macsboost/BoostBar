import AppKit
import CoreLocation
import CoreWLAN

/// The current Wi‑Fi network name, for the network hover chart. Since macOS 14 the SSID is only
/// given to apps allowed to use Location Services, so the first time it's needed BoostBar explains why in one line, then
/// macOS asks. "Not Now" is remembered.
/// This class never starts location updates — here the permission just unlocks the network name. (The weather
/// gauge, if it's on, does ask for a coarse location: see WeatherLocation.)
final class WiFiInfo: NSObject, CLLocationManagerDelegate {
    static let shared = WiFiInfo()
    private let manager = CLLocationManager()
    private var asked = false

    override init() {
        super.init()
        manager.delegate = self
    }

    enum Name { case name(String), needsPermission, declined, denied, none }
    private static let declinedKey = "wifiNameLocationDeclined"

    /// SSID of the Wi‑Fi interface `bsd` (or the default Wi‑Fi interface).
    func networkName(for bsd: String? = nil) -> Name {
        let client = CWWiFiClient.shared()
        let iface = bsd.flatMap { client.interface(withName: $0) } ?? client.interface()
        if let ssid = iface?.ssid(), !ssid.isEmpty { return .name(ssid) }
        switch manager.authorizationStatus {
        case .notDetermined:
            if !asked, !UserDefaults.standard.bool(forKey: Self.declinedKey) {
                asked = true
                // one line of why, then macOS's own prompt (in turn with any other prompt)
                PromptQueue.add { [weak self] done in
                    guard let self, self.manager.authorizationStatus == .notDetermined else { done(); return }
                    NSApp.activate(ignoringOtherApps: true)
                    let a = NSAlert()
                    a.messageText = "Show your Wi-Fi network's name?"
                    a.informativeText = "macOS only shares it with apps allowed to use Location Services, so it will ask next. BoostBar doesn't track where you are."
                    a.addButton(withTitle: "Continue")
                    a.addButton(withTitle: "Not Now")
                    if a.runModal() == .alertFirstButtonReturn { self.manager.requestWhenInUseAuthorization() }
                    else { UserDefaults.standard.set(true, forKey: Self.declinedKey) }
                    done()
                }
            }
            return UserDefaults.standard.bool(forKey: Self.declinedKey) ? .declined : .needsPermission
        case .denied, .restricted:
            return .denied
        default:
            return .none
        }
    }

    /// One line for the hover chart, or nil when there's nothing useful to say.
    func line(for bsd: String? = nil) -> String? {
        switch networkName(for: bsd) {
        case .name(let n): return "Network: \(n)"
        case .needsPermission: return "Network name: needs Location Services (BoostBar asks once)"
        case .declined, .denied: return "Network name hidden. Allow BoostBar in System Settings ▸ Privacy & Security ▸ Location Services to show it."
        case .none: return nil
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        NotificationCenter.default.post(name: .boostBarStateChanged, object: nil)
    }
}
