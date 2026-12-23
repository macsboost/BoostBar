"""Drawing with cairo: the bar's pieces, the tray icon and the hover charts. No GTK here, so CI can render
snapshots headless."""
import math
import time

import cairo

from .monitors import fmt_rate_short

H = 26  # the bar's height in points (before bar_scale)

UP = (1.0, 0.36, 0.33)        # upload: red
DOWN = (0.33, 0.86, 0.40)     # download: green
USER = (0.33, 0.86, 0.40)
SYSTEM = (1.0, 0.36, 0.33)
MEMORY = (0.72, 0.52, 0.98)
GPU = (0.98, 0.70, 0.16)
INK = (1, 1, 1)
DIM = (1, 1, 1, 0.55)
PLATE = (0.07, 0.08, 0.07, 0.88)


def level_color(f):
    if f >= 0.85:
        return (0.98, 0.26, 0.24)
    if f >= 0.6:
        return (0.99, 0.80, 0.16)
    return (0.33, 0.86, 0.40)


def temp_color(c):
    if c is None:
        return INK
    if c >= 90:
        return (0.98, 0.26, 0.24)
    if c >= 75:
        return (0.99, 0.80, 0.16)
    return INK


def rounded(cr, x, y, w, h, r):
    r = min(r, w / 2, h / 2)
    cr.new_sub_path()
    cr.arc(x + w - r, y + r, r, -math.pi / 2, 0)
    cr.arc(x + w - r, y + h - r, r, 0, math.pi / 2)
    cr.arc(x + r, y + h - r, r, math.pi / 2, math.pi)
    cr.arc(x + r, y + r, r, math.pi, 3 * math.pi / 2)
    cr.close_path()


def text(cr, s, x, y, size=9.5, color=INK, bold=False, align='left', w=0):
    cr.select_font_face('Sans', cairo.FONT_SLANT_NORMAL, cairo.FONT_WEIGHT_BOLD if bold else cairo.FONT_WEIGHT_NORMAL)
    cr.set_font_size(size)
    ext = cr.text_extents(s)
    if align == 'center':
        x += (w - ext.x_advance) / 2
    elif align == 'right':
        x += w - ext.x_advance
    cr.set_source_rgba(*(color if len(color) == 4 else color + (1,)))
    cr.move_to(x, y)
    cr.show_text(s)
    return ext.x_advance


def label(cr, s, x, y, h):
    """A stacked label (N/E/T) down the left edge of a piece."""
    cr.select_font_face('Sans', cairo.FONT_SLANT_NORMAL, cairo.FONT_WEIGHT_BOLD)
    cr.set_font_size(5.6)
    step = h / (len(s) + 0.4)
    for i, ch in enumerate(s):
        e = cr.text_extents(ch)
        cr.set_source_rgba(*DIM)
        cr.move_to(x + (5 - e.x_advance) / 2, y + step * (i + 1))
        cr.show_text(ch)


LABEL_W = 6


class Strip:
    """Lays the pieces out left to right and draws them. `pieces` is a list of (key, x, width) after layout()."""

    # widths without the stacked label; a style's own width is under "piece.style"
    WIDTHS = {'eyes': 34, 'awake': 14, 'network': 44, 'network.slim': 8, 'network.text': 34, 'disk': 12, 'battery': 46,
              'cpu': 34, 'cpu.slim': 7, 'gpu': 28, 'gpu.slim': 7, 'memory': 28, 'memory.slim': 7,
              'temperature': 38, 'gauge': 30, 'weather': 52, 'lights': 16, 'clipbridge': 18}
    LABELS = {'network': 'NET', 'cpu': 'CPU', 'gpu': 'GPU', 'memory': 'MEM'}
    PAD = 5
    GAP = 6
    PIECE_GAP = 4       # the space you see between neighbouring pieces, the same for every pair

    def __init__(self, state):
        self.s = state          # the App (monitors, prefs, eyes state)
        self.pieces = []
        self.width = 0

    def style(self, k):
        return self.s.prefs[k + '_style'] if k in self.LABELS else None

    def labelled(self, k):
        return k in self.LABELS and bool(self.s.prefs['stacked_labels'])

    def weather_label(self):
        """What the weather piece shows now (it is as wide as that; the bar is laid out again when it changes)."""
        wx = self.s.weather
        if not wx.configured:
            return 'Set place'
        tile = wx.tile() if hasattr(wx, 'tile') else None
        if tile is None:
            return wx.text
        # it alternates an urgent reading with the temperature: wide enough for either
        return max(tile.text, tile.base_text or '', key=len) if tile.rung != 'baseline' else tile.text

    def piece_width(self, k):
        if k == 'clipbridge':
            cb = getattr(self.s, 'clipbridge', None)
            return cb.piece_width() if cb is not None and hasattr(cb, 'piece_width') else 8
        if k == 'weather':
            surf = cairo.ImageSurface(cairo.FORMAT_ARGB32, 1, 1)
            cr = cairo.Context(surf)
            cr.select_font_face('Sans', cairo.FONT_SLANT_NORMAL, cairo.FONT_WEIGHT_BOLD)
            cr.set_font_size(11)
            label = self.weather_label()
            if label == 'Set place':
                return 40
            return 19 + math.ceil(cr.text_extents(label).x_advance)
        st = self.style(k)
        w = self.WIDTHS.get('%s.%s' % (k, st), self.WIDTHS[k])
        return w + (LABEL_W if self.labelled(k) else 0)

    def visible(self):
        s, p = self.s, self.s.prefs
        out = []
        order = list(p['order'] or [])
        if 'eyes' in order:                         # the cup sits beside the eyes while Keep Awake is on
            order.insert(order.index('eyes') + 1, 'awake')
        else:
            order.insert(0, 'awake')
        for k in order + ['clipbridge', 'lights']:
            if k == 'clipbridge':                  # ClipBridge's paperclip, while it is switched on
                cb = getattr(s, 'clipbridge', None)
                if cb is not None and cb.shows_piece:
                    out.append(k)
                continue
            if k == 'awake':
                if s.keep_awake.on:
                    out.append(k)
                continue
            if k == 'lights':                      # the holiday lights' switch
                if p['show_lights_switch']:
                    out.append(k)
                continue
            if not p['show_' + k]:
                continue
            if k == 'battery' and s.battery.percent is None:
                continue
            if k == 'gpu' and not s.gpu.available:
                continue
            if k == 'temperature' and s.thermal.cpu is None:
                continue
            out.append(k)
        return out

    # How much each piece leaves empty inside its own column on the left and right, as drawn (negative: it reaches
    # past it). Measured with `boostbar --measure-ink`, which CI runs and which fails if a gap in its sample bars
    # strays from PIECE_GAP.
    AIR = {'eyes': (1.5, 1.5), 'eyes.hat': (-0.5, 1.5), 'awake': (1, 0.5), 'network': (-0.5, -0.5), 'network.slim': (0, 0),
           'network.text': (1.5, 6), 'disk': (1.75, 1.75), 'battery': (0, 0.25), 'cpu': (0, 0), 'gpu': (0, 0), 'memory': (0, 0),
           'temperature': (0, 0.75), 'gauge': (0.75, 0.75), 'weather': (0.5, 1.75), 'lights': (3.5, 3.5), 'clipbridge': (0.25, 0.25)}
    LABEL_AIR = {'NET': 0.5, 'CPU': 0.75, 'GPU': 0.5, 'MEM': 0.25}     # set by each label's widest letter

    def air(self, k):
        st = 'hat' if k == 'eyes' and getattr(self.s.eyes, 'hat', False) else self.style(k)
        a = self.AIR.get('%s.%s' % (k, st), self.AIR.get(k, (0, 0)))
        return (self.LABEL_AIR.get(self.LABELS[k], 0.5) if self.labelled(k) else a[0]), a[1]

    def layout(self):
        x = self.PAD
        self.pieces = []
        prev = None
        for k in self.visible():
            if prev is not None:      # the same space you can see between every pair of neighbours
                x = round(x + max(-4, self.PIECE_GAP - self.air(prev)[1] - self.air(k)[0]))
            w = self.piece_width(k)
            self.pieces.append((k, x, w))
            x += w
            prev = k
        self.width = max(40, x + self.PAD)
        self._weather_label = self.weather_label() if 'weather' in [p[0] for p in self.pieces] else None
        return self.width

    def _lab(self, cr, k, x, y, h):
        """Draws the piece's stacked label if they're on; returns where the piece's own drawing starts."""
        if not self.labelled(k):
            return x
        label(cr, self.LABELS[k], x, y, h)
        return x + LABEL_W

    def piece_at(self, x):
        for k, px, w in self.pieces:
            if px - self.PIECE_GAP / 2 <= x <= px + w + self.PIECE_GAP / 2:
                return k
        return None

    def draw(self, cr, plate=True):
        if plate:
            rounded(cr, 0.5, 0.5, self.width - 1, H - 1, 7)
            cr.set_source_rgba(*PLATE)
            cr.fill_preserve()
            cr.set_source_rgba(1, 1, 1, 0.12)
            cr.set_line_width(1)
            cr.stroke()
        for k, x, w in self.pieces:
            cr.save()
            getattr(self, 'draw_' + k)(cr, x, 3, w, H - 6)
            cr.restore()
        # an alert is tripped: a red dot in the top left corner
        if self.s.alerts.active and self.s.prefs['alert_badge']:
            cr.arc(5.5, 5.5, 3.6, 0, 2 * math.pi)
            cr.set_source_rgb(1.0, 0.23, 0.19)
            cr.fill_preserve()
            cr.set_source_rgba(0, 0, 0, 0.5)
            cr.set_line_width(0.8)
            cr.stroke()

    def draw_awake(self, cr, x, y, w, h):
        cy = y + h / 2 + 1
        cr.set_source_rgb(0.99, 0.80, 0.16)
        cr.move_to(x + 1, cy - 4)
        cr.line_to(x + 10, cy - 4)
        cr.line_to(x + 9, cy + 4)
        cr.line_to(x + 2, cy + 4)
        cr.close_path()
        cr.fill()
        cr.set_line_width(1.2)
        cr.arc(x + 10.5, cy - 0.8, 2.2, -math.pi / 2, math.pi / 2)
        cr.stroke()
        cr.set_source_rgba(1, 1, 1, 0.6)
        cr.set_line_width(0.9)
        for sx in (x + 4, x + 7):
            cr.move_to(sx, cy - 6)
            cr.curve_to(sx - 1.5, cy - 7.5, sx + 1.5, cy - 8.5, sx, cy - 10)
        cr.stroke()

    def draw_lights(self, cr, x, y, w, h):
        on = bool(self.s.prefs['lights_on'])
        tw, th = 9, h - 2
        tx, ty = x + (w - tw) / 2, y + 1
        rounded(cr, tx, ty, tw, th, 4.5)
        cr.set_source_rgb(0.20, 0.72, 0.30) if on else cr.set_source_rgba(1, 1, 1, 0.22)
        cr.fill()
        kh = th / 2 - 1
        ky = ty + 1 if on else ty + th - kh - 1
        rounded(cr, tx + 1, ky, tw - 2, kh, 3.5)
        cr.set_source_rgb(1, 1, 1)
        cr.fill()

    def draw_clipbridge(self, cr, x, y, w, h):
        self.s.clipbridge.draw(cr, x, y, w, h)

    # -- the pieces ------------------------------------------------------------------------------------------

    @staticmethod
    def _veins(cr, cx, cy, r, i):
        """Red veins from the rim toward the pupil, as on the Mac and Windows."""
        cr.save()
        cr.set_source_rgba(0.85, 0.07, 0.10, 0.85)
        for k, a in enumerate((0.25, 1.9, 3.3, 4.6, 5.6) if i == 0 else (0.9, 2.6, 3.9, 5.0, 6.0)):
            c, s = math.cos(a), math.sin(a)
            ex, ey, nx, ny = cx + c * r * 0.8, cy + s * r, cx + c * r * 0.27, cy + s * r * 0.34
            wig = (1 if k % 2 == 0 else -1) * r * 0.19
            cr.set_line_width(0.6)
            cr.move_to(ex, ey)
            cr.curve_to((ex * 2 + nx) / 3 - s * wig, (ey * 2 + ny) / 3 + c * wig,
                        (ex + nx * 2) / 3 + s * wig, (ey + ny * 2) / 3 - c * wig, nx, ny)
            cr.stroke()
            if k % 2 == 0:
                mx, my = (ex + nx) / 2, (ey + ny) / 2
                cr.set_line_width(0.45)
                cr.move_to(mx, my)
                cr.line_to(mx + math.cos(a + 0.9) * r * 0.22, my + math.sin(a + 0.9) * r * 0.28)
                cr.stroke()
        cr.restore()

    def draw_eyes(self, cr, x, y, w, h):
        e = self.s.eyes
        red = bool(self.s.keep_awake and self.s.keep_awake.on)    # bloodshot whenever Keep Awake is on, however it was turned on
        r = h / 2
        for i in (0, 1):
            cx, cy = x + r + i * (w - 2 * r), y + h / 2
            cr.save()
            cr.translate(cx, cy)
            cr.scale(0.8, 1)
            cr.arc(0, 0, r, 0, 2 * math.pi)
            cr.restore()
            cr.set_source_rgb(*((1.0, 0.80, 0.80) if red and not e.closed else (1, 1, 1)))
            cr.fill_preserve()
            cr.set_source_rgba(*((0.6, 0.05, 0.08, 1) if red and not e.closed else (0, 0, 0, 0.8)))
            cr.set_line_width(0.8)
            cr.stroke()
            if e.closed:
                cr.set_source_rgb(0.2, 0.2, 0.2)
                cr.set_line_width(1.4)
                cr.move_to(cx - r * 0.7, cy)
                cr.line_to(cx + r * 0.7, cy)
                cr.stroke()
                continue
            if red:
                self._veins(cr, cx, cy, r, i)
            alarmed = e.alarmed
            if alarmed:   # startled: a red rim and small pupils staring straight out
                cr.save()
                cr.translate(cx, cy)
                cr.scale(0.8, 1)
                cr.arc(0, 0, r - 0.6, 0, 2 * math.pi)
                cr.restore()
                cr.set_source_rgb(0.85, 0.1, 0.12)
                cr.set_line_width(1.2)
                cr.stroke()
            dx, dy = (0.0, 0.0) if alarmed else e.look(cx, cy)
            px, py = cx + dx * r * 0.42, cy + dy * r * 0.5
            cr.arc(px, py, r * (0.24 if alarmed else 0.42), 0, 2 * math.pi)
            cr.set_source_rgb(0.05, 0.05, 0.05)
            cr.fill()
            cr.arc(px - r * 0.13, py - r * 0.16, r * 0.12, 0, 2 * math.pi)
            cr.set_source_rgba(1, 1, 1, 0.9)
            cr.fill()
            mood = e.mood
            if mood == 'stressed' and not alarmed:      # a busy CPU: a sweat drop (red is for Keep Awake)
                if i == 1:
                    sx, sy, d = cx + r * 0.62, cy - r * 0.55, r * 0.26
                    cr.move_to(sx, sy - d * 2)
                    cr.curve_to(sx + d * 0.4, sy - d, sx + d, sy - d * 0.6, sx + d, sy)
                    cr.arc(sx, sy, d, 0, math.pi)
                    cr.curve_to(sx - d, sy - d * 0.6, sx - d * 0.4, sy - d, sx, sy - d * 2)
                    cr.close_path()
                    cr.set_source_rgb(0.35, 0.72, 1.0)
                    cr.fill_preserve()
                    cr.set_source_rgba(0.05, 0.2, 0.45, 0.8)
                    cr.set_line_width(0.5)
                    cr.stroke()
            elif mood == 'sleepy' and not alarmed:      # nothing happening: heavy lids
                cr.save()
                cr.translate(cx, cy)
                cr.scale(0.8, 1)
                cr.arc(0, 0, r + 0.4, math.pi, 2 * math.pi)
                cr.restore()
                cr.line_to(cx + r * 0.8, cy - r * 0.05)
                cr.line_to(cx - r * 0.8, cy - r * 0.05)
                cr.close_path()
                cr.set_source_rgb(0.16, 0.18, 0.16)
                cr.fill()
                cr.set_source_rgba(0, 0, 0, 0.8)
                cr.set_line_width(0.8)
                cr.move_to(cx - r * 0.8, cy - r * 0.05)
                cr.line_to(cx + r * 0.8, cy - r * 0.05)
                cr.stroke()
        if e.hat:                                        # a Santa hat on the left eye
            hx, hy = x + r * 0.8, y
            cr.set_source_rgb(0.85, 0.08, 0.10)
            cr.move_to(hx - r * 0.75, hy + 3.2)
            cr.curve_to(hx - r * 0.4, hy - 3.5, hx + r * 0.6, hy - 3.5, hx + r * 1.25, hy + 4.5)
            cr.line_to(hx + r * 0.75, hy + 3.2)
            cr.close_path()
            cr.fill()
            cr.set_source_rgb(1, 1, 1)
            rounded(cr, hx - r * 0.85, hy + 2.2, r * 1.7, 2.6, 1.3)
            cr.fill()
            cr.arc(hx + r * 1.25, hy + 5.2, 1.9, 0, 2 * math.pi)
            cr.fill()

    def draw_network(self, cr, x, y, w, h):
        n = self.s.network
        gx = self._lab(cr, 'network', x, y, h)
        gw = x + w - gx
        mid = y + h / 2
        peak = n.peak or 1
        st = self.style('network')
        if st == 'text':
            text(cr, '↑' + fmt_rate_short(n.up), gx, y + 8, 7.5, color=UP, bold=True)
            text(cr, '↓' + fmt_rate_short(n.down), gx, y + h - 1, 7.5, color=DOWN, bold=True)
            return
        if st == 'slim':
            # one bar: upload grows up from the middle line, download grows down
            cr.set_source_rgba(1, 1, 1, 0.08)
            cr.rectangle(gx, y, gw, h)
            cr.fill()
            hu = min(1, n.up / peak) * (h / 2 - 1)
            hd = min(1, n.down / peak) * (h / 2 - 1)
            cr.set_source_rgb(*UP)
            cr.rectangle(gx, mid - 0.5 - hu, gw, hu)
            cr.fill()
            cr.set_source_rgb(*DOWN)
            cr.rectangle(gx, mid + 0.5, gw, hd)
            cr.fill()
            cr.set_source_rgb(0, 0, 0)
            cr.rectangle(gx, mid - 0.5, gw, 1)
            cr.fill()
            return
        hist = list(n.history)[-int(gw):]
        for i, (up, down) in enumerate(hist):
            px = gx + gw - len(hist) + i + 0.5
            hu = min(1, up / peak) * (h / 2 - 1)
            hd = min(1, down / peak) * (h / 2 - 1)
            if hu > 0.3:
                cr.set_source_rgb(*UP)
                cr.move_to(px, mid - 0.5)
                cr.line_to(px, mid - 0.5 - hu)
                cr.stroke()
            if hd > 0.3:
                cr.set_source_rgb(*DOWN)
                cr.move_to(px, mid + 0.5)
                cr.line_to(px, mid + 0.5 + hd)
                cr.stroke()
        cr.set_source_rgba(1, 1, 1, 0.35)
        cr.set_line_width(0.6)
        cr.move_to(gx, mid)
        cr.line_to(gx + gw, mid)
        cr.stroke()

    def draw_disk(self, cr, x, y, w, h):
        d = self.s.disk
        for i, (rate, col) in enumerate(((d.read, DOWN), (d.write, UP))):
            on = rate > 4096
            cy = y + h * (0.3 if i == 0 else 0.72)
            cx = x + w / 2
            if on:
                cr.arc(cx, cy, 4.2, 0, 2 * math.pi)
                cr.set_source_rgba(col[0], col[1], col[2], 0.3)
                cr.fill()
            cr.arc(cx, cy, 2.8, 0, 2 * math.pi)
            cr.set_source_rgba(col[0], col[1], col[2], 1 if on else 0.22)
            cr.fill()

    def draw_battery(self, cr, x, y, w, h):
        b = self.s.battery
        p = b.percent or 0
        bw, bh = 20, 10
        by = y + (h - bh) / 2
        rounded(cr, x + 0.5, by, bw, bh, 2.5)
        cr.set_source_rgba(1, 1, 1, 0.7)
        cr.set_line_width(1)
        cr.stroke()
        cr.rectangle(x + bw + 1, by + 3, 1.6, bh - 6)
        cr.fill()
        col = (0.33, 0.86, 0.40) if b.on_power else ((0.98, 0.26, 0.24) if p <= 20 else INK)
        cr.set_source_rgb(*col)
        rounded(cr, x + 2, by + 1.5, max(1.0, (bw - 3) * p / 100.0), bh - 3, 1.5)
        cr.fill()
        if b.charging:
            cr.set_source_rgb(0.05, 0.05, 0.05)
            cx = x + bw / 2
            cr.move_to(cx + 1.5, by + 1)
            cr.line_to(cx - 2.5, by + bh / 2 + 0.5)
            cr.line_to(cx + 0.2, by + bh / 2 + 0.5)
            cr.line_to(cx - 1.5, by + bh - 1)
            cr.line_to(cx + 2.5, by + bh / 2 - 0.5)
            cr.line_to(cx - 0.2, by + bh / 2 - 0.5)
            cr.close_path()
            cr.fill()
        text(cr, '%d%%' % p, x + bw + 3, y + h / 2 + 3.5, 8.5, w=w - bw - 3, align='right')

    def _meter(self, cr, x, y, w, h, k, frac, hist, color_of):
        gx = self._lab(cr, k, x, y, h)
        gw = x + w - gx
        cr.set_source_rgba(1, 1, 1, 0.08)
        cr.rectangle(gx, y, gw, h)
        cr.fill()
        if self.style(k) == 'slim':             # one bar for right now, no history
            vals = [list(hist)[-1]] if hist else []
            for v in vals:
                stack = 0.0
                for part, col in color_of(v):
                    ph = min(1.0, part) * h
                    cr.set_source_rgb(*col)
                    cr.rectangle(gx, y + h - stack - ph, gw, ph)
                    cr.fill()
                    stack += ph
            return
        vals = list(hist)[-int(gw):]
        for i, v in enumerate(vals):
            px = gx + gw - len(vals) + i
            stack = 0.0
            for part, col in color_of(v):
                ph = part * h
                cr.set_source_rgb(*col)
                cr.rectangle(px, y + h - stack - ph, 1, ph)
                cr.fill()
                stack += ph
        text(cr, '%d' % round(frac * 100), gx, y + 9, 8, color=(1, 1, 1, 0.92), bold=True, w=gw - 1, align='right')

    def draw_cpu(self, cr, x, y, w, h):
        c = self.s.cpu
        self._meter(cr, x, y, w, h, 'cpu', c.total, c.history, lambda v: [(v[0], USER), (v[1], SYSTEM)])

    def draw_gpu(self, cr, x, y, w, h):
        g = self.s.gpu
        self._meter(cr, x, y, w, h, 'gpu', g.utilization or 0, [v or 0 for v in g.history], lambda v: [(v, GPU)])

    def draw_memory(self, cr, x, y, w, h):
        m = self.s.memory
        gx = self._lab(cr, 'memory', x, y, h)
        gw = x + w - gx
        f = m.fraction
        cr.set_source_rgba(1, 1, 1, 0.08)
        rounded(cr, gx, y, gw, h, 2)
        cr.fill()
        cr.set_source_rgb(*(level_color(f) if f >= 0.85 else MEMORY))
        rounded(cr, gx, y + h * (1 - f), gw, h * f, 2)
        cr.fill()
        if self.style('memory') != 'slim':
            text(cr, '%d' % round(f * 100), gx, y + 9, 8, color=(1, 1, 1, 0.95), bold=True, w=gw - 1, align='right')

    def gauge_value(self):
        """0..1 for the boost gauge's needle, by what Settings says it reads."""
        s, what = self.s, self.s.prefs['gauge_reads']
        n = s.network
        if what == 'cpu':
            return s.cpu.total
        if what == 'memory':
            return s.memory.fraction
        if what == 'network':
            return min(1.0, max(n.up, n.down) / (n.peak or 1))
        if what == 'download':
            return min(1.0, n.down / (n.peak or 1))
        if what == 'gpu':
            return s.gpu.utilization or 0.0
        if what == 'temperature':
            return 0.0 if s.thermal.cpu is None else max(0.0, min(1.0, (s.thermal.cpu - 30) / 70.0))
        if what == 'battery':
            return (s.battery.percent or 0) / 100.0
        t = time.time()         # just for show: the needle wanders
        return max(0.0, min(1.0, 0.5 + 0.3 * math.sin(t * 0.7) + 0.12 * math.sin(t * 1.9 + 1)))

    def draw_gauge(self, cr, x, y, w, h):
        v = self.gauge_value()
        cx, cy, r = x + w / 2, y + h - 3, min(w / 2 - 1, h - 5)
        a0, a1 = math.radians(200), math.radians(340)     # the arc, left to right over the top
        cr.set_line_width(2.4)
        for f0, f1, col in ((0.0, 0.6, (0.33, 0.86, 0.40)), (0.6, 0.85, (0.99, 0.80, 0.16)), (0.85, 1.0, (0.98, 0.26, 0.24))):
            cr.set_source_rgb(*col)
            cr.new_sub_path()       # (or the arc starts with a line from wherever the last piece ended)
            cr.arc(cx, cy, r, a0 + (a1 - a0) * f0, a0 + (a1 - a0) * f1)
            cr.stroke()
        if self.s.prefs['stacked_labels']:
            text(cr, 'BST', x, cy - r * 0.38, 5.6, color=DIM, bold=True, w=w, align='center')
        a = a0 + (a1 - a0) * v
        cr.set_source_rgb(1, 1, 1)
        cr.set_line_width(1.5)
        cr.set_line_cap(cairo.LINE_CAP_ROUND)
        cr.move_to(cx, cy)
        cr.line_to(cx + math.cos(a) * (r - 1.5), cy + math.sin(a) * (r - 1.5))
        cr.stroke()
        cr.arc(cx, cy, 2, 0, 2 * math.pi)
        cr.fill()

    def draw_temperature(self, cr, x, y, w, h):
        t = self.s.thermal.cpu
        f = self.s.prefs['fahrenheit']
        v = t * 9 / 5 + 32 if f else t
        text(cr, '%d°' % round(v), x, y + h / 2 + 4, 11, color=temp_color(t), bold=True, w=w, align='center')
        vals = [v for v in list(self.s.thermal.history)[-int(w):] if v is not None]
        if len(vals) > 2:
            lo, hi = min(vals) - 1, max(vals) + 1
            cr.set_source_rgba(1, 1, 1, 0.35)
            cr.set_line_width(0.8)
            for i, v in enumerate(vals):
                px = x + w - len(vals) + i
                py = y + h - 1 - (v - lo) / (hi - lo) * 5
                (cr.line_to if i else cr.move_to)(px, py)
            cr.stroke()

    def draw_weather(self, cr, x, y, w, h):
        wx = self.s.weather
        if not wx.configured:
            text(cr, 'Set place', x, y + h / 2 + 3, 8, color=DIM, w=w, align='center')
            return
        tile = wx.tile() if hasattr(wx, 'tile') else None
        kind, label, tint, dim, dot = wx.kind, wx.text, None, False, False
        if tile is not None:
            kind, label, tint, dim, dot = tile.kind, tile.text, tile.tint, tile.dim, tile.dot
            # alternate an urgent reading with the temperature, four seconds each
            if tile.rung != 'baseline' and self.s.prefs.get('weather_cycle') and int(time.time() / 4) % 2:
                kind, label, tint, dot = tile.base_kind, tile.base_text, None, True
        cr.push_group()
        weather_icon(cr, x + 9, y + h / 2, 8, kind, wx.is_day)
        color = {'red': (1.0, 0.36, 0.33), 'yellow': (1.0, 0.85, 0.25), 'amber': (1.0, 0.62, 0.2), 'blue': (0.5, 0.78, 1.0)}.get(tint)
        text(cr, label, x + 19, y + h / 2 + 4, 11, bold=True, **({'color': color} if color else {}))
        if dot:                     # more is going on than the tile shows: the hover lists it
            cr.set_source_rgb(1.0, 0.62, 0.2)
            cr.arc(x + 16, y + h / 2 - 6, 1.8, 0, 2 * math.pi)
            cr.fill()
        cr.pop_group_to_source()
        cr.paint_with_alpha(0.55 if dim else 1.0)


def weather_icon(cr, cx, cy, r, kind, day=True):
    def sun(x, y, rr):
        cr.set_source_rgb(1.0, 0.80, 0.16) if day else cr.set_source_rgb(0.85, 0.88, 1.0)
        if day:
            cr.arc(x, y, rr * 0.55, 0, 2 * math.pi)
            cr.fill()
            cr.set_line_width(1.1)
            for i in range(8):
                a = i * math.pi / 4
                cr.move_to(x + math.cos(a) * rr * 0.75, y + math.sin(a) * rr * 0.75)
                cr.line_to(x + math.cos(a) * rr, y + math.sin(a) * rr)
            cr.stroke()
        else:
            cr.arc(x, y, rr * 0.7, 0, 2 * math.pi)
            cr.fill()
            cr.set_operator(cairo.OPERATOR_CLEAR)
            cr.arc(x + rr * 0.35, y - rr * 0.25, rr * 0.6, 0, 2 * math.pi)
            cr.fill()
            cr.set_operator(cairo.OPERATOR_OVER)

    def cloud(x, y, rr, shade=0.92):
        cr.set_source_rgb(shade, shade, shade)
        cr.arc(x - rr * 0.45, y + rr * 0.15, rr * 0.45, 0, 2 * math.pi)
        cr.arc(x + rr * 0.05, y - rr * 0.15, rr * 0.55, 0, 2 * math.pi)
        cr.arc(x + rr * 0.55, y + rr * 0.2, rr * 0.4, 0, 2 * math.pi)
        cr.fill()
        cr.rectangle(x - rr * 0.45, y + rr * 0.1, rr * 1.0, rr * 0.5)
        cr.fill()

    if kind == 'warning':           # a red triangle with a bang
        cr.set_source_rgb(1.0, 0.27, 0.23)
        cr.move_to(cx, cy - r * 0.9)
        cr.line_to(cx + r * 0.95, cy + r * 0.75)
        cr.line_to(cx - r * 0.95, cy + r * 0.75)
        cr.close_path()
        cr.fill()
        cr.set_source_rgb(1, 1, 1)
        cr.rectangle(cx - 0.7, cy - r * 0.35, 1.4, r * 0.6)
        cr.rectangle(cx - 0.7, cy + r * 0.4, 1.4, 1.4)
        cr.fill()
        return
    if kind == 'bolt':
        cr.set_source_rgb(1.0, 0.85, 0.2)
        for px, py in ((0.25, -1), (-0.45, 0.1), (0.0, 0.1), (-0.25, 1), (0.45, -0.15), (0.0, -0.15)):
            cr.line_to(cx + px * r, cy + py * r)
        cr.close_path()
        cr.fill()
        return
    if kind == 'umbrella':
        cr.set_source_rgb(0.45, 0.75, 1.0)
        cr.arc(cx, cy, r * 0.85, math.pi, 2 * math.pi)
        cr.close_path()
        cr.fill()
        cr.set_line_width(1.2)
        cr.move_to(cx, cy)
        cr.line_to(cx, cy + r * 0.7)
        cr.arc_negative(cx - r * 0.2, cy + r * 0.7, r * 0.2, 0, math.pi)
        cr.stroke()
        return
    if kind == 'wind':
        cr.set_source_rgb(0.85, 0.9, 0.95)
        cr.set_line_width(1.3)
        for dy, ln in ((-0.45, 0.9), (0.0, 1.2), (0.45, 0.7)):
            cr.move_to(cx - r * 0.9, cy + dy * r)
            cr.line_to(cx - r * 0.9 + ln * r, cy + dy * r)
        cr.stroke()
        return
    if kind in ('hot', 'cold'):     # a thermometer, warm or cold
        cr.set_source_rgb(*((1.0, 0.55, 0.2) if kind == 'hot' else (0.5, 0.78, 1.0)))
        cr.set_line_width(1.2)
        cr.rectangle(cx - r * 0.18, cy - r * 0.9, r * 0.36, r * 1.2)
        cr.stroke()
        cr.arc(cx, cy + r * 0.55, r * 0.35, 0, 2 * math.pi)
        cr.fill()
        return
    if kind == 'clear':
        sun(cx, cy, r)
    elif kind == 'partly':
        sun(cx - r * 0.3, cy - r * 0.3, r * 0.75)
        cloud(cx + r * 0.15, cy + r * 0.2, r * 0.75)
    elif kind == 'fog':
        cr.set_source_rgba(0.85, 0.85, 0.85, 1)
        cr.set_line_width(1.3)
        for i in range(3):
            cr.move_to(cx - r * 0.8, cy - r * 0.4 + i * r * 0.4)
            cr.line_to(cx + r * 0.8, cy - r * 0.4 + i * r * 0.4)
        cr.stroke()
    else:
        cloud(cx, cy - r * 0.2, r * 0.85, 0.85 if kind in ('rain', 'storm') else 0.95)
        if kind == 'rain':
            cr.set_source_rgb(0.45, 0.75, 1.0)
            cr.set_line_width(1.1)
            for i in range(3):
                cr.move_to(cx - r * 0.45 + i * r * 0.45, cy + r * 0.5)
                cr.line_to(cx - r * 0.6 + i * r * 0.45, cy + r * 0.95)
            cr.stroke()
        elif kind == 'snow':
            cr.set_source_rgb(1, 1, 1)
            for i in range(3):
                cr.arc(cx - r * 0.45 + i * r * 0.45, cy + r * 0.75, 1.0, 0, 2 * math.pi)
                cr.fill()
        elif kind == 'storm':
            cr.set_source_rgb(1.0, 0.85, 0.2)
            cr.move_to(cx + r * 0.1, cy + r * 0.25)
            cr.line_to(cx - r * 0.3, cy + r * 0.75)
            cr.line_to(cx, cy + r * 0.7)
            cr.line_to(cx - r * 0.15, cy + r * 1.05)
            cr.line_to(cx + r * 0.35, cy + r * 0.5)
            cr.line_to(cx + r * 0.05, cy + r * 0.55)
            cr.close_path()
            cr.fill()


def tray_icon(path, cpu, mem, net_frac, size=22, scale=2):
    """A small square icon for the tray: three bars (CPU, memory, network) on BoostBar's green plate."""
    s = size * scale
    surf = cairo.ImageSurface(cairo.FORMAT_ARGB32, s, s)
    cr = cairo.Context(surf)
    cr.scale(scale, scale)
    rounded(cr, 1, 1, size - 2, size - 2, 4.5)
    cr.set_source_rgb(0.06, 0.20, 0.09)
    cr.fill()
    bars = [(cpu, level_color(cpu)), (mem, MEMORY), (net_frac, DOWN)]
    bw = (size - 8) / 3.0 - 1
    for i, (f, col) in enumerate(bars):
        f = max(0.06, min(1.0, f))
        x = 4 + i * (bw + 1.5)
        hgt = (size - 8) * f
        cr.set_source_rgba(1, 1, 1, 0.15)
        cr.rectangle(x, 4, bw, size - 8)
        cr.fill()
        cr.set_source_rgb(*col)
        cr.rectangle(x, size - 4 - hgt, bw, hgt)
        cr.fill()
    surf.write_to_png(path)


def history_chart(cr, w, h, series, colors, peak=None, fill=True):
    """A small line/area chart for the hover popup. series: list of lists (oldest first), all the same length."""
    cr.set_source_rgba(1, 1, 1, 0.06)
    rounded(cr, 0, 0, w, h, 4)
    cr.fill()
    cr.set_source_rgba(1, 1, 1, 0.12)
    cr.set_line_width(0.5)
    for i in (1, 2, 3):
        cr.move_to(0, h * i / 4)
        cr.line_to(w, h * i / 4)
    cr.stroke()
    vals = [v for s in series for v in s if v is not None]
    top = peak or (max(vals) if vals else 1) or 1
    for s, col in zip(series, colors):
        if not s:
            continue
        n = len(s)
        step = w / max(1, n - 1)
        pts = [(i * step, h - 1 - (min(top, v or 0) / top) * (h - 3)) for i, v in enumerate(s)]
        cr.move_to(*pts[0])
        for p in pts[1:]:
            cr.line_to(*p)
        if fill:
            cr.set_source_rgba(col[0], col[1], col[2], 0.95)
            cr.set_line_width(1.3)
            cr.stroke_preserve()
            cr.line_to(pts[-1][0], h)
            cr.line_to(pts[0][0], h)
            cr.close_path()
            cr.set_source_rgba(col[0], col[1], col[2], 0.18)
            cr.fill()
        else:
            cr.set_source_rgb(*col)
            cr.set_line_width(1.3)
            cr.stroke()


class Eyes:
    """Googly eyes: where the pointer is (root coordinates, when the desktop lets BoostBar see it) and blinking."""

    def __init__(self):
        self.pointer = None        # (x, y) relative to the bar window's origin, or None
        self.closed = False
        self.next_blink = time.monotonic() + 4
        self.blink_until = 0
        self.alarm_until = 0.0
        self.mood = 'normal'       # normal, stressed (busy CPU: a sweat drop), sleepy (idle and the pointer still); set by the app
        self.hat = False

    @property
    def alarmed(self):
        return time.monotonic() < self.alarm_until

    def alarm(self, seconds=6):
        self.alarm_until = time.monotonic() + seconds

    def tick(self):
        now = time.monotonic()
        was = self.closed
        if now >= self.next_blink:
            self.blink_until = now + 0.14
            self.next_blink = now + 3 + (hash(int(now)) % 500) / 100.0
        self.closed = now < self.blink_until
        al = self.alarmed
        changed = was != self.closed or al != getattr(self, '_was_alarmed', False)
        self._was_alarmed = al
        return changed

    def look(self, cx, cy):
        if not self.pointer:
            return 0.0, 0.1
        dx, dy = self.pointer[0] - cx, self.pointer[1] - cy
        d = math.hypot(dx, dy)
        if d < 1:
            return 0.0, 0.0
        k = min(1.0, d / 60.0)
        return dx / d * k, dy / d * k
