// The card at the top of the page: the radar, and in its place, for 2 minutes, the copy that arrived; files to get; a
// transfer; or what this phone has sent. The same facts as in the desktop's hover (Preview.swift).
import SwiftUI
import UIKit

struct Card: View {
    @ObservedObject private var phone = Phone.shared
    @ObservedObject private var pages = Pages.shared
    @Environment(\.scenePhase) private var phase
    static let dark = Color(red: 32 / 255, green: 32 / 255, blue: 36 / 255)

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
            VStack(alignment: .leading, spacing: 10) {
                if phase != .active && phase != .inactive { Color.clear.frame(height: 200) }        // nothing to see in the app switcher
                else if let o = phone.offered, !o.over { OfferedCard(o: o) }
                else if let t = phone.engine.activeTransfer(), now() - t.started > 0.5 { TransferCard(t: t) }
                else if let p = phone.arrived, Date().timeIntervalSince(p.at) < CopyPreview.seconds { copy(p) }
                else if let p = phone.mine, Date().timeIntervalSince(p.at) < CopyPreview.seconds { PreviewBox(p: p).frame(height: 200) }
                else { RadarView(pairing: false).frame(height: 200).clipShape(RoundedRectangle(cornerRadius: 12)) }
                if let a = phone.asideNow {         // this phone's copy went across; a computer had one too (December 29, 2026)
                    HStack {
                        Text("\(a.from) had a copy too").font(.subheadline).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("Get") { _ = phone.getAside() }.buttonStyle(.bordered).accessibilityIdentifier("also")
                            .accessibilityLabel("Get the copy from \(a.from)")
                    }
                }
                if let o = phone.engine.olderOffer() {      // December 2026: a copy made over 2 minutes ago on a computer, fetched by hand
                    HStack {
                        Text(Older.text(name: o.name, age: o.age)).font(.subheadline).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("Get") { spawn { _ = phone.getOlder() } }.buttonStyle(.bordered).accessibilityIdentifier("older")
                            .accessibilityLabel("Get the copy from \(o.name)")
                    }
                }
                if phase == .active, let said = phone.didntWords() {     // December 2026: a copy that didn't go across, and why
                    Label(said, systemImage: "exclamationmark.circle.fill").font(.subheadline).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("didnt")
                }
                if let r = phone.ready, Date().timeIntervalSince(r.at) < Limits.offerWindow {
                    Text("Ready: \(r.title)").font(.headline).accessibilityIdentifier("ready")
                    Text("Keep ClipBridge open and paste on your computer.").font(.subheadline).foregroundStyle(.secondary)
                }
                // always one line, so that nothing below moves under a finger when something is copied
                Text(pages.working ? "Copying across…" : phone.newKind.map { "This phone has \($0)." } ?? "Nothing new on this phone.")
                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(1).accessibilityIdentifier("kind")
            }
            .onChange(of: phone.engine.activeTransfer() != nil || phone.ready != nil) { on in UIApplication.shared.isIdleTimerDisabled = on }
        }
    }

    @ViewBuilder private func copy(_ p: CopyPreview) -> some View {
        PreviewBox(p: p).frame(height: 200)
        if let i = phone.incoming() {
            Button { phone.put(i, "the Copy button on the card") } label: { Label("Copy", systemImage: "doc.on.doc").foregroundStyle(.white) }.buttonStyle(.borderedProminent)
                .accessibilityIdentifier("take")
        }
    }
}

/// A copy from another machine.
struct PreviewBox: View {
    let p: CopyPreview

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            RoundedRectangle(cornerRadius: 12).fill(Card.dark)
            Group {
                switch p.body {
                case .picture(let img, let w, let h): picture(img, w, h)
                case .text(let t): text(t)
                case .files(let f): if let img = p.image { picture(img, img.width, img.height) } else { files(f) }
                case .note(let s): Text(s).foregroundStyle(.white).padding()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            HStack {
                if let s = p.pictureTag { tag(s) }
                Spacer()
                tag(p.tag).accessibilityIdentifier("tag")
            }
            .padding(8)
        }
        .clipShape(RoundedRectangle(cornerRadius: 12)).environment(\.colorScheme, .dark)
    }

    private func tag(_ s: String) -> some View {
        Text(s).font(.caption2.weight(.medium)).lineLimit(1).foregroundStyle(.white)
            .padding(.horizontal, 8).padding(.vertical, 4).background(RoundedRectangle(cornerRadius: 6).fill(.black.opacity(0.75)))
    }

    /// Whole, never enlarged; a small one gets a thin border.
    private func picture(_ img: CGImage, _ w: Int, _ h: Int) -> some View {
        Image(decorative: img, scale: 1).resizable().interpolation(.high).aspectRatio(CGFloat(w) / CGFloat(max(1, h)), contentMode: .fit)
            .frame(maxWidth: CGFloat(w), maxHeight: CGFloat(h))
            .overlay(Rectangle().strokeBorder(.white.opacity(w < 340 && h < 200 ? 0.45 : 0)))
            .accessibilityElement().accessibilityLabel("A picture, \(w) by \(h)").accessibilityIdentifier("preview")
    }

    private func text(_ t: TextFacts) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let s = t.site {
                Text(s).font(.title2.bold()).lineLimit(1).truncationMode(.middle)
                Text(t.rest ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(4)
            } else {
                Text(t.head).font(t.lines <= 2 && t.chars <= 70 ? .title3.weight(.medium) : .footnote).lineLimit(9).accessibilityIdentifier("preview")
                if t.chars > 70 || t.lines > 2 { Text(t.count).font(.caption2).foregroundStyle(.secondary) }
            }
        }
        .foregroundStyle(.white).padding(14).padding(.bottom, 14).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private func files(_ f: FileFacts) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 10) {
                if f.rows.count == 1 { Image(systemName: icon(f.rows[0])).font(.largeTitle) }
                VStack(alignment: .leading, spacing: 3) {
                    Text(f.title).font(.headline).lineLimit(2).truncationMode(.middle).accessibilityIdentifier("preview")
                    if !f.line.isEmpty { Text(f.line).font(.caption).foregroundStyle(.secondary) }
                }
            }
            if f.rows.count > 1 {
                ForEach(Array(f.rows.enumerated()), id: \.offset) { _, r in
                    HStack { Image(systemName: icon(r)).frame(width: 18); Text(r.name).lineLimit(1).truncationMode(.middle); Spacer(); Text(sizeText(r.size)).foregroundStyle(.secondary) }.font(.caption)
                }
                if f.more > 0 { Text("and \(f.more.formatted()) more").font(.caption).foregroundStyle(.secondary) }
            }
        }
        .foregroundStyle(.white).padding(14).padding(.bottom, 14).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private func icon(_ r: FileFacts.Row) -> String {
        if r.folder { return "folder.fill" }
        switch FileKinds.of(r.name)?.0 {
        case "photo": return "photo"
        case "video": return "film"
        case "audio file": return "waveform"
        case "archive": return "doc.zipper"
        case nil: return "doc"
        default: return "doc.text"
        }
    }
}

/// A transfer's progress, with Cancel.
struct TransferCard: View {
    let t: Transfer
    var title: String?

    var body: some View {
        let who = t.peers.keys.map { Phone.shared.engine.nameOf($0) }.sorted().joined(separator: ", ")
        let note = t.peers.values.compactMap { $0.note }.first
        VStack(alignment: .leading, spacing: 8) {
            Text(title ?? (t.direction == "send" ? "Sending to \(who)" : "Getting it from \(who)")).font(.headline).lineLimit(1).truncationMode(.middle)
            ProgressView(value: t.fraction)
            Text("\(sizeText(t.doneBytes)) of \(sizeText(t.totalBytes)), \(sizeText(Int(t.rate())))/s" + (t.secondsLeft().map { $0 < 1 ? "" : ", \(Int($0.rounded())) s left" } ?? "")).font(.subheadline.monospacedDigit())
            if let note { Text(note.prefix(1).uppercased() + note.dropFirst()).font(.subheadline).foregroundStyle(.orange) }
            Button("Cancel", role: .destructive) { Phone.shared.engine.cancelTransfer(t.id) }.accessibilityIdentifier("cancel")
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading).background(RoundedRectangle(cornerRadius: 12).fill(Color.gray.opacity(0.15)))
    }
}

/// Files a computer has for this phone: Get Files, then where they should go.
struct OfferedCard: View {
    @ObservedObject var o: Offered
    @State private var saving = false
    @State private var sharing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if o.state == .getting, let t = o.transfer { TransferCard(t: t, title: o.title) } else { PreviewBox(p: o.preview).frame(height: 200) }
            switch o.state {
            case .waiting:
                Text(o.preview.status(Phone.shared.engine).map { $0.replacingOccurrences(of: "Sent when you paste", with: "Sent when you press Get Files") } ?? "").font(.subheadline).foregroundStyle(.secondary)
                Button { o.get() } label: { Label("Get Files", systemImage: "arrow.down.circle").foregroundStyle(.white) }.buttonStyle(.borderedProminent).accessibilityIdentifier("get")
            case .getting: Text("Keep ClipBridge open until it's done.").font(.subheadline).foregroundStyle(.secondary)
            case .failed(let why):
                Text(why).font(.subheadline).foregroundStyle(.orange)
                Button("Try Again") { o.get() }.accessibilityIdentifier("get")
            case .here:
                Text(o.said.isEmpty ? "It's here. ClipBridge keeps it for 15 minutes." : o.said).font(.subheadline).accessibilityIdentifier("said")
                Button("Choose Where It Goes…") { o.asking = true }.accessibilityIdentifier("where")
            }
            Button("Not Now", role: .cancel) { o.cancel(); Phone.shared.offered = nil }.font(.subheadline).buttonStyle(.borderless)
        }
        .buttonStyle(.borderless)
        .confirmationDialog("Where should it go?", isPresented: $o.asking, titleVisibility: .visible) {
            if o.fitsClipboard { Button("Clipboard") { o.toClipboard() } }
            if !o.media.isEmpty { Button(o.media.count == o.urls.count ? "Photos" : "Photos (the \(o.media.count) photos and videos)") { o.toPhotos() } }
            Button("Files") { saving = true }
            Button("Another App…") { sharing = true }
        }
        .sheet(isPresented: $saving) { FilesPicker(urls: o.urls) { ok in saving = false; if ok { o.said = "Saved to Files" } } }
        .sheet(isPresented: $sharing) { ShareSheet(urls: o.urls) }
    }
}

/// The radar of the desktop's hover: this phone in the middle, and the machines around it.
/// December 2026: like a real radar, a dot changes only when the beam passes it. This keeps what was painted at the
/// last pass. A machine that left isn't painted again, and fades out over one turn.
final class RadarTrack {
    static let turn: Double = 2                     // seconds for one turn of the beam
    private var shown: [String: RadarBlip] = [:], gone: [String: Date] = [:]
    private var lastBeam: Double = -1, lastAt = Date.distantPast

    static func angle(_ key: String) -> Double {    // fixed for a machine; it says nothing about where the machine is
        var h: UInt32 = 2166136261
        for x in key.utf8 { h = (h ^ UInt32(x)) &* 16777619 }
        return Double(h % 3600) / 3600 * 2 * .pi
    }

    /// `beam`: where the beam points now, from 0 to 2π. Returns each dot as it is to be drawn, with how much of it is left.
    func painted(_ live: [RadarBlip], beam: Double) -> [(blip: RadarBlip, left: Double)] {
        let t = Date()
        let fresh = lastBeam < 0 || t.timeIntervalSince(lastAt) > 1         // it was off screen: it starts from what is true now
        if fresh { shown = [:]; gone = [:]; for b in live { shown[b.key] = b } }
        let from = fresh ? beam : lastBeam
        func passed(_ key: String) -> Bool {
            let a = RadarTrack.angle(key)
            return from <= beam ? (a > from && a <= beam) : (a > from || a <= beam)
        }
        var keys = Set<String>()
        for b in live {
            keys.insert(b.key)
            if passed(b.key) { shown[b.key] = b; gone[b.key] = nil }
        }
        for k in Array(shown.keys) where !keys.contains(k) {
            if let g = gone[k] {
                if t.timeIntervalSince(g) > RadarTrack.turn { shown[k] = nil; gone[k] = nil }
            } else if passed(k) { gone[k] = t }
        }
        lastBeam = beam
        lastAt = t
        var out: [(blip: RadarBlip, left: Double)] = []
        for b in shown.values.sorted(by: { $0.key < $1.key }) {
            var left = 1.0
            if let g = gone[b.key] { left = max(0, 1 - t.timeIntervalSince(g) / RadarTrack.turn) }
            out.append((b, left))
        }
        return out
    }
}

struct RadarView: View {
    let pairing: Bool
    @State private var track = RadarTrack()
    @State private var blips: [RadarBlip] = []
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var look = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()      // (kept: made anew with every redraw it might never fire)

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: still)) { c in
            Canvas { g, size in draw(g, size, still ? 0.6 : c.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: RadarTrack.turn) / RadarTrack.turn * 2 * .pi) }
        }
        .background(Card.dark)
        .onAppear { blips = Phone.shared.engine.radar(pairing: pairing) }
        .onReceive(look) { _ in blips = Phone.shared.engine.radar(pairing: pairing) }
        .onReceive(Phone.shared.$tick) { _ in blips = Phone.shared.engine.radar(pairing: pairing) }       // a machine was removed, or came
        .accessibilityElement().accessibilityLabel(blips.isEmpty ? "Radar, nothing in range" : "Radar: " + blips.map { $0.label + ($0.link == nil ? ", away" : "") }.joined(separator: "; "))
        .accessibilityIdentifier("radar")
    }

    private func draw(_ g: GraphicsContext, _ size: CGSize, _ beam: Double) {
        let c = CGPoint(x: size.width / 2, y: size.height / 2), R = min(size.width, size.height) / 2 - 8
        for k in [0.18, 0.49, 0.80, 1.0] {          // where a machine answers in 1, 10 and 100 ms, and the rim
            g.stroke(Path(ellipseIn: CGRect(x: c.x - R * k, y: c.y - R * k, width: 2 * R * k, height: 2 * R * k)), with: .color(.white.opacity(0.13)))
        }
        var ticks = Path()                              // a mark every 30 degrees round the rim
        for i in 0..<12 {
            let a = Double(i) * .pi / 6
            ticks.move(to: CGPoint(x: c.x + (R - 4) * cos(a), y: c.y + (R - 4) * sin(a)))
            ticks.addLine(to: CGPoint(x: c.x + R * cos(a), y: c.y + R * sin(a)))
        }
        g.stroke(ticks, with: .color(.white.opacity(0.3)))
        var cross = Path()
        cross.move(to: CGPoint(x: c.x - R, y: c.y)); cross.addLine(to: CGPoint(x: c.x + R, y: c.y))
        cross.move(to: CGPoint(x: c.x, y: c.y - R)); cross.addLine(to: CGPoint(x: c.x, y: c.y + R))
        g.stroke(cross, with: .color(.white.opacity(0.13)))
        let blue = Color(red: 0.24, green: 0.76, blue: 1)
        if !still {
            var w = g
            w.translateBy(x: c.x, y: c.y); w.rotate(by: .radians(beam))
            let wake = Gradient(stops: [.init(color: .clear, location: 0), .init(color: .clear, location: 0.2), .init(color: blue.opacity(pairing ? 0.2 : 0.4), location: 1)])
            w.fill(Path(ellipseIn: CGRect(x: -R, y: -R, width: 2 * R, height: 2 * R)), with: .conicGradient(wake, center: .zero, angle: .zero))
            var l = Path(); l.move(to: .zero); l.addLine(to: CGPoint(x: R, y: 0))
            w.stroke(l, with: .color(blue.opacity(0.9)), lineWidth: 1.5)
        }
        g.fill(Path(ellipseIn: CGRect(x: c.x - 3.5, y: c.y - 3.5, width: 7, height: 7)), with: .color(.white))
        var taken: [CGRect] = []
        // Each dot as it was when the beam last passed it. (With Reduce Motion there is no beam: the dots as they are.)
        let dots: [(blip: RadarBlip, left: Double)] = still ? blips.map { ($0, 1.0) } : track.painted(blips, beam: beam)
        for d in dots.sorted(by: { ($0.blip.kind == "member" ? 1 : 0) < ($1.blip.kind == "member" ? 1 : 0) }) {
            let b = d.blip
            let a = RadarTrack.angle(b.key), at = CGPoint(x: c.x + R * b.radius * cos(a), y: c.y + R * b.radius * sin(a))
            // December 2026, the same on every system: yellow is a machine that isn't paired, green is the network (also with
            // Bluetooth beside it), blue is Bluetooth alone
            let color: Color = b.kind != "member" ? Color(red: 1, green: 0.86, blue: 0.16) : b.link == "bluetooth" ? blue : b.link == nil ? .white.opacity(0.35) : Color(red: 0.24, green: 0.82, blue: 0.35)
            let dim = (pairing && b.kind == "member" ? 0.45 : 1.0) * d.left
            g.fill(Path(ellipseIn: CGRect(x: at.x - 5, y: at.y - 5, width: 10, height: 10)), with: .color(color.opacity(dim)))
            let t = g.resolve(Text(b.link == nil && b.kind == "member" ? "\(b.label): away" : b.label).font(.caption.weight(.medium)).foregroundColor(.white.opacity(b.link == nil ? 0.5 : 0.95 * dim)))
            let s = t.measure(in: CGSize(width: size.width * 0.7, height: 40))
            var box = CGRect(x: at.x + 10, y: at.y - s.height / 2, width: s.width, height: s.height)
            if box.maxX > size.width - 6 { box.origin.x = max(6, at.x - 10 - s.width) }
            while taken.contains(where: { $0.intersects(box) }) && box.maxY + box.height < size.height { box.origin.y += box.height }
            taken.append(box)
            g.draw(t, in: box)
        }
    }
}

/// December 2026: the words for a copy made more than 2 minutes ago on another machine, which can be fetched by hand
/// (Engine.olderOffer): "Copied 6 min ago on Office PC". `age` in seconds. The same on every system.
enum Older {
    static func text(name: String, age: Double) -> String {
        "Copied \(max(1, Int(age / 60))) min ago on \(name)"
    }
}

/// December 2026: the words for a copy that didn't go across, the same on every system: the reason, and what to do.
enum DidntGo {
    static func text(_ nd: Engine.NotDelivered?) -> String {
        guard let nd = nd, let first = nd.peers.first else { return "" }
        if nd.direction == "in" { return "A copy from \(first.name) broke off before it arrived. Copy it again there." }
        let size = human(Double(nd.size))
        var order: [String] = []
        for p in nd.peers where !order.contains(p.why) { order.append(p.why) }
        var out: [String] = []
        for w in order.prefix(2) {
            let who = nd.peers.filter { $0.why == w }.map { $0.name }
            let many = who.count > 1
            let tail: String
            switch w {
            case "too big for bluetooth": tail = "\(size) is too big for Bluetooth. Put both on the same network."
            case "needs the network": tail = "files this size need the network. Put both on the same network."
            case "over the limit": tail = "\(size) is over the copy limit. Raise it in ClipBridge's settings."
            case "failed": tail = "the transfer broke off. Copy it again."
            case "gone": tail = many ? "they aren't connected now. They get the copy if they are back within 2 minutes."
                                     : "it isn't connected now. It gets the copy if it is back within 2 minutes."
            default: tail = w + "."
            }
            out.append("Didn't reach \(who.joined(separator: ", ")): \(tail)")
        }
        if order.count > 2 { out.append("and \(order.count - 2) more") }
        return out.joined(separator: " ")
    }
}
