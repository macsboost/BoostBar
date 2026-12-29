// What a person sees and touches, with the two pretend PCs of test/run.py on the other side. run.py starts these and
// answers at CB_PCS: /copy /paste /code /number /yes /no /phone (what the phone's clipboard holds, read from outside).
import XCTest

final class OnScreenTests: XCTestCase {
    private let app = XCUIApplication()
    private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
    private var pcs: String { ProcessInfo.processInfo.environment["CB_PCS"] ?? "http://127.0.0.1:47912" }

    override func setUp() { continueAfterFailure = false }

    private func ask(_ path: String, _ q: [String: String] = [:]) -> String {
        var c = URLComponents(string: pcs + path)!
        if !q.isEmpty { c.queryItems = q.map { URLQueryItem(name: $0.key, value: $0.value) } }
        let done = expectation(description: path)
        var out = ""
        URLSession.shared.dataTask(with: c.url!) { d, _, e in out = d.map { String(decoding: $0, as: UTF8.self) } ?? "no answer: \(e!)"; done.fulfill() }.resume()
        wait(for: [done], timeout: 30)
        return out
    }

    private func until(_ secs: TimeInterval = 15, _ f: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(secs)
        while Date() < end { if f() { return true }; Thread.sleep(forTimeInterval: 0.2) }
        return f()
    }

    private func shot(_ name: String, tree: XCUIApplication? = nil) {
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); a.name = name; a.lifetime = .keepAlways; add(a)
        if let t = tree { let b = XCTAttachment(string: t.debugDescription); b.name = name + "-tree"; b.lifetime = .keepAlways; add(b) }
    }

    /// iOS's own questions: paste, local network, Bluetooth, notifications.
    private func allow(_ secs: TimeInterval = 2) {
        // On iOS 27 run.py has allowed it beforehand, as that simulator can't ask: nothing to wait for.
        let allowed = ProcessInfo.processInfo.environment["CB_ALLOWED"] == "1"
        let end = Date().addingTimeInterval(allowed ? min(secs, 3) : secs)
        while Date() < end {
            for b in ["Allow Paste", "Allow", "OK"] where springboard.buttons[b].exists { springboard.buttons[b].tap(); return }
            for b in ["Allow Paste"] where app.buttons[b].exists { app.buttons[b].tap(); return }
            Thread.sleep(forTimeInterval: 0.2)
        }
    }

    /// Taps until the keyboard is there: the page may still be moving.
    private func type(_ s: String, _ f: XCUIElement) {
        for _ in 0..<5 {
            f.tap()
            if until(3, { self.app.keyboards.firstMatch.exists && (f.value(forKey: "hasKeyboardFocus") as? Bool ?? false) }) { break }
        }
        f.typeText(s)
    }

    private func text(_ id: String) -> String { app.staticTexts[id].exists ? app.staticTexts[id].label : "" }

    /// From the first page: the code of Office PC, and the answer to the 6-digit number.
    private func typeCode(right: Bool) {
        for _ in 0..<3 {
            if app.textFields["code"].waitForExistence(timeout: right ? 1 : 0.1) { break }
            if app.buttons["again"].exists { app.buttons["again"].tap() } else if !app.buttons["usecode"].exists {
                app.buttons["pair"].tap(); allow(1)
                XCTAssertTrue(app.buttons["key5"].waitForExistence(timeout: 10) || app.staticTexts["key5"].exists, "the number keys")
                XCTAssertTrue(app.descendants(matching: .any)["radar"].firstMatch.exists, "the radar")
                shot("1a the pairing page, its radar and keys", tree: app)
            }
            for _ in 0..<3 where !app.textFields["code"].exists {
                if !app.buttons["usecode"].isHittable { app.swipeUp() }
                if app.textFields["code"].exists { break }
                app.buttons["usecode"].tap(); _ = app.textFields["code"].waitForExistence(timeout: 2)
            }
            if app.textFields["code"].waitForExistence(timeout: 5) { break }
        }
        shot("1b the pairing page")
        let code = ask("/code").split(separator: " ").map(String.init)
        let f = app.textFields["code"]; XCTAssertTrue(f.waitForExistence(timeout: 5)); type(code[0], f)
        let a = app.textFields["address"]
        if (a.value as? String)?.contains(":") != true { type(code[1], a) }
        shot("2 the code is typed")
        if !app.buttons["join"].isHittable { app.swipeUp() }
        app.buttons["join"].tap()
        allow(1)
        XCTAssertTrue(app.staticTexts["number"].waitForExistence(timeout: 15), text("pairstate"))
        XCTAssertEqual(text("number"), ask("/number"), "the two numbers"); shot("3 the number")
        XCTAssertTrue(until(6) { self.app.buttons["match"].isEnabled }, "They Match comes on after 2 seconds")
        if right { app.buttons["match"].tap(); shot("3b waiting for the other side"); _ = ask("/yes") } else {
            app.buttons["nomatch"].tap(); _ = ask("/no")
            XCTAssertTrue(until { self.text("pairstate").contains("Not paired") }, text("pairstate"))
            shot("3c not paired")
        }
    }

    func test1_pairAndCopyBothWays() {
        app.launchArguments = ["--fresh"]
        app.launch()
        allow()
        var there = app.buttons["pair"].waitForExistence(timeout: 20)
        if !there { app.swipeUp(); there = app.buttons["pair"].waitForExistence(timeout: 5) }
        shot("1 first start", tree: app)
        XCTAssertTrue(there, "the first page")
        XCTAssertFalse(app.buttons["across"].isEnabled, "nothing to copy to before pairing")
        // a wrong number is refused, then the right one is confirmed
        for right in [false, true] { typeCode(right: right) }
        XCTAssertTrue(until { self.text("paired") == "Paired with Office PC" }, "the success page: " + text("pairstate")); shot("4 paired")
        Thread.sleep(forTimeInterval: 1)
        _ = ask("/copy", ["pc": "Office PC", "text": "the first copy"])
        XCTAssertTrue(until { self.app.descendants(matching: .any)["works"].firstMatch.exists }, "the success page says that a copy came"); shot("4b it works")
        app.buttons["Done"].tap()
        allow()
        XCTAssertTrue(until { self.app.buttons["across"].isEnabled })

        // computer to phone: ClipBridge is on screen, so it arrives by itself (the phone's clipboard is empty or known)
        _ = ask("/copy", ["pc": "Office PC", "text": "from the office"])
        let came = until(6) { self.ask("/phone") == "from the office" }
        if !came { app.buttons["across"].tap(); allow(25); if app.buttons["Get from Office PC"].waitForExistence(timeout: 6) { app.buttons["Get from Office PC"].tap() } }
        XCTAssertTrue(until { self.ask("/phone") == "from the office" }, "the phone has: " + ask("/phone"))
        XCTAssertTrue(until { self.text("tag") == "ClipBridge \u{00B7} Office PC" && self.text("preview") == "from the office" }, "the card shows: \(text("preview")), \(text("tag"))"); shot("5 from the computer")

        // phone to computer: copied in another app (this test), so iOS asks before ClipBridge may read it
        UIPasteboard.general.string = "from the phone"
        app.buttons["across"].tap(); allow(25)
        XCTAssertTrue(until { self.ask("/paste", ["pc": "Office PC"]) == "from the phone" }, "Office PC has: " + ask("/paste", ["pc": "Office PC"]))
        shot("6 from the phone")

        // pressed again with nothing new it says why; the same text copied once more goes again
        let said = { self.app.staticTexts["result"].label }
        app.buttons["across"].tap(); allow(25)
        XCTAssertTrue(until { said().contains("already went across") }, "said: \(said())")
        UIPasteboard.general.string = "from the phone"
        app.buttons["across"].tap(); allow(25)
        XCTAssertTrue(until { said().hasPrefix("Sent to") }, "said: \(said())")
        // a link alone, with no text beside it, is something to send too
        UIPasteboard.general.url = URL(string: "https://macsboost.com/link-only")!
        app.buttons["across"].tap(); allow(25)
        XCTAssertTrue(until { self.ask("/paste", ["pc": "Office PC"]) == "https://macsboost.com/link-only" }, "Office PC has: " + ask("/paste", ["pc": "Office PC"]))

        // both have something new: the computer's copy wins, and nothing is asked (December 2026)
        UIPasteboard.general.string = "mine"
        _ = ask("/copy", ["pc": "Office PC", "text": "theirs"])
        Thread.sleep(forTimeInterval: 1.5)
        XCTAssertEqual(ask("/phone"), "mine", "a copy on the phone was wiped out before the button was pressed")
        app.buttons["across"].tap(); allow(25)
        XCTAssertTrue(until { self.ask("/phone") == "theirs" && self.ask("/paste", ["pc": "Office PC"]) == "theirs" },
                      "phone: \(ask("/phone")), Office PC: \(ask("/paste", ["pc": "Office PC"]))")
        XCTAssertFalse(app.buttons["Get from Office PC"].exists, "it asked which one")
        shot("7 the computer wins")
    }

    /// One machine removed, then all forgotten, then paired again. (After the others: they need the pairing.)
    func test6_forget() {
        app.launch(); allow()
        func find(_ e: XCUIElement) -> Bool { for _ in 0..<4 { if e.exists && e.isHittable { return true }; app.swipeUp() }; return e.exists && e.isHittable }
        let shop = app.buttons["Remove Shop PC"], ask1 = app.alerts["Remove Shop PC?"], all = app.buttons["forgetall"], ask2 = app.alerts["Forget all machines?"]
        XCTAssertTrue(until { self.ask("/members").contains("Shop PC") }, "Office PC lists: " + ask("/members"))
        XCTAssertTrue(find(shop), "a Remove button beside Shop PC"); shot("1 the machines", tree: app)
        shop.tap(); XCTAssertTrue(ask1.waitForExistence(timeout: 5)); shot("2 remove one")
        ask1.buttons["Cancel"].tap()
        XCTAssertTrue(until(5) { !ask1.exists } && shop.exists, "Cancel keeps it")
        // the others hear of it only while linked
        XCTAssertTrue(until(20) { self.ask("/linked") == "yes" }, "linked with Office PC")
        shop.tap(); XCTAssertTrue(ask1.waitForExistence(timeout: 5)); ask1.buttons["Remove"].tap()
        XCTAssertTrue(until { !shop.exists }, "Shop PC is gone from the list")
        XCTAssertTrue(until { !self.ask("/members").contains("Shop PC") }, "Office PC still lists: " + ask("/members"))
        // (a copy that just arrived is shown where the radar is, for 2 minutes: then there is no radar to read)
        let radar = { () -> String in let r = self.app.descendants(matching: .any)["radar"].firstMatch; return r.exists ? r.label : "" }
        XCTAssertTrue(until(5) { !radar().contains("Shop PC") }, "still on the radar: " + radar())
        XCTAssertTrue(app.buttons["Remove Office PC"].exists, "Office PC stays"); shot("3 one is removed")

        XCTAssertTrue(find(all)); all.tap(); XCTAssertTrue(ask2.waitForExistence(timeout: 5)); shot("4 forget all")
        ask2.buttons["Cancel"].tap(); XCTAssertTrue(until(5) { !ask2.exists } && app.buttons["Remove Office PC"].exists, "Cancel keeps them")
        all.tap(); XCTAssertTrue(ask2.waitForExistence(timeout: 5)); ask2.buttons["Forget All"].tap()
        XCTAssertTrue(until { !self.app.buttons["Remove Office PC"].exists && !all.exists && self.app.staticTexts["None yet"].exists }, "nothing is listed")
        XCTAssertTrue(until(5) { !radar().contains("Office PC") }, "still on the radar: " + radar()); shot("5 all forgotten")
        app.terminate(); app.launch(); allow()
        XCTAssertTrue(app.buttons["across"].waitForExistence(timeout: 20) && !app.buttons["across"].isEnabled, "still forgotten after a new start")

        XCTAssertTrue(find(app.buttons["pair"])); typeCode(right: true)
        XCTAssertTrue(until { self.text("paired") == "Paired with Office PC" }, "paired again: " + text("pairstate"))
        _ = ask("/copy", ["pc": "Office PC", "text": "after pairing again"])
        XCTAssertTrue(until { self.app.descendants(matching: .any)["works"].firstMatch.exists }, "a copy comes after pairing again"); shot("6 paired again")
    }

    /// One machine removed, then all forgotten, then paired again. (After the others: they need the pairing.)
    func test6_forget() {
        app.launch(); allow()
        func find(_ e: XCUIElement) -> Bool { for _ in 0..<4 { if e.exists && e.isHittable { return true }; app.swipeUp() }; return e.exists && e.isHittable }
        let shop = app.buttons["Remove Shop PC"], ask1 = app.alerts["Remove Shop PC?"], all = app.buttons["forgetall"], ask2 = app.alerts["Forget all machines?"]
        XCTAssertTrue(until { self.ask("/members").contains("Shop PC") }, "Office PC lists: " + ask("/members"))
        XCTAssertTrue(find(shop), "a Remove button beside Shop PC"); shot("1 the machines", tree: app)
        shop.tap(); XCTAssertTrue(ask1.waitForExistence(timeout: 5)); shot("2 remove one")
        ask1.buttons["Cancel"].tap()
        XCTAssertTrue(until(5) { !ask1.exists } && shop.exists, "Cancel keeps it")
        // the others hear of it only while linked
        XCTAssertTrue(until(20) { self.ask("/linked") == "yes" }, "linked with Office PC")
        shop.tap(); XCTAssertTrue(ask1.waitForExistence(timeout: 5)); ask1.buttons["Remove"].tap()
        XCTAssertTrue(until { !shop.exists }, "Shop PC is gone from the list")
        XCTAssertTrue(until { !self.ask("/members").contains("Shop PC") }, "Office PC still lists: " + ask("/members"))
        let radar = { self.app.descendants(matching: .any)["radar"].firstMatch.label }
        XCTAssertTrue(until(5) { !radar().contains("Shop PC") }, "still on the radar: " + radar())
        XCTAssertTrue(app.buttons["Remove Office PC"].exists, "Office PC stays"); shot("3 one is removed")

        XCTAssertTrue(find(all)); all.tap(); XCTAssertTrue(ask2.waitForExistence(timeout: 5)); shot("4 forget all")
        ask2.buttons["Cancel"].tap(); XCTAssertTrue(until(5) { !ask2.exists } && app.buttons["Remove Office PC"].exists, "Cancel keeps them")
        all.tap(); XCTAssertTrue(ask2.waitForExistence(timeout: 5)); ask2.buttons["Forget All"].tap()
        XCTAssertTrue(until { !self.app.buttons["Remove Office PC"].exists && !all.exists && self.app.staticTexts["None yet"].exists }, "nothing is listed")
        XCTAssertTrue(until(5) { !radar().contains("Office PC") }, "still on the radar: " + radar()); shot("5 all forgotten")
        app.terminate(); app.launch(); allow()
        XCTAssertTrue(app.buttons["across"].waitForExistence(timeout: 20) && !app.buttons["across"].isEnabled, "still forgotten after a new start")

        XCTAssertTrue(find(app.buttons["pair"])); typeCode(right: true)
        XCTAssertTrue(until { self.text("paired") == "Paired with Office PC" }, "paired again: " + text("pairstate"))
        _ = ask("/copy", ["pc": "Office PC", "text": "after pairing again"])
        XCTAssertTrue(until { self.app.descendants(matching: .any)["works"].firstMatch.exists }, "a copy comes after pairing again"); shot("6 paired again")
    }

    /// Large files come when Get Files is pressed, and are asked about once they are here. Opening the app sends a copy.
    func test4_files() {
        app.launchArguments = []
        app.launch(); allow()
        XCTAssertTrue(until { self.app.buttons["across"].isEnabled }, "not paired: test1 comes first")
        XCTAssertTrue(until(20) { self.app.staticTexts["Office PC, Wi-Fi"].exists }, "linked")

        // copied in another app, then ClipBridge opened: that is all
        for (n, words) in ["opened with this", "and with this"].enumerated() {
            XCUIDevice.shared.press(.home); Thread.sleep(forTimeInterval: 2)
            UIPasteboard.general.string = words
            app.activate(); allow(25)
            XCTAssertTrue(until(25) { self.ask("/paste", ["pc": "Office PC"]) == words }, "Office PC has: " + ask("/paste", ["pc": "Office PC"])); shot("40 opening sent it \(n)")
        }
        // opened again with nothing new: nothing goes
        _ = ask("/copy", ["pc": "Office PC", "text": "the office copies"])
        XCTAssertTrue(until { self.ask("/phone") == "the office copies" }, "the phone has: " + ask("/phone"))
        XCUIDevice.shared.press(.home); Thread.sleep(forTimeInterval: 2)
        app.activate(); Thread.sleep(forTimeInterval: 5)
        XCTAssertEqual(ask("/paste", ["pc": "Office PC"]), "the office copies")

        _ = ask("/file", ["pc": "Office PC", "name": "Race video.mov", "size": "30000128"])
        let get = app.buttons["get"]
        XCTAssertTrue(get.waitForExistence(timeout: 15), "Get Files is there"); shot("41 offered", tree: app)
        Thread.sleep(forTimeInterval: 3)
        XCTAssertTrue(get.exists, "nothing is fetched by itself")
        get.tap()
        XCTAssertTrue(app.buttons["Clipboard"].waitForExistence(timeout: 90), "it asks once all of it is here"); shot("42 where should it go", tree: app)
        for b in ["Photos", "Files", "Another App…"] { XCTAssertTrue(app.buttons[b].exists, b) }
        app.buttons["Clipboard"].tap()
        XCTAssertTrue(until { self.text("said") == "Ready to paste" }, text("said")); shot("43 on the clipboard")
    }

    /// Send to ClipBridge, from the share sheet of ClipBridge's own log. Reports: how the sheet looks differs between versions.
    func test5_share() {
        continueAfterFailure = true
        app.launchArguments = []
        app.launch(); allow()
        XCTAssertTrue(until { self.app.buttons["across"].isEnabled }, "not paired: test1 comes first")
        let share = app.buttons["Send the Log"]
        for _ in 0..<8 where !(share.exists && share.isHittable) { app.swipeUp() }
        share.tap()
        Thread.sleep(forTimeInterval: 4); shot("50 the share sheet", tree: app)
        let mine = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Send to ClipBridge'")).firstMatch
        for _ in 0..<5 where !(mine.exists && mine.isHittable) { app.swipeUp() }
        shot("51 its actions", tree: app)
        print("GATE Send to ClipBridge is in the share sheet: \(mine.exists)")
        guard mine.exists else { return }
        _ = ask("/copy", ["pc": "Office PC", "text": "before sharing"])
        mine.tap()
        for i in 1...6 { Thread.sleep(forTimeInterval: 0.7); shot("52 sending \(i)") }
        if !until(15, { self.ask("/kind", ["pc": "Office PC"]) == "files" }) {      // a second tap: the first may only have closed a tip
            shot("52 not yet", tree: app)
            if mine.exists && mine.isHittable && !app.descendants(matching: .any)["sent"].firstMatch.exists { mine.tap(); _ = until(15) { self.ask("/kind", ["pc": "Office PC"]) == "files" } }
        }
        shot("53 sent", tree: app)
        let has = ask("/kind", ["pc": "Office PC"])
        let said = try? app.descendants(matching: .any)["sent"].firstMatch.snapshot().label     // it closes by itself once sent
        print("GATE Office PC has \(has), after sharing a file; the sheet said: \(said ?? "nothing, it has closed")")
        XCTAssertEqual(has, "files", "the shared file reached Office PC")
    }

    /// The gate: what iOS lets the actions do while another app is on screen. Reports; it fails only if it can't look.
    func test2_gate() {
        app.launchArguments = []
        app.launch(); allow()
        XCTAssertTrue(until { self.app.buttons["across"].isEnabled }, "not paired: test1 comes first")
        UIPasteboard.general.items = []             // nothing on the phone, so the first try is computer to phone
        let shortcuts = XCUIApplication(bundleIdentifier: "com.apple.shortcuts")
        shortcuts.launch()
        for b in ["Continue", "Not Now", "Get Started"] where shortcuts.buttons[b].waitForExistence(timeout: 3) { shortcuts.buttons[b].tap() }
        Thread.sleep(forTimeInterval: 3); shot("gate 1 Shortcuts", tree: shortcuts)
        _ = ask("/copy", ["pc": "Office PC", "text": "for the gate"])
        // iOS 27 opens on All Shortcuts, and the apps' own actions are a step back, in the Library.
        let library = shortcuts.navigationBars.buttons["BackButton"]
        if library.exists && library.label == "Library" { library.tap(); Thread.sleep(forTimeInterval: 2); shot("gate 1b the library", tree: shortcuts) }
        for _ in 0..<4 {
            let e = shortcuts.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'ClipBridge'")).firstMatch
            if e.exists && e.isHittable { break }
            shortcuts.swipeUp()
        }
        for name in ["ClipBridge Test", "ClipBridge"] {
            let e = shortcuts.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
            if e.exists && e.isHittable { e.tap(); break }
        }
        Thread.sleep(forTimeInterval: 2); shot("gate 2 our actions", tree: shortcuts)
        continueAfterFailure = true
        let tile = shortcuts.otherElements["Copy Across"].buttons.firstMatch
        let onTheScreen = CGVector(dx: 0.5, dy: 0.593)       // Allow Paste. By place: the app is busy waiting for it, so asking for the button hangs
        if tile.exists { tile.tap() } else { print("GATE the Copy Across action is not listed in Shortcuts") }
        Thread.sleep(forTimeInterval: 4); shot("gate 3 its question")
        springboard.coordinate(withNormalizedOffset: onTheScreen).tap()
        Thread.sleep(forTimeInterval: 8); shot("gate 3 after running it")     // the app's own log says what happened: run.py prints it
        print("GATE Shortcuts still on screen: \(shortcuts.state == .runningForeground), ClipBridge: \(app.state == .runningForeground ? "came to the front" : "stayed behind")")
        print("GATE the phone's clipboard: \(ask("/phone"))")
        UIPasteboard.general.string = "the gate, from the phone"
        shortcuts.activate(); Thread.sleep(forTimeInterval: 2)
        if tile.exists { tile.tap() }
        Thread.sleep(forTimeInterval: 4); shot("gate 4 its question")
        springboard.coordinate(withNormalizedOffset: onTheScreen).tap()
        Thread.sleep(forTimeInterval: 8); shot("gate 4 the other way")
        _ = until(4) { self.ask("/paste", ["pc": "Office PC"]) == "the gate, from the phone" }
        print("GATE Office PC has: \(ask("/paste", ["pc": "Office PC"]))")

        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        settings.launch(); Thread.sleep(forTimeInterval: 2)
        let row = settings.descendants(matching: .any).matching(NSPredicate(format: "label == 'Action Button'")).firstMatch
        for _ in 0..<4 { if row.exists { break }; settings.swipeUp() }
        print("GATE Settings has an Action Button page: \(row.exists); this model has the button: \(hasActionButton)")
        if row.exists { row.tap(); Thread.sleep(forTimeInterval: 3); shot("gate 5 Action Button settings", tree: settings) }
    }

    /// The paperclip in Control Center: added as a person adds it, then green for a computer's copy, and a tap each way.
    /// Reports what iOS does; it can't fail.
    func test3_controlCenter() {
        continueAfterFailure = true
        app.launchArguments = []
        app.launch(); allow()
        XCTAssertTrue(until { self.app.buttons["across"].isEnabled }, "not paired: test1 comes first")
        Thread.sleep(forTimeInterval: 2)
        XCUIDevice.shared.press(.home); Thread.sleep(forTimeInterval: 3)
        func open() {
            springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.005)).press(forDuration: 0.05, thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.6)))
            Thread.sleep(forTimeInterval: 3)
        }
        func close() { XCUIDevice.shared.press(.home); Thread.sleep(forTimeInterval: 2) }
        func find(_ s: String) -> XCUIElement { springboard.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", s)).firstMatch }
        if springboard.buttons["Done"].firstMatch.exists { springboard.buttons["Done"].firstMatch.tap(); Thread.sleep(forTimeInterval: 2) }
        open(); shot("cc 1 Control Center", tree: springboard)
        let plus = find("Add Controls").exists ? find("Add Controls") : find("Edit")
        print("GATE Control Center has its + button: \(plus.exists)")
        if plus.exists { plus.tap() } else { springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.137, dy: 0.039)).tap() }
        Thread.sleep(forTimeInterval: 2); shot("cc 2 editing", tree: springboard)
        let add = find("Add a Control")
        if add.exists { add.tap() }
        Thread.sleep(forTimeInterval: 3); shot("cc 3 the gallery", tree: springboard)
        // (a banner of Shortcuts may say ClipBridge too)
        let named = NSPredicate(format: "label == 'ClipBridge' OR identifier == 'ClipBridge' OR label BEGINSWITH 'ClipBridge,' OR label == 'Copy Across' OR label == 'Copy waiting'")
        let mine = springboard.icons.matching(named).firstMatch
        for _ in 0..<12 { if mine.exists && mine.isHittable { break }; springboard.swipeUp(velocity: .slow) }
        shot("cc 4 ClipBridge in the gallery")
        print("GATE ClipBridge is in the gallery: \(mine.exists)")
        if mine.exists { mine.tap() }
        Thread.sleep(forTimeInterval: 3); shot("cc 5 added", tree: springboard)
        close(); close()

        UIPasteboard.general.items = []
        Thread.sleep(forTimeInterval: 1)
        open(); shot("cc 6 before", tree: springboard); close()
        _ = ask("/copy", ["pc": "Office PC", "text": "for the paperclip"])
        Thread.sleep(forTimeInterval: 1)
        open(); shot("cc 7 a computer has a copy", tree: springboard)
        let clip = springboard.descendants(matching: .any).matching(named).firstMatch
        print("GATE the paperclip in Control Center: \(clip.exists ? "\(clip.label), value \(String(describing: clip.value))" : "not there")")
        if clip.exists { clip.tap() }
        Thread.sleep(forTimeInterval: 6); shot("cc 8 tapped", tree: springboard)
        print("GATE after a tap the phone's clipboard: \(ask("/phone"))")
        close()
        UIPasteboard.general.string = "from the paperclip"
        open(); shot("cc 9 the phone has a copy")
        if clip.exists { clip.tap() }
        if ProcessInfo.processInfo.environment["CB_ALLOWED"] != "1" {        // iOS asks over Control Center; by place, as in the gate
            Thread.sleep(forTimeInterval: 4); shot("cc 9b its question")
            springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.593)).tap()
        }
        _ = until(25) { self.ask("/paste", ["pc": "Office PC"]) == "from the paperclip" }
        shot("cc 10 tapped again")
        print("GATE after a tap Office PC has: \(ask("/paste", ["pc": "Office PC"]))")
        close()
        // green: both have a new copy while the app is open, so the computer's waits, and the paperclip is told
        app.launch(); allow()
        _ = until { self.app.staticTexts["Office PC, Wi-Fi"].exists }
        UIPasteboard.general.string = "the phone has its own"
        _ = ask("/copy", ["pc": "Office PC", "text": "for the green paperclip"])
        Thread.sleep(forTimeInterval: 3)
        close()
        open(); shot("cc 11 green")
        if clip.exists { clip.tap() }
        _ = until(15) { self.ask("/phone") == "for the green paperclip" }
        shot("cc 12 the green one tapped")
        print("GATE after a green tap the phone's clipboard: \(ask("/phone"))")
        close()
        app.launch(); Thread.sleep(forTimeInterval: 4)          // takes the paperclip's log into its own, which run.py prints
    }

    private var hasActionButton: Bool {
        if #available(iOS 16.0, *) { return XCUIDevice.shared.hasHardwareButton(.action) }
        return false
    }
}
