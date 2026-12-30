// Only in the simulator: lets clipbridge/ios/test/human.py be the person holding the phone. Started with
// "--drive <port>"; listens on 127.0.0.1 and takes one JSON object a line, answering each with one.
#if targetEnvironment(simulator)
import Foundation
import UIKit

enum Drive {
    private static var number: (sas: String, answer: (Bool) -> Void)?
    private static var pairing = ""
    private static let lock = NSLock()

    static func start() {
        let a = ProcessInfo.processInfo.arguments
        guard let i = a.firstIndex(of: "--drive"), i + 1 < a.count, let port = UInt16(a[i + 1]) else { return }
        Phone.shared.slowMachine = true
        Phone.shared.driven = true
        spawn {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            var one: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
            var s = sockaddr_in()
            s.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); s.sin_family = sa_family_t(AF_INET)
            s.sin_port = port.bigEndian; s.sin_addr.s_addr = inet_addr("127.0.0.1")
            // (after a restart the app before this one may not have let go of the port yet)
            var ok = false
            for _ in 0..<100 where !ok {
                ok = withUnsafePointer(to: &s) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } } == 0
                if !ok { Thread.sleep(forTimeInterval: 0.3) }
            }
            guard ok, listen(fd, 4) == 0 else { print("drive: port \(port) is taken"); return }
            while true {
                let c = accept(fd, nil, nil)
                if c < 0 { continue }
                setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                spawn { serve(c) }
            }
        }
    }

    private static func serve(_ c: Int32) {
        var buf = Data(), chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = recv(c, &chunk, chunk.count, 0)
            if n <= 0 { close(c); return }
            buf.append(contentsOf: chunk[0..<n])
            while let nl = buf.firstIndex(of: 10) {
                let line = Data(buf[buf.startIndex..<nl])
                buf = Data(buf[buf.index(after: nl)...])
                let reply = jsonData(answer((try? jsonDict(line)) ?? [:])) + Data([10])
                var off = 0
                reply.withUnsafeBytes { p in
                    while off < reply.count { let k = send(c, p.baseAddress! + off, reply.count - off, 0); if k <= 0 { break }; off += k }
                }
            }
        }
    }

    private static func answer(_ m: [String: Any]) -> [String: Any] {
        let p = Phone.shared
        switch strv(m["do"]) {
        case "copy":                                // the person copies text in some app
            DispatchQueue.main.sync { UIPasteboard.general.string = strv(m["text"]) }
        case "picture":
            guard let d = C.unb64(strv(m["data"])) else { return ["error": "no picture"] }
            DispatchQueue.main.sync { UIPasteboard.general.setData(d, forPasteboardType: "public.png") }
        case "paste":                               // the person pastes
            switch p.read("the test pastes", quiet: true) {
            case .text(let s): return ["kind": "text", "text": s]
            case .picture(let d, _, let w, let h): return ["kind": "picture", "sha": C.hex(C.sha256(d)), "width": w, "height": h]
            default: return ["kind": "nothing"]
            }
        case "also":                                // the person taps Get beside "Office PC had a copy too"
            return ["got": p.getAside()]
        case "older":                               // the person taps Get beside "Copied 6 min ago on Office PC"
            return ["said": p.getOlder()]
        case "press":                               // the person holds the button; "choice" answers the question if it comes
            let sem = DispatchSemaphore(value: 0)
            var out: [String: Any] = [:]
            Task.detached {
                var asked = false
                let r = try? await p.across(p.read("the test's button"), route: "the test's button", putItself: true) { _ in asked = true; return strv(m["choice"]) == "get" }
                out = ["way": r?.way.rawValue ?? "error", "message": r?.message ?? "", "asked": asked]
                sem.signal()
            }
            sem.wait()
            return out
        case "opened":                              // the person opens ClipBridge, and it sends what was copied; "choice" as above
            let sem = DispatchSemaphore(value: 0)
            var out: [String: Any] = [:]
            p.cameToFront()
            let sends = DispatchQueue.main.sync { p.openingSends() }
            if !sends { return ["way": "nothing", "message": "", "asked": false] }
            Task.detached {
                var asked = false
                let r = await p.sendOnOpening { _ in asked = true; return strv(m["choice"]) == "get" }
                out = ["way": r?.way.rawValue ?? "nothing", "message": r?.message ?? "", "asked": asked]
                sem.signal()
            }
            sem.wait()
            return out
        case "photo":                               // the person takes a photo and holds the button in the Camera app
            guard let d = C.unb64(strv(m["data"])) else { return ["error": "no picture"] }
            let sem = DispatchSemaphore(value: 0)
            var said = ""
            Task.detached { said = await p.sendThis(Phone.picture(d), route: "the test's button").message; sem.signal() }
            sem.wait()
            return ["message": said]
        case "look":                                // the person opens Control Center and looks at the paperclip
            return ["green": Paperclip.look("the test looks", 12)]         // (the simulators on GitHub can stand still for seconds)
        case "tap":
            let sem = DispatchSemaphore(value: 0)
            var said = ""
            Task.detached { said = await p.paperclipTapped(green: (m["green"] as? Bool) ?? false); sem.signal() }
            sem.wait()
            return ["message": said]
        case "open": p.cameToFront()                // ClipBridge on screen
        case "leave":                               // the person goes to another app
            DispatchQueue.main.sync { p.leftFront() }
            Thread.sleep(forTimeInterval: 0.6)
        case "knows":                               // where a member is: finding it is not what these tests test
            var a = (p.engine.store.get("addrs") as? [String: Any]) ?? [:]
            a[strv(m["id"])] = ["lan": [strv(m["address"])], "at": Int(Date().timeIntervalSince1970)] as [String: Any]
            p.engine.store.set("addrs", a)
            p.tellPaperclip()
            if p.inFront { p.engine.callMembers() }
        case "age": p.age(Double(intv(m["secs"])))
        case "state":
            return ["waiting": p.incoming() != nil, "result": p.lastResult, "also": DispatchQueue.main.sync { p.asideNow != nil },
                    "older": p.olderWords(),
                    "links": p.engine.linkInfo().filter { !$0.links.isEmpty }.count, "members": p.engine.members().count]
        case "pair":
            lock.lock(); pairing = "looking"; number = nil; lock.unlock()
            spawn {
                let hp = NetAddr.parseHostPort(strv(m["address"])) ?? ("127.0.0.1", Lan.port)
                var ok = false
                if let pipe = TcpPipe.connect(hp.0, hp.1) {
                    ok = p.engine.joinWithPipe(pipe, ikey: C.inviteKey(strv(m["code"])), onSas: { _, _ in }) { sas, _ in
                        let sem = DispatchSemaphore(value: 0)
                        var yes = false
                        lock.lock(); number = (sas, { yes = $0; sem.signal() }); lock.unlock()
                        _ = sem.wait(timeout: .now() + 60)
                        return yes
                    }
                }
                if ok { p.engine.callMembers() }
                lock.lock(); pairing = ok ? "paired" : "not paired"; number = nil; lock.unlock()
            }
        case "pairone":                             // December 2026: the person presses Pair, with one machine ready
            lock.lock(); pairing = "looking"; number = nil; lock.unlock()
            if p.engine.hold == nil { p.engine.openHold(); p.lookAround { p.engine.hold != nil } }
            spawn {
                let end = Date().addingTimeInterval(10)             // the other machine's pairing screen has to be seen first
                while p.engine.holdOne() == nil && Date() < end { Thread.sleep(forTimeInterval: 0.1) }
                p.engine.holdPairOne(ask: { _, sas, respond in
                    lock.lock(); number = (sas, respond); lock.unlock()
                }) { result, _ in
                    if result == "paired" { p.engine.callMembers() }
                    lock.lock(); pairing = result == "paired" ? "paired" : "not paired"; number = nil; lock.unlock()
                }
            }
        case "pairing": lock.lock(); defer { lock.unlock() }; return ["state": pairing, "number": number?.sas ?? ""]
        case "match": lock.lock(); let n = number; lock.unlock(); n?.answer((m["yes"] as? Bool) ?? false)
        case "log": return ["lines": p.engine.logSnapshot().suffix(intv(m["last"])).map { l in l.filter { JSONSerialization.isValidJSONObject([$0.value]) } }]
        default: return ["error": "unknown"]
        }
        return ["ok": true]
    }
}
#endif
