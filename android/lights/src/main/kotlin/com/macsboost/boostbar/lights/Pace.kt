package com.macsboost.boostbar.lights

/**
 * The fixed beat the lights and the snow move to: 30 steps a second, as on the Mac (15 in battery saver). A host asks
 * how many steps are due, runs exactly that many steps of 1/hz seconds, draws once, and waits `delayMs` for the next
 * beat. A late frame catches up with up to 3 steps; a longer stall (the screen off) starts the beat afresh.
 */
class Pace(var hz: Double = 30.0) {
    private var next = -1.0
    val dt get() = 1.0 / hz

    /** How many steps are due at `now` (seconds). */
    fun due(now: Double): Int {
        if (next < 0 || now - next > 0.25) { next = now + dt; return 1 }
        var n = 0
        while (now >= next - 0.002 && n < 3) { next += dt; n++ }
        if (n == 3 && now >= next) next = now + dt
        return n
    }

    /** Milliseconds to wait for the next beat. */
    fun delayMs(now: Double): Long = Math.max(1L, Math.round((next - now) * 1000))

    fun reset() { next = -1.0 }
}
