// The Mac clipboard: polls NSPasteboard's change counter and reports every change to the engine, with what the
// test log needs for the Apple Universal Clipboard questions (counter, types, whether macOS marks it as coming
// from another device, and how long the read took). Text wins when a copy offers both text and a picture.
import AppKit
import ImageIO

/// December 2026: notices when the main thread (which draws the bar and the hover) is held up for more than half a
/// second, and says for how long and what it was doing, through `report`. Code on the main thread names what it is
/// doing with `doing(_:)` and `done()`.
final class MainWatch {
    static let shared = MainWatch()
    private let lock = NSLock()
    private var activity = ""
    private var started = false
    private var sent: Date?                     // when the ping now waiting on the main thread was sent
    private var during = ""                     // what the main thread was doing while that ping waited
    var report: ((TimeInterval, String) -> Void)?

    func doing(_ what: String) { lock.lock(); activity = what; lock.unlock() }
    func done() { lock.lock(); activity = ""; lock.unlock() }

    func start() {
        lock.lock(); defer { lock.unlock() }
        guard !started else { return }
        started = true
        Thread.detachNewThread { [self] in
            while true {
                Thread.sleep(forTimeInterval: 0.25)
                lock.lock()
                if let t = sent {
                    // still waiting: remember what the main thread is doing once it has been held up a while
                    if during.isEmpty, Date().timeIntervalSince(t) > 0.4 { during = activity.isEmpty ? "something not named" : activity }
                    lock.unlock()
                    continue
                }
                let now = Date()
                sent = now
                during = ""
                lock.unlock()
                DispatchQueue.main.async { [self] in
                    let held = Date().timeIntervalSince(now)
                    lock.lock(); let what = during; sent = nil; lock.unlock()
                    if held > 0.5 { report?(held, what.isEmpty ? "something not named" : what) }
                }
            }
        }
    }
}

final class ClipboardWatcher: ClipboardWriter {
    weak var engine: Engine?
    private let pb: NSPasteboard
    private var last: Int
    private var timer: Timer?
    /// December 2026: the clipboard's contents are read here, never on the main thread. A copy from the iPhone or iPad
    /// is only a promise until it is read, and the read waits while macOS brings it from the phone (1.6 s for some
    /// formatted text in the Dec 20 log): on the main thread that froze the bar and the hover.
    private let reader = DispatchQueue(label: "com.macsboost.clipbridge.clipboard-read", qos: .userInitiated)
    static let remoteType = NSPasteboard.PasteboardType("com.apple.is-remote-clipboard")
    static let secretTypes = ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", "com.agilebits.onepassword"]
    static let png = NSPasteboard.PasteboardType("public.png")
    static let jpeg = NSPasteboard.PasteboardType("public.jpeg")
    static let heic = NSPasteboard.PasteboardType("public.heic")
    static let gif = NSPasteboard.PasteboardType("com.compuserve.gif")

    /// `pasteboard`: the general one, or a private one for the stall test (`ClipboardWatcher.stallTest`).
    init(pasteboard: NSPasteboard = .general) { pb = pasteboard; last = pasteboard.changeCount }

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in self?.poll() }
        MainWatch.shared.report = { [weak self] held, what in
            self?.engine?.log(["what": "main thread", "note": String(format: "held up %.1f s, while: %@", held, what)])
        }
        MainWatch.shared.start()
    }

    /// On the main thread: only the change counter and the list of types, which come without fetching anything.
    /// The contents are read on `reader`.
    private func poll() {
        let count = pb.changeCount
        if count == last { return }
        let was = glows
        last = count
        MainWatch.shared.doing("clipboard check")
        defer { MainWatch.shared.done() }
        let t0 = Date()
        engine?.localChangeStarted()
        let types = (pb.types ?? []).map { $0.rawValue }
        let remote = types.contains(ClipboardWatcher.remoteType.rawValue)
        // December 2026: a copy from the iPhone or iPad lights the paperclip at once, before its contents have arrived.
        appleCopy = remote ? count : -1
        // Dec 28, 2026: a change number alone doesn't put the green out. macOS and clipboard managers put the same copy
        // back under a new number, so what is there is looked at first (`saw`), and the green stays meanwhile.
        checking = was && !remote ? count : -1
        prior = was ? (mark, preview) : nil
        if remote || !was { mark = nil; preview = nil }
        arrived = Date()
        glowChanged(remote ? "a copy from another Apple device" : "something was copied here")
        let mainMs = Int(Date().timeIntervalSince(t0) * 1000)
        reader.async { [weak self] in self?.read(count, types: types, remote: remote, mainMs: mainMs) }
    }

    /// On `reader`: reads a change's contents and hands them to the engine, exactly once per change (the engine
    /// counts the changes it was told of in `poll`). read_ms is how long the read took, main_ms how long `poll` held
    /// the main thread.
    private func read(_ count: Int, types: [String], remote: Bool, mainMs: Int) {
        let secret = types.contains { ClipboardWatcher.secretTypes.contains($0) }
        var told = false
        // (December 2026: something copied here is previewed too, once it was sent: `made`. Not files, for now.)
        func see(_ m: CopyMark?, _ p: @autoclosure () -> CopyPreview?) {
            told = true
            var mine: CopyPreview?
            if !remote, case .text? = m { mine = p() }
            saw(count, m, remote: remote, remote ? p() : nil)
            if !remote { made(count, mine) }
        }
        func seePicture(_ d: Data, _ w: Int, _ h: Int) {
            guard let p = CopyPreview.picture(d, width: w, height: h, who: ""), case .picture(let t, let x, let y) = p.body else { return }
            if remote || wants(count) { told = true; saw(count, .picture(t, x, y), remote: remote, remote ? p : nil) }
            if !remote { made(count, p) }
        }
        defer { if !told { saw(count, nil, remote: remote, nil) } }
        let source = remote ? "apple remote" : "this machine"
        let e = engine
        var extra: [String: Any] = ["clip_counter": count, "types": types.prefix(8).joined(separator: ","), "main_ms": mainMs]
        guard pb.changeCount == count else {
            extra["note"] = "replaced by a newer copy before it was read"
            spawn { e?.clipboardChanged(nil, source: source, extra: extra) }
            return
        }
        if let tag = types.first(where: { $0.hasPrefix(ClipboardWatcher.tagPrefix) }),
           e?.clipboardTagged(String(tag.dropFirst(ClipboardWatcher.tagPrefix.count))) == true {
            told = true
            sameAgain(count, remote: remote)
            return
        }
        let t0 = Date()
        let text = secret ? "" : pb.string(forType: .string)
        // 0.4.13: a picture copied in Notes, Pages, Word and the like comes with a plain-text version that is only
        // the object placeholder U+FFFC (or a line break). That was sent, and Word on Windows showed it as "?".
        // When the text is only placeholders and spaces, send the picture instead.
        if !secret, let t = text, ClipboardWatcher.onlyPlaceholders(t), let pic = placeholderPicture(types) {
            extra["read_ms"] = Int(Date().timeIntervalSince(t0) * 1000)
            extra["counter_after_read"] = pb.changeCount
            extra["note"] = "picture sent in place of its text placeholder" + (pic.note.map { ", \($0)" } ?? "")
            seePicture(pic.data, pic.w, pic.h)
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
                see(.names(urls.map { $0.lastPathComponent }), remote ? ClipboardWatcher.filesPreview(urls) : nil)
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
            if !secret, let t = text { see(.text(t), CopyPreview(.text(TextFacts(t)), who: "")) }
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
        // picture data (0.4.9 logged "no text or picture"). It is read on its own thread: the file may still be on
        // its way from the phone.
        if remote, let url = remotePictureFile() {
            let limit = Limits.networkMax
            told = true
            // The address as the clipboard hands it to readers (a paste gets it this way), as well as the plain string.
            let handed = (pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL])?.first
            spawn { [weak self] in
                var x = extra
                var tries: [String] = []
                var pic = ClipboardWatcher.remotePhoto(handed ?? url, limit: limit, tries: &tries)
                if pic == nil { pic = self?.clipboardPicture(count, limit: limit, tries: &tries) }
                x["read_ms"] = Int(Date().timeIntervalSince(t0) * 1000)
                x["tries"] = tries.joined(separator: "; ")
                x["folder"] = ClipboardWatcher.shortFolder(url)
                guard let pic = pic else {
                    let refused = tries.contains { $0.contains("not allowed") }
                    x["note"] = "a \(url.pathExtension.uppercased()) photo file from another device that could not be read"
                        + (refused ? ": macOS did not allow it (Full Disk Access for BoostBar lets it read these)" : "")
                    self?.saw(count, nil, remote: true, CopyPreview(.note("Photo from another Apple device. Paste to see it."), who: ""))
                    e?.clipboardChanged(nil, source: source, extra: x)
                    return
                }
                if let n = pic.note { x["note"] = n }
                if let p = CopyPreview.picture(pic.data, width: pic.w, height: pic.h, who: ""), case .picture(let t, let w, let h) = p.body {
                    self?.saw(count, .picture(t, w, h), remote: true, p)
                } else { self?.saw(count, nil, remote: true, nil) }
                e?.clipboardImage(pic.data, mime: pic.mime, width: pic.w, height: pic.h, source: source, extra: x)
            }
            return
        }
        // December 2026: several pictures copied together (several photos in Photos) go as files, all of them; the
        // clipboard's picture types read only the first.
        if let items = pb.pasteboardItems, items.count > 1 {
            let pics = items.compactMap { ClipboardWatcher.itemPicture($0) }
            if pics.count > 1 {
                extra["read_ms"] = Int(Date().timeIntervalSince(t0) * 1000)
                extra["counter_after_read"] = pb.changeCount
                see(nil, {
                    let p = CopyPreview(.files(FileFacts(pics.enumerated().map { ("Picture \($0.offset + 1)" + ($0.element.1 == "image/png" ? ".png" : ".jpg"), $0.element.0.count, 0) }, dirs: [])), who: "")
                    p.image = CopyPreview.thumb(pics[0].0)
                    return p
                }())
                spawn { e?.clipboardPictures(pics, source: source, extra: extra) }
                return
            }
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
        if !secret { seePicture(pic.data, pic.w, pic.h) }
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
            MainWatch.shared.doing("clipboard write"); defer { MainWatch.shared.done() }
            if change >= 0 && self.pb.changeCount == change {
                self.pb.clearContents()
                self.last = self.pb.changeCount
                self.glowChanged("the received files are no longer kept")
            }
        }
    }

    /// Keeps received files and folders ready under their exact names (a .zip for any the disk refuses) and puts them
    /// on the clipboard as files, so they paste wherever the user pastes in Finder. A single picture file goes on as a
    /// picture too, so apps that take pictures can paste it.
    func writeFiles(_ bundle: Data) {
        let keep = engine?.keepSeconds ?? TimeInterval(Limits.keepDefault)
        guard let u = unpackBundle(bundle), let dir = ClipboardWatcher.receiveFolder(keep: keep) else {
            engine?.log(["what": "failed", "kind": "files", "note": "could not save the received files for pasting"])
            return
        }
        let placed = placeBundle(dir, u.files, u.dirs)
        if !placed.zipped.isEmpty {
            engine?.log(["what": "note", "note": "kept in a .zip (the disk refused the name): "
                         + placed.zipped.map { "\($0.0) -> \($0.1.lastPathComponent)" }.joined(separator: "; ")])
        }
        let urls = placed.tops
        let pic: (Data, NSPasteboard.PasteboardType)? = {
            guard u.files.count == 1, u.dirs.isEmpty, placed.zipped.isEmpty else { return nil }
            let ext = (u.files[0].name as NSString).pathExtension.lowercased()
            if ext == "png" { return (u.files[0].data, ClipboardWatcher.png) }
            if ext == "jpg" || ext == "jpeg" { return (u.files[0].data, ClipboardWatcher.jpeg) }
            return nil
        }()
        let size = u.files.reduce(0) { $0 + $1.data.count }
        let folders = Set(u.dirs.filter { !$0.contains("/") })
        let info = PasteInfo(from: from, title: ClipboardWatcher.filesTitle(urls.map { $0.lastPathComponent }, files: u.files.count,
                                                                                size: size, folders: folders), detail: nil,
                             thumb: pic.flatMap { NSImage(data: $0.0) })
        var items: [[NSPasteboard.PasteboardType: () -> Data?]] = urls.map { u in [.fileURL: { Data(u.absoluteString.utf8) }] }
        if let p = pic, !items.isEmpty {
            items[0][p.1] = { p.0 }
            items[0][.tiff] = { NSImage(data: p.0)?.tiffRepresentation }
        }
        let facts = FileFacts(u.files.map { ($0.name, $0.data.count, $0.mtime) }, dirs: u.dirs)
        let p = CopyPreview(.files(facts), who: from)
        if let i = facts.firstPicture { p.image = CopyPreview.thumb(u.files[i].data) }
        promise(items, info, .names(urls.map { $0.lastPathComponent }), p) { change in
            DispatchQueue.global().asyncAfter(deadline: .now() + keep) { self.expire(dir, change: change, keep: keep) }
        }
    }

    private var promise: OfferPromise?              // the offer now on the clipboard, kept alive while it is

    /// 0.4.15: files another machine sends when pasted. They go on the clipboard as a promise: nothing is fetched
    /// until something asks for them (a paste in Finder), and then they are fetched and handed over.
    func writeOffer(_ meta: [String: Any], _ manifest: Data) {
        let keep = Limits.offerWindow                  // 0.4.16: big copies can be pasted for 15 minutes
        guard let man = parseManifest(manifest), let dir = ClipboardWatcher.receiveFolder(keep: keep) else {
            engine?.log(["what": "failed", "kind": "offer", "note": "could not get ready for the offered files"])
            return
        }
        let p = OfferPromise(meta: meta, manifest: manifest, dir: dir, keep: keep, watcher: self)
        let size = man.files.reduce(0) { $0 + $1.size }
        let folders = Set(man.dirs.filter { !$0.contains("/") })
        p.info = PasteInfo(from: from, title: ClipboardWatcher.filesTitle(topLevel(man.files, man.dirs), files: man.files.count,
                                                                           size: size, folders: folders), detail: nil)
        let look = CopyPreview(.files(FileFacts(man.files.map { ($0.name, $0.size, $0.mtime) }, dirs: man.dirs)), who: from)
        look.here = false; look.origin = strv(meta["origin"]); look.meta = meta; look.manifest = manifest
        let names = CopyMark.names(topLevel(man.files, man.dirs))
        p.preview = look
        let local = engine?.appleLocal(meta) ?? false
        DispatchQueue.main.async {
            MainWatch.shared.doing("clipboard write"); defer { MainWatch.shared.done() }
            self.incoming = (names, look, Date())
            guard self.pb.changeCount == self.last else {
                self.engine?.notWritten("the clipboard changed here at the same moment, so the files from \(p.info.from) were not put on it")
                self.expire(dir, change: -1, keep: keep); return
            }
            var items: [NSPasteboardItem] = []
            for name in topLevel(man.files, man.dirs) {
                let item = NSPasteboardItem()
                item.setDataProvider(p, forTypes: [.fileURL])
                p.names[ObjectIdentifier(item)] = name
                items.append(item)
            }
            self.emptyFor(local)
            self.pb.writeObjects(items)
            self.last = self.pb.changeCount
            self.ours = self.last
            self.holds(names, look, "files from \(p.info.from)")
            p.change = self.last
            p.writtenAt = Date()
            self.promise = p
            self.onPaste?(p.info)                   // 0.4.20: what arrived; nothing moves until something asks
            DispatchQueue.main.asyncAfter(deadline: .now() + keep) {
                if p.state == 0 {                       // nobody pasted in time: the offer is over
                    p.state = 3
                    DispatchQueue.global().async { self.expire(dir, change: p.change, keep: keep) }
                }
            }
        }
    }

    /// Called when a promise's fetch has ended. The files (or, after a failure, the part that arrived, which is used
    /// again if the same files are copied again) are kept for 15 minutes.
    fileprivate func offerFetched(_ p: OfferPromise, ok: Bool) {
        if ok { settleOffer(p) } else { clearIfOurs(p) }
        DispatchQueue.global().asyncAfter(deadline: .now() + Limits.offerWindow) { self.expire(p.dir, change: p.change, keep: Limits.offerWindow) }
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
        let limit = Limits.networkMax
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
        guard let d = readFile(u, wait: wait).data else { return nil }
        return decodePhoto(d, ext: u.pathExtension.lowercased(), limit: limit)
    }

    /// December 2026: a photo copied on the iPhone or iPad, read in the ways that can work, each noted in `tries`:
    /// the file with the access the clipboard hands over (what a paste gets), waiting up to 30 s while it arrives,
    /// then a coordinated read. macOS refuses BoostBar a plain read of these files without Full Disk Access.
    fileprivate static func remotePhoto(_ u: URL, limit: Int, tries: inout [String]) -> Picture? {
        let ext = u.pathExtension.lowercased()
        let scoped = u.startAccessingSecurityScopedResource()
        defer { if scoped { u.stopAccessingSecurityScopedResource() } }
        for (how, coordinated, wait) in [("read", false, 30.0), ("coordinated read", true, 3.0)] {
            let t = Date()
            let r = readFile(u, wait: wait, coordinated: coordinated)
            let secs = String(format: "%.1f s", Date().timeIntervalSince(t))
            guard let d = r.data else { tries.append("\(how)\(scoped ? " (with access)" : ""): \(r.why), \(secs)"); continue }
            if let p = decodePhoto(d, ext: ext, limit: limit) { tries.append("\(how): ok, \(d.count) bytes, \(secs)"); return p }
            tries.append("\(how): \(d.count) bytes that are not a picture (starts \(d.prefix(8).map { String(format: "%02x", $0) }.joined())), \(secs)")
            return nil
        }
        return nil
    }

    /// The last way: the picture asked of the clipboard itself (macOS fetches it for the asker, as for a paste).
    /// Only while the clipboard still holds this copy.
    fileprivate func clipboardPicture(_ count: Int, limit: Int, tries: inout [String]) -> Picture? {
        let t = Date()
        var raw: Data?
        var why = "the clipboard changed meanwhile"
        // December 2026: read here, not on the main thread (it waits while macOS brings the picture from the phone)
        if pb.changeCount == count {
            if let d = pb.data(forType: .tiff) ?? pb.data(forType: ClipboardWatcher.png) ?? pb.data(forType: ClipboardWatcher.jpeg) {
                raw = d
            } else if let img = NSImage(pasteboard: pb), let d = img.tiffRepresentation {
                raw = d
            } else { why = "the clipboard gave no picture" }
        }
        let secs = String(format: "%.1f s", Date().timeIntervalSince(t))
        guard let r = raw, let p = ClipboardWatcher.pictureData(r, limit: limit, note: "photo from another device, through the clipboard") else {
            tries.append("asked the clipboard: \(why), \(secs)")
            return nil
        }
        tries.append("asked the clipboard: ok, \(secs)")
        return p
    }

    /// A file's bytes, waiting up to `wait` seconds while it arrives; when it can't be read, why. A refusal stops the
    /// wait at once: waiting won't change it.
    private static func readFile(_ u: URL, wait: TimeInterval, coordinated: Bool = false) -> (data: Data?, why: String) {
        let deadline = Date().addingTimeInterval(wait)
        var why = "not there"
        while true {
            do {
                var d = Data()
                if coordinated {
                    var cerr: NSError?
                    var inner: Error?
                    NSFileCoordinator().coordinate(readingItemAt: u, options: .withoutChanges, error: &cerr) { at in
                        do { d = try Data(contentsOf: at) } catch { inner = error }
                    }
                    if let e = cerr ?? (inner as NSError?) { throw e }
                } else {
                    d = try Data(contentsOf: u)
                }
                if !d.isEmpty { return (d, "") }
                why = "empty"
            } catch {
                let n = error as NSError
                let under = n.userInfo[NSUnderlyingErrorKey] as? NSError
                let posix = n.domain == NSPOSIXErrorDomain ? n.code : (under?.domain == NSPOSIXErrorDomain ? under!.code : 0)
                if n.code == NSFileReadNoPermissionError || posix == Int(EPERM) || posix == Int(EACCES) {
                    return (nil, "not allowed (\(n.domain) \(n.code)\(posix != 0 ? ", errno \(posix)" : ""))")
                }
                why = FileManager.default.fileExists(atPath: u.path) ? "\(n.domain) \(n.code): \(n.localizedDescription)" : "not there"
            }
            if Date() > deadline { return (nil, why + " after \(Int(wait)) s") }
            Thread.sleep(forTimeInterval: 0.25)
        }
    }

    /// The folder a file is in, for the log, with the home folder shortened to ~ (no file name).
    fileprivate static func shortFolder(_ u: URL) -> String {
        let dir = u.deletingLastPathComponent().path
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return dir.hasPrefix(home) ? "~" + dir.dropFirst(home.count) : dir
    }

    /// Photo bytes to what is sent: as they are when a JPEG or PNG that needs no turning and fits; otherwise drawn
    /// upright and saved as JPEG.
    private static func decodePhoto(_ d: Data, ext: String, limit: Int) -> Picture? {
        guard let src = CGImageSourceCreateWithData(d as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return nil }
        let turned = intv(props[kCGImagePropertyOrientation]) > 1
        let w = intv(props[kCGImagePropertyPixelWidth]), h = intv(props[kCGImagePropertyPixelHeight])
        if ["tiff", "tif", "gif", "bmp"].contains(ext) { return pictureData(d, limit: limit, note: "picture file, \(ext.uppercased())") }
        // December 2026 (0.5.4): a HEIC photo goes as it is. A machine that can't open it gets it as a file.
        if d.count <= limit, ext == "heic" || ext == "heif" {
            let side = intv(props[kCGImagePropertyOrientation]) >= 5
            return Picture(data: d, mime: "image/heic", w: side ? h : w, h: side ? w : h, note: "photo file from another device, HEIC, as it is")
        }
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
           d.count <= Limits.networkMax {
            let size = ClipboardWatcher.pixelSize(d)
            return Picture(data: d, mime: "image/gif", w: size.0, h: size.1, note: nil)
        }
        // December 2026 (0.5.4): a HEIC goes as it is too
        if types.contains(ClipboardWatcher.heic.rawValue), let d = pb.data(forType: ClipboardWatcher.heic), !d.isEmpty, d.count <= Limits.networkMax {
            let size = ClipboardWatcher.pixelSize(d)
            if size.0 > 0 { return Picture(data: d, mime: "image/heic", w: size.0, h: size.1, note: nil) }
        }
        var choices: [(Data, String)] = []
        if types.contains(ClipboardWatcher.jpeg.rawValue), let d = pb.data(forType: ClipboardWatcher.jpeg) { choices.append((d, "image/jpeg")) }
        if types.contains(ClipboardWatcher.png.rawValue), let d = pb.data(forType: ClipboardWatcher.png) { choices.append((d, "image/png")) }
        var note: String?
        if choices.isEmpty {
            let raw = (types.contains(ClipboardWatcher.heic.rawValue) ? pb.data(forType: ClipboardWatcher.heic) : nil)
                ?? pb.data(forType: .tiff)
            guard let r = raw, let rep = NSBitmapImageRep(data: r) else { return nil }
            if let p = rep.representation(using: .png, properties: [:]), p.count <= Limits.networkMax {
                choices.append((p, "image/png"))
            } else if let j = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85]) {
                choices.append((j, "image/jpeg"))
            }
            note = "converted from \(types.contains(ClipboardWatcher.heic.rawValue) ? "HEIC" : "TIFF")"
        }
        guard var best = choices.min(by: { $0.0.count < $1.0.count }) else { return nil }
        if best.0.count > Limits.networkMax, let rep = NSBitmapImageRep(data: best.0),
           let j = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85]) {
            best = (j, "image/jpeg")
            note = "made smaller as JPEG"
        }
        let size = ClipboardWatcher.pixelSize(best.0)
        return Picture(data: best.0, mime: best.1, w: size.0, h: size.1, note: note)
    }

    /// One item's picture, as PNG, JPEG or GIF (anything else as PNG); nil if it holds none.
    static func itemPicture(_ item: NSPasteboardItem) -> (Data, String)? {
        if let d = item.data(forType: gif), !d.isEmpty { return (d, "image/gif") }
        if let d = item.data(forType: png), !d.isEmpty { return (d, "image/png") }
        if let d = item.data(forType: jpeg), !d.isEmpty { return (d, "image/jpeg") }
        guard let raw = item.data(forType: heic) ?? item.data(forType: .tiff), let rep = NSBitmapImageRep(data: raw),
              let p = rep.representation(using: .png, properties: [:]) else { return nil }
        return (p, "image/png")
    }

    static func pixelSize(_ d: Data) -> (Int, Int) {
        guard let src = CGImageSourceCreateWithData(d as CFData, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return (0, 0) }
        return (intv(p[kCGImagePropertyPixelWidth]), intv(p[kCGImagePropertyPixelHeight]))
    }

    // MARK: 0.4.18: copies go on the clipboard as promises, so ClipBridge sees the paste (the first app to ask)

    /// What the notice says about the copy now on the clipboard; set by the engine just before it writes.
    private var writing: (from: String, meta: [String: Any])?
    private var current: PasteSource?              // the copy now on the clipboard, kept alive while it is
    private var ours = -1                           // the clipboard's change count when ClipBridge last put a copy there

    /// 0.4.18: whether the clipboard still holds a copy ClipBridge brought from another machine (the paperclip glows).
    var holdsRemote: Bool { ours >= 0 && last == ours }

    /// December 2026: the clipboard's change count when it took a copy from another Apple device (Universal Clipboard).
    private var appleCopy = -1
    /// Whether the clipboard still holds a copy from the iPhone, iPad or another Mac through Apple's own clipboard.
    var holdsAppleCopy: Bool { appleCopy >= 0 && last == appleCopy }
    /// The paperclip glows for a copy from another machine, whichever way it came: ClipBridge or Apple's clipboard. Goes
    /// by the last change looked at (`poll`, every 0.3 s), so a change not looked at yet doesn't blink it.
    var glows: Bool { holdsRemote || holdsAppleCopy || (checking >= 0 && last == checking) }

    // MARK: Dec 28, 2026: what the green copy is, and its preview (all on the main thread)

    private var checking = -1                       // a change being compared with the copy that was green
    private var mark: CopyMark?                     // what the green copy is
    private var preview: CopyPreview?
    private var prior: (CopyMark?, CopyPreview?)?   // the green copy before the change now being read
    private var incoming: (CopyMark, CopyPreview?, Date)?      // the last copy ClipBridge brought, written or not
    private var arrived = Date.distantPast
    private var saidGlow = false

    /// The preview the hover shows: for 2 minutes after a copy from another machine arrived, while it is still there.
    var shownPreview: CopyPreview? {
        if glows, let p = preview, Date().timeIntervalSince(p.at) < CopyPreview.seconds {
            if p.apple && p.who.isEmpty { p.who = strv(engine?.store.get("univ_name")).trimmingCharacters(in: .whitespaces) }
            return p
        }
        // December 2026: a copy made here is shown too, once it was sent, with where it went. (The paperclip stays white.)
        if let s = sentPreview, last == sentCount, Date().timeIntervalSince(s.at) < CopyPreview.seconds,
           let lc = engine?.lastCopy, lc.direction == "sent", !lc.peers.isEmpty, lc.at >= s.at.timeIntervalSince1970 - 1 {
            s.sent = "Sent \u{00B7} " + (lc.peers.count == 1 ? (engine?.nameOf(lc.peers[0]) ?? "1 machine") : "\(lc.peers.count) machines")
            return s
        }
        return nil
    }

    private var sentPreview: CopyPreview?
    private var sentCount = -1
    /// Something copied here was read (any thread): its preview, for when the engine says it was sent. nil: nothing to show.
    private func made(_ count: Int, _ p: CopyPreview?) {
        DispatchQueue.main.async { [self] in
            guard last == count else { return }
            sentPreview = p
            sentCount = count
            p?.at = Date()
        }
    }

    /// One log line each time the green goes on or off, with the reason.
    private func glowChanged(_ why: String) {
        guard glows != saidGlow else { return }
        saidGlow = glows
        engine?.log(["what": saidGlow ? "green on" : "green off", "note": why])
    }

    /// Whether a change made here is worth comparing with a copy from another machine (it costs a small picture).
    private func wants(_ count: Int) -> Bool { DispatchQueue.main.sync { checking == count || incoming.map { Date().timeIntervalSince($0.2) < 120 } ?? false } }

    /// A change has been read (any thread): what it is, and for a copy from another Apple device its preview.
    private func saw(_ count: Int, _ m: CopyMark?, remote: Bool, _ p: CopyPreview?) {
        DispatchQueue.main.async { [self] in
            guard last == count else { return }
            if remote {
                // the same copy ClipBridge had already put here: the tag keeps the first way
                if let m, let was = prior, m.same(was.0), let old = was.1 { mark = m; preview = old; return }
                p?.apple = true
                if let m, let i = incoming, Date().timeIntervalSince(i.2) < 120, m.same(i.0) { p?.who = i.1?.who ?? "" }
                mark = m; preview = p
                return
            }
            if checking == count {
                checking = -1
                if let m, m.same(mark) { ours = count; return }        // the same copy under a new number
                mark = nil; preview = nil
                glowChanged("something else was copied here")
            } else if let m, let i = incoming, Date().timeIntervalSince(i.2) < 120, m.same(i.0) {
                ours = count; mark = i.0; preview = i.1                 // another machine's copy, put here by something else first
                glowChanged("the copy \(i.1?.who ?? "another machine") made is on the clipboard")
            }
        }
    }

    static let tagPrefix = "com.macsboost.clipbridge.copy."

    /// December 2026: empties the clipboard for a copy from the group. `local`: for this Mac only, so that Apple's own
    /// clipboard doesn't carry it on to the other Apple devices (PROTOCOL.md section 9a).
    private func emptyFor(_ local: Bool) {
        if local { _ = pb.prepareForNewContents(with: .currentHostOnly) } else { _ = pb.clearContents() }
    }

    /// The engine: the copy on the clipboard was made again on its machine, so its 2 minutes start afresh.
    func again() { DispatchQueue.main.async { self.preview?.at = Date(); self.sentPreview?.at = Date() } }

    /// A change that is a copy this group already has, carried here by another system: what was shown stays.
    private func sameAgain(_ count: Int, remote: Bool) {
        DispatchQueue.main.async { [self] in
            guard last == count, let was = prior else { return }
            mark = was.0; preview = was.1
            if !remote { ours = count }
            checking = -1
        }
    }

    /// The engine: the copy now on the clipboard was made on that machine (it came by Apple's clipboard, and ClipBridge
    /// brought it too or had been told of it). Lights the green when macOS hadn't marked the copy, and gives the name.
    func cameFrom(_ name: String) {
        DispatchQueue.main.async { [self] in
            guard Date().timeIntervalSince(arrived) < 15 else { return }
            if !glows { appleCopy = last; glowChanged("\(name) made this copy") }
            if let p = preview, p.apple { p.who = name }
        }
    }

    /// Files from another Apple device, or fetched ones.
    private static func filesPreview(_ urls: [URL]) -> CopyPreview {
        let w = walkPaths(urls)
        let p = CopyPreview(.files(FileFacts(w.files.map { ($0.name, $0.size, $0.mtime) }, dirs: w.dirs)), who: "")
        if let u = w.files.first(where: { FileKinds.isPicture($0.name) })?.url { p.image = CopyPreview.thumb(u) }
        return p
    }

    /// The hover is open on files that are sent when pasted: the first picture among them, if it is small, is fetched
    /// so it can be shown. A paste afterwards uses it again rather than fetching it twice.
    func wantFirstPicture() {
        guard let p = shownPreview, !p.here, !p.asked, p.image == nil, case .files(let f) = p.body, let i = f.firstPicture, let e = engine,
              let man = parseManifest(p.manifest), i < man.files.count, man.files[i].size < 10 * 1048576, e.hasSession(p.origin, kind: "network") else { return }
        p.asked = true
        spawn {
            guard let dir = ClipboardWatcher.receiveFolder(keep: Limits.offerWindow) else { return }
            if e.fetchOffer(p.meta, p.manifest, into: dir, only: i).urls != nil {
                let u = man.files[i].name.split(separator: "/").reduce(dir) { $0.appendingPathComponent(String($1)) }
                let img = CopyPreview.thumb(u)
                DispatchQueue.main.async { p.image = img }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + Limits.offerWindow) { self.expire(dir, change: -1, keep: Limits.offerWindow) }
        }
    }

    /// The app in front when the clipboard was asked for data, for the log.
    static func frontApp() -> String { NSWorkspace.shared.frontmostApplication?.localizedName ?? "unknown" }

    /// 0.4.20: the notice shows when a copy arrives (and when a big transfer starts), set by the shell.
    var onPaste: ((PasteInfo) -> Void)?             // set by the shell: shows the paste notice

    func willWrite(_ meta: [String: Any], from: String) { writing = (from, meta) }

    private var from: String { writing?.from ?? "another machine" }

    private func textInfo(_ kind: String, _ text: String) -> PasteInfo {
        let n = text.count
        var detail: String?
        if engine?.showContent == true {             // the first line, only when the log may show content too
            let line = text.split(whereSeparator: \.isNewline).first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
            if !line.isEmpty { detail = line.count > 80 ? String(line.prefix(79)) + "\u{2026}" : line }
        }
        return PasteInfo(from: from, title: "\(kind), \(n.formatted()) \(n == 1 ? "character" : "characters")", detail: detail)
    }

    /// Puts items on the clipboard whose data is handed over when an app asks for it: the paste.
    private func promise(_ items: [[NSPasteboard.PasteboardType: () -> Data?]], _ info: PasteInfo, _ mark: CopyMark?, _ preview: CopyPreview?,
                         done: ((Int) -> Void)? = nil) {
        preview?.origin = strv(writing?.meta["origin"])
        let local = engine?.appleLocal(writing?.meta ?? [:]) ?? false, tag = strv(writing?.meta["id"])
        DispatchQueue.main.async {
            MainWatch.shared.doing("clipboard write"); defer { MainWatch.shared.done() }
            var items = items
            // December 2026: the copy carries its id as a type of its own, so that a machine another system's sync takes
            // it to can tell which copy it is without fetching it (PROTOCOL.md section 9a)
            if !tag.isEmpty && !items.isEmpty { items[0][NSPasteboard.PasteboardType(ClipboardWatcher.tagPrefix + tag)] = { Data(tag.utf8) } }
            if let m = mark { self.incoming = (m, preview, Date()) }
            // the user copied something we haven't read yet: theirs wins (done gets -1: nothing of ours to clear later)
            if self.pb.changeCount != self.last || items.isEmpty {
                self.engine?.notWritten("the clipboard changed here at the same moment, so the copy from \(info.from) was not put on it")
                done?(-1); return
            }
            let src = PasteSource(info: info, watcher: self)
            let objs: [NSPasteboardItem] = items.map { types in
                let it = NSPasteboardItem()
                it.setDataProvider(src, forTypes: Array(types.keys))
                src.data[ObjectIdentifier(it)] = types
                return it
            }
            self.emptyFor(local)
            self.pb.writeObjects(objs)
            self.last = self.pb.changeCount
            self.ours = self.last
            self.holds(mark, preview, "a copy from \(info.from)")
            src.writtenAt = Date()
            self.current = src
            done?(self.last)
            self.onPaste?(info)                     // 0.4.20: the notice says what arrived, as it lands
        }
    }

    /// ClipBridge has just put this copy on the clipboard.
    private func holds(_ m: CopyMark?, _ p: CopyPreview?, _ why: String) {
        appleCopy = -1; checking = -1
        mark = m; preview = p; p?.at = Date()
        glowChanged(why)
    }

    /// Shows the notice (from any thread): a big transfer starting, with its progress.
    fileprivate func pasted(_ info: PasteInfo) { DispatchQueue.main.async { self.onPaste?(info) } }

    fileprivate func logAsk(_ what: String, _ after: TimeInterval, _ type: String) {
        engine?.log(["what": "clipboard asked", "note": "\(what) asked for \(type) \(Int(after * 1000)) ms after the copy landed, "
                     + "\(ClipboardWatcher.frontApp()) in front"])
    }

    /// 0.4.20: offered files have been fetched. If the clipboard still holds the offer, it is put back with the
    /// files themselves, so every later paste (and any app that asked too early and gave up) gets them at once.
    /// 0.4.20: the fetch failed, so there is nothing to paste: the clipboard is emptied (and the glow goes off) once
    /// any paste waiting on it has been answered.
    fileprivate func clearIfOurs(_ p: OfferPromise) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            if p.waiting > 0 { self.clearIfOurs(p); return }
            guard self.pb.changeCount == p.change else { return }
            self.pb.clearContents()
            self.last = self.pb.changeCount
            self.ours = -1
            self.glowChanged("the files could not be fetched")
        }
    }

    fileprivate func settleOffer(_ p: OfferPromise) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            if p.waiting > 0 { self.settleOffer(p); return }     // a paste is still being handed the files: after it
            guard self.pb.changeCount == p.change, !p.urls.isEmpty else { return }
            let urls = p.urls.map { u -> NSURL in
                var isDir: ObjCBool = false
                FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir)
                return NSURL(fileURLWithPath: u.path, isDirectory: isDir.boolValue)
            }
            self.emptyFor(self.engine?.appleLocal(p.meta) ?? false)
            self.pb.writeObjects(urls)
            self.last = self.pb.changeCount
            self.ours = self.last
            p.change = self.last
            p.preview?.here = true
            if let l = p.preview, l.image == nil {               // the files are here now: show the first picture among them
                spawn {
                    let img = ClipboardWatcher.filesPreview(p.urls).image
                    DispatchQueue.main.async { if l.image == nil { l.image = img } }
                }
            }
        }
    }

    func writeText(_ s: String) {
        promise([[.string: { Data(s.utf8) }]], textInfo("Text", s), .text(s), CopyPreview(.text(TextFacts(s)), who: from))
    }

    /// Puts the picture on the clipboard as it arrived (PNG, JPEG or GIF) and as TIFF, which every Mac app can paste.
    func writeImage(_ data: Data, mime: String) {
        let t = mime == "image/png" ? ClipboardWatcher.png : mime == "image/gif" ? ClipboardWatcher.gif
            : mime == "image/heic" ? ClipboardWatcher.heic : ClipboardWatcher.jpeg
        let (w, h) = ClipboardWatcher.pixelSize(data)
        let fmt = ["image/png": "PNG", "image/jpeg": "JPEG", "image/gif": "GIF", "image/heic": "HEIC"][mime] ?? "Picture"
        let info = PasteInfo(from: from, title: "\(fmt), \(w) × \(h), \(human(Double(data.count)))", detail: nil, thumb: NSImage(data: data))
        let p = CopyPreview.picture(data, width: w, height: h, who: from)
        var m: CopyMark?
        if case .picture(let t, let x, let y)? = p?.body { m = .picture(t, x, y) }
        promise([[t: { data }, .tiff: { NSImage(data: data)?.tiffRepresentation }]], info, m, p)
    }

    /// 0.4.15: text with its formatting, for apps that paste formatted.
    func writeRich(_ r: RichText) {
        var types: [NSPasteboard.PasteboardType: () -> Data?] = [.string: { Data(r.text.utf8) }]
        if var h = r.html, !h.isEmpty {
            // HTML from Windows often names no character set; without one, Mac apps guess wrong for accents
            if String(decoding: h.prefix(2048), as: UTF8.self).range(of: "charset", options: .caseInsensitive) == nil {
                h = Data("<meta charset=\"utf-8\">".utf8) + h
            }
            types[.html] = { h }
        }
        if let x = r.rtf, !x.isEmpty { types[.rtf] = { x } }
        promise([types], textInfo("Formatted text", r.text), .text(r.text), CopyPreview(.text(TextFacts(r.text)), who: from))
    }

    /// What the notice says about received files: the first name (or folder), how many more, and the size.
    static func filesTitle(_ tops: [String], files: Int, size: Int, folders: Set<String>) -> String {
        guard let first = tops.first else { return "\(files) files, \(human(Double(size)))" }
        var t = first
        if tops.count > 1 { t += " + \(tops.count - 1) more" }
        else if folders.contains(first) { t += " (folder, \(files) \(files == 1 ? "file" : "files"))" }
        return t + ", " + human(Double(size))
    }
}

/// Offered files on the clipboard: fetched from the machine that copied them the first time something asks.
final class OfferPromise: NSObject, NSPasteboardItemDataProvider {
    let meta: [String: Any], manifest: Data, dir: URL, keep: TimeInterval
    weak var watcher: ClipboardWatcher?
    var names: [ObjectIdentifier: String] = [:]
    var change = -1
    var state = 0                   // 0 not asked for yet, 1 fetching, 2 fetched, 3 failed or over
    var waiting = 0                 // requests being answered now (main thread)
    var writtenAt = Date()
    var urls: [URL] = []            // what the fetch put in dir: exact names, or a .zip for a name the disk refused
    var info = PasteInfo(from: "", title: "", detail: nil)
    var preview: CopyPreview?

    init(meta: [String: Any], manifest: Data, dir: URL, keep: TimeInterval, watcher: ClipboardWatcher) {
        self.meta = meta; self.manifest = manifest; self.dir = dir; self.keep = keep; self.watcher = watcher
    }

    private func pump() {
        if !RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05)) { Thread.sleep(forTimeInterval: 0.02) }
    }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        let after = Date().timeIntervalSince(writtenAt)
        waiting += 1
        defer { waiting -= 1 }
        if state == 0 { watcher?.logAsk("Something", after, "the files") }
        // 0.4.20: every request gets the files: the clipboard never refuses. (A program that reads every copy as it
        // lands, such as Spotlight's clipboard history, starts the transfer early; the files wait here for the paste.)
        if state == 0 {
            state = 1
            let e = watcher?.engine, meta = self.meta, manifest = self.manifest, dir = self.dir
            let w = watcher, info = self.info
            spawn {
                let got = e?.fetchOffer(meta, manifest, into: dir, started: { tr in
                    var i = info
                    i.transfer = tr
                    w?.pasted(i)
                }).urls
                self.urls = got ?? []
                self.state = got != nil ? 2 : 3     // set by the fetching thread: every waiting request below sees it
                self.watcher?.offerFetched(self, ok: got != nil)
            }
        }
        // The paste waits here. The run loop keeps turning so the menu bar shows the transfer; a second request that
        // arrives meanwhile waits in the same way, above this one, and both go on when the fetch ends.
        while state == 1 { pump() }
        guard state == 2, let name = names[ObjectIdentifier(item)] else { return }
        let zipStem = String(zipName(name).dropLast(4))
        guard let u = urls.first(where: { $0.lastPathComponent == name })
                ?? urls.first(where: { $0.pathExtension == "zip" && $0.lastPathComponent.hasPrefix(zipStem) }) else { return }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir) else { return }
        item.setString(URL(fileURLWithPath: u.path, isDirectory: isDir.boolValue).absoluteString, forType: .fileURL)
    }
}

/// What the paste notice says.
struct PasteInfo {
    let from: String, title: String, detail: String?
    var thumb: NSImage? = nil
    var transfer: Transfer? = nil      // files sent when pasted: their transfer, for the progress bar
}

/// A copy on the clipboard whose data is handed over when an app asks for it (logged, for the test log).
final class PasteSource: NSObject, NSPasteboardItemDataProvider {
    let info: PasteInfo
    weak var watcher: ClipboardWatcher?
    var data: [ObjectIdentifier: [NSPasteboard.PasteboardType: () -> Data?]] = [:]

    init(info: PasteInfo, watcher: ClipboardWatcher) { self.info = info; self.watcher = watcher }

    var writtenAt = Date()
    private var logged = false

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        guard let d = data[ObjectIdentifier(item)]?[type]?() else { return }
        if type == .fileURL, let s = String(data: d, encoding: .utf8) { item.setString(s, forType: type) } else { item.setData(d, forType: type) }
        let after = Date().timeIntervalSince(writtenAt)
        if !logged { logged = true; watcher?.logAsk("Something", after, type.rawValue) }
    }
}


// MARK: - Stall test (BoostBar --clipboard-stall-test)

extension ClipboardWatcher {
    /// The second process in the stall test (`--clipboard-stall-provider <pasteboard>`): puts a promised text on a
    /// private pasteboard and takes `delay` seconds to deliver it when asked, the way a copy from the iPhone arrives.
    static func serveSlowCopy(on name: String, delay: TimeInterval = 2) -> Never {
        final class Slow: NSObject, NSPasteboardItemDataProvider {
            let delay: TimeInterval
            init(_ d: TimeInterval) { delay = d }
            func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
                Thread.sleep(forTimeInterval: delay)
                item.setString("ClipBridge stall test", forType: type)
            }
            func pasteboardFinishedWithDataProvider(_ pasteboard: NSPasteboard) {}
        }
        let pb = NSPasteboard(name: NSPasteboard.Name(name))
        pb.clearContents()
        let item = NSPasteboardItem()
        let provider = Slow(delay)
        item.setDataProvider(provider, forTypes: [.string])
        pb.writeObjects([item])
        RunLoop.main.run(until: Date().addingTimeInterval(15))
        withExtendedLifetime(provider) {}
        exit(0)
    }

    /// The green paperclip and the preview, on a clipboard of the test's own. Returns what went wrong (empty: passed).
    static func glowTest() -> [String] {
        final class UI: EngineUI {
            func stateChanged() {}
            func transfer(_ t: Transfer) {}
            func joinRequest(peer: [String: Any], sas: String, respond: @escaping (Bool) -> Void) { respond(false) }
            func log(_ line: [String: Any]) {}
            func removedFromGroup() {}
        }
        var bad: [String] = []
        let pb = NSPasteboard(name: NSPasteboard.Name("com.macsboost.clipbridge.glow-test-\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("clipbridge-glow-\(UUID().uuidString)")
        let w = ClipboardWatcher(pasteboard: pb), ui = UI()
        let engine = Engine(store: Store(dir: tmp, name: "glow", platform: "mac", keychain: false), clip: w, ui: ui)
        w.engine = engine
        w.start()
        func turn(_ s: TimeInterval = 1) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
        func check(_ ok: Bool, _ what: String) { print(ok ? "  ok" : "  WRONG", what); if !ok { bad.append(what) } }
        func copy(_ s: String, apple: Bool = false) {
            pb.clearContents()
            pb.setString(s, forType: .string)
            if apple { pb.setData(Data(), forType: remoteType) }
        }
        var body: String { if case .text(let t)? = w.shownPreview?.body { return t.head } else { return "" } }

        copy("mine"); turn()
        check(!w.glows, "a copy made here is not green")
        w.willWrite(["origin": "x"], from: "Office PC"); w.writeText("hello\nthere"); turn()
        check(w.glows && body == "hello\nthere" && w.shownPreview?.tag == "ClipBridge \u{00B7} Office PC", "a copy ClipBridge brought is green, with its preview and tag")
        copy("hello\nthere"); turn(0.35); check(w.glows, "still green while the new change is looked at"); turn()
        check(w.glows && !body.isEmpty, "the same copy put back by another program stays green")
        copy("something else"); turn()
        check(!w.glows && w.shownPreview == nil, "a different copy puts it out")
        copy("from the phone", apple: true); turn()
        check(w.glows && w.shownPreview?.tag == "Univ Clip \u{00B7} Apple device", "a copy with Apple's mark is green")
        w.cameFrom("Mac's iPhone"); turn(0.3)
        check(w.shownPreview?.tag == "Univ Clip \u{00B7} Mac's iPhone", "the name ClipBridge knows is shown")
        copy("no mark"); turn(); w.cameFrom("Mac's iPhone"); turn(0.3)
        check(w.glows, "a copy without Apple's mark that ClipBridge also brought is green")
        copy("again mine"); turn()
        copy("typed here just now"); w.willWrite(["origin": "x"], from: "Office PC"); w.writeText("late"); turn()
        check(!w.glows && pb.string(forType: .string) == "typed here just now", "a copy made here at the same moment wins, and is not green")
        w.willWrite(["origin": "x"], from: "Office PC"); w.writeText("old one"); turn()
        w.preview?.at = Date().addingTimeInterval(-121)
        check(w.glows && w.shownPreview == nil, "after 2 minutes the radar is back and the paperclip still green")
        let img = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 40, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        for x in 0..<30 { for y in 0..<40 { img.setColor(.orange, atX: x, y: y) } }
        w.willWrite(["origin": "x"], from: "Office PC"); w.writeImage(img.representation(using: .png, properties: [:])!, mime: "image/png"); turn()
        if case .picture(_, let x, let y)? = w.shownPreview?.body { check(x == 64 && y == 40, "a picture is shown at its own size") } else { check(false, "a picture is shown") }
        pb.clearContents(); pb.setData(img.tiffRepresentation!, forType: .tiff); turn()
        check(w.glows, "the same picture put back in another format stays green")
        let f = FileFacts([("a/1.jpg", 10, 0), ("a/2.jpg", 10, 0), ("b.pdf", 3_000_000, 0)], dirs: ["a"])
        check(f.title == "3 files, 1 folder, 2.9 MB" && f.pictures == 2 && f.rows.first?.name == "b.pdf", "facts about files: \(f.title)")
        check(CopyPreview.status(here: false, size: 40 << 20, who: "Office PC", linked: true, rate: 1_048_576, free: nil) == "Sent when you paste, about 40 s", "the time a paste takes")
        return bad
    }

    /// Checks that a copy which takes 2 s to arrive (served by a second copy of this program, see `serveSlowCopy`) never
    /// holds up the main thread, and reaches the engine exactly once. Returns what went wrong (empty: passed).
    static func stallTest(program: String) -> [String] {
        final class UI: EngineUI {
            func stateChanged() {}
            func transfer(_ t: Transfer) {}
            func joinRequest(peer: [String: Any], sas: String, respond: @escaping (Bool) -> Void) { respond(false) }
            func log(_ line: [String: Any]) {}
            func removedFromGroup() {}
        }
        var bad: [String] = []
        let name = "com.macsboost.clipbridge.stall-test-\(UUID().uuidString)"
        let pb = NSPasteboard(name: NSPasteboard.Name(name))
        defer { pb.releaseGlobally() }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("clipbridge-stall-\(UUID().uuidString)")
        let watcher = ClipboardWatcher(pasteboard: pb)
        let ui = UI()
        let engine = Engine(store: Store(dir: tmp, name: "stall", platform: "mac", keychain: false), clip: watcher, ui: ui)
        watcher.engine = engine
        watcher.start()

        // a beat on the main thread every 50 ms: the longest gap between beats is how long the main thread was held up
        var beat = Date(), worst = 0.0
        let timer = Timer(timeInterval: 0.05, repeats: true) { _ in
            let now = Date(); worst = max(worst, now.timeIntervalSince(beat)); beat = now
        }
        RunLoop.main.add(timer, forMode: .common)

        let child = Process()
        child.executableURL = URL(fileURLWithPath: program)
        child.arguments = ["--clipboard-stall-provider", name]
        do { try child.run() } catch { return ["could not start the second process: \(error)"] }
        defer { if child.isRunning { child.terminate() } }

        func lines() -> [[String: Any]] { engine.logSnapshot().filter { $0["clip_counter"] != nil } }
        let end = Date().addingTimeInterval(10)
        while Date() < end && lines().isEmpty { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        RunLoop.main.run(until: Date().addingTimeInterval(1))      // a second more, to catch the copy arriving twice
        timer.invalidate()

        let got = lines()
        for l in got { print("  engine: \(l)") }
        print(String(format: "  longest the main thread was held up: %.0f ms", worst * 1000))
        if got.count != 1 { bad.append("the copy reached the engine \(got.count) times, not once") }
        if let l = got.first {
            let readMs = (l["read_ms"] as? Int) ?? 0
            if readMs < 1500 { bad.append("the read took \(readMs) ms: the copy didn't wait 2 s, so the test proves nothing") }
            if ((l["main_ms"] as? Int) ?? 999) > 100 { bad.append("poll held the main thread \(l["main_ms"] ?? "?") ms") }
        }
        if worst > 0.5 { bad.append(String(format: "the main thread was held up %.2f s during the read", worst)) }
        return bad
    }
}
