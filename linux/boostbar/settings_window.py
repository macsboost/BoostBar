"""Settings: what the bar shows, the tray readout, weather, starting at login, updates."""
import threading

from gi.repository import GLib, Gtk

from . import alerts as alerts_mod, corners as corners_mod, lights as lights_mod, power, prefs as prefs_mod
from .weather import geocode


class SettingsWindow(Gtk.Window):
    def __init__(self, app):
        super().__init__(title='BoostBar Settings')
        self.app = app
        self.p = app.prefs
        self.set_default_size(440, 0)
        self.set_resizable(False)
        self.set_icon_name('boostbar')
        nb = Gtk.Notebook()
        nb.append_page(self.page_bar(), Gtk.Label(label='Bar'))
        nb.append_page(self.page_weather(), Gtk.Label(label='Weather'))
        nb.append_page(self.page_lights(), Gtk.Label(label='Lights'))
        nb.append_page(self.page_alerts(), Gtk.Label(label='Alerts'))
        nb.append_page(self.page_awake(), Gtk.Label(label='Keep Awake'))
        nb.append_page(self.page_general(), Gtk.Label(label='General'))
        self.add(nb)
        self.show_all()

    # -- helpers ----------------------------------------------------------------------------------------------

    def box(self):
        b = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6)
        b.set_border_width(16)
        return b

    def header(self, box, text):
        l = Gtk.Label(xalign=0)
        l.set_markup('<b>%s</b>' % GLib.markup_escape_text(text))
        l.set_margin_top(6)
        box.pack_start(l, False, False, 0)

    def note(self, box, text):
        l = Gtk.Label(label=text, xalign=0)
        l.set_line_wrap(True)
        l.set_max_width_chars(52)
        l.get_style_context().add_class('dim-label')
        box.pack_start(l, False, False, 0)
        return l

    def check(self, box, text, key):
        c = Gtk.CheckButton(label=text)
        c.set_active(bool(self.p[key]))
        c.connect('toggled', lambda b: self.p.__setitem__(key, b.get_active()))
        box.pack_start(c, False, False, 0)
        return c

    def combo(self, box, text, items, key, cast=str):
        row = Gtk.Box(spacing=8)
        l = Gtk.Label(label=text, xalign=0)
        l.set_size_request(150, -1)
        row.pack_start(l, False, False, 0)
        c = Gtk.ComboBoxText()
        for k, t in items:
            c.append(str(k), t)
        c.set_active_id(str(self.p[key]))
        c.connect('changed', lambda w: self.p.__setitem__(key, cast(w.get_active_id())))
        row.pack_start(c, False, False, 0)
        box.pack_start(row, False, False, 0)
        return c

    def slider(self, box, text, key, lo=0, hi=100):
        row = Gtk.Box(spacing=8)
        l = Gtk.Label(label=text, xalign=0)
        l.set_size_request(150, -1)
        row.pack_start(l, False, False, 0)
        s = Gtk.Scale.new_with_range(Gtk.Orientation.HORIZONTAL, lo, hi, 1)
        s.set_value(float(self.p[key]))
        s.set_draw_value(False)
        s.set_hexpand(True)
        s.connect('value-changed', lambda w: self.p.__setitem__(key, int(w.get_value())))
        row.pack_start(s, True, True, 0)
        box.pack_start(row, False, False, 0)

    # -- pages ------------------------------------------------------------------------------------------------

    def page_bar(self):
        b = self.box()
        self.header(b, 'Show in the bar')
        s = self.app.state
        for key, text in (('eyes', 'Googly eyes'), ('network', 'Network graph (upload above, download below)'),
                          ('disk', 'Disk lights (reading, writing)'), ('battery', 'Battery'), ('cpu', 'CPU'),
                          ('gpu', 'GPU'), ('memory', 'Memory'), ('temperature', 'CPU temperature'), ('weather', 'Weather')):
            c = self.check(b, text, 'show_' + key)
            missing = {'battery': s.battery.percent is None, 'gpu': not s.gpu.available, 'temperature': s.thermal.cpu is None}.get(key)
            if missing:
                c.set_label(text + ' (not found on this computer)')
        self.header(b, 'Where BoostBar shows')
        self.check(b, 'Show the bar on the desktop', 'show_desktop_bar')
        row = Gtk.Box(spacing=8)
        row.pack_start(Gtk.Label(label='Bar size'), False, False, 0)
        size = Gtk.ComboBoxText()
        sizes = [(1.0, 'Normal'), (1.25, 'Larger'), (1.5, 'Large'), (2.0, 'Double')]
        for v, t in sizes:
            size.append(str(v), t)
        size.set_active_id(str(float(self.p['bar_scale'] or 1.0)))
        size.connect('changed', lambda c: self.p.__setitem__('bar_scale', float(c.get_active_id())))
        row.pack_start(size, False, False, 0)
        b.pack_start(row, False, False, 0)
        row = Gtk.Box(spacing=8)
        row.pack_start(Gtk.Label(label='Next to the tray icon'), False, False, 0)
        lab = Gtk.ComboBoxText()
        for k, t in prefs_mod.TRAY_LABELS:
            lab.append(k, t)
        lab.set_active_id(self.p['tray_label'])
        lab.connect('changed', lambda c: self.p.__setitem__('tray_label', c.get_active_id()))
        row.pack_start(lab, False, False, 0)
        b.pack_start(row, False, False, 0)
        tray = self.app.indicator is not None or self.app.status_icon is not None
        self.note(b, 'Drag the bar to move it; click it for the menu. On Wayland desktops, the bar may not stay above '
                     'other windows, and it opens at the top right each time.' if tray else
                  'No tray was found on this desktop, so the bar stays on (it is how you reach the menu). On GNOME, the '
                  'AppIndicator extension adds a tray.')
        return b

    def page_weather(self):
        b = self.box()
        self.header(b, 'Place')
        row = Gtk.Box(spacing=8)
        self.place = Gtk.Entry()
        self.place.set_placeholder_text('A city ("Myrtle Beach, SC") or a US ZIP code')
        self.place.set_text(self.p['weather_place'] or '')
        self.place.set_hexpand(True)
        self.place.connect('activate', lambda e: self.find_place())
        go = Gtk.Button(label='Set')
        go.connect('clicked', lambda *_: self.find_place())
        row.pack_start(self.place, True, True, 0)
        row.pack_start(go, False, False, 0)
        b.pack_start(row, False, False, 0)
        self.place_note = self.note(b, 'BoostBar never looks up where this computer is: it uses the place you type. '
                                       'Weather comes from Open-Meteo.')
        self.header(b, 'Units')
        self.check(b, 'Fahrenheit and mph (off: Celsius and km/h)', 'fahrenheit')
        return b

    def find_place(self):
        text = self.place.get_text().strip()
        if not text:
            self.p['weather_lat'] = None
            self.p['weather_lon'] = None
            self.p['weather_place'] = ''
            self.place_note.set_text('No place set: the weather piece waits for one.')
            return
        self.place_note.set_text('Looking up "%s"…' % text)

        def work():
            try:
                lat, lon, name = geocode(text)
                GLib.idle_add(self.place_found, lat, lon, name)
            except Exception as e:
                msg = str(e) if isinstance(e, ValueError) else "The place couldn't be looked up (offline?)."
                GLib.idle_add(self.place_note.set_text, msg)
        threading.Thread(target=work, daemon=True).start()

    def place_found(self, lat, lon, name):
        self.p['weather_place'] = name
        self.p['weather_lon'] = lon
        self.p['weather_lat'] = lat     # (last: this one refreshes the weather)
        self.place.set_text(name)
        self.place_note.set_text('Weather for %s.' % name)
        return False

    def page_lights(self):
        b = self.box()
        self.header(b, 'Holiday lights')
        self.check(b, 'Hang holiday lights along the top of the screen', 'lights_on')
        self.check(b, 'Put a light switch in the bar', 'show_lights_switch')
        self.combo(b, 'Pattern', lights_mod.PATTERNS, 'lights_pattern')
        self.combo(b, 'Colors', [(k, t) for k, t, _ in lights_mod.PALETTES], 'lights_palette')
        self.combo(b, 'Bulbs', lights_mod.BULBS, 'lights_bulb')
        self.slider(b, 'Speed', 'lights_speed')
        self.slider(b, 'How many twinkle', 'lights_intensity')
        self.slider(b, 'Brightness', 'lights_brightness', 20, 100)
        self.note(b, 'Clicks go straight through the bulbs. The lights rest while nothing moves, step 15 times a second '
                     'on battery, and hold still when the desktop\'s animations are turned off.' +
                  (' On Wayland the desktop decides where windows go, so the string may not sit at the very top.' if power.wayland() else '') +
                  ('' if lights_mod.LightsOverlay.can_show() else ' This desktop has its compositor off, which see-through windows '
                   'need, so the lights stay down until it is turned on.'))
        return b

    def page_alerts(self):
        b = self.box()
        self.header(b, 'Alert me when')
        grid = Gtk.Grid(column_spacing=10, row_spacing=6)
        ac = self.app.state.alerts
        for row, k in enumerate(alerts_mod.KINDS):
            c = Gtk.CheckButton(label=alerts_mod.TITLES[k])
            c.set_active(ac.on(k))
            c.connect('toggled', lambda w, kk=k: ac.set(kk + '.on', w.get_active()))
            grid.attach(c, 0, row, 1, 1)
            if k == 'memory':
                m = Gtk.ComboBoxText()
                m.append('0', 'Elevated or critical')
                m.append('1', 'Critical only')
                m.set_active_id('0' if ac.threshold(k) < 0.5 else '1')
                m.connect('changed', lambda w: ac.set('memory.threshold', float(w.get_active_id())))
                grid.attach(m, 1, row, 2, 1)
                continue
            lo, hi = {'cpu': (50, 100), 'heat': (60, 110), 'battery': (5, 50), 'disk': (1, 50), 'network': (1, 1000)}[k]
            sp = Gtk.SpinButton.new_with_range(lo, hi, 1)
            sp.set_value(ac.threshold(k))
            sp.connect('value-changed', lambda w, kk=k: ac.set(kk + '.threshold', w.get_value()))
            grid.attach(sp, 1, row, 1, 1)
            grid.attach(Gtk.Label(label=alerts_mod.UNITS[k], xalign=0), 2, row, 1, 1)
        b.pack_start(grid, False, False, 0)
        self.note(b, 'CPU has to stay busy for a minute; heat for 10 seconds; memory pressure for 5 seconds. The '
                     'temperature is in °C. The disk is the one holding the system (/).')
        self.header(b, 'When one trips')
        self.check(b, 'Show a red dot on the bar', 'alert_badge')
        self.check(b, 'Startle the googly eyes', 'alert_eyes')
        self.check(b, 'Send a desktop notification (at most every 15 minutes for each alert)', 'alert_notify')
        return b

    def page_awake(self):
        b = self.box()
        self.header(b, 'Keep awake')
        self.check(b, 'Keep the display on too (not only the computer)', 'keep_display_awake')
        self.note(b, 'Turn Keep Awake on from the menu, for a while or until you turn it off. A coffee cup shows in the '
                     'bar while it is on. It asks the desktop politely and ends when BoostBar quits.')
        self.header(b, 'Hot corners')
        corners = dict(self.p['corners'] or {})
        for k, t in corners_mod.CORNERS[1:]:
            row = Gtk.Box(spacing=8)
            l = Gtk.Label(label=t, xalign=0)
            l.set_size_request(150, -1)
            row.pack_start(l, False, False, 0)
            c = Gtk.ComboBoxText()
            c.append('none', 'Nothing')
            for a, at in corners_mod.ACTIONS:
                c.append(a, at)
            c.set_active_id(corners.get(k) or 'none')
            c.connect('changed', lambda w, kk=k: self._set_corner(kk, w.get_active_id()))
            row.pack_start(c, False, False, 0)
            b.pack_start(row, False, False, 0)
        if power.wayland():
            self.note(b, 'Hot corners need an X11 session: on Wayland the desktop doesn\'t tell apps where the pointer is.')
        else:
            self.note(b, 'Rest the pointer in the corner for a moment.' +
                      (' GNOME uses the top-left corner for Activities.' if 'gnome' in power.desktop() else ''))
        self.header(b, 'Screen saver')
        row = Gtk.Box(spacing=8)
        for text, fn in (('Start Screen Saver', lambda: GLib.timeout_add(500, lambda: power.start_screensaver() and False)),
                         ('Lock Screen', power.lock_screen), ('Screen Saver Settings…', power.open_screensaver_settings)):
            bt = Gtk.Button(label=text)
            bt.connect('clicked', lambda w, f=fn: f())
            row.pack_start(bt, False, False, 0)
        b.pack_start(row, False, False, 0)
        self.note(b, 'These use your desktop\'s own screen saver and lock. BoostBar\'s screen saver pack isn\'t on Linux yet.')
        return b

    def _set_corner(self, corner, action):
        c = dict(self.p['corners'] or {})
        c[corner] = None if action == 'none' else action
        self.p['corners'] = c

    def page_general(self):
        b = self.box()
        self.header(b, 'Start')
        auto = Gtk.CheckButton(label='Start BoostBar when I log in')
        auto.set_active(prefs_mod.autostart_enabled())
        auto.connect('toggled', lambda c: prefs_mod.set_autostart(c.get_active()))
        b.pack_start(auto, False, False, 0)
        self.header(b, 'Updates')
        self.check(b, 'Check for updates automatically (at start and once a day)', 'check_updates')
        btn = Gtk.Button(label='Check for Updates Now')
        btn.connect('clicked', lambda *_: self.app.check_updates(True))
        btn.set_halign(Gtk.Align.START)
        b.pack_start(btn, False, False, 0)
        self.note(b, 'The beta tells you when a new .deb is out and opens its download; install it the way you '
                     'installed this one. BoostBar sends nothing about you anywhere.')
        self.header(b, 'About')
        row = Gtk.Box(spacing=8)
        for text, fn in (('About BoostBar', self.app.about), ('GitHub', lambda: self._open('https://github.com/macsboost/BoostBar'))):
            bt = Gtk.Button(label=text)
            bt.connect('clicked', lambda w, f=fn: f())
            row.pack_start(bt, False, False, 0)
        b.pack_start(row, False, False, 0)
        return b

    def _open(self, url):
        from .app import open_url
        open_url(url)
