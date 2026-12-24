// BoostBar for Android. Copyright (c) 2026 Mac McAlpine / MacsBoost. MIT License (see the LICENSE file at the top).
package com.macsboost.boostbar

import android.appwidget.AppWidgetManager
import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.Path
import android.graphics.RectF
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.MediaPlayer
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.TrafficStats
import android.os.BatteryManager
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.provider.Settings
import android.util.Log
import com.macsboost.boostbar.lights.LightsConfig
import com.macsboost.boostbar.lights.Painter
import com.macsboost.boostbar.lights.Readings
import java.io.File
import java.util.concurrent.CopyOnWriteArrayList

/** Draws the lights' shapes on an Android Canvas. */
class CanvasPainter : Painter {
    var canvas: Canvas? = null
    private val fill = Paint(Paint.ANTI_ALIAS_FLAG)
    private val stroke = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE; strokeCap = Paint.Cap.ROUND; strokeJoin = Paint.Join.ROUND }
    private val path = Path()
    private val box = RectF()

    override fun polyline(pts: FloatArray, count: Int, width: Float, argb: Int) {
        val c = canvas ?: return
        if (count < 2) return
        path.rewind(); path.moveTo(pts[0], pts[1])
        for (i in 1 until count) path.lineTo(pts[i * 2], pts[i * 2 + 1])
        stroke.color = argb; stroke.strokeWidth = width
        c.drawPath(path, stroke)
    }
    override fun line(x0: Float, y0: Float, x1: Float, y1: Float, width: Float, argb: Int) {
        stroke.color = argb; stroke.strokeWidth = width
        canvas?.drawLine(x0, y0, x1, y1, stroke)
    }
    override fun circle(cx: Float, cy: Float, r: Float, argb: Int) { fill.color = argb; canvas?.drawCircle(cx, cy, r, fill) }
    override fun oval(cx: Float, cy: Float, rx: Float, ry: Float, degrees: Float, argb: Int) {
        val c = canvas ?: return
        fill.color = argb; box.set(cx - rx, cy - ry, cx + rx, cy + ry)
        if (degrees == 0f) { c.drawOval(box, fill); return }
        c.save(); c.rotate(degrees, cx, cy); c.drawOval(box, fill); c.restore()
    }
    override fun rect(x: Float, y: Float, w: Float, h: Float, radius: Float, argb: Int) {
        fill.color = argb; box.set(x, y, x + w, y + h)
        canvas?.drawRoundRect(box, radius, radius, fill)
    }
    override fun polygon(pts: FloatArray, count: Int, argb: Int) {
        val c = canvas ?: return
        if (count < 3) return
        path.rewind(); path.moveTo(pts[0], pts[1])
        for (i in 1 until count) path.lineTo(pts[i * 2], pts[i * 2 + 1])
        path.close(); fill.color = argb; c.drawPath(path, fill)
    }
    private val shade = Paint(Paint.ANTI_ALIAS_FLAG)
    override fun gradientOval(cx: Float, cy: Float, rx: Float, ry: Float, top: Int, bottom: Int) {
        shade.shader = android.graphics.LinearGradient(cx, cy - ry, cx, cy + ry, top, bottom, android.graphics.Shader.TileMode.CLAMP)
        box.set(cx - rx, cy - ry, cx + rx, cy + ry); canvas?.drawOval(box, shade)
    }
    override fun strokeOval(cx: Float, cy: Float, rx: Float, ry: Float, width: Float, argb: Int) {
        stroke.color = argb; stroke.strokeWidth = width; box.set(cx - rx, cy - ry, cx + rx, cy + ry); canvas?.drawOval(box, stroke)
    }
    private val clipPath = Path()
    override fun clipOval(cx: Float, cy: Float, rx: Float, ry: Float) {
        val c = canvas ?: return
        c.save(); clipPath.rewind(); clipPath.addOval(cx - rx, cy - ry, cx + rx, cy + ry, Path.Direction.CW); c.clipPath(clipPath)
    }
    override fun unclip() { try { canvas?.restore() } catch (x: Exception) { } }
    private val type = Paint(Paint.ANTI_ALIAS_FLAG).apply { textAlign = Paint.Align.CENTER; typeface = android.graphics.Typeface.create(android.graphics.Typeface.DEFAULT, android.graphics.Typeface.BOLD) }
    override fun text(s: String, cx: Float, cy: Float, size: Float, argb: Int) {
        type.color = argb; type.textSize = size
        canvas?.drawText(s, cx, cy - (type.ascent() + type.descent()) / 2, type)
    }
}

/** Everything the wallpaper, the layer over apps, the widgets and the settings screen share: the settings, the
 *  meters' readings, which way is down, shakes, and the battery. The sensors and meters run only while something
 *  that draws is showing. */
object Hub {
    const val TAG = "BoostBar"
    val main = Handler(Looper.getMainLooper())
    lateinit var app: Context
        private set
    @Volatile var cfg = LightsConfig()
        private set
    val readings = Readings()
    @Volatile var gx = 0f
    @Volatile var gy = 1f
    private var started = false
    private var users = 0
    /** Something that draws the lights is showing. */
    val drawing: Boolean get() = users > 0
    private val listeners = CopyOnWriteArrayList<Listener>()

    interface Listener {
        fun onConfig() {}
        /** "plug", "unplug", "full", "low" or "jingle"; level is the battery, 0...1. */
        fun onEffect(name: String, level: Double) {}
        fun onKnock(strength: Float) {}
    }

    @Synchronized
    fun init(c: Context) {
        if (started) return
        started = true
        app = c.applicationContext
        val p = app.getSharedPreferences("lights", Context.MODE_PRIVATE)
        cfg = LightsConfig.fromMap(p.all.mapNotNull { (k, v) -> (v as? String)?.let { k to it } }.toMap())
    }

    fun add(l: Listener) { listeners.addIfAbsent(l) }
    fun remove(l: Listener) { listeners.remove(l) }

    /** Save the settings and tell everything that shows them. */
    fun changed() {
        val e = app.getSharedPreferences("lights", Context.MODE_PRIVATE).edit()
        for ((k, v) in cfg.toMap()) e.putString(k, v)
        e.apply()
        for (l in listeners) try { l.onConfig() } catch (x: Exception) { }
        Widgets.refresh(app)
        OverlayService.sync(app)
    }

    fun setPower(on: Boolean) { if (cfg.power != on) { cfg.power = on; changed() } }

    /** Put the settings back as they were (the settings screen's Undo). */
    fun restore(m: Map<String, String>) { cfg = LightsConfig.fromMap(m); changed() }

    /** The light switch from a widget or the Quick Settings tile: with Holiday mode off it puts the lights up for the
     *  rest of the season's choice (Holiday mode on) rather than flipping a switch nothing shows. */
    fun flipFromOutside() {
        if (!cfg.holidayActive()) { cfg.holiday = 1; cfg.power = true; changed() } else setPower(!cfg.power)
    }

    // ---- sensors and meters, on only while something is showing -------------------------------------------------
    @Synchronized
    fun acquire() { if (users++ == 0) main.post { startSampling() } }

    @Synchronized
    fun release() { if (--users <= 0) { users = 0; main.post { stopSampling() } } }

    private var sampling = false
    private var gravX = 0f; private var gravY = 9.81f; private var gravZ = 0f
    private var lastShake = 0L; private var lastKnock = 0L
    private val motion = object : SensorEventListener {
        override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) {}
        override fun onSensorChanged(e: SensorEvent) {
            val ax = e.values[0]; val ay = e.values[1]; val az = e.values[2]
            gravX += (ax - gravX) * 0.12f; gravY += (ay - gravY) * 0.12f; gravZ += (az - gravZ) * 0.12f
            // the screen's x runs right and its y runs down; the sensor reads +9.81 on whichever axis points up
            gx = (-gravX / 9.81f).coerceIn(-1f, 1f); gy = (gravY / 9.81f).coerceIn(-1f, 1f)
            val jolt = Math.sqrt(((ax - gravX) * (ax - gravX) + (ay - gravY) * (ay - gravY) + (az - gravZ) * (az - gravZ)).toDouble())
            val now = SystemClock.uptimeMillis()
            if (jolt > 15 && now - lastShake > 2500) {               // a hard shake
                lastShake = now
                for (l in listeners) l.onKnock(1f)
                if (cfg.bells) jingle()                             // its own switch alone, whatever the lights are doing
            } else if (jolt > 4.5 && now - lastKnock > 350) {         // a knock or a bump
                lastKnock = now
                for (l in listeners) l.onKnock((jolt / 15).toFloat().coerceIn(0.15f, 0.7f))
            }
        }
    }
    private var lastRx = -1L; private var lastTx = -1L; private var peak = 50_000f; private var fastDown = 0
    private val tick = object : Runnable {
        override fun run() {
            if (!sampling) return
            sampleMeters()
            windDue()
            main.postDelayed(this, 1000)
        }
    }
    private val net = object : ConnectivityManager.NetworkCallback() {
        override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) {
            readings.online = when {
                caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED) -> 0
                caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_CAPTIVE_PORTAL) -> 1      // a sign-in page
                else -> 2
            }
        }
        override fun onLost(network: Network) { readings.online = 2 }
    }
    private var lastLevel = -1; private var wasCharging = false; private var batteryTemp = 0.0
    /** When the screen (wallpaper or bar) was last touched, for the eyes' sleepy, bored and startled moods. */
    @Volatile var lastTouch = SystemClock.uptimeMillis()
    private val battery = object : BroadcastReceiver() {
        override fun onReceive(context: Context, i: Intent) {
            if (i.action != Intent.ACTION_BATTERY_CHANGED) return
            val scale = i.getIntExtra(BatteryManager.EXTRA_SCALE, 100).coerceAtLeast(1)
            val level = i.getIntExtra(BatteryManager.EXTRA_LEVEL, 0) * 100 / scale
            val charging = i.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0) != 0
            if (lastLevel >= 0 && cfg.charging && cfg.holidayActive()) {
                val fx = when {
                    charging && !wasCharging -> "plug"
                    !charging && wasCharging -> "unplug"
                    charging && level >= 100 && lastLevel < 100 -> "full"
                    !charging && level <= 15 && lastLevel > 15 -> "low"
                    else -> null
                }
                if (fx != null) for (l in listeners) l.onEffect(fx, level / 100.0)
            }
            lastLevel = level; wasCharging = charging
            readings.battery = level; readings.charging = charging
            batteryTemp = i.getIntExtra(BatteryManager.EXTRA_TEMPERATURE, 0) / 10.0
        }
    }

    private fun startSampling() {
        if (sampling) return
        sampling = true
        try {
            val sm = app.getSystemService(Context.SENSOR_SERVICE) as SensorManager
            sm.getDefaultSensor(Sensor.TYPE_ACCELEROMETER)?.let { sm.registerListener(motion, it, SensorManager.SENSOR_DELAY_GAME) }
        } catch (x: Exception) { Log.w(TAG, "no motion sensor", x) }
        try {
            (app.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager).registerDefaultNetworkCallback(net)
        } catch (x: Exception) { Log.w(TAG, "no network callback", x) }
        try { lastLevel = -1; app.registerReceiver(battery, IntentFilter(Intent.ACTION_BATTERY_CHANGED)) } catch (x: Exception) { }
        lastRx = -1
        main.post(tick)
    }

    private fun stopSampling() {
        if (!sampling) return
        sampling = false
        main.removeCallbacks(tick)
        try { (app.getSystemService(Context.SENSOR_SERVICE) as SensorManager).unregisterListener(motion) } catch (x: Exception) { }
        try { (app.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager).unregisterNetworkCallback(net) } catch (x: Exception) { }
        try { app.unregisterReceiver(battery) } catch (x: Exception) { }
    }

    private val cpuMax = HashMap<Int, Float>(); private val cpuMin = HashMap<Int, Float>()
    private fun readNumber(path: String): Float? = try { File(path).readText().trim().toFloat() } catch (x: Exception) { null }

    /** Network rates from Android's own counters, and each core's speed (Android does not let an app read how busy
     *  the whole processor is, so the CPU meter shows how fast each core is running between its slowest and fastest). */
    private fun sampleMeters() {
        val rx = TrafficStats.getTotalRxBytes(); val tx = TrafficStats.getTotalTxBytes()
        if (lastRx >= 0 && rx >= lastRx && tx >= lastTx) {
            val d = (rx - lastRx).toFloat(); val u = (tx - lastTx).toFloat()
            peak = Math.max(50_000f, Math.max(peak * 0.97f, Math.max(d, u)))
            readings.push(readings.down, d / peak); readings.push(readings.up, u / peak)
            readings.pushRates(u.toDouble(), d.toDouble())              // bytes a second, as the Mac's meter keeps
            // a big download just finished (10 s or more over 1 MB/s, then quiet): happy, as on the Mac
            if (d > 1_000_000f) fastDown++ else { if (d < 100_000f && fastDown >= 10) for (l in listeners) l.onEffect("happy", 1.0); if (d < 100_000f) fastDown = 0 }
        }
        lastRx = rx; lastTx = tx
        readings.wall = System.currentTimeMillis() / 1000.0
        readings.idle = (SystemClock.uptimeMillis() - lastTouch) / 1000.0
        // running hot: Android's own thermal status where it has one (Android 10+), else a warm battery
        readings.hot = try {
            val pm = app.getSystemService(Context.POWER_SERVICE) as android.os.PowerManager
            pm.currentThermalStatus >= android.os.PowerManager.THERMAL_STATUS_SEVERE || batteryTemp >= 45.0
        } catch (x: Throwable) { batteryTemp >= 45.0 }
        val n = Runtime.getRuntime().availableProcessors().coerceIn(1, 16)
        val cores = FloatArray(n)
        var got = 0; var sum = 0f
        for (i in 0 until n) {
            val base = "/sys/devices/system/cpu/cpu$i/cpufreq/"
            val cur = readNumber(base + "scaling_cur_freq") ?: continue
            val max = cpuMax.getOrPut(i) { readNumber(base + "cpuinfo_max_freq") ?: cur }
            val min = cpuMin.getOrPut(i) { readNumber(base + "cpuinfo_min_freq") ?: 0f }
            cores[i] = if (max > min) ((cur - min) / (max - min)).coerceIn(0f, 1f) else 0f
            got++; sum += cores[i]
        }
        readings.cores = if (got > 0) cores else FloatArray(0)
        readings.push(readings.cpuHistory, if (got > 0) sum / got else 0f)
    }

    // ---- sleigh bells ------------------------------------------------------------------------------------------
    /** The bells for a hard shake: a recording, chosen in the app. "ad" (the default) is the sleigh bells with the
     *  ClipBridge line, "bells" the sleigh bells alone, "custom" a sound file the person picked (copied into the app,
     *  so it keeps working if the original moves). Silent unless the ringer is on; a shake while one is still playing
     *  is ignored. */
    private var player: MediaPlayer? = null

    fun customBellFile(): File = File(app.filesDir, "bells-custom")

    fun jingle(trying: Boolean = false) {
        try {
            val am = app.getSystemService(Context.AUDIO_SERVICE) as AudioManager
            if (!trying && am.ringerMode != AudioManager.RINGER_MODE_NORMAL) return
            if (player?.isPlaying == true) return
            stopBells()
            val mp = MediaPlayer()
            mp.setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA)
                .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION).build())
            val custom = customBellFile()
            if (cfg.bellSound == "custom" && custom.exists()) mp.setDataSource(custom.path)
            else {
                val fd = app.resources.openRawResourceFd(if (cfg.bellSound == "bells") R.raw.bells_sleigh else R.raw.bells_clipbridge_ad)
                mp.setDataSource(fd.fileDescriptor, fd.startOffset, fd.length); fd.close()
            }
            mp.setOnCompletionListener { stopBells() }
            mp.setOnErrorListener { _, _, _ -> stopBells(); true }
            mp.prepare()
            mp.start()
            player = mp
            for (l in listeners) l.onEffect("jingle", 0.0)
        } catch (x: Exception) {
            Log.w(TAG, "no sleigh bells", x)
            stopBells()
        }
    }

    fun stopBells() {
        val p = player ?: return
        player = null
        try { p.stop() } catch (x: Exception) { }
        try { p.release() } catch (x: Exception) { }
    }

    /** A sound file the person picked becomes the bells: checked that Android can play it and that it is at most
     *  30 seconds and 20 MB, then copied in. Returns a reason when it can't be used. */
    fun useCustomBells(uri: android.net.Uri, name: String): String? {
        val tmp = File(app.filesDir, "bells-custom.new")
        try {
            app.contentResolver.openInputStream(uri).use { input ->
                if (input == null) return "That file couldn't be opened."
                tmp.outputStream().use { out ->
                    val buf = ByteArray(65536); var total = 0L
                    while (true) {
                        val n = input.read(buf); if (n < 0) break
                        total += n
                        if (total > 20L * 1024 * 1024) return "That file is over 20 MB."
                        out.write(buf, 0, n)
                    }
                }
            }
            val mp = MediaPlayer()
            val ms = try { mp.setDataSource(tmp.path); mp.prepare(); mp.duration } catch (x: Exception) { -1 } finally { mp.release() }
            if (ms <= 0) return "Android can't play that file. Try an MP3, M4A, OGG or WAV."
            if (ms > 30_000) return "That sound is ${ms / 1000} seconds long; bells can be at most 30 seconds."
            stopBells()
            if (!tmp.renameTo(customBellFile())) { tmp.copyTo(customBellFile(), overwrite = true) }
            cfg.bellSound = "custom"; cfg.bellName = name.take(80)
            changed()
            return null
        } catch (x: Exception) {
            Log.w(TAG, "custom bells", x)
            return "That file couldn't be read."
        } finally {
            tmp.delete()
        }
    }

    // ---- the About page ----------------------------------------------------------------------------------------
    /** A long press on the eyes: MacsBoost's About page in the browser (the Amazon shop button and the energy drink
     *  tip live on that page, not in the app). */
    /** Steps a second for the lights, the snow and the eyes: 30, as on the Mac; 15 in battery saver. */
    fun frameRate(): Double = try {
        if ((app.getSystemService(Context.POWER_SERVICE) as android.os.PowerManager).isPowerSaveMode) 15.0 else 30.0
    } catch (x: Exception) { 30.0 }

    /** What the eyes need from the phone that the drawing can't know: the month, for the Santa hat. */
    /** Before each frame: the eyes' month (the Santa hat), and what moves the snow besides gravity. */
    fun dress(s: com.macsboost.boostbar.lights.Scene) {
        s.eyes.month = LightsConfig.monthNow()
        s.stir = cfg.snowStir
        s.weatherDrift = if (cfg.snowWind) windDrift else 0f
        s.gustScale = if (cfg.snowWind) windGust else 1f
    }

    // ---- the weather's wind for the snow: Open-Meteo at the phone's approximate place --------------------------------
    // The Mac reads the wind from its weather gauge; the phone asks Open-Meteo (no account, no key) about every half
    // hour, only while something is showing and "The weather's wind" is on, with the approximate location.
    @Volatile var windDrift = 0f          // dp a second, + to the right (the Mac's LightPrefs.snowDrift)
    @Volatile var windGust = 1f
    @Volatile var windStatus = ""         // for the settings screen
    private var windAt = 0L
    @Volatile private var windBusy = false

    fun hasPlacePermission(): Boolean = app.checkSelfPermission(android.Manifest.permission.ACCESS_COARSE_LOCATION) ==
        android.content.pm.PackageManager.PERMISSION_GRANTED

    /** Called from the one-second tick: fetch again when the reading is half an hour old (or when asked to). */
    fun windDue(force: Boolean = false) {
        if (!cfg.snowWind) { windDrift = 0f; windGust = 1f; return }
        val now = SystemClock.elapsedRealtime()
        if (windBusy || (!force && windAt != 0L && now - windAt < 30 * 60_000L)) return
        if (!hasPlacePermission()) { windStatus = "Needs the approximate location."; return }
        windAt = now; windBusy = true
        val lm = app.getSystemService(Context.LOCATION_SERVICE) as android.location.LocationManager
        val known = try {
            lm.getProviders(true).mapNotNull { p -> try { lm.getLastKnownLocation(p) } catch (x: SecurityException) { null } }.maxByOrNull { it.time }
        } catch (x: Exception) { null }
        if (known != null && System.currentTimeMillis() - known.time < 6 * 3600_000L) { fetchWind(known.latitude, known.longitude); return }
        if (android.os.Build.VERSION.SDK_INT >= 30) {
            try {
                val provider = if (lm.isProviderEnabled(android.location.LocationManager.NETWORK_PROVIDER)) android.location.LocationManager.NETWORK_PROVIDER
                    else android.location.LocationManager.PASSIVE_PROVIDER
                lm.getCurrentLocation(provider, null, app.mainExecutor) { loc ->
                    val l = loc ?: known
                    if (l != null) fetchWind(l.latitude, l.longitude) else { windBusy = false; windAt = 0L; windStatus = "No location yet." }
                }
                return
            } catch (x: Exception) { Log.w(TAG, "location", x) }
        }
        if (known != null) fetchWind(known.latitude, known.longitude) else { windBusy = false; windAt = 0L; windStatus = "No location yet." }
    }

    private fun fetchWind(lat: Double, lon: Double) {
        Thread {
            try {
                // two decimals (about a kilometre) is plenty for the wind, and tells the service no more than that
                val url = java.net.URL(String.format(java.util.Locale.US,
                    "https://api.open-meteo.com/v1/forecast?latitude=%.2f&longitude=%.2f&current=wind_speed_10m,wind_direction_10m,wind_gusts_10m&wind_speed_unit=ms", lat, lon))
                val c = url.openConnection() as java.net.HttpURLConnection
                c.connectTimeout = 10_000; c.readTimeout = 10_000
                c.setRequestProperty("User-Agent", "BoostBar-Android (macsboost.com)")
                val text = c.inputStream.bufferedReader().use { it.readText() }
                val cur = org.json.JSONObject(text).getJSONObject("current")
                val speed = cur.getDouble("wind_speed_10m"); val from = cur.getDouble("wind_direction_10m")
                val gust = cur.optDouble("wind_gusts_10m", speed)
                windDrift = snowDrift(speed, from).toFloat()
                windGust = (1 + Math.min(3.0, Math.max(0.0, gust - speed) / 3)).toFloat()
                windStatus = String.format(java.util.Locale.US, "Wind %.0f km/h from %s, gusts %.0f.", speed * 3.6, compass(from), gust * 3.6)
            } catch (x: Exception) {
                Log.w(TAG, "weather wind", x); windStatus = "Couldn't reach the weather service; trying again later."
                windAt = SystemClock.elapsedRealtime() - 25 * 60_000L          // try again in five minutes
            } finally { windBusy = false }
        }.start()
    }

    /** The Mac's rule (LightPrefs.snowDrift): a wind from the west carries the snow right, from the east left. */
    fun snowDrift(speedMS: Double, fromDeg: Double): Double = Math.max(-120.0, Math.min(120.0, -Math.sin(fromDeg * Math.PI / 180) * speedMS * 12))
    private fun compass(deg: Double) = arrayOf("N", "NE", "E", "SE", "S", "SW", "W", "NW")[(((deg % 360) + 360) % 360 / 45 + 0.5).toInt() % 8]

    // ---- the photo behind the lights (Settings ▸ Background) ------------------------------------------------------
    fun photoFile(): File = File(app.filesDir, "backdrop.jpg")
    private var photo: android.graphics.Bitmap? = null; private var photoStamp = 0L
    private val photoPaint = Paint(Paint.FILTER_BITMAP_FLAG)
    private val photoSrc = android.graphics.Rect(); private val photoDst = RectF()

    /** Fill the screen with the person's photo, centre-cropped and dimmed, when one is chosen; false if none. */
    fun drawBackdrop(c: Canvas, lock: Boolean): Boolean {
        if (!cfg.photo) return false
        val f = photoFile()
        if (!f.exists()) return false
        if (photo == null || f.lastModified() != photoStamp) {
            photoStamp = f.lastModified()
            photo = try { android.graphics.BitmapFactory.decodeFile(f.path) } catch (x: Throwable) { null }
        }
        val b = photo ?: return false
        val k = Math.max(c.width.toFloat() / b.width, c.height.toFloat() / b.height)
        val sw = (c.width / k).toInt(); val sh = (c.height / k).toInt()
        photoSrc.set((b.width - sw) / 2, (b.height - sh) / 2, (b.width + sw) / 2, (b.height + sh) / 2)
        photoDst.set(0f, 0f, c.width.toFloat(), c.height.toFloat())
        c.drawBitmap(b, photoSrc, photoDst, photoPaint)
        val dim = (cfg.photoDim / 100.0 + if (lock) 0.25 else 0.0).coerceIn(0.0, 0.85)
        c.drawColor(((dim * 255).toInt() shl 24))
        return true
    }

    /** Copy a picked photo in, scaled to at most 2560 px on its long side, so it keeps working if the original moves. */
    fun takePhoto(uri: android.net.Uri): Boolean = try {
        val opts = android.graphics.BitmapFactory.Options().apply { inJustDecodeBounds = true }
        app.contentResolver.openInputStream(uri)?.use { android.graphics.BitmapFactory.decodeStream(it, null, opts) }
        var sample = 1
        while (Math.max(opts.outWidth, opts.outHeight) / sample > 2560) sample *= 2
        val bmp = app.contentResolver.openInputStream(uri)?.use { android.graphics.BitmapFactory.decodeStream(it, null, android.graphics.BitmapFactory.Options().apply { inSampleSize = sample }) }
        if (bmp == null) false else {
            val tmp = File(app.filesDir, "backdrop.tmp")
            tmp.outputStream().use { bmp.compress(android.graphics.Bitmap.CompressFormat.JPEG, 90, it) }
            tmp.renameTo(photoFile()); photo = null; true
        }
    } catch (x: Exception) { Log.w(TAG, "photo not taken", x); false }

    fun openAbout(c: Context) {
        for (l in listeners) l.onEffect("hearts", 1.0)          // the tip page: hearts, as the Mac's tip button
        val url = "https://biz-cord.com/boostbar/about.html?ref=boostbar&from=app&platform=android&v=" + BuildConfig.VERSION_NAME
        try {
            c.startActivity(Intent(Intent.ACTION_VIEW, android.net.Uri.parse(url)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        } catch (x: Exception) {
            Log.w(TAG, "no browser for the About page", x)
        }
    }

    fun canOverlay() = Settings.canDrawOverlays(app)

    fun statusBarHeight(c: Context): Float {
        val id = c.resources.getIdentifier("status_bar_height", "dimen", "android")
        return if (id > 0) c.resources.getDimension(id) else 24 * c.resources.displayMetrics.density
    }

    fun cornerRadius(c: Context): Float {
        val id = c.resources.getIdentifier("rounded_corner_radius", "dimen", "android")
        val r = if (id > 0) c.resources.getDimension(id) else 0f
        return if (r > 0) r else 24 * c.resources.displayMetrics.density
    }

    fun component(c: Context, cls: Class<*>) = ComponentName(c, cls)
    fun widgets(c: Context): AppWidgetManager = AppWidgetManager.getInstance(c)
}
