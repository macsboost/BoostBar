// BoostBar for Android. Copyright (c) 2026 Mac McAlpine / MacsBoost. MIT License (see the LICENSE file at the top).
package com.macsboost.boostbar.lights

// Lights in step across machines (docs/lights-sync.md). Nothing here knows about Android or about ClipBridge: the
// app hands it messages and a clock, so all of it is tested on the build machine. The Mac (LightsSync.swift) and
// Windows (LightsSync.cs) do the same sums and must get the same numbers.

/** The sums every platform shares. All 64-bit arithmetic wraps. */
object SyncMath {
    const val BULBS = 96
    const val STEPS = 30L                 // steps a second
    const val SLOT_MS = 126_000L          // one full Show: 7 patterns of 18 seconds
    const val DT = 1.0 / 30
    const val LEAD_MS = 300L              // a change takes effect this far ahead, so every machine switches together

    /** splitmix64. */
    fun mix(x: Long): Long {
        var z = x + 0x9E3779B97F4A7C15UL.toLong()
        z = (z xor (z ushr 30)) * 0xBF58476D1CE4E5B9UL.toLong()
        z = (z xor (z ushr 27)) * 0x94D049BB133111EBUL.toLong()
        return z xor (z ushr 31)
    }

    /** The group's seed: FNV-1a (64-bit) of the ClipBridge group id's UTF-8 bytes. Never sent. */
    fun groupSeed(groupId: String): Long {
        var h = 0xCBF29CE484222325UL.toLong()
        for (b in groupId.toByteArray(Charsets.UTF_8)) { h = h xor (b.toLong() and 0xFF); h *= 0x100000001B3L }
        return h
    }

    /** The engine's seed for one slot of one set of settings (never even). */
    fun slotSeed(groupSeed: Long, slot: Long, n: Long): Long = mix(mix(mix(groupSeed) xor slot) xor n) or 1L
}

/** The settings the machines share. Speed and intensity are whole percents (10...100) so every platform holds the
 *  same number. */
class LightSettings(
    var n: Long = 0,                 // the change number; the newest wins, then the larger machine id
    var by: String = "",
    var on: Boolean = true,
    var pattern: Int = 0,            // LightPattern, by position
    var palette: Int = 0,            // LightPalette, by position
    var speed: Int = 50,
    var intensity: Int = 70,
    var at: Long = 0                 // when it takes effect, in milliseconds of group time
) {
    fun newerThan(o: LightSettings) = n > o.n || (n == o.n && by > o.by)
    fun same(o: LightSettings) = on == o.on && pattern == o.pattern && palette == o.palette && speed == o.speed && intensity == o.intensity
    fun copy() = LightSettings(n, by, on, pattern, palette, speed, intensity, at)
    fun toMap(): Map<String, Any?> = linkedMapOf("k" to "set", "n" to n, "by" to by, "on" to on, "pattern" to pattern,
        "palette" to palette, "speed" to speed, "intensity" to intensity, "at" to at)

    companion object {
        private fun num(v: Any?): Long? = when (v) { is Number -> v.toLong(); is String -> v.toLongOrNull(); else -> null }
        fun fromMap(m: Map<String, Any?>): LightSettings? {
            val n = num(m["n"]) ?: return null
            val by = m["by"] as? String ?: return null
            if (n < 1 || by.isEmpty()) return null
            return LightSettings(n, by, m["on"] != false, (num(m["pattern"]) ?: 0).toInt().coerceIn(0, 8), (num(m["palette"]) ?: 0).toInt().coerceIn(0, 11),
                (num(m["speed"]) ?: 50).toInt().coerceIn(10, 100), (num(m["intensity"]) ?: 70).toInt().coerceIn(10, 100), num(m["at"]) ?: 0)
        }
    }
}

/** The string every machine shows: 96 bulbs, started afresh at each slot of group time (or at the moment a change
 *  takes effect, for the rest of that slot) and stepped 30 times a second from there. */
class SharedString(private val groupSeed: Long) {
    var engine = LightEngine(1); private set
    private var slot = Long.MIN_VALUE
    private var start = 0L
    private var held: LightSettings? = null
    private var done = 0L

    /** Bring the string to group time. Returns true if it started afresh. */
    fun advance(s: LightSettings, groupMs: Long): Boolean {
        val sl = Math.floorDiv(groupMs, SyncMath.SLOT_MS)
        val slotStart = sl * SyncMath.SLOT_MS
        val st = if (s.at > slotStart && s.at <= groupMs) s.at else slotStart
        val want = (groupMs - st) * SyncMath.STEPS / 1000
        val h = held
        var fresh = false
        if (h == null || sl != slot || st != start || h.n != s.n || !h.same(s) || want < done - SyncMath.STEPS) {
            slot = sl; start = st; held = s.copy(); done = 0; fresh = true
            engine = LightEngine(SyncMath.slotSeed(groupSeed, sl, s.n))
            engine.resize(SyncMath.BULBS)
            engine.pattern = LightPattern.values()[s.pattern.coerceIn(0, 8)]
            engine.palette = LightPalette.values()[s.palette.coerceIn(0, 11)]
            engine.speed = s.speed.coerceIn(10, 100) / 100.0
            engine.intensity = s.intensity.coerceIn(10, 100) / 100.0
        }
        while (done < want) { engine.step(SyncMath.DT); done++ }
        return fresh
    }

    companion object {
        /** A fixed group and fixed moments, with the numbers every platform must get. */
        fun vector(pattern: Int, n: Long, at: Long, groupMs: Long): Long {
            val sh = SharedString(SyncMath.groupSeed("00112233445566778899aabbccddeeff"))
            sh.advance(LightSettings(n, "a", true, pattern, 0, 50, 70, at), groupMs)
            return sh.engine.checksum
        }
    }
}

/** The group's clock. It starts as this machine's own clock; then the machine follows the connected member that
 *  leads back to the lowest machine id (the root), so everyone ends on the root's time. A machine that leaves takes
 *  nothing with it: the others keep their corrections, so group time never jumps. */
class GroupClock(val me: String) {
    class Peer(val id: String) {
        var root = id; var rank = 0; var via = ""
        val samples = ArrayList<DoubleArray>()        // [round trip, the offset this machine would need to match it]
        fun best(): Double? = samples.minByOrNull { it[0] }?.get(1)
    }

    var offset = 0.0; private set                      // group time = this machine's clock + offset
    var root = me; private set
    var rank = 0; private set
    var via = ""; private set
    private val peers = HashMap<String, Peer>()
    private var target: Double? = null
    private var announced = 0.0                        // the offset the others last heard

    fun group(localMs: Long): Long = localMs + Math.round(offset)

    /** A clock check to send. `fresh` asks a follower to measure again (this clock just moved). */
    fun request(localMs: Long, fresh: Boolean = false): Map<String, Any?> {
        announced = offset
        val m = linkedMapOf<String, Any?>("k" to "time", "a" to localMs, "g" to group(localMs), "root" to root, "rank" to rank, "via" to via)
        if (fresh) m["new"] = true
        return m
    }

    private fun num(v: Any?): Long = when (v) { is Number -> v.toLong(); is String -> v.toLongOrNull() ?: 0; else -> 0 }

    private fun note(from: String, m: Map<String, Any?>) {
        val p = peers.getOrPut(from) { Peer(from) }
        val r = (m["root"] as? String)?.takeIf { it.isNotEmpty() } ?: from
        val v = m["via"] as? String ?: ""
        if (r != p.root || v != p.via || m["new"] == true) p.samples.clear()      // its clock may have moved
        p.root = r; p.rank = num(m["rank"]).toInt(); p.via = v
    }

    /** A check arrived: the answer to send back. `again` says to send that member a check of our own now. */
    fun onRequest(from: String, m: Map<String, Any?>, localMs: Long): Pair<Map<String, Any?>, Boolean> {
        note(from, m)
        val changed = choose()
        val reply = linkedMapOf<String, Any?>("k" to "time_ok", "a" to num(m["a"]), "g" to group(localMs), "root" to root, "rank" to rank, "via" to via)
        return reply to (changed || (m["new"] == true && via == from))
    }

    /** An answer arrived. Returns true if who this machine follows changed (tell the others). */
    fun onReply(from: String, m: Map<String, Any?>, localMs: Long): Boolean {
        val a = num(m["a"]); val rtt = localMs - a
        if (rtt < 0 || rtt > 10_000) return false
        note(from, m)
        val p = peers[from]!!
        p.samples.add(doubleArrayOf(rtt.toDouble(), num(m["g"]) - (a + rtt / 2.0)))
        while (p.samples.size > 5) p.samples.removeAt(0)
        return choose()
    }

    fun peerUp(id: String) { peers.getOrPut(id) { Peer(id) } }
    fun peerDown(id: String): Boolean { peers.remove(id); return choose() }

    /** Pick whom to follow. A member that follows this machine counts only as itself. */
    private fun choose(): Boolean {
        var bestRoot = me; var bestRank = 0; var bestVia = ""
        for (p in peers.values) {
            val own = p.via == me || p.rank + 1 > MAX_RANK
            val r = if (own) p.id else p.root
            val k = if (own) 1 else p.rank + 1
            if (r < bestRoot || (r == bestRoot && bestVia.isNotEmpty() && k < bestRank)) { bestRoot = r; bestRank = k; bestVia = p.id }
        }
        val changed = bestRoot != root || bestVia != via
        root = bestRoot; rank = bestRank; via = bestVia
        target = if (via.isEmpty()) null else peers[via]?.best()
        return changed
    }

    /** Move toward the followed clock: corrections under a tenth of a second glide in, larger ones (machines
     *  meeting for the first time) are taken at once. Returns true when the clock has moved enough that followers
     *  should hear. */
    fun tick(dtMs: Double): Boolean {
        val t = target
        if (t != null) {
            val diff = t - offset
            if (Math.abs(diff) < 100) offset += diff * Math.min(1.0, dtMs / 1500.0) else offset = t
            if (Math.abs(t - offset) < 1) offset = t
        }
        return Math.abs(offset - announced) > 10 && (t == null || Math.abs(t - offset) < 1)
    }

    companion object { const val MAX_RANK = 6 }
}

/** One machine's part in keeping the lights in step. The app gives it: a way to send a small message to one member
 *  or to all (peer null), this machine's clock, and what to do when the shared settings change. */
class LightsSync(val me: String, groupId: String, private val nowMs: () -> Long,
                 private val send: (peer: String?, body: Map<String, Any?>) -> Unit,
                 private val apply: (LightSettings) -> Unit,
                 saved: LightSettings? = null) {
    val clock = GroupClock(me)
    val string = SharedString(SyncMath.groupSeed(groupId))
    var cur = saved ?: LightSettings(); private set       // in effect now (n 0: none yet)
    var next: LightSettings? = null; private set          // waiting for its moment
    private val peers = HashSet<String>()
    private val checks = HashMap<String, Long>()          // member -> when the next clock check is due
    private val burst = HashMap<String, Int>()            // member -> quick checks still to send
    private var pending: LightSettings? = null            // a change made here, not yet sent
    private var pendingSince = 0L; private var pendingTouched = 0L
    private var lastTick = 0L
    private var seen: LightSettings? = null               // this machine's own settings when last looked at
    var met = false; private set                          // has had another machine to keep in step with

    val latest: LightSettings get() = next ?: cur
    /** Show the shared string (rather than this machine's own)? */
    val active: Boolean get() = met && cur.n > 0
    fun groupNow(): Long = clock.group(nowMs())

    /** The shared string at this moment. */
    fun engine(): LightEngine { string.advance(cur, groupNow()); return string.engine }

    fun peerUp(id: String, mine: LightSettings?) {
        if (id == me) return
        val first = peers.add(id)
        met = true
        clock.peerUp(id)
        if (first || (burst[id] ?: 0) == 0) { burst[id] = 3; checks[id] = nowMs() }
        if (latest.n == 0L && mine != null) { cur = LightSettings(1, me, mine.on, mine.pattern, mine.palette, mine.speed, mine.intensity, groupNow()) }
        if (latest.n > 0) send(id, latest.toMap())
    }

    fun peerDown(id: String) {
        peers.remove(id); checks.remove(id); burst.remove(id)
        if (clock.peerDown(id)) announce()
    }

    private fun announce() { val t = nowMs(); send(null, clock.request(t, fresh = true)) }

    fun onMessage(from: String, m: Map<String, Any?>) {
        if (from == me) return
        when (m["k"]) {
            "time" -> {
                val (reply, again) = clock.onRequest(from, m, nowMs())
                send(from, reply)
                if (again) { burst[from] = Math.max(burst[from] ?: 0, 2); checks[from] = nowMs() }
            }
            "time_ok" -> if (clock.onReply(from, m, nowMs())) announce()
            "set" -> {
                val s = LightSettings.fromMap(m) ?: return
                if (s.newerThan(latest)) {
                    val g = groupNow()
                    pending = null
                    // its moment has come, or is so far off that the clocks can't have agreed yet: take it now (the
                    // string itself still starts at that moment on every machine)
                    if (s.at <= g || s.at > g + 5000) { next = null; take(s) } else next = s
                } else if (latest.newerThan(s)) send(from, latest.toMap())
            }
        }
    }

    private fun take(s: LightSettings) { cur = s; if (s.by != me) { seen = s.copy(); apply(s) } }

    /** This machine's own settings, whenever they may have changed. A change goes out once it has rested a quarter
     *  of a second (a slider being dragged sends at most three a second). */
    fun local(on: Boolean, pattern: Int, palette: Int, speed: Int, intensity: Int) {
        val l = LightSettings(0, me, on, pattern, palette, speed.coerceIn(10, 100), intensity.coerceIn(10, 100), 0)
        val was = seen
        seen = l
        if (was == null || was.same(l)) return              // only a change made on this machine counts
        if (latest.n == 0L && !met) return
        if (latest.same(l)) { pending = null; return }
        if (pending == null) pendingSince = nowMs()
        pending = l; pendingTouched = nowMs()
    }

    /** Call often (every frame, or ten times a second). */
    fun tick() {
        val t = nowMs()
        val dt = if (lastTick == 0L) 0.0 else (t - lastTick).toDouble().coerceIn(0.0, 2000.0)
        lastTick = t
        if (clock.tick(dt)) announce()
        for (id in peers) {
            val due = checks[id] ?: continue
            if (t < due) continue
            send(id, clock.request(t))
            val left = (burst[id] ?: 0) - 1
            if (left > 0) { burst[id] = left; checks[id] = t + 1000 } else { burst[id] = 0; checks[id] = t + CHECK_MS }
        }
        val p = pending
        if (p != null && (t - pendingTouched >= 250 || t - pendingSince >= 333)) {
            pending = null
            val s = LightSettings(latest.n + 1, me, p.on, p.pattern, p.palette, p.speed, p.intensity, groupNow() + SyncMath.LEAD_MS)
            next = s
            if (peers.isNotEmpty()) send(null, s.toMap())
        }
        val nx = next
        if (nx != null && groupNow() >= nx.at) { next = null; take(nx) }
    }

    companion object { const val CHECK_MS = 600_000L; const val NS = "boostbar.lights" }
}
