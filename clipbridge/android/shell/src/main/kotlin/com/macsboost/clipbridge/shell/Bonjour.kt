// ClipBridge for Android. Copyright 2026 Mac McAlpine and macsboost incorporated (https://macsboost.com).
// PolyForm Noncommercial License 1.0.0; see ../NOTICE.md.
package com.macsboost.clipbridge.shell

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import com.macsboost.clipbridge.core.C
import com.macsboost.clipbridge.core.Lan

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
}
