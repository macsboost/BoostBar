// ClipBridge for Android. Copyright 2026 Mac McAlpine and macsboost incorporated (https://macsboost.com).
// PolyForm Noncommercial License 1.0.0; see ../NOTICE.md.
package com.macsboost.clipbridge.shell

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import com.macsboost.clipbridge.core.C
import com.macsboost.clipbridge.core.Lan
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/** Announces this phone on Bonjour (mDNS) with Android's own service, while it sends beacons: PROTOCOL.md section 3,
 *  Bonjour. An iPhone may not hear our beacons, so it looks for this and sends its own to the address it finds. Only a
 *  random name and the beacon port are told. */
class Bonjour(app: Context, private val log: (String) -> Unit) {
    companion object { const val TYPE = "_clipbridge._udp" }

    private val nsd = app.getSystemService(Context.NSD_SERVICE) as? NsdManager
    private var running: Listener? = null
    private var waitUntil = 0L
    private val said = HashSet<String>()

    private fun say(s: String) { if (synchronized(said) { said.add(s) }) log(s) }

    private inner class Listener : NsdManager.RegistrationListener {
        override fun onServiceRegistered(i: NsdServiceInfo) = say("announced on Bonjour")
        override fun onRegistrationFailed(i: NsdServiceInfo, code: Int) {
            say("not announced on Bonjour: Android says $code")
            synchronized(this@Bonjour) { if (running === this) { running = null; waitUntil = System.currentTimeMillis() + 30_000 } }
        }
        override fun onServiceUnregistered(i: NsdServiceInfo) {}
        override fun onUnregistrationFailed(i: NsdServiceInfo, code: Int) {}
    }

    /** Called at every beacon: should this phone be announced now? */
    @Synchronized
    fun want(on: Boolean) {
        val n = nsd ?: return
        val now = running
        try {
            if (on && now == null && System.currentTimeMillis() >= waitUntil) {
                val l = Listener()
                running = l
                n.registerService(NsdServiceInfo().apply {
                    serviceName = "cb-" + C.hex(C.randomBytes(4))        // new each time, so it says nothing about the phone
                    serviceType = TYPE
                    port = Lan.PORT
                }, NsdManager.PROTOCOL_DNS_SD, l)
            } else if (!on && now != null) {
                running = null
                n.unregisterService(now)
            }
        } catch (x: Exception) {
            running = null
            waitUntil = System.currentTimeMillis() + 30_000
            say("not announced on Bonjour: ${x.message ?: x.javaClass.simpleName}")
        }
    }

    /** For the self-test: announces, and looks for it with Android's own search. A sentence with what happened; no failure,
     *  since a phone may have no network. */
    fun check(): String {
        val n = nsd ?: return "this phone has no Bonjour service"
        val name = "cb-" + C.hex(C.randomBytes(4))
        val up = CountDownLatch(1)
        val found = CountDownLatch(1)
        var failed = ""
        val reg = object : NsdManager.RegistrationListener {
            override fun onServiceRegistered(i: NsdServiceInfo) = up.countDown()
            override fun onRegistrationFailed(i: NsdServiceInfo, code: Int) { failed = " (Android says $code)" }
            override fun onServiceUnregistered(i: NsdServiceInfo) {}
            override fun onUnregistrationFailed(i: NsdServiceInfo, code: Int) {}
        }
        val look = object : NsdManager.DiscoveryListener {
            override fun onServiceFound(i: NsdServiceInfo) { if (i.serviceName == name) found.countDown() }
            override fun onServiceLost(i: NsdServiceInfo) {}
            override fun onDiscoveryStarted(t: String) {}
            override fun onDiscoveryStopped(t: String) {}
            override fun onStartDiscoveryFailed(t: String, code: Int) {}
            override fun onStopDiscoveryFailed(t: String, code: Int) {}
        }
        try {
            n.registerService(NsdServiceInfo().apply { serviceName = name; serviceType = TYPE; port = Lan.PORT }, NsdManager.PROTOCOL_DNS_SD, reg)
            if (!up.await(10, TimeUnit.SECONDS)) return "not announced$failed"
            n.discoverServices(TYPE, NsdManager.PROTOCOL_DNS_SD, look)
            val seen = found.await(15, TimeUnit.SECONDS)
            try { n.stopServiceDiscovery(look) } catch (x: Exception) { }
            n.unregisterService(reg)
            return if (seen) "announced and found again" else "announced, not found again"
        } catch (x: Exception) {
            return "failed: ${x.message ?: x.javaClass.simpleName}"
        }
    }
}
