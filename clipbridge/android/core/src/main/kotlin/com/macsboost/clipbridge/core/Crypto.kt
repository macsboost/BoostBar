// ClipBridge for Android. Copyright 2026 Mac McAlpine and macsboost incorporated (https://macsboost.com).
// PolyForm Noncommercial License 1.0.0; see ../NOTICE.md.
package com.macsboost.clipbridge.core

import java.math.BigInteger
import java.security.AlgorithmParameters
import java.security.KeyFactory
import java.security.KeyPairGenerator
import java.security.MessageDigest
import java.security.SecureRandom
import java.security.Signature
import java.security.interfaces.ECPrivateKey
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import java.security.spec.ECParameterSpec
import java.security.spec.ECPoint
import java.security.spec.ECPrivateKeySpec
import java.security.spec.ECPublicKeySpec
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.KeyAgreement
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/** ClipBridge protocol v1 primitives (PROTOCOL.md section 1). Mirrors clipbridge/linux/clipbridge/crypto.py
 *  function for function, and must reproduce clipbridge/vectors/v1.json. */
object C {
    const val CODE_ALPHABET = "ABCDEFGHJKMNPQRSTVWXYZ23456789"   // no I L O U 0 1
    const val TAG_WINDOW = 300L
    val random = SecureRandom()

    fun randomBytes(n: Int) = ByteArray(n).also { random.nextBytes(it) }

    fun sha256(vararg parts: ByteArray): ByteArray {
        val d = MessageDigest.getInstance("SHA-256")
        for (p in parts) d.update(p)
        return d.digest()
    }

    fun hmac256(key: ByteArray, vararg parts: ByteArray): ByteArray {
        val m = Mac.getInstance("HmacSHA256")
        // An empty key is allowed by HMAC but not by SecretKeySpec; a key of zeros gives the same result.
        m.init(SecretKeySpec(if (key.isEmpty()) ByteArray(1) else key, "HmacSHA256"))
        for (p in parts) m.update(p)
        return m.doFinal()
    }

    fun hkdf(ikm: ByteArray, salt: ByteArray, info: ByteArray, length: Int): ByteArray {
        val prk = hmac256(if (salt.isEmpty()) ByteArray(32) else salt, ikm)
        var out = ByteArray(0)
        var t = ByteArray(0)
        var i = 1
        while (out.size < length) {
            t = hmac256(prk, t, info, byteArrayOf(i.toByte()))
            out += t
            i++
        }
        return out.copyOf(length)
    }

    fun b64(b: ByteArray): String = Base64.getEncoder().encodeToString(b)
    fun unb64(s: String): ByteArray = Base64.getDecoder().decode(s)

    private const val HEX = "0123456789abcdef"
    fun hex(b: ByteArray): String {
        val sb = StringBuilder(b.size * 2)
        for (x in b) { sb.append(HEX[(x.toInt() shr 4) and 15]); sb.append(HEX[x.toInt() and 15]) }
        return sb.toString()
    }

    fun unhex(s: String): ByteArray {
        require(s.length % 2 == 0) { "odd hex" }
        return ByteArray(s.length / 2) {
            val hi = Character.digit(s[2 * it], 16)
            val lo = Character.digit(s[2 * it + 1], 16)
            require(hi >= 0 && lo >= 0) { "bad hex" }
            ((hi shl 4) or lo).toByte()
        }
    }

    fun u64be(n: Long) = ByteArray(8) { (n ushr (8 * (7 - it))).toByte() }
    fun u32be(n: Int) = ByteArray(4) { (n ushr (8 * (3 - it))).toByte() }
    fun u16be(n: Int) = byteArrayOf((n ushr 8).toByte(), n.toByte())
    fun ascii(s: String) = s.toByteArray(Charsets.UTF_8)

    fun same(a: ByteArray, b: ByteArray) = MessageDigest.isEqual(a, b)     // constant time

    // ---- P-256 ---------------------------------------------------------------------------------------------
    val curve: ECParameterSpec by lazy {
        AlgorithmParameters.getInstance("EC").run {
            init(ECGenParameterSpec("secp256r1"))
            getParameterSpec(ECParameterSpec::class.java)
        }
    }
    private val fieldP = BigInteger("ffffffff00000001000000000000000000000000ffffffffffffffffffffffff", 16)
    private val curveB = BigInteger("5ac635d8aa3a93e7b3ebbd55769886bc651d06b0cc53b0f63bce3c3e27d2604b", 16)
    private val three = BigInteger.valueOf(3)

    fun fixed(n: BigInteger, size: Int): ByteArray {
        val b = n.toByteArray()
        return when {
            b.size == size -> b
            b.size > size -> b.copyOfRange(b.size - size, b.size)       // a leading zero for the sign
            else -> ByteArray(size - b.size) + b
        }
    }

    fun pos(b: ByteArray) = BigInteger(1, b)

    /** A point from its 65-byte uncompressed form, checked to be on the curve. */
    fun point(pub: ByteArray): ECPoint {
        require(pub.size == 65 && pub[0] == 4.toByte()) { "not an uncompressed P-256 point" }
        val x = pos(pub.copyOfRange(1, 33))
        val y = pos(pub.copyOfRange(33, 65))
        require(x < fieldP && y < fieldP) { "point out of range" }
        val rhs = x.pow(3).subtract(three.multiply(x)).add(curveB).mod(fieldP)
        require(y.multiply(y).mod(fieldP) == rhs) { "point not on the curve" }
        return ECPoint(x, y)
    }

    fun publicKey(pub: ByteArray): ECPublicKey =
        KeyFactory.getInstance("EC").generatePublic(ECPublicKeySpec(point(pub), curve)) as ECPublicKey

    private fun encodePoint(p: ECPoint) = byteArrayOf(4) + fixed(p.affineX, 32) + fixed(p.affineY, 32)

    // The public point of a private scalar, for keys given as raw bytes (the test vectors, a restored key).
    // Plain double-and-add: it runs on this machine's own key only, never on anything a peer sends.
    private fun addPoints(p: Pair<BigInteger, BigInteger>?, q: Pair<BigInteger, BigInteger>?): Pair<BigInteger, BigInteger>? {
        if (p == null) return q
        if (q == null) return p
        val (x1, y1) = p
        val (x2, y2) = q
        val l = if (x1 == x2) {
            if (y1.add(y2).mod(fieldP).signum() == 0) return null
            three.multiply(x1).multiply(x1).subtract(three).multiply(y1.shiftLeft(1).modInverse(fieldP)).mod(fieldP)
        } else y2.subtract(y1).multiply(x2.subtract(x1).mod(fieldP).modInverse(fieldP)).mod(fieldP)
        val x3 = l.multiply(l).subtract(x1).subtract(x2).mod(fieldP)
        return Pair(x3, l.multiply(x1.subtract(x3)).subtract(y1).mod(fieldP))
    }

    private fun basePointTimes(k: BigInteger): ECPoint {
        var r: Pair<BigInteger, BigInteger>? = null
        var q: Pair<BigInteger, BigInteger>? = Pair(curve.generator.affineX, curve.generator.affineY)
        for (i in 0 until k.bitLength()) {
            if (k.testBit(i)) r = addPoints(r, q)
            q = addPoints(q, q)
        }
        val p = r ?: throw IllegalArgumentException("bad private key")
        return ECPoint(p.first, p.second)
    }

    /** A P-256 private key. The same class serves signing and agreement keys. */
    class Key private constructor(private val priv: ECPrivateKey, val pub: ByteArray) {
        val raw: ByteArray get() = fixed(priv.s, 32)

        /** SHA-256 of the shared X coordinate. */
        fun dh(peerPub: ByteArray): ByteArray {
            val ka = KeyAgreement.getInstance("ECDH")
            ka.init(priv)
            ka.doPhase(publicKey(peerPub), true)
            return sha256(fixed(pos(ka.generateSecret()), 32))
        }

        /** ECDSA with SHA-256, as raw r ‖ s. */
        fun sign(msg: ByteArray): ByteArray {
            val s = Signature.getInstance("SHA256withECDSA")
            s.initSign(priv)
            s.update(msg)
            return derToRaw(s.sign())
        }

        companion object {
            fun generate(): Key {
                val g = KeyPairGenerator.getInstance("EC")
                g.initialize(ECGenParameterSpec("secp256r1"), random)
                val kp = g.generateKeyPair()
                return Key(kp.private as ECPrivateKey, encodePoint((kp.public as ECPublicKey).w))
            }

            /** From the 32-byte private value; `pub`, when known, saves working it out again. */
            fun of(raw: ByteArray, pub: ByteArray? = null): Key {
                val s = pos(raw)
                require(s.signum() > 0 && s < curve.order) { "bad private key" }
                val priv = KeyFactory.getInstance("EC").generatePrivate(ECPrivateKeySpec(s, curve)) as ECPrivateKey
                return Key(priv, pub ?: encodePoint(basePointTimes(s)))
            }
        }
    }

    fun verify(pub: ByteArray, msg: ByteArray, sig: ByteArray): Boolean = try {
        if (sig.size != 64) false
        else {
            val v = Signature.getInstance("SHA256withECDSA")
            v.initVerify(publicKey(pub))
            v.update(msg)
            v.verify(rawToDer(sig))
        }
    } catch (e: Exception) { false }

    private fun derInt(n: BigInteger): ByteArray {
        val b = n.toByteArray()                              // minimal two's complement: already DER
        return byteArrayOf(2, b.size.toByte()) + b
    }

    private fun rawToDer(sig: ByteArray): ByteArray {
        val body = derInt(pos(sig.copyOfRange(0, 32))) + derInt(pos(sig.copyOfRange(32, 64)))
        return byteArrayOf(0x30, body.size.toByte()) + body  // at most 70 bytes, so one length byte
    }

    private fun derToRaw(der: ByteArray): ByteArray {
        var i = 0
        fun len(): Int {
            var n = der[i++].toInt() and 0xff
            if (n and 0x80 != 0) {
                var k = n and 0x7f
                n = 0
                while (k-- > 0) n = (n shl 8) or (der[i++].toInt() and 0xff)
            }
            return n
        }
        fun int(): BigInteger {
            require(der[i++] == 2.toByte()) { "bad signature" }
            val n = len()
            val v = BigInteger(1, der.copyOfRange(i, i + n))
            i += n
            return v
        }
        require(der[i++] == 0x30.toByte()) { "bad signature" }
        len()
        val r = int()
        val s = int()
        return fixed(r, 32) + fixed(s, 32)
    }

    // ---- sealing -------------------------------------------------------------------------------------------
    fun nonce(counter: Long) = ByteArray(4) + u64be(counter)

    fun seal(key: ByteArray, counter: Long, plain: ByteArray, aad: ByteArray = ByteArray(0)): ByteArray {
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.ENCRYPT_MODE, SecretKeySpec(key, "AES"), GCMParameterSpec(128, nonce(counter)))
        if (aad.isNotEmpty()) c.updateAAD(aad)
        return c.doFinal(plain)
    }

    fun open(key: ByteArray, counter: Long, boxed: ByteArray, aad: ByteArray = ByteArray(0)): ByteArray {
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.DECRYPT_MODE, SecretKeySpec(key, "AES"), GCMParameterSpec(128, nonce(counter)))
        if (aad.isNotEmpty()) c.updateAAD(aad)
        return c.doFinal(boxed)
    }

    // ---- identity, tags, codes -----------------------------------------------------------------------------
    fun memberId(signPub: ByteArray, agreePub: ByteArray) = hex(sha256(signPub, agreePub).copyOf(16))

    fun window(unixSeconds: Long) = unixSeconds / TAG_WINDOW

    fun groupTag(groupSecret: ByteArray, w: Long) = hmac256(groupSecret, ascii("CB1 tag"), u64be(w)).copyOf(8)

    /** Bluetooth service id for a group. Version 1 always uses w = 0 (the id does not rotate). */
    fun groupBleUuid(groupSecret: ByteArray, w: Long = 0) =
        uuidStr(hmac256(groupSecret, ascii("CB1 ble"), u64be(w)).copyOf(16))

    fun normalizeCode(code: String) = code.uppercase().filter { it in CODE_ALPHABET }

    fun newCode() = String(CharArray(8) { CODE_ALPHABET[random.nextInt(CODE_ALPHABET.length)] })

    fun inviteKey(code: String) = hkdf(ascii(normalizeCode(code)), ascii("CB1 invite"), ByteArray(0), 32)

    fun inviteTag(ikey: ByteArray) = hmac256(ikey, ascii("tag")).copyOf(8)

    fun inviteBleUuid(ikey: ByteArray) = uuidStr(hmac256(ikey, ascii("ble")).copyOf(16))

    fun uuidStr(b: ByteArray): String {
        val h = hex(b)
        return "${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-${h.substring(16, 20)}-${h.substring(20, 32)}"
    }

    fun sas(th: ByteArray, signPubJoiner: ByteArray, signPubInviter: ByteArray): String {
        val d = sha256(ascii("CB1 sas"), th, signPubJoiner, signPubInviter)
        val n = ((d[0].toLong() and 0xff) shl 24) or ((d[1].toLong() and 0xff) shl 16) or
            ((d[2].toLong() and 0xff) shl 8) or (d[3].toLong() and 0xff)
        return String.format("%06d", n % 1000000)
    }

    // Sealed messages (type 0x31) are no longer used by the protocol; they stay for the test vectors.
    fun sealTo(senderAgree: Key, senderId: String, recipAgreePub: ByteArray, recipId: String, plain: ByteArray,
               eph: Key = Key.generate()): ByteArray {
        val ids = unhex(senderId) + unhex(recipId)
        val key = hkdf(eph.dh(recipAgreePub) + senderAgree.dh(recipAgreePub), ascii("CB1 seal"), ids, 32)
        return byteArrayOf(0x31) + eph.pub + seal(key, 0, plain, ids)
    }

    fun openFrom(recipAgree: Key, recipId: String, senderAgreePub: ByteArray, senderId: String, boxed: ByteArray): ByteArray {
        require(boxed.size >= 1 + 65 + 16 && boxed[0] == 0x31.toByte()) { "not a sealed message" }
        val ephPub = boxed.copyOfRange(1, 66)
        val ids = unhex(senderId) + unhex(recipId)
        val key = hkdf(recipAgree.dh(ephPub) + recipAgree.dh(senderAgreePub), ascii("CB1 seal"), ids, 32)
        return open(key, 0, boxed.copyOfRange(66, boxed.size), ids)
    }

    fun httpSigMessage(method: String, path: String, timeS: Long, body: ByteArray) =
        "CB1 http\n${method.uppercase()}\n$path\n$timeS\n${hex(sha256(body))}"

    private fun isSpace(cp: Int) = Character.isWhitespace(cp) || Character.isSpaceChar(cp)

    /** Counts shown with a copy. Characters are code points; words split on whitespace; lines = newlines + 1. */
    fun textSummary(text: String): Map<String, Any?> {
        var words = 0
        var inWord = false
        var lines = 0
        var i = 0
        while (i < text.length) {
            val cp = text.codePointAt(i)
            i += Character.charCount(cp)
            if (cp == '\n'.code) lines++
            if (isSpace(cp)) inWord = false else if (!inWord) { inWord = true; words++ }
        }
        return linkedMapOf("chars" to text.codePointCount(0, text.length).toLong(), "words" to words.toLong(),
            "lines" to (if (text.isEmpty()) 0L else lines + 1L))
    }
}
