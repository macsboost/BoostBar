"""Settings, kept in ~/.config/boostbar/settings.json. A missing file means a fresh install, which starts set up
like a fresh Mac or Windows install wherever the feature exists on Linux."""
import json
import os

CONFIG_DIR = os.path.join(os.environ.get('XDG_CONFIG_HOME') or os.path.expanduser('~/.config'), 'boostbar')
PATH = os.path.join(CONFIG_DIR, 'settings.json')
AUTOSTART = os.path.join(os.environ.get('XDG_CONFIG_HOME') or os.path.expanduser('~/.config'), 'autostart', 'boostbar.desktop')

DEFAULTS = {
    # the pieces of the bar, left to right
    'show_eyes': True,
    'show_network': True,
    'show_disk': True,
    'show_battery': True,
    'show_cpu': True,
    'show_gpu': True,
    'show_memory': True,
    'show_temperature': True,
    'show_weather': True,
    # where BoostBar shows: a bar on the desktop, the tray icon, or both
    'show_desktop_bar': True,
    'bar_scale': 1.0,
    'bar_x': None,
    'bar_y': None,
    'tray_label': 'cpu',          # none, cpu, cpu_memory, network, temperature, weather
    'fahrenheit': True,
    'weather_place': '',          # typed by the person; empty = weather waits for a place
    'weather_lat': None,
    'weather_lon': None,
    'check_updates': True,
    'welcome_shown': False,
    # holiday lights (off until turned on, as on the Mac and Windows)
    'lights_on': False,
    'show_lights_switch': True,
    'lights_pattern': 'cycle',
    'lights_palette': 'classic',
    'lights_bulb': 'c9',
    'lights_speed': 50,
    'lights_intensity': 70,
    'lights_brightness': 100,
    # alerts (each one's on/off and threshold live in 'alerts' as "<kind>.on" / "<kind>.threshold")
    'alerts': {},
    'alert_badge': True,
    'alert_eyes': True,
    'alert_notify': False,
    # keep awake and hot corners (corner -> action); the corners are set per desktop below
    'keep_display_awake': True,
    # Keep Awake as it was left, so it comes back on when BoostBar starts again (a restart, a crash, an update):
    # on or off, and when a timed one ends (time.time(), or None for "until I turn it off")
    'keep_awake_on': False,
    'keep_awake_until': None,
    'corners': None,
    # the order of the pieces, left to right (the cup and the lights switch keep their places at the ends)
    'order': ['eyes', 'network', 'disk', 'battery', 'cpu', 'gpu', 'memory', 'temperature', 'gauge', 'weather'],
    # how the pieces look
    'show_gauge': True,
    'gauge_reads': 'show',        # see GAUGE_READS
    'stacked_labels': True,       # NET, CPU, MEM down the side of a piece
    'network_style': 'graph',     # graph, slim, text
    'cpu_style': 'graph',         # graph, slim
    'gpu_style': 'slim',
    'memory_style': 'slim',       # bar, slim
    'updates_per_second': 1,      # 1, 2 or 5 readings a second
    'eye_moods': True,
    'santa_hat': 'december',      # december, always, never
    'weather_radar': True,
    'weather_radar_span': 'auto',  # see radar.SPANS
    'weather_radar_style': 'rainviewer',  # rainviewer, nexrad (see radar.STYLES)
    'weather_source': 'auto',     # auto (the Weather Service in the US, Open-Meteo elsewhere), nws, open-meteo
    'weather_station': 'none',    # none, tempest, tempest_online, ecowitt, davis (see stations.KINDS)
    'weather_station_host': '',   # the Ecowitt gateway's or WeatherLink Live's address on the network
    'weather_tempest_id': '',     # Tempest online: the station ID (the access token is in the desktop's keyring)
    'weather_station_rev': 0,     # bumped when the token changes, so the station restarts with it
    'weather_temp_only': False,   # pin the tile to the temperature
    'weather_rungs_off': [],      # wxmodel.RUNGS that may not take over the tile
    'weather_gust_mph': 30,
    'weather_lightning_mi': 10,
    'weather_pop': 60,            # chance of rain in the coming hour, %
    'weather_cycle': False,       # alternate an urgent reading with the temperature
    # ClipBridge: copy on one machine, paste on another (off until turned on in Settings > ClipBridge)
    'clipbridge_enabled': False,
    'show_clipbridge': True,      # the paperclip at the right end of the bar, while ClipBridge is on
    'clipbridge_bluetooth': True,          # Enable Bluetooth: off, ClipBridge doesn't use it at all
    'clipbridge_popup_transfers': True,    # a transfer that takes a while opens the paperclip's hover with its pie
    'clipbridge_progress_in_bar': False,   # a transfer's bar and speed beside the paperclip
    # the GNOME Shell extension has shown BoostBar in the top bar at least once
    'top_bar_seen': False,
}


def default_corners():
    """The Mac's: keep awake top left, screen saver top right. GNOME uses its top-left corner for Activities, so
    there keep awake goes to the bottom left."""
    d = (os.environ.get('XDG_CURRENT_DESKTOP') or '').lower()
    return {'bottom_left' if 'gnome' in d else 'top_left': 'keep_awake', 'top_right': 'screensaver'}

PIECES = [('eyes', 'Googly eyes'), ('network', 'Network'), ('disk', 'Disk lights (reading, writing)'),
          ('battery', 'Battery'), ('cpu', 'CPU'), ('gpu', 'GPU'), ('memory', 'Memory'),
          ('temperature', 'CPU temperature'), ('gauge', 'Boost gauge'), ('weather', 'Weather')]
GAUGE_READS = [('show', 'Just for show'), ('cpu', 'CPU'), ('memory', 'Memory'), ('network', 'Network (up or down)'),
               ('download', 'Network download only'), ('gpu', 'GPU'), ('temperature', 'CPU temperature'),
               ('battery', 'Battery')]

TRAY_LABELS = [('none', 'Nothing (just the icon)'), ('cpu', 'CPU'), ('cpu_memory', 'CPU and memory'),
               ('network', 'Network'), ('temperature', 'Temperature'), ('weather', 'Weather')]


class Prefs:
    def __init__(self, path=PATH):
        self.path = path
        self.fresh = not os.path.exists(path)
        self.values = dict(DEFAULTS)
        if not self.fresh:
            try:
                with open(path) as f:
                    stored = json.load(f)
                if isinstance(stored, dict):
                    self.values.update({k: v for k, v in stored.items() if k in DEFAULTS})
            except (OSError, ValueError):
                pass
        # an order saved before a piece existed: new pieces go before the weather
        order = [k for k in self.values.get('order') or [] if k in dict(PIECES)]
        for k, _ in PIECES:
            if k not in order:
                order.insert(max(0, len(order) - 1), k)
        self.values['order'] = order
        if self.values.get('corners') is None:
            self.values['corners'] = default_corners()
        self.listeners = []

    def __getitem__(self, k):
        return self.values.get(k, DEFAULTS.get(k))

    def get(self, k, default=None):
        """Like a dict's: the value, its default, or `default` for a key with neither."""
        v = self[k]
        return default if v is None else v

    def __setitem__(self, k, v):
        if self.values.get(k) == v:
            return
        self.values[k] = v
        self.save()
        for f in list(self.listeners):
            f(k)

    def save(self):
        try:
            os.makedirs(os.path.dirname(self.path), exist_ok=True)
            tmp = self.path + '.tmp'
            with open(tmp, 'w') as f:
                json.dump(self.values, f, indent=2, sort_keys=True)
            os.replace(tmp, self.path)
        except OSError:
            pass


def autostart_enabled():
    return os.path.exists(AUTOSTART)


def set_autostart(on, exec_cmd='boostbar'):
    if on:
        os.makedirs(os.path.dirname(AUTOSTART), exist_ok=True)
        with open(AUTOSTART, 'w') as f:
            f.write('[Desktop Entry]\nType=Application\nName=BoostBar\nComment=System monitor bar\n'
                    'Exec=%s\nIcon=boostbar\nX-GNOME-Autostart-enabled=true\nTerminal=false\n' % exec_cmd)
    elif os.path.exists(AUTOSTART):
        os.remove(AUTOSTART)
