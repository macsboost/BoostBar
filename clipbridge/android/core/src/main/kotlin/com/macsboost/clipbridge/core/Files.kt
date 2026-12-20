// ClipBridge for Android. Copyright 2026 Mac McAlpine and macsboost incorporated (https://macsboost.com).
// PolyForm Noncommercial License 1.0.0; see ../NOTICE.md.
package com.macsboost.clipbridge.core

import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import java.io.InputStream
import java.util.zip.CRC32
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

/** One file of a copy: its name relative to the copy ("Project/src/a.c"), size and date (ms). */
data class FileEntry(val rel: String, val size: Long, val mtime: Long)

/** A file on this machine to send: where it is (a path, or on Android a content address the app's opener reads). */
data class LocalFile(val rel: String, val path: String, val size: Long, val mtime: Long)

/** How the engine reads files it sends. A plain path by default; the Android app adds content addresses. */
interface FileOpener {
    /** (size, mtime ms) of the file now, or null if it can't be found. */
    fun stat(path: String): Pair<Long, Long>?
    fun open(path: String): InputStream?

    object Plain : FileOpener {
        override fun stat(path: String): Pair<Long, Long>? { val f = File(path); return if (f.isFile) Pair(f.length(), f.lastModified()) else null }
        override fun open(path: String): InputStream? = try { FileInputStream(path) } catch (x: IOException) { null }
    }
}

/** Copied files and folders (PROTOCOL.md sections 9, 11 and 12), as in clipbridge/linux/clipbridge/engine.py and
 *  transfer.py. */
object Files {
    const val EAGER = 8L * 1024 * 1024              // sent at once up to this in all...
    const val EAGER_COUNT = 500                      // ...and this many files
    const val BLUETOOTH = 1L * 1024 * 1024           // a copy of files over Bluetooth
    const val OFFER_MAX = 64L * 1024 * 1024 * 1024   // the most a copy sent when pasted may hold
    const val OFFER_COUNT = 20000
    const val OFFER_WINDOW = 900.0                   // an offer can be started this long after the copy (or last progress)
    const val FETCH_STALL = 30.0                     // an attempt with nothing arriving this long is started again
    const val STAGING = ".clipbridge-parts"

    /** One received path part: kept exactly, except what could step outside the folder and NUL. */
    fun safeComponent(c: String): String { val n = c.replace("\u0000", "_"); return if (n == "" || n == "." || n == "..") "_" else n }

    fun safeRel(s: String): String? {
        val parts = s.replace("\\", "/").split("/").filter { it.isNotEmpty() }
        return if (parts.isEmpty()) null else parts.joinToString("/") { safeComponent(it) }
    }

    fun manifest(files: List<FileEntry>, dirs: List<String>): ByteArray = Json.write(linkedMapOf(
        "files" to files.map { linkedMapOf("name" to it.rel, "size" to it.size, "mtime" to it.mtime) },
        "dirs" to dirs)).toByteArray(Charsets.UTF_8)

    /** (files, folders) from a manifest, names made safe; null when it names the same place twice, puts a file inside
     *  a file, or can't be read. */
    fun parseManifest(b: ByteArray): Pair<List<FileEntry>, List<String>>? = try {
        val m = Json.obj(String(b, Charsets.UTF_8))
        val seen = LinkedHashSet<String>()
        val dirs = ArrayList<String>()
        for (d in m.list("dirs")) { val p = safeRel(d.toString()); if (p != null && seen.add(p)) dirs.add(p) }
        val dset = HashSet(seen)
        val files = ArrayList<FileEntry>()
        var bad = false
        for (e in m.list("files")) {
            @Suppress("UNCHECKED_CAST") val o = e as? JObj
            if (o == null) { bad = true; break }
            val p = safeRel(o.str("name"))
            val size = o.long("size", -1)
            if (p == null || size < 0 || !seen.add(p)) { bad = true; break }
            files.add(FileEntry(p, size, o.long("mtime", 0)))
        }
        if (!bad) for (f in files) {
            val parts = f.rel.split("/")
            for (k in 1 until parts.size) { val q = parts.take(k).joinToString("/"); if (q in seen && q !in dset) bad = true }
        }
        if (bad || (files.isEmpty() && dirs.isEmpty())) null else Pair(files, dirs)
    } catch (x: Exception) { null }

    /** The names at the top of a copy, in order: what goes on the clipboard. */
    fun topLevel(files: List<FileEntry>, dirs: List<String>): List<String> {
        val out = ArrayList<String>()
        for (n in dirs + files.map { it.rel }) { val t = n.substringBefore('/'); if (t !in out) out.add(t) }
        return out
    }

    /** A bundle (section 9): "CBF1", the manifest's length (4 bytes, big-endian), the manifest, each file's bytes. */
    fun pack(files: List<LocalFile>, dirs: List<String>, opener: FileOpener): ByteArray {
        val man = manifest(files.map { FileEntry(it.rel, it.size, it.mtime) }, dirs)
        val out = ByteArrayOutputStream(8 + man.size + files.sumOf { it.size }.toInt())
        out.write("CBF1".toByteArray(Charsets.ISO_8859_1))
        out.write(byteArrayOf((man.size ushr 24).toByte(), (man.size ushr 16).toByte(), (man.size ushr 8).toByte(), man.size.toByte()))
        out.write(man)
        for (f in files) {
            val before = out.size()
            (opener.open(f.path) ?: throw IOException("${f.rel} could not be read")).use { it.copyTo(out) }
            if (out.size() - before.toLong() != f.size) throw IOException("${f.rel} changed while it was read")
        }
        return out.toByteArray()
    }

    /** Unpacks a bundle from a stream into `dest`: (top-level files and folders, what went into a .zip); null if the
     *  bundle isn't whole and valid. */
    fun unpack(input: InputStream, total: Long, dest: File): Pair<List<File>, List<String>>? {
        val head = ByteArray(8)
        if (readFully(input, head) < 8 || String(head, 0, 4, Charsets.ISO_8859_1) != "CBF1") return null
        val n = ((head[4].toInt() and 0xff) shl 24) or ((head[5].toInt() and 0xff) shl 16) or ((head[6].toInt() and 0xff) shl 8) or (head[7].toInt() and 0xff)
        if (n <= 0 || 8L + n > total) return null
        val mb = ByteArray(n)
        if (readFully(input, mb) < n) return null
        val (files, dirs) = parseManifest(mb) ?: return null
        if (8L + n + files.sumOf { it.size } != total) return null
        val pl = Placer(dest)
        for (d in dirs) pl.addDir(d)
        val buf = ByteArray(65536)
        for ((i, f) in files.withIndex()) {
            val t = pl.staging(i)
            FileOutputStream(t).use { out ->
                var left = f.size
                while (left > 0) {
                    val r = input.read(buf, 0, Math.min(buf.size.toLong(), left).toInt())
                    if (r < 0) return null
                    out.write(buf, 0, r)
                    left -= r
                }
            }
            pl.addFile(f.rel, t, f.mtime)
        }
        return Pair(pl.close(), pl.zipped.map { "${it.first} -> ${it.second.name}" })
    }

    private fun readFully(i: InputStream, b: ByteArray): Int {
        var at = 0
        while (at < b.size) { val r = i.read(b, at, b.size - at); if (r < 0) break; at += r }
        return at
    }

    /** The name of the .zip that holds something the disk refused (section 12). */
    fun zipName(name: String): String {
        var s = name.map { if (it in "<>:\"/\\|?*" || it < ' ') '_' else it }.joinToString("").trimEnd('.', ' ')
        if (s.substringBefore('.').uppercase() in setOf("CON", "PRN", "AUX", "NUL") ||
            Regex("^(COM|LPT)[1-9]$").matches(s.substringBefore('.').uppercase())) s = "_$s"
        while (s.toByteArray(Charsets.UTF_8).size > 240) s = s.dropLast(2) + "…"
        return (if (s.isEmpty()) "_" else s) + ".zip"
    }
}

/** Puts received folders and files into `dest` under their exact names. Anything the disk refuses goes into a .zip
 *  in the same place instead, with the exact name inside (no compression, UTF-8 names, ZIP64 when needed). */
class Placer(val dest: File) {
    val created = HashSet<String>()
    private val roots = HashMap<String, Pair<ZipOutputStream, File>>()
    val zipped = ArrayList<Pair<String, File>>()
    val tops = ArrayList<File>()
    private val stage = File(dest, Files.STAGING)

    init { stage.mkdirs(); if (!stage.isDirectory) throw IOException("could not make ${stage.path}") }

    fun staging(i: Int) = File(stage, "$i.part")
    private fun abs(rel: String) = File(dest, rel.replace('/', File.separatorChar))
    private fun top(f: File) { if (f !in tops) tops.add(f) }

    private fun rootOf(rel: String): String? {
        val parts = rel.split("/")
        for (k in parts.size - 1 downTo 1) { val r = parts.take(k).joinToString("/"); if (r in roots) return r }
        return null
    }

    private fun makeRoot(rel: String, mtime: Long = 0) {
        val parent = rel.substringBeforeLast('/', "")
        val name = rel.substringAfterLast('/')
        val folder = if (parent.isEmpty()) dest else abs(parent)
        val stem = Files.zipName(name).removeSuffix(".zip")
        var z = File(folder, "$stem.zip"); var n = 2
        while (z.exists()) { z = File(folder, "$stem ($n).zip"); n++ }
        val zo = try { ZipOutputStream(FileOutputStream(z)) } catch (x: IOException) {
            z = File(folder, "clipbridge-${zipped.size + 1}.zip"); ZipOutputStream(FileOutputStream(z))
        }
        zo.setMethod(ZipOutputStream.STORED)
        val e = ZipEntry("$name/").apply { method = ZipEntry.STORED; size = 0; compressedSize = 0; crc = 0; if (mtime > 0) time = mtime }
        zo.putNextEntry(e); zo.closeEntry()
        roots[rel] = Pair(zo, z)
        zipped.add(Pair(rel, z))
        if (parent.isEmpty()) top(z)
    }

    private fun ensureDir(rel: String): Boolean {
        if (rel.isEmpty() || rel in created) return true
        val parent = rel.substringBeforeLast('/', "")
        if (!ensureDir(parent)) return false
        val f = abs(rel)
        if (f.isDirectory && f.name == rel.substringAfterLast('/')) { created.add(rel); return true }
        if (!f.exists() && f.mkdir() && f.name == rel.substringAfterLast('/')) {
            created.add(rel); if (parent.isEmpty()) top(f); return true
        }
        return false
    }

    fun addDir(rel: String) {
        if (rel in roots || rel in created) return
        if (rootOf(rel) != null || !ensureDir(rel)) addToZip(rel, null, 0)
    }

    fun addFile(rel: String, tmp: File, mtime: Long) {
        val parent = rel.substringBeforeLast('/', "")
        if (rootOf(rel) == null && (parent.isEmpty() || ensureDir(parent))) {
            val f = abs(rel)
            if (!f.exists() && tmp.renameTo(f) && f.name == rel.substringAfterLast('/')) {
                if (mtime > 0) f.setLastModified(mtime)
                created.add(rel)
                if (parent.isEmpty()) top(f)
                return
            }
            if (!tmp.exists() && f.exists()) { tmp.delete(); return }
        }
        addToZip(rel, tmp, mtime)
    }

    private fun addToZip(rel: String, tmp: File?, mtime: Long) {
        var root = rootOf(rel)
        if (root == null) {
            // The highest part the disk refused: a folder holding it, or the file itself, becomes the zip.
            val parts = rel.split("/")
            var r = rel
            for (k in 1..parts.size) { val q = parts.take(k).joinToString("/"); if (q !in created) { r = q; break } }
            if (r == rel && tmp != null) {
                val parent = rel.substringBeforeLast('/', "")
                val folder = if (parent.isEmpty()) dest else abs(parent)
                val stem = Files.zipName(rel.substringAfterLast('/')).removeSuffix(".zip")
                var z = File(folder, "$stem.zip"); var n = 2
                while (z.exists()) { z = File(folder, "$stem ($n).zip"); n++ }
                ZipOutputStream(FileOutputStream(z)).use { zo -> zo.setMethod(ZipOutputStream.STORED); putFile(zo, rel.substringAfterLast('/'), tmp, mtime) }
                tmp.delete()
                zipped.add(Pair(rel, z))
                if (parent.isEmpty()) top(z)
                return
            }
            makeRoot(r, mtime)
            root = r
            if (tmp == null && r == rel) return
        }
        val (zo, _) = roots[root]!!
        val inner = root.substringAfterLast('/') + rel.removePrefix(root)
        if (tmp == null) {
            val e = ZipEntry("$inner/").apply { method = ZipEntry.STORED; size = 0; compressedSize = 0; crc = 0 }
            zo.putNextEntry(e); zo.closeEntry()
        } else { putFile(zo, inner, tmp, mtime); tmp.delete() }
    }

    private fun putFile(zo: ZipOutputStream, name: String, f: File, mtime: Long) {
        val crc = CRC32()
        val buf = ByteArray(65536)
        FileInputStream(f).use { while (true) { val n = it.read(buf); if (n < 0) break; crc.update(buf, 0, n) } }
        val e = ZipEntry(name).apply { method = ZipEntry.STORED; size = f.length(); compressedSize = f.length(); this.crc = crc.value; if (mtime > 0) time = mtime }
        zo.putNextEntry(e)
        FileInputStream(f).use { it.copyTo(zo) }
        zo.closeEntry()
    }

    /** Closes any zips (and the staging folder, unless parts in it are kept to resume): what ended up at the top of
     *  `dest`. */
    fun close(keepParts: Boolean = false): List<File> {
        for ((zo, _) in roots.values) try { zo.close() } catch (x: IOException) { }
        roots.clear()
        if (!keepParts) stage.deleteRecursively()
        return tops.toList()
    }
}
