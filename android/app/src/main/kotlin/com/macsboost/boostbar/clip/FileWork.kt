// ClipBridge for Android. Copyright 2026 Mac McAlpine and macsboost incorporated (https://macsboost.com).
// PolyForm Noncommercial License 1.0.0; see clipbridge/NOTICE.md at the top of the repository.
package com.macsboost.boostbar.clip

import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.PowerManager
import android.provider.DocumentsContract
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.util.Log
import com.macsboost.clipbridge.core.Engine
import com.macsboost.clipbridge.core.FileEntry
import com.macsboost.clipbridge.core.FileOpener
import com.macsboost.clipbridge.core.Files
import com.macsboost.clipbridge.core.JObj
import com.macsboost.clipbridge.core.LocalFile
import com.macsboost.clipbridge.core.str
import java.io.File
import java.io.InputStream
import java.util.concurrent.ConcurrentHashMap

/** Reads files the phone sends: its own files by path, and what the person picked or shared by content address. */
class ContentOpener(private val app: Context) : FileOpener {
    override fun stat(path: String): Pair<Long, Long>? {
        if (!path.startsWith("content://")) return FileOpener.Plain.stat(path)
        return try {
            app.contentResolver.query(Uri.parse(path), null, null, null, null)?.use { c ->
                if (!c.moveToFirst()) return null
                val si = c.getColumnIndex(OpenableColumns.SIZE)
                val mi = c.getColumnIndex(DocumentsContract.Document.COLUMN_LAST_MODIFIED)
                Pair(if (si >= 0 && !c.isNull(si)) c.getLong(si) else -1L, if (mi >= 0 && !c.isNull(mi)) c.getLong(mi) else 0L)
            }
        } catch (x: Exception) { null }
    }

    override fun open(path: String): InputStream? =
        if (!path.startsWith("content://")) FileOpener.Plain.open(path)
        else try { app.contentResolver.openInputStream(Uri.parse(path)) } catch (x: Exception) { null }
}

/** Copied files on the phone: what arrived (kept for the keep time), files offered for pasting (fetched when an app
 *  opens one, or saved to Downloads), and sending files and folders (PROTOCOL.md sections 9 and 11). */
object FileWork {
    /** Files offered for pasting that arrived here, by copy id. */
    class Offer(val meta: JObj, val files: List<FileEntry>, val dirs: List<String>, val from: String) {
        @Volatile var tops: List<File>? = null
        @Volatile var why: String? = null
        val dest get() = File(Bridge.engine?.receivedDir ?: File("/nonexistent"), meta.str("id"))
    }
    val offers = ConcurrentHashMap<String, Offer>()
    /** The newest copy of files here, for the notification's Save to Downloads: (copy id, when). */
    @Volatile var newest: Pair<String, Long>? = null
    private var wake: PowerManager.WakeLock? = null

    fun root(app: Context) = File(app.filesDir, "clipfiles")

    /** Fetches an offer, once, however many apps ask: the folder it went into. Blocks. */
    fun fetch(id: String): Offer? {
        val o = offers[id] ?: return null
        synchronized(o) {
            if (o.tops != null) return o
            val e = Bridge.engine ?: return o.also { it.why = "ClipBridge is not running" }
            val (tops, why) = e.fetchOffer(o.meta, Files.manifest(o.files, o.dirs), o.dest)
            o.tops = tops; o.why = why
            Bridge.arrived(if (tops != null) "${o.files.size} ${if (o.files.size == 1) "file" else "files"}" else "Files (not fetched: $why)", o.from)
        }
        return o
    }

    /** The file at `rel` in a fetched or received copy. */
    fun fileIn(dir: File, rel: String): File? {
        val f = File(dir, rel).canonicalFile
        return if (f.path.startsWith(dir.canonicalPath + File.separator) && f.isFile) f else null
    }

    /** Saves a copy of files (fetching it first if it was offered) under Downloads/ClipBridge, with its folders.
     *  Returns what happened, in words. */
    fun saveToDownloads(app: Context, id: String): String {
        val dir = offers[id]?.let { o -> fetch(id); if (o.tops == null) return "The files could not be fetched: ${o.why}"; o.dest }
            ?: File(Bridge.engine?.receivedDir ?: return "ClipBridge is not running.", id)
        if (!dir.isDirectory) return "Those files are no longer here."
        var n = 0
        try {
            for (f in dir.walkTopDown().filter { it.isFile && !it.path.contains(Files.STAGING) }) {
                val rel = f.relativeTo(dir).path.replace(File.separatorChar, '/')
                val sub = rel.substringBeforeLast('/', "")
                if (Build.VERSION.SDK_INT >= 29) {
                    val v = ContentValues().apply {
                        put(MediaStore.Downloads.DISPLAY_NAME, f.name)
                        put(MediaStore.Downloads.RELATIVE_PATH, "Download/ClipBridge" + if (sub.isEmpty()) "" else "/$sub")
                        put(MediaStore.Downloads.IS_PENDING, 1)
                    }
                    val uri = app.contentResolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, v) ?: continue
                    app.contentResolver.openOutputStream(uri)?.use { out -> f.inputStream().use { it.copyTo(out) } }
                    app.contentResolver.update(uri, ContentValues().apply { put(MediaStore.Downloads.IS_PENDING, 0) }, null, null)
                }
                n++
            }
        } catch (x: Exception) {
            Log.w(Bridge.TAG, "save failed", x)
            return "Saving stopped after $n ${if (n == 1) "file" else "files"}: ${x.message}"
        }
        return "Saved $n ${if (n == 1) "file" else "files"} to Downloads/ClipBridge."
    }

    // ---- sending ---------------------------------------------------------------------------------------------

    private fun nameAndSize(app: Context, uri: Uri): Pair<String, Long> {
        var name = uri.lastPathSegment?.substringAfterLast('/') ?: "file"
        var size = -1L
        try {
            app.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use { c ->
                if (c.moveToFirst()) {
                    if (!c.isNull(0)) name = c.getString(0)
                    if (!c.isNull(1)) size = c.getLong(1)
                }
            }
        } catch (x: Exception) { }
        return Pair(name.replace('/', '_'), size)
    }

    /** Items shared with ClipBridge (the share sheet lends them only for a moment): a small copy is read now; a
     *  bigger one is copied into the phone's own storage while it is offered, so it can be served later. */
    fun sendShared(app: Context, uris: List<Uri>): String {
        val e = Bridge.engine ?: return "ClipBridge is not running."
        val items = uris.map { Pair(it, nameAndSize(app, it)) }
        val names = HashSet<String>()
        val uniq = items.map { (u, ns) -> var n = ns.first; var k = 2; while (!names.add(n.lowercase())) { n = ns.first.substringBeforeLast('.') + " ($k)" + ns.first.substringAfterLast('.', "").let { if (it.isEmpty()) "" else ".$it" }; k++ }; Triple(u, n, ns.second) }
        val known = uniq.all { it.third >= 0 }
        val total = uniq.sumOf { Math.max(0L, it.third) }
        if (known && total <= Files.EAGER && uniq.size <= Files.EAGER_COUNT)
            return e.clipboardPaths(uniq.map { LocalFile(it.second, it.first.toString(), it.third, System.currentTimeMillis()) })
        val folder = e.newCopiedFolder() ?: return "Files can't be sent from here."
        if (known && folder.usableSpace < total + 64L * Engine.MB) return "Not enough room on this phone to offer ${Engine.human(total)}."
        val files = ArrayList<LocalFile>()
        for ((u, n, _) in uniq) {
            val f = File(folder, n)
            try {
                (app.contentResolver.openInputStream(u) ?: continue).use { i -> f.outputStream().use { i.copyTo(it) } }
                files.add(LocalFile(n, f.path, f.length(), f.lastModified()))
            } catch (x: Exception) { e.log("note", src = "this machine", note = "$n could not be read: ${x.message}") }
        }
        return if (files.isEmpty()) "Those couldn't be read." else e.clipboardPaths(files)
    }

    /** Files picked in Files ("Send files…"): kept open by permission, read when sent or pasted. */
    fun sendPicked(app: Context, uris: List<Uri>): String {
        val e = Bridge.engine ?: return "ClipBridge is not running."
        val opener = ContentOpener(app)
        val files = uris.map { u ->
            try { app.contentResolver.takePersistableUriPermission(u, Intent.FLAG_GRANT_READ_URI_PERMISSION) } catch (x: Exception) { }
            val (n, size) = nameAndSize(app, u)
            LocalFile(n, u.toString(), size, opener.stat(u.toString())?.second ?: 0L)
        }
        if (files.any { it.size < 0 }) return sendShared(app, uris)
        return e.clipboardPaths(dedupe(files))
    }

    /** A folder picked in Files ("Send a folder…"): everything in it, under the folder's name. */
    fun sendFolder(app: Context, tree: Uri): String {
        val e = Bridge.engine ?: return "ClipBridge is not running."
        try { app.contentResolver.takePersistableUriPermission(tree, Intent.FLAG_GRANT_READ_URI_PERMISSION) } catch (x: Exception) { }
        val rootId = DocumentsContract.getTreeDocumentId(tree)
        val files = ArrayList<LocalFile>()
        val dirs = ArrayList<String>()
        var top = "Folder"
        try {
            app.contentResolver.query(DocumentsContract.buildDocumentUriUsingTree(tree, rootId),
                arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME), null, null, null)?.use { if (it.moveToFirst()) top = it.getString(0) ?: top }
        } catch (x: Exception) { }
        top = Files.safeComponent(top.replace('/', '_'))
        dirs.add(top)
        fun walk(docId: String, rel: String, depth: Int) {
            if (depth > 64) return
            val kids = DocumentsContract.buildChildDocumentsUriUsingTree(tree, docId)
            val cols = arrayOf(DocumentsContract.Document.COLUMN_DOCUMENT_ID, DocumentsContract.Document.COLUMN_DISPLAY_NAME,
                DocumentsContract.Document.COLUMN_MIME_TYPE, DocumentsContract.Document.COLUMN_SIZE, DocumentsContract.Document.COLUMN_LAST_MODIFIED)
            val rows = ArrayList<Array<Any?>>()
            app.contentResolver.query(kids, cols, null, null, null)?.use { c ->
                while (c.moveToNext()) rows.add(arrayOf(c.getString(0), c.getString(1), c.getString(2), if (c.isNull(3)) 0L else c.getLong(3), if (c.isNull(4)) 0L else c.getLong(4)))
            }
            for (r in rows.sortedBy { (it[1] as? String ?: "").lowercase() }) {
                val name = (r[1] as? String ?: continue).replace('/', '_')
                if (name == ".DS_Store") continue
                val path = "$rel/$name"
                if (r[2] == DocumentsContract.Document.MIME_TYPE_DIR) { dirs.add(path); walk(r[0] as String, path, depth + 1) }
                else files.add(LocalFile(path, DocumentsContract.buildDocumentUriUsingTree(tree, r[0] as String).toString(), r[3] as Long, r[4] as Long))
            }
        }
        try { walk(rootId, top, 0) } catch (x: Exception) { return "That folder couldn't be read: ${x.message}" }
        return e.clipboardPaths(files, dirs)
    }

    private fun dedupe(files: List<LocalFile>): List<LocalFile> {
        val seen = HashSet<String>()
        return files.map { f ->
            var n = f.rel; var k = 2
            while (!seen.add(n.lowercase())) { n = f.rel.substringBeforeLast('.') + " ($k)" + f.rel.substringAfterLast('.', "").let { if (it.isEmpty() || it == f.rel) "" else ".$it" }; k++ }
            if (n == f.rel) f else f.copy(rel = n)
        }
    }

    // ---- keeping the phone awake while files move ---------------------------------------------------------------

    fun transferChanged(app: Context, t: com.macsboost.clipbridge.core.Transfer) {
        if (t.kind != "files" && t.kind != "offer") return
        synchronized(this) {
            if (t.state == "active") {
                val w = wake ?: (app.getSystemService(Context.POWER_SERVICE) as PowerManager)
                    .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "boostbar:clipbridge-files").also { it.setReferenceCounted(false); wake = it }
                w.acquire(15 * 60 * 1000L)        // renewed while files keep moving; let go when they stop
            } else wake?.let { if (it.isHeld) it.release() }
        }
    }
}
