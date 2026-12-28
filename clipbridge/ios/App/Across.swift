// Copy Across: one press, whichever way the copy needs to go.
import Foundation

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
        guard linked > 0 else { return done(.nothing, "None of your machines answered.") }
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
            if case .other(let what) = mine { return done(.nothing, "This phone has \(what). Only text, links and one picture go across.") }
            let n = await background { self.send(mine, 20) }
            guard n > 0 else { return done(.send, "It couldn't be sent.") }
            seen(mine, sent: putItself)             // a shortcut puts the clipboard back itself, which looks like copying again
            if let i = theirs { handled(i) }        // the person chose the phone's
            return done(.send, "Sent to \(n) machine\(n == 1 ? "" : "s")")
        default:
            return done(.nothing, whyNothing(mine))
        }
    }

    /// Sends a photo straight to the machines: the button held in the Camera app. Nothing is asked, and the phone's own
    /// clipboard, and a computer's copy waiting for it, stay as they are.
    func sendPhoto(_ photo: PhoneClip, route: String) async -> Outcome {
        let t0 = Date()
        begin("Send Photo, \(route)")
        defer { end() }
        if bluetoothOn { engine.transports.forEach { $0.groupChanged() } }
        func done(_ message: String) -> Outcome {
            note("send photo", "\(photo.words): \(message) In \(Int(Date().timeIntervalSince(t0) * 1000)) ms")
            show(message)
            return Outcome(way: .send, message: message)
        }
        guard paired else { return done("Pair with a computer first, in ClipBridge.") }
        guard case .picture = photo else { return done("That isn't a photo.") }
        guard await background({ self.freshLinks(self.patience) }) > 0 else { return done("None of your machines answered.") }
        await background { self.waitForIncoming(15) }       // so that the photo counts as the newer copy
        let n = await background { self.send(photo, 60) }
        return done(n > 0 ? "Photo sent to \(n) machine\(n == 1 ? "" : "s")" : "The photo couldn't be sent.")
    }

    /// The core works with blocking calls: they run on a thread of their own.
    func background<T>(_ f: @escaping () -> T) async -> T {
        await withCheckedContinuation { c in spawn { c.resume(returning: f()) } }
    }
}
