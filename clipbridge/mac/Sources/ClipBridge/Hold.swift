// Pairing by holding a key (0.4.21): both machines on their pairing screen, the same key pressed and let go together on
// both. Which key and how long it was held make a short secret, checked with SPEKE (a password key exchange) so it never
// travels and can't be tested offline. Any number of machines may be on their pairing screens (0.5.3): only those that
// press at the same moment are considered, and exactly one must fit. See PROTOCOL.md section 6a; hold.py is the reference.
import CryptoKit
import Foundation

enum Hold {
    static let size = 256               // bytes in a group element
    static let binMs = 300, minMs = 500
    static let peerTries = 5            // wrong attempts one other machine gets, then this pairing screen ignores it
    static let tries = 20               // wrong attempts in all, whoever made them (a machine can pretend to be new ones)
    static let togetherMs = 500.0       // the two keys must have gone down this close together
    static let gatherSecs: TimeInterval = 2.5        // after letting go: how long machines that let go too are listened for
    static let laterSecs: TimeInterval = 1.5         // how long a caller is kept waiting for our own key to come up
    static let crowd = 32               // most machines called for one press
    static let idleSecs: TimeInterval = 300          // a pairing screen with nothing pressed closes after this
    static let confirmSecs: TimeInterval = 120       // how long each person has to say the numbers match (one-key pairing)
    static let readySecs: TimeInterval = 5, waitSecs: TimeInterval = 4

    /// The keys that count, by physical position: PC scan codes (set 1). Letters, digits, punctuation, space.
    static let keys: Set<Int> = Set(Array(0x02...0x0D) + Array(0x10...0x1B) + Array(0x1E...0x29) + Array(0x2B...0x35) + [0x39])

    /// Mac virtual key codes (kVK_ANSI_*) to those scan codes.
    static let macKeys: [UInt16: Int] = [
        0x00: 0x1E, 0x01: 0x1F, 0x02: 0x20, 0x03: 0x21, 0x04: 0x23, 0x05: 0x22, 0x06: 0x2C, 0x07: 0x2D,
        0x08: 0x2E, 0x09: 0x2F, 0x0B: 0x30, 0x0C: 0x10, 0x0D: 0x11, 0x0E: 0x12, 0x0F: 0x13, 0x10: 0x15,
        0x11: 0x14, 0x12: 0x02, 0x13: 0x03, 0x14: 0x04, 0x15: 0x05, 0x16: 0x07, 0x17: 0x06, 0x18: 0x0D,
        0x19: 0x0A, 0x1A: 0x08, 0x1B: 0x0C, 0x1C: 0x09, 0x1D: 0x0B, 0x1E: 0x1B, 0x1F: 0x18, 0x20: 0x16,
        0x21: 0x1A, 0x22: 0x17, 0x23: 0x19, 0x25: 0x26, 0x26: 0x24, 0x27: 0x28, 0x28: 0x25, 0x29: 0x27,
        0x2A: 0x2B, 0x2B: 0x33, 0x2C: 0x35, 0x2D: 0x31, 0x2E: 0x32, 0x2F: 0x34, 0x31: 0x39, 0x32: 0x29]

    /// A Mac key code as a scan code; other keys get a number that never counts (so a third key still spoils a hold).
    static func scan(mac code: UInt16) -> Int { macKeys[code] ?? (0x1000 + Int(code)) }

    /// The two secrets a hold could stand for: its own step of hold time first, then the nearer neighbouring step.
    /// `keys` is one key, or two; one and two never share a secret.
    static func candidates(_ keys: [Int], _ ms: Int) -> [Data] {
        let k = keys.sorted()
        let step = ms / binMs, rest = ms % binMs
        let near = rest < binMs / 2 ? step - 1 : step + 1
        if k.count == 1 { return [step, near].map { Data(String(format: "CB1 hold one|%02x|%d", k[0], $0).utf8) } }
        return [step, near].map { Data(String(format: "CB1 hold 1|%02x+%02x|%d", k[0], k[1], $0).utf8) }
    }

    static func generator(_ pw: Data) -> [UInt64] {
        var x = Data()
        for i in 0..<5 { x += Data(SHA512.hash(data: Data("CB1 speke".utf8) + Data([UInt8(i)]) + pw)) }
        let m = Mod.shared
        let lo = m.reduce(Mod.limbs(x.suffix(256))), hi = Mod.limbs(x.prefix(64))
        let xm = m.add(m.mul(hi, m.r2), lo)          // hi·2^2048 + lo, mod p
        let xmM = m.mul(xm, m.r2)
        return m.mul(m.mul(xmM, xmM), m.one)          // squared
    }

    final class Speke {
        let exp: Data
        let pub: Data
        init(_ pw: Data, priv: Data? = nil) {
            var e = priv ?? C.random(32)
            e[e.count - 1] |= 1
            exp = e
            pub = Mod.bytes(Mod.shared.pow(generator(pw), e))
        }
        func shared(_ other: Data) throws -> Data {
            let m = Mod.shared
            guard other.count == Hold.size else { throw ProtoError("bad public value") }
            let y = Mod.limbs(other)
            guard Mod.cmp(y, m.two) >= 0, Mod.cmp(y, m.pMinus2) <= 0 else { throw ProtoError("bad public value") }
            let z = m.pow(y, exp)
            guard Mod.cmp(z, m.two) >= 0 else { throw ProtoError("bad shared value") }
            return Mod.bytes(z)
        }
    }

    // Bluetooth: while the pairing screen is open a machine advertises prefix ‖ in a group with others ‖ screen id;
    // after the keys go up both sides advertise and scan for one id made from both screen ids.
    static let blePrefix = C.sha256(Data("CB1 hold ble".utf8)).prefix(8)
    static let bleExtra: TimeInterval = 8

    /// The radar: how far out a machine sits. Ping on a log scale (1 ms near the middle, 300 ms at the edge), or
    /// Bluetooth signal strength (-35 dBm near the middle, -95 dBm at the edge).
    static func radius(pingMs ms: Double) -> CGFloat { 0.18 + 0.77 * CGFloat(max(0, min(1, log10(max(1, ms)) / log10(300)))) }
    static func radius(rssi dbm: Double) -> CGFloat { 0.18 + 0.77 * CGFloat(max(0, min(1, (-dbm - 35) / 60))) }

    static func presenceUUID(_ flag: UInt8, _ sid: Data) -> String { C.uuidStr(Data(blePrefix) + Data([flag]) + sid) }

    static func parsePresence(_ u: String) -> (UInt8, Data)? {
        let b = C.unhex(u.replacingOccurrences(of: "-", with: "").lowercased())
        guard b.count == 16, Data(b.prefix(8)) == Data(blePrefix), b[b.startIndex + 8] <= 1 else { return nil }
        return (b[b.startIndex + 8], Data(b.suffix(7)))
    }

    static func pairUUID(_ a: Data, _ b: Data) -> String {
        let (lo, hi) = a.lexicographicallyPrecedes(b) ? (a, b) : (b, a)
        return C.uuidStr(C.sha256(Data("CB1 hold pair".utf8) + lo + hi).prefix(16))
    }

    static func key(_ transcript: Data, _ i: Int, _ j: Int, _ z: Data) -> Data {
        C.sha256(Data("CB1 hold".utf8) + transcript + Data([UInt8(i), UInt8(j)]) + z)
    }
    static func tag(_ k: Data, _ who: String) -> Data { C.hmac256(k, Data("CB1 hold \(who)".utf8)).prefix(16) }
    /// What the two sides of a match say the rest with: the joiner's key and the inviter's.
    static func togetherKeys(_ k: Data) -> (j: Data, v: Data) {
        let b = C.hkdf(k, salt: Data(), info: Data("CB1 hold together".utf8), 64)
        return (Data(b.prefix(32)), Data(b.suffix(32)))
    }
    static func inviteKey(_ k: Data) -> Data { C.hkdf(k, salt: Data(), info: Data("CB1 hold invite".utf8), 32) }

    /// Watches key presses on the pairing screen. A key down starts a hold; a second key makes it a two-key hold, which
    /// the engine refuses (0.5.3). The first of them to go up ends it. A third key spoils it until every key is up again.
    final class Tracker {
        private var down = Set<Int>(), keys: Set<Int>?, start: TimeInterval?, spoiled = false
        func keyDown(_ code: Int, _ t: TimeInterval) {
            if down.contains(code) { return }
            down.insert(code)
            if down.count <= 2, !spoiled { keys = down; start = t }
            else if down.count > 2 { spoiled = true; start = nil }
        }
        func keyUp(_ code: Int, _ t: TimeInterval) -> ([Int], Int)? {
            var got: ([Int], Int)?
            if let s = start, !spoiled, let k = keys, k.contains(code) {
                got = (k.sorted(), Int(((t - s) * 1000).rounded()))
                start = nil; spoiled = true
            }
            down.remove(code)
            if down.isEmpty { keys = nil; start = nil; spoiled = false }
            return got
        }
    }
}

/// Arithmetic modulo the RFC 3526 2048-bit prime, in Montgomery form, on 32 little-endian 64-bit limbs.
final class Mod {
    static let shared = Mod()
    static let n = 32
    let p: [UInt64], n0: UInt64, r2: [UInt64], one: [UInt64], two: [UInt64], pMinus2: [UInt64]

    private init() {
        let hex = "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DD"
            + "EF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7ED"
            + "EE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3DC2007CB8A163BF0598DA48361C55D39A69163FA8FD24CF5F"
            + "83655D23DCA3AD961C62F356208552BB9ED529077096966D670C354E4ABC9804F1746C08CA18217C32905E462E36CE3B"
            + "E39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9DE2BCBF6955817183995497CEA956AE515D2261898FA0510"
            + "15728E5A8AACAA68FFFFFFFFFFFFFFFF"
        let p = Mod.limbs(C.unhex(hex.lowercased()))
        self.p = p
        var inv: UInt64 = 1
        for _ in 0..<7 { inv = inv &* (2 &- p[0] &* inv) }
        n0 = 0 &- inv
        var o = [UInt64](repeating: 0, count: Mod.n); o[0] = 1
        one = o
        var t = o; t[0] = 2
        two = t
        var pm = p; pm[0] -= 2
        pMinus2 = pm
        var x = o                                       // 2^4096 mod p = R² mod p, by doubling
        for _ in 0..<(2 * 64 * Mod.n) {
            var carry: UInt64 = 0
            for i in 0..<Mod.n { let v = x[i]; x[i] = (v << 1) | carry; carry = v >> 63 }
            if carry == 1 || Mod.cmp(x, p) >= 0 { x = Mod.sub(x, p) }
        }
        r2 = x
    }

    static func limbs(_ d: Data) -> [UInt64] {
        var out = [UInt64](repeating: 0, count: n)
        let b = [UInt8](d)
        for (k, byte) in b.reversed().enumerated() where k < 8 * n { out[k / 8] |= UInt64(byte) << UInt64(8 * (k % 8)) }
        return out
    }

    static func bytes(_ a: [UInt64]) -> Data {
        var out = [UInt8](repeating: 0, count: 8 * n)
        for k in 0..<(8 * n) { out[8 * n - 1 - k] = UInt8((a[k / 8] >> UInt64(8 * (k % 8))) & 0xFF) }
        return Data(out)
    }

    static func cmp(_ a: [UInt64], _ b: [UInt64]) -> Int {
        for i in stride(from: n - 1, through: 0, by: -1) where a[i] != b[i] { return a[i] < b[i] ? -1 : 1 }
        return 0
    }

    static func sub(_ a: [UInt64], _ b: [UInt64]) -> [UInt64] {
        var r = a, borrow: UInt64 = 0
        for i in 0..<n {
            let (d1, o1) = a[i].subtractingReportingOverflow(b[i])
            let (d2, o2) = d1.subtractingReportingOverflow(borrow)
            r[i] = d2
            borrow = (o1 ? 1 : 0) + (o2 ? 1 : 0)
        }
        return r
    }

    /// a below 2^2048 to a mod p (p is above 2^2047, so one subtraction is enough).
    func reduce(_ a: [UInt64]) -> [UInt64] { Mod.cmp(a, p) >= 0 ? Mod.sub(a, p) : a }

    func add(_ a: [UInt64], _ b: [UInt64]) -> [UInt64] {
        var r = a, carry: UInt64 = 0
        for i in 0..<Mod.n {
            let (s1, o1) = a[i].addingReportingOverflow(b[i])
            let (s2, o2) = s1.addingReportingOverflow(carry)
            r[i] = s2
            carry = (o1 ? 1 : 0) + (o2 ? 1 : 0)
        }
        return carry == 1 || Mod.cmp(r, p) >= 0 ? Mod.sub(r, p) : r
    }

    @inline(__always) private static func mac(_ t: UInt64, _ a: UInt64, _ b: UInt64, _ c: UInt64) -> (UInt64, UInt64) {
        let (h, l) = a.multipliedFullWidth(by: b)
        let (s1, o1) = l.addingReportingOverflow(t)
        let (s2, o2) = s1.addingReportingOverflow(c)
        return (s2, h &+ (o1 ? 1 : 0) &+ (o2 ? 1 : 0))
    }

    /// Montgomery product a·b·R⁻¹ mod p (CIOS).
    func mul(_ a: [UInt64], _ b: [UInt64]) -> [UInt64] {
        let n = Mod.n
        var t = [UInt64](repeating: 0, count: n + 2)
        for i in 0..<n {
            var c: UInt64 = 0
            for j in 0..<n { (t[j], c) = Mod.mac(t[j], a[j], b[i], c) }
            let (s, o) = t[n].addingReportingOverflow(c)
            t[n] = s; t[n + 1] = o ? 1 : 0
            let m = t[0] &* n0
            (_, c) = Mod.mac(t[0], m, p[0], 0)
            for j in 1..<n { (t[j - 1], c) = Mod.mac(t[j], m, p[j], c) }
            let (s2, o2) = t[n].addingReportingOverflow(c)
            t[n - 1] = s2; t[n] = t[n + 1] + (o2 ? 1 : 0)
        }
        let r = Array(t[0..<n])
        return t[n] != 0 || Mod.cmp(r, p) >= 0 ? Mod.sub(r, p) : r
    }

    /// base^exp mod p; base below p, exp as big-endian bytes.
    func pow(_ base: [UInt64], _ exp: Data) -> [UInt64] {
        let bm = mul(base, r2)
        var r = mul(one, r2)
        for byte in exp {
            for bit in stride(from: 7, through: 0, by: -1) {
                r = mul(r, r)
                if (byte >> UInt8(bit)) & 1 == 1 { r = mul(r, bm) }
            }
        }
        return mul(r, one)
    }
}
