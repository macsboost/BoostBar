// The actions the Action button, Shortcuts, Siri and Control Center can run. This test app has several ways of doing
// the same thing, to find out which of them iOS allows without opening the app:
//   Copy Across            reads and writes the clipboard itself, in the background
//   Copy Across Text       Shortcuts reads the clipboard, hands it over, and writes back what this returns
//   Copy Across Picture    the same for a picture
//   Send Photo             sends a picture handed to it: for the button held in the Camera app
//   Open and Copy Across   opens the app and does it there: the way that is left if the others fail
import AppIntents
import Foundation
import UIKit
import UniformTypeIdentifiers

enum Side: String, AppEnum {
    case get, send
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Which copy"
    static var caseDisplayRepresentations: [Side: DisplayRepresentation] = [
        .get: "Get the computer's copy", .send: "Send this phone's copy",
    ]
}

private func question(_ from: String) -> IntentDialog { "\(from) and this phone both have a new copy. Which one?" }

struct CopyAcross: AppIntent {
    static var title: LocalizedStringResource = "Copy Across"
    static var description = IntentDescription("Gets the newest copy from your computers, or sends them this phone's.")
    static var openAppWhenRun = false
    @Parameter(title: "Which copy") var side: Side?

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let p = Phone.shared
        let mine = await p.background { p.read("Copy Across, straight from iOS") }
        let r = try await p.across(mine, route: "in the background, by itself", putItself: true) { from in
            try await $side.requestDisambiguation(among: [.get, .send], dialog: question(from)) == .get
        }
        return .result(dialog: "\(r.message)")
    }
}

struct CopyAcrossText: AppIntent {
    static var title: LocalizedStringResource = "Copy Across Text"
    static var description = IntentDescription("For a shortcut: Get Clipboard, then this, then Copy to Clipboard.")
    static var openAppWhenRun = false
    @Parameter(title: "Clipboard") var clipboard: String
    @Parameter(title: "Which copy") var side: Side?

    static var parameterSummary: some ParameterSummary { Summary("Copy \(\.$clipboard) across") }

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let r = try await Phone.shared.across(clipboard.isEmpty ? .nothing : .text(clipboard), route: "text through Shortcuts", putItself: false) { from in
            try await $side.requestDisambiguation(among: [.get, .send], dialog: question(from)) == .get
        }
        if case .text(let s)? = r.clip { return .result(value: s, dialog: "\(r.message)") }
        if case .picture? = r.clip { return .result(value: clipboard, dialog: "That was a picture: use Copy Across Picture.") }
        return .result(value: clipboard, dialog: "\(r.message)")
    }
}

struct CopyAcrossPicture: AppIntent {
    static var title: LocalizedStringResource = "Copy Across Picture"
    static var description = IntentDescription("For a shortcut: Get Clipboard, then this, then Copy to Clipboard.")
    static var openAppWhenRun = false
    @Parameter(title: "Clipboard", supportedTypeIdentifiers: ["public.image"]) var clipboard: IntentFile
    @Parameter(title: "Which copy") var side: Side?

    static var parameterSummary: some ParameterSummary { Summary("Copy \(\.$clipboard) across") }

    func perform() async throws -> some IntentResult & ReturnsValue<IntentFile> & ProvidesDialog {
        let r = try await Phone.shared.across(Phone.picture(clipboard.data), route: "picture through Shortcuts", putItself: false) { from in
            try await $side.requestDisambiguation(among: [.get, .send], dialog: question(from)) == .get
        }
        if case .picture(let d, let mime, _, _)? = r.clip {
            let t = UTType(mimeType: mime) ?? .jpeg
            return .result(value: IntentFile(data: d, filename: "Picture." + (t.preferredFilenameExtension ?? "jpg"), type: t), dialog: "\(r.message)")
        }
        return .result(value: clipboard, dialog: "\(r.message)")
    }
}

struct SendPhoto: AppIntent {
    static var title: LocalizedStringResource = "Send Photo"
    static var description = IntentDescription("Sends a photo to your computers' clipboards. In a shortcut: Get Latest Photos, then this.")
    static var openAppWhenRun = false
    @Parameter(title: "Photo", supportedTypeIdentifiers: ["public.image"]) var photo: IntentFile

    static var parameterSummary: some ParameterSummary { Summary("Send \(\.$photo) to your computers") }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let r = await Phone.shared.sendPhoto(Phone.picture(photo.data), route: "through Shortcuts")
        return .result(dialog: "\(r.message)")
    }
}

struct OpenAndCopyAcross: AppIntent {
    static var title: LocalizedStringResource = "Open and Copy Across"
    static var description = IntentDescription("Opens ClipBridge and copies across there.")
    static var openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        for _ in 0..<100 where UIApplication.shared.applicationState != .active { try await Task.sleep(nanoseconds: 30_000_000) }
        await Pages.shared.copyAcross(route: "the app was opened for it")
        return .result()
    }
}

struct ClipBridgeShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: CopyAcross(), phrases: ["Copy across with \(.applicationName)", "\(.applicationName)"],
                    shortTitle: "Copy Across", systemImageName: "paperclip")
        AppShortcut(intent: OpenAndCopyAcross(), phrases: ["Open \(.applicationName) and copy across"],
                    shortTitle: "Open and Copy Across", systemImageName: "arrow.up.forward.app")
    }
}
