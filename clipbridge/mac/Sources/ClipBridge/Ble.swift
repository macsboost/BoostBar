// Bluetooth Low Energy transport (CoreBluetooth), central and peripheral. See PROTOCOL.md section 3.
// NOT YET RUN ON REAL HARDWARE: the test log's "bluetooth" lines say what happens.
import CoreBluetooth
import Foundation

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
    private var inPipes: [String: (pipe: QueuePipe, de: Deframer, knocked: Bool)] = [:]   // "central|service"
    private let ready = DispatchSemaphore(value: 0)
    // central side
    private var links: [UUID: Link] = [:]
    private var scanning: Set<String> = []
    private var waiter: (uuid: String, sem: DispatchSemaphore, set: (Pipe) -> Bool)?

    final class Link {
        let p: CBPeripheral
        var uuid: String
        var rx: CBCharacteristic?
        var tx: CBCharacteristic?
        var pipe: QueuePipe?
        let de = Deframer()
        let wrote = DispatchSemaphore(value: 0)
        var failed = false
        init(_ p: CBPeripheral, _ uuid: String) { self.p = p; self.uuid = uuid }
    }

    init(engine: Engine) {
        self.engine = engine
        super.init()
        central = CBCentralManager(delegate: self, queue: q)
        periph = CBPeripheralManager(delegate: self, queue: q)
        engine.transports.append(self)
        spawn { while true { Thread.sleep(forTimeInterval: 15); self.sync() } }
    }

    private func log(_ s: String) { engine.log(["what": "bluetooth", "note": s]) }

    private func wanted() -> [String] {
        var ids: [String] = []
        if let secret = engine.groupSecret(), engine.store.bool("enabled") { ids.append(C.groupBleUUID(secret)) }
        if let inv = engine.inviteOpen() { ids.append(C.inviteBleUUID(inv.key)) }
        if let w = waiter, !ids.contains(w.uuid) { ids.append(w.uuid) }   // joining: advertise too
        return ids
    }

    private func myInviteUUID() -> String? { engine.inviteOpen().map { C.inviteBleUUID($0.key) } }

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
                CBMutableCharacteristic(type: Ble.rxUUID, properties: [.write], value: nil, permissions: [.writeable]),
                CBMutableCharacteristic(type: Ble.txUUID, properties: [.indicate], value: nil, permissions: [.readable]),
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
            let knock = data == Data([0, 0, 0, 1, 0])
            if knock, let old = inPipes.removeValue(forKey: key) { old.pipe.close() }
            if inPipes[key] == nil || inPipes[key]!.pipe.closed {
                guard let tx = services[svc]?.characteristics?.first(where: { $0.uuid == Ble.txUUID }) as? CBMutableCharacteristic else { continue }
                let cen = r.central
                let pipe = QueuePipe(kind: "bluetooth") { [weak self] frame in
                    guard let self = self else { throw PipeClosed("closed") }
                    let all = ClipBridge.frame(frame)
                    let step = max(20, cen.maximumUpdateValueLength)
                    var i = 0
                    while i < all.count {
                        let piece = all.subdata(in: i..<min(all.count, i + step))
                        // Wait for room by time, not by count: "ready" signals pile up while nobody waits, so a
                        // count of retries could run out in milliseconds and leave half a frame on the wire.
                        var sent = false, refused = 0
                        let t0 = Date(), deadline = Date().addingTimeInterval(20)
                        while !sent {
                            sent = self.q.sync { self.periph.updateValue(piece, for: tx, onSubscribedCentrals: [cen]) }
                            if !sent {
                                refused += 1
                                if Date() > deadline {
                                    self.engine.trace("ble indicate", "\(piece.count) B GAVE UP: queue full for 20 s (\(refused) tries)")
                                    throw PipeClosed("bluetooth send stalled for 20 s")
                                }
                                _ = self.ready.wait(timeout: .now() + 0.05)
                            }
                        }
                        self.engine.trace("ble indicate", String(format: "%d B queued after %.1f ms", piece.count, Date().timeIntervalSince(t0) * 1000)
                                          + (refused > 0 ? " (queue full \(refused) times first)" : ""))
                        i += step
                    }
                }
                inPipes[key] = (pipe, Deframer(), knock)
                log("connected as peripheral, piece size \(r.central.maximumUpdateValueLength) bytes")
                if let w = waiter, w.uuid == svc {
                    if w.set(pipe) { w.sem.signal() }
                } else {
                    spawn { self.engine.handlePipe(pipe, initiator: false) }
                }
            }
            if knock { continue }
            engine.trace("ble piece in", "\(data.count) B written to us")
            if var e = inPipes[key] {
                if let frames = try? e.de.push(data) {
                    for f in frames {
                        if !e.knocked { e.knocked = true; if f == Data([0x00]) { continue } }
                        e.pipe.feed(f)
                    }
                    inPipes[key] = e
                } else {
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

    func peripheralManager(_ p: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom ch: CBCharacteristic) {
        guard let svc = ch.service?.uuid.uuidString.lowercased() else { return }
        let key = central.identifier.uuidString + "|" + svc
        inPipes.removeValue(forKey: key)?.pipe.close()
    }

    // MARK: central
    private func syncScan(_ want: [String]) {
        guard central.state == .poweredOn else { return }
        let set = Set(want)
        if set == scanning { return }
        central.stopScan()
        scanning = set
        if !set.isEmpty {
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
        guard links[p.identifier] == nil else { return }
        let adv = ((advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? [])
            + ((advertisementData[CBAdvertisementDataOverflowServiceUUIDsKey] as? [CBUUID]) ?? [])
        guard let uuid = adv.map({ $0.uuidString.lowercased() }).first(where: { scanning.contains($0) }) else { return }
        links[p.identifier] = Link(p, uuid)
        p.delegate = self
        c.connect(p, options: nil)
    }

    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        guard let l = links[p.identifier] else { return }
        p.discoverServices([CBUUID(string: l.uuid)])
    }

    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        log("connect failed: \(error?.localizedDescription ?? "?")")
        links.removeValue(forKey: p.identifier)
    }

    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        if let l = links.removeValue(forKey: p.identifier) {
            l.failed = true
            l.wrote.signal()
            l.pipe?.close()
        }
        // let the same peripheral be found again
        let want = Array(scanning)
        scanning = []
        syncScan(want)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard let l = links[p.identifier], let s = p.services?.first(where: { $0.uuid.uuidString.lowercased() == l.uuid }) else {
            central.cancelPeripheralConnection(p); return
        }
        p.discoverCharacteristics([Ble.rxUUID, Ble.txUUID], for: s)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        guard let l = links[p.identifier] else { return }
        l.rx = s.characteristics?.first { $0.uuid == Ble.rxUUID }
        l.tx = s.characteristics?.first { $0.uuid == Ble.txUUID }
        guard l.rx != nil, let tx = l.tx else { central.cancelPeripheralConnection(p); return }
        p.setNotifyValue(true, for: tx)
    }

    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor ch: CBCharacteristic, error: Error?) {
        guard let l = links[p.identifier], l.pipe == nil, ch.isNotifying, let rx = l.rx else { return }
        let pipe = QueuePipe(kind: "bluetooth") { [weak self] frame in
            guard let self = self else { throw PipeClosed("closed") }
            let all = ClipBridge.frame(frame)
            let step = max(20, min(512, p.maximumWriteValueLength(for: .withResponse)))
            var i = 0
            while i < all.count {
                let piece = all.subdata(in: i..<min(all.count, i + step))
                let t0 = Date()
                self.q.async { p.writeValue(piece, for: rx, type: .withResponse) }
                if l.wrote.wait(timeout: .now() + 10) != .success || l.failed {
                    self.engine.trace("ble write", String(format: "%d B FAILED after %.0f ms", piece.count, Date().timeIntervalSince(t0) * 1000))
                    throw PipeClosed("bluetooth write failed")
                }
                self.engine.trace("ble write", String(format: "%d B acknowledged in %.1f ms", piece.count, Date().timeIntervalSince(t0) * 1000))
                i += step
            }
        }
        l.pipe = pipe
        log("connected as central, piece size \(p.maximumWriteValueLength(for: .withResponse)) bytes")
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
            self.q.async { self.central.cancelPeripheralConnection(p) }
        }
    }

    func peripheral(_ p: CBPeripheral, didWriteValueFor ch: CBCharacteristic, error: Error?) {
        guard let l = links[p.identifier] else { return }
        if error != nil { l.failed = true }
        l.wrote.signal()
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        guard let l = links[p.identifier], let d = ch.value, let pipe = l.pipe else { return }
        engine.trace("ble piece in", "\(d.count) B indicated to us")
        if let frames = try? l.de.push(d) { frames.forEach { pipe.feed($0) } } else { pipe.close() }
    }

    func findInvite(_ ikey: Data, timeout: TimeInterval) -> Pipe? {
        guard central.state == .poweredOn else { return nil }
        let sem = DispatchSemaphore(value: 0)
        let l = NSLock()
        var got: Pipe?
        q.sync {
            self.waiter = (C.inviteBleUUID(ikey), sem, { p in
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
