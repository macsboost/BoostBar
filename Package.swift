// swift-tools-version:5.9
import PackageDescription

/// ClipBridge's core files (see clipbridge/PROTOCOL.md).
let clipBridgeCore = ["Ble", "Bonjour", "Clipboard", "Crypto", "Engine", "Files", "Hold", "Lan", "PortMap", "Preview", "PreviewMac", "Proto", "Store", "Vectors"]

let package = Package(
    name: "BoostBar",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "BoostBar",
            // BoostBar's own sources, plus ClipBridge's cores (unchanged, from clipbridge/mac): the beta's shell and
            // entry point stay out, since BoostBar is ClipBridge's shell here.
            path: ".",
            exclude: ["clipbridge/ios"],        // the iPhone app: its pictures would be taken for BoostBar's
            sources: ["Sources/BoostBar"] + clipBridgeCore.map { "clipbridge/mac/Sources/ClipBridge/\($0).swift" },
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("IOKit"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("WebKit"),
                .linkedFramework("SystemConfiguration"),
                .linkedFramework("CoreWLAN"),
                .linkedFramework("CoreLocation"),
                .linkedFramework("MapKit"),
                .linkedFramework("CoreBluetooth"),
                .linkedFramework("LocalAuthentication"),
                .linkedFramework("Security"),
            ]
        )
    ]
)
