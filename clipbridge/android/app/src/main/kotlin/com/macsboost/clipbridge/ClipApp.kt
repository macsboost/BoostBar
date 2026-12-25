// ClipBridge for Android. Copyright 2026 Mac McAlpine and macsboost incorporated (https://macsboost.com).
// PolyForm Noncommercial License 1.0.0; see ../NOTICE.md.
package com.macsboost.clipbridge

import android.app.AlertDialog
import android.app.Application
import android.content.Context
import android.content.Intent
import android.content.res.Configuration
import android.net.Uri
import android.os.Bundle
import android.provider.Settings
import android.util.Log
import android.view.ViewGroup
import android.widget.Button
import android.widget.LinearLayout
import com.macsboost.clipbridge.core.Engine
import com.macsboost.clipbridge.core.Transfer
import com.macsboost.clipbridge.shell.Bridge
import com.macsboost.clipbridge.shell.BridgeService
import com.macsboost.clipbridge.shell.ClipBridgeActivity
import com.macsboost.clipbridge.shell.Shell
import com.macsboost.clipbridge.shell.ShellHost
import com.macsboost.clipbridge.shell.button
import com.macsboost.clipbridge.shell.dp
import com.macsboost.clipbridge.shell.label
import com.macsboost.clipbridge.shell.margins

private const val MATCH = ViewGroup.LayoutParams.MATCH_PARENT
private const val WRAP = ViewGroup.LayoutParams.WRAP_CONTENT
private const val BOOSTBAR = "com.macsboost.boostbar"

/** The standalone app: ClipBridge's shell, plus About and the paperclip over other apps. */
class ClipApp : Application() {
    override fun attachBaseContext(base: Context) {
        super.attachBaseContext(base)
        Shell.host = Host
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        Paperclip.turned()                           // the phone was turned: the paperclip keeps its place on the new shape
    }
}

object Host : ShellHost {
    override val id = BuildConfig.APPLICATION_ID
    override val name = "ClipBridge for Android"
    override val by = " by BoostBar"
    override val version = BuildConfig.VERSION_NAME
    override val debug = BuildConfig.DEBUG
    override val page = MainActivity::class.java
    override val privacy = "https://biz-cord.com/boostbar/privacy"

    fun prefs(c: Context) = c.applicationContext.getSharedPreferences("clipbridge", Context.MODE_PRIVATE)

    fun hasBoostBar(c: Context) = try { c.packageManager.getPackageInfo(BOOSTBAR, 0); true } catch (x: Exception) { false }

    /** On, unless BoostBar (which has ClipBridge in it) is on this phone too and the person hasn't chosen this app: both
     *  at once would put one phone in the group as two machines. */
    override fun on(c: Context) = !hasBoostBar(c) || prefs(c).getString("use", "") == "here"

    override fun attach(e: Engine) {
        Bridge.add(Paperclip)
        Bridge.main.post { Paperclip.sync(Paperclip.app ?: return@post) }
    }

    override fun prepare(app: Context) { Paperclip.app = app }
    override fun transfer(t: Transfer) = Paperclip.transfer(t)

    override fun top(page: ClipBridgeActivity, into: LinearLayout) {
        into.addView(GlareButton(page, "About ClipBridge") { about(page) }, page.run { margins(MATCH, WRAP, top = dp(6)) })
    }

    /** MacsBoost's About page in the browser: Shop at Amazon, and Buy Mac an Energy Drink. */
    private fun about(c: Context) {
        val url = "https://biz-cord.com/boostbar/about.html?ref=clipbridge&app=ClipBridge&from=app&platform=android&v=" + version
        try { c.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url))) } catch (x: Exception) { Log.w(Bridge.TAG, "no browser for the About page", x) }
    }

    private var clipButton: Button? = null

    override fun advanced(page: ClipBridgeActivity) = page.section("Paperclip") {
        val b = page.button("") { if (Paperclip.showing()) Paperclip.setOn(page, false) else Paperclip.turnOn(page); refresh(page) }
        clipButton = b
        addView(b, margins(MATCH, WRAP, top = page.dp(6)))
        addView(page.label("Floats over your other apps. Tap it to send what you copied, hold it to open ClipBridge, drag it to move it.", 13f,
            android.graphics.Color.rgb(150, 158, 170)))
        refresh(page)
    }

    override fun refresh(page: ClipBridgeActivity) {
        val on = Paperclip.on(page) && Paperclip.allowed(page)
        clipButton?.text = if (on) "Paperclip over apps: On" else "Paperclip over apps: Off"
        Paperclip.sync(page)
        // once, when the phone has its first machine: the paperclip is the easy way to send, and it is easy to miss
        val p = prefs(page)
        if (!page.demo && !on && !p.getBoolean("paperclip_offered", false) && Bridge.engine?.members()?.isNotEmpty() == true && !page.isFinishing) {
            p.edit().putBoolean("paperclip_offered", true).apply()
            AlertDialog.Builder(page).setTitle("Put the paperclip on your screen?")
                .setMessage("It floats over your other apps: tap it to send what you copied. Android asks you to allow it. You can turn it off under Advanced.")
                .setPositiveButton("Show it") { _, _ -> Paperclip.turnOn(page) }
                .setNegativeButton("Not now", null).show()
        }
    }
}

class MainActivity : ClipBridgeActivity() {
    private var asking: AlertDialog? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        // the build's emulator check of the paperclip (debug builds only)
        if (BuildConfig.DEBUG && intent?.getBooleanExtra("paperclip", false) == true) Paperclip.setOn(this, true)
        super.onCreate(savedInstanceState)
    }

    override fun onStart() {
        super.onStart()
        Paperclip.sync(this)
        if (!Host.on(this) && asking?.isShowing != true) asking = AlertDialog.Builder(this).setTitle("BoostBar already has ClipBridge")
            .setMessage("Use ClipBridge in one app, not both: with both on, this phone would join your group as two machines.")
            .setPositiveButton("Use BoostBar's") { _, _ ->
                packageManager.getLaunchIntentForPackage(BOOSTBAR)?.let { try { startActivity(it) } catch (x: Exception) { } }
                finish()
            }
            .setNegativeButton("Use this app") { _, _ ->
                Host.prefs(this).edit().putString("use", "here").apply()
                BridgeService.start(this)
            }
            .setCancelable(false).show()
    }

    override fun onStop() { asking?.dismiss(); asking = null; super.onStop() }
}

/** The Quick Settings tile, under this app's own name (see the shell's manifest). */
class SendTileService : com.macsboost.clipbridge.shell.SendTileService()
