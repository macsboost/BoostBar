// The actions the Action button, Shortcuts, Siri and Control Center can run. This test app has several ways of doing
// the same thing, to find out which of them iOS allows without opening the app:
//   Copy Across            reads and writes the clipboard itself, in the background
//   Copy Across Text       Shortcuts reads the clipboard, hands it over, and writes back what this returns
//   Copy Across Picture    the same for a picture
//   Send to ClipBridge     sends what is handed to it: text, a link, a picture, a file. Also for the button in the Camera app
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

// (Not asked since December 2026: the last copy wins, and the app's card offers the other one.)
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

struct SendToClipBridge: AppIntent {
    static var title: LocalizedStringResource = "Send to ClipBridge"
    static var description = IntentDescription("Sends text, a link, a picture or a file to your computers' clipboards. For photos, in a shortcut: Get Latest Photos, then this.")
    static var openAppWhenRun = false
    @Parameter(title: "Content", supportedTypeIdentifiers: ["public.image", "public.plain-text", "public.url", "public.data"]) var content: IntentFile

    static var parameterSummary: some ParameterSummary { Summary("Send \(\.$content) to your computers") }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let t = content.type ?? UTType(filenameExtension: (content.filename as NSString).pathExtension) ?? .data
        var clip = PhoneClip.nothing
        if t.conforms(to: .image) { clip = Phone.picture(content.data) }
        else if t.conforms(to: .plainText) || t.conforms(to: .url) { clip = .text(String(decoding: content.data, as: UTF8.self)) }
        else if let u = PhoneFiles.keep(content.data, name: content.filename) { clip = .files([u]) }
        let r = await Phone.shared.sendThis(clip, route: "through Shortcuts")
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
