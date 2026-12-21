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
import com.macsboost.boostbar.clip.clearOfBars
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

        override fun onTouchEvent(e: MotionEvent): Boolean {
            Hub.lastTouch = SystemClock.uptimeMillis()
            scene.finger(if (e.actionMasked == MotionEvent.ACTION_UP || e.actionMasked == MotionEvent.ACTION_CANCEL) Float.NaN else e.x, e.y)
            scene.eyes.touch(if (e.actionMasked == MotionEvent.ACTION_UP || e.actionMasked == MotionEvent.ACTION_CANCEL) Float.NaN else e.x, e.y, d * 0.8f)
            if (gesture.touch(e, scene.switchRect)) parent.requestDisallowInterceptTouchEvent(true)
            if (clipTap.tap(e, scene.clipRect)) ClipHost.sendClipboard(context)
            if (eyesPress.touch(e, scene.eyesRect)) parent.requestDisallowInterceptTouchEvent(true)
            return true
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
        if (intent.getBooleanExtra("clipselftest", false)) startActivity(Intent(this, com.macsboost.boostbar.clip.ClipBridgeActivity::class.java).putExtra("selftest", true))
        if (intent.getStringExtra("place") == "apps") place = Place.apps
        val root = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setBackgroundColor(0xFF10151C.toInt()) }.clearOfBars()
        val chips = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER; setPadding(dp(12), dp(10), dp(12), dp(6)) }
        root.addView(chips)
        preview = Preview(this)
        root.addView(preview, LinearLayout.LayoutParams(dp(210), dp(300)).apply { gravity = Gravity.CENTER_HORIZONTAL; bottomMargin = dp(8) })
        list = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(dp(14), 0, dp(14), dp(24)) }
        root.addView(ScrollView(this).apply { addView(list) }, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f))
        setContentView(root)
        chipRow = chips
        rebuild()
    }

    private lateinit var chipRow: LinearLayout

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
        if (intent.getBooleanExtra("clipselftest", false)) startActivity(Intent(this, com.macsboost.boostbar.clip.ClipBridgeActivity::class.java).putExtra("selftest", true))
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

    override fun onResume() { super.onResume(); Hub.acquire(); Hub.add(this); OverlayService.sync(this); com.macsboost.boostbar.clip.BridgeService.start(this); rebuild() }
    override fun onPause() { Hub.remove(this); Hub.release(); super.onPause() }
    override fun onConfig() { rebuild() }
    override fun onEffect(name: String, level: Double) = preview.scene.effect(name, level)
    override fun onKnock(strength: Float) = preview.scene.knock(strength)

    // ---- the pieces of the screen -------------------------------------------------------------------------------
    private fun pill(text: String, on: Boolean, tap: () -> Unit) = TextView(this).apply {
        this.text = text; textSize = 14f; setTextColor(if (on) 0xFF10151C.toInt() else 0xFFD5DCE5.toInt()); gravity = Gravity.CENTER
        typeface = if (on) Typeface.DEFAULT_BOLD else Typeface.DEFAULT
        background = GradientDrawable().apply { cornerRadius = dp(18).toFloat(); setColor(if (on) 0xFFFFD166.toInt() else 0xFF222B36.toInt()) }
        setPadding(dp(14), dp(8), dp(14), dp(8)); minHeight = dp(40)
        layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { setMargins(dp(4), dp(4), dp(4), dp(4)) }
        setOnClickListener { tap() }
    }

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

    private fun heading(t: String) = TextView(this).apply {
        text = t; textSize = 12f; setTextColor(0xFF8A96A6.toInt()); typeface = Typeface.DEFAULT_BOLD; letterSpacing = 0.08f
        setPadding(dp(4), dp(16), 0, dp(4))
    }

    private fun note(t: String) = TextView(this).apply { text = t; textSize = 13f; setTextColor(0xFFA9B4C2.toInt()); setPadding(dp(4), dp(4), dp(4), dp(6)) }

    /** One row: a name, and the choices beside it. Tapping a choice sets it at once. */
    private fun row(name: String, choices: List<String>, chosen: Int, pick: (Int) -> Unit) {
        val r = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL }
        r.addView(TextView(this).apply { text = name; textSize = 15f; setTextColor(Color.WHITE) }, LinearLayout.LayoutParams(dp(92), ViewGroup.LayoutParams.WRAP_CONTENT))
        val opts = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
        for ((i, c) in choices.withIndex()) opts.addView(pill(c, i == chosen) { pick(i); Hub.changed() })
        r.addView(android.widget.HorizontalScrollView(this).apply { isHorizontalScrollBarEnabled = false; addView(opts) }, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
        list.addView(r)
    }

    private fun onOff(name: String, v: Boolean, set: (Boolean) -> Unit) = row(name, listOf("Off", "On"), if (v) 1 else 0) { set(it == 1) }

    private fun slider(name: String, v: Double, set: (Double) -> Unit) {
        val r = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL; minimumHeight = dp(48) }
        r.addView(TextView(this).apply { text = name; textSize = 15f; setTextColor(Color.WHITE) }, LinearLayout.LayoutParams(dp(92), ViewGroup.LayoutParams.WRAP_CONTENT))
        r.addView(SeekBar(this).apply {
            max = 100; progress = (v * 100).toInt()
            setOnSeekBarChangeListener(object : SeekBar.OnSeekBarChangeListener {
                override fun onProgressChanged(s: SeekBar?, p: Int, fromUser: Boolean) { if (fromUser) set(p / 100.0) }
                override fun onStartTrackingTouch(s: SeekBar?) {}
                override fun onStopTrackingTouch(s: SeekBar?) { Hub.changed() }
            })
        }, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
        list.addView(r)
    }

    private fun wallpaperSet(): Boolean = try {
        WallpaperManager.getInstance(this).wallpaperInfo?.packageName == packageName
    } catch (x: Exception) { false }

    private fun button(t: String, tap: () -> Unit) = list.addView(pill(t, true, tap))

    /** A slider for one of the Mac's number settings (LightsConfig.nums), over its own range, with its value shown. */
    private fun num(name: String, key: String, lo: Double, hi: Double) {
        val cfg = Hub.cfg
        val v = cfg.nums()[key] ?: lo
        slider(name, (v - lo) / (hi - lo)) { cfg.setNum(key, lo + it * (hi - lo)); preview.invalidate() }
    }

    private fun rebuild() {
        if (!::list.isInitialized) return
        val cfg = Hub.cfg
        chipRow.removeAllViews()
        for ((p, t) in listOf(Place.home to "Home screen", Place.apps to "Over apps", Place.lock to "Lock screen"))
            chipRow.addView(pill(t, p == place) { place = p; rebuild() })
        list.removeAllViews()
        preview.contentDescription = "Preview of the ${place.name} lights. The light switch in it works: hold it, then flick up or down. A long press on the eyes opens the About page."
        // About at the very top, a glaring button (the page with the shop and the tip links)
        list.addView(GlareButton("About BoostBar", true) { Hub.openAbout(this) })
        // ClipBridge next, above the lights
        list.addView(heading("CLIPBRIDGE"))
        if (!ClipHost.on(this)) {
            list.addView(note("One clipboard across this phone and your Mac, Windows and Linux machines, on your own network: no account, no server. It also keeps these lights in step with the lights on those machines. Off until you turn it on; while on, a notification stays up."))
            list.addView(GlareButton("Turn on ClipBridge", true) { ClipHost.setOn(this, true); cfg.home.clip = true; Hub.changed(); startActivity(Intent(this, com.macsboost.boostbar.clip.ClipBridgeActivity::class.java)) })
        } else {
            val e = com.macsboost.boostbar.clip.Bridge.engine
            val others = e?.members()?.size ?: 0
            list.addView(note(when {
                e == null || e.group == null -> "On. No machines yet: add one to start."
                e.paused -> "Paused: nothing is sent or received."
                else -> "On, in a group with $others other ${if (others == 1) "machine" else "machines"}. Tap the paperclip in the bar to send what you copied."
            }))
            val alone = e == null || e.group == null
            // not in a group yet: the next step is adding a machine, so that button is the big glaring one
            list.addView(GlareButton(if (alone) "Add a machine" else "Machines and pairing", alone) {
                startActivity(Intent(this, com.macsboost.boostbar.clip.ClipBridgeActivity::class.java)) })
            val cb = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
            cb.addView(pill("Send clipboard", false) { ClipHost.sendClipboard(this) })
            cb.addView(pill("Turn off", false) { ClipHost.setOn(this, false); rebuild() })
            list.addView(android.widget.HorizontalScrollView(this).apply { isHorizontalScrollBarEnabled = false; addView(cb) })
        }

        when (place) {
            Place.home -> {
                if (!wallpaperSet()) {
                    list.addView(note("The lights are a live wallpaper: they sit behind your icons. Android asks you to confirm it."))
                    button("Set as wallpaper") { setWallpaper() }
                }
                list.addView(heading("LOOK"))
                val looks = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
                for ((k, t) in listOf("classic" to "Classic", "full" to "Full show", "quiet" to "Quiet", "meters" to "Meters"))
                    looks.addView(pill(t, false) { cfg.applyLook(k); Hub.changed() })
                list.addView(android.widget.HorizontalScrollView(this).apply { isHorizontalScrollBarEnabled = false; addView(looks) })
                pieces(cfg.home, true)
            }
            Place.apps -> {
                if (!Hub.canOverlay()) {
                    list.addView(note("To show anything over other apps, Android needs you to allow it for BoostBar. Touches pass straight through; it never reads what is on screen."))
                    button("Allow over other apps") {
                        try { startActivity(Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION, Uri.parse("package:$packageName"))) } catch (x: Exception) { }
                    }
                } else {
                    list.addView(note("Shown over every app at up to 80% strength (Android's limit for things touches pass through). A notification stays up while it is on, with Hide for an hour."))
                    if (cfg.hideUntil > System.currentTimeMillis()) button("Hidden for now. Show again") { cfg.hideUntil = 0; Hub.changed() }
                }
                pieces(cfg.apps, false)
            }
            Place.lock -> {
                list.addView(note("The lock screen shows the wallpaper, so it needs BoostBar set as the wallpaper for the lock screen too."))
                row("Lock screen", listOf("Same as home, dimmer", "Its own"), if (cfg.lockSame) 0 else 1) { cfg.lockSame = it == 0 }
                if (!cfg.lockSame) pieces(cfg.lock, false)
            }
        }

        if (place != Place.apps) {
            list.addView(heading("BACKGROUND"))
            val has = Hub.photoFile().exists()
            row("Behind", listOf("Plain", if (has) "My photo" else "My photo…"), if (cfg.photo && has) 1 else 0) {
                if (it == 0) cfg.photo = false else if (has) cfg.photo = true else pickPhoto()
            }
            if (cfg.photo && has) {
                num("Dim photo", "photoDim", 0.0, 60.0)
                button("Choose another photo") { pickPhoto() }
            }
            list.addView(note("Your own photo behind the lights, with the snow falling over it. It is copied into the app, so it stays if the original moves."))
        }

        list.addView(heading("BAR"))
        slider("Bar size", (Hub.cfg.barSize - 0.6) / 1.2) { Hub.cfg.barSize = 0.6 + it * 1.2; preview.invalidate() }
        num("Backdrop", "plate", -1.0, 1.0)
        list.addView(note("Backdrop is the plate behind the meters, as on the Mac: left for dark, right for light. Long press the eyes for the About page, or anywhere else on the bar for these settings."))

        list.addView(heading("LIGHTS"))
        onOff("Light switch", cfg.power) { cfg.power = it }
        onOff("Sync", cfg.sync) { cfg.sync = it }
        list.addView(note(when {
            !cfg.sync -> "This phone's lights do their own thing."
            !ClipHost.on(this) -> "Same lights at the same moment as your other machines. Needs ClipBridge (above) and another machine in its group."
            ClipHost.inStep() -> "In sync with your other machines: the switch, pattern, colours, speed, brightness, bulb type and glow are shared. Where the lights go, bulb size and spacing stay this phone's own."
            else -> "Same lights at the same moment as your other machines, once another of them with BoostBar's lights is linked."
        }))
        row("Pattern", LightPattern.values().map { it.title }, cfg.pattern.ordinal) { cfg.pattern = LightPattern.values()[it] }
        row("Colours", LightPalette.values().map { it.title }, cfg.palette.ordinal) { cfg.palette = LightPalette.values()[it] }
        onOff("Warm-white", cfg.warmWhite) { cfg.warmWhite = it }
        slider("Speed", cfg.speed) { cfg.speed = it }
        slider("Brightness", cfg.intensity) { cfg.intensity = it }

        list.addView(heading("BULBS"))
        row("Style", listOf("Realistic", "8-bit retro"), if (cfg.retro) 1 else 0) { cfg.retro = it == 1 }
        row("Bulbs", BulbType.values().map { it.title }, cfg.bulb.ordinal) { cfg.bulb = BulbType.values()[it] }
        num("Bulb size", "bulbSize", 60.0, 160.0)
        num("Glow", "glow", 0.0, 100.0)
        num("Bulb glass", "glass", 0.0, 100.0)
        num("Transparency", "transparency", 0.0, 90.0)
        num("Spacing", "spacing", 60.0, 200.0)
        num("Droop", "droop", 0.0, 30.0)
        num("Filament glow", "filament", 0.0, 1.0)
        list.addView(note("The same bulb settings as the Mac's Settings ▸ Lights. Droop is the sag between hooks; filament glow is how long a bulb takes to light and fade."))

        list.addView(heading("SNOW"))
        row("Amount", listOf("Light", "Medium", "Heavy"), cfg.snowAmount - 1) { cfg.snowAmount = it + 1 }
        onOff("Own switch", cfg.snowOwnSwitch) { cfg.snowOwnSwitch = it }
        list.addView(note("Give snow its own switch: it keeps falling with the lights off. Snow moves 30 times a second (15 in battery saver)."))
        onOff("Finger", cfg.snowStir) { cfg.snowStir = it }
        list.addView(note("Your finger stirs the snow on the home screen, near flakes more than far ones, as the pointer does on the Mac. Tilting the phone always sends the snow downhill, and a knock throws it about."))
        onOff("Wind", cfg.snowWind) { cfg.snowWind = it; if (it) askPlace() }
        list.addView(note("The weather's wind blows the snow, on top of the tilt: Open-Meteo, at this phone's approximate location, about every half hour while the snow shows." +
            (if (cfg.snowWind && Hub.windStatus.isNotEmpty()) " " + Hub.windStatus else "")))

        list.addView(heading("EYES"))
        row("Size", listOf("Small", "Medium", "Large"), cfg.eyeSize) { cfg.eyeSize = it }
        onOff("Googly", cfg.googly) { cfg.googly = it }
        onOff("Blink", cfg.eyeBlink) { cfg.eyeBlink = it }
        row("Santa hat", listOf("In December", "Always", "Never"), cfg.santa) { cfg.santa = it }
        list.addView(note("Moods, as on the Mac. Tap Try to see one in the preview."))
        val why = mapOf(Emotion.sleepy to "untouched for 3 minutes", Emotion.alarmed to "CPU pegged, or battery at 10%",
            Emotion.angry to "CPU busy for 20 seconds", Emotion.sweating to "running hot", Emotion.happy to "charger in, or a big download done",
            Emotion.sad to "no internet, or battery at 15%", Emotion.suspicious to "a finger resting by the eyes",
            Emotion.skeptical to "a fast swipe", Emotion.startled to "touched after a minute away", Emotion.bored to "an eye roll when idle",
            Emotion.hearts to "the About page's tip")
        for (m in Emotion.values()) {
            val rr = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL }
            rr.addView(TextView(this).apply {
                text = m.name.replaceFirstChar { it.uppercase() } + "\n" + why[m]; textSize = 13f; setTextColor(Color.WHITE)
            }, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
            rr.addView(pill("Try", false) { preview.scene.eyes.trigger(m, if (m == Emotion.startled) 0.9 else 3.0, force = true) })
            rr.addView(pill(if (cfg.moodOn(m)) "On" else "Off", cfg.moodOn(m)) { cfg.setMood(m, !cfg.moodOn(m)); Hub.changed() })
            list.addView(rr)
        }

        list.addView(heading("SOUNDS"))
        onOff("Sleigh bells", cfg.bells) { cfg.bells = it }
        if (cfg.bells) {
            val custom = Hub.customBellFile().exists()
            row("Bell sound", listOf("Bells + ClipBridge", "Sleigh bells", if (custom && cfg.bellName.isNotEmpty()) "Your sound" else "Your own sound…"),
                when (cfg.bellSound) { "bells" -> 1; "custom" -> 2; else -> 0 }) {
                when (it) {
                    0 -> cfg.bellSound = "ad"
                    1 -> cfg.bellSound = "bells"
                    else -> if (custom) cfg.bellSound = "custom" else pickBells()
                }
            }
            if (cfg.bellSound == "custom" && custom) {
                list.addView(note("Your sound: ${cfg.bellName.ifEmpty { "chosen file" }}"))
                button("Choose another sound") { pickBells() }
            }
        }
        list.addView(note("A hard shake rings the bells while the lights are on and the phone's ringer is on. Your own sound can be any audio file up to 30 seconds."))
        onOff("Charging", cfg.charging) { cfg.charging = it }
        list.addView(note("Plugging in sends a run of light along the string; full and low battery have their own."))
        val tries = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
        tries.addView(pill("Try the bells", false) { Hub.jingle(trying = true) })
        tries.addView(pill("Try plugging in", false) { preview.scene.effect("plug", 0.6) })
        tries.addView(pill("Self-test", false) { showSelfTest() })
        list.addView(android.widget.HorizontalScrollView(this).apply { isHorizontalScrollBarEnabled = false; addView(tries) })
        val about = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
        about.addView(pill("Release notes", false) { openReleaseNotes() })
        list.addView(android.widget.HorizontalScrollView(this).apply { isHorizontalScrollBarEnabled = false; addView(about) })
        list.addView(note("Widgets: add \"BoostBar switch\" or \"BoostBar controls\" from your home screen's widget list. There is also a Holiday lights tile for Quick Settings.\n\nBoostBar ${BuildConfig.VERSION_NAME}. The CPU meter shows how fast each core is running; Android does not let apps read how busy the whole phone is."))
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

    private fun pieces(pc: Pieces, home: Boolean) {
        list.addView(heading("PIECES"))
        row("Lights", listOf("Off", "Top", "All round"), pc.lights) { pc.lights = it }
        if (pc.lights == 2) onOff("Bottom edge", pc.bottom) { pc.bottom = it }
        if (pc.lights != 0) onOff("Wires", pc.wires) { pc.wires = it }
        onOff("Snow", pc.snow) { pc.snow = it }
        onOff("Wall switch", pc.sw) { pc.sw = it }
        onOff("Eyes", pc.eyes) { pc.eyes = it }
        row("Network", listOf("Off", "Graph", "Slim bar"), pc.net) { pc.net = it }
        row("CPU speed", listOf("Off", "Bar graph", "Slim bar", "Gauge"), pc.cpu) { pc.cpu = it }
        if (ClipHost.on(this)) onOff("Paperclip", pc.clip) { pc.clip = it }
        slider("Dimmer", pc.brightness) { pc.brightness = Math.max(0.15, it) }
        if (home) list.addView(note("The wall switch: hold it for a moment, then flick up for on or down for off. Two quick taps also flip it."))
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
            val cfg = LightsConfig(); cfg.apps = Pieces(lights = 1, sw = true, eyes = true, net = 2, cpu = 3)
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
            ClipHost.on(this) || com.macsboost.boostbar.clip.Bridge.engine == null
        }
        check("the wallpaper, the layer over apps, both widgets, the tiles and ClipBridge's service are in this install") {
            listOf(LightsWallpaper::class.java, OverlayService::class.java, SwitchWidget::class.java, PanelWidget::class.java, LightsTile::class.java, Control::class.java,
                com.macsboost.boostbar.clip.BridgeService::class.java, com.macsboost.boostbar.clip.SendTileService::class.java, com.macsboost.boostbar.clip.BootReceiver::class.java)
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
        lines.add(if (ok) "RESULT PASS" else "RESULT FAIL")
        return lines to ok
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
