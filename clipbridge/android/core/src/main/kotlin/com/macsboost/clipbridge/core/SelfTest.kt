// ClipBridge for Android. Copyright 2026 Mac McAlpine and macsboost incorporated (https://macsboost.com).
// PolyForm Noncommercial License 1.0.0; see ../NOTICE.md.
package com.macsboost.clipbridge.core

import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread

/** The self-test: every entry of vectors/v1.json, then pairing and syncing between engines in this process, joined by
 *  pipes in memory (no network, so it runs the same on a build machine and on a phone). */
object SelfTest {
    class Report(val lines: List<String>, val ok: Boolean) {
        override fun toString() = lines.joinToString("\n")
    }

    private class MemPipe : Pipe() {
        override val kind = "network"
        lateinit var other: MemPipe
        private val q = LinkedBlockingQueue<ByteArray>()
        @Volatile private var closed = false
        override fun send(b: ByteArray) { if (closed || other.closed) throw PipeClosed("closed"); other.q.put(b) }
        override fun recv(timeout: Double?): ByteArray {
            val f = if (timeout == null) q.take() else q.poll((timeout * 1000).toLong(), TimeUnit.MILLISECONDS) ?: throw PipeClosed("timeout")
            if (f.isEmpty() && closed) throw PipeClosed("closed")
            return f
        }
        override fun close() {
            if (closed) return
            closed = true
            q.put(ByteArray(0))
            if (!other.closed) { other.closed = true; other.q.put(ByteArray(0)) }
        }
    }

    private class MemStorage : Storage {
        var text: String? = null
        override fun load() = text
        override fun save(text: String) { this.text = text }
    }

    private class Node(name: String) : Clip, Ui {
        val writes = ArrayList<Any>()                     // text, or (mime, bytes)
        @Volatile var sas: String? = null
        @Volatile var approve = true
        @Volatile var removed = false
        val dir = java.io.File(System.getProperty("java.io.tmpdir"), "cb-selftest-$name-${System.nanoTime()}")
        val engine = Engine(Store(MemStorage(), name, "android"), this, this, filesDir = dir)
        override fun writeText(text: String, html: String?, from: String) { synchronized(writes) { writes.add(text) } }
        override fun writeFiles(tops: List<java.io.File>, dir: java.io.File, from: String) { synchronized(writes) { writes.add(Pair("files", tops)) } }
        override fun writeOffer(meta: JObj, files: List<FileEntry>, dirs: List<String>, from: String) {
            synchronized(writes) { writes.add(Triple("offer", meta, Files.manifest(files, dirs))) }
        }
        override fun writeImage(data: ByteArray, mime: String, from: String) { synchronized(writes) { writes.add(Pair(mime, data)) } }
        override fun joinRequest(peer: JObj, sas: String, respond: (Boolean) -> Unit) { this.sas = sas; respond(approve) }
        override fun removedFromGroup() { removed = true }
        fun last() = synchronized(writes) { writes.lastOrNull() }
        fun count() = synchronized(writes) { writes.size }
        fun whats() = engine.logText().map { it["what"] }

        /** A transport that reaches one other node in memory. */
        fun reach(to: Node) = object : Transport {
            override val kind = "network"
            override fun groupChanged() {}
            override fun inviteChanged() {}
            override fun close() {}
            override fun connect(ip: String, port: Int) {}
            override fun findInvite(ikey: ByteArray, timeout: Double): Pipe? = if (to.engine.inviteOpen() != null) dial("", 0) else null
            override fun dial(ip: String, port: Int): Pipe? {
                val a = MemPipe(); val b = MemPipe()
                a.other = b; b.other = a
                thread(isDaemon = true) { to.engine.handlePipe(b, false) }
                return a
            }
        }.also { engine.transports.add(it) }

        private val links = ArrayList<MemPipe>()

        fun link(to: Node) {
            val a = MemPipe(); val b = MemPipe()
            a.other = b; b.other = a
            synchronized(links) { links.add(a) }
            thread(isDaemon = true) { to.engine.handlePipe(b, false) }
            thread(isDaemon = true) { engine.handlePipe(a, true) }
        }

        /** Every link this node made goes, at both ends. */
        fun unlink() { synchronized(links) { for (l in links) l.close(); links.clear() } }
    }

    /** A Bluetooth link in memory: a central's link wired to a peripheral's port, in pieces for this MTU. `replies`
     *  counts the pieces written with a reply asked for; piece number `drop` (counting from 1) is lost on the way. */
    private fun bleWire(mtu: Int, opened: (QueuePipe) -> Unit, replies: IntArray? = null, drop: Int = -1): BleCentralLink {
        lateinit var link: BleCentralLink
        var n = 0
        val port = BlePeripheralPort({ piece -> link.got(piece) }, { mtu }, opened)
        link = BleCentralLink({ piece, reply ->
            n += 1
            if (reply && replies != null) replies[0] += 1
            if (n != drop) port.written(piece)
        }, { mtu })
        return link
    }

    /** Bluetooth in memory between two nodes: each answers to the service ids its engine wants, as the app's
     *  transport does on the radio (the pairing screen's or the pair's id, an invitation's, the group's). */
    private class FakeBle(val node: Node) : Transport {
        override val kind = "bluetooth"
        lateinit var other: FakeBle
        @Volatile var waiter: Pair<String, LinkedBlockingQueue<Pipe>>? = null
        override fun groupChanged() {}
        override fun inviteChanged() {}
        override fun close() {}
        override fun connect(ip: String, port: Int) {}
        override fun dial(ip: String, port: Int): Pipe? = null
        override fun findInvite(ikey: ByteArray, timeout: Double): Pipe? = findHold(C.inviteBleUuid(ikey), timeout)

        private fun answers(uuid: String): Boolean {
            val e = node.engine
            return uuid == e.holdBleUuid() || uuid == waiter?.first || uuid == e.inviteOpen()?.let { C.inviteBleUuid(it.key) } ||
                uuid == e.groupSecret()?.let { C.groupBleUuid(it) }
        }

        /** Connects as a central to the other machine's service, if it has one for this id. */
        fun central(uuid: String): Pipe? {
            if (!other.answers(uuid)) return null
            val link = bleWire(185, { p -> other.accepted(uuid, p) })
            link.knock()
            return link.pipe
        }

        fun accepted(uuid: String, p: QueuePipe) {
            val w = waiter
            if (w != null && w.first == uuid) w.second.put(p) else thread(isDaemon = true) { node.engine.handlePipe(p, false) }
        }

        override fun findHold(uuid: String, timeout: Double): Pipe? {
            val q = LinkedBlockingQueue<Pipe>()
            waiter = Pair(uuid, q)
            try {
                val end = System.nanoTime() + (timeout * 1e9).toLong()
                while (System.nanoTime() < end) {
                    central(uuid)?.let { return it }                          // the other machine advertises the id
                    q.poll(50, TimeUnit.MILLISECONDS)?.let { return it }      // or it connected to this one
                }
                return null
            } finally { waiter = null }
        }

        /** A member link over Bluetooth, this side the central. */
        fun link(): Boolean {
            val u = node.engine.groupSecret()?.let { C.groupBleUuid(it) } ?: return false
            val p = central(u) ?: return false
            thread(isDaemon = true) { node.engine.handlePipe(p, true) }
            return true
        }
    }

    private fun wait(secs: Double = 8.0, cond: () -> Boolean): Boolean {
        val end = System.nanoTime() + (secs * 1e9).toLong()
        while (System.nanoTime() < end) { if (cond()) return true; Thread.sleep(20) }
        return cond()
    }

    fun run(vectorsJson: String): Report {
        val lines = ArrayList<String>()
        var ok = true
        fun check(name: String, pass: Boolean) { lines.add((if (pass) "PASS " else "FAIL ") + name); if (!pass) ok = false }
        fun step(name: String, f: () -> Boolean) = check(name, try { f() } catch (x: Throwable) { lines.add("  $name: $x"); false })

        val v = Vectors.check(vectorsJson)
        lines.add(v.toString())
        if (!v.ok) ok = false

        step("the words for a copy that didn't go across, and for who is away") {
            fun nd(dir: String, vararg p: Pair<String, String>) =
                Engine.NotDelivered(dir, "x", "text", 6_500_000, 0.0, p.map { Engine.NotDelivered.Peer(it.first, it.first, it.second) })
            Words.notDelivered(nd("out", "Shop PC" to "too big for bluetooth")) == "Didn't reach Shop PC: 6.2 MB is too big for Bluetooth. Put both on the same network." &&
                Words.notDelivered(nd("out", "Shop PC" to "gone")) == "Didn't reach Shop PC: it isn't connected now. It gets the copy if it is back within 2 minutes." &&
                Words.notDelivered(nd("out", "Shop PC" to "failed", "Den Mac" to "failed")) == "Didn't reach Shop PC, Den Mac: the transfer broke off. Copy it again." &&
                Words.notDelivered(nd("in", "Shop PC" to "broke off")) == "A copy from Shop PC broke off before it arrived. Copy it again there." &&
                Words.notDelivered(null) == "" &&
                Words.linked(listOf("A", "B", "Shop PC"), listOf(true, true, false)) == "On \u00b7 2 of 3 linked \u00b7 Shop PC away" &&
                Words.linked(listOf("A", "B", "C", "D"), listOf(true, false, false, false)) == "On \u00b7 1 of 4 linked \u00b7 B and 2 more away" &&
                Words.linked(listOf("A"), listOf(true)) == "On \u00b7 1 of 1 linked" &&
                Words.older("Office PC", 379.0) == "Copied 6 min ago on Office PC" && Words.older("Den Mac", 125.0) == "Copied 2 min ago on Den Mac" &&
                Words.older("Den Mac", 12.0) == "Copied 1 min ago on Den Mac"
        }
        step("copy preview: facts about files, a link, and the time a paste takes") {
            val f = Preview.Files(listOf(FileEntry("a/1.jpg", 10, 0), FileEntry("a/2.jpg", 10, 0), FileEntry("b.pdf", 3000000, 0)), listOf("a"))
            val r = Preview.Files((0 until 142).map { FileEntry("Race day/p$it.jpg", 1, 0) } + FileEntry("Race day/v.mov", 5, 0) + FileEntry("Race day/x", 1, 0), listOf("Race day"))
            val t = Preview.Text("https://www.macsboost.com/a?b=1\n")
            f.title == "3 files, 1 folder, 2.9 MB" && f.pictures == 2 && f.rows[0].name == "b.pdf" && f.pictureTag == "1 of 2 images, 1 other file" &&
                r.title == "Race day" && r.line == "144 files, 148 bytes\n142 photos, 1 video, 1 other" &&
                t.site == "macsboost.com" && t.rest == "/a?b=1" && Preview.Text("a\r\nb").count == "3 characters, 2 lines" &&
                Preview.status(false, 40L shl 20, "Office PC", true, 1048576.0, null) == "Sent when you paste, about 40 s" &&
                Preview.status(false, 1, "Office PC", false, 0.0, null) == "Office PC isn't connected"
        }

        // The hold tracker (spec/PAIRING.md 1.4)
        step("hold tracker: two keys down to the first one up") {
            val t = Hold.Tracker()
            t.keyDown(0x21, 1000); t.keyDown(0x21, 1100); t.keyDown(0x24, 1200)
            val got = t.keyUp(0x24, 3340)
            got != null && got.first == listOf(0x21, 0x24) && got.second == 2140L && t.keyUp(0x21, 3400) == null
        }
        step("hold tracker: one key, down to up; a second key within it makes it a two-key hold") {
            val t = Hold.Tracker()
            t.keyDown(0x06, 1000); t.keyDown(0x06, 1100)
            val one = t.keyUp(0x06, 2500)
            t.keyDown(0x06, 3000)
            one?.first == listOf(0x06) && one.second == 1500L && t.keyUp(0x06, 4000)?.second == 1000L
        }
        step("hold candidates: one key and two keys never share a secret") {
            val x = Hold.candidates(listOf(0x06), 1500).map { String(it) }
            Hold.candidates(listOf(0x06, 0x07), 1500).none { String(it) in x }
        }
        step("hold tracker: a third key spoils the hold until every key is up") {
            val t = Hold.Tracker()
            t.keyDown(0x21, 0); t.keyDown(0x24, 10); t.keyDown(0x1E, 500)
            val a = t.keyUp(0x1E, 600); val b = t.keyUp(0x24, 2000); val c = t.keyUp(0x21, 2010)
            t.keyDown(0x21, 3000); t.keyDown(0x24, 3000)
            a == null && b == null && c == null && t.keyUp(0x21, 4000)?.second == 1000L
        }
        step("hold candidates: two holds under 300 ms apart share a secret") {
            (500L..4000L step 37).all { ms -> (0L..299L step 23).all { d ->
                val x = Hold.candidates(listOf(0x21, 0x24), ms).map { String(it) }
                val y = Hold.candidates(listOf(0x24, 0x21), ms + d).map { String(it) }
                x.any { it in y }
            } }
        }
        step("an address with 5 failed connections is refused for the 10 minutes after the fifth, then needs 5 new ones") {
            val r = Refusals(5, 600.0); val ip = "192.168.1.67"
            val four = (0 until 4).map { r.failed(ip, 1000.0 + it * 30) }
            val fifth = r.failed(ip, 1120.0)
            four.none { it } && fifth && r.blocked(ip, 1121.0) && !r.blocked("192.168.1.68", 1121.0) &&
                r.blocked(ip, 1719.0) &&                                  // the old rule let it in from 1600 on
                !r.blocked(ip, 1721.0) && !r.failed(ip, 1722.0) && !r.blocked(ip, 1723.0) &&
                (1..3).none { r.failed(ip, 1722.0 + it * 30) } && r.failed(ip, 1842.0) && r.blocked(ip, 1843.0)
        }
        step("a Bluetooth device not known to be a member is left alone for 10 minutes after 3 tries with no link") {
            val n = Node("lonely")
            try {
                val waits = (0 until 3).map { n.engine.bleDialDone("AA:BB:CC:DD:EE:01", null, Session.now() - 15); n.engine.bleWaitFor("AA:BB:CC:DD:EE:01") }
                waits[0] < 5 && waits[1] < 5 && waits[2] > 590 && waits[2] <= 600 &&
                    n.engine.logText().any { (it["note"] as? String)?.contains("leaving it alone for 10 minutes") == true }
            } finally { n.engine.close() }
        }
        step("a files bundle of one PNG, JPEG or GIF reads as that picture; two files, or one that is not a picture, do not") {
            fun bundle(files: List<Pair<String, ByteArray>>): ByteArray {
                val man = "{\"files\":[" + files.joinToString(",") { "{\"name\":\"${it.first}\",\"size\":${it.second.size},\"mtime\":1}" } + "],\"dirs\":[]}"
                val m = man.toByteArray()
                return "CBF1".toByteArray() + C.u32be(m.size) + m + files.fold(ByteArray(0)) { a, f -> a + f.second }
            }
            val png = byteArrayOf(0x89.toByte(), 'P'.code.toByte(), 'N'.code.toByte(), 'G'.code.toByte(), 13, 10, 26, 10) + ByteArray(100) { it.toByte() }
            val jpg = byteArrayOf(0xFF.toByte(), 0xD8.toByte(), 0xFF.toByte(), 0xE0.toByte()) + ByteArray(50)
            val a = Engine.singlePicture(bundle(listOf("Screenshot 2026-12-20.png" to png)))
            val b = Engine.singlePicture(bundle(listOf("photo.jpg" to jpg)))
            a?.first == "image/png" && a.second.contentEquals(png) && b?.first == "image/jpeg" &&
                Engine.singlePicture(bundle(listOf("a.png" to png, "b.png" to png))) == null &&
                Engine.singlePicture(bundle(listOf("notes.txt" to "hello".toByteArray()))) == null &&
                Engine.singlePicture(bundle(listOf("a.png" to png)).copyOf(60)) == null
        }
        step("IPv6: where entries [addr]:port read back; link-local, loopback and 464XLAT stand-ins are refused") {
            Lan.parseHostPort("[2001:db8::20]:47866") == Pair("2001:db8::20", 47866) &&
                Lan.parseHostPort("[fd00::5]:47870") == Pair("fd00::5", 47870) &&
                Lan.parseHostPort("10.0.0.7:47866") == Pair("10.0.0.7", 47866) &&
                Lan.parseHostPort("[fe80::1]:47866") == null && Lan.parseHostPort("[::1]:47866") == null &&
                Lan.parseHostPort("192.0.0.4:47866") == null && Lan.parseHostPort("[2001:db8::20]47866") == null &&
                Lan.parseHostPort("[nonsense]:1") == null &&
                Lan.norm("::ffff:192.168.1.5") == "192.168.1.5" && Lan.bare("fe80::1%wlan0") == "fe80::1" &&
                Lan.hostPort("2001:db8::5", 1) == "[2001:db8::5]:1" && Lan.isXlat("192.0.0.2") && !Lan.isXlat("192.0.10.2")
        }
        step("formatted text bundle (CBR1) unpacks to its text and HTML") {
            val text = "héllo wörld".toByteArray(); val html = "<b>héllo</b> wörld".toByteArray(); val rtf = "{\\rtf1 x}".toByteArray()
            val man = "{\"parts\":[{\"type\":\"text/plain\",\"size\":${text.size}},{\"type\":\"text/html\",\"size\":${html.size}},{\"type\":\"text/rtf\",\"size\":${rtf.size}}]}".toByteArray()
            val u = Engine.unpackRich("CBR1".toByteArray() + C.u32be(man.size) + man + text + html + rtf)
            u != null && u.first == "héllo wörld" && u.second == "<b>héllo</b> wörld" && Engine.unpackRich("CBR1".toByteArray() + C.u32be(man.size) + man + text) == null
        }

        // Bluetooth framing (PROTOCOL.md section 3), a central's link wired to a peripheral's port in memory
        step("Bluetooth framing: frames of every size cross both ways in numbered pieces, a reply asked for on every 32nd") {
            var per: QueuePipe? = null
            val replies = IntArray(1)
            val link = bleWire(23, { per = it }, replies)
            link.knock()
            val frames = listOf(1, 14, 15, 16, 19, 20, 500, 5000).map { n -> ByteArray(n) { (it * 7 + n).toByte() } }
            for (f in frames) link.pipe.send(f)
            val p = per!!
            val there = frames.all { p.recv(2.0).contentEquals(it) }
            for (f in frames) p.send(f)
            val back = frames.all { link.pipe.recv(2.0).contentEquals(it) }
            var pieces = 1                                                   // the knock
            for (f in frames) pieces += (f.size + 4 + 18) / 19               // 19 bytes of the stream in each 20-byte piece
            there && back && replies[0] == pieces / 32 && replies[0] > 0
        }
        step("Bluetooth framing: the knock is exactly 00 00 00 00 01 00, and a second knock starts a fresh pipe") {
            var first: ByteArray? = null
            val pipes = ArrayList<QueuePipe>()
            lateinit var port: BlePeripheralPort
            port = BlePeripheralPort({ }, { 185 }, { pipes.add(it) })
            val link = BleCentralLink({ piece, _ -> if (first == null) first = piece; port.written(piece) }, { 185 })
            link.knock()
            link.pipe.send(byteArrayOf(9, 9))
            port.written(Ble.KNOCK)                                          // a new connection from the same central
            port.written(byteArrayOf(1, 0, 0, 0, 1, 7))
            first!!.contentEquals(Ble.KNOCK) && pipes.size == 2 && pipes[0].closed && pipes[1].recv(1.0).contentEquals(byteArrayOf(7))
        }
        step("Bluetooth framing: a missing piece closes the link at once") {
            val pipes = ArrayList<QueuePipe>()
            val link = bleWire(23, { pipes.add(it) }, drop = 3)
            link.knock()
            link.pipe.send(ByteArray(200))
            pipes.size == 1 && pipes[0].closed             // and what followed was not taken for a new pipe
        }
        step("Bluetooth: a pairing screen's service id reads back as its flag and screen id; other ids do not") {
            val sid = C.randomBytes(7)
            val got = Hold.parsePresence(Hold.presenceUuid(1, sid))
            got != null && got.first == 1 && got.second.contentEquals(sid) && Hold.parsePresence(Ble.RX) == null &&
                Hold.parsePresence(C.groupBleUuid(C.randomBytes(32))) == null
        }

        val a = Node("alpha"); val b = Node("bravo"); val c = Node("charlie"); val out = Node("outsider")
        try {
            // Code pairing with matching numbers
            step("code pairing: the same 6-digit number on both, joined after approval") {
                val code = a.engine.startInvite()
                b.reach(a)
                var shown: String? = null
                val r = b.engine.join(code.lowercase().chunked(4).joinToString("-"), 3.0) { sas, _ -> shown = sas }
                r == "ok" && shown != null && shown == a.sas && shown!!.length == 6 && wait { a.engine.invite == null } &&
                    b.engine.members().map { it.str("name") } == listOf("alpha") && a.engine.members().map { it.str("name") } == listOf("bravo")
            }
            step("code pairing: a wrong code is refused, and five wrong ones close the invitation") {
                a.engine.startInvite()
                c.reach(a)
                val r = (1..5).map { c.engine.join("AAAAAAAA", 1.0) { _, _ -> } }
                val closed = wait { a.engine.invite == null }
                if (!(r.all { it == "failed" } && closed)) lines.add("  joins: $r, invitation closed: $closed, log: ${a.whats()}")
                r.all { it == "failed" } && closed && c.engine.group == null
            }
            step("code pairing: declined by the person means not joined") {
                val code = a.engine.startInvite()
                a.approve = false
                val r = c.engine.join(code, 2.0) { _, _ -> }
                a.approve = true
                a.engine.cancelInvite()
                r == "failed" && c.engine.group == null && a.engine.members().size == 1
            }
            step("member session: both sides linked") {
                b.link(a)
                wait { a.engine.hasSession(b.engine.myId) && b.engine.hasSession(a.engine.myId) }
            }
            step("text each way, applied exactly once") {
                a.engine.clipboardText("from alpha ✓")
                val one = wait { b.last() == "from alpha ✓" }
                b.engine.clipboardText("from bravo")
                one && wait { a.last() == "from bravo" } && a.count() == 1 && b.count() == 1
            }
            step("reconnecting on use: nothing is called while every member is linked, or before a group") {
                Thread.sleep(200)
                b.engine.clipboardText("checked")
                wait { a.last() == "checked" } && !a.engine.nudge("the self-test") && !c.engine.nudge("the self-test")
            }
            step("an extension message arrives with its name and body; one over 1024 bytes is not sent") {
                val got = java.util.concurrent.CopyOnWriteArrayList<String>()
                b.engine.onExt = { peer, ns, body -> got.add("$peer $ns ${body["n"]} ${body["s"]}") }
                a.engine.sendExt("test.ext", mapOf("n" to 1797700000123L, "s" to "x".repeat(2000)))
                a.engine.sendExt("test.ext", mapOf("n" to 1797700000123L, "s" to "hello"), b.engine.myId)
                val ok = wait { got.size >= 1 }
                Thread.sleep(200)
                b.engine.onExt = null
                ok && got.size == 1 && got[0] == "${a.engine.myId} test.ext 1797700000123 hello"
            }
            step("a 3 MB picture arrives whole") {
                val pic = ByteArray(3 * 1024 * 1024) { (it * 31 + it / 7).toByte() }
                a.engine.clipboardImage(pic, "image/png", 4032, 3024)
                wait(20.0) { (b.last() as? Pair<*, *>)?.let { it.first == "image/png" && (it.second as ByteArray).contentEquals(pic) } == true }
            }
            step("a copy of files and a folder arrives whole, under exact names (section 9)") {
                val src = java.io.File(a.dir, "src-small").apply { mkdirs() }
                val f1 = java.io.File(src, "Notes").apply { mkdirs() }.let { java.io.File(it, "ä note.txt") }.apply { writeText("from a") }
                val f2 = java.io.File(src, "pic.bin").apply { writeBytes(ByteArray(200_000) { (it * 7).toByte() }) }
                a.engine.clipboardPaths(listOf(LocalFile("Notes/ä note.txt", f1.path, f1.length(), f1.lastModified()),
                    LocalFile("pic.bin", f2.path, f2.length(), f2.lastModified())), listOf("Notes"))
                wait(20.0) {
                    @Suppress("UNCHECKED_CAST") val tops = ((b.last() as? Pair<*, *>)?.takeIf { it.first == "files" }?.second as? List<java.io.File>) ?: return@wait false
                    tops.map { it.name }.sorted() == listOf("Notes", "pic.bin") &&
                        java.io.File(tops.first { it.name == "Notes" }, "ä note.txt").readText() == "from a" &&
                        tops.first { it.name == "pic.bin" }.readBytes().contentEquals(f2.readBytes())
                }
            }
            step("a 10 MB copy of files is offered and fetched when pasted, byte for byte (section 11)") {
                // written and compared a piece at a time: an emulator's app may have only 16 MB of memory
                fun sha(f: java.io.File) = java.security.MessageDigest.getInstance("SHA-256").also { d ->
                    f.inputStream().use { i -> val b = ByteArray(65536); while (true) { val n = i.read(b); if (n < 0) break; d.update(b, 0, n) } } }.digest()
                val big = java.io.File(a.dir, "Video.mp4").apply {
                    parentFile.mkdirs()
                    outputStream().use { o -> val piece = ByteArray(1024 * 1024); for (k in 0 until 10) { for (j in piece.indices) piece[j] = (j * 31 + k).toByte(); o.write(piece) } }
                }
                a.engine.clipboardPaths(listOf(LocalFile("Video.mp4", big.path, big.length(), big.lastModified())))
                val got = wait(20.0) { (b.last() as? Triple<*, *, *>)?.first == "offer" }
                @Suppress("UNCHECKED_CAST") val o = b.last() as Triple<String, JObj, ByteArray>
                val (tops, why) = b.engine.fetchOffer(o.second, o.third, java.io.File(b.dir, "fetched"))
                got && why == null && tops?.singleOrNull()?.let { sha(it).contentEquals(sha(big)) } == true
            }
            step("the copy limit: a copy just over what a machine accepts is declined, one at the limit arrives") {
                b.engine.setReceiveLimitMb(2)
                val n = b.count()
                a.engine.clipboardImage(ByteArray(2 * 1024 * 1024 + 1) { (it * 13).toByte() }, "image/png", 100, 100)
                val declined = wait { "refused a copy" in b.whats() } && b.count() == n
                val fits = ByteArray(2 * 1024 * 1024) { (it * 17).toByte() }
                a.engine.clipboardImage(fits, "image/jpeg", 100, 100)
                val took = wait(20.0) { (b.last() as? Pair<*, *>)?.let { (it.second as ByteArray).contentEquals(fits) } == true }
                b.engine.setReceiveLimitMb(Engine.DEFAULT_LIMIT_MB)
                declined && took
            }
            step("the copy limit: a copy over what a machine sends is not sent") {
                a.engine.setSendLimitMb(1)
                val n = b.count()
                val said = a.engine.clipboardImage(ByteArray(1024 * 1024 + 1), "image/png", 10, 10)
                a.engine.setSendLimitMb(Engine.DEFAULT_LIMIT_MB)
                Thread.sleep(200)
                said.startsWith("Too big to send") && b.count() == n
            }
            step("a copy that didn't go across is said after the grace, by name, and no longer once it arrives or was looked at") {
                // December 2026. The link goes; a copy made in the next moments names bravo once the grace is over (5 s,
                // shortened here); when the link is back the copy catches up and nothing is wrong any more.
                a.engine.notDeliveredGrace = 0.4
                fun said(): String = a.engine.notDelivered()?.let { n -> n.direction + " " + n.peers.joinToString(", ") { it.name + ": " + it.why } } ?: ""
                fun apart() = wait { !a.engine.hasSession(b.engine.myId) && !b.engine.hasSession(a.engine.myId) }
                b.unlink()
                val down = apart()
                a.engine.clipboardText("while bravo was away")
                val early = said()
                val named = wait(3.0) { said() == "out bravo: gone" }
                b.link(a)
                val caught = wait { b.last() == "while bravo was away" } && wait(3.0) { said() == "" }
                b.unlink()
                val down2 = apart()
                a.engine.clipboardText("away again")
                val again = wait(3.0) { said() == "out bravo: gone" }
                a.engine.notDeliveredSeen()
                val looked = said() == ""
                b.link(a)
                val back = wait { b.last() == "away again" && a.engine.hasSession(b.engine.myId) && b.engine.hasSession(a.engine.myId) }
                val ok = down && early == "" && named && caught && down2 && again && looked && back
                if (!ok) lines.add("  down $down/$down2, early '$early', named $named, caught $caught, again $again, looked $looked, back $back, now '${said()}'")
                ok
            }
            step("a copy older than the 2 minutes is only told to a machine that links, and Get brings it (section 9b)") {
                // December 2026. Alpha copies while bravo is away; bravo links after the catch-up time (2 minutes,
                // shortened here): nothing is written there, only an offer that names alpha, until Get is pressed.
                a.engine.catchUp = 1.0
                b.engine.catchUp = 1.0
                fun linked() = a.engine.hasSession(b.engine.myId) && b.engine.hasSession(a.engine.myId)
                b.unlink()
                val down = wait { !a.engine.hasSession(b.engine.myId) && !b.engine.hasSession(a.engine.myId) }
                val text = "made a while ago"
                a.engine.clipboardText(text)
                Thread.sleep(1300)
                val n = b.count()
                b.link(a)
                val told = wait { b.engine.olderOffer() != null }
                val o = b.engine.olderOffer()
                val named = o != null && o.name == "alpha" && o.from == a.engine.myId && o.kind == "text" && o.size == text.length.toLong() && o.age >= 1.0
                Thread.sleep(300)
                val untouched = b.count() == n && b.last() != text
                val said = b.engine.getOlder()
                val got = wait { b.last() == text } && b.count() == n + 1
                val gone = wait(3.0) { b.engine.olderOffer() == null }
                a.engine.catchUp = Engine.CATCH_UP
                b.engine.catchUp = Engine.CATCH_UP
                val back = wait { linked() }
                val ok = down && told && named && untouched && said.startsWith("Getting it from alpha") && got && gone && back
                if (!ok) lines.add("  down $down, told $told, named $named (${o?.name} ${o?.kind} ${o?.size} ${o?.age}), untouched $untouched, " +
                    "said '$said', got $got, gone $gone, back $back, alpha: ${a.whats().takeLast(6)}, bravo: ${b.whats().takeLast(6)}")
                ok
            }
            step("what was just received is not sent back as a new copy") {
                a.engine.clipboardText("ping")
                val got = wait { b.last() == "ping" }
                val na = a.count()
                val said = b.engine.clipboardText("ping")
                Thread.sleep(300)
                got && said == "Already on your other machines." && a.count() == na
            }
            step("an outsider is refused before any copy moves") {
                out.engine.createGroup()
                val before = a.whats().count { it == "refused" }
                out.link(a)
                wait { a.whats().count { it == "refused" } == before + 1 } && !a.engine.hasSession(out.engine.myId) && out.count() == 0
            }
            step("a second machine joins through bravo, and the member list spreads") {
                val code = b.engine.startInvite()
                val t = c.engine.transports.toList()
                c.engine.transports.clear()
                c.reach(b)
                val r = c.engine.join(code, 3.0) { _, _ -> }
                c.engine.transports.addAll(0, t)
                val known = wait { a.engine.members().size == 2 }       // alpha hears of charlie from bravo
                c.link(a); c.link(b)
                r == "ok" && known && wait { a.engine.members().size == 2 && a.engine.hasSession(c.engine.myId) && c.engine.hasSession(b.engine.myId) }
            }
            step("a copy reaches every member once") {
                val caught = wait(20.0) { c.last() == "ping" }           // the newest copy, handed to the machine that just connected
                if (!caught) lines.add("  catch-up: charlie has ${c.last()}; alpha's newest is ${a.engine.latest?.let { "${it.meta.str("kind")} of ${it.data.size} B, ${String.format("%.0f", Session.now() - it.at)} s old" }}; " +
                    "charlie's log: ${c.engine.logText(12).map { "${it["what"]} ${it["note"] ?: ""}".trim() }}")
                // every pair linked both ways before the copy is made (on a slow phone the last link can still be coming up)
                wait { a.engine.hasSession(c.engine.myId) && b.engine.hasSession(c.engine.myId) && c.engine.hasSession(a.engine.myId) && c.engine.hasSession(b.engine.myId) }
                Thread.sleep(300)
                val na = a.count(); val nb = b.count(); val nc = c.count()
                c.engine.clipboardText("from charlie")
                caught && wait { a.last() == "from charlie" && b.last() == "from charlie" } && a.count() == na + 1 && b.count() == nb + 1 && c.count() == nc
            }
            step("a removed member is dropped by everyone and leaves the group") {
                a.engine.removeMember(c.engine.myId)
                wait { c.removed && c.engine.group == null && b.engine.members().size == 1 && !b.engine.hasSession(c.engine.myId) }
            }

            // December 2026 (section 6a, 0.5.5): the number exchange of key pairing, on its own over a pair of pipes
            run {
                fun wired(): Pair<MemPipe, MemPipe> { val x = MemPipe(); val y = MemPipe(); x.other = y; y.other = x; return Pair(x, y) }
                val sj = Store(MemStorage(), "j", "android"); val sv = Store(MemStorage(), "v", "android"); val sx = Store(MemStorage(), "x", "android")
                val ikey = C.randomBytes(32); val sidJ = C.randomBytes(7); val sidV = C.randomBytes(7)
                fun entry(st: Store, signed: ByteArray): ByteArray {
                    val m = LinkedHashMap(st.me)
                    m["sig"] = C.b64(st.sign.sign(signed))
                    return Json.write(m).toByteArray(Charsets.UTF_8)
                }
                step("key pairing: both sides show the same 6-digit number; a bare 27 does not count, the joiner's sealed one does") {
                    val (x, y) = wired()
                    val hv = KeyInviter(y, ikey, sidJ, sidV, sv.me, sv.sign)
                    var numV: String? = null
                    var t = thread(isDaemon = true) { numV = try { hv.start() } catch (z: Exception) { "inviter: ${z.message}" } }
                    val hj = KeyJoiner(x, ikey, sidJ, sidV, sj.me, sj.sign)
                    val numJ = hj.start()
                    t.join(5000)
                    val same = numJ == numV && numJ.length == 6 && numJ.all { it in '0'..'9' } &&
                        hj.peer?.str("id") == sv.me.str("id") && hv.peer?.str("id") == sj.me.str("id")
                    x.send(byteArrayOf(0x27))                            // "received", said by somebody on the path
                    val bundle = linkedMapOf<String, Any?>("group_id" to "g", "secret" to "s", "members" to emptyList<Any?>(),
                        "removed" to emptyMap<String, Any?>())
                    val bare = hv.approve(bundle, 1.0)
                    var real = false
                    t = thread(isDaemon = true) { real = hv.approve(bundle, 3.0) }
                    val first = x.recv(3.0)                              // the 25 of the first approve
                    val got = hj.finish(3.0)
                    t.join(5000)
                    if (!same) lines.add("  numbers: $numJ / $numV")
                    same && !bare && first[0] == 0x25.toByte() && got.str("group_id") == "g" && real
                }
                step("key pairing: an identity other than the one shown in 4D, or committed to in 4E, is refused") {
                    // an inviter that holds the invite key, shows one signing key in 4D and signs with another in 24
                    val (x, y) = wired()
                    var errJ: String? = null
                    val hj = KeyJoiner(x, ikey, sidJ, sidV, sj.me, sj.sign)
                    var t = thread(isDaemon = true) { try { hj.start() } catch (z: Exception) { errJ = z.message } }
                    val f = y.recv(5.0)
                    val commit = f.copyOfRange(1, 33)
                    val eph = C.Key.generate(); val n = C.randomBytes(16)
                    y.send(byteArrayOf(0x4D) + eph.pub + n + sv.sign.pub)
                    val r = y.recv(5.0)
                    val eJ = r.copyOfRange(1, 66); val nJ = r.copyOfRange(66, 82); val spJ = r.copyOfRange(82, r.size)
                    val th = Proto.keyTh(sidJ, sidV, commit, eph.pub, n, sv.sign.pub, eJ, nJ, spJ)
                    val k = C.hkdf(eph.dh(eJ), ikey, th, 64)
                    y.recv(5.0)
                    y.send(byteArrayOf(0x24) + C.seal(k.copyOfRange(32, 64), 0, entry(sx, C.ascii("CB1 key V") + th)))     // another identity, well signed
                    t.join(5000)
                    // a joiner that commits to one signing key and signs with another
                    val (x2, y2) = wired()
                    var errV: String? = null
                    val hv = KeyInviter(y2, ikey, sidJ, sidV, sv.me, sv.sign)
                    t = thread(isDaemon = true) { try { hv.start() } catch (z: Exception) { errV = z.message } }
                    val eph2 = C.Key.generate(); val n2 = C.randomBytes(16)
                    val commit2 = Proto.keyCommit(eph2.pub, n2, sj.sign.pub)
                    x2.send(byteArrayOf(0x4F) + commit2 + C.hmac256(ikey, C.ascii("CB1 key"), commit2))
                    val r2 = x2.recv(5.0)
                    val eV = r2.copyOfRange(1, 66); val nV = r2.copyOfRange(66, 82); val spV = r2.copyOfRange(82, r2.size)
                    x2.send(byteArrayOf(0x4E) + eph2.pub + n2 + sj.sign.pub)
                    val th2 = Proto.keyTh(sidJ, sidV, commit2, eV, nV, spV, eph2.pub, n2, sj.sign.pub)
                    val k2 = C.hkdf(eph2.dh(eV), ikey, th2, 64)
                    x2.send(byteArrayOf(0x24) + C.seal(k2.copyOfRange(0, 32), 0, entry(sx, C.ascii("CB1 key J") + th2)))
                    t.join(5000)
                    if (errJ != "not the identity it showed first" || errV != "not the identity it committed to") lines.add("  refusals: $errJ / $errV")
                    errJ == "not the identity it showed first" && hj.peer == null && hj.sas == null &&
                        errV == "not the identity it committed to" && hv.peer == null && hv.sas == null
                }
                step("key pairing: without the invite key nothing is answered, and the earlier exchange is told apart") {
                    var fine = true
                    for ((first, why) in listOf(Pair(byteArrayOf(0x4F) + ByteArray(64), "wrong key"), Pair(byteArrayOf(0x21) + ByteArray(64), Proto.OLDER))) {
                        val (x, y) = wired()
                        x.send(first)
                        val said = try { KeyInviter(y, ikey, sidJ, sidV, sv.me, sv.sign).start(); "started" } catch (z: ProtoError) { z.message }
                        val silent = try { x.recv(0.2); false } catch (z: Exception) { true }       // no 4D went out
                        fine = fine && said == why && silent
                    }
                    // a joiner whose other side answers 4F with anything but a well-formed 4D, or hangs up: an older version
                    for (answer in listOf(byteArrayOf(0x22) + ByteArray(81), byteArrayOf(0x4D) + ByteArray(145), null)) {
                        val (x, y) = wired()
                        thread(isDaemon = true) { try { y.recv(5.0); if (answer == null) y.close() else y.send(answer) } catch (z: Exception) { } }
                        val said = try { KeyJoiner(x, ikey, sidJ, sidV, sj.me, sj.sign).start(); "started" } catch (z: ProtoError) { z.message }
                        fine = fine && said == Proto.OLDER
                    }
                    fine
                }
            }

            // Key pairing between two fresh machines, over the same in-memory pipes
            val d = Node("delta"); val e = Node("echo")
            try {
                d.reach(e); e.reach(d)
                var numD: String? = null; var numE: String? = null; var yesD = true; var yesE = true
                fun press(keysD: List<Int>, msD: Long, keysE: List<Int>, msE: Long): Pair<String, String> {
                    numD = null; numE = null
                    var rd: String? = null; var re: String? = null
                    val hd = d.engine.hold!!; val he = e.engine.hold!!
                    d.engine.holdSeen(e.engine.holdFlag(), he.sid, Pair("mem", 1), null)
                    e.engine.holdSeen(d.engine.holdFlag(), hd.sid, Pair("mem", 1), null)
                    d.engine.holdRelease(keysD, msD, { _, n, answer -> numD = n; answer(yesD) }) { r, _ -> rd = r }
                    e.engine.holdRelease(keysE, msE, { _, n, answer -> numE = n; answer(yesE) }) { r, _ -> re = r }
                    wait(15.0) { rd != null && re != null }
                    return Pair(rd ?: "nothing", re ?: "nothing")
                }
                step("key pairing: another key misses, and it counts against the machine that made it") {
                    d.engine.openHold(); e.engine.openHold()
                    val sid = C.hex(e.engine.hold!!.sid)
                    val r = press(listOf(0x06), 1500, listOf(0x07), 1500)
                    r == Pair("miss", "miss") && d.engine.hold?.tries == Hold.TRIES - 1 && d.engine.hold?.wrong?.get(sid) == 1 &&
                        numD == null && numE == null && d.engine.members().isEmpty()
                }
                step("key pairing: a hold too different in length misses") {
                    press(listOf(0x06), 1000, listOf(0x06), 2000) == Pair("miss", "miss")
                }
                step("key pairing: two keys on one machine are refused, and the other's press costs nothing") {
                    val before = e.engine.hold!!.tries
                    val r = press(listOf(0x06, 0x07), 1500, listOf(0x06), 1500)
                    val same = e.engine.hold?.tries == before
                    d.engine.closeHold(); e.engine.closeHold()
                    r == Pair("refused", "miss") && same && numD == null && numE == null
                }
                step("one-key pairing: nobody is let in when either person says the numbers differ") {
                    var fine = true
                    for (no in listOf(0, 1, 0, 1, 0, 1, 0, 1)) {       // several times: the no can arrive before or after the other yes
                        d.engine.openHold(); e.engine.openHold()
                        yesD = no != 0; yesE = no != 1
                        val r = press(listOf(0x06), 1500, listOf(0x06), 1600)
                        fine = fine && r == Pair("closed", "closed") && d.engine.members().isEmpty() && e.engine.members().isEmpty() &&
                            d.engine.hold == null && e.engine.hold == null
                    }
                    yesD = true; yesE = true
                    fine
                }
                // two more fresh machines for the match itself (delta and echo go on to the checks below)
                val h = Node("hotel"); val i = Node("india")
                try {
                    h.reach(i); i.reach(h)
                    step("one-key pairing: the same key shows the same number on both, and both saying yes pairs them") {
                        h.engine.openHold(); i.engine.openHold()
                        h.engine.holdSeen(i.engine.holdFlag(), i.engine.hold!!.sid, Pair("mem", 1), null)
                        i.engine.holdSeen(h.engine.holdFlag(), h.engine.hold!!.sid, Pair("mem", 1), null)
                        var rh: String? = null; var ri: String? = null; var nh: String? = null; var ni: String? = null
                        h.engine.holdRelease(listOf(0x06), 1500, { _, n, answer -> nh = n; answer(true) }) { r, _ -> rh = r }
                        i.engine.holdRelease(listOf(0x06), 1700, { _, n, answer -> ni = n; answer(true) }) { r, _ -> ri = r }
                        wait(15.0) { rh != null && ri != null }
                        rh == "paired" && ri == "paired" && nh == ni && nh?.length == 6 && h.engine.group?.str("id") == i.engine.group?.str("id") &&
                            h.engine.members().map { it.str("name") } == listOf("india")
                    }
                } finally { h.engine.close(); i.engine.close() }
                step("key pairing: strangers left on their pairing screens change nothing, and nobody is paired with them") {
                    d.engine.openHold(); e.engine.openHold()
                    for (n in listOf(d, e)) for (x in 0..2) n.engine.holdSeen(0, C.randomBytes(7), null, null)
                    val r = press(listOf(0x06), 2140, listOf(0x06), 1905)
                    r == Pair("paired", "paired") && d.engine.members().map { it.str("name") } == listOf("echo") &&
                        e.engine.members().map { it.str("name") } == listOf("delta") && d.engine.hold == null &&
                        d.engine.group?.str("id") == e.engine.group?.str("id")
                }
                step("key pairing: nobody pressing along costs no try") {
                    d.engine.openHold()
                    d.engine.holdSeen(0, C.randomBytes(7), null, null)
                    var res: String? = null; var note = ""
                    d.engine.holdRelease(listOf(0x06), 1500) { r, n -> res = r; note = n }
                    wait(20.0) { res != null }
                    val tries = d.engine.hold?.tries
                    d.engine.closeHold()
                    res == "miss" && note.contains("same time") && tries == Hold.TRIES
                }
                step("key pairing: keys outside the 48 and short holds are not tried") {
                    d.engine.openHold()
                    d.engine.holdSeen(0, C.randomBytes(7), Pair("mem", 1), null)
                    var r1: String? = null; var r2: String? = null
                    d.engine.holdRelease(listOf(0x2A), 1500) { r, _ -> r1 = r }       // 0x2A is left Shift
                    d.engine.holdRelease(listOf(0x06), 499) { r, _ -> r2 = r }
                    val tries = d.engine.hold?.tries
                    d.engine.closeHold()
                    r1 == "refused" && r2 == "refused" && tries == Hold.TRIES
                }
            } finally { d.engine.close(); e.engine.close() }

            // December 2026: a version before 0.5.5 on the other machine is not paired by a key any more (section 6a)
            step("key pairing: with an older version on the other machine nobody is paired, and the page says to update") {
                var fine = true
                for (olderCalls in listOf(true, false)) {
                    val k = Node("kilo")
                    try {
                        // The older machine, played by hand. It closes a call that starts with 45 without a word (up to 0.5.2).
                        var called = 0
                        k.engine.transports.add(object : Transport {
                            override val kind = "network"
                            override fun groupChanged() {}
                            override fun inviteChanged() {}
                            override fun close() {}
                            override fun connect(ip: String, port: Int) {}
                            override fun findInvite(ikey: ByteArray, timeout: Double): Pipe? = null
                            override fun dial(ip: String, port: Int): Pipe? {
                                val a = MemPipe(); val b = MemPipe()
                                a.other = b; b.other = a
                                thread(isDaemon = true) { try { if (b.recv(5.0)[0] == 0x45.toByte()) called += 1 } catch (z: Exception) { }; b.close() }
                                return a
                            }
                        })
                        k.engine.openHold()
                        // the larger screen id lets the other one in: all zeros calls this machine, all ones is called by it
                        k.engine.holdSeen(0, ByteArray(7) { (if (olderCalls) 0x00 else 0xff).toByte() }, Pair("mem", 1), null)
                        var res: String? = null; var note = ""; var asked = false
                        k.engine.holdRelease(listOf(0x06), 1500, { _, _, answer -> asked = true; answer(true) }) { r, n -> res = r; note = n }
                        var answered = true
                        if (olderCalls) {                                // and it calls with the first exchange, 0x41
                            val a = MemPipe(); val b = MemPipe()
                            a.other = b; b.other = a
                            thread(isDaemon = true) { k.engine.handlePipe(b, false) }
                            a.send(byteArrayOf(0x41) + ByteArray(2 * Hold.SIZE))
                            answered = try { a.recv(5.0).contentEquals(byteArrayOf(0x44)) } catch (z: Exception) { false }
                        }
                        wait(25.0) { res != null }
                        val good = res == "miss" && note.contains("older version") && answered && !asked && k.engine.group == null &&
                            k.engine.members().isEmpty() && k.engine.hold != null && k.engine.hold?.tries == Hold.TRIES &&
                            called == (if (olderCalls) 0 else 1)
                        if (!good) lines.add("  older calls $olderCalls: $res, $note; answered $answered, asked $asked, called $called; log: ${k.whats()}")
                        fine = fine && good
                    } finally { k.engine.close() }
                }
                fine
            }

            // Two machines that reach each other only over Bluetooth (in memory, framed as on the radio)
            val f = Node("foxtrot"); val g = Node("golf")
            try {
                val fb = FakeBle(f); val gb = FakeBle(g)
                fb.other = gb; gb.other = fb
                f.engine.transports.add(fb); g.engine.transports.add(gb)
                step("Bluetooth: key pairing between machines that see each other only over Bluetooth") {
                    f.engine.openHold(); g.engine.openHold()
                    f.engine.holdSeen(g.engine.holdFlag(), g.engine.hold!!.sid, null, -60.0)
                    g.engine.holdSeen(f.engine.holdFlag(), f.engine.hold!!.sid, null, -55.0)
                    var rf: String? = null; var rg: String? = null
                    f.engine.holdRelease(listOf(0x02), 1500, { _, _, answer -> answer(true) }) { r, _ -> rf = r }
                    g.engine.holdRelease(listOf(0x02), 1400, { _, _, answer -> answer(true) }) { r, _ -> rg = r }
                    wait(20.0) { rf != null && rg != null }
                    if (!(rf == "paired" && rg == "paired")) lines.add("  results: $rf, $rg; logs: ${f.whats()} / ${g.whats()}")
                    rf == "paired" && rg == "paired" && f.engine.group?.str("id") == g.engine.group?.str("id") &&
                        f.engine.members().map { it.str("name") } == listOf("golf")
                }
                step("Bluetooth: a member link, and text each way over it") {
                    val linked = fb.link() && wait { f.engine.hasSession(g.engine.myId, "bluetooth") && g.engine.hasSession(f.engine.myId, "bluetooth") }
                    f.engine.clipboardText("over bluetooth")
                    val one = wait { g.last() == "over bluetooth" }
                    g.engine.clipboardText("and back")
                    linked && one && wait { f.last() == "and back" } && f.engine.radar().firstOrNull()?.linked == "bluetooth"
                }
                step("Bluetooth: a 300 KB picture arrives whole; one over 4 MB is not sent over Bluetooth") {
                    val pic = ByteArray(300 * 1024) { (it * 29 + it / 5).toByte() }
                    f.engine.clipboardImage(pic, "image/png", 640, 480)
                    val whole = wait(20.0) { (g.last() as? Pair<*, *>)?.let { (it.second as ByteArray).contentEquals(pic) } == true }
                    val n = g.count()
                    val said = f.engine.clipboardImage(ByteArray(4 * 1024 * 1024 + 1) { (it * 3).toByte() }, "image/png", 10, 10)
                    Thread.sleep(300)
                    whole && said.startsWith("Too big for Bluetooth") && g.count() == n
                }
                step("Bluetooth: a second link to the same member leaves one working link") {
                    gb.link()
                    Thread.sleep(800)
                    f.engine.clipboardText("still linked")
                    wait { g.last() == "still linked" } && f.engine.hasSession(g.engine.myId, "bluetooth") && g.engine.hasSession(f.engine.myId, "bluetooth")
                }
            } finally { f.engine.close(); g.engine.close() }
        } finally {
            a.engine.close(); b.engine.close(); c.engine.close(); out.engine.close()
        }
        lines.add(if (ok) "PASS self-test" else "FAIL self-test")
        return Report(lines, ok)
    }
}
