// BoostBar for Android. Copyright (c) 2026 Mac McAlpine / MacsBoost. MIT License (see the LICENSE file at the top).
package com.macsboost.boostbar.lights

/** Checks that need no screen: the pattern engine against the desktop's numbers, the layout, the motion, the settings. */
object LightsSelfTest {
    class Report(val lines: List<String>, val ok: Boolean) { override fun toString() = lines.joinToString("\n") }

    private class Count : Painter {
        var shapes = 0; var bad = 0
        private fun ok(vararg v: Float) { shapes++; if (v.any { it.isNaN() || it.isInfinite() }) bad++ }
        override fun polyline(pts: FloatArray, count: Int, width: Float, argb: Int) = ok(*pts.copyOf(count * 2))
        override fun line(x0: Float, y0: Float, x1: Float, y1: Float, width: Float, argb: Int) = ok(x0, y0, x1, y1)
        override fun circle(cx: Float, cy: Float, r: Float, argb: Int) = ok(cx, cy, r)
        override fun oval(cx: Float, cy: Float, rx: Float, ry: Float, degrees: Float, argb: Int) = ok(cx, cy, rx, ry, degrees)
        override fun rect(x: Float, y: Float, w: Float, h: Float, radius: Float, argb: Int) = ok(x, y, w, h)
    }

    fun run(): Report {
        val lines = ArrayList<String>()
        var ok = true
        fun check(name: String, f: () -> Boolean) {
            val pass = try { f() } catch (x: Throwable) { lines.add("  $name: $x"); false }
            lines.add((if (pass) "PASS " else "FAIL ") + name); if (!pass) ok = false
        }
        for (p in LightPattern.values()) {
            val got = LightEngine.desktopRun(p)
            check("pattern ${p.name} matches the Mac and Windows (${LightEngine.DESKTOP_CHECKSUMS[p]})") { got == LightEngine.DESKTOP_CHECKSUMS[p] }
        }
        // the shared string (for lights in step with the desktop): the numbers every platform must get
        for ((pat, ms, want) in listOf(Triple(1, 25_000L, 484435509L), Triple(0, 125_000L, 385356785L), Triple(3, 601_500L, 625796322L), Triple(6, 59_990L, 528581350L))) {
            val got = SharedString.vector(pat, ms)
            check("shared string, pattern $pat after $ms ms ($want)") { got == want }
        }
        check("shared string: joining late lands on the same lights as running all along") {
            val s = LightsState(n = 1, by = "a", pattern = 0, seed = 77, t0 = 5000)
            val a = SharedString(); a.advance(s, 705_000)
            val b = SharedString(); var t = 5000L; while (t < 705_000) { b.advance(s, t); t += 16 }; b.advance(s, 705_000)
            a.engine.checksum == b.engine.checksum
        }
        check("every pattern and palette keeps every bulb in range") {
            LightPattern.values().all { pat -> LightPalette.values().all { pal ->
                val e = LightEngine(7); e.resize(45); e.pattern = pat; e.palette = pal
                (0 until 300).all { e.step(1.0 / 30); e.leds.all { it.b in 0.0..1.0001 && it.c.r in -0.01..255.01 && it.c.g in -0.01..255.01 && it.c.b in -0.01..255.01 } }
            } }
        }
        check("the Show goes through all seven patterns") {
            val e = LightEngine(7); e.resize(30); val seen = HashSet<LightPattern>()
            for (i in 0 until (LightEngine.SHOW_SECONDS * 7.5 * 12).toInt()) { e.step(1.0 / 12); seen.add(e.showing) }
            seen.size == 7
        }
        val cfg = LightsConfig()
        val r = Readings().also { it.cores = FloatArray(8) { i -> i / 8f } }
        fun scene(pc: Pieces, w: Int = 1080, h: Int = 2400): Scene { val s = Scene(1); s.layout(w, h, 2.625f, 84f, 110f, pc); return s }
        check("a top string: bulbs evenly along the top, inside the screen") {
            val s = scene(Pieces(lights = 1))
            s.bulbs.size in 12..20 && s.bulbs.all { it.ax in 0f..1080f && it.ay in 84f..140f } && s.engine.count == s.bulbs.size
        }
        check("all round: bulbs up both sides and across the top, none along the bottom unless asked") {
            val a = scene(Pieces(lights = 2)); val b = scene(Pieces(lights = 2, bottom = true))
            a.bulbs.size > 60 && a.bulbs.all { it.ax in 0f..1080f && it.ay in 0f..2400f } && a.bulbs.none { it.ay > 2400 - 150 } &&
                b.bulbs.size > a.bulbs.size && b.bulbs.any { it.ay > 2400 - 60 }
        }
        check("wires hidden: every bulb sits at the edge and does not swing") {
            val s = scene(Pieces(lights = 2, wires = false))
            for (i in 0 until 60) s.step(1.0 / 30, 0.7f, 0.7f, Pieces(lights = 2, wires = false), cfg)
            s.bulbs.all { !it.fixedAngle.isNaN() && it.angle == it.fixedAngle }
        }
        check("tilt: the bulbs swing toward down and settle there") {
            val pc = Pieces(lights = 1); val s = scene(pc)
            for (i in 0 until 300) s.step(1.0 / 30, 0.5f, 0.866f, pc, cfg)
            s.bulbs.all { Math.abs(it.angle - 30f) < 1.5f }
        }
        check("a knock sets the bulbs swinging, and they come to rest") {
            val pc = Pieces(lights = 1); val s = scene(pc)
            s.knock(1f); s.step(1.0 / 30, 0f, 1f, pc, cfg)
            val moving = s.bulbs.any { Math.abs(it.vel) > 20 }
            for (i in 0 until 600) s.step(1.0 / 30, 0f, 1f, pc, cfg)
            moving && s.bulbs.all { Math.abs(it.angle) < 1f }
        }
        check("everything draws without a bad number, in every place, style and effect") {
            var good = true
            for (lights in 0..2) for (wires in listOf(true, false)) for (net in 0..2) for (cpu in 0..3) for (fx in listOf("", "plug", "unplug", "full", "low", "jingle")) {
                val pc = Pieces(lights, false, wires, true, true, true, net, cpu)
                val s = scene(pc); val c = Count()
                if (fx.isNotEmpty()) s.effect(fx, 0.6)
                for (i in 0 until 8) s.step(1.0 / 30, 0.1f, 0.99f, pc, cfg)
                s.draw(c, pc, cfg, r)
                if (c.bad != 0 || c.shapes == 0) good = false
            }
            good
        }
        check("the switch reports where it is only while it is shown") {
            val on = Pieces(lights = 1, sw = true); val s = scene(on); s.step(0.03, 0f, 1f, on, cfg); s.draw(Count(), on, cfg, r)
            val shown = s.switchRect[2] > s.switchRect[0] && s.switchRect[3] > s.switchRect[1]
            val off = Pieces(lights = 1, eyes = true); s.draw(Count(), off, cfg, r)
            shown && s.switchRect.all { it == 0f }
        }
        check("lights off: no bulb is lit and the snow stops") {
            val pc = Pieces(lights = 1, snow = true); val s = scene(pc); val c2 = LightsConfig().also { it.power = false }
            for (i in 0 until 900) s.step(1.0 / 30, 0f, 1f, pc, c2)
            var lit = 0
            s.draw(object : Painter by Count() { override fun circle(cx: Float, cy: Float, r: Float, argb: Int) { if (r > 20f) lit++ } }, pc, c2, r)
            lit == 0
        }
        check("settings survive being saved and read back") {
            val a = LightsConfig(); a.applyLook("quiet"); a.apps = Pieces(1, false, true, false, true, false, 2, 3, 0.8); a.lockSame = false; a.power = false; a.speed = 0.3
            val b = LightsConfig.fromMap(a.toMap())
            b.toMap() == a.toMap() && b.palette == LightPalette.warm && b.apps.cpu == 3 && !b.power && LightsConfig.fromMap(mapOf("home" to "junk")).home.lights == 2
        }
        check("the lock screen follows home, dimmer and without eyes or meters, until it is set up on its own") {
            val c = LightsConfig(); val l = c.of(Place.lock)
            val same = l.lights == c.home.lights && !l.eyes && l.net == 0 && l.cpu == 0 && !l.sw && l.brightness < c.home.brightness
            c.lockSame = false; c.lock = Pieces(lights = 1, eyes = true)
            same && c.of(Place.lock).eyes && c.of(Place.lock).lights == 1
        }
        check("nothing is drawn over other apps until it is chosen") { !LightsConfig().apps.anything }
        lines.add(if (ok) "PASS lights self-test" else "FAIL lights self-test")
        return Report(lines, ok)
    }
}
