import Foundation
import AppKit

enum Shell {
    /// Runs an executable synchronously and returns its exit status and stdout.
    @discardableResult
    static func run(_ path: String, _ args: [String]) -> (status: Int32, out: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let out = Foundation.Pipe()      // (ClipBridge has a Pipe of its own)
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return (-1, "") }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    #if !APPSTORE
    /// Runs a shell command as root via the standard macOS admin password prompt.
    /// Must be called on the main thread (NSAppleScript is not thread-safe).
    @discardableResult
    static func runAsAdmin(_ command: String, prompt: String) -> Bool {
        var error: NSDictionary?
        NSAppleScript(source: adminScript(command, prompt: prompt))?.executeAndReturnError(&error)
        return error == nil
    }

    /// The same without holding up the main thread while the password dialog waits (nobody may be there to answer it).
    static func runAsAdminInBackground(_ command: String, prompt: String, done: @escaping (Bool) -> Void) {
        let source = adminScript(command, prompt: prompt)
        DispatchQueue.global(qos: .utility).async {
            let ok = Shell.run("/usr/bin/osascript", ["-e", source]).status == 0
            DispatchQueue.main.async { done(ok) }
        }
    }

    private static func adminScript(_ command: String, prompt: String) -> String {
        let escapedCmd = command
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let escapedPrompt = prompt.replacingOccurrences(of: "\"", with: "'")
        return "do shell script \"\(escapedCmd)\" with prompt \"\(escapedPrompt)\" with administrator privileges"
    }

    #endif

    /// Single-quotes a string for /bin/sh.
    static func quote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
