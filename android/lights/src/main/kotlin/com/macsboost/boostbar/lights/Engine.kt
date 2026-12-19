// BoostBar for Android. Copyright (c) 2026 Mac McAlpine / MacsBoost. MIT License (see the LICENSE file at the top).
package com.macsboost.boostbar.lights

/** The pattern engine of BoostBar's holiday lights, ported line for line from Sources/BoostBar/Lights.swift
 *  (LightEngine) so that the same seed and the same steps give the same bulbs on the Mac, on Windows and here.
 *  `checksum` must reproduce the numbers the desktop builds print in their --lights-selftest. */
class LRGB(val r: Double, val g: Double, val b: Double) {          // 0...255
    override fun equals(other: Any?) = other is LRGB && other.r == r && other.g == g && other.b == b
    override fun hashCode() = (r * 31 + g * 17 + b).toInt()
    fun argb(brightness: Double = 1.0, alpha: Int = 255): Int {
        fun ch(v: Double) = (v * brightness).coerceIn(0.0, 255.0).toInt()
        return (alpha shl 24) or (ch(r) shl 16) or (ch(g) shl 8) or ch(b)
    }
    companion object {
        val WHITE = LRGB(255.0, 255.0, 255.0)
        fun hsv(h: Double, s: Double, v: Double): LRGB {
            fun f(n: Double): Double { val k = (n + h * 6) % 6; return v - v * s * maxOf(0.0, minOf(k, 4 - k, 1.0)) }
            return LRGB(f(5.0) * 255, f(3.0) * 255, f(1.0) * 255)
        }
    }
}

enum class LightPattern(val title: String) {
    cycle("Show (all of them in turn)"), twinkle("Twinkle"), chase("Marquee chase"), meteor("Meteors"), scroll("Color scroll"),
    stars("Color stars"), flicker("Candle flicker"), alternate("Old-school blink"), steady("Steady on")
}

enum class LightPalette(val title: String, val colors: List<LRGB>?) {      // null is the rainbow: a hue per bulb, drifting
    classic("Classic C9 bulbs", listOf(LRGB(255.0, 36.0, 36.0), LRGB(40.0, 210.0, 70.0), LRGB(40.0, 110.0, 255.0), LRGB(255.0, 140.0, 20.0), LRGB(255.0, 214.0, 40.0))),
    redgreen("Red & green", listOf(LRGB(255.0, 30.0, 40.0), LRGB(30.0, 220.0, 70.0))),
    candy("Candy cane", listOf(LRGB(255.0, 28.0, 40.0), LRGB(255.0, 255.0, 255.0))),
    warm("Warm white", listOf(LRGB(255.0, 196.0, 110.0))),
    icy("Icy blue", listOf(LRGB(150.0, 220.0, 255.0), LRGB(60.0, 140.0, 255.0), LRGB(230.0, 245.0, 255.0))),
    bluesilver("Blue & silver", listOf(LRGB(40.0, 90.0, 255.0), LRGB(215.0, 225.0, 240.0))),
    macsboost("MacsBoost green", listOf(LRGB(116.0, 251.0, 76.0), LRGB(86.0, 190.0, 55.0), LRGB(230.0, 255.0, 220.0))),
    rainbow("Rainbow (RGB)", null),
    red("Red", listOf(LRGB(255.0, 30.0, 36.0))), green("Green", listOf(LRGB(30.0, 220.0, 70.0))),
    blue("Blue", listOf(LRGB(40.0, 100.0, 255.0))), cool("Cool white", listOf(LRGB(225.0, 238.0, 255.0)))
}

/** A small seeded generator (xorshift64), the same as on the Mac and on Windows. */
class LRand(seed: Long) {
    private var s = seed
    fun next(): Double {
        s = s xor (s shl 13); s = s xor (s ushr 7); s = s xor (s shl 17)
        return (s ushr 11).toDouble() / 9007199254740992.0
    }
}

class LightEngine(seed: Long = -0x61c8864680b583ebL) {            // 0x9E3779B97F4A7C15 as the desktop's default
    class Led { var c = LRGB.WHITE; var b = 0.0; var d = 0.0; var k = LRGB.WHITE }

    var leds = ArrayList<Led>(); private set
    var pattern = LightPattern.cycle
        set(v) { if (v != field) { field = v; restart() } }
    var palette = LightPalette.classic
    var intensity = 0.7           // 0.1 ... 1
    var speed = 0.5
    var t = 0.0; private set
    private var cur: LightPattern? = null
    private var curAt = 0.0
    private var meteorP = DoubleArray(0)
    private val rng = LRand(seed)

    val count get() = leds.size
    /** The pattern on the bulbs right now (the Show's current one). */
    val showing get() = if (pattern == LightPattern.cycle) (cur ?: LightPattern.twinkle) else pattern

    fun resize(n: Int) {
        if (n == leds.size) return
        while (leds.size < n) { val l = Led(); l.c = colorAt(leds.size); leds.add(l) }
        while (leds.size > n) leds.removeAt(leds.size - 1)
        meteorP = DoubleArray(0)
    }

    fun restart() { cur = null; for (l in leds) { l.d = 0.0; l.b = 0.0 } }

    fun colorAt(i: Int): LRGB {
        val p = palette.colors
        if (p != null) return p[((i % p.size) + p.size) % p.size]
        return LRGB.hsv((i / 14.0 + t * 0.05) % 1.0, 1.0, 1.0)
    }

    private fun R() = rng.next()
    private fun fl(x: Double) = Math.floor(x).toInt()

    fun step(dt: Double) {
        t += dt
        var pat = pattern
        if (pat == LightPattern.cycle) {
            if (cur == null || t - curAt > SHOW_SECONDS) {
                val i = cur?.let { ORDER.indexOf(it) } ?: -1
                cur = ORDER[(i + 1) % ORDER.size]; curAt = t
            }
            pat = cur ?: LightPattern.twinkle
        }
        val n = leds.size; val sp = speed; val inten = intensity
        if (n <= 0) return
        when (pat) {
            LightPattern.cycle, LightPattern.steady -> for (i in 0 until n) { leds[i].c = colorAt(i); leds[i].b = 1.0 }
            LightPattern.alternate -> {
                val ph = fl(t * (0.6 + 2.4 * sp)) and 1
                for (i in 0 until n) { leds[i].c = colorAt(i); leds[i].b = if ((i and 1) == ph) 1.0 else 0.06 }
            }
            LightPattern.chase -> {            // theater marquee: every third bulb lit, marching along
                val off = fl(t * (2 + 12 * sp))
                for (i in 0 until n) { leds[i].c = colorAt((i + off) / 3); leds[i].b = if ((i + off) % 3 == 0) 1.0 else 0.08 }
            }
            LightPattern.scroll -> {           // the palette marching round the strand, in blocks of the same colour
                val off = t * (1 + 9 * sp)
                for (i in 0 until n) {
                    leds[i].c = if (palette.colors != null) colorAt(fl((i + off) / 2)) else LRGB.hsv(((i + off) / 24) % 1.0, 1.0, 1.0)
                    leds[i].b = 1.0
                }
            }
            LightPattern.twinkle -> {          // bulbs come on in a colour, hold, then fade out
                val want = n * (0.18 + 0.32 * inten); val rate = 0.6 + 2.4 * sp
                var lit = 0.0
                for (l in leds) if (l.d > 0) lit += 1
                for (i in 0 until n) {
                    val l = leds[i]
                    if (l.d > 0) {
                        l.d -= dt * rate * 0.5; l.b = minOf(1.0, l.d * 2.2)
                        if (l.d <= 0) { l.d = 0.0; l.b = 0.0 }
                    } else if (lit < want && R() < dt * rate * 0.9) {
                        l.d = 1.0; l.b = 1.0; l.c = colorAt(fl(R() * 7)); lit += 1
                    } else { l.b = 0.0; l.c = colorAt(i) }
                }
            }
            LightPattern.stars -> {            // pops of white that settle into a colour and fade
                val rate = 0.6 + 2.6 * sp
                for (i in 0 until n) {
                    val l = leds[i]
                    if (l.d > 0) {
                        l.d -= dt * rate * 0.6
                        val age = 1 - l.d
                        l.c = if (age < 0.12) LRGB.WHITE else l.k
                        l.b = maxOf(0.0, l.d)
                    } else if (R() < dt * rate * (0.03 + 0.06 * inten)) {
                        l.d = 1.0; l.k = colorAt(fl(R() * 7))
                    } else { l.b = 0.0; l.c = colorAt(i) }
                }
            }
            LightPattern.flicker -> {          // candles: warm, uneven, never quite out
                for (i in 0 until n) {
                    val fi = i.toDouble()
                    leds[i].c = if (palette.colors != null && palette != LightPalette.classic) colorAt(i) else LRGB(255.0, 160 + 40 * Math.sin(fi), 70.0)
                    val nz = Math.sin(t * (3 + 9 * sp) + fi * 1.7) * 0.5 + Math.sin(t * (5 + 13 * sp) + fi * 4.1) * 0.3 + (R() - 0.5) * 0.25
                    leds[i].b = maxOf(0.25, minOf(1.0, 0.72 + 0.3 * nz))
                }
            }
            LightPattern.meteor -> {           // a few meteors circling the strand, their tails breaking up as they fade
                if (meteorP.size != 3) meteorP = DoubleArray(3) { it * n / 3.0 }
                val fade = Math.pow(0.08, dt * (0.8 + 2 * sp))
                for (i in 0 until n) if (R() < 0.6) leds[i].b *= fade
                for (m in 0 until 3) {
                    meteorP[m] = (meteorP[m] + dt * (6 + 40 * sp)) % n.toDouble()
                    for (k in 0 until 2) {
                        val i = ((fl(meteorP[m]) - k) % n + n) % n
                        leds[i].c = colorAt(m); leds[i].b = 1.0
                    }
                }
            }
        }
    }

    /** A number that changes when any bulb does: the same sum as the desktop's, for comparing runs. */
    val checksum: Long
        get() {
            fun rnd(x: Double) = Math.floor(x + 0.5).toLong()        // Swift's rounded(), for the non-negative values here
            var s = 0L
            for ((i, l) in leds.withIndex())
                s = (s * 31 + rnd(l.b * 100) + rnd(l.c.r) * 3 + rnd(l.c.g) * 5 + rnd(l.c.b) * 7 + i) % 1_000_000_007L
            return s
        }

    companion object {
        val ORDER = listOf(LightPattern.twinkle, LightPattern.chase, LightPattern.meteor, LightPattern.scroll, LightPattern.stars, LightPattern.alternate, LightPattern.flicker)
        const val SHOW_SECONDS = 18.0
        /** What the Mac and Windows builds print for seed 42, 60 bulbs, 240 steps of 1/12 s (their --lights-selftest;
         *  Holiday Lights Check run 49854084192 on main). */
        val DESKTOP_CHECKSUMS = mapOf(LightPattern.cycle to 877464967L, LightPattern.twinkle to 14846876L, LightPattern.chase to 877464967L,
            LightPattern.meteor to 233380474L, LightPattern.scroll to 767153968L, LightPattern.stars to 801184522L,
            LightPattern.flicker to 947392559L, LightPattern.alternate to 565462252L, LightPattern.steady to 990785943L)

        fun desktopRun(p: LightPattern): Long {
            val e = LightEngine(42)
            e.resize(60); e.pattern = p
            for (i in 0 until 240) e.step(1.0 / 12)
            return e.checksum
        }
    }
}
