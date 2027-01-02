// BoostBar for Android. Copyright (c) 2026 Mac McAlpine / MacsBoost. MIT License (see the LICENSE file at the top).
// Build tool, not part of the app: runs the lights self-test and draws the lights into PNG pictures to look at.
//   selftest                      print the checks, exit 1 on a failure
//   snapshot <folder>             write pictures of the home screen, over an app, the lock screen and the bar styles
import com.macsboost.boostbar.lights.*
import java.awt.BasicStroke
import java.awt.Color
import java.awt.Graphics2D
import java.awt.RenderingHints
import java.awt.geom.Ellipse2D
import java.awt.geom.Path2D
import java.awt.geom.RoundRectangle2D
import java.awt.image.BufferedImage
import java.io.File
import javax.imageio.ImageIO

class AwtPainter(private val g: Graphics2D) : Painter {
    private fun c(argb: Int) = Color(argb, true)
    override fun polyline(pts: FloatArray, count: Int, width: Float, argb: Int) {
        val p = Path2D.Float(); p.moveTo(pts[0], pts[1])
        for (i in 1 until count) p.lineTo(pts[i * 2], pts[i * 2 + 1])
        g.color = c(argb); g.stroke = BasicStroke(width, BasicStroke.CAP_ROUND, BasicStroke.JOIN_ROUND); g.draw(p)
    }
    override fun line(x0: Float, y0: Float, x1: Float, y1: Float, width: Float, argb: Int) {
        g.color = c(argb); g.stroke = BasicStroke(width, BasicStroke.CAP_ROUND, BasicStroke.JOIN_ROUND)
        g.draw(java.awt.geom.Line2D.Float(x0, y0, x1, y1))
    }
    override fun circle(cx: Float, cy: Float, r: Float, argb: Int) { g.color = c(argb); g.fill(Ellipse2D.Float(cx - r, cy - r, 2 * r, 2 * r)) }
    override fun oval(cx: Float, cy: Float, rx: Float, ry: Float, degrees: Float, argb: Int) {
        val t = g.transform; g.rotate(Math.toRadians(degrees.toDouble()), cx.toDouble(), cy.toDouble())
        g.color = c(argb); g.fill(Ellipse2D.Float(cx - rx, cy - ry, 2 * rx, 2 * ry)); g.transform = t
    }
    override fun rect(x: Float, y: Float, w: Float, h: Float, radius: Float, argb: Int) { g.color = c(argb); g.fill(RoundRectangle2D.Float(x, y, w, h, radius * 2, radius * 2)) }
    override fun polygon(pts: FloatArray, count: Int, argb: Int) {
        val p = Path2D.Float(); p.moveTo(pts[0], pts[1]); for (i in 1 until count) p.lineTo(pts[i * 2], pts[i * 2 + 1]); p.closePath()
        g.color = c(argb); g.fill(p)
    }
    override fun gradientOval(cx: Float, cy: Float, rx: Float, ry: Float, top: Int, bottom: Int) {
        g.paint = java.awt.GradientPaint(cx, cy - ry, c(top), cx, cy + ry, c(bottom)); g.fill(Ellipse2D.Float(cx - rx, cy - ry, 2 * rx, 2 * ry))
    }
    override fun strokeOval(cx: Float, cy: Float, rx: Float, ry: Float, width: Float, argb: Int) {
        g.color = c(argb); g.stroke = BasicStroke(width); g.draw(Ellipse2D.Float(cx - rx, cy - ry, 2 * rx, 2 * ry))
    }
    private val clips = ArrayList<java.awt.Shape?>()
    override fun clipOval(cx: Float, cy: Float, rx: Float, ry: Float) { clips.add(g.clip); g.clip(Ellipse2D.Float(cx - rx, cy - ry, 2 * rx, 2 * ry)) }
    override fun unclip() { if (clips.isNotEmpty()) g.clip = clips.removeAt(clips.size - 1) }
    override fun text(s: String, cx: Float, cy: Float, size: Float, argb: Int) {
        g.color = c(argb); g.font = java.awt.Font(java.awt.Font.SANS_SERIF, java.awt.Font.BOLD, 10).deriveFont(size)
        val m = g.fontMetrics; g.drawString(s, cx - m.stringWidth(s) / 2f, cy + (m.ascent - m.descent) / 2f)
    }
}

fun picture(file: File, pc: Pieces, cfg: LightsConfig, kind: String, gx: Float = 0f, fx: String = "", online: Int = 0, clip: Int = 0, progress: Float = -1f, bang: Boolean = false, sending: Boolean = false) {
    val W = 824; val H = 1784; val dp = 2f
    val img = BufferedImage(W, H, BufferedImage.TYPE_INT_ARGB)
    val g = img.createGraphics()
    g.setRenderingHint(RenderingHints.KEY_ANTIALIASING, RenderingHints.VALUE_ANTIALIAS_ON)
    val p = AwtPainter(g)
    when (kind) {
        "apps" -> { g.color = Color(0xF4F5F7); g.fillRect(0, 0, W, H); g.color = Color(0xDDE1E7); g.fillRoundRect(30, 150, W - 60, 80, 40, 40)
            g.color = Color(0xC9D3E2); g.fillRect(30, 270, W - 60, 380); g.color = Color(0xC4C9D1); for (i in 0..9) g.fillRoundRect(30, 700 + i * 50, if (i % 3 == 2) 500 else W - 60, 22, 10, 10) }
        "lock" -> { g.color = Color(0x0B1626); g.fillRect(0, 0, W, H); g.color = Color.WHITE; g.font = g.font.deriveFont(190f); g.drawString("2:14", 220, 520) }
        else -> { g.color = Color(0x14365F); g.fillRect(0, 0, W, H)
            val cs = intArrayOf(0x2E9E5B, 0xE0533C, 0x3D8BFD, 0xF2A93B, 0x8B5CF6, 0x14A3A3, 0xD9468F, 0x5A6B85)
            for (row in 0..4) for (col in 0..3) { g.color = Color(cs[(row * 4 + col) * 3 % 8]); g.fillRoundRect(70 + col * 190, 330 + row * 230, 116, 116, 34, 34)
                g.color = Color(255, 255, 255, 140); g.fillRoundRect(80 + col * 190, 462 + row * 230, 96, 12, 6, 6) }
            g.color = Color(255, 255, 255, 40); g.fillRoundRect(40, H - 250, W - 80, 170, 60, 60)
            for (col in 0..3) { g.color = Color(cs[col * 2 % 8]); g.fillRoundRect(70 + col * 190, H - 223, 116, 116, 34, 34) } }
    }
    g.color = Color(if (kind == "apps") 0x333333 else 0xFFFFFF); g.font = g.font.deriveFont(30f); g.drawString("2:14", 44, 62)      // a status bar
    val s = Scene(5)
    s.look(cfg)
    s.layout(W, H, dp, 84f, 90f, pc)
    val r = Readings(); r.cores = floatArrayOf(.35f, .7f, .2f, .92f, .55f, .15f, .8f, .4f); r.online = online; r.clip = clip; r.clipOn = clip != 0; r.clipProgress = progress; r.clipBang = bang; r.clipSending = sending
    for (i in 0 until 30) r.pushRates(20000 + 60000 * Math.abs(Math.sin(i * 0.7)), 150000 + 900000 * Math.abs(Math.sin(i * 0.37)))
    r.lookX = 0.4f; r.lookY = 0.3f
    s.cpuIn = r.cores; s.readingsSeen = r; s.eyes.month = 12
    for (i in 0 until 240) s.step(1.0 / 30, gx, Math.sqrt(1.0 - gx * gx).toFloat(), pc, cfg)
    if (fx.isNotEmpty()) { s.effect(fx, 0.62); for (i in 0 until 60) s.step(1.0 / 30, gx, 1f, pc, cfg) }
    s.draw(p, pc, cfg, r)
    g.dispose()
    ImageIO.write(img, "png", file)
}

fun main(a: Array<String>) {
    if (a.getOrNull(0) == "selftest") { val r = LightsSelfTest.run(); println(r); System.exit(if (r.ok) 0 else 1) }
    val dir = File(a.getOrElse(1) { "snapshots" }); dir.mkdirs()
    val cfg = LightsConfig().also { it.pattern = LightPattern.steady }
    picture(File(dir, "home-full.png"), cfg.home, cfg, "home")
    picture(File(dir, "home-tilted.png"), cfg.home, cfg, "home", gx = 0.42f)
    picture(File(dir, "home-wires-hidden.png"), cfg.home.copy().also { it.wires = false }, cfg, "home")
    picture(File(dir, "home-off.png"), cfg.home, LightsConfig().also { it.power = false }, "home")
    picture(File(dir, "home-charging.png"), cfg.home, cfg, "home", fx = "plug")
    picture(File(dir, "home-clip.png"), cfg.home.copy().also { it.clip = true; it.lights = 1 }, cfg, "home", clip = 1, progress = 0.6f)
    picture(File(dir, "home-clip-sending.png"), cfg.home.copy().also { it.clip = true; it.lights = 1 }, cfg, "home", clip = 1, progress = 0.6f, sending = true)
    picture(File(dir, "home-clip-bang.png"), cfg.home.copy().also { it.clip = true; it.lights = 1 }, cfg, "home", clip = 1, bang = true)
    picture(File(dir, "home-clip-paused.png"), cfg.home.copy().also { it.clip = true; it.lights = 1 }, cfg, "home", clip = 2)
    for ((name, size) in listOf("home-bar-small.png" to 0.6, "home-bar-large.png" to 1.8)) {
        val big = LightsConfig.fromMap(cfg.toMap()); big.barSize = size
        picture(File(dir, name), big.home.copy().also { it.clip = true; it.lights = 1 }, big, "home", clip = 1)
    }
    for (b in BulbType.values()) {
        val k = LightsConfig.fromMap(cfg.toMap()); k.bulb = b
        picture(File(dir, "bulb-${b.name}.png"), k.home.copy().also { it.lights = 1 }, k, "home")
    }
    for ((name, net, cpu) in listOf(Triple("meters-graph-bars", 1, 1), Triple("meters-slim-slim", 2, 2), Triple("meters-graph-gauge", 1, 3))) {
        val k = LightsConfig.fromMap(cfg.toMap()); k.barSize = 1.6
        picture(File(dir, "$name.png"), Pieces(lights = 0, sw = true, eyes = true, net = net, cpu = cpu), k, "home", online = if (name.endsWith("gauge")) 2 else 0)
    }
    picture(File(dir, "home-offline-gauge.png"), cfg.home.copy().also { it.cpu = 3; it.net = 2; it.lights = 1 }, cfg, "home", online = 2)
    picture(File(dir, "apps-top.png"), Pieces(lights = 1, net = 2, cpu = 2), cfg, "apps")
    eyeSheet(File(dir, "eyes-moods.png"))
    picture(File(dir, "lock.png"), cfg.of(Place.lock, 12), cfg, "lock")
    println("wrote " + dir.listFiles()!!.size + " pictures to " + dir)
}

/** Every mood of the eyes, large, on the bar's dark plate: to set beside the Mac's. */
fun eyeSheet(file: File) {
    val moods = Emotion.values().map { it.name } + listOf("blink", "santa", "dizzy")
    val cw = 230; val ch = 170; val cols = 5
    val img = BufferedImage(cw * cols, ch * ((moods.size + cols - 1) / cols), BufferedImage.TYPE_INT_ARGB)
    val g = img.createGraphics()
    g.setRenderingHint(RenderingHints.KEY_ANTIALIASING, RenderingHints.VALUE_ANTIALIAS_ON)
    g.color = Color(0x14365F); g.fillRect(0, 0, img.width, img.height)
    val p = AwtPainter(g)
    for ((k, m) in moods.withIndex()) {
        val ox = (k % cols) * cw; val oy = (k / cols) * ch
        val e = Eyes(); e.month = if (m == "santa") 12 else 6
        val r = Readings(); r.lookX = 0.5f; r.lookY = -0.2f
        val tr = e.travel()
        var t = 0.0
        Emotion.values().find { it.name == m }?.let { e.trigger(it, 99.0, force = true) }
        val steps = when (m) { "startled" -> 3; "bored" -> 0; else -> 60 }
        if (m == "bored") { r.idle = 200.0; e.emotions = mutableSetOf(Emotion.bored) }
        for (i in 0 until steps) { e.step(1.0 / 30, r, tr[0], tr[1], 0f); t += 1.0 / 30 }
        if (m == "bored") { e.trigger(Emotion.bored, 0.0, true); for (i in 0 until 400) e.step(1.0 / 30, r, tr[0], tr[1], 0f) }
        if (m == "dizzy") { e.dizzy = 1.2; e.step(1.0 / 30, r, tr[0], tr[1], 0f) }
        if (m == "blink") { var n = 0; while (!e.closed && n < 400) { e.step(1.0 / 30, r, tr[0], tr[1], 0f); n++ } }
        val s = 5f
        g.color = Color(0x0F1318); g.fillRoundRect(ox + 20, oy + 22, cw - 40, (24 * s).toInt(), 40, 40)
        e.draw(p, ox + 50f, oy + 22f, 24 * s, s)
        g.color = Color.WHITE; g.font = g.font.deriveFont(18f); g.drawString(m, ox + 24, oy + ch - 12)
    }
    g.dispose(); ImageIO.write(img, "png", file)
}
