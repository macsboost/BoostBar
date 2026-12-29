// ClipBridge for Android. Copyright 2026 Mac McAlpine and macsboost incorporated (https://macsboost.com).
// PolyForm Noncommercial License 1.0.0; see ../NOTICE.md.
package com.macsboost.clipbridge.shell


import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Log
import com.macsboost.clipbridge.core.Clip
import com.macsboost.clipbridge.core.Engine
import com.macsboost.clipbridge.core.JObj
import com.macsboost.clipbridge.core.Lan
import com.macsboost.clipbridge.core.Storage
import com.macsboost.clipbridge.core.Store
import com.macsboost.clipbridge.core.Ui
import com.macsboost.clipbridge.core.str
import java.io.ByteArrayOutputStream
import java.io.File
import java.security.KeyStore
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.Executors
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** The one engine of this app, shared by the service, the screens, the tile and the share sheet. */
object Bridge {
    const val TAG = "ClipBridge"
    val main = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor { r -> Thread(r, "cb-app").apply { isDaemon = true } }
    private val listeners = CopyOnWriteArrayList<Listener>()
    @Volatile var engine: Engine? = null
        private set
    @Volatile private var lan: Lan? = null
    /** Bluetooth, the second way to the other machines. Null until the engine has started. */
    @Volatile var ble: BleTransport? = null
        private set
    @Volatile private var appContext: Context? = null
    /** The last copy that arrived, for the notification: "Text from MacBook is ready to paste". */
    @Volatile var notice: String? = null
    @Volatile var noticeAt = 0L
    @Volatile var networkNote: String? = null
    /** Dec 28, 2026: the last copy that arrived, shown on the ClipBridge page for 2 minutes in the radar's place. */
    @Volatile var preview: CopyPreview? = null
    @Volatile var arrivals = 0

    fun show(p: CopyPreview?) { preview = p; arrivals++ }

    interface Listener {
        fun onState() {}
        /** Code pairing: return true when this screen shows the question and will answer it. */
        fun onJoinRequest(peer: JObj, sas: String, respond: (Boolean) -> Unit): Boolean = false
    }

    fun add(l: Listener) { listeners.addIfAbsent(l) }
    fun remove(l: Listener) { listeners.remove(l) }
    fun changed() { for (l in listeners) try { l.onState() } catch (x: Exception) { } }

    /** Everything that changes the engine or touches the network runs here, never on the main thread. */
    fun io(f: (Engine) -> Unit) {
        worker.execute {
            val e = engine ?: return@execute
            try { f(e) } catch (x: Throwable) { Log.w(TAG, "task failed", x) }
        }
    }

    @Synchronized
    fun start(context: Context): Engine {
        engine?.let { return it }
        val app = context.applicationContext
        appContext = app
        Shell.host.prepare(app)
        val store = Store(KeystoreStorage(File(app.filesDir, "state.bin")), deviceName(app), "android")
        // Big pictures arrive into this folder, not into memory; anything left from an earlier run is cleared.
        val incoming = File(app.cacheDir, "incoming")
        try { incoming.listFiles()?.forEach { it.delete() } } catch (x: Exception) { }
        val e = Engine(store, AndroidClip(app), object : Ui {
            override fun stateChanged() = changed()
            override fun log(line: Map<String, Any?>) {
                if (line["what"] == "refused a copy") {          // say so where the person will see it
                    notice = "A copy from ${line["peer_name"] ?: "another machine"} was not taken: ${line["note"]}"
                    noticeAt = System.currentTimeMillis()
                }
            }
            override fun joinRequest(peer: JObj, sas: String, respond: (Boolean) -> Unit) {
                for (l in listeners) if (l.onJoinRequest(peer, sas, respond)) return
                respond(false)          // no pairing screen is open to ask the person: never admit without them
            }
            override fun removedFromGroup() = changed()
            override fun transfer(t: com.macsboost.clipbridge.core.Transfer) {
                FileWork.transferChanged(app, t)
                Shell.host.transfer(t)
            }
        }, incoming, Runtime.getRuntime().maxMemory() / 3, FileWork.root(app))
        e.opener = ContentOpener(app)
        engine = e
        // December 2026: the sizes are fixed, as on the desktops (the settings that chose them are gone)
        e.setSendLimitMb(Engine.DEFAULT_LIMIT_MB); e.setReceiveLimitMb(Engine.RECEIVE_LIMIT_MB)
        Shell.host.attach(e)
        worker.execute { startNetwork() }
        return e
    }

    /** The beacon and the listening port. Tried again whenever the service starts, in case the port was busy. */
    fun startNetwork() {
        val e = engine ?: return
        synchronized(this) {
            if (lan != null && ble != null) return
            if (lan == null) try {
                val l = Lan(e)
                appContext?.let { app -> val b = Bonjour(app) { e.log("network", note = it) }; l.announce = b::want }
                lan = l
                networkNote = null
            } catch (x: Exception) {
                networkNote = "The network could not be opened: ${x.message}"
                e.log("network", note = networkNote)
            }
            // Bluetooth stands on its own: it works with no network at all, and the network works without it.
            if (ble == null) appContext?.let { app ->
                try { ble = BleTransport(app, e) } catch (x: Throwable) { e.log("bluetooth", note = "could not start: ${x.message ?: x.javaClass.simpleName}") }
            }
        }
        changed()
    }

    fun arrived(what: String, from: String) {
        notice = "$what from $from is ready to paste"
        noticeAt = System.currentTimeMillis()
        changed()
    }

    private fun deviceName(c: Context): String {
        val given = try { Settings.Global.getString(c.contentResolver, "device_name") } catch (x: Exception) { null }
        val model = if (Build.MODEL.startsWith(Build.MANUFACTURER, ignoreCase = true)) Build.MODEL else "${Build.MANUFACTURER} ${Build.MODEL}"
        return (given?.takeIf { it.isNotBlank() } ?: model).take(64)
    }
}

/** Writing the phone's clipboard. Android lets any app write it, in front or not; reading is what it restricts. */
class AndroidClip(private val app: Context) : Clip {
    companion object { const val MAX_ITEMS = 100 }
    private val cm get() = app.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager

    override fun writeText(text: String, html: String?, from: String) {
        set(if (html != null) ClipData.newHtmlText("ClipBridge", text, html) else ClipData.newPlainText("ClipBridge", text))
        Bridge.show(CopyPreview(from, text = com.macsboost.clipbridge.core.Preview.Text(text)))
        Bridge.arrived("Text", from)
    }

    override fun writeImage(data: ByteArray, mime: String, from: String) {
        val dir = File(app.cacheDir, ClipProvider.DIR)
        dir.mkdirs()
        dir.listFiles()?.forEach { it.delete() }                  // one received picture is kept: the newest
        val ext = when (mime) { "image/png" -> "png"; "image/jpeg" -> "jpg"; "image/heic" -> "heic"; else -> "gif" }
        val f = File(dir, "clip-${System.currentTimeMillis()}.$ext")
        f.writeBytes(data)
        val uri = Uri.parse("content://${ClipProvider.authority}/${f.name}")
        set(ClipData("ClipBridge", arrayOf(mime), ClipData.Item(uri)))
        Bridge.show(CopyPreview.picture(f, from))
        Bridge.arrived("A picture", from)
    }

    /** A big picture that arrived into a file: moved into the provider's folder, never read into memory. */
    override fun writeImageFile(file: File, mime: String, from: String) {
        val dir = File(app.cacheDir, ClipProvider.DIR)
        dir.mkdirs()
        dir.listFiles()?.forEach { it.delete() }
        val ext = when (mime) { "image/png" -> "png"; "image/jpeg" -> "jpg"; "image/heic" -> "heic"; else -> "gif" }
        val f = File(dir, "clip-${System.currentTimeMillis()}.$ext")
        if (!file.renameTo(f)) { file.copyTo(f, overwrite = true); file.delete() }
        set(ClipData("ClipBridge", arrayOf(mime), ClipData.Item(Uri.parse("content://${ClipProvider.authority}/${f.name}"))))
        Bridge.show(CopyPreview.picture(f, from))
        Bridge.arrived("A picture", from)
    }

    /** Copied files that arrived: each file goes on the clipboard as a link ClipBridge serves (Android's clipboard
     *  can't hold a folder, so a folder's files go; Save to Downloads keeps the folders). */
    override fun writeFiles(tops: List<File>, dir: File, from: String) {
        val id = dir.name
        val files = tops.flatMap { t -> if (t.isDirectory) t.walkTopDown().filter { it.isFile }.toList() else listOf(t) }.take(MAX_ITEMS)
        val uris = files.map { ClipProvider.received(id, it.relativeTo(dir).path.replace(File.separatorChar, '/')) }
        FileWork.newest = Pair(id, System.currentTimeMillis())
        if (uris.isNotEmpty()) set(clipOf(uris, files.map { ClipProvider.typeOf(it.name) }))
        val all = files.map { com.macsboost.clipbridge.core.FileEntry(it.relativeTo(dir).path.replace(File.separatorChar, '/'), it.length(), it.lastModified()) }
        val facts = com.macsboost.clipbridge.core.Preview.Files(all, tops.filter { it.isDirectory }.map { it.name })
        val first = if (facts.firstPicture >= 0) CopyPreview.load(files[facts.firstPicture]) else null
        Bridge.show(CopyPreview(from, files = facts, picture = first?.first, w = first?.second ?: 0, h = first?.third ?: 0))
        val n = tops.sumOf { t -> if (t.isDirectory) t.walkTopDown().count { it.isFile } else 1 }
        Bridge.arrived("$n ${if (n == 1) "file" else "files"}", from)
    }

    /** Files offered for pasting: links with no data behind them yet. The first app that opens one has ClipBridge
     *  fetch the copy (PROTOCOL.md section 11); Save to Downloads fetches and keeps it all. */
    override fun writeOffer(meta: JObj, files: List<com.macsboost.clipbridge.core.FileEntry>, dirs: List<String>, from: String) {
        val id = meta.str("id")
        FileWork.offers[id] = FileWork.Offer(meta, files, dirs, from)
        while (FileWork.offers.size > 20) FileWork.offers.keys.firstOrNull { it != id }?.let { FileWork.offers.remove(it) }
        FileWork.newest = Pair(id, System.currentTimeMillis())
        val shown = files.withIndex().take(MAX_ITEMS)
        if (shown.isNotEmpty()) set(clipOf(shown.map { ClipProvider.offered(id, it.index, it.value.rel.substringAfterLast('/')) },
            shown.map { ClipProvider.typeOf(it.value.rel) }))
        Bridge.show(CopyPreview(from, files = com.macsboost.clipbridge.core.Preview.Files(files, dirs), offer = meta))
        val total = files.sumOf { it.size }
        notice("${files.size} ${if (files.size == 1) "file" else "files"} (${Engine.human(total)}) from $from: paste, or Save to Downloads")
    }

    override fun filesGone(dir: File) {
        FileWork.offers.remove(dir.name)
        if (Bridge.preview?.offer?.str("id") == dir.name) Bridge.preview = null
        Bridge.main.post {
            try {
                val c = cm.primaryClip
                val u = if (c != null && c.itemCount > 0) c.getItemAt(0).uri else null
                if (u != null && u.authority == ClipProvider.authority && u.pathSegments.getOrNull(1) == dir.name) {
                    if (Build.VERSION.SDK_INT >= 28) cm.clearPrimaryClip() else cm.setPrimaryClip(ClipData.newPlainText("", ""))
                }
            } catch (x: Exception) { }
        }
    }

    private fun clipOf(uris: List<Uri>, types: List<String>): ClipData {
        val c = ClipData("ClipBridge", types.distinct().toTypedArray(), ClipData.Item(uris[0]))
        for (u in uris.drop(1)) c.addItem(ClipData.Item(u))
        return c
    }

    private fun notice(text: String) {
        Bridge.notice = text
        Bridge.noticeAt = System.currentTimeMillis()
        Bridge.changed()
    }

    private fun set(clip: ClipData) {
        Bridge.main.post {
            try { cm.setPrimaryClip(clip) } catch (x: Exception) { Bridge.engine?.log("failed", note = "writing the clipboard: ${x.message}") }
        }
    }
}

/** The member's keys and group, sealed with an AES-256-GCM key that lives in the Android Keystore and never leaves
 *  it. File: 12-byte nonce, then the sealed JSON. */
class KeystoreStorage(private val file: File) : Storage {
    private fun key(): SecretKey {
        val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (ks.getKey(ALIAS, null) as? SecretKey)?.let { return it }
        val g = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
        g.init(KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .build())
        return g.generateKey()
    }

    override fun load(): String? {
        if (!file.exists()) return null
        return try {
            val b = file.readBytes()
            val c = Cipher.getInstance("AES/GCM/NoPadding")
            c.init(Cipher.DECRYPT_MODE, key(), GCMParameterSpec(128, b, 0, 12))
            String(c.doFinal(b, 12, b.size - 12), Charsets.UTF_8)
        } catch (x: Exception) {
            // Unreadable (the Keystore key is gone, as after a restore to another phone): keep the file aside and
            // start as a new member rather than overwrite it.
            Log.w(Bridge.TAG, "state could not be read", x)
            try { file.copyTo(File(file.path + ".unreadable"), overwrite = true) } catch (y: Exception) { }
            null
        }
    }

    override fun save(text: String) {
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.ENCRYPT_MODE, key())
        val sealed = c.doFinal(text.toByteArray(Charsets.UTF_8))
        val tmp = File(file.path + ".tmp")
        tmp.writeBytes(c.iv + sealed)
        if (!tmp.renameTo(file)) { file.delete(); tmp.renameTo(file) }
    }

    companion object { const val ALIAS = "clipbridge-state-v1" }
}

/** December 29, 2026: opening ClipBridge sends what was copied on the phone. The last copy wins, and what is on the
 *  phone's clipboard is the last one: a copy from another machine is written there the moment it arrives, so anything
 *  else found there was copied on the phone after it. Android tells no app when something is copied, but every copy
 *  carries the time it was made, so one that was looked at before is not sent a second time. */
object Opening {
    private const val STAMP = "sent_stamp"
    private fun prefs(c: Context) = c.applicationContext.getSharedPreferences("clipbridge", Context.MODE_PRIVATE)

    /** The switch under Advanced, on unless turned off. */
    fun on(c: Context): Boolean = prefs(c).getBoolean("send_on_open", true)
    fun setOn(c: Context, on: Boolean) = prefs(c).edit().putBoolean("send_on_open", on).apply()

    /** Whether the clipboard holds something copied on this phone that ClipBridge has not looked at yet. Asked with the
     *  copy's description only, which Android hands over without its "pasted from your clipboard" notice. */
    fun fresh(c: Context, d: android.content.ClipDescription?): Boolean = fresh(d?.label?.toString(), d?.timestamp ?: 0L, d != null,
        if (prefs(c).contains(STAMP)) prefs(c).getLong(STAMP, 0L) else null, System.currentTimeMillis()) { prefs(c).edit().putLong(STAMP, it).apply() }

    /** The rule itself, apart from Android (checked by the self-test). `stamp`: when the copy was made. `looked`: that
     *  time for the copy last looked at, null before the first look ever. Then only a copy made in the last 2 minutes
     *  goes; an older one is noted, so that the update which brought this doesn't send something copied long ago. */
    fun fresh(label: String?, stamp: Long, there: Boolean, looked: Long?, now: Long, note: (Long) -> Unit): Boolean {
        val own = label?.startsWith("ClipBridge") == true               // a copy ClipBridge wrote there, or its own log
        if (looked == null) {
            if (there && !own && stamp > 0L && now - stamp in 0L..120_000L) return true
            note(if (there) stamp else 0L)
            return false
        }
        if (!there || stamp <= 0L || own) return false
        return stamp != looked
    }

    /** Every way of sending the clipboard (this, the tile, the notification, the paperclip, the button) has looked at this copy. */
    fun looked(c: Context, clip: ClipData?) {
        val t = clip?.description?.timestamp ?: return
        if (t > 0L) prefs(c).edit().putLong(STAMP, t).apply()
    }
}

/** Sending what the person chose: the clipboard (read while a screen of this app is in front), or something shared. */
object Sender {
    private const val MAX_TEXT = 8 * 1024 * 1024

    fun clip(c: Context, clip: ClipData?): String {
        Opening.looked(c, clip)
        val mine = clip?.takeIf { it.itemCount > 0 }?.description?.label != "ClipBridge"
        if (mine) Bridge.preview = null                 // something copied here is on the clipboard now
        val e = Bridge.engine ?: return "ClipBridge is not running."
        if (clip == null || clip.itemCount == 0) return "The clipboard is empty."
        // Password managers mark what they copy; ClipBridge never sends it (as on the other systems).
        if (clip.description.extras?.getBoolean("android.content.extra.IS_SENSITIVE", false) == true) {
            e.log("skipped as secret", src = "this machine")
            return "Not sent: this copy is marked as a password."
        }
        val item = clip.getItemAt(0)
        val text = item.text?.toString()
        if (!text.isNullOrEmpty()) return e.clipboardText(text)        // text wins when a copy holds both
        item.uri?.let { return uri(c, it, if (clip.description.mimeTypeCount > 0) clip.description.getMimeType(0) else null) }
        val coerced = try { item.coerceToText(c)?.toString() } catch (x: Exception) { null }
        return if (coerced.isNullOrEmpty()) "The clipboard is empty." else e.clipboardText(coerced)
    }

    fun text(text: String): String = Bridge.engine?.clipboardText(text) ?: "ClipBridge is not running."

    fun uri(c: Context, uri: Uri, hint: String?): String {
        val e = Bridge.engine ?: return "ClipBridge is not running."
        val type = (try { c.contentResolver.getType(uri) } catch (x: Exception) { null }) ?: hint ?: ""
        return try {
            when {
                type.startsWith("image/") -> image(e, read(c, uri, Engine.PICTURE_PUSH) ?: return FileWork.sendShared(c, listOf(uri)), type)
                type.startsWith("text/") -> e.clipboardText(String(read(c, uri, MAX_TEXT.toLong()) ?: return "That text is too big to send.", Charsets.UTF_8))
                else -> FileWork.sendShared(c, listOf(uri))
            }
        } catch (x: Exception) {
            e.log("failed", src = "this machine", note = "reading what was shared: ${x.message}")
            "That couldn't be read."
        } catch (x: OutOfMemoryError) {
            "That is too big for this phone to send."
        }
    }

    private fun read(c: Context, uri: Uri, max: Long): ByteArray? {
        val input = c.contentResolver.openInputStream(uri) ?: throw java.io.IOException("can't open")
        input.use {
            val out = ByteArrayOutputStream()
            val buf = ByteArray(64 * 1024)
            while (true) {
                val n = it.read(buf)
                if (n < 0) break
                out.write(buf, 0, n)
                if (out.size() > max) return null
            }
            return out.toByteArray()
        }
    }

    /** PNG, JPEG and GIF go as they are; anything else (WebP, HEIC, a bitmap) is turned into PNG first. */
    private fun image(e: Engine, data: ByteArray, type: String): String {
        val o = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(data, 0, data.size, o)
        if (type in Engine.IMAGE_MIMES && o.outWidth > 0) return e.clipboardImage(data, type, o.outWidth, o.outHeight)
        val bmp = BitmapFactory.decodeByteArray(data, 0, data.size) ?: return "That picture couldn't be read."
        val png = ByteArrayOutputStream()
        bmp.compress(Bitmap.CompressFormat.PNG, 100, png)
        return e.clipboardImage(png.toByteArray(), "image/png", bmp.width, bmp.height)
    }
}
