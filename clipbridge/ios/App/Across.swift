// Copy Across: one press, whichever way the copy needs to go.
import Foundation
import UIKit

enum Way: String { case get, send, nothing }

/// What one press does. The last copy wins (Mac, December 29, 2026). The phone's clipboard says only that it changed,
/// not when, so what is on it is taken for the last thing copied: when both sides have something new the phone's goes
/// across, and the computer's is kept for the Get line on the card.
func decide(phoneChanged: Bool, otherHasNew: Bool) -> Way {
    switch (phoneChanged, otherHasNew) {
    case (true, _): return .send
    case (false, true): return .get
    case (false, false): return .nothing
    }
}

struct Outcome {
    let way: Way
    let message: String
    var clip: PhoneClip?            // what belongs on the clipboard now, when it came from another machine
}

extension Phone {
    /// With `putItself` the app writes the clipboard; otherwise the caller (a shortcut) does.
    /// December 2026: `ask` is no longer called. With something new on both sides the phone's copy wins (December 29; for
    /// one day before, the computer's did), and the computer's is set aside for Get. `auto`: the app was opened and nobody
    /// pressed anything, so what is the group's newest copy already isn't sent again. `waitedSince`: the phone's copy was
    /// read then and has waited for a machine to link; a computer's copy made after that is the last one, and wins.
    func across(_ mine: PhoneClip, route: String, putItself: Bool, auto: Bool = false, waitedSince: TimeInterval? = nil,
                ask: (String) async throws -> Bool) async throws -> Outcome {
        let t0 = Date()
        begin("Copy Across, \(route)")
        defer { end() }
        if bluetoothOn { engine.transports.forEach { $0.groupChanged() } }     // look for the members' Bluetooth now
        note("copy across", "\(route); the phone has \(mine.words); app process \(String(format: "%.1f", Date().timeIntervalSince(launched))) s old")
        func done(_ way: Way, _ message: String, _ clip: PhoneClip? = nil) -> Outcome {
            note("copy across", "\(way.rawValue): \(message) In \(Int(Date().timeIntervalSince(t0) * 1000)) ms")
            show(message)
            return Outcome(way: way, message: message, clip: clip)
        }
        guard paired else { return done(.nothing, "Pair with a computer first, in ClipBridge.") }
        // Wi-Fi answers in well under a second or not at all. Bluetooth, the helper, needs some seconds to find a machine.
        let linked = await background { self.freshLinks(self.patience) }
        guard linked > 0 else { return done(.nothing, Phone.nobody) }
        await background { self.waitForIncoming(15) }
        let theirs = incoming()
        if let i = theirs, same(mine, i.clip) { seen(mine); handled(i); return done(.nothing, "Already on both") }
        var new = !isOld(mine)
        if new, let t = waitedSince, let i = theirs, i.at > t {
            new = false
            seen(mine)
            note("copy across", "\(i.from) made a copy while this phone's waited for a machine: that one is the last, and wins")
        }
        if new, auto, let why = known(mine) {       // opened, and the group has it: nothing to send, but a computer's copy still comes
            new = false
            seen(mine)
            note("copy across", "not sent: \(why)")
            if theirs == nil { return done(.nothing, why.contains("earlier") ? "This went across before. Copy Across sends it again." : "Already on your machines") }
        }
        let way = decide(phoneChanged: new, otherHasNew: theirs != nil)
        if way == .send, let i = theirs { note("copy across", "\(i.from) and this phone both have something new: the phone's copy is taken for the last one, and wins") }
        switch way {
        case .get:
            let i = theirs!
            if case .other(let what) = i.clip { handled(i); return done(.nothing, "\(i.from) copied \(what).") }
            if putItself {
                guard put(i, "Copy Across, \(route)") else { return done(.get, "iOS didn't let ClipBridge write the clipboard.") }
            } else { seen(i.clip); handled(i) }
            return done(.get, "From \(i.from)", i.clip)
        case .send:
            if case .locked = mine {
                // The other machine's copy stays on offer: nothing was sent, so the next press may still choose it.
                return done(.nothing, "iOS didn't let \(Phone.appName) read this phone's copy. In the app, tap Paste to send it. To allow it always: Settings, Apps, \(Phone.appName), Paste from Other Apps, Allow.")
            }
            if case .other(let what) = mine { return done(.nothing, "This phone has \(what).") }
            show(mine, "This phone")
            let n = await background { self.send(mine, 60) }
            guard n > 0 else { return done(.send, "It couldn't be sent.") }
            show(mine, "Sent \u{00B7} \(n) machine\(n == 1 ? "" : "s")")
            seen(mine, sent: putItself)             // a shortcut puts the clipboard back itself, which looks like copying again
            if let i = theirs { setAside(i) }       // the phone's was the last copy; the computer's can still be got
            if let r = largeReady(mine) { return done(.send, r) }
            return done(.send, "Sent to \(n) machine\(n == 1 ? "" : "s")")
        default:
            return done(.nothing, whyNothing(mine))
        }
    }

    /// The app was opened with something new on the phone: read it (iOS may ask, once per copy) and send it. When no machine
    /// answers, it is sent as soon as one links, for 2 minutes while the app stays open.
    func sendOnOpening(ask: @escaping (String) async throws -> Bool) async -> Outcome? {
        lastSent = false
        let count = await MainActor.run { UIPasteboard.general.changeCount }
        let mine = await background { self.read("the app was opened") }
        if case .locked = mine {
            await MainActor.run { self.refused = count }        // not asked about this copy again; the page offers Apple's Paste button
            return nil
        }
        guard mine.key != nil else { await MainActor.run { self.countAsSeen() }; return nil }
        if fromApple, engine.members().contains(where: { strv($0["platform"]) == "mac" }) {       // a Mac's own copy, by Apple's clipboard
            seen(mine)
            note("opened", "the copy came from another Apple device: not sent back")
            return nil
        }
        let end = now() + 120, readAt = now()
        var waited = false
        while true {
            let r = try? await across(mine, route: "the app was opened", putItself: true, auto: true, waitedSince: waited ? readAt : nil, ask: ask)
            guard let r, r.message == Phone.nobody else { lastSent = r?.way == .send; return r }
            if driven { return r }
            show(mine, "This phone")
            show("Not connected. It goes across if a machine answers in the next 2 minutes.")
            waited = true
            while engine.linkInfo().allSatisfy({ $0.links.isEmpty }) {
                let go = await MainActor.run { UIPasteboard.general.changeCount == count && self.inFront }
                if !go || now() > end { return r }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }
    static let nobody = "None of your machines answered."

    /// Why this isn't a new copy for the group, or nil. It is the group's newest copy; or, only when iOS says the clipboard's
    /// content came from another Apple device, one that went round in the last day. Anything else found on the phone's
    /// clipboard is taken for the last thing copied (December 29, 2026), also an earlier copy made again on purpose.
    func known(_ c: PhoneClip) -> String? {
        let round = fromApple
        switch c {
        case .text(let s): return engine.knownCopy(kind: "text", data: Data(s.utf8), round: round)
        case .picture(let d, let m, let w, let h): return engine.knownCopy(kind: "image", data: d, summary: ["mime": m, "width": w, "height": h], round: round)
        default: return nil
        }
    }

    /// The phone's copy went across over a computer's newer-looking one. That one is kept, in memory only, for the card's
    /// line "Office PC had a copy too" with Get, for 2 minutes and while the phone's clipboard stays as it is.
    func setAside(_ i: OtherCopy) {
        handled(i)
        if case .other = i.clip { return }
        note("set aside", "the copy from \(i.from), for Get")
        onMain { self.aside = (i, Date(), UIPasteboard.general.changeCount) }
    }

    /// The copy Get would bring, while the line shows.
    var asideNow: OtherCopy? {
        guard let a = aside, Date().timeIntervalSince(a.at) < CopyPreview.seconds, a.count == UIPasteboard.general.changeCount else { return nil }
        return a.copy
    }

    /// Get on the card: the computer's copy that was set aside goes on this phone's clipboard. The computers keep the phone's.
    @discardableResult
    func getAside() -> Bool {
        guard let i = onMain({ self.asideNow }) else { return false }
        let ok = write(i.clip, "Get on the card", tag: i.id)
        if ok { seen(i.clip); show("From \(i.from)") } else { show("iOS didn't let \(Phone.appName) write the clipboard.") }
        DispatchQueue.main.async { self.aside = nil; if ok { self.mine = nil } }
        return ok
    }

    /// The card shows what this phone is sending, where the radar is, for 2 minutes.
    func show(_ c: PhoneClip, _ tag: String) {
        var p: CopyPreview?
        switch c {
        case .text(let s): p = CopyPreview(.text(TextFacts(s)), who: "")
        case .picture(let d, _, let w, let h): p = CopyPreview.picture(d, width: w, height: h, who: "")
        default: p = nil
        }
        guard let p else { return }
        p.sent = tag
        DispatchQueue.main.async { self.mine = p; self.arrived = nil }
    }

    /// Files over 8 MB in all only went across as names and sizes: the card says so until they are pasted, or 15 minutes.
    func largeReady(_ c: PhoneClip) -> String? {
        guard case .files(let u) = c, PhoneFiles.size(u) > Limits.eagerFiles else { return nil }
        let title = (u.count == 1 ? u[0].lastPathComponent : "\(u.count) files") + ", " + sizeText(PhoneFiles.size(u))
        DispatchQueue.main.async { self.ready = (title, Date()) }
        return "Ready: \(title). Keep ClipBridge open and paste on your computer."
    }

    /// Sends something straight to the machines: Send to ClipBridge, also held on the button in the Camera app. Nothing is asked, and the phone's own
    /// clipboard, and a computer's copy waiting for it, stay as they are.
    func sendThis(_ photo: PhoneClip, route: String) async -> Outcome {
        let t0 = Date()
        begin("Send to ClipBridge, \(route)")
        defer { end() }
        if bluetoothOn { engine.transports.forEach { $0.groupChanged() } }
        func done(_ message: String) -> Outcome {
            note("send", "\(photo.words): \(message) In \(Int(Date().timeIntervalSince(t0) * 1000)) ms")
            show(message)
            return Outcome(way: .send, message: message)
        }
        guard paired else { return done("Pair with a computer first, in ClipBridge.") }
        guard photo.key != nil else { return done("There was nothing to send.") }
        var what = "Copy"
        if case .picture = photo { what = "Photo" } else if case .files = photo { what = "Files" }
        guard await background({ self.freshLinks(self.patience) }) > 0 else { return done("None of your machines answered.") }
        await background { self.waitForIncoming(15) }       // so that the photo counts as the newer copy
        let n = await background { self.send(photo, 60) }
        if n > 0, let r = largeReady(photo) { return done(r) }
        return done(n > 0 ? "\(what) sent to \(n) machine\(n == 1 ? "" : "s")" : "It couldn't be sent.")
    }

    /// The core works with blocking calls: they run on a thread of their own.
    func background<T>(_ f: @escaping () -> T) async -> T {
        await withCheckedContinuation { c in spawn { c.resume(returning: f()) } }
    }
}
