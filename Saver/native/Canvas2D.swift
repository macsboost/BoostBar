import AppKit
import CoreText

/// Plays back what the Watercraft Racing script drew on a 2D canvas (Saver/watercraft/native.js records each call)
/// into a CoreGraphics bitmap, so its painted textures — signs, buoys, the blimp's skin and its LED screen — look as
/// they do in the browser.
final class Canvas2D {
    /// The images a canvas can draw from: the MacsBoost fish and wordmark (by name), and other canvases (by id).
    var image: (_ name: String) -> CGImage? = { _ in nil }
    var canvas: (_ id: Int) -> CGImage? = { _ in nil }
    var blob: (_ id: Int) -> [UInt8]? = { _ in nil }

    private struct State {
        var fill: Any = "#000000", stroke: Any = "#000000"
        var lineWidth: CGFloat = 1, join = "miter", cap = "butt", miter: CGFloat = 10
        var font = "10px sans-serif", align = "start", baseline = "alphabetic", spacing: CGFloat = 0
        var alpha: CGFloat = 1, comp = "source-over"
        var shadowColor = "rgba(0,0,0,0)", shadowBlur: CGFloat = 0, shadowX: CGFloat = 0, shadowY: CGFloat = 0
        var dash: [CGFloat] = []
        var m = CGAffineTransform.identity
    }

    // MARK: colours

    private static let named: [String: UInt32] = [
        "black": 0x000000, "white": 0xffffff, "red": 0xff0000, "green": 0x008000, "blue": 0x0000ff, "yellow": 0xffff00, "orange": 0xffa500,
        "gray": 0x808080, "grey": 0x808080, "silver": 0xc0c0c0, "navy": 0x000080, "gold": 0xffd700, "lime": 0x00ff00, "cyan": 0x00ffff, "magenta": 0xff00ff,
    ]
    /// A CSS colour as sRGB components and alpha.
    static func color(_ s: String) -> (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat) {
        let t = s.trimmingCharacters(in: .whitespaces).lowercased()
        if t == "transparent" { return (0, 0, 0, 0) }
        if t.hasPrefix("#") {
            let h = String(t.dropFirst())
            var v = UInt64(h, radix: 16) ?? 0
            switch h.count {
            case 3: return (CGFloat((v >> 8) & 15) / 15, CGFloat((v >> 4) & 15) / 15, CGFloat(v & 15) / 15, 1)
            case 4: return (CGFloat((v >> 12) & 15) / 15, CGFloat((v >> 8) & 15) / 15, CGFloat((v >> 4) & 15) / 15, CGFloat(v & 15) / 15)
            case 8: let a = CGFloat(v & 255) / 255; v >>= 8; return (CGFloat((v >> 16) & 255) / 255, CGFloat((v >> 8) & 255) / 255, CGFloat(v & 255) / 255, a)
            default: return (CGFloat((v >> 16) & 255) / 255, CGFloat((v >> 8) & 255) / 255, CGFloat(v & 255) / 255, 1)
            }
        }
        if let open = t.firstIndex(of: "("), let close = t.lastIndex(of: ")") {
            let fn = t[..<open], parts = t[t.index(after: open)..<close].split(whereSeparator: { $0 == "," || $0 == " " || $0 == "/" }).map(String.init)
            func num(_ i: Int, _ scale: CGFloat) -> CGFloat {
                guard i < parts.count else { return i == 3 ? 1 : 0 }
                let p = parts[i]
                if p.hasSuffix("%") { return (CGFloat(Double(p.dropLast()) ?? 0) / 100) }
                return CGFloat(Double(p) ?? 0) / scale
            }
            if fn.hasPrefix("rgb") { return (num(0, 255), num(1, 255), num(2, 255), num(3, 1)) }
            if fn.hasPrefix("hsl") {
                let h = (CGFloat(Double(parts.first?.replacingOccurrences(of: "deg", with: "") ?? "0") ?? 0) / 360).truncatingRemainder(dividingBy: 1)
                let sat = num(1, 100), l = num(2, 100), a = num(3, 1)
                func f(_ n: CGFloat) -> CGFloat { let k = (n + h * 12).truncatingRemainder(dividingBy: 12); return l - sat * min(l, 1 - l) * max(-1, min(k - 3, 9 - k, 1)) }
                return (f(0), f(8), f(4), a)
            }
        }
        if let v = named[t] { return (CGFloat((v >> 16) & 255) / 255, CGFloat((v >> 8) & 255) / 255, CGFloat(v & 255) / 255, 1) }
        return (0, 0, 0, 1)
    }
    static func cg(_ s: String) -> CGColor { let c = color(s); return CGColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: c.a) }

    // MARK: fonts

    /// A CSS font ("italic 900 100px Helvetica, Arial, sans-serif") as a CoreText font, and whether italic has to be slanted on.
    static func font(_ css: String) -> (font: CTFont, slant: Bool) {
        var italic = false, weight = 400, size: CGFloat = 10
        var rest = Substring(css)
        while let sp = rest.firstIndex(of: " ") {
            let w = rest[..<sp]
            if w == "italic" || w == "oblique" { italic = true }
            else if w == "bold" { weight = 700 }
            else if let n = Int(w) { weight = n }
            else if w.hasSuffix("px"), let n = Double(w.dropLast(2)) { size = CGFloat(n); rest = rest[rest.index(after: sp)...]; break }
            else if w == "normal" || w == "small-caps" {} else { break }
            rest = rest[rest.index(after: sp)...]
        }
        let families = rest.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"'")) }
        var traits: CTFontSymbolicTraits = []
        if weight >= 600 { traits.insert(.traitBold) }
        if italic { traits.insert(.traitItalic) }
        for fam in families {
            let name = fam == "sans-serif" ? "Helvetica" : fam == "serif" ? "Times" : fam == "monospace" ? "Menlo" : fam
            let base = CTFontCreateWithName(name as CFString, size, nil)
            let got = CTFontCopyFamilyName(base) as String
            guard got.caseInsensitiveCompare(name) == .orderedSame || name == "Helvetica" else { continue }   // (CoreText hands back a stand-in for a family it hasn't got)
            if traits.isEmpty { return (base, false) }
            if let f = CTFontCreateCopyWithSymbolicTraits(base, size, nil, traits, traits) { return (f, false) }
            if italic, let f = CTFontCreateCopyWithSymbolicTraits(base, size, nil, traits.subtracting(.traitItalic), traits.subtracting(.traitItalic)) { return (f, true) }
            return (base, italic)
        }
        return (CTFontCreateWithName("Helvetica" as CFString, size, nil), italic)
    }
    private static var lineCache: [String: (CTLine, CGFloat, Bool, CGFloat, CGFloat)] = [:]
    /// A line of text, its advance width, whether to slant it, and the font's ascent and descent.
    static func line(_ text: String, font css: String, spacing: CGFloat, color: CGColor?) -> (line: CTLine, width: CGFloat, slant: Bool, ascent: CGFloat, descent: CGFloat) {
        let (f, slant) = font(css)
        var attrs: [NSAttributedString.Key: Any] = [NSAttributedString.Key(kCTFontAttributeName as String): f]
        if spacing != 0 { attrs[NSAttributedString.Key(kCTKernAttributeName as String)] = spacing }
        if let color { attrs[NSAttributedString.Key(kCTForegroundColorAttributeName as String)] = color } else { attrs[NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String)] = true }
        let l = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
        let w = CGFloat(CTLineGetTypographicBounds(l, nil, nil, nil))
        return (l, w, slant, CTFontGetAscent(f), CTFontGetDescent(f))
    }
    /// What the script's measureText() gets: the same width the text will be drawn at.
    static func measure(font css: String, text: String, spacing: String) -> Double {
        let key = css + "\u{1}" + spacing + "\u{1}" + text
        if let c = lineCache[key] { return Double(c.1) }
        let l = line(text, font: css, spacing: CGFloat(Double(spacing.replacingOccurrences(of: "px", with: "")) ?? 0), color: nil)
        if lineCache.count > 4000 { lineCache.removeAll() }
        lineCache[key] = (l.line, l.width, l.slant, l.ascent, l.descent)
        return Double(l.width)
    }

    // MARK: playback

    /// Draws a canvas's recorded calls into a new bitmap. `linear` tags the pixels as linear light (for textures the
    /// scene reads as data rather than as colour).
    func render(width: Int, height: Int, ops: [[Any]], linear: Bool = false) -> CGImage? {
        guard width > 0, height > 0 else { return nil }
        let space = linear ? CGColorSpace(name: CGColorSpace.linearSRGB)! : CGColorSpace(name: CGColorSpace.sRGB)!
        guard let c = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let base = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: CGFloat(height))   // canvas space: y runs down
        c.concatenate(base)
        c.setShouldAntialias(true)
        c.interpolationQuality = .high
        var s = State(), stack: [State] = []
        var dpath = CGMutablePath()   // the current path, in canvas pixels (each point placed by the transform current when it was added)
        func apply() {
            c.setLineWidth(s.lineWidth)
            c.setLineJoin(s.join == "round" ? .round : s.join == "bevel" ? .bevel : .miter)
            c.setLineCap(s.cap == "round" ? .round : s.cap == "square" ? .square : .butt)
            c.setMiterLimit(s.miter)
            c.setAlpha(s.alpha)
            c.setBlendMode(Self.blend(s.comp))
            c.setLineDash(phase: 0, lengths: s.dash)
            let sc = Self.color(s.shadowColor)
            if sc.a > 0 && (s.shadowBlur > 0 || s.shadowX != 0 || s.shadowY != 0) {
                c.setShadow(offset: CGSize(width: s.shadowX, height: -s.shadowY), blur: s.shadowBlur, color: Self.cg(s.shadowColor))
            } else { c.setShadow(offset: .zero, blur: 0, color: nil) }
        }
        // The context stays in canvas pixels (y down) throughout; the canvas's own transform (s.m) is applied to each
        // point of a path as it is added, and to the context only for the moment a stroke, text or image is drawn.
        func setM(_ m: CGAffineTransform) { s.m = m }
        func num(_ v: Any) -> CGFloat { if let n = v as? NSNumber { return CGFloat(n.doubleValue) }; return CGFloat(Double(((v as? String) ?? "").trimmingCharacters(in: .whitespaces)) ?? 0) }
        func pt(_ x: Any, _ y: Any) -> CGPoint { CGPoint(x: num(x), y: num(y)) }
        func set(_ k: String, _ v: Any) {
            switch k {
            case "fillStyle": s.fill = v
            case "strokeStyle": s.stroke = v
            case "lineWidth": s.lineWidth = num(v)
            case "lineJoin": s.join = v as? String ?? "miter"
            case "lineCap": s.cap = v as? String ?? "butt"
            case "miterLimit": s.miter = num(v)
            case "font": s.font = v as? String ?? s.font
            case "textAlign": s.align = v as? String ?? "start"
            case "textBaseline": s.baseline = v as? String ?? "alphabetic"
            case "letterSpacing": s.spacing = CGFloat(Double((v as? String ?? "0").replacingOccurrences(of: "px", with: "")) ?? 0)
            case "globalAlpha": s.alpha = num(v)
            case "globalCompositeOperation": s.comp = v as? String ?? "source-over"
            case "shadowColor": s.shadowColor = v as? String ?? "rgba(0,0,0,0)"
            case "shadowBlur": s.shadowBlur = num(v)
            case "shadowOffsetX": s.shadowX = num(v)
            case "shadowOffsetY": s.shadowY = num(v)
            default: break
            }
        }
        /// Fills (or strokes) the current path with a style: a colour or a gradient.
        func paint(_ style: Any, stroke: Bool, rule: String = "nonzero", shape: CGPath? = nil) {
            let p = shape ?? dpath
            let fillRule: CGPathFillRule = rule == "evenodd" ? .evenOdd : .winding
            let local = CGMutablePath(); local.addPath(p, transform: s.m.inverted())   // the path in the canvas's current transform (for the pen)
            c.saveGState()
            if let col = style as? String {
                if stroke { c.concatenate(s.m); c.addPath(local); c.setStrokeColor(Self.cg(col)); c.strokePath() }
                else { c.addPath(p); c.setFillColor(Self.cg(col)); c.fillPath(using: fillRule) }
            } else if let g = style as? [String: Any], let kind = g["g"] as? String, let cs = g["c"] as? [NSNumber], let stops = g["s"] as? [[Any]], !stops.isEmpty {
                c.concatenate(s.m)
                c.addPath(local)
                if stroke { c.replacePathWithStrokedPath(); c.clip() } else { c.clip(using: fillRule) }
                let colors = stops.map { Self.cg($0.count > 1 ? ($0[1] as? String ?? "#000") : "#000") } as CFArray
                var locs = stops.map { CGFloat(($0.first as? NSNumber)?.doubleValue ?? 0) }
                if let grad = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors, locations: &locs) {
                    let v = cs.map { CGFloat($0.doubleValue) }
                    if kind == "lin", v.count >= 4 {
                        c.drawLinearGradient(grad, start: CGPoint(x: v[0], y: v[1]), end: CGPoint(x: v[2], y: v[3]), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
                    } else if v.count >= 6 {
                        c.drawRadialGradient(grad, startCenter: CGPoint(x: v[0], y: v[1]), startRadius: v[2], endCenter: CGPoint(x: v[3], y: v[4]), endRadius: v[5],
                                             options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
                    }
                }
            }
            c.restoreGState()
        }
        func text(_ t: String, _ x: CGFloat, _ y: CGFloat, _ maxW: CGFloat, stroke: Bool) {
            let style = stroke ? s.stroke : s.fill
            var col: CGColor
            if let str = style as? String { col = Self.cg(str) }
            else if let g = style as? [String: Any], let st = g["s"] as? [[Any]], let first = st.first, first.count > 1 { col = Self.cg(first[1] as? String ?? "#000") }
            else { col = Self.cg("#000") }
            let l = Self.line(t, font: s.font, spacing: s.spacing, color: stroke ? nil : col)
            var w = l.width, sx: CGFloat = 1
            if maxW >= 0, w > maxW, w > 0 { sx = maxW / w; w = maxW }
            var ox = x
            switch s.align { case "center": ox -= w / 2; case "right", "end": ox -= w; default: break }
            var by = y
            switch s.baseline {
            case "middle": by += (l.ascent - l.descent) / 2
            case "top": by += l.ascent
            case "hanging": by += l.ascent * 0.8
            case "bottom", "ideographic": by -= l.descent
            default: break
            }
            c.saveGState()
            c.concatenate(s.m)
            c.translateBy(x: ox, y: by); c.scaleBy(x: sx, y: 1)
            c.textMatrix = CGAffineTransform(a: 1, b: 0, c: l.slant ? 0.21 : 0, d: -1, tx: 0, ty: 0)   // (glyphs stand up in the y-down canvas; synthetic italic where the face has none)
            c.textPosition = .zero
            if stroke { c.setTextDrawingMode(.stroke); c.setStrokeColor(col) } else { c.setTextDrawingMode(.fill); c.setFillColor(col) }
            CTLineDraw(l.line, c)
            c.restoreGState()
        }
        func draw(_ img: CGImage, _ a: [CGFloat]) {
            let iw = CGFloat(img.width), ih = CGFloat(img.height)
            var src = CGRect(x: 0, y: 0, width: iw, height: ih), dst: CGRect
            switch a.count {
            case 2: dst = CGRect(x: a[0], y: a[1], width: iw, height: ih)
            case 4: dst = CGRect(x: a[0], y: a[1], width: a[2], height: a[3])
            case 8: src = CGRect(x: a[0], y: a[1], width: a[2], height: a[3]); dst = CGRect(x: a[4], y: a[5], width: a[6], height: a[7])
            default: return
            }
            var im = img
            if src != CGRect(x: 0, y: 0, width: iw, height: ih) { guard let cr = img.cropping(to: src.integral) else { return }; im = cr }
            c.saveGState()
            c.concatenate(s.m)
            c.translateBy(x: dst.minX, y: dst.maxY); c.scaleBy(x: 1, y: -1)
            c.draw(im, in: CGRect(x: 0, y: 0, width: dst.width, height: dst.height))
            c.restoreGState()
        }
        apply()
        for op in ops {
            guard let name = op.first as? String else { continue }
            let a = Array(op.dropFirst())
            switch name {
            case "state":
                c.clear(CGRect(x: 0, y: 0, width: width, height: height))
                s = State(); stack = []
                if let st = a.first as? [String: Any] { for (k, v) in st { set(k, v) } }
                if a.count > 1, let m = a[1] as? [NSNumber], m.count == 6 { setM(CGAffineTransform(a: CGFloat(m[0].doubleValue), b: CGFloat(m[1].doubleValue), c: CGFloat(m[2].doubleValue), d: CGFloat(m[3].doubleValue), tx: CGFloat(m[4].doubleValue), ty: CGFloat(m[5].doubleValue))) }
                apply()
            case "save": stack.append(s); c.saveGState()
            case "restore": if let p = stack.popLast() { s = p; c.restoreGState(); apply() }
            case "transform": if a.count == 6 { setM(CGAffineTransform(a: num(a[0]), b: num(a[1]), c: num(a[2]), d: num(a[3]), tx: num(a[4]), ty: num(a[5])).concatenating(s.m)) }
            case "setTransform": if a.count == 6 { setM(CGAffineTransform(a: num(a[0]), b: num(a[1]), c: num(a[2]), d: num(a[3]), tx: num(a[4]), ty: num(a[5]))) }
            case "set": if a.count == 2, let k = a[0] as? String { set(k, a[1]); apply() }
            case "setLineDash": s.dash = (a.first as? [NSNumber] ?? []).map { CGFloat($0.doubleValue) }; c.setLineDash(phase: 0, lengths: s.dash)
            case "clearRect":
                let p = CGMutablePath(); p.addRect(CGRect(x: num(a[0]), y: num(a[1]), width: num(a[2]), height: num(a[3])), transform: s.m)
                c.saveGState(); c.setBlendMode(.clear); c.setAlpha(1); c.setShadow(offset: .zero, blur: 0, color: nil)
                c.addPath(p); c.fillPath(); c.restoreGState()
            case "fillRect", "strokeRect":
                let r = CGRect(x: num(a[0]), y: num(a[1]), width: num(a[2]), height: num(a[3]))
                let p = CGMutablePath(); p.addRect(r, transform: s.m)
                paint(name == "fillRect" ? s.fill : s.stroke, stroke: name == "strokeRect", shape: p)
            case "beginPath": dpath = CGMutablePath()
            case "closePath": if !dpath.isEmpty { dpath.closeSubpath() }
            case "moveTo": dpath.move(to: pt(a[0], a[1]), transform: s.m)
            case "lineTo": if dpath.isEmpty { dpath.move(to: pt(a[0], a[1]), transform: s.m) } else { dpath.addLine(to: pt(a[0], a[1]), transform: s.m) }
            case "rect": dpath.addRect(CGRect(x: num(a[0]), y: num(a[1]), width: num(a[2]), height: num(a[3])), transform: s.m)
            case "roundRect":
                let r = CGRect(x: num(a[0]), y: num(a[1]), width: num(a[2]), height: num(a[3])).standardized, rad = min(num(a[4]), r.width / 2, r.height / 2)
                dpath.addRoundedRect(in: r, cornerWidth: max(rad, 0), cornerHeight: max(rad, 0), transform: s.m)
            case "arc":
                dpath.addArc(center: pt(a[0], a[1]), radius: max(num(a[2]), 0), startAngle: num(a[3]), endAngle: num(a[4]), clockwise: (a[5] as? Bool) ?? false, transform: s.m)
            case "arcTo": dpath.addArc(tangent1End: pt(a[0], a[1]), tangent2End: pt(a[2], a[3]), radius: max(num(a[4]), 0), transform: s.m)
            case "ellipse":
                let t = CGAffineTransform(scaleX: max(num(a[2]), 1e-6), y: max(num(a[3]), 1e-6)).concatenating(CGAffineTransform(rotationAngle: num(a[4])))
                    .concatenating(CGAffineTransform(translationX: num(a[0]), y: num(a[1]))).concatenating(s.m)
                dpath.addArc(center: .zero, radius: 1, startAngle: num(a[5]), endAngle: num(a[6]), clockwise: (a[7] as? Bool) ?? false, transform: t)
            case "quadraticCurveTo": dpath.addQuadCurve(to: pt(a[2], a[3]), control: pt(a[0], a[1]), transform: s.m)
            case "bezierCurveTo": dpath.addCurve(to: pt(a[4], a[5]), control1: pt(a[0], a[1]), control2: pt(a[2], a[3]), transform: s.m)
            case "fill": if !dpath.isEmpty { paint(s.fill, stroke: false, rule: a.first as? String ?? "nonzero") }
            case "stroke": if !dpath.isEmpty { paint(s.stroke, stroke: true) }
            case "clip":
                if dpath.isEmpty { c.clip(to: .zero) } else { c.addPath(dpath); c.clip(using: (a.first as? String) == "evenodd" ? .evenOdd : .winding) }
            case "fillText", "strokeText":
                if a.count >= 4 { text(a[0] as? String ?? "", num(a[1]), num(a[2]), num(a[3]), stroke: name == "strokeText") }
            case "drawImage":
                guard let src = a.first as? [String: Any] else { break }
                let img: CGImage? = (src["img"] as? String).flatMap { image($0) } ?? ((src["canvas"] as? NSNumber).flatMap { canvas($0.intValue) })
                if let img { draw(img, a.dropFirst().map { num($0) }) }
            case "putImageData":
                guard let b = a.first as? [String: Any], let id = (b["blob"] as? NSNumber)?.intValue, let w = (b["w"] as? NSNumber)?.intValue, let h = (b["h"] as? NSNumber)?.intValue,
                      let bytes = blob(id), bytes.count >= w * h * 4,
                      let prov = CGDataProvider(data: Data(bytes) as CFData),
                      let img = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: space,
                                        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), provider: prov, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { break }
                c.saveGState()   // (pixels go straight in: no transform, no blending, no shadow)
                c.setBlendMode(.copy); c.setAlpha(1); c.setShadow(offset: .zero, blur: 0, color: nil)
                c.translateBy(x: num(a[1]), y: num(a[2]) + CGFloat(h)); c.scaleBy(x: 1, y: -1)
                c.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
                c.restoreGState()
            default: break
            }
        }
        return c.makeImage()
    }

    private static func blend(_ op: String) -> CGBlendMode {
        switch op {
        case "source-in": return .sourceIn
        case "source-out": return .sourceOut
        case "source-atop": return .sourceAtop
        case "destination-over": return .destinationOver
        case "destination-in": return .destinationIn
        case "destination-out": return .destinationOut
        case "destination-atop": return .destinationAtop
        case "lighter": return .plusLighter
        case "copy": return .copy
        case "xor": return .xor
        case "multiply": return .multiply
        case "screen": return .screen
        case "overlay": return .overlay
        case "darken": return .darken
        case "lighten": return .lighten
        default: return .normal
        }
    }
}
