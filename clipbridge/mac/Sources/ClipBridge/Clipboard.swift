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
    static let gif = NSPasteboard.PasteboardType("com.compuserve.gif")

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
        // Files and folders copied in Finder (or another app that copies files). Finder also puts the names on the
        // clipboard as text, so this comes before the text. 0.4.15: folders too, big copies sent when pasted, and
        // files from an iPhone or another Mac (a photo from one still goes as a picture, below).
        if !secret, types.contains(NSPasteboard.PasteboardType.fileURL.rawValue), !(remote && remotePictureFile() != nil) {
            let urls = (pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
            if !urls.isEmpty {
                extra["read_ms"] = Int(Date().timeIntervalSince(t0) * 1000)
                extra["counter_after_read"] = pb.changeCount
                if remote {
                    if e?.recentlyHandledFile(urls[0].lastPathComponent) == true {
                        extra["note"] = "the same files ClipBridge already carried here: not sent again"
                        spawn { e?.clipboardChanged(nil, source: source, extra: extra) }
                        return
                    }
                    spawn {
                        ClipboardWatcher.waitForFiles(urls, upTo: 30)
                        e?.clipboardPaths(urls, source: source, extra: extra, eagerMax: Limits.eagerRemote)
                    }
                } else {
                    spawn { e?.clipboardPaths(urls, source: source, extra: extra) }
                }
                return
            }
        }
        if text != nil || secret {
            extra["read_ms"] = Int(Date().timeIntervalSince(t0) * 1000)
            extra["counter_after_read"] = pb.changeCount
            if !secret, let t = text {                  // 0.4.15: the copy's formatting goes along when it has any
                var html = pb.data(forType: .html)
                let rtf = pb.data(forType: .rtf)
                if let h = html, h.count >= 2 {
                    let b0 = h[h.startIndex], b1 = h[h.startIndex + 1]
                    if (b0 == 0xFF && b1 == 0xFE) || (b0 == 0xFE && b1 == 0xFF) {
                        html = String(data: h, encoding: .utf16).map { Data($0.utf8) }
                    }
                }
                if html != nil || rtf != nil {
                    spawn { e?.clipboardRich(t, html: html, rtf: rtf, source: source, extra: extra) }
                    return
                }
            }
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

    /// Waits until files from another Apple device have arrived (they exist and have stopped growing).
    private static func waitForFiles(_ urls: [URL], upTo secs: TimeInterval) {
        let fm = FileManager.default
        let deadline = Date().addingTimeInterval(secs)
        var before: [Int] = []
        while Date() < deadline {
            let sizes = urls.map { u -> Int in
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: u.path, isDirectory: &isDir) else { return -1 }
                return isDir.boolValue ? 1 : ((try? u.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            }
            if !sizes.contains(where: { $0 <= 0 }) && sizes == before { return }
            before = sizes
            Thread.sleep(forTimeInterval: 0.3)
        }
    }

    static var receiveRoot: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("ClipBridge/Received", isDirectory: true)
    }

    private static let busyLock = NSLock()
    private static var busy = Set<String>()         // receive folders still in use: each is removed by its own timer

    /// Removes received files left behind (at start: everything from before).
    static func cleanReceived(olderThan: TimeInterval) {
        let fm = FileManager.default
        guard let root = receiveRoot,
              let old = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey]) else { return }
        busyLock.lock(); let inUse = busy; busyLock.unlock()
        for o in old where o.lastPathComponent.hasPrefix("20") && !inUse.contains(o.lastPathComponent) {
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
        busyLock.lock(); busy.insert(dir.lastPathComponent); busyLock.unlock()
        return dir
    }

    /// The keep time ran out for received files: they are removed and, if the clipboard still holds them, emptied.
    fileprivate func expire(_ dir: URL, change: Int, keep: TimeInterval) {
        try? FileManager.default.removeItem(at: dir)
        ClipboardWatcher.busyLock.lock(); ClipboardWatcher.busy.remove(dir.lastPathComponent); ClipboardWatcher.busyLock.unlock()
        engine?.log(["what": "files removed", "note": "received files no longer kept (after \(Int(keep)) s)"])
        DispatchQueue.main.async {
            if change >= 0 && self.pb.changeCount == change {
                self.pb.clearContents()
                self.last = self.pb.changeCount
            }
        }
    }

    /// Keeps received files and folders ready and puts them on the clipboard as files, so they paste wherever the
    /// user pastes in Finder. A single picture file goes on as a picture too, so apps that take pictures can paste it.
    func writeFiles(_ bundle: Data) {
        let keep = engine?.keepSeconds ?? TimeInterval(Limits.keepDefault)
        guard let u = unpackBundle(bundle), let dir = ClipboardWatcher.receiveFolder(keep: keep) else {
            engine?.log(["what": "failed", "kind": "files", "note": "could not save the received files for pasting"])
            return
        }
        let fm = FileManager.default
        func place(_ rel: String) -> URL { rel.split(separator: "/").reduce(dir) { $0.appendingPathComponent(String($1)) } }
        for d in u.dirs { try? fm.createDirectory(at: place(d), withIntermediateDirectories: true) }
        for f in u.files {
            let at = place(f.name)
            try? fm.createDirectory(at: at.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard (try? f.data.write(to: at)) != nil else { continue }
            if f.mtime > 0 { try? fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(f.mtime) / 1000)], ofItemAtPath: at.path) }
        }
        let tops = topLevel(u.files.map { ManifestFile(name: $0.name, size: $0.data.count, mtime: $0.mtime) }, u.dirs)
        let urls = tops.map { dir.appendingPathComponent($0) }.filter { fm.fileExists(atPath: $0.path) }
        let pic: (Data, NSPasteboard.PasteboardType)? = {
            guard u.files.count == 1, u.dirs.isEmpty else { return nil }
            let ext = (u.files[0].name as NSString).pathExtension.lowercased()
            if ext == "png" { return (u.files[0].data, ClipboardWatcher.png) }
            if ext == "jpg" || ext == "jpeg" { return (u.files[0].data, ClipboardWatcher.jpeg) }
            return nil
        }()
        DispatchQueue.main.async {
            var change = -1
            if !urls.isEmpty && self.pb.changeCount == self.last {   // else the user copied something we haven't read yet: theirs wins
                self.pb.clearContents()
                self.pb.writeObjects(urls.map { $0 as NSURL })
                if let p = pic, let item = self.pb.pasteboardItems?.first {
                    item.setData(p.0, forType: p.1)
                    if let tiff = NSImage(data: p.0)?.tiffRepresentation { item.setData(tiff, forType: .tiff) }
                }
                self.last = self.pb.changeCount
                change = self.last
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + keep) { self.expire(dir, change: change, keep: keep) }
        }
    }

    /// 0.4.15: text with its formatting, for apps that paste formatted.
    func writeRich(_ r: RichText) {
        DispatchQueue.main.async {
            if self.pb.changeCount != self.last { return }   // the user copied something we haven't read yet: theirs wins
            let item = NSPasteboardItem()
            item.setString(r.text, forType: .string)
            if var h = r.html, !h.isEmpty {
                // HTML from Windows often names no character set; without one, Mac apps guess wrong for accents
                if String(decoding: h.prefix(2048), as: UTF8.self).range(of: "charset", options: .caseInsensitive) == nil {
                    h = Data("<meta charset=\"utf-8\">".utf8) + h
                }
                item.setData(h, forType: .html)
            }
            if let x = r.rtf, !x.isEmpty { item.setData(x, forType: .rtf) }
            self.pb.clearContents()
            self.pb.writeObjects([item])
            self.last = self.pb.changeCount
        }
    }

    private var promise: OfferPromise?              // the offer now on the clipboard, kept alive while it is

    /// 0.4.15: files another machine sends when pasted. They go on the clipboard as a promise: nothing is fetched
    /// until something asks for them (a paste in Finder), and then they are fetched and handed over.
    func writeOffer(_ meta: [String: Any], _ manifest: Data) {
        let keep = engine?.keepSeconds ?? TimeInterval(Limits.keepDefault)
        guard let man = parseManifest(manifest), let dir = ClipboardWatcher.receiveFolder(keep: keep) else {
            engine?.log(["what": "failed", "kind": "offer", "note": "could not get ready for the offered files"])
            return
        }
        let p = OfferPromise(meta: meta, manifest: manifest, dir: dir, keep: keep, watcher: self)
        DispatchQueue.main.async {
            guard self.pb.changeCount == self.last else { self.expire(dir, change: -1, keep: keep); return }
            var items: [NSPasteboardItem] = []
            for name in topLevel(man.files, man.dirs) {
                let item = NSPasteboardItem()
                item.setDataProvider(p, forTypes: [.fileURL])
                p.names[ObjectIdentifier(item)] = name
                items.append(item)
            }
            self.pb.clearContents()
            self.pb.writeObjects(items)
            self.last = self.pb.changeCount
            p.change = self.last
            self.promise = p
            DispatchQueue.main.asyncAfter(deadline: .now() + keep) {
                if p.state == 0 {                       // nobody pasted in time: the offer is over
                    p.state = 3
                    DispatchQueue.global().async { self.expire(dir, change: p.change, keep: keep) }
                }
            }
        }
    }

    /// Called when a promise's fetch has ended.
    fileprivate func offerFetched(_ p: OfferPromise, ok: Bool) {
        if ok {
            DispatchQueue.global().asyncAfter(deadline: .now() + p.keep) { self.expire(p.dir, change: p.change, keep: p.keep) }
        } else {
            DispatchQueue.global().async { self.expire(p.dir, change: p.change, keep: p.keep) }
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
        // 0.4.15: a GIF goes as it is, so a moving one keeps moving
        if types.contains(ClipboardWatcher.gif.rawValue), let d = pb.data(forType: ClipboardWatcher.gif), !d.isEmpty,
           d.count <= (engine?.networkLimit ?? Limits.network) {
            let size = ClipboardWatcher.pixelSize(d)
            return Picture(data: d, mime: "image/gif", w: size.0, h: size.1, note: nil)
        }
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
            item.setData(data, forType: mime == "image/png" ? ClipboardWatcher.png : mime == "image/gif" ? ClipboardWatcher.gif : ClipboardWatcher.jpeg)
            if let tiff = NSImage(data: data)?.tiffRepresentation { item.setData(tiff, forType: .tiff) }
            self.pb.clearContents()
            self.pb.writeObjects([item])
            self.last = self.pb.changeCount
        }
    }
}

/// Offered files on the clipboard: fetched from the machine that copied them the first time something asks.
final class OfferPromise: NSObject, NSPasteboardItemDataProvider {
    let meta: [String: Any], manifest: Data, dir: URL, keep: TimeInterval
    weak var watcher: ClipboardWatcher?
    var names: [ObjectIdentifier: String] = [:]
    var change = -1
    var state = 0                   // 0 not asked for yet, 1 fetching, 2 fetched, 3 failed or over

    init(meta: [String: Any], manifest: Data, dir: URL, keep: TimeInterval, watcher: ClipboardWatcher) {
        self.meta = meta; self.manifest = manifest; self.dir = dir; self.keep = keep; self.watcher = watcher
    }

    private func pump() {
        if !RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05)) { Thread.sleep(forTimeInterval: 0.02) }
    }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        if state == 0 {
            state = 1
            let e = watcher?.engine, meta = self.meta, manifest = self.manifest, dir = self.dir
            spawn {
                let ok = e?.fetchOffer(meta, manifest, into: dir).urls != nil
                self.watcher?.offerFetched(self, ok: ok)
                self.state = ok ? 2 : 3         // set by the fetching thread: every waiting request below sees it
            }
        }
        // The paste waits here. The run loop keeps turning so the menu bar shows the transfer; a second request that
        // arrives meanwhile waits in the same way, above this one, and both go on when the fetch ends.
        while state == 1 { pump() }
        guard state == 2, let name = names[ObjectIdentifier(item)] else { return }
        var isDir: ObjCBool = false
        let path = dir.appendingPathComponent(name).path
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else { return }
        item.setString(URL(fileURLWithPath: path, isDirectory: isDir.boolValue).absoluteString, forType: .fileURL)
    }
}
