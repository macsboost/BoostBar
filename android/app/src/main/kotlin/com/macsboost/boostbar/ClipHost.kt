// BoostBar for Android. Copyright (c) 2026 Mac McAlpine / MacsBoost. MIT License (see the LICENSE file at the top).
package com.macsboost.boostbar

import android.content.Context
import android.content.Intent
import android.util.Log
import com.macsboost.clipbridge.shell.Bridge
import com.macsboost.clipbridge.shell.BridgeService
import com.macsboost.clipbridge.shell.ClipBridgeActivity
import com.macsboost.clipbridge.shell.SendActivity
import com.macsboost.clipbridge.shell.Shell
import com.macsboost.clipbridge.shell.ShellHost
import com.macsboost.boostbar.lights.LightEngine
import com.macsboost.boostbar.lights.LightSettings
import com.macsboost.boostbar.lights.LightsSync
import com.macsboost.clipbridge.core.Engine
import com.macsboost.clipbridge.core.Transfer

/** ClipBridge inside BoostBar: whether it is switched on, the paperclip's state for the bar, and the holiday lights
 *  kept in step with the person's other machines (docs/lights-sync.md): the lights come from UTC time and the
 *  settings alone, and only the settings travel, over the ClipBridge links. ClipBridge's own
 *  code is in clipbridge/android/shell (its Android side) and clipbridge/android/core, shared with the standalone app. */
object ClipHost : Bridge.Listener, Hub.Listener, ShellHost {
    override val id = BuildConfig.APPLICATION_ID
    override val name = "BoostBar for Android"
    override val version = BuildConfig.VERSION_NAME
    override val debug = BuildConfig.DEBUG
    override val page = ClipBridgeActivity::class.java
    override fun prepare(app: Context) = Hub.init(app)

    private var sync: LightsSync? = null
    private var groupId = ""
    private var ticking = false

    override fun on(c: Context): Boolean = c.applicationContext.getSharedPreferences("clipbridge", Context.MODE_PRIVATE).getBoolean("on", false)

    /** Switch ClipBridge on or off for this phone. Off: nothing is sent or received and its notification goes. */
    fun setOn(c: Context, on: Boolean) {
        val app = c.applicationContext
        app.getSharedPreferences("clipbridge", Context.MODE_PRIVATE).edit().putBoolean("on", on).apply()
        if (on) { BridgeService.start(app); Bridge.io { if (it.paused) it.setPaused(false) } }
        else {
            Bridge.io { if (!it.paused) it.setPaused(true) }
            try { app.stopService(Intent(app, BridgeService::class.java)) } catch (x: Exception) { }
        }
        onState()
    }

    /** Send what is on the clipboard (Android lets only the app in front read it, so this opens the brief send screen). */
    fun sendClipboard(c: Context) {
        if (!on(c)) return
        try { c.startActivity(Intent(c, SendActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) }
        catch (x: Exception) { Log.w(Hub.TAG, "the send screen could not be opened from here", x) }
    }

    /** Called once when ClipBridge's engine starts. */
    override fun attach(e: Engine) {
        e.onPeerUp = { peer -> Hub.main.post { ready(e)?.peerUp(peer, mine()) } }
        e.onPeerDown = { peer -> Hub.main.post { sync?.peerDown(peer) } }
        e.onExt = { peer, ns, body -> if (ns == LightsSync.NS) Hub.main.post { ready(e)?.onMessage(peer, body) } }
        Bridge.add(this); Hub.add(this)
        Hub.main.post { onState(); if (!ticking) { ticking = true; tick() } }
    }

    private fun tick() {
        val e = Bridge.engine
        if (e != null) try { ready(e)?.let { onConfig(); it.tick() } } catch (x: Exception) { Log.w(Hub.TAG, "lights sync", x) }
        Hub.main.postDelayed({ tick() }, if (Hub.drawing) 100L else 1000L)
    }

    /** The sync for the group this phone is in now (a new one if the group changed; none without a group). */
    private fun ready(e: Engine): LightsSync? {
        val gid = e.group?.get("id") as? String ?: ""
        if (gid.isEmpty() || !Hub.cfg.sync) { sync = null; groupId = ""; return null }
        if (sync == null || gid != groupId) {
            groupId = gid
            val p = Hub.app.getSharedPreferences("lightsync", Context.MODE_PRIVATE)
            val saved = if (p.getString("group", "") == gid) LightSettings.fromMap(p.all) else null
            sync = LightsSync(e.myId, { System.currentTimeMillis() },           // UTC: the only clock
                { peer, body -> e.sendExt(LightsSync.NS, body, peer) },
                { s -> take(s) }, saved)
            lastSaved = saved?.n ?: 0
            // members already linked (the sync was just made, or switched back on)
            for (m in e.members()) { val id = m["id"] as? String ?: continue; if (e.hasSession(id)) sync?.peerUp(id, mine()) }
        }
        return sync
    }

    private var lastSaved = 0L
    private fun mine(): LightSettings {
        val c = Hub.cfg
        return LightSettings(0, "", c.power, c.pattern.ordinal, c.palette.ordinal, Math.round(c.speed * 100).toInt().coerceIn(10, 100), Math.round(c.intensity * 100).toInt().coerceIn(10, 100), 0,
            c.bulb.ordinal, Math.round(c.glow).toInt().coerceIn(0, 100))
    }

    /** Settings changed on another machine: make them this phone's. */
    private fun take(s: LightSettings) {
        val c = Hub.cfg
        c.power = s.on
        c.pattern = com.macsboost.boostbar.lights.LightPattern.values()[s.pattern.coerceIn(0, 8)]
        c.palette = com.macsboost.boostbar.lights.LightPalette.values()[s.palette.coerceIn(0, 11)]
        c.speed = s.speed / 100.0; c.intensity = s.intensity / 100.0
        // the bulb's look, when the sender shares it; placement, bulb size, spacing and this phone's own strings stay
        if (s.bulb >= 0) c.bulb = com.macsboost.boostbar.lights.BulbType.values()[s.bulb.coerceIn(0, 6)]
        if (s.glow >= 0) c.glow = s.glow.toDouble()
        Hub.changed()
    }

    /** This phone's light settings may have changed: tell the sync (it sends only a real change, once it has rested). */
    override fun onConfig() {
        val s = sync ?: return
        val m = mine()
        s.local(m.on, m.pattern, m.palette, m.speed, m.intensity, m.bulb, m.glow)
        val l = s.latest
        if (l.n != lastSaved) {
            lastSaved = l.n
            val e = Hub.app.getSharedPreferences("lightsync", Context.MODE_PRIVATE).edit().clear().putString("group", groupId)
            for ((k, v) in l.toMap()) when (v) { is Boolean -> e.putBoolean(k, v); is Number -> e.putLong(k, v.toLong()); is String -> e.putString(k, v) }
            e.apply()
        }
    }

    /** The shared string to show now, or null for this phone's own lights. */
    fun shared(): LightEngine? {
        val s = sync ?: return null
        return if (Hub.cfg.sync && s.active) s.engine() else null
    }

    /** How many of the person's other machines the lights are in step with right now. */
    fun inStep(): Boolean = sync?.active == true && Hub.cfg.sync

    // the paperclip in the bar
    override fun onState() {
        val e = Bridge.engine
        val isOn = on(Hub.app)
        Hub.readings.clipOn = isOn
        // ClipBridge on: the paperclip goes on every bar (once; after that it is the person's own setting, as on the Mac)
        if (isOn && !Hub.cfg.clipDefaulted) {
            val c = Hub.cfg
            c.home.clip = true; c.apps.clip = true; c.lock.clip = true; c.clipDefaulted = true
            Hub.main.post { Hub.changed() }
        }
        if (!isOn && Hub.cfg.clipDefaulted) { Hub.cfg.clipDefaulted = false; Hub.main.post { Hub.changed() } }   // on again: on again
        Hub.readings.clip = when {
            e == null || !on(Hub.app) || e.group == null -> 0
            e.paused -> 2
            else -> 1
        }
        Hub.readings.clipBang = e != null && on(Hub.app) && e.notDelivered() != null    // December 2026
    }

    override fun transfer(t: Transfer) {
        // December 2026: the clip fills only for a copy that has been moving for over 0.3 s
        val shown = t.state == "active" && com.macsboost.clipbridge.core.Session.now() - t.started > 0.3
        Hub.readings.clipProgress = if (shown) t.fraction.toFloat() else -1f
        Hub.readings.clipSending = t.direction == "send"
        if (t.state != "active") Hub.main.postDelayed({ Hub.readings.clipProgress = -1f }, 400)
    }
}

/** Tells ClipBridge's shell which app it is in, before anything of it runs. */
class BoostApp : android.app.Application() {
    override fun attachBaseContext(base: Context) {
        super.attachBaseContext(base)
        Shell.host = ClipHost
    }
}
