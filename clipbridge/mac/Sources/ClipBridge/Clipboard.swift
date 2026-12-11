// The Mac clipboard: polls NSPasteboard's change counter and reports every change to the engine, with what the
// test log needs for the Apple Universal Clipboard questions (counter, types, whether macOS marks it as coming
// from another device, and how long the read took). Text wins when a copy offers both text and a picture.
import AppKit
import ImageIO

final class ClipboardWatcher: ClipboardWriter {
    weak var engine: Engine?
    private let pb = NSPasteboard.general
    private var last: Int
    private var timer: Timer?
    static let remoteType = NSPasteboard.PasteboardType("com.apple.is-remote-clipboard")
    static let secretTypes = ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", "com.agilebits.onepassword"]
    static let png = NSPasteboard.PasteboardType("public.png")
    static let jpeg = NSPasteboard.PasteboardType("public.jpeg")
    static let heic = NSPasteboard.PasteboardType("public.heic")

    init() { last = pb.changeCount }

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in self?.poll() }
    }

    private func poll() {
        let count = pb.changeCount
        if count == last { return }
        last = count
        engine?.localChangeStarted()
        let types = (pb.types ?? []).map { $0.rawValue }
        let remote = types.contains(ClipboardWatcher.remoteType.rawValue)
        let secret = types.contains { ClipboardWatcher.secretTypes.contains($0) }
        let source = remote ? "apple remote" : "this machine"
        let t0 = Date()
        let text = secret ? "" : pb.string(forType: .string)
        var extra: [String: Any] = ["clip_counter": count, "types": types.prefix(8).joined(separator: ",")]
        let e = engine
        if text != nil || secret {
            extra["read_ms"] = Int(Date().timeIntervalSince(t0) * 1000)
            extra["counter_after_read"] = pb.changeCount
            spawn { e?.clipboardChanged(text, secret: secret, source: source, extra: extra) }
            return
        }
        // No text: look for a picture. Reading it is what fetches it from the iPhone, so time it too.
        guard let pic = readPicture(types) else {
            extra["read_ms"] = Int(Date().timeIntervalSince(t0) * 1000)
            spawn { e?.clipboardChanged(nil, source: source, extra: extra) }
            return
        }
        extra["read_ms"] = Int(Date().timeIntervalSince(t0) * 1000)
        extra["counter_after_read"] = pb.changeCount
        if let n = pic.note { extra["note"] = n }
        spawn { e?.clipboardImage(pic.data, mime: pic.mime, width: pic.w, height: pic.h, source: source, extra: extra) }
    }

    private struct Picture { let data: Data; let mime: String; let w: Int; let h: Int; let note: String? }

    /// Takes the picture as it was copied when it is PNG or JPEG (the smaller if both), and converts anything
    /// else (TIFF, HEIC) to PNG, or to JPEG when the PNG would be too big to send on the network.
    private func readPicture(_ types: [String]) -> Picture? {
        var choices: [(Data, String)] = []
        if types.contains(ClipboardWatcher.jpeg.rawValue), let d = pb.data(forType: ClipboardWatcher.jpeg) { choices.append((d, "image/jpeg")) }
        if types.contains(ClipboardWatcher.png.rawValue), let d = pb.data(forType: ClipboardWatcher.png) { choices.append((d, "image/png")) }
        var note: String?
        if choices.isEmpty {
            let raw = (types.contains(ClipboardWatcher.heic.rawValue) ? pb.data(forType: ClipboardWatcher.heic) : nil)
                ?? pb.data(forType: .tiff)
            guard let r = raw, let rep = NSBitmapImageRep(data: r) else { return nil }
            if let p = rep.representation(using: .png, properties: [:]), p.count <= (engine?.networkLimit ?? Limits.network) {
                choices.append((p, "image/png"))
            } else if let j = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85]) {
                choices.append((j, "image/jpeg"))
            }
            note = "converted from \(types.contains(ClipboardWatcher.heic.rawValue) ? "HEIC" : "TIFF")"
        }
        guard var best = choices.min(by: { $0.0.count < $1.0.count }) else { return nil }
        if best.0.count > (engine?.networkLimit ?? Limits.network), let rep = NSBitmapImageRep(data: best.0),
           let j = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85]) {
            best = (j, "image/jpeg")
            note = "made smaller as JPEG"
        }
        let size = ClipboardWatcher.pixelSize(best.0)
        return Picture(data: best.0, mime: best.1, w: size.0, h: size.1, note: note)
    }

    static func pixelSize(_ d: Data) -> (Int, Int) {
        guard let src = CGImageSourceCreateWithData(d as CFData, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return (0, 0) }
        return (intv(p[kCGImagePropertyPixelWidth]), intv(p[kCGImagePropertyPixelHeight]))
    }

    func writeText(_ s: String) {
        DispatchQueue.main.async {
            if self.pb.changeCount != self.last { return }   // the user copied something we haven't read yet: theirs wins
            self.pb.clearContents()
            self.pb.setString(s, forType: .string)
            self.last = self.pb.changeCount          // our own write is not a new copy
        }
    }

    /// Puts the picture on the clipboard as it arrived (PNG or JPEG) and as TIFF, which every Mac app can paste.
    func writeImage(_ data: Data, mime: String) {
        DispatchQueue.main.async {
            if self.pb.changeCount != self.last { return }   // the user copied something we haven't read yet: theirs wins
            let item = NSPasteboardItem()
            item.setData(data, forType: mime == "image/png" ? ClipboardWatcher.png : ClipboardWatcher.jpeg)
            if let tiff = NSImage(data: data)?.tiffRepresentation { item.setData(tiff, forType: .tiff) }
            self.pb.clearContents()
            self.pb.writeObjects([item])
            self.last = self.pb.changeCount
        }
    }
}
