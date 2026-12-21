// BoostBar for Android. Copyright (c) 2026 Mac McAlpine / MacsBoost. MIT License (see the LICENSE file at the top).
package com.macsboost.boostbar

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService
import android.widget.RemoteViews
import com.macsboost.boostbar.lights.Pieces
import com.macsboost.boostbar.lights.Place

/** What the widgets, the tile and the notification can ask for. All of it happens in the background. */
class Control : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        Hub.init(context)
        val cfg = Hub.cfg
        when (val a = intent.action ?: return) {
            TOGGLE -> Hub.flipFromOutside()
            SNOW -> { cfg.home.snow = !cfg.home.snow; Hub.changed() }
            HIDE -> { cfg.hideUntil = System.currentTimeMillis() + 3_600_000L; Hub.changed() }
            APPS_OFF -> { cfg.apps = Pieces(lights = 0); cfg.hideUntil = 0; Hub.changed() }
            APPS -> when {
                cfg.of(Place.apps).anything && cfg.hideUntil <= System.currentTimeMillis() -> { cfg.apps = Pieces(lights = 0); Hub.changed() }
                Hub.canOverlay() -> { if (!cfg.apps.anything) cfg.apps = Pieces(lights = 1); cfg.hideUntil = 0; Hub.changed() }
                // Android's permission has to be given on a screen, so open the app to ask for it
                else -> context.startActivity(Intent(context, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK).putExtra("place", "apps"))
            }
            else -> if (a.startsWith(LOOK)) { cfg.applyLook(a.removePrefix(LOOK)); Hub.changed() }
        }
    }

    companion object {
        const val TOGGLE = "com.macsboost.boostbar.TOGGLE"
        const val SNOW = "com.macsboost.boostbar.SNOW"
        const val HIDE = "com.macsboost.boostbar.HIDE"
        const val APPS = "com.macsboost.boostbar.APPS"
        const val APPS_OFF = "com.macsboost.boostbar.APPS_OFF"
        const val LOOK = "com.macsboost.boostbar.LOOK."
    }
}

/** The control widgets: the wall switch alone, and the control panel. A widget takes taps only, so its switch flips
 *  on a tap (the hold-and-flick switch is the one in the bar). */
object Widgets {
    private fun send(c: Context, action: String, code: Int): PendingIntent =
        PendingIntent.getBroadcast(c, code, Intent(c, Control::class.java).setAction(action), PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)

    private fun switchViews(c: Context) = RemoteViews(c.packageName, R.layout.widget_switch).apply {
        val lit = Hub.cfg.power && Hub.cfg.holidayActive()
        setImageViewResource(R.id.sw, if (lit) R.drawable.ic_switch_on else R.drawable.ic_switch_off)
        setContentDescription(R.id.sw, if (lit) "Light switch, on. Tap to switch the lights off." else "Light switch, off. Tap to switch the lights on.")
        setOnClickPendingIntent(R.id.sw, send(c, Control.TOGGLE, 10))
    }

    private fun panelViews(c: Context) = RemoteViews(c.packageName, R.layout.widget_panel).apply {
        val cfg = Hub.cfg
        val hidden = cfg.hideUntil > System.currentTimeMillis()
        val over = cfg.of(Place.apps).anything
        val lit = cfg.power && cfg.holidayActive()
        setImageViewResource(R.id.sw, if (lit) R.drawable.ic_switch_on else R.drawable.ic_switch_off)
        setOnClickPendingIntent(R.id.sw, send(c, Control.TOGGLE, 10))
        setTextViewText(R.id.status, if (!cfg.holidayActive()) "Holiday mode off" else if (cfg.power) "Lights on" else "Lights off")
        setTextViewText(R.id.snow, if (cfg.home.snow) "Snow: on" else "Snow: off")
        setTextViewText(R.id.apps, if (over) "Over apps: on" else "Over apps: off")
        setTextViewText(R.id.hide, if (hidden) "Hidden for now" else "Hide 1 hour")
        setOnClickPendingIntent(R.id.snow, send(c, Control.SNOW, 11))
        setOnClickPendingIntent(R.id.apps, send(c, Control.APPS, 12))
        setOnClickPendingIntent(R.id.hide, send(c, Control.HIDE, 13))
        setOnClickPendingIntent(R.id.look_classic, send(c, Control.LOOK + "classic", 14))
        setOnClickPendingIntent(R.id.look_full, send(c, Control.LOOK + "full", 15))
        setOnClickPendingIntent(R.id.look_quiet, send(c, Control.LOOK + "quiet", 16))
        setOnClickPendingIntent(R.id.look_meters, send(c, Control.LOOK + "meters", 17))
        setOnClickPendingIntent(R.id.title, PendingIntent.getActivity(c, 18, Intent(c, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT))
    }

    fun refresh(c: Context) {
        try {
            val m = AppWidgetManager.getInstance(c)
            m.getAppWidgetIds(ComponentName(c, SwitchWidget::class.java)).forEach { m.updateAppWidget(it, switchViews(c)) }
            m.getAppWidgetIds(ComponentName(c, PanelWidget::class.java)).forEach { m.updateAppWidget(it, panelViews(c)) }
        } catch (x: Exception) { }
        try { TileService.requestListeningState(c, ComponentName(c, LightsTile::class.java)) } catch (x: Exception) { }
    }
}

class SwitchWidget : AppWidgetProvider() {
    override fun onUpdate(context: Context, appWidgetManager: AppWidgetManager, appWidgetIds: IntArray) { Hub.init(context); Widgets.refresh(context) }
}

class PanelWidget : AppWidgetProvider() {
    override fun onUpdate(context: Context, appWidgetManager: AppWidgetManager, appWidgetIds: IntArray) { Hub.init(context); Widgets.refresh(context) }
}

/** The Quick Settings tile: the light switch, from anywhere, the lock screen and over apps included. */
class LightsTile : TileService() {
    override fun onStartListening() {
        super.onStartListening()
        Hub.init(this)
        val t = qsTile ?: return
        val up = Hub.cfg.holidayActive()
        t.state = if (up && Hub.cfg.power) Tile.STATE_ACTIVE else Tile.STATE_INACTIVE
        t.label = "Holiday lights"
        t.subtitle = if (!up) "Holiday mode off" else if (Hub.cfg.power) "On" else "Off"
        t.updateTile()
    }

    override fun onClick() {
        super.onClick()
        Hub.init(this)
        Hub.flipFromOutside()
        onStartListening()
    }
}
