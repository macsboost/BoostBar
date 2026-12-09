"""Readings for the bar, taken from /proc and /sys (nothing to install, no root).

Every monitor has sample(), called once a second, and keeps a minute or two of history for the hover charts.
Anything this computer doesn't have (a battery, a GPU, a temperature sensor) reads as None and its piece hides.
"""
import glob
import os
import shutil
import subprocess
import time
from collections import deque

HISTORY = 120  # seconds of history kept for the hover charts


def _read(path, default=None):
    try:
        with open(path) as f:
            return f.read().strip()
    except OSError:
        return default


def _num(path, default=None):
    v = _read(path)
    try:
        return float(v)
    except (TypeError, ValueError):
        return default


class CPU:
    """Share of all cores busy (0..1) from /proc/stat, split into user and system."""

    def __init__(self, stat_path='/proc/stat'):
        self.path = stat_path
        self.last = None
        self.total = self.user = self.system = 0.0
        self.history = deque(maxlen=HISTORY)
        self.cores = os.cpu_count() or 1

    @staticmethod
    def parse(text):
        for line in text.splitlines():
            if line.startswith('cpu '):
                v = [float(x) for x in line.split()[1:]]
                v += [0.0] * (8 - len(v))
                user, nice, system, idle, iowait, irq, softirq, steal = v[:8]
                return dict(user=user + nice, system=system + irq + softirq, idle=idle + iowait, steal=steal)
        raise ValueError('no cpu line')

    def sample(self):
        now = self.parse(_read(self.path, ''))
        if self.last:
            d = {k: now[k] - self.last[k] for k in now}
            span = sum(d.values()) or 1.0
            self.user = max(0.0, d['user'] / span)
            self.system = max(0.0, (d['system'] + d['steal']) / span)
            self.total = min(1.0, self.user + self.system)
        self.last = now
        self.history.append((self.user, self.system))
        return self.total


class Memory:
    """Memory in use (total minus available), from /proc/meminfo."""

    def __init__(self, path='/proc/meminfo'):
        self.path = path
        self.total = self.used = self.swap_used = 0
        self.history = deque(maxlen=HISTORY)

    @staticmethod
    def parse(text):
        kb = {}
        for line in text.splitlines():
            k, _, rest = line.partition(':')
            parts = rest.split()
            if parts:
                try:
                    kb[k] = int(parts[0]) * 1024
                except ValueError:
                    pass
        total = kb.get('MemTotal', 0)
        avail = kb.get('MemAvailable', kb.get('MemFree', 0) + kb.get('Cached', 0))
        swap = kb.get('SwapTotal', 0) - kb.get('SwapFree', 0)
        return total, max(0, total - avail), max(0, swap)

    def sample(self):
        self.total, self.used, self.swap_used = self.parse(_read(self.path, ''))
        self.history.append(self.fraction)
        return self.fraction

    @property
    def fraction(self):
        return self.used / self.total if self.total else 0.0


def _virtual_iface(name):
    if name == 'lo':
        return True
    return os.path.exists('/sys/class/net/%s' % name) and not os.path.exists('/sys/class/net/%s/device' % name) \
        and not name.startswith(('wl', 'en', 'eth', 'ww', 'usb'))


class Network:
    """Bytes per second up and down, summed over the real interfaces (not lo, docker, veth, tun...)."""

    def __init__(self, path='/proc/net/dev'):
        self.path = path
        self.last = None
        self.last_t = None
        self.up = self.down = 0.0
        self.history = deque(maxlen=HISTORY)
        self.peak = 64 * 1024.0

    @staticmethod
    def parse(text, skip=_virtual_iface):
        rx = tx = 0
        for line in text.splitlines()[2:]:
            name, _, rest = line.partition(':')
            name = name.strip()
            if not rest or skip(name):
                continue
            f = rest.split()
            rx += int(f[0])
            tx += int(f[8])
        return rx, tx

    def sample(self):
        now = self.parse(_read(self.path, ''))
        t = time.monotonic()
        if self.last and t > self.last_t:
            dt = t - self.last_t
            self.down = max(0.0, (now[0] - self.last[0]) / dt)
            self.up = max(0.0, (now[1] - self.last[1]) / dt)
        self.last, self.last_t = now, t
        self.history.append((self.up, self.down))
        # the graph's scale: the busiest second of the last two minutes (at least 64 KB/s)
        self.peak = max([64 * 1024.0] + [max(u, d) for u, d in self.history])
        return self.up, self.down


def _whole_disks():
    out = []
    for p in glob.glob('/sys/block/*'):
        n = os.path.basename(p)
        if n.startswith(('loop', 'ram', 'zram', 'dm-', 'md', 'sr', 'fd')):
            continue
        out.append(n)
    return set(out)


class Disk:
    """Bytes read and written per second over the whole disks, for the two LEDs."""

    SECTOR = 512

    def __init__(self, path='/proc/diskstats'):
        self.path = path
        self.disks = _whole_disks()
        self.last = None
        self.last_t = None
        self.read = self.write = 0.0
        self.history = deque(maxlen=HISTORY)

    @staticmethod
    def parse(text, disks):
        r = w = 0
        for line in text.splitlines():
            f = line.split()
            if len(f) < 10 or (disks and f[2] not in disks):
                continue
            r += int(f[5])
            w += int(f[9])
        return r * Disk.SECTOR, w * Disk.SECTOR

    def sample(self):
        now = self.parse(_read(self.path, ''), self.disks)
        t = time.monotonic()
        if self.last and t > self.last_t:
            dt = t - self.last_t
            self.read = max(0.0, (now[0] - self.last[0]) / dt)
            self.write = max(0.0, (now[1] - self.last[1]) / dt)
        self.last, self.last_t = now, t
        self.history.append((self.read, self.write))
        return self.read, self.write


class Battery:
    """The first battery in /sys/class/power_supply (None on a desktop)."""

    def __init__(self, root='/sys/class/power_supply'):
        self.root = root
        self.percent = None
        self.charging = False
        self.on_power = False
        self.watts = None
        self.history = deque(maxlen=HISTORY)

    def _battery(self):
        for p in sorted(glob.glob(os.path.join(self.root, '*'))):
            if _read(os.path.join(p, 'type')) == 'Battery' and _read(os.path.join(p, 'scope'), 'System') != 'Device':
                return p
        return None

    def sample(self):
        b = self._battery()
        if not b:
            self.percent = None
            return None
        cap = _num(os.path.join(b, 'capacity'))
        if cap is None:
            now, full = _num(os.path.join(b, 'energy_now')), _num(os.path.join(b, 'energy_full'))
            cap = 100.0 * now / full if now is not None and full else None
        self.percent = None if cap is None else int(round(cap))
        status = _read(os.path.join(b, 'status'), '')
        self.charging = status == 'Charging'
        self.on_power = status in ('Charging', 'Full', 'Not charging')
        for p in glob.glob(os.path.join(self.root, '*')):
            if _read(os.path.join(p, 'type')) == 'Mains' and _read(os.path.join(p, 'online')) == '1':
                self.on_power = True
        pw = _num(os.path.join(b, 'power_now'))
        if pw is None:
            cur, volt = _num(os.path.join(b, 'current_now')), _num(os.path.join(b, 'voltage_now'))
            pw = cur * volt / 1e6 if cur is not None and volt is not None else None
        self.watts = None if pw is None else pw / 1e6
        self.history.append(self.percent)
        return self.percent


class Thermal:
    """The CPU temperature in °C: coretemp's package, k10temp's Tctl, or the hottest thermal zone."""

    PREFERRED = ('coretemp', 'k10temp', 'zenpower', 'cpu_thermal', 'acpitz')

    def __init__(self, hwmon='/sys/class/hwmon', zones='/sys/class/thermal'):
        self.hwmon, self.zones = hwmon, zones
        self.cpu = None
        self.history = deque(maxlen=HISTORY)
        self.source = None

    def find(self):
        best = None
        for d in glob.glob(os.path.join(self.hwmon, 'hwmon*')):
            name = _read(os.path.join(d, 'name'), '')
            if name not in self.PREFERRED:
                continue
            rank = self.PREFERRED.index(name)
            inputs = sorted(glob.glob(os.path.join(d, 'temp*_input')))
            pick = None
            for i in inputs:
                label = _read(i.replace('_input', '_label'), '')
                if label.startswith(('Package', 'Tctl', 'Tdie')):
                    pick = i
                    break
            pick = pick or (inputs[0] if inputs else None)
            if pick and (best is None or rank < best[0]):
                best = (rank, pick)
        if best:
            return best[1]
        zones = [z for z in glob.glob(os.path.join(self.zones, 'thermal_zone*')) if _num(os.path.join(z, 'temp')) is not None]
        for z in zones:
            if 'pkg' in _read(os.path.join(z, 'type'), '') or 'cpu' in _read(os.path.join(z, 'type'), '').lower():
                return os.path.join(z, 'temp')
        return [os.path.join(z, 'temp') for z in zones] or None

    def sample(self):
        if self.source is None:
            self.source = self.find() or ''
        src = self.source
        if not src:
            self.cpu = None
        elif isinstance(src, list):
            vals = [v for v in (_num(p) for p in src) if v is not None]
            self.cpu = max(vals) / 1000.0 if vals else None
        else:
            v = _num(src)
            self.cpu = v / 1000.0 if v is not None else None
        self.history.append(self.cpu)
        return self.cpu


class GPU:
    """GPU busy share (0..1): amdgpu's gpu_busy_percent, or nvidia-smi every few seconds. None when neither exists
    (Intel graphics don't publish one without root)."""

    def __init__(self, drm='/sys/class/drm'):
        self.drm = drm
        self.utilization = None
        self.name = None
        self.history = deque(maxlen=HISTORY)
        self._amd = sorted(glob.glob(os.path.join(drm, 'card*/device/gpu_busy_percent')))
        self._smi = None if self._amd else shutil.which('nvidia-smi')
        self._smi_at = 0.0
        if self._amd:
            self.name = 'AMD GPU'
        elif self._smi:
            self.name = 'NVIDIA GPU'

    @property
    def available(self):
        return bool(self._amd or self._smi)

    def sample(self):
        if self._amd:
            v = _num(self._amd[0])
            self.utilization = None if v is None else v / 100.0
        elif self._smi and time.monotonic() - self._smi_at > 3:
            self._smi_at = time.monotonic()
            try:
                out = subprocess.run([self._smi, '--query-gpu=utilization.gpu,name', '--format=csv,noheader,nounits'],
                                     capture_output=True, text=True, timeout=2).stdout.strip().splitlines()[0]
                util, name = [x.strip() for x in out.split(',', 1)]
                self.utilization, self.name = float(util) / 100.0, name
            except Exception:
                self.utilization = None
        self.history.append(self.utilization)
        return self.utilization


def fmt_bytes(n, per_second=False):
    """1.2 MB, 340 KB, 12 B (powers of 1000, as macOS shows them)."""
    n = float(n or 0)
    for unit in ('B', 'KB', 'MB', 'GB', 'TB'):
        if n < 1000 or unit == 'TB':
            s = ('%.0f' % n) if unit == 'B' or n >= 100 else ('%.1f' % n)
            return s + ' ' + unit + ('/s' if per_second else '')
        n /= 1000.0


def fmt_rate_short(n):
    """Compact rate for the bar: 12K, 1.2M."""
    n = float(n or 0)
    for unit in ('', 'K', 'M', 'G'):
        if n < 1000 or unit == 'G':
            return ('%.0f' % n if unit == '' or n >= 10 else '%.1f' % n) + unit
        n /= 1000.0
