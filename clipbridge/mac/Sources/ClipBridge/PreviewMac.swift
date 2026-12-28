// The preview of a copy in the paperclip's hover on the Mac, drawn in the radar's place and never bigger than it.
import AppKit
import UniformTypeIdentifiers

enum PreviewDrawing {
    private static func font(_ s: CGFloat, _ w: NSFont.Weight = .regular) -> NSFont { .systemFont(ofSize: s, weight: w) }

    /// Draws `p` in `r` of a flipped (origin top-left), dark view.
    static func draw(_ p: CopyPreview, in r: NSRect, engine: Engine?) {
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        let box = NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6)
        NSColor.white.withAlphaComponent(0.06).setFill()
        box.fill()
        box.addClip()
        switch p.body {
        case .picture(let img, let w, let h): picture(img, w, h, in: r)
        case .text(let t): text(t, in: r)
        case .files(let f):
            if let img = p.image {
                picture(img, img.width, img.height, in: r)
            } else { files(f, in: r, status: engine.flatMap { p.status($0) } ?? (p.here ? "Ready to paste" : "Sent when you paste")) }
        case .note(let s): put(s, NSRect(x: r.minX + 24, y: r.midY - 20, width: r.width - 48, height: 40), font(13), 0.8, .center, wrap: true)
        }
        let taken = tag(p.tag, in: r, max: 200, right: true)
        if let s = p.pictureTag { tag(s, in: r, max: r.width - taken - 32, right: false) }
    }

    /// Whole and centred: shrunk to fit, never enlarged; one smaller than the box gets a thin border.
    private static func picture(_ img: CGImage, _ w: Int, _ h: Int, in r: NSRect) {
        guard w > 0, h > 0 else { return }
        let fit = min(1, r.width / CGFloat(w), r.height / CGFloat(h))
        let s = NSSize(width: max(1, (CGFloat(w) * fit).rounded()), height: max(1, (CGFloat(h) * fit).rounded()))
        let at = NSRect(x: (r.midX - s.width / 2).rounded(), y: (r.midY - s.height / 2).rounded(), width: s.width, height: s.height)
        NSImage(cgImage: img, size: s).draw(in: at, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true,
                                            hints: [.interpolation: NSImageInterpolation.high.rawValue])
        if s.width < r.width - 2 && s.height < r.height - 2 {
            NSColor.white.withAlphaComponent(0.45).setStroke()
            let b = NSBezierPath(rect: at.insetBy(dx: -0.5, dy: -0.5)); b.lineWidth = 1; b.stroke()
        }
    }

    @discardableResult
    private static func put(_ s: String, _ r: NSRect, _ f: NSFont, _ alpha: CGFloat, _ align: NSTextAlignment = .natural, middle: Bool = false,
                            wrap: Bool = false) -> CGFloat {
        let p = NSMutableParagraphStyle()
        p.alignment = align
        p.lineBreakMode = wrap ? .byWordWrapping : middle ? .byTruncatingMiddle : .byTruncatingTail
        let a = NSAttributedString(string: s, attributes: [.font: f, .foregroundColor: NSColor.white.withAlphaComponent(alpha), .paragraphStyle: p])
        let o: NSString.DrawingOptions = wrap ? [.usesLineFragmentOrigin, .truncatesLastVisibleLine] : [.usesLineFragmentOrigin]
        let need = a.boundingRect(with: r.size, options: o).height
        a.draw(with: r, options: o)
        return min(need, r.height)
    }

    private static func text(_ t: TextFacts, in r: NSRect) {
        let x = r.minX + 14, w = r.width - 28
        if let site = t.site {
            put(site, NSRect(x: x, y: r.minY + 42, width: w, height: 30), font(22, .semibold), 0.95, .left, middle: true)
            put(t.rest ?? "", NSRect(x: x, y: r.minY + 76, width: w, height: 64), font(12), 0.6, .left, wrap: true)
            return
        }
        if t.lines <= 2 && t.chars <= 70 {
            put(t.head, NSRect(x: x, y: r.minY + 28, width: w, height: 110), font(20, .medium), 0.95, wrap: true)
            return
        }
        let area = NSRect(x: x, y: r.minY + 10, width: w, height: 146)
        let used = put(t.head, area, font(12), 0.9, wrap: true)
        if used >= area.height - 16 {            // more than fits: the last line fades into the box
            NSGradient(starting: NSColor(srgbRed: 0.17, green: 0.17, blue: 0.19, alpha: 0), ending: NSColor(srgbRed: 0.17, green: 0.17, blue: 0.19, alpha: 0.95))?
                .draw(in: NSRect(x: r.minX, y: area.maxY - 20, width: r.width, height: 20), angle: 90)
        }
        put(t.count, NSRect(x: x, y: r.maxY - 24, width: 170, height: 15), font(11), 0.5, .left)
    }

    static func icon(_ name: String, folder: Bool) -> NSImage {
        if folder { return NSWorkspace.shared.icon(for: .folder) }
        return NSWorkspace.shared.icon(for: UTType(filenameExtension: FileKinds.ending(name)) ?? .data)
    }

    private static func files(_ f: FileFacts, in r: NSRect, status: String) {
        let x = r.minX + 14, w = r.width - 28
        func pic(_ i: NSImage, _ at: NSRect) { i.draw(in: at, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil) }
        if f.rows.count == 1, f.more == 0, let one = f.rows.first {
            pic(icon(one.name, folder: one.folder), NSRect(x: x, y: r.minY + 34, width: 56, height: 56))
            put(one.name, NSRect(x: x + 70, y: r.minY + 34, width: w - 70, height: 20), font(14, .semibold), 0.95, .left, middle: true)
            put(f.line, NSRect(x: x + 70, y: r.minY + 56, width: w - 70, height: 50), font(12), 0.65, .left, wrap: true)
        } else {
            put(f.title, NSRect(x: x, y: r.minY + 11, width: w, height: 18), font(13, .semibold), 0.95, .left)
            var y = r.minY + 34
            for row in f.rows {
                pic(icon(row.name, folder: row.folder), NSRect(x: x, y: y, width: 15, height: 15))
                put(row.name, NSRect(x: x + 22, y: y, width: w - 100, height: 16), font(12), 0.85, .left, middle: true)
                put(sizeText(row.size), NSRect(x: x + w - 74, y: y, width: 74, height: 16), font(12), 0.55, .right)
                y += 18
            }
            if f.more > 0 { put("and \(f.more.formatted()) more", NSRect(x: x + 22, y: y, width: w - 22, height: 16), font(12), 0.55, .left) }
        }
        put(status, NSRect(x: x, y: r.maxY - 44, width: w, height: 16), font(11, .medium), 0.8, .left)
    }

    /// A small label in the bottom corner.
    @discardableResult
    private static func tag(_ s: String, in r: NSRect, max most: CGFloat, right: Bool) -> CGFloat {
        let p = NSMutableParagraphStyle(); p.lineBreakMode = .byTruncatingMiddle
        let a = NSAttributedString(string: s, attributes: [.font: font(10.5, .medium), .foregroundColor: NSColor.white.withAlphaComponent(0.92), .paragraphStyle: p])
        let w = min(ceil(a.size().width), most) + 14
        let b = NSRect(x: right ? r.maxX - 6 - w : r.minX + 6, y: r.maxY - 24, width: w, height: 18)
        NSColor(srgbRed: 14 / 255, green: 14 / 255, blue: 18 / 255, alpha: 0.82).setFill()
        NSBezierPath(roundedRect: b, xRadius: 5, yRadius: 5).fill()
        a.draw(with: NSRect(x: b.minX + 7, y: b.minY + 2.5, width: b.width - 14, height: 14), options: [.usesLineFragmentOrigin])
        return w
    }

    // MARK: checks in the build

    private static func made(_ w: Int, _ h: Int, clear: Bool = false) -> CGImage {
        let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        if !clear {
            let g = CGGradient(colorsSpace: nil, colors: [CGColor(srgbRed: 0.98, green: 0.62, blue: 0.3, alpha: 1), CGColor(srgbRed: 0.1, green: 0.35, blue: 0.6, alpha: 1)] as CFArray, locations: nil)!
            c.drawLinearGradient(g, start: CGPoint(x: 0, y: h), end: .zero, options: [])
        }
        c.setFillColor(CGColor(srgbRed: 1, green: 0.95, blue: 0.75, alpha: 1))
        let d = CGFloat(min(w, h)) / 4
        c.fillEllipse(in: CGRect(x: CGFloat(w) * 0.6, y: CGFloat(h) * 0.6, width: d, height: d))
        return c.makeImage()!
    }

    static func samples() -> [(String, CopyPreview)] {
        let who = "Office PC"
        func pic(_ w: Int, _ h: Int, clear: Bool = false) -> CopyPreview { CopyPreview(.picture(made(w, h, clear: clear), w, h), who: who) }
        func files(_ l: [(name: String, size: Int, mtime: Int)], _ d: [String] = [], here: Bool = true) -> CopyPreview {
            let p = CopyPreview(.files(FileFacts(l, dirs: d)), who: who); p.here = here; return p
        }
        let long = (1...18).map { "Line \($0): the pump runs at 2,400 rpm with the bypass shut, so check it again when warm." }.joined(separator: "\n")
        let upright = CopyPreview(.picture(made(900, 1200), 900, 1200), who: "Mac's iPhone"); upright.apple = true
        typealias Entry = (name: String, size: Int, mtime: Int)
        var sixList: [Entry] = [("notes.txt", 900, 0), ("plan.pdf", 90_000, 0)]
        for i in 1...6 { sixList.append(("IMG_\(i).JPG", 900_000, 1_766_800_000_000)) }
        let six = files(sixList); six.image = made(1200, 900)
        var parts: [Entry] = [("Photos/a.jpg", 4_000_000, 0)]
        for i in 1...17 { parts.append(("Part \(i).step", i * 9_000_000, 0)) }
        var race: [Entry] = [("Race day/v1.mov", 900_000_000, 0), ("Race day/r.pdf", 9_000, 0)]
        for i in 1...142 { race.append(("Race day/p\(i).jpg", 3_000_000, 0)) }
        let unread = CopyPreview(.note("Photo from another Apple device. Paste to see it."), who: ""); unread.apple = true
        return [("wide", pic(1600, 700)), ("upright", upright), ("tiny", pic(32, 32)), ("clear", pic(200, 120, clear: true)), ("images", six),
                ("words", CopyPreview(.text(TextFacts("Gate code 4417#")), who: who)), ("text", CopyPreview(.text(TextFacts(long)), who: who)),
                ("arabic", CopyPreview(.text(TextFacts("مرحبا بالعالم، هذا نص منسوخ من جهاز آخر 🚤 ويظهر من اليمين إلى اليسار في المعاينة كما هو مكتوب.")), who: who)),
                ("link", CopyPreview(.text(TextFacts("https://www.macsboost.com/products/boost-gauge?variant=42#reviews")), who: who)),
                ("file", files([("Intercooler drawing revision 7 with every dimension marked for the shop.pdf", 3_355_443, 1_766_800_000_000)])),
                ("many", files(parts, ["Photos"], here: false)),
                ("folder", files(race, ["Race day"], here: false)),
                ("unread", unread)]
    }

    private final class Flipped: NSView {
        var p: CopyPreview!
        override var isFlipped: Bool { true }
        override func draw(_ r: NSRect) {
            NSColor(srgbRed: 0.13, green: 0.13, blue: 0.15, alpha: 1).setFill()
            bounds.fill()
            PreviewDrawing.draw(p, in: bounds.insetBy(dx: 8, dy: 8), engine: nil)
        }
    }

    /// Every kind of preview as PNGs (a layout check in the build).
    static func snapshot(to dir: String) {
        for (name, p) in samples() {
            let v = Flipped(frame: NSRect(x: 0, y: 0, width: 384, height: 206))
            v.p = p
            guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { continue }
            v.cacheDisplay(in: v.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("preview_\(name).png"))
        }
        print("copy previews:", samples().count)
    }
}
