// The test app's pages: the card, what is linked, the button, pairing, and the log to send back.
import SwiftUI
import UniformTypeIdentifiers

/// What the pages share. (The question of which copy to keep is no longer asked: the last copy wins.)
@MainActor
final class Pages: ObservableObject {
    static let shared = Pages()
    @Published var asking: String?                  // the other machine's name
    @Published var working = false
    private var answer: CheckedContinuation<Bool, Never>?

    func ask(_ from: String) async -> Bool {
        await withCheckedContinuation { c in answer = c; asking = from }
    }
    func answered(_ get: Bool) { asking = nil; answer?.resume(returning: get); answer = nil }

    func copyAcross(route: String) async {
        if working { return }
        let p = Phone.shared
        await run(await p.background { p.read(route) }, route)
    }

    var away = true                                 // the app was off the screen: a question of iOS's own over it isn't that
    @Published var offerAllow = UserDefaults.standard.integer(forKey: "allowHint") == 1

    /// ClipBridge came to the screen: that alone sends what was copied on the phone (Mac, December 27). A computer's copy
    /// arrives by itself; with something new on both sides the phone's goes, and the card offers the computer's (December 29).
    func onScreen() {
        guard away else { return }
        away = false
        if Phone.shared.driven { return }
        Task {
            try? await Task.sleep(nanoseconds: 350_000_000)          // a tapped notice is told a moment later
            let p = Phone.shared
            defer { p.fromNotice = false }
            if working || p.fromNotice || !p.openingSends() { return }
            working = true
            _ = await p.sendOnOpening { await self.ask($0) }
            working = false
            let d = UserDefaults.standard
            if d.integer(forKey: "allowHint") == 0, p.lastSent { d.set(1, forKey: "allowHint"); offerAllow = true }
        }
    }
    func allowSeen() { UserDefaults.standard.set(2, forKey: "allowHint"); offerAllow = false }

    func run(_ clip: PhoneClip, _ route: String) async {
        if working { return }
        working = true
        _ = try? await Phone.shared.across(clip, route: route, putItself: true) { await self.ask($0) }
        working = false
    }
}

/// The person said no to iOS's Local Network question (or switched it off since): nothing is found on Wi-Fi.
struct NetworkOff: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Local Network is off for \(Phone.appName), so it can't find your machines on Wi-Fi.").foregroundStyle(.orange)
            Button("Open Settings") { if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) } }.buttonStyle(.borderless)
        }
        .accessibilityIdentifier("networkoff")
    }
}

struct MainPage: View {
    @ObservedObject private var phone = Phone.shared
    @ObservedObject private var pages = Pages.shared
    @State private var pairing = false
    @State private var removing: (id: String, name: String)?
    @State private var forgetting = false
    @Environment(\.dynamicTypeSize) private var textSize

    /// December 2026: one line that always says whether this phone is connected, and to what.
    @ViewBuilder private var link: some View {
        let up = phone.engine.linkInfo().filter { !$0.links.isEmpty }.map { $0.name }
        // December 2026, words first: who is missing is said too
        let away = phone.engine.linkInfo().filter { $0.links.isEmpty }.map { $0.name }
        let missing = away.isEmpty ? "" : " \u{00B7} " + (away.count <= 2 ? away.joined(separator: " and ") : "\(away[0]) and \(away.count - 1) more") + " away"
        HStack(spacing: 8) {
            Circle().fill(up.isEmpty ? Color.gray : Color.green).frame(width: 10, height: 10)
            Text(!phone.paired ? "Not paired yet" : up.isEmpty ? (pages.working ? "Looking for your machines\u{2026}" : "Not connected")
                                                              : "Connected: " + up.joined(separator: ", ") + missing)
                .foregroundStyle(up.isEmpty ? .secondary : .primary).lineLimit(1).truncationMode(.tail)
        }
        .accessibilityElement(children: .combine).accessibilityIdentifier("linked")
    }

    var body: some View {
        NavigationStack {
            List {
                Section { Card().listRowInsets(EdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12)) }
                Section {
                    Button { Task { await pages.copyAcross(route: "the button in the app") } } label: {
                        Label(pages.working ? "Copying across…" : "Copy Across", systemImage: "paperclip").font(.title3.bold())
                            .foregroundStyle(pages.working || !phone.paired ? Color.gray : Color.green)
                    }
                    .disabled(pages.working || !phone.paired).accessibilityIdentifier("across")
                    link
                    if !phone.lastResult.isEmpty { Text(phone.lastResult).accessibilityIdentifier("result") }
                    if phone.refused != nil && phone.refused == UIPasteboard.general.changeCount {
                        HStack {
                            Text("iOS wasn't allowed to hand it over. To send it anyway:")
                            Spacer()
                            PasteButton(supportedContentTypes: [.png, .jpeg, .image, .utf8PlainText]) { items in take(items) }
                        }
                    }
                    if pages.offerAllow || phone.heldUp {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(phone.heldUp ? "iOS asked before letting \(Phone.appName) send. To stop it asking: in Settings, Paste from Other Apps, Allow."
                                              : "Send without being asked each time: in Settings, Paste from Other Apps, Allow.").font(.subheadline)
                            HStack {
                                Button("Open Settings") { pages.allowSeen(); if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) } }
                                Spacer()
                                Button("Not Now") { pages.allowSeen(); phone.heldUp = false }.foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    Toggle("Send when I open ClipBridge", isOn: Binding(get: { phone.sendsOnOpening }, set: { phone.sendsOnOpening = $0; phone.tick += 1 }))
                        .accessibilityIdentifier("sendonopening")
                } footer: {
                    Text("Copy something in any app, then open ClipBridge: it goes to your computers. Large files go when you paste them there.")
                }
                Section("Your machines") {
                    if phone.engine.networkOff { NetworkOff() }
                    if !phone.paired { Text("None yet").foregroundStyle(.secondary) }
                    ForEach(phone.engine.linkInfo(), id: \.id) { m in
                        HStack(spacing: 12) {
                            HStack {
                                Text(m.name)
                                Spacer()
                                Text(m.links.isEmpty ? "not linked" : m.links.map { $0.kind == "network" ? "Wi-Fi" : "Bluetooth" }.joined(separator: ", "))
                                    .foregroundStyle(m.links.isEmpty ? .secondary : Color.green)
                            }
                            .accessibilityElement(children: .combine)
                            Button { removing = (m.id, m.name) } label: { Image(systemName: "minus.circle").font(.title3) }
                                .buttonStyle(.borderless).tint(.red)
                                .accessibilityLabel("Remove \(m.name)")
                        }
                        .swipeActions(allowsFullSwipe: false) { Button("Remove") { removing = (m.id, m.name) }.tint(.red) }
                    }
                    Button("Pair with a Computer") { pairing = true }.accessibilityIdentifier("pair")
                    if phone.paired { Button("Forget All Machines…", role: .destructive) { forgetting = true }.tint(.red).accessibilityIdentifier("forgetall") }
                }
                Section(Phone.hasActionButton ? "Try the Action button" : "Copy across from any app") {
                    if Phone.hasActionButton {
                        Text("In Settings, Action Button, swipe to Shortcut and pick Copy Across under \(Phone.appName). Copy something on the computer, hold the button in another app, and paste.")
                    } else {
                        Text("In Settings, Accessibility, Touch, Back Tap, Double Tap, pick Copy Across. Copy something on the computer, tap the back of the phone twice in another app, and paste. A Copy Across shortcut on the Home Screen works too.")
                    }
                    Text("The first time you send, iOS asks: Allow Paste. To stop it asking: Settings, Apps, \(Phone.appName), Paste from Other Apps, Allow.")
                    if Phone.hasActionButton { Text("For photos too, make a shortcut and put that on the button: Get Current App. If its Name is Camera: Get Latest Photos (1), Send to ClipBridge. Otherwise: Copy Across. Then in Camera, take the photo and hold the button.") }
                    Text("If that fails, make a shortcut: Get Clipboard, Copy Across Text, Copy to Clipboard. Use that one instead.")
                }
                if #available(iOS 18.0, *) {
                    Section("The paperclip in Control Center") {
                        Text("Open Control Center, press + at the top left, Add a Control, and pick ClipBridge. White: tap it to copy across. Green: a computer has a copy for this phone, and a tap gets it.")
                    }
                }
                Section("Log") {
                    ShareLink("Send the Log", item: phone.engine.logURL!)
                    ForEach(Array(phone.lines.suffix(60).reversed().enumerated()), id: \.offset) { _, l in
                        Text(l).font(.caption2.monospaced())
                    }
                }
                Section {} footer: {
                    Text("ClipBridge \(Phone.version) by BoostBar, test app. Copyright 2026 Mac McAlpine and macsboost incorporated. Free for noncommercial use.")
                }
            }
            .navigationTitle(Phone.appName)
            .navigationBarTitleDisplayMode(textSize.isAccessibilitySize ? .inline : .large)     // the large title is cut off at the largest sizes
            .sheet(isPresented: $pairing) { PairPage() }
            .alert("Remove \(removing?.name ?? "")?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { m in
                Button("Remove", role: .destructive) { phone.removeMachine(m.id) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("It is taken out of the group on your other machines too, and can't share with them until it is paired again.")
            }
            .alert("Forget all machines?", isPresented: $forgetting) {
                Button("Forget All", role: .destructive) { phone.forgetAll() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This phone stops sharing its clipboard. Your computers go on sharing with each other, and list this phone until you remove it there. To use it again, pair again.")
            }
            .confirmationDialog("\(pages.asking ?? "") and this phone both have a new copy. Which one?",
                                isPresented: Binding(get: { pages.asking != nil }, set: { _ in }), titleVisibility: .visible) {
                Button("Get from \(pages.asking ?? "")") { pages.answered(true) }
                Button("Send this phone's") { pages.answered(false) }
            }
        }
        .tint(.green)
    }

    /// From Apple's Paste button.
    private func take(_ items: [NSItemProvider]) {
        guard let p = items.first else { return }
        let picture = p.registeredTypeIdentifiers.first { UTType($0)?.conforms(to: .image) == true }
        p.loadDataRepresentation(forTypeIdentifier: picture ?? UTType.utf8PlainText.identifier) { d, _ in
            guard let d else { return }
            let clip = picture != nil ? Phone.picture(d) : PhoneClip.text(String(decoding: d, as: UTF8.self))
            Task { await pages.run(clip, "Apple's Paste button") }
        }
    }
}

struct PairPage: View {
    enum Page: Equatable { case looking, confirming(String), paired(String), failed(String) }
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var phone = Phone.shared
    @State private var page = Page.looking
    @State private var code = ""
    @State private var address = ""
    @State private var useCode = false
    @State private var state = ""
    @State private var number: (peer: String, sas: String, answer: (Bool) -> Void)?
    @State private var sure = false                 // They Match works 2 seconds after the number shows
    @State private var tracker = Hold.Tracker()
    @State private var pressed: Int?
    @State private var busy = false
    @State private var refused = false              // They Don't was pressed here
    @State private var ready = 0
    @State private var one = false                  // December 2026: one machine is ready, so Pair is offered (PROTOCOL.md section 6b)
    @State private var before = 0                   // copies that had arrived when the pairing was made
    @State private var look = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()      // (kept: made anew with every redraw it might never fire)

    var body: some View {
        NavigationStack {
            Group {
                switch page {
                case .paired(let who): success(who)
                case .failed(let why): failure(why)
                default: form
                }
            }
            .navigationTitle("Pair")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { if case .paired = page {} else { Button("Done") { dismiss() } } }
            .onAppear {
                phone.pairing = true
                phone.startBluetooth(); phone.engine.openHold()
                listenForPair()
                phone.lookAround { phone.engine.hold != nil }
            }
            .onDisappear {
                phone.pairing = false
                phone.engine.closeHold(); number?.answer(false)
                if case .paired = page { phone.allowNotices() }         // iOS's question comes after this page, not over it
            }
            .onReceive(look) { _ in
                ready = phone.engine.holdReady().count
                one = phone.engine.holdOne() != nil
                if phone.engine.holdIdle, !busy, number == nil, page == .looking { dismiss() }
            }
        }
        .tint(.green)
    }

    private var form: some View {
        Form {
            if let n = number {
                Section("\(n.peer) must show this same number now") {
                    Text(n.sas).font(.system(size: 44, weight: .bold, design: .monospaced)).frame(maxWidth: .infinity).accessibilityIdentifier("number")
                    Text("If it doesn't, press They Don't.")
                    let note = phone.engine.holdNote()
                    if !note.isEmpty { Text(note) }
                    Button("They Match") { page = .confirming(n.peer); n.answer(true); number = nil }.disabled(!sure).accessibilityIdentifier("match")
                    Button("They Don't", role: .destructive) { refused = true; n.answer(false); number = nil }.accessibilityIdentifier("nomatch")
                }
            } else if case .confirming(let who) = page {
                Section { HStack(spacing: 12) { ProgressView(); Text("Waiting for \(who) to confirm…") } }
            } else {
                Section {
                    RadarView(pairing: true).frame(height: 230).listRowInsets(EdgeInsets())
                    if phone.engine.networkOff { NetworkOff() }
                    Text(ready == 0 ? "Looking for your computer…" : one ? "1 other machine is ready. Press Pair, here or there." : ready == 1 ? "1 machine is ready" : "\(ready) machines are ready. Only the one you press together with counts.")
                        .font(.headline).accessibilityIdentifier("ready")
                } header: { Text("Open Pair on the computer too") }
                Section {
                    // December 2026: with one machine ready, Pair goes straight to the number. Not while a number key is down.
                    if one && ready > 0 {
                        Button { pairOne() } label: { Text("Pair").frame(maxWidth: .infinity) }
                            .buttonStyle(.borderedProminent).controlSize(.large).disabled(pressed != nil).accessibilityIdentifier("pairone")
                    }
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 5), spacing: 8) {
                        ForEach(1...10, id: \.self) { i in key(i) }
                    }
                    if !state.isEmpty && !useCode { Text(state).accessibilityIdentifier("pairstate") }
                } footer: {
                    Text("With one other machine ready, press Pair on either one. With several, press the same number key on both at the same moment, hold a second or two, and let go of both together. Then check that both show the same number. On the computer, use the top row of numbers.")
                }
            }
            if number == nil, page == .looking {
                Section {
                    Button(useCode ? "Hide the code" : "Use a code instead") { useCode.toggle() }.accessibilityIdentifier("usecode")
                    if useCode {
                        TextField("Code", text: $code).textInputAutocapitalization(.characters).autocorrectionDisabled().font(.title3.monospaced())
                            .accessibilityIdentifier("code")
                        TextField("Address", text: $address).keyboardType(.numbersAndPunctuation).autocorrectionDisabled()
                            .accessibilityIdentifier("address")
                        Button("Pair") { join() }.disabled(busy || code.isEmpty).accessibilityIdentifier("join")
                        if !state.isEmpty { Text(state).accessibilityIdentifier("pairstate") }
                    }
                } footer: {
                    if useCode { Text("On the computer: Pair, Show a Code. The address is only needed if the computer isn't found, for example 192.168.1.20.") }
                }
            }
        }
    }

    // MARK: how it ended
    private func success(_ who: String) -> some View {
        let others = phone.engine.members().map { strv($0["name"]) }.filter { $0 != who }
        return VStack(spacing: 18) {
            Spacer()
            Image(systemName: "checkmark.circle.fill").font(.system(size: 88)).foregroundStyle(.green)
            Text("Paired with \(who)").font(.title.bold()).multilineTextAlignment(.center).accessibilityIdentifier("paired")
            if !others.isEmpty { Text("Also in the group: \(others.joined(separator: ", "))").foregroundStyle(.secondary).multilineTextAlignment(.center) }
            if phone.arrivals > before {
                Label("It works. Got a copy from \(phone.arrived?.who ?? phone.offered?.from ?? who).", systemImage: "paperclip").foregroundStyle(.green).accessibilityIdentifier("works")
            } else { Text("Try it: copy something on \(who).") }
            Spacer()
            Button { dismiss() } label: { Text("Done").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent).controlSize(.large).accessibilityIdentifier("Done")
            Button("Pair Another") { start() }
        }
        .padding(24)
    }

    private func failure(_ why: String) -> some View {
        VStack(spacing: 18) {
            Spacer()
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 72)).foregroundStyle(.orange)
            Text("Not paired").font(.title.bold())
            Text(why).multilineTextAlignment(.center).accessibilityIdentifier("pairstate")
            Spacer()
            Button { start() } label: { Text("Try Again").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent).controlSize(.large).tint(.orange).accessibilityIdentifier("again")
        }
        .padding(24)
    }

    private func start() {
        page = .looking; state = ""; code = ""; number = nil
        if phone.engine.hold == nil { phone.engine.openHold(); listenForPair(); phone.lookAround { phone.engine.hold != nil } }
    }

    private func finished(_ who: String) {
        phone.countAsSeen()                         // what was copied before isn't sent by the next opening
        before = phone.arrivals
        page = .paired(who); state = ""
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        phone.engine.callMembers()
    }

    private func failed(_ why: String) {
        page = .failed(refused ? "Not paired, because the numbers were different. That is what the check is for. Start again on both, and pair only if they are the same." : why)
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
    }

    /// The top row of a computer's keyboard: 1 to 9, then 0. Scan codes 2 to 11.
    private func key(_ i: Int) -> some View {
        Text("\(i % 10)").font(.title2.bold()).frame(maxWidth: .infinity, minHeight: 48)
            .background(RoundedRectangle(cornerRadius: 8).fill(pressed == i ? Color.green : Color.gray.opacity(0.25)))
            .accessibilityIdentifier("key\(i % 10)").accessibilityAddTraits(.isButton)
            .gesture(DragGesture(minimumDistance: 0).onChanged { _ in
                if pressed == nil { pressed = i; tracker.keyDown(i + 1, ProcessInfo.processInfo.systemUptime) }
            }.onEnded { _ in
                guard pressed == i else { return }
                pressed = nil
                if let (keys, ms) = tracker.keyUp(i + 1, ProcessInfo.processInfo.systemUptime) { held(keys, ms) }
            })
    }

    private func held(_ keys: [Int], _ ms: Int) {
        state = "Checking…"; refused = false
        phone.engine.holdRelease(keys: keys, ms: ms, ask: { peer, sas, respond in show(peer, sas, respond) }) { result, why in ended(result, why) }
    }

    /// How a try ended, for a key release and for Pair alike (the engine calls from another thread).
    private func ended(_ result: String, _ why: String) {
        DispatchQueue.main.async {
            number = nil
            switch result {
            case "paired": finished(why)
            case "closed": failed(why)
            default: page = .looking; state = why               // the keys missed each other: press again
            }
        }
    }

    /// December 2026: says how this page shows a number when Pair is pressed on the other machine.
    private func listenForPair() {
        phone.engine.holdListen(ask: { peer, sas, respond in show(peer, sas, respond) }) { result, why in ended(result, why) }
    }

    /// December 2026: Pair was pressed here, with one machine ready.
    private func pairOne() {
        one = false; state = "Pairing…"; refused = false
        phone.engine.holdPairOne(ask: { peer, sas, respond in show(peer, sas, respond) }) { result, why in ended(result, why) }
    }

    private func show(_ peer: [String: Any], _ sas: String, _ respond: @escaping (Bool) -> Void) {
        DispatchQueue.main.async {
            refused = false                         // (a number asked for from the other machine starts afresh too)
            number = (strv(peer["name"]), sas, respond); state = ""; sure = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { sure = true }
        }
    }

    private func join() {
        busy = true; state = "Looking for the computer…"; refused = false
        let c = code, a = address.trimmingCharacters(in: .whitespaces), e = phone.engine
        let had = Set(e.members().map { strv($0["id"]) })
        var with = ""
        let confirm: (String, [String: Any]) -> Bool = { sas, peer in
            let sem = DispatchSemaphore(value: 0)
            var yes = false
            with = strv(peer["name"])
            show(peer, sas) { yes = $0; sem.signal() }
            _ = sem.wait(timeout: .now() + Hold.confirmSecs)
            return yes
        }
        spawn {
            var result = "not found"
            if a.isEmpty {
                result = e.join(code: c, onSas: { _, _ in }, confirm: confirm)
            } else {
                let hp = NetAddr.parseHostPort(a) ?? (a, Lan.port)
                if let p = TcpPipe.connect(hp.0, hp.1) {
                    result = e.joinWithPipe(p, ikey: C.inviteKey(c), onSas: { _, _ in }, confirm: confirm) ? "ok" : "failed"
                }
            }
            DispatchQueue.main.async {
                busy = false; number = nil
                switch result {
                case "ok": finished(with.isEmpty ? e.members().first { !had.contains(strv($0["id"])) }.map { strv($0["name"]) } ?? "your computer" : with)
                case "failed": failed("Not paired. Check the code, and that both sides said the numbers match.")
                default: page = .looking; state = "The computer wasn't found. Check that it is showing its code, or type its address."
                }
            }
        }
    }
}
