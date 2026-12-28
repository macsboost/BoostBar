// What Send to ClipBridge in the share sheet leaves for the app: files too large to send from there.
import Foundation

enum Shared {
    private static var folder: URL? { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Paperclip.group)?.appendingPathComponent("Inbox", isDirectory: true) }

    /// Moves the files over. False when there is no room.
    static func leave(_ urls: [URL]) -> Bool {
        guard let f = folder?.appendingPathComponent(UUID().uuidString, isDirectory: true),
              (try? FileManager.default.createDirectory(at: f, withIntermediateDirectories: true)) != nil else { return false }
        for u in urls where (try? FileManager.default.moveItem(at: u, to: f.appendingPathComponent(u.lastPathComponent))) == nil {
            try? FileManager.default.removeItem(at: f)
            return false
        }
        return true
    }

    /// What waits, each only once, and not after a day. It is deleted a day after it was left.
    static func inbox() -> [(URL, String)] {
        guard let f = folder, let all = try? FileManager.default.contentsOfDirectory(at: f, includingPropertiesForKeys: [.creationDateKey]) else { return [] }
        let done = Set(Paperclip.kept?.stringArray(forKey: "inboxDone") ?? [])
        var out: [(URL, String)] = []
        for u in all {
            let at = (try? u.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
            if Date().timeIntervalSince(at) > 86400 { try? FileManager.default.removeItem(at: u); continue }
            if !done.contains(u.lastPathComponent) { out.append((u, "files")) }
        }
        Paperclip.kept?.set(all.map { $0.lastPathComponent }, forKey: "inboxDone")
        return out
    }
}
