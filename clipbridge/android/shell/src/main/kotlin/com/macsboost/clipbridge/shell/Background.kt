// ClipBridge for Android. Copyright 2026 Mac McAlpine and macsboost incorporated (https://macsboost.com).
// PolyForm Noncommercial License 1.0.0; see ../NOTICE.md.
package com.macsboost.clipbridge.shell


import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.ClipboardManager
import android.content.ContentProvider
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.database.Cursor
import android.database.MatrixCursor
import android.graphics.drawable.Icon
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Bundle
import android.os.IBinder
import android.os.ParcelFileDescriptor
import android.provider.OpenableColumns
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService
import android.util.Log
import android.widget.Toast
import com.macsboost.clipbridge.core.str
import java.io.File
import java.io.FileNotFoundException

/** Keeps ClipBridge receiving while the app is not in front: the engine, the multicast lock that lets beacons in,
 *  and the notification Android requires, which also carries the Send clipboard action. */
class BridgeService : Service() {
    private val unlocked = object : BroadcastReceiver() {
        override fun onReceive(c: Context?, i: Intent?) { Bridge.io { it.nudge("unlocked") } }
    }
    private var multicast: WifiManager.MulticastLock? = null
    private val refresh = Runnable { show() }
    private val listener = object : Bridge.Listener {
        override fun onState() {
            Bridge.main.removeCallbacks(refresh)
            Bridge.main.postDelayed(refresh, 250)
        }
    }

    override fun onCreate() {
        super.onCreate()
        val nm = getSystemService(NotificationManager::class.java)
        nm.createNotificationChannel(NotificationChannel(CHANNEL, "ClipBridge is on", NotificationManager.IMPORTANCE_LOW).apply {
            description = "Shown while ClipBridge receives copies from your other machines"
            setShowBadge(false)
        })
        Bridge.start(this)
        try {
            val wifi = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
            multicast = wifi.createMulticastLock("clipbridge").apply { setReferenceCounted(false); acquire() }
        } catch (x: Exception) {
            Log.w(Bridge.TAG, "no multicast lock", x)
        }
        Bridge.add(listener)
        // unlocking means a copy may be coming: call any member that isn't linked, the network first
        try { registerReceiver(unlocked, android.content.IntentFilter(Intent.ACTION_USER_PRESENT)) } catch (x: Exception) { }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        try {
            startForeground(NOTE_ID, build(), ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE)
        } catch (x: Exception) {
            // Android may refuse a start from the background; the app still works while it is open.
            Log.w(Bridge.TAG, "could not go to the foreground", x)
        }
        if (intent?.action == ACTION_PAUSE) Bridge.io { it.setPaused(!it.paused) }
        if (intent?.action == ACTION_SAVE) {
            val id = intent?.getStringExtra("id")
            val app = applicationContext
            if (id != null) Thread {
                Bridge.main.post { Toast.makeText(app, "Saving to Downloads…", Toast.LENGTH_SHORT).show() }
                val said = FileWork.saveToDownloads(app, id)
                Bridge.main.post { Toast.makeText(app, said, Toast.LENGTH_LONG).show() }
            }.start()
        }
        Bridge.io { Bridge.startNetwork() }
        return START_STICKY
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onDestroy() {
        Bridge.remove(listener)
        try { unregisterReceiver(unlocked) } catch (x: Exception) { }
        Bridge.main.removeCallbacks(refresh)
        try { multicast?.release() } catch (x: Exception) { }
        super.onDestroy()
    }

    private fun show() {
        try { getSystemService(NotificationManager::class.java).notify(NOTE_ID, build()) } catch (x: Exception) { }
    }

    private fun build(): Notification {
        val e = Bridge.engine
        val members = e?.members() ?: emptyList()
        val linked = e?.linkedCount() ?: 0
        val notice = Bridge.notice?.takeIf { System.currentTimeMillis() - Bridge.noticeAt < 120_000 }
        val text = when {
            e == null -> "Starting"
            Bridge.networkNote != null -> Bridge.networkNote!!
            e.paused -> "Paused"
            e.group == null || members.isEmpty() -> "Not in a group yet: open ClipBridge to add a machine"
            e.notDelivered() != null -> com.macsboost.clipbridge.core.Words.notDelivered(e.notDelivered())   // December 2026
            notice != null -> notice
            linked == 0 -> "None of your ${members.size} other ${if (members.size == 1) "machine is" else "machines are"} reachable"
            else -> "Linked to " + members.filter { e.hasSession(it.str("id")) }.joinToString(", ") { it.str("name") }
        }
        val flags = PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        val open = PendingIntent.getActivity(this, 0, Intent(this, Shell.host.page), flags)
        val send = PendingIntent.getActivity(this, 1, Intent(this, SendActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK), flags)
        val pause = PendingIntent.getService(this, 2, Intent(this, BridgeService::class.java).setAction(ACTION_PAUSE), flags)
        val icon = Icon.createWithResource(this, R.drawable.ic_clip)
        return Notification.Builder(this, CHANNEL)
            .setSmallIcon(R.drawable.ic_clip)
            .setContentTitle("ClipBridge")
            .setContentText(text)
            .setStyle(Notification.BigTextStyle().bigText(text))
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .setContentIntent(open)
            .addAction(Notification.Action.Builder(icon, "Send clipboard", send).build())
            .addAction(Notification.Action.Builder(icon, if (e?.paused == true) "Resume" else "Pause", pause).build())
            .apply {
                val nf = FileWork.newest
                if (nf != null && System.currentTimeMillis() - nf.second < 15 * 60_000) {
                    val save = PendingIntent.getService(this@BridgeService, 3, Intent(this@BridgeService, BridgeService::class.java)
                        .setAction(ACTION_SAVE).putExtra("id", nf.first), flags)
                    addAction(Notification.Action.Builder(icon, "Save to Downloads", save).build())
                }
            }
            .build()
    }

    companion object {
        const val CHANNEL = "clipbridge"
        const val NOTE_ID = 2
        const val ACTION_PAUSE = "com.macsboost.clipbridge.PAUSE"
        const val ACTION_SAVE = "com.macsboost.clipbridge.SAVE"

        /** Starts ClipBridge, if it is switched on in the app around it. */
        fun start(c: Context) {
            if (!Shell.host.on(c)) return
            Bridge.start(c)
            try {
                c.startForegroundService(Intent(c, BridgeService::class.java))
            } catch (x: Exception) {
                Log.w(Bridge.TAG, "service not started", x)
            }
        }
    }
}

/** Starts receiving again after the phone restarts, once the phone is in a group. */
class BootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != Intent.ACTION_BOOT_COMPLETED) return
        if (Shell.host.on(context) && Bridge.start(context).group != null) BridgeService.start(context)
    }
}

/** The Quick Settings tile: one tap sends the clipboard. */
open class SendTileService : TileService() {
    override fun onStartListening() {
        super.onStartListening()
        val t = qsTile ?: return
        if (!Shell.host.on(this)) {                    // ClipBridge is off: start nothing
            t.state = Tile.STATE_INACTIVE; t.label = "Send clipboard"
            if (Build.VERSION.SDK_INT >= 29) t.subtitle = "ClipBridge is off"
            t.updateTile(); return
        }
        val e = Bridge.start(this)
        t.state = if (e.group != null && !e.paused) Tile.STATE_ACTIVE else Tile.STATE_INACTIVE
        t.label = "Send clipboard"
        if (Build.VERSION.SDK_INT >= 29) t.subtitle = if (e.group == null) "No group yet" else if (e.paused) "Paused" else "ClipBridge"
        t.updateTile()
    }

    override fun onClick() {
        super.onClick()
        val i = Intent(this, SendActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        try {
            if (Build.VERSION.SDK_INT >= 34)
                startActivityAndCollapse(PendingIntent.getActivity(this, 3, i, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT))
            else @Suppress("DEPRECATION") startActivityAndCollapse(i)
        } catch (x: Exception) {
            Log.w(Bridge.TAG, "tile could not open the send screen", x)
        }
    }
}

/** A see-through screen that is in front just long enough to read the clipboard (Android 10 and later let only the
 *  app in front, or the keyboard, read it), send it, say what happened and close. */
class SendActivity : Activity() {
    private var done = false
    private val fallback = Runnable { go() }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        BridgeService.start(this)
        Bridge.main.postDelayed(fallback, 1500)          // if the window never reports focus, try anyway
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) go()
    }

    private fun go() {
        if (done) return
        done = true
        Bridge.main.removeCallbacks(fallback)
        val clip = try {
            (getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager).primaryClip
        } catch (x: Exception) { null }
        val app = applicationContext
        Bridge.io {
            val said = Sender.clip(app, clip)
            Bridge.main.post { Toast.makeText(app, said, Toast.LENGTH_SHORT).show() }
        }
        finish()
    }

    override fun onDestroy() {
        Bridge.main.removeCallbacks(fallback)
        super.onDestroy()
    }
}

/** The share sheet ("Send with ClipBridge") and the menu for selected text: what is shared goes to the other
 *  machines' clipboards. */
class ShareActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        BridgeService.start(this)
        val app = applicationContext
        val i = intent
        val text: String? = when (i?.action) {
            Intent.ACTION_PROCESS_TEXT -> i.getCharSequenceExtra(Intent.EXTRA_PROCESS_TEXT)?.toString()
            Intent.ACTION_SEND -> i.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString()
            else -> null
        }
        @Suppress("DEPRECATION")
        val stream: Uri? = if (i?.action == Intent.ACTION_SEND) i.getParcelableExtra(Intent.EXTRA_STREAM) else null
        @Suppress("DEPRECATION")
        val streams: List<Uri> = if (i?.action == Intent.ACTION_SEND_MULTIPLE) i.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM) ?: emptyList() else emptyList()
        val type = i?.type
        Bridge.io {
            val said = when {
                streams.isNotEmpty() -> FileWork.sendShared(app, streams)        // several items: files (PROTOCOL.md section 9)
                // one picture up to 32 MB, or text, goes as itself; anything else as a file
                stream != null && (type?.startsWith("image/") == true || type?.startsWith("text/") == true) -> Sender.uri(app, stream, type)
                stream != null -> FileWork.sendShared(app, listOf(stream))      // read now, while this app holds leave to
                !text.isNullOrEmpty() -> Sender.text(text)
                else -> "Nothing to send."
            }
            Bridge.main.post {
                Toast.makeText(app, said, Toast.LENGTH_SHORT).show()
                finish()
            }
        }
    }
}

/** Serves what arrived to the app that pastes it: the newest received picture (content://…/<name>), files that
 *  arrived (content://…/r/<copy>/<path>), and files offered for pasting (content://…/o/<copy>/<n>/<name>), which are
 *  fetched from the machine that copied them when an app first opens one. Nothing else can be read through it. */
class ClipProvider : ContentProvider() {
    override fun onCreate() = true

    private fun file(uri: Uri): File {
        val seg = uri.pathSegments
        if (seg.size >= 3 && seg[0] == "r") {
            val root = Bridge.engine?.receivedDir ?: throw FileNotFoundException()
            return FileWork.fileIn(File(root, seg[1]), seg.drop(2).joinToString("/")) ?: throw FileNotFoundException()
        }
        if (seg.size >= 3 && seg[0] == "o") {
            val o = FileWork.fetch(seg[1]) ?: throw FileNotFoundException("that copy is no longer offered")
            if (o.tops == null) throw FileNotFoundException("the files could not be fetched: ${o.why}")
            val f = o.files.getOrNull(seg[2].toIntOrNull() ?: -1) ?: throw FileNotFoundException()
            return FileWork.fileIn(o.dest, f.rel) ?: throw FileNotFoundException("${f.rel} did not arrive")
        }
        val dir = File(context!!.cacheDir, DIR).canonicalFile
        val f = File(dir, uri.lastPathSegment ?: throw FileNotFoundException()).canonicalFile
        if (f.parentFile != dir || !f.isFile) throw FileNotFoundException()
        return f
    }

    override fun getType(uri: Uri): String? = typeOf(uri.lastPathSegment ?: "")

    override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor =
        ParcelFileDescriptor.open(file(uri), ParcelFileDescriptor.MODE_READ_ONLY)

    override fun query(uri: Uri, projection: Array<out String>?, selection: String?, selectionArgs: Array<out String>?, sortOrder: String?): Cursor? {
        // An offered file is described without fetching it: its name and size are known from the list.
        val seg = uri.pathSegments
        val offered = if (seg.size >= 3 && seg[0] == "o") FileWork.offers[seg[1]]?.files?.getOrNull(seg[2].toIntOrNull() ?: -1) else null
        val name: String; val size: Long
        if (offered != null) { name = offered.rel.substringAfterLast('/'); size = offered.size }
        else { val f = try { file(uri) } catch (x: Exception) { return null }; name = f.name; size = f.length() }
        val cols = projection ?: arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE)
        val c = MatrixCursor(cols, 1)
        c.addRow(cols.map { when (it) { OpenableColumns.DISPLAY_NAME -> name; OpenableColumns.SIZE -> size; else -> null } })
        return c
    }

    override fun insert(uri: Uri, values: ContentValues?): Uri? = null
    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?) = 0
    override fun update(uri: Uri, values: ContentValues?, selection: String?, selectionArgs: Array<out String>?) = 0

    companion object {
        /** The app's own name and ".clip", as the manifest declares it. */
        val authority: String get() = Shell.host.id + ".clip"
        const val DIR = "received"

        fun received(id: String, rel: String): Uri = Uri.Builder().scheme("content").authority(authority).appendPath("r").appendPath(id)
            .apply { for (p in rel.split("/")) appendPath(p) }.build()

        fun offered(id: String, i: Int, name: String): Uri = Uri.Builder().scheme("content").authority(authority)
            .appendPath("o").appendPath(id).appendPath(i.toString()).appendPath(name).build()

        fun typeOf(name: String): String = android.webkit.MimeTypeMap.getSingleton()
            .getMimeTypeFromExtension(name.substringAfterLast('.', "").lowercase()) ?: "application/octet-stream"
    }
}
