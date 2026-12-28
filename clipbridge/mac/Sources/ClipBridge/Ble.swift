// Bluetooth Low Energy transport (CoreBluetooth), central and peripheral. See PROTOCOL.md section 3.
// Data goes without per-piece replies (notifications one way, writes without response the other), so several
// pieces travel in each radio slot; the radio still resends anything lost, and the secure channel rejects any gap.
import CoreBluetooth
import Foundation

/// The 1-byte piece numbers on a Bluetooth link, so a missing piece is caught at once instead of stalling.
final class PieceSeq {
    private var out: UInt8 = 0
    private var exp: UInt8?
    private(set) var got = 0
    init(expect: UInt8?) { exp = expect }
    func tag(_ chunk: Data) -> Data { var d = Data([out]); d.append(chunk); out &+= 1; return d }
    func strip(_ data: Data) throws -> Data {
        guard let n = data.first else { throw PipeClosed("empty Bluetooth piece") }
        if let e = exp, n != e { throw PipeClosed("Bluetooth piece \(e) missing (got \(n) after \(got) B)") }
        exp = n &+ 1
        got += data.count - 1
        return Data(data.dropFirst())       // a fresh Data, indexed from 0
    }
}

let bleKnock = Data([0, 0, 0, 0, 1, 0])    // piece number 0, then the frame 00: opens a pipe
let bleBarrier = 32                          // every 32nd piece a central writes asks for a reply (PROTOCOL.md)

final class Ble: NSObject, Transport, CBCentralManagerDelegate, CBPeripheralDelegate, CBPeripheralManagerDelegate {
    static let rxUUID = CBUUID(string: "c1b0b001-7a3c-4c1b-9b1d-626f6f737462")
    static let txUUID = CBUUID(string: "c1b0b002-7a3c-4c1b-9b1d-626f6f737462")
    let engine: Engine
    private let q = DispatchQueue(label: "clipbridge.ble")
    private var central: CBCentralManager!
    private var periph: CBPeripheralManager!
    private(set) var note = "starting"
    var canAdvertise: Bool { periph?.state == .poweredOn }

    // peripheral side
    private var services: [String: CBMutableService] = [:]            // uuid string -> service
    private var inPipes: [String: (pipe: QueuePipe, de: Deframer, knocked: Bool, seq: PieceSeq)] = [:]   // "central|service"
    private let ready = DispatchSemaphore(value: 0)
    // central side
    private var links: [UUID: Link] = [:]
    private var scanning: Set<String> = []
    /// Advertisers of our group, to dial when allowed, with when each was last seen advertising. A phone changes its
    /// Bluetooth address about every 15 minutes; an address not seen for `seenFresh` seconds is forgotten, not dialed
    /// (the Mac retried a phone's old addresses every 15 to 30 s for as long as it ran).
    private var seen: [UUID: (p: CBPeripheral, uuid: String, at: Date)] = [:]
    static let seenFresh: TimeInterval = 90
    /// Without duplicates, CoreBluetooth reports each advertiser once per scan: the scan is started again this often,
    /// so devices still advertising are seen again and keep their place in `seen`.
    static let rescanEvery: TimeInterval = 40
    private var scanStarted = Date.distantPast
    private var subscribers: [UUID: CBCentral] = [:]                  // centrals subscribed to our notifications
    private var wasTracing = false
    private var waiter: (uuid: String, sem: DispatchSemaphore, set: (Pipe) -> Bool)?

    final class Link {
        let p: CBPeripheral
        var uuid: String
        var rx: CBCharacteristic?
        var tx: CBCharacteristic?
        var pipe: QueuePipe?
        let de = Deframer()
        let seq = PieceSeq(expect: 0)
        var sentPieces = 0
        let wrote = DispatchSemaphore(value: 0)
        let room = DispatchSemaphore(value: 0)
        var failed = false
        var started = Date()
        var group = false                  // a link to our group (dial rules apply), not an invitation
        init(_ p: CBPeripheral, _ uuid: String) { self.p = p; self.uuid = uuid }
    }

    init(engine: Engine) {
        self.engine = engine
        super.init()
        // Both on their own queue, so neither can report its state before the other exists: the first report calls
        // sync(), which uses both, and the app crashed at launch when that ran before the second was made.
        q.sync {
            central = CBCentralManager(delegate: self, queue: q)
            periph = CBPeripheralManager(delegate: self, queue: q)
        }
        engine.transports.append(self)
        spawn {
            var n = 0
            while true {
                Thread.sleep(forTimeInterval: 2); n += 1
                if n % 8 == 0 { self.sync() }    // also starts the scan again every 40 s (see rescanEvery)
                self.q.async {
                    self.redial()                   // machines we held back from may be ready to dial now
                    // A speed test or trace starting: ask again for low latency, as the system may have moved it.
                    let tr = self.engine.tracing
                    if tr && !self.wasTracing { self.subscribers.values.forEach { self.askLowLatency($0, why: "trace started") } }
                    self.wasTracing = tr
                }
            }
        }
    }

    private func log(_ s: String) { engine.log(["what": "bluetooth", "note": s]) }

    private func wanted() -> [String] {
        // Bluetooth switched off on this machine (BoostBar's Enable Bluetooth): advertise and scan for nothing
        if (engine.store.get("bluetooth") as? Bool) == false { return [] }
        var ids: [String] = []
        if let hu = engine.holdBleUUID() { ids.append(hu) }     // 0.4.21: pairing screen open; first, so it fits the advertisement
        if let secret = engine.groupSecret(), engine.store.bool("enabled") { ids.append(C.groupBleUUID(secret)) }
        if let inv = engine.inviteOpen() { ids.append(C.inviteBleUUID(inv.key)) }
        if let w = waiter, !ids.contains(w.uuid) { ids.append(w.uuid) }   // joining: advertise too
        return ids
    }

    private func myInviteUUID() -> String? { engine.holdInviterUUID() ?? engine.inviteOpen().map { C.inviteBleUUID($0.key) } }

    func groupChanged() { sync() }
    func inviteChanged() { sync() }

    private func sync() {
        q.async {
            let want = self.wanted()
            self.syncPeripheral(want)
            self.syncScan(want)
        }
    }

    // MARK: peripheral
    private func syncPeripheral(_ want: [String]) {
        guard periph.state == .poweredOn else { return }
        var changed = false
        for (u, s) in services where !want.contains(u) {
            periph.remove(s)
            services.removeValue(forKey: u)
            for (k, v) in inPipes where k.hasSuffix("|" + u) { v.pipe.close(); inPipes.removeValue(forKey: k) }
            changed = true
        }
        for u in want where services[u] == nil {
            let s = CBMutableService(type: CBUUID(string: u), primary: true)
            s.characteristics = [
                CBMutableCharacteristic(type: Ble.rxUUID, properties: [.write, .writeWithoutResponse], value: nil, permissions: [.writeable]),
                CBMutableCharacteristic(type: Ble.txUUID, properties: [.notify], value: nil, permissions: [.readable]),
            ]
            periph.add(s)
            services[u] = s
            changed = true
        }
        if changed || (!want.isEmpty && !periph.isAdvertising) {
            periph.stopAdvertising()
            if !want.isEmpty {
                periph.startAdvertising([CBAdvertisementDataServiceUUIDsKey: want.map { CBUUID(string: $0) }])
            }
        }
    }

    func peripheralManagerDidUpdateState(_ p: CBPeripheralManager) {
        note = Ble.describe(p.state)
        if p.state != .poweredOn { services = [:] }
        engine.ui?.stateChanged()
        sync()
    }

    func peripheralManagerDidStartAdvertising(_ p: CBPeripheralManager, error: Error?) {
        if let e = error { log("cannot advertise: \(e.localizedDescription)") }
    }

    func peripheralManager(_ p: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        for r in requests {
            guard let svc = r.characteristic.service?.uuid.uuidString.lowercased(), let data = r.value else { continue }
            let key = r.central.identifier.uuidString + "|" + svc
            // The knock opens a new pipe: whatever was left from an earlier connection by the same machine is
            // dropped, so its leftovers can't swallow the new connection's first frames.
            let knock = data == bleKnock
            if knock, let old = inPipes.removeValue(forKey: key) { old.pipe.close() }
            if inPipes[key] == nil || inPipes[key]!.pipe.closed {
                guard let tx = services[svc]?.characteristics?.first(where: { $0.uuid == Ble.txUUID }) as? CBMutableCharacteristic else { continue }
                let cen = r.central
                let seq = PieceSeq(expect: knock ? 1 : nil)
                let pipe = QueuePipe(kind: "bluetooth") { [weak self] frame in
                    guard let self = self else { throw PipeClosed("closed") }
                    let all = ClipBridge.frame(frame)
                    let step = max(20, cen.maximumUpdateValueLength) - 1      // one byte of each piece is its number
                    var i = 0
                    while i < all.count {
                        let piece = seq.tag(all.subdata(in: i..<min(all.count, i + step)))
                        // Wait for room by time, not by count: "ready" signals pile up while nobody waits, so a
                        // count of retries could run out in milliseconds and leave half a frame on the wire.
                        var sent = false, refused = 0
                        let t0 = Date(), deadline = Date().addingTimeInterval(20)
                        while !sent {
                            sent = self.q.sync { self.periph.updateValue(piece, for: tx, onSubscribedCentrals: [cen]) }
                            if !sent {
                                refused += 1
                                if Date() > deadline {
                                    self.engine.trace("ble notify", "\(piece.count) B GAVE UP: queue full for 20 s (\(refused) tries)")
                                    throw PipeClosed("bluetooth send stalled for 20 s")
                                }
                                _ = self.ready.wait(timeout: .now() + 0.05)
                            }
                        }
                        self.engine.trace("ble notify", String(format: "%d B queued after %.1f ms", piece.count, Date().timeIntervalSince(t0) * 1000)
                                          + (refused > 0 ? " (queue full \(refused) times first)" : ""))
                        i += step
                    }
                }
                inPipes[key] = (pipe, Deframer(), knock, seq)
                log("connected as peripheral to central \(r.central.identifier.uuidString.prefix(8)), piece size \(r.central.maximumUpdateValueLength) bytes, fast mode (notifications)" + (knock ? "" : ", no knock first"))
                if let w = waiter, w.uuid == svc {
                    if w.set(pipe) { w.sem.signal() }
                } else {
                    spawn { self.engine.handlePipe(pipe, initiator: false) }
                }
            }
            if knock { continue }
            engine.trace("ble piece in", "\(data.count) B written to us")
            if var e = inPipes[key] {
                do {
                    for f in try e.de.push(try e.seq.strip(data)) {
                        if !e.knocked { e.knocked = true; if f == Data([0x00]) { continue } }
                        e.pipe.feed(f)
                    }
                    inPipes[key] = e
                } catch {
                    log("closing the link: \(error)")
                    e.pipe.close()
                }
            }
        }
        if let first = requests.first { p.respond(to: first, withResult: .success) }
    }

    func peripheralManagerIsReady(toUpdateSubscribers p: CBPeripheralManager) {
        engine.trace("ble ready", "room in the send queue again")
        ready.signal()
    }

    func peripheralManager(_ p: CBPeripheralManager, central: CBCentral, didSubscribeTo ch: CBCharacteristic) {
        log("central \(central.identifier.uuidString.prefix(8)) subscribed, piece size \(central.maximumUpdateValueLength) bytes")
        subscribers[central.identifier] = central
        askLowLatency(central, why: "subscribed")
    }

    /// As the peripheral, macOS otherwise uses its default (medium) latency and renegotiates the link to about 60 ms,
    /// overriding the Windows central's request for a fast link: 0.4.5 logged 60 ms throughout, 12-15 KB/s, against
    /// 70 KB/s at about 15 ms. Must run on the manager's queue.
    private func askLowLatency(_ c: CBCentral, why: String) {
        periph.setDesiredConnectionLatency(.low, for: c)
        log("asked macOS for low connection latency with central \(c.identifier.uuidString.prefix(8)) (\(why))")
    }

    func peripheralManager(_ p: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom ch: CBCharacteristic) {
        log("central \(central.identifier.uuidString.prefix(8)) unsubscribed")
        subscribers.removeValue(forKey: central.identifier)
        guard let svc = ch.service?.uuid.uuidString.lowercased() else { return }
        let key = central.identifier.uuidString + "|" + svc
        inPipes.removeValue(forKey: key)?.pipe.close()
    }

    // MARK: central
    private var scanningEvery = false

    private func syncScan(_ want: [String]) {
        guard central.state == .poweredOn else { return }
        let set = Set(want)
        let every = engine.hold != nil          // 0.4.21: pairing screen open: every advertisement, for the screen ids
        if set == scanning && every == scanningEvery && (every || set.isEmpty || Date().timeIntervalSince(scanStarted) < Ble.rescanEvery) { return }
        central.stopScan()
        scanStarted = Date()
        scanning = set
        scanningEvery = every
        if every {
            central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        } else if !set.isEmpty {
            central.scanForPeripherals(withServices: want.map { CBUUID(string: $0) },
                                       options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        }
    }

    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        note = Ble.describe(c.state)
        if c.state != .poweredOn { scanning = [] }
        engine.ui?.stateChanged()
        sync()
    }

    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber) {
        let adv = ((advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? [])
            + ((advertisementData[CBAdvertisementDataOverflowServiceUUIDsKey] as? [CBUUID]) ?? [])
        if engine.hold != nil {
            for u in adv { if let got = Hold.parsePresence(u.uuidString) { engine.holdSeen(flag: got.0, sid: got.1, rssi: rssi.intValue == 127 ? nil : rssi.doubleValue) } }
        }
        if links[p.identifier] != nil && scanningEvery { return }      // every advertisement arrives while scanning for all
        guard let uuid = adv.map({ $0.uuidString.lowercased() }).first(where: { scanning.contains($0) }) else { return }
        seen[p.identifier] = (p, uuid, Date())
        dial(p, uuid)
    }

    private func groupUUID() -> String? { engine.groupSecret().map { C.groupBleUUID($0) } }

    /// Connects to an advertiser unless the engine's dial rules say to wait. Invitations are always dialed at once.
    private func dial(_ p: CBPeripheral, _ uuid: String) {
        guard links[p.identifier] == nil, central.state == .poweredOn, scanning.contains(uuid) else { return }
        let group = uuid == groupUUID()
        // At most 3 connections to devices not yet known as members at a time: after a network drop the Mac saw about
        // 15 of them (the PCs under changing Bluetooth addresses), and dialing them all at once crowds the radio.
        if group && !engine.bleKnown(p.identifier.uuidString)
            && links.values.filter({ $0.group && $0.pipe == nil && !engine.bleKnown($0.p.identifier.uuidString) }).count >= 1 { return }   // 0.4.13: one unknown device at a time
        if group && !engine.bleMayDial(p.identifier.uuidString) { return }
        let l = Link(p, uuid)
        l.group = group
        links[p.identifier] = l
        p.delegate = self
        central.connect(p, options: nil)
        watchDial(p, l, started: Date())
    }

    /// CoreBluetooth never gives up on a connection by itself: a machine that went away would hold it forever. Checked
    /// once a second: given up after 15 s, or sooner for a device not known to be a member once every member is
    /// linked or a speed test starts (each pending connection takes radio time from the links in use).
    private func watchDial(_ p: CBPeripheral, _ l: Link, started: Date) {
        q.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self = self, let cur = self.links[p.identifier], cur === l, l.pipe == nil else { return }
            let waited = Date().timeIntervalSince(started)
            if waited >= 15 {
                self.log("connection to \(p.identifier.uuidString.prefix(8)) not set up within 15 s, cancelling")
                self.central.cancelPeripheralConnection(p)
            } else if l.group && !self.engine.bleKeepDialing(p.identifier.uuidString) {
                self.log("connection to unknown device \(p.identifier.uuidString.prefix(8)) given up after \(Int(waited)) s: "
                         + "every member is linked, or a speed test is running")
                self.central.cancelPeripheralConnection(p)
            } else {
                self.watchDial(p, l, started: started)
            }
        }
    }

    private func redial() {
        let now = Date()
        for (id, v) in seen where now.timeIntervalSince(v.at) > Ble.seenFresh && links[id] == nil {
            log("forgetting device \(id.uuidString.prefix(8)): not seen advertising for \(Int(now.timeIntervalSince(v.at))) s")
        }
        seen = seen.filter { scanning.contains($0.value.uuid) && (now.timeIntervalSince($0.value.at) <= Ble.seenFresh || links[$0.key] != nil) }
        for (_, v) in seen { dial(v.p, v.uuid) }
    }

    /// A link this machine made has ended or failed: tell the engine (for the dial rules) and forget it.
    private func finish(_ p: CBPeripheral, _ why: String) {
        guard let l = links.removeValue(forKey: p.identifier) else { return }
        l.failed = true
        l.wrote.signal(); l.room.signal()
        l.pipe?.close()
        if !why.isEmpty { log(why) }
        if l.group { engine.bleDialDone(p.identifier.uuidString, pipe: l.pipe, started: l.started) }
    }

    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        guard let l = links[p.identifier] else { return }
        p.discoverServices([CBUUID(string: l.uuid)])
    }

    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        finish(p, "connect to \(p.identifier.uuidString.prefix(8)) failed: \(error?.localizedDescription ?? "?")")
    }

    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        finish(p, "link to \(p.identifier.uuidString.prefix(8)) closed" + (error.map { " by the system: \($0.localizedDescription)" } ?? ""))
    }

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard let l = links[p.identifier], let s = p.services?.first(where: { $0.uuid.uuidString.lowercased() == l.uuid }) else {
            log("ClipBridge service not found on \(p.identifier.uuidString.prefix(8)), cancelling")
            central.cancelPeripheralConnection(p); return
        }
        p.discoverCharacteristics([Ble.rxUUID, Ble.txUUID], for: s)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        guard let l = links[p.identifier] else { return }
        l.rx = s.characteristics?.first { $0.uuid == Ble.rxUUID }
        l.tx = s.characteristics?.first { $0.uuid == Ble.txUUID }
        guard l.rx != nil, let tx = l.tx else {
            log("ClipBridge characteristics not found on \(p.identifier.uuidString.prefix(8)), cancelling")
            central.cancelPeripheralConnection(p); return
        }
        p.setNotifyValue(true, for: tx)
    }

    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor ch: CBCharacteristic, error: Error?) {
        guard let l = links[p.identifier], l.pipe == nil, ch.isNotifying, let rx = l.rx else { return }
        // Writes without response when the other side offers them (every 0.4.3 or later): no wait for a reply per
        // piece, only for room in the system's send queue.
        let fast = rx.properties.contains(.writeWithoutResponse)
        let pipe = QueuePipe(kind: "bluetooth") { [weak self] frame in
            guard let self = self else { throw PipeClosed("closed") }
            let all = ClipBridge.frame(frame)
            let step = max(20, min(512, p.maximumWriteValueLength(for: fast ? .withoutResponse : .withResponse))) - 1
            var i = 0
            while i < all.count {
                let piece = l.seq.tag(all.subdata(in: i..<min(all.count, i + step)))     // one byte is its number
                let t0 = Date()
                // Every 8th piece asks for a reply: writes are handled in order, so the reply means the other side
                // has taken everything before it, and we never run far ahead of it.
                l.sentPieces += 1
                if fast && l.sentPieces % bleBarrier != 0 {
                    var refused = 0
                    let deadline = Date().addingTimeInterval(20)
                    while true {
                        if l.failed { throw PipeClosed("bluetooth link closed") }
                        let sent: Bool = self.q.sync {
                            guard p.canSendWriteWithoutResponse else { return false }
                            p.writeValue(piece, for: rx, type: .withoutResponse)
                            return true
                        }
                        if sent { break }
                        refused += 1
                        if Date() > deadline {
                            self.engine.trace("ble write", "\(piece.count) B GAVE UP: queue full for 20 s (\(refused) tries)")
                            throw PipeClosed("bluetooth send stalled for 20 s")
                        }
                        _ = l.room.wait(timeout: .now() + 0.05)
                    }
                    self.engine.trace("ble write", String(format: "%d B queued after %.1f ms", piece.count, Date().timeIntervalSince(t0) * 1000)
                                      + (refused > 0 ? " (queue full \(refused) times first)" : ""))
                } else {
                    self.q.async { p.writeValue(piece, for: rx, type: .withResponse) }
                    if l.wrote.wait(timeout: .now() + 10) != .success || l.failed {
                        self.engine.trace("ble write", String(format: "%d B FAILED after %.0f ms", piece.count, Date().timeIntervalSince(t0) * 1000))
                        throw PipeClosed("bluetooth write failed")
                    }
                    self.engine.trace(fast ? "ble barrier" : "ble write", String(format: "%d B acknowledged in %.1f ms", piece.count, Date().timeIntervalSince(t0) * 1000))
                }
                i += step
            }
        }
        l.pipe = pipe
        log("connected as central to \(p.identifier.uuidString.prefix(8)), piece size \(p.maximumWriteValueLength(for: fast ? .withoutResponse : .withResponse)) bytes, "
            + (fast ? "fast mode (writes without response)" : "slow mode (acknowledged writes: older ClipBridge)"))
        let uuid = l.uuid
        let mine = myInviteUUID()
        let w = waiter
        spawn {
            do { try pipe.send(Data([0x00])) } catch { pipe.close(); return }      // knock
            if let w = w, w.uuid == uuid {                                         // we are the joiner
                if w.set(pipe) { w.sem.signal() } else { pipe.close() }
                return
            }
            // Connecting to our own open invitation means the joiner is advertising: it speaks first.
            self.engine.handlePipe(pipe, initiator: uuid != mine)
            self.q.async {
                self.log("session with \(p.identifier.uuidString.prefix(8)) over, disconnecting")
                self.central.cancelPeripheralConnection(p)
            }
        }
    }

    func peripheral(_ p: CBPeripheral, didWriteValueFor ch: CBCharacteristic, error: Error?) {
        guard let l = links[p.identifier] else { return }
        if error != nil { l.failed = true }
        l.wrote.signal()
    }

    func peripheralIsReady(toSendWriteWithoutResponse p: CBPeripheral) {
        links[p.identifier]?.room.signal()
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        guard let l = links[p.identifier], let d = ch.value, let pipe = l.pipe else { return }
        engine.trace("ble piece in", "\(d.count) B notified to us")
        do { try l.de.push(try l.seq.strip(d)).forEach { pipe.feed($0) } } catch { log("closing the link: \(error)"); pipe.close() }
    }

    func findInvite(_ ikey: Data, timeout: TimeInterval) -> Pipe? { findHold(C.inviteBleUUID(ikey), timeout: timeout) }

    /// Joins on this service id (an invitation's, or a pair's when pairing by holding keys).
    func findHold(_ uuid: String, timeout: TimeInterval) -> Pipe? {
        guard central.state == .poweredOn else { return nil }
        let sem = DispatchSemaphore(value: 0)
        let l = NSLock()
        var got: Pipe?
        q.sync {
            self.waiter = (uuid, sem, { p in
                l.lock(); defer { l.unlock() }
                if got == nil { got = p; return true }
                return false
            })
        }
        sync()
        _ = sem.wait(timeout: .now() + timeout)
        q.sync { self.waiter = nil }
        sync()
        l.lock(); defer { l.unlock() }
        return got
    }

    static func describe(_ s: CBManagerState) -> String {
        switch s {
        case .poweredOn: return "on"
        case .poweredOff: return "Bluetooth is switched off"
        case .unauthorized: return "Bluetooth is not allowed for ClipBridge (System Settings, Privacy & Security, Bluetooth)"
        case .unsupported: return "This Mac has no Bluetooth Low Energy"
        default: return "Bluetooth is starting"
        }
    }
}
