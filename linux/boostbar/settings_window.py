"""Settings: what the bar shows, the tray readout, weather, starting at login, updates."""
import threading

from gi.repository import GLib, Gtk

from . import alerts as alerts_mod, corners as corners_mod, lights as lights_mod, power, prefs as prefs_mod
from . import radar as radar_mod
from . import stations as stations_mod, weather as weather_mod, wxmodel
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
        nb.append_page(self.page_style(), Gtk.Label(label='Style'))
        nb.append_page(self.page_weather(), Gtk.Label(label='Weather'))
        nb.append_page(self.page_lights(), Gtk.Label(label='Lights'))
        nb.append_page(self.page_alerts(), Gtk.Label(label='Alerts'))
        nb.append_page(self.page_awake(), Gtk.Label(label='Keep Awake'))
        nb.append_page(self.page_clipbridge(), Gtk.Label(label='ClipBridge'))
        nb.append_page(self.page_general(), Gtk.Label(label='General'))
        self.nb = nb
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
        self.header(b, 'Show in the bar, left to right')
        self.rows = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=2)
        b.pack_start(self.rows, False, False, 0)
        self.fill_rows()
        self.note(b, 'The arrows move a piece left or right in the bar.')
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

    def fill_rows(self):
        """The pieces in their order, each with a tick box and arrows to move it."""
        for c in self.rows.get_children():
            self.rows.remove(c)
        s = self.app.state
        titles = dict(prefs_mod.PIECES)
        order = list(self.p['order'])
        for i, key in enumerate(order):
            row = Gtk.Box(spacing=4)
            text = titles[key]
            if {'battery': s.battery.percent is None, 'gpu': not s.gpu.available, 'temperature': s.thermal.cpu is None}.get(key):
                text += ' (not found on this computer)'
            c = Gtk.CheckButton(label=text)
            c.set_active(bool(self.p['show_' + key]))
            c.connect('toggled', lambda w, k=key: self.p.__setitem__('show_' + k, w.get_active()))
            row.pack_start(c, True, True, 0)
            for arrow, step, tip in (('go-up-symbolic', -1, 'Move left in the bar'), ('go-down-symbolic', 1, 'Move right in the bar')):
                bt = Gtk.Button.new_from_icon_name(arrow, Gtk.IconSize.MENU)
                bt.set_relief(Gtk.ReliefStyle.NONE)
                bt.set_tooltip_text(tip)
                bt.set_sensitive(0 <= i + step < len(order))
                bt.connect('clicked', lambda w, k=key, d=step: self.move_piece(k, d))
                row.pack_start(bt, False, False, 0)
            self.rows.pack_start(row, False, False, 0)
        self.rows.show_all()

    def move_piece(self, key, step):
        order = list(self.p['order'])
        i = order.index(key)
        j = i + step
        if 0 <= j < len(order):
            order[i], order[j] = order[j], order[i]
            self.p['order'] = order
            self.fill_rows()

    def page_style(self):
        b = self.box()
        self.header(b, 'How the pieces look')
        self.combo(b, 'Network', [('graph', 'Graph'), ('slim', 'Slim bar (up above, down below)'), ('text', 'Numbers')], 'network_style')
        self.combo(b, 'CPU', [('graph', 'Graph with a number'), ('slim', 'Slim bar')], 'cpu_style')
        self.combo(b, 'GPU', [('graph', 'Graph with a number'), ('slim', 'Slim bar')], 'gpu_style')
        self.combo(b, 'Memory', [('bar', 'Bar with a number'), ('slim', 'Slim bar')], 'memory_style')
        self.combo(b, 'Boost gauge reads', prefs_mod.GAUGE_READS, 'gauge_reads')
        self.check(b, 'Label the pieces with stacked text: NET, CPU, GPU, MEM', 'stacked_labels')
        self.combo(b, 'Readings', [(1, 'Once a second'), (2, 'Twice a second'), (5, '5 times a second')], 'updates_per_second', cast=int)
        self.note(b, 'Faster readings make livelier graphs and use a little more of the CPU.')
        self.header(b, 'Googly eyes')
        self.check(b, 'Moods: sweating when the CPU is busy, sleepy when nothing is happening', 'eye_moods')
        self.combo(b, 'Santa hat', [('december', 'In December'), ('always', 'Always'), ('never', 'Never')], 'santa_hat')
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
        here = Gtk.Button(label='Use My Location')
        here.set_halign(Gtk.Align.START)
        here.connect('clicked', lambda *_: self.use_location())
        b.pack_start(here, False, False, 0)
        self.place_note = self.note(b, 'BoostBar uses the place you type. It only asks the desktop where this computer '
                                       'is when you click Use My Location, once, to the nearest city.')

        self.header(b, 'Forecast')
        self.combo(b, 'Source', weather_mod.SOURCES, 'weather_source')
        self.note(b, 'The Weather Service is public-domain data for the United States and needs no key. Open-Meteo covers '
                     'the whole world and adds a minutes-until-rain countdown; its free service is for non-commercial use '
                     '(open-meteo.com/en/terms). Severe weather alerts come from the Weather Service (US only) either way.')

        self.header(b, 'Weather station')
        station_combo = self.combo(b, 'Station', stations_mod.KINDS, 'weather_station')
        host = self.entry(b, 'Address', 'weather_station_host', 'the station\'s address on your network, e.g. 192.168.1.50')
        tid = self.entry(b, 'Station ID', 'weather_tempest_id', 'the number in your station\'s tempestwx.com address')
        tok_row = Gtk.Box(spacing=8)
        tl = Gtk.Label(label='Access token', xalign=0)
        tl.set_size_request(150, -1)
        tok = Gtk.Entry()
        tok.set_visibility(False)
        tok.set_hexpand(True)
        keyring = stations_mod.keyring_available()
        tok.set_placeholder_text('kept in your desktop\'s keyring' if keyring else 'needs gir1.2-secret-1 (a keyring) to save it')
        tok.set_sensitive(keyring)
        if keyring and stations_mod.get_token():
            tok.set_text('••••••••')

        def save_token(*_):
            v = tok.get_text()
            if v == '••••••••':
                return
            if stations_mod.set_token(v):
                self.p['weather_station_rev'] = int(self.p.get('weather_station_rev', 0)) + 1
                tok.set_text('••••••••' if v.strip() else '')
        tok.connect('activate', save_token)
        tok.connect('focus-out-event', lambda *a: save_token() or False)
        tok_row.pack_start(tl, False, False, 0)
        tok_row.pack_start(tok, True, True, 0)
        b.pack_start(tok_row, False, False, 0)
        self.station_status = self.note(b, '')

        def show_station_fields(*_):
            k = self.p.get('weather_station', 'none')
            host.get_parent().set_visible(k in stations_mod.NEEDS_HOST)
            tid.get_parent().set_visible(k == 'tempest_online')
            tok_row.set_visible(k == 'tempest_online')
            self.app.state.weather.sync_station()
            self.refresh_station_status()
        station_combo.connect('changed', show_station_fields)

        def tick():
            if not self.get_visible():
                return False
            self.refresh_station_status()
            return True
        GLib.timeout_add_seconds(3, tick)
        self.note(b, 'A station on your own network supplies what is happening right now: temperature, wind, rain and '
                     'lightning (Tempest, or Ecowitt with its lightning sensor). The forecast, alerts and radar still come '
                     'from the source above. Tempest online is for a station that is not on this network: it needs the '
                     'owner\'s access token from tempestwx.com ▸ Settings ▸ Data Authorizations.')

        self.header(b, 'What takes over the tile')
        self.check(b, 'Always show the temperature', 'weather_temp_only')
        self.note(b, 'Otherwise the most urgent of these that is happening takes the tile, top first. Anything outranked '
                     'shows as a dot on the glyph, and the hover lists it all.')
        for rung, title in wxmodel.RUNGS:
            c = Gtk.CheckButton(label=title)
            c.set_margin_start(20)
            c.set_active(rung not in (self.p.get('weather_rungs_off') or []))

            def flip(btn, r=rung):
                off = [x for x in (self.p.get('weather_rungs_off') or []) if x != r]
                if not btn.get_active():
                    off.append(r)
                self.p['weather_rungs_off'] = off
            c.connect('toggled', flip)
            b.pack_start(c, False, False, 0)
        self.slider(b, 'Gusts from (mph)', 'weather_gust_mph', 15, 80)
        self.slider(b, 'Lightning within (miles)', 'weather_lightning_mi', 3, 25)
        self.slider(b, 'Rain chance from (%, coming hour)', 'weather_pop', 30, 95)
        self.check(b, 'Alternate an urgent reading with the temperature every few seconds', 'weather_cycle')
        self.note(b, 'A reading takes the tile the moment it trips and lets go only after things have stayed calm for a '
                     'while (30 minutes after the last lightning strike, 10 for wind and temperature, 5 for rain), so the '
                     'tile never flickers at a threshold.')
        self.header(b, 'In the hover')
        self.check(b, 'Show the radar loop (rain in the last hour, from RainViewer)', 'weather_radar')
        self.combo(b, 'Radar', radar_mod.STYLES, 'weather_radar_style')
        self.combo(b, 'Radar zoom', radar_mod.SPANS, 'weather_radar_span')
        self.note(b, 'The radar is fetched only when you point at the weather, over an OpenStreetMap map. RainViewer covers the whole world; NEXRAD covers the contiguous US (RainViewer stands in elsewhere).')
        self.note(b, 'Click the weather piece for the radar window: a bigger map with a time slider, warnings, rain '
                     'timing and your station\'s readings.')
        self.header(b, 'Units')
        self.check(b, 'Fahrenheit and mph (off: Celsius and km/h)', 'fahrenheit')
        for row in (host.get_parent(), tid.get_parent(), tok_row):
            row.set_no_show_all(True)               # shown only for the station kinds that use them
            for child in row.get_children():
                child.show()
        show_station_fields()
        sc = Gtk.ScrolledWindow()
        sc.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
        sc.add(b)
        return sc

    def entry(self, box, text, key, placeholder=''):
        row = Gtk.Box(spacing=8)
        l = Gtk.Label(label=text, xalign=0)
        l.set_size_request(150, -1)
        e = Gtk.Entry()
        e.set_text(str(self.p.get(key) or ''))
        e.set_placeholder_text(placeholder)
        e.set_hexpand(True)

        def save(*_):
            v = e.get_text().strip()
            if v != (self.p.get(key) or ''):
                self.p[key] = v
                self.app.state.weather.sync_station()
                self.refresh_station_status()
        e.connect('activate', save)
        e.connect('focus-out-event', lambda *a: save() or False)
        row.pack_start(l, False, False, 0)
        row.pack_start(e, True, True, 0)
        box.pack_start(row, False, False, 0)
        return e

    def refresh_station_status(self):
        w = self.app.state.weather
        st = w.station
        if not hasattr(self, 'station_status'):
            return
        if self.p.get('weather_station', 'none') == 'none':
            self.station_status.set_text('')
        elif st is None:
            self.station_status.set_text('Add the station\'s address above.' if self.p.get('weather_station') in stations_mod.NEEDS_HOST
                                         else 'Not started.')
        else:
            lines = [st.status()]
            if st.live:
                lines += w.readings()[:3]
            self.station_status.set_text('\n'.join(lines))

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

    def use_location(self):
        from .weather import locate
        self.place_note.set_text('Asking the desktop where this computer is…')

        def done(lat, lon, why):
            if why:
                self.place_note.set_text(why)
            else:
                self.place_found(lat, lon, 'My location (%.2f, %.2f)' % (lat, lon))
        locate(done)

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
        self.awake_check = Gtk.CheckButton(label='Keep this computer awake')
        self.awake_handler = self.awake_check.connect('toggled', lambda w: self.app.set_keep_awake(w.get_active(), None))
        b.pack_start(self.awake_check, False, False, 0)
        self.display_check = self.check(b, 'Keep the display on too (not only the computer)', 'keep_display_awake')
        self.display_check.set_margin_start(20)
        self.sync_awake()
        self.note(b, 'It is in the menu too, where it can also run for a set time. A coffee cup shows in the '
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

    def sync_awake(self):
        """The Keep Awake boxes follow the state; what goes with it is greyed out while it's off."""
        ka = getattr(getattr(self.app, 'state', None), 'keep_awake', None)
        on = bool(ka and ka.on)
        self.awake_check.handler_block(self.awake_handler)
        self.awake_check.set_active(on)
        self.awake_check.handler_unblock(self.awake_handler)
        self.display_check.set_active(bool(self.p['keep_display_awake']))
        self.display_check.set_sensitive(on)

    def _set_corner(self, corner, action):
        c = dict(self.p['corners'] or {})
        c[corner] = None if action == 'none' else action
        self.p['corners'] = c

    def show_page(self, title):
        for i in range(self.nb.get_n_pages()):
            if self.nb.get_tab_label_text(self.nb.get_nth_page(i)) == title:
                self.nb.set_current_page(i)

    def page_clipbridge(self):
        """ClipBridge: the switch here; the rest of its settings are in its own window (click the paperclip)."""
        b = self.box()
        cb = self.app.clipbridge
        self.header(b, 'ClipBridge')
        on = self.check(b, 'Enable ClipBridge', 'clipbridge_enabled')
        self.note(b, 'Copy on one of your machines and paste on another: Macs, Windows PCs and Linux machines running '
                     'ClipBridge. Copies go straight between your own machines, over your network or by Bluetooth, '
                     'encrypted. No server carries them.')
        show = self.check(b, 'Show the paperclip in the bar', 'show_clipbridge')
        # December 2026: Pair is the one thing to find here: big, in the theme's highlight colour (suggested-action).
        pair = Gtk.Button()
        pl = Gtk.Box(spacing=6)
        pl.pack_start(Gtk.Image.new_from_icon_name('insert-link-symbolic', Gtk.IconSize.LARGE_TOOLBAR), False, False, 0)
        pt = Gtk.Label()
        pt.set_markup('<b>Pair</b>')
        pl.pack_start(pt, False, False, 0)
        pair.add(pl)
        pair.get_style_context().add_class('suggested-action')
        pair.set_size_request(140, 38)
        pair.set_halign(Gtk.Align.START)
        pair.connect('clicked', lambda w: cb.add_machine())
        b.pack_start(pair, False, False, 4)
        self.note(b, 'Put the other machine next to this one and press Pair on both.')
        status = Gtk.Label(xalign=0)
        status.set_line_wrap(True)
        status.set_max_width_chars(52)
        b.pack_start(status, False, False, 0)
        row = Gtk.Box(spacing=8)
        buttons = []
        for text, fn in (('ClipBridge Settings…', cb.open), ('Speed Test…', cb.speed_test)):
            bt = Gtk.Button(label=text)
            bt.connect('clicked', lambda w, f=fn: f())
            row.pack_start(bt, False, False, 0)
            buttons.append(bt)
        b.pack_start(row, False, False, 0)
        self.check(b, 'Enable Bluetooth', 'clipbridge_bluetooth')
        self.note(b, 'Off: ClipBridge doesn\'t use Bluetooth at all, and copies go over the network only.')
        self.check(b, 'Pop up a transfer\'s progress', 'clipbridge_popup_transfers')
        self.note(b, 'A transfer that takes more than a moment opens the paperclip\'s hover by itself, with a pie of its '
                     'progress, its speed and the time left. It closes a couple of seconds after the transfer ends.')
        self.check(b, 'Show transfer progress in the bar', 'clipbridge_progress_in_bar')
        self.note(b, 'A small bar beside the paperclip, filling left to right, with the speed under it. The paperclip '
                     'rests white while another machine is linked by the network, and blue when the only links are '
                     'Bluetooth; a copy from another machine turns it green while it\'s ready to paste, and for 2 minutes its hover '
                     'shows the copy in the radar\'s place.')
        self.note(b, 'Pairing, the machines in your group, what gets sent and how are all in ClipBridge\'s own window. '
                     'Click the paperclip in the bar to open it. A copy from another machine turns the paperclip green '
                     'while it\'s ready to paste. While the ClipBridge app is running, ClipBridge here stays off; '
                     'it uses the beta\'s group, so nothing has to be paired again.')

        def refresh():
            status.set_text(cb.headline())
            show.set_sensitive(on.get_active())
            for bt in buttons + [pair]:
                bt.set_sensitive(cb.running)
            return True
        refresh()
        src = GLib.timeout_add(1000, refresh)
        self.connect('destroy', lambda *a: GLib.source_remove(src))
        return b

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
        for text, fn in (('About BoostBar', self.app.about), ('GitHub', lambda: self._open('https://github.com/macsboost/BoostBar')),
                         ('Licenses', self.licenses), ('Open Log Folder', self.log_folder)):
            bt = Gtk.Button(label=text)
            bt.connect('clicked', lambda w, f=fn: f())
            row.pack_start(bt, False, False, 0)
        b.pack_start(row, False, False, 0)
        return b

    def licenses(self):
        import os
        local = '/usr/share/doc/boostbar/copyright'
        self._open('file://' + local if os.path.exists(local) else 'https://github.com/macsboost/BoostBar/blob/main/LICENSE')

    def log_folder(self):
        import os
        from . import logfile
        os.makedirs(logfile.DIR, exist_ok=True)
        self._open('file://' + logfile.DIR)

    def _open(self, url):
        from .app import open_url
        open_url(url)
