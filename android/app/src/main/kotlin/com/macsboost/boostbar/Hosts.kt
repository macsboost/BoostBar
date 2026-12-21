// BoostBar for Android. Copyright (c) 2026 Mac McAlpine / MacsBoost. MIT License (see the LICENSE file at the top).
package com.macsboost.boostbar

import android.app.KeyguardManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.graphics.Canvas
import android.graphics.PixelFormat
import android.os.Build
import android.os.IBinder
import android.os.SystemClock
import android.service.wallpaper.WallpaperService
import android.util.Log
import android.view.Gravity
import android.view.MotionEvent
import android.view.SurfaceHolder
import android.view.View
import android.view.WindowManager
import com.macsboost.boostbar.lights.Pace
import com.macsboost.boostbar.lights.Place
import com.macsboost.boostbar.lights.Scene

/** The wall switch's gesture: press and hold for a moment (it shows it is armed), then flick up for on or down for
 *  off. A plain tap does nothing; two quick taps also flip it, for launchers that take the flick for themselves. */
class SwitchGesture(private val density: Float, private val flip: (Boolean?) -> Unit) {
    private var downAt = 0L; private var downY = 0f; private var inside = false; private var done = false; private var lastTap = 0L
    private val arm = Runnable { if (inside && !done) { Hub.readings.armed = true } }

    /** Returns true while the touch belongs to the switch. */
    fun touch(e: MotionEvent, rect: FloatArray): Boolean {
        when (e.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                inside = rect[2] > rect[0] && e.x >= rect[0] && e.x <= rect[2] && e.y >= rect[1] && e.y <= rect[3]
                if (!inside) return false
                downAt = e.eventTime; downY = e.y; done = false
                Hub.main.removeCallbacks(arm); Hub.main.postDelayed(arm, HOLD_MS)
            }
            MotionEvent.ACTION_MOVE -> {
                if (!inside || done || !Hub.readings.armed) return inside
                val dy = e.y - downY
                if (Math.abs(dy) > 14 * density) { done = true; Hub.readings.armed = false; flip(dy < 0) }        // up is on
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                Hub.main.removeCallbacks(arm)
                val was = inside
                if (inside && !done && e.actionMasked == MotionEvent.ACTION_UP && e.eventTime - downAt < HOLD_MS) {
                    if (e.eventTime - lastTap < 450) { lastTap = 0; flip(null) } else lastTap = e.eventTime
                }
                inside = false; Hub.readings.armed = false
                return was
            }
        }
        return inside
    }

    companion object { const val HOLD_MS = 200L }
}

/** A long press inside a rectangle (the eyes: the About page; the rest of the bar: the app's settings): held still
 *  for half a second. It fires while still held, with a little buzz, and a plain tap or a swipe does nothing. A press
 *  that starts inside one of `except` (the switch, the eyes, the paperclip) is left to them. */
class LongPressIn(private val density: Float, private val view: View? = null, private val except: () -> List<FloatArray> = { emptyList() },
                  private val act: () -> Unit) {
    private var x = 0f; private var y = 0f; private var armed = false
    private val fire = Runnable { if (armed) { armed = false; try { view?.performHapticFeedback(android.view.HapticFeedbackConstants.LONG_PRESS) } catch (x: Exception) { }; act() } }

    /** Returns true while the touch belongs to this rectangle. */
    fun touch(e: MotionEvent, r: FloatArray): Boolean {
        when (e.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                fun inside(q: FloatArray) = q[2] > q[0] && e.x >= q[0] && e.x <= q[2] && e.y >= q[1] && e.y <= q[3]
                armed = inside(r) && except().none { inside(it) }
                if (armed) { x = e.x; y = e.y; Hub.main.removeCallbacks(fire); Hub.main.postDelayed(fire, HOLD_MS) }
            }
            MotionEvent.ACTION_MOVE -> if (armed && Math.hypot((e.x - x).toDouble(), (e.y - y).toDouble()) > 12 * density) { armed = false; Hub.main.removeCallbacks(fire) }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> { val was = armed; armed = false; Hub.main.removeCallbacks(fire); return was }
        }
        return armed
    }

    companion object { const val HOLD_MS = 500L }
}

/** Open BoostBar's settings screen (a long press on the bar). */
fun openApp(c: Context) {
    try { c.startActivity(Intent(c, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_REORDER_TO_FRONT)) }
    catch (x: Exception) { Log.w(Hub.TAG, "the app could not be opened from here", x) }
}

/** A plain tap inside a rectangle (the paperclip): down and up inside it within 400 ms. */
class TapIn {
    private var downAt = 0L
    fun tap(e: MotionEvent, r: FloatArray): Boolean {
        val inside = r[2] > r[0] && e.x >= r[0] && e.x <= r[2] && e.y >= r[1] && e.y <= r[3]
        when (e.actionMasked) {
            MotionEvent.ACTION_DOWN -> downAt = if (inside) e.eventTime else 0L
            MotionEvent.ACTION_UP -> { val ok = inside && downAt != 0L && e.eventTime - downAt < 400; downAt = 0L; return ok }
            MotionEvent.ACTION_CANCEL -> downAt = 0L
        }
        return false
    }
}

/** The lights as the phone's wallpaper: behind the icons on the home screen, and on the lock screen. */
class LightsWallpaper : WallpaperService() {
    override fun onCreateEngine(): Engine = Lights()

    inner class Lights : Engine(), Hub.Listener {
        private val scene = Scene(42)
        private val painter = CanvasPainter()
        private var showing = false
        private val pace = Pace()
        private var lastTouch = 0L
        private val gesture = SwitchGesture(resources.displayMetrics.density) { on -> Hub.setPower(on ?: !Hub.cfg.power) }
        private val frame = Runnable { draw() }
        private val clipTap = TapIn()
        private val eyesPress = LongPressIn(resources.displayMetrics.density) { Hub.openAbout(this@LightsWallpaper) }
        private val barPress = LongPressIn(resources.displayMetrics.density, null, { listOf(scene.eyesRect, scene.switchRect, scene.clipRect) }) { openApp(this@LightsWallpaper) }

        override fun onCreate(surfaceHolder: SurfaceHolder?) {
            super.onCreate(surfaceHolder)
            Hub.init(applicationContext)
            setTouchEventsEnabled(true)
        }

        override fun onVisibilityChanged(visible: Boolean) {
            if (visible == showing) return
            showing = visible
            Hub.main.removeCallbacks(frame)
            if (visible) { Hub.acquire(); Hub.add(this); pace.reset(); draw() } else { Hub.remove(this); Hub.release() }
        }

        override fun onSurfaceChanged(holder: SurfaceHolder?, format: Int, width: Int, height: Int) {
            super.onSurfaceChanged(holder, format, width, height)
            if (showing) { Hub.main.removeCallbacks(frame); draw() }
        }

        override fun onDestroy() {
            if (showing) { showing = false; Hub.remove(this); Hub.release() }
            Hub.main.removeCallbacks(frame)
            super.onDestroy()
        }

        override fun onEffect(name: String, level: Double) = scene.effect(name, level)
        override fun onKnock(strength: Float) = scene.knock(strength)

        override fun onTouchEvent(e: MotionEvent) {
            lastTouch = SystemClock.uptimeMillis(); Hub.lastTouch = lastTouch
            val lifted = e.actionMasked == MotionEvent.ACTION_UP || e.actionMasked == MotionEvent.ACTION_CANCEL
            scene.finger(if (lifted) Float.NaN else e.x, e.y)              // the finger stirs the snow
            scene.eyes.touch(if (e.actionMasked == MotionEvent.ACTION_UP || e.actionMasked == MotionEvent.ACTION_CANCEL) Float.NaN else e.x, e.y, resources.displayMetrics.density)
            gesture.touch(e, scene.switchRect)
            if (clipTap.tap(e, scene.clipRect)) ClipHost.sendClipboard(this@LightsWallpaper)
            eyesPress.touch(e, scene.eyesRect)
            barPress.touch(e, scene.barRect)
            val w = Math.max(1, surfaceHolder.surfaceFrame.width()); val h = Math.max(1, surfaceHolder.surfaceFrame.height())
            Hub.readings.lookX = ((e.x - w / 2f) / (w / 2f)).coerceIn(-1f, 1f)          // the eyes follow the finger
            Hub.readings.lookY = ((e.y - scene.barBottom) / (h / 3f)).coerceIn(-1f, 1f)
        }

        private fun locked() = !isPreview && (getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager).isKeyguardLocked

        private fun draw() {
            if (!showing) return
            val now = SystemClock.uptimeMillis()
            pace.hz = Hub.frameRate()
            val steps = pace.due(now / 1000.0)
            val cfg = Hub.cfg
            val lock = locked()
            val pc = cfg.of(if (lock) Place.lock else Place.home)
            if (now - lastTouch > 3000) { Hub.readings.lookX = Hub.gx * 1.3f; Hub.readings.lookY = 0.25f }     // then the tilt
            var c: Canvas? = null
            val holder = surfaceHolder
            try {
                c = holder.lockCanvas()
                if (c != null) {
                    c.drawColor(if (lock) 0xFF0B1626.toInt() else 0xFF14365F.toInt())
                    Hub.drawBackdrop(c, lock)               // the person's own photo, if chosen: the snow falls over it
                    scene.look(cfg); scene.layout(c.width, c.height, resources.displayMetrics.density, Hub.statusBarHeight(this@LightsWallpaper), Hub.cornerRadius(this@LightsWallpaper), pc)
                    scene.shared = ClipHost.shared(); Hub.dress(scene); scene.readingsSeen = Hub.readings
                    repeat(steps) { scene.step(pace.dt, Hub.gx, Hub.gy, pc, cfg) }
                    painter.canvas = c
                    scene.draw(painter, pc, cfg, Hub.readings)
                }
            } catch (x: Exception) {
                Log.w(Hub.TAG, "wallpaper frame", x)
            } finally {
                painter.canvas = null
                if (c != null) try { holder.unlockCanvasAndPost(c) } catch (x: Exception) { }
            }
            Hub.main.removeCallbacks(frame)
            if (showing) Hub.main.postDelayed(frame, pace.delayMs(SystemClock.uptimeMillis() / 1000.0))
        }
    }

    companion object { const val FRAME_MS = 33L }
}

/** The lights over every app. One see-through window that touches pass straight through (Android allows that only
 *  up to 80% opaque), and, when the switch is shown there, a second small window just for it that does take touches.
 *  Runs as a service the person can see and stop from its notification. */
class OverlayService : Service(), Hub.Listener {
    private var view: LayerView? = null
    private val pads = HashMap<String, View>()
    private var screenOn = true
    private val screen = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            screenOn = intent.action != Intent.ACTION_SCREEN_OFF
            view?.setRunning(screenOn)
        }
    }

    inner class LayerView(c: Context) : View(c) {
        val scene = Scene(42)
        private val painter = CanvasPainter()
        private val pace = Pace()
        private var running = false
        private val frame = Runnable { invalidate() }

        fun setRunning(on: Boolean) {
            if (on == running) return
            running = on; pace.reset()
            if (on) { Hub.acquire(); invalidate() } else { Hub.release(); Hub.main.removeCallbacks(frame) }
        }

        override fun onDraw(canvas: Canvas) {
            if (!running) return
            val now = SystemClock.uptimeMillis()
            pace.hz = Hub.frameRate()
            val steps = pace.due(now / 1000.0)
            val cfg = Hub.cfg; val pc = cfg.of(Place.apps)
            scene.look(cfg); scene.layout(width, height, resources.displayMetrics.density, Hub.statusBarHeight(context), Hub.cornerRadius(context), pc)
            scene.shared = ClipHost.shared(); Hub.dress(scene); scene.readingsSeen = Hub.readings
            repeat(steps) { scene.step(pace.dt, Hub.gx, Hub.gy, pc, cfg) }
            painter.canvas = canvas
            scene.draw(painter, pc, cfg, Hub.readings)
            painter.canvas = null
            placePads()
            Hub.main.removeCallbacks(frame); Hub.main.postDelayed(frame, pace.delayMs(SystemClock.uptimeMillis() / 1000.0))
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        Hub.init(applicationContext)
        getSystemService(NotificationManager::class.java).createNotificationChannel(
            NotificationChannel(CHANNEL, "Lights over apps", NotificationManager.IMPORTANCE_LOW).apply { setShowBadge(false) })
        registerReceiver(screen, IntentFilter().apply { addAction(Intent.ACTION_SCREEN_OFF); addAction(Intent.ACTION_SCREEN_ON) })
        Hub.add(this)
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        try {
            startForeground(1, note())
        } catch (x: Exception) {
            Log.w(Hub.TAG, "could not go to the foreground", x)
        }
        if (!Hub.canOverlay() || !Hub.cfg.of(Place.apps).anything) { stopSelf(); return START_NOT_STICKY }
        show()
        return START_STICKY
    }

    private fun note(): Notification {
        val f = PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        val open = PendingIntent.getActivity(this, 0, Intent(this, MainActivity::class.java), f)
        val hide = PendingIntent.getBroadcast(this, 1, Intent(this, Control::class.java).setAction(Control.HIDE), f)
        val off = PendingIntent.getBroadcast(this, 2, Intent(this, Control::class.java).setAction(Control.APPS_OFF), f)
        return Notification.Builder(this, CHANNEL).setSmallIcon(R.drawable.ic_bulb).setContentTitle("BoostBar is showing over your apps")
            .setContentText("Touches pass through it. Hide it for an hour or turn it off here.")
            .setOngoing(true).setShowWhen(false).setContentIntent(open)
            .addAction(Notification.Action.Builder(null as android.graphics.drawable.Icon?, "Hide for an hour", hide).build())
            .addAction(Notification.Action.Builder(null as android.graphics.drawable.Icon?, "Turn off over apps", off).build()).build()
    }

    private fun type() = WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY

    private fun show() {
        if (view != null) return
        val wm = getSystemService(Context.WINDOW_SERVICE) as WindowManager
        val v = LayerView(this)
        val lp = WindowManager.LayoutParams(WindowManager.LayoutParams.MATCH_PARENT, WindowManager.LayoutParams.MATCH_PARENT, type(),
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE or
                WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN or WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS, PixelFormat.TRANSLUCENT)
        lp.alpha = 0.8f                                   // the most Android lets a pass-through window be
        lp.gravity = Gravity.TOP or Gravity.START
        lp.layoutInDisplayCutoutMode = if (Build.VERSION.SDK_INT >= 30) WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS
            else WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
        try {
            wm.addView(v, lp)
            view = v
            v.setRunning(screenOn)
        } catch (x: Exception) {
            Log.w(Hub.TAG, "overlay not shown", x)
            stopSelf()
        }
    }

    /** Over apps, everything touch-able in the bar needs its own small window that takes touches (the layer itself
     *  lets every touch through): the switch (hold, then flick), the eyes (long press: the About page) and the rest of
     *  the bar (long press: the app's settings). The bar's window comes first, so the switch's and the eyes' lie on top. Each sits exactly over what it covers and goes when that isn't shown. */
    private fun placePads() {
        val v = view ?: return
        val d = resources.displayMetrics.density
        placePad("bar", v.scene.barRect) { LongPressIn(d, v, { listOf(v.scene.eyesRect, v.scene.switchRect) }) { openApp(this) }.let { g -> { e: MotionEvent, r: FloatArray -> g.touch(e, r) } } }
        placePad("switch", v.scene.switchRect) { SwitchGesture(d) { on -> Hub.setPower(on ?: !Hub.cfg.power) }.let { g -> { e: MotionEvent, r: FloatArray -> g.touch(e, r) } } }
        placePad("eyes", v.scene.eyesRect) { LongPressIn(d, v) { Hub.openAbout(this) }.let { g -> { e: MotionEvent, r: FloatArray -> g.touch(e, r) } } }
    }

    private fun placePad(key: String, r: FloatArray, make: () -> (MotionEvent, FloatArray) -> Boolean) {
        val wm = getSystemService(Context.WINDOW_SERVICE) as WindowManager
        val t = pads[key]
        if (r[2] <= r[0]) { if (t != null) { try { wm.removeView(t) } catch (x: Exception) { }; pads.remove(key) }; return }
        val x = r[0].toInt(); val y = r[1].toInt(); val w = (r[2] - r[0]).toInt(); val h = (r[3] - r[1]).toInt()
        if (t != null) {
            val lp = t.layoutParams as WindowManager.LayoutParams
            if (lp.x != x || lp.y != y || lp.width != w || lp.height != h) { lp.x = x; lp.y = y; lp.width = w; lp.height = h; try { wm.updateViewLayout(t, lp) } catch (e: Exception) { } }
            return
        }
        val handle = make()
        val pad = View(this)
        pad.setOnTouchListener { p, e ->
            // the gestures work in the layer's coordinates: this window's corner is the area's corner
            val lp = p.layoutParams as WindowManager.LayoutParams
            val moved = MotionEvent.obtain(e); moved.offsetLocation(lp.x.toFloat(), lp.y.toFloat())
            handle(moved, r); moved.recycle()
            true
        }
        val lp = WindowManager.LayoutParams(w, h, type(), WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
            WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN or WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS, PixelFormat.TRANSLUCENT)
        lp.gravity = Gravity.TOP or Gravity.START; lp.x = x; lp.y = y
        lp.layoutInDisplayCutoutMode = if (Build.VERSION.SDK_INT >= 30) WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS
            else WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
        try { wm.addView(pad, lp); pads[key] = pad } catch (x: Exception) { Log.w(Hub.TAG, "$key window not shown", x) }
    }

    override fun onEffect(name: String, level: Double) { view?.scene?.effect(name, level) }
    override fun onKnock(strength: Float) { view?.scene?.knock(strength) }

    override fun onDestroy() {
        Hub.remove(this)
        try { unregisterReceiver(screen) } catch (x: Exception) { }
        val wm = getSystemService(Context.WINDOW_SERVICE) as WindowManager
        view?.let { it.setRunning(false); try { wm.removeView(it) } catch (x: Exception) { } }
        for (p in pads.values) try { wm.removeView(p) } catch (x: Exception) { }
        pads.clear(); view = null
        super.onDestroy()
    }

    companion object {
        const val CHANNEL = "overlay"

        /** Start or stop the layer over apps to match the settings: on only when something is chosen for over apps,
         *  the person has allowed it, and it is not hidden for now. */
        fun sync(c: Context) {
            val app = c.applicationContext
            val cfg = Hub.cfg
            val hidden = cfg.hideUntil > System.currentTimeMillis()
            val want = cfg.of(Place.apps).anything && Hub.canOverlay() && !hidden
            val i = Intent(app, OverlayService::class.java)
            try {
                if (want) app.startForegroundService(i) else app.stopService(i)
            } catch (x: Exception) {
                Log.w(Hub.TAG, "overlay service", x)       // Android may refuse a start from the background
            }
            if (hidden) Hub.main.postDelayed({ if (Hub.cfg.hideUntil <= System.currentTimeMillis()) sync(app) }, cfg.hideUntil - System.currentTimeMillis() + 500)
        }
    }
}
