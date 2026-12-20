// ClipBridge for Android. Copyright 2026 Mac McAlpine and macsboost incorporated (https://macsboost.com).
// PolyForm Noncommercial License 1.0.0; see ../NOTICE.md.
package com.macsboost.clipbridge.core

import java.io.File
import java.io.FileOutputStream
import java.security.MessageDigest
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread

/** The clipboard as the engine sees it. `from` is the name of the machine the copy was made on. */
interface Clip {
    fun writeText(text: String, html: String?, from: String)
    fun writeImage(data: ByteArray, mime: String, from: String)
    /** A big picture that arrived straight into a file (it was never held in memory). The file is the clip's to keep
     *  or delete. */
    fun writeImageFile(file: File, mime: String, from: String) {
        try { writeImage(file.readBytes(), mime, from) } finally { file.delete() }
    }
}

interface Ui {
    fun stateChanged() {}
    fun transfer(t: Transfer) {}
    /** Code pairing: show the number and who is asking; call respond(true) only when the person approves. */
    fun joinRequest(peer: JObj, sas: String, respond: (Boolean) -> Unit) = respond(false)
    fun log(line: Map<String, Any?>) {}
    fun removedFromGroup() {}
}

class Transfer(val id: String, val direction: String, meta: JObj) {
    val kind = meta.str("kind")
    val size = meta.long("size")
    val origin = meta.str("origin")
    val ctr = meta.long("ctr")
    val peers = ConcurrentHashMap<String, PeerState>()
    val started = Session.now()
    @Volatile var finished: Double? = null
    @Volatile var state = "active"            // active | done | failed | cancelled
    @Volatile var cancelled = false

    class PeerState(val path: String, val size: Long) {
        @Volatile var done = 0L
        @Volatile var state = "active"
        @Volatile var acked = false
    }

    val doneBytes get() = peers.values.sumOf { it.done }
    val totalBytes get() = if (peers.isEmpty()) size else peers.values.sumOf { it.size }
    val fraction get() = if (totalBytes == 0L) 1.0 else Math.min(1.0, doneBytes.toDouble() / totalBytes)
}

class Invite(val code: String, val key: ByteArray, val until: Double) { @Volatile var tries = 0 }

class HoldPeer(val sid: ByteArray, val addr: Pair<String, Int>?, val flag: Int, val at: Double, val ble: Boolean, val rssi: Double?)

class HoldState {
    val sid = C.randomBytes(7)
    @Volatile var tries = Hold.TRIES
    val peers = ConcurrentHashMap<String, HoldPeer>()        // screen id (hex) -> machine on its pairing screen
    val codes = ConcurrentHashMap<String, Double>()          // beacon instance (hex) -> last seen showing a code
    @Volatile var attempt: Attempt? = null
    @Volatile var busy = false
    @Volatile var pair: String? = null
    @Volatile var role: String? = null

    class Attempt(val cands: List<ByteArray>) {
        @Volatile var used = false
        @Volatile var finish: ((Boolean, String) -> Unit)? = null
    }
}

class RadarItem(val key: String, val label: String, val radius: Double, val kind: String, val linked: String?)

/** The ClipBridge engine at the Core level, with two-finger key pairing over the network: member sessions, text and
 *  picture copies, code pairing. A port of the parts of clipbridge/linux/clipbridge/engine.py that those need. */
class Engine(val store: Store, private val clip: Clip, private val ui: Ui = object : Ui {},
             /** Where big pictures are written as they arrive, so they need no memory. Null: everything in memory. */
             private val spoolDir: File? = null,
             /** The most one copy may take in memory on this device (text always; pictures when sent, or when small). */
             memoryLimit: Long = 512L * MB) {
    val memoryLimit: Long = memoryLimit.coerceIn(MB, 1024L * MB)
    private val lock = Any()
    private val writeLock = Any()               // clipboard writes, so an older copy never lands after a newer one
    val me: Map<String, Any?> = store.me
    val myId: String = me.str("id")
    private val sessions = HashMap<String, MutableList<Session>>()     // member id -> its connections
    private val recv = HashMap<String, Recv>()
    private var outCurrent: Transfer? = null
    @Volatile var latest: Latest? = null         // the newest copy seen, kept for the keep time
    private var applied = Pair(0L, "")           // (ctr, origin) of the newest copy applied or sent
    private val wrote = HashMap<String, Double>()                       // marks of what was written here -> when
    private val speedIn = ConcurrentHashMap<String, LongArray>()        // another machine's sending test: got, size
    private val speedStop = ConcurrentHashMap.newKeySet<String>()
    @Volatile var invite: Invite? = null
    @Volatile var hold: HoldState? = null
    val transports = CopyOnWriteArrayList<Transport>()
    @Volatile var listenPort: Int? = null
    private val logLines = ArrayList<Map<String, Any?>>()
    @Volatile private var whereSent: Map<String, Any?>? = null
    @Volatile var lastCopy: Map<String, Any?>? = null
    @Volatile private var closed = false
    /** A Bluetooth device this machine may connect to: which member it turned out to be, and when to try next. */
    private class BleDev(var seen: Double) { var mid: String? = null; var next = 0.0; var fails = 0; var why: String? = null }
    private val bleDev = HashMap<String, BleDev>()
    private val peerOs = ConcurrentHashMap<String, String>()            // member id -> its system, from `hello`

    class Latest(val meta: Map<String, Any?>, val data: ByteArray, val at: Double, val source: String?)
    /** A copy arriving: into memory (`buf`), or for a big picture into a file, hashed as it comes. */
    private class Recv(val meta: Map<String, Any?>, val size: Long, val buf: ByteArray?, val file: File?, val out: FileOutputStream?,
                       val session: Session, val tr: Transfer) {
        var got = 0L
        val started = Session.now()
        val digest: MessageDigest? = if (out != null) MessageDigest.getInstance("SHA-256") else null
        fun drop() { try { out?.close() } catch (x: Exception) { }; file?.delete() }
    }

    private val stamp = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS", Locale.US)

    init {
        thread(isDaemon = true, name = "cb-keepalive") { keepaliveLoop() }
        thread(isDaemon = true, name = "cb-where") { whereLoop() }
    }

    fun close() {
        closed = true
        for (t in transports) try { t.close() } catch (x: Exception) { }
        for (s in allSessions()) s.close()
    }

    // ---- settings ------------------------------------------------------------------------------------------
    val enabled get() = store.get("enabled") != false
    val paused get() = store.get("paused") == true
    /** Bluetooth as a second way to reach the other machines. On unless the person switched it off. */
    val bluetoothOn get() = store.get("bluetooth") != false
    fun setBluetooth(on: Boolean) {
        store.set("bluetooth", on)
        for (t in transports) try { t.groupChanged() } catch (x: Exception) { }
        ui.stateChanged()
    }

    fun setPaused(on: Boolean) { store.set("paused", on); ui.stateChanged() }

    /** The largest copy this machine sends and the largest it accepts, in MB, as the person set them (16 MB to 1 GB;
     *  128 MB unless changed). Sending is also held to what fits in memory here. */
    fun sendLimitMb(): Long = store.d.long("send_limit_mb", DEFAULT_LIMIT_MB).coerceIn(1, 1024)
    fun receiveLimitMb(): Long = store.d.long("receive_limit_mb", RECEIVE_LIMIT_MB).coerceIn(1, 1024)
    fun setSendLimitMb(mb: Long) { store.set("send_limit_mb", mb.coerceIn(1, 1024)); ui.stateChanged() }
    fun setReceiveLimitMb(mb: Long) { store.set("receive_limit_mb", mb.coerceIn(1, 1024)); ui.stateChanged() }
    fun sendLimit(): Long = Math.min(sendLimitMb() * MB, memoryLimit)

    fun keepSeconds(): Long = try {
        Math.max(30L, Math.min(KEEP_CHOICES.max(), store.d.long("keep_time", KEEP_DEFAULT)))
    } catch (x: Exception) { KEEP_DEFAULT }

    // ---- group ---------------------------------------------------------------------------------------------
    @Suppress("UNCHECKED_CAST")
    val group: MutableMap<String, Any?>? get() = store.get("group") as? MutableMap<String, Any?>

    private fun gMembers(g: Map<String, Any?>) = g.obj("members") ?: LinkedHashMap()
    private fun gRemoved(g: Map<String, Any?>) = g.obj("removed") ?: LinkedHashMap()

    fun groupSecret(): ByteArray? = group?.strOrNull("secret")?.let { try { C.unb64(it) } catch (x: Exception) { null } }

    @Suppress("UNCHECKED_CAST")
    fun members(includeMe: Boolean = false): List<JObj> = synchronized(lock) {
        val g = group ?: return emptyList()
        val removed = gRemoved(g)
        gMembers(g).values.mapNotNull { it as? JObj }
            .filter { it.str("id") !in removed && (includeMe || it.str("id") != myId) }
    }

    fun lookupSignPub(mid: String): ByteArray? = synchronized(lock) {
        val g = group ?: return null
        if (mid in gRemoved(g)) return null
        val m = gMembers(g).obj(mid) ?: return null
        try { C.unb64(m.str("sign_pub")) } catch (x: Exception) { null }
    }

    fun createGroup() {
        synchronized(lock) {
            if (group != null) return
            store.set("group", linkedMapOf("id" to C.hex(C.randomBytes(16)), "secret" to C.b64(C.randomBytes(32)),
                "members" to linkedMapOf<String, Any?>(myId to LinkedHashMap(me)), "removed" to LinkedHashMap<String, Any?>(), "ctr" to 0L))
        }
        groupChanged()
    }

    fun leaveGroup() {
        val gone = synchronized(lock) {
            store.set("group", null)
            val all = sessions.values.flatten()
            sessions.clear()
            latest = null
            applied = Pair(0L, "")
            all
        }
        for (s in gone) s.close()
        groupChanged()
    }

    fun removeMember(mid: String) {
        val gone = synchronized(lock) {
            val g = group
            if (g == null || mid == myId) return
            val removed = gRemoved(g)
            removed[mid] = nowMs()
            g["removed"] = removed
            store.set("group", g)
            sessions.remove(mid) ?: mutableListOf()
        }
        broadcastMembers(also = gone)
        for (s in gone) s.close()
        if (gone.isNotEmpty()) peerDown(mid)
        log("member removed", peer = mid)
        groupChanged()
    }

    private fun bundle(g: Map<String, Any?>): MutableMap<String, Any?> = linkedMapOf("t" to "members", "group_id" to g.str("id"),
        "members" to ArrayList(gMembers(g).values), "removed" to LinkedHashMap(gRemoved(g)))

    private fun mergeMembers(msg: JObj, fromId: String?) {
        var changed = false
        var removedMe = false
        val drop = ArrayList<Session>()
        synchronized(lock) {
            val g = group
            if (g == null || msg.str("group_id") != g.str("id")) return
            val mem = gMembers(g)
            val removed = gRemoved(g)
            for (x in msg.list("members")) {
                @Suppress("UNCHECKED_CAST") val en = x as? JObj ?: continue
                try {
                    val sp = C.unb64(en.str("sign_pub"))
                    val ap = C.unb64(en.str("agree_pub"))
                    val id = en.str("id")
                    if (sp.size != 65 || ap.size != 65 || id != C.memberId(sp, ap) || mem.containsKey(id)) continue
                    C.point(sp); C.point(ap)
                    mem[id] = linkedMapOf("id" to id, "sign_pub" to en.str("sign_pub"), "agree_pub" to en.str("agree_pub"),
                        "name" to en.str("name").take(64), "platform" to en.str("platform").take(16), "added" to en.long("added"))
                    changed = true
                } catch (x2: Exception) { }
            }
            for ((mid, ts) in msg.obj("removed") ?: emptyMap<String, Any?>()) {
                if (mid.length == 32 && !removed.containsKey(mid)) { removed[mid] = (ts as? Number)?.toLong() ?: nowMs(); changed = true }
            }
            if (changed) { g["members"] = mem; g["removed"] = removed; store.set("group", g) }
            removedMe = removed.containsKey(myId)
            for (mid in removed.keys) sessions.remove(mid)?.let { drop.addAll(it) }
        }
        for (s in drop) s.close()
        for (mid in drop.map { it.peerId }.toSet()) peerDown(mid)
        if (removedMe) {
            leaveGroup()
            log("removed from the group")
            ui.removedFromGroup()
        } else if (changed) {
            broadcastMembers(skip = fromId)
            groupChanged()
        }
    }

    private fun broadcastMembers(skip: String? = null, also: List<Session> = emptyList()) {
        val g = group ?: return
        val msg = bundle(g)
        val to = synchronized(lock) { also + sessions.filter { it.key != skip && it.value.isNotEmpty() }.map { it.value[0] } }
        for (s in to) sendQuiet(s, msg)
    }

    private fun groupChanged() {
        for (t in transports) try { t.groupChanged() } catch (x: Exception) { }
        ui.stateChanged()
    }

    // ---- code pairing (PROTOCOL.md section 6) --------------------------------------------------------------
    fun startInvite(): String {
        if (group == null) createGroup()
        val code = C.newCode()
        invite = Invite(code, C.inviteKey(code), Session.now() + INVITE_SECONDS)
        inviteChanged()
        return code
    }

    fun cancelInvite() {
        if (invite == null) return
        invite = null
        inviteChanged()
    }

    fun inviteOpen(): Invite? {
        val inv = invite ?: return null
        if (Session.now() > inv.until) {
            invite = null
            thread(isDaemon = true) { inviteChanged() }
            return null
        }
        return inv
    }

    private fun inviteChanged() {
        for (t in transports) try { t.inviteChanged() } catch (x: Exception) { }
        ui.stateChanged()
    }

    private fun admit(hs: PairingInviter, pipe: Pipe) {
        val peer = hs.peer!!
        val b: MutableMap<String, Any?>
        synchronized(lock) {
            val g = group!!
            val mem = gMembers(g)
            val removed = gRemoved(g)
            mem[peer.str("id")] = peer
            removed.remove(peer.str("id"))
            g["members"] = mem; g["removed"] = removed
            store.set("group", g)
            b = bundle(g)
            b["secret"] = g.str("secret")
        }
        hs.approve(b)
        log("member added", src = pipe.kind, note = peer.str("name"))
        broadcastMembers()
        groupChanged()
    }

    /** Inviter side: a pipe whose first frame is 0x21. Blocks until done. */
    private fun handlePairingPipe(pipe: Pipe) {
        val inv = inviteOpen()
        if (inv == null) { pipe.close(); return }
        val hs = PairingInviter(pipe, inv.key, me, store.sign)
        try {
            hs.start()
        } catch (x: Exception) {
            if (x.message == "wrong code") invite?.let { if (++it.tries >= INVITE_TRIES) cancelInvite() }
            log("refused", src = pipe.kind, note = "pairing: ${x.message}")
            pipe.close()
            return
        }
        val done = CountDownLatch(1)
        var ok = false
        try {
            ui.joinRequest(hs.peer!!, hs.sas!!) { yes -> ok = yes; done.countDown() }
            done.await((INVITE_SECONDS + 60).toLong(), TimeUnit.SECONDS)
            if (ok) {
                admit(hs, pipe)
                if (invite === inv) cancelInvite()           // an invitation admits one machine
            } else hs.decline()
        } catch (x: Exception) {
            log("pairing failed", src = pipe.kind, note = x.message)
        } finally {
            pipe.close()
        }
    }

    /** Joiner side. `onSas(number, inviter's entry)` is called so the shell can show the number. Blocks until decided. */
    fun joinWithPipe(pipe: Pipe, ikey: ByteArray, onSas: (String, JObj) -> Unit): Boolean {
        val hs = PairingJoiner(pipe, ikey, me, store.sign)
        try {
            val sas = hs.start()
            onSas(sas, hs.peer!!)
            val b = hs.finish()
            val mem = LinkedHashMap<String, Any?>()
            for (x in b.list("members")) {
                @Suppress("UNCHECKED_CAST") val en = x as? JObj ?: continue
                val sp = C.unb64(en.str("sign_pub"))
                val ap = C.unb64(en.str("agree_pub"))
                if (en.str("id") != C.memberId(sp, ap)) continue
                mem[en.str("id")] = linkedMapOf("id" to en.str("id"), "sign_pub" to en.str("sign_pub"), "agree_pub" to en.str("agree_pub"),
                    "name" to en.str("name").take(64), "platform" to en.str("platform").take(16), "added" to en.long("added"))
            }
            mem[myId] = LinkedHashMap(me)
            val secret = b.str("secret")
            if (C.unb64(secret).size != 32 || b.str("group_id").length != 32) throw ProtoError("bad group")
            synchronized(lock) {
                val old = sessions.values.flatten()
                sessions.clear()
                for (s in old) s.close()
                latest = null
                applied = Pair(0L, "")
                store.set("group", linkedMapOf("id" to b.str("group_id"), "secret" to secret, "members" to mem,
                    "removed" to LinkedHashMap(b.obj("removed") ?: emptyMap<String, Any?>()), "ctr" to 0L))
            }
            log("joined group", src = pipe.kind, note = hs.peer!!.str("name"))
            groupChanged()
            return true
        } catch (x: Exception) {
            log("join failed", src = pipe.kind, note = x.message)
            return false
        } finally {
            pipe.close()
        }
    }

    /** Finds the inviting machine on every transport and joins. Returns "ok", "not found" or "failed". */
    fun join(code: String, timeout: Double = 10.0, onSas: (String, JObj) -> Unit): String {
        val ikey = C.inviteKey(code)
        val pipe = firstPipe(timeout + 1) { t -> t.findInvite(ikey, timeout) } ?: return "not found"
        return if (joinWithPipe(pipe, ikey, onSas)) "ok" else "failed"
    }

    /** Runs `find` on every transport at once and keeps the first pipe; the others are closed. */
    private fun firstPipe(waitSecs: Double, find: (Transport) -> Pipe?): Pipe? {
        val found = CountDownLatch(1)
        val box = arrayOfNulls<Pipe>(1)
        var gaveUp = false
        for (t in transports) thread(isDaemon = true, name = "cb-find") {
            val p = try { find(t) } catch (x: Exception) { null } ?: return@thread
            val first = synchronized(box) { if (box[0] == null && !gaveUp) { box[0] = p; true } else false }
            if (first) found.countDown() else p.close()
        }
        found.await((waitSecs * 1000).toLong(), TimeUnit.MILLISECONDS)
        return synchronized(box) { gaveUp = true; box[0] }
    }

    // ---- two-finger key pairing (PROTOCOL.md section 6a) ---------------------------------------------------
    /** The pairing screen opened: tell machines nearby, and allow three tries. */
    fun openHold(): HoldState {
        val h = HoldState()
        hold = h
        inviteChanged()
        return h
    }

    fun closeHold() {
        if (hold == null) return
        hold = null
        inviteChanged()
    }

    /** 1 when this machine is in a group with other machines (it then brings the other one in). */
    fun holdFlag(): Int = if (members(includeMe = true).size >= 2) 1 else 0

    /** The Bluetooth service id to advertise while the pairing screen is open (the pair's id while a try runs), or null. */
    fun holdBleUuid(): String? {
        val h = hold ?: return null
        return h.pair ?: Hold.presenceUuid(holdFlag(), h.sid)
    }

    /** The id this machine answers as the inviter while a try runs, so it waits for the joiner to speak. */
    fun holdInviterUuid(): String? {
        val h = hold ?: return null
        return if (h.role == "V") h.pair else null
    }

    /** A machine whose pairing screen is open, from its network beacon. Counted once however it was seen. */
    fun holdSeen(flag: Int, sid: ByteArray, addr: Pair<String, Int>?, rssi: Double?) {
        val h = hold ?: return
        if (sid.contentEquals(h.sid) || flag !in 0..1) return
        val k = C.hex(sid)
        val old = h.peers[k]
        val isNew = old == null || Session.now() - old.at >= Hold.READY_SECS
        h.peers[k] = HoldPeer(sid, addr ?: old?.addr, flag, Session.now(), (old?.ble ?: false) || addr == null, rssi ?: old?.rssi)
        if (isNew) ui.stateChanged()
    }

    /** A machine on the network showing an invite code, for the pairing screen's radar. */
    fun codeSeen(instance: String, ip: String) {
        hold?.codes?.put(instance, Session.now())
    }

    /** The other machines on their pairing screen right now. */
    fun holdReady(): List<HoldPeer> {
        val h = hold ?: return emptyList()
        val now = Session.now()
        return h.peers.values.filter { now - it.at < Hold.READY_SECS }
    }

    /** What the radar shows. kind is "member" (dim on the pairing screen), "ready" (another pairing screen) or "code"
     *  (a machine showing a code). The radius comes from the last ping, or how the machine is linked. */
    fun radar(pairing: Boolean = false): List<RadarItem> {
        val out = ArrayList<RadarItem>()
        for (m in members()) {
            val mid = m.str("id")
            val ss = synchronized(lock) { sessions[mid]?.toList() ?: emptyList() }
            val rtts = ss.mapNotNull { it.rttMs }
            val net = ss.any { it.kind == "network" }
            val ble = ss.any { it.kind == "bluetooth" }
            val r = if (rtts.isNotEmpty()) Hold.radiusForPing(rtts.min()) else if (ble) 0.34 else if (net) 0.62 else 0.94
            out.add(RadarItem(mid, m.str("name"), r, "member", if (net) "network" else if (ble) "bluetooth" else null))
        }
        val h = hold
        if (h != null && pairing) {
            for (p in holdReady())
                out.add(RadarItem(C.hex(p.sid), "ready to pair", p.rssi?.let { Hold.radiusForRssi(it) } ?: 0.5, "ready",
                    if (p.rssi != null) "bluetooth" else "network"))
            val now = Session.now()
            for ((inst, at) in h.codes) if (now - at < Hold.READY_SECS) out.add(RadarItem(inst, "showing a code", 0.55, "code", "network"))
        }
        return out
    }

    /** The two keys were let go. `done(result, note)` is called once, from another thread, with result "paired", "miss"
     *  (the note says how many tries are left), "closed" (no tries left) or "refused" (nothing was tried). */
    fun holdRelease(keys: Collection<Int>, durMs: Long, done: (String, String) -> Unit) {
        val h = hold
        val ks = keys.toSortedSet().toList()
        if (h == null) return done("refused", "The pairing screen is closed.")
        if (h.busy) return
        if (ks.size != 2 || !Hold.KEYS.containsAll(ks)) return done("refused", "Use two letter, number or punctuation keys.")
        if (durMs < Hold.MIN_MS) return done("refused", "Hold the keys a little longer, then let go together.")
        val ready = holdReady()
        if (ready.isEmpty()) return done("refused", "No other machine is on its pairing screen.")
        if (ready.size > 1) return done("refused", "${ready.size} other machines are on their pairing screen: close all but one.")
        val peer = ready[0]
        val mine = holdFlag()
        if (peer.flag == 1 && mine == 1) return done("refused", "Both machines are already in a group with other machines.")
        val inviter = if (mine != peer.flag) mine == 1 else Hold.compare(h.sid, peer.sid) > 0
        val cands = Hold.candidates(ks, durMs)
        val att = HoldState.Attempt(cands)
        h.attempt = att; h.busy = true
        h.pair = Hold.pairUuid(h.sid, peer.sid); h.role = if (inviter) "V" else "J"
        inviteChanged()
        val wait = Hold.WAIT_SECS + (if (peer.ble) Hold.BLE_EXTRA else 0.0)
        val finished = java.util.concurrent.atomic.AtomicBoolean(false)

        fun finish(ok: Boolean, why: String) {
            if (!finished.compareAndSet(false, true)) return
            h.busy = false; h.attempt = null; h.pair = null; h.role = null
            inviteChanged()
            if (ok) { closeHold(); return done("paired", why) }
            log("hold pairing", note = "no match: $why")
            h.tries -= 1
            if (h.tries <= 0) {
                if (hold === h) closeHold()
                return done("closed", "Didn't pair. Open the pairing screen again to start over.")
            }
            val left = h.tries
            done("miss", "Didn't match: press the same two keys on both and let go together. $left ${if (left == 1) "try" else "tries"} left.")
        }

        if (inviter) {
            if (group == null) createGroup()
            att.finish = ::finish
            thread(isDaemon = true, name = "cb-hold-wait") {
                Thread.sleep(((wait + 1) * 1000).toLong())
                if (h.attempt === att && !att.used) finish(false, "the other machine didn't connect")
            }
        } else thread(isDaemon = true, name = "cb-hold-join") {
            val addr = peer.addr
            val pairId = h.pair
            val end = Session.now() + wait
            // The network and Bluetooth at once; whichever connection comes first is kept.
            val pipe = firstPipe(wait + 1) { t ->
                if (t.kind == "bluetooth") { if (pairId == null) null else t.findHold(pairId, wait) }
                else if (addr == null) null
                else {
                    var p: Pipe? = null
                    while (p == null && Session.now() < end) {
                        p = t.dial(addr.first, addr.second)
                        if (p == null) Thread.sleep(300)
                    }
                    p
                }
            }
            if (pipe == null) return@thread finish(false, "the other machine didn't answer")
            val ikey = try {
                holdJoin(pipe, cands)
            } catch (x: Exception) {
                pipe.close()
                return@thread finish(false, x.message ?: "failed")
            }
            if (joinWithPipe(pipe, ikey) { _, _ -> }) {
                val names = members().map { it.str("name") }.filter { it.isNotEmpty() }
                finish(true, if (names.isEmpty()) "the other machine" else names.joinToString(", "))
            } else finish(false, "joining failed")
        }
    }

    private fun holdJoin(pipe: Pipe, cands: List<ByteArray>): ByteArray {
        val mine = cands.map { Hold.Speke(it) }
        pipe.send(byteArrayOf(0x41) + mine[0].pub + mine[1].pub)
        val r = Proto.expect(pipe, 0x42, 2 * Hold.SIZE + 64)
        val their = listOf(r.copyOfRange(0, Hold.SIZE), r.copyOfRange(Hold.SIZE, 2 * Hold.SIZE))
        val tr = mine[0].pub + mine[1].pub + their[0] + their[1]
        for (i in 0..1) for (j in 0..1) {
            val k = Hold.key(tr, i, j, mine[i].shared(their[j]))
            val at = 2 * Hold.SIZE + (2 * i + j) * 16
            if (C.same(Hold.tag(k, "V"), r.copyOfRange(at, at + 16))) {
                pipe.send(byteArrayOf(0x43, i.toByte(), j.toByte()) + Hold.tag(k, "J"))
                return Hold.inviteKey(k)
            }
        }
        try { pipe.send(byteArrayOf(0x44)) } catch (x: Exception) { }
        throw ProtoError("the keys or the timing didn't match")
    }

    /** Inviter side of two-finger key pairing: a pipe whose first frame is 0x41. */
    private fun handleHoldPipe(pipe: Pipe) {
        val h = hold
        val end = Session.now() + Hold.WAIT_SECS + Hold.BLE_EXTRA
        var att = h?.attempt
        while (h != null && hold === h && (att == null || att.finish == null) && Session.now() < end) {
            Thread.sleep(50)                                 // our own keys may go up a moment after theirs
            att = h.attempt
        }
        val finish = att?.finish
        if (h == null || att == null || finish == null || att.used) { pipe.close(); return }
        att.used = true
        val hs: PairingInviter
        try {
            val r = Proto.expect(pipe, 0x41, 2 * Hold.SIZE)
            val their = listOf(r.copyOfRange(0, Hold.SIZE), r.copyOfRange(Hold.SIZE, 2 * Hold.SIZE))
            val mine = att.cands.map { Hold.Speke(it) }
            val tr = their[0] + their[1] + mine[0].pub + mine[1].pub
            val ks = HashMap<Int, ByteArray>()
            var tags = ByteArray(0)
            for (i in 0..1) for (j in 0..1) {
                val k = Hold.key(tr, i, j, mine[j].shared(their[i]))
                ks[2 * i + j] = k
                tags += Hold.tag(k, "V")
            }
            pipe.send(byteArrayOf(0x42) + mine[0].pub + mine[1].pub + tags)
            val a = pipe.recv(HS_TIMEOUT)
            if (a.size != 19 || a[0] != 0x43.toByte() || a[1].toInt() !in 0..1 || a[2].toInt() !in 0..1) throw ProtoError("the keys or the timing didn't match")
            val k = ks[2 * a[1] + a[2]]!!
            if (!C.same(a.copyOfRange(3, 19), Hold.tag(k, "J"))) throw ProtoError("the keys or the timing didn't match")
            hs = PairingInviter(pipe, Hold.inviteKey(k), me, store.sign)
            hs.start()
            admit(hs, pipe)                                  // no number to compare: only the right keys and hold give this key
        } catch (x: Exception) {
            pipe.close()
            return finish(false, x.message ?: "failed")
        }
        pipe.close()
        finish(true, hs.peer?.str("name")?.ifEmpty { null } ?: "the other machine")
    }

    // ---- sessions (PROTOCOL.md section 5) ------------------------------------------------------------------
    /** Run by a transport for every new connection. Blocks for the life of the connection. */
    fun handlePipe(orig: Pipe, initiator: Boolean) {
        var pipe = orig
        if (!initiator) {
            // Look at the first frame to tell a pairing attempt from a member session.
            val first = try { pipe.recv(HS_TIMEOUT) } catch (x: Exception) { pipe.close(); return }
            val replay = ReplayPipe(pipe, first)
            if (first.isNotEmpty() && first[0] == 0x21.toByte()) { orig.pairing = true; return handlePairingPipe(replay) }
            if (first.isNotEmpty() && first[0] == 0x41.toByte()) { orig.pairing = true; return handleHoldPipe(replay) }
            pipe = replay
        }
        val secret = groupSecret()
        if (secret == null || !enabled) { pipe.close(); return }
        val s = try {
            Proto.sessionHandshake(pipe, initiator, myId, store.sign, secret, ::lookupSignPub)
        } catch (x: Exception) {
            log("refused", src = pipe.kind, note = x.message)
            pipe.close()
            return
        }
        orig.peerId = s.peerId
        s.remoteListen = orig.remoteListen
        runSession(s)
    }

    private fun initOf(x: Session) = if (x.initiator) myId else x.peerId

    private fun runSession(s: Session) {
        var loser: Session? = null
        synchronized(lock) {
            val lst = sessions.getOrPut(s.peerId) { ArrayList() }
            // Both ends may connect to each other at once. Keep one connection per path: the one started by the
            // member with the smaller id.
            val twin = lst.firstOrNull { it.kind == s.kind }
            if (twin != null) loser = if (s.kind == "bluetooth") {
                // On Bluetooth: a link not heard from for 10 s gives way to the new one; otherwise the one made by
                // the preferred central stays, and between two made the same way the older one stays.
                val pref = if (prefersMeCentral(s.peerId)) myId else s.peerId
                if (Session.now() - twin.lastRecv > 10) twin
                else if (initOf(s) == pref && initOf(twin) != pref) twin else s
            } else if (initOf(twin) <= initOf(s)) s else twin
            lst.add(s)
            lst.sortWith(compareBy({ if (it.kind == "network") 0 else 1 }, { initOf(it) }))
            if (loser === s) { lst.remove(s); if (lst.isEmpty()) sessions.remove(s.peerId) }
        }
        if (loser === s) { s.close(); return }
        loser?.close()
        log("connected", src = s.kind, peer = s.peerId)
        ui.stateChanged()
        var reason = ""
        try {
            try {
                s.sendJson(bundle(group ?: throw ProtoError("left the group")))
                val ap = synchronized(lock) { applied }
                s.sendJson(linkedMapOf("t" to "hello", "ctr" to ap.first, "origin" to ap.second, "port" to listenPort, "os" to MY_OS))
                s.sendJson(myWhere())
            } catch (x: PipeClosed) { }                      // still read what the other end sent before closing
            while (true) {
                val v = s.recv(null)
                try {
                    when (v) {
                        is Session.Chunk -> onChunk(s, v)
                        is Map<*, *> -> @Suppress("UNCHECKED_CAST") onJson(s, v as JObj)
                    }
                } catch (x: PipeClosed) {
                    // A reply could not be sent. Keep reading: what the other end sent before it closed still counts
                    // (the member list that removes this machine, above all). The read ends the session.
                }
            }
        } catch (x: Throwable) {
            reason = x.message ?: x.javaClass.simpleName
        } finally {
            var last = false
            val dead = synchronized(lock) {
                sessions[s.peerId]?.let { if (it.remove(s) && it.isEmpty()) { sessions.remove(s.peerId); last = true } }
                recv.filter { it.value.session === s }.keys.toList()
            }
            if (last) peerDown(s.peerId)
            for (tid in dead) failRecv(tid, "connection lost")
            s.close()
            log("disconnected", src = s.kind, peer = s.peerId, note = reason)
            ui.stateChanged()
        }
    }

    private fun allSessions(): List<Session> = synchronized(lock) { sessions.values.flatten() }

    private fun keepaliveLoop() {
        while (!closed) {
            try { Thread.sleep(2500) } catch (x: InterruptedException) { return }
            val now = Session.now()
            // A phone doesn't hold a big copy for ever: once it can no longer be handed to a machine that reconnects,
            // its bytes go (what it was stays, for ordering).
            latest?.let { if (it.data.isNotEmpty() && now - it.at > Math.max(keepSeconds().toDouble(), CATCH_UP) + 5) synchronized(lock) {
                if (latest === it) latest = Latest(it.meta, ByteArray(0), it.at, it.source)
            } }
            for (s in allSessions()) {
                val quiet = now - s.lastRecv
                val done = s.pingDone
                val sendingPing = s.lastPing > done && s.lastPing > s.lastRecv
                if (quiet > STUCK_AFTER || (quiet > DEAD_AFTER && !sendingPing)) {
                    log(s.kind, peer = s.peerId, note = "no answer for ${quiet.toInt()} s, reconnecting")
                    s.close()
                } else if (done > s.lastRecv && now - done > ONE_WAY_AFTER) {
                    // with the counts, as the Mac logs them: which side stopped hearing the other
                    log(s.kind, peer = s.peerId, note = "one-way link: no answer to a ping sent ${(now - done).toInt()} s ago, reconnecting " +
                        "(in ${s.recvBytes} B, out ${s.sentBytes} B, last heard ${quiet.toInt()} s ago)")
                    s.close()
                } else if (quiet > KEEPALIVE_AFTER && now - s.lastPing > KEEPALIVE_AFTER) {
                    s.lastPing = now
                    thread(isDaemon = true) { sendPing(s) }
                }
            }
        }
    }

    private fun sendPing(s: Session) {
        try {
            s.sendJson(linkedMapOf("t" to "probe", "n" to "keepalive", "want" to 0))
            s.pingDone = Session.now()
        } catch (x: Exception) { }
    }

    // ---- extensions (PROTOCOL.md section 14) ---------------------------------------------------------------
    /** Small messages of another feature of the app that hosts ClipBridge, carried on the member sessions: a name
     *  saying whose they are and a small body. Members that don't know the name ignore them. */
    @Volatile var onExt: ((peer: String, ns: String, body: JObj) -> Unit)? = null
    /** A member's session is up and it has said hello. */
    @Volatile var onPeerUp: ((peer: String) -> Unit)? = null
    /** A member's last session has gone. */
    @Volatile var onPeerDown: ((peer: String) -> Unit)? = null

    /** Send an extension message to one member, or to every connected member (peer null). One link per member.
     *  Bodies are kept small: nothing over 1024 bytes is sent. */
    fun sendExt(ns: String, body: Map<String, Any?>, peer: String? = null) {
        if (Json.write(body).toByteArray(Charsets.UTF_8).size > 1024) return
        val targets = synchronized(lock) { sessions.filter { peer == null || it.key == peer }.mapNotNull { it.value.firstOrNull() } }
        val msg = linkedMapOf<String, Any?>("t" to "ext", "ns" to ns, "b" to body)
        for (s in targets) thread(isDaemon = true) { sendQuiet(s, msg) }
    }

    private fun peerDown(mid: String) { try { onPeerDown?.invoke(mid) } catch (x: Throwable) { } }

    private fun sendQuiet(s: Session, msg: Map<String, Any?>) {
        try { s.sendJson(msg) } catch (x: Exception) { }
    }

    // ---- Bluetooth: who connects, and when (PROTOCOL.md section 3) -----------------------------------------
    /** Which side of a Bluetooth link to this member does the connecting: a Mac is connected to (it can't ask for a
     *  faster connection); otherwise the member with the smaller id connects. */
    private fun prefersMeCentral(mid: String): Boolean {
        val os = peerOs[mid] ?: synchronized(lock) { group?.let { gMembers(it).obj(mid)?.str("platform") } } ?: ""
        return if (os == "mac" || os == "macos") true else myId < mid
    }

    /** Asked by a Bluetooth transport before it connects to a device advertising this group: whether to connect now.
     *  Spaces out tries after short-lived links, doesn't dial a member a live link already reaches, and lets the
     *  preferred side connect first. Logs only when the answer changes. */
    fun bleMayDial(dev: String): Boolean {
        val now = Session.now()
        var said: String? = null
        var mid: String? = null
        val go = synchronized(lock) {
            val d = bleDev.getOrPut(dev) { BleDev(now) }
            mid = d.mid
            val m = d.mid
            val live = m?.let { id -> sessions[id]?.filter { now - it.lastRecv < 20 } } ?: emptyList()
            val (why, text) = when {
                now < d.next -> Pair("wait", "waiting ${(d.next - now).toInt()} s before connecting again")
                live.any { it.kind == "bluetooth" } -> Pair("linked", "already linked")
                live.any { it.kind == "network" } -> Pair("net", "not connecting: the network links us, and Bluetooth is the fallback")
                m == null && gMembersLinked() -> Pair("unknown", "not trying an unknown device: every member is already linked")
                m != null && !prefersMeCentral(m) && now - d.seen < YIELD_SECONDS -> Pair("yield", "leaving it ${YIELD_SECONDS.toInt()} s to connect to us first")
                else -> Pair("dial", "connecting")
            }
            if (why != d.why) { d.why = why; said = text }
            why == "dial"
        }
        said?.let { log("bluetooth", peer = mid, note = "device ${dev.takeLast(8)}: $it") }
        return go
    }

    private fun gMembersLinked(): Boolean {              // under the lock
        val ms = group?.let { gMembers(it).keys.filter { k -> k != myId } } ?: emptyList()
        return ms.isNotEmpty() && ms.all { sessions[it]?.isNotEmpty() == true }
    }

    /** Told by a Bluetooth transport when a link it made ends (or never got going). */
    fun bleDialDone(dev: String, pipe: Pipe?, started: Double) {
        val now = Session.now()
        val mid = pipe?.peerId
        val lasted = now - started
        val wait = synchronized(lock) {
            val d = bleDev.getOrPut(dev) { BleDev(now) }
            if (mid != null) d.mid = mid
            if (mid != null && lasted >= 10) d.fails = 0 else d.fails += 1     // a link that got going and lasted, or not
            val w = if (d.fails == 0) 1 else Math.min(30, 1 shl Math.min(d.fails, 5))
            d.next = now + w; d.seen = now; d.why = null
            if (bleDev.size > 64) bleDev.entries.removeAll { now - it.value.seen > 3600 }
            w
        }
        log("bluetooth", peer = mid, note = "device ${dev.takeLast(8)}: " + (if (mid != null) "link ended" else "no link made") +
            " after ${String.format("%.1f", lasted)} s, next try in $wait s")
    }

    /** Whether a live network connection already goes to the member listening at this address. */
    fun networkLinkTo(key: Pair<String, Int>) = allSessions().any { it.kind == "network" && (it.remoteListen == key || it.pipe.remoteListen == key) }

    fun hasSession(mid: String, kind: String? = null) = synchronized(lock) { sessions[mid]?.any { kind == null || it.kind == kind } ?: false }

    fun sessionFor(mid: String, kind: String) = synchronized(lock) { sessions[mid]?.firstOrNull { it.kind == kind } }

    /** The path a copy to this member takes: the fastest one connected. */
    fun route(mid: String): String? = synchronized(lock) { sessions[mid]?.firstOrNull()?.kind }

    fun linkedCount() = members().count { hasSession(it.str("id")) }

    fun nameOf(mid: String?): String {
        if (mid == null || mid.isEmpty()) return "another machine"
        if (mid == myId) return me.str("name")
        return synchronized(lock) { group?.let { gMembers(it).obj(mid)?.str("name") } }?.ifEmpty { null } ?: mid.take(8)
    }

    // ---- where members can be reached (the `where` note) ---------------------------------------------------
    private fun myWhere(): Map<String, Any?> {
        val port = listenPort
        // IPv4 (up to 8) first, then up to 4 IPv6 as [addr]:port: receivers from before IPv6 drop those
        val lan = if (port != null) Lan.localAddresses().take(8).map { "$it:$port" } +
            Lan.localAddresses6().map { "[$it]:$port" } else emptyList()
        return linkedMapOf("t" to "where", "lan" to lan, "pub" to null)
    }

    private fun okAddr(a: Any?) = Lan.parseHostPort(a) != null

    private fun gotWhere(mid: String, m: JObj) {
        val ok = m.list("lan").filter { okAddr(it) }.map { it as String }
        val lan = ok.filter { !it.startsWith("[") }.take(8) + ok.filter { it.startsWith("[") }.take(4)
        val pub = m["pub"].takeIf { okAddr(it) }
        synchronized(lock) {
            val addrs = store.d.obj("addrs") ?: LinkedHashMap()
            addrs[mid] = linkedMapOf("lan" to lan, "pub" to pub, "at" to System.currentTimeMillis() / 1000)
            store.set("addrs", addrs)
        }
        if (!hasSession(mid, "network")) dialWhere(mid)
    }

    /** Tries a member's addresses from its last `where` note: local IPv4, then local IPv6, then the public one. */
    private fun dialWhere(mid: String) {
        val t = transports.firstOrNull { it.kind == "network" } ?: return
        val a = synchronized(lock) { store.d.obj("addrs")?.obj(mid) } ?: return
        val local = a.list("lan").mapNotNull { it as? String }
        val all = local.filter { !it.startsWith("[") } + local.filter { it.startsWith("[") } + listOfNotNull(a["pub"] as? String)
        for (addr in all) {
            val hp = Lan.parseHostPort(addr) ?: continue
            t.connect(hp.first, hp.second)
        }
    }

    private fun whereLoop() {
        while (!closed) {
            try { Thread.sleep(30000) } catch (x: InterruptedException) { return }
            try {
                if (group == null || !enabled) continue
                val w = myWhere()
                if (w != whereSent) {
                    whereSent = w
                    for (s in synchronized(lock) { sessions.values.mapNotNull { it.firstOrNull() } }) sendQuiet(s, w)
                }
                for (m in members()) if (!hasSession(m.str("id"), "network")) dialWhere(m.str("id"))
            } catch (x: Exception) { }
        }
    }

    // ---- receiving -----------------------------------------------------------------------------------------
    private fun onJson(s: Session, m: JObj) {
        when (m.str("t")) {
            "members" -> mergeMembers(m, s.peerId)
            "hello" -> {
                s.lastPing = Session.now()
                thread(isDaemon = true) { sendPing(s) }            // a first ping now, so the radar has a distance
                synchronized(lock) { bumpCtr(m.long("ctr")) }
                val p = m.int("port")
                val ip = s.pipe.peerIp
                if (s.kind == "network" && ip != null && p in 1..65535) s.remoteListen = Pair(ip, p)
                m.str("os").let { if (it.isNotEmpty()) peerOs[s.peerId] = it.take(16) }
                try { onPeerUp?.invoke(s.peerId) } catch (x: Throwable) { }
                val lat = latest ?: return
                if (lat.data.isEmpty()) return
                val hc = m.long("ctr")
                val ho = m.str("origin")
                val lc = lat.meta.long("ctr")
                // only on the path copies to this member take, and never a copy too big for Bluetooth over it
                if (route(s.peerId) != s.kind || (s.kind == "bluetooth" && lat.data.size > LIMIT_BLUETOOTH)) return
                if (nowMs() - lat.meta.long("ts") < CATCH_UP * 1000 && (lc > hc || (lc == hc && lat.meta.str("origin") != ho)))
                    // newer, or made on the same counter while apart: the receiver keeps whichever was made later
                    thread(isDaemon = true) { sendToSession(s, lat.meta, lat.data, null) }
            }
            "ext" -> {                                             // another feature's small message (section 14)
                val b = m["b"] as? JObj
                val ns = m.str("ns")
                if (b != null && ns.isNotEmpty()) try { onExt?.invoke(s.peerId, ns, b) } catch (x: Throwable) { }
            }
            "start" -> {
                val id = m.str("id")
                val size = m.long("size", -1)
                val kind = m.str("kind")
                synchronized(lock) { bumpCtr(m.long("ctr")) }      // seen, even when this machine can't take it
                // A copy of one file is taken when it turns out to be a picture (checked when it has arrived).
                // The same copy offered by a second member while it still arrives from the first (catch-up from two
                // at once): the first goes on. Replacing it mid-way made the first one's end check a half-filled copy
                // ("hash mismatch"), and the copy was lost.
                synchronized(lock) { recv[id] }?.let { cur -> if (cur.session !== s && Session.now() - cur.started < 30) return }
                val oneFile = kind == "files" && m.long("count", 1) == 1L && size <= ONE_FILE_MAX
                val okKind = kind == "text" || kind == "rich" || (kind == "image" && m.str("mime") in IMAGE_MIMES) || oneFile
                val limitMb = receiveLimitMb()
                var why: String? = null
                var buf: ByteArray? = null
                var file: File? = null
                var out: FileOutputStream? = null
                if (!okKind) why = if (kind == "files") "only a single picture file of up to ${human(ONE_FILE_MAX)} is taken by this version"
                    else "kind $kind is not taken by this version"
                else if (id.length != 16 || size < 0) why = "a start message that makes no sense"
                else if (size > limitMb * MB) why = "too big: ${human(size)}, and this machine is set to accept up to $limitMb MB"
                else if (kind == "image" && spoolDir != null && size > SPOOL_OVER) {
                    try {                                              // a big picture goes straight into a file
                        spoolDir.mkdirs()
                        if (spoolDir.usableSpace < size + 32 * MB) why = "too big: ${human(size)}, and there is not that much room on this device"
                        else { file = File(spoolDir, "$id.part"); out = FileOutputStream(file) }
                    } catch (x: Exception) { why = "it could not be written here: ${x.message}" }
                } else if (size > memoryLimit) why = "too big: ${human(size)}, more than this device can hold in memory"
                else buf = try { ByteArray(size.toInt()) } catch (x: OutOfMemoryError) { why = "too big: ${human(size)}, more than this device can hold in memory"; null }
                if (why != null) {
                    log("refused a copy", src = s.kind, peer = s.peerId, size = size, kind = kind, note = why)
                    ui.stateChanged()
                    return s.sendJson(linkedMapOf("t" to "cancel", "id" to id))
                }
                val tr = Transfer(id, "recv", m)
                tr.peers[s.peerId] = Transfer.PeerState(s.kind, size)
                synchronized(lock) { recv.put(id, Recv(m, size, buf, file, out, s, tr))?.drop() }
                ui.transfer(tr)
            }
            "end" -> if (synchronized(lock) { recv[m.str("id")]?.session === s }) finishRecv(m.str("id"))   // only its own
            "cancel" -> {
                if (synchronized(lock) { recv[m.str("id")]?.session === s }) failRecv(m.str("id"), "cancelled", "cancelled")
                val tr = outCurrent
                if (tr != null && tr.id == m.str("id")) tr.peers[s.peerId]?.state = "cancelled"
            }
            "where" -> gotWhere(s.peerId, m)
            "ack" -> {
                synchronized(lock) { bumpCtr(m.long("ctr")) }
                val tr = outCurrent
                if (tr != null && tr.id == m.str("id")) tr.peers[s.peerId]?.acked = true
            }
            "probe" -> {
                val want = m.long("want").coerceIn(0L, 65536L).toInt()
                s.sendJson(linkedMapOf("t" to "probe_ack", "n" to m["n"], "pad" to "0".repeat(want)))
            }
            "probe_ack" -> if (m["n"] == "keepalive" && s.pingDone > 0) s.rttMs = (Session.now() - s.pingDone) * 1000
            "speed" -> {                                           // another machine's speed test of this link
                val h = m.str("id")
                val size = m.long("size").coerceIn(0L, SPEED_MAX)
                val piece = m.long("piece", 2048).coerceIn(512L, 262144L).toInt()
                if (h.length != 16) return
                if (m.str("dir") == "up") speedIn[h] = longArrayOf(0, size)
                else thread(isDaemon = true) {
                    try {
                        val tid = C.unhex(h)
                        val zeros = ByteArray(piece)
                        var i = 0L
                        while (i < size && !speedStop.contains(h)) {
                            s.sendChunk(tid, zeros, 0, Math.min(piece.toLong(), size - i).toInt())
                            i += piece
                        }
                    } catch (x: Exception) { }
                    speedStop.remove(h)
                }
            }
            "speed_stop" -> { speedStop.add(m.str("id")); speedIn.remove(m.str("id")) }
            // Files are offered by other members only; this machine offers none yet.
            "fetch" -> s.sendJson(linkedMapOf("t" to "fcancel", "fid" to m.str("fid"), "note" to "no longer available"))
            else -> { }     // apple_pairs, expect, ble_role, trace and the rest are for other levels
        }
    }

    private fun onChunk(s: Session, c: Session.Chunk) {
        val tid = C.hex(c.tid)
        val inc = speedIn[tid]
        if (inc != null) {
            inc[0] += c.len.toLong()
            if (inc[0] >= inc[1]) speedIn.remove(tid)
            sendQuiet(s, linkedMapOf("t" to "speed_got", "id" to tid, "bytes" to inc[0]))
            return
        }
        val r = synchronized(lock) { recv[tid] } ?: return
        if (r.session !== s) return
        if (r.got + c.len > r.size) return failRecv(tid, "too long")
        if (r.buf != null) System.arraycopy(c.buf, c.off, r.buf, r.got.toInt(), c.len)
        else try {
            r.out!!.write(c.buf, c.off, c.len)
            r.digest!!.update(c.buf, c.off, c.len)
        } catch (x: Exception) {
            sendQuiet(s, linkedMapOf("t" to "cancel", "id" to tid))
            return failRecv(tid, "could not be written here: ${x.message}")
        }
        r.got += c.len
        r.tr.peers[s.peerId]?.done = r.got
        ui.transfer(r.tr)
    }

    private fun failRecv(tid: String, note: String, state: String = "failed") {
        val r = synchronized(lock) { recv.remove(tid) } ?: return
        r.drop()
        r.tr.state = state
        r.tr.finished = Session.now()
        ui.transfer(r.tr)
        log(state, src = r.session.kind, peer = r.session.peerId, size = r.tr.size, note = note)
    }

    private fun finishRecv(tid: String) {
        val r = synchronized(lock) { recv.remove(tid) } ?: return
        val tr = r.tr
        val s = r.session
        tr.finished = Session.now()
        try { r.out?.close() } catch (x: Exception) { }
        val sha = if (r.buf != null) C.hex(C.sha256(r.buf)) else C.hex(r.digest!!.digest())
        if (r.got != r.size || sha != r.meta.str("sha256")) {
            r.drop()
            tr.state = "failed"
            ui.transfer(tr)
            log("failed", src = s.kind, peer = s.peerId, size = tr.size, note = "hash mismatch")
            return
        }
        var meta = r.meta
        var data = r.buf ?: ByteArray(0)
        if (meta.str("kind") == "files") {
            // One picture file, put on the clipboard as the picture (this version keeps no files).
            val pic = singlePicture(data)
            if (pic == null) {
                tr.state = "failed"
                ui.transfer(tr)
                log("refused a copy", src = s.kind, peer = s.peerId, size = tr.size, kind = "files",
                    note = "only a single picture file (PNG, JPEG or GIF) is taken by this version")
                sendQuiet(s, linkedMapOf("t" to "ack", "id" to tid, "what" to "refused", "ctr" to synchronized(lock) { applied.first }))
                return
            }
            meta = LinkedHashMap(meta).also { it["kind"] = "image"; it["mime"] = pic.first; it["size"] = pic.second.size.toLong() }
            data = pic.second
        }
        val what = apply(meta, data, r.file, s.kind, s.peerId)
        tr.state = "done"
        tr.peers[s.peerId]?.state = "done"
        ui.transfer(tr)
        sendQuiet(s, linkedMapOf("t" to "ack", "id" to tid, "what" to what, "ctr" to synchronized(lock) { applied.first }))
    }

    private fun after(a: Pair<Long, String>, b: Pair<Long, String>) = a.first > b.first || (a.first == b.first && a.second > b.second)

    /** Whether a copy from another member comes after the newest one here: (ctr, origin), except that between two
     *  copies with the same counter (made while apart) the one made later wins. Lock held. */
    private fun beatsApplied(meta: JObj): Boolean {
        val key = Pair(meta.long("ctr"), meta.str("origin"))
        if (key == applied) return false
        val lm = latest?.meta
        if (lm != null && key.first == applied.first && Pair(lm.long("ctr"), lm.str("origin")) == applied) {
            val ta = meta.long("ts")
            val tb = lm.long("ts")
            if (ta != tb) return ta > tb
        }
        return after(key, applied)
    }

    /** Applies a complete, verified copy from another member. Returns what was done. */
    private fun apply(meta: JObj, data: ByteArray, file: File?, path: String, peer: String): String {
        val size = meta.long("size")
        val key = Pair(meta.long("ctr"), meta.str("origin"))
        val sha = meta.str("sha256")
        val what: String
        synchronized(lock) {
            val lat = latest
            what = if (!beatsApplied(meta)) {
                if (lat != null && lat.meta.str("sha256") == sha) "dropped as echo" else "dropped as old"
            } else if (Math.abs(nowMs() - meta.long("ts")) > keepSeconds() * 1000) {
                "dropped as old"
            } else if (lat != null && lat.meta.str("origin") != meta.str("origin") &&
                (lat.meta.str("sha256") == sha || (textKey(meta) != null && textKey(meta) == textKey(lat.meta))) &&
                Session.now() - lat.at < REPEAT_SECONDS) {
                // The same content from a different machine within moments (another path brought it): seen, not rewritten.
                applied = key
                bumpCtr(key.first)
                "dropped as repeat"
            } else {
                applied = key
                bumpCtr(key.first)
                latest = Latest(meta, data, Session.now(), null)
                val now = Session.now()
                wrote[sha] = now
                for (k in echoKeys(meta)) wrote[k] = now
                "applied"
            }
        }
        var did = what
        if (what == "applied") {
            synchronized(writeLock) {
                if (synchronized(lock) { applied } != key) did = "dropped as old"      // a newer copy got in first
                else if (!paused) try {
                    if (file != null) clip.writeImageFile(file, meta.str("mime", "image/png"), nameOf(meta.str("origin"))) else write(meta, data)
                } catch (x: Throwable) { log("failed", peer = peer, note = "writing the clipboard: ${x.message}") }
            }
            if (did == "applied") lastCopy = linkedMapOf("what" to "received", "kind" to meta.str("kind"), "size" to size,
                "peer" to nameOf(meta.str("origin")), "at" to nowMs())
        }
        if (file != null && (did != "applied" || paused)) file.delete()      // not handed to the clipboard: not kept
        log(did, src = path, peer = peer, size = size, sha = sha.take(12), ctr = key.first, kind = meta.str("kind"))
        ui.stateChanged()
        return did
    }

    private fun write(meta: JObj, data: ByteArray) {
        val from = nameOf(meta.str("origin"))
        when (meta.str("kind")) {
            "image" -> clip.writeImage(data, meta.str("mime", "image/png"), from)
            "rich" -> unpackRich(data)?.let { clip.writeText(it.first, it.second, from) }
            else -> clip.writeText(String(data, Charsets.UTF_8), null, from)
        }
    }

    private fun bumpCtr(seen: Long) {
        val g = group ?: return
        if (seen > g.long("ctr")) { g["ctr"] = seen; store.set("group", g) }
    }

    // ---- sending -------------------------------------------------------------------------------------------
    /** Text the person chose to send from this machine (the tile, the notification action, the share sheet).
     *  Returns what happened, in words for the person. */
    fun clipboardText(text: String, source: String = "this machine"): String =
        offer("text", text.toByteArray(Charsets.UTF_8), C.textSummary(text), source)

    /** A picture the person chose to send: PNG, JPEG or GIF bytes as they are. */
    fun clipboardImage(data: ByteArray, mime: String, width: Int, height: Int, source: String = "this machine"): String {
        if (mime !in IMAGE_MIMES || data.isEmpty()) {
            log("seen", src = source, note = "picture in a format not sent ($mime)")
            return "That picture's format can't be sent."
        }
        if (data.size > PICTURE_PUSH) {
            // the standard sends a picture over 32 MB as a file, when pasted; this version can't make that offer yet
            log("seen", src = source, size = data.size.toLong(), note = "picture over ${human(PICTURE_PUSH)}: goes as a file, sent when pasted, which this version can't send yet")
            return "Pictures over 32 MB are sent as files when pasted, which this phone can't do yet."
        }
        return offer("image", data, linkedMapOf("mime" to mime, "width" to width.toLong(), "height" to height.toLong()), source)
    }

    private fun offer(kind: String, data: ByteArray, summary: Map<String, Any?>, source: String): String {
        val sha = C.hex(C.sha256(data))
        val now = Session.now()
        val meta = LinkedHashMap(summary)
        val prev: Transfer?
        synchronized(lock) {
            wrote.entries.removeAll { now - it.value > keepSeconds() }
            val probe = LinkedHashMap(summary).also { it["kind"] = kind; it["sha256"] = sha }
            var w = wrote[sha]
            if (w == null && kind == "image" && source != "this machine") w = wrote[imageKey(probe)]
            if (w == null) w = textKey(probe)?.let { wrote[it] }
            val lat = latest
            // Sending is always asked for here, so the only echo is content this machine just received (or just sent):
            // it is already on the other machines.
            val echo = (w != null && (now - w < 1.5 || source != "this machine")) ||
                (lat != null && lat.meta.str("sha256") == sha && now - lat.at < keepSeconds())
            if (echo) {
                log("dropped as echo", src = source, kind = kind, size = data.size.toLong(), sha = sha.take(12))
                return "Already on your other machines."
            }
            val g = group
            if (data.isEmpty()) return "Nothing to send."
            if (g == null) { log("seen", src = source, kind = kind, size = data.size.toLong()); return "Not in a group yet: add a machine first." }
            if (paused || !enabled) { log("seen", src = source, kind = kind, size = data.size.toLong()); return "ClipBridge is paused." }
            if (data.size > sendLimit()) {
                log("too big to send", src = source, kind = kind, size = data.size.toLong(), note = "the limit here is ${human(sendLimit())}")
                return "Too big to send: ${human(data.size.toLong())}, and the limit is ${human(sendLimit())}."
            }
            val ctr = Math.max(g.long("ctr"), applied.first) + 1
            g["ctr"] = ctr
            store.set("group", g)
            meta["id"] = C.hex(C.randomBytes(8)); meta["ctr"] = ctr; meta["origin"] = myId; meta["kind"] = kind
            meta["size"] = data.size.toLong(); meta["sha256"] = sha; meta["ts"] = nowMs()
            applied = Pair(ctr, myId)
            latest = Latest(meta, data, now, source)
            for (k in echoKeys(meta)) wrote[k] = now
            prev = outCurrent
        }
        if (prev != null && prev.state == "active") prev.cancelled = true     // a new copy cancels the older transfer
        return sendCopy(meta, data, source)
    }

    private fun sendCopy(meta: Map<String, Any?>, data: ByteArray, source: String): String {
        val tr = Transfer(meta.str("id"), "send", meta)
        val plan = ArrayList<Session>()
        var tooBig = 0
        for (m in members()) {
            val mid = m.str("id")
            val path = route(mid) ?: continue                       // the fastest path connected: network, then Bluetooth
            val s = sessionFor(mid, path) ?: continue
            if (path == "bluetooth" && data.size > LIMIT_BLUETOOTH) { tooBig += 1; continue }
            tr.peers[mid] = Transfer.PeerState(path, data.size.toLong())
            plan.add(s)
        }
        if (plan.isEmpty() && tooBig > 0) {
            log("too big for Bluetooth", src = source, kind = meta.str("kind"), size = data.size.toLong(),
                note = "the limit over Bluetooth is ${human(LIMIT_BLUETOOTH)}; it goes to a machine the network links in the next 2 minutes")
            lastCopy = linkedMapOf("what" to "not sent", "kind" to meta.str("kind"), "size" to data.size.toLong(), "at" to nowMs())
            ui.stateChanged()
            return "Too big for Bluetooth: ${human(data.size.toLong())}, and Bluetooth carries up to ${human(LIMIT_BLUETOOTH)}. It needs the network."
        }
        if (plan.isEmpty()) {
            log("no one reachable", src = source, kind = meta.str("kind"), size = data.size.toLong(), sha = meta.str("sha256").take(12))
            lastCopy = linkedMapOf("what" to "not sent", "kind" to meta.str("kind"), "size" to data.size.toLong(), "at" to nowMs())
            ui.stateChanged()
            return "No other machine is reachable right now. It will be sent to one that connects in the next 2 minutes."
        }
        synchronized(lock) { outCurrent = tr }
        ui.transfer(tr)
        val threads = plan.map { s -> thread(isDaemon = true, name = "cb-send") { sendToSession(s, meta, data, tr) } }
        thread(isDaemon = true, name = "cb-send-done") {
            for (t in threads) t.join()
            tr.finished = Session.now()
            val states = tr.peers.values.map { it.state }
            tr.state = if (tr.cancelled) "cancelled" else if ("done" in states) "done" else "failed"
            ui.transfer(tr)
            log(if (tr.state == "done") "sent" else tr.state, src = source, kind = meta.str("kind"), size = data.size.toLong(),
                sha = meta.str("sha256").take(12), ctr = meta.long("ctr"),
                note = tr.peers.entries.joinToString(", ") { "${nameOf(it.key)}: ${it.value.state}" })
            lastCopy = linkedMapOf("what" to "sent", "kind" to meta.str("kind"), "size" to data.size.toLong(),
                "peer" to tr.peers.keys.joinToString(", ") { nameOf(it) }, "at" to nowMs())
            ui.stateChanged()
        }
        return "Sending to ${plan.size} ${if (plan.size == 1) "machine" else "machines"}."
    }

    private fun sendToSession(s: Session, meta: Map<String, Any?>, data: ByteArray, tr: Transfer?) {
        val peer = tr?.peers?.get(s.peerId)
        val id = meta.str("id")
        if (!s.claimCopy(id)) {       // already going on this connection (a catch-up got there first)
            peer?.let { it.done = data.size.toLong(); it.state = "done" }
            return
        }
        try {
            val start = LinkedHashMap(meta)
            start["t"] = "start"
            s.sendJson(start)
            val tid = C.unhex(id)
            var i = 0
            while (i < data.size) {
                if (tr != null && (tr.cancelled || peer?.state == "cancelled")) {
                    s.sendJson(linkedMapOf("t" to "cancel", "id" to id))
                    peer?.state = "cancelled"
                    return
                }
                val n = Math.min(if (s.kind == "bluetooth") CHUNK_BLUETOOTH else CHUNK, data.size - i)
                s.sendChunk(tid, data, i, n)
                i += n
                if (peer != null) { peer.done = i.toLong(); ui.transfer(tr) }
            }
            s.sendJson(linkedMapOf("t" to "end", "id" to id))
            peer?.let { it.done = data.size.toLong(); it.state = "done" }
        } catch (x: Exception) {
            peer?.state = "failed"
        }
    }

    // ---- log -----------------------------------------------------------------------------------------------

    fun log(what: String, src: String? = null, peer: String? = null, note: String? = null, size: Long? = null,
            sha: String? = null, ctr: Long? = null, kind: String? = null) {
        val line = LinkedHashMap<String, Any?>()
        line["time"] = synchronized(stamp) { stamp.format(Date()) }
        line["what"] = what
        if (src != null) line["src"] = src
        if (peer != null) { line["peer"] = peer; line["peer_name"] = nameOf(peer) }
        if (kind != null) line["kind"] = kind
        if (size != null) line["size"] = size
        if (sha != null) line["sha"] = sha
        if (ctr != null) line["ctr"] = ctr
        if (note != null) line["note"] = note
        synchronized(logLines) {
            logLines.add(line)
            if (logLines.size > 600) logLines.subList(0, 200).clear()
        }
        try { ui.log(line) } catch (x: Exception) { }
    }

    fun logText(max: Int = 200): List<Map<String, Any?>> = synchronized(logLines) { logLines.takeLast(max) }

    companion object {
        const val MY_OS = "android"
        const val MB = 1024L * 1024
        const val DEFAULT_LIMIT_MB = 128L                        // largest copy sent at once (December 2026: fixed, as on the desktops)
        const val RECEIVE_LIMIT_MB = 1024L                       // largest copy accepted, as the desktops (memory and room permitting)
        const val PICTURE_PUSH = 32L * 1024 * 1024               // December 2026: a bigger picture goes as a file, sent when pasted
        val LIMIT_CHOICES_MB = listOf(16L, 32L, 64L, 128L, 256L, 512L, 1024L)
        const val SPOOL_OVER = 4L * 1024 * 1024                  // pictures bigger than this arrive into a file
        const val SPEED_MAX = 16L * 1024 * 1024
        const val CATCH_UP = 120.0
        const val CHUNK = 32 * 1024
        const val CHUNK_BLUETOOTH = 2 * 1024                     // pieces of a copy over Bluetooth
        const val LIMIT_BLUETOOTH = 4L * 1024 * 1024             // the largest copy Bluetooth carries
        const val YIELD_SECONDS = 20.0                           // how long the other side is left to connect first
        const val KEEP_DEFAULT = 120L
        val KEEP_CHOICES = listOf(120L, 300L, 900L)
        const val INVITE_SECONDS = 120
        const val INVITE_TRIES = 5
        const val REPEAT_SECONDS = 30
        const val KEEPALIVE_AFTER = 10.0
        const val ONE_WAY_AFTER = 5.0
        const val DEAD_AFTER = 40.0
        const val STUCK_AFTER = 120.0
        val IMAGE_MIMES = listOf("image/png", "image/jpeg", "image/gif")

        fun nowMs() = System.currentTimeMillis()
        const val ONE_FILE_MAX = 8L * 1024 * 1024               // a copy of one file is taken up to this size

        /** The picture in a files bundle (PROTOCOL.md section 9) that holds exactly one PNG, JPEG or GIF file, told by
         *  its first bytes: (mime, bytes). Null for anything else. */
        fun singlePicture(b: ByteArray): Pair<String, ByteArray>? {
            if (b.size < 8 || String(b, 0, 4, Charsets.ISO_8859_1) != "CBF1") return null
            val n = ((b[4].toInt() and 0xff) shl 24) or ((b[5].toInt() and 0xff) shl 16) or ((b[6].toInt() and 0xff) shl 8) or (b[7].toInt() and 0xff)
            if (n < 2 || 8L + n > b.size) return null
            val man = try { Json.obj(String(b, 8, n, Charsets.UTF_8)) } catch (x: Exception) { return null }
            val files = man.list("files")
            if (files.size != 1) return null
            @Suppress("UNCHECKED_CAST") val f = files[0] as? JObj ?: return null
            val size = f.long("size", -1)
            if (size < 0 || 8L + n + size != b.size.toLong()) return null
            val data = b.copyOfRange(8 + n, b.size)
            val mime = when {
                data.size > 8 && data[0] == 0x89.toByte() && String(data, 1, 3, Charsets.ISO_8859_1) == "PNG" -> "image/png"
                data.size > 3 && data[0] == 0xFF.toByte() && data[1] == 0xD8.toByte() && data[2] == 0xFF.toByte() -> "image/jpeg"
                data.size > 6 && String(data, 0, 4, Charsets.ISO_8859_1) == "GIF8" -> "image/gif"
                else -> return null
            }
            return Pair(mime, data)
        }

        fun human(n: Long): String = when {
            n >= 1024 * MB -> String.format("%.1f GB", n / (1024.0 * MB))
            n >= MB -> String.format("%.1f MB", n / MB.toDouble()).replace(".0 MB", " MB")
            n >= 1024 -> "${n / 1024} KB"
            else -> "$n bytes"
        }

        /** The same text with or without its formatting: a key from the plain text's hash. */
        fun textKey(meta: JObj): String? = when {
            meta.str("kind") == "text" -> "txt:" + meta.str("sha256")
            meta.str("kind") == "rich" && meta.str("tsha").isNotEmpty() -> "txt:" + meta.str("tsha")
            else -> null
        }

        fun imageKey(meta: JObj) = "img:${meta.long("width")}x${meta.long("height")}"

        /** Other marks a copy leaves, besides its hash, for recognising it when it comes back. */
        fun echoKeys(meta: JObj): List<String> = listOfNotNull(if (meta.str("kind") == "image") imageKey(meta) else null, textKey(meta))

        /** Formatted text (PROTOCOL.md section 10): the plain text and the HTML of a CBR1 bundle, or null. */
        fun unpackRich(b: ByteArray): Pair<String, String?>? {
            if (b.size < 8 || String(b, 0, 4, Charsets.ISO_8859_1) != "CBR1") return null
            val n = ((b[4].toInt() and 0xff) shl 24) or ((b[5].toInt() and 0xff) shl 16) or ((b[6].toInt() and 0xff) shl 8) or (b[7].toInt() and 0xff)
            if (n <= 0 || 8L + n > b.size) return null
            val parts = try { Json.obj(String(b, 8, n, Charsets.UTF_8)).list("parts") } catch (x: Exception) { return null }
            var at = 8 + n
            val got = HashMap<String, String>()
            for (p in parts) {
                @Suppress("UNCHECKED_CAST") val e = p as? JObj ?: return null
                val size = e.long("size", -1)
                if (size < 0 || at + size > b.size) return null
                val type = e.str("type")
                if (!got.containsKey(type) && (type == "text/plain" || type == "text/html")) got[type] = String(b, at, size.toInt(), Charsets.UTF_8)
                at += size.toInt()
            }
            if (at != b.size) return null
            return Pair(got["text/plain"] ?: return null, got["text/html"])
        }
    }
}
