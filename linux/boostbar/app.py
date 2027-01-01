"""BoostBar for Linux (beta): a small always-on-top bar on the desktop plus a tray icon, GTK 3.

The Linux desktops don't let an app draw inside the top bar or the taskbar the way macOS and Windows do, so the full
bar is its own little window you can drag anywhere, and the tray icon (an AppIndicator, where the desktop shows them)
carries the menu and a short readout.
"""
import importlib
import os
import subprocess
import time

import cairo
import gi

gi.require_version('Gtk', '3.0')
gi.require_version('Gdk', '3.0')
from gi.repository import Gdk, Gio, GLib, Gtk  # noqa: E402

from . import alerts as alerts_mod, corners as corners_mod, dbus_api, lights as lights_mod, logfile, monitors, \
    power, prefs as prefs_mod, render, updater  # noqa: E402
from .radar import Radar, width_for  # noqa: E402
from . import radar_window  # noqa: E402
from . import clipbridge_host  # noqa: E402


def radar_width(span, w):
    """Metres across for the radar: the setting, and for Automatic what the weather is doing (raining now, or a
    50% chance of rain today)."""
    n = getattr(w, 'now', None) or {}
    wet = w.kind in ('rain', 'snow', 'storm') or (n.get('rainRateMMH') or 0) > 0.05 or bool(w.alerts)
    pop = w.days[0][4] if w.days and len(w.days[0]) > 4 else None
    soon = getattr(w, 'minutes_to_rain', None)
    hour = getattr(w, 'next_hour_pop', None)
    likely = (soon is not None and soon <= 120) or (hour or 0) >= 50 or (pop or 0) >= 50
    return width_for(span, 'raining' if wet else 'rain_forecast' if likely else 'clear')
from . import weather as weather_mod  # noqa: E402
from .weather import Weather  # noqa: E402

AppIndicator = None
for _ns in ('AyatanaAppIndicator3', 'AppIndicator3'):
    try:
        gi.require_version(_ns, '0.1')
        AppIndicator = importlib.import_module('gi.repository.' + _ns)
        break
    except (ValueError, ImportError):
        pass

APP_ID = 'com.macsboost.boostbar'
TIP_JAR = 'https://biz-cord.com/boostbar/donate'


def open_url(url):
    try:
        Gtk.show_uri_on_window(None, url, Gdk.CURRENT_TIME)
    except Exception:
        subprocess.Popen(['xdg-open', url], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


class State:
    """Everything the drawing reads: the monitors, the eyes, the weather, the settings."""

    def __init__(self, prefs):
        self.prefs = prefs
        self.cpu = monitors.CPU()
        self.memory = monitors.Memory()
        self.network = monitors.Network()
        self.disk = monitors.Disk()
        self.battery = monitors.Battery()
        self.thermal = monitors.Thermal()
        self.gpu = monitors.GPU()
        self.eyes = render.Eyes()
        self.weather = Weather(prefs)
        self.alerts = alerts_mod.AlertCenter(prefs)
        self.keep_awake = None      # set by the App (it needs the GTK application to ask the desktop)

    def sample(self):
        for m in (self.cpu, self.memory, self.network, self.disk, self.battery, self.thermal, self.gpu):
            try:
                m.sample()
            except Exception:
                pass

    def deg(self, c):
        if c is None:
            return '--'
        return '%d°F' % round(c * 9 / 5 + 32) if self.prefs['fahrenheit'] else '%d°C' % round(c)


class BarWindow(Gtk.Window):
    """The bar on the desktop: undecorated, above other windows, on every workspace. Drag it to move it; click it for
    the menu; point at a piece for its chart."""

    def __init__(self, app):
        super().__init__(title='BoostBar')
        self.app = app
        self.set_decorated(False)
        self.set_resizable(False)
        self.set_skip_taskbar_hint(True)
        self.set_skip_pager_hint(True)
        self.set_keep_above(True)
        self.set_type_hint(Gdk.WindowTypeHint.UTILITY)
        self.set_accept_focus(False)
        self.stick()
        self.set_app_paintable(True)
        vis = self.get_screen().get_rgba_visual()
        if vis is not None:
            self.set_visual(vis)
        self.area = Gtk.DrawingArea()
        self.area.add_events(Gdk.EventMask.BUTTON_PRESS_MASK | Gdk.EventMask.BUTTON_RELEASE_MASK |
                             Gdk.EventMask.POINTER_MOTION_MASK | Gdk.EventMask.LEAVE_NOTIFY_MASK)
        self.area.connect('draw', self.on_draw)
        self.area.connect('button-press-event', self.on_press)
        self.area.connect('button-release-event', self.on_release)
        self.area.connect('motion-notify-event', self.on_motion)
        self.area.connect('leave-notify-event', lambda *a: app.popup.hide_soon())
        self.add(self.area)
        self.connect('configure-event', self.on_configure)
        self.press = None
        self.dragging = False
        self.relayout()
        x, y = app.prefs['bar_x'], app.prefs['bar_y']
        if x is not None and y is not None:
            self.move(int(x), int(y))
        else:
            self.place_default()

    @property
    def scale(self):
        return float(self.app.prefs['bar_scale'] or 1.0)

    def place_default(self):
        # top right of the main screen, under the panel
        disp = Gdk.Display.get_default()
        mon = disp.get_primary_monitor() or disp.get_monitor(0)
        wa = mon.get_workarea()
        w = int(round(self.app.strip.width * self.scale))   # (get_size isn't right until the window is shown)
        lights = getattr(self.app, 'lights', None)
        below = lights.height() if lights and self.app.prefs['lights_on'] and lights.can_show() else 0   # under the bulbs
        self.move(wa.x + wa.width - w - 12, wa.y + 8 + below)

    def relayout(self):
        w = self.app.strip.layout()
        sw, sh = int(round(w * self.scale)), int(round(render.H * self.scale))
        self.area.set_size_request(sw, sh)
        self.resize(sw, sh)
        # never put anywhere by hand: keep the right edge at the top right as pieces come and go
        if self.app.prefs['bar_x'] is None and getattr(self, 'placed', False):
            self.place_default()
        self.placed = True

    def on_draw(self, widget, cr):
        cr.set_operator(cairo.OPERATOR_CLEAR)
        cr.paint()
        cr.set_operator(cairo.OPERATOR_OVER)
        cr.scale(self.scale, self.scale)
        self.app.strip.draw(cr)
        return True

    def on_press(self, w, ev):
        if ev.button == 1:
            self.press = (ev.x_root, ev.y_root, ev.time)
            self.dragging = False
        elif ev.button == 3:
            self.app.popup_menu(ev)
        return True

    def on_motion(self, w, ev):
        if self.press and not self.dragging and abs(ev.x_root - self.press[0]) + abs(ev.y_root - self.press[1]) > 4:
            self.dragging = True
            self.user_moved = True
            self.app.popup.hide_now()
            self.begin_move_drag(1, int(self.press[0]), int(self.press[1]), self.press[2])
            self.press = None
            return True
        piece = self.app.strip.piece_at(ev.x / self.scale)
        self.app.eyes_wake()
        if piece:
            self.app.popup.show_for(piece, self)
        else:
            self.app.popup.hide_soon()
        return True

    def on_release(self, w, ev):
        if ev.button == 1 and self.press and not self.dragging:
            self.app.popup.hide_now()
            piece = self.app.strip.piece_at(ev.x / self.scale)
            if piece == 'lights':
                self.app.prefs['lights_on'] = not self.app.prefs['lights_on']   # the switch flips the lights
            elif piece == 'clipbridge':
                self.app.clipbridge.open()                                      # ClipBridge's window
            elif piece == 'weather' and radar_window.open_window(self.app.prefs, self.app.state.weather):
                pass                                                            # the radar window
            else:
                self.app.popup_menu(ev)
        self.press = None
        return True

    def on_configure(self, w, ev):
        # remember where it was dragged to (X11 only: Wayland doesn't tell apps where their windows are)
        if getattr(self, 'user_moved', False) and os.environ.get('XDG_SESSION_TYPE') != 'wayland':
            GLib.timeout_add(600, self._save_pos)
        return False

    def _save_pos(self):
        x, y = self.get_position()
        self.app.prefs['bar_x'], self.app.prefs['bar_y'] = x, y
        return False


class Popup(Gtk.Window):
    """The hover chart for one piece."""

    W, H = 270, 158

    def __init__(self, app):
        super().__init__(type=Gtk.WindowType.POPUP)
        self.app = app
        self.piece = None
        self.set_app_paintable(True)
        vis = self.get_screen().get_rgba_visual()
        if vis is not None:
            self.set_visual(vis)
        self.set_size_request(self.W, self.H)
        self.connect('draw', self.on_draw)
        self._hide_id = None
        self.radar = Radar(on_change=lambda: GLib.idle_add(self.queue_draw))
        self.radar_frame = 0
        self.radar_timer = None

    def weather_extra(self):
        """What the weather's hover shows under its lines: (forecast days, radar on)."""
        w = self.app.state.weather
        return (w.days if w.configured else []), bool(w.configured and self.app.prefs['weather_radar'])

    def draw_hours(self, cr, x, y, w, h, hours):
        _hours_chart(cr, x, y, w, h, hours, self.app.prefs['fahrenheit'])

    def size_for(self, piece):
        if piece == 'clipbridge':
            cb = self.app.clipbridge
            return (404, 300 + 64) if cb.running else (290, 74)
        if piece != 'weather':
            return 270, 158
        days, radar = self.weather_extra()
        n = len(self.content()[1])
        hours = len(self.app.state.weather.hours) >= 6 if self.app.state.weather.configured else False
        return 270, 46 + n * 15 + (64 if days else 0) + (52 if hours else 0) + (246 + 10 if radar else 0)

    def _radar_tick(self):
        if not self.get_visible() or self.piece != 'weather':
            self.radar_timer = None
            return False
        self.radar_frame += 1
        self.queue_draw()
        return True

    def show_for(self, piece, bar):
        if self._hide_id:
            GLib.source_remove(self._hide_id)
            self._hide_id = None
        self.piece = piece
        self.W, self.H = self.size_for(piece)
        self.set_size_request(self.W, self.H)
        self.resize(self.W, self.H)
        if piece == 'weather' and self.weather_extra()[1]:
            s = self.app.state
            self.radar.want(s.prefs['weather_lat'], s.prefs['weather_lon'],
                            radar_width(s.prefs.get('weather_radar_span', 'auto'), s.weather),
                            s.prefs.get('weather_radar_style', 'rainviewer'))
            if not self.radar_timer:                      # the loop: two frames a second while the hover is up
                self.radar_timer = GLib.timeout_add(500, self._radar_tick)
        bx, by = bar.get_position()
        bw, bh = bar.get_size()
        px = next((x for k, x, w in self.app.strip.pieces if k == piece), 0) * bar.scale
        mon = Gdk.Display.get_default().get_monitor_at_window(bar.get_window()) if bar.get_window() else None
        geo = mon.get_workarea() if mon else None
        x = int(bx + px - 20)
        y = int(by + bh + 6)
        if geo:
            x = max(geo.x + 4, min(x, geo.x + geo.width - self.W - 4))
            if y + self.H > geo.y + geo.height:
                y = int(by - self.H - 6)
        self.set_transient_for(bar)
        self.move(x, y)
        self.show_all()
        self.queue_draw()

    def hide_soon(self):
        if self.get_visible() and not self._hide_id:
            self._hide_id = GLib.timeout_add(250, self._hide)

    def hide_now(self):
        self._hide()

    def _hide(self):
        self._hide_id = None
        self.hide()
        return False

    def content(self):
        s, p = self.app.state, self.piece
        hist = lambda h: list(h)
        if p == 'clipbridge':
            title, lines = self.app.clipbridge.hover()
            return (title, lines, (), (), None)
        if p == 'network':
            n = s.network
            return ('Network', ['Upload  ' + monitors.fmt_bytes(n.up, True), 'Download  ' + monitors.fmt_bytes(n.down, True)],
                    ([u for u, d in hist(n.history)], [d for u, d in hist(n.history)]), (render.UP, render.DOWN), None)
        if p == 'disk':
            d = s.disk
            return ('Disk', ['Reading  ' + monitors.fmt_bytes(d.read, True), 'Writing  ' + monitors.fmt_bytes(d.write, True)],
                    ([r for r, w in hist(d.history)], [w for r, w in hist(d.history)]), (render.DOWN, render.UP), None)
        if p == 'cpu':
            c = s.cpu
            return ('CPU  %d%%' % round(c.total * 100),
                    ['User %d%%, system %d%%' % (round(c.user * 100), round(c.system * 100)), '%d cores' % c.cores],
                    ([u + y for u, y in hist(c.history)], [y for u, y in hist(c.history)]), (render.USER, render.SYSTEM), 1.0)
        if p == 'gpu':
            g = s.gpu
            return ('%s  %d%%' % (g.name or 'GPU', round((g.utilization or 0) * 100)), ['Busy share of the graphics chip'],
                    ([v or 0 for v in hist(g.history)],), (render.GPU,), 1.0)
        if p == 'memory':
            m = s.memory
            lines = ['%.1f of %.1f GB in use' % (m.used / 1e9, m.total / 1e9)]
            if m.swap_used:
                lines.append('Swap %.1f GB' % (m.swap_used / 1e9))
            return ('Memory  %d%%' % round(m.fraction * 100), lines, (hist(m.history),), (render.MEMORY,), 1.0)
        if p == 'battery':
            b = s.battery
            state = 'Charging' if b.charging else ('On power' if b.on_power else 'On battery')
            lines = [state] + (['%.1f W' % b.watts] if b.watts else [])
            return ('Battery  %s%%' % b.percent, lines, ([v or 0 for v in hist(b.history)],), (render.DOWN,), 100)
        if p == 'temperature':
            t = s.thermal
            return ('CPU temperature  ' + s.deg(t.cpu), [], ([v or 0 for v in hist(t.history)],), (render.SYSTEM,), None)
        if p == 'weather':
            w = s.weather
            if not w.configured:
                return ('Weather', ['Type a city or US ZIP code in', 'Settings > Weather.'], (), (), None)
            tile = w.tile()
            # why the tile shows what it shows, and everything else going on, most urgent first
            lines = [('⚠ ' if r in ('warning', 'advisory') else '• ') + why for r, why in tile.active[:4]]
            lines += [x for x in [w.words] + w.readings() if x]
            lines.append(s.prefs['weather_place'] + ('  ·  ' + w.source_name if w.source_name else ''))
            if w.problem:
                lines.append(w.problem[:60])
            return ('Weather  ' + w.text, lines, (), (), None)
        if p == 'gauge':
            what = dict(prefs_mod.GAUGE_READS).get(s.prefs['gauge_reads'], '')
            return ('Boost gauge  %d%%' % round(self.app.strip.gauge_value() * 100), ['Reads: ' + what, 'Change it in Settings > Style.'], (), (), None)
        if p == 'awake':
            return ('Keep Awake  ' + s.keep_awake.describe(), ['This computer won\'t sleep' + (' or blank the screen' if s.keep_awake.display else ''),
                    'Turn it off in the menu.'], (), (), None)
        if p == 'lights':
            return ('Holiday lights  ' + ('on' if s.prefs['lights_on'] else 'off'), ['Click the switch to turn them ' + ('off.' if s.prefs['lights_on'] else 'on.'),
                    'Bulbs and patterns are in Settings > Lights.'], (), (), None)
        lines = ['They watch the pointer.', 'Turn them off in Settings.']
        if s.alerts.active:
            lines = [m for k, m in s.alerts.active][:4]
            return ('Alerts', lines, (), (), None)
        return ('Googly eyes', lines, (), (), None)

    def on_draw(self, w, cr):
        cr.set_operator(cairo.OPERATOR_CLEAR)
        cr.paint()
        cr.set_operator(cairo.OPERATOR_OVER)
        render.rounded(cr, 0.5, 0.5, self.W - 1, self.H - 1, 9)
        cr.set_source_rgba(0.09, 0.10, 0.09, 0.96)
        cr.fill_preserve()
        cr.set_source_rgba(1, 1, 1, 0.15)
        cr.set_line_width(1)
        cr.stroke()
        if not self.piece:
            return True
        title, lines, series, colors, peak = self.content()
        render.text(cr, title, 12, 22, 13, bold=True)
        y = 40
        if self.piece == 'clipbridge':           # the line can be long: wrap it to the panel
            words, lines, cur = ' '.join(lines).split(), [], ''
            for wd in words:
                if len(cur) + len(wd) > (60 if self.W > 300 else 44):
                    lines.append(cur)
                    cur = wd
                else:
                    cur = (cur + ' ' + wd).strip()
            lines.append(cur)
            for l in lines[:2]:
                render.text(cr, l, 12, y, 10.5, color=(1, 1, 1, 0.8))
                y += 15
            self.app.clipbridge.draw_radar(cr, 12, 60)
            return True
        for l in lines:
            render.text(cr, l, 12, y, 10.5, color=(1.0, 0.75, 0.3, 1) if l.startswith('⚠') else (1, 1, 1, 0.8))
            y += 15
        if self.piece == 'weather':
            days, radar = self.weather_extra()
            if days:                       # the next days: name, picture, high and low
                col = (self.W - 24) / float(len(days))
                for i, (name, code, hi, lo, pop) in enumerate(days):
                    cx = 12 + col * i
                    render.text(cr, name, cx, y + 6, 9, color=(1, 1, 1, 0.7), w=col, align='center')
                    render.weather_icon(cr, cx + col / 2, y + 22, 9, weather_mod.describe(code)[1])
                    render.text(cr, '%d° %d°' % (round(hi), round(lo)), cx, y + 46, 9, bold=True, w=col, align='center')
                    if pop is not None and pop >= 30:
                        render.text(cr, '%d%%' % pop, cx, y + 57, 8, color=(0.45, 0.75, 1.0, 1), w=col, align='center')
                y += 64
            hours = self.app.state.weather.hours[:24] if self.app.state.weather.configured else []
            if len(hours) >= 6:              # the next 24 hours: temperature as a line, chance of rain as bars
                self.draw_hours(cr, 12, y, self.W - 24, 42, hours)
                y += 52
            if radar:
                self.radar.draw(cr, 12, y, self.W - 24, self.radar_frame, miles=self.app.prefs['fahrenheit'])
        if series and any(series):
            cr.save()
            cr.translate(12, max(y, 72))
            render.history_chart(cr, self.W - 24, self.H - max(y, 72) - 12, series, colors, peak)
            cr.restore()
        return True


def _hours_chart(cr, x, y, w, h, hours, us):
    temps = [tc for _, tc, _ in hours]
    lo, hi = min(temps), max(temps)
    span = max(hi - lo, 1.0)
    step = w / float(max(1, len(hours) - 1))
    for i, (_, _, pop) in enumerate(hours):
        if pop:
            cr.set_source_rgba(0.45, 0.75, 1.0, 0.25 + 0.5 * pop / 100.0)
            bh = (h - 12) * pop / 100.0
            cr.rectangle(x + i * step - step * 0.35, y + h - bh, step * 0.7, bh)
            cr.fill()
    cr.set_source_rgba(1.0, 0.75, 0.3, 0.95)
    cr.set_line_width(1.5)
    for i, tc in enumerate(temps):
        py = y + 10 + (h - 22) * (1 - (tc - lo) / span)
        (cr.line_to if i else cr.move_to)(x + i * step, py)
    cr.stroke()
    deg = (lambda c: c * 9 / 5 + 32) if us else (lambda c: c)
    render.text(cr, '%d°' % round(deg(hi)), x, y + 8, 8, color=(1, 1, 1, 0.6))
    render.text(cr, '%d°' % round(deg(lo)), x, y + h + 2, 8, color=(1, 1, 1, 0.6))
    render.text(cr, 'next 24 hours', x, y + 8, 8, color=(1, 1, 1, 0.45), w=w, align='right')


class App(Gtk.Application):
    def __init__(self):
        super().__init__(application_id=APP_ID, flags=Gio.ApplicationFlags.FLAGS_NONE)
        self.started = False

    # -- start --------------------------------------------------------------------------------------------------

    def do_activate(self):
        if self.started:
            # BoostBar opened again from the app menu: show the bar and Settings (the way back if both were hidden)
            self.prefs['show_desktop_bar'] = True
            self.apply_bar()
            self.open_settings()
            return
        self.started = True
        self.hold()
        self.prefs = prefs_mod.Prefs()
        self.state = State(self.prefs)
        self.state.weather.on_change = lambda: GLib.idle_add(self._weather_changed)
        self.strip = render.Strip(self.state)
        self.state.keep_awake = power.KeepAwake(self)
        self.state.keep_awake.display = bool(self.prefs['keep_display_awake'])
        self.state.alerts.on_raise = self.alert_raised
        self.state.alerts.on_change = lambda: (self.bar.relayout(), self.redraw())
        self._battery_at, self._battery = 0.0, False
        self._disk_at, self._disk = 0.0, None
        self.state.sample()
        self.popup = Popup(self)
        self.clipbridge = clipbridge_host.ClipBridgeHost(self)
        self.state.clipbridge = self.clipbridge
        self.toast = corners_mod.Toast()
        self.lights = lights_mod.LightsOverlay(self)
        self.corners = corners_mod.HotCorners(self)
        self.corners.on_corner = self.hot_corner
        self.build_menu()
        self.build_tray()
        self.bar = BarWindow(self)
        self.top_bar_at = None      # when the GNOME Shell extension last said Hello
        self.export_dbus()
        self.apply_bar()
        self.prefs.listeners.append(self.on_pref)
        self.lights.apply()
        self.corners.update()
        Gdk.Screen.get_default().connect('monitors-changed', lambda *a: self.lights.rebuild())
        Gtk.Settings.get_default().connect('notify::gtk-enable-animations', lambda *a: self.lights.apply())
        self.tick_source = None
        self.schedule_tick()
        self.eyes_interval = 0
        self.eyes_still = 0
        self.last_pointer = None
        self.schedule_eyes(33)
        # Keep Awake left on comes back after a restart, a crash or an update, with whatever time it had left
        on, minutes = power.resume(self.prefs['keep_awake_on'], self.prefs['keep_awake_until'], time.time())
        if on or self.prefs['keep_awake_on']:
            self.set_keep_awake(on, minutes)
        self.state.weather.refresh_if_due()
        if self.prefs.fresh or not self.prefs['welcome_shown']:
            GLib.timeout_add(1200, self.welcome)
        if self.prefs['check_updates']:
            GLib.timeout_add_seconds(15, lambda: self.check_updates(False) or False)
            GLib.timeout_add_seconds(24 * 3600, lambda: (self.prefs['check_updates'] and self.check_updates(False)) or True)

    # -- the GNOME Shell extension's D-Bus interface (see dbus_api.py) ------------------------------------------

    def export_dbus(self):
        self.dbus_conn = self.get_dbus_connection()
        if self.dbus_conn is None:
            return
        info = Gio.DBusNodeInfo.new_for_xml(dbus_api.XML).interfaces[0]
        try:
            self.dbus_conn.register_object(dbus_api.PATH, info, self.on_dbus_call, None, None)
        except Exception as e:
            print('BoostBar: the top bar interface could not be exported:', e)
            self.dbus_conn = None

    def payload_json(self):
        return dbus_api.to_json(dbus_api.payload(self.state, self.prefs, self.bar_visible()))

    def on_dbus_call(self, conn, sender, path, iface, method, params, invocation):
        if method == 'GetReadings':
            invocation.return_value(GLib.Variant('(s)', (self.payload_json(),)))
            return
        arg = params.unpack()[0] if params is not None and len(params.unpack()) else ''
        invocation.return_value(None)
        if method == 'Hello':
            was = self.top_bar_active()
            self.top_bar_at = time.monotonic()
            if not was:
                # first time in the top bar: the floating bar steps aside (the menu brings it back)
                if not self.prefs['top_bar_seen']:
                    self.prefs['top_bar_seen'] = True
                    self.prefs['show_desktop_bar'] = False
                self.apply_bar()
                self.emit_readings()
        elif method == 'Goodbye':
            self.top_bar_at = None
            self.apply_bar()
        elif method == 'Action':
            GLib.idle_add(self.run_action, arg)

    def run_action(self, name):
        if name == 'settings':
            self.open_settings()
        elif name == 'check_updates':
            self.check_updates(True)
        elif name == 'about':
            self.about()
        elif name == 'tip_jar':
            open_url(TIP_JAR)
        elif name == 'quit':
            self.quit()
        elif name == 'keep_awake':
            self.set_keep_awake(not self.state.keep_awake.on, None)
        elif name == 'lights':
            self.prefs['lights_on'] = not self.prefs['lights_on']
        elif name == 'desktop_bar':
            self.prefs['show_desktop_bar'] = not self.bar_visible()
        elif name == 'screensaver':
            GLib.timeout_add(500, lambda: power.start_screensaver() and False)
        elif name == 'lock':
            power.lock_screen()
        self.emit_readings()
        return False

    def emit_readings(self):
        if self.dbus_conn is None or not self.top_bar_active():
            return
        try:
            self.dbus_conn.emit_signal(None, dbus_api.PATH, dbus_api.IFACE, 'Readings', GLib.Variant('(s)', (self.payload_json(),)))
        except Exception:
            pass

    def do_shutdown(self):
        if getattr(self, 'state', None) and self.state.keep_awake:
            self.state.keep_awake.stop()
        if getattr(self, 'clipbridge', None) is not None:
            self.clipbridge.stop()
        Gtk.Application.do_shutdown(self)

    def on_pref(self, key):
        if key == 'clipbridge_enabled':
            self.clipbridge.apply()
        if key == 'clipbridge_bluetooth':
            self.clipbridge.set_bluetooth(self.prefs[key])
        if key == 'clipbridge_progress_in_bar':
            self.bar.relayout()
        if key.startswith('show_') or key in ('bar_scale', 'lights_on'):
            self.bar.relayout()
        if key == 'updates_per_second':
            self.schedule_tick()
        if key in ('order', 'stacked_labels') or key.endswith('_style'):
            self.bar.relayout()
        if key == 'lights_bulb':
            self.lights.rebuild()
        elif key.startswith('lights_'):
            self.lights.apply()
        if key == 'corners':
            self.corners.update()
        if key == 'keep_display_awake':
            ka = self.state.keep_awake
            ka.display = bool(self.prefs['keep_display_awake'])
            if ka.on:
                left = (ka.until - time.time()) / 60 if ka.until else None
                ka.start(max(1, int(left)) if left else None)
                self.prefs['keep_awake_until'] = ka.until
        if key in ('lights_on', 'keep_display_awake'):
            self.sync_menu()
        if key == 'show_desktop_bar':
            self.apply_bar()
        if key in ('weather_lat', 'weather_source'):
            self.state.weather.updated = 0
            self.state.weather.refresh_if_due()
        if key.startswith('weather_station') or key in ('weather_tempest_id', 'weather_lat'):
            self.state.weather.sync_station()
        if key.startswith('weather_') or key == 'fahrenheit':
            self.state.weather.ladder.reset()          # thresholds or units changed: the tile decides afresh
            radar_window.update(self.state.weather)
        self.redraw()

    def _weather_changed(self):
        radar_window.update(self.state.weather)
        self.redraw()
        return False

    def top_bar_active(self):
        """The GNOME Shell extension is showing BoostBar in the top bar (it says Hello every 10 s)."""
        return self.top_bar_at is not None and time.monotonic() - self.top_bar_at < 30

    def bar_visible(self):
        # with no tray and no top bar to reach the menu from, the bar always shows
        return bool(self.prefs['show_desktop_bar']) or (self.indicator is None and self.status_icon is None
                                                        and not self.top_bar_active())

    def apply_bar(self):
        if self.indicator is not None and AppIndicator is not None:
            # in GNOME's top bar already: no second icon in the tray
            self.indicator.set_status(AppIndicator.IndicatorStatus.PASSIVE if self.top_bar_active()
                                      else AppIndicator.IndicatorStatus.ACTIVE)
        if self.bar_visible():
            self.bar.show_all()
        else:
            self.bar.hide()
            self.popup.hide_now()
        if hasattr(self, 'bar_item'):
            self.bar_item.handler_block(self.bar_item_handler)
            self.bar_item.set_active(self.bar_visible())
            self.bar_item.handler_unblock(self.bar_item_handler)

    # -- the menu and the tray -------------------------------------------------------------------------------

    def build_menu(self):
        m = Gtk.Menu()
        self.alert_items = []
        for _ in alerts_mod.KINDS:
            it = Gtk.MenuItem(label='')
            it.set_sensitive(False)
            m.append(it)
            self.alert_items.append(it)
        self.alert_sep = Gtk.SeparatorMenuItem()
        m.append(self.alert_sep)
        self.readouts = {}
        for key in ('cpu', 'memory', 'network', 'battery', 'temperature', 'weather'):
            it = Gtk.MenuItem(label='')
            it.set_sensitive(False)
            m.append(it)
            self.readouts[key] = it
        m.append(Gtk.SeparatorMenuItem())
        # keep awake, one click away
        self.awake_item = Gtk.CheckMenuItem(label='Keep Awake')
        self.awake_handler = self.awake_item.connect('toggled', lambda i: self.set_keep_awake(i.get_active(), None))
        m.append(self.awake_item)
        fr = self.awake_for_item = Gtk.MenuItem(label='Keep Awake For')
        sub = Gtk.Menu()
        for text, minutes in power.DURATIONS[1:]:
            it = Gtk.MenuItem(label=text)
            it.connect('activate', lambda i, mm=minutes: self.set_keep_awake(True, mm))
            sub.append(it)
        fr.set_submenu(sub)
        m.append(fr)
        self.display_item = Gtk.CheckMenuItem(label='Keep the Display On Too')
        self.display_handler = self.display_item.connect('toggled', lambda i: self.prefs.__setitem__('keep_display_awake', i.get_active()))
        m.append(self.display_item)
        m.append(Gtk.SeparatorMenuItem())
        for text, fn in (('Start Screen Saver', lambda: GLib.timeout_add(500, lambda: power.start_screensaver() and False)),
                         ('Lock Screen', power.lock_screen)):
            it = Gtk.MenuItem(label=text)
            it.connect('activate', lambda i, f=fn: f())
            m.append(it)
        self.lights_item = Gtk.CheckMenuItem(label='Holiday Lights')
        self.lights_handler = self.lights_item.connect('toggled', lambda i: self.prefs.__setitem__('lights_on', i.get_active()))
        m.append(self.lights_item)
        m.append(Gtk.SeparatorMenuItem())
        self.bar_item = Gtk.CheckMenuItem(label='Show the Bar on the Desktop')
        self.bar_item_handler = self.bar_item.connect('toggled', lambda i: self.prefs.__setitem__('show_desktop_bar', i.get_active()))
        m.append(self.bar_item)
        for text, fn in (('Settings…', self.open_settings), ('Check for Updates…', lambda: self.check_updates(True)),
                         ('About BoostBar', self.about), ('Buy Mac an Energy Drink…', lambda: open_url(TIP_JAR))):
            it = Gtk.MenuItem(label=text)
            it.connect('activate', lambda i, f=fn: f())
            m.append(it)
        m.append(Gtk.SeparatorMenuItem())
        q = Gtk.MenuItem(label='Quit BoostBar')
        q.connect('activate', lambda i: self.quit())
        m.append(q)
        m.show_all()
        self.menu = m
        self.sync_menu()
        self.update_readouts()

    def sync_menu(self):
        """The menu's tick marks follow the state (without setting anything off)."""
        ka = self.state.keep_awake
        for item, handler, value, text in (
                (self.awake_item, self.awake_handler, ka.on, 'Keep Awake' + (' (%s)' % ka.describe().replace('On ', '') if ka.on and ka.until else '')),
                (self.display_item, self.display_handler, bool(self.prefs['keep_display_awake']), None),
                (self.lights_item, self.lights_handler, bool(self.prefs['lights_on']), None)):
            item.handler_block(handler)
            item.set_active(value)
            if text:
                item.set_label(text)
            item.handler_unblock(handler)
        for item in (self.awake_for_item, self.display_item):      # these go with Keep Awake: greyed out while it's off
            item.set_sensitive(bool(ka.on))
        if getattr(self, 'settings', None):
            self.settings.sync_awake()

    def set_keep_awake(self, on, minutes):
        ka = self.state.keep_awake
        if on:
            ka.start(minutes)
        else:
            ka.stop()
        # remembered, so it comes back the next time BoostBar starts (quitting doesn't come through here)
        self.prefs['keep_awake_on'] = bool(ka.on)
        self.prefs['keep_awake_until'] = ka.until
        self.sync_menu()
        self.bar.relayout()
        self.redraw()
        self.emit_readings()                # the top bar's eyes go bloodshot (or clear up) at once

    def update_readouts(self):
        s = self.state
        vals = {
            'cpu': 'CPU  %d%%' % round(s.cpu.total * 100),
            'memory': 'Memory  %.1f of %.1f GB' % (s.memory.used / 1e9, s.memory.total / 1e9),
            'network': 'Network  up %s, down %s' % (monitors.fmt_bytes(s.network.up, True), monitors.fmt_bytes(s.network.down, True)),
            'battery': None if s.battery.percent is None else 'Battery  %d%%%s' % (s.battery.percent, ', on power' if s.battery.on_power else ''),
            'temperature': None if s.thermal.cpu is None else 'Temperature  ' + s.deg(s.thermal.cpu),
            'weather': None if not s.weather.configured or s.weather.temp is None else 'Weather  %s %s' % (s.weather.text, s.weather.words),
        }
        active = self.state.alerts.active
        for i, it in enumerate(self.alert_items):
            it.set_visible(i < len(active))
            if i < len(active):
                k, msg = active[i]
                it.set_label('⚠  %s: %s' % (alerts_mod.TITLES[k], msg))
        self.alert_sep.set_visible(bool(active))
        for k, it in self.readouts.items():
            v = vals.get(k)
            it.set_visible(v is not None)
            if v is not None:
                it.set_label(v)

    def build_tray(self):
        self.indicator = None
        self.status_icon = None
        rt = os.environ.get('XDG_RUNTIME_DIR') or '/tmp'
        self.icon_dir = os.path.join(rt, 'boostbar-%d' % os.getuid())
        os.makedirs(self.icon_dir, exist_ok=True)
        self.icon_flip = False
        self.icon_key = None
        path = self.render_tray(force=True)
        if AppIndicator is not None:
            ind = AppIndicator.Indicator.new('boostbar', os.path.splitext(os.path.basename(path))[0],
                                             AppIndicator.IndicatorCategory.SYSTEM_SERVICES)
            ind.set_icon_theme_path(self.icon_dir)
            ind.set_status(AppIndicator.IndicatorStatus.ACTIVE)
            ind.set_title('BoostBar')
            ind.set_menu(self.menu)
            self.indicator = ind
        else:
            try:  # older trays (XFCE, MATE, X11): the GTK status icon
                si = Gtk.StatusIcon.new_from_file(path)
                si.set_tooltip_text('BoostBar')
                si.connect('activate', lambda i: self.popup_menu(None))
                si.connect('popup-menu', lambda i, b, t: self.popup_menu(None))
                self.status_icon = si
            except Exception:
                self.status_icon = None
        self.update_tray_label()

    def render_tray(self, force=False):
        s = self.state
        net = min(1.0, max(s.network.up, s.network.down) / (s.network.peak or 1))
        key = (round(s.cpu.total * 8), round(s.memory.fraction * 8), round(net * 8))
        if not force and key == self.icon_key:
            return None
        self.icon_key = key
        self.icon_flip = not self.icon_flip  # a new file name each time, or the tray keeps its cached picture
        path = os.path.join(self.icon_dir, 'boostbar-tray-%s.png' % ('a' if self.icon_flip else 'b'))
        render.tray_icon(path, s.cpu.total, s.memory.fraction, net)
        return path

    def update_tray(self):
        path = self.render_tray()
        if path:
            name = os.path.splitext(os.path.basename(path))[0]
            if self.indicator is not None:
                self.indicator.set_icon_full(name, 'BoostBar')
            elif self.status_icon is not None:
                self.status_icon.set_from_file(path)
        self.update_tray_label()

    def update_tray_label(self):
        s, mode = self.state, self.prefs['tray_label']
        txt = ''
        if mode == 'cpu':
            txt = '%d%%' % round(s.cpu.total * 100)
        elif mode == 'cpu_memory':
            txt = '%d%%  %.1fG' % (round(s.cpu.total * 100), s.memory.used / 1e9)
        elif mode == 'network':
            txt = '↑%s ↓%s' % (monitors.fmt_rate_short(s.network.up), monitors.fmt_rate_short(s.network.down))
        elif mode == 'temperature' and s.thermal.cpu is not None:
            txt = s.deg(s.thermal.cpu)
        elif mode == 'weather' and s.weather.temp is not None:
            txt = s.weather.text
        if self.indicator is not None:
            self.indicator.set_label(txt, '100%  99.9G')
        elif self.status_icon is not None:
            self.status_icon.set_tooltip_text('BoostBar  ' + txt)

    def popup_menu(self, ev):
        self.update_readouts()
        self.sync_menu()
        if ev is not None:
            self.menu.popup_at_pointer(ev)
        else:
            self.menu.popup(None, None, None, None, 0, Gtk.get_current_event_time())

    # -- timers -------------------------------------------------------------------------------------------------

    def schedule_tick(self):
        """Readings 1, 2 or 5 times a second (Settings > Style)."""
        if self.tick_source:
            GLib.source_remove(self.tick_source)
        n = max(1, min(5, int(self.prefs['updates_per_second'] or 1)))
        self.tick_source = GLib.timeout_add(int(1000 / n), self.tick)

    def tick(self):
        before = self.strip.visible()
        self.state.sample()
        self.state.weather.refresh_if_due()
        if self.state.keep_awake.tick():
            self.set_keep_awake(False, None)
        if self.top_bar_at is not None and not self.top_bar_active():
            self.top_bar_at = None          # the extension went quiet (turned off, or the Shell restarted)
            self.apply_bar()
        self.emit_readings()
        self.check_alerts()
        self.update_mood()
        self.lights.retime()
        clip_w = self.clipbridge.piece_width() if self.clipbridge.shows_piece else None
        if (self.strip.visible() != before or clip_w != getattr(self, '_clip_w', None)
                or ('weather' in before and self.strip.weather_label() != getattr(self.strip, '_weather_label', None))):
            self._clip_w = clip_w
            self.bar.relayout()
        self.update_tray()
        if self.menu.get_visible():
            self.update_readouts()
        self.redraw()
        return True

    def update_mood(self):
        """Once a tick: the eyes' mood and whether it's hat season."""
        e, s, p = self.state.eyes, self.state, self.prefs
        mood = 'normal'
        if p['eye_moods']:
            if s.cpu.total >= 0.85:
                mood = 'stressed'
            elif s.cpu.total < 0.10 and self.eyes_still > 140:      # the pointer hasn't moved for about 90 s
                mood = 'sleepy'
        hat = p['santa_hat'] == 'always' or (p['santa_hat'] == 'december' and time.localtime().tm_mon == 12)
        if (mood, hat) != (e.mood, e.hat):
            e.mood, e.hat = mood, hat

    def check_alerts(self):
        s, now = self.state, time.monotonic()
        if now - self._disk_at > 30:               # free space changes slowly
            self._disk_at, self._disk = now, alerts_mod.root_disk()
        avail = 1 - s.memory.fraction
        s.alerts.evaluate(s.cpu.total, alerts_mod.memory_pressure(avail), s.thermal.cpu, s.battery.percent,
                          s.battery.on_power, self._disk, max(s.network.up, s.network.down), self.prefs['fahrenheit'])

    def alert_raised(self, kind, message, notify):
        if self.prefs['alert_eyes']:
            self.state.eyes.alarm()
            self.eyes_wake()
        if notify:
            n = Gio.Notification.new('BoostBar: ' + alerts_mod.TITLES[kind])
            n.set_body(message)
            n.set_icon(Gio.ThemedIcon.new('boostbar'))
            try:
                self.send_notification('alert-' + kind, n)
            except Exception:
                pass

    def on_battery(self):
        if time.monotonic() - self._battery_at > 10:
            self._battery_at, self._battery = time.monotonic(), power.on_battery()
        return self._battery

    def reduce_motion(self):
        """The desktop's 'animations off' (GNOME: Settings > Accessibility > Reduce Animation)."""
        try:
            return not Gtk.Settings.get_default().props.gtk_enable_animations
        except Exception:
            return False

    def hot_corner(self, corner, rect):
        action = (self.prefs['corners'] or {}).get(corner)
        if action == 'keep_awake':
            on = not self.state.keep_awake.on
            self.set_keep_awake(on, None)
            self.toast.show('Keep Awake ON' if on else 'Keep Awake OFF', corner, rect)
        elif action == 'screensaver':
            self.toast.show('Screen saver…', corner, rect)
            GLib.timeout_add(500, lambda: power.start_screensaver() and False)
        elif action == 'lock':
            self.toast.show('Locking…', corner, rect)
            GLib.timeout_add(400, lambda: power.lock_screen() and False)
        elif action == 'display_off':
            self.toast.show('Display off…', corner, rect)
            GLib.timeout_add(600, lambda: power.display_off() and False)
        elif action == 'sleep':
            self.toast.show('Sleeping…', corner, rect)
            self.set_keep_awake(False, None)
            GLib.timeout_add(800, lambda: power.suspend() and False)

    def redraw(self):
        if self.bar.get_visible():
            self.bar.area.queue_draw()
        if self.popup.get_visible():
            self.popup.queue_draw()
        return False

    def schedule_eyes(self, ms, from_tick=False):
        if ms == self.eyes_interval and not from_tick:
            return
        if getattr(self, 'eyes_source', None) and not from_tick:
            GLib.source_remove(self.eyes_source)
        self.eyes_interval = ms
        self.eyes_source = GLib.timeout_add(ms, self.eyes_tick)

    def eyes_wake(self):
        self.eyes_still = 0
        self.schedule_eyes(33)

    def eyes_tick(self):
        """Follow the pointer: 30 times a second while it moves, then 4 a second, then once a second when still."""
        if not (self.prefs['show_eyes'] and self.bar.get_visible() and self.bar.get_window()):
            if self.eyes_interval != 1000:
                self.schedule_eyes(1000, from_tick=True)
                return False
            return True
        e = self.state.eyes
        changed = e.tick()
        try:
            seat = Gdk.Display.get_default().get_default_seat()
            _, x, y = seat.get_pointer().get_position()
            _, ox, oy = self.bar.get_window().get_origin()
            sc = self.bar.scale
            p = ((x - ox) / sc, (y - oy) / sc)
        except Exception:
            p = None
        if p != self.last_pointer:
            self.last_pointer = p
            e.pointer = p
            changed = True
            self.eyes_still = 0
        else:
            self.eyes_still += 1
        if changed:
            k = next(((x, w) for kk, x, w in self.strip.pieces if kk == 'eyes'), None)
            if k:
                sc = self.bar.scale
                self.bar.area.queue_draw_area(int(k[0] * sc) - 2, 0, int(k[1] * sc) + 4, int(render.H * sc))
        want = 33 if self.eyes_still < 30 else (250 if self.eyes_still < 50 else 1000)
        if want != self.eyes_interval:
            self.schedule_eyes(want, from_tick=True)   # this source ends by returning False
            return False
        return True

    # -- windows ------------------------------------------------------------------------------------------------

    def open_settings(self, page=None):
        from .settings_window import SettingsWindow
        if getattr(self, 'settings', None) is None:
            self.settings = SettingsWindow(self)
            self.settings.connect('destroy', lambda *a: setattr(self, 'settings', None))
        if page:
            self.settings.show_page(page)
        self.settings.present()

    def welcome(self):
        self.prefs['welcome_shown'] = True
        tray = ('The tray icon carries the same menu and a short readout.' if self.indicator or self.status_icon else
                'Your desktop has no tray for the icon (on GNOME, the AppIndicator extension adds one), so the bar is how you reach the menu.')
        d = Gtk.MessageDialog(message_type=Gtk.MessageType.INFO, text='Welcome to BoostBar for Linux (beta)')
        d.format_secondary_text(
            'The bar is at the top right of your screen (or, with BoostBar\'s GNOME extension on, in the top bar). '
            'Drag it anywhere, click it for the menu, and point at a piece for its chart. ' + tray + ' Settings is in the menu.\n\nThis is a beta: if something looks wrong, open an '
            'issue on GitHub.')
        d.add_button('Open Settings', 1)
        d.add_button('Got It', Gtk.ResponseType.OK)
        d.set_default_response(Gtk.ResponseType.OK)
        r = d.run()
        d.destroy()
        if r == 1:
            self.open_settings()
        return False

    def about(self):
        d = Gtk.AboutDialog()
        d.set_program_name('BoostBar')
        d.set_version(updater.current_version() + ' (beta for Linux)')
        d.set_comments('A free flying bread tribute for your desktop: network, CPU, memory, battery, temperature and '
                       'weather at a glance, with googly eyes.')
        d.set_website('https://github.com/macsboost/BoostBar')
        d.set_website_label('github.com/macsboost/BoostBar')
        d.set_copyright('© 2026 MacsBoost / X1 Racing · Mac McAlpine')
        d.set_license_type(Gtk.License.MIT_X11)
        d.set_logo_icon_name('boostbar')
        d.set_authors(['Mac McAlpine'])
        d.add_credit_section('Thanks', ['Dave Plummer, for the HDD LED inspiration (tmog.org)'])
        d.run()
        d.destroy()

    def check_updates(self, user_initiated):
        def done(rel, err):
            GLib.idle_add(self._updates_result, rel, err, user_initiated)
        updater.check(done)
        return False

    def _updates_result(self, rel, err, user_initiated):
        mine = updater.installed_version()
        if err:
            if user_initiated:
                self._message("Couldn't check for updates", err)
            return False
        if not updater.deb_newer(rel['version'], mine):
            if user_initiated:
                self._message("You're up to date", 'BoostBar %s is the newest version.' % mine)
            return False
        if not user_initiated and getattr(self, 'declined', None) == rel['version']:
            return False
        from . import update_dialog
        ok = update_dialog.run(self, rel, mine, updater.APT_COMMAND)
        if ok and rel.get('apt'):
            Gtk.Clipboard.get(Gdk.SELECTION_CLIPBOARD).set_text(updater.APT_COMMAND, -1)
        elif ok:
            open_url(rel['url'])
        else:
            self.declined = rel['version']
        return False

    def _message(self, title, body):
        d = Gtk.MessageDialog(message_type=Gtk.MessageType.INFO, buttons=Gtk.ButtonsType.OK, text=title)
        d.format_secondary_text(body)
        d.run()
        d.destroy()


def main():
    logfile.install(updater.installed_version())
    app = App()
    # Ctrl+C in a terminal: PyGObject quits the app and then raises KeyboardInterrupt on the way out, which printed a
    # traceback that read like a crash. The app has already quit normally by then, so this is a plain exit.
    try:
        return app.run(None)
    except KeyboardInterrupt:
        return 0
