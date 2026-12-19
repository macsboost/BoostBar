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
        // lights in step across machines (docs/lights-sync.md): the numbers every platform must get
        check("sync sums: mix, group seed, slot seed") {
            SyncMath.mix(1) == -7995527694508729151L && SyncMath.mix(-5) == 1635312068028924514L &&
                SyncMath.groupSeed("00112233445566778899aabbccddeeff") == -2443012293398396471L && SyncMath.slotSeed(42, 14000000, 3) == 4139567448245037485L
        }
        val T = 1_797_700_000_000L
        for (v in listOf(longArrayOf(1, 1, 0, T, 514505797), longArrayOf(0, 7, 0, T + 100_000, 829103160),
                         longArrayOf(3, 2, T + 40_000, T + 65_500, 231574881), longArrayOf(6, 5, T - 500_000, T + 125_990, 597423419))) {
            val got = SharedString.vector(v[0].toInt(), v[1], v[2], v[3])
            check("shared string: pattern ${v[0]}, change ${v[1]} (${v[4]})") { got == v[4] }
        }
        check("shared string: joining late lands on the same lights as running all along") {
            val s = LightSettings(4, "a", true, 0, 0, 50, 70, T + 3000)
            val a = SharedString(9); a.advance(s, T + 300_000)
            val b = SharedString(9); var t = T; while (t < T + 300_000) { b.advance(s, t); t += 16 }; b.advance(s, T + 300_000)
            a.engine.checksum == b.engine.checksum
        }
        check("settings: the newest change wins, then the larger machine id; they survive a message") {
            val a = LightSettings(3, "aa", false, 2, 5, 37, 91, 123456789012L)
            val b = LightSettings.fromMap(a.toMap())!!
            LightSettings(4, "aa").newerThan(a) && LightSettings(3, "ab").newerThan(a) && !a.newerThan(a) &&
                b.same(a) && b.n == 3L && b.by == "aa" && b.at == a.at && LightSettings.fromMap(mapOf("k" to "set")) == null
        }
        val mesh = Net(listOf("a" to 800L, "b" to -350L, "c" to 12_345L)); mesh.linkAll(); mesh.run(6000)
        check("clock: three machines 12 seconds apart agree within 5 ms, on the lowest id's time") { mesh.spread() <= 5 && Math.abs(mesh.group("a") - mesh.group("c")) <= 5 && mesh.nodes["a"]!!.sync.clock.offset == 0.0 }
        check("clock: a change lands on the same step everywhere, and is not sent back") {
            val before = mesh.sent("set")
            mesh.nodes["c"]!!.local = LightSettings(0, "c", true, 3, 4, 80, 60, 0); mesh.run(2000)
            val sets = mesh.sent("set") - before
            val sums = mesh.nodes.values.map { it.sync.engine().checksum }.toSet()
            sets == 2 && sums.size == 1 && mesh.nodes.values.all { it.sync.cur.pattern == 3 && it.sync.cur.by == "c" && it.sync.cur.n == 2L } &&
                mesh.nodes["a"]!!.applied == 3 && mesh.nodes["c"]!!.applied == 0
        }
        check("clock: a slider dragged for two seconds sends at most three changes a second") {
            val before = mesh.sent("set"); val c = mesh.nodes["b"]!!
            for (i in 0 until 100) { c.local = LightSettings(0, "b", true, 3, 4, 20 + i % 70, 60, 0); mesh.run(20) }
            mesh.run(1500)
            val per = (mesh.sent("set") - before) / 2          // each change goes to two members
            per in 2..8 && mesh.nodes.values.all { it.sync.cur.speed == c.local!!.speed }
        }
        check("clock: the lowest machine leaves and group time does not jump") {
            val g0 = mesh.group("b") - mesh.now
            mesh.drop("a"); mesh.run(5000)
            Math.abs((mesh.group("b") - mesh.now) - g0) <= 5 && mesh.spread() <= 5 && mesh.nodes["b"]!!.sync.clock.root == "b"
        }
        check("clock: a chain (phone to one desktop to another) still ends on one time") {
            val n = Net(listOf("p" to 400L, "m" to -900L, "d" to 3000L)); n.link("p", "m"); n.link("m", "d"); n.run(8000)
            n.spread() <= 5 && n.nodes["m"]!!.sync.clock.root == "d" && n.nodes["p"]!!.sync.clock.root == "d"
        }
        check("clock: a machine that joins late takes the group's settings and shows the same lights") {
            val n = Net(listOf("a" to 0L, "b" to 250L)); n.linkAll(); n.run(4000)
            n.nodes["b"]!!.local = LightSettings(0, "b", true, 6, 2, 30, 90, 0); n.run(200_000)
            n.add("z", -4000L, LightSettings(0, "z", true, 1, 1, 50, 70, 0)); n.link("z", "a"); n.link("z", "b"); n.run(8000)
            n.spread() <= 5 && n.nodes["z"]!!.sync.cur.pattern == 6 && n.nodes.values.map { it.sync.engine().checksum }.toSet().size == 1
        }
        check("clock: nothing is sent while nothing changes, except a clock check per link every ten minutes") {
            val n = Net(listOf("a" to 0L, "b" to 70L)); n.linkAll(); n.run(10_000)
            val before = n.count; n.run(1_800_000, 100)
            n.count - before in 8..16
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

    /** A pretend network for the sync checks: machines whose clocks differ, and messages that take 5 ms. */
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
            n.sync = LightsSync(id, "group", { now + n.skew }, { peer, body ->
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
        fun group(id: String) = nodes[id]!!.sync.groupNow()
        fun spread(): Long { val g = nodes.values.map { it.sync.groupNow() }; return g.max() - g.min() }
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
