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
        override fun polygon(pts: FloatArray, count: Int, argb: Int) = ok(*pts.copyOf(count * 2))
        override fun gradientOval(cx: Float, cy: Float, rx: Float, ry: Float, top: Int, bottom: Int) = ok(cx, cy, rx, ry)
        override fun strokeOval(cx: Float, cy: Float, rx: Float, ry: Float, width: Float, argb: Int) = ok(cx, cy, rx, ry)
        override fun clipOval(cx: Float, cy: Float, rx: Float, ry: Float) { clips++; ok(cx, cy, rx, ry) }
        override fun unclip() { clips-- }
        override fun text(s: String, cx: Float, cy: Float, size: Float, argb: Int) = ok(cx, cy, size)
        var clips = 0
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
        // lights in step across machines (docs/lights-sync.md): the numbers every platform must get
        check("sync sums: mix and slot seed") {
            SyncMath.mix(1) == -7995527694508729151L && SyncMath.mix(-5) == 1635312068028924514L && SyncMath.slotSeed(14267460) == 7914713528346773657L
        }
        val T = 1_797_700_000_000L
        for (v in listOf(longArrayOf(1, 0, T, 332072219), longArrayOf(0, 0, T + 100_000, 651391261),
                         longArrayOf(3, T + 40_000, T + 65_500, 505428525), longArrayOf(6, T - 500_000, T + 125_990, 295107619))) {
            val got = SharedString.vector(v[0].toInt(), v[1], v[2])
            check("shared string: pattern ${v[0]} at UTC ${v[2]} (${v[3]})") { got == v[3] }
        }
        check("shared string: joining late lands on the same lights as running all along") {
            val s = LightSettings(4, "a", true, 0, 0, 50, 70, T + 3000)
            val a = SharedString(); a.advance(s, T + 300_000)
            val b = SharedString(); var t = T; while (t < T + 300_000) { b.advance(s, t); t += 16 }; b.advance(s, T + 300_000)
            a.engine.checksum == b.engine.checksum
        }
        check("shared string: two machines that never met, with the same settings, show the same lights") {
            val a = SharedString(); val b = SharedString()
            a.advance(LightSettings(1, "a", true, 2, 3, 60, 80, T - 900_000), T + 77_777)
            b.advance(LightSettings(9, "zz", true, 2, 3, 60, 80, T - 5_000_000), T + 77_777)
            a.engine.checksum == b.engine.checksum
        }
        check("settings: the newest change wins, then the larger machine id; they survive a message") {
            val a = LightSettings(3, "aa", false, 2, 5, 37, 91, 123456789012L)
            val b = LightSettings.fromMap(a.toMap())!!
            LightSettings(4, "aa").newerThan(a) && LightSettings(3, "ab").newerThan(a) && !a.newerThan(a) &&
                b.same(a) && b.n == 3L && b.by == "aa" && b.at == a.at && LightSettings.fromMap(mapOf("k" to "set")) == null
        }
        val mesh = Net(listOf("a" to 0L, "b" to 0L, "c" to 0L)); mesh.linkAll(); mesh.run(3000)
        check("three machines meet and settle on one set of settings and the same lights") {
            mesh.nodes.values.map { it.sync.cur.n to it.sync.cur.by }.toSet().size == 1 && mesh.nodes.values.map { it.sync.engine().checksum }.toSet().size == 1
        }
        check("a change lands on the same step everywhere, and is not sent back") {
            val before = mesh.sent("set"); val ap = mesh.nodes["a"]!!.applied
            mesh.nodes["c"]!!.local = LightSettings(0, "c", true, 3, 4, 80, 60, 0); mesh.run(2000)
            val sets = mesh.sent("set") - before
            val sums = mesh.nodes.values.map { it.sync.engine().checksum }.toSet()
            sets == 2 && sums.size == 1 && mesh.nodes.values.all { it.sync.cur.pattern == 3 && it.sync.cur.by == "c" } &&
                mesh.nodes["a"]!!.applied == ap + 1 && mesh.nodes["c"]!!.applied == 0
        }
        check("a slider dragged for two seconds sends at most three changes a second") {
            val before = mesh.sent("set"); val c = mesh.nodes["b"]!!
            for (i in 0 until 100) { c.local = LightSettings(0, "b", true, 3, 4, 20 + i % 70, 60, 0); mesh.run(20) }
            mesh.run(1500)
            val per = (mesh.sent("set") - before) / 2          // each change goes to two members
            per in 2..8 && mesh.nodes.values.all { it.sync.cur.speed == c.local!!.speed }
        }
        check("a machine leaving changes nothing for the others") {
            val g = mesh.nodes["b"]!!.sync.engine().checksum
            mesh.drop("a"); val after = mesh.nodes["b"]!!.sync.engine().checksum
            mesh.run(1000)
            g == after && mesh.nodes.values.map { it.sync.engine().checksum }.toSet().size == 1
        }
        check("a machine that joins late takes the group's settings and shows the same lights") {
            val n = Net(listOf("a" to 0L, "b" to 0L)); n.linkAll(); n.run(2000)
            n.nodes["b"]!!.local = LightSettings(0, "b", true, 6, 2, 30, 90, 0); n.run(200_000)
            n.add("z", 0L, LightSettings(0, "z", true, 1, 1, 50, 70, 0)); n.link("z", "a"); n.link("z", "b"); n.run(2000)
            n.nodes["z"]!!.sync.cur.pattern == 6 && n.nodes.values.map { it.sync.engine().checksum }.toSet().size == 1
        }
        check("nothing at all is sent while nothing changes") {
            val n = Net(listOf("a" to 0L, "b" to 70L)); n.linkAll(); n.run(5_000)
            val before = n.count; n.run(1_800_000, 100)
            n.count == before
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
        // the snow: gravity (the tilt), the weather's wind on top, a knock, and a finger stirring it, as on the Mac
        val dpT = 2.625f
        fun settle(s: Scene, pc: Pieces, gx: Float, gy: Float, n: Int = 90) { for (i in 0 until n) s.step(1.0 / 30, gx, gy, pc, cfg) }
        check("tilting the phone sends the snow downhill, and the weather's wind blows it on top of the tilt") {
            val pc = Pieces(lights = 0, snow = true)
            val flat = scene(pc); settle(flat, pc, 0f, 1f)
            val right = scene(pc); settle(right, pc, 0.6f, 0.8f)
            val left = scene(pc); settle(left, pc, -0.6f, 0.8f)
            val windy = scene(pc); windy.weatherDrift = 80f; settle(windy, pc, 0.6f, 0.8f)
            val f = flat.snowMotion()[0] / dpT; val r = right.snowMotion()[0] / dpT; val l = left.snowMotion()[0] / dpT; val w = windy.snowMotion()[0] / dpT
            flat.snowMotion()[2] > 50 && r > f + 25 && l < f - 25 && w > r + 25 && right.snowMotion()[1] < flat.snowMotion()[1]
        }
        check("the weather's wind follows the Mac's rule: from the west it carries the snow right, from the east left, capped") {
            fun drift(speed: Double, from: Double) = Math.max(-120.0, Math.min(120.0, -Math.sin(from * Math.PI / 180) * speed * 12))
            drift(5.0, 270.0) > 59 && drift(5.0, 90.0) < -59 && Math.abs(drift(5.0, 0.0)) < 1e-9 && drift(40.0, 270.0) == 120.0
        }
        check("a knock throws the snow about, then it settles back into falling") {
            val pc = Pieces(lights = 0, snow = true); val s = scene(pc); settle(s, pc, 0f, 1f)
            val before = Math.abs(s.snowMotion()[0]) + Math.abs(s.snowStirNear(540f, 1200f, 5000f))
            s.knock(1f); val hit = s.snowStirNear(540f, 1200f, 5000f)
            settle(s, pc, 0f, 1f, 60)
            hit > before + 60 * dpT && s.snowStirNear(540f, 1200f, 5000f) < hit / 4
        }
        check("a finger swiped across the screen stirs the snow near it, not the snow far from it, and only when allowed") {
            val pc = Pieces(lights = 0, snow = true, sw = false)
            fun swipe(on: Boolean): FloatArray {
                val s = scene(pc); s.stir = on; settle(s, pc, 0f, 1f)
                for (i in 0..12) { s.finger(100f + i * 70f, 1200f); s.step(1.0 / 30, 0f, 1f, pc, cfg) }
                s.finger(Float.NaN, 0f)
                return floatArrayOf(s.snowStirNear(700f, 1200f, 90 * dpT), s.snowStirNear(540f, 300f, 90 * dpT))
            }
            val on = swipe(true); val off = swipe(false)
            on[0] > 40 * dpT && on[0] > on[1] * 3 && off[0] < on[0] / 3
        }
        check("settings survive being saved and read back") {
            val a = LightsConfig(); a.applyLook("quiet"); a.apps = Pieces(1, false, true, false, true, false, 2, 3, 0.8); a.lockSame = false; a.power = false; a.speed = 0.3
            val b = LightsConfig.fromMap(a.toMap())
            b.toMap() == a.toMap() && b.palette == LightPalette.warm && b.apps.cpu == 3 && !b.power && LightsConfig.fromMap(mapOf("home" to "junk")).home.lights == 2
        }
        check("the lock screen follows home, dimmer and without eyes or meters, until it is set up on its own") {
            val c = LightsConfig(); val l = c.of(Place.lock, 12)          // in December: outside it Holiday mode takes the lights down
            val same = l.lights == c.home.lights && !l.eyes && l.net == 0 && l.cpu == 0 && !l.sw && l.brightness < c.home.brightness
            c.lockSame = false; c.lock = Pieces(lights = 1, eyes = true)
            same && c.of(Place.lock, 12).eyes && c.of(Place.lock, 12).lights == 1
        }
        check("Holiday mode: on in December by this phone's clock (30 Nov 23:59 off, 1 Dec 00:00 on), or on or off all year") {
            val cal = java.util.Calendar.getInstance(); cal.clear(); cal.set(2026, java.util.Calendar.NOVEMBER, 30, 23, 59, 0)
            val nov = LightsConfig.monthOf(cal.timeInMillis); cal.set(2026, java.util.Calendar.DECEMBER, 1, 0, 0, 0)
            val dec = LightsConfig.monthOf(cal.timeInMillis); cal.set(2027, java.util.Calendar.JANUARY, 1, 0, 0, 0)
            val jan = LightsConfig.monthOf(cal.timeInMillis)
            val c = LightsConfig()
            val auto = c.holiday == 0 && !c.holidayActive(nov) && c.holidayActive(dec) && !c.holidayActive(jan)
            c.holiday = 1; val on = c.holidayActive(nov) && c.holidayActive(jan)
            c.holiday = 2; val off = !c.holidayActive(dec)
            auto && on && off && nov == 11 && dec == 12 && jan == 1
        }
        check("Holiday mode is kept, and settings saved before it existed read as In December") {
            val c = LightsConfig(); c.holiday = 2
            val back = LightsConfig.fromMap(c.toMap()).holiday
            val old = LightsConfig.fromMap(c.toMap().filterKeys { it != "holiday" }).holiday
            back == 2 && old == 0
        }
        check("Holiday mode off takes down the lights, wires, snow and wall switch in every place, and keeps the bar") {
            val c = LightsConfig(); c.apps = Pieces(lights = 2, snow = true, sw = true, net = 2, cpu = 1); c.holiday = 2
            val all = Place.values().all { p -> val pc = c.of(p, 12); pc.lights == 0 && !pc.snow && !pc.sw }
            val bar = c.of(Place.home, 12).let { it.eyes && it.net == 1 && it.cpu == 1 } && c.of(Place.apps, 12).let { it.net == 2 && it.cpu == 1 }
            val kept = c.home.lights == 2 && c.home.snow && c.home.sw          // the choices are kept for when it comes back on
            c.holiday = 0
            val back = c.of(Place.home, 12).lights == 2 && c.of(Place.home, 11).lights == 0
            // nothing at all is drawn for a screen of lights and snow while it is off: no bulb, wire, flake or switch
            c.holiday = 2; c.home = Pieces(lights = 2, snow = true, sw = true)
            val s = scene(c.of(Place.home, 11))
            for (i in 0 until 60) s.step(1.0 / 30, 0f, 1f, c.of(Place.home, 11), c)
            val drawn = Count(); s.draw(drawn, c.of(Place.home, 11), c, Readings())
            all && bar && kept && back && drawn.shapes == 0
        }
        check("the Santa hat follows Holiday mode, unless it is set to Always or Never") {
            val c = LightsConfig()
            val follows = c.santaFor(12) == 1 && c.santaFor(11) == 2
            c.holiday = 2; c.santa = 1; val always = c.santaFor(12) == 1
            c.santa = 2; c.holiday = 1; val never = c.santaFor(12) == 2
            follows && always && never
        }
        check("the bar starts at 180%, settings from before keep a chosen size, and the biggest size fits the screen's width exactly") {
            val fresh = LightsConfig().barSize == 1.8
            val old = LightsConfig.fromMap(LightsConfig().also { it.barSize = 1.0 }.toMap().filterKeys { it != "barSizeChosen" }).barSize == 1.8
            val chosen = LightsConfig.fromMap(LightsConfig().also { it.barSize = 1.0 }.toMap()).barSize == 1.0
            val c = LightsConfig(); c.barSize = 8.0
            val pc = Pieces(lights = 0, sw = true, eyes = true, net = 1, cpu = 1)
            val s = scene(pc)
            s.step(1.0 / 30, 0f, 1f, pc, c); s.draw(Count(), pc, c, Readings())
            val wide = s.barRect[2] - s.barRect[0]
            fresh && old && chosen && s.barMaxScale > 1.8f && wide <= 1080f + 1f && wide >= 1080f - 2f
        }
        check("nothing is drawn over other apps until it is chosen") { !LightsConfig().apps.anything }
        check("the snow and lights step 30 times a second, whatever the frames do (15 in battery saver)") {
            val pc = Pace(); var steps = 0; var t = 0.0
            val rnd = LRand(3)
            while (t < 10.0) { steps += pc.due(t); t += 0.008 + rnd.next() * 0.05 }       // ragged frames, 8 to 58 ms apart
            val slow = Pace(15.0); var s2 = 0; var t2 = 0.0
            while (t2 < 10.0) { s2 += slow.due(t2); t2 += slow.delayMs(t2) / 1000.0 }
            Math.abs(steps - 300) <= 3 && Math.abs(s2 - 150) <= 2
        }
        check("the eyes take the Mac's moods: angry after 20 s of a busy CPU, sad offline, happy on the charger") {
            val e = Eyes(); val r = Readings(); r.cores = floatArrayOf(0.95f, 0.95f); r.battery = 80; r.charging = false
            val tr = e.travel()
            var alarmed = false
            for (i in 0 until 30 * 3) { e.step(1.0 / 30, r, tr[0], tr[1], 0f); if (e.face.pupilScale < 0.6f) alarmed = true }
            r.cores = floatArrayOf(0.85f, 0.85f)
            for (i in 0 until 30 * 20) e.step(1.0 / 30, r, tr[0], tr[1], 0f)
            val angry = e.face.slant > 0.25f
            r.cores = floatArrayOf(0.1f); for (i in 0 until 30 * 3) e.step(1.0 / 30, r, tr[0], tr[1], 0f)
            r.online = 2; for (i in 0 until 30 * 2) e.step(1.0 / 30, r, tr[0], tr[1], 0f)
            val sad = e.face.slant < -0.25f
            r.online = 0; r.charging = true; for (i in 0 until 30) e.step(1.0 / 30, r, tr[0], tr[1], 0f)
            alarmed && angry && sad && e.face.smile
        }
        lines.add(if (ok) "PASS lights self-test" else "FAIL lights self-test")
        return Report(lines, ok)
    }

    /** A pretend network for the sync checks: machines whose clocks may differ, and messages that take 5 ms. */
    class Net(start: List<Pair<String, Long>>) {
        class Node(val id: String, val skew: Long) { lateinit var sync: LightsSync; var local: LightSettings? = null; var applied = 0 }
        private class Msg(val due: Long, val to: String, val from: String, val body: Map<String, Any?>)
        val nodes = LinkedHashMap<String, Node>()
        private val links = HashSet<String>()
        private val queue = ArrayList<Msg>()
        private val kinds = HashMap<String, Int>()
        var now = 1_797_700_000_000L
        var count = 0

        init { for ((id, skew) in start) add(id, skew, LightSettings(0, id, true, 1, 0, 50, 70, 0)) }

        fun add(id: String, skew: Long, local: LightSettings?) {
            val n = Node(id, skew); n.local = local
            n.sync = LightsSync(id, { now + n.skew }, { peer, body ->
                for (o in nodes.keys) if (o != id && (peer == null || peer == o) && linked(id, o)) {
                    queue.add(Msg(now + 5, o, id, body)); count++
                    val k = body["k"] as String; kinds[k] = (kinds[k] ?: 0) + 1
                }
            }, { s -> n.applied++; n.local = s.copy() })
            nodes[id] = n
        }
        private fun linked(a: String, b: String) = links.contains(if (a < b) "$a|$b" else "$b|$a")
        fun link(a: String, b: String) {
            links.add(if (a < b) "$a|$b" else "$b|$a")
            nodes[a]!!.sync.peerUp(b, nodes[a]!!.local); nodes[b]!!.sync.peerUp(a, nodes[b]!!.local)
        }
        fun linkAll() { val ids = nodes.keys.toList(); for (i in ids.indices) for (j in i + 1 until ids.size) link(ids[i], ids[j]) }
        fun drop(id: String) {
            nodes.remove(id); links.removeAll { it.split("|").contains(id) }
            for (n in nodes.values) n.sync.peerDown(id)
        }
        fun sent(kind: String) = kinds[kind] ?: 0
        fun run(ms: Long, step: Long = 10) {
            val end = now + ms
            while (now < end) {
                now += step
                val due = queue.filter { it.due <= now }; queue.removeAll(due)
                for (m in due) nodes[m.to]?.sync?.onMessage(m.from, m.body)
                for (n in nodes.values) { n.local?.let { n.sync.local(it.on, it.pattern, it.palette, it.speed, it.intensity) }; n.sync.tick() }
            }
        }
    }
}
