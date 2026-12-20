// ClipBridge for Android. Copyright 2026 Mac McAlpine and macsboost incorporated (https://macsboost.com).
// PolyForm Noncommercial License 1.0.0; see ../NOTICE.md.
package com.macsboost.clipbridge.core

import java.net.DatagramPacket
import java.net.Inet4Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.MulticastSocket
import java.net.NetworkInterface
import java.net.ServerSocket
import java.net.Socket
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread

/** What the engine asks of a transport: the network (Lan, here) and Bluetooth (the app's BleTransport). */
interface Transport {
    val kind: String
    fun groupChanged()
    fun inviteChanged()
    /** Looks for the one machine advertising this invitation. A connected pipe, or null. */
    fun findInvite(ikey: ByteArray, timeout: Double): Pipe?
    /** Two-finger key pairing: a connection to a machine whose pairing screen is open, or null. */
    fun dial(ip: String, port: Int): Pipe?
    /** Two-finger key pairing over Bluetooth: joins on this service id (the pair's), or null. The network has none. */
    fun findHold(uuid: String, timeout: Double): Pipe? = null
    /** Connect to a member at an address it gave in a `where` note. */
    fun connect(ip: String, port: Int)
    fun close()
}

/** Local network transport: a small UDP beacon so members find each other, and TCP for the data (PROTOCOL.md section 3).
 *  Beacon (19 bytes, every 2 s, to multicast 239.255.77.66 and broadcast, port 47866):
 *    "CBR1" | type (1 group, 2 invite, 3 pairing screen open) | tag (8) | TCP port (u16 BE) | instance (4)
 *  Mirrors clipbridge/linux/clipbridge/lan.py. */
class Lan(private val e: Engine, private val port: Int = PORT, private val loopbackOnly: Boolean = false) : Transport {
    override val kind = "network"
    private val instance = C.randomBytes(4)
    private val active = ConcurrentHashMap<String, Any>()       // "ip:port" -> "up", or the time it last ended
    private val waiters = CopyOnWriteArrayList<Pair<ByteArray, (String, Int) -> Unit>>()
    private val fails = HashMap<String, MutableList<Double>>()  // ip -> times of connections that became nothing
    @Volatile private var stop = false
    private val tcp: ServerSocket
    val tcpPort: Int
    private val udp: MulticastSocket
    private val group = InetAddress.getByName(MCAST)
    private val joined = HashSet<String>()
    @Volatile private var ifaces: List<NetworkInterface> = emptyList()
    private var ifacesAt = 0.0
    private val wake = Object()                 // declared before init: the threads started there use it
    private var dirty = false
    private val replied = ConcurrentHashMap<String, Double>()   // ip -> when this machine last answered its beacon
    private val said = ConcurrentHashMap<String, Double>()      // what the log last said -> when, so it says it once a minute
    private var ifacesSaid = ""

    init {
        val bindTo = if (loopbackOnly) InetAddress.getByName("127.0.0.1") else null
        tcp = try { server(port, bindTo) } catch (x: Exception) { server(0, bindTo) }
        tcpPort = tcp.localPort
        e.listenPort = tcpPort
        udp = MulticastSocket(null)
        udp.reuseAddress = true
        try { udp.setOption(java.net.StandardSocketOptions.SO_REUSEPORT, true) } catch (x: Throwable) { }
        udp.bind(InetSocketAddress(port))
        try { udp.broadcast = true } catch (x: Exception) { }
        try { udp.timeToLive = 1 } catch (x: Exception) { }
        @Suppress("DEPRECATION")
        try { udp.loopbackMode = false } catch (x: Exception) { }       // false means: do loop back
        refreshInterfaces(true)
        e.transports.add(this)
        thread(isDaemon = true, name = "cb-accept") { acceptLoop() }
        thread(isDaemon = true, name = "cb-listen") { listenLoop() }
        thread(isDaemon = true, name = "cb-beacon") { beaconLoop() }
    }

    private fun server(p: Int, bindTo: InetAddress?): ServerSocket {
        val s = ServerSocket()
        s.reuseAddress = true
        s.bind(if (bindTo != null) InetSocketAddress(bindTo, p) else InetSocketAddress(p), 16)
        return s
    }

    /** A line for the log, at most once a minute for the same key (beacons come every 2 s; dials every 0.3 s). */
    private fun note(key: String, text: String) {
        if (loopbackOnly) return
        val now = Session.now()
        val last = said[key]
        if (last != null && now - last < 60) return
        said[key] = now
        if (said.size > 256) said.entries.removeAll { now - it.value > 120 }
        e.log("network", note = text)
    }

    override fun close() {
        stop = true
        kick()
        try { tcp.close() } catch (x: Exception) { }
        try { udp.close() } catch (x: Exception) { }
    }

    // A change wakes the beacon thread, which sends at once. Nothing is sent on the caller's thread: on Android the
    // caller may be the main thread, which must not touch the network.
    private fun kick() = synchronized(wake) { dirty = true; wake.notifyAll() }
    override fun groupChanged() = kick()
    override fun inviteChanged() = kick()

    // ---- interfaces ----------------------------------------------------------------------------------------
    /** The interfaces beacons go out on, joined to the multicast group. Looked at again every 10 s, since a phone
     *  changes networks. */
    private fun refreshInterfaces(force: Boolean = false) {
        val now = Session.now()
        if (!force && now - ifacesAt < 10) return
        ifacesAt = now
        val found = ArrayList<NetworkInterface>()
        try {
            for (n in NetworkInterface.getNetworkInterfaces()?.toList() ?: emptyList()) {
                try {
                    if (!n.isUp) continue
                    if (n.isLoopback != loopbackOnly) continue
                    if (n.inetAddresses.toList().none { it is Inet4Address }) continue
                    found.add(n)
                    if (joined.add(n.name)) {
                        try { udp.joinGroup(InetSocketAddress(group, port), n) } catch (x: Exception) { }
                    }
                } catch (x: Exception) { }
            }
        } catch (x: Exception) { }
        joined.retainAll(found.map { it.name }.toSet())
        ifaces = found
        // Said in the log when it changes: which networks the beacons go out on (a phone may not show apps every one).
        val said = found.joinToString(", ") { n -> n.name + " " + n.inetAddresses.toList().filterIsInstance<Inet4Address>().joinToString(" ") { it.hostAddress ?: "" } }
        if (said != ifacesSaid && !loopbackOnly) { ifacesSaid = said; e.log("network", note = "beacons go out on: ${said.ifEmpty { "no network" }}") }
    }

    // ---- beacon --------------------------------------------------------------------------------------------
    private fun packet(typ: Int, tag: ByteArray) =
        C.ascii("CBR1") + byteArrayOf(typ.toByte()) + tag + C.u16be(tcpPort) + instance

    private fun packets(): List<ByteArray> {
        val pkts = ArrayList<ByteArray>()
        val secret = e.groupSecret()
        if (secret != null && e.enabled) pkts.add(packet(1, C.groupTag(secret, C.window(System.currentTimeMillis() / 1000))))
        e.inviteOpen()?.let { pkts.add(packet(2, C.inviteTag(it.key))) }
        e.hold?.let { pkts.add(packet(3, byteArrayOf(e.holdFlag().toByte()) + it.sid)) }
        return pkts
    }

    /** Answers a machine whose beacon arrived with this machine's beacons, sent to it alone. A phone sharing its
     *  connection as a hotspot does not show apps the hotspot's network, so beacons sent to every network never reach
     *  the machines on it; sent straight back to the address a beacon came from, they do. At most once in 2 s per
     *  machine, the same rate as beacons. */
    private fun answer(ip: String) {
        if (loopbackOnly || stop) return
        val now = Session.now()
        val last = replied[ip]
        if (last != null && now - last < 2) return
        replied[ip] = now
        if (replied.size > 64) replied.entries.removeAll { now - it.value > 60 }
        thread(isDaemon = true, name = "cb-answer") {
            val pkts = try { packets() } catch (x: Exception) { emptyList() }
            if (pkts.isEmpty()) return@thread
            try {
                java.net.DatagramSocket().use { s ->
                    val to = InetAddress.getByName(ip)
                    for (p in pkts) s.send(DatagramPacket(p, p.size, to, port))
                }
            } catch (x: Exception) { }
        }
    }

    @Synchronized
    private fun sendBeacons() {
        if (stop) return
        val pkts = packets()
        if (pkts.isEmpty()) return
        refreshInterfaces()
        for (n in ifaces) {
            val dests = ArrayList<InetAddress>()
            dests.add(group)
            if (!loopbackOnly) {
                try { n.interfaceAddresses.mapNotNull { it.broadcast }.forEach { dests.add(it) } } catch (x: Exception) { }
            }
            try { udp.networkInterface = n } catch (x: Exception) { }
            for (p in pkts) for (d in dests) {
                try { udp.send(DatagramPacket(p, p.size, d, port)) } catch (x: Exception) { }
            }
        }
        if (!loopbackOnly) {
            val all = try { InetAddress.getByName("255.255.255.255") } catch (x: Exception) { null }
            if (all != null) for (p in pkts) try { udp.send(DatagramPacket(p, p.size, all, port)) } catch (x: Exception) { }
        }
    }

    private fun beaconLoop() {
        while (!stop) {
            try { sendBeacons() } catch (x: Exception) { }
            try {
                synchronized(wake) {
                    if (!dirty) wake.wait(if (e.hold != null) 1000 else INTERVAL_MS)     // quicker while a pairing screen is open
                    dirty = false
                }
            } catch (x: InterruptedException) { return }
        }
    }

    private fun listenLoop() {
        val buf = ByteArray(64)
        while (!stop) {
            val pk = DatagramPacket(buf, buf.size)
            try { udp.receive(pk) } catch (x: Exception) { if (stop) return else { try { Thread.sleep(200) } catch (y: Exception) { }; continue } }
            try {
                if (pk.length != 19) continue
                val data = pk.data.copyOfRange(pk.offset, pk.offset + 19)
                if (String(data, 0, 4, Charsets.ISO_8859_1) != "CBR1") continue
                val inst = data.copyOfRange(15, 19)
                if (inst.contentEquals(instance)) continue
                val ip = pk.address?.hostAddress ?: continue
                val typ = data[4].toInt()
                val tag = data.copyOfRange(5, 13)
                val p = ((data[13].toInt() and 0xff) shl 8) or (data[14].toInt() and 0xff)
                if (typ in 1..3) {
                    answer(ip)
                    val what = when (typ) { 1 -> "a group beacon"; 2 -> "an invitation"; else -> "a pairing screen" }
                    note("heard $ip $typ", "heard $what from $ip (port $p), answered it directly")
                }
                when (typ) {
                    3 -> e.holdSeen(tag[0].toInt(), tag.copyOfRange(1, 8), Pair(ip, p), null)
                    2 -> {
                        e.codeSeen(C.hex(inst), ip)
                        for (w in waiters) if (w.first.contentEquals(tag)) w.second(ip, p)
                    }
                    1 -> {
                        val secret = e.groupSecret()
                        if (secret == null || !e.enabled) continue
                        val w = C.window(System.currentTimeMillis() / 1000)
                        if ((-1L..1L).any { C.groupTag(secret, w + it).contentEquals(tag) }) maybeConnect(ip, p)
                    }
                }
            } catch (x: Exception) { }
        }
    }

    // ---- connections ---------------------------------------------------------------------------------------
    private fun maybeConnect(ip: String, p: Int) {
        if (unreachable(ip)) return
        val key = "$ip:$p"
        synchronized(active) {
            val st = active[key]
            if (st == "up" || (st is Double && Session.now() - st < 10)) return
            if (e.networkLinkTo(Pair(ip, p))) return             // already connected to that address, whoever dialed
            active[key] = "up"
        }
        thread(isDaemon = true, name = "cb-dial") {
            try {
                val pipe = tcp(ip, p, 5.0)
                if (pipe != null) {
                    pipe.remoteListen = Pair(ip, p)
                    e.handlePipe(pipe, true)
                }
            } catch (x: Exception) {
            } finally {
                active[key] = Session.now()
            }
        }
    }

    override fun connect(ip: String, port: Int) = maybeConnect(ip, port)

    override fun dial(ip: String, port: Int): Pipe? = tcp(ip, port, 3.0)

    /** A TCP connection, or null; why it failed goes in the log ("no route" means this device's own routing would
     *  not send it there; a timeout, that nothing answered). */
    /** 192.0.0.0/24: an address a phone or Mac makes up for itself on an IPv6-only network (464XLAT). Beacons from it
     *  arrive, but nothing can connect to it, so it is not tried. */
    private fun unreachable(ip: String): Boolean {
        if (!ip.startsWith("192.0.0.")) return false
        note("ipv6only $ip", "not connecting to $ip: the network gives this machine and that one IPv6 only, which this version can't use; Bluetooth links them")
        return true
    }

    private fun tcp(ip: String, port: Int, secs: Double): TcpPipe? = if (unreachable(ip)) null else try {
        val s = Socket()
        s.connect(InetSocketAddress(ip, port), (secs * 1000).toInt())
        TcpPipe(s)
    } catch (x: Exception) {
        val why = when {
            x is java.net.SocketTimeoutException -> "no answer in ${secs.toInt()} s"
            x is java.net.NoRouteToHostException -> "no route to it from this device"
            x is java.net.ConnectException -> "refused or unreachable (${x.message})"
            else -> x.message ?: x.javaClass.simpleName
        }
        note("dial $ip", "connecting to $ip:$port failed: $why")
        null
    }

    private fun acceptLoop() {
        while (!stop) {
            val s: Socket = try { tcp.accept() } catch (x: Exception) { if (stop) return else continue }
            val ip = s.inetAddress?.hostAddress ?: ""
            if (blocked(ip)) { try { s.close() } catch (x: Exception) { }; continue }
            thread(isDaemon = true, name = "cb-serve") { serve(s, ip) }
        }
    }

    // A connection that does not become a member session counts as a failure, and an address with FAIL_LIMIT
    // failures in FAIL_WINDOW seconds is refused for that long (PROTOCOL.md section 8).
    private fun blocked(ip: String): Boolean = synchronized(fails) {
        val now = Session.now()
        val f = (fails[ip] ?: return false).filter { now - it < FAIL_WINDOW }.toMutableList()
        fails[ip] = f
        f.size >= FAIL_LIMIT
    }

    private fun serve(s: Socket, ip: String) {
        val pipe = try { TcpPipe(s) } catch (x: Exception) { return }
        try {
            e.handlePipe(pipe, false)
        } catch (x: Exception) {
        } finally {
            if (pipe.peerId == null && !pipe.pairing) {
                synchronized(fails) { fails.getOrPut(ip) { ArrayList() }.add(Session.now()) }
                if (blocked(ip)) e.log("refused", src = "network",
                    note = "$ip: $FAIL_LIMIT failed connections, refusing it for ${FAIL_WINDOW / 60} minutes")
            }
        }
    }

    override fun findInvite(ikey: ByteArray, timeout: Double): Pipe? {
        val tag = C.inviteTag(ikey)
        val got = CountDownLatch(1)
        var where: Pair<String, Int>? = null
        val w = Pair(tag) { ip: String, p: Int ->
            synchronized(got) { if (where == null) where = Pair(ip, p) }
            got.countDown()
        }
        waiters.add(w)
        try {
            if (!got.await((timeout * 1000).toLong(), TimeUnit.MILLISECONDS)) return null
        } finally {
            waiters.remove(w)
        }
        val a = synchronized(got) { where } ?: return null
        return tcp(a.first, a.second, 5.0)
    }

    companion object {
        const val MCAST = "239.255.77.66"
        const val PORT = 47866
        const val INTERVAL_MS = 2000L
        const val FAIL_LIMIT = 5
        const val FAIL_WINDOW = 600

        /** This machine's IPv4 addresses that other machines might reach (not loopback, not link-local). */
        fun localAddresses(): List<String> {
            val out = ArrayList<String>()
            try {
                for (n in NetworkInterface.getNetworkInterfaces()?.toList() ?: emptyList()) {
                    try {
                        if (!n.isUp || n.isLoopback) continue
                        for (a in n.inetAddresses.toList())
                            // 192.0.0.0/24 is a phone's own address for its carrier (464XLAT): no other machine reaches it
                            if (a is Inet4Address && !a.isLoopbackAddress && !a.isLinkLocalAddress && !a.hostAddress.orEmpty().startsWith("192.0.0."))
                                a.hostAddress?.let { if (it !in out) out.add(it) }
                    } catch (x: Exception) { }
                }
            } catch (x: Exception) { }
            return out
        }
    }
}
