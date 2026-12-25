// ClipBridge for Android. Copyright 2026 Mac McAlpine and macsboost incorporated (https://macsboost.com).
// PolyForm Noncommercial License 1.0.0; see ../NOTICE.md.
package com.macsboost.clipbridge.shell

import android.app.Activity
import android.content.Context
import android.widget.LinearLayout
import com.macsboost.clipbridge.core.Engine
import com.macsboost.clipbridge.core.Transfer

/** The app around ClipBridge's Android shell. Two apps use the same shell, so neither falls behind the other: BoostBar
 *  (android/app, ClipHost.kt) and the standalone ClipBridge (clipbridge/android/app, ClipApp.kt). */
interface ShellHost {
    /** The app's id; the clipboard's provider is this and ".clip". */
    val id: String
    val name: String
    /** Said after ClipBridge at the top of the page: whose it is, in an app of its own. */
    val by: String get() = ""
    val version: String
    val debug: Boolean
    /** ClipBridge's page, for the notification. */
    val page: Class<out Activity>
    /** The app's privacy policy, linked under Advanced, About (Google Play asks for the link inside the app too). */
    val privacy: String? get() = null

    /** Whether ClipBridge is switched on. Off: no engine, no network, no notification. */
    fun on(c: Context): Boolean
    /** Before the engine is made. */
    fun prepare(app: Context) {}
    /** Once, when the engine starts. */
    fun attach(e: Engine) {}
    fun transfer(t: Transfer) {}

    /** The app's own part of ClipBridge's page: under its title, and first in Advanced. */
    fun top(page: ClipBridgeActivity, into: LinearLayout) {}
    fun advanced(page: ClipBridgeActivity) {}
    /** The page was brought up to date. */
    fun refresh(page: ClipBridgeActivity) {}
}

object Shell {
    /** Set by the app before anything else runs (its Application's attachBaseContext). */
    lateinit var host: ShellHost
}
