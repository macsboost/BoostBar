// ClipBridge for Android. Copyright 2026 Mac McAlpine and macsboost incorporated (https://macsboost.com).
// PolyForm Noncommercial License 1.0.0; see ../NOTICE.md.
package com.macsboost.clipbridge.core

import java.io.File
import kotlin.concurrent.thread

/** The core on a computer, for the build:
 *    selftest <vectors/v1.json>       every test vector, then pairing and syncing in this process
 *    node <state dir> <name> [port] [v6only]   one member on the loopback network (v6only: on ::1 alone, as on an
 *                                     IPv6-only network), driven by lines on standard input and
 *                                     answering with one JSON line per event (used by interop/interop.py, which
 *                                     runs it against the Python reference) */
object Cli {
    @JvmStatic
    fun main(args: Array<String>) {
        when (args.getOrNull(0)) {
            "selftest" -> {
                val r = SelfTest.run(File(args[1]).readText())
                println(r)
                System.exit(if (r.ok) 0 else 1)
            }
            "node" -> node(File(args[1]), args[2], args.getOrNull(3)?.toInt() ?: Lan.PORT, args.getOrNull(4) != "v6only")
            else -> { System.err.println("usage: selftest <v1.json> | node <dir> <name> [port]"); System.exit(2) }
        }
    }

    private fun say(vararg kv: Pair<String, Any?>) = synchronized(System.out) { println(Json.write(linkedMapOf(*kv))); System.out.flush() }

    private fun node(dir: File, name: String, port: Int, ipv4: Boolean = true) {
        var pending: ((Boolean) -> Unit)? = null
        var lastOffer: Pair<JObj, ByteArray>? = null
        fun described(tops: List<File>): List<Map<String, Any?>> = tops.flatMap { t ->
            t.walkTopDown().filter { it.isFile }.map { f ->
                linkedMapOf("name" to f.relativeTo(t.parentFile).path.replace(File.separatorChar, '/'), "size" to f.length(),
                    "sha256" to C.hex(C.sha256(f.readBytes())))
            }.toList()
        }
        val clip = object : Clip {
            override fun writeFiles(tops: List<File>, dir: File, from: String) =
                say("ev" to "clip", "kind" to "files", "tops" to tops.map { it.name }, "files" to described(tops), "from" to from)
            override fun writeOffer(meta: JObj, files: List<FileEntry>, dirs: List<String>, from: String) {
                lastOffer = Pair(meta, Files.manifest(files, dirs))
                say("ev" to "clip", "kind" to "offer", "count" to files.size, "total" to files.sumOf { it.size }, "from" to from)
            }
            override fun writeText(text: String, html: String?, from: String) = say("ev" to "clip", "kind" to "text", "text" to text, "html" to html, "from" to from)
            override fun writeImage(data: ByteArray, mime: String, from: String) =
                say("ev" to "clip", "kind" to "image", "mime" to mime, "size" to data.size, "sha256" to C.hex(C.sha256(data)), "from" to from, "file" to false)
            override fun writeImageFile(file: File, mime: String, from: String) {
                val d = java.security.MessageDigest.getInstance("SHA-256")
                file.inputStream().use { i -> val b = ByteArray(65536); while (true) { val n = i.read(b); if (n < 0) break; d.update(b, 0, n) } }
                say("ev" to "clip", "kind" to "image", "mime" to mime, "size" to file.length(), "sha256" to C.hex(d.digest()), "from" to from, "file" to true)
                file.delete()
            }
        }
        val ui = object : Ui {
            override fun joinRequest(peer: JObj, sas: String, respond: (Boolean) -> Unit) {
                pending = respond
                say("ev" to "join_request", "sas" to sas, "name" to peer.str("name"))
            }
            override fun removedFromGroup() = say("ev" to "removed")
            override fun log(line: Map<String, Any?>) = say("ev" to "log", "line" to line)
        }
        val e = Engine(Store(FileStorage(File(dir, "$name.json")), name, "android"), clip, ui, File(dir, "$name-incoming"),
            filesDir = File(dir, "$name-files"))
        val lan = Lan(e, port, loopbackOnly = true, ipv4 = ipv4)
        say("ev" to "ready", "id" to e.myId, "tcp" to lan.tcpPort)
        while (true) {
            val line = readLine() ?: break
            val a = line.trim().split(" ")
            try {
                when (a[0]) {
                    "invite" -> say("ev" to "code", "code" to e.startInvite())
                    "approve" -> pending?.invoke(a.getOrNull(1) != "no")
                    "join-at" -> thread {       // join-at <code> <ip> <port>: an invitation at a known address
                        val pipe = lan.dial(a[2], a[3].toInt())
                        val r = if (pipe == null) "not found" else if (e.joinWithPipe(pipe, C.inviteKey(a[1])) { sas, peer ->
                            say("ev" to "sas", "sas" to sas, "name" to peer.str("name")) }) "ok" else "failed"
                        say("ev" to "joined", "result" to r)
                    }
                    "connect" -> { lan.connect(a[1], a[2].toInt()); say("ev" to "connecting") }
                    "sessions" -> say("ev" to "sessions", "peers" to e.members().filter { e.hasSession(it.str("id"), "network") }.map { it.str("name") },
                        "ips" to e.members().mapNotNull { e.sessionFor(it.str("id"), "network")?.pipe?.peerIp })
                    "join" -> thread { say("ev" to "joined", "result" to e.join(a[1], 8.0) { sas, peer -> say("ev" to "sas", "sas" to sas, "name" to peer.str("name")) }) }
                    "text" -> say("ev" to "said", "said" to e.clipboardText(String(C.unb64(a[1]), Charsets.UTF_8)))
                    "image" -> {
                        val data = ByteArray(a[2].toInt()) { (it * 131 + it / 251).toByte() }
                        say("ev" to "said", "said" to e.clipboardImage(data, a[1], 640, 480), "sha256" to C.hex(C.sha256(data)))
                    }
                    // files <path>...: send these files and folders, as the share sheet does
                    "files" -> {
                        val files = ArrayList<LocalFile>(); val dirs = ArrayList<String>()
                        for (p in a.drop(1)) {
                            val top = File(p)
                            if (top.isDirectory) {
                                for (f in top.walkTopDown().sortedBy { it.path }) {
                                    val rel = top.name + (if (f == top) "" else "/" + f.relativeTo(top).path.replace(File.separatorChar, '/'))
                                    if (f.isDirectory) dirs.add(rel) else files.add(LocalFile(rel, f.path, f.length(), f.lastModified()))
                                }
                            } else files.add(LocalFile(top.name, top.path, top.length(), top.lastModified()))
                        }
                        say("ev" to "said", "said" to e.clipboardPaths(files, dirs))
                    }
                    // fetch: fetch the files last offered for pasting, as a paste here does
                    "fetch" -> thread {
                        val o = lastOffer
                        if (o == null) say("ev" to "fetched", "note" to "nothing offered")
                        else {
                            val dest = File(dir, "$name-fetched-" + System.nanoTime())
                            val (tops, why) = e.fetchOffer(o.first, o.second, dest)
                            say("ev" to "fetched", "tops" to tops?.map { it.name }, "files" to (tops?.let { described(it) } ?: emptyList<Any>()), "note" to why)
                        }
                    }
                    "limit" -> { if (a[1] == "send") e.setSendLimitMb(a[2].toLong()) else e.setReceiveLimitMb(a[2].toLong()); say("ev" to "limit", "send" to e.sendLimitMb(), "receive" to e.receiveLimitMb()) }
                    "status" -> say("ev" to "status", "members" to e.members().map { it.str("name") }, "linked" to e.linkedCount(),
                        "group" to e.group?.str("id"), "ready" to e.holdReady().size, "tries" to e.hold?.tries)
                    "remove" -> e.removeMember(e.members().first { it.str("name") == a[1] }.str("id"))
                    "hold-open" -> { e.openHold(); say("ev" to "hold", "open" to true) }
                    "hold-close" -> { e.closeHold(); say("ev" to "hold", "open" to false) }
                    // hold-release <key>[+<key>] <ms> [no]: one key asks for the number; "no" says it doesn't match
                    "hold-release" -> e.holdRelease(a[1].split("+").map { it.toInt(16) }, a[2].toLong(),
                        ask = { peer, number, respond -> say("ev" to "hold_number", "sas" to number, "peer" to peer.str("name")); respond(a.getOrNull(3) != "no") }) { r, note -> say("ev" to "hold_result", "result" to r, "note" to note) }
                    "quit" -> break
                }
            } catch (x: Exception) {
                say("ev" to "error", "error" to x.toString())
            }
        }
        e.close()
        System.exit(0)
    }
}
