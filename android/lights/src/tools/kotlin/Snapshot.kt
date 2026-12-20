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
}

fun picture(file: File, pc: Pieces, cfg: LightsConfig, kind: String, gx: Float = 0f, fx: String = "", online: Int = 0, clip: Int = 0, progress: Float = -1f) {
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
    s.bulbType = cfg.bulb
    s.layout(W, H, dp, 84f, 90f, pc)
    val r = Readings(); r.cores = floatArrayOf(.35f, .7f, .2f, .92f, .55f, .15f, .8f, .4f); r.online = online; r.clip = clip; r.clipProgress = progress
    for (i in 0 until 40) { r.push(r.down, (0.45 + 0.4 * Math.sin(i * 0.5)).toFloat()); r.push(r.up, (0.15 + 0.1 * Math.cos(i * 0.8)).toFloat()); r.push(r.cpuHistory, (0.4 + 0.3 * Math.sin(i * 0.35)).toFloat()) }
    r.lookX = 0.4f; r.lookY = 0.3f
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
    picture(File(dir, "home-clip-paused.png"), cfg.home.copy().also { it.clip = true; it.lights = 1 }, cfg, "home", clip = 2)
    for ((name, size) in listOf("home-bar-small.png" to 0.6, "home-bar-large.png" to 1.8)) {
        val big = LightsConfig.fromMap(cfg.toMap()); big.barSize = size
        picture(File(dir, name), big.home.copy().also { it.clip = true; it.lights = 1 }, big, "home", clip = 1)
    }
    for (b in BulbType.values()) {
        val k = LightsConfig.fromMap(cfg.toMap()); k.bulb = b
        picture(File(dir, "bulb-${b.name}.png"), k.home.copy().also { it.lights = 1 }, k, "home")
    }
    picture(File(dir, "home-offline-gauge.png"), cfg.home.copy().also { it.cpu = 3; it.net = 2; it.lights = 1 }, cfg, "home", online = 2)
    picture(File(dir, "apps-top.png"), Pieces(lights = 1, net = 2, cpu = 2), cfg, "apps")
    picture(File(dir, "lock.png"), cfg.of(Place.lock), cfg, "lock")
    println("wrote " + dir.listFiles()!!.size + " pictures to " + dir)
}
