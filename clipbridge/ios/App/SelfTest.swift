// The shared test messages and the core's own self-test, with the phone's cryptography, then what a press does.
//   xcrun simctl launch --console booted com.macsboost.clipbridge --selftest
import Foundation

enum SelfTest {
    static func run() -> Never {
        setvbuf(stdout, nil, _IONBF, 0)
        var failed = false
        func say(_ name: String, _ bad: [String]) {
            print(bad.isEmpty ? "PASS \(name)" : "FAIL \(name): " + bad.joined(separator: ", "))
            if !bad.isEmpty { failed = true }
        }
        if let u = Bundle.main.url(forResource: "v1", withExtension: "json"), let d = try? Data(contentsOf: u), let v = try? jsonDict(d) {
            say("vectors", Vectors.check(v))
        } else { say("vectors", ["v1.json not found"]) }
        say("loopback", Vectors.loopback())
        say("decisions", decisions())
        say("sockets", sockets())
        say("bonjour", Bonjour.check().bad)
        print(failed ? "SELFTEST FAILED" : "SELFTEST PASSED")
        exit(failed ? 1 : 0)
    }

    private static func decisions() -> [String] {
        var bad: [String] = []
        for (phone, other, want) in [(false, true, Way.get), (true, false, .send), (true, true, .send), (false, false, .nothing)]
        where decide(phoneChanged: phone, otherHasNew: other) != want { bad.append("\(phone) \(other)") }
        if PhoneClip.text("a").key == PhoneClip.text("b").key || PhoneClip.nothing.key != nil { bad.append("content keys") }
        return bad
    }

    /// The network part closed and opened again, as each time the app leaves the screen and comes back.
    private static func sockets() -> [String] {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sockets-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let e = Engine(store: Store(dir: dir, name: "sockets", platform: "ios", keychain: false), clip: nil, ui: nil)
        let l = Lan(engine: e, loopbackOnly: true)
        var bad: [String] = []
        for n in 1...3 {
            guard let p = TcpPipe.connect("127.0.0.1", l.tcpPort, timeout: 2) else { bad.append("no connection, opening \(n)"); break }
            p.close()
            let port = l.tcpPort
            l.stop()
            if let q = TcpPipe.connect("127.0.0.1", port, timeout: 1) { q.close(); bad.append("still listening after stop \(n)") }
            l.start()
        }
        l.stop()
        return bad
    }
}
