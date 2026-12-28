// ClipBridge for Android. Copyright 2026 Mac McAlpine and macsboost incorporated (https://macsboost.com).
// PolyForm Noncommercial License 1.0.0; see ../NOTICE.md.
package com.macsboost.clipbridge.core

import java.net.DatagramPacket
import java.net.Inet4Address
import java.net.Inet6Address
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
    /** Key pairing: a connection to a machine whose pairing screen is open, or null. */
    fun dial(ip: String, port: Int): Pipe?
    /** Key pairing over Bluetooth: joins on this service id (the pair's), or null. The network has none. */
    fun findHold(uuid: String, timeout: Double): Pipe? = null
    /** A nudge (Engine.nudge): the network sends its beacons now and lifts its pause before redialing. */
    fun callOut() {}
    /** Connect to a member at an address it gave in a `where` note. */
    fun connect(ip: String, port: Int)
    fun close()
}

/** Local network transport: a small UDP beacon so members find each other, and TCP for the data (PROTOCOL.md section 3).
 *  Beacon (19 bytes, every 2 s, to multicast 239.255.77.66 and broadcast, and to ff02::7766 on every interface with an
 *  IPv6 link-local address, port 47866):
 *    "CBR1" | type (1 group, 2 invite, 3 pairing screen open) | tag (8) | TCP port (u16 BE) | instance (4)
 *  Every beacon heard is answered with this machine's own, sent straight back. Mirrors clipbridge/linux/clipbridge/lan.py.
 *  [ipv4] false leaves IPv4 out (the interop test of an IPv6-only network). */
class Lan(private val e: Engine, private val port: Int = PORT, private val loopbackOnly: Boolean = false,
          private val ipv4: Boolean = true) : Transport {
    override val kind = "network"
    private val instance = C.randomBytes(4)
    private val active = ConcurrentHashMap<String, Any>()       // "ip:port" -> "up", or the time it last ended
    private val failed = ConcurrentHashMap<String, Double>()    // "ip:port" -> when a connection to it last failed
    private val heard = ConcurrentHashMap<String, ConcurrentHashMap<String, Double>>()  // instance -> "ip:port" -> when
    private val waiters = CopyOnWriteArrayList<Pair<ByteArray, (String, Int) -> Unit>>()
    @Volatile private var stop = false
    /** Told at every beacon whether this machine has any to send: the app then announces it on Bonjour, for iPhones. */
    @Volatile var announce: ((Boolean) -> Unit)? = null
    private val tcps = ArrayList<ServerSocket>()
    val tcpPort: Int
    private val udp: MulticastSocket
    private val group = InetAddress.getByName(MCAST)
    private val group6 = InetAddress.getByName(MCAST6)
    private val allNodes = InetAddress.getByName("ff02::1")
    private var allNodesAt = 0.0
    private val joined = HashSet<String>()
    private val joined6 = HashSet<String>()
    @Volatile private var ifaces: List<NetworkInterface> = emptyList()      // with IPv4: multicast and broadcast
    @Volatile private var ifaces6: List<NetworkInterface> = emptyList()     // with an IPv6 link-local address
    private var ifacesAt = 0.0
    private val wake = Object()                 // declared before init: the threads started there use it
    private var dirty = false
    private val replied = ConcurrentHashMap<String, Double>()   // ip -> when this machine last answered its beacon
    private val said = ConcurrentHashMap<String, Double>()      // what the log last said -> when, so it says it once a minute
    private var ifacesSaid = ""

    init {
        // TCP on both families, same port: the wildcard socket is dual-stack on Android and on a JVM with IPv6; on the
        // loopback (tests) 127.0.0.1 and ::1 take one socket each.
        if (loopbackOnly) {
            var p = port
            if (ipv4) {
                val t = try { server(p, InetAddress.getByName("127.0.0.1")) } catch (x: Exception) { server(0, InetAddress.getByName("127.0.0.1")) }
                tcps.add(t); p = t.localPort
            }
            if (hasIpv6()) {
                val t = try { server(p, InetAddress.getByName("::1")) } catch (x: Exception) { if (ipv4) null else server(0, InetAddress.getByName("::1")) }
                if (t != null) tcps.add(t)
            }
        } else {
            tcps.add(try { server(port, null) } catch (x: Exception) { server(0, null) })
        }
        if (tcps.isEmpty()) throw java.io.IOException("no network family to listen on")
        tcpPort = tcps[0].localPort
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
        for (t in tcps) thread(isDaemon = true, name = "cb-accept") { acceptLoop(t) }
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
        announce?.invoke(false)
        for (t in tcps) try { t.close() } catch (x: Exception) { }
        try { udp.close() } catch (x: Exception) { }
    }

    // A change wakes the beacon thread, which sends at once. Nothing is sent on the caller's thread: on Android the
    // caller may be the main thread, which must not touch the network.
    private fun kick() = synchronized(wake) { dirty = true; wake.notifyAll() }
    override fun groupChanged() = kick()
    /** A nudge (Engine.nudge): beacons now, and the 10 s pause before redialing an address whose connection just ended
     *  or failed is lifted, so a member's next beacon or answer is dialed at once. */
    override fun callOut() { active.entries.removeAll { it.value is Double }; kick() }
    override fun inviteChanged() = kick()

    // ---- interfaces ----------------------------------------------------------------------------------------
    /** The interfaces beacons go out on, joined to the multicast group. Looked at again every 10 s, since a phone
     *  changes networks. */
    private fun refreshInterfaces(force: Boolean = false) {
        val now = Session.now()
        if (!force && now - ifacesAt < 10) return
        ifacesAt = now
        val found = ArrayList<NetworkInterface>()
        val found6 = ArrayList<NetworkInterface>()
        try {
            for (n in NetworkInterface.getNetworkInterfaces()?.toList() ?: emptyList()) {
                try {
                    if (!n.isUp) continue
                    if (n.isLoopback != loopbackOnly) continue
                    val addrs = n.inetAddresses.toList()
                    if (ipv4 && addrs.any { it is Inet4Address }) {
                        found.add(n)
                        if (joined.add(n.name)) {
                            try { udp.joinGroup(InetSocketAddress(group, port), n) } catch (x: Exception) { }
                        }
                    }
                    // IPv6: interfaces with a link-local address (the loopback's ::1 in tests)
                    if (addrs.any { it is Inet6Address && (it.isLinkLocalAddress || (loopbackOnly && it.isLoopbackAddress)) } &&
                        (loopbackOnly || !notLocal(n))) {
                        found6.add(n)
                        if (joined6.add(n.name)) {
                            try { udp.joinGroup(InetSocketAddress(group6, port), n) } catch (x: Exception) { }
                        }
                    }
                } catch (x: Exception) { }
            }
        } catch (x: Exception) { }
        joined.retainAll(found.map { it.name }.toSet())
        joined6.retainAll(found6.map { it.name }.toSet())
        ifaces = found
        ifaces6 = found6
        // Said in the log when it changes: which networks the beacons go out on (a phone may not show apps every one).
        val said = (found.map { n -> n.name + " " + n.inetAddresses.toList().filterIsInstance<Inet4Address>().joinToString(" ") { it.hostAddress ?: "" } } +
            found6.map { n -> n.name + " IPv6" }).joinToString(", ")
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
        if (stop) return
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
        announce?.invoke(pkts.isNotEmpty())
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
        if (!loopbackOnly && ipv4) {
            val all = try { InetAddress.getByName("255.255.255.255") } catch (x: Exception) { null }
            if (all != null) for (p in pkts) try { udp.send(DatagramPacket(p, p.size, all, port)) } catch (x: Exception) { }
        }
        // IPv6: the group, scoped to each interface (a link-local group means nothing without one)
        // and every 10 s the all-nodes group, which every IPv6 machine receives without joining anything
        val groups = ArrayList<InetAddress>().apply { add(group6) }
        if (Session.now() - allNodesAt >= 10) { allNodesAt = Session.now(); groups.add(allNodes) }
        for (n in ifaces6) for (g in groups) {
            val to = try { Inet6Address.getByAddress(null, g.address, n) } catch (x: Exception) { continue }
            for (p in pkts) try { udp.send(DatagramPacket(p, p.size, to, port)) } catch (x: Exception) { }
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
                val ip = norm(pk.address?.hostAddress ?: continue)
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
                        if ((-1L..1L).any { C.groupTag(secret, w + it).contentEquals(tag) }) {
                            val h = C.hex(inst)
                            val rec = heard.getOrPut(h) { ConcurrentHashMap() }
                            rec["$ip|$p"] = Session.now()
                            if (heard.size > 64) heard.entries.removeAll { r -> (r.value.values.maxOrNull() ?: 0.0) < Session.now() - 120 }
                            maybeConnect(ip, p, h)
                        }
                    }
                }
            } catch (x: Exception) { }
        }
    }

    // ---- connections ---------------------------------------------------------------------------------------
    private fun maybeConnect(ip: String, p: Int, inst: String? = null) {
        if (unreachable(ip)) return
        val key = "$ip|$p"
        synchronized(active) {
            val st = active[key]
            if (st == "up" || (st is Double && Session.now() - st < 10)) return
            if (e.networkLinkTo(Pair(ip, p))) return             // already connected to that address, whoever dialed
            if (inst != null) {
                val now = Session.now()
                for ((k, t) in heard[inst] ?: emptyMap<String, Double>()) {
                    if (k == key) continue
                    val kip = k.substringBeforeLast('|')
                    val kp = k.substringAfterLast('|').toIntOrNull() ?: continue
                    if (active[k] == "up" || e.networkLinkTo(Pair(kip, kp))) return  // linked at its other address
                    // IPv4 is preferred while it works: the same machine heard on IPv4 just now waits for that
                    if (isV6(ip) && !isV6(kip) && !isXlat(kip) && now - t < PREFER_V4 && now - (failed[k] ?: 0.0) > 30) return
                }
            }
            active[key] = "up"
        }
        thread(isDaemon = true, name = "cb-dial") {
            try {
                val pipe = tcp(ip, p, 5.0)
                if (pipe != null) {
                    pipe.remoteListen = Pair(ip, p)
                    e.handlePipe(pipe, true)
                } else failed[key] = Session.now()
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
        if (!isXlat(ip)) return false
        note("ipv6only $ip", "not connecting to $ip: a stand-in address on an IPv6-only network; its IPv6 address is used")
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
        note("dial $ip", "connecting to ${hostPort(ip, port)} failed: $why")
        null
    }

    private fun acceptLoop(tcp: ServerSocket) {
        while (!stop) {
            val s: Socket = try { tcp.accept() } catch (x: Exception) { if (stop) return else continue }
            val ip = bare(norm(s.inetAddress?.hostAddress ?: ""))
            if (blocked(ip)) { try { s.close() } catch (x: Exception) { }; continue }
            thread(isDaemon = true, name = "cb-serve") { serve(s, ip) }
        }
    }

    // A connection that does not become a member session counts as a failure; see Refusals (PROTOCOL.md section 8).
    private val refusals = Refusals(FAIL_LIMIT, FAIL_WINDOW.toDouble())
    private fun blocked(ip: String) = refusals.blocked(ip, Session.now())

    private fun serve(s: Socket, ip: String) {
        val pipe = try { TcpPipe(s) } catch (x: Exception) { return }
        try {
            e.handlePipe(pipe, false)
        } catch (x: Exception) {
        } finally {
            if (pipe.peerId == null && !pipe.pairing) {
                if (refusals.failed(ip, Session.now())) e.log("refused", src = "network",
                    note = "$ip: $FAIL_LIMIT failed connections, refusing it for ${FAIL_WINDOW / 60} minutes")
            }
        }
    }

    override fun findInvite(ikey: ByteArray, timeout: Double): Pipe? {
        val tag = C.inviteTag(ikey)
        val got = CountDownLatch(1)
        val where = ArrayList<Pair<String, Int>>()
        val w = Pair(tag) { ip: String, p: Int ->
            if (!isXlat(ip)) {
                synchronized(where) { if (Pair(ip, p) !in where) where.add(Pair(ip, p)) }
                got.countDown()
            }
        }
        waiters.add(w)
        try {
            if (!got.await((timeout * 1000).toLong(), TimeUnit.MILLISECONDS)) return null
            Thread.sleep(300)                       // the same beacon may come on the other family too
        } finally {
            waiters.remove(w)
        }
        val cands = synchronized(where) { where.sortedBy { if (isV6(it.first)) 1 else 0 } }   // IPv4 first
        for (a in cands) tcp(a.first, a.second, 5.0)?.let { return it }
        return null
    }

    companion object {
        const val MCAST = "239.255.77.66"
        const val MCAST6 = "ff02::7766"
        const val PORT = 47866
        const val INTERVAL_MS = 2000L
        const val PREFER_V4 = 6.0       // an IPv6 address waits if the same machine's IPv4 beacon came this recently

        fun hasIpv6(): Boolean = try {
            java.net.DatagramSocket(InetSocketAddress(InetAddress.getByName("::1"), 0)).close(); true
        } catch (x: Throwable) { false }

        fun isV6(ip: String) = ip.contains(':')
        /** Never a local network to find machines on: cellular data (rmnet, ccmni), tunnels and VPNs, the system's
         *  dummy interface. Beacons there reach no one and may count against a data plan. */
        fun notLocal(n: NetworkInterface): Boolean {
            val name = n.name ?: return true
            if (listOf("rmnet", "r_rmnet", "ccmni", "dummy", "tun", "ppp", "ipsec", "clat", "v4-", "wwan", "pdp").any { name.startsWith(it) }) return true
            return try { n.isPointToPoint } catch (x: Exception) { false }
        }
        /** 192.0.0.0/24: 464XLAT stand-ins on IPv6-only networks; beacons come from them but TCP can't reach them. */
        fun isXlat(ip: String) = ip.startsWith("192.0.0.")
        /** An IPv4-mapped IPv6 address read as the IPv4 address it holds. */
        fun norm(ip: String) = if (ip.startsWith("::ffff:") && ip.contains('.')) ip.substring(7)
            else if (ip.startsWith("0:0:0:0:0:ffff:") && ip.contains('.')) ip.substring(15) else ip
        /** Without its interface: failures are counted per address. */
        fun bare(ip: String) = ip.substringBefore('%')
        fun hostPort(ip: String, port: Int) = if (isV6(ip)) "[$ip]:$port" else "$ip:$port"

        /** (ip, port) from "a.b.c.d:port" or "[v6]:port" in a `where` note, or null. Link-local, loopback and
         *  multicast IPv6 are refused (meaningless off one interface), and so is 192.0.0.0/24. */
        fun parseHostPort(a: Any?): Pair<String, Int>? {
            if (a !is String || a.length >= 64) return null
            if (a.startsWith("[")) {
                val end = a.indexOf("]:")
                if (end < 0) return null
                val host = a.substring(1, end)
                val p = a.substring(end + 2).takeIf { it.isNotEmpty() && it.length <= 5 && it.all { c -> c in '0'..'9' } }?.toInt() ?: return null
                if (p !in 1..65535 || host.isEmpty() || !host.all { it in "0123456789abcdefABCDEF:." }) return null
                val ad = try { InetAddress.getByName(host) } catch (x: Exception) { return null }
                if (ad !is Inet6Address || ad.isLinkLocalAddress || ad.isLoopbackAddress || ad.isMulticastAddress || ad.isAnyLocalAddress) return null
                return Pair(host, p)
            }
            if (a.count { it == ':' } != 1) return null
            val host = a.substringBefore(':')
            val p = a.substringAfter(':').takeIf { it.isNotEmpty() && it.length <= 5 && it.all { c -> c in '0'..'9' } }?.toInt() ?: return null
            if (host.isEmpty() || p !in 1..65535 || isXlat(host)) return null
            return Pair(host, p)
        }

        /** This machine's IPv6 addresses others on its networks might reach: global and unique-local, at most 4. */
        fun localAddresses6(): List<String> {
            val out = ArrayList<String>()
            try {
                for (n in NetworkInterface.getNetworkInterfaces()?.toList() ?: emptyList()) {
                    try {
                        if (!n.isUp || n.isLoopback) continue
                        for (a in n.inetAddresses.toList()) {
                            if (a !is Inet6Address || a.isLinkLocalAddress || a.isLoopbackAddress || a.isSiteLocalAddress ||
                                a.isMulticastAddress || a.isAnyLocalAddress) continue
                            val s = bare(a.hostAddress ?: continue)
                            if (s !in out) out.add(s)
                        }
                    } catch (x: Exception) { }
                }
            } catch (x: Exception) { }
            return out.take(4)
        }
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

/** An address with `limit` failed connections within `window` seconds is refused for the `window` seconds after the
 *  last of them, closed on arrival with no handshake; then it starts again from none. (Until Dec 21 the window slid
 *  along with the oldest failure, so after the first block every try got in again.) */
class Refusals(private val limit: Int, private val window: Double) {
    private val fails = HashMap<String, MutableList<Double>>()   // ip -> times of connections that became nothing
    private val until = HashMap<String, Double>()                // ip -> when its refusal ends

    @Synchronized fun blocked(ip: String, now: Double): Boolean {
        val u = until[ip] ?: return false
        if (now < u) return true
        until.remove(ip)
        return false
    }

    /** Counts a failed connection from `ip`; true when it starts a block. */
    @Synchronized fun failed(ip: String, now: Double): Boolean {
        val f = (fails[ip] ?: ArrayList()).filter { now - it < window }.toMutableList()
        f.add(now)
        if (f.size >= limit) { until[ip] = now + window; fails[ip] = ArrayList(); return true }
        fails[ip] = f
        return false
    }
}
