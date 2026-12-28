// ClipBridge for Android. Copyright 2026 Mac McAlpine and macsboost incorporated (https://macsboost.com).
// PolyForm Noncommercial License 1.0.0; see ../NOTICE.md.
package com.macsboost.clipbridge.core

import java.math.BigInteger
import java.security.MessageDigest

/** Pairing by holding a key (PROTOCOL.md section 6a, spec/PAIRING.md section 1): the same key pressed and let go together
 *  on both machines. Which key and how long make a short secret, checked with SPEKE so it never travels. Any number of
 *  machines may be on their pairing screens (0.5.3): only those that press together count, and exactly one must fit.
 *  Mirrors clipbridge/linux/clipbridge/hold.py. */
object Hold {
    // RFC 3526 group 14: the 2048-bit MODP prime (a safe prime).
    val P = BigInteger(
        "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DD" +
            "EF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7ED" +
            "EE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3DC2007CB8A163BF0598DA48361C55D39A69163FA8FD24CF5F" +
            "83655D23DCA3AD961C62F356208552BB9ED529077096966D670C354E4ABC9804F1746C08CA18217C32905E462E36CE3B" +
            "E39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9DE2BCBF6955817183995497CEA956AE515D2261898FA0510" +
            "15728E5A8AACAA68FFFFFFFFFFFFFFFF", 16)
    const val SIZE = 256                  // bytes in a group element
    private val TWO = BigInteger.valueOf(2)

    /** The keys that count, by physical position: PC scan codes, set 1 (Linux evdev numbers are the same). */
    val KEYS: Set<Int> = ((0x02..0x0D) + (0x10..0x1B) + (0x1E..0x29) + (0x2B..0x35) + listOf(0x39)).toSet()
    const val BIN_MS = 300                // hold time is compared in steps of this size
    const val MIN_MS = 500                // shorter holds don't count
    const val PEER_TRIES = 5              // wrong attempts one other machine gets, then this pairing screen ignores it
    const val TRIES = 20                  // wrong attempts in all, whoever made them (a machine can pretend to be new ones)
    const val TOGETHER_MS = 500.0         // the two keys must have gone down this close together
    const val GATHER_SECS = 2.5           // after letting go: how long machines that let go too are listened for
    const val LATER_SECS = 1.5            // how long a caller is kept waiting for our own key to come up
    const val CROWD = 32                  // most machines called for one press
    const val IDLE_SECS = 300.0           // a pairing screen with nothing pressed closes after this
    const val READY_SECS = 5.0            // a machine counts as on its pairing screen this long after its last beacon
    const val WAIT_SECS = 4.0             // how long each side waits for the other after letting go
    const val CONFIRM_SECS = 120.0        // how long each person has to say the two numbers match (one-key pairing)
    const val BLE_EXTRA = 8.0             // more when the other machine was only seen over Bluetooth

    /** The keyboard a touch screen draws: rows of (label printed on a US keyboard, scan code). 48 keys. */
    val LAYOUT: List<List<Pair<String, Int>>> = listOf(
        "`1234567890-=".map { it.toString() }.zip(listOf(0x29) + (0x02..0x0D)),
        "QWERTYUIOP[]\\".map { it.toString() }.zip((0x10..0x1B) + listOf(0x2B)),
        "ASDFGHJKL;'".map { it.toString() }.zip((0x1E..0x28).toList()),
        "ZXCVBNM,./".map { it.toString() }.zip((0x2C..0x35).toList()),
        listOf("space" to 0x39))

    /** What a phone draws instead: the ten number keys, big enough for a finger. They are ten of the 48 (the top
     *  row of a computer keyboard, not its numeric keypad), so nothing changes for the other machine. */
    val NUMBERS: List<List<Pair<String, Int>>> = listOf(
        "12345".map { it.toString() }.zip((0x02..0x06).toList()),
        "67890".map { it.toString() }.zip((0x07..0x0B).toList()))

    /** Mac virtual key codes (kVK_ANSI_*) to the scan codes above. Android has no use for it beyond the vectors. */
    val MAC_KEYS: Map<Int, Int> = mapOf(
        0x00 to 0x1E, 0x01 to 0x1F, 0x02 to 0x20, 0x03 to 0x21, 0x04 to 0x23, 0x05 to 0x22, 0x06 to 0x2C, 0x07 to 0x2D,
        0x08 to 0x2E, 0x09 to 0x2F, 0x0B to 0x30, 0x0C to 0x10, 0x0D to 0x11, 0x0E to 0x12, 0x0F to 0x13, 0x10 to 0x15,
        0x11 to 0x14, 0x12 to 0x02, 0x13 to 0x03, 0x14 to 0x04, 0x15 to 0x05, 0x16 to 0x07, 0x17 to 0x06, 0x18 to 0x0D,
        0x19 to 0x0A, 0x1A to 0x08, 0x1B to 0x0C, 0x1C to 0x09, 0x1D to 0x0B, 0x1E to 0x1B, 0x1F to 0x18, 0x20 to 0x16,
        0x21 to 0x1A, 0x22 to 0x17, 0x23 to 0x19, 0x25 to 0x26, 0x26 to 0x24, 0x27 to 0x28, 0x28 to 0x25, 0x29 to 0x27,
        0x2A to 0x2B, 0x2B to 0x33, 0x2C to 0x35, 0x2D to 0x31, 0x2E to 0x32, 0x2F to 0x34, 0x31 to 0x39, 0x32 to 0x29)

    /** The two secrets a hold could stand for: its own step of hold time first, then the nearer neighbouring step. */
    fun candidates(keys: Collection<Int>, durMs: Long): List<ByteArray> {
        val ks = keys.sorted()                                        // one key, or two; one and two never share a secret
        val step = durMs / BIN_MS
        val near = if (durMs % BIN_MS < BIN_MS / 2) step - 1 else step + 1
        if (ks.size == 1) return listOf(step, near).map { C.ascii(String.format("CB1 hold one|%02x|%d", ks[0], it)) }
        return listOf(step, near).map { C.ascii(String.format("CB1 hold 1|%02x+%02x|%d", ks[0], ks[1], it)) }
    }

    fun generator(pw: ByteArray): BigInteger {
        val md = MessageDigest.getInstance("SHA-512")
        var bytes = ByteArray(0)
        for (i in 0 until 5) {
            md.update(C.ascii("CB1 speke")); md.update(byteArrayOf(i.toByte())); md.update(pw)
            bytes += md.digest()
        }
        val g = BigInteger(1, bytes).mod(P).modPow(TWO, P)
        require(g >= TWO) { "bad generator" }
        return g
    }

    fun toBytes(n: BigInteger) = C.fixed(n, SIZE)

    /** One side of one SPEKE exchange for one candidate secret. */
    class Speke(pw: ByteArray, priv: ByteArray? = null) {
        private val a = BigInteger(1, priv ?: C.randomBytes(32)).setBit(0)
        val pub: ByteArray = toBytes(generator(pw).modPow(a, P))

        fun shared(other: ByteArray): ByteArray {
            val y = BigInteger(1, other)
            require(other.size == SIZE && y >= TWO && y <= P.subtract(TWO)) { "bad public value" }
            val z = y.modPow(a, P)
            require(z >= TWO) { "bad shared value" }
            return toBytes(z)
        }
    }

    /** i: the joiner's candidate, j: the inviter's. */
    fun key(transcript: ByteArray, i: Int, j: Int, z: ByteArray) =
        C.sha256(C.ascii("CB1 hold"), transcript, byteArrayOf(i.toByte(), j.toByte()), z)

    fun tag(k: ByteArray, who: String) = C.hmac256(k, C.ascii("CB1 hold $who")).copyOf(16)

    fun inviteKey(k: ByteArray) = C.hkdf(k, ByteArray(0), C.ascii("CB1 hold invite"), 32)

    /** What the two sides of a match say the rest with: the joiner's key, then the inviter's. */
    fun togetherKeys(k: ByteArray): Pair<ByteArray, ByteArray> {
        val b = C.hkdf(k, ByteArray(0), C.ascii("CB1 hold together"), 64)
        return Pair(b.copyOf(32), b.copyOfRange(32, 64))
    }

    /** Watches key presses on the pairing screen. A key down starts a hold; a second key makes it a two-key hold, which the
     *  engine refuses (0.5.3). The first of them to go up ends it. A third key spoils it until every key is up again. Times are in milliseconds, from a monotonic clock. */
    class Tracker {
        private val down = HashSet<Int>()
        private var keys: Set<Int>? = null
        private var start: Long? = null
        private var spoiled = false

        val held: Set<Int> get() = down

        fun keyDown(code: Int, tMs: Long) {
            if (code in down) return                                  // auto-repeat
            down.add(code)
            if (down.size <= 2 && !spoiled) { keys = HashSet(down); start = tMs }
            else if (down.size > 2) { spoiled = true; start = null }
        }

        /** Returns (keys, ms) when a hold ends. */
        fun keyUp(code: Int, tMs: Long): Pair<List<Int>, Long>? {
            var got: Pair<List<Int>, Long>? = null
            val s = start
            val k = keys
            if (s != null && !spoiled && k != null && code in k) {
                got = Pair(k.sorted(), tMs - s)
                start = null; spoiled = true                          // one hold per press
            }
            down.remove(code)
            if (down.isEmpty()) { keys = null; start = null; spoiled = false }
            return got
        }

        fun reset() { down.clear(); keys = null; start = null; spoiled = false }
    }

    val BLE_PREFIX: ByteArray = C.sha256(C.ascii("CB1 hold ble")).copyOf(8)

    // The radar: how far out a machine sits. Ping on a log scale (1 ms near the middle, 300 ms at the edge), or
    // Bluetooth signal strength (-35 dBm near the middle, -95 dBm at the edge).
    fun radiusForPing(ms: Double) = 0.18 + 0.77 * (Math.log10(Math.max(1.0, ms)) / Math.log10(300.0)).coerceIn(0.0, 1.0)
    fun radiusForRssi(dbm: Double) = 0.18 + 0.77 * ((-dbm - 35) / 60).coerceIn(0.0, 1.0)

    fun presenceUuid(flag: Int, sid: ByteArray) = C.uuidStr(BLE_PREFIX + byteArrayOf(flag.toByte()) + sid)

    /** (in a group with others, screen id) from a Bluetooth service id, or null when it is not a pairing screen's. */
    fun parsePresence(uuid: String): Pair<Int, ByteArray>? {
        val b = try { C.unhex(uuid.replace("-", "")) } catch (x: Exception) { return null }
        if (b.size != 16 || !b.copyOf(8).contentEquals(BLE_PREFIX) || b[8].toInt() !in 0..1) return null
        return Pair(b[8].toInt(), b.copyOfRange(9, 16))
    }

    fun compare(a: ByteArray, b: ByteArray): Int {                    // as Python compares bytes
        for (i in 0 until minOf(a.size, b.size)) {
            val d = (a[i].toInt() and 0xff) - (b[i].toInt() and 0xff)
            if (d != 0) return d
        }
        return a.size - b.size
    }

    fun pairUuid(sidA: ByteArray, sidB: ByteArray): String {
        val (lo, hi) = if (compare(sidA, sidB) <= 0) Pair(sidA, sidB) else Pair(sidB, sidA)
        return C.uuidStr(C.sha256(C.ascii("CB1 hold pair"), lo, hi).copyOf(16))
    }
}
