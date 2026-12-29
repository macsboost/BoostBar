// Send to ClipBridge, in the share sheet's list of actions: takes what is shared, links to the machines as this phone,
// sends, and closes. The app that shares hands the content over, so iOS has nothing to ask and the clipboard isn't touched.
import ImageIO
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// The core's helpers that every program around it brings. (See Control.swift.)
func human(_ n: Double) -> String { sizeText(Int(n)) }
enum ClipBridge { static func frame(_ d: Data) -> Data { ClipBridgeSend.frame(d) } }

@objc(SendController)
final class SendController: UIViewController {
    private let model = SendModel()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        let h = UIHostingController(rootView: SendPage(model: model) { [weak self] in self?.extensionContext?.completeRequest(returningItems: nil) })
        addChild(h)
        h.view.frame = view.bounds
        h.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(h.view)
        h.didMove(toParent: self)
        let items = (extensionContext?.inputItems as? [NSExtensionItem]) ?? []
        model.start(items.flatMap { $0.attachments ?? [] }, text: items.first?.attributedContentText?.string)
    }
}

struct SendPage: View {
    @ObservedObject var model: SendModel
    let close: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            Spacer()
            switch model.state {
            case .sending(let s): ProgressView().controlSize(.large); Text(s).font(.title3)
            case .done(let s): Image(systemName: "checkmark.circle.fill").font(.system(size: 72)).foregroundStyle(.green); Text(s).font(.title2.bold()).accessibilityIdentifier("sent")
            case .open(let s): Image(systemName: "paperclip.circle.fill").font(.system(size: 72)).foregroundStyle(.green); Text(s).font(.title3).multilineTextAlignment(.center).accessibilityIdentifier("sent")
            case .failed(let s): Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 60)).foregroundStyle(.orange); Text(s).font(.title3).multilineTextAlignment(.center).accessibilityIdentifier("sent")
                Button("Try Again") { model.again() }.buttonStyle(.borderedProminent)
            }
            Spacer()
            Button(model.over ? "Done" : "Cancel", action: close)
        }
        .padding(24).tint(.green)
        .onChange(of: model.closes) { c in if c { DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: close) } }
    }
}

final class SendModel: NSObject, ObservableObject, EngineUI {
    enum State { case sending(String), done(String), open(String), failed(String) }
    private enum What { case text(String), picture(Data, String, Int, Int), files([URL]) }
    @Published var state = State.sending("Sending…")
    @Published var closes = false
    var over: Bool { if case .sending = state { return false } else { return true } }

    private var what: What?
    private var engine: Engine?, lan: Lan?
    private let lock = NSLock()
    private var atIt = false
    private var up = Set<String>(), sends: [String: Transfer] = [:]
    private let dir = FileManager.default.temporaryDirectory.appendingPathComponent("send-\(UUID().uuidString)", isDirectory: true)

    func start(_ given: [NSItemProvider], text: String?) {
        spawn { [self] in
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            what = take(given, text)
            go()
        }
    }
    func again() { state = .sending("Sending…"); spawn { self.go() } }
    private func say(_ s: State, close: Bool = false) { DispatchQueue.main.async { self.state = s; self.closes = close } }

    // MARK: what is shared
    private func take(_ given: [NSItemProvider], _ text: String?) -> What? {
        func load(_ p: NSItemProvider, _ t: String) -> URL? {
            let sem = DispatchSemaphore(value: 0)
            var out: URL?
            p.loadFileRepresentation(forTypeIdentifier: t) { u, _ in
                if let u {
                    var name = p.suggestedName ?? u.lastPathComponent
                    if (name as NSString).pathExtension.isEmpty, !u.pathExtension.isEmpty { name += "." + u.pathExtension }
                    var to = self.dir.appendingPathComponent(safeComponent(name)), n = 2
                    while FileManager.default.fileExists(atPath: to.path) { to = self.dir.appendingPathComponent("\(n) " + safeComponent(name)); n += 1 }
                    if (try? FileManager.default.copyItem(at: u, to: to)) != nil { out = to }
                }
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 60)
            return out
        }
        func isImage(_ p: NSItemProvider) -> Bool { p.hasItemConformingToTypeIdentifier(UTType.image.identifier) }
        func file(_ p: NSItemProvider) -> URL? {
            let ids = p.registeredTypeIdentifiers
            // Photos offers a HEIC as a JPEG too, and makes it itself: this small program has little memory.
            let t = ids.contains(UTType.jpeg.identifier) ? UTType.jpeg.identifier
                : ids.first { UTType($0).map { $0.conforms(to: .data) && !$0.conforms(to: .url) } ?? false }
            if let t, let u = load(p, t) { return u }
            // A file of a kind iOS has no name for comes as its address only.
            guard p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) else { return nil }
            let sem = DispatchSemaphore(value: 0)
            var out: URL?
            p.loadItem(forTypeIdentifier: UTType.fileURL.identifier) { v, _ in
                if let u = v as? URL ?? (v as? Data).flatMap({ URL(dataRepresentation: $0, relativeTo: nil) }) {
                    let scoped = u.startAccessingSecurityScopedResource()
                    let to = self.dir.appendingPathComponent(safeComponent(u.lastPathComponent))
                    if (try? FileManager.default.copyItem(at: u, to: to)) != nil { out = to }
                    if scoped { u.stopAccessingSecurityScopedResource() }
                }
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 60)
            return out
        }
        let files = given.filter { p in isImage(p) || p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) || p.hasItemConformingToTypeIdentifier(UTType.movie.identifier)
            || p.registeredTypeIdentifiers.contains { UTType($0).map { $0.conforms(to: .data) && !$0.conforms(to: .text) && !$0.conforms(to: .url) } ?? false } }
        if files.count == 1, isImage(files[0]), let u = file(files[0]) {
            if let pic = picture(u) { return pic }
            return .files([u])
        }
        if !files.isEmpty { let u = files.compactMap { file($0) }; return u.isEmpty ? nil : .files(u) }
        for p in given {
            for t in [UTType.url, .plainText] where p.hasItemConformingToTypeIdentifier(t.identifier) {
                let sem = DispatchSemaphore(value: 0)
                var s: String?
                p.loadItem(forTypeIdentifier: t.identifier) { v, _ in
                    s = (v as? URL)?.absoluteString ?? v as? String ?? (v as? Data).map { String(decoding: $0, as: UTF8.self) }
                    sem.signal()
                }
                _ = sem.wait(timeout: .now() + 20)
                if let s, !s.isEmpty { return .text(s) }
            }
        }
        return text.flatMap { $0.isEmpty ? nil : .text($0) }
    }

    /// One picture: PNG, JPEG and GIF as they are; the rest (HEIC) upright, as a JPEG, made without opening it whole.
    private func picture(_ u: URL) -> What? {
        guard let src = CGImageSourceCreateWithURL(u as CFURL, nil), let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return nil }
        let w = intv(p[kCGImagePropertyPixelWidth]), h = intv(p[kCGImagePropertyPixelHeight])
        let mime = ["public.png": "image/png", "public.jpeg": "image/jpeg", "com.compuserve.gif": "image/gif"][CGImageSourceGetType(src) as String? ?? ""]
        if let mime {
            let n = (try? u.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            guard n <= Limits.picturePush, let d = try? Data(contentsOf: u, options: .mappedIfSafe) else { return nil }
            return .picture(d, mime, w, h)
        }
        let out = NSMutableData()
        guard let t = CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                                                   kCGImageSourceThumbnailMaxPixelSize: min(max(w, h), 4032)] as CFDictionary),
              let dst = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dst, t, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        return CGImageDestinationFinalize(dst) ? .picture(out as Data, "image/jpeg", t.width, t.height) : nil
    }

    // MARK: sending
    private func go() {
        guard let what else { return say(.failed("There was nothing here that ClipBridge can send.")) }
        if case .files(let u) = what {
            let size = walkPaths(u).files.reduce(0) { $0 + $1.size }
            if size > Limits.eagerFiles {
                return Shared.leave(u) ? say(.open("Open ClipBridge to send this (\(sizeText(size))). Large files go while the app is open, when you paste them on your computer."))
                    : say(.failed("There is no room on this phone to get it ready."))
            }
        }
        guard let k = Paperclip.known(), !k.state.isEmpty, !k.machines.isEmpty else { return say(.failed("Pair with a computer first, in the ClipBridge app.")) }
        // One connection per phone: the app, if it is awake, lets go of its own until this is done.
        Paperclip.sharing = true
        lock.lock(); atIt = true; lock.unlock()
        spawn { [weak self] in
            while true {
                Thread.sleep(forTimeInterval: 3)
                guard let self else { return }
                self.lock.lock(); let on = self.atIt; if on { Paperclip.sharing = true }; self.lock.unlock()
                if !on { return }
            }
        }
        defer { lock.lock(); atIt = false; Paperclip.sharing = false; lock.unlock() }
        Paperclip.callApp()
        for _ in 0..<25 where Paperclip.appAwake { Thread.sleep(forTimeInterval: 0.2) }
        if Paperclip.moving { return say(.failed("The ClipBridge app is moving a file. Try again when it is done.")) }
        guard let e = open(k) else { return say(.failed("The pairing couldn't be read. Open the ClipBridge app once, then try again.")) }
        let n = send(e, what)
        close()
        say(n > 0 ? .done("Sent to \(n) machine\(n == 1 ? "" : "s")") : .failed(up.isEmpty ? "None of your machines answered." : "It couldn't be sent."), close: n > 0)
    }

    /// The core, as this phone: its keys, its group, and where the machines were last. Kept in this program's own temporary
    /// folder, and only while it runs.
    private func open(_ k: Paperclip.Known) -> Engine? {
        guard var d = try? jsonDict(k.state) else { return nil }
        if var g = d["group"] as? [String: Any] { g["ctr"] = Paperclip.kept?.integer(forKey: "ctr") ?? 0; d["group"] = g }
        d["sign"] = C.b64(k.sign); d["agree"] = C.b64(k.agree)
        let s = dir.appendingPathComponent("state", isDirectory: true)
        try? FileManager.default.createDirectory(at: s, withIntermediateDirectories: true)
        guard (try? jsonData(d).write(to: s.appendingPathComponent("state.json"), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])) != nil else { return nil }
        let e = Engine(store: Store(dir: s, name: strv(d["name"]), platform: "ios", keychain: false), clip: nil, ui: self)
        guard e.meId == k.me else { return nil }
        e.onPeerUp = { [weak self] id in self?.lock.lock(); self?.up.insert(id); self?.lock.unlock() }
        engine = e
        lan = Lan(engine: e)
        lan?.lookFor()
        e.callMembers()
        return e
    }

    private func close() {
        lan?.stop()
        engine?.dropLinks("sent")
        if let g = engine?.group { Paperclip.kept?.set(max(intv(g["ctr"]), Paperclip.kept?.integer(forKey: "ctr") ?? 0), forKey: "ctr") }
        engine = nil; lan = nil
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("state"))
    }

    private func linked() -> Int { lock.lock(); defer { lock.unlock() }; return up.filter { engine?.hasSession($0) ?? false }.count }

    private func send(_ e: Engine, _ what: What) -> Int {
        let t0 = now(), all = e.members().count
        var first: TimeInterval?, called = t0
        while now() - t0 < 8 {
            let n = linked()
            if n > 0 && first == nil { first = now() }
            if n == all || first.map({ now() - $0 > 1.5 }) ?? false { break }
            if now() - called > 1 { called = now(); e.callMembers(); lan?.lookFor() }
            Thread.sleep(forTimeInterval: 0.03)
        }
        guard linked() > 0 else { return 0 }
        for m in e.linkInfo() { if let s = m.links.first { _ = e.ping(s, timeout: 2) } }     // what they said at the start is taken in
        Thread.sleep(forTimeInterval: 0.2)
        e.localChangeStarted()
        switch what {
        case .text(let s): e.clipboardChanged(s, source: "this machine")
        case .picture(let d, let m, let w, let h): e.clipboardImage(d, mime: m, width: w, height: h, source: "this machine")
        case .files(let u): e.clipboardPaths(u, source: "this machine")
        }
        let end = now() + 90
        while now() < end {
            lock.lock(); let t = sends.values.first; lock.unlock()
            guard let t else { return 0 }
            if t.state != "active" {
                for m in e.linkInfo() { if let s = m.links.first { _ = e.ping(s, timeout: 3) } }       // the last bytes are out
                return t.peers.values.filter { $0.state == "done" || $0.state == "have" }.count      // "have": it had this copy already
            }
            Thread.sleep(forTimeInterval: 0.03)
        }
        return 0
    }

    // MARK: EngineUI
    func stateChanged() {}
    func transfer(_ t: Transfer) { if t.direction == "send" { lock.lock(); sends[t.id] = t; lock.unlock() } }
    func joinRequest(peer: [String: Any], sas: String, respond: @escaping (Bool) -> Void) { respond(false) }
    func log(_ line: [String: Any]) {}
    func removedFromGroup() {}
}
