// What the paperclip's hover (and the iPhone's Clipboard card) says about a copy from another machine: a picture, the
// beginning of a text, or facts about files. Only the facts are worked out here, so every shell shows the same; the
// Mac's drawing is in PreviewMac.swift. Kept in memory only, never logged or saved.
import CoreGraphics
import Foundation
import ImageIO

/// "1.4 GB", "3.2 MB", "640 KB", "12 bytes".
func sizeText(_ n: Int) -> String {
    let d = Double(n)
    if n < 1024 { return "\(n) \(n == 1 ? "byte" : "bytes")" }
    if d < 1024 * 1024 { return String(format: d < 10240 ? "%.1f KB" : "%.0f KB", d / 1024) }
    if d < 1024 * 1024 * 1024 { return String(format: "%.1f MB", d / 1048576) }
    return String(format: "%.1f GB", d / 1073741824)
}

/// The kinds a preview tells apart, by a name's ending: (one, several).
enum FileKinds {
    static let photo = ("photo", "photos")
    private static let table: [(Set<String>, (String, String))] = [
        (["jpg", "jpeg", "png", "heic", "heif", "gif", "webp", "tif", "tiff", "bmp", "dng", "avif"], photo),
        (["mov", "mp4", "m4v", "avi", "mkv", "webm"], ("video", "videos")),
        (["pdf"], ("PDF", "PDFs")),
        (["mp3", "m4a", "wav", "aac", "flac", "aif", "aiff", "ogg"], ("audio file", "audio files")),
        (["doc", "docx", "pages", "rtf", "txt", "md", "odt"], ("document", "documents")),
        (["xls", "xlsx", "csv", "numbers", "ods"], ("spreadsheet", "spreadsheets")),
        (["ppt", "pptx", "key", "odp"], ("presentation", "presentations")),
        (["zip", "7z", "rar", "gz", "tar", "dmg", "iso"], ("archive", "archives")),
    ]
    static func ending(_ name: String) -> String {
        let last = name.split(separator: "/").last.map(String.init) ?? name
        guard let dot = last.lastIndex(of: "."), dot != last.startIndex else { return "" }
        return last[last.index(after: dot)...].lowercased()
    }
    static func of(_ name: String) -> (String, String)? {
        let e = ending(name)
        return e.isEmpty ? nil : table.first { $0.0.contains(e) }?.1
    }
    static func isPicture(_ name: String) -> Bool { of(name)?.0 == photo.0 }
    /// "PDF", "HEIC photo", "ZIP archive", "XYZ file", "file".
    static func name(_ n: String) -> String {
        let e = ending(n).uppercased()
        guard let k = of(n) else { return e.isEmpty ? "file" : "\(e) file" }
        return k.0 == "PDF" ? "PDF" : "\(e) \(k.0)"
    }
}

/// The beginning of a text, and how much there is.
struct TextFacts {
    let head: String, chars: Int, lines: Int
    let site: String?, rest: String?            // a link: its site name, and the rest of the address

    init(_ s: String) {
        let t = s.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        chars = t.count
        let trimmed = t.trimmingCharacters(in: .newlines)
        lines = trimmed.isEmpty ? 0 : trimmed.reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
        head = String(trimmed.prefix(1500)).split(separator: "\n", omittingEmptySubsequences: false).prefix(30).joined(separator: "\n")
            .replacingOccurrences(of: "\t", with: "    ")
        let one = t.trimmingCharacters(in: .whitespacesAndNewlines)
        if one.count < 4000, !one.contains(where: { $0.isWhitespace }), one.lowercased().hasPrefix("http://") || one.lowercased().hasPrefix("https://"),
           let c = URLComponents(string: one), let h = c.host, !h.isEmpty {
            site = h.hasPrefix("www.") ? String(h.dropFirst(4)) : h
            let after = one.range(of: h).map { String(one[$0.upperBound...]) } ?? ""
            rest = after == "/" ? "" : after
        } else { site = nil; rest = nil }
    }

    /// "1,240 characters, 18 lines"
    var count: String {
        let c = FileFacts.some(chars, "character", "characters")
        return lines > 1 ? c + ", " + lines.formatted() + " lines" : c
    }
}

/// Files and folders of a copy: what to show of them.
struct FileFacts {
    struct Row { let name: String, size: Int, folder: Bool }
    let rows: [Row], more: Int                  // the five biggest, and how many are not shown
    let files: Int, folders: Int, size: Int
    let title: String                           // "17 files, 2 folders, 1.4 GB", or the one file's or folder's name
    let line: String                            // one file: "PDF, 3.2 MB, changed Dec 26, 2026"; one folder: "142 photos, 3 videos, 1 PDF"
    let pictures: Int, firstPicture: Int?       // how many pictures, and which file is the first of them
    var others: Int { files - pictures }

    init(_ list: [(name: String, size: Int, mtime: Int)], dirs: [String]) {
        var sums: [String: Int] = [:], order: [String] = [], isDir = Set<String>()
        for d in dirs {
            let parts = d.split(separator: "/")
            guard let t = parts.first.map(String.init) else { continue }
            isDir.insert(t)
            if sums[t] == nil { sums[t] = 0; order.append(t) }
        }
        for f in list {
            let parts = f.name.split(separator: "/")
            guard let t = parts.first.map(String.init) else { continue }
            if parts.count > 1 { isDir.insert(t) }
            if sums[t] == nil { order.append(t) }
            sums[t, default: 0] += f.size
        }
        let all = order.map { Row(name: $0, size: sums[$0] ?? 0, folder: isDir.contains($0)) }.sorted { $0.size > $1.size }
        rows = Array(all.prefix(5)); more = max(0, all.count - 5)
        files = list.count; folders = isDir.count
        size = list.reduce(0) { $0 + $1.size }
        let pics = list.indices.filter { FileKinds.isPicture(list[$0].name) }
        pictures = pics.count; firstPicture = pics.first
        let count = FileFacts.some(files, "file", "files")
        if all.count == 1, let only = all.first {
            title = only.name
            if only.folder {
                line = "\(count), \(sizeText(size))" + FileFacts.kinds(list.map { $0.name })
            } else {
                let f = DateFormatter(); f.dateStyle = .medium; f.timeStyle = .none
                let when = list.first?.mtime ?? 0
                let changed = when > 0 ? ", changed " + f.string(from: Date(timeIntervalSince1970: TimeInterval(when) / 1000)) : ""
                line = FileKinds.name(only.name) + ", " + sizeText(size) + changed
            }
        } else {
            let dirCount = folders > 0 ? ", " + FileFacts.some(folders, "folder", "folders") : ""
            title = count + dirCount + ", " + sizeText(size)
            line = ""
        }
    }

    static func some(_ n: Int, _ one: String, _ many: String) -> String { n.formatted() + " " + (n == 1 ? one : many) }

    /// "\n142 photos, 3 videos, 1 PDF": the three commonest kinds in a folder, then the rest.
    private static func kinds(_ names: [String]) -> String {
        var n: [String: (Int, String)] = [:]
        var other = 0
        for x in names {
            guard let k = FileKinds.of(x) else { other += 1; continue }
            n[k.0] = ((n[k.0]?.0 ?? 0) + 1, k.1)
        }
        let top = n.sorted { $0.value.0 != $1.value.0 ? $0.value.0 > $1.value.0 : $0.key < $1.key }
        other += top.dropFirst(3).reduce(0) { $0 + $1.value.0 }
        var out: [String] = top.prefix(3).map { some($0.value.0, $0.key, $0.value.1) }
        if other > 0 && !out.isEmpty { out.append("\(other.formatted()) other") }
        return out.isEmpty ? "" : "\n" + out.joined(separator: ", ")
    }
}

/// One copy from another machine, ready to be shown.
final class CopyPreview {
    enum Body { case text(TextFacts), picture(CGImage, Int, Int), files(FileFacts), note(String) }
    let body: Body
    var image: CGImage?                         // files with pictures among them: the first picture, once it is here
    var apple = false                           // it came by Apple's clipboard
    var sent: String?                           // Dec 2026: a copy made here: the tag says where it went ("Sent · 3 machines")
    var who: String                             // the machine it was copied on; empty: not known
    var at = Date()
    var here = true                             // false: files that are sent when pasted
    var origin = "", meta: [String: Any] = [:], manifest = Data()
    var asked = false                           // the first picture has been asked for

    init(_ body: Body, who: String) { self.body = body; self.who = who }

    static let seconds: TimeInterval = 120      // how long after it arrived a copy is shown

    /// The corner tag: the way it came and the machine: "ClipBridge · Office PC", "Univ Clip · Mac's iPhone".
    var tag: String {
        if let s = sent { return s }
        let name = !who.isEmpty ? who : apple ? "Apple device" : "another machine"
        return (apple ? "Univ Clip" : "ClipBridge") + " \u{00B7} " + name
    }

    /// "1 of 6 images, 2 other files", for a copy of files whose first picture is shown.
    var pictureTag: String? {
        guard case .files(let f) = body, image != nil, f.pictures > 0, f.files > 1 else { return nil }
        let pics = f.pictures == 1 ? "1 image" : "1 of " + f.pictures.formatted() + " images"
        return f.others > 0 ? pics + ", " + FileFacts.some(f.others, "other file", "other files") : pics
    }

    /// The useful line under files: whether a paste gets them, and how long it takes.
    static func status(here: Bool, size: Int, who: String, linked: Bool, rate: Double, free: Int?) -> String {
        if here { return "Ready to paste" }
        if !linked { return "\(who.isEmpty ? "The other machine" : who) isn't connected" }
        if let f = free, f < size + 64 * 1048576 { return "Not enough room on this disk: needs \(sizeText(size))" }
        guard rate > 0 else { return "Sent when you paste" }
        let s = max(1, Double(size) / rate)
        let time: String
        if s < 90 { time = "\(Int(s.rounded())) s" } else if s < 5400 { time = "\(Int((s / 60).rounded())) min" } else { time = "\(Int((s / 3600).rounded())) h" }
        return "Sent when you paste, about " + time
    }

    func status(_ e: Engine) -> String? {
        guard case .files(let f) = body else { return nil }
        if here { return Self.status(here: true, size: 0, who: who, linked: true, rate: 0, free: nil) }
        let free = (try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage.map { Int($0) }
        let past = e.recentTransfers().filter { (t: Transfer) -> Bool in t.state == "done" && t.doneBytes > 262_144 && t.peers[origin]?.path == "network" }
        let rate = past.max { ($0.finished ?? 0) < ($1.finished ?? 0) }?.avgRate() ?? 0
        return Self.status(here: false, size: f.size, who: who, linked: e.hasSession(origin, kind: "network"), rate: rate, free: free)
    }

    /// A picture made small enough for the box (sharp on a Retina display), turned upright. Never enlarged.
    static func thumb(_ src: CGImageSource?, max side: Int = 736) -> CGImage? {
        guard let src else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                                            kCGImageSourceThumbnailMaxPixelSize: side] as CFDictionary)
    }
    static func thumb(_ d: Data) -> CGImage? { thumb(CGImageSourceCreateWithData(d as CFData, nil)) }
    static func thumb(_ u: URL) -> CGImage? { thumb(CGImageSourceCreateWithURL(u as CFURL, nil)) }

    static func picture(_ d: Data, width: Int, height: Int, who: String) -> CopyPreview? {
        guard let t = thumb(d) else { return nil }
        let turned = (width > height) != (t.width > t.height) && width != height    // a photo stored on its side
        return CopyPreview(.picture(t, turned ? height : width, turned ? width : height), who: who)
    }
}

/// What a copy is, for telling whether the same copy is still on the clipboard after its change number moved on.
enum CopyMark {
    case text(Data), picture(Int, Int, [UInt8]), files([String])

    static func text(_ s: String) -> CopyMark {
        .text(C.sha256(Data(s.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .newlines).utf8)))
    }
    static func names(_ n: [String]) -> CopyMark { .files(n.sorted()) }
    /// A picture by its size and a 16 by 16 grey version of it: macOS hands the same picture back in other formats.
    static func picture(_ t: CGImage, _ w: Int, _ h: Int) -> CopyMark {
        var px = [UInt8](repeating: 0, count: 256)
        px.withUnsafeMutableBytes { b in
            let c = CGContext(data: b.baseAddress, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 16, space: CGColorSpaceCreateDeviceGray(),
                              bitmapInfo: CGImageAlphaInfo.none.rawValue)
            c?.interpolationQuality = .medium
            c?.draw(t, in: CGRect(x: 0, y: 0, width: 16, height: 16))
        }
        return .picture(max(w, h), min(w, h), px)
    }

    func same(_ o: CopyMark?) -> Bool {
        switch (self, o) {
        case (.text(let a), .text(let b)?): return a == b
        case (.files(let a), .files(let b)?): return a == b
        case (.picture(let w, let h, let a), .picture(let x, let y, let b)?):
            guard w == x, h == y else { return false }
            var sum = 0, worst = 0
            for i in 0..<256 { let d = abs(Int(a[i]) - Int(b[i])); sum += d; worst = max(worst, d) }
            return sum <= 256 * 4 && worst <= 32
        default: return false
        }
    }
}

// MARK: December 2026 (PROTOCOL.md section 9a): what makes two copies the same copy

/// Text as it is compared: line endings alike, and none at the ends.
func normText(_ t: String) -> String {
    var s = t.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    while s.hasPrefix("\n") { s.removeFirst() }
    while s.hasSuffix("\n") { s.removeLast() }
    return s
}

/// The exact marks of a copy: two copies with one in common are the same copy.
func copyMarks(_ meta: [String: Any], _ data: Data) -> Set<String> {
    let kind = strv(meta["kind"])
    var marks: Set<String> = ["sha:" + strv(meta["sha256"])]
    var text: String?
    if kind == "text" { text = String(decoding: data, as: UTF8.self) } else if kind == "rich" { text = unpackRich(data)?.text }
    if let t = text { marks.insert("txt:" + C.hex(C.sha256(Data(normText(t).utf8)))) }
    var lines: [String]?
    if kind == "offer", let m = parseManifest(data) {
        lines = m.files.map { "\($0.name)\t\($0.size)" } + m.dirs.map { "\($0)\t/" }
    } else if kind == "files", let u = unpackBundle(data) {
        lines = u.files.map { "\($0.name)\t\($0.data.count)" } + u.dirs.map { "\($0)\t/" }
    }
    if let l = lines {
        let sorted = l.sorted { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }
        marks.insert("fls:" + C.hex(C.sha256(Data(sorted.joined(separator: "\n").utf8))))
    }
    return marks
}

/// A picture's small grey version, 16 by 16, one byte each: the same picture in other bytes (another format, re-encoded)
/// gives nearly the same one.
func pictureLook(_ data: Data) -> [UInt8]? {
    guard let src = CGImageSourceCreateWithData(data as CFData, nil),
          let img = CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
              kCGImageSourceThumbnailMaxPixelSize: 128, kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary) else { return nil }
    var px = [UInt8](repeating: 0, count: 256)
    let ok = px.withUnsafeMutableBytes { b -> Bool in
        guard let c = CGContext(data: b.baseAddress, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 16,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
        c.interpolationQuality = .medium
        c.draw(img, in: CGRect(x: 0, y: 0, width: 16, height: 16))
        return true
    }
    return ok ? px : nil
}

/// Two small grey versions that differ no more than re-encoding does.
func looksAlike(_ a: [UInt8], _ b: [UInt8]) -> Bool {
    guard a.count == b.count, !a.isEmpty else { return false }
    var sum = 0
    for i in 0..<a.count { sum += abs(Int(a[i]) - Int(b[i])) }
    return sum < 3 * a.count
}
