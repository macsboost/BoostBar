// ClipBridge protocol v1 primitives. Mirrors clipbridge/linux/clipbridge/crypto.py; see clipbridge/PROTOCOL.md.
import CryptoKit
import Foundation

enum C {
    static let codeAlphabet = Array("ABCDEFGHJKMNPQRSTVWXYZ23456789")
    static let tagWindow = 300

    static func sha256(_ d: Data) -> Data { Data(SHA256.hash(data: d)) }

    static func hmac256(_ key: Data, _ msg: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: msg, using: SymmetricKey(data: key)))
    }

    static func hkdf(_ ikm: Data, salt: Data, info: Data, _ length: Int) -> Data {
        let prk = hmac256(salt.isEmpty ? Data(count: 32) : salt, ikm)
        var out = Data(), t = Data()
        var i: UInt8 = 1
        while out.count < length {
            t = hmac256(prk, t + info + Data([i]))
            out += t
            i += 1
        }
        return out.prefix(length)
    }

    static func b64(_ d: Data) -> String { d.base64EncodedString() }
    static func unb64(_ s: String) -> Data? { Data(base64Encoded: s) }

    static func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }

    static func unhex(_ s: String) -> Data {
        var d = Data()
        var it = s.makeIterator()
        while let a = it.next(), let b = it.next() {
            d.append(UInt8(String([a, b]), radix: 16) ?? 0)
        }
        return d
    }

    static func u64be(_ v: UInt64) -> Data { withUnsafeBytes(of: v.bigEndian) { Data($0) } }
    static func u32be(_ v: UInt32) -> Data { withUnsafeBytes(of: v.bigEndian) { Data($0) } }
    static func u16be(_ v: UInt16) -> Data { withUnsafeBytes(of: v.bigEndian) { Data($0) } }

    static func readU32(_ d: Data) -> UInt32 {
        let b = [UInt8](d.prefix(4))
        return UInt32(b[0]) << 24 | UInt32(b[1]) << 16 | UInt32(b[2]) << 8 | UInt32(b[3])
    }

    /// A P-256 private key; serves both signing and agreement.
    final class Key {
        let raw: Data
        private let signing: P256.Signing.PrivateKey
        private let agreement: P256.KeyAgreement.PrivateKey

        init() {
            signing = P256.Signing.PrivateKey()
            raw = signing.rawRepresentation
            agreement = try! P256.KeyAgreement.PrivateKey(rawRepresentation: raw)
        }

        init?(raw: Data) {
            guard let s = try? P256.Signing.PrivateKey(rawRepresentation: raw),
                  let a = try? P256.KeyAgreement.PrivateKey(rawRepresentation: raw) else { return nil }
            signing = s; agreement = a; self.raw = raw
        }

        var pub: Data { signing.publicKey.x963Representation }

        /// SHA-256 of the shared X coordinate.
        func dh(_ peerPub: Data) throws -> Data {
            let p = try P256.KeyAgreement.PublicKey(x963Representation: peerPub)
            let s = try agreement.sharedSecretFromKeyAgreement(with: p)
            return C.sha256(s.withUnsafeBytes { Data($0) })
        }

        func sign(_ msg: Data) -> Data { (try? signing.signature(for: msg).rawRepresentation) ?? Data() }
    }

    static func verify(_ pub: Data, _ msg: Data, _ sig: Data) -> Bool {
        guard sig.count == 64, let k = try? P256.Signing.PublicKey(x963Representation: pub),
              let s = try? P256.Signing.ECDSASignature(rawRepresentation: sig) else { return false }
        return k.isValidSignature(s, for: msg)
    }

    static func nonce(_ counter: UInt64) -> Data { Data(count: 4) + u64be(counter) }

    static func seal(_ key: Data, _ counter: UInt64, _ plain: Data, aad: Data = Data()) throws -> Data {
        let box = try AES.GCM.seal(plain, using: SymmetricKey(data: key), nonce: AES.GCM.Nonce(data: nonce(counter)),
                                   authenticating: aad)
        return box.ciphertext + box.tag
    }

    static func open(_ key: Data, _ counter: UInt64, _ boxed: Data, aad: Data = Data()) throws -> Data {
        guard boxed.count >= 16 else { throw ProtoError("short") }
        let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonce(counter)),
                                        ciphertext: boxed.prefix(boxed.count - 16), tag: boxed.suffix(16))
        return try AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: aad)
    }

    static func memberId(_ signPub: Data, _ agreePub: Data) -> String { hex(sha256(signPub + agreePub).prefix(16)) }

    static func window(_ now: TimeInterval = Date().timeIntervalSince1970) -> UInt64 { UInt64(now) / UInt64(tagWindow) }

    static func groupTag(_ secret: Data, _ w: UInt64) -> Data {
        hmac256(secret, Data("CB1 tag".utf8) + u64be(w)).prefix(8)
    }

    static func groupBleUUID(_ secret: Data, _ w: UInt64 = 0) -> String {
        uuidStr(hmac256(secret, Data("CB1 ble".utf8) + u64be(w)).prefix(16))
    }

    static func normalizeCode(_ code: String) -> String {
        String(code.uppercased().filter { codeAlphabet.contains($0) })
    }

    static func newCode() -> String {
        var b = [UInt8](repeating: 0, count: 8)
        _ = SecRandomCopyBytes(kSecRandomDefault, 8, &b)
        return String(b.map { codeAlphabet[Int($0) % codeAlphabet.count] })
    }

    static func random(_ n: Int) -> Data {
        var b = [UInt8](repeating: 0, count: n)
        _ = SecRandomCopyBytes(kSecRandomDefault, n, &b)
        return Data(b)
    }

    static func inviteKey(_ code: String) -> Data {
        hkdf(Data(normalizeCode(code).utf8), salt: Data("CB1 invite".utf8), info: Data(), 32)
    }

    static func inviteTag(_ ikey: Data) -> Data { hmac256(ikey, Data("tag".utf8)).prefix(8) }
    static func inviteBleUUID(_ ikey: Data) -> String { uuidStr(hmac256(ikey, Data("ble".utf8)).prefix(16)) }

    static func uuidStr(_ b: Data) -> String {
        let h = Array(hex(b))
        func s(_ a: Int, _ z: Int) -> String { String(h[a..<z]) }
        return "\(s(0, 8))-\(s(8, 12))-\(s(12, 16))-\(s(16, 20))-\(s(20, 32))"
    }

    static func sas(_ th: Data, _ signPubJoiner: Data, _ signPubInviter: Data) -> String {
        let n = readU32(sha256(Data("CB1 sas".utf8) + th + signPubJoiner + signPubInviter)) % 1_000_000
        return String(format: "%06u", n)
    }

    static func sealTo(_ senderAgree: Key, _ senderId: String, _ recipAgreePub: Data, _ recipId: String,
                       _ plain: Data, eph: Key? = nil) throws -> Data {
        let e = eph ?? Key()
        let ids = unhex(senderId) + unhex(recipId)
        let key = hkdf(try e.dh(recipAgreePub) + senderAgree.dh(recipAgreePub), salt: Data("CB1 seal".utf8), info: ids, 32)
        return Data([0x31]) + e.pub + (try seal(key, 0, plain, aad: ids))
    }

    static func openFrom(_ recipAgree: Key, _ recipId: String, _ senderAgreePub: Data, _ senderId: String,
                         _ boxed: Data) throws -> Data {
        guard boxed.count >= 1 + 65 + 16, boxed[boxed.startIndex] == 0x31 else { throw ProtoError("not a sealed message") }
        let b = Data(boxed)
        let ephPub = b.subdata(in: 1..<66)
        let ids = unhex(senderId) + unhex(recipId)
        let key = hkdf(try recipAgree.dh(ephPub) + recipAgree.dh(senderAgreePub), salt: Data("CB1 seal".utf8), info: ids, 32)
        return try open(key, 0, b.subdata(in: 66..<b.count), aad: ids)
    }

    static func httpSigMessage(_ method: String, _ path: String, _ time: Int, _ body: Data) -> Data {
        Data("CB1 http\n\(method.uppercased())\n\(path)\n\(time)\n\(hex(sha256(body)))".utf8)
    }

    /// Counts for the hover: characters are Unicode code points, words split on whitespace.
    static func textSummary(_ text: String) -> [String: Int] {
        let words = text.unicodeScalars.split(whereSeparator: { $0.properties.isWhitespace }).count
        let lines = text.isEmpty ? 0 : text.unicodeScalars.filter { $0 == "\n" }.count + 1
        return ["chars": text.unicodeScalars.count, "words": words, "lines": lines]
    }
}

struct ProtoError: Error, CustomStringConvertible {
    let description: String
    init(_ s: String) { description = s }
}
