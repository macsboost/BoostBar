// What a member keeps: its two keys (in the login Keychain) and the group and settings (one JSON file).
import Foundation
import Security

final class Store {
    private let path: URL
    var dir: URL { path.deletingLastPathComponent() }
    private let lock = NSRecursiveLock()
    private var d: [String: Any] = [:]
    let sign: C.Key
    let agree: C.Key
    #if os(iOS)
    static let service = "com.macsboost.clipbridge"
    #else
    static let service = "com.macsboost.clipbridge-beta"
    #endif

    init(dir: URL, name: String, platform: String, keychain: Bool = true) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        path = dir.appendingPathComponent("state.json")
        if let data = try? Data(contentsOf: path), let o = try? jsonDict(data) { d = o }
        var keys = keychain ? Store.loadKeys() : nil
        if keys == nil, let s = C.unb64(strv(d["sign"])), let a = C.unb64(strv(d["agree"])) { keys = (s, a) }
        if let k = keys, let s = C.Key(raw: k.0), let a = C.Key(raw: k.1) {
            sign = s; agree = a
        } else {
            sign = C.Key(); agree = C.Key()
            if keychain { Store.saveKeys(sign.raw, agree.raw) }
            if !keychain || Store.loadKeys() == nil {       // Keychain refused: keep them in the 0600 file
                d["sign"] = C.b64(sign.raw); d["agree"] = C.b64(agree.raw)
            }
            d["added"] = Int(Date().timeIntervalSince1970 * 1000)
        }
        let defaults: [String: Any] = ["name": name, "platform": platform, "enabled": true, "paused": false,
                                       "display_level": 2, "route_mode": "auto", "network_limit_mb": 128,
                                       "added": Int(Date().timeIntervalSince1970 * 1000)]
        for (k, v) in defaults where d[k] == nil { d[k] = v }
        save()
    }

    var me: [String: Any] {
        ["id": C.memberId(sign.pub, agree.pub), "sign_pub": C.b64(sign.pub), "agree_pub": C.b64(agree.pub),
         "name": strv(d["name"]), "platform": strv(d["platform"]), "added": intv(d["added"])]
    }

    func get(_ k: String) -> Any? { lock.lock(); defer { lock.unlock() }; return d[k] }
    func bool(_ k: String) -> Bool { (get(k) as? Bool) ?? false }

    func set(_ k: String, _ v: Any?) {
        lock.lock(); defer { lock.unlock() }
        d[k] = v
        save()
    }

    private func save() {
        lock.lock(); defer { lock.unlock() }
        if let data = try? JSONSerialization.data(withJSONObject: d, options: [.prettyPrinted]) {
            try? data.write(to: path, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
        }
    }

    private static func loadKeys() -> (Data, Data)? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: "member-keys", kSecReturnData as String: true]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data, data.count == 64 else {
            return nil
        }
        return (data.subdata(in: 0..<32), data.subdata(in: 32..<64))
    }

    private static func saveKeys(_ s: Data, _ a: Data) {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                   kSecAttrAccount as String: "member-keys"]
        SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecValueData as String] = s + a
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }
}
