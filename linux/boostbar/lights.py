"""Holiday lights: a string of bulbs along the top of each screen, above the other windows, that clicks pass straight
through. The patterns and colours are the Mac and Windows ones (LightsEngine is a port of Lights.swift).

The engine is plain Python (no GTK), so the self-test can run it; LightsOverlay is the GTK part."""
import math
import random

PATTERNS = [('cycle', 'Show (cycles through them all)'), ('twinkle', 'Twinkle'), ('chase', 'Marquee chase'),
            ('meteor', 'Meteors'), ('scroll', 'Color scroll'), ('stars', 'Color stars'), ('flicker', 'Candle flicker'),
            ('alternate', 'Old-school blink'), ('steady', 'Steady on')]
ORDER = ['twinkle', 'chase', 'meteor', 'scroll', 'stars', 'alternate', 'flicker']
SHOW_SECONDS = 18.0

PALETTES = [
    ('classic', 'Classic C9 bulbs', [(255, 36, 36), (40, 210, 70), (40, 110, 255), (255, 140, 20), (255, 214, 40)]),
    ('redgreen', 'Red and green', [(255, 30, 40), (30, 220, 70)]),
    ('candy', 'Candy cane', [(255, 28, 40), (255, 255, 255)]),
    ('warm', 'Warm white', [(255, 196, 110)]),
    ('icy', 'Icy blue', [(150, 220, 255), (60, 140, 255), (230, 245, 255)]),
    ('bluesilver', 'Blue and silver', [(40, 90, 255), (215, 225, 240)]),
    ('macsboost', 'MacsBoost green', [(116, 251, 76), (86, 190, 55), (230, 255, 220)]),
    ('rainbow', 'Rainbow', None),
    ('red', 'Red', [(255, 30, 36)]),
    ('green', 'Green', [(30, 220, 70)]),
    ('blue', 'Blue', [(40, 100, 255)]),
    ('cool', 'Cool white', [(225, 238, 255)]),
]
PALETTE = {k: c for k, _, c in PALETTES}

BULBS = [('c9', 'C9 (big outdoor bulbs)'), ('mini', 'Mini lights'), ('globe', 'G40 globes')]

# bulb spacing along the wire and how far each kind hangs, in points
BULB_GEOMETRY = {'c9': (34, 26), 'mini': (18, 14), 'globe': (30, 22)}

# turning the lights on reels the string out from the left end in this long; turning them off reels it back in
HANG_SECONDS, TAKE_DOWN_SECONDS = 1.2, 1.4


def ease(t):
    """Hanging and taking down ease in and out: the string starts gently, picks up speed and settles into place."""
    x = max(0.0, min(1.0, t))
    return x * x * (3 - 2 * x)


def reel(n, hang):
    """Where each of `n` bulbs is while the string is `hang` (0...1) of the way out, as on the Mac and Windows: each
    bulb slides along the wire towards the first one, the loose end sagging behind. Per bulb, (place along the string
    in bulbs, sag 0...1), or None while it is still reeled in."""
    gone = 1 - max(0.0, min(1.0, hang))
    out = []
    for i in range(n):
        at = i - gone * n
        if at < 0:
            out.append(None)
            continue
        tail = max(0.0, 1 - (n - 1 - i) / 8.0)
        out.append((at, tail * tail * math.sin(math.pi / 2 * min(1.0, gone * 5))))
    return out


def hsv(h, s, v):
    def f(n):
        k = (n + h * 6) % 6
        return v - v * s * max(0, min(k, 4 - k, 1))
    return (f(5) * 255, f(3) * 255, f(1) * 255)


class Led:
    __slots__ = ('c', 'b', 'd', 'k')

    def __init__(self):
        self.c = (255, 255, 255)   # colour
        self.b = 1.0               # brightness 0..1
        self.d = 0.0               # a pattern's own timer
        self.k = (255, 255, 255)   # a pattern's remembered colour


class LightsEngine:
    def __init__(self, seed=0x9E3779B9):
        self.rng = random.Random(seed)
        self.leds = []
        self.t = 0.0
        self.pattern = 'cycle'
        self.palette = 'classic'
        self.speed = 0.5
        self.intensity = 0.7
        self.cur = None
        self.cur_at = 0.0
        self.meteors = []

    @property
    def showing(self):
        return (self.cur or 'twinkle') if self.pattern == 'cycle' else self.pattern

    @property
    def moving(self):
        """False when nothing changes from frame to frame (steady on, one colour or a fixed palette)."""
        return not (self.showing == 'steady' and PALETTE.get(self.palette) is not None)

    def resize(self, n):
        if n == len(self.leds):
            return
        while len(self.leds) < n:
            l = Led()
            l.c = self.color_at(len(self.leds))
            self.leds.append(l)
        del self.leds[n:]
        self.meteors = []

    def color_at(self, i):
        p = PALETTE.get(self.palette)
        if p:
            return p[i % len(p)]
        return hsv((i / 14.0 + self.t * 0.05) % 1, 1, 1)

    def R(self):
        return self.rng.random()

    def step(self, dt):
        self.t += dt
        pat = self.pattern
        if pat == 'cycle':
            if self.cur is None or self.t - self.cur_at > SHOW_SECONDS:
                i = ORDER.index(self.cur) if self.cur in ORDER else -1
                self.cur = ORDER[(i + 1) % len(ORDER)]
                self.cur_at = self.t
            pat = self.cur
        leds, n, sp, inten = self.leds, len(self.leds), self.speed, self.intensity
        if n == 0:
            return
        if pat == 'steady':
            for i, l in enumerate(leds):
                l.c, l.b = self.color_at(i), 1.0
        elif pat == 'alternate':
            ph = int(math.floor(self.t * (0.6 + 2.4 * sp))) & 1
            for i, l in enumerate(leds):
                l.c, l.b = self.color_at(i), 1.0 if (i & 1) == ph else 0.06
        elif pat == 'chase':
            off = int(math.floor(self.t * (2 + 12 * sp)))
            for i, l in enumerate(leds):
                l.c, l.b = self.color_at((i + off) // 3), 1.0 if (i + off) % 3 == 0 else 0.08
        elif pat == 'scroll':
            off = self.t * (1 + 9 * sp)
            for i, l in enumerate(leds):
                l.c = self.color_at(int(math.floor((i + off) / 2))) if PALETTE.get(self.palette) else hsv(((i + off) / 24) % 1, 1, 1)
                l.b = 1.0
        elif pat == 'twinkle':
            want, rate = n * (0.18 + 0.32 * inten), 0.6 + 2.4 * sp
            lit = sum(1 for l in leds if l.d > 0)
            for i, l in enumerate(leds):
                if l.d > 0:
                    l.d -= dt * rate * 0.5
                    l.b = min(1.0, l.d * 2.2)
                    if l.d <= 0:
                        l.d, l.b = 0.0, 0.0
                elif lit < want and self.R() < dt * rate * 0.9:
                    l.d, l.b, l.c = 1.0, 1.0, self.color_at(int(self.R() * 7))
                    lit += 1
                else:
                    l.b, l.c = 0.0, self.color_at(i)
        elif pat == 'stars':
            rate = 0.6 + 2.6 * sp
            for i, l in enumerate(leds):
                if l.d > 0:
                    l.d -= dt * rate * 0.6
                    l.c = (255, 255, 255) if 1 - l.d < 0.12 else l.k
                    l.b = max(0.0, l.d)
                elif self.R() < dt * rate * (0.03 + 0.06 * inten):
                    l.d, l.k = 1.0, self.color_at(int(self.R() * 7))
                else:
                    l.b, l.c = 0.0, self.color_at(i)
        elif pat == 'flicker':
            for i, l in enumerate(leds):
                p = PALETTE.get(self.palette)
                l.c = self.color_at(i) if p and self.palette != 'classic' else (255, 160 + 40 * math.sin(i), 70)
                nz = (math.sin(self.t * (3 + 9 * sp) + i * 1.7) * 0.5 + math.sin(self.t * (5 + 13 * sp) + i * 4.1) * 0.3
                      + (self.R() - 0.5) * 0.25)
                l.b = max(0.25, min(1.0, 0.72 + 0.3 * nz))
        elif pat == 'meteor':
            if len(self.meteors) != 3:
                self.meteors = [[k * n / 3.0, k] for k in range(3)]
            fade = 0.08 ** (dt * (0.8 + 2 * sp))
            for l in leds:
                if self.R() < 0.6:
                    l.b *= fade
            for m in self.meteors:
                m[0] = (m[0] + dt * (6 + 40 * sp)) % n
                for k in range(2):
                    l = leds[(int(math.floor(m[0])) - k) % n]
                    l.c, l.b = self.color_at(m[1]), 1.0


def draw_string(cr, width, engine, bulb='c9', brightness=1.0, hang=1.0):
    """The wire and the bulbs, hanging from y = 0, across `width` points; `hang` (0...1) is how far it is reeled out."""
    spacing, drop = BULB_GEOMETRY.get(bulb, BULB_GEOMETRY['c9'])
    n = max(1, int(width // spacing))
    engine.resize(n)
    x0 = (width - (n - 1) * spacing) / 2
    sag = 6.0
    moving = hang < 0.9999
    places = reel(n, hang) if moving else None
    droop = 12.0 * drop / 26.0
    # the wire: a swag between every two bulbs (on the move: out as far as the leading bulb, its end sagging)
    cr.set_source_rgb(0.05, 0.22, 0.08)
    cr.set_line_width(1.6)
    cr.move_to(0, 2)
    if not moving:
        for i in range(n):
            x = x0 + i * spacing
            cr.curve_to(x - spacing * 0.6, 2 + sag, x - spacing * 0.3, 2 + sag, x, 3)
        cr.line_to(width, 2)
    else:
        px = 0.0
        for pl in places:
            if pl is None:
                continue
            x, y = x0 + pl[0] * spacing, 3 + pl[1] * droop
            k = min(1.0, max(0.0, (x - px) / spacing))     # a short stretch sags less
            cr.curve_to(px + (x - px) * 0.4, 2 + sag * k + pl[1] * droop, px + (x - px) * 0.7, 2 + sag * k + pl[1] * droop, x, y)
            px = x
    cr.stroke()
    for i, l in enumerate(engine.leds):
        x = x0 + i * spacing
        if moving:
            if i >= len(places) or places[i] is None:
                continue
            x = x0 + places[i][0] * spacing
            cr.save()
            cr.translate(0, places[i][1] * droop)
        b = max(0.0, min(1.0, l.b)) * brightness
        r, g, bl = (v / 255.0 for v in l.c)
        # base (socket)
        cr.set_source_rgb(0.08, 0.30, 0.10)
        sw = 5.0 if bulb == 'c9' else 3.6
        cr.rectangle(x - sw / 2, 3, sw, drop * 0.28)
        cr.fill()
        cy = 3 + drop * 0.28
        size = drop * 0.72
        # glow
        if b > 0.05:
            for rr, a in ((size * 1.25, 0.10), (size * 0.85, 0.18)):
                cr.arc(x, cy + size * 0.5, rr, 0, 2 * math.pi)
                cr.set_source_rgba(r, g, bl, a * b)
                cr.fill()
        # glass: unlit bulbs stay faintly coloured, as real ones do
        lit = 0.18 + 0.82 * b
        cr.set_source_rgba(r * lit, g * lit, bl * lit, 1.0)
        if bulb == 'globe':
            cr.arc(x, cy + size * 0.45, size * 0.45, 0, 2 * math.pi)
        elif bulb == 'mini':
            cr.save()
            cr.translate(x, cy + size * 0.5)
            cr.scale(0.42, 1)
            cr.arc(0, 0, size * 0.5, 0, 2 * math.pi)
            cr.restore()
        else:  # c9: a rounded cone
            w = size * 0.5
            cr.move_to(x - w * 0.55, cy)
            cr.curve_to(x - w, cy + size * 0.45, x - w * 0.35, cy + size, x, cy + size)
            cr.curve_to(x + w * 0.35, cy + size, x + w, cy + size * 0.45, x + w * 0.55, cy)
            cr.close_path()
        cr.fill()
        # a highlight on the glass
        cr.arc(x - size * 0.1, cy + size * 0.3, size * 0.09, 0, 2 * math.pi)
        cr.set_source_rgba(1, 1, 1, 0.35 + 0.4 * b)
        cr.fill()
        if moving:
            cr.restore()
    return 3 + drop + 4


class LightsOverlay:
    """One click-through window per screen, along the top of its work area."""

    def __init__(self, app):
        self.app = app
        self.engine = LightsEngine()
        self.windows = []
        self.timer = None
        self.last = None
        # how far the string is reeled out (0...1, eased when drawn) and where it is heading; while it moves, frames
        # come from the display's frame clock, at most 60 a second
        self.hang, self.target = 0.0, 0.0
        self.tick_id, self.tick_win, self.tick_at, self.drawn_at = None, None, None, None

    @staticmethod
    def can_show():
        """See-through windows need a compositor (every common desktop has one on; Xfce can turn it off).
        Without one the space between the bulbs would be black."""
        from gi.repository import Gdk
        s = Gdk.Screen.get_default()
        return bool(s and s.is_composited())

    def height(self):
        return int(BULB_GEOMETRY.get(self.app.prefs['lights_bulb'], BULB_GEOMETRY['c9'])[1] + 14)

    def showing(self):
        return bool(self.windows)

    def apply(self):
        """Match the windows and timer to the settings (on, pattern, colours, bulbs)."""
        p = self.app.prefs
        e = self.engine
        e.pattern, e.palette = p['lights_pattern'], p['lights_palette']
        e.speed, e.intensity = p['lights_speed'] / 100.0, p['lights_intensity'] / 100.0
        if p['lights_on'] and self.can_show():
            fresh = not self.windows
            self._build()
            self.target = 1.0
            if self.app.reduce_motion():
                self.hang = 1.0
            elif fresh:
                self.hang = 0.0
            self.retime()
        elif self.windows and not self.app.reduce_motion():
            self.target = 0.0          # reel it in, then close (in _animate)
            self.retime()
        else:
            self._close()

    def _build(self):
        from gi.repository import Gdk, Gtk
        import cairo
        if self.windows:
            for w in self.windows:
                w.queue_draw()
            return
        disp = Gdk.Display.get_default()
        height = self.height()
        for i in range(disp.get_n_monitors()):
            wa = disp.get_monitor(i).get_workarea()
            w = Gtk.Window(title='BoostBar lights')
            w.set_decorated(False)
            w.set_resizable(False)
            w.set_skip_taskbar_hint(True)
            w.set_skip_pager_hint(True)
            w.set_keep_above(True)
            w.set_accept_focus(False)
            w.set_type_hint(Gdk.WindowTypeHint.NOTIFICATION)
            w.stick()
            w.set_app_paintable(True)
            vis = w.get_screen().get_rgba_visual()
            if vis is not None:
                w.set_visual(vis)
            w.set_default_size(wa.width, height)
            w.move(wa.x, wa.y)
            w.connect('draw', self._draw)
            # clicks go straight through to whatever is underneath
            w.connect('realize', lambda win: win.get_window().input_shape_combine_region(cairo.Region(), 0, 0))
            w.show_all()
            w.get_window().input_shape_combine_region(cairo.Region(), 0, 0)
            self.windows.append(w)

    def _close(self):
        self._stop_anim()
        for w in self.windows:
            w.destroy()
        self.windows = []
        self.hang = 0.0
        if self.timer:
            from gi.repository import GLib
            GLib.source_remove(self.timer)
            self.timer = None

    def rebuild(self):
        """Screens changed, or the bulb size: start over."""
        self._close()
        if self.app.prefs['lights_on']:
            self.apply()
            self.hang = 1.0          # the screens changed: back as they were, no reeling out again
            for w in self.windows:
                w.queue_draw()

    def _draw(self, w, cr):
        import cairo
        cr.set_operator(cairo.OPERATOR_CLEAR)
        cr.paint()
        cr.set_operator(cairo.OPERATOR_OVER)
        draw_string(cr, w.get_allocated_width(), self.engine, self.app.prefs['lights_bulb'],
                    self.app.prefs['lights_brightness'] / 100.0, ease(self.hang))
        return True

    @property
    def animating(self):
        return bool(self.windows) and self.hang != self.target

    def _stop_anim(self):
        if self.tick_id is not None and self.tick_win is not None:
            try:
                self.tick_win.remove_tick_callback(self.tick_id)
            except Exception:
                pass
        self.tick_id, self.tick_win, self.tick_at, self.drawn_at = None, None, None, None

    def _animate(self, widget, clock):
        """One frame while the string reels out or in, in step with the display, capped at 60 a second."""
        now = clock.get_frame_time() / 1e6
        if self.drawn_at is not None and now - self.drawn_at < 1 / 62.0:
            return True                      # a 120 or 144 Hz screen: every other frame
        dt = 0.0 if self.tick_at is None else min(0.05, max(0.0, now - self.tick_at))
        self.tick_at = self.drawn_at = now
        if self.target > self.hang:
            self.hang = min(self.target, self.hang + dt / HANG_SECONDS)
        else:
            self.hang = max(self.target, self.hang - dt / TAKE_DOWN_SECONDS)
        if self.engine.moving and not self.app.reduce_motion():
            self.engine.step(dt)
        for w in self.windows:
            w.queue_draw()
        if self.hang != self.target:
            return True
        # settled: off closes the windows, on goes back to the pattern's own frame rate (after this callback returns)
        from gi.repository import GLib
        self.tick_id, self.tick_win = None, None
        GLib.idle_add(self._settled)
        return False

    def _settled(self):
        if self.hang <= 0 and self.target <= 0:
            self._close()
        else:
            self.retime()
        return False

    def frame_ms(self):
        """30 frames a second; 15 on battery; none while the pattern is still or Reduce Motion is on."""
        if not self.engine.moving or self.app.reduce_motion():
            return 0
        return 66 if self.app.on_battery() else 33

    def retime(self):
        from gi.repository import GLib
        if self.animating:
            # the string is on the move: the frame clock drives everything until it settles
            if self.timer:
                GLib.source_remove(self.timer)
                self.timer = None
            self.last = None
            if self.tick_id is None and self.windows:
                self.tick_win = self.windows[0]
                self.tick_at = self.drawn_at = None
                self.tick_id = self.tick_win.add_tick_callback(self._animate)
            return
        ms = self.frame_ms() if self.windows else 0
        if self.timer and ms == self.last:
            return
        if self.timer:
            GLib.source_remove(self.timer)
            self.timer = None
        self.last = ms
        if self.app.reduce_motion():
            self.engine.pattern = 'steady'   # Reduce Motion: the bulbs hold still
        self.engine.step(0)
        for w in self.windows:
            w.queue_draw()
        if ms:
            self.timer = GLib.timeout_add(ms, self._tick)

    def _tick(self):
        self.engine.step(self.last / 1000.0)
        for w in self.windows:
            w.queue_draw()
        return True
