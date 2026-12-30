// ClipBridge for Android. Copyright 2026 Mac McAlpine and macsboost incorporated (https://macsboost.com).
// PolyForm Noncommercial License 1.0.0; see ../NOTICE.md.
package com.macsboost.clipbridge.shell


import android.app.Activity
import android.app.AlertDialog
import android.app.KeyguardManager
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.text.InputType
import android.text.SpannableString
import android.text.style.RelativeSizeSpan
import android.util.Log
import android.view.Gravity
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup
import android.view.WindowManager
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import android.widget.Toast
import com.macsboost.clipbridge.core.Engine
import com.macsboost.clipbridge.core.Hold
import com.macsboost.clipbridge.core.JObj
import com.macsboost.clipbridge.core.SelfTest
import com.macsboost.clipbridge.core.long
import com.macsboost.clipbridge.core.str
import java.io.File
import kotlin.concurrent.thread

private const val MATCH = ViewGroup.LayoutParams.MATCH_PARENT
private const val WRAP = ViewGroup.LayoutParams.WRAP_CONTENT
private val DIM = Color.rgb(150, 158, 170)
private val ACCENT = Color.rgb(61, 139, 253)

fun Context.dp(n: Int) = (n * resources.displayMetrics.density).toInt()

fun Context.label(s: String, sp: Float = 15f, color: Int = Color.WHITE, bold: Boolean = false) = TextView(this).apply {
    text = s; textSize = sp; setTextColor(color)
    if (bold) typeface = Typeface.DEFAULT_BOLD
    setPadding(0, dp(4), 0, dp(4))
}

fun Context.button(s: String, primary: Boolean = false, onClick: () -> Unit) = Button(this).apply {
    text = s; isAllCaps = false; textSize = 15f; setTextColor(Color.WHITE)
    background = GradientDrawable().apply { cornerRadius = dp(10).toFloat(); setColor(if (primary) ACCENT else Color.rgb(44, 50, 60)) }
    setPadding(dp(14), dp(10), dp(14), dp(10))
    minHeight = dp(46); minimumHeight = dp(46)
    setOnClickListener { onClick() }
}

/** Keeps a screen clear of the status bar, the navigation bar and any camera cut-out: Android 15 draws every app
 *  edge to edge, under those bars, so the screen pads itself by their size (on top of its own padding). */
fun <V : View> V.clearOfBars(): V {
    val l = paddingLeft; val t = paddingTop; val r = paddingRight; val b = paddingBottom
    setOnApplyWindowInsetsListener { v, insets ->
        if (Build.VERSION.SDK_INT >= 30) {
            val i = insets.getInsets(android.view.WindowInsets.Type.systemBars() or android.view.WindowInsets.Type.displayCutout())
            v.setPadding(l + i.left, t + i.top, r + i.right, b + i.bottom)
        } else {
            @Suppress("DEPRECATION")
            v.setPadding(l + insets.systemWindowInsetLeft, t + insets.systemWindowInsetTop, r + insets.systemWindowInsetRight, b + insets.systemWindowInsetBottom)
        }
        insets
    }
    requestApplyInsets()
    return this
}

fun margins(w: Int, h: Int, weight: Float = 0f, top: Int = 0, left: Int = 0) =
    LinearLayout.LayoutParams(w, h, weight).apply { topMargin = top; leftMargin = left }

/** Asks for what Bluetooth needs: "Nearby devices" on Android 12 and later. Android 10 and 11 only let an app look
 *  for Bluetooth devices with precise location, so there the person is told why first, once. */
private fun Activity.askBluetooth(code: Int, evenIfAsked: Boolean = false) {
    if (BleTransport.granted(this)) return
    if (Build.VERSION.SDK_INT >= 31) { requestPermissions(BleTransport.permissions(), code); return }
    val prefs = getSharedPreferences("clipbridge", Context.MODE_PRIVATE)
    if (!evenIfAsked && prefs.getBoolean("ble_location_asked", false)) return
    prefs.edit().putBoolean("ble_location_asked", true).apply()
    AlertDialog.Builder(this).setTitle("Bluetooth on Android 10 and 11")
        .setMessage("To find your other machines by Bluetooth, this version of Android makes an app ask for precise location. " +
            "ClipBridge does not read where you are. Without it your machines can still find this phone, and the network works as before.")
        .setPositiveButton("Continue") { _, _ -> requestPermissions(BleTransport.permissions(), code) }
        .setNegativeButton("Not now", null).show()
}

/** ClipBridge setup: the machines this phone is linked with, each with its status and Remove, and Pair. Everything else
 *  (sending by hand, Pause, Bluetooth, leaving the group, the self-test and the log) is folded under Advanced.
 *  December 29, 2026: coming to the front, the page sends what was copied on the phone (see Opening). */
open class ClipBridgeActivity : Activity(), Bridge.Listener {
    private class Row(val id: String, val name: String, val status: String, val on: Boolean)
    private lateinit var page: ScrollView
    private lateinit var notice: TextView
    private lateinit var radar: RadarView
    private lateinit var copy: PreviewView
    private lateinit var opened: TextView            // what opening the page did with the phone's copy, for 2 minutes
    private var openedSaid: String? = null
    private var openedAt = 0L
    private lateinit var olderRow: LinearLayout      // December 2026: a copy older than 2 minutes on another machine, and Get
    private lateinit var olderText: TextView
    private lateinit var olderGet: Button
    private var olderGetAt = 0L
    private lateinit var onOpen: Button
    private lateinit var machines: LinearLayout
    private lateinit var advancedButton: Button
    private lateinit var advanced: LinearLayout
    private lateinit var last: TextView
    private lateinit var pause: Button
    private lateinit var bluetooth: Button
    private lateinit var bluetoothNote: TextView
    private lateinit var leave: Button
    private lateinit var logView: TextView
    private var shown: String? = null                // the machine rows on screen, so they are only rebuilt when they change
    var demo = false
        private set                              // made-up machines, for the build's pictures (debug builds only)
    private val refresh = Runnable { render() }

    private fun card() = LinearLayout(this).apply {
        orientation = LinearLayout.VERTICAL; setPadding(dp(16), dp(8), dp(16), dp(8))
        background = GradientDrawable().apply { cornerRadius = dp(18).toFloat(); setColor(Color.rgb(25, 33, 43)) }
    }

    /** A titled group of the Advanced part. */
    fun section(title: String, fill: LinearLayout.() -> Unit) {
        val c = card()
        c.addView(label(title, 17f, bold = true).apply { if (Build.VERSION.SDK_INT >= 28) isAccessibilityHeading = true })
        c.fill()
        c.setPadding(dp(16), dp(10), dp(16), dp(14))
        advanced.addView(c, margins(MATCH, WRAP, top = dp(12)))
    }

    private fun fold(open: Boolean) {
        advanced.visibility = if (open) View.VISIBLE else View.GONE
        advancedButton.text = if (open) "Advanced  ▴" else "Advanced  ▾"
        advancedButton.contentDescription = if (open) "Advanced, open. Double tap to fold away" else "Advanced, folded away. Double tap to open"
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        outState.putBoolean("advanced", advanced.visibility == View.VISIBLE)
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        BridgeService.start(this)
        val shot = if (Shell.host.debug) intent?.getStringExtra("clipdemo") else null
        demo = shot != null
        val col = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(dp(16), dp(20), dp(16), dp(28)) }
        val title = SpannableString("ClipBridge" + Shell.host.by)
        title.setSpan(RelativeSizeSpan(0.65f), "ClipBridge".length, title.length, 0)
        col.addView(label("", 26f, bold = true).apply { text = title; if (Build.VERSION.SDK_INT >= 28) isAccessibilityHeading = true })
        Shell.host.top(this, col)
        notice = label("", 14f, Color.rgb(255, 209, 102))
        col.addView(notice)
        // the radar, and for 2 minutes after a copy arrives, the copy
        radar = RadarView(this).apply { pairing = false }
        copy = PreviewView(this)
        col.addView(radar, margins(MATCH, dp(190), top = dp(10)))
        col.addView(copy, margins(MATCH, dp(190), top = dp(10)))
        opened = label("", 14f).apply { visibility = View.GONE; accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE }
        col.addView(opened, margins(MATCH, WRAP, top = dp(6)))
        // "Copied 6 min ago on Office PC" and Get: shown while another machine holds a copy too old to come by itself
        olderRow = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL; visibility = View.GONE }
        olderText = label("", 14f)
        olderGet = button("Get") { getOlder() }
        olderRow.addView(olderText, margins(0, WRAP, 1f))
        olderRow.addView(olderGet, margins(WRAP, WRAP, left = dp(8)))
        col.addView(olderRow, margins(MATCH, WRAP, top = dp(6)))
        machines = card()
        col.addView(machines, margins(MATCH, WRAP, top = dp(10)))
        col.addView(button("Pair", primary = true) { startActivity(Intent(this, PairActivity::class.java)) }, margins(MATCH, WRAP, top = dp(16)))
        advancedButton = button("") {
            val open = advanced.visibility != View.VISIBLE
            fold(open)
            if (open) page.post { page.smoothScrollTo(0, Math.max(0, advancedButton.top - dp(8))) }
        }
        col.addView(advancedButton, margins(MATCH, WRAP, top = dp(28)))
        advanced = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        col.addView(advanced)

        Shell.host.advanced(this)
        section("Sending") {
            last = label("", 13f, DIM)
            addView(last)
            onOpen = button("") { Opening.setOn(this@ClipBridgeActivity, !Opening.on(this@ClipBridgeActivity)); render() }
            addView(onOpen, margins(MATCH, WRAP, top = dp(6)))
            addView(button("Send Clipboard Now") { sendNow() }, margins(MATCH, WRAP, top = dp(8)))
            // files and folders (PROTOCOL.md sections 9 and 11): small copies go at once, bigger ones when pasted
            val sendRow = LinearLayout(context).apply { orientation = LinearLayout.HORIZONTAL }
            sendRow.addView(button("Send Files…") { pick(Intent(Intent.ACTION_OPEN_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE)
                .setType("*/*").putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true), PICK_FILES) }, margins(0, WRAP, 1f))
            sendRow.addView(button("Send a Folder…") { pick(Intent(Intent.ACTION_OPEN_DOCUMENT_TREE), PICK_FOLDER) }, margins(0, WRAP, 1f, left = dp(8)))
            addView(sendRow, margins(MATCH, WRAP, top = dp(8)))
            addView(label("Receiving is automatic. To send, copy something and open ClipBridge. Without opening it: the Send clipboard tile in " +
                "Quick Settings, the action on the ClipBridge notification, or Share → Send with ClipBridge. Text and pictures up to 32 MB go " +
                "at once; bigger pictures and files go when they're pasted.", 13f, DIM), margins(MATCH, WRAP, top = dp(6)))
        }
        section("Connection") {
            pause = button("Pause") { Bridge.io { it.setPaused(!it.paused) } }
            addView(pause, margins(MATCH, WRAP, top = dp(6)))
            bluetooth = button("") {
                val e = Bridge.engine
                if (e != null) {
                    val on = !e.bluetoothOn
                    Bridge.io { it.setBluetooth(on) }
                    if (on) askBluetooth(ASK_BLE, evenIfAsked = true)
                }
            }
            addView(bluetooth, margins(MATCH, WRAP, top = dp(8)))
            bluetoothNote = label("", 13f, DIM)
            addView(bluetoothNote)
            leave = button("Leave Group…") { confirm("Leave the group?", "This phone stops sharing a clipboard with the other machines. They keep theirs.", "Leave") { Bridge.io { it.leaveGroup() } } }
            addView(leave, margins(MATCH, WRAP, top = dp(8)))
        }
        section("Troubleshooting") {
            addView(button("Run Self-Test") { selfTest(true) }, margins(MATCH, WRAP, top = dp(6)))
            // The log in its own scrolling box (newest at the top), with a button that copies all of it
            val logHead = LinearLayout(context).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL }
            logHead.addView(label("Log", 15f, bold = true), margins(0, WRAP, 1f))
            logHead.addView(button("Copy Log") { copyLog() })
            addView(logHead, margins(MATCH, WRAP, top = dp(10)))
            logView = label("", 11f, DIM).apply { typeface = Typeface.MONOSPACE; setTextIsSelectable(true); setPadding(dp(8), dp(6), dp(8), dp(6)) }
            val logBox = ScrollView(context).apply {
                isVerticalScrollBarEnabled = true
                isScrollbarFadingEnabled = false
                isNestedScrollingEnabled = true
                background = GradientDrawable().apply { setColor(0x22FFFFFF); cornerRadius = dp(6).toFloat(); setStroke(dp(1), 0x44FFFFFF) }
                addView(logView)
                // Inside the page's own scrolling: this box keeps the finger while it scrolls
                setOnTouchListener { v, ev ->
                    if (ev.actionMasked == MotionEvent.ACTION_DOWN || ev.actionMasked == MotionEvent.ACTION_MOVE) v.parent?.requestDisallowInterceptTouchEvent(true)
                    if (ev.actionMasked == MotionEvent.ACTION_UP || ev.actionMasked == MotionEvent.ACTION_CANCEL) v.parent?.requestDisallowInterceptTouchEvent(false)
                    false
                }
            }
            addView(logBox, margins(MATCH, dp(260), top = dp(6)))
        }
        section("About") {
            addView(label("${if (Shell.host.name.startsWith("ClipBridge")) "" else "ClipBridge in "}${Shell.host.name} ${Shell.host.version}, Core level with one-key pairing and Bluetooth. " +
                "Copyright 2026 Mac McAlpine and macsboost incorporated. Free for noncommercial use under the PolyForm Noncommercial " +
                "License 1.0.0; commercial use needs a licence from macsboost incorporated.", 12f, DIM))
            fun link(text: String, url: String) = addView(button(text) {
                try { startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url))) } catch (x: Exception) { }
            }, margins(WRAP, WRAP, top = dp(4)))
            Shell.host.privacy?.let { link("Privacy policy", it) }
            link("macsboost.com", "https://macsboost.com")
        }
        fold(savedInstanceState?.getBoolean("advanced") == true || shot == "advanced")
        page = ScrollView(this).apply { addView(col); clipToPadding = false }
        setContentView(page.clearOfBars())
        if (shot == "advanced") page.post { page.scrollTo(0, Math.max(0, advancedButton.top - dp(8))) }
        // One request for everything still needed: Android shows only one at a time.
        val ask = ArrayList<String>()
        if (Build.VERSION.SDK_INT >= 33 && checkSelfPermission(NOTIFY) != PackageManager.PERMISSION_GRANTED) ask.add(NOTIFY)
        val wantsBle = Bridge.engine?.bluetoothOn != false && !BleTransport.granted(this)
        if (demo) return                             // the build's pictures: nothing over the page
        if (wantsBle && Build.VERSION.SDK_INT >= 31) ask.addAll(BleTransport.permissions())
        if (ask.isNotEmpty()) requestPermissions(ask.toTypedArray(), ASK_BLE)
        else if (wantsBle) askBluetooth(ASK_BLE)
        if (intent?.getBooleanExtra("selftest", false) == true) selfTest(false)
    }

    private val look = object : Runnable { override fun run() { showCopy(); showOpened(); showOlder(); Bridge.main.postDelayed(this, 1000) } }
    private var didntSaid: String? = null          // December 2026: why the last copy didn't go across, for 2 minutes
    private var didntAt = 0L

    private fun showCopy() {
        val p = if (demo) DEMO_COPY else Bridge.preview?.takeIf { it.fresh }
        if (copy.preview !== p) copy.preview = p else if (p?.files != null) copy.invalidate()     // its status line may have changed
        copy.visibility = if (p != null) View.VISIBLE else View.GONE
        radar.visibility = if (p != null) View.GONE else View.VISIBLE
        if (p == null) radar.items = Bridge.engine?.radar(false) ?: emptyList()
    }

    override fun onStart() { super.onStart(); Bridge.add(this); render(); Bridge.main.removeCallbacks(look); Bridge.main.post(look); Bridge.io { it.nudge("ClipBridge was opened") } }
    override fun onStop() { Bridge.remove(this); Bridge.main.removeCallbacks(refresh); Bridge.main.removeCallbacks(look); super.onStop() }

    /** Android lets only the app in front read the clipboard, and says so by giving the window the focus. */
    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) sendOnOpening()
    }

    /** The page came to the front: something copied on this phone that ClipBridge hasn't looked at yet goes to the other
     *  machines, with nothing to tap (Mac, December 29, 2026). A copy from another machine, the page's own log, and a
     *  copy that was looked at before are left alone. */
    private fun sendOnOpening() {
        if (demo || !Opening.on(this)) return
        val e = Bridge.engine ?: return
        if (e.group == null || e.paused) return
        val cm = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
        val fresh = try { Opening.fresh(this, cm.primaryClipDescription) } catch (x: Exception) { false }
        if (!fresh) return
        val clip = (try { cm.primaryClip } catch (x: Exception) { null }) ?: return
        val app = applicationContext
        openedSaid = "Sending what you copied…"; openedAt = System.currentTimeMillis()
        showOpened()
        e.log("opened", src = "this machine", note = "ClipBridge was opened with a new copy on the phone: sending it")
        Bridge.io {
            val said = Sender.clip(app, clip)
            Bridge.main.post { openedSaid = said; showOpened() }
        }
    }

    /** What opening the page did, under the radar for 2 minutes: what the send said first, then where it went. */
    private fun showOpened() {
        val said = openedSaid?.takeIf { System.currentTimeMillis() - openedAt < 120_000 }
        val lc = Bridge.engine?.lastCopy
        // December 2026: a copy that didn't go across is said here, with why and what to do. Showing it is the person
        // looking, so the "!" in the bar goes; the words stay for 2 minutes, or until the page sends something newer.
        val nd = try { Bridge.engine?.notDelivered() } catch (x: Exception) { null }
        if (nd != null) {
            didntSaid = com.macsboost.clipbridge.core.Words.notDelivered(nd); didntAt = System.currentTimeMillis()
            Bridge.io { it.notDeliveredSeen() }
        }
        val didnt = didntSaid?.takeIf { System.currentTimeMillis() - didntAt < 120_000 && didntAt >= openedAt }
        opened.text = when {
            didnt != null -> didnt
            said == null -> ""
            said.startsWith("Getting it from") && System.currentTimeMillis() - openedAt >= 6_000 -> ""       // Get's words: a few seconds
            said.startsWith("Sending to") && lc != null && lc.str("what") == "sent" && lc.long("at") >= openedAt -> "What you copied went to ${lc.str("peer")}."
            else -> said
        }
        opened.visibility = if (opened.text.isEmpty()) View.GONE else View.VISIBLE
    }

    /** December 2026 (PROTOCOL.md section 9b): a copy older than 2 minutes that another machine still holds is named
     *  under the radar, with Get. Nothing is fetched, and the clipboard isn't touched, until Get is pressed. */
    private fun showOlder() {
        val o = if (demo) null else try { Bridge.engine?.olderOffer() } catch (x: Exception) { null }
        if (o != null) {
            val words = com.macsboost.clipbridge.core.Words.older(o.name, o.age)
            if (olderText.text.toString() != words) olderText.text = words
            olderGet.isEnabled = System.currentTimeMillis() - olderGetAt > 3000      // one press asks once
        }
        olderRow.visibility = if (o != null) View.VISIBLE else View.GONE
    }

    private fun getOlder() {
        olderGetAt = System.currentTimeMillis()
        olderGet.isEnabled = false
        Bridge.io {
            val said = it.getOlder()
            Bridge.main.post { openedSaid = said; openedAt = System.currentTimeMillis(); showOpened(); showOlder() }
        }
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        Bridge.ble?.kick()
        render()
    }

    override fun onState() {
        Bridge.main.removeCallbacks(refresh)
        Bridge.main.postDelayed(refresh, 150)
    }

    private fun confirm(title: String, message: String, act: String, yes: () -> Unit) {
        AlertDialog.Builder(this).setTitle(title).setMessage(message)
            .setPositiveButton(act) { _, _ -> yes() }.setNegativeButton("Cancel", null).show()
    }


    private fun pick(i: Intent, code: Int) {
        try { startActivityForResult(i, code) } catch (x: Exception) { Toast.makeText(this, "This phone has no file picker.", Toast.LENGTH_SHORT).show() }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (resultCode != RESULT_OK || data == null) return
        val app = applicationContext
        val uris = ArrayList<android.net.Uri>()
        data.clipData?.let { c -> for (k in 0 until c.itemCount) c.getItemAt(k).uri?.let { uris.add(it) } }
        if (uris.isEmpty()) data.data?.let { uris.add(it) }
        if (uris.isEmpty()) return
        Bridge.io {
            val said = if (requestCode == PICK_FOLDER) FileWork.sendFolder(app, uris[0]) else FileWork.sendPicked(app, uris)
            Bridge.main.post { Toast.makeText(app, said, Toast.LENGTH_LONG).show() }
        }
    }

    private fun sendNow() {
        val clip = try { (getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager).primaryClip } catch (x: Exception) { null }
        val app = applicationContext
        Bridge.io {
            val said = Sender.clip(app, clip)
            Bridge.main.post { Toast.makeText(app, said, Toast.LENGTH_SHORT).show() }
        }
    }

    private fun render() {
        if (demo) { notice.visibility = View.GONE; showMachines(DEMO) }
        val e = Bridge.engine ?: return
        val rows = if (demo) DEMO else e.members().map { m ->
            val id = m.str("id")
            val on = !e.paused && e.hasSession(id)
            Row(id, m.str("name"), when {
                e.paused -> "Paused"
                !on -> "Not reachable"
                e.route(id) == "bluetooth" -> "Linked by Bluetooth"
                else -> "Linked by network"
            }, on)
        }
        // only when something needs saying: a network that won't open, or a pause that is easy to forget
        notice.text = Bridge.networkNote ?: if (e.paused) "Paused: nothing is sent or received. Resume it under Advanced." else ""
        notice.visibility = if (notice.text.isEmpty()) View.GONE else View.VISIBLE
        val lc = e.lastCopy
        last.text = if (lc == null) "This phone is “${e.me.str("name")}”." else {
            val what = if (lc.str("kind") == "image") "a picture" else "text"
            when (lc.str("what")) {
                "received" -> "Last: $what from ${lc.str("peer")}, ready to paste."
                "sent" -> "Last: $what sent to ${lc.str("peer")}."
                else -> "Last: $what not sent yet (no machine was reachable)."
            }
        }
        onOpen.text = if (Opening.on(this)) "Send when ClipBridge opens: On" else "Send when ClipBridge opens: Off"
        showOpened()
        pause.text = if (e.paused) "Resume" else "Pause"
        bluetooth.text = if (e.bluetoothOn) "Bluetooth: On" else "Bluetooth: Off"
        bluetoothNote.text = "Bluetooth pairs machines side by side and carries text and pictures up to ${Engine.human(Engine.LIMIT_BLUETOOTH)} when no network links them." +
            (Bridge.ble?.note?.takeIf { it != "On" && it != "Off" && it != "Starting" }?.let { " $it." } ?: "")
        leave.visibility = if (e.group != null) View.VISIBLE else View.GONE
        showMachines(rows)
        showCopy()
        Shell.host.refresh(this)
        val text = logLines(e, 200)
        if (logView.text.toString() != text) logView.text = text
    }

    private fun showMachines(rows: List<Row>) {
        val key = rows.joinToString("\n") { "${it.id}|${it.name}|${it.status}" }
        if (key == shown) return                     // a rebuild under a finger would swallow the tap on Remove
        shown = key
        machines.removeAllViews()
        if (rows.isEmpty()) machines.addView(label("No machines yet. Press Pair here and on the other machine.", 15f, DIM))
        for ((i, r) in rows.withIndex()) {
            if (i > 0) machines.addView(View(this).apply { setBackgroundColor(Color.rgb(42, 52, 65)) }, margins(MATCH, Math.max(1, dp(1))))
            val row = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL; setPadding(0, dp(8), 0, dp(8)) }
            row.addView(View(this).apply {
                background = GradientDrawable().apply { shape = GradientDrawable.OVAL; setColor(if (r.on) Color.rgb(91, 224, 140) else Color.rgb(90, 102, 119)) }
            }, margins(dp(10), dp(10)))
            val words = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
            words.addView(label(r.name, 16f, bold = true).apply { setPadding(0, 0, 0, 0) })
            words.addView(label(r.status, 14f, DIM).apply { setPadding(0, dp(2), 0, 0) })
            row.addView(words, margins(0, WRAP, 1f, left = dp(12)).apply { rightMargin = dp(10) })
            row.addView(button("Remove") {
                confirm("Remove ${r.name}?", "It is taken out of the group on every machine and refused from then on.", "Remove") { Bridge.io { it.removeMember(r.id) } }
            }.apply { contentDescription = "Remove ${r.name}" })
            machines.addView(row)
        }
    }

    private fun logLines(e: Engine, max: Int) = e.logText(max).reversed().joinToString("\n") { l ->
        listOf(l.str("time").substringAfter('T').substringBefore('.'), l.str("what"), l.str("src"), l.str("peer_name"), l.str("kind"),
            if (l["size"] != null) "${l["size"]} B" else "", l.str("note")).filter { it.isNotEmpty() }.joinToString("  ")
    }

    /** The whole log kept in memory (up to 600 lines, newest first) onto the clipboard, to paste into a message. */
    private fun copyLog() {
        val e = Bridge.engine ?: return
        val text = "ClipBridge log, ${Shell.host.name} ${Shell.host.version} on ${Build.MANUFACTURER} ${Build.MODEL}, Android ${Build.VERSION.RELEASE}\n" +
            logLines(e, 600)
        try {
            (getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager).setPrimaryClip(ClipData.newPlainText("ClipBridge log", text))
            // Android 13 and later show their own notice of a copy
            if (Build.VERSION.SDK_INT < 33) Toast.makeText(this, "Log copied (${text.lines().size - 1} lines)", Toast.LENGTH_SHORT).show()
        } catch (x: Exception) {
            Toast.makeText(this, "Couldn't copy the log", Toast.LENGTH_SHORT).show()
        }
    }

    /** Every test vector, pairing and syncing between engines inside the app, and this phone's own key store and
     *  picture provider. Also run by the build on an emulator: `am start ... --ez selftest true`, read from the log. */
    private fun selfTest(show: Boolean) {
        val app = applicationContext
        if (show) Toast.makeText(app, "Running the self-test…", Toast.LENGTH_SHORT).show()
        thread(name = "cb-selftest") {
            val lines = ArrayList<String>()
            var ok = true
            try {
                val r = SelfTest.run(assets.open("v1.json").use { it.readBytes() }.toString(Charsets.UTF_8))
                lines.addAll(r.lines.dropLast(1))
                ok = r.ok
                fun check(name: String, f: () -> Boolean) {
                    val pass = try { f() } catch (x: Throwable) { lines.add("  $name: $x"); false }
                    lines.add((if (pass) "PASS " else "FAIL ") + name)
                    if (!pass) ok = false
                }
                check("state sealed with an Android Keystore key reads back, and is not readable on disk") {
                    val f = File(cacheDir, "selftest-state.bin")
                    val secret = "{\"sign\":\"not-a-real-key-${System.nanoTime()}\"}"
                    val s = KeystoreStorage(f)
                    s.save(secret)
                    val raw = f.readBytes()
                    val back = KeystoreStorage(f).load()
                    f.delete()
                    back == secret && !String(raw, Charsets.ISO_8859_1).contains("not-a-real-key")
                }
                check("opening sends a new copy made on the phone once, and never ClipBridge's own writes or an old copy after an update") {
                    val now = 10_000_000L
                    var noted = -1L
                    val old = Opening.fresh("Notes", now - 600_000L, true, null, now) { noted = it }       // the first look ever, at a copy 10 minutes old: noted, not sent
                    val empty = Opening.fresh(null, 0L, false, null, now) { noted += it }
                    !old && noted == now - 600_000L && !empty &&
                        Opening.fresh("Notes", now - 5_000L, true, null, now) { noted = -2L } && noted != -2L &&     // the first look, at a copy just made: goes
                        !Opening.fresh("ClipBridge", now - 5_000L, true, null, now) { } &&
                        Opening.fresh("Notes", 700L, true, 500L, now) { } &&                        // copied since the last look: goes, however old
                        !Opening.fresh("Notes", 700L, true, 700L, now) { } &&                       // looked at already
                        !Opening.fresh("ClipBridge", 900L, true, 700L, now) { } &&                  // a copy from another machine
                        !Opening.fresh("ClipBridge log", 900L, true, 700L, now) { } &&              // the page's own Copy Log
                        Opening.fresh(null, 900L, true, 700L, now) { } &&                           // a copy with no label
                        !Opening.fresh("Notes", 0L, true, 700L, now) { } && !Opening.fresh(null, 0L, false, 700L, now) { }      // no time on it, or an empty clipboard
                }
                check("a received picture can be read through the clipboard provider, and nothing outside its folder") {
                    val dir = File(cacheDir, ClipProvider.DIR).apply { mkdirs() }
                    val f = File(dir, "selftest.png")
                    val data = ByteArray(5000) { (it * 7).toByte() }
                    f.writeBytes(data)
                    val got = contentResolver.openInputStream(Uri.parse("content://${ClipProvider.authority}/selftest.png"))!!.use { it.readBytes() }
                    f.delete()
                    val escaped = try { contentResolver.openInputStream(Uri.parse("content://${ClipProvider.authority}/..%2F..%2Ffiles%2Fstate.bin"))?.close(); true } catch (x: Exception) { false }
                    got.contentEquals(data) && !escaped
                }
                lines.add("NOTE Bonjour: " + Bonjour(app) { }.check())
            } catch (x: Throwable) {
                lines.add("FAIL self-test stopped: $x")
                ok = false
            }
            lines.add((if (ok) "PASS" else "FAIL") + " self-test on ${Build.MANUFACTURER} ${Build.MODEL}, Android ${Build.VERSION.RELEASE} (API ${Build.VERSION.SDK_INT})")
            for (l in lines) Log.i("ClipBridgeSelfTest", l)
            Log.i("ClipBridgeSelfTest", if (ok) "RESULT PASS" else "RESULT FAIL")
            runOnUiThread {
                if (!isFinishing && !isDestroyed) AlertDialog.Builder(this).setTitle(if (ok) "Self-test passed" else "Self-test FAILED")
                    .setMessage(lines.joinToString("\n")).setPositiveButton("OK", null).show()
            }
        }
    }

    companion object {
        private val DEMO_COPY by lazy {
            CopyPreview("Mac's MacBook Air", files = com.macsboost.clipbridge.core.Preview.Files(
                (1..17).map { com.macsboost.clipbridge.core.FileEntry("Part $it.step", it * 9_000_000L, 0) } + com.macsboost.clipbridge.core.FileEntry("Photos/a.jpg", 4_000_000, 0), listOf("Photos")))
        }
        private val DEMO = listOf(Row("a", "Mac's MacBook Air", "Linked by network", true), Row("b", "SHOP-PC", "Linked by Bluetooth", true),
            Row("c", "Linux workstation in the shop", "Not reachable", false))
        const val NOTIFY = "android.permission.POST_NOTIFICATIONS"
        const val ASK_BLE = 1
        const val PICK_FILES = 2
        const val PICK_FOLDER = 3
    }
}

/** Pair. The phone draws the ten number keys, and the person holds the same number here and on the
 *  computer's top row, lets go together, and compares the 6-digit number on both (key pairing of the standard,
 *  with the phone's keys limited to the numbers). The radar of what is in range, and codes for machines that are apart.
 *  Keys are read only while this screen is open and in front; nothing is announced once it closes. */
class PairActivity : Activity(), Bridge.Listener {
    private val tracker = Hold.Tracker()
    private val hardDown = HashSet<Int>()
    private lateinit var radar: RadarView
    private lateinit var keyboard: KeyboardView
    private lateinit var status: TextView
    private lateinit var btNote: TextView
    private lateinit var result: TextView
    private lateinit var code: TextView
    private lateinit var showCode: Button
    private lateinit var typeCode: Button
    private lateinit var pairOne: Button             // December 2026: shown while exactly one machine is ready
    private var unlocked = false
    private var open = false
    private var askedBluetooth = false
    private var ended = false                        // the success page is showing
    private var before = 0
    private var works: TextView? = null
    private var asking: AlertDialog? = null
    private val tick = object : Runnable {
        override fun run() { render(); Bridge.main.postDelayed(this, 500) }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        BridgeService.start(this)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        radar = RadarView(this)
        keyboard = KeyboardView(this)
        status = label("", 15f)
        btNote = label("", 13f, Color.rgb(255, 179, 0)).apply {
            setOnClickListener { try { startActivity(Intent(android.provider.Settings.ACTION_BLUETOOTH_SETTINGS)) } catch (x: Exception) { } }
        }
        result = label("", 15f, Color.rgb(255, 179, 0), bold = true)
        code = label("", 22f, bold = true).apply { typeface = Typeface.MONOSPACE }
        showCode = button("Show a Code") { Bridge.io { e -> if (e.inviteOpen() == null) e.startInvite() else e.cancelInvite() } }
        typeCode = button("Type a Code…") { askCode() }
        // December 2026: with one machine ready, Pair goes straight to the number. It never takes the keyboard's
        // focus, so a number key still held on a real keyboard can't press it.
        pairOne = button("Pair", primary = true) { pressedPair() }.apply { isFocusable = false; visibility = View.GONE }
        keyboard.onKeyDown = { scan, t -> if (open) tracker.keyDown(scan, t) }
        keyboard.onKeyUp = { scan, t -> if (open) tracker.keyUp(scan, t)?.let { released(it.first, it.second) } }
        keyboard.onCancel = { tracker.reset() }
        arrange()
        unlocked = savedInstanceState?.getBoolean("unlocked") == true
        if (!unlocked) {
            // As the Mac asks for Touch ID: the phone's own lock, before another machine can join the clipboard.
            val km = getSystemService(KeyguardManager::class.java)
            @Suppress("DEPRECATION")
            val ask = if (km != null && km.isDeviceSecure) km.createConfirmDeviceCredentialIntent("Pair", "Confirm it's you before another machine joins your clipboard") else null
            if (ask != null) startActivityForResult(ask, ASK_LOCK) else unlocked = true
        }
    }

    override fun onSaveInstanceState(outState: Bundle) { super.onSaveInstanceState(outState); outState.putBoolean("unlocked", unlocked) }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != ASK_LOCK) return
        if (resultCode == RESULT_OK) { unlocked = true; openScreen() } else finish()
    }

    override fun onConfigurationChanged(newConfig: Configuration) { super.onConfigurationChanged(newConfig); if (!ended) arrange() }

    /** Paired, or not: a page of its own, as on the iPhone, that stays until the person leaves it. */
    private fun ending(good: Boolean, title: String, more: String) {
        if (isFinishing || isDestroyed) return
        asking?.dismiss()
        ended = true
        before = Bridge.arrivals
        closeScreen()
        val col = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; gravity = Gravity.CENTER; setPadding(dp(24), dp(24), dp(24), dp(24)) }
        fun line(s: String, sp: Float, color: Int = Color.WHITE, bold: Boolean = false) = label(s, sp, color, bold).apply { gravity = Gravity.CENTER }.also { col.addView(it, margins(MATCH, WRAP, top = dp(8))) }
        line(if (good) "\u2713" else "!", 72f, if (good) Color.rgb(91, 224, 140) else Color.rgb(255, 179, 0), true)
        line(title, 26f, bold = true)
        if (more.isNotEmpty()) line(more, 15f, DIM)
        works = if (good) line("Try it: copy something on the other machine.", 16f) else null
        col.addView(button(if (good) "Done" else "Try Again", primary = true) { if (good) finish() else again() }, margins(MATCH, WRAP, top = dp(28)))
        if (good) col.addView(button("Pair Another") { again() }, margins(MATCH, WRAP, top = dp(10)))
        setContentView(col.clearOfBars())
        if (good) Bridge.main.post(watch)
    }
    private val watch = object : Runnable {
        override fun run() {
            if (!ended || isFinishing || isDestroyed) return
            if (Bridge.arrivals > before) {
                works?.text = "It works. Got a copy from ${Bridge.preview?.from ?: "it"}."
                works?.setTextColor(Color.rgb(91, 224, 140))
            } else Bridge.main.postDelayed(this, 500)
        }
    }
    private fun again() { ended = false; result.text = ""; arrange(); openScreen() }
    private fun others(but: String): String {
        val o = Bridge.engine?.members()?.map { it.str("name") }?.filter { it != but } ?: emptyList()
        return if (o.isEmpty()) "" else "Also in the group: " + o.joinToString(", ")
    }

    /** Upright: the radar above the number keys. Sideways: the radar beside them. Pair (shown with one machine ready)
     *  sits right above the keys when upright, and under the radar when sideways: the keys never change size under a
     *  finger when it comes or goes. */
    private fun arrange() {
        for (v in listOf<View>(radar, keyboard, status, btNote, result, code, showCode, typeCode, pairOne)) (v.parent as? ViewGroup)?.removeView(v)
        val wide = resources.configuration.orientation == Configuration.ORIENTATION_LANDSCAPE
        val buttons = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
        buttons.addView(showCode, margins(0, WRAP, 1f))
        buttons.addView(typeCode, margins(0, WRAP, 1f, left = dp(8)))
        val info = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        info.addView(label("Pair", 22f, bold = true))
        info.addView(status, margins(MATCH, WRAP, top = dp(4)))
        info.addView(btNote, margins(MATCH, WRAP, top = dp(4)))
        info.addView(radar, margins(MATCH, 0, 1f, top = dp(8)))
        if (wide) info.addView(pairOne, margins(MATCH, WRAP, top = dp(4)))
        info.addView(result)
        info.addView(code)
        info.addView(buttons, margins(MATCH, WRAP, top = dp(4)))
        val root = LinearLayout(this).apply { setPadding(dp(16), dp(10), dp(16), dp(10)) }
        if (wide) {
            root.orientation = LinearLayout.HORIZONTAL
            root.addView(info, margins(0, MATCH, 0.45f))
            root.addView(keyboard, margins(0, MATCH, 0.55f, left = dp(10)))
        } else {
            root.orientation = LinearLayout.VERTICAL
            root.addView(info, margins(MATCH, 0, 1f))
            root.addView(pairOne, margins(MATCH, WRAP, top = dp(8)))
            root.addView(keyboard, margins(MATCH, WRAP, top = dp(8)))
        }
        setContentView(root.clearOfBars())
    }

    override fun onStart() {
        super.onStart()
        Bridge.add(this)
        if (unlocked && !ended) openScreen()
    }

    override fun onStop() {
        closeScreen()
        Bridge.remove(this)
        super.onStop()
    }

    private fun openScreen() {
        if (open) return
        open = true
        tracker.reset()
        hardDown.clear()
        // December 2026: and say how this page shows a number when the other machine's person presses Pair
        Bridge.io { it.openHold(); it.holdListen(::askNumber, ::holdDone) }
        Bridge.main.removeCallbacks(tick)
        Bridge.main.post(tick)
        // Bluetooth is how machines side by side find each other with no network between them.
        if (!askedBluetooth && Bridge.engine?.bluetoothOn != false) { askedBluetooth = true; askBluetooth(ASK_BLE) }
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        Bridge.ble?.kick()
    }

    /** Leaving the screen stops the beacon, forgets any hold in progress and closes an invitation left open. */
    private fun closeScreen() {
        if (!open) return
        open = false
        tracker.reset()
        Bridge.main.removeCallbacks(tick)
        asking?.dismiss()
        Bridge.io { it.closeHold(); it.cancelInvite() }
    }

    // A real keyboard attached to the phone works too: Android reports each key's Linux scan code, which is the PC scan
    // code for these keys. Keys outside the 48 are still followed, because a third key spoils a hold.
    override fun dispatchKeyEvent(event: KeyEvent): Boolean {
        val scan = event.scanCode
        if (!open || scan <= 0 || event.isSystem || asking?.isShowing == true) return super.dispatchKeyEvent(event)
        if (event.action == KeyEvent.ACTION_DOWN) {
            if (event.repeatCount == 0) { hardDown.add(scan); tracker.keyDown(scan, event.eventTime) }
        } else if (event.action == KeyEvent.ACTION_UP) {
            hardDown.remove(scan)
            tracker.keyUp(scan, event.eventTime)?.let { released(it.first, it.second) }
        }
        keyboard.alsoDown = HashSet(hardDown)
        return true
    }

    private fun released(keys: List<Int>, ms: Long) {
        result.text = if (ms < Hold.MIN_MS) "" else "Checking…"
        Bridge.io { e -> e.holdRelease(keys, ms, ::askNumber, ::holdDone) }
    }

    /** December 2026: Pair was pressed here, with one machine ready: straight to the number (PROTOCOL.md section 6b). */
    private fun pressedPair() {
        if (!open || asking?.isShowing == true) return
        pairOne.visibility = View.GONE
        result.text = "Pairing…"
        Bridge.io { e -> e.holdPairOne(::askNumber, ::holdDone) }
    }

    /** How a try ended, for a key release and for Pair alike (pressed here or on the other machine). */
    private fun holdDone(r: String, note: String) {
        runOnUiThread {
            asking?.dismiss()
            when (r) {
                "paired" -> ending(true, "Paired with $note", others(note))
                "closed" -> ending(false, "Not paired", note)
                else -> result.text = note
            }
        }
    }

    /** One-key pairing: both people compare the number, and neither machine pairs before its own person says yes. */
    private fun askNumber(peer: JObj, sas: String, respond: (Boolean) -> Unit) = runOnUiThread {
        var answered = false
        fun answer(yes: Boolean, say: String? = null) {
            if (answered) return
            answered = true
            if (say != null) result.text = say
            respond(yes)
        }
        if (!open || isFinishing || isDestroyed) return@runOnUiThread answer(false)
        val name = peer.str("name").ifEmpty { "the other machine" }
        asking = AlertDialog.Builder(this)
            .setTitle("${sas.substring(0, 3)} ${sas.substring(3)}")
            .setMessage("$name must show this same number now. If it doesn't, tap They don't. Answer on both." +
                (Bridge.engine?.holdNote()?.takeIf { it.isNotEmpty() }?.let { "\n\n$it" } ?: ""))
            .setPositiveButton("They match") { _, _ -> answer(true, "Waiting for the other machine to confirm…") }
            .setNegativeButton("They don't") { _, _ -> answer(false, "Not paired.") }
            .setOnDismissListener { answer(false) }
            .create().apply { setCanceledOnTouchOutside(false); show() }
        asking?.getButton(AlertDialog.BUTTON_POSITIVE)?.let { yes ->
            yes.isEnabled = false                            // not tapped by habit
            Bridge.main.postDelayed({ yes.isEnabled = true }, 2000)
        }
    }

    private fun render() {
        val e = Bridge.engine ?: return
        if (open && e.holdIdle()) { finish(); return }       // left open with nothing pressed
        radar.items = e.radar(true)
        val n = e.holdReady().size
        // December 2026: Pair shows only while exactly one machine is ready and no number is being asked
        val one = if (open) e.holdOne() else null
        pairOne.visibility = if (one != null && asking?.isShowing != true) View.VISIBLE else View.GONE
        // Bluetooth's state on its own line, only when it matters (tap: Android's Bluetooth settings)
        val bt = Bridge.ble?.note?.takeIf { it != "On" && it != "Starting" }
        btNote.text = if (bt != null && n == 0) "Bluetooth: ${bt.trimEnd('.')}. Your network still works; tap to open Bluetooth settings." else ""
        btNote.visibility = if (btNote.text.isEmpty()) View.GONE else View.VISIBLE
        status.text = when {
            !open || e.hold == null -> "Opening…"
            n == 0 -> "Press Pair on the other machine and put it next to this phone. Waiting for it…"
            one != null -> "1 other machine is ready. Press Pair, here or there. Then check that both show the same number."
            else -> (if (n == 1) "1 other machine is ready." else "$n other machines are ready. Only the one you press together with counts.") +
                " With one other machine ready, press Pair on either one. With several, press the same number key on both at the same moment, hold a second or two, and let go of both together. Then check that both show the same number. On a computer, use the top row of numbers, not the keypad at the side."
        }
        val inv = e.inviteOpen()
        if (inv != null) {
            val left = Math.max(0, (inv.until - System.currentTimeMillis() / 1000.0).toInt())
            code.text = "${inv.code.substring(0, 4)} ${inv.code.substring(4)}"
            showCode.text = "Hide Code ($left s)"
            if (result.text.isEmpty() || result.text.startsWith("Type this")) result.text = "Type this code on the other machine. Good for one machine."
        } else {
            code.text = ""
            showCode.text = "Show a Code"
            if (result.text.startsWith("Type this")) result.text = ""
        }
    }

    /** Code pairing, this phone showing the code: the person compares the number and approves here. */
    override fun onJoinRequest(peer: JObj, sas: String, respond: (Boolean) -> Unit): Boolean {
        if (!open) return false
        runOnUiThread {
            var answered = false
            fun answer(yes: Boolean) { if (!answered) { answered = true; respond(yes) } }
            if (isFinishing || isDestroyed) return@runOnUiThread answer(false)
            asking = AlertDialog.Builder(this)
                .setTitle("${peer.str("name")} wants to join")
                .setMessage("${sas.substring(0, 3)} ${sas.substring(3)}\n\nApprove only if ${peer.str("name")} (${peer.str("platform")}) shows this same number.")
                .setPositiveButton("Approve") { _, _ -> answer(true) }
                .setNegativeButton("Decline") { _, _ -> answer(false) }
                .setOnDismissListener { answer(false) }
                .show()
        }
        return true
    }

    /** Code pairing, this phone typing the code shown on another machine. */
    private fun askCode() {
        val box = EditText(this).apply {
            hint = "K7QM 4TZP"
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_CAP_CHARACTERS or InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
            typeface = Typeface.MONOSPACE; textSize = 22f
        }
        asking = AlertDialog.Builder(this).setTitle("Type the code shown on the other machine").setView(box)
            .setPositiveButton("Join") { _, _ -> join(box.text.toString()) }.setNegativeButton("Cancel", null).show()
    }

    private fun join(typed: String) {
        val e = Bridge.engine ?: return
        result.text = "Looking for the machine showing that code…"
        thread(name = "cb-join") {                              // waits for the other person to approve: its own thread
            var number: AlertDialog? = null
            val r = e.join(typed, 10.0) { sas, peer ->
                runOnUiThread {
                    if (!isFinishing && !isDestroyed) number = AlertDialog.Builder(this)
                        .setTitle("${sas.substring(0, 3)} ${sas.substring(3)}")
                        .setMessage("Check that ${peer.str("name")} shows this same number, then press Approve there.")
                        .setCancelable(false).show()
                }
            }
            runOnUiThread {
                try { number?.dismiss() } catch (x: Exception) { }
                when (r) {
                    "ok" -> ending(true, "Paired", "This phone now shares a clipboard with ${e.members().joinToString(", ") { it.str("name") }}.")
                    "not found" -> result.text = "No machine is showing that code here. Check the code, and that the two are on the same network or within Bluetooth range; some networks block machines from talking to each other."
                    else -> result.text = "Not joined: the other machine declined, or the code was wrong."
                }
            }
        }
    }

    companion object {
        const val ASK_LOCK = 7
        const val ASK_BLE = 8
    }
}
