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
}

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
        self.listeners = []

    def __getitem__(self, k):
        return self.values.get(k, DEFAULTS.get(k))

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
