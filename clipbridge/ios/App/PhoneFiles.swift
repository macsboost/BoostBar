// Files on the iPhone: taken off the clipboard to send, fetched from a computer, and put where the person says.
import Photos
import SwiftUI
import UIKit
import UniformTypeIdentifiers

enum PhoneFiles {
    /// Copies wait here to be sent or used, and are deleted after 15 minutes, or once the transfer they are part of is over.
    private static let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("ClipBridge", isDirectory: true)

    static func folder(_ kind: String) -> URL? {
        let u = root.appendingPathComponent("\(kind)-\(UUID().uuidString)", isDirectory: true)
        return (try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)) == nil ? nil : u
    }

    /// Called as the app comes to the screen. A folder still being read or written keeps its date moving.
    static func clean() {
        let p = FileManager.default
        for u in (try? p.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            let at = (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if Date().timeIntervalSince(at) > Limits.offerWindow { try? p.removeItem(at: u) }
        }
    }

    static func size(_ urls: [URL]) -> Int { walkPaths(urls).files.reduce(0) { $0 + $1.size } }

    static func keep(_ d: Data, name: String) -> URL? {
        guard let u = folder("ToSend")?.appendingPathComponent(safeComponent(name.isEmpty ? "File" : name)) else { return nil }
        return (try? d.write(to: u)) == nil ? nil : u
    }

    /// What several things, or a file, on the clipboard are, as files in a folder of our own. iOS hands each over as a file
    /// of its own, which is copied (on the same disk that takes no time and no room). Not on the main thread.
    static func fromClipboard() -> [URL] {
        guard let dir = folder("ToSend") else { return [] }
        return copy(UIPasteboard.general.itemProviders, into: dir)
    }

    static func copy(_ providers: [NSItemProvider], into dir: URL) -> [URL] {
        var out: [URL] = []
        for (i, p) in providers.prefix(200).enumerated() {
            let types = p.registeredTypeIdentifiers.compactMap { UTType($0) }.filter { $0.conforms(to: .data) && !$0.conforms(to: .url) }
            // A photo is offered as HEIC and as JPEG; every computer can show the JPEG.
            // (iOS names a kind of file it doesn't know "dyn." and more)
            guard let id = (types.first { $0 == .jpeg } ?? types.first)?.identifier ?? p.registeredTypeIdentifiers.first(where: { $0.hasPrefix("dyn.") }) else { continue }
            let t = UTType(id) ?? .data
            let done = DispatchSemaphore(value: 0)
            p.loadFileRepresentation(forTypeIdentifier: id) { u, _ in
                if let u {
                    var name = p.suggestedName ?? (providers.count == 1 ? "File" : "File \(i + 1)")
                    let ext = u.pathExtension.isEmpty ? (t.preferredFilenameExtension ?? "") : u.pathExtension
                    if !ext.isEmpty && (name as NSString).pathExtension.lowercased() != ext.lowercased() { name += "." + ext }
                    var to = dir.appendingPathComponent(safeComponent(name)), n = 2
                    while FileManager.default.fileExists(atPath: to.path) {
                        to = dir.appendingPathComponent("\((safeComponent(name) as NSString).deletingPathExtension) \(n)" + (ext.isEmpty ? "" : "." + ext)); n += 1
                    }
                    if (try? FileManager.default.copyItem(at: u, to: to)) != nil { out.append(to) }
                }
                done.signal()
            }
            if done.wait(timeout: .now() + 120) == .timedOut { break }
        }
        return out
    }

    /// Files for the clipboard, each as an item of its own kind, with its content: iOS keeps it when this app is gone.
    static func items(_ urls: [URL]) -> [[String: Any]] {
        urls.compactMap { u in
            guard let d = try? Data(contentsOf: u, options: .mappedIfSafe) else { return nil }
            return [(UTType(filenameExtension: u.pathExtension) ?? .data).identifier: d]
        }
    }

    static func isMedia(_ u: URL) -> Bool { UTType(filenameExtension: u.pathExtension).map { $0.conforms(to: .image) || $0.conforms(to: .movie) } ?? false }

    static func toPhotos(_ urls: [URL], _ done: @escaping (Bool, String) -> Void) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { s in
            guard s == .authorized || s == .limited else { return done(false, "iOS doesn't let ClipBridge add to Photos: Settings, Apps, \(Phone.appName), Photos.") }
            PHPhotoLibrary.shared().performChanges({
                for u in urls {
                    if UTType(filenameExtension: u.pathExtension)?.conforms(to: .movie) == true { PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: u) }
                    else { PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: u) }
                }
            }) { ok, e in done(ok, ok ? "Saved to Photos" : "Photos didn't take it: \(e?.localizedDescription ?? "no reason given")") }
        }
    }
}

/// Files a computer has for this phone.
final class Offered: ObservableObject {
    enum State: Equatable { case waiting, getting, here, failed(String) }
    let id: String, from: String, origin: String, preview: CopyPreview, at = Date()
    @Published var state: State
    @Published var asking = false                   // "Where should it go?"
    @Published var said = ""                        // what became of the last choice
    private(set) var urls: [URL], dir: URL?
    private(set) var transfer: Transfer?

    init(id: String, from: String, origin: String, preview: CopyPreview, dir: URL?, urls: [URL]) {
        self.id = id; self.from = from; self.origin = origin; self.preview = preview; self.dir = dir; self.urls = urls
        state = dir == nil ? .waiting : .here
    }

    var title: String { if case .files(let f) = preview.body { return f.title } else { return "Files" } }
    var over: Bool { state != .getting && Date().timeIntervalSince(at) > Limits.offerWindow }
    var media: [URL] { urls.filter { PhoneFiles.isMedia($0) } }
    /// Folders can't go on an iPhone's clipboard.
    var fitsClipboard: Bool { !urls.contains { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true } }

    /// Get Files: downloads all of it, and asks where it should go only then.
    func get() {
        guard state == .waiting || { if case .failed = state { return true } else { return false } }() else { return }
        state = .getting
        let p = Phone.shared
        spawn {
            p.begin("Get Files")
            defer { p.end() }
            guard let d = PhoneFiles.folder("Received") else { return DispatchQueue.main.async { self.state = .failed("There is no room on this phone.") } }
            let got = p.engine.fetchOffer(self.preview.meta, self.preview.manifest, into: d) { t in DispatchQueue.main.async { self.transfer = t; self.objectWillChange.send() } }
            DispatchQueue.main.async {
                self.transfer = nil
                if let u = got.urls { self.urls = u; self.dir = d; self.preview.here = true; self.state = .here; self.asking = true }
                else { self.state = .failed(got.note == "cancelled here" ? "Canceled." : "Not all of it arrived: \(got.note ?? "")") }
            }
        }
    }

    func cancel() { if let t = transfer { Phone.shared.engine.cancelTransfer(t.id) } }

    func toClipboard() {
        let p = Phone.shared
        if p.write(.files(urls), "Get Files") { p.seen(.files(urls)); said = "Ready to paste" } else { said = "iOS didn't let \(Phone.appName) write the clipboard." }
    }
    func toPhotos() { PhoneFiles.toPhotos(media) { _, s in DispatchQueue.main.async { self.said = s } } }
}

/// iOS's own "Save to" page of the Files app, and its share sheet.
struct FilesPicker: UIViewControllerRepresentable {
    let urls: [URL], done: (Bool) -> Void
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let v = UIDocumentPickerViewController(forExporting: urls, asCopy: true)
        v.delegate = context.coordinator
        return v
    }
    func updateUIViewController(_ v: UIDocumentPickerViewController, context: Context) {}
    func makeCoordinator() -> Watch { Watch(done) }
    final class Watch: NSObject, UIDocumentPickerDelegate {
        let done: (Bool) -> Void
        init(_ d: @escaping (Bool) -> Void) { done = d }
        func documentPicker(_ c: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { done(true) }
        func documentPickerWasCancelled(_ c: UIDocumentPickerViewController) { done(false) }
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let urls: [URL]
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: urls, applicationActivities: nil) }
    func updateUIViewController(_ v: UIActivityViewController, context: Context) {}
}
