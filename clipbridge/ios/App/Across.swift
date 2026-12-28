// Copy Across: one press, whichever way the copy needs to go.
import Foundation
import UIKit

enum Way: String { case get, send, ask, nothing }

/// What one press does. The phone's clipboard says only that it changed, not when, so when both sides have something
/// new the person is asked: a wrong guess would replace something they wanted.
func decide(phoneChanged: Bool, otherHasNew: Bool) -> Way {
    switch (phoneChanged, otherHasNew) {
    case (false, true): return .get
    case (true, false): return .send
    case (true, true): return .ask
    case (false, false): return .nothing
    }
}

struct Outcome {
    let way: Way
    let message: String
    var clip: PhoneClip?            // what belongs on the clipboard now, when it came from another machine
}

extension Phone {
    /// `ask` gets the other machine's name and answers true for its copy, false for the phone's.
    /// With `putItself` the app writes the clipboard; otherwise the caller (a shortcut) does.
    func across(_ mine: PhoneClip, route: String, putItself: Bool, ask: (String) async throws -> Bool) async throws -> Outcome {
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
        var way = decide(phoneChanged: !isOld(mine), otherHasNew: theirs != nil)
        if way == .ask, let i = theirs {
            do { way = try await ask(i.from) ? .get : .send } catch { note("copy across", "asked, with no answer: \(error)"); throw error }
        }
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
            let n = await background { self.send(mine, 60) }
            guard n > 0 else { return done(.send, "It couldn't be sent.") }
            seen(mine, sent: putItself)             // a shortcut puts the clipboard back itself, which looks like copying again
            if let i = theirs { handled(i) }        // the person chose the phone's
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
        let end = now() + 120
        while true {
            let r = try? await across(mine, route: "the app was opened", putItself: true, ask: ask)
            guard let r, r.message == Phone.nobody else { lastSent = r?.way == .send; return r }
            if driven { return r }
            show("Waiting for your machines. It goes across as soon as one answers.")
            while engine.linkInfo().allSatisfy({ $0.links.isEmpty }) {
                let go = await MainActor.run { UIPasteboard.general.changeCount == count && self.inFront }
                if !go || now() > end { return r }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }
    static let nobody = "None of your machines answered."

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
