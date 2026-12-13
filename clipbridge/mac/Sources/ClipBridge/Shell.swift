// The menu bar shell: paperclip, transfer bar, hover panel, menu, pairing prompts and the log window.
import AppKit
import LocalAuthentication

func human(_ n: Double) -> String {
    if n < 1024 { return String(format: "%.0f bytes", n) }
    if n < 1024 * 1024 { return String(format: "%.1f KB", n / 1024) }
    return String(format: "%.1f MB", n / 1024 / 1024)
}

func ago(_ t: TimeInterval) -> String {
    let d = max(0, now() - t)
    let f = DateFormatter()
    f.dateFormat = "h:mm a"
    let when = f.string(from: Date(timeIntervalSince1970: t))
    if d < 60 { return "just now, \(when)" }
    if d < 3600 { return "\(Int(d / 60)) min ago, \(when)" }
    return when
}

enum Art {
    /// The paperclip, standing upright, in an 18-point box at `origin` (drawn on a 24-point grid).
    static func paperclip(at origin: NSPoint, color: NSColor, slashed: Bool) {
        let ctx = NSGraphicsContext.current!.cgContext
        ctx.saveGState()
        ctx.translateBy(x: origin.x, y: origin.y)
        ctx.scaleBy(x: 18.0 / 24.0, y: 18.0 / 24.0)
        ctx.translateBy(x: 0, y: -0.9)                // the clip spans y 4.5 to 21.25: centre it in the box
        let p = CGMutablePath()                       // drawn with y up: the long outer loop, then the inner one
        p.move(to: CGPoint(x: 8, y: 17))
        p.addLine(to: CGPoint(x: 8, y: 8.5))
        p.addArc(center: CGPoint(x: 12, y: 8.5), radius: 4, startAngle: .pi, endAngle: 0, clockwise: false)
        p.addLine(to: CGPoint(x: 16, y: 18.5))
        p.addArc(center: CGPoint(x: 13.25, y: 18.5), radius: 2.75, startAngle: 0, endAngle: .pi, clockwise: false)
        p.addLine(to: CGPoint(x: 10.5, y: 9.5))
        p.addArc(center: CGPoint(x: 12, y: 9.5), radius: 1.5, startAngle: .pi, endAngle: 0, clockwise: false)
        p.addLine(to: CGPoint(x: 13.5, y: 16))
        ctx.addPath(p)
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(1.8)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.strokePath()
        ctx.restoreGState()
        if slashed {
            ctx.setStrokeColor(NSColor.systemRed.cgColor)
            ctx.setLineWidth(1.6)
            ctx.move(to: CGPoint(x: origin.x + 2, y: origin.y + 2))
            ctx.addLine(to: CGPoint(x: origin.x + 16, y: origin.y + 16))
            ctx.strokePath()
        }
    }

    /// Status item image: paperclip, then (during a transfer) the bar and optional time left.
    static func statusImage(state: String, bar: (fraction: Double, direction: String, state: String)?, time: String?, glow: Bool = false) -> NSImage {
        let barW: CGFloat = bar == nil ? 0 : 30
        let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        let timeW: CGFloat = time.map { ($0 as NSString).size(withAttributes: [.font: font]).width + 4 } ?? 0
        let size = NSSize(width: 20 + barW + timeW, height: 18)
        return NSImage(size: size, flipped: false) { _ in
            let base = NSColor.labelColor
            // 0.4.20: the paperclip itself turns green while the clipboard holds a copy from another machine
            let clip = glow ? NSColor.systemGreen : base
            paperclip(at: NSPoint(x: 1, y: 0), color: state == "ready" || glow ? clip : clip.withAlphaComponent(0.45), slashed: state == "paused")
            if let b = bar {
                let r = NSRect(x: 21, y: 5, width: 26, height: 8)
                (b.state == "failed" || b.state == "cancelled" ? NSColor.systemRed : base.withAlphaComponent(0.6)).setStroke()
                let frame = NSBezierPath(roundedRect: r, xRadius: 2, yRadius: 2)
                frame.lineWidth = 1
                frame.stroke()
                let w = (r.width - 3) * CGFloat(max(0, min(1, b.fraction)))
                let x = b.direction == "send" ? r.minX + 1.5 : r.maxX - 1.5 - w
                (b.state == "failed" || b.state == "cancelled" ? NSColor.systemRed : NSColor.controlAccentColor).setFill()
                NSBezierPath(roundedRect: NSRect(x: x, y: r.minY + 1.5, width: w, height: r.height - 3), xRadius: 1, yRadius: 1).fill()
            }
            if let t = time {
                (t as NSString).draw(at: NSPoint(x: 21 + barW + 2, y: 2), withAttributes: [.font: font, .foregroundColor: base])
            }
            return true
        }
    }
}

/// The hover panel: a chart and progress during a transfer; otherwise each member's connection in depth and the last
/// transfer. Shown on hover, and kept open by a left click on the paperclip.
/// 0.4.18: the paste notice under the paperclip: what was pasted, from where, and for files sent when pasted, a live
/// progress bar with a × to cancel.
final class NoticeView: NSView {
    weak var shell: Shell?
    var info: PasteInfo?
    var shownAt = Date(), endedAt: Date?
    var hovering = false
    override var isFlipped: Bool { true }
    var closeRect: NSRect { NSRect(x: bounds.width - 24, y: 6, width: 18, height: 18) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach { removeTrackingArea($0) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if closeRect.insetBy(dx: -4, dy: -4).contains(p) { shell?.closeNotice(cancel: true) }
    }

    var wantedSize: NSSize {
        var h: CGFloat = 60
        if info?.detail != nil { h += 17 }
        if info?.transfer != nil { h += 40 }
        return NSSize(width: 340, height: max(h, info?.thumb != nil ? 76 : 0))
    }

    override func draw(_ dirty: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
        guard let info = info else { return }
        var x: CGFloat = 12
        if let t = info.thumb {
            t.draw(in: NSRect(x: 10, y: 10, width: 56, height: 56), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            x = 76
        }
        let w = bounds.width - x - 30
        func text(_ s: String, _ y: CGFloat, _ font: NSFont, _ color: NSColor) {
            let st = NSMutableParagraphStyle(); st.lineBreakMode = .byTruncatingMiddle
            (s as NSString).draw(in: NSRect(x: x, y: y, width: w, height: 17), withAttributes: [.font: font, .foregroundColor: color, .paragraphStyle: st])
        }
        let tr = info.transfer
        let state = tr?.state ?? "done"
        let head = tr == nil ? "Ready to paste from \(info.from)"
            : state == "active" ? "Pasting from \(info.from)" : state == "done" ? "Pasted from \(info.from)" : "Paste stopped"
        text(head, 10, .systemFont(ofSize: 12, weight: .semibold), .labelColor)
        text(info.title, 28, .systemFont(ofSize: 12), .labelColor)
        var y: CGFloat = 46
        if let d = info.detail { text(d, y, .systemFont(ofSize: 11), .secondaryLabelColor); y += 17 }
        // the close button
        let c = closeRect
        NSColor.tertiaryLabelColor.setStroke()
        let xp = NSBezierPath(); xp.lineWidth = 1.5
        xp.move(to: NSPoint(x: c.minX + 5, y: c.minY + 5)); xp.line(to: NSPoint(x: c.maxX - 5, y: c.maxY - 5))
        xp.move(to: NSPoint(x: c.maxX - 5, y: c.minY + 5)); xp.line(to: NSPoint(x: c.minX + 5, y: c.maxY - 5))
        xp.stroke()
        // the bar: full for a quick paste, live for files sent when pasted
        let frac = tr?.fraction ?? 1
        let bar = NSRect(x: x, y: y + 2, width: bounds.width - x - 12, height: 6)
        NSColor.black.withAlphaComponent(0.15).setFill()
        NSBezierPath(roundedRect: bar, xRadius: 3, yRadius: 3).fill()
        (state == "failed" || state == "cancelled" ? NSColor.systemRed : NSColor.controlAccentColor).setFill()
        NSBezierPath(roundedRect: NSRect(x: bar.minX, y: bar.minY, width: max(6, bar.width * CGFloat(frac)), height: bar.height), xRadius: 3, yRadius: 3).fill()
        guard let t = tr else { return }
        var line: String
        if state == "active" {
            line = "\(human(Double(t.doneBytes))) of \(human(Double(t.totalBytes)))  ·  \(human(t.rate()))/s"
            if let left = t.secondsLeft() { line += "  ·  about \(Int(left.rounded())) s left" }
        } else if state == "done" {
            line = String(format: "Done: %@ in %.0f s", human(Double(t.doneBytes)), max(1, (t.finished ?? now()) - t.started))
        } else {
            line = state == "cancelled" ? "Cancelled" : "Stopped"
        }
        text(line, y + 14, .monospacedDigitSystemFont(ofSize: 11, weight: .regular), .secondaryLabelColor)
        if let n = t.peers.values.compactMap({ $0.note }).first, state == "active" { text(n, y + 30, .systemFont(ofSize: 11), .systemOrange) }
    }
}

final class HoverView: NSView {
    weak var shell: Shell?
    var pinned = false
    override var isFlipped: Bool { true }

    enum Style { case title, header, line, dim }

    /// The text rows, in order.
    func rows() -> [(String, Style)] {
        guard let sh = shell else { return [] }
        let e = sh.engine
        var out: [(String, Style)] = []
        if let tr = e.activeTransfer() {
            let who = tr.peers.map { "\(e.nameOf($0.key)) by \(pathName($0.value.path))" }.sorted().joined(separator: ", ")
            out.append(("\(tr.direction == "send" ? "Sending to" : "Receiving from") \(who)", .title))
            out.append((String(format: "%.0f%%  %@ of %@", tr.fraction * 100, human(Double(tr.doneBytes)), human(Double(tr.totalBytes)))
                        + "   \(human(tr.rate()))/s now, \(human(tr.avgRate()))/s average", .line))
            out.append((String(format: "%.0f s elapsed", now() - tr.started) + (tr.secondsLeft().map { String(format: ", %.0f s left", $0) } ?? ""), .line))
            out.append((describe(kind: tr.kind, size: tr.size, mime: tr.mime, s: tr.summary), .dim))
            if let n = tr.peers.values.compactMap({ $0.note }).first { out.append((n, .line)) }
            return out
        }
        let info = e.linkInfo()
        let up = info.filter { !$0.links.isEmpty }.count
        switch e.status() {
        case "off": out.append(("ClipBridge is off: no group yet", .title))
        case "paused": out.append(("ClipBridge is paused", .title))
        default: out.append(("ClipBridge is on: \(up) of \(info.count) \(info.count == 1 ? "machine" : "machines") connected", .title))
        }
        if let inv = e.inviteOpen() {
            out.append(("Invite code \(inv.code.prefix(4)) \(inv.code.suffix(4)), \(Int(inv.until - now())) s left", .line))
        }

        if !info.isEmpty {
            out.append(("Connections", .header))
            for m in info {
                let os = ["mac": "Mac", "windows": "Windows", "linux": "Linux"][m.os ?? ""].map { " (\($0))" } ?? ""
                guard !m.links.isEmpty else {
                    out.append(("\(m.name)\(os): not connected", .line))
                    if e.waitsForBle(m.id) { out.append(("    Bluetooth: waiting for it to connect to this Mac", .dim)) }
                    continue
                }
                let heard = m.links.map { Date().timeIntervalSince($0.lastRecv) }.min() ?? 0
                out.append(("\(m.name)\(os), heard \(Int(heard)) s ago", .line))
                for l in m.links { out.append(("    " + linkText(l, e), .dim)) }
                if !m.links.contains(where: { $0.kind == "bluetooth" }) && e.waitsForBle(m.id) {
                    out.append(("    Bluetooth: waiting for it to connect to this Mac", .dim))
                }
            }
        }

        out.append(("Last transfer", .header))
        if let lc = e.lastCopy {
            let who = lc.peers.map { e.nameOf($0) }.joined(separator: ", ")
            let verb = lc.direction == "received" ? "Received from" : "Sent to"
            out.append(("\(verb) \(who.isEmpty ? "nobody" : who)" + (lc.paths.isEmpty ? "" : " by \(lc.paths.map(pathName).joined(separator: ", "))")
                        + ", \(ago(lc.at))", .line))
            out.append((describe(kind: lc.kind, size: lc.size, mime: lc.mime, s: lc.summary), .dim))
            if lc.secs > 0 { out.append((String(format: "Took %.2f s, %@/s", lc.secs, human(lc.rate)), .dim)) }
            if let t = e.recentTransfers().filter({ $0.finished != nil }).max(by: { ($0.finished ?? 0) < ($1.finished ?? 0) }) {
                let results = t.peers.map { "\(e.nameOf($0.key)): \($0.value.state == "done" ? "delivered" : $0.value.state)"
                    + ($0.value.note.map { " (\($0))" } ?? "") }.sorted()
                if !results.isEmpty { out.append((results.joined(separator: ", "), .dim)) }
            }
        } else {
            out.append(("None yet", .dim))
        }

        out.append(("This Mac", .header))
        out.append(("Sending by " + (e.routeMode == "auto" ? "the fastest connection" : "\(pathName(e.routeMode)) only")
                    + ", copies kept \(Int(e.keepSeconds / 60)) min", .line))
        out.append(("Reachable from other networks: \(e.reachText)", .line))
        out.append(("Bluetooth: \(sh.ble.note)", .line))
        let linked = e.appleLinked().map { e.nameOf($0) }
        if !linked.isEmpty { out.append(("Apple sync with: " + linked.joined(separator: ", "), .line)) }
        if e.watchOnly { out.append(("Watch only: logging, sending nothing", .line)) }
        return out
    }

    /// Plain lines, for the menu's status rows and the accessibility text.
    func lines() -> [String] { rows().map { $0.0 } }

    private func pathName(_ p: String) -> String { ["network": "network", "bluetooth": "Bluetooth"][p] ?? p }

    /// One live link in depth: path, address, who connected, the last ping's round trip, traffic.
    private func linkText(_ l: Session, _ e: Engine) -> String {
        var t: String
        if l.kind == "network" {
            t = "Network" + (l.pipe.peerIP.map { " to \($0)" } ?? (l.remoteListen.map { " to \($0)" } ?? ""))
        } else {
            t = "Bluetooth, " + (l.initiator ? "this Mac connected" : "it connected to this Mac")
        }
        if let r = l.rttMs {
            t += String(format: ", ping %.0f ms", r)
            if l.kind == "bluetooth" { t += " (\(bleGrade(r)))" }
        }
        t += ", \(human(Double(l.recvBytes))) in, \(human(Double(l.sentBytes))) out"
        return t
    }

    /// The same grades the speed test uses.
    private func bleGrade(_ ms: Double) -> String { ms < 30 ? "fast" : ms <= 50 ? "ok" : "slow" }

    var wantedSize: NSSize {
        let chart: CGFloat = shell?.engine.activeTransfer() == nil ? 0 : 84
        let h = rows().reduce(CGFloat(0)) { $0 + ($1.1 == .header ? 22 : 17) }
        return NSSize(width: 420, height: h + 20 + chart + (pinned ? 14 : 0))
    }

    override func draw(_ dirty: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
        var y: CGFloat = 10
        if let tr = shell?.engine.activeTransfer() {
            let r = NSRect(x: 10, y: y, width: bounds.width - 20, height: 60)
            NSColor.black.withAlphaComponent(0.25).setFill()
            NSBezierPath(roundedRect: r, xRadius: 4, yRadius: 4).fill()
            let s = tr.samplesCopy()
            var pts: [(Double, Double)] = []
            if var prev = s.first {
                for x in s.dropFirst() where x.0 - prev.0 >= 0.25 {
                    pts.append((x.0, Double(x.1 - prev.1) / (x.0 - prev.0)))
                    prev = x
                }
            }
            if let top = pts.map({ $0.1 }).max(), top > 0, let span = pts.last?.0 {
                let path = NSBezierPath()
                for (i, p) in pts.enumerated() {
                    let pt = NSPoint(x: r.minX + 3 + CGFloat(p.0 / max(span, 1)) * (r.width - 6),
                                     y: r.maxY - 3 - CGFloat(p.1 / top) * (r.height - 8))
                    if i == 0 { path.move(to: pt) } else { path.line(to: pt) }
                }
                NSColor.controlAccentColor.setStroke()
                path.lineWidth = 1.5
                path.stroke()
                ("peak \(human(top))/s" as NSString).draw(at: NSPoint(x: r.minX + 4, y: r.minY + 2),
                    withAttributes: [.font: NSFont.systemFont(ofSize: 9), .foregroundColor: NSColor.secondaryLabelColor])
            }
            y += 66
            let bar = NSRect(x: 10, y: y, width: bounds.width - 20, height: 8)
            NSColor.labelColor.withAlphaComponent(0.15).setFill()
            NSBezierPath(roundedRect: bar, xRadius: 3, yRadius: 3).fill()
            NSColor.controlAccentColor.setFill()
            NSBezierPath(roundedRect: NSRect(x: bar.minX, y: bar.minY, width: bar.width * CGFloat(tr.fraction), height: 8), xRadius: 3, yRadius: 3).fill()
            y += 18
        }
        for (l, st) in rows() {
            if st == .header { y += 5 }
            let a: [NSAttributedString.Key: Any]
            switch st {
            case .title: a = [.font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.labelColor]
            case .header: a = [.font: NSFont.systemFont(ofSize: 10, weight: .semibold), .foregroundColor: NSColor.secondaryLabelColor]
            case .line: a = [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.labelColor]
            case .dim: a = [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor]
            }
            ((st == .header ? l.uppercased() : l) as NSString).draw(at: NSPoint(x: 12, y: y), withAttributes: a)
            y += 17
        }
        if pinned {
            ("Click the paperclip again to close" as NSString).draw(at: NSPoint(x: 12, y: y + 2), withAttributes: [
                .font: NSFont.systemFont(ofSize: 10), .foregroundColor: NSColor.tertiaryLabelColor])
        }
    }
}

final class Shell: NSObject, EngineUI, NSMenuDelegate {
    static let showNote = Notification.Name("com.macsboost.clipbridge-beta.show")
    let engine: Engine
    let clip: ClipboardWatcher = { ClipboardWatcher.cleanReceived(olderThan: 0); return ClipboardWatcher() }()
    var lan: Lan!
    var ble: Ble!
    var portmap: PortMapper!
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    private let hover = HoverView()
    private let notice = NoticeView()
    private let noticePanel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    private let menu = NSMenu()
    private var dirty = true
    private var hovering = false
    private var autoShown = false
    private var logWindow: NSWindow?
    private var logText: NSTextView?
    private var notePanel: NSPanel?
    private var noteLabel: NSTextField?

    init(store: Store, dir: URL) {
        engine = Engine(store: store, clip: clip, ui: nil)
        super.init()
        engine.ui = self
        engine.logURL = dir.appendingPathComponent("log.jsonl")
        clip.engine = engine
        lan = Lan(engine: engine)
        ble = Ble(engine: engine)
        portmap = PortMapper(engine: engine, port: lan.tcpPort)
        engine.portmap = portmap
        // 0.4.21: after sleep every link is dead though nothing says so yet: drop them so they are made again at once
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { [weak self] _ in
            guard let self else { return }
            let e = self.engine
            spawn { Thread.sleep(forTimeInterval: 1); e.woke() }       // a moment for the network to come back
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { [weak self] _ in
            self?.portmap.remove()                      // take the router forward away on quit
        }
        clip.start()

        menu.delegate = self
        if let b = item.button {               // as in BoostBar: a right click opens the menu, a left click keeps the panel open
            b.addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
            b.target = self
            b.action = #selector(buttonDown(_:))
            b.sendAction(on: [.leftMouseDown, .rightMouseDown])
        }
        hover.shell = self
        notice.shell = self
        noticePanel.contentView = notice
        noticePanel.isOpaque = false
        noticePanel.backgroundColor = .clear
        noticePanel.hasShadow = true
        noticePanel.level = .statusBar
        clip.onPaste = { [weak self] info in self?.showNotice(info) }
        panel.contentView = hover
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in self?.tick() }
        DistributedNotificationCenter.default().addObserver(forName: Shell.showNote, object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            if intv(self.engine.store.get("display_level")) < 2 { self.engine.store.set("display_level", 2) }
            self.dirty = true
            self.showLog()
        }
        engine.log(["what": "started", "note": "ClipBridge Beta \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"), macOS \(ProcessInfo.processInfo.operatingSystemVersionString)"])
    }

    // MARK: engine callbacks (any thread)
    func stateChanged() { dirty = true }
    func transfer(_ t: Transfer) { dirty = true }
    func removedFromGroup() { DispatchQueue.main.async { self.info("This Mac was removed from the group.") } }

    func log(_ line: [String: Any]) {
        DispatchQueue.main.async { self.appendLog(line) }
    }

    func joinRequest(peer: [String: Any], sas: String, respond: @escaping (Bool) -> Void) {
        DispatchQueue.main.async {
            let a = NSAlert()
            a.messageText = "\(strv(peer["name"])) wants to join"
            a.informativeText = "Check that it shows the same number:\n\n\(sas.prefix(3)) \(sas.suffix(3))"
            a.addButton(withTitle: "Approve")
            a.addButton(withTitle: "Don't Allow")
            NSApp.activate(ignoringOtherApps: true)
            respond(a.runModal() == .alertFirstButtonReturn)
        }
    }

    // MARK: bar
    private func shownTransfer() -> Transfer? {
        if let t = engine.activeTransfer() { return now() - t.started > 0.3 ? t : nil }
        return engine.recentTransfers().filter { t in
            guard let f = t.finished else { return false }
            return now() - f < 1.0 && f - t.started > 0.3
        }.max { ($0.finished ?? 0) < ($1.finished ?? 0) }
    }

    // MARK: 0.4.18: the paste notice
    func showNotice(_ info: PasteInfo) {
        let mode = engine.pasteNotice
        if mode == "off" || (mode == "slow" && info.transfer == nil) { return }
        notice.info = info
        notice.shownAt = Date()
        notice.endedAt = nil
        noticeTick()
    }

    func closeNotice(cancel: Bool) {
        if cancel, let t = notice.info?.transfer, t.state == "active" { engine.cancelTransfer(t.id); return }
        notice.info = nil
        noticePanel.orderOut(nil)
    }

    /// Shows, updates or hides the notice: a quick paste for 1.5 s; a transfer while it runs (with "only transfers over
    /// 1 second", once it has run that long), then 2 s after it is done, or 5 s after it stopped. Hovering keeps it.
    private func noticeTick() {
        guard let info = notice.info else { return }
        let t = info.transfer
        if let t = t, t.state != "active" {
            if notice.endedAt == nil {
                notice.endedAt = Date()
                if engine.pasteNotice == "slow" && !noticePanel.isVisible { closeNotice(cancel: false); return }
            }
        } else if t == nil && notice.endedAt == nil {
            notice.endedAt = notice.shownAt
        }
        let hold: TimeInterval = t == nil ? 1.5 : (t?.state == "done" ? 2 : 5)
        if let e = notice.endedAt, Date().timeIntervalSince(e) > hold, !notice.hovering { closeNotice(cancel: false); return }
        if engine.pasteNotice == "slow" && t?.state == "active" && Date().timeIntervalSince(notice.shownAt) < 1 { return }
        let size = notice.wantedSize
        var frame = NSRect(origin: .zero, size: size)
        if item.isVisible, let b = item.button, let w = b.window {
            let f = w.convertToScreen(b.convert(b.bounds, to: nil))
            var x = f.midX - size.width / 2
            if let s = w.screen { x = max(s.visibleFrame.minX + 4, min(x, s.visibleFrame.maxX - size.width - 4)) }
            let below = panel.isVisible ? panel.frame.minY : f.minY
            frame.origin = NSPoint(x: x, y: below - size.height - 6)
        } else if let s = NSScreen.main {                // the paperclip is hidden: the right end of the menu bar
            frame.origin = NSPoint(x: s.visibleFrame.maxX - size.width - 8, y: s.visibleFrame.maxY - size.height - 6)
        }
        noticePanel.setFrame(frame, display: true)
        notice.needsDisplay = true
        if !noticePanel.isVisible { noticePanel.orderFrontRegardless() }
    }

    private var glowing = false

    private func tick() {
        noticeTick()
        let g = clip.holdsRemote
        if g != glowing { glowing = g; dirty = true }
        let active = engine.activeTransfer()
        if active == nil && !dirty && !hovering && !hover.pinned { return }
        dirty = false
        let st = engine.status()
        let level = intv(engine.store.get("display_level"))
        // "Nothing in the bar" hides the paperclip. With no group yet it stays, so the menu is reachable; opening
        // the app again brings it back (see main.swift).
        item.isVisible = level >= 2 || engine.group == nil
        let show = level >= 2 ? shownTransfer() : nil
        var time: String?
        if level >= 3, let t = show, t.state == "active", let left = t.secondsLeft() { time = "\(Int(left))s" }
        let state = st == "off" ? "alone" : st
        item.button?.image = Art.statusImage(state: state, bar: show.map { ($0.fraction, $0.direction, $0.state) }, time: time, glow: glowing)
        item.button?.setAccessibilityLabel(accessibility(show))
        // hover panel
        let wantPanel = hovering || hover.pinned || (level >= 4 && active != nil && now() - (active?.started ?? 0) > 0.3)
        if wantPanel { autoShown = !hovering; showPanel() } else if panel.isVisible { panel.orderOut(nil) }
        if let inv = engine.inviteOpen() {
            note("Invite code\n\(inv.code.prefix(4)) \(inv.code.suffix(4))\n\(Int(inv.until - now())) s left. Type it on the other machine.", key: "invite")
        } else if noteKey == "invite" {
            closeNote()
        }
    }

    private func accessibility(_ t: Transfer?) -> String {
        guard let t = t, t.state == "active" else { return "ClipBridge, \(engine.status())" }
        let who = t.peers.keys.map { engine.nameOf($0) }.joined(separator: ", ")
        return "ClipBridge, \(t.direction == "send" ? "sending to" : "receiving from") \(who), \(Int(t.fraction * 100)) percent"
            + (t.secondsLeft().map { ", \(Int($0)) seconds left" } ?? "")
    }

    private func showPanel() {
        guard let b = item.button, let w = b.window else { return }
        let size = hover.wantedSize
        let f = w.convertToScreen(b.convert(b.bounds, to: nil))
        var x = f.midX - size.width / 2
        if let s = w.screen { x = max(s.visibleFrame.minX + 4, min(x, s.visibleFrame.maxX - size.width - 4)) }
        panel.setFrame(NSRect(x: x, y: f.minY - size.height - 4, width: size.width, height: size.height), display: true)
        hover.needsDisplay = true
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    @objc func mouseEntered(with event: NSEvent) { hovering = true; dirty = true }
    @objc func mouseExited(with event: NSEvent) { hovering = false; dirty = true }

    // MARK: clicks and menu
    @objc private func buttonDown(_ sender: Any?) {
        let e = NSApp.currentEvent
        if e?.type == .rightMouseDown || e?.modifierFlags.contains(.control) == true { openMenu(); return }
        hover.pinned.toggle()
        dirty = true
    }

    private func openMenu() {
        hover.pinned = false
        item.button?.action = nil              // the menu takes this click, not buttonDown
        item.menu = menu
        item.button?.performClick(nil)
    }

    func menuDidClose(_ menu: NSMenu) {
        item.menu = nil
        item.button?.action = #selector(buttonDown(_:))
    }

    private func header(_ t: String) -> NSMenuItem {           // BoostBar's section header
        let i = NSMenuItem(title: t.uppercased(), action: nil, keyEquivalent: "")
        i.attributedTitle = NSAttributedString(string: t.uppercased(), attributes: [
            .font: NSFont.systemFont(ofSize: 10, weight: .semibold), .foregroundColor: NSColor.secondaryLabelColor])
        i.isEnabled = false
        return i
    }

    private func mi(_ title: String, _ sel: Selector?, on: Bool = false, indent: Int = 0, rep: Any? = nil, tag: Int = 0) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: sel, keyEquivalent: "")
        it.target = self
        it.state = on ? .on : .off
        it.indentationLevel = indent
        it.representedObject = rep
        it.tag = tag
        if sel == nil { it.isEnabled = false }
        return it
    }

    private func sub(_ title: String, _ items: [NSMenuItem], indent: Int = 0) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        it.indentationLevel = indent
        let m = NSMenu()
        items.forEach { m.addItem($0) }
        it.submenu = m
        return it
    }

    /// The ClipBridge block, laid out as a section of BoostBar's right-click menu: a header, one line per member,
    /// the everyday switches, and everything else under "ClipBridge Settings". At integration BoostBar adds these
    /// same items to its own menu; the standalone beta adds only Quit below them.
    func clipBridgeMenuItems() -> [NSMenuItem] {
        let e = engine
        var out: [NSMenuItem] = [header("ClipBridge")]
        let info = e.linkInfo()
        switch e.status() {
        case "off": out.append(mi("Off: no group yet", nil, indent: 1))
        case "paused": out.append(mi("Paused", nil, indent: 1))
        default:
            if info.isEmpty { out.append(mi("On: no other machines yet", nil, indent: 1)) }
            for m in info.prefix(6) {
                let how = m.links.isEmpty ? "not connected" : m.links.map { $0.kind == "network" ? "network" : "Bluetooth" }.joined(separator: " + ")
                out.append(mi("\(m.name): \(how)", nil, indent: 1))
            }
        }
        if let lc = e.lastCopy {
            let who = lc.peers.map { e.nameOf($0) }.joined(separator: ", ")
            out.append(mi("Last: \(lc.direction == "received" ? "from" : "to") \(who.isEmpty ? "nobody" : who), \(ago(lc.at))", nil, indent: 1))
        }
        if let t = e.activeTransfer() { out.append(mi("Cancel Transfer", #selector(cancelTransfer), rep: t.id)) }
        out.append(mi("Pause ClipBridge", #selector(togglePause), on: e.store.bool("paused")))
        out.append(mi("Pair by Holding Keys…", #selector(pairByHolding)))
        out.append(mi("Add a Machine…", #selector(addMachine)))
        out.append(sub("Send By", [("auto", "Fastest Connection"), ("network", "Network Only"), ("bluetooth", "Bluetooth Only")].map {
            mi($0.1, #selector(setRoute(_:)), on: e.routeMode == $0.0, rep: $0.0) }))

        var set: [NSMenuItem] = []
        set.append(mi("Join a Group…", #selector(joinGroup)))
        if e.group != nil {
            set.append(sub("Machines in the Group", e.members().map { mi("Remove \(strv($0["name"]))…", #selector(removeMember(_:)), rep: strv($0["id"])) }
                           + [.separator(), mi("Leave Group…", #selector(leaveGroup))]))
        }
        set.append(.separator())
        set.append(mi("Reachable from Other Networks", #selector(toggleReachable), on: e.reachableEnabled))
        set.append(mi("Send Formatting with Text", #selector(toggleFormatting), on: !e.plainOnly))
        set.append(mi("No Limit on Files Sent When Pasted", #selector(toggleUnlimited), on: e.unlimitedFiles))
        set.append(sub("Notice", [("every", "Every Copy and Paste"), ("slow", "Only Transfers Over 1 Second"), ("off", "Off")].map {
            mi($0.1, #selector(setPasteNotice(_:)), on: e.pasteNotice == $0.0, rep: $0.0) }))
        set.append(sub("Keep Copies Available For", [(120, "2 Minutes (like Apple's own sync)"), (300, "5 Minutes"), (900, "15 Minutes")].map {
            mi($0.1, #selector(setKeep(_:)), on: Int(e.keepSeconds) == $0.0, tag: $0.0) }))
        set.append(sub("Largest Copy on the Network", Limits.networkChoicesMB.map {
            mi($0 == 1024 ? "1 GB" : "\($0) MB", #selector(setNetLimit(_:)), on: e.networkLimit == $0 * 1024 * 1024, tag: $0) }))
        set.append(sub("Show in Menu Bar", ["Nothing", "Paperclip and Bar", "Paperclip, Bar and Time Left", "Also Open the Chart by Itself"].enumerated().map {
            mi($0.element, #selector(setLevel(_:)), on: intv(e.store.get("display_level")) == $0.offset + 1, tag: $0.offset + 1) }))
        set.append(.separator())
        set.append(mi("Speed Test…", #selector(speedTest)))
        set.append(mi("Show Log…", #selector(showLog)))
        set.append(mi("Export Log…", #selector(exportLog)))
        set.append(mi("Show Content in Log", #selector(toggleContent), on: e.showContent))
        set.append(mi("Watch Only (log, send nothing)", #selector(toggleWatch), on: e.watchOnly))
        set.append(mi("Bluetooth Trace (5 min)", #selector(toggleTrace), on: e.tracing))
        out.append(sub("ClipBridge Settings", set))
        return out
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        hovering = false
        panel.orderOut(nil)
        menu.removeAllItems()
        clipBridgeMenuItems().forEach { menu.addItem($0) }
        menu.addItem(.separator())
        menu.addItem(mi("Quit ClipBridge Beta", #selector(quit)))
    }

    @objc private func setPasteNotice(_ s: NSMenuItem) { engine.store.set("paste_notice", (s.representedObject as? String) ?? "every") }
    @objc private func toggleFormatting() { engine.store.set("plain_only", !engine.plainOnly) }
    @objc private func toggleUnlimited() { engine.store.set("unlimited_files", !engine.unlimitedFiles) }
    @objc private func togglePause() { engine.store.set("paused", !engine.store.bool("paused")); dirty = true }
    @objc private func toggleWatch() { engine.watchOnly.toggle(); dirty = true }
    @objc private func toggleContent() { engine.showContent.toggle() }
    @objc private func toggleTrace() { engine.traceToggle(); dirty = true }
    @objc private func setRoute(_ s: NSMenuItem) { engine.store.set("route_mode", s.representedObject as? String ?? "auto"); dirty = true }
    @objc private func setNetLimit(_ s: NSMenuItem) { engine.store.set("network_limit_mb", s.tag) }

    private var speedWindow: SpeedWindow?

    @objc private func speedTest() {
        if speedWindow == nil { speedWindow = SpeedWindow(engine: engine) }
        speedWindow?.show()
    }

    @objc private func setKeep(_ s: NSMenuItem) { engine.store.set("keep_time", s.tag) }
    @objc private func setLevel(_ s: NSMenuItem) { engine.store.set("display_level", s.tag); dirty = true }
    @objc private func quit() { NSApp.terminate(nil) }
    @objc private func cancelTransfer(_ s: NSMenuItem) { if let id = s.representedObject as? String { engine.cancelTransfer(id) } }

    private var holdWindow: HoldWindow?

    /// 0.4.21: the pairing screen. Like Add a Machine, it asks for Touch ID or the password first.
    @objc private func pairByHolding() {
        let open = { DispatchQueue.main.async {
            if let w = self.holdWindow, w.isOpen { w.front(); return }
            self.holdWindow = HoldWindow(engine: self.engine) { [weak self] in self?.dirty = true }
        } }
        let ctx = LAContext()
        var err: NSError?
        if ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) {
            ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "pair a machine with ClipBridge") { ok, _ in if ok { open() } }
        } else {
            open()
        }
    }

    @objc private func addMachine() {
        let ctx = LAContext()
        var err: NSError?
        let start = { DispatchQueue.main.async { _ = self.engine.startInvite(); self.dirty = true } }
        if ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) {
            ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "add a machine to your ClipBridge group") { ok, _ in
                if ok { start() }
            }
        } else {
            start()
        }
    }

    @objc private func removeMember(_ s: NSMenuItem) {
        guard let id = s.representedObject as? String else { return }
        if confirm("Remove \(engine.nameOf(id)) from the group?", "It will be refused by every other machine from now on.") {
            spawn { self.engine.removeMember(id) }
        }
    }

    @objc private func leaveGroup() {
        if confirm("Leave the group?", "This Mac stops sharing its clipboard. The other machines keep theirs.") {
            spawn { self.engine.leaveGroup() }
        }
    }

    @objc private func joinGroup() {
        let a = NSAlert()
        a.messageText = "Join a group"
        a.informativeText = "On a machine already in the group choose Add a Machine, then type its code here."
        let code = NSTextField(frame: NSRect(x: 0, y: 30, width: 260, height: 24))
        code.placeholderString = "Invite code"
        let ip = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        ip.placeholderString = "Optional: that machine's IP address"
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 54))
        box.addSubview(code); box.addSubview(ip)
        a.accessoryView = box
        a.addButton(withTitle: "Join")
        a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = code
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn, C.normalizeCode(code.stringValue).count == 8 else { return }
        let c = code.stringValue, addr = ip.stringValue.trimmingCharacters(in: .whitespaces)
        note("Looking for the other machine…", key: "join")
        spawn {
            let onSas: (String, [String: Any]) -> Void = { sas, peer in
                DispatchQueue.main.async {
                    self.note("Joining \(strv(peer["name"]))\n\(sas.prefix(3)) \(sas.suffix(3))\nCheck this number on that machine, then press Approve there.", key: "join")
                }
            }
            var res: String
            if !addr.isEmpty {
                if let p = self.lan.findInvite(C.inviteKey(c), timeout: 5, address: (addr, Lan.port)) {
                    res = self.engine.joinWithPipe(p, ikey: C.inviteKey(c), onSas: onSas) ? "ok" : "failed"
                } else { res = "not found" }
            } else {
                res = self.engine.join(code: c, onSas: onSas)
            }
            DispatchQueue.main.async {
                self.closeNote()
                self.info(["ok": "Joined.",
                           "failed": "Joining did not complete: it was declined, timed out, or the numbers did not match.",
                           "not found": "No machine with that code was found. If both machines are on the same network, this network may block machines from talking to each other. Try Bluetooth range or a phone hotspot."][res] ?? res)
            }
        }
    }

    @objc private func toggleReachable() { engine.setReachable(!engine.reachableEnabled); dirty = true }

    // MARK: small windows
    private var noteKey = ""

    private func note(_ text: String, key: String) {
        if notePanel == nil {
            let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 130), styleMask: [.titled, .closable, .utilityWindow, .nonactivatingPanel],
                            backing: .buffered, defer: false)
            p.title = "ClipBridge"
            p.level = .floating
            p.isReleasedWhenClosed = false
            let l = NSTextField(wrappingLabelWithString: "")
            l.frame = NSRect(x: 16, y: 12, width: 328, height: 106)
            l.alignment = .center
            l.font = .systemFont(ofSize: 15, weight: .medium)
            p.contentView?.addSubview(l)
            p.center()
            notePanel = p
            noteLabel = l
        }
        noteKey = key
        noteLabel?.stringValue = text
        if notePanel?.isVisible == false { notePanel?.orderFrontRegardless() }
    }

    private func closeNote() { noteKey = ""; notePanel?.orderOut(nil) }

    private func info(_ text: String) {
        let a = NSAlert()
        a.messageText = "ClipBridge"
        a.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }

    private func confirm(_ title: String, _ text: String) -> Bool {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.addButton(withTitle: "OK")
        a.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        return a.runModal() == .alertFirstButtonReturn
    }

    static func format(_ line: [String: Any]) -> String {
        let keys = ["what", "src", "kind", "peer_name", "size", "sha", "ctr", "clip_counter", "counter_after_read", "read_ms", "types",
                    "secs", "rate", "to", "note", "content"]
        let t = strv(line["time"])
        return String(t.suffix(12)) + "  " + keys.compactMap { k in line[k].map { "\(k)=\($0)" } }.joined(separator: "  ")
    }

    private func appendLog(_ line: [String: Any]) {
        guard let tv = logText, let st = tv.textStorage else { return }
        st.append(NSAttributedString(string: Shell.format(line) + "\n", attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular), .foregroundColor: NSColor.labelColor]))
        tv.scrollToEndOfDocument(nil)
    }

    @objc private func showLog() {
        if logWindow == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 480), styleMask: [.titled, .closable, .resizable, .miniaturizable],
                             backing: .buffered, defer: false)
            w.title = "ClipBridge Log"
            w.isReleasedWhenClosed = false
            let scroll = NSTextView.scrollableTextView()
            scroll.frame = w.contentView!.bounds
            scroll.autoresizingMask = [.width, .height]
            w.contentView?.addSubview(scroll)
            logText = scroll.documentView as? NSTextView
            logText?.isEditable = false
            w.center()
            logWindow = w
            engine.logSnapshot().suffix(500).forEach { appendLog($0) }
        }
        NSApp.activate(ignoringOtherApps: true)
        logWindow?.makeKeyAndOrderFront(nil)
    }

    @objc private func exportLog() {
        let p = NSSavePanel()
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        p.nameFieldStringValue = "clipbridge-log-\(strv(engine.me["name"]).replacingOccurrences(of: " ", with: "_"))-\(f.string(from: Date())).jsonl"
        NSApp.activate(ignoringOtherApps: true)
        guard p.runModal() == .OK, let url = p.url else { return }
        let text = engine.logSnapshot().compactMap { (try? JSONSerialization.data(withJSONObject: $0)).map { String(decoding: $0, as: UTF8.self) } }
            .joined(separator: "\n") + "\n"
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }
}


func rateText(_ v: Double?) -> String {
    guard let v = v, v > 0 else { return "-" }
    return v >= 1_048_576 ? String(format: "%.2f MB/s", v / 1_048_576) : String(format: "%.1f KB/s", v / 1024)
}

/// Live speed test: choose a machine, test the network or Bluetooth link, watch it run.
final class SpeedWindow: NSObject {
    let engine: Engine
    private let win: NSWindow
    private let who = NSPopUpButton()
    private let net = NSButton(title: "Test Network (10 MB)", target: nil, action: nil)
    private let ble = NSButton(title: "Test Bluetooth (256 KB)", target: nil, action: nil)
    private let both = NSButton(title: "Test Both Roles", target: nil, action: nil)
    private let role = NSPopUpButton()
    private let roleKeys = ["auto", "me", "other"]
    private let halt = NSButton(title: "Stop", target: nil, action: nil)
    private let links = NSTextField(labelWithString: "")
    private let status = NSTextField(labelWithString: "")
    private let live = NSTextField(labelWithString: " ")
    private let bar = NSProgressIndicator()
    private let results = NSTextView()
    private var running = false
    private var stop = false
    private var ids: [String] = []

    init(engine: Engine) {
        self.engine = engine
        win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 380), styleMask: [.titled, .closable, .resizable],
                       backing: .buffered, defer: false)
        super.init()
        win.title = "ClipBridge Speed Test"
        win.isReleasedWhenClosed = false
        for (b, sel) in [(net, #selector(testNet)), (ble, #selector(testBle)), (both, #selector(testBoth)), (halt, #selector(doStop))] {
            b.target = self; b.action = sel; b.bezelStyle = .rounded
        }
        who.target = self; who.action = #selector(refresh)
        both.toolTip = "Bluetooth test with the current side connecting, then with the other side connecting"
        role.addItems(withTitles: ["Automatic", "This Mac connects", "The other machine connects"])
        role.selectItem(at: roleKeys.firstIndex(of: engine.bleRoleSetting) ?? 0)
        role.target = self; role.action = #selector(setRole)
        live.font = .monospacedDigitSystemFont(ofSize: 22, weight: .semibold)
        bar.isIndeterminate = false; bar.minValue = 0; bar.maxValue = 1; bar.style = .bar
        results.isEditable = false
        results.font = .systemFont(ofSize: 12)
        let scroll = NSScrollView()
        scroll.documentView = results
        scroll.hasVerticalScroller = true
        results.autoresizingMask = [.width]
        let buttons = NSStackView(views: [net, ble, both, halt])
        let top = NSStackView(views: [NSTextField(labelWithString: "Machine"), who])
        let roleRow = NSStackView(views: [NSTextField(labelWithString: "Bluetooth role (testing)"), role])
        let stack = NSStackView(views: [top, buttons, roleRow, links, status, bar, live, scroll])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        stack.translatesAutoresizingMaskIntoConstraints = false
        win.contentView = NSView()
        win.contentView!.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: win.contentView!.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: win.contentView!.trailingAnchor),
            stack.topAnchor.constraint(equalTo: win.contentView!.topAnchor),
            stack.bottomAnchor.constraint(equalTo: win.contentView!.bottomAnchor),
            bar.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -28),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -28),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 120),
            who.widthAnchor.constraint(greaterThanOrEqualToConstant: 300),
        ])
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self = self, self.win.isVisible, !self.running else { return }
            self.refresh()
        }
    }

    func show() {
        who.removeAllItems()
        ids = engine.members().map { strv($0["id"]) }
        for m in engine.members() { who.addItem(withTitle: strv(m["name"])) }
        refresh()
        win.center()
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    private var mid: String? { who.indexOfSelectedItem >= 0 && who.indexOfSelectedItem < ids.count ? ids[who.indexOfSelectedItem] : nil }

    @objc private func refresh() {
        guard let m = mid else {
            links.stringValue = "No other machine in the group yet."
            net.isEnabled = false; ble.isEnabled = false; both.isEnabled = false; halt.isEnabled = false
            return
        }
        let n = engine.hasSession(m, kind: "network"), b = engine.hasSession(m, kind: "bluetooth")
        links.stringValue = "Network: \(n ? "connected" : "not connected")     Bluetooth: \(b ? "connected" : "not connected")     Copies go by: \((engine.route(m) ?? "nothing").capitalized)"
        net.isEnabled = n && !running
        ble.isEnabled = b && !running
        both.isEnabled = b && !running
        halt.isEnabled = running
    }

    @objc private func setRole() {
        let v = roleKeys[max(0, role.indexOfSelectedItem)]
        spawn { self.engine.setBleRoleSetting(v) }
    }

    @objc private func testBoth() {
        guard let m = mid, !running else { return }
        running = true; stop = false
        refresh()
        let name = engine.nameOf(m)
        spawn {
            let out = self.engine.speedTestBothRoles(m, progress: { phase, done, total, rate, _, note in
                DispatchQueue.main.async {
                    self.status.stringValue = "Bluetooth: \(phase) \(done / 1024) of \(total / 1024) KB" + (note.isEmpty ? "" : "  (\(note))")
                    self.bar.doubleValue = total > 0 ? Double(done) / Double(total) : 0
                    self.live.stringValue = rateText(rate)
                }
            }, cancelled: { self.stop })
            let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
            var lines = ["\(f.string(from: Date()))  Bluetooth, both roles:"]
            for o in out {
                if let r = o.result, let p = r.pingMs {
                    lines.append("    \(o.who): ping \(Int(p)) ms, to \(name) \(rateText(r.up)), from \(name) \(rateText(r.down))")
                } else {
                    lines.append("    \(o.who): " + (self.engine.lastSpeedNote ?? "not tested"))
                }
            }
            DispatchQueue.main.async {
                self.results.textStorage?.append(NSAttributedString(string: lines.joined(separator: "\n") + "\n",
                    attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.labelColor]))
                self.status.stringValue = self.stop ? "Stopped." : "Done."
                self.running = false
                self.refresh()
            }
        }
    }

    @objc private func testNet() { start("network") }
    @objc private func testBle() { start("bluetooth") }
    @objc private func doStop() { stop = true }

    private func start(_ kind: String) {
        guard let m = mid, !running else { return }
        running = true; stop = false
        refresh()
        let name = engine.nameOf(m), title = kind == "network" ? "Network" : "Bluetooth"
        let words = ["ping": "Round trip", "up": "Sending", "down": "Receiving"]
        spawn {
            let r = self.engine.speedTest(m, kind: kind, progress: { phase, done, total, rate, el, note in
                DispatchQueue.main.async {
                    if phase == "ping" {
                        self.status.stringValue = "\(title) to \(name): \(note)"
                        self.bar.doubleValue = 0
                        return
                    }
                    self.status.stringValue = String(format: "%@ to %@: %@ %.2f of %.2f MB, %.1f s", title, name, words[phase] ?? phase,
                                                     Double(done) / 1_048_576, Double(total) / 1_048_576, el) + (note.isEmpty ? "" : "  (\(note))")
                    self.bar.doubleValue = total > 0 ? Double(done) / Double(total) : 0
                    self.live.stringValue = "\(words[phase] ?? phase) \(rateText(rate))"
                }
            }, cancelled: { self.stop })
            let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
            var line = "\(f.string(from: Date()))  \(title) to \(name): "
            if let r = r {
                let sz = { (n: Int) in n >= 1_048_576 ? "\(n / 1_048_576) MB" : "\(n / 1024) KB" }
                line += r.pingMs.map { String(format: "ping %.0f ms, ", $0) } ?? "ping failed, "
                line += "sending \(rateText(r.up)) (\(sz(r.upSize))), receiving \(rateText(r.down)) (\(sz(r.downSize)))"
                if r.fallback { line += ". Slow link: tested with the smaller size." }
                if kind == "bluetooth", let up = r.up, up > 0 { line += String(format: " A 4 MB copy would take about %.0f s.", 4 * 1_048_576 / up) }
            } else {
                line += self.engine.lastSpeedNote ?? "not connected by \(kind)."
            }
            DispatchQueue.main.async {
                self.results.textStorage?.append(NSAttributedString(string: line + "\n", attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.labelColor]))
                self.status.stringValue = self.stop ? "Stopped." : "Done."
                self.running = false
                self.refresh()
            }
        }
    }
}


/// 0.4.21: the pairing screen for pairing by holding keys. It reads keys only while it is in front, so it needs no
/// keyboard permission.
final class HoldWindow: NSObject, NSWindowDelegate {
    private let engine: Engine
    private let changed: () -> Void
    private let win: NSWindow
    private let ready = NSTextField(labelWithString: "")
    private let result = NSTextField(wrappingLabelWithString: "")
    private let tracker = Hold.Tracker()
    private var monitor: Any?
    private var timer: Timer?
    private(set) var isOpen = true

    init(engine: Engine, changed: @escaping () -> Void) {
        self.engine = engine
        self.changed = changed
        win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 230), styleMask: [.titled, .closable],
                       backing: .buffered, defer: false)
        super.init()
        win.title = "Pair by Holding Keys"
        win.isReleasedWhenClosed = false
        win.delegate = self
        let head = NSTextField(labelWithString: "Open this screen on both machines.")
        head.font = .boldSystemFont(ofSize: 14)
        let steps = NSTextField(wrappingLabelWithString: "Put two fingers on any two letter keys, say F and J. Press them on both "
            + "machines at the same moment, hold for a second or two, then let go of both together.")
        ready.textColor = .secondaryLabelColor
        result.font = .boldSystemFont(ofSize: 13)
        let stack = NSStackView(views: [head, steps, ready, result])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let v = NSView()
        v.addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: v.leadingAnchor), stack.trailingAnchor.constraint(equalTo: v.trailingAnchor),
                                     stack.topAnchor.constraint(equalTo: v.topAnchor), steps.widthAnchor.constraint(equalToConstant: 400),
                                     result.widthAnchor.constraint(equalToConstant: 400)])
        win.contentView = v
        engine.openHold()
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] ev in
            guard let self, ev.window === self.win else { return ev }
            let code = Hold.scan(mac: ev.keyCode)
            if ev.type == .keyDown { self.tracker.keyDown(code, ev.timestamp) }
            else if let got = self.tracker.keyUp(code, ev.timestamp) { self.release(got.0, got.1) }
            return nil                                       // swallowed: no beep
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick() }
        tick()
        win.center()
        front()
    }

    func front() {
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    private func tick() {
        let n = engine.holdReady().count
        ready.stringValue = n == 0 ? "Waiting for the other machine to open its pairing screen…"
            : n == 1 ? "1 other machine is ready." : "\(n) other machines are ready: close all but one."
    }

    private func release(_ keys: [Int], _ ms: Int) {
        result.stringValue = "Pairing…"
        engine.holdRelease(keys: keys, ms: ms) { [weak self] r, note in
            DispatchQueue.main.async {
                guard let self else { return }
                self.result.stringValue = r == "paired" ? "Paired with \(note)." : note
                self.changed()
                if r == "paired" || r == "closed" {
                    DispatchQueue.main.asyncAfter(deadline: .now() + (r == "paired" ? 1.5 : 2.5)) { self.win.close() }
                }
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        isOpen = false
        timer?.invalidate()
        if let m = monitor { NSEvent.removeMonitor(m) }
        monitor = nil
        engine.closeHold()
        changed()
    }
}
