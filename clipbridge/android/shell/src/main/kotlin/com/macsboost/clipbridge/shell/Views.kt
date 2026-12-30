// ClipBridge for Android. Copyright 2026 Mac McAlpine and macsboost incorporated (https://macsboost.com).
// PolyForm Noncommercial License 1.0.0; see ../NOTICE.md.
package com.macsboost.clipbridge.shell


import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.RectF
import android.graphics.SweepGradient
import android.graphics.Typeface
import android.os.SystemClock
import android.view.MotionEvent
import android.view.View
import com.macsboost.clipbridge.core.Hold
import com.macsboost.clipbridge.core.RadarItem

private const val TURN_MS = 2000L         // one turn of the radar's beam

/** The pairing radar: machines on a pairing screen or showing a code in amber, machines already in the group very
 *  dim, distance from the last ping (or a fixed ring before there is one). Each machine keeps its own angle. */
class RadarView(context: Context) : View(context) {
    var items: List<RadarItem> = emptyList()
        set(v) { field = v; invalidate() }
    /** True on the pairing screen, where group members are drawn dim so the machines to pair stand out. */
    var pairing = true
    private val dp = resources.displayMetrics.density
    private val ring = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE; strokeWidth = dp; color = Color.argb(70, 80, 220, 140) }
    private val face = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.rgb(8, 20, 16) }
    private val sweep = Paint(Paint.ANTI_ALIAS_FLAG)
    private val dot = Paint(Paint.ANTI_ALIAS_FLAG)
    private val label = Paint(Paint.ANTI_ALIAS_FLAG).apply { textSize = 12 * dp; color = Color.WHITE }
    private val me = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.rgb(120, 255, 170) }
    private var gradientFor = 0f
    // December 2026: like a real radar, a dot changes only when the beam passes it. What was painted at the last pass:
    private val shown = HashMap<String, RadarItem>()
    private val gone = HashMap<String, Long>()          // a machine that left, fading out after the beam passed
    private var lastTurn = -1f
    private var lastDraw = 0L

    /** The beam has moved to `turn` (0 to 1 of a circle): what it passed is painted anew. */
    private fun sweepOver(turn: Float) {
        val now = SystemClock.uptimeMillis()
        val fresh = lastTurn < 0 || now - lastDraw > 1000        // it was off screen: it starts from what is true now
        lastDraw = now
        if (fresh) { shown.clear(); gone.clear(); for (m in items) shown[m.key] = m }
        val from = if (fresh) turn else lastTurn
        fun passed(key: String): Boolean {
            val f = (angleOf(key) / (2 * Math.PI)).toFloat()
            return if (from <= turn) f > from && f <= turn else f > from || f <= turn
        }
        val keys = HashSet<String>()
        for (m in items) {
            keys.add(m.key)
            if (passed(m.key)) { shown[m.key] = m; gone.remove(m.key) }
        }
        val left = shown.keys.filter { it !in keys }
        for (k in left) {
            val g = gone[k]
            if (g != null) { if (now - g > TURN_MS) { shown.remove(k); gone.remove(k) } }
            else if (passed(k)) gone[k] = now
        }
        lastTurn = turn
    }

    private fun angleOf(key: String): Double {            // fixed per machine
        var h = 17
        for (c in key) h = h * 31 + c.code
        return ((h and 0x7fffffff) % 3600) / 3600.0 * 2 * Math.PI
    }

    override fun onDraw(canvas: Canvas) {
        val cx = width / 2f
        val cy = height / 2f
        val r = Math.min(width, height) / 2f - 6 * dp
        if (r <= 0) return
        canvas.drawCircle(cx, cy, r, face)
        // range rings where a machine answers in 1, 10 and 100 ms (Hold.radiusForPing), and the rim
        for (k in floatArrayOf(0.18f, 0.49f, 0.80f, 1f)) canvas.drawCircle(cx, cy, r * k, ring)
        canvas.drawLine(cx - r, cy, cx + r, cy, ring)
        canvas.drawLine(cx, cy - r, cx, cy + r, ring)
        for (i in 0 until 12) {                             // a mark every 30 degrees round the rim
            val ta = i * Math.PI / 6
            canvas.drawLine(cx + ((r - 4 * dp) * Math.cos(ta)).toFloat(), cy + ((r - 4 * dp) * Math.sin(ta)).toFloat(),
                cx + (r * Math.cos(ta)).toFloat(), cy + (r * Math.sin(ta)).toFloat(), ring)
        }
        // The phosphor sweep: one turn every 2 seconds, with a fading tail behind the line.
        val turn = (SystemClock.uptimeMillis() % TURN_MS) / TURN_MS.toFloat()
        sweepOver(turn)
        if (gradientFor != r) {
            sweep.shader = SweepGradient(cx, cy, intArrayOf(Color.TRANSPARENT, Color.TRANSPARENT, Color.argb(120, 80, 255, 150)), floatArrayOf(0f, 0.75f, 1f))
            gradientFor = r
        }
        canvas.save()
        canvas.rotate(turn * 360f, cx, cy)
        canvas.drawCircle(cx, cy, r, sweep)
        canvas.restore()
        canvas.drawCircle(cx, cy, 4 * dp, me)
        for (m in shown.values.sortedBy { it.key }) {
            val a = angleOf(m.key)
            val x = cx + (Math.cos(a) * m.radius * r).toFloat()
            val y = cy + (Math.sin(a) * m.radius * r).toFloat()
            // Brightest just after the line passes, fading until it comes round again.
            val behind = ((turn - a / (2 * Math.PI)) % 1.0 + 1.0) % 1.0
            val glow = (1.0 - behind).toFloat()
            val amber = m.kind == "ready" || m.kind == "code"
            val fade = gone[m.key]?.let { 1f - ((SystemClock.uptimeMillis() - it) / TURN_MS.toFloat()).coerceIn(0f, 1f) } ?: 1f
            val alpha = ((if (amber) (140 + 115 * glow) else if (pairing) (45 + 40 * glow) else (120 + 135 * glow)) * fade).toInt()
            // December 2026, the same on every system: yellow is a machine that isn't paired, green is the network (also
            // with Bluetooth beside it), blue is Bluetooth alone
            dot.color = when {
                amber -> Color.argb(alpha, 255, 219, 41)
                m.linked == "network" -> Color.argb(alpha, 60, 210, 90)
                m.linked == "bluetooth" -> Color.argb(alpha, 62, 194, 255)
                else -> Color.argb(alpha, 150, 150, 150)
            }
            if (!amber && m.linked == "bluetooth") {
                // December 2026: Bluetooth alone is a ring and the network a filled dot, so the difference doesn't
                // rest on colour alone
                dot.style = Paint.Style.STROKE; dot.strokeWidth = 2 * dp
                canvas.drawCircle(x, y, 4 * dp, dot)
                dot.style = Paint.Style.FILL
            } else canvas.drawCircle(x, y, (if (amber) 7 else 5) * dp, dot)
            label.color = Color.argb(Math.min(255, alpha + 60), 255, 255, 255)
            // the name beside its dot, kept inside the view (cut short with … if it can't fit either side)
            label.textAlign = Paint.Align.LEFT
            val room = Math.max(x - 14 * dp, width - x - 14 * dp) - 4 * dp
            var name = m.label
            if (label.measureText(name) > room) {
                while (name.length > 1 && label.measureText("$name…") > room) name = name.dropLast(1)
                name = "$name…"
            }
            val tw = label.measureText(name)
            val right = x + 10 * dp + tw <= width - 4 * dp
            val tx = if (right) x + 10 * dp else Math.max(4 * dp, x - 10 * dp - tw)
            canvas.drawText(name, tx, y + 4 * dp, label)
        }
        postInvalidateOnAnimation()
    }
}

/** The keys drawn for pairing on a phone: the ten number keys, in two rows of five, big enough to hold.
 *  Each reports the PC scan code of that key on a computer's top row, so holding the same number on the phone
 *  and on the computer gives the same secret. Several fingers at once are followed separately. */
class KeyboardView(context: Context) : View(context) {
    /** (scan code, time in ms from the touch event's own monotonic clock) */
    var onKeyDown: ((Int, Long) -> Unit)? = null
    var onKeyUp: ((Int, Long) -> Unit)? = null
    var onCancel: (() -> Unit)? = null
    private val dp = resources.displayMetrics.density
    private class Key(val label: String, val scan: Int, val rect: RectF)
    private val keys = ArrayList<Key>()
    private val byPointer = HashMap<Int, Key>()
    private val cap = Paint(Paint.ANTI_ALIAS_FLAG)
    private val text = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.WHITE; textAlign = Paint.Align.CENTER; typeface = Typeface.DEFAULT_BOLD }
    /** Keys held on a real keyboard attached to the phone, shown pressed too. */
    var alsoDown: Set<Int> = emptySet()
        set(v) { field = v; invalidate() }

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val w = MeasureSpec.getSize(widthMeasureSpec)
        val unit = w / 5f
        val wanted = (Math.min(unit * 0.85f, 96 * dp) * 2).toInt()
        setMeasuredDimension(w, resolveSize(wanted, heightMeasureSpec))
    }

    override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
        keys.clear()
        byPointer.clear()
        val rows = Hold.NUMBERS
        val unit = w / 5f
        val rowH = h / rows.size.toFloat()
        val gap = 4 * dp
        for ((ri, row) in rows.withIndex()) for ((ki, k) in row.withIndex())
            keys.add(Key(k.first, k.second, RectF(ki * unit + gap, ri * rowH + gap, (ki + 1) * unit - gap, (ri + 1) * rowH - gap)))
        text.textSize = Math.min(unit, rowH) * 0.42f
    }

    override fun onDraw(canvas: Canvas) {
        val pressed = byPointer.values.map { it.scan }.toSet() + alsoDown
        for (k in keys) {
            cap.color = if (k.scan in pressed) Color.rgb(61, 139, 253) else Color.rgb(44, 50, 60)
            canvas.drawRoundRect(k.rect, 10 * dp, 10 * dp, cap)
            canvas.drawText(k.label, k.rect.centerX(), k.rect.centerY() - (text.ascent() + text.descent()) / 2, text)
        }
    }

    private fun keyAt(x: Float, y: Float): Key? {
        keys.firstOrNull { it.rect.contains(x, y) }?.let { return it }
        // A finger in the gap between keys still means the nearest key.
        return keys.minByOrNull { Math.hypot((it.rect.centerX() - x).toDouble(), (it.rect.centerY() - y).toDouble()) }
            ?.takeIf { Math.hypot((it.rect.centerX() - x).toDouble(), (it.rect.centerY() - y).toDouble()) < it.rect.width() }
    }

    override fun onTouchEvent(ev: MotionEvent): Boolean {
        when (ev.actionMasked) {
            MotionEvent.ACTION_DOWN, MotionEvent.ACTION_POINTER_DOWN -> {
                val i = ev.actionIndex
                val k = keyAt(ev.getX(i), ev.getY(i)) ?: return true
                // Two fingers on one key count once: the key is already down.
                val already = byPointer.values.any { it.scan == k.scan }
                byPointer[ev.getPointerId(i)] = k
                if (!already) onKeyDown?.invoke(k.scan, ev.eventTime)
                parent?.requestDisallowInterceptTouchEvent(true)
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_POINTER_UP -> {
                val k = byPointer.remove(ev.getPointerId(ev.actionIndex)) ?: return true
                if (byPointer.values.none { it.scan == k.scan }) onKeyUp?.invoke(k.scan, ev.eventTime)
            }
            MotionEvent.ACTION_CANCEL -> {                  // the system took the touch away: no hold comes of it
                byPointer.clear()
                onCancel?.invoke()
            }
        }
        invalidate()
        return true
    }
}
