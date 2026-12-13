"""ClipBridge in BoostBar for Linux: copy on one machine, paste on another (Macs, Windows PCs and Linux machines).

The ClipBridge cores (clipbridge/linux/clipbridge, installed as /usr/lib/boostbar/clipbridge) run inside BoostBar,
with a paperclip piece in the bar, the radar in its hover and ClipBridge's own window for its settings. Off until it
is switched on in Settings > ClipBridge.

Like the Mac and Windows editions: one ClipBridge per login, so while the standalone ClipBridge Beta app is running
this one stays off (they share the beta's lock). It takes over the beta's identity, group and settings when the beta
has run here, so nothing has to be paired again. Switched off after it started, it goes quiet (sends nothing, no
beacons, no Bluetooth advertising) and closes its last connections when BoostBar next starts."""
import getpass
import math
import os
import socket
import sys
import time

from gi.repository import GLib

from . import prefs as prefs_mod

HERE = os.path.dirname(os.path.abspath(__file__))


def _import():
    """The cores: beside this package when installed (/usr/lib/boostbar/clipbridge), in the repository's
    clipbridge/linux when run from source. Looked up by path, so a folder called clipbridge in the current
    directory can't stand in for them."""
    for d in (os.path.normpath(os.path.join(HERE, '..')), os.path.normpath(os.path.join(HERE, '..', '..', 'clipbridge', 'linux'))):
        if os.path.exists(os.path.join(d, 'clipbridge', '__init__.py')):
            m = sys.modules.get('clipbridge')
            if m is not None and not getattr(m, '__file__', None):
                del sys.modules['clipbridge']
            if d in sys.path:
                sys.path.remove(d)
            sys.path.insert(0, d)
            break
    import clipbridge
    return clipbridge


def vectors_file():
    import clipbridge
    here = os.path.dirname(os.path.abspath(clipbridge.__file__))
    for cand in (os.path.join(here, 'v1.json'), os.path.join(here, '..', '..', 'vectors', 'v1.json')):
        if os.path.exists(cand):
            return cand
    return None


def selftest():
    """`boostbar --clipbridge-selftest`: the shared test messages, through the cores BoostBar runs."""
    import json
    try:
        _import()
        from clipbridge import vectors
    except Exception as ex:
        print('FAIL vectors: the ClipBridge cores did not load (%s)' % ex)
        return 1
    path = vectors_file()
    if not path:
        print('FAIL vectors: v1.json not found')
        return 1
    with open(path) as f:
        bad = vectors.check(json.load(f))
    print('FAIL vectors: ' + ', '.join(bad) if bad else 'PASS vectors')
    return 1 if bad else 0


def beta_dir():
    return os.path.join(os.environ.get('XDG_CONFIG_HOME') or os.path.expanduser('~/.config'), 'clipbridge-beta')


def own_dir():
    return os.path.join(prefs_mod.CONFIG_DIR, 'clipbridge')


def paperclip(cr, size, alpha, rgb=(0.92, 0.92, 0.92)):
    """The paperclip, for when the cores aren't loaded (the same path as ClipBridge's own)."""
    s = size / 24.0
    cr.scale(s, s)
    cr.set_source_rgba(*rgb, alpha)
    cr.set_line_width(1.8)
    cr.set_line_cap(1)
    cr.translate(12, 10.5)
    cr.rotate(math.radians(35))
    cr.translate(-12, -11)
    cr.move_to(8, 7)
    cr.line_to(8, 15.5)
    cr.arc_negative(12, 15.5, 4, math.pi, 0)
    cr.line_to(16, 5.5)
    cr.arc_negative(13.25, 5.5, 2.75, 0, math.pi)
    cr.line_to(10.5, 14.5)
    cr.arc_negative(12, 14.5, 1.5, math.pi, 0)
    cr.line_to(13.5, 8)
    cr.stroke()


class ClipBridgeHost:
    def __init__(self, app):
        self.app = app
        self.p = app.prefs
        self.shell = None
        self.quiet = False
        self.beta_running = False
        self.error = None
        self.lock = None
        self.radar = None
        self.dir = None
        self.apply()
        GLib.timeout_add_seconds(5, self._poll)

    # -- on and off -------------------------------------------------------------------------------------------

    @property
    def enabled(self):
        return bool(self.p['clipbridge_enabled'])

    @property
    def running(self):
        return self.shell is not None and not self.quiet

    @property
    def shows_piece(self):
        return self.enabled and bool(self.p['show_clipbridge'])

    def _poll(self):
        if self.enabled and self.shell is None and not self.error:
            self.apply()                   # waiting for the beta app to quit
        return True

    def _take_lock(self):
        """The beta's own lock: whichever of the two takes it first runs ClipBridge for this login."""
        if self.lock is not None:
            return True
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            s.bind('\0clipbridge-beta-' + getpass.getuser())
        except OSError:
            s.close()
            return False
        self.lock = s
        return True

    def apply(self):
        """Starts, quiets or wakes ClipBridge to match the switch and whether the beta app is running."""
        if self.enabled:
            if self.shell is None:
                if not self._take_lock():
                    self.beta_running = True
                    return
                self.beta_running = False
                self._start()
            elif self.quiet:
                self.quiet = False
                self.shell.e.store.set('enabled', True)
                self.shell.state_changed()
        elif self.shell is not None and not self.quiet:
            self.quiet = True
            self.shell.e.store.set('enabled', False)     # no copies sent, no beacons, no Bluetooth advertising
            self.shell.win.hide()
        self._changed()

    def _start(self):
        try:
            _import()
            from clipbridge.app import Radar, Shell
            from clipbridge.lan import Lan
            from clipbridge.portmap import PortMapper
            from clipbridge.store import Store
        except Exception as ex:
            self.error = ('ClipBridge needs python3-cryptography: sudo apt install python3-cryptography'
                          if 'cryptography' in str(ex) else 'ClipBridge did not load: %s' % ex)
            print('BoostBar:', self.error)
            return
        self.error = None
        self.dir = beta_dir() if os.path.exists(os.path.join(beta_dir(), 'state.json')) else own_dir()
        store = Store(os.path.join(self.dir, 'state.json'), '%s on %s' % (getpass.getuser(), socket.gethostname()), 'linux')
        store.set('enabled', True)                      # BoostBar may have quit while it was switched off

        def transports(engine):
            lan = Lan(engine)
            try:
                from clipbridge.ble import Ble
                ble = Ble(engine)
            except Exception as ex:
                ble = type('NoBle', (), {'ok': False, 'note': 'Bluetooth not available: %s' % ex})()
            engine.portmap = PortMapper(engine, lan.tcp_port)
            return lan, ble

        host = self

        class EmbeddedShell(Shell):
            """ClipBridge's shell without its own tray icon: BoostBar's bar has the paperclip."""
            def _build_tray(self):
                self.ind = None

            def state_changed(self):
                Shell.state_changed(self)
                GLib.idle_add(host._changed)

        class HoverRadar(Radar):
            """The radar, drawn into BoostBar's hover rather than a widget of its own."""
            W, HT = 380, 300

            def get_allocated_width(self):
                return self.W

            def get_allocated_height(self):
                return self.HT

            def get_mapped(self):
                pop = host.app.popup
                return pop.get_visible() and pop.piece == 'clipbridge'

            def queue_draw(self):
                host.app.popup.queue_draw()

        try:
            self.shell = EmbeddedShell(store, self.dir, transports)
            self.shell.win.set_title('ClipBridge')
            self.radar = HoverRadar(self.shell.e)
        except Exception as ex:
            self.error = 'ClipBridge did not start: %s' % ex
            print('BoostBar:', self.error)
            self.shell = None

    def stop(self):
        """BoostBar is quitting: take the router's forward away, and leave the shared state on for the beta."""
        if self.shell is None:
            return
        e = self.shell.e
        if self.quiet:
            e.store.set('enabled', True)
        pm = getattr(e, 'portmap', None)
        if pm is not None:
            try:
                pm.close()
            except Exception:
                pass

    def _changed(self):
        app = self.app
        if getattr(app, 'bar', None) is not None:
            app.bar.relayout()
            app.redraw()
        return False

    # -- what the bar and the hover show -----------------------------------------------------------------------

    def status(self):
        return self.shell.e.status() if self.running else 'off'

    def transfer(self):
        return self.shell._recent() if self.running else None

    def draw(self, cr, x, y, w, h):
        st = self.status()
        tr = self.transfer()
        green = bool(self.running and self.shell.clip and self.shell.clip.holds_remote)
        size = h
        cr.translate(x + (w - size) / 2, y)
        if self.running:
            from clipbridge.app import draw_paperclip
            draw_paperclip(cr, size, {'off': 'alone'}.get(st, st), tr.fraction if tr else None,
                           tr.direction if tr else 'send', green)
        else:
            paperclip(cr, size, 0.35)

    def headline(self):
        if self.error:
            return self.error
        if not self.running:
            if self.enabled and self.beta_running:
                return 'Off while the ClipBridge Beta app is running. Quit it, and ClipBridge starts here.'
            if self.enabled:
                return 'Starting…'
            if self.shell is not None:
                return 'Off. It closes its last connections when BoostBar next starts.'
            return 'Off. Switch it on in Settings > ClipBridge.'
        e = self.shell.e
        return {'off': 'No machines yet. Click the paperclip, then Add a machine.',
                'paused': 'Paused: copies stay on this machine.',
                'alone': 'On. No other machine is reachable right now.',
                'ready': 'On. Copy here, paste on your other machines.'}[e.status()]

    def hover(self):
        """(title, lines) for BoostBar's hover; the radar goes under them while it runs."""
        word = {'off': 'off', 'paused': 'paused', 'alone': 'on', 'ready': 'on'}[self.status()]
        return 'ClipBridge  ' + word, [self.headline()]

    def draw_radar(self, cr, x, y):
        if self.radar is None or not self.running:
            return
        cr.save()
        cr.translate(x, y)
        cr.rectangle(0, 0, self.radar.W, self.radar.HT)
        cr.clip()
        self.radar._draw(None, cr)
        cr.restore()

    # -- actions -----------------------------------------------------------------------------------------------

    def open(self):
        """The paperclip was clicked: ClipBridge's window when it runs, otherwise its Settings page."""
        if self.running:
            self.shell.win.present()
        else:
            self.app.open_settings('ClipBridge')

    def add_machine(self):
        if self.running:
            self.shell._hold()

    def speed_test(self):
        if self.running:
            self.shell._speed_test()
