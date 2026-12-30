// ClipBridge for Android. Copyright 2026 Mac McAlpine and macsboost incorporated (https://macsboost.com).
// PolyForm Noncommercial License 1.0.0; see ../NOTICE.md.
package com.macsboost.clipbridge.core

/** Checks clipbridge/vectors/v1.json, the test messages every implementation must reproduce.
 *  The same checks, in the same order, as `check` in clipbridge/linux/clipbridge/vectors.py. */
object Vectors {
    class Result(val checked: List<String>, val failed: List<String>) {
        val ok get() = failed.isEmpty() && checked.isNotEmpty()
        override fun toString() =
            if (ok) "PASS vectors (${checked.size} checks)" else "FAIL vectors: " + failed.joinToString(", ")
    }

    /** Top-level entries of v1.json this check covers. An entry it does not know is a failure, so a vector added to
     *  the standard can't be skipped without anyone noticing. */
    private val KNOWN = setOf("version", "keys", "hkdf", "dh", "member_id", "tags", "invite", "aead", "sign", "session",
        "pairing", "pair_key", "sealed", "http", "summary", "hold", "hold_one")

    fun check(json: String): Result {
        val checked = ArrayList<String>()
        val bad = ArrayList<String>()
        fun eq(name: String, got: Any?, want: Any?) {
            checked.add(name)
            if (got != want) bad.add(name)
        }
        fun <T> tryOr(name: String, f: () -> T): T? = try { f() } catch (e: Exception) { checked.add(name); bad.add("$name (${e.javaClass.simpleName})"); null }
        val h = C::unhex
        try {
            val v = Json.obj(json)
            for (k in v.keys) if (k !in KNOWN) { checked.add("entry $k"); bad.add("entry $k is not checked") }
            eq("version", v.long("version"), 1L)
            val keys = v.obj("keys")!!
            val k = LinkedHashMap<String, C.Key>()
            for ((n, d) in keys) {
                @Suppress("UNCHECKED_CAST") val e = d as JObj
                val key = C.Key.of(h(e.str("priv")))
                k[n] = key
                eq("pub $n", C.hex(key.pub), e.str("pub"))
                eq("raw $n", C.hex(key.raw), e.str("priv"))
            }
            val hk = v.obj("hkdf")!!
            eq("hkdf", C.hex(C.hkdf(h(hk.str("ikm")), h(hk.str("salt")), h(hk.str("info")), hk.int("len"))), hk.str("out"))
            val dh = v.obj("dh")!!
            eq("dh", C.hex(k[dh.str("priv")]!!.dh(k[dh.str("pub")]!!.pub)), dh.str("out"))
            eq("dh other side", C.hex(k[dh.str("pub")]!!.dh(k[dh.str("priv")]!!.pub)), dh.str("out"))
            val idA = C.memberId(k["signA"]!!.pub, k["agreeA"]!!.pub)
            val idB = C.memberId(k["signB"]!!.pub, k["agreeB"]!!.pub)
            eq("member id A", idA, v.obj("member_id")!!.str("A"))
            eq("member id B", idB, v.obj("member_id")!!.str("B"))
            val t = v.obj("tags")!!
            val secret = h(t.str("group_secret"))
            eq("group tag", C.hex(C.groupTag(secret, t.long("window"))), t.str("group_tag"))
            eq("group ble uuid", C.groupBleUuid(secret, t.long("window")), t.str("group_ble_uuid"))
            val i = v.obj("invite")!!
            eq("code", C.normalizeCode(i.str("code_typed")), i.str("code"))
            val ik = C.inviteKey(i.str("code_typed"))
            eq("invite key", C.hex(ik), i.str("key"))
            eq("invite tag", C.hex(C.inviteTag(ik)), i.str("tag"))
            eq("invite ble uuid", C.inviteBleUuid(ik), i.str("ble_uuid"))
            // invite.relay_join_key belongs to the relay removed in 0.4.11; no reference implementation checks it and
            // the standard does not define it, so it is the one value in the file that is not reproduced here.
            val a = v.obj("aead")!!
            eq("aead seal", C.hex(C.seal(h(a.str("key")), a.long("counter"), h(a.str("plain")), h(a.str("aad")))), a.str("boxed"))
            eq("aead open", tryOr("aead open") { C.hex(C.open(h(a.str("key")), a.long("counter"), h(a.str("boxed")), h(a.str("aad")))) }, a.str("plain"))
            eq("aead rejects a changed tag", try {
                val b = h(a.str("boxed")); b[b.size - 1] = (b[b.size - 1].toInt() xor 1).toByte()
                C.open(h(a.str("key")), a.long("counter"), b, h(a.str("aad"))); false
            } catch (e: Exception) { true }, true)
            val s = v.obj("sign")!!
            val sk = k[s.str("key")]!!
            eq("verify", C.verify(sk.pub, h(s.str("msg")), h(s.str("sig"))), true)
            eq("verify rejects", C.verify(k["signB"]!!.pub, h(s.str("msg")), h(s.str("sig"))), false)
            eq("sign then verify", C.verify(sk.pub, h(s.str("msg")), sk.sign(h(s.str("msg")))), true)
            val se = v.obj("session")!!
            val nI = h(se.str("nI"))
            val nR = h(se.str("nR"))
            val eI = k["ephI"]!!
            val eR = k["ephR"]!!
            val th = C.sha256(C.ascii("CB1 session"), eI.pub, nI, eR.pub, nR)
            eq("session th", C.hex(th), se.str("th"))
            val sk2 = C.hkdf(eI.dh(eR.pub), secret, th, 64)
            eq("session kI", C.hex(sk2.copyOfRange(0, 32)), se.str("kI"))
            eq("session kR", C.hex(sk2.copyOfRange(32, 64)), se.str("kR"))
            eq("session auth I signed", C.hex(C.ascii("CB1 auth I") + th), se.str("auth_I_signed"))
            eq("session frame", C.hex(byteArrayOf(0x10) + C.seal(sk2.copyOfRange(0, 32), 1, h(se.str("frame_plain")))), se.str("frame"))
            eq("session frame plain", tryOr("session frame plain") {
                Json.write(Json.parse(String(h(se.str("frame_plain")), 1, h(se.str("frame_plain")).size - 1, Charsets.UTF_8)))
            }, "{\"t\":\"hello\",\"ctr\":3,\"origin\":\"\"}")
            val p = v.obj("pairing")!!
            val commit = C.sha256(eI.pub, nI)
            eq("pair commit", C.hex(commit), p.str("commit"))
            eq("pair proof", C.hex(C.hmac256(ik, C.ascii("CB1 pair"), commit)), p.str("proof"))
            val pth = C.sha256(C.ascii("CB1 pairing"), commit, eR.pub, nR, eI.pub, nI)
            eq("pair th", C.hex(pth), p.str("th"))
            val pk = C.hkdf(eI.dh(eR.pub), ik, pth, 64)
            eq("pair kJ", C.hex(pk.copyOfRange(0, 32)), p.str("kJ"))
            eq("pair kV", C.hex(pk.copyOfRange(32, 64)), p.str("kV"))
            eq("pair sas", C.sas(pth, k["signA"]!!.pub, k["signB"]!!.pub), p.str("sas"))
            // key pairing (section 6a, from 0.5.5): the same roles and keys, with both signing keys fixed before the number
            val pkv = v.obj("pair_key")!!
            val kc = Proto.keyCommit(eI.pub, nI, k["signA"]!!.pub)
            eq("pair key commit", C.hex(kc), pkv.str("commit"))
            eq("pair key proof", C.hex(C.hmac256(ik, C.ascii("CB1 key"), kc)), pkv.str("proof"))
            val kth = Proto.keyTh(h(pkv.str("sidJ")), h(pkv.str("sidV")), kc, eR.pub, nR, k["signB"]!!.pub, eI.pub, nI, k["signA"]!!.pub)
            eq("pair key th", C.hex(kth), pkv.str("th"))
            val kk = C.hkdf(eI.dh(eR.pub), ik, kth, 64)
            eq("pair key kJ", C.hex(kk.copyOfRange(0, 32)), pkv.str("kJ"))
            eq("pair key kV", C.hex(kk.copyOfRange(32, 64)), pkv.str("kV"))
            eq("pair key sas", C.sas(kth, k["signA"]!!.pub, k["signB"]!!.pub), pkv.str("sas"))
            eq("pair key signed", C.hex(C.ascii("CB1 key J") + kth) + C.hex(C.ascii("CB1 key V") + kth), pkv.str("signed_J") + pkv.str("signed_V"))
            val sl = v.obj("sealed")!!
            eq("seal_to", C.hex(C.sealTo(k["agreeA"]!!, idA, k["agreeB"]!!.pub, idB, h(sl.str("plain")), k[sl.str("eph")]!!)), sl.str("boxed"))
            eq("open_from", tryOr("open_from") { C.hex(C.openFrom(k["agreeB"]!!, idB, k["agreeA"]!!.pub, idA, h(sl.str("boxed")))) }, sl.str("plain"))
            val hp = v.obj("http")!!
            eq("http message", C.httpSigMessage(hp.str("method"), hp.str("path"), hp.long("time"), h(hp.str("body"))), hp.str("message"))
            val hv = v.obj("hold")!!
            val hkeys = hv.list("keys").map { (it as Number).toInt() }
            val pw = Hold.candidates(hkeys, hv.long("ms"))
            eq("hold pw0", String(pw[0], Charsets.UTF_8), hv.str("pw0"))
            eq("hold pw1", String(pw[1], Charsets.UTF_8), hv.str("pw1"))
            eq("hold keys count", hkeys.all { it in Hold.KEYS } && Hold.KEYS.size == 48 && Hold.LAYOUT.flatten().map { it.second }.toSet() == Hold.KEYS, true)
eq("hold number keys", Hold.NUMBERS.flatten().map { it.second } == (0x02..0x0B).toList() && Hold.KEYS.containsAll(Hold.NUMBERS.flatten().map { it.second }) &&
                Hold.NUMBERS.flatten().map { it.first } == Hold.LAYOUT[0].filter { it.second in 0x02..0x0B }.map { it.first }, true)
                        eq("hold mac keys", listOf(Hold.MAC_KEYS[0x03]?.toLong(), Hold.MAC_KEYS[0x26]?.toLong()), listOf(hv.long("mac_f"), hv.long("mac_j")))
            eq("hold gen", C.hex(Hold.toBytes(Hold.generator(pw[0]))), hv.str("gen"))
            val sj = Hold.Speke(pw[0], h(hv.str("privJ")))
            val sv = Hold.Speke(pw[0], h(hv.str("privV")))
            eq("hold pubJ", C.hex(sj.pub), hv.str("pubJ"))
            eq("hold pubV", C.hex(sv.pub), hv.str("pubV"))
            eq("hold z", C.hex(sj.shared(sv.pub)), hv.str("z"))
            eq("hold z other side", C.hex(sv.shared(sj.pub)), hv.str("z"))
            val hkey = Hold.key(h(hv.str("transcript")), 1, 0, h(hv.str("z")))
            eq("hold key", C.hex(hkey), hv.str("key"))
            eq("hold tags", C.hex(Hold.tag(hkey, "V")) + C.hex(Hold.tag(hkey, "J")), hv.str("tagV") + hv.str("tagJ"))
            eq("hold invite key", C.hex(Hold.inviteKey(hkey)), hv.str("invite_key"))
            val h1 = v.obj("hold_one")!!
            val p1 = Hold.candidates(listOf(h1.long("key").toInt()), h1.long("ms"))
            eq("hold one pw0", String(p1[0], Charsets.UTF_8), h1.str("pw0"))
            eq("hold one pw1", String(p1[1], Charsets.UTF_8), h1.str("pw1"))
            eq("hold one gen", C.hex(Hold.toBytes(Hold.generator(p1[0]))), h1.str("gen"))
            eq("hold presence", Hold.presenceUuid(1, h(hv.str("sidB"))), hv.str("presence"))
            eq("hold pair", Hold.pairUuid(h(hv.str("sidA")), h(hv.str("sidB"))), hv.str("pair"))
            eq("hold pair either order", Hold.pairUuid(h(hv.str("sidB")), h(hv.str("sidA"))), hv.str("pair"))
            val sm = v.obj("summary")!!
            val got = C.textSummary(sm.str("text"))
            eq("summary", listOf(got["chars"], got["words"], got["lines"]), listOf(sm.long("chars"), sm.long("words"), sm.long("lines")))
        } catch (e: Exception) {
            bad.add("stopped: $e")
        }
        return Result(checked, bad)
    }
}
