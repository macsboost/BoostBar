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
        // 0.4.13: a picture copied in Notes, Pages, Word and the like comes with a plain-text version that is only
        // the object placeholder U+FFFC (or a line break). That was sent, and Word on Windows showed it as "?".
        // When the text is only placeholders and spaces, send the picture instead.
        if !secret, let t = text, ClipboardWatcher.onlyPlaceholders(t), let pic = placeholderPicture(types) {
            extra["read_ms"] = Int(Date().timeIntervalSince(t0) * 1000)
            extra["counter_after_read"] = pb.changeCount
            extra["note"] = "picture sent in place of its text placeholder" + (pic.note.map { ", \($0)" } ?? "")
            spawn { e?.clipboardImage(pic.data, mime: pic.mime, width: pic.w, height: pic.h, source: source, extra: extra) }
            return
        }
        // 0.4.14: files copied in Finder (or another app that copies files). Finder also puts the names on the
        // clipboard as text, so this comes before the text. Folders are left out for now.
        if !secret, !remote, types.contains(NSPasteboard.PasteboardType.fileURL.rawValue) {
            let urls = (pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
            if !urls.isEmpty {
                let limit = engine?.networkLimit ?? Limits.network
                extra["read_ms"] = Int(Date().timeIntervalSince(t0) * 1000)
                extra["counter_after_read"] = pb.changeCount
                spawn { ClipboardWatcher.readFiles(urls, limit: limit, source: source, extra: extra, engine: e) }
                return
            }
        }
        if text != nil || secret {
            extra["read_ms"] = Int(Date().timeIntervalSince(t0) * 1000)
            extra["counter_after_read"] = pb.changeCount
            spawn { e?.clipboardChanged(text, secret: secret, source: source, extra: extra) }
            return
        }
        // A photo copied in the iPhone's or iPad's Photos app arrives through Universal Clipboard as a file, not as
        // picture data (0.4.9 logged "no text or picture"). It is read off the main thread: the file may still be on
        // its way from the phone.
        if remote, let url = remotePictureFile() {
            let limit = engine?.networkLimit ?? Limits.network
            spawn {
                var x = extra
                let pic = ClipboardWatcher.pictureFile(url, limit: limit)
                x["read_ms"] = Int(Date().timeIntervalSince(t0) * 1000)
                guard let pic = pic else {
                    x["note"] = "a \(url.pathExtension.uppercased()) photo file from another device that could not be read"
                    e?.clipboardChanged(nil, source: source, extra: x)
                    return
                }
                if let n = pic.note { x["note"] = n }
                e?.clipboardImage(pic.data, mime: pic.mime, width: pic.w, height: pic.h, source: source, extra: x)
            }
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

    /// Reads copied files for sending, leaving out folders and anything unreadable.
    private static func readFiles(_ urls: [URL], limit: Int, source: String, extra: [String: Any], engine e: Engine?) {
        var x = extra, folders = 0, total = 0
        var keep: [(URL, Int)] = []
        for u in urls {
            let v = try? u.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
            if v?.isDirectory == true { folders += 1; continue }
            let size = v?.fileSize ?? 0
            keep.append((u, size)); total += size
        }
        if folders > 0 { x["note"] = "\(folders) \(folders == 1 ? "folder" : "folders") left out: folders aren't copied yet" }
        if total > limit {
            x["note"] = "files too big: \(human(Double(total))), more than the largest copy on the network (\(human(Double(limit))))"
            e?.clipboardChanged(nil, source: source, extra: x)
            return
        }
        var files: [FileEntry] = []
        for (u, _) in keep {
            guard let d = try? Data(contentsOf: u) else { continue }
            let mt = (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? Date()
            files.append(FileEntry(name: u.lastPathComponent, data: d, mtime: Int(mt.timeIntervalSince1970 * 1000)))
        }
        if files.isEmpty {
            if x["note"] == nil { x["note"] = "copied files could not be read" }
            e?.clipboardChanged(nil, source: source, extra: x)
            return
        }
        e?.clipboardFiles(files, source: source, extra: x)
    }

    static var receiveRoot: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("ClipBridge/Received", isDirectory: true)
    }

    /// Removes received files kept longer than `olderThan` seconds (0 at start: everything from before).
    static func cleanReceived(olderThan: TimeInterval) {
        let fm = FileManager.default
        guard let root = receiveRoot,
              let old = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey]) else { return }
        for o in old where o.lastPathComponent.hasPrefix("20") {
            let c = (try? o.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
            if Date().timeIntervalSince(c) >= olderThan { try? fm.removeItem(at: o) }
        }
    }

    /// Where received files wait to be pasted: ~/Library/Caches/ClipBridge/Received/<date time>/. Pasting in Finder
    /// copies them to wherever the user pastes. They are removed when the keep time runs out, like the copy itself.
    static func receiveFolder(keep: TimeInterval) -> URL? {
        let fm = FileManager.default
        guard let root = receiveRoot else { return nil }
        cleanReceived(olderThan: keep)
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        var dir = root.appendingPathComponent(f.string(from: Date()), isDirectory: true)
        var n = 2
        while fm.fileExists(atPath: dir.path) { dir = root.appendingPathComponent(f.string(from: Date()) + " \(n)", isDirectory: true); n += 1 }
        do { try fm.createDirectory(at: dir, withIntermediateDirectories: true) } catch { return nil }
        return dir
    }

    /// 0.4.14: keeps received files ready and puts them on the clipboard as files, so they paste wherever the user
    /// pastes in Finder. A single picture
    /// file goes on as a picture too, so apps that take pictures can paste it.
    func writeFiles(_ bundle: Data) {
        let keep = engine?.keepSeconds ?? TimeInterval(Limits.keepDefault)
        guard let files = unpackFiles(bundle), let dir = ClipboardWatcher.receiveFolder(keep: keep) else {
            engine?.log(["what": "failed", "kind": "files", "note": "could not save the received files for pasting"])
            return
        }
        let fm = FileManager.default
        var urls: [URL] = []
        for f in files {
            var u = dir.appendingPathComponent(f.name)
            var n = 2
            while fm.fileExists(atPath: u.path) {
                let ext = (f.name as NSString).pathExtension, base = (f.name as NSString).deletingPathExtension
                u = dir.appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)"); n += 1
            }
            guard (try? f.data.write(to: u)) != nil else { continue }
            if f.mtime > 0 { try? fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(f.mtime) / 1000)], ofItemAtPath: u.path) }
            urls.append(u)
        }
        guard !urls.isEmpty else { return }
        // 0.4.14: the files go when the keep time runs out, as the copy does
        DispatchQueue.global().asyncAfter(deadline: .now() + keep) {
            try? FileManager.default.removeItem(at: dir)
            self.engine?.log(["what": "files removed", "note": "received files no longer kept (after \(Int(keep)) s)"])
        }
        let pic: (Data, NSPasteboard.PasteboardType)? = {
            guard files.count == 1 else { return nil }
            let ext = urls[0].pathExtension.lowercased()
            if ext == "png" { return (files[0].data, ClipboardWatcher.png) }
            if ext == "jpg" || ext == "jpeg" { return (files[0].data, ClipboardWatcher.jpeg) }
            return nil
        }()
        DispatchQueue.main.async {
            if self.pb.changeCount != self.last { return }   // the user copied something we haven't read yet: theirs wins
            self.pb.clearContents()
            self.pb.writeObjects(urls.map { $0 as NSURL })
            if let p = pic, let item = self.pb.pasteboardItems?.first {
                item.setData(p.0, forType: p.1)
                if let tiff = NSImage(data: p.0)?.tiffRepresentation { item.setData(tiff, forType: .tiff) }
            }
            self.last = self.pb.changeCount
        }
    }

    fileprivate struct Picture { let data: Data; let mime: String; let w: Int; let h: Int; let note: String? }

    static let photoExtensions: Set<String> = ["jpg", "jpeg", "png", "heic", "heif", "tiff", "tif", "gif", "bmp"]

    /// True for text made only of object placeholders (U+FFFC), with spaces or line breaks around them. Pure white
    /// space counts too, so a picture copied with a line break isn't sent as the line break.
    static func onlyPlaceholders(_ t: String) -> Bool {
        t.unicodeScalars.allSatisfy { $0 == "\u{FFFC}" || CharacterSet.whitespacesAndNewlines.contains($0) }
    }

    /// The picture behind a text placeholder: picture data on the clipboard, else a picture file the copy lists
    /// (Notes lists one), else the first picture inside the rich text.
    private func placeholderPicture(_ types: [String]) -> Picture? {
        if let p = readPicture(types) { return p }
        let limit = engine?.networkLimit ?? Limits.network
        let urls = (pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        for u in urls where ClipboardWatcher.photoExtensions.contains(u.pathExtension.lowercased()) {
            if let p = ClipboardWatcher.pictureFile(u, limit: limit, wait: 0) { return p }
        }
        let rtfd = pb.data(forType: .rtfd) ?? pb.data(forType: NSPasteboard.PasteboardType("com.apple.flat-rtfd"))
        if let d = rtfd, let a = NSAttributedString(rtfd: d, documentAttributes: nil) {
            var found: Data?
            a.enumerateAttribute(.attachment, in: NSRange(location: 0, length: a.length)) { v, _, stop in
                guard let att = v as? NSTextAttachment else { return }
                if let c = att.fileWrapper?.regularFileContents, NSBitmapImageRep(data: c) != nil { found = c }
                else if let c = att.contents, NSBitmapImageRep(data: c) != nil { found = c }
                else if let img = att.image, let t = img.tiffRepresentation { found = t }
                if found != nil { stop.pointee = true }
            }
            if let raw = found { return ClipboardWatcher.pictureData(raw, limit: limit, note: "taken from the rich text") }
        }
        return nil
    }

    /// Picture bytes of any kind as PNG or JPEG: kept as they are when already one of those and small enough.
    fileprivate static func pictureData(_ raw: Data, limit: Int, note: String) -> Picture? {
        let (w, h) = pixelSize(raw)
        if raw.count <= limit, raw.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return Picture(data: raw, mime: "image/png", w: w, h: h, note: note) }
        if raw.count <= limit, raw.starts(with: [0xFF, 0xD8, 0xFF]) { return Picture(data: raw, mime: "image/jpeg", w: w, h: h, note: note) }
        guard let rep = NSBitmapImageRep(data: raw) else { return nil }
        if let p = rep.representation(using: .png, properties: [:]), p.count <= limit {
            return Picture(data: p, mime: "image/png", w: rep.pixelsWide, h: rep.pixelsHigh, note: note)
        }
        guard let j = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85]) else { return nil }
        return Picture(data: j, mime: "image/jpeg", w: rep.pixelsWide, h: rep.pixelsHigh, note: note + ", as JPEG")
    }

    /// The picture file a copy from another Apple device points to, if it holds one.
    private func remotePictureFile() -> URL? {
        guard let s = pb.string(forType: .fileURL), let u = URL(string: s), u.isFileURL,
              ClipboardWatcher.photoExtensions.contains(u.pathExtension.lowercased()) else { return nil }
        return u
    }

    /// Reads a photo file, waiting up to 10 s for it to arrive. A JPEG or PNG that needs no turning and fits is sent as
    /// it is; anything else (HEIC, a turned photo, one too big) is drawn upright and saved as JPEG, because the other
    /// systems would show a HEIC not at all and a turned photo on its side.
    private static func pictureFile(_ u: URL, limit: Int, wait: TimeInterval = 10) -> Picture? {
        var data: Data?
        let deadline = Date().addingTimeInterval(wait)
        while true {
            if let d = try? Data(contentsOf: u), !d.isEmpty { data = d; break }
            if Date() > deadline { break }
            Thread.sleep(forTimeInterval: 0.25)
        }
        guard let d = data, let src = CGImageSourceCreateWithData(d as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return nil }
        let ext = u.pathExtension.lowercased()
        let turned = intv(props[kCGImagePropertyOrientation]) > 1
        let w = intv(props[kCGImagePropertyPixelWidth]), h = intv(props[kCGImagePropertyPixelHeight])
        if ["tiff", "tif", "gif", "bmp"].contains(ext) { return pictureData(d, limit: limit, note: "picture file, \(ext.uppercased())") }
        if !turned, d.count <= limit, ext == "jpg" || ext == "jpeg" || ext == "png" {
            return Picture(data: d, mime: ext == "png" ? "image/png" : "image/jpeg", w: w, h: h, note: "photo file from another device")
        }
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceCreateThumbnailWithTransform: true,
                                     kCGImageSourceThumbnailMaxPixelSize: max(w, h, 1)]
        guard let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        let out = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dst, img, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        guard CGImageDestinationFinalize(dst) else { return nil }
        return Picture(data: out as Data, mime: "image/jpeg", w: img.width, h: img.height,
                       note: "photo file from another device, \(ext.uppercased())" + (turned ? " turned upright" : "") + ", sent as JPEG")
    }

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
