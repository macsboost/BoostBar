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


def paperclip(cr, x, top, rgba, slashed=False):
    """The paperclip standing upright, as on the Mac: drawn on a 24-point grid into an 18-point box at (x - 5, top),
    so its ink starts at x (the box has 5 points of air on the left)."""
    cr.save()
    cr.translate(x - 5, top)
    cr.scale(18 / 24.0, 18 / 24.0)
    cr.translate(0, 0.9)                 # the clip spans 2.75 to 19.5 on the grid: centre it in the box
    cr.set_source_rgba(*rgba)
    cr.set_line_width(1.8)
    cr.set_line_cap(1)                   # round
    cr.set_line_join(1)
    cr.move_to(8, 7)                     # the long outer loop, then the inner one
    cr.line_to(8, 15.5)
    cr.arc_negative(12, 15.5, 4, math.pi, 0)
    cr.line_to(16, 5.5)
    cr.arc_negative(13.25, 5.5, 2.75, 0, math.pi)
    cr.line_to(10.5, 14.5)
    cr.arc_negative(12, 14.5, 1.5, math.pi, 0)
    cr.line_to(13.5, 8)
    cr.stroke()
    cr.restore()
    if slashed:
        cr.set_source_rgb(1.0, 0.23, 0.19)
        cr.set_line_width(1.6)
        cr.move_to(x - 1, top + 16)
        cr.line_to(x + 9, top + 2)
        cr.stroke()


def transfer_bar(cr, x, mid, fraction, direction, bad, ink=(1, 1, 1)):
    """A transfer's bar beside the clip, as on the Mac: a 26 by 8 frame filling from the sending side."""
    def rr(x0, y0, w, h, r):
        cr.new_sub_path()
        cr.arc(x0 + w - r, y0 + r, r, -math.pi / 2, 0)
        cr.arc(x0 + w - r, y0 + h - r, r, 0, math.pi / 2)
        cr.arc(x0 + r, y0 + h - r, r, math.pi / 2, math.pi)
        cr.arc(x0 + r, y0 + r, r, math.pi, 3 * math.pi / 2)
        cr.close_path()
    fx, fy = x + 11, mid - 4
    rr(fx + 0.5, fy + 0.5, 25, 7, 2)
    cr.set_source_rgba(1.0, 0.23, 0.19, 1) if bad else cr.set_source_rgba(*ink, 0.6)
    cr.set_line_width(1)
    cr.stroke()
    w = 23 * max(0.0, min(1.0, fraction))
    if w >= 2:
        rr(fx + 1.5 if direction == 'send' else fx + 24.5 - w, fy + 1.5, w, 5, 1)
        cr.set_source_rgb(1.0, 0.23, 0.19) if bad else cr.set_source_rgb(0.21, 0.52, 0.89)
        cr.fill()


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
        """The paperclip at the left of its piece, upright and 18 points tall like the Mac's; a transfer's bar beside it."""
        st = self.status()
        tr = self.transfer()
        green = bool(self.running and self.shell.clip and self.shell.clip.holds_remote)
        rgba = (0.20, 0.78, 0.35, 1) if green else (0.92, 0.92, 0.92, 1 if st == 'ready' else 0.45)
        mid = y + h / 2
        paperclip(cr, x, mid - 9, rgba, slashed=st == 'paused')
        if tr is not None:
            transfer_bar(cr, x, mid, tr.fraction, tr.direction, getattr(tr, 'state', '') in ('failed', 'cancelled'))

    def piece_width(self):
        """8 points of clip; with a transfer going, its bar beside it."""
        return 8 + (29 if self.transfer() is not None else 0)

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
