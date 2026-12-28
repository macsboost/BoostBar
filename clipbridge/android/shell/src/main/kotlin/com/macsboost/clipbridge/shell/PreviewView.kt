// ClipBridge for Android. Copyright 2026 Mac McAlpine and macsboost incorporated (https://macsboost.com).
// PolyForm Noncommercial License 1.0.0; see ../NOTICE.md.
package com.macsboost.clipbridge.shell

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Matrix
import android.graphics.Paint
import android.graphics.Path
import android.graphics.RectF
import android.graphics.Typeface
import android.media.ExifInterface
import android.text.Layout
import android.text.StaticLayout
import android.text.TextDirectionHeuristics
import android.text.TextPaint
import android.text.TextUtils
import android.view.View
import com.macsboost.clipbridge.core.JObj
import com.macsboost.clipbridge.core.Preview
import com.macsboost.clipbridge.core.str
import java.io.File

/** The last copy from another machine, for the ClipBridge page. In memory only. */
class CopyPreview(val from: String, val text: Preview.Text? = null, val files: Preview.Files? = null, @Volatile var picture: Bitmap? = null,
                  val w: Int = 0, val h: Int = 0, val offer: JObj? = null) {
    val at = System.currentTimeMillis()
    val fresh get() = System.currentTimeMillis() - at < Preview.MILLIS

    fun status(): String {
        val f = files ?: return ""
        val o = offer ?: return "Ready to paste"
        if (FileWork.offers[o.str("id")]?.tops != null) return "Ready to paste"
        val e = Bridge.engine ?: return "Sent when you paste"
        return Preview.status(false, f.size, from, e.hasSession(o.str("origin"), "network"), 0.0, e.receivedDir?.usableSpace)
    }

    companion object {
        private const val SIDE = 1080

        /** A picture made small enough to show, upright. Never enlarged. */
        fun load(f: File): Triple<Bitmap, Int, Int>? = try {
            val o = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeFile(f.path, o)
            var (w, h) = Pair(o.outWidth, o.outHeight)
            var k = 1
            while (Math.max(w, h) / (k * 2) >= SIDE) k *= 2
            var b = BitmapFactory.decodeFile(f.path, BitmapFactory.Options().apply { inSampleSize = k })
            val turn = when (try { ExifInterface(f.path).getAttributeInt(ExifInterface.TAG_ORIENTATION, 1) } catch (x: Exception) { 1 }) { 3 -> 180f; 6 -> 90f; 8 -> 270f; else -> 0f }
            if (b != null && turn != 0f) {
                b = Bitmap.createBitmap(b, 0, 0, b.width, b.height, Matrix().apply { postRotate(turn) }, true)
                if (turn != 180f) { val x = w; w = h; h = x }
            }
            b?.let { Triple(it, w, h) }
        } catch (x: Throwable) { null }

        fun picture(f: File, from: String): CopyPreview? = load(f)?.let { CopyPreview(from, picture = it.first, w = it.second, h = it.third) }
    }
}

/** Draws a copy's preview; the same layout as in the desktops' hover. */
class PreviewView(context: Context) : View(context) {
    var preview: CopyPreview? = null
        set(v) { field = v; contentDescription = v?.let { say(it) }; invalidate() }
    private val d = resources.displayMetrics.density
    private val sp = resources.displayMetrics.scaledDensity
    private val box = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.rgb(32, 32, 36) }
    private val dark = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.argb(209, 14, 14, 18) }
    private val line = Paint().apply { style = Paint.Style.STROKE; strokeWidth = d; color = Color.argb(115, 255, 255, 255) }
    private val smooth = Paint(Paint.FILTER_BITMAP_FLAG or Paint.ANTI_ALIAS_FLAG)

    private fun say(p: CopyPreview): String = when {
        p.files != null -> "${p.files.title}. ${p.files.line} ${p.status()}"
        p.text != null -> p.text.head.take(300)
        else -> "A picture, ${p.w} by ${p.h}"
    } + ". " + Preview.tag(p.from)

    private fun paint(size: Float, alpha: Int, bold: Boolean = false) = TextPaint(Paint.ANTI_ALIAS_FLAG).apply {
        textSize = size * sp; color = Color.argb(alpha, 255, 255, 255); if (bold) typeface = Typeface.DEFAULT_BOLD
    }

    private fun put(c: Canvas, s: String, x: Float, y: Float, w: Float, p: TextPaint, lines: Int = 1, middle: Boolean = false, right: Boolean = false): Float {
        val room = Math.max(1, w.toInt())
        val shown = if (middle) TextUtils.ellipsize(s, p, w, TextUtils.TruncateAt.MIDDLE) else s
        val l = StaticLayout.Builder.obtain(shown, 0, shown.length, p, room).setMaxLines(lines).setEllipsize(TextUtils.TruncateAt.END).setIncludePad(false)
            .setTextDirection(TextDirectionHeuristics.FIRSTSTRONG_LTR).setAlignment(if (right) Layout.Alignment.ALIGN_OPPOSITE else Layout.Alignment.ALIGN_NORMAL).build()
        c.save(); c.translate(x, y); l.draw(c); c.restore()
        return l.height.toFloat()
    }

    private fun tag(c: Canvas, s: String, most: Float, right: Boolean): Float {
        val p = paint(11.5f, 235)
        val w = Math.min(p.measureText(s) + d, most)
        val h = p.fontSpacing + 6 * d
        val x = if (right) width - 8 * d - w - 14 * d else 8 * d
        c.drawRoundRect(RectF(x, height - 8 * d - h, x + w + 14 * d, height - 8 * d), 6 * d, 6 * d, dark)
        put(c, s, x + 7 * d, height - 8 * d - h + 3 * d, w, p, middle = true)
        return w + 14 * d
    }

    override fun onDraw(c: Canvas) {
        val p = preview ?: return
        val r = RectF(0f, 0f, width.toFloat(), height.toFloat())
        c.save()
        c.clipPath(Path().apply { addRoundRect(r, 14 * d, 14 * d, Path.Direction.CW) })
        c.drawRect(r, box)
        val b = p.picture
        val x = 14 * d; val w = width - 28 * d
        when {
            b != null -> {
                // whole and centred: shrunk to fit, never enlarged; one smaller than the box gets a thin border
                val pw = if (p.w > 0) p.w else b.width; val ph = if (p.h > 0) p.h else b.height
                val f = Math.min(d, Math.min(r.width() / pw, r.height() / ph))
                val at = RectF((r.width() - pw * f) / 2, (r.height() - ph * f) / 2, (r.width() + pw * f) / 2, (r.height() + ph * f) / 2)
                c.drawBitmap(b, null, at, smooth)
                if (at.width() < r.width() - 2 && at.height() < r.height() - 2) c.drawRect(at, line)
            }
            p.text != null -> {
                val t = p.text; val site = t.site
                if (site != null) {
                    val h = put(c, site, x, 44 * d, w, paint(21f, 242, true), middle = true)
                    put(c, t.rest, x, 50 * d + h, w, paint(13f, 153), 3)
                } else if (t.lines <= 2 && t.chars <= 70) put(c, t.head, x, 30 * d, w, paint(20f, 242, true), 3)
                else {
                    val q = paint(13f, 230)
                    put(c, t.head, x, 12 * d, w, q, Math.max(1, ((height - 52 * d) / q.fontSpacing).toInt()))
                    put(c, t.count, x, height - 12 * d - paint(11.5f, 128).fontSpacing, w / 2, paint(11.5f, 128))
                }
            }
            p.files != null -> {
                val f = p.files
                var y = 12 * d
                if (f.rows.size == 1) {
                    y = 34 * d
                    y += put(c, f.title, x, y, w, paint(16f, 242, true), middle = true) + 4 * d
                    put(c, f.line, x, y, w, paint(13f, 166), 3)
                } else {
                    y += put(c, f.title, x, y, w, paint(14f, 242, true)) + 6 * d
                    val q = paint(12.5f, 217); val z = paint(12.5f, 140)
                    val room = ((height - y - 52 * d) / q.fontSpacing).toInt()
                    val rows = f.rows.take(Math.max(1, if (f.more > 0 || f.rows.size > room) room - 1 else room))
                    for (row in rows) {
                        put(c, (if (row.folder) "\uD83D\uDCC1 " else "") + row.name, x, y, w - 90 * d, q, middle = true)
                        put(c, Preview.size(row.size), x + w - 84 * d, y, 84 * d, z, right = true)
                        y += q.fontSpacing
                    }
                    val left = f.more + f.rows.size - rows.size
                    if (left > 0) put(c, "and $left more", x, y, w, z)
                }
                put(c, p.status(), x, height - 34 * d - paint(12f, 204, true).fontSpacing, w, paint(12f, 204, true))
            }
        }
        val taken = tag(c, Preview.tag(p.from), 210 * d, true)
        val s = p.files?.pictureTag
        if (s != null && b != null) tag(c, s, width - taken - 38 * d, false)
        c.restore()
    }
}
