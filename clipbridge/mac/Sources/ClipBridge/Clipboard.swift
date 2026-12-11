// The Mac clipboard: polls NSPasteboard's change counter and reports every change to the engine, with what the
// test log needs for the Apple Universal Clipboard questions (counter, types, whether macOS marks it as coming
// from another device, and how long the read took).
import AppKit

final class ClipboardWatcher: ClipboardWriter {
    weak var engine: Engine?
    private let pb = NSPasteboard.general
    private var last: Int
    private var timer: Timer?
    static let remoteType = NSPasteboard.PasteboardType("com.apple.is-remote-clipboard")
    static let secretTypes = ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", "com.agilebits.onepassword"]

    init() { last = pb.changeCount }

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in self?.poll() }
    }

    private func poll() {
        let count = pb.changeCount
        if count == last { return }
        last = count
        let types = (pb.types ?? []).map { $0.rawValue }
        let remote = types.contains(ClipboardWatcher.remoteType.rawValue)
        let secret = types.contains { ClipboardWatcher.secretTypes.contains($0) }
        let t0 = Date()
        let text = secret ? "" : pb.string(forType: .string)
        let ms = Int(Date().timeIntervalSince(t0) * 1000)
        let extra: [String: Any] = ["clip_counter": count, "read_ms": ms, "types": types.prefix(6).joined(separator: ","),
                                    "counter_after_read": pb.changeCount]
        let e = engine
        spawn { e?.clipboardChanged(text, secret: secret, source: remote ? "apple remote" : "this machine", extra: extra) }
    }

    func writeText(_ s: String) {
        DispatchQueue.main.async {
            self.pb.clearContents()
            self.pb.setString(s, forType: .string)
            self.last = self.pb.changeCount          // our own write is not a new copy
        }
    }
}
