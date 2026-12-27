// The test app's pages: what is linked, the button, pairing, and the log to send back.
import SwiftUI
import UniformTypeIdentifiers

/// What the pages share, and the question asked when both sides have something new.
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

    func run(_ clip: PhoneClip, _ route: String) async {
        if working { return }
        working = true
        _ = try? await Phone.shared.across(clip, route: route, putItself: true) { await self.ask($0) }
        working = false
    }
}

struct MainPage: View {
    @ObservedObject private var phone = Phone.shared
    @ObservedObject private var pages = Pages.shared
    @State private var pairing = false
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button { Task { await pages.copyAcross(route: "the button in the app") } } label: {
                        Label(pages.working ? "Copying across…" : "Copy Across", systemImage: "paperclip").font(.title3.bold())
                            .foregroundStyle(pages.working || !phone.paired ? Color.gray : Color.green)
                    }
                    .disabled(pages.working || !phone.paired).accessibilityIdentifier("across")
                    if !phone.lastResult.isEmpty { Text(phone.lastResult).accessibilityIdentifier("result") }
                    PasteButton(supportedContentTypes: [.png, .jpeg, .image, .utf8PlainText]) { items in take(items) }
                        .disabled(!phone.paired)
                } footer: {
                    Text("Copy Across asks to paste, because it reads the clipboard itself. Paste is Apple's own button: it sends without asking.")
                }
                Section("Your machines") {
                    if !phone.paired { Text("None yet").foregroundStyle(.secondary) }
                    ForEach(phone.engine.linkInfo(), id: \.id) { m in
                        HStack {
                            Text(m.name)
                            Spacer()
                            Text(m.links.isEmpty ? "not linked" : m.links.map { $0.kind == "network" ? "Wi-Fi" : "Bluetooth" }.joined(separator: ", "))
                                .foregroundStyle(m.links.isEmpty ? .secondary : Color.green)
                        }
                        .accessibilityElement(children: .combine)
                        .swipeActions { Button("Remove", role: .destructive) { phone.engine.removeMember(m.id) } }
                    }
                    Button("Pair with a Computer") { pairing = true }.accessibilityIdentifier("pair")
                }
                Section(Phone.hasActionButton ? "Try the Action button" : "Copy across from any app") {
                    if Phone.hasActionButton {
                        Text("In Settings, Action Button, swipe to Shortcut and pick Copy Across under \(Phone.appName). Copy something on the computer, hold the button in another app, and paste.")
                    } else {
                        Text("In Settings, Accessibility, Touch, Back Tap, Double Tap, pick Copy Across. Copy something on the computer, tap the back of the phone twice in another app, and paste. A Copy Across shortcut on the Home Screen works too.")
                    }
                    Text("The first time you send, iOS asks: Allow Paste. To stop it asking: Settings, Apps, \(Phone.appName), Paste from Other Apps, Allow.")
                    if Phone.hasActionButton { Text("For photos too, make a shortcut and put that on the button: Get Current App. If its Name is Camera: Get Latest Photos (1), Send Photo. Otherwise: Copy Across. Then in Camera, take the photo and hold the button.") }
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
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var phone = Phone.shared
    @State private var code = ""
    @State private var address = ""
    @State private var state = ""
    @State private var number: (peer: String, sas: String, answer: (Bool) -> Void)?
    @State private var tracker = Hold.Tracker()
    @State private var pressed: Int?
    @State private var busy = false
    @State private var refused = false              // They Don't was pressed here

    var body: some View {
        NavigationStack {
            Form {
                if let n = number {
                    Section("Does \(n.peer) show the same number?") {
                        Text(n.sas).font(.system(size: 44, weight: .bold, design: .monospaced)).frame(maxWidth: .infinity).accessibilityIdentifier("number")
                        Button("They Match") { n.answer(true); number = nil }.accessibilityIdentifier("match")
                        Button("They Don't", role: .destructive) { refused = true; n.answer(false); number = nil }.accessibilityIdentifier("nomatch")
                    }
                }
                Section {
                    TextField("Code", text: $code).textInputAutocapitalization(.characters).autocorrectionDisabled().font(.title3.monospaced())
                        .accessibilityIdentifier("code")
                    TextField("Address", text: $address).keyboardType(.numbersAndPunctuation).autocorrectionDisabled()
                        .accessibilityIdentifier("address")
                    Button("Pair") { join() }.disabled(busy || code.isEmpty).accessibilityIdentifier("join")
                } header: { Text("Type a code") } footer: {
                    Text("On the computer: Add a Machine, Show a Code. The address is only needed if the computer isn't found, for example 192.168.1.20.")
                }
                Section {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 5), spacing: 8) {
                        ForEach(1...10, id: \.self) { i in key(i) }
                    }
                } header: { Text("Or hold one key") } footer: {
                    Text("Open Pair on the computer. Hold the same number on both for a second or two and let go together. Works over Bluetooth.")
                }
                if !state.isEmpty { Text(state).accessibilityIdentifier("pairstate") }
            }
            .navigationTitle("Pair")
            .toolbar { Button("Done") { dismiss() } }
            .onAppear {
                phone.startBluetooth(); phone.engine.openHold()
                phone.lookAround { phone.engine.hold != nil }
            }
            .onDisappear { phone.engine.closeHold(); number?.answer(false) }
        }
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

    private static let refusal = "Not paired, because the numbers were different. That is what the check is for. Start again on both, and pair only if they are the same."

    private func held(_ keys: [Int], _ ms: Int) {
        state = "Looking for the other machine…"; refused = false
        phone.engine.holdRelease(keys: keys, ms: ms, ask: { peer, sas, respond in show(peer, sas, respond) }) { result, why in
            DispatchQueue.main.async {
                number = nil
                if result == "paired" { finished(why) } else { state = refused ? Self.refusal : why; if result == "closed" { phone.engine.openHold() } }
            }
        }
    }

    private func show(_ peer: [String: Any], _ sas: String, _ respond: @escaping (Bool) -> Void) {
        DispatchQueue.main.async { number = (strv(peer["name"]), sas, respond); state = "" }
    }

    private func finished(_ names: String) {
        state = "Paired with \(names)"
        phone.allowNotices()
        phone.engine.callMembers()
    }

    private func join() {
        busy = true; state = "Looking for the computer…"; refused = false
        let c = code, a = address.trimmingCharacters(in: .whitespaces), e = phone.engine
        let confirm: (String, [String: Any]) -> Bool = { sas, peer in
            let sem = DispatchSemaphore(value: 0)
            var yes = false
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
                case "ok": finished(e.members().map { strv($0["name"]) }.joined(separator: ", ")); code = ""
                case "failed": code = ""; state = refused ? Self.refusal : "Not paired. Check the code, and that both sides said the numbers match."
                default: state = "The computer wasn't found. Check that it is showing its code, or type its address."
                }
            }
        }
    }
}
