// What iOS puts in Control Center (also the Lock Screen and the Action button): the ClipBridge paperclip.
import SwiftUI
import WidgetKit

@main
struct Controls: WidgetBundle {
    var body: some Widget { PaperclipControl() }
}

struct PaperclipControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Paperclip.kind, provider: Provider()) { green in
            ControlWidgetToggle("ClipBridge", isOn: green, action: TapPaperclip()) { on in
                Label(on ? "Copy waiting" : "Copy Across", systemImage: "paperclip")
            }
            .tint(.green)
        }
        .displayName("ClipBridge")
        .description("Copies across, either way. Green when a computer has a copy for this phone.")
    }

    struct Provider: ControlValueProvider {
        var previewValue: Bool { false }
        func currentValue() async throws -> Bool {
            await withCheckedContinuation { c in spawn { c.resume(returning: Paperclip.look("iOS draws it")) } }
        }
    }
}

/// A size in words. (The core uses it; each app around the core brings its own.)
func human(_ n: Double) -> String { String(format: "%.0f bytes", n) }

/// The core's Bluetooth part calls this function by the app's name, and this program has another one.
enum ClipBridge { static func frame(_ d: Data) -> Data { ClipBridgeControl.frame(d) } }
