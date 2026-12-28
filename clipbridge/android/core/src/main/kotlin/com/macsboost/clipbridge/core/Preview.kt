// ClipBridge for Android. Copyright 2026 Mac McAlpine and macsboost incorporated (https://macsboost.com).
// PolyForm Noncommercial License 1.0.0; see ../NOTICE.md.
package com.macsboost.clipbridge.core

import java.net.URI
import java.text.DateFormat
import java.text.NumberFormat
import java.util.Date
import java.util.Locale

/** What the ClipBridge page says about a copy from another machine: the beginning of a text, or facts about files. The
 *  same as on the desktops and the iPhone (Preview.swift, Preview.cs, preview.py). Kept in memory only. */
object Preview {
    const val MILLIS = 120_000L                  // how long after it arrived a copy is shown

    private fun num(n: Int) = NumberFormat.getIntegerInstance(Locale.US).format(n)
    fun some(n: Int, one: String, many: String) = num(n) + " " + if (n == 1) one else many

    /** "1.4 GB", "3.2 MB", "640 KB", "12 bytes". */
    fun size(n: Long): String = when {
        n < 1024 -> "$n ${if (n == 1L) "byte" else "bytes"}"
        n < 10240 -> String.format(Locale.US, "%.1f KB", n / 1024.0)
        n < 1024 * 1024 -> String.format(Locale.US, "%.0f KB", n / 1024.0)
        n < 1024L * 1024 * 1024 -> String.format(Locale.US, "%.1f MB", n / 1048576.0)
        else -> String.format(Locale.US, "%.1f GB", n / 1073741824.0)
    }

    private val kinds = HashMap<String, Pair<String, String>>().apply {
        fun add(endings: String, one: String, many: String) { for (e in endings.split(' ')) put(e, Pair(one, many)) }
        add("jpg jpeg png heic heif gif webp tif tiff bmp dng avif", "photo", "photos")
        add("mov mp4 m4v avi mkv webm", "video", "videos")
        add("pdf", "PDF", "PDFs")
        add("mp3 m4a wav aac flac aif aiff ogg", "audio file", "audio files")
        add("doc docx pages rtf txt md odt", "document", "documents")
        add("xls xlsx csv numbers ods", "spreadsheet", "spreadsheets")
        add("ppt pptx key odp", "presentation", "presentations")
        add("zip 7z rar gz tar dmg iso", "archive", "archives")
    }

    fun ending(name: String): String {
        val last = name.substringAfterLast('/')
        val dot = last.lastIndexOf('.')
        return if (dot <= 0) "" else last.substring(dot + 1).lowercase(Locale.ROOT)
    }
    fun kind(name: String): Pair<String, String>? = kinds[ending(name)]
    fun isPicture(name: String) = kind(name)?.first == "photo"
    fun kindName(name: String): String {
        val e = ending(name).uppercase(Locale.ROOT)
        val k = kind(name) ?: return if (e.isEmpty()) "file" else "$e file"
        return if (k.first == "PDF") "PDF" else "$e ${k.first}"
    }

    class Text(s: String) {
        val head: String; val chars: Int; val lines: Int
        val site: String?; val rest: String              // a link: its site name, and the rest of the address
        init {
            val t = s.replace("\r\n", "\n").replace('\r', '\n')
            chars = t.codePointCount(0, t.length)
            val trimmed = t.trim('\n')
            lines = if (trimmed.isEmpty()) 0 else trimmed.count { it == '\n' } + 1
            head = trimmed.take(1500).split('\n').take(30).joinToString("\n").replace("\t", "    ")
            val one = t.trim()
            val host = if (one.length < 4000 && one.none { it.isWhitespace() } && (one.startsWith("http://", true) || one.startsWith("https://", true)))
                try { URI(one).host } catch (x: Exception) { null } else null
            site = host?.removePrefix("www.")
            rest = if (host == null) "" else one.substringAfter(host, "").let { if (it == "/") "" else it }
        }
        val count get() = some(chars, "character", "characters") + if (lines > 1) ", ${num(lines)} lines" else ""
    }

    class Row(val name: String, var size: Long, var folder: Boolean)

    class Files(files: List<FileEntry>, dirs: List<String>) {
        val rows: List<Row>; val more: Int               // the five biggest, and how many are not shown
        val count = files.size; val folders: Int; val size = files.sumOf { it.size }
        val title: String; val line: String
        val pictures = files.count { isPicture(it.rel) }
        val firstPicture = files.indexOfFirst { isPicture(it.rel) }
        init {
            val by = LinkedHashMap<String, Row>()
            fun top(p: String) = by.getOrPut(p.substringBefore('/')) { Row(p.substringBefore('/'), 0, false) }
            for (d in dirs) top(d).folder = true
            for (f in files) top(f.rel).let { it.size += f.size; if ('/' in f.rel) it.folder = true }
            val all = by.values.sortedByDescending { it.size }
            rows = all.take(5); more = Math.max(0, all.size - 5); folders = all.count { it.folder }
            val n = some(count, "file", "files")
            if (all.size == 1) {
                title = all[0].name
                line = if (all[0].folder) "$n, ${size(size)}" + kindsLine(files) else {
                    val m = files[0].mtime
                    kindName(title) + ", " + size(size) + if (m > 0) ", changed " + DateFormat.getDateInstance(DateFormat.MEDIUM).format(Date(m)) else ""
                }
            } else {
                title = n + (if (folders > 0) ", " + some(folders, "folder", "folders") else "") + ", " + size(size)
                line = ""
            }
        }

        private fun kindsLine(files: List<FileEntry>): String {
            val k = files.mapNotNull { kind(it.rel) }.groupingBy { it }.eachCount().entries.sortedWith(compareBy({ -it.value }, { it.key.first }))
            val other = files.count { kind(it.rel) == null } + k.drop(3).sumOf { it.value }
            val out = k.take(3).map { some(it.value, it.key.first, it.key.second) }
            return if (out.isEmpty()) "" else "\n" + (out + if (other > 0) listOf("${num(other)} other") else emptyList()).joinToString(", ")
        }

        /** "1 of 6 images, 2 other files", when the first picture is shown. */
        val pictureTag: String? get() {
            if (pictures == 0 || count < 2) return null
            val others = count - pictures
            return (if (pictures == 1) "1 image" else "1 of ${num(pictures)} images") + if (others > 0) ", " + some(others, "other file", "other files") else ""
        }
    }

    fun tag(from: String) = "ClipBridge \u00b7 " + from.ifEmpty { "another machine" }

    /** The useful line under files. `free` null: not known. */
    fun status(here: Boolean, size: Long, who: String, linked: Boolean, rate: Double, free: Long?): String {
        if (here) return "Ready to paste"
        if (!linked) return who.ifEmpty { "The other machine" } + " isn't connected"
        if (free != null && free < size + 64L * 1048576) return "Not enough room on this phone: needs ${size(size)}"
        if (rate <= 0) return "Sent when you paste"
        val s = Math.max(1.0, size / rate)
        return "Sent when you paste, about " + when { s < 90 -> "${Math.round(s)} s"; s < 5400 -> "${Math.round(s / 60)} min"; else -> "${Math.round(s / 3600)} h" }
    }
}
