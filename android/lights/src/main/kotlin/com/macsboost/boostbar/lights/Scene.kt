// BoostBar for Android. Copyright (c) 2026 Mac McAlpine / MacsBoost. MIT License (see the LICENSE file at the top).
package com.macsboost.boostbar.lights

/** The few shapes the lights are drawn with. Android draws them on a Canvas; the build draws them into a picture. */
interface Painter {
    fun polyline(pts: FloatArray, count: Int, width: Float, argb: Int)          // x0,y0,x1,y1,... joined
    fun line(x0: Float, y0: Float, x1: Float, y1: Float, width: Float, argb: Int)
    fun circle(cx: Float, cy: Float, r: Float, argb: Int)
    fun oval(cx: Float, cy: Float, rx: Float, ry: Float, degrees: Float, argb: Int)
    fun rect(x: Float, y: Float, w: Float, h: Float, radius: Float, argb: Int)
}

/** One place's lights, snow and bar: where everything is, how it moves, and how it is drawn.
 *  Sizes are in pixels; `dp` is the screen's pixels per dp. */
class Scene(seed: Long = 42) {
    val engine = LightEngine(seed)
    class Bulb(val ax: Float, val ay: Float, val fixedAngle: Float) { var angle = 0f; var vel = 0f }
    private class Flake(var x: Float, var y: Float, val size: Float, val depth: Float, var drift: Float)

    var bulbs: List<Bulb> = emptyList(); private set
    private var wire = FloatArray(0)
    private var wirePts = 0
    private val flakes = ArrayList<Flake>()
    private var w = 0; private var h = 0; private var dp = 1f; private var top = 0f
    private var laidOut = ""
    private val rnd = LRand(seed xor 0x5DEECE66DL)
    /** Where the switch was last drawn (left, top, right, bottom), for touches; empty when it isn't shown. */
    val switchRect = FloatArray(4)
    /** Where the paperclip was last drawn, for taps; empty when it isn't shown. */
    val clipRect = FloatArray(4)
    /** Where the eyes were last drawn, for a long press (the About page); empty when they aren't shown. */
    val eyesRect = FloatArray(4)
    /** The whole bar as last drawn, for a long press anywhere but the eyes, the switch and the paperclip (open the
     *  app's settings). */
    val barRect = FloatArray(4)
    /** The string shared with the person's other machines, when the lights are kept in step; null: this phone's own. */
    var shared: LightEngine? = null
    /** The kind of bulb to lay out and draw (set from the settings before layout). */
    var bulbType = BulbType.c9
    var barBottom = 0f; private set
    private var fx = ""; private var fxT = 0.0; private var fxLevel = 0.0
    private var blink = 0.0; private var nextBlink = 3.0; private var dizzy = 0.0
    private var leverAt = 1f                       // 1 up (on) ... 0 down (off), eased

    /** Lay the string out for a screen. `topInset` is the height of the status bar; `corner` the screen's corner radius. */
    fun layout(width: Int, height: Int, density: Float, topInset: Float, corner: Float, pc: Pieces) {
        val key = "$width,$height,$density,$topInset,$corner,${pc.lights},${pc.bottom},${pc.wires},$bulbType"
        if (key == laidOut) return
        laidOut = key
        w = width; h = height; dp = density; top = topInset
        val pts = ArrayList<FloatArray>()            // x, y, inward normal x, y
        val m = 9 * dp
        val y0 = topInset + 5 * dp
        fun straight(xa: Float, ya: Float, xb: Float, yb: Float, nx: Float, ny: Float) {
            val len = Math.hypot((xb - xa).toDouble(), (yb - ya).toDouble()).toFloat()
            val n = Math.max(1, (len / (2 * dp)).toInt())
            for (i in 0..n) pts.add(floatArrayOf(xa + (xb - xa) * i / n, ya + (yb - ya) * i / n, nx, ny))
        }
        fun arc(cx: Float, cy: Float, r: Float, a0: Int, a1: Int) {
            var a = a0
            while (a <= a1) {
                val c = Math.cos(Math.toRadians(a.toDouble())).toFloat(); val s = Math.sin(Math.toRadians(a.toDouble())).toFloat()
                pts.add(floatArrayOf(cx + r * c, cy + r * s, -c, -s)); a += 6
            }
        }
        if (pc.lights == 1) straight(m, y0, width - m, y0, 0f, 1f)
        else if (pc.lights == 2) {
            val x0 = 5 * dp
            val r = Math.max(8 * dp, corner - 5 * dp)
            val yb = if (pc.bottom) height - 5 * dp else height - 64 * dp
            if (pc.bottom) {
                straight(x0, yb - r, x0, y0 + r, 1f, 0f); arc(x0 + r, y0 + r, r, 180, 270)
                straight(x0 + r, y0, width - x0 - r, y0, 0f, 1f); arc(width - x0 - r, y0 + r, r, 270, 360)
                straight(width - x0, y0 + r, width - x0, yb - r, -1f, 0f); arc(width - x0 - r, yb - r, r, 0, 90)
                straight(width - x0 - r, yb, x0 + r, yb, 0f, -1f); arc(x0 + r, yb - r, r, 90, 180)
            } else {
                straight(x0, yb, x0, y0 + r, 1f, 0f); arc(x0 + r, y0 + r, r, 180, 270)
                straight(x0 + r, y0, width - x0 - r, y0, 0f, 1f); arc(width - x0 - r, y0 + r, r, 270, 360)
                straight(width - x0, y0 + r, width - x0, yb, -1f, 0f)
            }
        }
        val spacing = bulbType.spacing * dp; val span = 27 * dp * 4
        val sag = if (pc.wires && bulbType != BulbType.strip) 7 * dp else 0f
        val list = ArrayList<Bulb>()
        wire = FloatArray(pts.size * 2); wirePts = 0
        var s = 0f; var next = spacing / 2
        for (i in pts.indices) {
            val p = pts[i]
            if (i > 0) s += Math.hypot((p[0] - pts[i - 1][0]).toDouble(), (p[1] - pts[i - 1][1]).toDouble()).toFloat()
            val off = sag * Math.abs(Math.sin(Math.PI * s / span)).toFloat()
            val x = p[0] + p[2] * off; val y = p[1] + p[3] * off
            wire[wirePts * 2] = x; wire[wirePts * 2 + 1] = y; wirePts++
            if (s >= next) {
                next += spacing
                // without wires the bulb's socket sits just off the edge and the glass pokes straight in
                if (pc.wires || bulbType == BulbType.strip) list.add(Bulb(x, y, if (bulbType == BulbType.strip) Math.toDegrees(Math.atan2(p[2].toDouble(), p[3].toDouble())).toFloat() else Float.NaN))
                else list.add(Bulb(p[0] - p[2] * 7 * dp, p[1] - p[3] * 7 * dp, Math.toDegrees(Math.atan2(p[2].toDouble(), p[3].toDouble())).toFloat()))
            }
        }
        bulbs = list
        engine.resize(list.size)
        flakes.clear()
    }

    /** A hard shake or a knock: the bulbs swing. */
    fun knock(strength: Float) {
        for (b in bulbs) b.vel += ((rnd.next() - 0.5) * 2 * strength * 600).toFloat()
        if (strength > 0.6f) dizzy = 2.5
    }

    /** "plug" (fill to the level), "unplug" (drain), "full", "low", "jingle" (sleigh bells). level is 0...1. */
    fun effect(name: String, level: Double = 0.0) { fx = name; fxT = 0.0; fxLevel = level }

    /** Move everything on by dt seconds. gx, gy: which way is down on the screen (0, 1 with the phone upright). */
    fun step(dt: Double, gx: Float, gy: Float, pc: Pieces, cfg: LightsConfig) {
        engine.pattern = cfg.pattern; engine.palette = cfg.palette; engine.speed = cfg.speed; engine.intensity = cfg.intensity
        if (shared == null) engine.step(dt)
        if (fx.isNotEmpty()) { fxT += dt; if (fxT > FX_SECONDS[fx] ?: 3.0) fx = "" }
        val target = Math.toDegrees(Math.atan2(gx.toDouble(), gy.toDouble())).toFloat().coerceIn(-70f, 70f)
        val f = dt.toFloat()
        for (b in bulbs) {
            if (!b.fixedAngle.isNaN()) { b.angle = b.fixedAngle; continue }
            b.vel += ((target - b.angle) * 38f - b.vel * 3.2f) * f              // a pendulum pulled toward down, damped
            b.angle = (b.angle + b.vel * f).coerceIn(-150f, 150f)
        }
        blink -= dt; nextBlink -= dt; dizzy = Math.max(0.0, dizzy - dt)
        if (nextBlink <= 0) { blink = 0.14; nextBlink = 2.5 + rnd.next() * 4 }
        leverAt += ((if (cfg.power) 1f else 0f) - leverAt) * Math.min(1f, f * 18)
        // snow: falls by its depth, blown by the tilt
        val snowing = pc.snow && cfg.power
        if (snowing && w > 0) {
            val want = Math.min(220, (w.toLong() * h / (dp * dp) / 2600).toInt())
            while (flakes.size < want) flakes.add(Flake((rnd.next() * w).toFloat(), (rnd.next() * h).toFloat(),
                (1.2 + rnd.next() * 2.2).toFloat() * dp, (0.35 + rnd.next() * 0.65).toFloat(), (rnd.next() * 6.28).toFloat()))
        }
        val it = flakes.iterator()
        while (it.hasNext()) {
            val k = it.next()
            k.drift += f * 1.3f
            k.y += (26 + 60 * k.depth) * dp * f * Math.max(0.2f, gy)
            k.x += ((Math.sin(k.drift.toDouble()) * 9).toFloat() + gx * 120 * k.depth) * dp * f
            if (k.y > h + 4 * dp) { if (snowing) { k.y = -4 * dp; k.x = (rnd.next() * w).toFloat() } else it.remove() }
            else if (k.x < -6 * dp) k.x = w + 5 * dp else if (k.x > w + 6 * dp) k.x = -5 * dp
        }
    }

    private fun bulbColor(i: Int, n: Int, power: Boolean): Pair<LRGB, Double> {
        val l = shared?.let { if (it.leds.isEmpty()) null else it.leds[i % it.leds.size] } ?: engine.leds[i]
        if (!power) return Pair(l.c, 0.0)
        when (fx) {
            "plug", "unplug" -> {            // a sweep, then the string filled to the battery level, the last lit bulb pulsing
                val k = if (fx == "plug") Math.min(1.0, fxT / 0.9) else Math.max(0.0, 1 - fxT / 0.9)
                val lit = fxLevel * n * k
                val green = LRGB(60.0, 230.0, 110.0)
                return when {
                    i < lit - 1 -> Pair(green, 1.0)
                    i < lit -> Pair(green, 0.55 + 0.45 * Math.sin(fxT * 9))
                    else -> Pair(l.c, 0.05)
                }
            }
            "full" -> return Pair(LRGB(60.0, 230.0, 110.0), 0.55 + 0.45 * Math.sin(fxT * 10 + i * 1.3))
            "low" -> return if (i < 3) Pair(LRGB(255.0, 40.0, 40.0), if ((fxT * 3).toInt() % 2 == 0) 1.0 else 0.1) else Pair(l.c, l.b * 0.3)
            "jingle" -> {                    // a white flash running down the string in time with the bells
                val head = fxT * n / 0.9
                val d = Math.abs((i - head % n))
                if (d < 3) return Pair(LRGB.WHITE, 1.0)
            }
        }
        return Pair(l.c, l.b)
    }

    fun draw(p: Painter, pc: Pieces, cfg: LightsConfig, r: Readings) {
        val power = cfg.power
        val bright = pc.brightness
        for (k in flakes) p.circle(k.x, k.y, k.size * (0.6f + 0.4f * k.depth), ((70 + 170 * k.depth).toInt() shl 24) or 0xFFFFFF)
        if (pc.lights != 0) {
            val t = bulbType
            if (t == BulbType.strip && wirePts > 1) {                       // the strip itself: a flat dark tape
                p.polyline(wire, wirePts, 6.5f * dp, 0xFF101A14.toInt())
                p.polyline(wire, wirePts, 4.5f * dp, 0xFF1E2E24.toInt())
            } else if (pc.wires && wirePts > 1) {
                p.polyline(wire, wirePts, 2.2f * dp, 0xFF14251B.toInt())
                p.polyline(wire, wirePts, 1.0f * dp, 0xFF2F5A40.toInt())
            }
            val n = bulbs.size
            val socket = Math.min(4.5f, t.hang * 0.5f) * dp
            for ((i, b) in bulbs.withIndex()) {
                val (c, lit0) = bulbColor(i, n, power)
                val lit = (lit0 * bright).coerceIn(0.0, 1.0)
                val a = Math.toRadians(b.angle.toDouble())
                val dx = Math.sin(a).toFloat(); val dy = Math.cos(a).toFloat()
                // icicles: drops of three lengths, each on its own little wire
                val len = (t.hang + (if (t == BulbType.icicle) (i * 7 % 3) * 7f else 0f)) * dp
                val cx = b.ax + dx * len; val cy = b.ay + dy * len
                if (lit > 0.03) {
                    p.circle(cx, cy, 15 * dp * t.halo, c.argb(1.0, (34 * lit).toInt()))
                    p.circle(cx, cy, 9.5f * dp * t.halo, c.argb(1.0, (70 * lit).toInt()))
                }
                when (t) {
                    BulbType.strip -> {                                     // a square LED on the tape
                        p.rect(cx - t.rx * dp, cy - t.ry * dp, 2 * t.rx * dp, 2 * t.ry * dp, 0.6f * dp, c.argb(0.3 + 0.7 * lit))
                        if (lit > 0.3) p.circle(cx, cy, 1.2f * dp, blend(c, lit))
                    }
                    else -> {
                        if (t == BulbType.icicle) p.line(b.ax, b.ay, cx - dx * 2 * dp, cy - dy * 2 * dp, 0.9f * dp, 0xFF2F5A40.toInt())
                        val sx = if (t == BulbType.icicle) cx - dx * (t.ry + 1.5f) * dp else b.ax
                        val sy = if (t == BulbType.icicle) cy - dy * (t.ry + 1.5f) * dp else b.ay
                        p.line(sx, sy, sx + dx * socket, sy + dy * socket, (if (t == BulbType.c9 || t == BulbType.globe) 4.2f else 3f) * dp * Math.max(0.6f, t.halo), 0xFF1D3326.toInt())  // the socket
                        p.oval(cx, cy, t.rx * dp, t.ry * dp, -b.angle, c.argb(0.24 + 0.76 * lit))                     // the glass
                        if (lit > 0.3) p.oval(cx, cy, t.rx * 0.5f * dp, t.ry * 0.56f * dp, -b.angle, blend(c, lit))    // the hot core
                        if (t.rx > 2.5f) p.circle(cx - t.rx * 0.33f * dp, cy - t.ry * 0.31f * dp, Math.max(0.6f, t.rx * 0.26f) * dp, ((60 + 120 * lit).toInt() shl 24) or 0xFFFFFF)  // the highlight
                    }
                }
            }
        }
        drawBar(p, pc, cfg, r)
    }

    private fun blend(c: LRGB, lit: Double): Int {
        val k = 0.55 * lit
        return LRGB(c.r + (255 - c.r) * k, c.g + (255 - c.g) * k, c.b + (255 - c.b) * k).argb(1.0, (200 * lit).toInt().coerceIn(0, 255))
    }

    /** The slim BoostBar strip under the status bar: the wall switch, the eyes, the network meter, the CPU meter. */
    private fun drawBar(p: Painter, pc: Pieces, cfg: LightsConfig, r: Readings) {
        switchRect.fill(0f); clipRect.fill(0f); eyesRect.fill(0f); barRect.fill(0f); barBottom = 0f
        if (!pc.bar) return
        val dp = this.dp * cfg.barSize.toFloat().coerceIn(0.6f, 1.8f)        // the bar's own size, set in the app
        val hgt = 24 * dp; val gap = 9 * dp; val pad = 8 * dp
        val wSw = if (pc.sw) 14 * dp else 0f
        val wEyes = if (pc.eyes) 26 * dp else 0f
        val wNet = when (pc.net) { 1 -> 46 * dp; 2 -> 30 * dp; else -> 0f }
        val cores = Math.max(1, r.cores.size)
        val wCpu = when (pc.cpu) { 1 -> cores * 4.5f * dp + 4 * dp; 2 -> 40 * dp; 3 -> 28 * dp; else -> 0f }
        val wClip = if (pc.clip) 14 * dp else 0f
        val parts = listOf(wSw, wEyes, wNet, wCpu, wClip).filter { it > 0 }
        val total = parts.sum() + gap * (parts.size - 1) + pad * 2
        val y = top + (if (pc.lights != 0) ((if (pc.wires) 30 else 16) + (if (bulbType == BulbType.icicle) 14 else 0)) * this.dp else 4 * this.dp)
        var x = (w - total) / 2
        p.rect(x, y, total, hgt, 9 * dp, 0xD10F1318.toInt())
        barRect[0] = x; barRect[1] = y - 6 * dp; barRect[2] = x + total; barRect[3] = y + hgt + 6 * dp
        barBottom = y + hgt
        x += pad
        val cy = y + hgt / 2
        if (pc.sw) {                               // the home-style wall switch: plate, slot, lever up for on
            val ph = 19 * dp
            switchRect[0] = x - 14 * dp; switchRect[1] = y - 12 * dp; switchRect[2] = x + wSw + 14 * dp; switchRect[3] = y + hgt + 12 * dp
            if (r.armed) p.rect(x - 3 * dp, cy - ph / 2 - 3 * dp, wSw + 6 * dp, ph + 6 * dp, 5 * dp, 0xFF3D8BFD.toInt())
            p.rect(x, cy - ph / 2, wSw, ph, 2.5f * dp, 0xFFF1EEE4.toInt())
            p.rect(x + 4.5f * dp, cy - 5.5f * dp, 5 * dp, 11 * dp, 1.2f * dp, 0xFFA39E90.toInt())
            val ly = cy + 0.5f * dp - leverAt * 5.5f * dp
            p.rect(x + 5 * dp, ly, 4 * dp, 5 * dp, 1f * dp, if (cfg.power) 0xFFFFFFFF.toInt() else 0xFF8E897B.toInt())
            p.circle(x + wSw / 2, cy - ph / 2 + 2.2f * dp, 0.8f * dp, 0xFF9A9485.toInt())
            p.circle(x + wSw / 2, cy + ph / 2 - 2.2f * dp, 0.8f * dp, 0xFF9A9485.toInt())
            x += wSw + gap
        }
        if (pc.eyes) {
            eyesRect[0] = x - 6 * dp; eyesRect[1] = y - 10 * dp; eyesRect[2] = x + wEyes + 6 * dp; eyesRect[3] = y + hgt + 10 * dp
            val sad = r.online == 2
            for (e in 0..1) {
                val ex = x + 6.5f * dp + e * 13 * dp
                val closed = blink > 0
                p.oval(ex, cy, 5.6f * dp, if (closed) 1.2f * dp else 7.2f * dp, 0f, 0xFFFFFFFF.toInt())
                if (!closed) {
                    var lx = r.lookX; var ly = r.lookY
                    if (dizzy > 0) { lx = Math.cos(dizzy * 14 + e).toFloat(); ly = Math.sin(dizzy * 14 + e).toFloat() }
                    if (sad) ly = 0.8f
                    p.circle(ex + lx * 2.4f * dp, cy + ly * 3.2f * dp, 2.6f * dp, 0xFF111111.toInt())
                    if (sad) p.line(ex - 6 * dp, cy - 5.75f * dp - e * 3.5f * dp, ex + 6 * dp, cy - 5.75f * dp + e * 3.5f * dp, 3.2f * dp, 0xFF0F1318.toInt())   // drooping lids
                }
            }
            x += wEyes + gap
        }
        if (pc.net != 0) {
            val frame = when (r.online) { 2 -> 0xFFFF4040.toInt(); 1 -> 0xFFFFB300.toInt(); else -> 0 }
            if (frame != 0) {                      // no internet: the meter's frame turns red (amber for a sign-in page)
                p.rect(x - 3 * dp, y + 2 * dp, wNet + 6 * dp, hgt - 4 * dp, 4 * dp, (frame and 0xFFFFFF) or 0x55000000)
                p.rect(x - 2 * dp, y + 3 * dp, wNet + 4 * dp, hgt - 6 * dp, 3 * dp, 0xFF0F1318.toInt())
            }
            if (pc.net == 1) {
                chart(p, r.down, x, y + 5 * dp, wNet, hgt - 10 * dp, 0xFF46A0FF.toInt())
                chart(p, r.up, x, y + 5 * dp, wNet, hgt - 10 * dp, 0xFF5BE08C.toInt())
            } else {
                val d = r.down[r.down.size - 1]; val u = r.up[r.up.size - 1]
                p.rect(x, cy - 5 * dp, wNet, 4 * dp, 2 * dp, 0xFF2A313C.toInt()); p.rect(x, cy - 5 * dp, Math.max(2 * dp, wNet * d), 4 * dp, 2 * dp, 0xFF46A0FF.toInt())
                p.rect(x, cy + 1 * dp, wNet, 4 * dp, 2 * dp, 0xFF2A313C.toInt()); p.rect(x, cy + 1 * dp, Math.max(2 * dp, wNet * u), 4 * dp, 2 * dp, 0xFF5BE08C.toInt())
            }
            x += wNet + gap
        }
        if (pc.cpu != 0) {
            val base = y + hgt - 5 * dp; val full = hgt - 10 * dp
            when (pc.cpu) {
                1 -> {                             // the bar graph: a bar per core
                    p.line(x, base + 0.5f * dp, x + wCpu, base + 0.5f * dp, 1f * dp, 0xFF4A5362.toInt())
                    for (i in 0 until cores) {
                        val v = if (r.cores.isEmpty()) 0f else r.cores[i].coerceIn(0f, 1f)
                        val bh = Math.max(1.5f * dp, full * v)
                        p.rect(x + 2 * dp + i * 4.5f * dp, base - bh, 3.2f * dp, bh, 0.6f * dp, if (v > 0.8f) 0xFFFFB300.toInt() else 0xFF5BE08C.toInt())
                    }
                }
                2 -> chart(p, r.cpuHistory, x, y + 5 * dp, wCpu, full, 0xFF5BE08C.toInt())
                else -> {                          // the boost gauge: a dial with a needle
                    val gx = x + wCpu / 2; val gy = base + 1 * dp; val rad = 12 * dp
                    for (k in 0..8) {
                        val a = Math.PI * (1 + k / 8.0)
                        p.circle(gx + (Math.cos(a) * rad).toFloat(), gy + (Math.sin(a) * rad).toFloat(), 0.9f * dp, if (k >= 7) 0xFFFF4040.toInt() else 0xFFB9C2CF.toInt())
                    }
                    val v = r.cpuHistory[r.cpuHistory.size - 1]
                    val a = Math.PI * (1 + v)
                    p.line(gx, gy, gx + (Math.cos(a) * rad * 0.9).toFloat(), gy + (Math.sin(a) * rad * 0.9).toFloat(), 1.6f * dp, 0xFFFFB300.toInt())
                    p.circle(gx, gy, 1.8f * dp, 0xFFFFFFFF.toInt())
                }
            }
            x += wCpu + gap
        }
        if (pc.clip) {                             // ClipBridge's paperclip, the desktop's shape
            val u = 0.75f * dp; val ox = x + wClip / 2 - 12 * u; val oy = cy - 12 * u
            clipRect[0] = x - 8 * dp; clipRect[1] = y - 10 * dp; clipRect[2] = x + wClip + 8 * dp; clipRect[3] = y + hgt + 10 * dp
            val col = when (r.clip) { 1 -> 0xFFFFFFFF.toInt(); 2 -> 0xFFB9C2CF.toInt(); else -> 0xFF6B7584.toInt() }
            var n = 0
            fun pt(px: Double, py: Double) { clipPts[n * 2] = ox + (px * u).toFloat(); clipPts[n * 2 + 1] = oy + (py * u).toFloat(); n++ }
            fun arc(cx: Double, cyy: Double, rad: Double, from: Double, to: Double) {
                for (k in 0..8) { val t = from + (to - from) * k / 8; pt(cx + Math.cos(t) * rad, cyy + Math.sin(t) * rad) }
            }
            pt(8.0, 7.9)
            arc(12.0, 16.4, 4.0, Math.PI, 0.0)               // round the bottom
            arc(13.25, 6.4, 2.75, 0.0, -Math.PI)             // over the top
            arc(12.0, 15.4, 1.5, Math.PI, 0.0)               // the inner loop
            pt(13.5, 8.9)
            p.polyline(clipPts, n, 1.8f * u, col)
            if (r.clip == 2) p.line(ox + 5 * u, oy + 21 * u, ox + 19 * u, oy + 3 * u, 1.6f * u, 0xFFFF453A.toInt())    // paused
            if (r.clipProgress >= 0f) {                      // a copy on its way: a ring that fills
                n = 0
                val end = (r.clipProgress.coerceIn(0.02f, 1f) * 32).toInt()
                for (k in 0..end) { val t = -Math.PI / 2 + 2 * Math.PI * k / 32; clipPts[n * 2] = x + wClip / 2 + (Math.cos(t) * 9.5 * dp).toFloat(); clipPts[n * 2 + 1] = cy + (Math.sin(t) * 9.5 * dp).toFloat(); n++ }
                if (n >= 2) p.polyline(clipPts, n, 1.6f * dp, 0xFF3D8BFD.toInt())
            }
        }
    }

    private val clipPts = FloatArray(80)

    private val chartPts = FloatArray(80)
    private fun chart(p: Painter, v: FloatArray, x: Float, y: Float, cw: Float, ch: Float, argb: Int) {
        for (i in v.indices) { chartPts[i * 2] = x + cw * i / (v.size - 1); chartPts[i * 2 + 1] = y + ch - ch * v[i].coerceIn(0f, 1f) }
        p.polyline(chartPts, v.size, 1.3f * dp, argb)
    }

    companion object {
        val FX_SECONDS = mapOf("plug" to 4.5, "unplug" to 1.2, "full" to 3.0, "low" to 3.0, "jingle" to 1.8)
    }
}
