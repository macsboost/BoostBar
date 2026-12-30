// ClipBridge for Android. Copyright 2026 Mac McAlpine and macsboost incorporated (https://macsboost.com).
// PolyForm Noncommercial License 1.0.0; see ../NOTICE.md.
package com.macsboost.clipbridge.core

import java.io.DataInputStream
import java.io.IOException
import java.io.OutputStream
import java.net.InetSocketAddress
import java.net.Socket
import java.net.SocketTimeoutException

/** Handshakes and the encrypted session, as blocking calls over a Pipe (an ordered message pipe).
 *  Mirrors clipbridge/linux/clipbridge/proto.py. PROTOCOL.md sections 4, 5 and 6. */
class PipeClosed(msg: String) : Exception(msg)
class ProtoError(msg: String) : Exception(msg)

const val MAX_FRAME = 1 shl 20
const val HS_TIMEOUT = 15.0

abstract class Pipe {
    abstract val kind: String
    open val peerIp: String? get() = null
    @Volatile var peerId: String? = null          // set once a member session is up, for the transport
    @Volatile var pairing = false                 // a pairing attempt (it has its own limit on wrong tries)
    @Volatile var older = false                   // key pairing failed here because the other machine has an older version
    @Volatile var remoteListen: Pair<String, Int>? = null
    abstract fun send(b: ByteArray)
    /** The next frame. `timeout` in seconds; null waits for ever. */
    abstract fun recv(timeout: Double?): ByteArray
    abstract fun close()
    /** A frame failed part-way through being sent: nothing more may be sent, and the connection ends. */
    open fun sendFailed() = close()
}

class TcpPipe(private val s: Socket) : Pipe() {
    override val kind = "network"
    override val peerIp: String? = try { s.inetAddress?.hostAddress } catch (e: Exception) { null }
    private val out: OutputStream
    private val inp: DataInputStream
    private val wl = Any()

    init {
        s.tcpNoDelay = true
        s.keepAlive = true
        out = s.getOutputStream()
        inp = DataInputStream(s.getInputStream())
    }

    override fun send(b: ByteArray) {
        try {
            synchronized(wl) {
                out.write(C.u32be(b.size) + b)
                out.flush()
            }
        } catch (e: IOException) {
            throw PipeClosed(e.message ?: "send failed")
        }
    }

    override fun recv(timeout: Double?): ByteArray {
        try {
            s.soTimeout = if (timeout == null) 0 else Math.max(1, (timeout * 1000).toInt())
            val n = inp.readInt()
            if (n < 0 || n > MAX_FRAME) throw PipeClosed("frame too big")
            val buf = ByteArray(n)
            inp.readFully(buf)
            return buf
        } catch (e: SocketTimeoutException) {
            throw PipeClosed("timeout")
        } catch (e: IOException) {
            throw PipeClosed(e.message ?: "eof")
        }
    }

    override fun close() {
        try { s.close() } catch (e: Exception) { }
    }

    /** The sending side is shut at once. What the other end sent before it closed is still read (a member that
     *  removes this one sends the new member list and then closes, and that list must not be lost because a ping of
     *  ours failed at that moment); the connection is closed a moment later if the reader has not ended it by then. */
    override fun sendFailed() {
        try { s.shutdownOutput() } catch (e: Exception) { }
        Thread {
            try { Thread.sleep(2000) } catch (e: InterruptedException) { }
            close()
        }.apply { isDaemon = true; name = "cb-close" }.start()
    }

    companion object {
        fun connect(ip: String, port: Int, timeoutSecs: Double): TcpPipe? = try {
            val s = Socket()
            s.connect(InetSocketAddress(ip, port), (timeoutSecs * 1000).toInt())
            TcpPipe(s)
        } catch (e: Exception) { null }
    }
}

/** A pipe with one frame pushed back onto the front. */
class ReplayPipe(private val p: Pipe, first: ByteArray) : Pipe() {
    private var first: ByteArray? = first
    override val kind get() = p.kind
    override val peerIp get() = p.peerIp
    override fun send(b: ByteArray) = p.send(b)
    override fun recv(timeout: Double?): ByteArray {
        first?.let { first = null; return it }
        return p.recv(timeout)
    }
    override fun close() = p.close()
    override fun sendFailed() = p.sendFailed()
}

/** An authenticated, encrypted connection to one member. */
class Session(val pipe: Pipe, val peerId: String, private val kSend: ByteArray, private val kRecv: ByteArray,
              val initiator: Boolean) {
    private var ns = 1L
    private var nr = 1L
    private val wl = Any()
    private val copies = HashSet<String>()
    @Volatile private var failed = false
    @Volatile var sentBytes = 0L
    @Volatile var recvBytes = 0L
    @Volatile var lastRecv = now()
    @Volatile var lastPing = now()
    @Volatile var pingDone = 0.0
    @Volatile var rttMs: Double? = null
    @Volatile var remoteListen: Pair<String, Int>? = null
    val kind get() = pipe.kind

    /** True the first time a copy is started on this connection, false after. */
    fun claimCopy(id: String) = synchronized(copies) { copies.add(id) }

    fun sendJson(obj: Map<String, Any?>) = sendPlain(byteArrayOf('J'.code.toByte()) + Json.write(obj).toByteArray(Charsets.UTF_8))

    fun sendChunk(tid: ByteArray, data: ByteArray, off: Int = 0, len: Int = data.size) {
        val plain = ByteArray(9 + len)
        plain[0] = 'C'.code.toByte()
        System.arraycopy(tid, 0, plain, 1, 8)
        System.arraycopy(data, off, plain, 9, len)
        sendPlain(plain)
    }

    private fun sendPlain(plain: ByteArray) {
        synchronized(wl) {
            if (failed) throw PipeClosed("closed")
            val n = ns++
            val f = byteArrayOf(0x10) + C.seal(kSend, n, plain)
            try {
                pipe.send(f)
            } catch (e: Exception) {
                // Part of the frame may be on the wire: the stream can't be trusted any more, so nothing more is sent
                // and the connection ends.
                failed = true
                pipe.sendFailed()
                throw e
            }
            sentBytes += f.size
        }
    }

    /** Returns a control message (a map) or a piece of a copy (transfer id, data). */
    fun recv(timeout: Double?): Any {
        val f = pipe.recv(timeout)
        lastRecv = now()
        recvBytes += f.size
        if (f.isEmpty() || f[0] != 0x10.toByte()) throw ProtoError("unexpected frame")
        val plain = try { C.open(kRecv, nr, f.copyOfRange(1, f.size)) } catch (e: Exception) { throw ProtoError("bad seal") }
        nr++
        if (plain.isNotEmpty() && plain[0] == 'J'.code.toByte())
            return try { Json.obj(String(plain, 1, plain.size - 1, Charsets.UTF_8)) } catch (e: Exception) { throw ProtoError("bad payload") }
        if (plain.size >= 9 && plain[0] == 'C'.code.toByte())
            return Chunk(plain.copyOfRange(1, 9), plain, 9)
        throw ProtoError("bad payload")
    }

    fun close() = pipe.close()

    class Chunk(val tid: ByteArray, val buf: ByteArray, val off: Int) { val len get() = buf.size - off }

    companion object { fun now() = System.currentTimeMillis() / 1000.0 }
}

object Proto {
    /** Why key pairing ends with a version before 0.5.5 (PROTOCOL.md section 6a). */
    const val OLDER = "the other machine has an older version"

    // December 2026: the number in key pairing (section 6a). The 6-digit number is made from the two signing keys. Here
    // both are fixed before the joiner opens its commitment (its own is inside the commitment, the inviter's comes in
    // 4D), so neither side can choose a key afterwards to make the number come out as it likes.
    fun keyCommit(ePub: ByteArray, n: ByteArray, signPub: ByteArray): ByteArray = C.sha256(C.ascii("CB1 key commit"), ePub, n, signPub)

    fun keyTh(sidJ: ByteArray, sidV: ByteArray, commit: ByteArray, eV: ByteArray, nV: ByteArray, spV: ByteArray,
              eJ: ByteArray, nJ: ByteArray, spJ: ByteArray): ByteArray =
        C.sha256(C.ascii("CB1 pairing key"), sidJ, sidV, commit, eV, nV, spV, eJ, nJ, spJ)

    fun expect(pipe: Pipe, typ: Int, length: Int? = null, timeout: Double = HS_TIMEOUT): ByteArray {
        val f = pipe.recv(timeout)
        if (f.isEmpty() || f[0] != typ.toByte() || (length != null && f.size != 1 + length))
            throw ProtoError("expected frame 0x" + Integer.toHexString(typ))
        return f.copyOfRange(1, f.size)
    }

    /** `lookup(memberId)` returns that member's signing key, or null if it is not a current member. */
    fun sessionHandshake(pipe: Pipe, initiator: Boolean, meId: String, sign: C.Key, groupSecret: ByteArray,
                         lookup: (String) -> ByteArray?): Session {
        val e = C.Key.generate()
        val n = C.randomBytes(16)
        val eI: ByteArray; val nI: ByteArray; val eR: ByteArray; val nR: ByteArray
        val peerE: ByteArray
        if (initiator) {
            pipe.send(byteArrayOf(0x01) + e.pub + n)
            val r = expect(pipe, 0x02, 81)
            eI = e.pub; nI = n; eR = r.copyOfRange(0, 65); nR = r.copyOfRange(65, 81); peerE = eR
        } else {
            val r = expect(pipe, 0x01, 81)
            pipe.send(byteArrayOf(0x02) + e.pub + n)
            eI = r.copyOfRange(0, 65); nI = r.copyOfRange(65, 81); eR = e.pub; nR = n; peerE = eI
        }
        val th = C.sha256(C.ascii("CB1 session"), eI, nI, eR, nR)
        val k = try { C.hkdf(e.dh(peerE), groupSecret, th, 64) } catch (x: Exception) { throw ProtoError("bad key") }
        val kI = k.copyOfRange(0, 32)
        val kR = k.copyOfRange(32, 64)
        val mine = if (initiator) "CB1 auth I" else "CB1 auth R"
        val theirs = if (initiator) "CB1 auth R" else "CB1 auth I"
        val kSend = if (initiator) kI else kR
        val kRecv = if (initiator) kR else kI
        val auth = Json.write(linkedMapOf("id" to meId, "sig" to C.b64(sign.sign(C.ascii(mine) + th))))
        pipe.send(byteArrayOf(0x03) + C.seal(kSend, 0, auth.toByteArray(Charsets.UTF_8)))
        val boxed = expect(pipe, 0x03)
        val pid: String
        val sig: ByteArray
        try {
            val peer = Json.obj(String(C.open(kRecv, 0, boxed), Charsets.UTF_8))
            pid = peer.str("id")
            sig = C.unb64(peer.str("sig"))
        } catch (x: Exception) {
            throw ProtoError("not a member of this group")
        }
        val pub = lookup(pid)
        if (pub == null || pid == meId || !C.verify(pub, C.ascii(theirs) + th, sig))
            throw ProtoError("not a member of this group")
        return Session(pipe, pid, kSend, kRecv, initiator)
    }

    /** Validates a member entry received during pairing and returns it without the signature. */
    fun checkEntry(e: JObj, signed: ByteArray): MutableMap<String, Any?> {
        val ok = try {
            val sp = C.unb64(e.str("sign_pub"))
            val ap = C.unb64(e.str("agree_pub"))
            sp.size == 65 && ap.size == 65 && e.str("id") == C.memberId(sp, ap) && C.verify(sp, signed, C.unb64(e.str("sig")))
        } catch (x: Exception) { false }
        if (!ok) throw ProtoError("bad identity")
        return linkedMapOf("id" to e.str("id"), "sign_pub" to e.str("sign_pub"), "agree_pub" to e.str("agree_pub"),
            "name" to e.str("name").take(64), "platform" to e.str("platform").take(16), "added" to e.long("added"))
    }
}

/** Joiner side. Call start(), show `sas`, then finish(), which blocks until the inviter approves. */
open class PairingJoiner(protected val pipe: Pipe, protected val ikey: ByteArray, protected val me: JObj, protected val sign: C.Key) {
    var sas: String? = null
    var peer: MutableMap<String, Any?>? = null
    protected lateinit var kV: ByteArray

    open fun start(): String {
        val e = C.Key.generate()
        val n = C.randomBytes(16)
        val commit = C.sha256(e.pub, n)
        pipe.send(byteArrayOf(0x21) + commit + C.hmac256(ikey, C.ascii("CB1 pair"), commit))
        val r = Proto.expect(pipe, 0x22, 81)
        val eV = r.copyOfRange(0, 65)
        val nV = r.copyOfRange(65, 81)
        pipe.send(byteArrayOf(0x23) + e.pub + n)
        val th = C.sha256(C.ascii("CB1 pairing"), commit, eV, nV, e.pub, n)
        val k = C.hkdf(e.dh(eV), ikey, th, 64)
        val kJ = k.copyOfRange(0, 32)
        kV = k.copyOfRange(32, 64)
        val mine = LinkedHashMap(me)
        mine["sig"] = C.b64(sign.sign(C.ascii("CB1 pair J") + th))
        pipe.send(byteArrayOf(0x24) + C.seal(kJ, 0, Json.write(mine).toByteArray(Charsets.UTF_8)))
        val theirs = Json.obj(String(C.open(kV, 0, Proto.expect(pipe, 0x24)), Charsets.UTF_8))
        val p = Proto.checkEntry(theirs, C.ascii("CB1 pair V") + th)
        peer = p
        return C.sas(th, C.unb64(me.str("sign_pub")), C.unb64(p.str("sign_pub"))).also { sas = it }
    }

    open fun finish(timeout: Double = 180.0): MutableMap<String, Any?> {
        val f = pipe.recv(timeout)
        if (f.isEmpty() || f[0] != 0x25.toByte()) throw ProtoError("declined")
        val bundle = Json.obj(String(C.open(kV, 1, f.copyOfRange(1, f.size)), Charsets.UTF_8))
        pipe.send(byteArrayOf(0x27))
        return bundle
    }
}

/** Inviter side. Call start() (throws on a wrong code), show `sas` and `peer`, then approve(bundle) or decline(). */
open class PairingInviter(protected val pipe: Pipe, protected val ikey: ByteArray, protected val me: JObj, protected val sign: C.Key) {
    var sas: String? = null
    var peer: MutableMap<String, Any?>? = null
    protected lateinit var kV: ByteArray

    open fun start(): String {
        val r = Proto.expect(pipe, 0x21, 64)
        val commit = r.copyOfRange(0, 32)
        val proof = r.copyOfRange(32, 64)
        if (!C.same(proof, C.hmac256(ikey, C.ascii("CB1 pair"), commit))) throw ProtoError("wrong code")
        val e = C.Key.generate()
        val n = C.randomBytes(16)
        pipe.send(byteArrayOf(0x22) + e.pub + n)
        val r2 = Proto.expect(pipe, 0x23, 81)
        val eJ = r2.copyOfRange(0, 65)
        val nJ = r2.copyOfRange(65, 81)
        if (!C.same(C.sha256(eJ, nJ), commit)) throw ProtoError("commit mismatch")
        val th = C.sha256(C.ascii("CB1 pairing"), commit, e.pub, n, eJ, nJ)
        val k = C.hkdf(e.dh(eJ), ikey, th, 64)
        val kJ = k.copyOfRange(0, 32)
        kV = k.copyOfRange(32, 64)
        val theirs = Json.obj(String(C.open(kJ, 0, Proto.expect(pipe, 0x24)), Charsets.UTF_8))
        val p = Proto.checkEntry(theirs, C.ascii("CB1 pair J") + th)
        peer = p
        val mine = LinkedHashMap(me)
        mine["sig"] = C.b64(sign.sign(C.ascii("CB1 pair V") + th))
        pipe.send(byteArrayOf(0x24) + C.seal(kV, 0, Json.write(mine).toByteArray(Charsets.UTF_8)))
        return C.sas(th, C.unb64(p.str("sign_pub")), C.unb64(me.str("sign_pub"))).also { sas = it }
    }

    /** Send the group. True once the joiner says it has it (in one-key pairing, only after its person confirms). */
    open fun approve(bundle: Map<String, Any?>, timeout: Double = 10.0): Boolean {
        pipe.send(byteArrayOf(0x25) + C.seal(kV, 1, Json.write(bundle).toByteArray(Charsets.UTF_8)))
        return try { Proto.expect(pipe, 0x27, 0, timeout); true } catch (e: Exception) { false }
    }

    fun decline() {
        try { pipe.send(byteArrayOf(0x26)) } catch (e: Exception) { }
    }
}

/** Joiner side after the key check (PROTOCOL.md section 6a, from 0.5.5). Call start(), show `sas`, then finish(), which
 *  blocks until the inviter approves. Nothing of the code exchange above is used: both methods are replaced. */
class KeyJoiner(pipe: Pipe, ikey: ByteArray, private val sidJ: ByteArray, private val sidV: ByteArray, me: JObj, sign: C.Key) :
    PairingJoiner(pipe, ikey, me, sign) {
    private lateinit var kJ: ByteArray

    override fun start(): String {
        val e = C.Key.generate()
        val n = C.randomBytes(16)
        val spJ = C.unb64(me.str("sign_pub"))
        val commit = Proto.keyCommit(e.pub, n, spJ)
        pipe.send(byteArrayOf(0x4F) + commit + C.hmac256(ikey, C.ascii("CB1 key"), commit))
        // a version that expects the earlier exchange hangs up here
        val r = try { Proto.expect(pipe, 0x4D, 65 + 16 + 65) } catch (x: Exception) { throw ProtoError(Proto.OLDER) }
        val eV = r.copyOfRange(0, 65)
        val nV = r.copyOfRange(65, 81)
        val spV = r.copyOfRange(81, 146)
        pipe.send(byteArrayOf(0x4E) + e.pub + n + spJ)
        val th = Proto.keyTh(sidJ, sidV, commit, eV, nV, spV, e.pub, n, spJ)
        val k = C.hkdf(e.dh(eV), ikey, th, 64)
        kJ = k.copyOfRange(0, 32)
        kV = k.copyOfRange(32, 64)
        val mine = LinkedHashMap(me)
        mine["sig"] = C.b64(sign.sign(C.ascii("CB1 key J") + th))
        pipe.send(byteArrayOf(0x24) + C.seal(kJ, 0, Json.write(mine).toByteArray(Charsets.UTF_8)))
        val theirs = Json.obj(String(C.open(kV, 0, Proto.expect(pipe, 0x24)), Charsets.UTF_8))
        val p = Proto.checkEntry(theirs, C.ascii("CB1 key V") + th)
        if (!C.same(C.unb64(p.str("sign_pub")), spV)) throw ProtoError("not the identity it showed first")
        peer = p
        return C.sas(th, spJ, spV).also { sas = it }
    }

    override fun finish(timeout: Double): MutableMap<String, Any?> {
        val f = pipe.recv(timeout)
        if (f.isEmpty() || f[0] != 0x25.toByte()) throw ProtoError("declined")
        val bundle = Json.obj(String(C.open(kV, 1, f.copyOfRange(1, f.size)), Charsets.UTF_8))
        pipe.send(byteArrayOf(0x27) + C.seal(kJ, 1, ByteArray(0)))      // sealed: only the joiner itself can say "received"
        return bundle
    }
}

/** Inviter side after the key check (section 6a, from 0.5.5). start(), show `sas` and `peer`, then approve(bundle) or
 *  decline(). */
class KeyInviter(pipe: Pipe, ikey: ByteArray, private val sidJ: ByteArray, private val sidV: ByteArray, me: JObj, sign: C.Key) :
    PairingInviter(pipe, ikey, me, sign) {
    private lateinit var kJ: ByteArray

    override fun start(): String {
        val f = pipe.recv(HS_TIMEOUT)
        if (f.isNotEmpty() && f[0] == 0x21.toByte()) throw ProtoError(Proto.OLDER)
        if (f.isEmpty() || f[0] != 0x4F.toByte() || f.size != 65) throw ProtoError("expected frame 0x4f")
        val commit = f.copyOfRange(1, 33)
        val proof = f.copyOfRange(33, 65)
        if (!C.same(proof, C.hmac256(ikey, C.ascii("CB1 key"), commit))) throw ProtoError("wrong key")
        val e = C.Key.generate()
        val n = C.randomBytes(16)
        val spV = C.unb64(me.str("sign_pub"))
        pipe.send(byteArrayOf(0x4D) + e.pub + n + spV)
        val r = Proto.expect(pipe, 0x4E, 65 + 16 + 65)
        val eJ = r.copyOfRange(0, 65)
        val nJ = r.copyOfRange(65, 81)
        val spJ = r.copyOfRange(81, 146)
        if (!C.same(Proto.keyCommit(eJ, nJ, spJ), commit)) throw ProtoError("commit mismatch")
        val th = Proto.keyTh(sidJ, sidV, commit, e.pub, n, spV, eJ, nJ, spJ)
        val k = C.hkdf(e.dh(eJ), ikey, th, 64)
        kJ = k.copyOfRange(0, 32)
        kV = k.copyOfRange(32, 64)
        val theirs = Json.obj(String(C.open(kJ, 0, Proto.expect(pipe, 0x24)), Charsets.UTF_8))
        val p = Proto.checkEntry(theirs, C.ascii("CB1 key J") + th)
        if (!C.same(C.unb64(p.str("sign_pub")), spJ)) throw ProtoError("not the identity it committed to")
        peer = p
        val mine = LinkedHashMap(me)
        mine["sig"] = C.b64(sign.sign(C.ascii("CB1 key V") + th))
        pipe.send(byteArrayOf(0x24) + C.seal(kV, 0, Json.write(mine).toByteArray(Charsets.UTF_8)))
        return C.sas(th, spJ, spV).also { sas = it }
    }

    /** As in section 6, but only a 27 sealed with the joiner's key counts. */
    override fun approve(bundle: Map<String, Any?>, timeout: Double): Boolean {
        pipe.send(byteArrayOf(0x25) + C.seal(kV, 1, Json.write(bundle).toByteArray(Charsets.UTF_8)))
        return try {
            val f = pipe.recv(timeout)
            f.isNotEmpty() && f[0] == 0x27.toByte() && C.open(kJ, 1, f.copyOfRange(1, f.size)).isEmpty()
        } catch (e: Exception) { false }
    }
}
