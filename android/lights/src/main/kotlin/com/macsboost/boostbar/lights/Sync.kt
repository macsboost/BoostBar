// BoostBar for Android. Copyright (c) 2026 Mac McAlpine / MacsBoost. MIT License (see the LICENSE file at the top).
package com.macsboost.boostbar.lights

// Lights in step across machines (docs/lights-sync.md). Nothing here knows about Android or about ClipBridge: the
// app hands it messages and a clock, so all of it is tested on the build machine. The Mac (LightsSync.swift) and
// Windows (LightsSync.cs) do the same sums and must get the same numbers.
//
// The clock is UTC (milliseconds since 1970), as every phone and computer already keeps it. There is no seed to
// share: the lights are worked out from the time and the settings alone, so any two machines with the same
// settings show the same lights at the same moment, whether or not they have ever met.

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

    /** The engine's seed for one slot of UTC time (never even). Nothing else goes in. */
    fun slotSeed(slot: Long): Long = mix(slot) or 1L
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
    var at: Long = 0,                // when it takes effect, UTC milliseconds
    // the bulb's look, shared too: BulbType by position and the glow (0...100). -1 = not sent (an older build): each
    // machine keeps its own. Placement, bulb size, spacing and the machine's own strings are never shared.
    var bulb: Int = -1,
    var glow: Int = -1
) {
    fun newerThan(o: LightSettings) = n > o.n || (n == o.n && by > o.by)
    fun same(o: LightSettings) = on == o.on && pattern == o.pattern && palette == o.palette && speed == o.speed && intensity == o.intensity && bulb == o.bulb && glow == o.glow
    fun copy() = LightSettings(n, by, on, pattern, palette, speed, intensity, at, bulb, glow)
    fun toMap(): Map<String, Any?> = linkedMapOf<String, Any?>("k" to "set", "n" to n, "by" to by, "on" to on, "pattern" to pattern,
        "palette" to palette, "speed" to speed, "intensity" to intensity, "at" to at).also {
        if (bulb >= 0) it["bulb"] = bulb
        if (glow >= 0) it["glow"] = glow
    }

    companion object {
        private fun num(v: Any?): Long? = when (v) { is Number -> v.toLong(); is String -> v.toLongOrNull(); else -> null }
        fun fromMap(m: Map<String, Any?>): LightSettings? {
            val n = num(m["n"]) ?: return null
            val by = m["by"] as? String ?: return null
            if (n < 1 || by.isEmpty()) return null
            return LightSettings(n, by, m["on"] != false, (num(m["pattern"]) ?: 0).toInt().coerceIn(0, 8), (num(m["palette"]) ?: 0).toInt().coerceIn(0, 11),
                (num(m["speed"]) ?: 50).toInt().coerceIn(10, 100), (num(m["intensity"]) ?: 70).toInt().coerceIn(10, 100), num(m["at"]) ?: 0,
                num(m["bulb"])?.toInt()?.coerceIn(0, 6) ?: -1, num(m["glow"])?.toInt()?.coerceIn(0, 100) ?: -1)
        }
    }
}

/** The string every machine shows: 96 bulbs, started afresh at each slot of UTC time (or, for the rest of that
 *  slot, at the moment a change took effect) and stepped 30 times a second from there. A pure function of the time
 *  and the settings. */
class SharedString {
    var engine = LightEngine(1); private set
    private var slot = Long.MIN_VALUE
    private var start = 0L
    private var held: LightSettings? = null
    private var done = 0L

    /** Bring the string to UTC time t. Returns true if it started afresh. */
    fun advance(s: LightSettings, t: Long): Boolean {
        val sl = Math.floorDiv(t, SyncMath.SLOT_MS)
        val slotStart = sl * SyncMath.SLOT_MS
        val st = if (s.at > slotStart && s.at <= t) s.at else slotStart
        val want = (t - st) * SyncMath.STEPS / 1000
        val h = held
        var fresh = false
        if (h == null || sl != slot || st != start || !h.same(s) || want < done - SyncMath.STEPS) {
            slot = sl; start = st; held = s.copy(); done = 0; fresh = true
            engine = LightEngine(SyncMath.slotSeed(sl))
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
        /** Fixed settings at fixed moments, with the numbers every platform must get. */
        fun vector(pattern: Int, at: Long, t: Long): Long {
            val sh = SharedString()
            sh.advance(LightSettings(1, "a", true, pattern, 0, 50, 70, at), t)
            return sh.engine.checksum
        }
    }
}

/** One machine's part in keeping the lights in step. The app gives it: a way to send a small message to one member
 *  or to all (peer null), the UTC clock, and what to do when the shared settings change. Only settings are ever
 *  sent; nothing at all while nothing changes. */
class LightsSync(val me: String, private val nowMs: () -> Long,
                 private val send: (peer: String?, body: Map<String, Any?>) -> Unit,
                 private val apply: (LightSettings) -> Unit,
                 saved: LightSettings? = null) {
    val string = SharedString()
    var cur = saved ?: LightSettings(); private set       // in effect now (n 0: none yet)
    var next: LightSettings? = null; private set          // waiting for its moment
    private val peers = HashSet<String>()
    private var pending: LightSettings? = null            // a change made here, not yet sent
    private var pendingSince = 0L; private var pendingTouched = 0L
    private var seen: LightSettings? = null               // this machine's own settings when last looked at
    var met = false; private set                          // has had another machine to keep in step with

    val latest: LightSettings get() = next ?: cur
    /** Show the shared string (rather than this machine's own)? */
    val active: Boolean get() = met && cur.n > 0

    /** The shared string at this moment. */
    fun engine(): LightEngine { string.advance(cur, nowMs()); return string.engine }

    fun peerUp(id: String, mine: LightSettings?) {
        if (id == me) return
        peers.add(id)
        met = true
        if (latest.n == 0L && mine != null) cur = LightSettings(1, me, mine.on, mine.pattern, mine.palette, mine.speed, mine.intensity, nowMs(), mine.bulb, mine.glow)
        if (latest.n > 0) send(id, latest.toMap())
    }

    fun peerDown(id: String) { peers.remove(id) }

    fun onMessage(from: String, m: Map<String, Any?>) {
        if (from == me || m["k"] != "set") return                 // anything else (older builds' clock checks) is ignored
        val s = LightSettings.fromMap(m) ?: return
        if (s.newerThan(latest)) {
            val t = nowMs()
            pending = null
            // its moment has come, or is so far off that a clock must be wrong: take it now (the string itself
            // still starts at that moment on every machine)
            if (s.at <= t || s.at > t + 5000) { next = null; take(s) } else next = s
        } else if (latest.newerThan(s)) send(from, latest.toMap())
    }

    private fun take(s: LightSettings) { cur = s; if (s.by != me) { seen = s.copy(); apply(s) } }

    /** This machine's own settings, whenever they may have changed. A change goes out once it has rested a quarter
     *  of a second (a slider being dragged sends at most three a second). */
    fun local(on: Boolean, pattern: Int, palette: Int, speed: Int, intensity: Int, bulb: Int = -1, glow: Int = -1) {
        val l = LightSettings(0, me, on, pattern, palette, speed.coerceIn(10, 100), intensity.coerceIn(10, 100), 0, bulb, glow)
        val was = seen
        seen = l
        if (was == null || was.same(l)) return              // only a change made on this machine counts
        if (latest.n == 0L && !met) return
        if (latest.same(l)) { pending = null; return }
        if (pending == null) pendingSince = nowMs()
        pending = l; pendingTouched = nowMs()
    }

    /** Call often (every frame, or a few times a second). */
    fun tick() {
        val t = nowMs()
        val p = pending
        if (p != null && (t - pendingTouched >= 250 || t - pendingSince >= 333)) {
            pending = null
            val s = LightSettings(latest.n + 1, me, p.on, p.pattern, p.palette, p.speed, p.intensity, t + SyncMath.LEAD_MS, p.bulb, p.glow)
            next = s
            if (peers.isNotEmpty()) send(null, s.toMap())
        }
        val nx = next
        if (nx != null && t >= nx.at) { next = null; take(nx) }
    }

    companion object { const val NS = "boostbar.lights" }
}
