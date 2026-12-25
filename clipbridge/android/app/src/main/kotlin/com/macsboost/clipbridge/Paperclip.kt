// ClipBridge for Android. Copyright 2026 Mac McAlpine and macsboost incorporated (https://macsboost.com).
// PolyForm Noncommercial License 1.0.0; see ../NOTICE.md.
package com.macsboost.clipbridge

import android.annotation.SuppressLint
import android.content.Context
import android.content.Intent
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.LinearGradient
import android.graphics.Paint
import android.graphics.Path
import android.graphics.PixelFormat
import android.graphics.Point
import android.graphics.RectF
import android.graphics.Shader
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.net.Uri
import android.os.Build
import android.os.SystemClock
import android.provider.Settings
import android.util.Log
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.ViewConfiguration
import android.view.WindowManager
import android.widget.TextView
import android.widget.Toast
import com.macsboost.clipbridge.core.Transfer
import com.macsboost.clipbridge.shell.Bridge
import com.macsboost.clipbridge.shell.SendActivity

/** The paperclip over other apps, as in BoostBar's bar: plain when ClipBridge is on, slashed when paused, dim with no
 *  group yet, a ring while a copy moves. Tap: send the clipboard. Hold: open ClipBridge. Drag: move it. It is there
 *  while ClipBridge's service runs, and only with Android's "Display over other apps" allowed. */
@SuppressLint("StaticFieldLeak")                     // the app's own context and one view that lives as long as the app
object Paperclip : Bridge.Listener {
    var app: Context? = null
    private var view: ClipView? = null
    private var params: WindowManager.LayoutParams? = null

    fun on(c: Context) = Host.prefs(c).getBoolean("paperclip", false)
    fun allowed(c: Context) = Settings.canDrawOverlays(c)
    fun showing() = view != null

    fun setOn(c: Context, on: Boolean) {
        Host.prefs(c).edit().putBoolean("paperclip", on).putBoolean("paperclip_offered", true).apply()
        sync(c)
    }

    /** On, asking for Android's leave first where it is missing (its own screen; the page checks again on the way back). */
    fun turnOn(c: Context) {
        setOn(c, true)
        if (allowed(c)) return
        try {
            c.startActivity(Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION, Uri.parse("package:" + c.packageName)))
        } catch (x: Exception) {
            Toast.makeText(c, "This phone doesn't let apps show over others.", Toast.LENGTH_LONG).show()
        }
    }

    /** Shows or removes the paperclip to match the setting. Main thread. */
    fun sync(c: Context) {
        val ctx = c.applicationContext
        app = ctx
        val want = on(ctx) && allowed(ctx) && Host.on(ctx) && Bridge.engine != null
        val wm = ctx.getSystemService(Context.WINDOW_SERVICE) as WindowManager
        if (!want) {
            view?.let { try { wm.removeView(it) } catch (x: Exception) { } }
            view = null; params = null
            return
        }
        if (view == null) {
            val size = (52 * ctx.resources.displayMetrics.density).toInt()
            val lp = WindowManager.LayoutParams(size, size, WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
                WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL, PixelFormat.TRANSLUCENT)
            lp.gravity = Gravity.TOP or Gravity.LEFT
            lp.title = "ClipBridge paperclip"
            val v = ClipView(ctx)
            place(ctx, lp)
            try { wm.addView(v, lp); view = v; params = lp } catch (x: Exception) { Log.w(Bridge.TAG, "the paperclip could not be shown", x); return }
        }
        look()
    }

    private fun look() {
        val e = Bridge.engine
        view?.state = when { e == null || e.group == null -> 0; e.paused -> 2; else -> 1 }
    }

    override fun onState() { Bridge.main.post { app?.let { sync(it) } } }

    fun transfer(t: Transfer) {
        Bridge.main.post {
            val v = view
            if (v != null) {
                if (t.state == "active") v.progress = t.fraction.toFloat()
                else Bridge.main.postDelayed({ v.progress = -1f }, 400)
            }
        }
    }

    fun turned() { val c = app ?: return; val lp = params ?: return; place(c, lp); update(lp) }

    private fun update(lp: WindowManager.LayoutParams) {
        val v = view ?: return
        try { (v.context.getSystemService(Context.WINDOW_SERVICE) as WindowManager).updateViewLayout(v, lp) } catch (x: Exception) { }
    }

    private fun screen(c: Context): Point {
        val wm = c.getSystemService(Context.WINDOW_SERVICE) as WindowManager
        if (Build.VERSION.SDK_INT >= 30) return wm.maximumWindowMetrics.bounds.let { Point(it.width(), it.height()) }
        @Suppress("DEPRECATION")
        return Point().also { wm.defaultDisplay.getRealSize(it) }
    }

    /** Its place is kept as a share of the screen, so it lands sensibly after a turn. First time: right edge, a third down. */
    private fun place(c: Context, lp: WindowManager.LayoutParams) {
        val s = screen(c); val p = Host.prefs(c)
        lp.x = (p.getFloat("paperclip_x", 1f) * (s.x - lp.width)).toInt()
        lp.y = (p.getFloat("paperclip_y", 0.33f) * (s.y - lp.height)).toInt()
    }

    internal fun move(x: Int, y: Int, done: Boolean) {
        val lp = params ?: return; val c = app ?: return
        val s = screen(c)
        lp.x = x.coerceIn(0, Math.max(0, s.x - lp.width)); lp.y = y.coerceIn(0, Math.max(0, s.y - lp.height))
        update(lp)
        if (done) Host.prefs(c).edit().putFloat("paperclip_x", lp.x / Math.max(1f, (s.x - lp.width).toFloat()))
            .putFloat("paperclip_y", lp.y / Math.max(1f, (s.y - lp.height).toFloat())).apply()
    }

    internal val at get() = Point(params?.x ?: 0, params?.y ?: 0)

    internal fun tap(c: Context) = open(c, if (Bridge.engine?.group == null) MainActivity::class.java else SendActivity::class.java)

    internal fun open(c: Context, what: Class<*>) {
        try { c.startActivity(Intent(c, what).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) }
        catch (x: Exception) { Log.w(Bridge.TAG, "could not be opened from the paperclip", x) }
    }
}

internal class ClipView(context: Context) : View(context) {
    var state = 0
        set(v) { if (field != v) { field = v; contentDescription = words(); invalidate() } }
    var progress = -1f
        set(v) { if (field != v) { field = v; invalidate() } }
    private val d = resources.displayMetrics.density
    private val plate = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.argb(214, 16, 21, 28) }
    private val line = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE; strokeCap = Paint.Cap.ROUND; strokeJoin = Paint.Join.ROUND }
    private val clip = Path()
    private val ring = RectF()
    private var x0 = 0f; private var y0 = 0f; private var from = Point()
    private var moved = false; private var held = false
    private val slop = ViewConfiguration.get(context).scaledTouchSlop
    private val hold = Runnable { held = true; performLongClick() }

    init {
        contentDescription = words()
        setOnClickListener { Paperclip.tap(context) }
        setOnLongClickListener { Paperclip.open(context, MainActivity::class.java); true }
        // the desktops' paperclip on its 24-point grid (ic_clip.xml)
        clip.moveTo(8f, 7.9f); clip.lineTo(8f, 16.4f)
        clip.arcTo(8f, 12.4f, 16f, 20.4f, 180f, -180f, false)
        clip.lineTo(16f, 6.4f)
        clip.arcTo(10.5f, 3.65f, 16f, 9.15f, 0f, -180f, false)
        clip.lineTo(10.5f, 15.4f)
        clip.arcTo(10.5f, 13.9f, 13.5f, 16.9f, 180f, -180f, false)
        clip.lineTo(13.5f, 8.9f)
    }

    private fun words() = when (state) {
        1 -> "ClipBridge. Tap to send the clipboard, hold to open"
        2 -> "ClipBridge, paused. Hold to open"
        else -> "ClipBridge, no machines yet. Tap to open"
    }

    override fun onDraw(canvas: Canvas) {
        val c = width / 2f; val r = 20 * d
        canvas.drawCircle(c, c, r, plate)
        canvas.save()
        canvas.translate(c - 12 * d, c - 12 * d); canvas.scale(d, d)
        line.strokeWidth = 1.8f
        line.color = when (state) { 1 -> Color.WHITE; 2 -> Color.rgb(185, 194, 207); else -> Color.rgb(122, 133, 148) }
        canvas.drawPath(clip, line)
        if (state == 2) { line.color = Color.rgb(255, 69, 58); line.strokeWidth = 1.6f; canvas.drawLine(5f, 21f, 19f, 3f, line) }
        canvas.restore()
        if (progress >= 0f) {
            line.color = Color.rgb(61, 139, 253); line.strokeWidth = 2.5f * d
            ring.set(c - r, c - r, c + r, c + r)
            canvas.drawArc(ring, -90f, 360f * progress.coerceIn(0.02f, 1f), false, line)
        }
    }

    override fun onTouchEvent(ev: MotionEvent): Boolean {
        when (ev.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                x0 = ev.rawX; y0 = ev.rawY; from = Paperclip.at; moved = false; held = false
                postDelayed(hold, ViewConfiguration.getLongPressTimeout().toLong())
            }
            MotionEvent.ACTION_MOVE -> {
                val dx = ev.rawX - x0; val dy = ev.rawY - y0
                if (!moved && !held && Math.hypot(dx.toDouble(), dy.toDouble()) > slop) { moved = true; removeCallbacks(hold) }
                if (moved) Paperclip.move(from.x + dx.toInt(), from.y + dy.toInt(), false)
            }
            MotionEvent.ACTION_UP -> {
                removeCallbacks(hold)
                if (moved) Paperclip.move(from.x + (ev.rawX - x0).toInt(), from.y + (ev.rawY - y0).toInt(), true)
                else if (!held) performClick()
            }
            MotionEvent.ACTION_CANCEL -> removeCallbacks(hold)
        }
        return true
    }
}

/** BoostBar's gold button with the sweeping glare (still when Android's animations are off). */
internal class GlareButton(context: Context, words: String, tap: () -> Unit) : TextView(context) {
    private val d = resources.displayMetrics.density
    private val band = Paint(Paint.ANTI_ALIAS_FLAG)
    private val shape = Path()
    private val started = SystemClock.uptimeMillis()

    init {
        text = words; textSize = 16f; setTextColor(Color.rgb(16, 21, 28)); gravity = Gravity.CENTER; typeface = Typeface.DEFAULT_BOLD
        background = GradientDrawable(GradientDrawable.Orientation.TOP_BOTTOM,
            intArrayOf(Color.rgb(255, 224, 138), Color.rgb(255, 176, 32), Color.rgb(255, 140, 0))).apply { cornerRadius = 22 * d }
        setPadding((20 * d).toInt(), (12 * d).toInt(), (20 * d).toInt(), (12 * d).toInt()); minHeight = (52 * d).toInt()
        setOnClickListener { tap() }
    }

    override fun getAccessibilityClassName(): CharSequence = "android.widget.Button"

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        val still = try { Settings.Global.getFloat(context.contentResolver, Settings.Global.ANIMATOR_DURATION_SCALE, 1f) == 0f } catch (x: Exception) { false }
        if (still || width == 0) return
        // across in the first 28% of every 3.2 seconds, as on BoostBar's button and the web page
        val t = ((SystemClock.uptimeMillis() - started) % 3200L) / 3200f
        if (t < 0.28f) {
            val bw = width * 0.4f
            val x = -bw * 1.5f + (width + bw * 2.5f) * (t / 0.28f)
            band.shader = LinearGradient(x, 0f, x + bw, 0f, intArrayOf(0x00FFFFFF, 0xA6FFFFFF.toInt(), 0x00FFFFFF), null, Shader.TileMode.CLAMP)
            shape.rewind(); shape.addRoundRect(0f, 0f, width.toFloat(), height.toFloat(), 22 * d, 22 * d, Path.Direction.CW)
            canvas.save(); canvas.clipPath(shape); canvas.skew(-0.36f, 0f); canvas.translate(height * 0.18f, 0f)
            canvas.drawRect(x, -height.toFloat(), x + bw, height * 2f, band); canvas.restore()
        }
        postInvalidateOnAnimation()
    }
}
