"""Hot corners: rest the pointer in a screen corner for a moment to run an action (keep awake, screen saver, lock,
display off, sleep), and a small toast that says what happened.

Linux desktops only let an app see where the pointer is on X11, so hot corners work in X11 sessions; on Wayland
Settings says so and they stay off. The pointer is checked 10 times a second while a corner is set, once a second
after it hasn't moved for a while."""
import time

CORNERS = [('none', 'Off'), ('top_left', 'Top left'), ('top_right', 'Top right'), ('bottom_left', 'Bottom left'),
           ('bottom_right', 'Bottom right')]
ACTIONS = [('keep_awake', 'Keep awake (on or off)'), ('screensaver', 'Start the screen saver'),
           ('lock', 'Lock the screen'), ('display_off', 'Turn the display off'), ('sleep', 'Sleep')]
DWELL = 0.35
EDGE = 3


def corner_of(x, y, rect):
    """Which corner of the screen rect (x, y, w, h) the point is in, or None."""
    rx, ry, rw, rh = rect
    if not (rx <= x < rx + rw and ry <= y < ry + rh):
        return None
    left, right = x <= rx + EDGE, x >= rx + rw - 1 - EDGE
    top, bottom = y <= ry + EDGE, y >= ry + rh - 1 - EDGE
    if top and left:
        return 'top_left'
    if top and right:
        return 'top_right'
    if bottom and left:
        return 'bottom_left'
    if bottom and right:
        return 'bottom_right'
    return None


class HotCorners:
    def __init__(self, app):
        self.app = app
        self.timer = None
        self.interval = 0
        self.current = None
        self.entered = 0.0
        self.fired = False
        self.last_pos = None
        self.still = 0
        self.on_corner = None    # f(corner, (x, y, w, h))

    def watched(self):
        c = self.app.prefs['corners'] or {}
        return {k: v for k, v in c.items() if v and v != 'none'}

    def update(self):
        from . import power
        want = 100 if self.watched() and not power.wayland() else 0
        if want == 0:
            self._schedule(0)
        elif not self.timer:
            self._schedule(100)

    def _schedule(self, ms, from_tick=False):
        from gi.repository import GLib
        if self.timer and not from_tick:
            GLib.source_remove(self.timer)
        self.timer = None
        self.interval = ms
        if ms:
            self.timer = GLib.timeout_add(ms, self._tick)

    def _tick(self):
        from gi.repository import Gdk
        try:
            disp = Gdk.Display.get_default()
            _, x, y = disp.get_default_seat().get_pointer().get_position()
            mon = disp.get_monitor_at_point(x, y)
            g = mon.get_geometry()
            rect = (g.x, g.y, g.width, g.height)
        except Exception:
            return True
        pos = (x, y)
        self.still = self.still + 1 if pos == self.last_pos else 0
        self.last_pos = pos
        c = corner_of(x, y, rect)
        c = c if c in self.watched() else None
        now = time.monotonic()
        if c != self.current:
            self.current, self.entered, self.fired = c, now, False
        elif c and not self.fired and now - self.entered >= DWELL:
            self.fired = True
            if self.on_corner:
                self.on_corner(c, rect)
        # still and in no corner for 10 s: look once a second (the first move after that is caught within a second)
        want = 1000 if self.still > 100 and c is None else 100
        if want != self.interval:
            self._schedule(want, from_tick=True)
            return False
        return True


class Toast:
    """A few words in a dark rounded box near a corner, for a second and a half."""

    def __init__(self):
        self.win = None
        self.source = None

    def show(self, text, corner, rect):
        from gi.repository import GLib, Gtk
        import cairo
        if self.win is None:
            w = Gtk.Window(type=Gtk.WindowType.POPUP)
            w.set_app_paintable(True)
            vis = w.get_screen().get_rgba_visual()
            if vis is not None:
                w.set_visual(vis)
            w.connect('draw', self._draw)
            self.win = w
        self.text = text
        width, height = 40 + 8 * len(text), 44
        self.win.resize(width, height)
        rx, ry, rw, rh = rect
        x = rx + 24 if 'left' in corner else rx + rw - width - 24
        y = ry + 24 if 'top' in corner else ry + rh - height - 24
        self.win.move(x, y)
        self.win.show_all()
        self.win.queue_draw()
        if self.source:
            GLib.source_remove(self.source)
        self.source = GLib.timeout_add(1500, self._hide)

    def _hide(self):
        self.source = None
        if self.win:
            self.win.hide()
        return False

    def _draw(self, w, cr):
        import cairo
        from .render import rounded, text
        cr.set_operator(cairo.OPERATOR_CLEAR)
        cr.paint()
        cr.set_operator(cairo.OPERATOR_OVER)
        W, H = w.get_allocated_width(), w.get_allocated_height()
        rounded(cr, 0.5, 0.5, W - 1, H - 1, 12)
        cr.set_source_rgba(0.08, 0.09, 0.08, 0.92)
        cr.fill()
        text(cr, self.text, 0, H / 2 + 5, 14, bold=True, w=W, align='center')
        return True
