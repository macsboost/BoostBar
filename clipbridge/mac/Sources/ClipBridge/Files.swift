// 0.4.15: what copies of files, folders and formatted text look like on the wire, and the pieces that read and
// write them on disk. See PROTOCOL.md sections 9 to 11.
import CryptoKit
import Foundation

struct FileEntry { let name: String; let data: Data; let mtime: Int }          // a file held in memory
struct ManifestFile { let name: String; let size: Int; let mtime: Int }        // a file named in a manifest
struct DiskFile { let name: String; let url: URL; let size: Int; let mtime: Int }   // a copied file on this disk

/// One part of a received path, without characters any of the three systems refuse.
func safeComponent(_ c: String) -> String {
    let bad = CharacterSet(charactersIn: "<>:\"|?*").union(.controlCharacters)
    var out = String.UnicodeScalarView()
    for u in c.unicodeScalars { out.append(bad.contains(u) ? Unicode.Scalar(UInt8(ascii: "_")) : u) }
    var n = String(out).trimmingCharacters(in: .whitespaces)
    while n.hasSuffix(".") || n.hasSuffix(" ") { n.removeLast() }
    if n.isEmpty || n == "." || n == ".." { return "_" }
    let stem = (n.split(separator: ".", omittingEmptySubsequences: false).first.map(String.init) ?? "").uppercased()
    if ["CON", "PRN", "AUX", "NUL", "COM1", "COM2", "COM3", "LPT1", "LPT2"].contains(stem) { n = "_" + n }
    return String(n.prefix(200))
}

/// A received relative path ("folder/sub/a.txt") with every part made safe; nil if nothing is left.
func safeRelPath(_ s: String) -> String? {
    let parts = s.replacingOccurrences(of: "\\", with: "/").split(separator: "/").map { safeComponent(String($0)) }
    return parts.isEmpty ? nil : parts.joined(separator: "/")
}

/// A received file name kept to its last part.
func safeFileName(_ s: String) -> String {
    let parts = s.replacingOccurrences(of: "\\", with: "/").split(separator: "/")
    return parts.last.map { safeComponent(String($0)) } ?? "file"
}

func makeManifest(_ files: [ManifestFile], dirs: [String]) -> Data {
    let list: [[String: Any]] = files.map { ["name": $0.name, "size": $0.size, "mtime": $0.mtime] }
    return jsonData(["files": list, "dirs": dirs] as [String: Any])
}

/// The files and folders a manifest names, made safe; nil for a manifest that names the same place twice, puts a
/// file inside a file, or can't be read.
func parseManifest(_ d: Data) -> (files: [ManifestFile], dirs: [String])? {
    guard let m = try? jsonDict(d), let list = m["files"] as? [[String: Any]] else { return nil }
    var files: [ManifestFile] = [], dirs: [String] = []
    var seen = Set<String>()
    for x in (m["dirs"] as? [Any]) ?? [] {
        guard let s = x as? String, let p = safeRelPath(s), !seen.contains(p.lowercased()) else { continue }
        seen.insert(p.lowercased())
        dirs.append(p)
    }
    let dset = seen
    for e in list {
        guard let p = safeRelPath(strv(e["name"])), e["size"] != nil else { return nil }
        let size = intv(e["size"])
        if size < 0 || seen.contains(p.lowercased()) { return nil }
        seen.insert(p.lowercased())
        files.append(ManifestFile(name: p, size: size, mtime: intv(e["mtime"])))
    }
    let fileSet = seen.subtracting(dset)
    for f in files {
        let parts = f.name.lowercased().split(separator: "/")
        if parts.count < 2 { continue }
        for k in 1..<parts.count where fileSet.contains(parts[0..<k].joined(separator: "/")) { return nil }
    }
    return files.isEmpty && dirs.isEmpty ? nil : (files, dirs)
}

/// The names at the top of a manifest, in order: what goes on the clipboard.
func topLevel(_ files: [ManifestFile], _ dirs: [String]) -> [String] {
    var out: [String] = []
    for n in dirs + files.map({ $0.name }) {
        let t = String(n.split(separator: "/").first ?? "")
        if !t.isEmpty && !out.contains(t) { out.append(t) }
    }
    return out
}

private func be32(_ n: Int) -> Data { Data([UInt8((n >> 24) & 0xff), UInt8((n >> 16) & 0xff), UInt8((n >> 8) & 0xff), UInt8(n & 0xff)]) }

/// The manifest length and where the manifest starts, for a bundle that begins with `magic`.
private func bundleHead(_ d: Data, _ magic: String) -> (start: Int, len: Int)? {
    guard d.count >= 8, d.prefix(4) == Data(magic.utf8) else { return nil }
    let b = [UInt8](d.subdata(in: (d.startIndex + 4)..<(d.startIndex + 8)))
    let n = Int(b[0]) << 24 | Int(b[1]) << 16 | Int(b[2]) << 8 | Int(b[3])
    guard n > 0, 8 + n <= d.count else { return nil }
    return (8, n)
}

/// Copied files as one bundle: "CBF1", a 4-byte big-endian manifest length, the manifest, then each file's bytes.
func packFiles(_ files: [FileEntry], dirs: [String] = []) -> Data {
    let man = makeManifest(files.map { ManifestFile(name: $0.name, size: $0.data.count, mtime: $0.mtime) }, dirs: dirs)
    var out = Data("CBF1".utf8)
    out.append(be32(man.count))
    out.append(man)
    for f in files { out.append(f.data) }
    return out
}

func unpackBundle(_ dIn: Data) -> (files: [FileEntry], dirs: [String])? {
    let d = Data(dIn)                                   // indices from 0
    guard let h = bundleHead(d, "CBF1"), let man = parseManifest(d.subdata(in: h.start..<(h.start + h.len))) else { return nil }
    var at = h.start + h.len
    var out: [FileEntry] = []
    for f in man.files {
        guard at + f.size <= d.count else { return nil }
        out.append(FileEntry(name: f.name, data: d.subdata(in: at..<(at + f.size)), mtime: f.mtime))
        at += f.size
    }
    return at == d.count ? (out, man.dirs) : nil
}

struct RichText { let text: String; let html: Data?; let rtf: Data? }

/// Formatted text as one bundle: "CBR1", a 4-byte big-endian manifest length, the manifest {"parts":[{"type","size"}]},
/// then each part's bytes: text/plain (UTF-8) first, then text/html (UTF-8) and text/rtf when the copy had them.
func packRich(_ r: RichText) -> Data {
    var parts: [(String, Data)] = [("text/plain", Data(r.text.utf8))]
    if let h = r.html, !h.isEmpty { parts.append(("text/html", h)) }
    if let x = r.rtf, !x.isEmpty { parts.append(("text/rtf", x)) }
    let list: [[String: Any]] = parts.map { ["type": $0.0, "size": $0.1.count] }
    let man = jsonData(["parts": list] as [String: Any])
    var out = Data("CBR1".utf8)
    out.append(be32(man.count))
    out.append(man)
    for p in parts { out.append(p.1) }
    return out
}

func unpackRich(_ dIn: Data) -> RichText? {
    let d = Data(dIn)
    guard let h = bundleHead(d, "CBR1"), let m = try? jsonDict(d.subdata(in: h.start..<(h.start + h.len))),
          let parts = m["parts"] as? [[String: Any]] else { return nil }
    var at = h.start + h.len
    var got: [String: Data] = [:]
    for e in parts {
        guard e["size"] != nil else { return nil }
        let size = intv(e["size"])
        guard size >= 0, at + size <= d.count else { return nil }
        let t = strv(e["type"])
        if got[t] == nil { got[t] = d.subdata(in: at..<(at + size)) }
        at += size
    }
    guard at == d.count, let plain = got["text/plain"] else { return nil }
    return RichText(text: String(decoding: plain, as: UTF8.self), html: got["text/html"], rtf: got["text/rtf"])
}

/// Writes a fetched stream (every file's bytes, in manifest order) into a folder as it arrives.
final class FileSink {
    let dest: URL, files: [ManifestFile], total: Int
    private var i = 0, left = 0
    private var fh: FileHandle?
    private var hasher = SHA256()
    private var written = 0
    private var failed = false
    private let lock = NSLock()

    init(dest: URL, files: [ManifestFile], dirs: [String]) throws {
        self.dest = dest; self.files = files
        total = files.reduce(0) { $0 + $1.size }
        for d in dirs { try FileManager.default.createDirectory(at: url(d), withIntermediateDirectories: true) }
        try openNext()
    }

    private func url(_ rel: String) -> URL { rel.split(separator: "/").reduce(dest) { $0.appendingPathComponent(String($1)) } }

    /// Opens files until one still needs bytes (empty files are made at once).
    private func openNext() throws {
        while fh == nil && i < files.count {
            let u = url(files[i].name)
            try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard FileManager.default.createFile(atPath: u.path, contents: nil) else { throw ProtoError("cannot create \(files[i].name)") }
            fh = try FileHandle(forWritingTo: u)
            left = files[i].size
            if left == 0 { closeCurrent() }
        }
    }

    private func closeCurrent() {
        try? fh?.close()
        fh = nil
        let f = files[i]
        if f.mtime > 0 {
            try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(f.mtime) / 1000)],
                                                   ofItemAtPath: url(f.name).path)
        }
        i += 1
    }

    /// False if more arrived than the manifest promised, or the disk refused it.
    func write(_ data: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if failed { return false }
        hasher.update(data: data)
        written += data.count
        var at = data.startIndex
        while at < data.endIndex {
            guard let h = fh else { failed = true; return false }
            let n = min(left, data.endIndex - at)
            do {
                try h.write(contentsOf: data.subdata(in: at..<(at + n)))
                at += n
                left -= n
                if left == 0 { closeCurrent(); try openNext() }
            } catch { failed = true; return false }
        }
        return true
    }

    var done: Int { lock.lock(); defer { lock.unlock() }; return written }
    var complete: Bool { lock.lock(); defer { lock.unlock() }; return !failed && fh == nil && i == files.count && written == total }
    func shaHex() -> String { lock.lock(); defer { lock.unlock() }; return C.hex(Data(hasher.finalize())) }
    func abort() { lock.lock(); try? fh?.close(); fh = nil; failed = true; lock.unlock() }
}

/// Copied files and folders as a flat list with relative names. Links, .DS_Store and anything unreadable are left out.
func walkPaths(_ urls: [URL]) -> (files: [DiskFile], dirs: [String], note: String?) {
    let fm = FileManager.default
    let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
    var files: [DiskFile] = [], dirs: [String] = []
    var tops = Set<String>()
    var skipped = 0

    func add(_ rel: String, _ u: URL) {
        guard let v = try? u.resourceValues(forKeys: Set(keys)), v.isRegularFile == true, fm.isReadableFile(atPath: u.path) else { skipped += 1; return }
        let mt = v.contentModificationDate ?? Date()
        files.append(DiskFile(name: rel, url: u, size: v.fileSize ?? 0, mtime: Int(mt.timeIntervalSince1970 * 1000)))
    }
    for u0 in urls {
        let u = u0.standardizedFileURL
        let top = u.lastPathComponent
        let v = try? u.resourceValues(forKeys: Set(keys))
        if top.isEmpty || tops.contains(top.lowercased()) || v?.isSymbolicLink == true { skipped += 1; continue }
        tops.insert(top.lowercased())
        if v?.isDirectory == true {
            dirs.append(top)
            let base = u.path.hasSuffix("/") ? String(u.path.dropLast()) : u.path
            guard let en = fm.enumerator(at: u, includingPropertiesForKeys: keys, options: []) else { continue }
            for case let x as URL in en {
                let xv = try? x.resourceValues(forKeys: Set(keys))
                let xp = x.path
                guard xp.hasPrefix(base + "/") else { skipped += 1; continue }
                let rel = top + "/" + String(xp.dropFirst(base.count + 1))
                if xv?.isSymbolicLink == true { skipped += 1; en.skipDescendants(); continue }
                if xv?.isDirectory == true { dirs.append(rel); continue }
                if x.lastPathComponent == ".DS_Store" { continue }
                add(rel, x)
            }
        } else {
            add(top, u)
        }
    }
    let note = skipped > 0 ? "\(skipped) \(skipped == 1 ? "item" : "items") left out (links or unreadable)" : nil
    return (files, dirs, note)
}

/// A running SHA-256 over a stream.
struct StreamHash {
    private var h = SHA256()
    mutating func update(_ d: Data) { h.update(data: d) }
    func hex() -> String { C.hex(Data(h.finalize())) }
}
