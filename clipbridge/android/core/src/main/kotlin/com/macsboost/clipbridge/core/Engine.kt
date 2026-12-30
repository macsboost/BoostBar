// ClipBridge for Android. Copyright 2026 Mac McAlpine and macsboost incorporated (https://macsboost.com).
// PolyForm Noncommercial License 1.0.0; see ../NOTICE.md.
package com.macsboost.clipbridge.core

import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.io.InputStream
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
    /** Copied files that arrived (PROTOCOL.md section 9): the top-level files and folders, in `dir`, which the engine
     *  deletes when the keep time runs out (filesGone). */
    fun writeFiles(tops: List<File>, dir: File, from: String) {}
    /** Files offered for pasting (section 11): put them on the clipboard without their data, and fetch them with
     *  Engine.fetchOffer when they are pasted. */
    fun writeOffer(meta: JObj, files: List<FileEntry>, dirs: List<String>, from: String) {}
    /** Received files the keep time has run out on, about to be deleted: empty the clipboard if it still holds them. */
    fun filesGone(dir: File) {}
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

    val wrong = ConcurrentHashMap<String, Int>()             // screen id (hex) -> wrong attempts it made
    @Volatile var used = clock()
    /** December 2026 (section 6b): how the pairing screen shows a number when the OTHER machine's person presses Pair. */
    @Volatile var listen: Pair<AskNumber, (String, String) -> Unit>? = null
    /** Screen ids (hex) Pair failed with before it ended well: the keys only, for the rest of this pairing screen. */
    val oneOff: MutableSet<String> = ConcurrentHashMap.newKeySet()

    /** A machine that pressed with us and whose key and hold match ours: its connection, ready for the numbers. */
    class Fit(val pipe: Pipe, val ikey: ByteArray, val role: String, val flag: Int, val send: ByteArray = ByteArray(0),
              val recv: ByteArray = ByteArray(0), val old: Boolean = false,
              val one: Pair<ByteArray, ByteArray>? = null)     // section 6b: the screen ids (joiner's, inviter's); no invite key

    /** One press. `out`, `fits` and `open` are read and changed under `gate`. */
    class Attempt(val cands: List<ByteArray>, durMs: Long, @Volatile var ask: AskNumber?) {
        val up = clock()
        val down = up - durMs / 1000.0
        val gate = Object()
        @Volatile var open = true
        val out = HashMap<String, String>()
        val fits = ArrayList<Fit>()
        @Volatile var fit: Fit? = null
        @Volatile var wait = Hold.LATER_SECS
        @Volatile var near: ByteArray? = null
        // December 2026 (section 6b), a try started by Pair: the other screen's id, whether our own call is still
        // out, whether the other machine's call was taken instead of ours, and the page's `done` for that case.
        // `calling` and `taken` are read and changed together under the HoldState.
        @Volatile var one: ByteArray? = null
        @Volatile var calling = false
        @Volatile var taken = false
        @Volatile var done: ((String, String) -> Unit)? = null
    }

    companion object { fun clock(): Double = System.nanoTime() / 1e9 }
}

/** Shows a peer's name and the 6-digit number, and answers whether this machine's person says they match. */
typealias AskNumber = (peer: JObj, number: String, respond: (Boolean) -> Unit) -> Unit

class RadarItem(val key: String, val label: String, val radius: Double, val kind: String, val linked: String?)

/** The ClipBridge engine at the Core level, with key pairing over the network: member sessions, text and
 *  picture copies, code pairing. A port of the parts of clipbridge/linux/clipbridge/engine.py that those need. */
class Engine(val store: Store, private val clip: Clip, private val ui: Ui = object : Ui {},
             /** Where big pictures are written as they arrive, so they need no memory. Null: everything in memory. */
             private val spoolDir: File? = null,
             /** The most one copy may take in memory on this device (text always; pictures when sent, or when small). */
             memoryLimit: Long = 512L * MB,
             /** Where copied files live: Received (copies that arrived), Copied (pictures and shared items kept while
              *  offered) and the offers made here. Null: files are not taken (a single picture file still is). */
             val filesDir: File? = null) {
    val memoryLimit: Long = memoryLimit.coerceIn(MB, 1024L * MB)
    /** How files this machine sends are read: plain paths, plus content addresses on Android. */
    @Volatile var opener: FileOpener = FileOpener.Plain
    val receivedDir get() = filesDir?.let { File(it, "Received") }
    val copiedDir get() = filesDir?.let { File(it, "Copied") }
    private class Offered(val entries: List<LocalFile>, val at: Double, var last: Double, val total: Long)
    private val offers = HashMap<String, Offered>()               // copy id -> files offered here
    private val serving = ConcurrentHashMap<String, Transfer>()   // fetch id -> a fetch being served
    private class Recent(val rel: String, val size: Long, val mtime: Long, val path: String, val at: Double)
    private val recent = ArrayList<Recent>()                       // files received lately, for reuse (section 11)
    /** A fetch running here: its files and where each stands. */
    private class Job(val files: List<FileEntry>, val pl: Placer, val tr: Transfer, val origin: String) {
        val have = LongArray(files.size)
        val state = Array(files.size) { "todo" }                  // todo | done | skip
        val notes = arrayOfNulls<String>(files.size)
        val tries = IntArray(files.size)
        @Volatile var last = Session.now()
    }
    /** One attempt of a fetch: the session it runs on and the file being written. */
    private class Attempt(val s: Session, val job: Job) {
        val done = CountDownLatch(1)
        @Volatile var end: String? = null
        var cur: Triple<Int, FileOutputStream, MessageDigest>? = null
        @Volatile var last = Session.now()
    }
    private val attempts = ConcurrentHashMap<String, Attempt>()
    private val lock = Any()
    private val writeLock = Any()               // clipboard writes, so an older copy never lands after a newer one
    val me: Map<String, Any?> = store.me
    val myId: String = me.str("id")
    private val sessions = HashMap<String, MutableList<Session>>()     // member id -> its connections
    private val recv = HashMap<String, Recv>()
    private var outCurrent: Transfer? = null
    @Volatile var latest: Latest? = null         // the newest copy seen, kept for the keep time
    // December 2026 (PROTOCOL.md section 9a): one copy goes round once, whatever else syncs the clipboards.
    @Volatile private var latestMarks: Set<String> = emptySet()      // the marks of `latest`
    private val recvTimes = HashMap<String, MutableList<Double>>()   // origin -> times of copies written from it (the breaker)
    private var held: Triple<Pair<Long, String>, JObj, ByteArray>? = null      // a copy the breaker holds back
    private var applied = Pair(0L, "")           // (ctr, origin) of the newest copy applied or sent
    /** 0.5.4: earlier numbers of the newest copy: the same copy came again before it was written. Guarded by lock. */
    private val also = HashSet<Pair<Long, String>>()
    private fun isNewest(key: Pair<Long, String>) = synchronized(lock) { applied == key || key in also }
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
    // December 2026: where the last copy made here didn't get to, and a copy that was coming here and broke off
    // (see notDelivered). Under `lock`.
    private class UndEntry(val why: String, val at: Double)
    private class Und(val id: String, val at: Double, val kind: String, val size: Long) { val to = LinkedHashMap<String, UndEntry>(); var seen = false }
    private class UndIn(val id: String, val at: Double, val from: String, val kind: String, val size: Long) { var seen = false }
    private var und: Und? = null
    private var undIn: UndIn? = null
    private val unlinked = HashMap<String, Double>()         // member id -> when its last link went
    /** A transfer that broke, or a member that just went, has this long to come right before it counts. */
    @Volatile var notDeliveredGrace = 5.0
    // December 2026 (PROTOCOL.md section 9b): copies older than 2 minutes, fetched by hand. `olderFrom`: what other
    // members said they still hold (member id -> the note); `olderAsked`: copy id -> the member it was asked from;
    // `memberSince`: when a member joined while this machine ran (ms): it is told nothing from before. Under `lock`.
    private val olderFrom = HashMap<String, JObj>()
    private val olderAsked = HashMap<String, String>()
    private val memberSince = HashMap<String, Long>()
    /** How old a copy may be and still go by itself to a member that links (2 minutes; the self-test shortens it). */
    @Volatile var catchUp = CATCH_UP
    @Volatile private var closed = false
    /** A Bluetooth device this machine may connect to: which member it turned out to be, and when to try next. */
    private class BleDev(var seen: Double) { var mid: String? = null; var next = 0.0; var fails = 0; var why: String? = null }
    private val bleDev = HashMap<String, BleDev>()
    private val peerOs = ConcurrentHashMap<String, String>()            // member id -> its system, from `hello`

    class Latest(val meta: Map<String, Any?>, val data: ByteArray, val at: Double, val source: String?)
    /** A copy arriving: into memory (`buf`), or for a big picture into a file, hashed as it comes. */
    private class Recv(val meta: Map<String, Any?>, val size: Long, val buf: ByteArray?, val file: File?, val out: FileOutputStream?,
                       val session: Session, val tr: Transfer, val asked: Boolean = false) {
        var got = 0L
        val started = Session.now()
        val digest: MessageDigest? = if (out != null) MessageDigest.getInstance("SHA-256") else null
        fun drop() { try { out?.close() } catch (x: Exception) { }; file?.delete() }
    }

    private val stamp = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS", Locale.US)

    init {
        receivedDir?.let { try { it.deleteRecursively() } catch (x: Exception) { } }      // received files go at start
        loadOffers()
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
                    if (!memberSince.containsKey(id)) memberSince[id] = nowMs()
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

    private fun admit(hs: PairingInviter, pipe: Pipe, timeout: Double = 10.0): Boolean {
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
        val got = hs.approve(b, timeout)
        if (timeout > 10.0 && !got) return false
        synchronized(lock) { if (!memberSince.containsKey(peer.str("id"))) memberSince[peer.str("id")] = nowMs() }
        log("member added", src = pipe.kind, note = peer.str("name"))
        broadcastMembers()
        groupChanged()
        return true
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

    /** Joiner side. `onSas(number, inviter's entry)` is called so the shell can show the number. Blocks until decided.
     *  With `confirm` (one-key pairing) nothing is joined unless it returns true. `one`: the two screen ids (joiner's,
     *  inviter's) for section 6b, where there is no invite key. */
    fun joinWithPipe(pipe: Pipe, ikey: ByteArray, confirm: ((String, JObj) -> Boolean)? = null,
                     one: Pair<ByteArray, ByteArray>? = null, onSas: (String, JObj) -> Unit): Boolean {
        val hs = if (one != null) OneJoiner(pipe, one.first, one.second, me, store.sign) else PairingJoiner(pipe, ikey, me, store.sign)
        try {
            val sas = hs.start()
            onSas(sas, hs.peer!!)
            if (confirm != null && !confirm(sas, hs.peer!!)) throw ProtoError("the numbers were not confirmed here")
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
                olderFrom.clear(); olderAsked.clear()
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
        return if (joinWithPipe(pipe, ikey, onSas = onSas)) "ok" else "failed"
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

    // ---- pairing by holding a key (PROTOCOL.md section 6a) --------------------------------------------------
    /** Shown with the 6-digit number: whose group it will be. */
    fun holdNote(): String {
        val f = hold?.attempt?.fit ?: return ""
        if (f.role == "J") return if (f.flag == 1) "This phone joins the other machine's group." else ""
        val names = members().map { it.str("name") }.filter { it.isNotEmpty() }
        return if (names.isEmpty()) "" else "It joins your group: " + names.joinToString(", ") + "."
    }

    /** The pairing screen has been open with nothing pressed for too long: the shell closes it. */
    fun holdIdle(): Boolean = hold?.let { !it.busy && HoldState.clock() - it.used > Hold.IDLE_SECS } ?: false

    /** The pairing screen opened: tell machines nearby. */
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

    /** The other machines on their pairing screen right now that this one could pair with: two machines that are both in a
     *  group with others can't. */
    fun holdReady(): List<HoldPeer> {
        val h = hold ?: return emptyList()
        val now = Session.now()
        val mine = holdFlag()
        return h.peers.values.filter { now - it.at < Hold.READY_SECS && !(mine == 1 && it.flag == 1) }
    }

    /** V (lets the other one in) or J, towards one other machine; null when the two can't pair. */
    private fun holdRole(h: HoldState, flag: Int, sid: ByteArray): String? {
        val mine = holdFlag()
        if (mine == 1 && flag == 1) return null
        return if (if (mine != flag) mine == 1 else Hold.compare(h.sid, sid) > 0) "V" else "J"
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

    /** The key was just let go. `done(result, note)` is called once, from another thread, with result "paired", "miss" (try
     *  again: the note says why), "closed" (the pairing screen is over) or "refused" (nothing was tried). A key is easy to
     *  guess, so after a match `ask(peer, number, respond)` is called on BOTH machines, from another thread, and neither
     *  pairs before its own person has said the numbers match. */
    fun holdRelease(keys: Collection<Int>, durMs: Long, ask: AskNumber? = null, done: (String, String) -> Unit) {
        val h = hold
        val ks = keys.toSortedSet().toList()
        if (h == null) return done("refused", "The pairing screen is closed.")
        if (h.busy) return
        h.used = HoldState.clock()
        if (ks.size == 2 && Hold.KEYS.containsAll(ks)) return done("refused", "Use one key: the same one on both machines.")
        if (ks.size != 1 || !Hold.KEYS.containsAll(ks)) return done("refused", "Use a number key on the top row.")
        if (durMs < Hold.MIN_MS) return done("refused", "Hold the key a little longer, then let go of both together.")
        val ready = holdReady()
        if (ready.isEmpty()) {
            val both = h.peers.values.any { Session.now() - it.at < Hold.READY_SECS }
            return done("refused", if (both) "Both machines are already in a group with other machines." else "No other machine is on its pairing screen.")
        }
        val att = HoldState.Attempt(Hold.candidates(ks, durMs), durMs, ask)
        val near = ready.filter { it.ble }.maxByOrNull { it.rssi ?: -999.0 }
        if (near != null) {                                  // Bluetooth: one pair at a time, the machine heard loudest
            h.pair = Hold.pairUuid(h.sid, near.sid); h.role = holdRole(h, near.flag, near.sid)
            if (near.addr == null) att.wait = Hold.WAIT_SECS + Hold.BLE_EXTRA
            att.near = near.sid
        }
        h.attempt = att; h.busy = true
        inviteChanged()                                      // Bluetooth: advertise and scan for the pair's id
        thread(isDaemon = true, name = "cb-hold") { holdRound(h, att, ready, done) }
    }

    /** One press: finds which machine pressed with us, checks the number with the person, and pairs. */
    private fun holdRound(h: HoldState, att: HoldState.Attempt, ready: List<HoldPeer>, done: (String, String) -> Unit) {
        fun finish(result: String, why: String, note: String = why) {
            h.busy = false; h.attempt = null; h.pair = null; h.role = null
            h.used = HoldState.clock()
            inviteChanged()
            if (result != "paired") log("hold pairing", note = why)
            if ((result == "paired" || result == "closed") && hold === h) closeHold()
            done(result, note)
        }
        val calls = ready.filter { (h.wrong[C.hex(it.sid)] ?: 0) < Hold.PEER_TRIES }
        if (calls.isEmpty()) {
            synchronized(att.gate) { att.open = false }
            return finish("closed", "too many misses", "Didn't pair. Open Pair again on both machines, or use a code.")
        }
        for (p in calls.filter { holdRole(h, it.flag, it.sid) == "J" }.take(Hold.CROWD))
            thread(isDaemon = true, name = "cb-hold-call") { holdCall(h, att, p, calls.size == 1) }
        val end = att.up + maxOf(Hold.GATHER_SECS, if (att.wait > Hold.LATER_SECS) att.wait + 1 else 0.0)
        var fits: List<HoldState.Fit>
        var missed: Boolean
        synchronized(att.gate) {
            while (HoldState.clock() < end && !calls.all { C.hex(it.sid) in att.out })
                att.gate.wait(((end - HoldState.clock()) * 1000).toLong().coerceIn(10, 250))
            att.open = false
            fits = ArrayList(att.fits); missed = "miss" in att.out.values
        }
        val only = fits.size == 1
        val agreed = fits.map { holdVerdict(it, only, att.wait) }
        if (!only || agreed[0] != true) {
            fits.forEach { it.pipe.close() }
            return when {
                h.tries <= 0 -> finish("closed", "too many wrong attempts", "Too many wrong tries here. Use a code instead.")
                fits.size > 1 || (only && agreed[0] == false) -> finish("miss", "more than one machine fits", "Someone nearby pressed the same key. Try another number.")
                only || missed -> finish("miss", "no match", "Didn't match. Press the same key on both at the same moment, and let go together.")
                else -> finish("miss", "nobody pressed with us", "The other machine didn't press at the same time. Press both together.")
            }
        }
        val f = fits[0]
        att.fit = f
        val name = try {
            if (f.role == "J") holdJoined(f, att) else holdAdmitted(f, att)
        } catch (x: Exception) {
            f.pipe.close()
            return finish("closed", x.message ?: "failed", "Not paired: the numbers were not confirmed on both machines. Open the pairing screen again to start over.")
        }
        finish("paired", name)
    }

    /** Notes how one machine turned out, once for each press. False when it came too late. */
    private fun holdOut(h: HoldState, att: HoldState.Attempt, sid: ByteArray, what: String, fit: HoldState.Fit?): Boolean {
        val k = C.hex(sid)
        synchronized(att.gate) {
            if (!att.open || k in att.out) return false
            att.out[k] = what
            if (fit != null) att.fits.add(fit)
            if (what == "miss") { h.wrong[k] = (h.wrong[k] ?: 0) + 1; h.tries -= 1 }
            att.gate.notifyAll()
        }
        return true
    }

    /** The machine called while pairing closed the connection without a word: a version up to 0.5.2. */
    private class OldHold : Exception()

    /** J's side towards one machine: connects over every transport at once and keeps whichever comes first. */
    private fun holdCall(h: HoldState, att: HoldState.Attempt, peer: HoldPeer, alone: Boolean) {
        val end = att.up + att.wait
        val addr = peer.addr
        val pairId = if (att.near?.contentEquals(peer.sid) == true) Hold.pairUuid(h.sid, peer.sid) else null
        fun left() = maxOf(0.5, end - HoldState.clock())
        fun connect(): Pipe? = firstPipe(left() + 0.5) { t ->
            if (t.kind == "bluetooth") { if (pairId == null) null else t.findHold(pairId, left()) }
            else if (addr == null) null
            else {
                var p: Pipe? = null
                while (p == null && HoldState.clock() < end && att.open) {
                    p = t.dial(addr.first, addr.second)
                    if (p == null) Thread.sleep(300)
                }
                p
            }
        }
        var pipe = connect() ?: return
        var what = "gone"
        var fit: HoldState.Fit? = null
        try {
            fit = holdAsk(h, att, pipe, peer) { what = it }
        } catch (x: OldHold) {
            // up to 0.5.2: it knows only the older exchange, and only with one machine about
            pipe.close()
            pipe = (if (alone) connect() else null) ?: return
            try {
                fit = HoldState.Fit(pipe, holdJoin(pipe, att.cands), "J", peer.flag, old = true)
                what = "fit"
            } catch (y: Exception) { what = "miss" }
        } catch (x: Exception) { what = "gone"; fit = null }
        if (!holdOut(h, att, peer.sid, what, fit) || fit == null) pipe.close()
    }

    private fun holdAge(att: HoldState.Attempt): ByteArray {
        val ms = ((HoldState.clock() - att.down) * 1000).toLong().coerceIn(0L, 0xffffffffL)
        return byteArrayOf((ms shr 24).toByte(), (ms shr 16).toByte(), (ms shr 8).toByte(), ms.toByte())
    }

    /** Whether the other key went down at about the same moment as ours: it says how long ago it was. */
    private fun holdTogether(att: HoldState.Attempt, age: ByteArray): Boolean {
        if (age.size != 4) return false
        val ms = age.fold(0L) { n, b -> n * 256 + (b.toLong() and 0xff) }
        return Math.abs(HoldState.clock() - ms / 1000.0 - att.down) * 1000 <= Hold.TOGETHER_MS
    }

    private fun holdAsk(h: HoldState, att: HoldState.Attempt, pipe: Pipe, peer: HoldPeer, said: (String) -> Unit): HoldState.Fit? {
        val mine = att.cands.map { Hold.Speke(it) }
        val body = byteArrayOf(holdFlag().toByte()) + h.sid + peer.sid + mine[0].pub + mine[1].pub
        pipe.send(byteArrayOf(0x45) + body)
        val r = try { pipe.recv(att.wait + 3) } catch (x: Exception) { throw OldHold() }
        if (r.size == 1 && r[0] == 0x44.toByte()) { said("gone"); return null }
        if (r.size != 1 + 2 * Hold.SIZE + 64 || r[0] != 0x46.toByte()) throw ProtoError("unexpected answer")
        val their = listOf(r.copyOfRange(1, 1 + Hold.SIZE), r.copyOfRange(1 + Hold.SIZE, 1 + 2 * Hold.SIZE))
        val tr = body + their[0] + their[1]
        for (i in 0..1) for (j in 0..1) {
            val k = Hold.key(tr, i, j, mine[i].shared(their[j]))
            val at = 1 + 2 * Hold.SIZE + (2 * i + j) * 16
            if (!C.same(Hold.tag(k, "V"), r.copyOfRange(at, at + 16))) continue
            val (kj, kv) = Hold.togetherKeys(k)
            pipe.send(byteArrayOf(0x47, i.toByte(), j.toByte()) + Hold.tag(k, "J") + C.seal(kj, 0, holdAge(att)))
            val b = pipe.recv(5.0)
            if (b.isEmpty() || b[0] != 0x48.toByte() || !holdTogether(att, C.open(kv, 0, b.copyOfRange(1, b.size)))) {
                try { pipe.send(byteArrayOf(0x44)) } catch (x: Exception) { }
                said("miss"); return null
            }
            said("fit")
            return HoldState.Fit(pipe, Hold.inviteKey(k), "J", peer.flag, kj, kv)
        }
        try { pipe.send(byteArrayOf(0x44)) } catch (x: Exception) { }
        said("miss")
        return null
    }

    /** V's side: a pipe whose first frame is 0x45, from a machine that let go of its key just now. */
    private fun handleHoldCall(pipe: Pipe, first: ByteArray) {
        fun no() { try { pipe.send(byteArrayOf(0x44)) } catch (x: Exception) { }; pipe.close() }
        val h = hold
        val end = HoldState.clock() + Hold.LATER_SECS
        if (h == null || first.size != 16 + 2 * Hold.SIZE) return no()
        val flag = first[1].toInt()
        val sid = first.copyOfRange(2, 9)
        if (!first.copyOfRange(9, 16).contentEquals(h.sid) || holdRole(h, flag, sid) != "V" || (h.wrong[C.hex(sid)] ?: 0) >= Hold.PEER_TRIES) return no()
        while (h.attempt == null && HoldState.clock() < end && hold === h) Thread.sleep(20)      // our own key may come up a moment after theirs
        val att = h.attempt
        if (att == null || !att.open) return no()
        var what = "gone"
        var fit: HoldState.Fit? = null
        try {
            val their = listOf(first.copyOfRange(16, 16 + Hold.SIZE), first.copyOfRange(16 + Hold.SIZE, 16 + 2 * Hold.SIZE))
            val mine = att.cands.map { Hold.Speke(it) }
            val tr = first.copyOfRange(1, first.size) + mine[0].pub + mine[1].pub
            val ks = HashMap<Int, ByteArray>()
            var tags = ByteArray(0)
            for (i in 0..1) for (j in 0..1) {
                val k = Hold.key(tr, i, j, mine[j].shared(their[i]))
                ks[2 * i + j] = k
                tags += Hold.tag(k, "V")
            }
            pipe.send(byteArrayOf(0x46) + mine[0].pub + mine[1].pub + tags)
            val r = pipe.recv(5.0)
            what = "miss"
            if (r.size == 39 && r[0] == 0x47.toByte() && r[1].toInt() in 0..1 && r[2].toInt() in 0..1) {
                val k = ks[2 * r[1] + r[2]]!!
                val (kj, kv) = Hold.togetherKeys(k)
                if (C.same(r.copyOfRange(3, 19), Hold.tag(k, "J"))) {
                    if (holdTogether(att, C.open(kj, 0, r.copyOfRange(19, 39)))) {
                        pipe.send(byteArrayOf(0x48) + C.seal(kv, 0, holdAge(att)))
                        fit = HoldState.Fit(pipe, Hold.inviteKey(k), "V", flag, kv, kj)
                        what = "fit"
                    } else pipe.send(byteArrayOf(0x44))
                }
            }
        } catch (x: Exception) { }
        if (!holdOut(h, att, sid, what, fit) || fit == null) pipe.close()
    }

    /** Tells the other side whether it is the only one that fits here, and hears the same. True when both say so, false when
     *  either has more than one, null when it is gone (or found the moment didn't match). */
    private fun holdVerdict(f: HoldState.Fit, only: Boolean, wait: Double): Boolean? {
        if (f.old) return if (only) true else null
        return try {
            f.pipe.send(byteArrayOf(0x49) + C.seal(f.send, 1, byteArrayOf(if (only) 1 else 2)))
            val r = f.pipe.recv(wait + Hold.GATHER_SECS + 2)
            if (r.isEmpty() || r[0] != 0x49.toByte()) null
            else C.open(f.recv, 1, r.copyOfRange(1, r.size)).contentEquals(byteArrayOf(1)) && only
        } catch (x: Exception) { null }
    }

    private fun holdJoined(f: HoldState.Fit, att: HoldState.Attempt): String {
        if (!joinWithPipe(f.pipe, f.ikey, { sas, who -> askNumber(att.ask, who, sas) }, f.one) { _, _ -> }) throw ProtoError("joining failed")
        val names = members().map { it.str("name") }.filter { it.isNotEmpty() }
        return if (names.isEmpty()) "the other machine" else names.joinToString(", ")
    }

    private fun holdAdmitted(f: HoldState.Fit, att: HoldState.Attempt): String {
        if (group == null) createGroup()
        val one = f.one
        val hs = if (one != null) OneInviter(f.pipe, one.first, one.second, me, store.sign) else PairingInviter(f.pipe, f.ikey, me, store.sign)
        hs.start()
        if (!askNumber(att.ask, hs.peer!!, hs.sas!!)) { hs.decline(); throw ProtoError("the numbers were not confirmed here") }
        // The joiner answers once its person confirms. A connection it already closed is a no as well.
        val joined = try { admit(hs, f.pipe, Hold.CONFIRM_SECS + 10) } catch (x: Exception) { false }
        if (!joined) {
            removeMember(hs.peer!!.str("id"))
            throw ProtoError("the numbers were not confirmed on the other machine")
        }
        f.pipe.close()
        return hs.peer?.str("name")?.ifEmpty { null } ?: "the other machine"
    }

    // ---- December 2026 (section 6b): only one machine is ready: Pair, then the number ---------------------------
    // With exactly one other machine on its pairing screen, and that on both screens, the person presses Pair on
    // either one. Both show the 6-digit number at once and both people must say it matches; the key press, which
    // only ever served to pick the right machine out of several, is skipped. Over the network only: a machine seen
    // by Bluetooth alone keeps the keys.

    /** A second machine became ready while Pair was under way. */
    private class Crowd : Exception()

    /** The pairing screen says how it shows a number when the OTHER machine's person presses Pair: `ask` and `done`
     *  as for holdRelease. Without this, Pair from the other machine is refused and its page shows the keys. */
    fun holdListen(ask: AskNumber, done: (String, String) -> Unit) {
        hold?.listen = Pair(ask, done)
    }

    /** The one machine Pair would pair with, or null: exactly one other machine is ready, it was seen on the
     *  network, and nothing is being tried. */
    fun holdOne(): HoldPeer? {
        val h = hold ?: return null
        if (h.busy) return null
        val ready = holdReady()
        if (ready.size != 1 || ready[0].addr == null || (h.wrong[C.hex(ready[0].sid)] ?: 0) >= Hold.PEER_TRIES) return null
        if (C.hex(ready[0].sid) in h.oneOff) return null     // Pair failed with it before: the keys only
        return ready[0]
    }

    private fun oneFinish(h: HoldState, done: ((String, String) -> Unit)?, result: String, why: String, note: String = why) {
        h.busy = false; h.attempt = null; h.pair = null; h.role = null
        h.used = HoldState.clock()
        inviteChanged()
        if (result != "paired") log("hold pairing", note = why)
        if ((result == "paired" || result == "closed") && hold === h) closeHold()
        if (done != null) done(result, note)
    }

    /** Both sides, once Pair was asked and answered: the number, both people, and the group. */
    private fun onePair(h: HoldState, att: HoldState.Attempt, pipe: Pipe, peer: HoldPeer, done: ((String, String) -> Unit)?) {
        val role = holdRole(h, peer.flag, peer.sid)
        val sids = if (role == "J") Pair(h.sid, peer.sid) else Pair(peer.sid, h.sid)
        val f = HoldState.Fit(pipe, ByteArray(0), if (role == "J") "J" else "V", peer.flag, one = sids)
        att.fit = f
        val shown = java.util.concurrent.atomic.AtomicReference<String?>(null)   // "number" once this machine's person was shown one
        val ask = att.ask
        if (ask != null) att.ask = { p, sas, respond ->
            // a second machine may have become ready while the exchange ran: then no number is shown
            if (holdReady().size != 1) {
                shown.compareAndSet(null, "crowd")
                respond(false)
            } else {
                shown.set("number")
                ask(p, sas, respond)
            }
        }
        val keys = " Press the same number key on both instead."
        val name = try {
            if (role == null || holdReady().size != 1) throw Crowd()
            if (role == "J") holdJoined(f, att) else holdAdmitted(f, att)
        } catch (x: Exception) {
            pipe.close()
            if (x is Crowd || shown.get() == "crowd")
                return oneFinish(h, done, "miss", "a second machine became ready", "Another machine is ready too.$keys")
            val k = C.hex(peer.sid)
            val spent = synchronized(h) {
                h.wrong[k] = (h.wrong[k] ?: 0) + 1; h.tries -= 1
                h.oneOff.add(k)
                h.tries <= 0
            }
            // nothing was shown here, so nothing was refused by a person: the screen stays open (anyone on the
            // network can make a call fail), and Pair is off for that machine
            if (shown.get() != "number" && !spent)
                return oneFinish(h, done, "miss", "Pair failed before a number: " + (x.message ?: "failed"), "Pair didn't work.$keys")
            return oneFinish(h, done, "closed", x.message ?: "failed", "Not paired: the numbers were not confirmed on both machines. Open the pairing screen again to start over.")
        }
        oneFinish(h, done, "paired", name)
    }

    /** Pair was pressed here. `ask(peer, number, respond)` and `done(result, note)` as for holdRelease. */
    fun holdPairOne(ask: AskNumber?, done: (String, String) -> Unit) {
        val h = hold ?: return done("refused", "The pairing screen is closed.")
        var att: HoldState.Attempt? = null
        var peer: HoldPeer? = null
        synchronized(h) {                                    // one try at a time: checked and taken together
            if (h.busy) return
            val p = holdOne() ?: return@synchronized
            val a = HoldState.Attempt(emptyList(), 0, ask)
            a.open = false; a.one = p.sid; a.calling = true; a.done = done
            h.attempt = a; h.busy = true
            h.used = HoldState.clock()
            peer = p; att = a
        }
        val p = peer
        val a = att
        if (p == null || a == null) return done("refused", "Press the same number key on both machines instead.")
        inviteChanged()
        thread(isDaemon = true, name = "cb-pair-one") { oneCall(h, a, p, done) }
    }

    private fun oneCall(h: HoldState, att: HoldState.Attempt, peer: HoldPeer, done: (String, String) -> Unit) {
        val keys = "The other machine didn't answer Pair. Press the same number key on both instead."
        val addr = peer.addr
        var found: Pipe? = null
        val end = HoldState.clock() + Hold.WAIT_SECS
        while (found == null && HoldState.clock() < end && !att.taken) {
            if (addr != null) for (t in transports) {
                if (t.kind == "bluetooth") continue          // the network only
                found = try { t.dial(addr.first, addr.second) } catch (x: Exception) { null }
                if (found != null) break
            }
            if (found == null) Thread.sleep(300)
        }
        val pipe = found
        if (att.taken) {                                     // the other person pressed Pair too, and theirs goes ahead
            pipe?.close()
            return
        }
        if (pipe == null) return oneFinish(h, done, "miss", "could not connect for Pair", keys)
        val r = try {
            pipe.send(byteArrayOf(0x4a, holdFlag().toByte()) + h.sid + peer.sid)
            pipe.recv(5.0)
        } catch (x: Exception) { ByteArray(0) }              // closed without a word: a version that doesn't know Pair
        if (r.size != 1 || r[0] != 0x4b.toByte()) {
            pipe.close()
            // Pair may have been pressed on both at the same moment: then the larger screen id's call goes ahead, and
            // it reaches this machine within a moment of refusing ours
            val until = HoldState.clock() + 2.0
            while (Hold.compare(h.sid, peer.sid) < 0 && !att.taken && HoldState.clock() < until) Thread.sleep(20)
            val taken = synchronized(h) { att.calling = false; att.taken }
            if (taken) return
            return oneFinish(h, done, "miss", "Pair was not answered", keys)
        }
        val taken = synchronized(h) { att.calling = false; att.taken }
        if (taken) {                                         // (their call was taken while ours was being answered)
            pipe.close()
            return
        }
        onePair(h, att, pipe, peer, done)
    }

    /** A pipe whose first frame is 0x4a: the other machine's person pressed Pair, and says this is the only machine
     *  it sees. Answered only when this one sees only that machine too. */
    private fun handleOneCall(pipe: Pipe, first: ByteArray) {
        fun no() { try { pipe.send(byteArrayOf(0x44)) } catch (x: Exception) { }; pipe.close() }
        val h = hold
        if (h == null || first.size != 16 || pipe.kind != "network") return no()      // 16 bytes, and over the network only
        val flag = first[1].toInt()
        if (flag !in 0..1) return no()
        val sid = first.copyOfRange(2, 9)
        if (!first.copyOfRange(9, 16).contentEquals(h.sid) || holdRole(h, flag, sid) == null || (h.wrong[C.hex(sid)] ?: 0) >= Hold.PEER_TRIES ||
            C.hex(sid) in h.oneOff) return no()
        val ready = holdReady()
        // the only machine seen here, and in a group or not as its beacon says
        if (ready.size != 1 || !ready[0].sid.contentEquals(sid) || ready[0].flag != flag) return no()
        val peer = ready[0]
        var done: ((String, String) -> Unit)? = null
        var made: HoldState.Attempt? = null
        synchronized(h) {
            val ask: AskNumber?
            if (h.busy) {
                // Pair was pressed on both at the same moment: the larger screen id's call goes ahead
                val old = h.attempt
                if (old == null || old.one?.contentEquals(sid) != true || !old.calling || old.taken || Hold.compare(h.sid, sid) >= 0) return@synchronized
                old.taken = true
                done = old.done; ask = old.ask
            } else {
                val l = h.listen ?: return@synchronized      // this screen can't show a number unasked
                ask = l.first; done = l.second
            }
            val a = HoldState.Attempt(emptyList(), 0, ask)
            a.open = false; a.one = sid
            h.attempt = a; h.busy = true
            h.used = HoldState.clock()
            made = a
        }
        val att = made ?: return no()
        val fin = done
        inviteChanged()
        try {
            pipe.send(byteArrayOf(0x4b))
        } catch (x: Exception) {
            pipe.close()
            return oneFinish(h, fin, "miss", "the caller went away")
        }
        onePair(h, att, pipe, peer, fin)
    }

    /** One-key pairing: whether this machine's person says the other machine shows the same number. */
    private fun askNumber(ask: AskNumber?, peer: JObj, sas: String): Boolean {
        if (ask == null) return false
        val done = CountDownLatch(1)
        val answer = java.util.concurrent.atomic.AtomicReference<Boolean?>(null)
        ask(peer, sas) { yes -> answer.compareAndSet(null, yes); done.countDown() }
        done.await(Hold.CONFIRM_SECS.toLong(), TimeUnit.SECONDS)
        return answer.get() ?: false
    }

    /** The exchange of 0.4.23 to 0.5.2, with one machine about: no check of when the key went down. */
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

    /** The same older exchange, called by a machine up to 0.5.2: a pipe whose first frame is 0x41. It doesn't say who it is, so
     *  it is answered only while one other machine is about. */
    private fun handleHoldPipe(pipe: Pipe) {
        val h = hold
        val end = HoldState.clock() + Hold.WAIT_SECS + Hold.BLE_EXTRA
        while (h != null && h.attempt == null && HoldState.clock() < end && hold === h) Thread.sleep(50)   // our own key may come up a moment after theirs
        val att = h?.attempt
        val ready = holdReady()
        if (h == null || att == null || !att.open || ready.size != 1 || holdRole(h, ready[0].flag, ready[0].sid) != "V") { pipe.close(); return }
        var fit: HoldState.Fit? = null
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
            if (a.size == 19 && a[0] == 0x43.toByte() && a[1].toInt() in 0..1 && a[2].toInt() in 0..1) {
                val k = ks[2 * a[1] + a[2]]!!
                if (C.same(a.copyOfRange(3, 19), Hold.tag(k, "J"))) fit = HoldState.Fit(pipe, Hold.inviteKey(k), "V", ready[0].flag, old = true)
            }
        } catch (x: Exception) { }
        if (!holdOut(h, att, ready[0].sid, if (fit == null) "miss" else "fit", fit) || fit == null) pipe.close()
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
            // December 2026: Pair with one machine ready (section 6b)
            if (first.isNotEmpty() && first[0] == 0x4a.toByte()) { orig.pairing = true; return handleOneCall(pipe, first) }
            if (first.isNotEmpty() && first[0] == 0x45.toByte()) { orig.pairing = true; return handleHoldCall(pipe, first) }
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
                sessions[s.peerId]?.let { if (it.remove(s) && it.isEmpty()) { sessions.remove(s.peerId); last = true; unlinked[s.peerId] = Session.now()
                    olderFrom.remove(s.peerId) } }       // it is told again when it links, if the copy is still there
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
            // December 2026 (section 9b): a small copy made here stays for the hour it can be fetched by hand.
            latest?.let { if (it.data.isNotEmpty() && now - it.at > (if (it.meta.str("origin") == myId && it.meta.str("kind") in OLDER_KINDS &&
                    it.data.size <= OLDER_HOLD) OLDER_MAX else Math.max(keepSeconds().toDouble(), CATCH_UP)) + 5) synchronized(lock) {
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

    // ---- A copy (or unlocking, opening ClipBridge) is the moment a lost link matters ----------------------------
    @Volatile private var nudged = 0.0
    @Volatile private var nudgedUnknown = 0.0

    /** Something the person did means a link is about to be needed (PROTOCOL.md section 3, reconnecting on use).
     *  Nothing happens when every member is linked and no link has gone quiet. Otherwise, at most once in NUDGE_GAP:
     *  the network first (beacons now, the redial pause lifted, the missing members' last addresses dialed, quiet
     *  links pinged); NUDGE_ANSWER later a quiet link that didn't answer is closed and remade over the network; and
     *  NUDGE_ANSWER after that, Bluetooth only for members still not linked at all. Returns whether it ran. */
    fun nudge(why: String): Boolean {
        val now = Session.now()
        if (group == null || !enabled) return false
        val ids = members().map { it.str("id") }
        val (missing, quiet) = synchronized(lock) {
            if (now - nudged < NUDGE_GAP) return false
            val mi = ids.filter { mid -> sessions[mid]?.any { now - it.lastRecv < 20 } != true }
            val qu = sessions.values.flatten().filter { now - it.lastRecv > NUDGE_QUIET }
            if (mi.isEmpty() && qu.isEmpty()) return false
            nudged = now
            Pair(mi, qu)
        }
        val parts = ArrayList<String>()
        if (missing.isNotEmpty()) parts.add("${missing.size} member${if (missing.size == 1) "" else "s"} not linked, calling now")
        if (quiet.isNotEmpty()) parts.add("checking ${quiet.size} quiet link${if (quiet.size == 1) "" else "s"}")
        log("nudge", note = "$why: " + parts.joinToString(", "))
        thread(isDaemon = true, name = "cb-nudge") {
            for (t in transports) try { t.callOut() } catch (x: Exception) { }
            for (mid in missing) dialWhere(mid)
            val asked = Session.now()
            for (s in quiet) { s.lastPing = asked; thread(isDaemon = true) { sendPing(s) } }
            nudgeAfter(quiet, asked)
        }
        return true
    }

    private fun nudgeAfter(quiet: List<Session>, asked: Double) {
        Thread.sleep((NUDGE_ANSWER * 1000).toLong())
        for (s in quiet) if (s.lastRecv < asked) {
            log(s.kind, peer = s.peerId, note = "no answer to a check made on use, reconnecting")
            try { s.close() } catch (x: Exception) { }
            if (s.kind == "network") dialWhere(s.peerId)
        }
        Thread.sleep((NUDGE_ANSWER * 1000).toLong())
        val now = Session.now()
        val ids = members().map { it.str("id") }
        var extra = false
        val still = synchronized(lock) {
            val st = ids.filter { mid -> sessions[mid]?.any { now - it.lastRecv < 20 } != true }.toSet()
            if (st.isNotEmpty()) {
                for (d in bleDev.values) if (d.mid != null && d.mid in st && d.next > now) { d.next = 0.0; d.fails = 0; d.why = null }
                if (now - nudgedUnknown >= NUDGE_UNKNOWN_GAP) {
                    extra = true; nudgedUnknown = now
                    for (d in bleDev.values) if (d.mid == null && d.next > now) { d.next = 0.0; d.why = null }
                }
            }
            st
        }
        if (still.isEmpty()) return
        log("nudge", note = "${still.size} member${if (still.size == 1) "" else "s"} still off the network: Bluetooth may try now" +
            if (extra) " (one more try for resting unknown devices)" else "")
    }

    private fun gMembersLinked(): Boolean {              // under the lock
        val ms = group?.let { gMembers(it).keys.filter { k -> k != myId } } ?: emptyList()
        return ms.isNotEmpty() && ms.all { sessions[it]?.isNotEmpty() == true }
    }

    /** Told by a Bluetooth transport when a link it made ends (or never got going). */
    /** For the self-test: seconds until this Bluetooth device may be dialled again. */
    internal fun bleWaitFor(dev: String): Double = synchronized(lock) { (bleDev[dev]?.next ?: 0.0) - Session.now() }

    fun bleDialDone(dev: String, pipe: Pipe?, started: Double) {
        val now = Session.now()
        val mid = pipe?.peerId
        val lasted = now - started
        var rest = false
        val wait = synchronized(lock) {
            val d = bleDev.getOrPut(dev) { BleDev(now) }
            if (mid != null) d.mid = mid
            if (mid != null && lasted >= 10) d.fails = 0 else d.fails += 1     // a link that got going and lasted, or not
            var w = if (d.fails == 0) 1 else Math.min(30, 1 shl Math.min(d.fails, 5))
            // a device not known to be a member that made no link UNKNOWN_TRIES times is left alone for UNKNOWN_REST
            // seconds, then tried again only if it is still advertising (PROTOCOL.md section 6)
            if (d.mid == null && mid == null && d.fails >= UNKNOWN_TRIES) { w = UNKNOWN_REST; d.fails = 0; rest = true }
            d.next = now + w; d.seen = now; d.why = null
            if (bleDev.size > 64) bleDev.entries.removeAll { now - it.value.seen > 3600 }
            w
        }
        if (rest) log("bluetooth", note = "device ${dev.takeLast(8)}: no link made after $UNKNOWN_TRIES tries, leaving it alone for ${UNKNOWN_REST / 60} minutes")
        else log("bluetooth", peer = mid, note = "device ${dev.takeLast(8)}: " + (if (mid != null) "link ended" else "no link made") +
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
            try { pruneReceived(); pruneOffers() } catch (x: Exception) { }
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
                if (route(s.peerId) != s.kind || (s.kind == "bluetooth" && (lat.data.size > LIMIT_BLUETOOTH ||
                        lat.meta.str("kind") == "offer" || (lat.meta.str("kind") == "files" && lat.data.size > Files.BLUETOOTH)))) return
                // newer, or made on the same counter while apart: the receiver keeps whichever was made later
                val newer = lc > hc || (lc == hc && lat.meta.str("origin") != ho)
                if (nowMs() - lat.meta.long("ts") < catchUp * 1000) {
                    if (newer) thread(isDaemon = true) { sendToSession(s, lat.meta, lat.data, null) }
                } else if (newer) tellOlder(s, lat, lat.data.size <= sendLimit())     // December 2026: too old to go by itself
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
                // December 2026 (section 9b): an older copy comes only when the person here asked that member for it
                val wasAsked = m["asked"] == true && synchronized(lock) { olderAsked[id] } == s.peerId
                if (!wasAsked && m["asked"] != null && m["asked"] != false)
                    return s.sendJson(linkedMapOf("t" to "cancel", "id" to id))       // nobody here asked for it
                if (!wasAsked && haveIt(s, m)) return
                // A copy of one file is taken when it turns out to be a picture (checked when it has arrived).
                // The same copy offered by a second member while it still arrives from the first (catch-up from two
                // at once): the first goes on. Replacing it mid-way made the first one's end check a half-filled copy
                // ("hash mismatch"), and the copy was lost.
                synchronized(lock) { recv[id] }?.let { cur -> if (cur.session !== s && Session.now() - cur.started < 30) return }
                val oneFile = kind == "files" && m.long("count", 1) == 1L && size <= ONE_FILE_MAX
                val takesFiles = filesDir != null
                val okKind = kind == "text" || kind == "rich" || (kind == "image" && m.str("mime") in IMAGE_MIMES) || oneFile ||
                    (takesFiles && kind == "files") || (takesFiles && kind == "offer" && s.kind == "network")
                val limitMb = receiveLimitMb()
                var why: String? = null
                var buf: ByteArray? = null
                var file: File? = null
                var out: FileOutputStream? = null
                if (!okKind) why = if (kind == "offer" && takesFiles) "files sent when pasted come over the network only"
                    else if (kind == "files" || kind == "offer") "only a single picture file of up to ${human(ONE_FILE_MAX)} is taken by this version"
                    else "kind $kind is not taken by this version"
                else if (id.length != 16 || size < 0) why = "a start message that makes no sense"
                else if (size > limitMb * MB) why = "too big: ${human(size)}, and this machine is set to accept up to $limitMb MB"
                else if ((kind == "image" || (kind == "files" && takesFiles)) && spoolDir != null && size > SPOOL_OVER) {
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
                synchronized(lock) { recv.put(id, Recv(m, size, buf, file, out, s, tr, wasAsked))?.drop() }
                ui.transfer(tr)
            }
            "end" -> if (synchronized(lock) { recv[m.str("id")]?.session === s }) finishRecv(m.str("id"))   // only its own
            "cancel" -> {
                if (synchronized(lock) { recv[m.str("id")]?.session === s }) failRecv(m.str("id"), "cancelled", "cancelled")
                val tr = outCurrent
                if (tr != null && tr.id == m.str("id") && tr.peers[s.peerId]?.state != "have") tr.peers[s.peerId]?.state = "cancelled"
            }
            "again" -> {            // December 2026: the newest copy was made again on its machine: its 2 minutes start afresh
                synchronized(lock) {
                    val lat = latest
                    if (lat != null && lat.meta.str("id") == m.str("id") && lat.meta.str("origin") == s.peerId) {
                        val meta = LinkedHashMap<String, Any?>(lat.meta)
                        meta["ts"] = nowMs()
                        latest = Latest(meta, lat.data, Session.now(), lat.source)
                    }
                }
            }
            "older" -> gotOlder(s, m)
            "get" -> thread(isDaemon = true) { serveGet(s, m) }
            "where" -> gotWhere(s.peerId, m)
            "ack" -> {
                synchronized(lock) { bumpCtr(m.long("ctr")) }
                val tr = outCurrent
                if (tr != null && tr.id == m.str("id")) {
                    tr.peers[s.peerId]?.acked = true
                    // December 2026: it had this copy already, so there is nothing more to send it
                    if (m.str("what") == "dropped as repeat") tr.peers[s.peerId]?.state = "have"
                }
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
            "fetch" -> thread(isDaemon = true, name = "cb-serve") { serveFetch(s, m) }
            "fstart", "ffile", "fdone", "fsame", "fskip", "fend" -> fetchMsg(s, m.str("t"), m)
            "fcancel" -> { serving[m.str("fid")]?.cancelled = true; fetchMsg(s, "fcancel", m) }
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
        attempts[tid]?.let { a -> if (a.s === s) fetchChunk(a, c.buf, c.off, c.len); return }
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
        if (state == "failed") undBroke(r.meta, r.session.peerId)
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
            undBroke(r.meta, s.peerId)
            return
        }
        var meta = r.meta
        var data = r.buf ?: ByteArray(0)
        if (meta.str("kind") == "files" && filesDir == null) {
            // One picture file, put on the clipboard as the picture (an engine with nowhere to keep files).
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
        val what = if (r.asked) applyAsked(meta, data, r.file, s.kind, s.peerId) else apply(meta, data, r.file, s.kind, s.peerId)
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
        val marks = copyMarks(meta, data)
        synchronized(lock) {
            val lat = latest
            what = if (!beatsApplied(meta)) {
                if (lat != null && lat.meta.str("sha256") == sha) "dropped as echo" else "dropped as old"
            } else if (Math.abs(nowMs() - meta.long("ts")) > keepSeconds() * 1000) {
                "dropped as old"
            } else if (lat != null && Session.now() - lat.at < SAME_SECONDS && marks.any { it in latestMarks }) {
                // December 2026 (section 9a): the same copy again, from any machine. A phone can't see whether its
                // clipboard still holds it, so this counts for 2 minutes after the copy last came; nothing is written again.
                also.add(applied)                    // a write of it that still waits goes ahead under the new number
                applied = key
                bumpCtr(key.first)
                if (lat.meta.str("sha256") == sha) latest = Latest(meta, lat.data, Session.now(), lat.source)   // that copy, made again
                "dropped as repeat"
            } else {
                applied = key
                also.clear()
                bumpCtr(key.first)
                latest = Latest(meta, data, Session.now(), null)
                latestMarks = marks
                undIn = null                                // whatever was coming here and broke off is behind this copy now
                if (meta.str("origin") != myId) und = null  // and so is a copy made here that didn't get everywhere
                val now = Session.now()
                wrote[sha] = now
                for (k in echoKeys(meta)) wrote[k] = now
                "applied"
            }
        }
        var did = what
        if (what == "applied") {
            synchronized(writeLock) {
                if (!isNewest(key)) did = "dropped as old"      // a newer copy got in first
                else if (!paused && file == null && meta.str("kind") != "files" && burst(key, meta, data)) { }     // held: only the last one is written
                else if (!paused) try {
                    if (meta.str("kind") == "files") writeFilesCopy(meta, data, file)
                    else if (file != null) clip.writeImageFile(file, meta.str("mime", "image/png"), nameOf(meta.str("origin"))) else write(meta, data)
                } catch (x: Throwable) { log("failed", peer = peer, note = "writing the clipboard: ${x.message}") }
            }
            if (did == "applied") lastCopy = linkedMapOf("what" to "received", "kind" to meta.str("kind"), "size" to size,
                "peer" to nameOf(meta.str("origin")), "at" to nowMs())
        }
        if (file != null && (did != "applied" || paused || meta.str("kind") == "files")) file.delete()      // not handed on: not kept
        log(did, src = path, peer = peer, size = size, sha = sha.take(12), ctr = key.first, kind = meta.str("kind"))
        ui.stateChanged()
        return did
    }

    private fun write(meta: JObj, data: ByteArray) {
        val from = nameOf(meta.str("origin"))
        when (meta.str("kind")) {
            "image" -> clip.writeImage(data, meta.str("mime", "image/png"), from)
            "rich" -> unpackRich(data)?.let { clip.writeText(it.first, it.second, from) }
            "offer" -> {
                val man = Files.parseManifest(data)
                if (man == null) log("failed", peer = meta.str("origin"), note = "the list of offered files could not be read")
                else if (sessionFor(meta.str("origin"), "network") == null)
                    log("note", peer = meta.str("origin"), note = "files offered for pasting can't be fetched: no network link to that machine")
                else clip.writeOffer(meta, man.first, man.second, from)
            }
            else -> clip.writeText(String(data, Charsets.UTF_8), null, from)
        }
    }

    /** Too many copies from one machine in a moment: they are held, and only the last one is written. */
    private fun burst(key: Pair<Long, String>, meta: JObj, data: ByteArray): Boolean {
        val now = Session.now()
        var first = false
        var hold = false
        synchronized(lock) {
            val ts = recvTimes.getOrPut(key.second) { ArrayList() }
            ts.removeAll { now - it >= BURST_RECV_SECS }
            ts.add(now)
            if (ts.size > BURST_RECV) {
                hold = true
                first = held == null
                held = Triple(key, meta, data)
            }
        }
        if (!hold) return false
        if (first) {
            log("held", peer = key.second, note = "more than $BURST_RECV copies in ${BURST_RECV_SECS.toInt()} s: only the last one is written")
            thread(isDaemon = true) {
                Thread.sleep((BURST_HOLD * 1000).toLong())
                synchronized(writeLock) {
                    val h = synchronized(lock) { val x = held; held = null; x }
                    if (h != null && isNewest(h.first) && !paused) {
                        try { write(h.second, h.third) } catch (x: Throwable) { }
                    }
                }
            }
        }
        return true
    }

    /** A copy is announced whose bytes are this machine's newest copy already: it says so, and the body isn't sent. */
    private fun haveIt(s: Session, m: JObj): Boolean {
        var ctr = 0L
        var have = false
        synchronized(lock) {
            val lat = latest
            if (lat != null && m.str("sha256").isNotEmpty() && lat.meta.str("sha256") == m.str("sha256") && beatsApplied(m) &&
                Session.now() - lat.at < SAME_SECONDS && Math.abs(nowMs() - m.long("ts")) <= keepSeconds() * 1000) {
                also.add(applied)
                applied = Pair(m.long("ctr"), m.str("origin"))
                bumpCtr(applied.first)
                val meta = LinkedHashMap<String, Any?>(m)
                meta.remove("t")
                latest = Latest(meta, lat.data, Session.now(), lat.source)
                ctr = applied.first
                have = true
            }
        }
        if (!have) return false
        val id = m.str("id")
        try {
            s.sendJson(linkedMapOf("t" to "ack", "id" to id, "what" to "dropped as repeat", "ctr" to ctr))
            s.sendJson(linkedMapOf("t" to "cancel", "id" to id))
        } catch (x: Exception) { }
        log("dropped as repeat", src = s.kind, peer = s.peerId, size = m.long("size"), sha = m.str("sha256").take(12), ctr = ctr,
            kind = m.str("kind"), note = "have it: not sent again")
        return true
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
        if (data.size > PICTURE_PUSH) return clipboardPictures(listOf(Pair(data, mime)), source)
        return offer("image", data, linkedMapOf("mime" to mime, "width" to width.toLong(), "height" to height.toLong()), source)
    }

    private fun offer(kind: String, data: ByteArray, summary: Map<String, Any?>, source: String,
                      after: ((Map<String, Any?>) -> Unit)? = null): String {
        nudge("a copy")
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
                // nobody gets it: every machine linked now is one the person counts on
                val u = Und(C.hex(C.randomBytes(8)), now, kind, data.size.toLong())
                for (m in members()) if (route(m.str("id")) != null) u.to[m.str("id")] = UndEntry("over the limit", now)
                und = u; undIn = null
                if (u.to.isNotEmpty()) thread(isDaemon = true) { ui.stateChanged() }      // not under the lock
                return "Too big to send: ${human(data.size.toLong())}, and the limit is ${human(sendLimit())}."
            }
            val ctr = Math.max(g.long("ctr"), applied.first) + 1
            g["ctr"] = ctr
            store.set("group", g)
            meta["id"] = C.hex(C.randomBytes(8)); meta["ctr"] = ctr; meta["origin"] = myId; meta["kind"] = kind
            meta["size"] = data.size.toLong(); meta["sha256"] = sha; meta["ts"] = nowMs()
            applied = Pair(ctr, myId)
            also.clear()
            latest = Latest(meta, data, now, source)
            latestMarks = copyMarks(meta, data)
            for (k in echoKeys(meta)) wrote[k] = now
            after?.invoke(meta)
            prev = outCurrent
        }
        if (prev != null && prev.state == "active") prev.cancelled = true     // a new copy cancels the older transfer
        return sendCopy(meta, data, source)
    }

    private fun sendCopy(meta: Map<String, Any?>, data: ByteArray, source: String): String {
        val tr = Transfer(meta.str("id"), "send", meta)
        val plan = ArrayList<Session>()
        var tooBig = 0
        val cid = meta.str("id")
        synchronized(lock) { und = Und(cid, Session.now(), meta.str("kind"), data.size.toLong()); undIn = null }
        for (m in members()) {
            val mid = m.str("id")
            val path = route(mid)                                   // the fastest path connected: network, then Bluetooth
            if (path == null) {
                val went = synchronized(lock) { unlinked[mid] } ?: 0.0
                if (Session.now() - went < catchUp) undAdd(cid, mid, "gone")      // it was here a moment ago: the person counts on it
                continue
            }
            val s = sessionFor(mid, path) ?: continue
            if (path == "bluetooth" && (data.size > LIMIT_BLUETOOTH || meta.str("kind") == "offer" ||
                    (meta.str("kind") == "files" && data.size > Files.BLUETOOTH))) {
                tooBig += 1
                undAdd(cid, mid, if (meta.str("kind") == "offer") "needs the network" else "too big for bluetooth")
                // it still learns the copy's number, so its next copy isn't taken for an old one (section 9b)
                thread(isDaemon = true) { sendQuiet(s, olderNote(meta, false)) }
                continue
            }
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
            tr.state = if (tr.cancelled) "cancelled" else if ("done" in states || "have" in states) "done" else "failed"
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
                if (peer?.state == "have") { undDone(id, s.peerId); return }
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
            peer?.let { if (it.state != "have") { it.done = data.size.toLong(); it.state = "done" } }
            undDone(id, s.peerId)
        } catch (x: Exception) {
            peer?.state = "failed"
            undAdd(id, s.peerId, "failed")
        }
    }

    // ---- December 2026: saying when a copy didn't go across ----------------------------------------------
    // One fact for the shells, so that a paste of old content on another machine never comes as a surprise: the last
    // copy made here didn't reach a member the person counts on, or a copy that was coming here broke off. Nothing
    // of this goes between machines. The same rules in all four cores:
    //   too big for bluetooth / needs the network / over the limit: this core didn't send it on that link. At once.
    //   failed: the transfer broke.          gone: no link now, but one in the 2 minutes before the copy.
    //     Both can come right by themselves (the link returns and the copy catches up), so they count only after
    //     5 seconds, and stop counting when the copy does arrive.
    //   A member not linked for longer, a secret copy, a cancelled one and the same copy again never count.
    //   It ends with the next copy made here or arriving, when the shell says the person has looked, or 2 minutes
    //   after the copy.
    /** `direction` "out": the last copy made here. "in": a copy that was coming here, from the one machine in `peers`, why "broke off". */
    class NotDelivered(val direction: String, val id: String, val kind: String, val size: Long, val at: Double, val peers: List<Peer>) {
        class Peer(val id: String, val name: String, val why: String)
    }

    private fun undAdd(cid: String, mid: String, why: String) {
        synchronized(lock) {
            val u = und
            if (u == null || u.id != cid || mid == myId || u.to[mid]?.why == why) return
            u.to[mid] = UndEntry(why, Session.now())
            u.seen = false
        }
        log("didn't go across", peer = mid, note = why)
        undTell(why in NOT_DELIVERED_HEALS)
    }

    private fun undDone(cid: String, mid: String) {
        val gone = synchronized(lock) { und?.let { it.id == cid && it.to.remove(mid) != null } ?: false }
        if (gone) ui.stateChanged()
    }

    private fun undBroke(meta: Map<String, Any?>, mid: String) {
        synchronized(lock) { undIn = UndIn(meta.str("id"), Session.now(), mid, meta.str("kind"), meta.long("size")) }
        undTell(true)
    }

    /** The shells draw from stateChanged: now, or when the 5 seconds are up. */
    private fun undTell(later: Boolean) {
        if (!later) { ui.stateChanged(); return }
        val ms = ((notDeliveredGrace + 0.05) * 1000).toLong()
        thread(isDaemon = true, name = "cb-not-delivered") { Thread.sleep(ms); ui.stateChanged() }
    }

    /** For the shells (the "!" in place of the paperclip, and the page's first line): null, or where the last copy
     *  made here didn't get to, or the machine a copy was coming from when it broke off. */
    fun notDelivered(): NotDelivered? {
        val t = Session.now()
        synchronized(lock) {
            val u = und
            val g = group
            if (u != null && !u.seen && t - u.at < catchUp && g != null) {
                val known = gMembers(g)
                val peers = u.to.entries.filter { known.obj(it.key) != null && (it.value.why !in NOT_DELIVERED_HEALS || t - it.value.at >= notDeliveredGrace) }
                    .sortedBy { it.value.at }
                    .map { NotDelivered.Peer(it.key, nameOf(it.key), it.value.why) }
                if (peers.isNotEmpty()) return NotDelivered("out", u.id, u.kind, u.size, u.at, peers)
            }
            val i = undIn
            if (i != null && !i.seen && t - i.at >= notDeliveredGrace && t - i.at < catchUp)
                return NotDelivered("in", i.id, i.kind, i.size, i.at, listOf(NotDelivered.Peer(i.from, nameOf(i.from), "broke off")))
        }
        return null
    }

    /** The person has looked (the page opened): the "!" goes, until there is something new to say. */
    fun notDeliveredSeen() {
        synchronized(lock) { und?.seen = true; undIn?.seen = true }
        ui.stateChanged()
    }

    // ---- December 2026 (PROTOCOL.md section 9b): a copy older than 2 minutes, fetched by hand ------------------
    // Everything that happens by itself keeps its 2 minutes. A member that links later is only told that a copy exists
    // (kind, size, which machine, when), never its content; the person there can press Get, and only then is it sent.
    /** For the shells: an older copy another machine still holds. `from` is the member's id, `ts` in ms, `age` in seconds. */
    class OlderOffer(val id: String, val from: String, val name: String, val kind: String, val size: Long, val ts: Long, val age: Double)

    private fun olderNote(meta: JObj, get: Boolean): Map<String, Any?> {
        val note = linkedMapOf<String, Any?>("t" to "older")
        for (k in OLDER_KEYS) if (meta.containsKey(k)) note[k] = meta[k]
        note["get"] = get
        return note
    }

    /** This machine's own newest copy is too old to be sent by itself: say that it exists, if it is under an hour old
     *  and was made after that member joined. (A phone can't see its clipboard move on, so that isn't checked here.) */
    private fun tellOlder(s: Session, lat: Latest, fits: Boolean) {
        val meta = lat.meta
        val ts = meta.long("ts")
        val since = synchronized(lock) { memberSince[s.peerId] } ?: 0L
        if (meta.str("origin") != myId || nowMs() - ts >= OLDER_MAX * 1000 || ts <= since) return
        val get = fits && meta.str("kind") in OLDER_KINDS
        sendQuiet(s, olderNote(meta, get))
        if (get) log("older copy", src = s.kind, peer = s.peerId, size = meta.long("size"), kind = meta.str("kind"),
            note = "told that it can be fetched")
    }

    private fun gotOlder(s: Session, m: JObj) {
        val cid = m.str("id")
        if (m["gone"] == true) {
            synchronized(lock) {
                if (olderFrom[s.peerId]?.str("id") == cid) olderFrom.remove(s.peerId)
                olderAsked.remove(cid)
            }
            ui.stateChanged()
            return
        }
        val ts = m.long("ts")
        val size = m.long("size")
        val kind = m.str("kind")
        val age = nowMs() - ts
        val ok: Boolean
        synchronized(lock) {
            bumpCtr(m.long("ctr"))                  // its number counts even when the copy never comes
            // only what this machine would take: its kinds, and within what it accepts
            ok = m["get"] == true && cid.length == 16 && m.str("origin") == s.peerId && kind in OLDER_KINDS &&
                (kind != "files" || filesDir != null) && age >= 0 && age < OLDER_MAX * 1000 &&
                size > 0 && size <= receiveLimitMb() * MB && latest?.meta?.str("id") != cid
            if (ok) {
                val note = LinkedHashMap<String, Any?>()
                for (k in OLDER_KEYS) if (m.containsKey(k)) note[k] = m[k]
                olderFrom[s.peerId] = note
            } else olderFrom.remove(s.peerId)       // a newer copy there that can't be fetched: the one before it is gone
        }
        if (ok) log("older copy", src = s.kind, peer = s.peerId, size = size, kind = kind, note = "can be fetched with Get")
        ui.stateChanged()
    }

    /** For the shells: null, or the newest older copy another machine still holds and this one can fetch. Not while
     *  this machine has a copy made after it, and only while that machine is linked. */
    fun olderOffer(): OlderOffer? {
        val now = nowMs()
        val best = synchronized(lock) {
            val latTs = latest?.meta?.long("ts") ?: 0L
            olderFrom.entries.filter { it.value.long("ts") > latTs && now - it.value.long("ts") < OLDER_MAX * 1000 && sessions.containsKey(it.key) }
                .maxByOrNull { it.value.long("ts") }?.let { Pair(it.key, it.value) }
        } ?: return null
        val o = best.second
        return OlderOffer(o.str("id"), best.first, nameOf(best.first), o.str("kind"), o.long("size"), o.long("ts"),
            Math.max(0.0, (now - o.long("ts")) / 1000.0))
    }

    /** Get was pressed: ask the machine that holds the older copy for it. Returns what to tell the person. */
    fun getOlder(): String {
        val o = olderOffer() ?: return "That copy is no longer there."
        val ses = route(o.from)?.let { sessionFor(o.from, it) } ?: return "${o.name} isn't connected now."
        synchronized(lock) { olderAsked[o.id] = o.from }
        log("get", src = ses.kind, peer = o.from, size = o.size, kind = o.kind, note = "asked for an older copy")
        sendQuiet(ses, linkedMapOf("t" to "get", "id" to o.id))
        return "Getting it from ${o.name}\u2026"
    }

    /** A member's person pressed Get for this machine's older copy: send it, if it is still the newest copy here and
     *  under an hour old. Otherwise say it has gone. */
    private fun serveGet(s: Session, m: JObj) {
        val cid = m.str("id")
        val lat = latest?.takeIf {
            it.data.isNotEmpty() && it.meta.str("id") == cid && it.meta.str("origin") == myId &&
                nowMs() - it.meta.long("ts") < OLDER_MAX * 1000 && it.meta.str("kind") in OLDER_KINDS && !paused && enabled
        }
        val tooBig = lat != null && (lat.data.size > sendLimit() || (s.kind == "bluetooth" && (lat.data.size > LIMIT_BLUETOOTH ||
            (lat.meta.str("kind") == "files" && lat.data.size > Files.BLUETOOTH))))
        if (lat == null || tooBig) {
            log("get refused", src = s.kind, peer = s.peerId, note = if (lat == null) "that copy is no longer here" else "too big for this link")
            sendQuiet(s, linkedMapOf("t" to "older", "id" to cid, "gone" to true))
            return
        }
        val data = lat.data
        log("get", src = s.kind, peer = s.peerId, size = data.size.toLong(), kind = lat.meta.str("kind"), note = "sending an older copy that was asked for")
        try {
            val start = LinkedHashMap(lat.meta)
            start["t"] = "start"
            start["asked"] = true
            s.sendJson(start)
            val tid = C.unhex(cid)
            var i = 0
            while (i < data.size) {
                val n = Math.min(if (s.kind == "bluetooth") CHUNK_BLUETOOTH else CHUNK, data.size - i)
                s.sendChunk(tid, data, i, n)
                i += n
            }
            s.sendJson(linkedMapOf("t" to "end", "id" to cid))
            undDone(cid, s.peerId)                  // it has it now
        } catch (x: Exception) { }
    }

    /** A copy the person here asked for with Get: it goes on the clipboard whatever its age and place in the order
     *  (they chose it). It becomes this machine's newest copy; the order's number only ever goes up. */
    private fun applyAsked(asked: JObj, data: ByteArray, file: File?, path: String, peer: String): String {
        val meta = LinkedHashMap<String, Any?>(asked)
        meta.remove("asked")
        val size = meta.long("size")
        val key = Pair(meta.long("ctr"), meta.str("origin"))
        val sha = meta.str("sha256")
        val marks = copyMarks(meta, data)
        synchronized(lock) {
            olderAsked.remove(meta.str("id"))
            olderFrom.remove(peer)
            if (beatsApplied(meta)) applied = key
            also.clear()
            bumpCtr(key.first)
            latest = Latest(meta, data, Session.now(), null)
            latestMarks = marks
            undIn = null
            if (meta.str("origin") != myId) und = null
            val now = Session.now()
            wrote[sha] = now
            for (k in echoKeys(meta)) wrote[k] = now
        }
        synchronized(writeLock) {
            try {
                if (meta.str("kind") == "files") writeFilesCopy(meta, data, file)
                else if (file != null) clip.writeImageFile(file, meta.str("mime", "image/png"), nameOf(meta.str("origin"))) else write(meta, data)
            } catch (x: Throwable) { log("failed", peer = peer, note = "writing the clipboard: ${x.message}") }
        }
        lastCopy = linkedMapOf("what" to "received", "kind" to meta.str("kind"), "size" to size,
            "peer" to nameOf(meta.str("origin")), "at" to nowMs())
        if (file != null && meta.str("kind") == "files") file.delete()      // unpacked: not kept
        log("applied", src = path, peer = peer, size = size, sha = sha.take(12), ctr = key.first, kind = meta.str("kind"),
            note = "an older copy, fetched with Get")
        ui.stateChanged()
        return "applied"
    }

    // ---- copied files (PROTOCOL.md sections 9, 11 and 12) ------------------------------------------------
    /** Copied files and folders the person chose to send: [files] with their names relative to the copy, and every
     *  folder (parents first). A small copy goes at once; a bigger one is offered, and sent to a machine when it is
     *  pasted there. Returns what happened, in words for the person. */
    fun clipboardPaths(files: List<LocalFile>, dirs: List<String> = emptyList(), source: String = "this machine", note: String? = null): String {
        if (files.isEmpty() && dirs.isEmpty()) return "No files to send."
        if (filesDir == null) return "Files can't be sent from here."
        val total = files.sumOf { it.size }
        if (note != null) log("note", src = source, note = note)
        if (total <= Math.min(Files.EAGER, sendLimit()) && files.size <= Files.EAGER_COUNT) {
            val bundle = try { Files.pack(files, dirs, opener) } catch (x: Exception) {
                log("failed", src = source, note = "reading the files: ${x.message}")
                return "The files couldn't be read: ${x.message}"
            }
            return offer("files", bundle, linkedMapOf("count" to files.size.toLong(), "lines" to files.size.toLong()), source)
        }
        if (total > Files.OFFER_MAX || files.size > Files.OFFER_COUNT) {
            log("seen", src = source, size = total, note = "too much to copy: ${files.size} files, ${human(total)}")
            return "Too much to send: ${files.size} files, ${human(total)}. The most is ${Files.OFFER_COUNT} files and ${human(Files.OFFER_MAX)}."
        }
        val man = Files.manifest(files.map { FileEntry(it.rel, it.size, it.mtime) }, dirs)
        val said = offer("offer", man, linkedMapOf("count" to files.size.toLong(), "lines" to files.size.toLong(), "total" to total), source) { meta ->
            offers[meta.str("id")] = Offered(files, Session.now(), 0.0, total)
        }
        pruneOffers()
        return if (said.startsWith("Sending")) "${files.size} ${if (files.size == 1) "file" else "files"} (${human(total)}) ready to paste on your other machines." else said
    }

    /** One big picture, or several pictures, go as files (as on the desktops): "Picture.png" or "Picture 1.png"... */
    fun clipboardPictures(pics: List<Pair<ByteArray, String>>, source: String = "this machine"): String {
        val dir = copiedDir ?: return "Pictures over ${human(PICTURE_PUSH)} are sent as files, which can't be sent from here."
        val ok = pics.filter { it.first.isNotEmpty() && it.second in IMAGE_MIMES }
        if (ok.isEmpty()) return "That picture's format can't be sent."
        cleanCopied()
        val folder = File(dir, SimpleDateFormat("yyyyMMdd-HHmmss", Locale.US).format(Date()) + "-" + C.hex(C.randomBytes(3)))
        val files = ArrayList<LocalFile>()
        try {
            folder.mkdirs()
            for ((i, p) in ok.withIndex()) {
                val ext = when (p.second) { "image/jpeg" -> "jpg"; "image/gif" -> "gif"; else -> "png" }
                val f = File(folder, (if (ok.size == 1) "Picture" else "Picture ${i + 1}") + "." + ext)
                f.writeBytes(p.first)
                files.add(LocalFile(f.name, f.path, f.length(), f.lastModified()))
            }
        } catch (x: Exception) { return "The picture could not be kept to send: ${x.message}" }
        log("note", src = source, note = if (ok.size > 1) "${ok.size} pictures sent as files" else "picture sent as a file: over ${human(PICTURE_PUSH)}")
        return clipboardPaths(files, emptyList(), source)
    }

    /** A folder of this machine's own (in Copied) to keep shared items in while they are offered. */
    fun newCopiedFolder(): File? = copiedDir?.let {
        cleanCopied()
        File(it, SimpleDateFormat("yyyyMMdd-HHmmss", Locale.US).format(Date()) + "-" + C.hex(C.randomBytes(3))).also { f -> f.mkdirs() }
    }

    /** Removes what was kept to send longer ago than a day (offers last 15 minutes after their last progress). */
    fun cleanCopied(olderThan: Double = 86400.0) {
        val root = copiedDir ?: return
        val live = synchronized(lock) { offers.values.flatMap { o -> o.entries.map { it.path } } }
        for (d in root.listFiles() ?: return) {
            if ((System.currentTimeMillis() - d.lastModified()) / 1000.0 > olderThan && live.none { it.startsWith(d.path) }) d.deleteRecursively()
        }
    }

    /** A small copy of files arrived: unpacked into Received/<copy> under exact names, and put on the clipboard. */
    private fun writeFilesCopy(meta: JObj, data: ByteArray, file: File?) {
        val root = receivedDir ?: return
        val dest = File(root, meta.str("id").ifEmpty { C.hex(C.randomBytes(8)) })
        dest.deleteRecursively()
        dest.mkdirs()
        val got = try {
            (file?.inputStream() ?: data.inputStream()).use { Files.unpack(it, file?.length() ?: data.size.toLong(), dest) }
        } catch (x: Exception) { log("failed", peer = meta.str("origin"), note = "the files could not be written: ${x.message}"); null }
        if (got == null) { dest.deleteRecursively(); log("failed", peer = meta.str("origin"), note = "the files did not arrive whole"); return }
        if (got.second.isNotEmpty()) log("note", peer = meta.str("origin"), note = "kept in a .zip (names the disk refused): " + got.second.joinToString("; "))
        clip.writeFiles(got.first, dest, nameOf(meta.str("origin")))
    }

    /** Received files the keep time has run out on go (and at start). */
    private fun pruneReceived() {
        val root = receivedDir ?: return
        for (d in root.listFiles() ?: return) {
            if ((System.currentTimeMillis() - d.lastModified()) / 1000.0 > keepSeconds() + 5 && fetchingInto(d).not()) {
                try { clip.filesGone(d) } catch (x: Throwable) { }
                d.deleteRecursively()
            }
        }
    }

    private val fetching = ConcurrentHashMap.newKeySet<String>()
    private fun fetchingInto(d: File) = d.path in fetching

    // offers made here, kept on disk so they are still served after a restart
    private fun loadOffers() {
        val dir = filesDir ?: return
        try {
            val o = Json.obj(File(dir, "offers.json").readText())
            for ((k, v) in o) {
                @Suppress("UNCHECKED_CAST") val e = v as? JObj ?: continue
                val entries = e.list("entries").mapNotNull { x ->
                    val l = x as? List<*> ?: return@mapNotNull null
                    if (l.size < 4) null else LocalFile(l[0].toString(), l[1].toString(), (l[2] as Number).toLong(), (l[3] as Number).toLong())
                }
                offers[k] = Offered(entries, (e["at"] as? Number)?.toDouble() ?: 0.0, (e["last"] as? Number)?.toDouble() ?: 0.0, e.long("total"))
            }
        } catch (x: Exception) { }
        try {
            for (x in Json.obj("{\"r\":" + File(dir, "recent.json").readText() + "}").list("r")) {
                @Suppress("UNCHECKED_CAST") val e = x as? JObj ?: continue
                recent.add(Recent(e.str("rel"), e.long("size"), e.long("mtime"), e.str("path"), (e["at"] as? Number)?.toDouble() ?: 0.0))
            }
        } catch (x: Exception) { }
        pruneOffers()
    }

    private fun offerAlive(o: Offered) = Session.now() - Math.max(o.at, o.last) <= Files.OFFER_WINDOW

    private fun pruneOffers() {
        val dir = filesDir ?: return
        synchronized(lock) {
            offers.entries.removeAll { !offerAlive(it.value) }
            recent.removeAll { Session.now() - it.at > Files.OFFER_WINDOW || !File(it.path).exists() }
            saveSide(File(dir, "offers.json"), Json.write(offers.mapValues { (_, o) ->
                linkedMapOf("entries" to o.entries.map { listOf(it.rel, it.path, it.size, it.mtime) }, "at" to o.at, "last" to o.last, "total" to o.total) }))
            saveSide(File(dir, "recent.json"), Json.write(linkedMapOf("r" to recent.map {
                linkedMapOf("rel" to it.rel, "size" to it.size, "mtime" to it.mtime, "path" to it.path, "at" to it.at) })).let {
                it.substring(5, it.length - 1) })
        }
    }

    private fun saveSide(f: File, text: String) {
        try {
            f.parentFile?.mkdirs()
            val t = File(f.path + ".tmp")
            t.writeText(text)
            if (!t.renameTo(f)) { f.delete(); t.renameTo(f) }
        } catch (x: Exception) { }
    }

    private fun hashOf(input: InputStream?, n: Long): MessageDigest? {
        val h = MessageDigest.getInstance("SHA-256")
        if (n == 0L) return h
        val i = input ?: return null
        try {
            i.use {
                val b = ByteArray(1 shl 16)
                var left = n
                while (left > 0) {
                    val r = it.read(b, 0, Math.min(b.size.toLong(), left).toInt())
                    if (r < 0) return null
                    h.update(b, 0, r)
                    left -= r
                }
            }
        } catch (x: Exception) { return null }
        return h
    }

    private fun fileSha(f: File, n: Long): MessageDigest? = hashOf(if (f.exists()) f.inputStream() else null, n)

    /** A member pasted files this machine offered: send what it still needs, from where it stopped. Each file is
     *  checked against what was copied; a changed one is skipped, the rest still go. */
    private fun serveFetch(s: Session, m: JObj) {
        val oid = m.str("id")
        val fid = m.str("fid")
        if (fid.length != 16) return
        fun refuse(note: String) { sendQuiet(s, linkedMapOf("t" to "fcancel", "fid" to fid, "note" to note)); log("fetch refused", src = s.kind, peer = s.peerId, note = note) }
        val o = synchronized(lock) { offers[oid] }
        if (s.kind != "network") return refuse("files are only sent over the network")
        if (o == null || !offerAlive(o)) return refuse("that copy is no longer available")
        val entries = o.entries
        @Suppress("UNCHECKED_CAST") val needRaw = m["need"] as? List<Any?>
        val need: List<Triple<Int, Long, String?>> = needRaw?.mapNotNull { x ->
            val l = x as? List<*> ?: return@mapNotNull null
            if (l.size < 2) null else Triple((l[0] as? Number)?.toInt() ?: -1, (l[1] as? Number)?.toLong() ?: 0L, l.getOrNull(2) as? String)
        } ?: entries.indices.map { Triple(it, 0L, null) }
        o.last = Session.now()
        pruneOffers()
        val left = need.filter { it.first in entries.indices }.sumOf { entries[it.first].size - it.second }
        val tr = Transfer(fid, "send", linkedMapOf("kind" to "files", "size" to Math.max(0L, left), "count" to need.size.toLong()))
        val peer = Transfer.PeerState(s.kind, Math.max(0L, left))
        tr.peers[s.peerId] = peer
        serving[fid] = tr
        ui.transfer(tr)
        val tid = C.unhex(fid)
        var note: String? = null
        var skipped = 0
        var lastSave = Session.now()
        try {
            s.sendJson(linkedMapOf("t" to "fstart", "fid" to fid))
            for ((i, off, want) in need) {
                if (tr.cancelled) { note = "cancelled"; break }
                val e = entries.getOrNull(i) ?: continue
                try {
                    val st = opener.stat(e.path) ?: throw IOException("unreadable")
                    if (st.first != e.size || (st.second != e.mtime && st.second / 1000 != e.mtime / 1000) || off < 0 || off > e.size) throw IOException("changed")
                    val h = if (off > 0) hashOf(opener.open(e.path), off) else MessageDigest.getInstance("SHA-256")
                    if (h == null || (off > 0 && C.hex(h.copyAsClone().digest()) != want)) throw IOException("changed")
                    if (off == e.size && e.size > 0) { s.sendJson(linkedMapOf("t" to "fsame", "fid" to fid, "i" to i)); continue }
                    s.sendJson(linkedMapOf("t" to "ffile", "fid" to fid, "i" to i, "off" to off))
                    (opener.open(e.path) ?: throw IOException("unreadable")).use { input ->
                        var skip = off
                        while (skip > 0) { val k = input.skip(skip); if (k <= 0) throw IOException("changed"); skip -= k }
                        val buf = ByteArray(256 * 1024)
                        var at = off
                        while (at < e.size) {
                            if (tr.cancelled) break
                            val r = input.read(buf, 0, Math.min(buf.size.toLong(), e.size - at).toInt())
                            if (r <= 0) throw IOException("changed")
                            s.sendChunk(tid, buf, 0, r)
                            h.update(buf, 0, r)
                            at += r
                            peer.done += r
                            ui.transfer(tr)
                            if (Session.now() - lastSave > 60) { o.last = Session.now(); lastSave = o.last; pruneOffers() }
                        }
                    }
                    if (tr.cancelled) { note = "cancelled"; break }
                    s.sendJson(linkedMapOf("t" to "fdone", "fid" to fid, "i" to i, "sha256" to C.hex(h.digest())))
                } catch (x: IOException) {
                    if (x is java.net.SocketException || x.message?.contains("closed") == true) throw x
                    skipped++
                    s.sendJson(linkedMapOf("t" to "fskip", "fid" to fid, "i" to i,
                        "note" to if (x.message == "changed") "${e.rel} changed after it was copied" else "${e.rel} could not be read"))
                }
            }
            if (note != null) s.sendJson(linkedMapOf("t" to "fcancel", "fid" to fid, "note" to note))
            else s.sendJson(linkedMapOf("t" to "fend", "fid" to fid))
        } catch (x: Exception) { note = note ?: "could not send: ${x.message}" }
        o.last = Session.now()
        pruneOffers()
        serving.remove(fid)
        tr.finished = Session.now()
        tr.state = if (tr.cancelled) "cancelled" else if (note != null) "failed" else "done"
        peer.state = tr.state
        ui.transfer(tr)
        log(if (note == null) "files sent" else "files not sent", src = s.kind, peer = s.peerId, size = peer.done,
            note = listOfNotNull(note, if (skipped > 0) "$skipped skipped" else null).joinToString("; ").ifEmpty { null })
        if (note == null) lastCopy = linkedMapOf("what" to "sent", "kind" to "files", "size" to peer.done, "peer" to nameOf(s.peerId), "at" to nowMs())
        ui.stateChanged()
    }

    private fun MessageDigest.copyAsClone(): MessageDigest = this.clone() as MessageDigest

    private fun reuse(rel: String, size: Long, mtime: Long): Pair<String, Long>? = synchronized(lock) {
        recent.lastOrNull { it.rel == rel && it.size == size && it.mtime == mtime && File(it.path).exists() }?.let { Pair(it.path, Math.min(File(it.path).length(), size)) }
    }

    private fun remember(rel: String, size: Long, mtime: Long, path: String) = synchronized(lock) {
        recent.removeAll { it.path == path }
        recent.add(Recent(rel, size, mtime, path, Session.now()))
        while (recent.size > 5000) recent.removeAt(0)
    }

    /** Fetches offered files from the machine that copied them into the folder `dest` (made empty), under their exact
     *  names; anything the disk refuses goes into a .zip in its place. Interruptions are retried, resuming where they
     *  stopped, for up to 15 minutes without progress. Blocks until done. Returns (top-level files, null) or
     *  (null, why not). `cancel` set to true stops it. */
    fun fetchOffer(meta: JObj, manifest: ByteArray, dest: File, started: ((Transfer) -> Unit)? = null): Pair<List<File>?, String?> {
        val man = Files.parseManifest(manifest) ?: return Pair(null, "the list of files could not be read")
        val origin = meta.str("origin")
        val (files, dirs) = man
        val total = files.sumOf { it.size }
        val xid = C.hex(C.randomBytes(8))
        val tr = Transfer(xid, "recv", linkedMapOf("kind" to "files", "size" to total, "count" to files.size.toLong(), "origin" to origin, "ctr" to meta.long("ctr")))
        val peer = Transfer.PeerState("network", total)
        tr.peers[origin] = peer
        dest.mkdirs()
        fetching.add(dest.parentFile?.path ?: dest.path)
        fetching.add(dest.path)
        val pl = try { Placer(dest).also { p -> for (d in dirs) p.addDir(d) } } catch (x: IOException) { return Pair(null, "could not write the files: ${x.message}") }
        val job = Job(files, pl, tr, origin)
        var reused = 0L
        for ((i, f) in files.withIndex()) {
            val got = reuse(f.rel, f.size, f.mtime) ?: continue
            try { File(got.first).copyTo(pl.staging(i), overwrite = true); job.have[i] = got.second; reused += got.second } catch (x: Exception) { }
        }
        peer.done = job.have.sum()
        ui.transfer(tr)
        started?.invoke(tr)
        var note: String? = null
        var tries = 0
        while ("todo" in job.state) {
            if (tr.cancelled) { note = "cancelled here"; break }
            if (Session.now() - job.last > Files.OFFER_WINDOW) { note = "nothing arrived for ${(Files.OFFER_WINDOW / 60).toInt()} minutes"; break }
            val s = sessionFor(origin, "network")
            if (s == null) { Thread.sleep(1000); continue }
            val needed = files.indices.filter { job.state[it] == "todo" }.sumOf { files[it].size - job.have[it] }
            if (dest.usableSpace in 1 until needed + 64 * MB) {
                log("note", peer = origin, note = "paused: not enough room for ${human(needed)}")
                Thread.sleep(5000); continue
            }
            tries++
            val fid = C.hex(C.randomBytes(8))
            val need = ArrayList<List<Any?>>()
            for (i in files.indices) {
                if (job.state[i] != "todo") continue
                var sha: String? = null
                if (job.have[i] > 0) {
                    val h = fileSha(pl.staging(i), job.have[i])
                    if (h == null) job.have[i] = 0 else sha = C.hex(h.digest())
                }
                need.add(listOf(i.toLong(), job.have[i], sha))
            }
            val a = Attempt(s, job)
            attempts[fid] = a
            try {
                s.sendJson(linkedMapOf("t" to "fetch", "id" to meta.str("id"), "fid" to fid, "need" to need))
                while (!a.done.await(500, TimeUnit.MILLISECONDS)) {
                    if (tr.cancelled) { sendQuiet(s, linkedMapOf("t" to "fcancel", "fid" to fid)); break }
                    if (synchronized(lock) { sessions[origin]?.contains(s) } != true) { a.end = "connection lost"; break }
                    if (Session.now() - a.last > Files.FETCH_STALL) {
                        sendQuiet(s, linkedMapOf("t" to "fcancel", "fid" to fid))
                        a.end = "nothing arrived for ${Files.FETCH_STALL.toInt()} s"; break
                    }
                }
            } catch (x: Exception) { a.end = x.message ?: "failed" }
            attempts.remove(fid)
            synchronized(job) { a.cur?.second?.let { try { it.close() } catch (x: Exception) { } }; a.cur = null }
            val end = a.end
            if (end != null && end != "ok" && "todo" in job.state) {
                if ("no longer available" in end || "only sent over the network" in end) { note = end; break }
                log("fetch interrupted", peer = origin, note = end, size = total)
                Thread.sleep(1000)
            }
        }
        val failed = note != null
        val tops = pl.close(keepParts = failed)
        for (i in files.indices) {
            val f = files[i]
            val p = if (job.state[i] == "todo") pl.staging(i) else if (f.rel in pl.created) File(dest, f.rel) else null
            if (p != null && p.exists() && (job.state[i] == "done" || job.have[i] > 0)) remember(f.rel, f.size, f.mtime, p.path)
        }
        pruneOffers()
        fetching.remove(dest.path); fetching.remove(dest.parentFile?.path ?: dest.path)
        val done = files.indices.filter { job.state[it] == "done" }
        val ok = !failed && (done.isNotEmpty() || files.isEmpty())
        tr.finished = Session.now()
        tr.state = if (ok) "done" else if (tr.cancelled) "cancelled" else "failed"
        peer.state = tr.state
        ui.transfer(tr)
        val got = done.sumOf { files[it].size }
        val skipped = files.indices.filter { job.state[it] == "skip" }.map { "${files[it].rel}: ${job.notes[it]}" }
        log(if (ok) "files fetched" else "fetch failed", src = "network", peer = origin, size = got,
            note = listOfNotNull(note, if (reused > 0) "reused ${human(reused)}" else null, if (tries > 1) "$tries attempts" else null,
                skipped.joinToString("; ").ifEmpty { null },
                pl.zipped.joinToString("; ") { "${it.first} -> ${it.second.name}" }.ifEmpty { null }).joinToString("; ").ifEmpty { null })
        if (!ok) return Pair(null, note ?: "nothing arrived")
        lastCopy = linkedMapOf("what" to "received", "kind" to "files", "size" to got, "peer" to nameOf(origin), "at" to nowMs())
        ui.stateChanged()
        return Pair(tops, null)
    }

    /** Messages of a fetch attempt running here. */
    private fun fetchMsg(s: Session, t: String, m: JObj) {
        val a = attempts[m.str("fid")] ?: return
        if (a.s !== s) return
        val job = a.job
        a.last = Session.now()
        when (t) {
            "fend" -> { a.end = "ok"; a.done.countDown(); return }
            "fcancel" -> { a.end = m.str("note").ifEmpty { "cancelled on the other machine" }; a.done.countDown(); return }
            "fstart" -> return
        }
        val i = m.long("i", -1).toInt()
        if (i !in job.files.indices || job.state[i] != "todo") return
        val f = job.files[i]
        synchronized(job) {
            a.cur?.second?.let { try { it.close() } catch (x: Exception) { } }
            a.cur = null
            when (t) {
                "ffile" -> {
                    val off = m.long("off")
                    if (off != job.have[i]) {
                        if (off != 0L) { a.end = "out of step"; a.done.countDown(); return }
                        job.have[i] = 0
                    }
                    val h = if (off > 0) fileSha(job.pl.staging(i), off) ?: run { a.end = "out of step"; a.done.countDown(); return } else MessageDigest.getInstance("SHA-256")
                    val raf = java.io.RandomAccessFile(job.pl.staging(i), "rw")
                    raf.setLength(off)
                    raf.close()
                    a.cur = Triple(i, FileOutputStream(job.pl.staging(i), true), h)
                }
                "fdone", "fsame" -> {
                    var ok = job.have[i] == f.size
                    if (ok && f.size == 0L) job.pl.staging(i).createNewFile()
                    if (ok && t == "fdone") ok = fileSha(job.pl.staging(i), f.size)?.let { C.hex(it.digest()) == m.str("sha256") } == true
                    if (ok) {
                        job.state[i] = "done"
                        try { job.pl.addFile(f.rel, job.pl.staging(i), f.mtime) } catch (x: IOException) { job.state[i] = "skip"; job.notes[i] = "could not be written: ${x.message}" }
                    } else {
                        job.tries[i]++
                        job.have[i] = 0
                        if (job.tries[i] >= 2) { job.state[i] = "skip"; job.notes[i] = "did not arrive whole" }
                    }
                }
                "fskip" -> {
                    job.state[i] = "skip"; job.notes[i] = m.str("note").ifEmpty { "skipped" }
                    job.have[i] = 0
                    job.pl.staging(i).delete()
                }
            }
            job.last = Session.now()
        }
        job.tr.peers[job.origin]?.done = job.have.sum()
        ui.transfer(job.tr)
    }

    private fun fetchChunk(a: Attempt, buf: ByteArray, off: Int, len: Int) {
        val job = a.job
        synchronized(job) {
            val cur = a.cur ?: return
            val i = cur.first
            if (job.have[i] + len > job.files[i].size) { a.end = "more arrived than was offered"; a.done.countDown(); return }
            try { cur.second.write(buf, off, len) } catch (x: IOException) { a.end = "could not be written: ${x.message}"; a.done.countDown(); return }
            job.have[i] += len.toLong()
            a.last = Session.now(); job.last = a.last
        }
        job.tr.peers[job.origin]?.done = job.have.sum()
        ui.transfer(job.tr)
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
        // never the plain fingerprint: a short text could be guessed from it
        if (sha != null) line["sha"] = C.hex(C.hmac256(groupSecret() ?: "no group".toByteArray(), ("log:$sha").toByteArray(Charsets.UTF_8))).take(12)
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
        /** An unknown Bluetooth device gets this many tries, then this long (seconds) left alone. */
        const val UNKNOWN_TRIES = 3
        const val NUDGE_GAP = 10.0          // at most one nudge (reconnecting on use) in this many seconds
        const val NUDGE_QUIET = 3.0         // a link silent this long is asked whether it is still there
        const val NUDGE_ANSWER = 2.0        // how long its answer, and the network's, are waited for
        const val NUDGE_UNKNOWN_GAP = 120.0 // a resting unknown Bluetooth device gets one extra try this often
        const val UNKNOWN_REST = 600
        const val MY_OS = "android"
        const val MB = 1024L * 1024
        const val DEFAULT_LIMIT_MB = 128L                        // largest copy sent at once (December 2026: fixed, as on the desktops)
        const val RECEIVE_LIMIT_MB = 1024L                       // largest copy accepted, as the desktops (memory and room permitting)
        const val PICTURE_PUSH = 32L * 1024 * 1024               // December 2026: a bigger picture goes as a file, sent when pasted
        val LIMIT_CHOICES_MB = listOf(16L, 32L, 64L, 128L, 256L, 512L, 1024L)
        const val SPOOL_OVER = 4L * 1024 * 1024                  // pictures bigger than this arrive into a file
        const val SPEED_MAX = 16L * 1024 * 1024
        const val CATCH_UP = 120.0
        const val OLDER_MAX = 3600.0                             // December 2026: an older copy can be fetched by hand for an hour (section 9b)
        val OLDER_KINDS = setOf("text", "rich", "image", "files")
        val OLDER_KEYS = listOf("id", "ctr", "origin", "kind", "size", "ts", "chars", "words", "lines", "mime", "width", "height", "count")
        const val OLDER_HOLD = 4L * 1024 * 1024                  // a copy made here up to this size is kept for that hour
        val NOT_DELIVERED_HEALS = setOf("failed", "gone")       // reasons that can come right by themselves
        const val CHUNK = 32 * 1024
        const val CHUNK_BLUETOOTH = 2 * 1024                     // pieces of a copy over Bluetooth
        const val LIMIT_BLUETOOTH = 4L * 1024 * 1024             // the largest copy Bluetooth carries
        const val YIELD_SECONDS = 20.0                           // how long the other side is left to connect first
        const val KEEP_DEFAULT = 120L
        val KEEP_CHOICES = listOf(120L, 300L, 900L)
        const val INVITE_SECONDS = 120
        const val INVITE_TRIES = 5
        const val REPEAT_SECONDS = 30
        const val SAME_SECONDS = 120.0          // December 2026 (section 9a): the same copy again isn't written again this long
        const val BURST_RECV = 5
        const val BURST_RECV_SECS = 2.0
        const val BURST_HOLD = 1.0
        const val KEEPALIVE_AFTER = 10.0
        const val ONE_WAY_AFTER = 5.0
        const val DEAD_AFTER = 40.0
        const val STUCK_AFTER = 120.0
        val IMAGE_MIMES = listOf("image/png", "image/jpeg", "image/gif", "image/heic")       // HEIC since 0.5.4: sent as it is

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

        /** Text as it is compared: line endings alike, and none at the ends. */
        fun normText(t: String): String = t.replace("\r\n", "\n").replace("\r", "\n").trim('\n')

        /** December 2026 (PROTOCOL.md section 9a): the exact marks of a copy. Two copies with one in common are the
         *  same copy. (This version compares text and exact bytes; files only by their bytes.) */
        fun copyMarks(meta: JObj, data: ByteArray): Set<String> {
            val marks = LinkedHashSet<String>()
            marks.add("sha:" + meta.str("sha256"))
            val text = when (meta.str("kind")) {
                "text" -> String(data, Charsets.UTF_8)
                "rich" -> unpackRich(data)?.first
                else -> null
            }
            if (text != null) marks.add("txt:" + C.hex(C.sha256(normText(text).toByteArray(Charsets.UTF_8))))
            return marks
        }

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
