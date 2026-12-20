// ClipBridge for Android. Copyright 2026 Mac McAlpine and macsboost incorporated (https://macsboost.com).
// PolyForm Noncommercial License 1.0.0; see ../NOTICE.md.
package com.macsboost.clipbridge.core

import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

/** The Bluetooth link's framing (PROTOCOL.md section 3, Bluetooth), with no Android in it so it is tested on the
 *  build machine: a byte stream of frames cut into numbered pieces, the knock that opens a pipe, and the reply asked
 *  for on every 32nd piece a central writes. The radio itself is the app's part (its BleTransport).
 *  Mirrors clipbridge/linux/clipbridge/ble.py. */
object Ble {
    const val RX = "c1b0b001-7a3c-4c1b-9b1d-626f6f737462"     // write, and write without response: central to peripheral
    const val TX = "c1b0b002-7a3c-4c1b-9b1d-626f6f737462"     // notify: peripheral to central
    const val BARRIER = 32                                     // every 32nd piece a central writes asks for a reply
    /** Piece number 0, then the frame `00`: opens a pipe. */
    val KNOCK = byteArrayOf(0, 0, 0, 0, 1, 0)

    /** The bytes of a piece for this MTU, its number included. */
    fun pieceSize(mtu: Int) = Math.max(20, Math.min(mtu - 3, 500))

    fun frame(body: ByteArray) = C.u32be(body.size) + body
}

/** Frames out of a byte stream: `u32be length ‖ body`. */
class Deframer {
    private var buf = ByteArray(0)

    fun push(data: ByteArray): List<ByteArray> {
        buf = if (buf.isEmpty()) data else buf + data
        val out = ArrayList<ByteArray>()
        var at = 0
        while (buf.size - at >= 4) {
            val n = ((buf[at].toInt() and 0xff) shl 24) or ((buf[at + 1].toInt() and 0xff) shl 16) or
                ((buf[at + 2].toInt() and 0xff) shl 8) or (buf[at + 3].toInt() and 0xff)
            if (n < 0 || n > MAX_FRAME) throw ProtoError("frame too big")
            if (buf.size - at - 4 < n) break
            out.add(buf.copyOfRange(at + 4, at + 4 + n))
            at += 4 + n
        }
        if (at > 0) buf = buf.copyOfRange(at, buf.size)
        return out
    }
}

/** The 1-byte piece numbers on a Bluetooth link, so a missing piece is caught at once instead of stalling.
 *  `expect` null takes whatever number comes first. */
class BleSeq(expect: Int?) {
    private var out = 0
    private var exp: Int? = expect
    private var got = 0L

    @Synchronized fun tag(chunk: ByteArray): ByteArray {
        val b = byteArrayOf(out.toByte()) + chunk
        out = (out + 1) and 255
        return b
    }

    fun strip(data: ByteArray): ByteArray {
        if (data.isEmpty()) throw ProtoError("empty Bluetooth piece")
        val n = data[0].toInt() and 0xff
        val e = exp
        if (e != null && n != e) throw ProtoError("Bluetooth piece $e missing (got $n after $got B)")
        exp = (n + 1) and 255
        got += data.size - 1
        return data.copyOfRange(1, data.size)
    }
}

/** A pipe fed frame by frame from a callback, sending through a function that blocks until the frame is handed over. */
class QueuePipe(override val kind: String, private val out: (ByteArray) -> Unit, private val onClose: () -> Unit = {}) : Pipe() {
    private val q = LinkedBlockingQueue<ByteArray>()
    private val wl = Any()
    @Volatile var closed = false
        private set

    fun feed(frame: ByteArray) { if (!closed) q.put(frame) }

    override fun send(b: ByteArray) {
        synchronized(wl) {
            if (closed) throw PipeClosed("closed")
            try { out(b) } catch (x: PipeClosed) { throw x } catch (x: Exception) { throw PipeClosed(x.message ?: "send failed") }
        }
    }

    override fun recv(timeout: Double?): ByteArray {
        val f = if (timeout == null) q.take() else q.poll((timeout * 1000).toLong(), TimeUnit.MILLISECONDS) ?: throw PipeClosed("timeout")
        if (f === END) { q.put(END); throw PipeClosed("closed") }
        return f
    }

    override fun close() {
        synchronized(q) { if (closed) return; closed = true }
        q.put(END)
        try { onClose() } catch (x: Exception) { }
    }

    private companion object { val END = ByteArray(0) }
}

/** The central's end of a link: writes pieces to the peripheral's RX characteristic and takes its notifications.
 *  `write(piece, withReply)` blocks until the system has taken the piece (and, with a reply asked for, until the
 *  peripheral has answered); it throws when the link is gone. `fast` false writes every piece with a reply. */
class BleCentralLink(private val write: (ByteArray, Boolean) -> Unit, private val mtu: () -> Int, private val fast: Boolean = true,
                     private val log: (String) -> Unit = {}, onClose: () -> Unit = {}) {
    private val seq = BleSeq(0)
    private val de = Deframer()
    private var sent = 0
    val pipe = QueuePipe("bluetooth", ::sendFrame, onClose)

    private fun sendFrame(frame: ByteArray) {
        val data = Ble.frame(frame)
        var i = 0
        while (i < data.size) {
            val step = Ble.pieceSize(mtu()) - 1               // one byte of each piece is its number; the MTU can change
            val n = Math.min(step, data.size - i)
            sent += 1
            write(seq.tag(data.copyOfRange(i, i + n)), !fast || sent % Ble.BARRIER == 0)
            i += n
        }
    }

    /** Opens the pipe on the peripheral. Written on its own, before anything else. */
    fun knock() = pipe.send(byteArrayOf(0))

    /** A notification from the peripheral. */
    @Synchronized fun got(data: ByteArray) {
        try {
            for (f in de.push(seq.strip(data))) pipe.feed(f)
        } catch (x: Exception) {
            log("closing the link: ${x.message}")
            pipe.close()
        }
    }
}

/** The peripheral's end, for one central on one service: takes what the central writes and notifies it back.
 *  `notify(piece)` blocks until the system has taken the notification. `opened(pipe)` is called for each new pipe
 *  (a knock, or the first write after the last pipe ended). */
class BlePeripheralPort(private val notify: (ByteArray) -> Unit, private val mtu: () -> Int, private val opened: (QueuePipe) -> Unit,
                        private val log: (String) -> Unit = {}) {
    private var pipe: QueuePipe? = null
    private var de = Deframer()
    private var seq = BleSeq(null)
    private var knocked = false
    private var broken = false                 // the stream lost its place: nothing is taken until the next knock

    private fun sendFrame(s: BleSeq, frame: ByteArray) {
        val data = Ble.frame(frame)
        var i = 0
        while (i < data.size) {
            val step = Ble.pieceSize(mtu()) - 1
            val n = Math.min(step, data.size - i)
            notify(s.tag(data.copyOfRange(i, i + n)))
            i += n
        }
    }

    /** The central wrote to RX. */
    @Synchronized fun written(data: ByteArray) {
        // The knock opens a new pipe: leftovers from an earlier connection can't swallow the new one's frames.
        val knock = data.contentEquals(Ble.KNOCK)
        var old = pipe
        if (knock) broken = false
        if (broken) return
        if (knock && old != null) { old.close(); old = null }
        val p: QueuePipe = if (old == null || old.closed) {
            val s = BleSeq(if (knock) 1 else null)
            seq = s; de = Deframer(); knocked = knock
            val fresh = QueuePipe("bluetooth", { f -> sendFrame(s, f) })
            pipe = fresh
            log("connected as peripheral, piece size ${Ble.pieceSize(mtu())} bytes" + (if (knock) "" else ", no knock first"))
            opened(fresh)
            fresh
        } else old
        if (knock) return
        try {
            for (f in de.push(seq.strip(data))) {
                if (!knocked) {
                    knocked = true
                    if (f.size == 1 && f[0] == 0.toByte()) continue      // the central's opening knock
                }
                p.feed(f)
            }
        } catch (x: Exception) {
            // What follows could not be told apart into frames, so it is dropped rather than read as a new pipe.
            log("closing the link: ${x.message}")
            broken = true
            p.close()
        }
    }

    /** The central unsubscribed or disconnected. */
    @Synchronized fun gone() { pipe?.close(); pipe = null; broken = false }
}
