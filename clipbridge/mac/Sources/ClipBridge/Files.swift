// 0.4.15: what copies of files, folders and formatted text look like on the wire, and the pieces that read and
// write them on disk. See PROTOCOL.md sections 9 to 11.
import CryptoKit
import Foundation

struct FileEntry { let name: String; let data: Data; let mtime: Int }          // a file held in memory
struct ManifestFile { let name: String; let size: Int; let mtime: Int }        // a file named in a manifest
struct DiskFile { let name: String; let url: URL; let size: Int; let mtime: Int }   // a copied file on this disk

/// One part of a received path. 0.4.16: kept exactly as sent; only what could step outside the folder ("", ".",
/// "..") and the NUL character are replaced. A name the disk refuses goes into a .zip (see Placer).
func safeComponent(_ c: String) -> String {
    let n = c.replacingOccurrences(of: "\u{0}", with: "_")
    return n.isEmpty || n == "." || n == ".." ? "_" : n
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

/// The files and folders a manifest names, made safe; nil for a manifest that names exactly the same place twice,
/// puts a file inside a file, or can't be read. Names that differ only in case are allowed: the disk decides, and a
/// clash goes into a .zip.
func parseManifest(_ d: Data) -> (files: [ManifestFile], dirs: [String])? {
    guard let m = try? jsonDict(d), let list = m["files"] as? [[String: Any]] else { return nil }
    var files: [ManifestFile] = [], dirs: [String] = []
    var seen = Set<String>()
    for x in (m["dirs"] as? [Any]) ?? [] {
        guard let s = x as? String, let p = safeRelPath(s), !seen.contains(p) else { continue }
        seen.insert(p)
        dirs.append(p)
    }
    let dset = seen
    for e in list {
        guard let p = safeRelPath(strv(e["name"])), e["size"] != nil else { return nil }
        let size = intv(e["size"])
        if size < 0 || seen.contains(p) { return nil }
        seen.insert(p)
        files.append(ManifestFile(name: p, size: size, mtime: intv(e["mtime"])))
    }
    let fileSet = seen.subtracting(dset)
    for f in files {
        let parts = f.name.split(separator: "/")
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

// MARK: 0.4.16: exact names, with a .zip for anything the disk refuses (PROTOCOL.md section 12)

let stagingName = ".cb-staging"

/// A name for the .zip that stands in for `name`: valid on all three systems, the original otherwise kept,
/// shortened only when it is very long.
func zipName(_ name: String) -> String {
    let bad = CharacterSet(charactersIn: "<>:\"/\\|?*").union(.controlCharacters)
    var n = String(String.UnicodeScalarView(name.unicodeScalars.map { bad.contains($0) ? "_" : $0 }))
    while n.hasSuffix(".") || n.hasSuffix(" ") { n.removeLast() }
    if n.isEmpty { n = "_" }
    var reserved: Set<String> = ["CON", "PRN", "AUX", "NUL"]
    for k in 1...9 { reserved.insert("COM\(k)"); reserved.insert("LPT\(k)") }
    if reserved.contains((n.split(separator: ".", omittingEmptySubsequences: false).first.map(String.init) ?? "").uppercased()) { n = "_" + n }
    if n.utf8.count > 240 {
        var out = "", size = 0
        for ch in n {                            // whole characters only, then a sign that it was shortened
            let b = String(ch).utf8.count
            if size + b > 237 { break }
            out.append(ch); size += b
        }
        n = out + "\u{2026}"
    }
    return n + ".zip"
}

/// A .zip with no compression (any size, fast), UTF-8 names, and ZIP64 when it needs it.
final class ZipWriter {
    private let fh: FileHandle
    private var entries: [(name: Data, crc: UInt32, size: UInt64, tm: UInt16, dt: UInt16, off: UInt64, dir: Bool)] = []
    private var at: UInt64 = 0

    init(_ url: URL) throws {
        guard !FileManager.default.fileExists(atPath: url.path),
              FileManager.default.createFile(atPath: url.path, contents: nil) else { throw ProtoError("cannot create \(url.lastPathComponent)") }
        fh = try FileHandle(forWritingTo: url)
    }

    private func put(_ d: Data) throws { try fh.write(contentsOf: d); at += UInt64(d.count) }
    private func le16(_ v: Int) -> Data { Data([UInt8(truncatingIfNeeded: v), UInt8(truncatingIfNeeded: v >> 8)]) }
    private func le32(_ v: UInt64) -> Data { var d = Data(); for k in 0..<4 { d.append(UInt8(truncatingIfNeeded: v >> UInt64(8 * k))) }; return d }
    private func le64(_ v: UInt64) -> Data { var d = Data(); for k in 0..<8 { d.append(UInt8(truncatingIfNeeded: v >> UInt64(8 * k))) }; return d }

    private static func dos(_ mtimeMs: Int) -> (UInt16, UInt16) {
        let secs = mtimeMs > 0 ? max(315532800, Double(mtimeMs) / 1000) : Date().timeIntervalSince1970
        let c = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: Date(timeIntervalSince1970: secs))
        let y: Int = min(max(c.year ?? 1980, 1980), 2107)
        let hh: Int = c.hour ?? 0, mm: Int = c.minute ?? 0, ss: Int = c.second ?? 0
        let mo: Int = c.month ?? 1, dd: Int = c.day ?? 1
        let tm: Int = (hh << 11) | (mm << 5) | (ss / 2)
        let dt: Int = ((y - 1980) << 9) | (mo << 5) | dd
        return (UInt16(tm), UInt16(dt))
    }

    private func entry(_ name: String, crc: UInt32, size: UInt64, mtime: Int, dir: Bool) throws {
        let n = Data(name.utf8)
        let (tm, dt) = ZipWriter.dos(mtime)
        let off = at, big = size >= 0xFFFFFFFF
        var extra = Data()
        if big { extra.append(le16(1)); extra.append(le16(16)); extra.append(le64(size)); extra.append(le64(size)) }
        let sz: UInt64 = big ? 0xFFFFFFFF : size
        var h = le32(0x04034B50)
        h.append(le16(big ? 45 : 20)); h.append(le16(0x0800)); h.append(le16(0)); h.append(le16(Int(tm))); h.append(le16(Int(dt)))
        h.append(le32(UInt64(crc))); h.append(le32(sz)); h.append(le32(sz)); h.append(le16(n.count)); h.append(le16(extra.count))
        h.append(n); h.append(extra)
        try put(h)
        entries.append((n, crc, size, tm, dt, off, dir))
    }

    func addDir(_ name: String, mtime: Int = 0) throws {
        try entry(name.hasSuffix("/") ? name : name + "/", crc: 0, size: 0, mtime: mtime, dir: true)
    }

    func addFile(_ name: String, from src: URL, mtime: Int = 0) throws {
        var crc: UInt32 = 0, size: UInt64 = 0
        let r = try FileHandle(forReadingFrom: src)
        defer { try? r.close() }
        while let d = try r.read(upToCount: 1 << 20), !d.isEmpty { crc = crc32(crc, d); size += UInt64(d.count) }
        try entry(name, crc: crc, size: size, mtime: mtime, dir: false)
        try r.seek(toOffset: 0)
        while let d = try r.read(upToCount: 1 << 20), !d.isEmpty { try put(d) }
    }

    func close() throws {
        let cdStart = at
        for e in entries {
            let bigSize = e.size >= 0xFFFFFFFF, bigOff = e.off >= 0xFFFFFFFF
            var vals: [UInt64] = []
            if bigSize { vals += [e.size, e.size] }
            if bigOff { vals.append(e.off) }
            var extra = Data()
            if !vals.isEmpty {
                extra.append(le16(1)); extra.append(le16(8 * vals.count))
                for v in vals { extra.append(le64(v)) }
            }
            let sz: UInt64 = bigSize ? 0xFFFFFFFF : e.size
            var h = le32(0x02014B50)
            h.append(le16(45)); h.append(le16(extra.isEmpty ? 20 : 45)); h.append(le16(0x0800)); h.append(le16(0))
            h.append(le16(Int(e.tm))); h.append(le16(Int(e.dt))); h.append(le32(UInt64(e.crc))); h.append(le32(sz)); h.append(le32(sz))
            h.append(le16(e.name.count)); h.append(le16(extra.count)); h.append(le16(0)); h.append(le16(0)); h.append(le16(0))
            h.append(le32(e.dir ? 0x10 : 0)); h.append(le32(bigOff ? 0xFFFFFFFF : e.off)); h.append(e.name); h.append(extra)
            try put(h)
        }
        let cdEnd = at, count = UInt64(entries.count), cdSize = cdEnd - cdStart
        if count >= 0xFFFF || cdStart >= 0xFFFFFFFF || cdSize >= 0xFFFFFFFF {
            var z = le32(0x06064B50)
            for d in [le64(44), le16(45), le16(45), le32(0), le32(0), le64(count), le64(count), le64(cdSize), le64(cdStart)] { z.append(d) }
            var loc = le32(0x07064B50)
            for d in [le32(0), le64(cdEnd), le32(1)] { loc.append(d) }
            var end = le32(0x06054B50)
            for d in [le16(0), le16(0), le16(0xFFFF), le16(0xFFFF), le32(0xFFFFFFFF), le32(0xFFFFFFFF), le16(0)] { end.append(d) }
            try put(z); try put(loc); try put(end)
        } else {
            var end = le32(0x06054B50)
            for d in [le16(0), le16(0), le16(Int(count)), le16(Int(count)), le32(cdSize), le32(cdStart), le16(0)] { end.append(d) }
            try put(end)
        }
        try fh.close()
    }
}

private let crcTable: [UInt32] = (0..<256).map { i -> UInt32 in
    var c = UInt32(i)
    for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1 }
    return c
}

func crc32(_ start: UInt32, _ d: Data) -> UInt32 {
    var c = ~start
    d.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
        for x in b { c = crcTable[Int((c ^ UInt32(x)) & 0xff)] ^ (c >> 8) }
    }
    return ~c
}

/// Puts received folders and files into `dest` under their exact names. Anything the disk refuses (a name it can't
/// hold, one too long, or two names it treats as the same) goes into a .zip in the same place instead, with the
/// exact name inside. Files arrive as finished temporary files and are moved into place.
final class Placer {
    let dest: URL
    private(set) var created = Set<String>()
    private var roots: [String: (ZipWriter, URL)] = [:]
    private(set) var zipped: [(String, URL)] = []
    private(set) var tops: [URL] = []
    private let fm = FileManager.default

    init(_ dest: URL) throws {
        self.dest = dest
        try fm.createDirectory(at: dest.appendingPathComponent(stagingName), withIntermediateDirectories: true)
    }

    func staging(_ i: Int) -> URL { dest.appendingPathComponent(stagingName).appendingPathComponent("\(i).part") }
    private func abs(_ rel: String) -> URL { rel.split(separator: "/").reduce(dest) { $0.appendingPathComponent(String($1)) } }
    private func exists(_ u: URL) -> Bool { (try? u.checkResourceIsReachable()) == true || (try? fm.destinationOfSymbolicLink(atPath: u.path)) != nil }
    private func top(_ u: URL) { if !tops.contains(u) { tops.append(u) } }
    private func parentOf(_ rel: String) -> String { rel.split(separator: "/").dropLast().joined(separator: "/") }
    private func nameOf(_ rel: String) -> String { String(rel.split(separator: "/").last ?? "") }

    private func rootOf(_ rel: String) -> String? {
        let parts = rel.split(separator: "/").map(String.init)
        var k = parts.count - 1
        while k >= 1 {
            let r = parts[0..<k].joined(separator: "/")
            if roots[r] != nil { return r }
            k -= 1
        }
        return nil
    }

    private func arc(_ root: String, _ rel: String) -> String {
        let base = parentOf(root)
        return base.isEmpty ? rel : String(rel.dropFirst(base.count + 1))
    }

    private func freeZip(_ parent: String, _ name: String) -> URL {
        let folder = parent.isEmpty ? dest : abs(parent)
        let z = zipName(name), stem = String(z.dropLast(4))
        var u = folder.appendingPathComponent(z), n = 2
        while exists(u) { u = folder.appendingPathComponent("\(stem) (\(n)).zip"); n += 1 }
        return u
    }

    private func makeRoot(_ rel: String) {
        let parent = parentOf(rel), name = nameOf(rel)
        var zp = freeZip(parent, name)
        var zw = try? ZipWriter(zp)
        if zw == nil {                            // even the zip's name won't do: a plain one
            zp = (parent.isEmpty ? dest : abs(parent)).appendingPathComponent("clipbridge-\(zipped.count + 1).zip")
            zw = try? ZipWriter(zp)
        }
        guard let w = zw else { return }
        try? w.addDir(name)
        roots[rel] = (w, zp)
        zipped.append((rel, zp))
        if parent.isEmpty { top(zp) }
    }

    /// Makes a folder under its exact name (and its parents); false if the disk refused it.
    @discardableResult
    private func ensureDir(_ rel: String) -> Bool {
        if rel.isEmpty || created.contains(rel) { return true }
        if !ensureDir(parentOf(rel)) { return false }
        let p = abs(rel)
        do {
            if exists(p) { throw ProtoError("exists") }      // made here under another case or form of the name
            try fm.createDirectory(at: p, withIntermediateDirectories: false)
            created.insert(rel)
            if !rel.contains("/") { top(p) }
            return true
        } catch {
            makeRoot(rel)
            return false
        }
    }

    func addDir(_ rel: String, mtime: Int = 0) {
        if rootOf(rel + "/x") == nil { ensureDir(rel) }
        if let root = rootOf(rel + "/x"), root != rel { try? roots[root]?.0.addDir(arc(root, rel), mtime: mtime) }
    }

    /// Moves a finished temporary file into place. Returns the zip it went into, or nil.
    @discardableResult
    func addFile(_ rel: String, temp: URL, mtime: Int) throws -> URL? {
        let parent = parentOf(rel), name = nameOf(rel)
        if !parent.isEmpty && rootOf(rel) == nil { ensureDir(parent) }
        if let root = rootOf(rel), let z = roots[root] {
            try z.0.addFile(arc(root, rel), from: temp, mtime: mtime)
            try? fm.removeItem(at: temp)
            return z.1
        }
        let p = abs(rel)
        do {
            if exists(p) { throw ProtoError("exists") }
            if mtime > 0 { try? fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(mtime) / 1000)], ofItemAtPath: temp.path) }
            try fm.moveItem(at: temp, to: p)
            created.insert(rel)
            if parent.isEmpty { top(p) }
            return nil
        } catch {
            let zp = freeZip(parent, name)
            let zw = try ZipWriter(zp)
            try zw.addFile(name, from: temp, mtime: mtime)
            try zw.close()
            try? fm.removeItem(at: temp)
            zipped.append((rel, zp))
            if parent.isEmpty { top(zp) }
            return zp
        }
    }

    @discardableResult
    func close() -> [URL] {
        for (zw, _) in roots.values { try? zw.close() }
        roots = [:]
        let st = dest.appendingPathComponent(stagingName)          // removed only when empty: parts left are kept for reuse
        if (try? fm.contentsOfDirectory(atPath: st.path))?.isEmpty == true { try? fm.removeItem(at: st) }
        return tops
    }
}

/// Writes a received files bundle into `dest`: (top-level paths, [(original, zip)]).
func placeBundle(_ dest: URL, _ files: [FileEntry], _ dirs: [String]) -> (tops: [URL], zipped: [(String, URL)]) {
    guard let pl = try? Placer(dest) else { return ([], []) }
    for d in dirs { pl.addDir(d) }
    for (i, f) in files.enumerated() {
        let t = pl.staging(i)
        guard (try? f.data.write(to: t)) != nil else { continue }
        _ = try? pl.addFile(f.name, temp: t, mtime: f.mtime)
    }
    return (pl.close(), pl.zipped)
}

/// SHA-256 of the first n bytes of a file, as a running hash to continue; nil if the file is shorter.
func fileHash(_ u: URL, _ n: Int) -> StreamHash? {
    var h = StreamHash()
    if n == 0 { return h }
    guard let r = try? FileHandle(forReadingFrom: u) else { return nil }
    defer { try? r.close() }
    var left = n
    while left > 0 {
        guard let d = try? r.read(upToCount: min(1 << 20, left)), !d.isEmpty else { return nil }
        h.update(d)
        left -= d.count
    }
    return h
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
