// BoostBar for Android. Copyright (c) 2026 Mac McAlpine / MacsBoost. MIT License (see the LICENSE file at the top).
package com.macsboost.boostbar.lights

/** The lights a group of machines share: the recipe, not the bulbs. Each machine works the same string out for
 *  itself from this and a shared clock. The same on the Mac (LightsSync.swift) and on Windows (LightsSync.cs). */
class LightsState(
    var n: Long = 0,                 // the change number; the newest change wins, then the larger machine id
    var by: String = "",             // the machine that made the change; its clock is the group's clock
    var on: Boolean = true,          // the light switch
    var pattern: Int = 0,            // LightPattern, by position
    var palette: Int = 0,            // LightPalette, by position
    var speed: Double = 0.5,         // 0.1 ... 1
    var intensity: Double = 0.7,     // 0.1 ... 1
    var seed: Long = 1,              // below 2^48, so it survives any JSON reader
    var t0: Long = 0                 // when the pattern started, in milliseconds on the group's clock
) {
    fun newerThan(o: LightsState) = n > o.n || (n == o.n && by > o.by)
    fun same(o: LightsState) = on == o.on && pattern == o.pattern && palette == o.palette &&
        Math.abs(speed - o.speed) < 0.005 && Math.abs(intensity - o.intensity) < 0.005
}

/** The shared string: always BULBS bulbs, stepped STEPS times a second from the moment the pattern started, and
 *  started afresh with a new seed every EPOCH_MS, so a machine that joins late never has far to catch up. */
class SharedString {
    var engine = LightEngine(1); private set
    private var key = ""
    private var epoch = -1L
    private var done = 0L

    /** Bring the string to the group's time. Returns true if it started afresh (a new recipe or a new ten minutes). */
    fun advance(s: LightsState, groupNowMs: Long): Boolean {
        val elapsed = Math.max(0L, groupNowMs - s.t0)
        val e = elapsed / EPOCH_MS
        val want = (elapsed - e * EPOCH_MS) * STEPS / 1000
        val k = "${s.seed}/${s.t0}/${s.pattern}/${s.palette}/${s.speed}/${s.intensity}"
        var fresh = false
        if (k != key || e != epoch || want < done - STEPS) {          // also if the clock was set back by over a second
            key = k; epoch = e; done = 0; fresh = true
            engine = LightEngine(seedFor(s.seed, e))
            engine.resize(BULBS)
            engine.pattern = LightPattern.values()[s.pattern.coerceIn(0, LightPattern.values().size - 1)]
            engine.palette = LightPalette.values()[s.palette.coerceIn(0, LightPalette.values().size - 1)]
            engine.speed = s.speed.coerceIn(0.1, 1.0); engine.intensity = s.intensity.coerceIn(0.1, 1.0)
        }
        while (done < want) { engine.step(DT); done++ }
        return fresh
    }

    companion object {
        const val BULBS = 96
        const val STEPS = 30L
        const val EPOCH_MS = 600_000L
        const val DT = 1.0 / 30
        /** The seed for the e-th ten minutes of a recipe (arithmetic wraps at 64 bits, and the seed is never even). */
        fun seedFor(seed: Long, e: Long): Long = (seed + e * -7046029254386353131L) or 1L      // 0x9E3779B97F4A7C15

        /** A fixed recipe at fixed moments, with the numbers every platform must get. */
        fun vector(pattern: Int, afterMs: Long): Long {
            val s = LightsState(n = 1, by = "a", pattern = pattern, palette = 0, speed = 0.5, intensity = 0.7, seed = 42, t0 = 1_000_000)
            val sh = SharedString(); sh.advance(s, s.t0 + afterMs)
            return sh.engine.checksum
        }
    }
}
