// ClipBridge for Android. Copyright 2026 Mac McAlpine and macsboost incorporated (https://macsboost.com).
// PolyForm Noncommercial License 1.0.0; see clipbridge/NOTICE.md at the top of the repository.
package com.macsboost.boostbar.clip

import android.Manifest
import android.annotation.SuppressLint
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothGattServer
import android.bluetooth.BluetoothGattServerCallback
import android.bluetooth.BluetoothGattService
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.BluetoothStatusCodes
import android.bluetooth.le.AdvertiseCallback
import android.bluetooth.le.AdvertiseData
import android.bluetooth.le.AdvertiseSettings
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanFilter
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.ParcelUuid
import com.macsboost.clipbridge.core.Ble
import com.macsboost.clipbridge.core.BleCentralLink
import com.macsboost.clipbridge.core.BlePeripheralPort
import com.macsboost.clipbridge.core.C
import com.macsboost.clipbridge.core.Engine
import com.macsboost.clipbridge.core.Hold
import com.macsboost.clipbridge.core.Pipe
import com.macsboost.clipbridge.core.PipeClosed
import com.macsboost.clipbridge.core.QueuePipe
import com.macsboost.clipbridge.core.Session
import com.macsboost.clipbridge.core.Transport
import com.macsboost.clipbridge.core.str
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.Semaphore
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.concurrent.thread

/** ClipBridge over Bluetooth Low Energy on Android: peripheral (it advertises and other machines connect to it) and
 *  central (it scans and connects to them), as PROTOCOL.md section 3 describes. The framing is the core's
 *  (clipbridge/android/core, Ble.kt); this is only the radio. No system pairing or bonding: the link is sealed by
 *  ClipBridge's own keys.
 *
 *  One service per id this phone answers to: the pairing screen's (or the pair's while a try runs), the group's, an
 *  open invitation's, and the id being joined. Each has two characteristics, RX (written by the central) and TX
 *  (notified by the peripheral). Everything that changes what is advertised, offered or scanned for runs on one
 *  thread (`h`); the system's callbacks only pass data on. */
@SuppressLint("MissingPermission")          // every call is made only after may...() said the permission is held
class BleTransport(private val app: Context, private val e: Engine) : Transport {
    override val kind = "bluetooth"
    private val ht = HandlerThread("cb-ble").apply { start() }
    private val h = Handler(ht.looper)
    private val manager: BluetoothManager? = try { app.getSystemService(BluetoothManager::class.java) } catch (x: Exception) { null }
    /** One line for the screen: what Bluetooth is doing, or why it is not. */
    @Volatile var note = "Starting"
        private set
    @Volatile private var stopped = false
    private val syncR = Runnable { sync() }
    private val tickR = object : Runnable { override fun run() { sync(); if (!stopped) h.postDelayed(this, 8000) } }

    // ---- as a peripheral
    @Volatile private var server: BluetoothGattServer? = null
    private val offered = LinkedHashMap<String, BluetoothGattService>()      // ids whose service the system has taken
    private var adding: String? = null
    private var addingAt = 0.0
    private val adverts = LinkedHashMap<String, AdvertiseCallback>()
    private val advertFailed = HashMap<String, Double>()
    private val ports = ConcurrentHashMap<String, BlePeripheralPort>()       // "service id|device address"
    /** Machines connected to this phone right now (it is their peripheral). Not dialed while they are: Android has one
     *  radio link per machine, and closing a second connection to it can take down the first. */
    private val inbound = ConcurrentHashMap.newKeySet<String>()
    private val mtus = ConcurrentHashMap<String, Int>()
    private val notifyLock = Any()
    private val notifyDone = Semaphore(0)
    @Volatile private var notifyStatus = 0

    // ---- as a central
    private var scanMode = ""                    // "" not scanning, "group" for the group's id only, "wide" for everything
    private var scanGroup: String? = null
    private var scanCb: ScanCallback? = null
    private val scanStarts = ArrayDeque<Double>()
    private val dialing = ConcurrentHashMap<String, Boolean>()
    private val lastTry = ConcurrentHashMap<String, Double>()
    @Volatile private var waiter: Waiter? = null
    /** Services a join is still using: once the join has its pipe it stops waiting, but the service the other
     *  machine connected to must stay until that pipe ends, or the pipe is closed with it. */
    private val inUse = ConcurrentHashMap<String, QueuePipe>()
    /** Machines this phone has had a link with, by address. A Mac whose ClipBridge runs in the background puts its
     *  service ids where only Apple devices can read them, so the phone may never see its group advertised; it can
     *  still connect to an address it knows. */
    private val known = ConcurrentHashMap<String, BluetoothDevice>()

    /** Joining on one service id: the first pipe on it goes to the joiner, from whichever side connected. */
    private class Waiter(val uuid: String) {
        val q = LinkedBlockingQueue<Pipe>()
        private var over = false
        private var given = false
        @Synchronized fun offer(p: Pipe): Boolean { if (over || given) return false; given = true; q.put(p); return true }
        /** Still looking: no pipe yet and not given up. */
        @Synchronized fun open() = !over && !given
        @Synchronized fun finish() { over = true }
    }

    private val stateReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            val st = intent.getIntExtra(BluetoothAdapter.EXTRA_STATE, -1)
            if (st == BluetoothAdapter.STATE_OFF || st == BluetoothAdapter.STATE_TURNING_OFF) h.post { tearDown(false) }
            kick()
        }
    }
    private val listener = object : Bridge.Listener { override fun onState() = kick() }

    private fun log(note: String) = e.log("bluetooth", note = note)

    /** Something changed (the group, an invitation, the pairing screen, a permission, a link): look again shortly. */
    fun kick() {
        if (stopped) return
        h.removeCallbacks(syncR)
        h.postDelayed(syncR, 150)
    }

    override fun groupChanged() = kick()
    override fun inviteChanged() { if (!stopped) { h.removeCallbacks(syncR); h.post(syncR) } }     // pairing: at once
    override fun connect(ip: String, port: Int) {}
    override fun dial(ip: String, port: Int): Pipe? = null

    override fun close() {
        stopped = true
        Bridge.remove(listener)
        try { app.unregisterReceiver(stateReceiver) } catch (x: Exception) { }
        h.post { tearDown(true); ht.quitSafely() }
    }

    // ---- permissions ---------------------------------------------------------------------------------------
    private fun has(p: String) = app.checkSelfPermission(p) == PackageManager.PERMISSION_GRANTED
    private fun mayScan() = if (Build.VERSION.SDK_INT >= 31) has(Manifest.permission.BLUETOOTH_SCAN) && has(Manifest.permission.BLUETOOTH_CONNECT)
        else has(Manifest.permission.ACCESS_FINE_LOCATION)
    private fun mayAdvertise() = if (Build.VERSION.SDK_INT >= 31) has(Manifest.permission.BLUETOOTH_ADVERTISE) && has(Manifest.permission.BLUETOOTH_CONNECT)
        else true

    private fun adapterOn(): BluetoothAdapter? {
        val ad = (try { manager?.adapter } catch (x: Exception) { null }) ?: return null
        return try { if (ad.isEnabled) ad else null } catch (x: Exception) { null }
    }

    private fun usable() = !stopped && e.bluetoothOn && adapterOn() != null && (mayScan() || mayAdvertise())

    // ---- what this phone answers to ------------------------------------------------------------------------
    /** The group's id, while ClipBridge is on and not paused: a paused phone keeps its radio quiet. */
    private fun groupId(): String? = e.groupSecret()?.let { if (e.enabled && !e.paused) C.groupBleUuid(it) else null }

    private fun wanted(): List<String> {
        val ids = ArrayList<String>()
        if (!e.bluetoothOn) return ids
        e.holdBleUuid()?.let { ids.add(it) }                 // the pairing screen first, so it is the one advertised for sure
        groupId()?.let { ids.add(it) }
        e.inviteOpen()?.let { ids.add(C.inviteBleUuid(it.key)) }
        waiter?.let { if (it.uuid !in ids) ids.add(it.uuid) } // joining: advertise too, in case the inviter cannot
        inUse.entries.removeAll { it.value.closed }
        for (id in inUse.keys) if (id !in ids) ids.add(id)   // a join still talking on this service
        return ids
    }

    /** The id this phone answers as the inviter: whoever connects on it, the joiner speaks first. */
    private fun myInviteUuid(): String? = e.holdInviterUuid() ?: e.inviteOpen()?.let { C.inviteBleUuid(it.key) }

    private fun sync() {
        if (stopped) return
        val le = try { app.packageManager.hasSystemFeature(PackageManager.FEATURE_BLUETOOTH_LE) } catch (x: Exception) { false }
        val ad = adapterOn()
        val why = when {
            manager == null || !le -> "This phone has no Bluetooth Low Energy"
            !e.bluetoothOn -> "Off"
            ad == null -> "Bluetooth is switched off on this phone"
            !mayScan() && !mayAdvertise() -> "Needs the permission (open ClipBridge to give it)"
            else -> null
        }
        if (why != null || ad == null) {
            tearDown(ad != null)
            setNote(why ?: "Off")
            return
        }
        val want = wanted()
        try { syncPeripheral(ad, want) } catch (x: Exception) { log("could not set up as a peripheral: $x") }
        try { syncScan(ad, want) } catch (x: Exception) { log("could not scan: $x") }
        try { dialKnown(ad) } catch (x: Exception) { }
        setNote(when {
            !mayScan() -> "On, but it cannot look for your machines without the permission; they can still find this phone"
            !mayAdvertise() -> "On, but your machines cannot find this phone without the permission; it can still find them"
            else -> "On"
        })
    }

    private fun setNote(s: String) {
        if (s == note) return
        note = s
        log(s)
        Bridge.changed()
    }

    private fun tearDown(stackAlive: Boolean) {
        val ad = if (stackAlive) adapterOn() else null
        for (id in adverts.keys.toList()) stopAdvert(ad, id)
        stopScan(ad)
        for (p in ports.values) p.gone()
        ports.clear(); mtus.clear(); inbound.clear(); inUse.clear()
        try { server?.close() } catch (x: Exception) { }
        server = null
        offered.clear(); adding = null
    }

    // ---- peripheral ----------------------------------------------------------------------------------------
    private fun makeService(id: String): BluetoothGattService {
        val svc = BluetoothGattService(UUID.fromString(id), BluetoothGattService.SERVICE_TYPE_PRIMARY)
        val rx = BluetoothGattCharacteristic(RX_UUID,
            BluetoothGattCharacteristic.PROPERTY_WRITE or BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE,
            BluetoothGattCharacteristic.PERMISSION_WRITE)
        val tx = BluetoothGattCharacteristic(TX_UUID, BluetoothGattCharacteristic.PROPERTY_NOTIFY, BluetoothGattCharacteristic.PERMISSION_READ)
        tx.addDescriptor(BluetoothGattDescriptor(CCCD, BluetoothGattDescriptor.PERMISSION_READ or BluetoothGattDescriptor.PERMISSION_WRITE))
        svc.addCharacteristic(rx)
        svc.addCharacteristic(tx)
        return svc
    }

    private fun syncPeripheral(ad: BluetoothAdapter, want: List<String>) {
        if (!mayAdvertise() || want.isEmpty()) {
            for (id in adverts.keys.toList()) stopAdvert(ad, id)
            if (want.isEmpty() && server != null && offered.isNotEmpty()) {
                for ((id, svc) in offered.toList()) { try { server?.removeService(svc) } catch (x: Exception) { }; closePorts(id) }
                offered.clear()
            }
            return
        }
        val s: BluetoothGattServer = server ?: run {
            val made = manager?.openGattServer(app, serverCb)
            if (made == null) { log("the system would not open a Bluetooth server"); return }
            server = made
            made
        }
        for ((id, svc) in offered.toList()) if (id !in want) {
            stopAdvert(ad, id)
            try { s.removeService(svc) } catch (x: Exception) { }
            offered.remove(id)
            closePorts(id)
        }
        val now = Session.now()
        // The system takes one service at a time, and says when it has.
        if (adding != null && now - addingAt > 10) adding = null
        if (adding == null) want.firstOrNull { it !in offered }?.let { id ->
            adding = id; addingAt = now
            if (!s.addService(makeService(id))) { adding = null; log("the system would not take a service") }
        }
        val first = want.take(MAX_ADVERTS)
        for (id in adverts.keys.toList()) if (id !in first || id !in offered) stopAdvert(ad, id)
        val adv = ad.bluetoothLeAdvertiser
        if (adv == null) { if (advertFailed.put("none", now) == null) log("this phone cannot advertise; your machines can still be found by it"); return }
        for (id in first) {
            if (id !in offered || id in adverts || now - (advertFailed[id] ?: -1e9) < ADVERT_RETRY) continue
            val cb = object : AdvertiseCallback() {
                override fun onStartFailure(errorCode: Int) {
                    h.post {
                        if (adverts[id] === this) adverts.remove(id)
                        advertFailed[id] = Session.now()
                        log("cannot advertise (error $errorCode); your machines can still be found by this phone")
                    }
                }
            }
            val settings = AdvertiseSettings.Builder()
                .setAdvertiseMode(if (id == groupId()) AdvertiseSettings.ADVERTISE_MODE_BALANCED else AdvertiseSettings.ADVERTISE_MODE_LOW_LATENCY)
                .setTxPowerLevel(AdvertiseSettings.ADVERTISE_TX_POWER_HIGH)
                .setConnectable(true).setTimeout(0).build()
            val data = AdvertiseData.Builder().setIncludeDeviceName(false).setIncludeTxPowerLevel(false)
                .addServiceUuid(ParcelUuid(UUID.fromString(id))).build()
            adverts[id] = cb
            adv.startAdvertising(settings, data, cb)
        }
        if (advertFailed.size > 32) advertFailed.entries.removeAll { now - it.value > ADVERT_RETRY }
    }

    private fun stopAdvert(ad: BluetoothAdapter?, id: String) {
        val cb = adverts.remove(id) ?: return
        try { ad?.bluetoothLeAdvertiser?.stopAdvertising(cb) } catch (x: Exception) { }
    }

    private fun closePorts(id: String) {
        for (k in ports.keys.toList()) if (k.startsWith("$id|")) ports.remove(k)?.gone()
    }

    private fun port(svc: BluetoothGattService, device: BluetoothDevice): BlePeripheralPort {
        val id = svc.uuid.toString()
        val addr = device.address
        return ports.getOrPut("$id|$addr") {
            val tx = svc.getCharacteristic(TX_UUID)
            BlePeripheralPort({ piece -> notify(device, tx, piece) }, { mtus[addr] ?: 23 }, { pipe -> accepted(id, pipe) },
                { log("${addr.takeLast(8)}: $it") })
        }
    }

    /** A central opened a pipe on one of this phone's services. */
    private fun accepted(id: String, pipe: QueuePipe) {
        val w = waiter
        if (w != null && w.uuid == id) {                    // this phone is the joiner and the inviter connected to it
            if (w.offer(pipe)) inUse[id] = pipe else pipe.close()
            return
        }
        thread(isDaemon = true, name = "cb-ble-serve") {
            try { e.handlePipe(pipe, false) } catch (x: Throwable) { } finally { pipe.close() }
        }
    }

    /** One piece to a central. Waits until the system has taken it, so pieces never pile up or go missing. */
    @Suppress("DEPRECATION")
    private fun notify(device: BluetoothDevice, tx: BluetoothGattCharacteristic?, piece: ByteArray) {
        synchronized(notifyLock) {
            val s = server
            if (s == null || tx == null) throw PipeClosed("Bluetooth is off")
            notifyDone.drainPermits()
            val ok = try {
                if (Build.VERSION.SDK_INT >= 33) s.notifyCharacteristicChanged(device, tx, false, piece) == BluetoothStatusCodes.SUCCESS
                else { tx.setValue(piece); s.notifyCharacteristicChanged(device, tx, false) }
            } catch (x: Exception) { false }
            if (!ok) throw PipeClosed("the system refused a notification")
            if (!notifyDone.tryAcquire(10, TimeUnit.SECONDS)) throw PipeClosed("a notification was not taken in 10 s")
            if (notifyStatus != BluetoothGatt.GATT_SUCCESS) throw PipeClosed("a notification failed ($notifyStatus)")
        }
    }

    private val serverCb = object : BluetoothGattServerCallback() {
        override fun onServiceAdded(status: Int, service: BluetoothGattService) {
            h.post {
                val id = service.uuid.toString()
                if (status == BluetoothGatt.GATT_SUCCESS) offered[id] = service else log("the system refused a service ($status)")
                if (adding == id) adding = null
                sync()
            }
        }

        override fun onConnectionStateChange(device: BluetoothDevice, status: Int, newState: Int) {
            if (newState == BluetoothProfile.STATE_CONNECTED) {
                inbound.add(device.address)
                known[device.address] = device
                // Holds the link for this server: without it Android can drop a central when the advertisement it
                // came in on stops (the pair's, once the keys have matched).
                try { server?.connect(device, false) } catch (x: Exception) { }
                return
            }
            if (newState != BluetoothProfile.STATE_DISCONNECTED) return
            val addr = device.address
            inbound.remove(addr)
            mtus.remove(addr)
            kick()                                           // it may now be dialed, if it should be
            for (k in ports.keys.toList()) if (k.endsWith("|$addr")) ports.remove(k)?.gone()
        }

        override fun onMtuChanged(device: BluetoothDevice, mtu: Int) { mtus[device.address] = mtu }

        override fun onCharacteristicWriteRequest(device: BluetoothDevice, requestId: Int, characteristic: BluetoothGattCharacteristic,
                                                  preparedWrite: Boolean, responseNeeded: Boolean, offset: Int, value: ByteArray?) {
            val ok = !preparedWrite && offset == 0 && value != null && characteristic.uuid == RX_UUID
            // Taken before it is answered: a reply means everything up to this piece has been handled.
            if (ok) try { port(characteristic.service, device).written(value!!) } catch (x: Exception) { }
            if (responseNeeded) respond(device, requestId, if (ok) BluetoothGatt.GATT_SUCCESS else BluetoothGatt.GATT_REQUEST_NOT_SUPPORTED, null)
        }

        override fun onExecuteWrite(device: BluetoothDevice, requestId: Int, execute: Boolean) =
            respond(device, requestId, BluetoothGatt.GATT_REQUEST_NOT_SUPPORTED, null)

        override fun onCharacteristicReadRequest(device: BluetoothDevice, requestId: Int, offset: Int, characteristic: BluetoothGattCharacteristic) =
            respond(device, requestId, BluetoothGatt.GATT_SUCCESS, ByteArray(0))

        override fun onDescriptorReadRequest(device: BluetoothDevice, requestId: Int, offset: Int, descriptor: BluetoothGattDescriptor) =
            respond(device, requestId, BluetoothGatt.GATT_SUCCESS, BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE)

        override fun onDescriptorWriteRequest(device: BluetoothDevice, requestId: Int, descriptor: BluetoothGattDescriptor,
                                              preparedWrite: Boolean, responseNeeded: Boolean, offset: Int, value: ByteArray?) {
            if (responseNeeded) respond(device, requestId, BluetoothGatt.GATT_SUCCESS, null)
            // Unsubscribing ends the pipe; subscribing needs nothing here (the knock opens it).
            if (value != null && value.contentEquals(BluetoothGattDescriptor.DISABLE_NOTIFICATION_VALUE)) {
                val svc = descriptor.characteristic?.service ?: return
                ports.remove("${svc.uuid}|${device.address}")?.gone()
            }
        }

        override fun onNotificationSent(device: BluetoothDevice, status: Int) {
            notifyStatus = status
            notifyDone.release()
        }
    }

    private fun respond(device: BluetoothDevice, requestId: Int, status: Int, value: ByteArray?) {
        try { server?.sendResponse(device, requestId, status, 0, value) } catch (x: Exception) { }
    }

    // ---- central -------------------------------------------------------------------------------------------
    /** Connects on the group's id to machines this phone has had a link with, when a member is not linked and the
     *  engine agrees (the same spacing and turn-taking as for an advertisement). */
    private fun dialKnown(ad: BluetoothAdapter) {
        val group = groupId() ?: return
        if (!mayScan() || known.isEmpty()) return
        if (e.members().none { !e.hasSession(it.str("id")) }) return
        for ((addr, _) in known.toList()) {
            if (addr in inbound || dialing.containsKey(addr)) continue
            if (!e.bleMayDial(addr)) continue
            val dev = try { ad.getRemoteDevice(addr) } catch (x: Exception) { continue }
            if (dialing.putIfAbsent(addr, true) != null) continue
            thread(isDaemon = true, name = "cb-ble-dial") { connect(dev, group, true) }
        }
        if (known.size > 16) known.keys.toList().take(known.size - 16).forEach { known.remove(it) }
    }

    /** Scanning. While a pairing screen, an invitation or a join is open (the screen is on then) every advertisement
     *  is looked at, so the ids can change without starting a new scan: Android stops answering an app that starts
     *  more than five in half a minute. Otherwise only the group's id is scanned for, gently, and only while some
     *  member is not linked. */
    private fun syncScan(ad: BluetoothAdapter, want: List<String>) {
        val group = groupId()?.takeIf { it in want }
        val wide = e.hold != null || waiter != null || e.inviteOpen() != null
        val needGroup = group != null && e.members().any { !e.hasSession(it.str("id")) }
        val mode = if (!mayScan() || want.isEmpty()) "" else if (wide) "wide" else if (needGroup) "group" else ""
        if (mode == scanMode && (mode != "group" || group == scanGroup)) return
        stopScan(ad)
        if (mode == "") return
        val now = Session.now()
        while (scanStarts.isNotEmpty() && now - scanStarts.first() > 30) scanStarts.removeFirst()
        if (scanStarts.size >= 4) { h.removeCallbacks(syncR); h.postDelayed(syncR, 3000); return }
        val sc = ad.bluetoothLeScanner ?: return
        val cb = object : ScanCallback() {
            override fun onScanResult(callbackType: Int, result: ScanResult) { h.post { seen(result) } }
            override fun onBatchScanResults(results: MutableList<ScanResult>) { h.post { for (r in results) seen(r) } }
            override fun onScanFailed(errorCode: Int) {
                h.post {
                    if (scanCb === this) { scanCb = null; scanMode = "" }
                    log("cannot scan (error $errorCode)")
                }
            }
        }
        val filters = if (mode == "group" && group != null) listOf(ScanFilter.Builder().setServiceUuid(ParcelUuid(UUID.fromString(group))).build())
            else emptyList()
        val settings = ScanSettings.Builder()
            .setScanMode(if (mode == "wide") ScanSettings.SCAN_MODE_LOW_LATENCY else ScanSettings.SCAN_MODE_LOW_POWER).build()
        sc.startScan(filters, settings, cb)
        scanCb = cb; scanMode = mode; scanGroup = group
        scanStarts.addLast(now)
    }

    private fun stopScan(ad: BluetoothAdapter?) {
        val cb = scanCb
        scanCb = null; scanMode = ""; scanGroup = null
        if (cb != null) try { ad?.bluetoothLeScanner?.stopScan(cb) } catch (x: Exception) { }
    }

    /** An advertisement. On the transport's thread. */
    private fun seen(r: ScanResult) {
        if (stopped) return
        val uuids = (try { r.scanRecord?.serviceUuids?.map { it.uuid.toString() } } catch (x: Exception) { null }) ?: return
        if (uuids.isEmpty()) return
        if (e.hold != null) for (u in uuids) Hold.parsePresence(u)?.let { e.holdSeen(it.first, it.second, null, r.rssi.toDouble()) }
        val hit = wanted().firstOrNull { it in uuids } ?: return
        val dev = r.device ?: return
        val addr = dev.address ?: return
        if (addr in inbound) return                          // it is connected to this phone already: one link is enough
        val group = groupId()
        val w = waiter
        if (hit == group) { if (!e.bleMayDial(addr)) return }            // invitations and pairs are dialed at once
        else {
            // A join's id is dialed only while the join still waits for a pipe; this phone's own invitation or pair
            // (as the inviter) whenever the joiner advertises it.
            val joining = w != null && w.uuid == hit
            if (joining && !w!!.open()) return
            if (!joining && hit != myInviteUuid()) return
            if (Session.now() - (lastTry[addr] ?: 0.0) < 2) return
        }
        if (dialing.putIfAbsent(addr, true) != null) return
        thread(isDaemon = true, name = "cb-ble-dial") { connect(dev, hit, hit == group) }
    }

    private fun connect(dev: BluetoothDevice, uuid: String, isGroup: Boolean) {
        val addr = dev.address
        val started = Session.now()
        val over = AtomicBoolean(false)
        var pipe: QueuePipe? = null
        fun gone() {                                         // once, when the connection is finished with
            if (!over.compareAndSet(false, true)) return
            if (isGroup) e.bleDialDone(addr, pipe, started)
            lastTry[addr] = Session.now()
            dialing.remove(addr)
            kick()
        }
        val c = Central(dev, uuid) { gone() }
        var handed = false
        try {
            val p = c.open()
            pipe = p
            val w = waiter
            if (w != null && w.uuid == uuid) {              // this phone is the joiner: the pipe is its own from here,
                handed = w.offer(p)                         // and closing it ends the connection
                if (!handed) log("a second connection to ${addr.takeLast(8)} was not needed")
                return
            }
            if (!isGroup && uuid != myInviteUuid()) {       // the join this was for is over: nothing to say on it
                log("a connection to ${addr.takeLast(8)} came too late to be used")
                return
            }
            // Connecting on this phone's own open invitation means the joiner is advertising: it speaks first.
            e.handlePipe(p, uuid != myInviteUuid())
        } catch (x: Throwable) {
            log("connecting to ${addr.takeLast(8)} failed: ${x.message ?: x.javaClass.simpleName}")
        } finally {
            if (!handed) { pipe?.close(); c.close(); gone() }
        }
    }

    /** One connection made by this phone to another machine's service. */
    private inner class Central(private val dev: BluetoothDevice, private val uuid: String, private val gone: () -> Unit) : BluetoothGattCallback() {
        private val events = LinkedBlockingQueue<String>()
        @Volatile private var gatt: BluetoothGatt? = null
        @Volatile private var mtu = 23
        @Volatile private var link: BleCentralLink? = null
        @Volatile private var closed = false
        private val wrote = Semaphore(0)
        @Volatile private var writeStatus = 0

        /** Waits for one step of setting the connection up. False when it did not come in time. */
        private fun await(what: String, secs: Double): Boolean {
            val end = System.nanoTime() + (secs * 1e9).toLong()
            while (true) {
                val left = end - System.nanoTime()
                val ev = (if (left <= 0) null else events.poll(left, TimeUnit.NANOSECONDS)) ?: return false
                if (ev == what) return true
                if (ev == "disconnected") throw PipeClosed("the connection dropped")
            }
        }

        fun open(): QueuePipe {
            val g = dev.connectGatt(app, false, this, BluetoothDevice.TRANSPORT_LE) ?: throw PipeClosed("the system would not connect")
            gatt = g
            if (!await("connected", 20.0)) throw PipeClosed("no connection in 20 s")
            try { g.requestConnectionPriority(BluetoothGatt.CONNECTION_PRIORITY_HIGH) } catch (x: Exception) { }
            if (g.requestMtu(517)) await("mtu", 4.0)        // without an answer the smallest size is used
            if (!g.discoverServices() || !await("services", 15.0)) throw PipeClosed("its services could not be read")
            val svc = g.getService(UUID.fromString(uuid)) ?: throw PipeClosed("no ClipBridge service on the device")
            val rx = svc.getCharacteristic(RX_UUID)
            val tx = svc.getCharacteristic(TX_UUID)
            if (rx == null || tx == null) throw PipeClosed("the ClipBridge service is incomplete")
            if (!g.setCharacteristicNotification(tx, true)) throw PipeClosed("could not subscribe")
            val d = tx.getDescriptor(CCCD)
            if (d != null) { if (!subscribe(g, d) || !await("subscribed", 8.0)) throw PipeClosed("could not subscribe") }
            val fast = (rx.properties and BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE) != 0
            val l = BleCentralLink({ piece, reply -> write(g, rx, piece, reply) }, { mtu }, fast, { log("${dev.address.takeLast(8)}: $it") }) {
                close()
                gone()
            }
            link = l
            log("connected as central to ${dev.address.takeLast(8)}, piece size ${Ble.pieceSize(mtu)} bytes" + (if (fast) "" else ", slow mode"))
            known[dev.address] = dev
            l.knock()
            return l.pipe
        }

        @Suppress("DEPRECATION")
        private fun subscribe(g: BluetoothGatt, d: BluetoothGattDescriptor): Boolean =
            if (Build.VERSION.SDK_INT >= 33) g.writeDescriptor(d, BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE) == BluetoothStatusCodes.SUCCESS
            else { d.setValue(BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE); g.writeDescriptor(d) }

        @Suppress("DEPRECATION")
        private fun start(g: BluetoothGatt, rx: BluetoothGattCharacteristic, piece: ByteArray, type: Int): Boolean =
            if (Build.VERSION.SDK_INT >= 33) g.writeCharacteristic(rx, piece, type) == BluetoothStatusCodes.SUCCESS
            else { rx.writeType = type; rx.setValue(piece); g.writeCharacteristic(rx) }

        /** One piece to the peripheral. Waits until the system has taken it (or, with a reply, until it is answered). */
        private fun write(g: BluetoothGatt, rx: BluetoothGattCharacteristic, piece: ByteArray, reply: Boolean) {
            val type = if (reply) BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT else BluetoothGattCharacteristic.WRITE_TYPE_NO_RESPONSE
            wrote.drainPermits()
            var tries = 0
            while (true) {
                if (closed) throw PipeClosed("closed")
                val ok = try { start(g, rx, piece, type) } catch (x: Exception) { false }
                if (ok) break
                tries += 1
                if (tries > 80) throw PipeClosed("the system would not take a write")       // busy for 2 s
                Thread.sleep(25)
            }
            if (!wrote.tryAcquire(if (reply) 30L else 10L, TimeUnit.SECONDS)) throw PipeClosed("a write was not answered")
            if (closed) throw PipeClosed("closed")
            if (writeStatus != BluetoothGatt.GATT_SUCCESS) throw PipeClosed("a write failed ($writeStatus)")
        }

        fun close() {
            closed = true
            val g = gatt
            gatt = null
            if (g != null) {
                try { g.disconnect() } catch (x: Exception) { }
                try { g.close() } catch (x: Exception) { }
            }
            wrote.release()
        }

        override fun onConnectionStateChange(g: BluetoothGatt, status: Int, newState: Int) {
            if (newState == BluetoothProfile.STATE_CONNECTED && status == BluetoothGatt.GATT_SUCCESS) { events.put("connected"); return }
            if (newState == BluetoothProfile.STATE_DISCONNECTED || status != BluetoothGatt.GATT_SUCCESS) {
                closed = true
                events.put("disconnected")
                wrote.release()
                link?.pipe?.close()
            }
        }

        override fun onMtuChanged(g: BluetoothGatt, m: Int, status: Int) {
            if (status == BluetoothGatt.GATT_SUCCESS) mtu = m
            events.put("mtu")
        }

        override fun onServicesDiscovered(g: BluetoothGatt, status: Int) { if (status == BluetoothGatt.GATT_SUCCESS) events.put("services") }

        override fun onDescriptorWrite(g: BluetoothGatt, descriptor: BluetoothGattDescriptor, status: Int) {
            if (status == BluetoothGatt.GATT_SUCCESS) events.put("subscribed")
        }

        override fun onCharacteristicWrite(g: BluetoothGatt, characteristic: BluetoothGattCharacteristic, status: Int) {
            writeStatus = status
            wrote.release()
        }

        @Deprecated("Android 12 and earlier deliver notifications here")
        @Suppress("DEPRECATION")
        override fun onCharacteristicChanged(g: BluetoothGatt, characteristic: BluetoothGattCharacteristic) {
            if (Build.VERSION.SDK_INT < 33) characteristic.value?.let { link?.got(it.copyOf()) }
        }

        override fun onCharacteristicChanged(g: BluetoothGatt, characteristic: BluetoothGattCharacteristic, value: ByteArray) {
            link?.got(value)
        }
    }

    // ---- joining -------------------------------------------------------------------------------------------
    override fun findInvite(ikey: ByteArray, timeout: Double): Pipe? = findHold(C.inviteBleUuid(ikey), timeout)

    /** Joins on this service id (an invitation's, or a pair's in two-number pairing): scans for it and advertises it
     *  at once, and takes the first pipe, whichever side connected. */
    override fun findHold(uuid: String, timeout: Double): Pipe? {
        if (!usable()) return null
        val w = Waiter(uuid)
        waiter = w
        inviteChanged()
        try {
            val got = w.q.poll((timeout * 1000).toLong(), TimeUnit.MILLISECONDS)
            w.finish()
            return got ?: w.q.poll()
        } finally {
            w.finish()
            waiter = null
            kick()
        }
    }

    // Last, so that everything above exists before the first look at the radio (which runs on the other thread).
    init {
        e.transports.add(this)
        try {
            val f = IntentFilter(BluetoothAdapter.ACTION_STATE_CHANGED)
            if (Build.VERSION.SDK_INT >= 33) app.registerReceiver(stateReceiver, f, Context.RECEIVER_NOT_EXPORTED)
            else app.registerReceiver(stateReceiver, f)
        } catch (x: Exception) { }
        Bridge.add(listener)
        h.post(tickR)
    }

    companion object {
        val RX_UUID: UUID = UUID.fromString(Ble.RX)
        val TX_UUID: UUID = UUID.fromString(Ble.TX)
        val CCCD: UUID = UUID.fromString("00002902-0000-1000-8000-00805f9b34fb")
        const val MAX_ADVERTS = 3                 // advertisements at once; phones allow a handful
        const val ADVERT_RETRY = 300.0            // seconds before an advertisement the phone refused is tried again

        /** What the person is asked for: "Nearby devices" on Android 12 and later; before that Android only lets an
         *  app scan for Bluetooth with precise location. */
        fun permissions(): Array<String> =
            if (Build.VERSION.SDK_INT >= 31) arrayOf(Manifest.permission.BLUETOOTH_SCAN, Manifest.permission.BLUETOOTH_ADVERTISE, Manifest.permission.BLUETOOTH_CONNECT)
            else arrayOf(Manifest.permission.ACCESS_FINE_LOCATION)

        fun granted(c: Context) = permissions().all { c.checkSelfPermission(it) == PackageManager.PERMISSION_GRANTED }
    }
}
