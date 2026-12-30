// BoostBar for Android. Copyright (c) 2026 Mac McAlpine / MacsBoost. MIT License (see the LICENSE file at the top).
package com.macsboost.boostbar.lights

/** The few shapes the lights are drawn with. Android draws them on a Canvas; the build draws them into a picture. */
interface Painter {
    fun polyline(pts: FloatArray, count: Int, width: Float, argb: Int)          // x0,y0,x1,y1,... joined
    fun line(x0: Float, y0: Float, x1: Float, y1: Float, width: Float, argb: Int)
    fun circle(cx: Float, cy: Float, r: Float, argb: Int)
    fun oval(cx: Float, cy: Float, rx: Float, ry: Float, degrees: Float, argb: Int)
    fun rect(x: Float, y: Float, w: Float, h: Float, radius: Float, argb: Int)
    fun polygon(pts: FloatArray, count: Int, argb: Int)                         // x0,y0,x1,y1,... filled
    fun gradientOval(cx: Float, cy: Float, rx: Float, ry: Float, top: Int, bottom: Int)  // top-to-bottom shade
    fun strokeOval(cx: Float, cy: Float, rx: Float, ry: Float, width: Float, argb: Int)
    fun clipOval(cx: Float, cy: Float, rx: Float, ry: Float)                    // until unclip()
    fun unclip()
    fun text(s: String, cx: Float, cy: Float, size: Float, argb: Int)          // centred, heavy
}

/** Multiply a colour's alpha by k (0...1). */
fun fade(argb: Int, k: Double): Int = if (k >= 0.999) argb else ((((argb ushr 24) * k.coerceIn(0.0, 1.0)).toInt() shl 24) or (argb and 0xFFFFFF))

/** One place's lights, snow and bar: where everything is, how it moves, and how it is drawn.
 *  Sizes are in pixels; `dp` is the screen's pixels per dp. */
class Scene(seed: Long = 42) {
    val engine = LightEngine(seed)
    class Bulb(val ax: Float, val ay: Float, val fixedAngle: Float) { var angle = 0f; var vel = 0f }
    private class Flake(var x: Float, var y: Float, val size: Float, val depth: Float, var drift: Float) { var vx = 0f; var vy = 0f }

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
    private var bulbScale = 1f; private var spacingScale = 1f; private var droop = 14f
    /** Take the bulb settings that change the layout (type, size, spacing, droop). Call before layout(). */
    fun look(cfg: LightsConfig) {
        bulbType = cfg.bulb; bulbScale = (cfg.bulbSize / 100).toFloat(); spacingScale = (cfg.spacing / 100).toFloat(); droop = cfg.droop.toFloat()
    }
    private var heat = FloatArray(0)               // each bulb's glow as shown, for the filament's fade
    private var pendingDt = 0.0                    // time stepped since the last drawing
    // the CPU meter as shown: each core glides to its reading, with the peak-hold caps (as on the Mac)
    private var coresShown = FloatArray(0); private var peaks = FloatArray(0); private var peakAt = DoubleArray(0)
    private var avgShown = 0f; private var clock = 0.0
    var barBottom = 0f; private set
    private var fx = ""; private var fxT = 0.0; private var fxLevel = 0.0
    /** The googly eyes, as on the Mac (Eyes.kt). */
    val eyes = Eyes()
    /** The readings the eyes step with (the host sets them; draw() also keeps them). */
    var readingsSeen = Readings()
    private var tiltSeen = 0f
    private var leverAt = 1f                       // 1 up (on) ... 0 down (off), eased

    // ---- what moves the snow besides gravity: the finger, as the Mac's pointer does, and the weather's wind ----------
    /** The weather's wind, set by the app: a steady sideways drift (dp a second, + to the right) and how much stronger
     *  the gusts are than usual (1 = calm). The Mac's numbers (LightPrefs.snowDrift). */
    var weatherDrift = 0f
    var gustScale = 1f
    /** A finger stirs the snow (the home screen and the app's preview; touches pass through the layer over apps). */
    var stir = true
    private var fingerX = Float.NaN; private var fingerY = 0f
    private var fingerWasX = Float.NaN; private var fingerWasY = 0f
    /** Where the finger is on the screen, in pixels; NaN when it is lifted. */
    fun finger(x: Float, y: Float) { fingerX = x; fingerY = y }
    // the air the finger stirs: a coarse grid of wind that fades, and little whirls shed behind a fast swipe
    private val wind = FloatArray(GW * GH * 2)
    private var windAlive = false
    private class Eddy(var x: Float, var y: Float, val vx: Float, val vy: Float, val spin: Float) { var age = 0f }
    private val eddies = ArrayList<Eddy>()
    private var eddyTravel = 0f; private var eddySide = 1f

    /** Lay the string out for a screen. `topInset` is the height of the status bar; `corner` the screen's corner radius. */
    fun layout(width: Int, height: Int, density: Float, topInset: Float, corner: Float, pc: Pieces) {
        val key = "$width,$height,$density,$topInset,$corner,${pc.lights},${pc.bottom},${pc.wires},$bulbType,$bulbScale,$spacingScale,$droop"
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
        val spacing = bulbType.spacing * dp * bulbScale * spacingScale; val span = 27 * dp * 4 * spacingScale
        val sag = if (pc.wires && bulbType != BulbType.strip) droop / 2 * dp else 0f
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
        heat = FloatArray(list.size)
        engine.resize(list.size)
        flakes.clear()
    }

    /** A hard shake or a knock: the bulbs swing, and the snow is thrown about (near flakes most). */
    fun knock(strength: Float) {
        for (b in bulbs) b.vel += ((rnd.next() - 0.5) * 2 * strength * 600).toFloat()
        for (k in flakes) {
            val near = 0.3f + 0.7f * k.depth
            k.vx += ((rnd.next() - 0.5) * 2 * strength * 380).toFloat() * dp * near
            k.vy -= (rnd.next() * strength * 160).toFloat() * dp * near
        }
        if (strength > 0.6f) eyes.dizzy = 2.5
    }

    /** "plug" (fill to the level), "unplug" (drain), "full", "low", "jingle" (sleigh bells). level is 0...1. */
    fun effect(name: String, level: Double = 0.0) {
        // the eyes' own moments (a tip, a big download done, a startle) are moods, not light shows
        when (name) {
            "hearts" -> { eyes.trigger(Emotion.hearts, 5.0); return }
            "happy" -> { eyes.trigger(Emotion.happy, 4.0); return }
            "startled" -> { eyes.trigger(Emotion.startled, 0.9); return }
        }
        fx = name; fxT = 0.0; fxLevel = level
    }

    /** Move everything on by dt seconds. gx, gy: which way is down on the screen (0, 1 with the phone upright). */
    fun step(dt: Double, gx: Float, gy: Float, pc: Pieces, cfg: LightsConfig) {
        engine.pattern = cfg.pattern; engine.palette = cfg.palette; engine.speed = cfg.speed; engine.intensity = cfg.intensity
        if (shared == null) engine.step(dt)
        if (fx.isNotEmpty()) { fxT += dt; if (fxT > FX_SECONDS[fx] ?: 3.0) fx = "" }
        val target = Math.toDegrees(Math.atan2(gx.toDouble(), gy.toDouble())).toFloat().coerceIn(-70f, 70f)
        val f = dt.toFloat()
        pendingDt += dt; clock += dt
        stepCpu(dt, pc)
        for (b in bulbs) {
            if (!b.fixedAngle.isNaN()) { b.angle = b.fixedAngle; continue }
            b.vel += ((target - b.angle) * 38f - b.vel * 3.2f) * f              // a pendulum pulled toward down, damped
            b.angle = (b.angle + b.vel * f).coerceIn(-150f, 150f)
        }
        tiltSeen = gx
        val tr = eyes.travel()
        eyes.step(dt, readingsSeen, tr[0], tr[1], tiltSeen)
        leverAt += ((if (cfg.power) 1f else 0f) - leverAt) * Math.min(1f, f * 18)
        // snow: falls by its depth, blown by the tilt
        val snowing = cfg.snowing(pc)
        if (snowing && w > 0) {
            val amount = when (cfg.snowAmount) { 1 -> 0.5; 3 -> 1.8; else -> 1.0 }
            val want = Math.min(400, (w.toLong() * h / (dp * dp) / 2600 * amount).toInt())
            while (flakes.size > want) flakes.removeAt(flakes.size - 1)
            while (flakes.size < want) flakes.add(Flake((rnd.next() * w).toFloat(), (rnd.next() * h).toFloat(),
                (1.2 + rnd.next() * 2.2).toFloat() * dp, (0.35 + rnd.next() * 0.65).toFloat(), (rnd.next() * 6.28).toFloat()))
        }
        stepAir(f)
        // every flake eases toward where gravity, the finger's wind, the weather's wind and its own sway carry it
        val gust = ((10 * Math.sin(clock * 0.13) + 7 * Math.sin(clock * 0.31 + 1)) * gustScale).toFloat()
        val pull = Math.min(1f, f * 3.5f)
        val cw = w / GW.toFloat(); val ch = h / GH.toFloat()
        val it = flakes.iterator()
        while (it.hasNext()) {
            val k = it.next()
            k.drift += f * 1.3f
            var wx = 0f; var wy = 0f
            val near = 0.12f + 0.88f * k.depth * k.depth          // the near flakes ride the air, the far ones barely feel it
            if (windAlive) {
                val i = ((k.y / ch).toInt().coerceIn(0, GH - 1) * GW + (k.x / cw).toInt().coerceIn(0, GW - 1)) * 2
                wx = wind[i] * near; wy = wind[i + 1] * near
            }
            if (eddies.isNotEmpty()) {
                val r0 = EDDY_R * dp
                for (e in eddies) {
                    val dx = k.x - e.x; val dy = k.y - e.y; val r2 = dx * dx + dy * dy
                    if (r2 > r0 * r0 * 6 || r2 < 1) continue
                    val r = Math.sqrt(r2.toDouble()).toFloat(); val q = r / r0
                    val turn = e.spin * (1 - e.age / EDDY_LIFE) * q * Math.exp(0.5 * (1 - q * q)).toFloat() * near / r
                    wx -= dy * turn; wy += dx * turn
                }
            }
            val fall = (26 + 60 * k.depth) * dp * Math.max(0.2f, gy)
            val side = ((Math.sin(k.drift.toDouble()) * 9).toFloat() + gx * 120 * k.depth +
                gust * (0.3f + 0.7f * k.depth) + weatherDrift * (0.35f + 0.65f * k.depth)) * dp
            k.vx += (side + wx - k.vx) * pull
            k.vy += (fall + wy - k.vy) * pull
            k.x += k.vx * f; k.y += k.vy * f
            if (k.y > h + 4 * dp || k.y < -80 * dp) {
                if (snowing) { k.y = -4 * dp; k.x = (rnd.next() * w).toFloat(); k.vx = 0f; k.vy = fall } else it.remove()
            }
            else if (k.x < -6 * dp) k.x = w + 5 * dp else if (k.x > w + 6 * dp) k.x = -5 * dp
        }
    }

    /** The finger stirs the air, as the Mac's pointer does: a push along its path and a shove out to either side, and
     *  every so often along a fast swipe a little whirl spinning off one side, then the other. All of it fades. */
    private fun stepAir(f: Float) {
        val on = stir && !fingerX.isNaN() && flakes.isNotEmpty()
        var mvx = 0f; var mvy = 0f
        if (on && !fingerWasX.isNaN() && f > 0) { mvx = (fingerX - fingerWasX) / f; mvy = (fingerY - fingerWasY) / f }
        fingerWasX = fingerX; fingerWasY = fingerY
        val speed = Math.hypot(mvx.toDouble(), mvy.toDouble()).toFloat()
        for (e in eddies) { e.age += f; e.x += e.vx * f; e.y += e.vy * f }
        eddies.removeAll { it.age > EDDY_LIFE }
        if (on && speed > 60 * dp && speed < 20000 * dp) {
            eddyTravel += speed * f
            if (eddyTravel > 75 * dp) {
                eddyTravel = 0f; eddySide = -eddySide
                val ux = mvx / speed; val uy = mvy / speed
                if (eddies.size >= 12) eddies.removeAt(0)
                eddies.add(Eddy(fingerX - uy * 30 * dp * eddySide, fingerY + ux * 30 * dp * eddySide, mvx * 0.12f, mvy * 0.12f,
                    eddySide * Math.min(speed, 1800 * dp) * 0.24f))
            }
        }
        if (on && speed > 30 * dp && w > 0 && h > 0) {
            val ux = mvx / speed; val uy = mvy / speed; val nx = -uy; val ny = ux; val reach = 120 * dp
            val sp = Math.min(speed, 2400 * dp); val cap = 900 * dp; val k = Math.min(1f, f * 12)
            val cw = w / GW.toFloat(); val ch = h / GH.toFloat()
            val x0 = Math.max(0, ((fingerX - reach) / cw).toInt()); val x1 = Math.min(GW - 1, ((fingerX + reach) / cw).toInt())
            val y0 = Math.max(0, ((fingerY - reach) / ch).toInt()); val y1 = Math.min(GH - 1, ((fingerY + reach) / ch).toInt())
            for (gy in y0..y1) for (gx in x0..x1) {
                val rx = (gx + 0.5f) * cw - fingerX; val ry = (gy + 0.5f) * ch - fingerY
                val dist = Math.sqrt((rx * rx + ry * ry).toDouble()).toFloat()
                if (dist > reach) continue
                val fall = (1 - dist / reach) * (1 - dist / reach)
                val side = ((rx * nx + ry * ny) / (45 * dp)).coerceIn(-1f, 1f)
                val i = (gy * GW + gx) * 2
                wind[i] = (wind[i] + fall * sp * (ux * 0.5f + nx * side * 0.42f) * k).coerceIn(-cap, cap)
                wind[i + 1] = (wind[i + 1] + fall * sp * (uy * 0.5f + ny * side * 0.42f) * k).coerceIn(-cap, cap)
            }
            windAlive = true
        }
        if (windAlive) {
            val keep = Math.exp(-f / 0.75).toFloat()
            var most = 0f
            for (i in wind.indices) { wind[i] *= keep; most = Math.max(most, Math.abs(wind[i])) }
            if (most < 0.5f * dp) { windAlive = false; wind.fill(0f) }
        }
    }

    /** For the self-test: the falling snow's average speed (pixels a second, x then y) and how many flakes there are. */
    fun snowMotion(): FloatArray {
        if (flakes.isEmpty()) return floatArrayOf(0f, 0f, 0f)
        var sx = 0f; var sy = 0f
        for (k in flakes) { sx += k.vx; sy += k.vy }
        return floatArrayOf(sx / flakes.size, sy / flakes.size, flakes.size.toFloat())
    }
    /** For the self-test: how far the flakes within `r` pixels of (x, y) are moving, on average. */
    fun snowStirNear(x: Float, y: Float, r: Float): Float {
        var s = 0f; var n = 0
        for (k in flakes) if (Math.hypot((k.x - x).toDouble(), (k.y - y).toDouble()) < r) { s += Math.hypot(k.vx.toDouble(), (k.vy - (26 + 60 * k.depth) * dp).toDouble()).toFloat(); n++ }
        return if (n == 0) 0f else s / n
    }

    /** Readings for the CPU meter, set by the app each second. */
    var cpuIn = FloatArray(0)

    /** The Mac's CPU meter motion (AppDelegate.cpuStep): each core glides toward its reading (about two-thirds of the
     *  one-second reading interval), and in the bar graph a cap holds each core's peak for 1.5 s, then falls at 90% of
     *  the meter a second. */
    private fun stepCpu(dt: Double, pc: Pieces) {
        val k = (1 - Math.exp(-dt / 0.65)).toFloat()
        val src = cpuIn
        if (coresShown.size != src.size) { coresShown = src.copyOf(); peaks = src.copyOf(); peakAt = DoubleArray(src.size) { clock } }
        var sum = 0f
        for (i in src.indices) {
            coresShown[i] += (src[i].coerceIn(0f, 1f) - coresShown[i]) * k
            sum += coresShown[i]
            if (pc.cpu == 1) {
                if (coresShown[i] >= peaks[i]) { peaks[i] = coresShown[i]; peakAt[i] = clock }
                else if (clock - peakAt[i] > 1.5) peaks[i] = Math.max(coresShown[i], peaks[i] - 0.9f * dt.toFloat())
            }
        }
        avgShown = if (src.isEmpty()) 0f else sum / src.size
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

    /** Warm-white bulbs: a fourth, warm white light inside each bulb makes the white (as the Mac's RGBW bulbs). */
    private fun warm(c: LRGB): LRGB {
        val m = Math.min(c.r, Math.min(c.g, c.b))
        if (m < 150) return c
        val k = ((m - 150) / 105.0).coerceIn(0.0, 1.0)
        return LRGB(c.r + (255 - c.r) * k, c.g + (214 - c.g) * k, c.b + (150 - c.b) * k)
    }

    fun draw(p: Painter, pc: Pieces, cfg: LightsConfig, r: Readings) {
        readingsSeen = r
        eyes.size = cfg.eyeSize; eyes.googly = cfg.googly; eyes.blinks = cfg.eyeBlink; eyes.santa = cfg.santaFor(if (eyes.month in 1..12) eyes.month else LightsConfig.monthNow())
        eyes.emotions = Emotion.values().filter { cfg.moodOn(it) }.toMutableSet()
        val power = cfg.power
        val bright = pc.brightness
        for (k in flakes) p.circle(k.x, k.y, k.size * (0.6f + 0.4f * k.depth), ((70 + 170 * k.depth).toInt() shl 24) or 0xFFFFFF)
        val dt = pendingDt; pendingDt = 0.0
        cpuIn = r.cores
        if (pc.lights != 0) {
            val t = bulbType
            val sc = bulbScale
            val vis = 1 - cfg.transparency / 100                       // Transparency: the whole string
            val glowK = cfg.glow / 70                                   // Glow: the halo's size and strength (70% is normal)
            val glassK = (0.25 + 0.75 * cfg.glass / 100) / (0.25 + 0.75 * 0.85)   // Bulb glass: 85% is normal
            if (t == BulbType.strip && wirePts > 1) {                       // the strip itself: a flat dark tape
                p.polyline(wire, wirePts, 6.5f * dp * sc, fade(0xFF101A14.toInt(), vis))
                p.polyline(wire, wirePts, 4.5f * dp * sc, fade(0xFF1E2E24.toInt(), vis))
            } else if (pc.wires && wirePts > 1) {
                p.polyline(wire, wirePts, 2.2f * dp, fade(0xFF14251B.toInt(), vis))
                p.polyline(wire, wirePts, 1.0f * dp, fade(0xFF2F5A40.toInt(), vis))
            }
            val n = bulbs.size
            if (heat.size != n) heat = FloatArray(n)
            val socket = Math.min(4.5f, t.hang * 0.5f) * dp * sc
            val instant = t == BulbType.led || t == BulbType.strip || cfg.filament < 0.01
            for ((i, b) in bulbs.withIndex()) {
                var (c, lit0) = bulbColor(i, n, power)
                if (cfg.warmWhite) c = warm(c)
                val target = (lit0 * bright).coerceIn(0.0, 1.0).toFloat()
                // Filament glow: a bulb that goes off fades over the filament time, reddening; it lights a third as long
                if (instant || dt <= 0) heat[i] = if (instant) target else heat[i]
                else if (target >= heat[i]) heat[i] += (target - heat[i]) * Math.min(1.0, dt / (cfg.filament / 3)).toFloat()
                else heat[i] = target + (heat[i] - target) * Math.exp(-dt / cfg.filament).toFloat()
                val lit = heat[i].toDouble()
                if (!instant && lit > target + 0.02) {
                    val red = ((lit - target) / Math.max(lit, 0.01)).coerceIn(0.0, 1.0) * 0.6
                    c = LRGB(c.r + (255 - c.r) * red, c.g * (1 - red * 0.6), c.b * (1 - red * 0.9))
                }
                val a = Math.toRadians(b.angle.toDouble())
                val dx = Math.sin(a).toFloat(); val dy = Math.cos(a).toFloat()
                // icicles: drops of three lengths, each on its own little wire
                val len = (t.hang + (if (t == BulbType.icicle) (i * 7 % 3) * 7f else 0f)) * dp * sc
                val cx = b.ax + dx * len; val cy = b.ay + dy * len
                if (lit > 0.03 && glowK > 0.01) {
                    p.circle(cx, cy, (15 * dp * t.halo * sc * Math.sqrt(glowK)).toFloat(), c.argb(1.0, (34 * lit * Math.min(1.5, glowK) * vis).toInt().coerceIn(0, 255)))
                    p.circle(cx, cy, (9.5f * dp * t.halo * sc * Math.sqrt(glowK)).toFloat(), c.argb(1.0, (70 * lit * Math.min(1.5, glowK) * vis).toInt().coerceIn(0, 255)))
                }
                if (cfg.retro) { retroBulb(p, t, cx, cy, sc, c, lit, glassK, vis); continue }
                when (t) {
                    BulbType.strip -> {                                     // a square LED on the tape
                        p.rect(cx - t.rx * dp * sc, cy - t.ry * dp * sc, 2 * t.rx * dp * sc, 2 * t.ry * dp * sc, 0.6f * dp, c.argb(((0.3 + 0.7 * lit) * vis).coerceIn(0.0, 1.0)))
                        if (lit > 0.3) p.circle(cx, cy, 1.2f * dp * sc, fade(blend(c, lit), vis))
                    }
                    else -> {
                        if (t == BulbType.icicle) p.line(b.ax, b.ay, cx - dx * 2 * dp * sc, cy - dy * 2 * dp * sc, 0.9f * dp, fade(0xFF2F5A40.toInt(), vis))
                        val sx = if (t == BulbType.icicle) cx - dx * (t.ry + 1.5f) * dp * sc else b.ax
                        val sy = if (t == BulbType.icicle) cy - dy * (t.ry + 1.5f) * dp * sc else b.ay
                        p.line(sx, sy, sx + dx * socket, sy + dy * socket, (if (t == BulbType.c9 || t == BulbType.globe) 4.2f else 3f) * dp * sc * Math.max(0.6f, t.halo), fade(0xFF1D3326.toInt(), vis))  // the socket
                        p.oval(cx, cy, t.rx * dp * sc, t.ry * dp * sc, -b.angle, c.argb(((0.24 * glassK + 0.76 * lit) * vis).coerceIn(0.0, 1.0)))   // the glass
                        if (lit > 0.3) p.oval(cx, cy, t.rx * 0.5f * dp * sc, t.ry * 0.56f * dp * sc, -b.angle, fade(blend(c, lit), vis))         // the hot core
                        if (t.rx > 2.5f) p.circle(cx - t.rx * 0.33f * dp * sc, cy - t.ry * 0.31f * dp * sc, Math.max(0.6f, t.rx * 0.26f) * dp * sc, fade(((60 + 120 * lit).toInt() shl 24) or 0xFFFFFF, vis * Math.min(1.0, glassK)))  // the highlight
                    }
                }
            }
        }
        drawBar(p, pc, cfg, r)
    }

    /** The 8-bit retro style: the bulb as square pixels on a grid, upright, with a pixel socket. */
    private fun retroBulb(p: Painter, t: BulbType, cx: Float, cy: Float, sc: Float, c: LRGB, lit: Double, glassK: Double, vis: Double) {
        val px = Math.max(1.2f, 1.5f * sc) * dp
        val rx = t.rx * dp * sc; val ry = t.ry * dp * sc
        val cols = Math.max(2, Math.round(2 * rx / px)); val rows = Math.max(2, Math.round(2 * ry / px))
        val x0 = Math.round((cx - cols * px / 2) / px) * px; val y0 = Math.round((cy - rows * px / 2) / px) * px
        val glass = c.argb(((0.3 * glassK + 0.7 * lit) * vis).coerceIn(0.0, 1.0))
        val core = fade(blend(c, lit), vis)
        for (j in 0 until rows) for (k in 0 until cols) {
            val u = (k + 0.5) / cols * 2 - 1; val v = (j + 0.5) / rows * 2 - 1
            if (u * u + v * v > 1.05) continue
            p.rect(x0 + k * px, y0 + j * px, px, px, 0f, if (lit > 0.3 && u * u + v * v < 0.3) core else glass)
        }
        if (t != BulbType.strip) p.rect(x0 + (cols / 2 - 1) * px, y0 - px, 2 * px, px, 0f, fade(0xFF1D3326.toInt(), vis))   // the socket
    }

    private fun blend(c: LRGB, lit: Double): Int {
        val k = 0.55 * lit
        return LRGB(c.r + (255 - c.r) * k, c.g + (255 - c.g) * k, c.b + (255 - c.b) * k).argb(1.0, (200 * lit).toInt().coerceIn(0, 255))
    }

    /** The slim BoostBar strip under the status bar: the wall switch, the eyes, the network meter, the CPU meter. */
    private fun drawBar(p: Painter, pc: Pieces, cfg: LightsConfig, r: Readings) {
        switchRect.fill(0f); clipRect.fill(0f); eyesRect.fill(0f); barRect.fill(0f); barBottom = 0f
        if (!pc.bar) return
        // the bar's own size, set in the app: from 60% up to as wide as the screen, whatever pieces it holds
        val fit = barFit(pc, r)
        barMaxScale = fit
        val scale = cfg.barSize.toFloat().coerceIn(0.6f, Math.max(0.6f, fit))
        val dp = this.dp * scale
        barScaleNow = scale
        val hgt = 24 * dp; val gap = 9 * dp; val pad = 8 * dp
        val wSw = if (pc.sw) 14 * dp else 0f
        val wEyes = if (pc.eyes) eyes.width() * dp else 0f
        // the Mac's meter sizes (StatusGraphView): the network graph 30, a slim bar 6, the gauge 27, and the bar graph
        // one bar per core at 4 (up to 8 cores), 3 (up to 12) or 2 points apart, plus 1
        val wNet = when (pc.net) { 1 -> 30 * dp; 2 -> 6 * dp; else -> 0f }
        val cores = Math.max(1, coresShown.size)
        val pitch = (if (cores > 12) 2 else if (cores > 8) 3 else 4) * dp
        val wCpu = when (pc.cpu) { 1 -> cores * pitch + 1 * dp; 2 -> 6 * dp; 3 -> 27 * dp; else -> 0f }
        val showClip = pc.clip && r.clipOn
        val wClip = if (showClip) 14 * dp else 0f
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
            eyes.draw(p, x, y, hgt, dp)
            x += wEyes + gap
        }
        // the meters, drawn as the Mac draws them; each sits 3 points in from the bar's top and bottom
        val my = y + 3 * dp; val mh = hgt - 6 * dp
        if (pc.net != 0) {
            val gx = if (pc.net == 1) x else x + 0.5f * dp
            val gw = if (pc.net == 1) wNet else wNet - 1 * dp
            val alarm = when (r.online) { 2 -> 0xFFFF3B30.toInt(); 1 -> 0xFFFFB300.toInt(); else -> 0 }
            if (alarm != 0) p.rect(gx - 2 * dp, my - 3 * dp, gw + 4 * dp, mh + 6 * dp, 3 * dp, fade(alarm, 0.45))     // the glow outside
            plate(p, cfg, gx, my, gw, mh)
            val ink = ink(cfg)
            val mid = my + mh / 2; val half = mh / 2 - 0.5f * dp
            if (pc.net == 1) {
                // a bar a second for the last 30 seconds: upload up from the middle line, download down, each half
                // scaled to its own peak (never below 2 KB/s, so idle noise isn't magnified)
                val n = r.upBps.size; val bw = gw / n
                val maxUp = Math.max(r.upBps.maxOrNull() ?: 0.0, 2000.0); val maxDown = Math.max(r.downBps.maxOrNull() ?: 0.0, 2000.0)
                for (i in 0 until n) {
                    val u = r.upBps[i]; val d = r.downBps[i]
                    if (u > 0) { val bh = Math.max((u / maxUp).toFloat() * half, 0.5f * dp); p.rect(gx + i * bw, mid - 0.5f * dp - bh, bw, bh, 0f, UP) }
                    if (d > 0) { val bh = Math.max((d / maxDown).toFloat() * half, 0.5f * dp); p.rect(gx + i * bw, mid + 0.5f * dp, bw, bh, 0f, DOWN) }
                }
                p.rect(gx, mid - 0.5f * dp, gw, 1 * dp, 0f, fade(ink, 0.35))
            } else {
                // the slim bar: upload up from a black middle line, download down, each on a log scale from 1 KB/s
                // (nothing) to 1 GB/s (the full half)
                fun level(v: Double) = (Math.log10(Math.max(v, 1000.0) / 1000) / 6).coerceIn(0.0, 1.0).toFloat()
                val lu = level(r.upBps[r.upBps.size - 1]); val ld = level(r.downBps[r.downBps.size - 1])
                if (lu > 0) { val bh = Math.max(1 * dp, half * lu); p.rect(gx, mid - 0.5f * dp - bh, gw, bh, 0f, UP) }
                if (ld > 0) p.rect(gx, mid + 0.5f * dp, gw, Math.max(1 * dp, half * ld), 0f, DOWN)
                p.rect(gx, mid - 0.5f * dp, gw, 1 * dp, 0f, 0xFF000000.toInt())
            }
            if (alarm != 0) {                       // no internet: the red frame on the meter's edge (amber: a sign-in page)
                p.rect(gx, my, gw, 1 * dp, 0f, alarm); p.rect(gx, my + mh - 1 * dp, gw, 1 * dp, 0f, alarm)
                p.rect(gx, my, 1 * dp, mh, 0f, alarm); p.rect(gx + gw - 1 * dp, my, 1 * dp, mh, 0f, alarm)
            }
            x += wNet + gap
        }
        if (pc.cpu != 0) {
            val light = cfg.plate > 0.35
            when (pc.cpu) {
                1 -> {                             // the spectrum analyzer: one slim bar per core, with peak-hold caps
                    plate(p, cfg, x, my, wCpu, mh, well = false)
                    val ink = ink(cfg)
                    for (i in 0 until cores) {
                        val v = if (i < coresShown.size) coresShown[i].coerceIn(0f, 1f) else 0f
                        val sx = x + i * pitch + 0.5f * dp; val sw = pitch - 1 * dp
                        p.rect(sx, my, sw, mh, 0f, fade(ink, 0.14))
                        val bh = Math.max(1 * dp, mh * v)
                        p.rect(sx, my + mh - bh, sw, bh, 0f, boostColor(v.toDouble(), light))
                        if (i < peaks.size && peaks[i] > v + 0.03f) {
                            val py = my + mh - mh * Math.min(1f, peaks[i])
                            p.rect(sx, Math.max(my, py), sw, 1 * dp, 0f, fade(ink, 0.9))
                        }
                    }
                }
                2 -> {                             // one slim bar in the boost colours
                    plate(p, cfg, x + 0.5f * dp, my, wCpu - 1 * dp, mh)
                    val bh = Math.max(1 * dp, mh * avgShown.coerceIn(0f, 1f))
                    p.rect(x + 0.5f * dp, my + mh - bh, wCpu - 1 * dp, bh, 0f, boostColor(avgShown.toDouble(), light))
                }
                else -> gauge(p, cfg, x, y, wCpu, hgt, avgShown.toDouble(), dp)
            }
            x += wCpu + gap
        }
        if (showClip) {                            // ClipBridge's paperclip, the desktop's shape
            val u = 0.75f * dp; val ox = x + wClip / 2 - 12 * u; val oy = cy - 12 * u
            clipRect[0] = x - 8 * dp; clipRect[1] = y - 10 * dp; clipRect[2] = x + wClip + 8 * dp; clipRect[3] = y + hgt + 10 * dp
            val col = when (r.clip) { 1 -> 0xFFFFFFFF.toInt(); 2 -> 0xFFB9C2CF.toInt(); else -> 0xFF6B7584.toInt() }
            var n = 0
            fun pt(px: Double, py: Double) { clipPts[n * 2] = ox + (px * u).toFloat(); clipPts[n * 2 + 1] = oy + (py * u).toFloat(); n++ }
            fun arc(cx: Double, cyy: Double, rad: Double, from: Double, to: Double) {
                for (k in 0..8) { val t = from + (to - from) * k / 8; pt(cx + Math.cos(t) * rad, cyy + Math.sin(t) * rad) }
            }
            fun wire(argb: Int) {
                n = 0
                pt(8.0, 7.9)
                arc(12.0, 16.4, 4.0, Math.PI, 0.0)               // round the bottom
                arc(13.25, 6.4, 2.75, 0.0, -Math.PI)             // over the top
                arc(12.0, 15.4, 1.5, Math.PI, 0.0)               // the inner loop
                pt(13.5, 8.9)
                p.polyline(clipPts, n, 1.8f * u, argb)
            }
            fun ln(x0: Double, y0: Double, x1: Double, y1: Double, w: Double, argb: Int) =
                p.line(ox + (x0 * u).toFloat(), oy + (y0 * u).toFloat(), ox + (x1 * u).toFloat(), oy + (y1 * u).toFloat(), (w * u).toFloat(), argb)
            // December 2026: the heavy clip: the outline filled, the inner loop left open. Built from bands, so
            // the loop is really see-through: the outer band, the tongue between the loop's two lines, and the top.
            fun heavy(argb: Int) {
                n = 0
                pt(8.425, 7.9)
                arc(12.0, 16.4, 3.575, Math.PI, 0.0)
                arc(13.25, 6.4, 2.325, 0.0, -Math.PI)
                p.polyline(clipPts, n, 2.65f * u, argb)
                ln(12.0, 15.4, 12.0, 6.4, 1.5, argb)
                ln(10.5, 6.4, 10.5, 7.1, 1.5, argb)
                ln(13.5, 6.4, 13.5, 7.4, 1.5, argb)
                p.circle(ox + 13.25f * u, oy + 6.4f * u, 1.3f * u, argb)
            }
            val lightBar = cfg.plate > 0.35
            val green = if (lightBar) 0xFF1F9D3A.toInt() else 0xFF30D158.toInt()
            when {
                r.clip == 2 -> {                                 // paused
                    wire(col)
                    p.line(ox + 5 * u, oy + 21 * u, ox + 19 * u, oy + 3 * u, 1.6f * u, 0xFFFF453A.toInt())
                }
                r.clipBang -> {                                  // the last copy didn't go across: an amber "!"
                    val amber = if (lightBar) 0xFFC25E00.toInt() else 0xFFFF9F0A.toInt()
                    ln(12.0, 4.9, 12.0, 13.9, 4.0, amber)
                    p.circle(ox + 12 * u, oy + 19 * u, 2.25f * u, amber)
                }
                r.clipProgress >= 0f -> {                        // a copy on its way: the dim clip fills from the bottom
                    wire(fade(col, 0.45))
                    val top = 21.3 - 18.55 * r.clipProgress.coerceIn(0f, 1f)
                    val big = 200f * u                           // a very large oval: its top edge is the fill line
                    p.clipOval(ox + 12 * u, oy + (top * u).toFloat() + big, big, big)
                    heavy(if (r.clipSending) col else green)
                    p.unclip()
                }
                else -> wire(col)
            }
        }
    }

    private val clipPts = FloatArray(80)

    /** The meters' ink: near white on a dark backdrop, near black on a light one (> 0.35). */
    private fun ink(cfg: LightsConfig): Int = if (cfg.plate > 0.35) 0xFF1A1A1A.toInt() else 0xFFF2F2F2.toInt()

    /** The rounded plate a chart-style meter sits on (black or white at the Backdrop's strength, 1.5 larger, radius 3),
     *  and the meter's well: the ink at 14%. */
    private fun plate(p: Painter, cfg: LightsConfig, x: Float, y: Float, w: Float, h: Float, well: Boolean = true) {
        val d = dp * barScaleNow
        if (Math.abs(cfg.plate) > 0.001) {
            val strength = Math.min(1.0, Math.abs(cfg.plate))
            p.rect(x - 1.5f * d, y - 1.5f * d, w + 3 * d, h + 3 * d, 3 * d, fade(if (cfg.plate < 0) 0xFF000000.toInt() else 0xFFFFFFFF.toInt(), strength * 0.7))
        }
        if (well) p.rect(x, y, w, h, 0f, fade(ink(cfg), 0.14))
    }
    private var barScaleNow = 1f

    /** The biggest bar size that still fits across the screen with these pieces (1.0 is normal). */
    @Volatile var barMaxScale = 3f
        private set

    /** The bar size at which the bar, with these pieces, is exactly as wide as the screen. */
    private fun barFit(pc: Pieces, r: Readings): Float {
        val d = this.dp
        val wSw = if (pc.sw) 14f else 0f
        val wEyes = if (pc.eyes) eyes.width() else 0f
        val wNet = when (pc.net) { 1 -> 30f; 2 -> 6f; else -> 0f }
        val cores = Math.max(1, coresShown.size)
        val pitch = if (cores > 12) 2f else if (cores > 8) 3f else 4f
        val wCpu = when (pc.cpu) { 1 -> cores * pitch + 1f; 2 -> 6f; 3 -> 27f; else -> 0f }
        val wClip = if (pc.clip && r.clipOn) 14f else 0f
        val parts = listOf(wSw, wEyes, wNet, wCpu, wClip).filter { it > 0 }
        val total = (parts.sum() + 9f * Math.max(0, parts.size - 1) + 16f) * d
        return if (total <= 0f || w <= 0f) 3f else w / total
    }

    /** The boost colours: green, yellow-green, yellow, orange, red; deepened on a light backdrop. */
    private fun boostColor(v: Double, light: Boolean): Int {
        val x = v.coerceIn(0.0, 1.0)
        var i = 1
        while (i < BOOST.size - 1 && BOOST[i][0] < x) i++
        val a = BOOST[i - 1]; val b = BOOST[i]
        val k = ((x - a[0]) / (b[0] - a[0])).coerceIn(0.0, 1.0)
        var r = a[1] + (b[1] - a[1]) * k; var g = a[2] + (b[2] - a[2]) * k; var bl = a[3] + (b[3] - a[3]) * k
        if (light) { r *= 0.80; g *= 0.66; bl *= 0.62 }
        return (0xFF shl 24) or (r.toInt().coerceIn(0, 255) shl 16) or (g.toInt().coerceIn(0, 255) shl 8) or bl.toInt().coerceIn(0, 255)
    }

    /** The Mac's half-round boost gauge: a crescent from 9 o'clock over the top to 3 o'clock that thickens toward
     *  full, cut by gaps, lit up to the needle in the boost colours; a dome plate behind; the needle and hub in the ink. */
    private val gPts = FloatArray(64)
    private fun gauge(p: Painter, cfg: LightsConfig, rx: Float, ry: Float, rw: Float, rh: Float, value: Double, d: Float) {
        val x = value.coerceIn(0.0, 1.0)
        val light = cfg.plate > 0.35; val ink = ink(cfg)
        val cx = rx + rw / 2; val cy = ry + rh / 2 + 5.5f * d
        val R = Math.min(rw / 2 - 0.5f * d, rh - 8 * d)
        fun ang(t: Double) = Math.toRadians(180 - 180 * t)
        if (Math.abs(cfg.plate) > 0.001) {                    // the dome: round over the top, a short foot under the hub
            val pr = R + 1.6f * d; val foot = 3.4f * d
            var n = 0
            for (k in 0..20) { val a = Math.PI - Math.PI * k / 20; gPts[n * 2] = cx + (Math.cos(a) * pr).toFloat(); gPts[n * 2 + 1] = cy - (Math.sin(a) * pr).toFloat(); n++ }
            gPts[n * 2] = cx + pr; gPts[n * 2 + 1] = cy + foot; n++
            gPts[n * 2] = cx - pr; gPts[n * 2 + 1] = cy + foot; n++
            p.polygon(gPts, n, fade(if (cfg.plate < 0) 0xFF000000.toInt() else 0xFFFFFFFF.toInt(), Math.min(1.0, Math.abs(cfg.plate)) * 0.7))
        }
        val gaps = doubleArrayOf(0.16, 0.36, 0.56, 0.74, 0.88)
        val n = 60
        for (i in 0 until n) {
            val t0 = i.toDouble() / n; val t1 = (i + 1).toDouble() / n; val tm = (t0 + t1) / 2
            if (gaps.any { Math.abs(tm - it) < 0.02 }) continue
            val wd = (1.6 + 3.4 * Math.pow(tm, 1.35)).toFloat() * d
            val a0 = ang(t0); val a1 = ang(t1) + Math.toRadians(0.6)
            var k = 0
            for (j in 0..2) { val a = a0 + (a1 - a0) * j / 2; gPts[k * 2] = cx + (Math.cos(a) * R).toFloat(); gPts[k * 2 + 1] = cy - (Math.sin(a) * R).toFloat(); k++ }
            for (j in 2 downTo 0) { val a = a0 + (a1 - a0) * j / 2; gPts[k * 2] = cx + (Math.cos(a) * (R - wd)).toFloat(); gPts[k * 2 + 1] = cy - (Math.sin(a) * (R - wd)).toFloat(); k++ }
            p.polygon(gPts, k, if (tm <= x + 0.002) boostColor(tm, light) else fade(ink, if (light) 0.2 else 0.24))
        }
        val a = ang(x); val len = R - 1.5f * d
        val tipX = cx + (Math.cos(a) * len).toFloat(); val tipY = cy - (Math.sin(a) * len).toFloat()
        val sx = (-Math.sin(a) * 1.1).toFloat() * d; val sy = (-Math.cos(a) * 1.1).toFloat() * d
        gPts[0] = cx + sx; gPts[1] = cy + sy; gPts[2] = tipX; gPts[3] = tipY; gPts[4] = cx - sx; gPts[5] = cy - sy
        p.polygon(gPts, 3, ink)
        p.circle(cx, cy, 1.8f * d, ink)
    }

    private val chartPts = FloatArray(80)
    private fun chart(p: Painter, v: FloatArray, x: Float, y: Float, cw: Float, ch: Float, argb: Int) {
        for (i in v.indices) { chartPts[i * 2] = x + cw * i / (v.size - 1); chartPts[i * 2 + 1] = y + ch - ch * v[i].coerceIn(0f, 1f) }
        p.polyline(chartPts, v.size, 1.3f * dp, argb)
    }

    companion object {
        const val UP = 0xFF56BE37.toInt()                 // the Mac's MacsBoost Green preset: upload Boost Green
        const val DOWN = 0xFF74FB4C.toInt()               // download Lime
        val BOOST = arrayOf(doubleArrayOf(0.0, 62.0, 220.0, 64.0), doubleArrayOf(0.28, 196.0, 236.0, 34.0), doubleArrayOf(0.45, 250.0, 214.0, 20.0),
            doubleArrayOf(0.66, 250.0, 128.0, 22.0), doubleArrayOf(0.82, 236.0, 34.0, 40.0), doubleArrayOf(1.0, 236.0, 30.0, 42.0))
        val FX_SECONDS = mapOf("plug" to 4.5, "unplug" to 1.2, "full" to 3.0, "low" to 3.0, "jingle" to 1.8)
        const val GW = 18          // the finger's air grid, columns by rows (portrait), as the Mac's pointer grid
        const val GH = 32
        const val EDDY_LIFE = 1.7f // seconds a whirl behind a swipe lasts
        const val EDDY_R = 55f     // its radius, dp
    }
}
