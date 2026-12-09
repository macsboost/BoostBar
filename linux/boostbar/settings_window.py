"""Settings: what the bar shows, the tray readout, weather, starting at login, updates."""
import threading

from gi.repository import GLib, Gtk

from . import prefs as prefs_mod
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
