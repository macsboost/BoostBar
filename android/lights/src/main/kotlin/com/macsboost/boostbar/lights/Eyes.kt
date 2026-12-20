package com.macsboost.boostbar.lights

/**
 * The googly eyes, ported from the Mac's Eyes.swift and StatusGraphView.drawEyes: the same moods, the same poses and
 * easing, the same look (white-to-grey eyeballs with a black rim, lids with edge lines, a highlight in each pupil,
 * the sweat drop, hearts and dollar signs, and the Santa hat in December).
 *
 * What sets the moods off is Android's version of what the Mac watches:
 *  - alarmed: the CPU pegged (over 90%) for the first 6 seconds, or the battery at 10% or less off the charger
 *    (a reminder for 6 seconds each minute)
 *  - sweating: the phone running hot
 *  - angry: the CPU over 80% for 20 seconds
 *  - sad: no internet, or the battery at 15% or less off the charger
 *  - suspicious: a finger resting just beside the eyes
 *  - skeptical: a fast whip of a finger across the screen
 *  - startled: the screen touched after more than a minute untouched
 *  - bored: an eye roll now and then after 90 seconds untouched
 *  - sleepy: the lids droop from 3 minutes untouched
 *  - happy: the charger plugged in (4 seconds)
 *  - hearts: a tip (5 seconds)
 *
 * Coordinates here are the screen's: y grows downward. Pure Kotlin, so it is tested and pictured on the JVM.
 */
enum class Emotion { sleepy, alarmed, angry, sweating, happy, sad, suspicious, skeptical, startled, bored, hearts }

data class EyeFace(
    var lidTop: Float = 0f,        // fraction of the eye the upper lid covers
    var lidBottom: Float = 0f,     // ...and the lower lid
    var slant: Float = 0f,         // > 0 angry (lids lower toward the middle), < 0 sad (lower at the outside)
    var pupilScale: Float = 1f,
    var lift: Float = 0f,          // points the eyes hop up
    var smile: Boolean = false,    // happy: closed, arched eyes
    var sweat: Float = -1f,        // 0...1 = a drop sliding down beside the eyes; < 0 none
    var symbol: Int = 0,           // 1 = hearts, 2 = dollar signs, in place of the pupils
    var squintL: Float = 0f,       // one-eye squint, 0...1
    var squintR: Float = 0f
) {
    companion object {
        fun pose(e: Emotion, level: Float = 1f): EyeFace {
            val f = EyeFace()
            when (e) {
                Emotion.sleepy -> f.lidTop = 0.3f + 0.45f * level
                Emotion.alarmed -> f.pupilScale = 0.5f
                Emotion.angry -> { f.lidTop = 0.26f; f.slant = 0.3f }
                Emotion.sweating -> { f.lidTop = 0.12f; f.lidBottom = 0.22f; f.sweat = 0.3f }
                Emotion.happy -> f.smile = true
                Emotion.sad -> { f.lidTop = 0.24f; f.slant = -0.3f }
                Emotion.suspicious -> { f.lidTop = 0.42f; f.lidBottom = 0.28f }
                Emotion.skeptical -> f.squintR = level
                Emotion.startled -> { f.pupilScale = 0.45f; f.lift = 1.5f }
                Emotion.bored -> f.lidTop = 0.3f
                Emotion.hearts -> f.symbol = 1
            }
            return f
        }
    }

    /** Eases the numeric parts toward `t`; the props switch at once. */
    fun ease(t: EyeFace, k: Float) {
        fun e(a: Float, b: Float, snap: Float = 0.004f): Float { val v = a + (b - a) * k; return if (Math.abs(v - b) < snap) b else v }
        lidTop = e(lidTop, t.lidTop); lidBottom = e(lidBottom, t.lidBottom); slant = e(slant, t.slant)
        pupilScale = e(pupilScale, t.pupilScale); lift = e(lift, t.lift, 0.02f)
        squintL = e(squintL, t.squintL); squintR = e(squintR, t.squintR)
        smile = t.smile; sweat = t.sweat; symbol = t.symbol
    }
}

class Eyes {
    /** Which moods are switched on (all, as on the Mac). */
    var emotions: MutableSet<Emotion> = Emotion.values().toMutableSet()
    var googly = true
    var blinks = true
    var size = 1                     // 0 small, 1 medium, 2 large: the Mac's 9x13, 12x17, 15x20 points
    var santa = 0                    // 0 in December, 1 always, 2 never (the Mac's Santa hat setting)
    var month = 0                    // 1...12, set by the host; 0 unknown

    val face = EyeFace()
    var closed = false; private set
    private var pos = FloatArray(4)              // the pupils, x,y per eye, in points from each eye's centre
    private var vel = FloatArray(4)
    private var now = 0.0
    private var triggered: Emotion? = null; private var trigFrom = 0.0; private var trigUntil = 0.0
    private var nextBlink = 0.0; private var blinkUntil = 0.0
    private var pegSince = -1.0; private var highSince = -1.0
    private var hoverSince = -1.0
    private var nextRoll = 0.0; private var rollStart = -10.0
    private var lastIdle = 0.0
    private var skeptUntil = 0.0; private var skeptLevel = 0f; private var skeptSide = 0f
    private val trail = ArrayList<DoubleArray>()           // t, x, y of the last second's touches
    private var wasCharging: Boolean? = null
    var dizzy = 0.0                                        // seconds of a dizzy whirl left (a shake)
    private var pomAngle = 0f; private var pomVel = 0f
    private val rnd = LRand(7L)

    // where the eyes were drawn, for the finger checks
    private var midX = Float.NaN; private var midY = 0f; private var halfSpan = 0f

    /** Shows a mood for a while because something just happened (a charger, a tip...). */
    fun trigger(e: Emotion, seconds: Double, force: Boolean = false) {
        if (!force && e !in emotions) return
        triggered = e; trigFrom = now; trigUntil = now + seconds
    }

    /** A finger on the screen (screen points; pass x = NaN when it lifts). */
    fun touch(x: Float, y: Float, dp: Float) {
        if (x.isNaN()) { hoverSince = -1.0; return }
        trail.add(doubleArrayOf(now, x.toDouble() / dp, y.toDouble() / dp))
        trail.removeAll { now - it[0] > 1.0 }
        if (Emotion.skeptical in emotions && trail.size > 4) {
            var len = 0.0
            var loX = Double.MAX_VALUE; var loY = Double.MAX_VALUE; var hiX = -Double.MAX_VALUE; var hiY = -Double.MAX_VALUE
            for (k in trail.indices) {
                val p = trail[k]
                loX = Math.min(loX, p[1]); loY = Math.min(loY, p[2]); hiX = Math.max(hiX, p[1]); hiY = Math.max(hiY, p[2])
                if (k > 0 && now - p[0] <= 0.5) len += Math.hypot(p[1] - trail[k - 1][1], p[2] - trail[k - 1][2])
            }
            // a phone screen is smaller than a Mac's: a whip is a fast swipe across most of it
            val speed = len / 0.5; val span = Math.hypot(hiX - loX, hiY - loY)
            if (speed > 1400 && span > 220) { skeptLevel = Math.min(1.0, 0.45 + (speed - 1400) / 3000).toFloat(); skeptUntil = now + 1.3 }
        }
        if (now < skeptUntil && !midX.isNaN()) skeptSide = x - midX
        val near = !midX.isNaN() && Math.abs(x - midX) < halfSpan + 18 * dp && Math.abs(y - midY) < 22 * dp
        if (near) { if (hoverSince < 0) hoverSince = now } else hoverSince = -1.0
    }

    /** One step. `idle` is the seconds since the screen was last touched; `hot` the phone running hot. */
    fun step(dt: Double, r: Readings, travelX: Float, travelY: Float, tilt: Float) {
        now += dt
        dizzy = Math.max(0.0, dizzy - dt)
        // the charger plugged in: happy
        val ch = r.charging
        if (wasCharging == false && ch) trigger(Emotion.happy, 4.0)
        wasCharging = ch
        // looking: toward the finger (or the tilt), springy and a little droopy, like the Mac's googly pupils
        for (i in 0..1) {
            var tx = r.lookX * travelX; var ty = r.lookY * travelY
            if (googly) {
                ty += travelY * 0.18f                                       // googly pupils sag a little
                vel[i * 2] = (vel[i * 2] + (tx - pos[i * 2]) * 0.22f) * 0.80f
                vel[i * 2 + 1] = (vel[i * 2 + 1] + (ty - pos[i * 2 + 1]) * 0.22f) * 0.80f
                pos[i * 2] += vel[i * 2]; pos[i * 2 + 1] += vel[i * 2 + 1]
                val nx = pos[i * 2] / Math.max(travelX, 0.1f); val ny = pos[i * 2 + 1] / Math.max(travelY, 0.1f)
                val d = Math.hypot(nx.toDouble(), ny.toDouble()).toFloat()
                if (d > 1) { pos[i * 2] /= d; pos[i * 2 + 1] /= d; vel[i * 2] *= -0.5f; vel[i * 2 + 1] *= -0.5f }   // bounce off the rim
            } else { pos[i * 2] = tx; pos[i * 2 + 1] = ty }
        }
        if (dizzy > 0) {
            val left = dizzy; val angle = left * left * 7 + left * 9
            for (i in 0..1) {
                val a = angle + i * Math.PI
                val rr = (0.85 * Math.min(1.0, left / 0.4 + 0.3)).toFloat()
                pos[i * 2] = Math.cos(a).toFloat() * travelX * rr; pos[i * 2 + 1] = Math.sin(a).toFloat() * travelY * rr
                vel[i * 2] = 0f; vel[i * 2 + 1] = 0f
            }
        }
        // the mood: pose the lids, and let a few moods move the pupils themselves
        var target = EyeFace()
        var startledBlink = false
        val m = if (dizzy > 0) null else mood(r)
        if (m != null) {
            val (emotion, level) = m
            target = EyeFace.pose(emotion, level)
            when (emotion) {
                Emotion.bored -> {
                    val a = level * 2 * Math.PI
                    for (i in 0..1) { pos[i * 2] = Math.sin(a).toFloat() * travelX * 0.85f; pos[i * 2 + 1] = -Math.cos(a).toFloat() * travelY * 0.85f; vel[i * 2] = 0f; vel[i * 2 + 1] = 0f }
                }
                Emotion.sleepy -> for (i in 0..1) pos[i * 2 + 1] = Math.min(travelY, pos[i * 2 + 1] + travelY * 0.5f * level)
                Emotion.sad -> for (i in 0..1) pos[i * 2 + 1] = Math.max(pos[i * 2 + 1], travelY * 0.45f)
                Emotion.alarmed -> for (i in 0..3) pos[i] += ((rnd.next() - 0.5) * 0.7).toFloat()
                Emotion.sweating -> target.sweat = ((now / 1.6) % 1.0).toFloat()
                Emotion.skeptical -> {
                    val w = Math.min(1f, Math.abs(skeptSide) / 120f)
                    val main = level; val other = level * (1 - w) * 0.6f
                    if (skeptSide < 0) { target.squintL = main; target.squintR = other } else { target.squintR = main; target.squintL = other }
                    if (triggered == Emotion.skeptical) target.squintR = level
                }
                Emotion.startled -> {
                    val t = now - trigFrom
                    target.lift = if (t < 0.22) 1.5f else 0f
                    startledBlink = t > 0.45 && t < 0.6
                }
                Emotion.hearts -> {
                    target.symbol = if (((now - trigFrom) / 1.2).toInt() % 2 == 0) 1 else 2
                    target.pupilScale = 1 + 0.18f * Math.sin(now * 9).toFloat()
                }
                else -> {}
            }
        }
        face.ease(target, 0.28f * Math.min(2.5f, (dt * 30).toFloat()))   // the Mac steps at 30 a second
        var shut = startledBlink
        if (blinks && !shut && !face.smile) {
            if (nextBlink == 0.0) nextBlink = now + 3 + rnd.next() * 5
            if (now >= nextBlink) { blinkUntil = now + 0.13; nextBlink = now + 3.5 + rnd.next() * 5.5 }
            shut = now < blinkUntil
        }
        closed = shut
        // the Santa hat's pom: its weight pulls it straight down, and the phone's tilt swings it
        val f = dt.toFloat()
        pomVel += (-70 * Math.sin(pomAngle.toDouble()).toFloat() + tilt * 40) * f
        pomVel = (pomVel * Math.exp(-1.5 * dt).toFloat()).coerceIn(-16f, 16f)
        pomAngle += pomVel * f
        if (pomAngle > 0.35f) { pomAngle = 0.35f; pomVel *= -0.55f }
        if (pomAngle < -1.3f) { pomAngle = -1.3f; pomVel *= -0.55f }
    }

    private fun mood(r: Readings): Pair<Emotion, Float>? {
        val idle = r.idle
        if (lastIdle > 60 && idle < 1) trigger(Emotion.startled, 0.9)            // woken after a long pause
        lastIdle = idle
        triggered?.let { if (now < trigUntil) return it to 1f else triggered = null }
        if (Emotion.skeptical in emotions && now < skeptUntil)
            return Emotion.skeptical to skeptLevel * Math.min(1.0, (skeptUntil - now) / 0.5).toFloat()
        val load = if (r.cores.isEmpty()) 0f else r.cores.average().toFloat()
        if (load > 0.9f) { if (pegSince < 0) pegSince = now } else pegSince = -1.0
        if (load > 0.8f) { if (highSince < 0) highSince = now } else if (load < 0.7f) highSince = -1.0
        val pct = if (r.battery < 0) 100 else r.battery
        fun on(e: Emotion) = e in emotions
        if (on(Emotion.alarmed)) {
            if (pegSince >= 0 && now - pegSince < 6) return Emotion.alarmed to 1f
            if (!r.charging && pct <= 10 && (r.wall % 60.0) < 6) return Emotion.alarmed to 1f
        }
        if (on(Emotion.sweating) && r.hot) return Emotion.sweating to 1f
        if (on(Emotion.angry) && highSince >= 0 && now - highSince > 20) return Emotion.angry to 1f
        if (on(Emotion.sad) && (r.online == 2 || (!r.charging && pct <= 15))) return Emotion.sad to 1f
        if (on(Emotion.suspicious) && hoverSince >= 0 && now - hoverSince > 1.2) return Emotion.suspicious to 1f
        if (on(Emotion.bored) && idle > 90) {
            if (nextRoll == 0.0) nextRoll = now + 4 + rnd.next() * 11
            if (now >= nextRoll) { rollStart = now; nextRoll = now + 25 + rnd.next() * 25 }
            if (now - rollStart < 1.6) return Emotion.bored to ((now - rollStart) / 1.6).toFloat()
        } else nextRoll = 0.0
        if (on(Emotion.sleepy) && idle > 180) return Emotion.sleepy to Math.min(1.0, (idle - 180) / 420).toFloat()
        return null
    }

    // ---- drawing ----

    fun santaOn() = santa == 1 || (santa == 0 && month == 12)

    /** The eyes' size in points: (width, height). */
    fun dims(): FloatArray = when (size) { 0 -> floatArrayOf(9f, 13f); 2 -> floatArrayOf(15f, 20f); else -> floatArrayOf(12f, 17f) }

    /** How wide the eyes are (with room for the hat's pom), in points. */
    fun width(): Float {
        val d = dims(); var w = d[0] * 2 + 1
        if (santaOn()) { val pom = Math.max(2.2f, d[0] * 0.22f); w += Math.ceil(pom * 0.6 + d[1] * 0.62 * Math.sin(0.35) + pom + 0.5).toFloat() }
        return w
    }

    fun travel(): FloatArray { val d = dims(); val pr = d[0] * 0.27f; return floatArrayOf(d[0] / 2 - pr - 1, d[1] / 2 - pr - 1) }

    /** Draw the eyes with their left edge at x, in a bar from `top` that is `h` tall (all in pixels; `s` = pixels a point). */
    fun draw(p: Painter, x: Float, top: Float, h: Float, s: Float) {
        val d = dims(); val ew = d[0] * s; val eh = Math.min(d[1], h / s - 2) * s
        val ey = top + (h - eh) / 2
        val lift = Math.min(face.lift * s, ey - top)
        val tr = travel()
        midX = x + ew + 0.5f * s; midY = ey + eh / 2; halfSpan = ew / 2 + 0.5f * s + tr[0] * s + 6 * s
        val pr = d[0] * 0.27f * s * face.pupilScale
        for (i in 0..1) {
            val l = x + i * (ew + s); val t = ey - lift
            val cx = l + ew / 2; val cy = t + eh / 2; val rx = ew / 2 - 0.5f * s; val ry = eh / 2 - 0.5f * s
            if (face.smile && !closed) {
                p.gradientOval(cx, cy, rx, ry, 0xFFFFFFFF.toInt(), 0xFFDBDBDB.toInt())
                // happy: closed, arched eyes (an arch over the middle)
                curve(p, l + 2 * s, cy + eh * 0.08f, l + ew * 0.3f, cy - eh * 0.3f, l + ew - ew * 0.3f, cy - eh * 0.3f, l + ew - 2 * s, cy + eh * 0.08f,
                    Math.max(1.4f * s, ew * 0.13f), 0xFF000000.toInt())
            } else if (closed) {
                p.oval(cx, cy, rx, ry, 0f, 0xFFD9D9D9.toInt())
                curve(p, l + 1.5f * s, cy, l + ew * 0.3f, cy + eh * 0.18f, l + ew - ew * 0.3f, cy + eh * 0.18f, l + ew - 1.5f * s, cy, 1.2f * s, 0xFF000000.toInt())
            } else {
                p.gradientOval(cx, cy, rx, ry, 0xFFFFFFFF.toInt(), 0xFFD1D1D1.toInt())
                val pcx = if (face.symbol != 0) cx else cx + pos[i * 2] * s
                val pcy = if (face.symbol != 0) cy else cy + pos[i * 2 + 1] * s
                when (face.symbol) {
                    1 -> heart(p, pcx, pcy, pr * 1.25f)
                    2 -> p.text("$", pcx, pcy, pr * 3.2f, 0xFF1A8C29.toInt())
                    else -> {
                        p.circle(pcx, pcy, pr, 0xFF000000.toInt())
                        val g = Math.max(pr * 0.35f, 0.8f * s)
                        p.oval(pcx - pr * 0.45f + g / 2, pcy - pr * 0.15f - g / 2, g / 2, g / 2, 0f, 0xE6FFFFFF.toInt())
                    }
                }
                // a one-eye squint (skeptical) closes this eye's lids further than the mood's own
                val sq = if (i == 0) face.squintL else face.squintR
                val lt = Math.max(face.lidTop, sq * 0.62f); val lb = Math.max(face.lidBottom, sq * 0.42f)
                if (lt > 0.01f || lb > 0.01f) {
                    p.clipOval(cx, cy, rx, ry)
                    val lid = 0xFFC7C7C7.toInt()
                    if (lt > 0.01f) {
                        val innerIsRight = i == 0
                        val inner = Math.max(0f, lt + face.slant); val outer = Math.max(0f, lt - face.slant * 0.6f)
                        val yL = t + eh * (if (innerIsRight) outer else inner)
                        val yR = t + eh * (if (innerIsRight) inner else outer)
                        p.polygon(floatArrayOf(l, t - s, l + ew, t - s, l + ew, yR, l, yL), 4, lid)
                        p.line(l, yL, l + ew, yR, (if (Math.abs(face.slant) > 0.05f) 1.5f else 1f) * s, 0xFF000000.toInt())
                    }
                    if (lb > 0.01f) {
                        val yb = t + eh - eh * lb
                        p.rect(l, yb, ew, t + eh + s - yb, 0f, lid)
                        p.line(l, yb, l + ew, yb, s, 0xFF000000.toInt())
                    }
                    p.unclip()
                }
            }
            p.strokeOval(cx, cy, rx, ry, s, 0xD9000000.toInt())
        }
        if (face.sweat >= 0) {
            // a sweat drop sliding down beside the right eye
            val l = x + ew + s; val t = ey - lift
            val w = Math.max(2.6f * s, ew * 0.26f); val hg = w * 1.5f
            val dx = l + ew - w * 0.55f; val dy = t + hg * 0.6f - hg + face.sweat * eh * 0.45f
            val a = (255 * (1 - Math.max(0f, face.sweat - 0.7f) / 0.3f)).toInt().coerceIn(0, 255)
            val pts = FloatArray(80); var n = 0
            fun add(px: Float, py: Float) { if (n < 40) { pts[n * 2] = px; pts[n * 2 + 1] = py; n++ } }
            // the tip at the top, the round at the bottom
            bez(dx + w / 2, dy, dx + w * 1.25f, dy + hg * 0.65f, dx + w, dy + hg, dx + w / 2, dy + hg, 12, ::add)
            bez(dx + w / 2, dy + hg, dx, dy + hg, dx - w * 0.25f, dy + hg * 0.65f, dx + w / 2, dy, 12, ::add)
            p.polygon(pts, n, (a shl 24) or 0x59B8FF)
        }
        if (santaOn()) hat(p, x, ey - lift, ew, eh, top, s)
    }

    private fun hat(p: Painter, x: Float, eyeTop: Float, ew: Float, eh: Float, barTop: Float, s: Float) {
        val pom = Math.max(2.2f, dims()[0] * 0.22f) * s
        val bh = Math.max(3f * s, Math.round(eh / s * 0.26f) * s)
        val bTop = Math.max(eyeTop - s, barTop + 0.5f * s)            // the brim's top edge
        val bl = x - s; val bw = ew * 2 + s + 2 * s
        val red = 0xFFD4121A.toInt(); val dark = 0xFF73050D.toInt()
        // the crown, up to the top of the bar
        val ceil = barTop
        if (bTop > ceil + 0.75f * s) {
            val pts = FloatArray(60); var n = 0
            bez(bl + s, bTop + s, bl + bw * 0.2f, bTop - (bTop - ceil) * 2.2f, bl + bw - bw * 0.1f, bTop - (bTop - ceil) * 2.0f, bl + bw - 0.5f * s, bTop + s, 20) { a, b -> if (n < 30) { pts[n * 2] = Math.max(a, bl); pts[n * 2 + 1] = Math.max(b, ceil); n++ } }
            p.polygon(pts, n, red)
        }
        // the tail, down to the pom wherever the tilt has swung it
        val len = Math.min(eh * 0.62f, 12f * s)
        val pvx = x + ew * 2 + s + pom * 0.6f; val pvy = bTop + bh * 0.35f
        val cxp = pvx + len * Math.sin(pomAngle.toDouble()).toFloat(); val cyp = pvy + len * Math.cos(pomAngle.toDouble()).toFloat()
        val tw = Math.max(2f * s, bh * 0.62f)
        val sx = x + ew + s + ew / 2 + ew * 0.15f
        curve(p, sx, bTop + 0.8f * s, pvx + 0.5f * s, Math.max(bTop - 0.8f * s, ceil + 0.6f * s), pvx + (cxp - pvx) * 0.4f, pvy + (cyp - pvy) * 0.4f, cxp, cyp, tw + 0.8f * s, dark)
        curve(p, sx, bTop + 0.8f * s, pvx + 0.5f * s, Math.max(bTop - 0.8f * s, ceil + 0.6f * s), pvx + (cxp - pvx) * 0.4f, pvy + (cyp - pvy) * 0.4f, cxp, cyp, tw, red)
        // the brim: a row of puffs
        val dd = bh + 0.6f * s; val n = Math.max(3, Math.round(bw / (bh * 0.8f)))
        val my = bTop + bh / 2
        for (k in 0 until n) {
            val pcx = bl + dd / 2 + (bw - dd) * k / (n - 1)
            val pcy = my - (if (k % 2 == 0) 0f else 0.35f * s)
            p.circle(pcx, pcy, dd / 2 + 0.5f * s, 0x8C595959.toInt())
        }
        for (k in 0 until n) {
            val pcx = bl + dd / 2 + (bw - dd) * k / (n - 1)
            val pcy = my - (if (k % 2 == 0) 0f else 0.35f * s)
            p.gradientOval(pcx, pcy, dd / 2, dd / 2, 0xFFFFFFFF.toInt(), 0xFFD6D6D6.toInt())
        }
        // the pom
        p.circle(cxp, cyp, pom + 0.5f * s, 0x8C595959.toInt())
        p.gradientOval(cxp, cyp, pom, pom, 0xFFFFFFFF.toInt(), 0xFFD1D1D1.toInt())
    }

    private fun heart(p: Painter, cx: Float, cy: Float, sz: Float) {
        val pts = FloatArray(100); var n = 0
        val add = { a: Float, b: Float -> if (n < 50) { pts[n * 2] = a; pts[n * 2 + 1] = b; n++ } }
        // the Mac's heart, turned for a y-down screen: the point at the bottom
        bez(cx, cy + sz, cx - sz * 0.5f, cy + sz * 0.55f, cx - sz, cy + sz * 0.15f, cx - sz, cy - sz * 0.25f, 12, add)
        bez(cx - sz, cy - sz * 0.25f, cx - sz, cy - sz * 0.95f, cx - sz * 0.15f, cy - sz * 0.95f, cx, cy - sz * 0.45f, 12, add)
        bez(cx, cy - sz * 0.45f, cx + sz * 0.15f, cy - sz * 0.95f, cx + sz, cy - sz * 0.95f, cx + sz, cy - sz * 0.25f, 12, add)
        bez(cx + sz, cy - sz * 0.25f, cx + sz, cy + sz * 0.15f, cx + sz * 0.5f, cy + sz * 0.55f, cx, cy + sz, 12, add)
        p.polygon(pts, n, 0xFFED1C3D.toInt())
    }

    private fun curve(p: Painter, x0: Float, y0: Float, x1: Float, y1: Float, x2: Float, y2: Float, x3: Float, y3: Float, w: Float, argb: Int) {
        var px = x0; var py = y0
        bez(x0, y0, x1, y1, x2, y2, x3, y3, 12) { a, b -> if (a != x0 || b != y0) { p.line(px, py, a, b, w, argb); px = a; py = b } }
    }

    private inline fun bez(x0: Float, y0: Float, x1: Float, y1: Float, x2: Float, y2: Float, x3: Float, y3: Float, steps: Int, out: (Float, Float) -> Unit) {
        for (k in 0..steps) {
            val t = k.toFloat() / steps; val u = 1 - t
            out(u * u * u * x0 + 3 * u * u * t * x1 + 3 * u * t * t * x2 + t * t * t * x3,
                u * u * u * y0 + 3 * u * u * t * y1 + 3 * u * t * t * y2 + t * t * t * y3)
        }
    }
}
