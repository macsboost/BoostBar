// BoostBar for Android. Copyright (c) 2026 Mac McAlpine / MacsBoost. MIT License (see the LICENSE file at the top).
package com.macsboost.boostbar

import android.app.Activity
import android.app.AlertDialog
import android.app.WallpaperManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.net.Uri
import android.os.Bundle
import android.os.SystemClock
import android.provider.Settings
import android.util.Log
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.SeekBar
import android.widget.TextView
import com.macsboost.clipbridge.shell.clearOfBars
import com.macsboost.boostbar.lights.BulbType
import com.macsboost.boostbar.lights.Emotion
import com.macsboost.boostbar.lights.LightPalette
import com.macsboost.boostbar.lights.LightPattern
import com.macsboost.boostbar.lights.LightsConfig
import com.macsboost.boostbar.lights.LightsSelfTest
import com.macsboost.boostbar.lights.Pieces
import com.macsboost.boostbar.lights.Pace
import com.macsboost.boostbar.lights.Place
import com.macsboost.boostbar.lights.Readings
import com.macsboost.boostbar.lights.Scene

/** The one screen: a live preview of the phone on top (its switch works), then where, a look, and the pieces. */
private const val ASK_PLACE = 71
private const val BG = 0xFF10151C.toInt()
private const val CARD = 0xFF19212B.toInt()
private const val CONTROL = 0xFF222B36.toInt()
private const val ACCENT = 0xFFFFD166.toInt()
private const val SOFT = 0xFFA9B4C2.toInt()

class MainActivity : Activity(), Hub.Listener {
    private var place = Place.home
    private lateinit var preview: Preview
    private lateinit var list: LinearLayout
    private var d = 1f

    private fun dp(v: Int) = (v * d).toInt()

    /** A small phone showing exactly what the chosen place will show. */
    inner class Preview(c: Context) : View(c) {
        val scene = Scene(42)
        private val painter = CanvasPainter()
        private val paint = Paint(Paint.ANTI_ALIAS_FLAG)
        private val clip = android.graphics.Path()
        private val pace = Pace()
        private val gesture = SwitchGesture(resources.displayMetrics.density) { on -> Hub.setPower(on ?: !Hub.cfg.power) }
        private val clipTap = TapIn()
        private val eyesPress = LongPressIn(resources.displayMetrics.density, this) { Hub.openAbout(context) }

        private var downX = 0f; private var downY = 0f; private var downAt = 0L

        override fun onTouchEvent(e: MotionEvent): Boolean {
            Hub.lastTouch = SystemClock.uptimeMillis()
            // a plain tap on a part of the little phone goes to that part's settings
            if (e.actionMasked == MotionEvent.ACTION_DOWN) { downX = e.x; downY = e.y; downAt = e.eventTime }
            else if (e.actionMasked == MotionEvent.ACTION_UP && e.eventTime - downAt < 350 && Math.hypot((e.x - downX).toDouble(), (e.y - downY).toDouble()) < 10.0 * d
                && !inside(scene.switchRect, e.x, e.y) && !inside(scene.clipRect, e.x, e.y)) previewTap(e.x, e.y)
            scene.finger(if (e.actionMasked == MotionEvent.ACTION_UP || e.actionMasked == MotionEvent.ACTION_CANCEL) Float.NaN else e.x, e.y)
            scene.eyes.touch(if (e.actionMasked == MotionEvent.ACTION_UP || e.actionMasked == MotionEvent.ACTION_CANCEL) Float.NaN else e.x, e.y, d * 0.8f)
            if (gesture.touch(e, scene.switchRect)) parent.requestDisallowInterceptTouchEvent(true)
            if (clipTap.tap(e, scene.clipRect)) ClipHost.sendClipboard(context)
            if (eyesPress.touch(e, scene.eyesRect)) parent.requestDisallowInterceptTouchEvent(true)
            return true
        }

        private fun inside(r: FloatArray, x: Float, y: Float) = r[2] > r[0] && x >= r[0] && x <= r[2] && y >= r[1] && y <= r[3]

        private fun previewTap(x: Float, y: Float) {
            val cfg = Hub.cfg; val h = cfg.holidayActive()
            jump(when {
                inside(scene.eyesRect, x, y) -> "Eyes"
                inside(scene.barRect, x, y) -> "Bar"
                h && (y < height * 0.22f || x < width * 0.14f || x > width * 0.86f) -> "Lights"
                h && cfg.snowing(cfg.of(place)) -> "Snow"
                place != Place.apps -> "Background"
                else -> "Bar"
            })
        }

        override fun onDraw(canvas: Canvas) {
            val now = SystemClock.uptimeMillis()
            pace.hz = Hub.frameRate()
            val steps = pace.due(now / 1000.0)
            val cfg = Hub.cfg; val pc = cfg.of(place)
            val r = dp(22).toFloat()
            paint.color = when (place) { Place.lock -> 0xFF0B1626.toInt(); Place.apps -> 0xFFE9EDF2.toInt(); else -> 0xFF14365F.toInt() }
            canvas.drawRoundRect(0f, 0f, width.toFloat(), height.toFloat(), r, r, paint)
            if (place != Place.apps && cfg.photo) {      // the person's photo behind the lights, clipped to the little phone
                canvas.save(); clip.rewind(); clip.addRoundRect(0f, 0f, width.toFloat(), height.toFloat(), r, r, android.graphics.Path.Direction.CW)
                canvas.clipPath(clip); Hub.drawBackdrop(canvas, place == Place.lock); canvas.restore()
            } else if (place == Place.apps) {                    // a stand-in for an app's page
                paint.color = 0xFFCBD3DC.toInt()
                for (i in 0 until 5) canvas.drawRoundRect(dp(18).toFloat(), dp(70 + i * 26).toFloat(), width - dp(if (i % 2 == 0) 18 else 80).toFloat(), dp(82 + i * 26).toFloat(), 6f, 6f, paint)
            } else if (place == Place.home) {             // a stand-in for the icons
                val n = 4; val s = dp(34); val gap = (width - n * s) / (n + 1f)
                for (row in 0 until 2) for (i in 0 until n) {
                    paint.color = intArrayOf(0xFF4F8DF7.toInt(), 0xFF39B37A.toInt(), 0xFFF2A33A.toInt(), 0xFFE0566F.toInt())[(i + row) % 4]
                    val x = gap + i * (s + gap); val y = dp(96) + row * (s + dp(26)).toFloat()
                    canvas.drawRoundRect(x, y, x + s, y + s, dp(9).toFloat(), dp(9).toFloat(), paint)
                }
            }
            scene.look(cfg); scene.layout(width, height, d * 0.8f, dp(16).toFloat(), r, pc)
            scene.shared = ClipHost.shared(); Hub.dress(scene); scene.readingsSeen = Hub.readings
            repeat(steps) { scene.step(pace.dt, Hub.gx, Hub.gy, pc, cfg) }
            painter.canvas = canvas
            scene.draw(painter, pc, cfg, Hub.readings)
            painter.canvas = null
            postInvalidateDelayed(pace.delayMs(SystemClock.uptimeMillis() / 1000.0))
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        Hub.init(applicationContext)
        d = resources.displayMetrics.density
        if (intent.getBooleanExtra("selftest", false)) { selfTest(); }
        // the build's emulator test: ClipBridge's own self-test, on its own screen
        if (intent.getBooleanExtra("clipselftest", false)) startActivity(Intent(this, com.macsboost.clipbridge.shell.ClipBridgeActivity::class.java).putExtra("selftest", true))
        // the build's pictures of ClipBridge setup ("list" or "advanced"); only debug builds take it
        intent.getStringExtra("clipdemo")?.let { startActivity(Intent(this, com.macsboost.clipbridge.shell.ClipBridgeActivity::class.java).putExtra("clipdemo", it)) }
        // the build's pictures of the settings: Holiday mode set for the picture, and a section to jump to
        intent.getStringExtra("holiday")?.let { h -> when (h) { "on" -> Hub.cfg.holiday = 1; "off" -> Hub.cfg.holiday = 2; "december" -> Hub.cfg.holiday = 0 }; Hub.changed() }
        when (intent.getStringExtra("place")) { "apps" -> place = Place.apps; "lock" -> place = Place.lock }
        val tall = resources.displayMetrics.heightPixels / d >= 700
        previewMax = if (tall) 260 else 210

        val root = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setBackgroundColor(BG) }
        // the top stays put: where (Home, Over apps, Lock), the little phone, and a chip for each section
        val top = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setBackgroundColor(BG); setPadding(dp(12), dp(8), dp(12), dp(4)) }
        tabs = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL; setPadding(dp(3), dp(3), dp(3), dp(3))
            background = round(CONTROL, 14)
        }
        top.addView(tabs, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT))
        preview = Preview(this)
        top.addView(preview, LinearLayout.LayoutParams(dp(previewMax * 7 / 10), dp(previewMax)).apply { gravity = Gravity.CENTER_HORIZONTAL; topMargin = dp(8); bottomMargin = dp(6) })
        chipRow = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
        top.addView(android.widget.HorizontalScrollView(this).apply { isHorizontalScrollBarEnabled = false; addView(chipRow) })
        root.addView(top)
        list = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(dp(12), dp(4), dp(12), dp(96)) }
        into = list
        scroll = ScrollView(this).apply { addView(list); isFillViewport = true }
        scroll.setOnScrollChangeListener { _, _, y, _, _ -> shrinkPreview(y) }
        root.addView(scroll, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f))

        // the Undo bar, over the bottom of the screen
        val frame = android.widget.FrameLayout(this)
        frame.addView(root)
        snack = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL; visibility = View.GONE
            background = round(0xFF2C3746.toInt(), 14); setPadding(dp(16), dp(4), dp(8), dp(4)); elevation = dp(6).toFloat()
            accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
        }
        snackText = TextView(this).apply { textSize = 15f; setTextColor(Color.WHITE) }
        snack.addView(snackText, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
        snackUndo = TextView(this).apply {
            text = "Undo"; textSize = 15f; typeface = Typeface.DEFAULT_BOLD; setTextColor(ACCENT); gravity = Gravity.CENTER
            minWidth = dp(64); minHeight = dp(48); setPadding(dp(12), 0, dp(12), 0); background = ripple()
        }
        snack.addView(snackUndo)
        frame.addView(snack, android.widget.FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.BOTTOM).apply { setMargins(dp(12), 0, dp(12), dp(16)) })
        setContentView(frame.clearOfBars())
        rebuild()
        intent.getStringExtra("jump")?.let { j -> scroll.postDelayed({ jump(j, smooth = false) }, 400) }
    }


    companion object { const val PICK_BELLS = 41; const val PICK_PHOTO = 42 }

    private fun pickPhoto() {
        try {
            startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE).setType("image/*"), PICK_PHOTO)
        } catch (x: Exception) {
            AlertDialog.Builder(this).setMessage("This phone has no photo picker.").setPositiveButton("OK", null).show()
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        if (intent.getBooleanExtra("clipselftest", false)) startActivity(Intent(this, com.macsboost.clipbridge.shell.ClipBridgeActivity::class.java).putExtra("selftest", true))
    }

    /** "Wind" on: the approximate location is needed to look the wind up. */
    private fun askPlace() {
        if (Hub.hasPlacePermission()) Hub.windDue(force = true)
        else requestPermissions(arrayOf(android.Manifest.permission.ACCESS_COARSE_LOCATION), ASK_PLACE)
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == ASK_PLACE) { Hub.windDue(force = true); rebuild() }
    }

    override fun onResume() { super.onResume(); Hub.acquire(); Hub.add(this); OverlayService.sync(this); com.macsboost.clipbridge.shell.BridgeService.start(this); rebuild() }
    override fun onPause() { Hub.remove(this); Hub.release(); super.onPause() }
    override fun onConfig() { rebuild() }
    override fun onEffect(name: String, level: Double) = preview.scene.effect(name, level)
    override fun onKnock(strength: Float) = preview.scene.knock(strength)

    /** The main button of a section, with BoostBar's sweeping glare (as on the About page's buttons) while it is
     *  the thing to do next. */
    inner class GlareButton(text: String, private val glare: Boolean, tap: () -> Unit) : TextView(this@MainActivity) {
        private val band = Paint(Paint.ANTI_ALIAS_FLAG)
        private val clip = android.graphics.Path()
        private val started = SystemClock.uptimeMillis()
        init {
            this.text = text; textSize = 16f; setTextColor(0xFF10151C.toInt()); gravity = Gravity.CENTER; typeface = Typeface.DEFAULT_BOLD
            background = GradientDrawable(GradientDrawable.Orientation.TOP_BOTTOM, intArrayOf(0xFFFFE08A.toInt(), 0xFFFFB020.toInt(), 0xFFFF8C00.toInt()))
                .apply { cornerRadius = dp(22).toFloat() }
            setPadding(dp(20), dp(12), dp(20), dp(12)); minHeight = dp(52)
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { setMargins(dp(4), dp(6), dp(4), dp(6)) }
            setOnClickListener { tap() }
        }
        override fun onDraw(canvas: Canvas) {
            super.onDraw(canvas)
            val reduce = try { Settings.Global.getFloat(context.contentResolver, Settings.Global.ANIMATOR_DURATION_SCALE, 1f) == 0f } catch (x: Exception) { false }
            if (!glare || reduce || width == 0) return
            // the same sweep as the web page: across in the first 28% of every 3.2 seconds
            val t = ((SystemClock.uptimeMillis() - started) % 3200L) / 3200f
            if (t < 0.28f) {
                val bw = width * 0.4f
                val x = -bw * 1.5f + (width + bw * 2.5f) * (t / 0.28f)
                band.shader = android.graphics.LinearGradient(x, 0f, x + bw, 0f, intArrayOf(0x00FFFFFF, 0xA6FFFFFF.toInt(), 0x00FFFFFF), null, android.graphics.Shader.TileMode.CLAMP)
                clip.rewind(); clip.addRoundRect(0f, 0f, width.toFloat(), height.toFloat(), dp(22).toFloat(), dp(22).toFloat(), android.graphics.Path.Direction.CW)
                canvas.save(); canvas.clipPath(clip); canvas.skew(-0.36f, 0f); canvas.translate(height * 0.18f, 0f)
                canvas.drawRect(x, -height.toFloat(), x + bw, height * 2f, band); canvas.restore()
            }
            postInvalidateOnAnimation()
        }
    }

    // ---- the layout's parts ------------------------------------------------------------------------------------
    private lateinit var scroll: ScrollView
    private lateinit var tabs: LinearLayout
    private lateinit var chipRow: LinearLayout
    private lateinit var snack: LinearLayout
    private lateinit var snackText: TextView
    private lateinit var snackUndo: TextView
    private lateinit var into: LinearLayout                   // where the helpers below add their rows: the card being made
    private var previewMax = 260
    private val anchors = LinkedHashMap<String, View>()      // each section's card, by its chip's name
    private val ui by lazy { getSharedPreferences("ui", Context.MODE_PRIVATE) }
    private val hideSnack = Runnable { snack.visibility = View.GONE }

    private fun round(color: Int, r: Int, stroke: Int = 0, strokeColor: Int = 0) = GradientDrawable().apply {
        cornerRadius = dp(r).toFloat(); setColor(color); if (stroke > 0) setStroke(dp(stroke), strokeColor)
    }
    private fun ripple(): android.graphics.drawable.Drawable? {
        val tv = android.util.TypedValue()
        return if (theme.resolveAttribute(android.R.attr.selectableItemBackground, tv, true)) getDrawable(tv.resourceId) else null
    }

    /** The little phone shrinks as the settings scroll up, so more of them fit, and grows back at the top. */
    private fun shrinkPreview(y: Int) {
        val t = (y / (dp(220).toFloat())).coerceIn(0f, 1f)
        val h = dp(previewMax) - (t * dp(previewMax - 120)).toInt()
        val lp = preview.layoutParams
        if (Math.abs(lp.height - h) < 2) return
        lp.height = h; lp.width = h * 7 / 10; preview.layoutParams = lp
    }

    /** Scroll to a section's card. */
    private fun jump(name: String, smooth: Boolean = true) {
        val v = anchors.entries.firstOrNull { it.key.equals(name, true) }?.value ?: return
        val y = Math.max(0, v.top - dp(8))
        if (smooth) scroll.smoothScrollTo(0, y) else scroll.scrollTo(0, y)
    }

    /** The bar at the bottom, with Undo for the changes that change a lot at once. */
    private fun showSnack(msg: String, before: Map<String, String>?) {
        snackText.text = msg
        snackUndo.visibility = if (before != null) View.VISIBLE else View.GONE
        snackUndo.setOnClickListener { snack.visibility = View.GONE; if (before != null) Hub.restore(before) }
        snack.visibility = View.VISIBLE
        snack.removeCallbacks(hideSnack); snack.postDelayed(hideSnack, 6000)
    }

    /** A section: a card with a title, its quick settings, and the rest folded under "Fine-tune" until opened. */
    private fun card(chip: String, title: String, fineLabel: String = "Fine-tune", fine: (() -> Unit)? = null, quick: () -> Unit) {
        val c = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; background = round(CARD, 18); setPadding(dp(16), dp(12), dp(16), dp(10)) }
        c.addView(TextView(this).apply {
            text = title; textSize = 19f; typeface = Typeface.DEFAULT_BOLD; setTextColor(Color.WHITE); setPadding(0, dp(2), 0, dp(4))
            if (android.os.Build.VERSION.SDK_INT >= 28) isAccessibilityHeading = true
        })
        list.addView(c, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { topMargin = dp(12) })
        anchors[chip] = c
        val prev = into; into = c
        quick()
        if (fine != null) {
            val key = "open.$chip"
            val open = ui.getBoolean(key, false)
            val r = LinearLayout(this).apply {
                orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL; minimumHeight = dp(48); background = ripple()
                contentDescription = "$fineLabel, ${if (open) "open. Double tap to fold away" else "folded away. Double tap to open"}"
                setOnClickListener { ui.edit().putBoolean(key, !open).apply(); rebuild() }
            }
            r.addView(TextView(this).apply { text = fineLabel; textSize = 15f; typeface = Typeface.DEFAULT_BOLD; setTextColor(ACCENT) }, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
            r.addView(TextView(this).apply { text = if (open) "▴" else "▾"; textSize = 18f; setTextColor(ACCENT) })
            c.addView(View(this).apply { setBackgroundColor(0xFF2A3441.toInt()) }, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, Math.max(1, dp(1) / 2)).apply { topMargin = dp(6) })
            c.addView(r)
            if (open) fine()
        }
        into = prev
    }

    private fun note(t: String) = into.addView(TextView(this).apply { text = t; textSize = 14f; setTextColor(SOFT); setLineSpacing(0f, 1.15f); setPadding(0, dp(4), 0, dp(8)) })

    private fun label(t: String) = TextView(this).apply { text = t; textSize = 16f; setTextColor(Color.WHITE) }

    /** An on/off row: the name, a line under it if it needs one, and Android's own switch. The whole row is the target. */
    private fun toggle(name: String, v: Boolean, sub: String? = null, set: (Boolean) -> Unit) {
        val r = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL; minimumHeight = dp(56); background = ripple()
            setPadding(0, dp(6), 0, dp(6))
        }
        val words = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        words.addView(label(name))
        if (sub != null) words.addView(TextView(this).apply { text = sub; textSize = 13f; setTextColor(SOFT) })
        r.addView(words, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply { rightMargin = dp(12) })
        val sw = android.widget.Switch(this).apply {
            isChecked = v; isClickable = false; isFocusable = false; importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
            val states = arrayOf(intArrayOf(android.R.attr.state_checked), intArrayOf())
            thumbTintList = android.content.res.ColorStateList(states, intArrayOf(ACCENT, 0xFFB8C2CF.toInt()))
            trackTintList = android.content.res.ColorStateList(states, intArrayOf(0x99FFD166.toInt(), 0x665A6677))
        }
        r.addView(sw)
        r.contentDescription = name + (if (sub != null) ". $sub" else "")
        r.accessibilityDelegate = object : View.AccessibilityDelegate() {
            @Suppress("DEPRECATION")
            override fun onInitializeAccessibilityNodeInfo(host: View, info: android.view.accessibility.AccessibilityNodeInfo) {
                super.onInitializeAccessibilityNodeInfo(host, info)
                info.className = android.widget.Switch::class.java.name; info.isCheckable = true
                // Android 16 replaces the yes/no form with a three-state one
                if (android.os.Build.VERSION.SDK_INT >= 36) info.setChecked(if (v) android.view.accessibility.AccessibilityNodeInfo.CHECKED_STATE_TRUE else android.view.accessibility.AccessibilityNodeInfo.CHECKED_STATE_FALSE)
                else info.isChecked = v
            }
        }
        r.setOnClickListener { set(!v); Hub.changed() }
        into.addView(r)
    }

    /** A choice of a few: the name on its own line, the choices side by side under it, the chosen one lit. */
    private fun segment(name: String?, choices: List<String>, chosen: Int, pick: (Int) -> Unit) {
        if (name != null) into.addView(label(name).apply { setPadding(0, dp(8), 0, dp(6)) })
        val box = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; setPadding(dp(3), dp(3), dp(3), dp(3)); background = round(CONTROL, 14) }
        for ((i, c) in choices.withIndex()) {
            val on = i == chosen
            box.addView(TextView(this).apply {
                text = c; textSize = 14f; gravity = Gravity.CENTER; maxLines = 2
                setTextColor(if (on) BG else 0xFFD5DCE5.toInt()); typeface = if (on) Typeface.DEFAULT_BOLD else Typeface.DEFAULT
                background = if (on) round(ACCENT, 11) else ripple()
                minHeight = dp(44); setPadding(dp(6), dp(4), dp(6), dp(4))
                contentDescription = (if (name != null) "$name: " else "") + c + if (on) ", chosen" else ""
                setOnClickListener { if (!on) { pick(i); Hub.changed() } }
            }, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
        }
        into.addView(box, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { bottomMargin = dp(6) })
    }

    /** Buttons side by side (two lines of words if they need them), each as wide as the next. */
    private fun actions(vararg a: Pair<String, () -> Unit>) {
        val r = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
        for ((i, p) in a.withIndex()) r.addView(TextView(this).apply {
            text = p.first; textSize = 14f; gravity = Gravity.CENTER; maxLines = 2; setTextColor(Color.WHITE); typeface = Typeface.DEFAULT_BOLD
            background = round(CONTROL, 14, 1, 0xFF33404F.toInt()); minHeight = dp(48); setPadding(dp(8), dp(6), dp(8), dp(6))
            setOnClickListener { p.second() }
        }, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply { if (i > 0) leftMargin = dp(8) })
        into.addView(r, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { topMargin = dp(6); bottomMargin = dp(6) })
    }

    /** A slider with its value beside its name. A long press on the name puts it back to its usual value. */
    private fun slider(name: String, v: Double, show: (Double) -> String, usual: Double? = null, set: (Double) -> Unit) {
        val head = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL; setPadding(0, dp(8), 0, 0) }
        head.addView(label(name), LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
        val value = TextView(this).apply { text = show(v); textSize = 15f; setTextColor(ACCENT); typeface = Typeface.DEFAULT_BOLD }
        head.addView(value)
        into.addView(head)
        val bar = SeekBar(this).apply {
            max = 1000; progress = (v * 1000).toInt(); minimumHeight = dp(44); contentDescription = name
            progressTintList = android.content.res.ColorStateList.valueOf(ACCENT); thumbTintList = android.content.res.ColorStateList.valueOf(ACCENT)
            if (android.os.Build.VERSION.SDK_INT >= 30) stateDescription = show(v)
            setOnSeekBarChangeListener(object : SeekBar.OnSeekBarChangeListener {
                override fun onProgressChanged(s: SeekBar?, p: Int, fromUser: Boolean) {
                    if (!fromUser) return
                    set(p / 1000.0); value.text = show(p / 1000.0)
                    if (android.os.Build.VERSION.SDK_INT >= 30) stateDescription = value.text
                    preview.invalidate()
                }
                override fun onStartTrackingTouch(s: SeekBar?) {}
                override fun onStopTrackingTouch(s: SeekBar?) { Hub.changed() }
            })
        }
        into.addView(bar, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT))
        if (usual != null) head.setOnLongClickListener {
            val before = Hub.cfg.toMap(); set(usual); Hub.changed(); showSnack("$name back to ${show(usual)}", before); true
        }
    }

    /** A slider for one of the Mac's number settings (LightsConfig.nums), over its own range, with its value shown. */
    private fun num(name: String, key: String, lo: Double, hi: Double, show: (Double) -> String = { "${Math.round(it)}%" }) {
        val cfg = Hub.cfg
        val v = cfg.nums()[key] ?: lo
        val usual = LightsConfig().nums()[key] ?: lo
        slider(name, (v - lo) / (hi - lo), { show(lo + it * (hi - lo)) }, (usual - lo) / (hi - lo)) { cfg.setNum(key, lo + it * (hi - lo)) }
    }

    /** A sideways strip of pictures to choose from (colours, bulbs): a ring and a tick on the chosen one. */
    private fun strip(name: String, n: Int, chosen: Int, title: (Int) -> String, picture: (Int) -> View, pick: (Int) -> Unit) {
        into.addView(label(name).apply { setPadding(0, dp(8), 0, dp(6)) })
        val row = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
        var chosenView: View? = null
        for (i in 0 until n) {
            val on = i == chosen
            val t = LinearLayout(this).apply {
                orientation = LinearLayout.VERTICAL; gravity = Gravity.CENTER_HORIZONTAL; setPadding(dp(6), dp(8), dp(6), dp(6))
                background = round(if (on) 0xFF2A3340.toInt() else CONTROL, 14, if (on) 2 else 1, if (on) ACCENT else 0xFF2C3744.toInt())
                contentDescription = "$name: ${title(i)}" + if (on) ", chosen" else ""
                setOnClickListener { if (!on) { pick(i); Hub.changed() } }
            }
            t.addView(picture(i), LinearLayout.LayoutParams(dp(68), dp(34)))
            t.addView(TextView(this).apply {
                text = (if (on) "✓ " else "") + title(i); textSize = 12f; gravity = Gravity.CENTER; maxLines = 2
                setTextColor(if (on) Color.WHITE else 0xFFC4CDD8.toInt()); setPadding(0, dp(4), 0, 0)
            }, LinearLayout.LayoutParams(dp(76), ViewGroup.LayoutParams.WRAP_CONTENT))
            row.addView(t, LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { rightMargin = dp(8) })
            if (on) chosenView = t
        }
        val hs = android.widget.HorizontalScrollView(this).apply { isHorizontalScrollBarEnabled = false; addView(row) }
        into.addView(hs, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { bottomMargin = dp(6) })
        chosenView?.let { v -> hs.post { hs.scrollTo(Math.max(0, v.left - dp(24)), 0) } }
    }

    /** A palette as a row of lit bulbs. */
    inner class PaletteDots(private val pal: LightPalette) : View(this@MainActivity) {
        private val p = Paint(Paint.ANTI_ALIAS_FLAG)
        override fun onDraw(c: Canvas) {
            val n = 5; val r = Math.min(width / (n * 2.6f), height * 0.32f)
            for (i in 0 until n) {
                val col = pal.colors?.let { it[i % it.size] } ?: com.macsboost.boostbar.lights.LRGB.hsv(i / n.toDouble(), 0.9, 1.0)
                val cx = width / (n.toFloat()) * (i + 0.5f); val cy = height / 2f
                p.color = col.argb(alpha = 70); c.drawCircle(cx, cy, r * 1.7f, p)
                p.color = col.argb(); c.drawCircle(cx, cy, r, p)
            }
        }
    }

    /** A bulb of one kind, at its own size against the others, lit in the chosen colours. */
    inner class BulbPicture(private val t: BulbType, private val retro: Boolean) : View(this@MainActivity) {
        private val p = Paint(Paint.ANTI_ALIAS_FLAG)
        override fun onDraw(c: Canvas) {
            val k = height / 14f
            val col = Hub.cfg.palette.colors?.firstOrNull() ?: com.macsboost.boostbar.lights.LRGB(255.0, 60.0, 60.0)
            p.color = 0xFF2E5A3C.toInt(); c.drawRect(0f, dp(3).toFloat(), width.toFloat(), dp(3).toFloat() + Math.max(1.5f, k * 0.3f), p)
            val cx = width / 2f; val top = dp(3) + k * 0.6f
            if (t == BulbType.strip) { p.color = col.argb(); c.drawRoundRect(cx - k * 3, top, cx + k * 3, top + k * 1.2f, k, k, p); return }
            p.color = 0xFF3B4A3E.toInt(); c.drawRect(cx - k * 0.8f, top, cx + k * 0.8f, top + k * 1.4f, p)
            val rx = t.rx * k * 0.55f; val ry = t.ry * k * 0.55f; val cy = top + k * 1.4f + ry
            p.color = col.argb(alpha = 60); c.drawCircle(cx, cy, Math.max(rx, ry) * 1.6f, p)
            p.color = col.argb()
            if (retro) c.drawRect(cx - rx, cy - ry, cx + rx, cy + ry, p) else c.drawOval(cx - rx, cy - ry, cx + rx, cy + ry, p)
        }
    }

    /** A moving sample of a pattern: its own engine, eight bulbs, the chosen colours. */
    inner class PatternSample(private val pat: LightPattern) : View(this@MainActivity) {
        private val p = Paint(Paint.ANTI_ALIAS_FLAG)
        private val e = com.macsboost.boostbar.lights.LightEngine().apply { pattern = pat; palette = Hub.cfg.palette; speed = Hub.cfg.speed; intensity = 1.0; resize(8) }
        private var last = 0L
        override fun onDraw(c: Canvas) {
            val now = SystemClock.uptimeMillis(); if (last != 0L) e.step(Math.min(0.1, (now - last) / 1000.0)); last = now
            val r = Math.min(width / 22f, height * 0.3f)
            for (i in 0 until 8) {
                val l = e.leds[i]; val cx = width / 8f * (i + 0.5f); val cy = height / 2f
                p.color = l.c.argb(0.25 + 0.75 * l.b); c.drawCircle(cx, cy, r, p)
            }
            postInvalidateDelayed(33)
        }
    }

    /** The patterns, each with its moving sample, in a sheet from the bottom. */
    private fun patternSheet() {
        val cfg = Hub.cfg
        val dlg = android.app.Dialog(this)
        val col = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(dp(16), dp(16), dp(16), dp(16)); background = round(CARD, 20) }
        col.addView(TextView(this).apply { text = "Pattern"; textSize = 19f; typeface = Typeface.DEFAULT_BOLD; setTextColor(Color.WHITE); setPadding(dp(4), 0, 0, dp(8)) })
        for (pat in LightPattern.values()) {
            val on = pat == cfg.pattern
            val r = LinearLayout(this).apply {
                orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL; minimumHeight = dp(56); setPadding(dp(10), dp(4), dp(10), dp(4))
                background = if (on) round(0xFF2A3340.toInt(), 12, 2, ACCENT) else ripple()
                contentDescription = pat.title + if (on) ", chosen" else ""
                setOnClickListener { cfg.pattern = pat; Hub.changed(); dlg.dismiss() }
            }
            r.addView(TextView(this).apply { text = (if (on) "✓ " else "") + pat.title; textSize = 15f; setTextColor(Color.WHITE) }, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
            r.addView(PatternSample(pat), LinearLayout.LayoutParams(dp(110), dp(28)))
            col.addView(r)
        }
        dlg.setContentView(ScrollView(this).apply { addView(col) })
        dlg.window?.let { w ->
            w.setBackgroundDrawable(android.graphics.drawable.ColorDrawable(Color.TRANSPARENT))
            w.setGravity(Gravity.BOTTOM); w.setLayout(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
        }
        dlg.show()
    }

    /** A row that opens something: a name, what it is now, and a chevron. */
    private fun opener(name: String, now: String, tap: () -> Unit) {
        val r = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL; minimumHeight = dp(56); background = ripple()
            contentDescription = "$name: $now. Double tap to change"
            setOnClickListener { tap() }
        }
        val words = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        words.addView(label(name)); words.addView(TextView(this).apply { text = now; textSize = 14f; setTextColor(ACCENT) })
        r.addView(words, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
        r.addView(TextView(this).apply { text = "›"; textSize = 26f; setTextColor(SOFT) })
        into.addView(r)
    }

    private fun wallpaperSet(): Boolean = try {
        WallpaperManager.getInstance(this).wallpaperInfo?.packageName == packageName
    } catch (x: Exception) { false }

    private fun pct(v: Double) = "${Math.round(v * 100)}%"

    // ---- the screen ----------------------------------------------------------------------------------------------
    private fun rebuild() {
        if (!::list.isInitialized) return
        val cfg = Hub.cfg
        val holiday = cfg.holidayActive()
        val y = scroll.scrollY
        tabs.removeAllViews()
        for ((p, t) in listOf(Place.home to "Home", Place.apps to "Over apps", Place.lock to "Lock")) {
            val on = p == place
            tabs.addView(TextView(this).apply {
                text = t; textSize = 15f; gravity = Gravity.CENTER; minHeight = dp(44)
                setTextColor(if (on) BG else Color.WHITE); typeface = if (on) Typeface.DEFAULT_BOLD else Typeface.DEFAULT
                background = if (on) round(ACCENT, 11) else ripple()
                contentDescription = "Settings and preview for ${if (p == Place.home) "the home screen" else if (p == Place.apps) "over other apps" else "the lock screen"}" + if (on) ", chosen" else ""
                setOnClickListener { if (!on) { place = p; rebuild() } }
            }, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
        }
        preview.contentDescription = "Preview of the ${place.name} screen. Tap a part of it to go to its settings." +
            (if (holiday) " The light switch in it works: hold it, then flick up or down." else "") + " A long press on the eyes opens the About page."
        list.removeAllViews(); anchors.clear(); into = list
        // the pieces of the chosen place; the lock screen set to follow home has none of its own
        val pc: Pieces? = when (place) { Place.home -> cfg.home; Place.apps -> cfg.apps; Place.lock -> if (cfg.lockSame) null else cfg.lock }

        // About at the very top, a glaring button (the page with the shop and the tip links)
        list.addView(GlareButton("About BoostBar", true) { Hub.openAbout(this) })
        // not the wallpaper yet: the step that makes BoostBar show at all, right under About
        if (!wallpaperSet()) {
            list.addView(GlareButton("Set as wallpaper", true) { setWallpaper() })
            into.addView(TextView(this).apply { text = "BoostBar is a live wallpaper: it sits behind your icons. Android asks you to confirm it."; textSize = 14f; setTextColor(SOFT); setPadding(dp(4), dp(4), dp(4), 0) })
        }

        // Holiday mode: the desktop's "Hang holiday lights" and "In December…", as one choice
        card("Holiday", "Holiday mode") {
            segment(null, listOf("In December", "On", "Off"), cfg.holiday) { i ->
                val before = cfg.toMap(); cfg.holiday = i
                showSnack(when (i) { 1 -> "Holiday mode on"; 2 -> "Holiday mode off"; else -> "Holiday mode: in December" }, before)
            }
            note(cfg.holidayNote())
            if (holiday) toggle("Lights", cfg.power, if (cfg.power) "On. The wall switch in the bar flips them too." else "Off. The wall switch in the bar flips them too.") { cfg.power = it }
        }

        clipCard(cfg)
        screenCard(cfg, pc, holiday)

        if (holiday) {
            card("Lights", "Lights", fine = {
                slider("Speed", cfg.speed, ::pct, 0.5) { cfg.speed = it }
                slider("Brightness", cfg.intensity, ::pct, 0.7) { cfg.intensity = Math.max(0.1, it) }
                toggle("Sync", cfg.sync, when {
                    !cfg.sync -> "This phone's lights do their own thing."
                    !ClipHost.on(this) -> "Same lights as your other machines. Needs ClipBridge and another machine in its group."
                    ClipHost.inStep() -> "In sync: the switch, pattern, colours, speed, brightness, bulb type and glow. Where the lights go, bulb size and spacing stay this phone's own."
                    else -> "Same lights as your other machines, once one with BoostBar's lights is linked."
                }) { cfg.sync = it }
            }) {
                opener("Pattern", cfg.pattern.title) { patternSheet() }
                strip("Colours", LightPalette.values().size, cfg.palette.ordinal, { LightPalette.values()[it].title }, { PaletteDots(LightPalette.values()[it]) }) { cfg.palette = LightPalette.values()[it] }
                strip("Bulbs", BulbType.values().size, cfg.bulb.ordinal, { BulbType.values()[it].title }, { BulbPicture(BulbType.values()[it], cfg.retro) }) { cfg.bulb = BulbType.values()[it] }
                segment("Style", listOf("Realistic", "8-bit retro"), if (cfg.retro) 1 else 0) { cfg.retro = it == 1 }
                toggle("Warm white", cfg.warmWhite, "A fourth, warm white light makes the white") { cfg.warmWhite = it }
            }
            card("Bulb look", "Bulb look", fine = {
                num("Bulb glass", "glass", 0.0, 100.0)
                num("Transparency", "transparency", 0.0, 90.0)
                num("Spacing", "spacing", 60.0, 200.0)
                num("Droop", "droop", 0.0, 30.0) { "${Math.round(it)}" }
                num("Filament glow", "filament", 0.0, 1.0) { String.format("%.2f s", it) }
                note("The Mac's bulb settings. Droop is the sag between hooks; filament glow is how long a bulb takes to light and fade. Long press a name to put it back.")
            }) {
                num("Bulb size", "bulbSize", 60.0, 160.0)
                num("Glow", "glow", 0.0, 100.0)
            }
            card("Snow", "Snow", fine = {
                toggle("Own switch", cfg.snowOwnSwitch, "Keeps falling with the lights off") { cfg.snowOwnSwitch = it }
                toggle("Finger stirs it", cfg.snowStir, "On the home screen, as the Mac's pointer does") { cfg.snowStir = it }
                toggle("Wind", cfg.snowWind, "The weather's wind, at this phone's approximate place" +
                    (if (cfg.snowWind && Hub.windStatus.isNotEmpty()) ". " + Hub.windStatus else "")) { cfg.snowWind = it; if (it) askPlace() }
            }) {
                if (pc != null) toggle("Snow here", pc.snow, "On the ${placeWords()}") { pc.snow = it }
                segment("Amount", listOf("Light", "Medium", "Heavy"), cfg.snowAmount - 1) { cfg.snowAmount = it + 1 }
            }
        }

        barCard(cfg, pc)
        eyesCard(cfg, holiday)

        if (place != Place.apps) card("Background", "Background") {
            val has = Hub.photoFile().exists()
            segment(null, listOf("Plain", if (has) "My photo" else "My photo…"), if (cfg.photo && has) 1 else 0) {
                if (it == 0) cfg.photo = false else if (has) cfg.photo = true else pickPhoto()
            }
            if (cfg.photo && has) {
                num("Dim photo", "photoDim", 0.0, 60.0)
                actions("Choose another photo" to { pickPhoto() })
            }
            note(if (holiday) "Your own photo behind the lights, with the snow falling over it." else "Your own photo behind the bar.")
        }

        // the impact sound is its own setting, with Holiday mode on or off
        card("Sounds", "Sounds") {
            toggle("Impact sound effect", cfg.bells) { cfg.bells = it }
            if (cfg.bells) {
                val custom = Hub.customBellFile().exists()
                segment("Bell sound", listOf("Bells + ClipBridge", "Sleigh bells", if (custom && cfg.bellName.isNotEmpty()) "Your sound" else "Your own…"),
                    when (cfg.bellSound) { "bells" -> 1; "custom" -> 2; else -> 0 }) {
                    when (it) { 0 -> cfg.bellSound = "ad"; 1 -> cfg.bellSound = "bells"; else -> if (custom) cfg.bellSound = "custom" else pickBells() }
                }
                if (cfg.bellSound == "custom" && custom) { note("Your sound: ${cfg.bellName.ifEmpty { "chosen file" }}"); actions("Choose another sound" to { pickBells() }) }
            }
            if (holiday) {
                toggle("Plugging in", cfg.charging, "A run of light along the string; full and low battery have their own") { cfg.charging = it }
                actions("Try the bells" to { Hub.jingle(trying = true) }, "Try plugging in" to { preview.scene.effect("plug", 0.6) })
            } else actions("Try the bells" to { Hub.jingle(trying = true) })
        }

        card("More", "More") {
            actions("Release notes" to { openReleaseNotes() }, "Self-test" to { showSelfTest() })
            note("Widgets: add \"BoostBar switch\" or \"BoostBar controls\" from your home screen's widget list. There is also a Holiday lights tile for Quick Settings.\n\n" +
                "BoostBar ${BuildConfig.VERSION_NAME}. The CPU meter shows how fast each core is running; Android does not let apps read how busy the whole phone is.")
        }

        // a chip for each section, in order
        chipRow.removeAllViews()
        for (k in anchors.keys) chipRow.addView(TextView(this).apply {
            text = k; textSize = 14f; setTextColor(0xFFD5DCE5.toInt()); gravity = Gravity.CENTER
            background = round(CONTROL, 18); minHeight = dp(44); setPadding(dp(14), 0, dp(14), 0)
            contentDescription = "Go to $k"
            setOnClickListener { jump(k) }
        }, LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { setMargins(0, dp(4), dp(8), dp(4)) })
        scroll.post { scroll.scrollTo(0, y) }
    }

    private fun placeWords() = when (place) { Place.home -> "home screen"; Place.apps -> "layer over apps"; Place.lock -> "lock screen" }

    private fun clipCard(cfg: LightsConfig) = card("ClipBridge", "ClipBridge") {
        if (!ClipHost.on(this)) {
            note("One clipboard across this phone and your Mac, Windows and Linux machines, on your own network: no account, no server. It also keeps these lights in step with your other machines' lights. Off until you turn it on; while on, a notification stays up.")
            into.addView(GlareButton("Turn on ClipBridge", true) { ClipHost.setOn(this, true); cfg.home.clip = true; Hub.changed(); startActivity(Intent(this, com.macsboost.clipbridge.shell.ClipBridgeActivity::class.java)) })
        } else {
            val e = com.macsboost.clipbridge.shell.Bridge.engine
            val others = e?.members()?.size ?: 0
            note(when {
                e == null || e.group == null -> "On. No machines yet: add one to start."
                e.paused -> "Paused: nothing is sent or received."
                else -> "On, with $others other ${if (others == 1) "machine" else "machines"}. To send what you copied, open ClipBridge setup or tap the paperclip in the bar."
            })
            val alone = e == null || e.group == null
            // not in a group yet: the next step is adding a machine, so that button is the big glaring one
            into.addView(GlareButton(if (alone) "Pair" else "ClipBridge setup", alone) {
                startActivity(Intent(this, com.macsboost.clipbridge.shell.ClipBridgeActivity::class.java)) })
            actions("Send clipboard" to { ClipHost.sendClipboard(this) }, "Turn off" to { ClipHost.setOn(this, false); rebuild() })
        }
    }

    /** The chosen place: what it needs set up, and (in Holiday mode) where the lights go there. */
    private fun screenCard(cfg: LightsConfig, pc: Pieces?, holiday: Boolean) {
        val title = when (place) { Place.home -> "Home screen"; Place.apps -> "Over other apps"; Place.lock -> "Lock screen" }
        val setup = place != Place.home
        if (!setup && !(holiday && pc != null)) return
        card("Screen", title) {
            when (place) {
                Place.home -> {}
                Place.apps -> if (!Hub.canOverlay()) {
                    note("To show anything over other apps, Android needs you to allow it for BoostBar. Touches pass straight through; it never reads what is on screen.")
                    into.addView(GlareButton("Allow over other apps", true) {
                        try { startActivity(Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION, Uri.parse("package:$packageName"))) } catch (x: Exception) { }
                    })
                } else {
                    note("Shown over every app at up to 80% strength (Android's limit for things touches pass through). A notification stays up while it is on, with Hide for an hour.")
                    if (cfg.hideUntil > System.currentTimeMillis()) actions("Hidden for now. Show again" to { cfg.hideUntil = 0; Hub.changed() })
                }
                Place.lock -> {
                    note("The lock screen shows the wallpaper, so it needs BoostBar set as the lock screen's wallpaper too.")
                    toggle("Same as home, dimmer", cfg.lockSame, "No eyes or meters on the lock screen") { cfg.lockSame = it }
                }
            }
            if (holiday && pc != null) {
                if (place == Place.home) {
                    into.addView(label("Looks").apply { setPadding(0, dp(8), 0, dp(6)) })
                    actions("Classic" to { look("classic") }, "Full show" to { look("full") })
                    actions("Quiet" to { look("quiet") }, "Meters" to { look("meters") })
                }
                segment("Lights", listOf("Off", "Top", "All round"), pc.lights) { pc.lights = it }
                if (pc.lights == 2) toggle("Bottom edge", pc.bottom, "Crosses the dock") { pc.bottom = it }
                if (pc.lights != 0) toggle("Wires", pc.wires, if (pc.wires) "The bulbs hang from a swagging wire" else "The bulbs sit at the edge") { pc.wires = it }
                toggle("Wall switch", pc.sw, "In the bar: hold it, then flick up or down. Two quick taps also flip it") { pc.sw = it }
            }
        }
    }

    private fun look(k: String) {
        val before = Hub.cfg.toMap(); Hub.cfg.applyLook(k); Hub.changed()
        showSnack("${mapOf("classic" to "Classic", "full" to "Full show", "quiet" to "Quiet", "meters" to "Meters")[k]} look", before)
    }

    /** The bar: the eyes, the meters and the paperclip for the chosen place, its size and backdrop. */
    private fun barCard(cfg: LightsConfig, pc: Pieces?) = card("Bar", "Bar", fine = {
        num("Backdrop", "plate", -1.0, 1.0) { if (it < -0.05) "Dark ${Math.round(-it * 100)}%" else if (it > 0.05) "Light ${Math.round(it * 100)}%" else "Clear" }
        if (pc != null) slider("Dimmer", pc.brightness, ::pct, 1.0) { pc.brightness = Math.max(0.15, it) }
        note("Backdrop is the plate behind the meters, as on the Mac. Long press the eyes for the About page, or anywhere else on the bar for these settings.")
    }) {
        if (pc == null) note("The lock screen follows the home screen: its lights, dimmer, with no eyes or meters.")
        else {
            toggle("Eyes", pc.eyes) { pc.eyes = it }
            segment("Network", listOf("Off", "Graph", "Slim bar"), pc.net) { pc.net = it }
            segment("CPU speed", listOf("Off", "Bars", "Slim", "Gauge"), pc.cpu) { pc.cpu = it }
            if (ClipHost.on(this)) toggle("Paperclip", pc.clip, "Tap it to send what you copied") { pc.clip = it }
        }
        // from 60% up to as wide as this phone's screen, with the pieces the bar holds here
        val most = Math.max(1.0, preview.scene.barMaxScale.toDouble())
        val span = most - 0.6
        slider("Bar size", ((cfg.barSize.coerceAtMost(most)) - 0.6) / span,
            { if (it >= 0.995) "Full width" else "${Math.round((0.6 + it * span) * 100)}%" }, ((1.8 - 0.6) / span).coerceAtMost(1.0)) {
            cfg.barSize = if (it >= 0.995) 8.0 else 0.6 + it * span
        }
    }

    private fun eyesCard(cfg: LightsConfig, holiday: Boolean) {
        val on = Emotion.values().count { cfg.moodOn(it) }
        card("Eyes", "Eyes", fineLabel = if (holiday) "Moods: $on of ${Emotion.values().size} on" else "Santa hat and moods", fine = {
            if (!holiday) segment("Santa hat", listOf("With Holiday mode", "Always", "Never"), cfg.santa) { cfg.santa = it }
            note("Moods, as on the Mac. Tap Try to see one in the preview.")
            val why = mapOf(Emotion.sleepy to "untouched for 3 minutes", Emotion.alarmed to "CPU pegged, or battery at 10%",
                Emotion.angry to "CPU busy for 20 seconds", Emotion.sweating to "running hot", Emotion.happy to "charger in, or a big download done",
                Emotion.sad to "no internet, or battery at 15%", Emotion.suspicious to "a finger resting by the eyes",
                Emotion.skeptical to "a fast swipe", Emotion.startled to "touched after a minute away", Emotion.bored to "an eye roll when idle",
                Emotion.hearts to "the About page's tip")
            for (m in Emotion.values()) {
                val name = m.name.replaceFirstChar { it.uppercase() }
                val rr = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL }
                into.addView(rr)
                val saved = into; into = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
                toggle(name, cfg.moodOn(m), why[m]) { cfg.setMood(m, it) }
                rr.addView(into, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
                into = saved
                rr.addView(TextView(this).apply {
                    text = "Try"; textSize = 14f; setTextColor(ACCENT); typeface = Typeface.DEFAULT_BOLD; gravity = Gravity.CENTER
                    minWidth = dp(56); minHeight = dp(48); background = ripple(); contentDescription = "Try $name in the preview"
                    setOnClickListener { preview.scene.eyes.trigger(m, if (m == Emotion.startled) 0.9 else 3.0, force = true) }
                }, LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { leftMargin = dp(4) })
            }
        }) {
            segment("Size", listOf("Small", "Medium", "Large"), cfg.eyeSize) { cfg.eyeSize = it }
            toggle("Googly", cfg.googly) { cfg.googly = it }
            toggle("Blink", cfg.eyeBlink) { cfg.eyeBlink = it }
            if (holiday) segment("Santa hat", listOf("With Holiday mode", "Always", "Never"), cfg.santa) { cfg.santa = it }
        }
    }

    private fun openReleaseNotes() {
        try { startActivity(Intent(Intent.ACTION_VIEW, Uri.parse("https://github.com/macsboost/BoostBar/releases"))) } catch (x: Exception) { }
    }

    // ---- your own bell sound ---------------------------------------------------------------------------------
    private fun pickBells() {
        try {
            startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE).setType("audio/*"), PICK_BELLS)
        } catch (x: Exception) {
            AlertDialog.Builder(this).setMessage("This phone has no file picker for sounds.").setPositiveButton("OK", null).show()
        }
    }

    @Deprecated("Activity result, the plain platform way (this app has no support libraries)")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        @Suppress("DEPRECATION") super.onActivityResult(requestCode, resultCode, data)
        val uri = data?.data
        if (requestCode == PICK_PHOTO && resultCode == RESULT_OK && uri != null) {
            Thread {
                val ok = Hub.takePhoto(uri)
                Hub.main.post {
                    if (ok) { Hub.cfg.photo = true; Hub.changed() }
                    else AlertDialog.Builder(this).setMessage("That photo could not be read.").setPositiveButton("OK", null).show()
                }
            }.start()
            return
        }
        if (requestCode != PICK_BELLS || resultCode != RESULT_OK || uri == null) return
        var name = uri.lastPathSegment?.substringAfterLast('/') ?: "sound"
        try {
            contentResolver.query(uri, arrayOf(android.provider.OpenableColumns.DISPLAY_NAME), null, null, null)?.use { c ->
                if (c.moveToFirst() && !c.isNull(0)) name = c.getString(0)
            }
        } catch (x: Exception) { }
        Thread {
            val why = Hub.useCustomBells(uri, name)
            Hub.main.post {
                if (why != null) AlertDialog.Builder(this).setTitle("Can't use that sound").setMessage(why).setPositiveButton("OK", null).show()
                else { rebuild(); Hub.jingle(trying = true) }
            }
        }.start()
    }

    private fun setWallpaper() {
        try {
            startActivity(Intent(WallpaperManager.ACTION_CHANGE_LIVE_WALLPAPER)
                .putExtra(WallpaperManager.EXTRA_LIVE_WALLPAPER_COMPONENT, ComponentName(this, LightsWallpaper::class.java)))
        } catch (x: Exception) {
            try { startActivity(Intent(WallpaperManager.ACTION_LIVE_WALLPAPER_CHOOSER)) } catch (y: Exception) {
                AlertDialog.Builder(this).setMessage("This phone has no live wallpaper chooser, so the home screen lights cannot be set here. Lights over apps still work.").setPositiveButton("OK", null).show()
            }
        }
    }

    // ---- self-test ----------------------------------------------------------------------------------------------
    /** The lights' own checks (the patterns against the Mac and Windows numbers among them), then drawing every
     *  place on this phone's own canvas, and the settings through this phone's store. */
    private fun runSelfTest(): Pair<List<String>, Boolean> {
        val rep = LightsSelfTest.run()
        val lines = ArrayList(rep.lines); var ok = rep.ok
        fun check(name: String, f: () -> Boolean) {
            val pass = try { f() } catch (x: Throwable) { lines.add("  $name: $x"); false }
            lines.add((if (pass) "PASS " else "FAIL ") + name); if (!pass) ok = false
        }
        check("draws every place on this phone's canvas") {
            val bmp = Bitmap.createBitmap(360, 760, Bitmap.Config.ARGB_8888)
            val painter = CanvasPainter(); painter.canvas = Canvas(bmp)
            val cfg = LightsConfig(); cfg.holiday = 1; cfg.apps = Pieces(lights = 1, sw = true, eyes = true, net = 2, cpu = 3)   // on in any month
            val rd = Readings(); rd.cores = floatArrayOf(0.2f, 0.9f, 0.4f, 0.6f)
            var lit = 0
            for (p in Place.values()) {
                bmp.eraseColor(0)
                val s = Scene(42); val pc = cfg.of(p)
                s.layout(360, 760, 1f, 24f, 24f, pc)
                repeat(30) { s.step(0.033, 0.2f, 0.9f, pc, cfg) }
                s.draw(painter, pc, cfg, rd)
                var n = 0
                for (y in 0 until 760 step 4) for (x in 0 until 360 step 4) if (bmp.getPixel(x, y) != 0) n++
                if (n > 50) lit++
            }
            lit == 3
        }
        check("settings survive this phone's store") {
            val p = getSharedPreferences("selftest", Context.MODE_PRIVATE)
            val a = LightsConfig(); a.applyLook("quiet"); a.apps = Pieces(lights = 2, cpu = 3); a.lockSame = false
            val e = p.edit().clear(); for ((k, v) in a.toMap()) e.putString(k, v); e.commit()
            val b = LightsConfig.fromMap(p.all.mapNotNull { (k, v) -> (v as? String)?.let { k to it } }.toMap())
            p.edit().clear().commit()
            b.toMap() == a.toMap()
        }
        check("ClipBridge is off until it is turned on: opening BoostBar starts no engine and no network") {
            ClipHost.on(this) || com.macsboost.clipbridge.shell.Bridge.engine == null
        }
        check("the wallpaper, the layer over apps, both widgets, the tiles and ClipBridge's service are in this install") {
            listOf(LightsWallpaper::class.java, OverlayService::class.java, SwitchWidget::class.java, PanelWidget::class.java, LightsTile::class.java, Control::class.java,
                com.macsboost.clipbridge.shell.BridgeService::class.java, com.macsboost.boostbar.clip.SendTileService::class.java, com.macsboost.clipbridge.shell.BootReceiver::class.java)
                .all { c -> try { packageManager.getServiceInfo(ComponentName(this, c), 0); true } catch (x: Exception) {
                    try { packageManager.getReceiverInfo(ComponentName(this, c), 0); true } catch (y: Exception) { false } } }
        }
        check("the switch needs a hold and then a flick, and a plain tap does nothing") {
            var flips = 0; var last: Boolean? = null
            val g = SwitchGesture(1f) { flips++; last = it }
            val rect = floatArrayOf(10f, 10f, 60f, 60f)
            fun ev(a: Int, y: Float, t: Long) = MotionEvent.obtain(0, t, a, 30f, y, 0)
            g.touch(ev(MotionEvent.ACTION_DOWN, 40f, 1000), rect); g.touch(ev(MotionEvent.ACTION_UP, 40f, 1050), rect)        // a tap
            val tapOnly = flips == 0
            g.touch(ev(MotionEvent.ACTION_DOWN, 40f, 3000), rect); g.touch(ev(MotionEvent.ACTION_MOVE, 5f, 3050), rect)       // a flick with no hold
            g.touch(ev(MotionEvent.ACTION_UP, 5f, 3060), rect)
            val noHold = flips == 0
            g.touch(ev(MotionEvent.ACTION_DOWN, 40f, 6000), rect); Hub.readings.armed = true                                  // held
            g.touch(ev(MotionEvent.ACTION_MOVE, 5f, 6400), rect); g.touch(ev(MotionEvent.ACTION_UP, 5f, 6450), rect)
            tapOnly && noHold && flips == 1 && last == true
        }
        check("every control on the settings screen is big enough for a finger and named for TalkBack") {
            val why: String? = if (android.os.Looper.myLooper() == android.os.Looper.getMainLooper()) uiProblems() else {
                val latch = java.util.concurrent.CountDownLatch(1); var r: String? = "not run"
                Hub.main.postDelayed({ r = uiProblems(); latch.countDown() }, 1500)
                latch.await(10, java.util.concurrent.TimeUnit.SECONDS); r
            }
            if (why != null) lines.add("  $why")
            why == null
        }
        lines.add(if (ok) "RESULT PASS" else "RESULT FAIL")
        return lines to ok
    }

    /** What is wrong with the settings screen's controls, or null: each tappable thing at least 44 dp tall, with a name. */
    private fun uiProblems(): String? {
        if (!::list.isInitialized) return "the screen is not made"
        val bad = ArrayList<String>(); var n = 0
        fun walk(v: View) {
            if (v.visibility != View.VISIBLE) return
            if (v.isClickable && v.width > 0 && v !is SeekBar) {
                n++
                val name = v.contentDescription ?: (v as? TextView)?.text
                if (name.isNullOrBlank()) bad.add("a ${v.javaClass.simpleName} with no name")
                if (v.height < dp(44) - 1) bad.add("\"$name\" is ${(v.height / d).toInt()} dp tall")
            }
            if (v is ViewGroup) for (i in 0 until v.childCount) walk(v.getChildAt(i))
        }
        walk(window.decorView)
        if (n < 10) bad.add("only $n controls found")
        return if (bad.isEmpty()) null else bad.take(6).joinToString("; ")
    }

    private fun selfTest() {
        Thread {
            val (lines, _) = try { runSelfTest() } catch (x: Throwable) { listOf("  $x", "RESULT FAIL") to false }
            for (l in lines) Log.i("BoostBarSelfTest", l)
        }.start()
    }

    private fun showSelfTest() {
        val (lines, ok) = runSelfTest()
        AlertDialog.Builder(this).setTitle(if (ok) "Self-test passed" else "Self-test FAILED").setMessage(lines.joinToString("\n")).setPositiveButton("OK", null).show()
    }
}
