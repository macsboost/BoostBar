"""ClipBridge in BoostBar for Linux: copy on one machine, paste on another (Macs, Windows PCs and Linux machines).

The ClipBridge cores (clipbridge/linux/clipbridge, installed as /usr/lib/boostbar/clipbridge) run inside BoostBar,
with a paperclip piece in the bar, the radar in its hover and ClipBridge's own window for its settings. Off until it
is switched on in Settings > ClipBridge.

Like the Mac and Windows editions: one ClipBridge per login, so while the standalone ClipBridge app is running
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


BAR_W, BAR_GAP = 38, 3       # the transfer bar beside the clip, and the gap between them (as on the Mac)


def rate_text(bps):
    """A transfer's speed, short: "640 kB/s", "12.4 MB/s"."""
    v = max(0.0, bps or 0.0)
    if v >= 1e6:
        return ('%.0f MB/s' if v >= 1e8 else '%.1f MB/s') % (v / 1e6)
    return '%.0f kB/s' % (v / 1e3)


def transfer_bar(cr, x, mid, fraction, rate, bad, ink=(1, 1, 1)):
    """A transfer's bar beside the clip, as on the Mac: in the upper half, filling left to right, the speed under it."""
    def rr(x0, y0, w, h, r):
        cr.new_sub_path()
        cr.arc(x0 + w - r, y0 + r, r, -math.pi / 2, 0)
        cr.arc(x0 + w - r, y0 + h - r, r, 0, math.pi / 2)
        cr.arc(x0 + r, y0 + h - r, r, math.pi / 2, math.pi)
        cr.arc(x0 + r, y0 + r, r, math.pi, 3 * math.pi / 2)
        cr.close_path()
    fx, fy = x + 8 + BAR_GAP, mid - 7
    rr(fx + 0.5, fy + 0.5, BAR_W - 1, 5, 2)
    cr.set_source_rgba(1.0, 0.23, 0.19, 1) if bad else cr.set_source_rgba(*ink, 0.6)
    cr.set_line_width(1)
    cr.stroke()
    w = (BAR_W - 3) * max(0.0, min(1.0, fraction))
    if w >= 1:
        rr(fx + 1.5, fy + 1.5, w, 3, 1)
        cr.set_source_rgb(1.0, 0.23, 0.19) if bad else cr.set_source_rgb(0.21, 0.52, 0.89)
        cr.fill()
    s = rate_text(rate)
    cr.select_font_face('Sans', 0, 1)
    cr.set_font_size(7.5)
    ext = cr.text_extents(s)
    cr.move_to(fx + (BAR_W - ext.x_advance) / 2, mid + 7)
    cr.set_source_rgba(1.0, 0.23, 0.19, 1) if bad else cr.set_source_rgba(*ink, 0.85)
    cr.show_text(s)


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
        self._looking = None                 # December 2026: the words for a copy that didn't go across (clipart.Looking)
        self.dir = None
        self.auto_shown = False         # the hover was opened by a transfer, not the pointer
        self.apply()
        GLib.timeout_add_seconds(5, self._poll)
        GLib.timeout_add(200, self._tick)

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
        store.set('bluetooth', bool(self.p['clipbridge_bluetooth']))   # read by the Bluetooth transport

        def transports(engine):
            lan = Lan(engine)
            if not host.p['clipbridge_bluetooth']:        # off: not even made
                ble = type('NoBle', (), {'ok': False, 'note': 'off in Settings'})()
            else:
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
            has_pause = False                      # Enable ClipBridge is the on/off in BoostBar (December 2026)

            def _build_tray(self):
                self.ind = None

            def state_changed(self):
                Shell.state_changed(self)
                GLib.idle_add(host._changed)

        class QuietNotice:
            """The paste notice, except for transfers while the hover's pie shows them (Settings > ClipBridge)."""
            def __init__(self, inner):
                self.inner = inner

            def show(self, frm, title, detail=None, transfer=None, **more):
                if transfer is not None and host.p['clipbridge_popup_transfers']:
                    return
                self.inner.show(frm, title, detail, transfer, **more)

            def __getattr__(self, k):
                return getattr(self.inner, k)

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
            # a pause left from an earlier version would have no way out: it is cleared
            if store.get('paused'):
                store.set('paused', False)
                print('BoostBar: a ClipBridge pause from an earlier version was cleared (there is no Pause now)')
            self.shell = EmbeddedShell(store, self.dir, transports)
            self.shell.win.set_title('ClipBridge')
            if getattr(self.shell.clip, 'notice', None) is not None:
                self.shell.clip.notice = QuietNotice(self.shell.clip.notice)
            self.radar = HoverRadar(self.shell.e)
            self.radar.clip = self.shell.clip           # a copy that arrived in the last 2 minutes, in the radar's place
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
        """The transfer the bar shows, when Settings has progress in the bar on."""
        if not self.running or not self.p['clipbridge_progress_in_bar']:
            return None
        return self.shell._recent()

    def link(self):
        """'network' if any machine is linked by the network, 'bluetooth' if the only links are Bluetooth, else None."""
        if not self.running:
            return None
        kinds = self.shell.e.link_kinds()               # (id, name, by Bluetooth, by network)
        return 'network' if any(k[3] for k in kinds) else 'bluetooth' if any(k[2] for k in kinds) else None

    def filling(self):
        """December 2026: (fraction, direction) of a transfer that fills the clip itself: one that has run for over
        0.3 s, while Settings doesn't show progress beside the clip."""
        if not self.running or self.p['clipbridge_progress_in_bar']:
            return None
        tr = self.shell.e.active_transfer()
        if tr is None or time.time() - tr.started < 0.3:
            return None
        return (tr.fraction, tr.direction)

    def clip_state(self):
        """December 2026: which paperclip shows (clipart.state): paused, the "!", filling, ready, or the wire."""
        from clipbridge import clipart
        if not self.running:
            return 'wire'
        green = bool(self.shell.clip and self.shell.clip.holds_remote)
        return clipart.state(self.status() == 'paused', self.shell.e.not_delivered(), self.filling(), green)

    def draw(self, cr, x, y, w, h):
        """The paperclip at the left of its piece, upright and 18 points tall like the Mac's: white while another
        machine is linked by the network, blue when the only links are Bluetooth, dim with none. December 2026: the
        heavy green clip while a copy from another machine is ready to paste, filling from the bottom while a copy
        moves, and an amber "!" in its place when the last copy didn't go across. With progress in the bar on, a
        transfer's bar beside it, filling left to right, with the speed under it."""
        st = self.status()
        tr = self.transfer()
        ink, dim = (0.92, 0.92, 0.92, 1), (0.92, 0.92, 0.92, 0.45)
        mid = y + h / 2
        look = self.clip_state()
        if look in ('bang', 'filling', 'ready'):
            from clipbridge import clipart
            cr.save()
            cr.translate(x - 5, mid - 9)            # the same 18-point box as paperclip()
            cr.scale(18 / 24.0, 18 / 24.0)
            if look == 'bang':
                clipart.bang(cr, clipart.amber() + (1,))
            elif look == 'ready':
                clipart.ready(cr, clipart.green() + (1,))
            else:
                fr, direction = self.filling()
                clipart.filling(cr, dim, (clipart.green() + (1,)) if direction == 'recv' else ink, fr)
            cr.restore()
        else:
            rgba = dim if st != 'ready' else (0.24, 0.76, 1.0, 1) if self.link() == 'bluetooth' else ink
            paperclip(cr, x, mid - 9, rgba, slashed=st == 'paused')
        if tr is not None:
            state = getattr(tr, 'state', '')
            rate = tr.rate() if state == 'active' else tr.avg_rate()
            transfer_bar(cr, x, mid, tr.fraction, rate, state in ('failed', 'cancelled'))

    def piece_width(self):
        """8 points of clip; with a transfer going (and progress in the bar on), its bar beside it."""
        return 8 + (BAR_GAP + BAR_W if self.transfer() is not None else 0)

    def set_bluetooth(self, on):
        """Off: the transport stops advertising and scanning, and the Bluetooth links are closed (network only)."""
        self.p['clipbridge_bluetooth'] = bool(on)
        if not self.running:
            return
        e = self.shell.e
        e.store.set('bluetooth', bool(on))
        if on and type(getattr(self.shell, 'ble', None)).__name__ == 'NoBle':
            try:
                from clipbridge.ble import Ble
                self.shell.ble = Ble(e)
            except Exception as ex:
                print('BoostBar: Bluetooth did not start:', ex)
        ble = getattr(self.shell, 'ble', None)
        for name in ('group_changed', 'sync'):
            f = getattr(ble, name, None)
            if callable(f):
                try:
                    f()
                except Exception:
                    pass
                break
        if not on:
            with e.lock:
                links = [s for ss in e.sessions.values() for s in ss if s.kind == 'bluetooth']
            for s in links:
                try:
                    s.pipe.close()
                except Exception:
                    pass
        self._changed()

    def _pop_transfer(self):
        """The transfer that opens the hover by itself: running for more than half a second, or one that did and
        ended in the last 2.5 s (so its pie is seen to finish)."""
        if not self.running or not self.p['clipbridge_popup_transfers']:
            return None
        import time as _t
        e = self.shell.e
        t = e.active_transfer()
        if t is not None:
            return t if _t.time() - t.started > 0.5 else None
        for t in list(e.transfers.values()):
            if t.finished and _t.time() - t.finished < 2.5 and t.finished - t.started > 0.5:
                return t
        return None

    def _tick(self):
        """Five times a second: open the hover for a transfer that takes a while, let it go after, and lay the bar out
        again when the piece's width or look changes."""
        pop = self._pop_transfer() is not None
        app = self.app
        popup, bar = getattr(app, 'popup', None), getattr(app, 'bar', None)
        if popup is not None and bar is not None and self.shows_piece:
            if pop and not self.auto_shown:
                if not popup.get_visible() or popup.piece == 'clipbridge':
                    self.auto_shown = True
                    popup.show_for('clipbridge', bar)
            elif not pop and self.auto_shown:
                self.auto_shown = False
                if popup.get_visible() and popup.piece == 'clipbridge' and not getattr(bar, 'pointer_on', lambda k: False)('clipbridge'):
                    popup.hide_now()
        return True

    def headline(self):
        if self.error:
            return self.error
        if not self.running:
            if self.enabled and self.beta_running:
                return 'Off while the ClipBridge app is running. Quit it, and ClipBridge starts here.'
            if self.enabled:
                return 'Starting…'
            if self.shell is not None:
                return 'Off. It closes its last connections when BoostBar next starts.'
            return 'Off. Switch it on in Settings > ClipBridge.'
        e = self.shell.e
        return {'off': 'No machines yet. Press Pair in Settings > ClipBridge.',
                'paused': 'Paused: copies stay on this machine.',
                'alone': 'On. No other machine is reachable right now.',
                'ready': self._linked() + '. Copy here, paste on your other machines.'}[e.status()]

    def _linked(self):
        """December 2026, words first: "On · 2 of 3 linked · Shop PC away"."""
        from clipbridge import clipart
        return clipart.linked_text(self.shell.e.link_kinds())

    def hover(self):
        """(title, lines) for BoostBar's hover; the radar goes under them while it runs."""
        word = {'off': 'off', 'paused': 'paused', 'alone': 'on', 'ready': 'on'}[self.status()]
        lines = [self.headline()]
        if self.running:
            # December 2026: when the last copy didn't go across, the first line says why and what to do; looking
            # at it takes the "!" away
            from clipbridge import clipart
            from clipbridge.app import human
            if self._looking is None:
                self._looking = clipart.Looking()
            said = self._looking.words(self.shell.e, human, time.time())
            if said:
                lines.insert(0, said)
            older = clipart.older_text(self.shell.e.older_offer())
            if older:                        # December 2026: an older copy another machine still holds; Get is in the window
                lines.append(older + '. Click the paperclip to get it.')
        return 'ClipBridge  ' + word, lines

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
