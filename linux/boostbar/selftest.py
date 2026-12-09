"""`boostbar --selftest`: the parsers, version comparison and notes cleanup, plus one real reading of this computer.
`boostbar --snapshot DIR`: draws the bar, the tray icon and a hover chart to PNGs from made-up readings (CI looks at
them). `boostbar --snapshot-ui DIR`: the same for the Settings pages, through GTK (needs a display; CI uses Xvfb)."""
import os
import sys
import time

from . import monitors, updater, weather


def selftest():
    checks, fails = 0, []

    def expect(ok, what):
        nonlocal checks
        checks += 1
        if not ok:
            fails.append(what)

    a = monitors.CPU.parse('cpu  100 0 50 800 50 0 0 0 0 0\ncpu0 1 2 3 4\n')
    expect(a == dict(user=100, system=50, idle=850, steal=0), 'CPU.parse')
    expect(abs(sum(v for k, v in monitors.CPU.parse('cpu  200 0 100 900 50 0 0 0').items()) - 1250) < 1e-9, 'CPU totals')
    total, used, swap = monitors.Memory.parse('MemTotal: 1000 kB\nMemFree: 100 kB\nMemAvailable: 400 kB\nSwapTotal: 50 kB\nSwapFree: 20 kB\n')
    expect((total, used, swap) == (1024000, 614400, 30720), 'Memory.parse')
    net = ('Inter-|\n face |\n    lo: 999 1 0 0 0 0 0 0 999 1 0 0 0 0 0 0\n'
           '  eth0: 1000 1 0 0 0 0 0 0 2000 1 0 0 0 0 0 0\n  wlan0: 500 1 0 0 0 0 0 0 30 1 0 0 0 0 0 0\n')
    expect(monitors.Network.parse(net, lambda n: n == 'lo') == (1500, 2030), 'Network.parse skips lo')
    disk = '   8       0 sda 10 0 100 0 20 0 200 0 0 0 0\n   8       1 sda1 10 0 100 0 20 0 200 0 0 0 0\n'
    expect(monitors.Disk.parse(disk, {'sda'}) == (100 * 512, 200 * 512), 'Disk.parse whole disks only')
    expect(monitors.fmt_bytes(1234567, True) == '1.2 MB/s', 'fmt_bytes')
    expect(monitors.fmt_rate_short(15300) == '15K', 'fmt_rate_short')
    for a_, b_, want in (('1.3.148', '1.3.147', True), ('1.3.147', '1.3.148', False), ('1.3.147', '1.3.147', False),
                         ('1.10.0', '1.9.9', True), ('1.3', '1.3.0', False), ('1.3.148-beta', '1.3.147', True)):
        expect(updater.is_newer(a_, b_) == want, 'is_newer(%s, %s)' % (a_, b_))
    expect(updater.plain_notes("## What's Changed\n* Fix in https://x/y\n\n**Full Changelog**: https://x") == 'Fix in', 'plain_notes')
    expect(updater.plain_notes('A **hat** on the [eyes](https://x).') == 'A hat on the eyes.', 'plain_notes links')
    expect(weather.describe(95) == ('Thunderstorm', 'storm') and weather.describe(None)[1] == 'cloud', 'weather codes')

    # one real reading of this computer: nothing may throw
    ms = [monitors.CPU(), monitors.Memory(), monitors.Network(), monitors.Disk(), monitors.Battery(), monitors.Thermal(), monitors.GPU()]
    try:
        for m in ms:
            m.sample()
        time.sleep(0.5)
        for m in ms:
            m.sample()
        expect(0 <= ms[0].total <= 1 and ms[1].total > 0, 'real CPU and memory readings')
    except Exception as e:
        expect(False, 'real readings raised %r' % e)
    print('Readings here: CPU %.0f%%, memory %.1f of %.1f GB, battery %s, temperature %s, GPU %s' % (
        ms[0].total * 100, ms[1].used / 1e9, ms[1].total / 1e9, ms[4].percent, ms[5].cpu, ms[6].name))
    for f in fails:
        print('FAIL', f)
    print('self-test: all %d checks passed' % checks if not fails else 'self-test: %d of %d checks FAILED' % (len(fails), checks))
    return 0 if not fails else 1


class _Fake:
    """Made-up readings for the snapshots."""

    def __init__(self):
        import math
        import random
        from collections import deque
        from .prefs import DEFAULTS
        from .render import Eyes
        random.seed(4)
        n = 120
        self.prefs = dict(DEFAULTS, weather_lat=33.7, weather_lon=-78.9, weather_place='Myrtle Beach, SC')

        class O:
            pass
        self.cpu = O()
        self.cpu.history = deque([(0.15 + 0.12 * math.sin(i / 7) ** 2, 0.05 + 0.04 * random.random()) for i in range(n)])
        self.cpu.total, self.cpu.user, self.cpu.system, self.cpu.cores = 0.31, 0.24, 0.07, 8
        self.memory = O()
        self.memory.total, self.memory.used, self.memory.swap_used = 16e9, 9.3e9, 0.4e9
        self.memory.fraction = self.memory.used / self.memory.total
        self.memory.history = deque([0.55 + 0.03 * math.sin(i / 15) for i in range(n)])
        self.network = O()
        self.network.history = deque([(abs(math.sin(i / 5)) * 60e3 * random.random(), abs(math.sin(i / 9)) * 900e3 * random.random()) for i in range(n)])
        self.network.up, self.network.down = self.network.history[-1]
        self.network.peak = max(max(u, d) for u, d in self.network.history)
        self.disk = O()
        self.disk.read, self.disk.write = 2e6, 0
        self.disk.history = deque([(0, 0)] * n)
        self.battery = O()
        self.battery.percent, self.battery.charging, self.battery.on_power, self.battery.watts = 76, True, True, 18.2
        self.battery.history = deque([70 + i / 20 for i in range(n)])
        self.thermal = O()
        self.thermal.cpu = 46.0
        self.thermal.history = deque([43 + 3 * math.sin(i / 10) for i in range(n)])
        self.gpu = O()
        self.gpu.available, self.gpu.utilization, self.gpu.name = True, 0.22, 'AMD GPU'
        self.gpu.history = deque([0.2 + 0.1 * math.sin(i / 6) for i in range(n)])
        self.weather = O()
        self.weather.configured, self.weather.kind, self.weather.is_day, self.weather.text = True, 'partly', True, '74°'
        self.eyes = Eyes()
        self.eyes.pointer = (200, 40)


def snapshot(out):
    import cairo
    from . import render
    os.makedirs(out, exist_ok=True)
    st = _Fake()
    strip = render.Strip(st)
    w = strip.layout()
    for scale, name in ((2, 'bar@2x.png'), (1, 'bar.png')):
        surf = cairo.ImageSurface(cairo.FORMAT_ARGB32, int(w * scale) + 20 * scale, int(render.H * scale) + 20 * scale)
        cr = cairo.Context(surf)
        cr.set_source_rgb(0.32, 0.45, 0.62)   # a desktop-ish background
        cr.paint()
        cr.scale(scale, scale)
        cr.translate(10, 10)
        strip.draw(cr)
        surf.write_to_png(os.path.join(out, name))
    render.tray_icon(os.path.join(out, 'tray.png'), 0.31, 0.58, 0.4)
    for kind in ('clear', 'partly', 'cloud', 'fog', 'rain', 'snow', 'storm'):
        surf = cairo.ImageSurface(cairo.FORMAT_ARGB32, 64, 64)
        cr = cairo.Context(surf)
        cr.set_source_rgb(0.1, 0.1, 0.1)
        cr.paint()
        cr.scale(2, 2)
        render.weather_icon(cr, 16, 16, 11, kind)
        surf.write_to_png(os.path.join(out, 'weather_%s.png' % kind))
    surf = cairo.ImageSurface(cairo.FORMAT_ARGB32, 540, 300)
    cr = cairo.Context(surf)
    cr.scale(2, 2)
    render.rounded(cr, 0, 0, 270, 150, 9)
    cr.set_source_rgb(0.09, 0.10, 0.09)
    cr.fill()
    render.text(cr, 'Network', 12, 22, 13, bold=True)
    cr.translate(12, 40)
    render.history_chart(cr, 246, 98, ([u for u, d in st.network.history], [d for u, d in st.network.history]), (render.UP, render.DOWN))
    surf.write_to_png(os.path.join(out, 'chart_network.png'))
    print('snapshots written to', out)
    return 0


def snapshot_ui(out):
    """Settings pages and the bar window, drawn through GTK (offscreen)."""
    import gi
    gi.require_version('Gtk', '3.0')
    from gi.repository import Gtk
    os.makedirs(out, exist_ok=True)
    os.environ.setdefault('XDG_CONFIG_HOME', os.path.join(out, 'config'))
    from .app import App
    app = App()
    app.prefs = __import__('boostbar.prefs', fromlist=['Prefs']).Prefs(os.path.join(out, 'config', 'settings.json'))
    from .app import State
    from . import render
    app.state = State(app.prefs)
    app.state.sample()
    app.strip = render.Strip(app.state)
    app.indicator = app.status_icon = None
    app.check_updates = lambda u: None
    app.about = lambda: None
    from .settings_window import SettingsWindow
    win = SettingsWindow(app)
    nb = win.get_child()
    for i in range(nb.get_n_pages()):
        nb.set_current_page(i)
        while Gtk.events_pending():
            Gtk.main_iteration()
        page = nb.get_nth_page(i)
        off = Gtk.OffscreenWindow()
        win.remove(nb)
        off.add(nb)
        off.show_all()
        while Gtk.events_pending():
            Gtk.main_iteration()
        pb = off.get_pixbuf()
        pb.savev(os.path.join(out, 'settings_%d_%s.png' % (i, nb.get_tab_label_text(page).lower())), 'png', [], [])
        off.remove(nb)
        win.add(nb)
        off.destroy()
    print('UI snapshots written to', out)
    return 0


def run(argv):
    if '--selftest' in argv:
        return selftest()
    if '--snapshot' in argv:
        return snapshot(argv[argv.index('--snapshot') + 1])
    if '--snapshot-ui' in argv:
        return snapshot_ui(argv[argv.index('--snapshot-ui') + 1])
    return None


if __name__ == '__main__':
    sys.exit(run(sys.argv) or 0)
