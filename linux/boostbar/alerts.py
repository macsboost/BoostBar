"""Alerts: the same six as the Mac and Windows (CPU stays busy, memory pressure, running hot, battery low, disk almost
full, network spike). A tripped alert puts a red dot on the bar, startles the eyes, lists itself at the top of the
menu, and (if turned on) sends a desktop notification at most every 15 minutes per alert."""
import os
import time

KINDS = ['cpu', 'memory', 'heat', 'battery', 'disk', 'network']
TITLES = {'cpu': 'CPU stays busy', 'memory': 'Memory pressure', 'heat': 'Running hot', 'battery': 'Battery low',
          'disk': 'Startup disk almost full', 'network': 'Network spike'}
DEFAULT_ON = {k: k != 'network' for k in KINDS}
# the threshold's default, in the unit Settings shows: %, 0/1 (elevated or critical / critical only), °C, %, % free, MB/s
DEFAULT_THRESHOLD = {'cpu': 90, 'memory': 1, 'heat': 95, 'battery': 15, 'disk': 10, 'network': 50}
UNITS = {'cpu': '%', 'heat': '°C', 'battery': '%', 'disk': '% free', 'network': 'MB/s'}


def memory_pressure(meminfo_fraction_available, psi_path='/proc/pressure/memory'):
    """'normal', 'elevated' or 'critical': from the kernel's pressure stall information where there is one (time
    spent waiting for memory in the last 10 s), else from how little memory is available."""
    try:
        with open(psi_path) as f:
            some = float(f.readline().split()[1].split('=')[1])
        if some >= 20:
            return 'critical'
        if some >= 5:
            return 'elevated'
        return 'normal'
    except (OSError, IndexError, ValueError):
        pass
    if meminfo_fraction_available < 0.05:
        return 'critical'
    if meminfo_fraction_available < 0.15:
        return 'elevated'
    return 'normal'


def root_disk():
    """(name, free fraction, free bytes) of the disk holding /."""
    try:
        s = os.statvfs('/')
        total = s.f_blocks * s.f_frsize
        free = s.f_bavail * s.f_frsize
        return ('/', free / total if total else 1.0, free)
    except OSError:
        return None


def _secs(s):
    return '%d s' % s if s < 60 else ('%d min' % (s // 60) if s % 60 == 0 else '%.1f min' % (s / 60.0))


class AlertCenter:
    def __init__(self, prefs, clock=time.monotonic):
        self.prefs = prefs
        self.clock = clock
        self.active = []          # [(kind, message)]
        self.over = {}
        self.last_notified = {}
        self.on_raise = None      # f(kind, message): a new alert
        self.on_change = None

    def on(self, k):
        v = (self.prefs['alerts'] or {}).get(k + '.on')
        return DEFAULT_ON[k] if v is None else bool(v)

    def threshold(self, k):
        v = (self.prefs['alerts'] or {}).get(k + '.threshold')
        return DEFAULT_THRESHOLD[k] if v is None else float(v)

    def set(self, key, value):
        a = dict(self.prefs['alerts'] or {})
        a[key] = value
        self.prefs['alerts'] = a

    def evaluate(self, cpu, memory, cpu_temp, battery_percent, on_power, disk, net_bytes_per_second, fahrenheit=False):
        now = self.clock()
        was = {k for k, _ in self.active}
        nxt = []

        def held(k, tripped, secs):
            if tripped:
                self.over.setdefault(k, now)
            else:
                self.over.pop(k, None)
            return tripped and now - self.over.get(k, now) >= secs

        cpu_secs = float((self.prefs['alerts'] or {}).get('cpu.seconds', 60))
        for k in KINDS:
            if not self.on(k):
                self.over.pop(k, None)
                continue
            t = self.threshold(k)
            if k == 'cpu':
                limit = t - 10 if k in was else t
                if held(k, cpu * 100 >= limit, 0 if k in was else cpu_secs):
                    nxt.append((k, 'CPU above %d%% for over %s' % (t, _secs(cpu_secs))))
            elif k == 'memory':
                hit = memory != 'normal' if t < 0.5 else memory == 'critical'
                if held(k, hit, 5):
                    nxt.append((k, 'Memory pressure is %s' % memory))
            elif k == 'heat':
                if cpu_temp is None:
                    self.over.pop(k, None)
                    continue
                limit = t - 5 if k in was else t
                if held(k, cpu_temp >= limit, 0 if k in was else 10):
                    shown = '%d °F' % round(cpu_temp * 9 / 5 + 32) if fahrenheit else '%d °C' % round(cpu_temp)
                    nxt.append((k, 'CPU at ' + shown))
            elif k == 'battery':
                if battery_percent is None:
                    self.over.pop(k, None)
                    continue
                limit = t + 2 if k in was else t
                if held(k, not on_power and battery_percent <= limit, 0):
                    nxt.append((k, 'Battery at %d%%: time to plug in' % battery_percent))
            elif k == 'disk':
                if not disk:
                    continue
                limit = t + 1 if k in was else t
                if held(k, disk[1] * 100 <= limit, 0):
                    nxt.append((k, '%s: %d%% free (%.1f GB)' % (disk[0], round(disk[1] * 100), disk[2] / 1e9)))
            elif k == 'network':
                limit = (t / 2 if k in was else t) * 1e6
                if held(k, net_bytes_per_second >= limit, 0 if k in was else 3):
                    nxt.append((k, 'Network at %.1f MB/s' % (net_bytes_per_second / 1e6)))

        changed = [m for m in nxt] != self.active
        self.active = nxt
        for k, msg in nxt:
            if k not in was and self.on_raise:
                self.on_raise(k, msg, self._may_notify(k, now))
        if changed and self.on_change:
            self.on_change()

    def _may_notify(self, k, now):
        if not self.prefs['alert_notify']:
            return False
        t = self.last_notified.get(k)
        if t is not None and now - t < 15 * 60:
            return False
        self.last_notified[k] = now
        return True
