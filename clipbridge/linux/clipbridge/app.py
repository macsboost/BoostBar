"""ClipBridge for Linux: tray paperclip, one window, GTK 3. The window stands in for the hover chart,
because tray icons on Linux have no hover."""
import json
import math
import os
import subprocess
import threading
import time

import gi
gi.require_version("Gtk", "3.0")
gi.require_version("GdkPixbuf", "2.0")
from gi.repository import Gdk, GdkPixbuf, GLib, Gtk  # noqa: E402
import cairo  # noqa: E402

from . import about  # noqa: E402
from . import clipart  # noqa: E402
from . import crypto as C  # noqa: E402
from . import lazyfiles, preview, preview_draw  # noqa: E402
from .engine import (OFFER_WINDOW, Engine, describe, human, parse_manifest,  # noqa: E402
                     top_level, unpack_bundle)
from .transfer import place_bundle  # noqa: E402

try:
    gi.require_version("AyatanaAppIndicator3", "0.1")
    from gi.repository import AyatanaAppIndicator3 as AppIndicator
except Exception:
    try:
        gi.require_version("AppIndicator3", "0.1")
        from gi.repository import AppIndicator3 as AppIndicator
    except Exception:
        AppIndicator = None

LEVELS = ["Nothing in the bar", "Paperclip and bar", "Paperclip, bar and time left", "Also open the chart by itself"]


def human(n):
    n = float(n)
    for unit in ("bytes", "KB", "MB"):
        if n < 1024 or unit == "MB":
            return f"{n:.0f} {unit}" if unit == "bytes" else f"{n:.1f} {unit}"
        n /= 1024


def ago(t):
    d = max(0, time.time() - t)
    when = time.strftime("%-I:%M %p", time.localtime(t))
    if d < 60:
        return f"just now, {when}"
    if d < 3600:
        return f"{int(d // 60)} min ago, {when}"
    return when


def draw_paperclip(ctx, size, state, fraction=None, direction="send", green=False, bang=False):
    """state: ready | alone | paused. December 2026: the clip stands upright, as in BoostBar (it was tilted 35
    degrees), and shows a transfer by filling from the bottom (the bar under it is gone). fraction: None, or 0..1 of
    a transfer. green: the clipboard holds a copy from another machine. bang: the last copy didn't go across."""
    s = size / 24.0
    ctx.scale(s, s)
    ink, dim = (0.92, 0.92, 0.92, 1.0), (0.92, 0.92, 0.92, 0.45)
    look = clipart.state(state == "paused", bang, None if fraction is None else (fraction, direction), green)
    if look == "bang":
        clipart.bang(ctx, clipart.amber() + (1.0,))
    elif look == "filling":
        clipart.filling(ctx, dim, (clipart.green() + (1.0,)) if direction == "recv" else ink, fraction)
    elif look == "ready":
        clipart.ready(ctx, clipart.green() + (1.0,))
    else:
        clipart.wire(ctx, ink if state == "ready" else dim)
    if state == "paused":
        ctx.set_source_rgba(0.95, 0.3, 0.3, 1)
        ctx.set_line_width(1.8)
        ctx.set_line_cap(cairo.LINE_CAP_ROUND)
        ctx.move_to(7, 20)
        ctx.line_to(17, 4)
        ctx.stroke()


def icon_file(cache, state, step=None, direction="send", green=False, bang=False):
    name = "clip2-" + ("bang" if bang and state != "paused" else state + ("-green" if green else "") +
                       (f"-{direction}-{step}" if step is not None else ""))
    path = os.path.join(cache, name + ".png")
    if not os.path.exists(path):
        surf = cairo.ImageSurface(cairo.FORMAT_ARGB32, 48, 48)
        draw_paperclip(cairo.Context(surf), 48, state, None if step is None else step / 10.0, direction, green, bang)
        surf.write_to_png(path)
    return path



class Radar(Gtk.DrawingArea):
    """0.4.21: the radar from the Mac and Windows hover panels: the machines in range with a phosphor sweep and the
    last transfer's stats; while a transfer runs, a pie of its progress with where it comes from and its stats."""
    # December 2026, the same on every system: green is the network (also with Bluetooth beside it), blue is Bluetooth
    # alone, yellow (AMBER) is a machine that isn't paired. The beam keeps its own light blue.
    BLUE, GREEN, AMBER = (0.24, 0.76, 1.0), (0.24, 0.82, 0.35), (1.0, 0.86, 0.16)
    TURN = 2.0                                       # seconds for one turn of the beam

    def __init__(self, engine, pairing=False):
        super().__init__()
        self.e, self.angle, self.lit, self.last = engine, 0.0, {}, time.monotonic()
        # December 2026: like a real radar, a dot changes only when the beam passes it
        self.shown, self.ghosts, self.gone, self.seeded = {}, {}, {}, False     # key -> blip as painted; (old radius, when); when it left
        self._trail = None                           # (radius, surface): the beam's wake, worked out once per size
        self.pairing = pairing                       # the pairing screen: machines in range bright, members dim
        self.clip = None                             # Dec 28, 2026: set by the shell: a copy that arrived in the last
                                                     # 2 minutes is shown in the radar's place
        self.set_size_request(480 if pairing else 380, 260 if pairing else 300)
        self.connect("draw", self._draw)
        GLib.timeout_add(33, self._step)

    @staticmethod
    def trail_alpha(phi):
        """How bright the beam's wake is, phi radians behind it: a bright edge right behind the beam, then a smooth
        fade over about two and a half seconds (300 degrees at one turn in 3 s), easing out to nothing. Same as the
        Mac's and Windows'."""
        end, fade = math.radians(300), math.radians(40)
        if phi > end:
            return 0.0
        a = 0.55 * math.exp(-1.1 * phi / (2 * math.pi / 3))
        if phi > end - fade:
            t = (end - phi) / fade
            a *= t * t * (3 - 2 * t)
        return min(1.0, a + 0.3 * math.exp(-phi / math.radians(10)))

    def _trail_surface(self, R):
        """The whole wake as one picture, the beam pointing right, then turned with the beam. Drawn as slices it
        showed a seam between each pair of slices."""
        if self._trail and self._trail[0] == R:
            return self._trail[1]
        scale = 2
        n = max(1, int(math.ceil(2 * R * scale)))
        surf = cairo.ImageSurface(cairo.FORMAT_ARGB32, n, n)
        stride = surf.get_stride()
        buf = bytearray(stride * n)
        b0, g0, r0 = (int(v * 255) for v in reversed(self.BLUE))
        lookup = [self.trail_alpha(2 * math.pi * k / 4096) for k in range(4097)]
        for y in range(n):
            dy = (y + 0.5) / scale - R
            row = y * stride
            for x in range(n):
                dx = (x + 0.5) / scale - R
                cover = (R - math.hypot(dx, dy)) * scale + 0.5
                if cover <= 0:
                    continue
                phi = -math.atan2(dy, dx)
                if phi < 0:
                    phi += 2 * math.pi
                # a touch of noise (under one step of 256) keeps the slow fade from showing as bands
                h = ((x * 73856093 ^ y * 19349663) * 2654435761) & 0xFFFFFFFF
                a = min(1.0, max(0.0, lookup[int(phi / (2 * math.pi) * 4096)] * min(1.0, cover) + ((h >> 24) / 255 - 0.5) / 255))
                i = row + x * 4               # cairo's ARGB32 is premultiplied, blue first in memory on little-endian
                buf[i], buf[i + 1], buf[i + 2], buf[i + 3] = int(b0 * a), int(g0 * a), int(r0 * a), int(255 * a)
        data = surf.get_data()
        data[:] = bytes(buf)
        surf.mark_dirty()
        self._trail = (R, surf)
        return surf

    def _transfer(self):
        if self.pairing:
            return None
        t = self.e.active_transfer()
        if t:
            return t
        done = [x for x in self.e.transfers.values() if x.finished and time.time() - x.finished < 3
                and x.finished - x.started > 0.3]
        return max(done, key=lambda x: x.finished) if done else None

    def _blips(self):
        """(key, label, angle, radius, colour, alpha cap, away). The angle is fixed by the key; the distance from
        the middle is the ping or the signal strength."""
        out = []
        for key, label, rad, kind, link in self.e.radar(self.pairing):
            h = 2166136261
            for b in key.encode():
                h = ((h ^ b) * 16777619) & 0xFFFFFFFF
            a = (h % 3600) / 3600 * 2 * math.pi
            away = link is None
            col = self.AMBER if kind != "member" else self.BLUE if link == "bluetooth" else self.GREEN   # Bluetooth alone blue, network green
            cap = 0.22 if (self.pairing and kind == "member") else 1.0
            out.append((key, label, a, rad, col, cap, away))
        return out

    def _step(self):
        if not self.get_mapped():
            self.last = time.monotonic()
            self.seeded = False                     # off screen the scope keeps nothing: it starts from what is true then
            return True
        now = time.monotonic()
        dt = min(0.1, now - self.last)
        self.last = now
        if self._transfer() is None:
            self.sweep(dt, now, self._blips())
        self.queue_draw()
        return True

    def sweep(self, dt, now, live):
        """Turns the beam and paints what it passes: a machine's place, colour and name change only then. One that
        left isn't painted again and fades out over one turn; where a dot was before it moved fades as a ghost."""
        a0 = self.angle
        self.angle += dt * 2 * math.pi / self.TURN
        def passed(a): return ((a - a0) % (2 * math.pi)) <= self.angle - a0
        if not self.seeded:
            self.seeded, self.shown, self.ghosts, self.gone = True, {b[0]: b for b in live}, {}, {}
        for b in live:
            if passed(b[2]):
                old = self.shown.get(b[0])
                if old and abs(old[3] - b[3]) > 0.02:
                    self.ghosts[b[0]] = (old[3], now)
                self.shown[b[0]] = b
                self.gone.pop(b[0], None)
                if not b[6]:
                    self.lit[b[0]] = now
        keys = {b[0] for b in live}
        for k, b in list(self.shown.items()):
            if k in keys:
                continue
            if k in self.gone:
                if now - self.gone[k] > self.TURN:
                    del self.shown[k], self.gone[k]
                    self.ghosts.pop(k, None)
            elif passed(b[2]):
                self.gone[k] = now
        self.ghosts = {k: g for k, g in self.ghosts.items() if now - g[1] < self.TURN}

    def painted(self):
        """What the scope shows now: every dot as it was when the beam last passed it."""
        return [self.shown[k] for k in sorted(self.shown)] if self.seeded else self._blips()

    def _stats(self, t):
        e = self.e
        if t:
            via = " + ".join(sorted({"Bluetooth" if p.get("path") == "bluetooth" else "network" for p in t.peers.values()})) or "network"
            rows = [("Size", f"{human(t.done_bytes)} of {human(t.total_bytes)}")]
            if t.state == "active":
                left = t.seconds_left()
                waits = next((p.get("note") for p in t.peers.values() if str(p.get("note") or "").startswith("waiting")), None)
                rows += [("Speed", f"{human(t.rate())}/s"),
                         ("Paused", waits) if waits else
                         ("Left", "working it out" if left is None else "almost done" if left < 1 else f"{round(left)} s")]
            else:
                rows += [("Speed", f"avg {human(t.avg_rate())}/s"), ("Took", f"{max(0.1, (t.finished or time.time()) - t.started):.1f} s")]
            return rows + [("Via", via)]
        lc = e.last_copy
        if not lc:
            return [("Last transfer", "none yet")]
        who = ", ".join(e.name_of(p) for p in lc["peers"]) or "nobody"
        d = max(0, time.time() - lc["at"])
        ago = "just now" if d < 60 else f"{int(d // 60)} min ago" if d < 3600 else f"{int(d // 3600)} h ago"
        rows = [("Last transfer", f"{'from' if lc['direction'] == 'received' else 'to'} {who}, {ago}"),
                ("What", describe(lc["kind"], lc["size"], lc))]
        if lc.get("note"):
            rows.append(("Clipboard", lc["note"]))
        if lc.get("secs"):
            rows += [("Took", f"{lc['secs']:.2f} s by " + " + ".join("Bluetooth" if p == "bluetooth" else "network" for p in lc["paths"])),
                     ("Speed", f"{human(lc['rate'])}/s")]
        return rows

    def _text(self, cr, x, y, s, size=11, alpha=1.0, bold=False, right=None):
        cr.select_font_face("Sans", 0, 1 if bold else 0)
        cr.set_font_size(size)
        w = cr.text_extents(s).x_advance
        cr.set_source_rgba(1, 1, 1, alpha)
        cr.move_to(right - w if right is not None else x, y)
        cr.show_text(s)
        return w

    def _tag(self, cr, W, Ht, tags, s, x, y, side, col):
        """December 2026, the pairing screen: a name on a dark tag, so it reads over the sweep: beside the dot, else
        under or over it (only under it when side is 0), inside the radar and off the other names and dots; if nothing is
        free, moved down. tags: the (x, y, width, height) taken so far."""
        cr.select_font_face("Sans", 0, 1)
        cr.set_font_size(13)
        while len(s) > 4 and cr.text_extents(s).x_advance + 16 > W - 8:
            s = s[:-2] + "\u2026"
        w, h = cr.text_extents(s).x_advance + 16, 21
        def at(tx, ty):
            return max(4, min(tx, W - 4 - w)), max(2, min(ty, Ht - 2 - h))

        def hits(tx, ty):
            return [o for o in tags if o[0] < tx + w and tx < o[0] + o[2] and o[1] < ty + h and ty < o[1] + o[3]]
        if side == 0:
            spots = [at(x - w / 2, y)]
        else:
            spots = [at(x + side, y - h / 2)] if x + side + w <= W - 4 else []
            if x - side - w >= 4:
                spots.append(at(x - side - w, y - h / 2))
            spots += [at(sx, sy) for sy in (y + 8, y - 8 - h) for sx in (x - w / 2, x - 14, x + 14 - w)]
        free = [p for p in spots if not hits(*p)]
        if side == 0 and not free:
            return                           # this machine's own name: only where there's room
        tx, ty = free[0] if free else spots[0]
        while not free:
            low = [o for o in hits(tx, ty) if o[1] + o[3] + 2 + h <= Ht]
            if not low:
                break
            ty = max(o[1] + o[3] for o in low) + 2
        tags.append((tx, ty, w, h))
        cr.set_source_rgba(14 / 255, 14 / 255, 18 / 255, 0.88)
        cr.new_sub_path()
        for ax, ay, q in ((tx + w - 5, ty + 5, -1), (tx + w - 5, ty + h - 5, 0), (tx + 5, ty + h - 5, 1), (tx + 5, ty + 5, 2)):
            cr.arc(ax, ay, 5, q * math.pi / 2, (q + 1) * math.pi / 2)
        cr.close_path()
        cr.fill()
        cr.set_source_rgb(*col)
        cr.move_to(tx + 8, ty + 15.5)
        cr.show_text(s)

    def _draw(self, w, cr):
        W, Ht = self.get_allocated_width(), self.get_allocated_height()
        cr.set_source_rgb(32 / 255, 32 / 255, 36 / 255)
        cr.rectangle(0, 0, W, Ht)
        cr.fill()
        t = self._transfer()
        if t:
            cx, cy, R = 52, 56, 34
            cr.set_source_rgba(1, 1, 1, 0.12)
            cr.arc(cx, cy, R, 0, 2 * math.pi)
            cr.fill()
            f = max(0.0, min(1.0, t.fraction))
            if f > 0:
                cr.set_source_rgba(*((0.86, 0.36, 0.36) if t.state in ("failed", "cancelled") else self.BLUE), 0.9)
                cr.move_to(cx, cy)
                cr.arc(cx, cy, R, -math.pi / 2, -math.pi / 2 + f * 2 * math.pi)
                cr.close_path()
                cr.fill()
            pct = f"{round(f * 100)}%"
            cr.select_font_face("Sans", 0, 1)
            cr.set_font_size(13)
            self._text(cr, cx - cr.text_extents(pct).x_advance / 2, cy + 5, pct, 13, bold=True)
            who = ", ".join(sorted(self.e.name_of(p) for p in t.peers)) or "another machine"
            verb = ("Sending to" if t.state == "active" else "Sent to") if t.direction == "send" else \
                ("Pasting from" if t.state == "active" else "Pasted from" if t.state == "done" else "Paste from")
            self._text(cr, 104, 24, f"{verb} {who}", 13, bold=True)
            self._text(cr, 104, 42, describe(t.kind, t.size, t.summary), 11, 0.6)
            y = 62
            for k, v in self._stats(t):
                self._text(cr, 104, y, k, 11, 0.45)
                self._text(cr, 0, y, v, 11, 0.85, right=W - 12)
                y += 17
            return
        shown = self.clip.shown_preview() if self.clip is not None and not self.pairing else None
        if shown is not None:
            self.clip.want_first_picture(shown)
            preview_draw.draw(cr, shown, 6, 14, W - 12, 192, self.e)
            y = 110 + min(96, Ht / 2 - 8) + 22           # the lines under it stay where they are under the radar
            for k_, v in self._stats(None):
                self._text(cr, 16, y, k_, 11, 0.45)
                self._text(cr, 0, y, v, 11, 0.85, right=W - 16)
                y += 17
            return
        cx, cy = W / 2, (Ht / 2 if self.pairing else 110)
        R = Ht / 2 - 10 if self.pairing else min(96, Ht / 2 - 8)
        cr.set_source_rgba(1, 1, 1, 0.13)
        cr.set_line_width(1)
        for k in (0.18, 0.49, 0.80, 1.0):          # where a machine answers in 1, 10 and 100 ms (hold.radius), and the rim
            cr.arc(cx, cy, R * k, 0, 2 * math.pi)
            cr.stroke()
        cr.move_to(cx - R, cy); cr.line_to(cx + R, cy); cr.move_to(cx, cy - R); cr.line_to(cx, cy + R)
        cr.stroke()
        cr.set_source_rgba(1, 1, 1, 0.3)
        for i in range(12):                         # a mark every 30 degrees round the rim
            a = i * math.pi / 6
            cr.move_to(cx + (R - 4) * math.cos(a), cy + (R - 4) * math.sin(a)); cr.line_to(cx + R * math.cos(a), cy + R * math.sin(a))
        cr.stroke()
        if not self.pairing:
            for k, name in ((0.18, "1 ms"), (0.49, "10 ms"), (0.80, "100 ms")):
                self._text(cr, cx + 3, cy - R * k - 2, name, 8, 0.32)
        # phosphor: the beam's wake, one smooth picture turned to follow the beam
        trail = self._trail_surface(R)
        cr.save()
        cr.translate(cx, cy)
        cr.rotate(self.angle)
        cr.scale(0.5, 0.5)
        cr.set_source_surface(trail, -2 * R, -2 * R)
        cr.get_source().set_filter(cairo.FILTER_GOOD)
        cr.paint()
        cr.restore()
        if self.pairing:      # the pairing screen is for reading the names: the wake is turned down behind them
            cr.set_source_rgba(32 / 255, 32 / 255, 36 / 255, 0.47)
            cr.arc(cx, cy, R, 0, 2 * math.pi)
            cr.fill()
        cr.set_source_rgba(0.59, 0.88, 1, 0.95)
        cr.set_line_width(1.5)
        cr.move_to(cx, cy)
        cr.line_to(cx + R * math.cos(self.angle), cy + R * math.sin(self.angle))
        cr.stroke()
        cr.set_source_rgb(1, 1, 1)
        cr.arc(cx, cy, 3.5, 0, 2 * math.pi)
        cr.fill()
        now = time.monotonic()
        tags = []
        if self.pairing:
            # the dots first: no name covers one
            tags = [(cx - 6, cy - 6, 12, 12)] + [(cx + R * b[3] * math.cos(b[2]) - 6, cy + R * b[3] * math.sin(b[2]) - 6, 12, 12)
                                                 for b in self.painted()]
        for mid, name, a, r, col, cap, away in self.painted():
            x, y = cx + R * r * math.cos(a), cy + R * r * math.sin(a)
            age = now - self.lit.get(mid, -99)
            # brightest as the beam crosses it, then fading to a quarter until the next pass
            k = (0.25 if away else max(0.25, 1 - 0.75 * age / self.TURN)) * cap
            if self.pairing:
                k = 0.5 if away else 0.6 if cap < 1 else 1.0         # steady dots
            if mid in self.gone:
                k *= max(0.0, 1 - (now - self.gone[mid]) / self.TURN)
            if mid in self.ghosts:                                    # where it was before: a fading ghost
                gr, gat = self.ghosts[mid]
                cr.set_source_rgba(*col, 0.3 * max(0.0, 1 - (now - gat) / self.TURN))
                cr.arc(cx + R * gr * math.cos(a), cy + R * gr * math.sin(a), 3, 0, 2 * math.pi)
                cr.fill()
            cr.set_source_rgba(*((1, 1, 1) if away else col), k)
            if not away and col == self.BLUE:
                # December 2026: Bluetooth alone is a ring and the network a filled dot, so the difference
                # doesn't rest on colour alone
                cr.set_line_width(1.8)
                cr.arc(x, y, 3.6, 0, 2 * math.pi)
                cr.stroke()
            else:
                cr.arc(x, y, 4.5, 0, 2 * math.pi)
                cr.fill()
            if not away and age < 0.4 and cap == 1.0:
                cr.set_source_rgba(*col, 0.5 * (1 - age / 0.4))
                cr.arc(x, y, 4.5 + age * 22, 0, 2 * math.pi)
                cr.stroke()
            label = f"{name}: away" if away else name
            if self.pairing:
                self._tag(cr, W, Ht, tags, label, x, y, 10, self.AMBER if cap == 1.0 else (0.75, 0.75, 0.77) if away else (1, 1, 1))
                continue
            cr.set_font_size(11)
            lw = cr.text_extents(label).x_advance
            self._text(cr, x + 8 if x + 8 + lw < W - 4 else x - 8 - lw, y + 4, label, 11,
                       (0.4 if away else 0.45 + 0.5 * k) * (0.6 if cap < 1 else 1))
        if self.pairing:
            self._tag(cr, W, Ht, tags, "this machine", cx, cy + 8, 0, (1, 1, 1))
            return
        y = cy + R + 22
        for k_, v in self._stats(None):
            self._text(cr, 16, y, k_, 11, 0.45)
            self._text(cr, 0, y, v, 11, 0.85, right=W - 16)
            y += 17


class HoldWindow:
    """The pairing screen for pairing by holding keys (0.4.21). It reads keys only while it is in front."""

    KEYPAD = {71, 72, 73, 75, 76, 77, 79, 80, 81, 82}      # evdev KP7..KP0: they don't count

    def __init__(self, shell):
        from . import hold as H
        self.shell, self.e, self.H = shell, shell.e, H
        self.tracker = H.Tracker()
        self.win = Gtk.Window(title="Pair")
        self.win.set_default_size(520, 560)
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12, margin=20)
        self.win.add(box)
        steps = Gtk.Label(xalign=0)
        steps.set_line_wrap(True)
        # December 2026: one line and the radar; the number keys are drawn on the phone only.
        steps.set_max_width_chars(52)
        steps.set_markup("<span size='large' weight='bold'>Open Pair on both machines and put them side by side.</span>\n\n"
                         "<span size='large'>With one other machine ready, press Pair on either one. With several, press the "
                         "same number key on both at the same moment, hold a second or two, and let go of both together. "
                         "Then check that both show the same number.</span>")
        box.pack_start(steps, False, False, 0)
        self.radar = Radar(self.e, pairing=True)        # 0.4.21: what's in range: pairing screens and codes bright
        box.pack_start(self.radar, False, False, 0)
        self.ready = Gtk.Label(xalign=0)
        box.pack_start(self.ready, False, False, 0)
        # December 2026 (section 6b): with exactly one other machine ready, Pair goes straight to the number
        self.pair = Gtk.Button(label="Pair")
        self.pair.set_can_focus(False)                  # a key still held must not press it
        self.pair.set_no_show_all(True)
        self.pair.connect("clicked", self._pair_one)
        box.pack_start(self.pair, False, False, 0)
        self.result = Gtk.Label(xalign=0)
        self.result.set_line_wrap(True)
        box.pack_start(self.result, False, False, 0)
        self.result.set_max_width_chars(52)
        # one-key pairing: the 6-digit number, and this person's yes or no. Shown only while it is asked.
        self.respond = None
        self.asking = Gtk.Box(spacing=8)
        for label, ok in (("They match", True), ("They don't", False)):
            b = Gtk.Button(label=label)
            b.set_can_focus(False)                      # a key still held must not press it
            b.connect("clicked", lambda _b, yes=ok: self._answer(yes))
            self.asking.pack_start(b, False, False, 0)
        self.asking.set_no_show_all(True)
        box.pack_start(self.asking, False, False, 0)
        other = Gtk.Label(label="Not side by side? Use a code instead:", xalign=0)
        box.pack_start(other, False, False, 0)
        codes = Gtk.Box(spacing=8)
        for label, fn in (("Show a code", lambda b: shell._add()), ("Type a code...", lambda b: shell._join())):
            b = Gtk.Button(label=label)
            b.connect("clicked", fn)
            codes.pack_start(b, False, False, 0)
        box.pack_start(codes, False, False, 0)
        self.win.connect("key-press-event", self._down)
        self.win.connect("key-release-event", self._up)
        self.win.connect("destroy", lambda *a: (self._answer(False), self.e.close_hold()))
        self.e.open_hold()
        self._listen()
        self.win.show_all()
        GLib.timeout_add(500, self._tick)

    def _listen(self):
        """The other machine's person may press Pair: this page shows the number then, with nothing pressed here."""
        self.e.hold_listen(lambda r, n: GLib.idle_add(self._done, r, n),
                           lambda peer, sas, respond: GLib.idle_add(self._ask, peer, sas, respond))

    def _pair_one(self, *_):
        self.pair.hide()
        self._say("Pairing...")
        self.e.hold_pair_one(lambda r, n: GLib.idle_add(self._done, r, n),
                             lambda peer, sas, respond: GLib.idle_add(self._ask, peer, sas, respond))

    def _tick(self):
        if self.win.get_window() is None:
            return False
        if self.e.hold_idle():                          # left open with nothing pressed
            self.win.destroy()
            return False
        n = len(self.e.hold_ready())
        one = self.e.hold_one() is not None
        self.pair.set_visible(one and self.respond is None)
        t = ("Waiting for the other machine to open its pairing screen..." if n == 0 else
             "1 other machine is ready. Press Pair, here or there." if one else
             "1 other machine is ready." if n == 1 else f"{n} other machines are ready. Only the one you press together with counts.")
        inv = self.e.invite_open()
        if inv:
            code = f"{inv['code'][:4]} {inv['code'][4:]}"
            self.ready.set_markup("<span size='large'>Type this code on the other machine.</span>\n"
                                  f"<span size='x-large' weight='bold'>{code}</span>   ({int(inv['until'] - time.time())} s left)")
        else:
            self.ready.set_markup(f"<span size='large'>{t}</span>")
        return True

    def _down(self, w, ev):
        code = ev.hardware_keycode - 8                                     # X keycodes are evdev numbers + 8
        if code in self.KEYPAD:
            self._say("Use the number keys on the top row, not the keypad.")
        self.tracker.key_down(code, time.monotonic())
        return True

    def _up(self, w, ev):
        got = self.tracker.key_up(ev.hardware_keycode - 8, time.monotonic())
        if got:
            self._say("Pairing...")
            self.e.hold_release(got[0], got[1], lambda r, n: GLib.idle_add(self._done, r, n),
                                lambda peer, sas, respond: GLib.idle_add(self._ask, peer, sas, respond))
        return True

    def _ask(self, peer, sas, respond):
        if self.win.get_window() is None:
            respond(False)
            return False
        self.respond = respond
        self.pair.hide()
        name = GLib.markup_escape_text(peer.get("name") or "the other machine")
        note = self.e.hold_note()
        self.result.set_markup(f"<span size='large'><b>{name}</b> must show this same number now. If it doesn't, press They don't."
                               f"{' ' + GLib.markup_escape_text(note) if note else ''}</span>\n"
                               f"<span size='xx-large' weight='bold'>{sas[:3]} {sas[3:]}</span>")
        for b in self.asking.get_children():
            b.show()
        yes = self.asking.get_children()[0]
        yes.set_sensitive(False)                        # not pressed by habit
        GLib.timeout_add(2000, lambda: yes.set_sensitive(True) or False)
        self.asking.show()
        return False

    def _answer(self, yes):
        respond, self.respond = self.respond, None
        if respond is None:
            return
        self.asking.hide()
        self._say("Waiting for the other machine to confirm..." if yes else "Not paired.")
        respond(yes)

    def _say(self, text):
        self.result.set_markup(f"<span size='large' weight='bold'>{GLib.markup_escape_text(text)}</span>")

    def _done(self, result, note):
        self.respond = None
        self.asking.hide()
        if result == "paired":
            self._say(f"Paired with {note}.")
            GLib.timeout_add(1500, lambda: self.win.destroy() or False)
        else:
            self._say(note)
            if result == "closed":
                GLib.timeout_add(2500, lambda: self.win.destroy() or False)
        self.shell.state_changed()
        return False


RECEIVE_ROOT = os.path.join(os.environ.get("XDG_CACHE_HOME") or os.path.expanduser("~/.cache"), "clipbridge", "received")


_in_use = set()                  # receive folders whose files are still on offer: each is removed by its own timer


def clean_received(older_than):
    """Removes received files kept longer than `older_than` seconds (0 at start: everything from before)."""
    import shutil
    try:
        for e in os.listdir(RECEIVE_ROOT):
            p = os.path.join(RECEIVE_ROOT, e)
            if e.startswith("20") and time.time() - os.path.getmtime(p) >= older_than and p not in _in_use:
                if os.path.lexists(os.path.join(p, "files")):      # a folder of files to be fetched, left by a crash
                    lazyfiles.unmount(os.path.join(p, "files"))
                shutil.rmtree(p, ignore_errors=True)
    except OSError:
        pass


def only_placeholders(t):
    """True for text made only of object placeholders (U+FFFC) and white space."""
    return all(c == "\ufffc" or c.isspace() for c in t)


def files_title(tops, files, size):
    if not tops:
        return f"{files} files, {human(size)}"
    return tops[0] + (f" + {len(tops) - 1} more" if len(tops) > 1 else "") + ", " + human(size)


class Notice:
    """0.4.18: the notice in the top right corner: what arrived, from where, and a live bar for files being fetched."""

    def __init__(self, engine):
        self.e = engine
        self.w = Gtk.Window(type=Gtk.WindowType.POPUP)
        self.w.set_default_size(340, 60)
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=3)
        box.set_border_width(10)
        self.head, self.title, self.detail, self.line = (Gtk.Label(xalign=0) for _ in range(4))
        for l in (self.head, self.title, self.detail, self.line):
            l.set_ellipsize(3)                  # Pango.EllipsizeMode.END
            box.pack_start(l, False, False, 0)
        self.bar = Gtk.ProgressBar()
        box.pack_start(self.bar, False, False, 2)
        self.get = Gtk.Button(label="Get Files")          # only where files can't be fetched by the paste itself
        self.get.connect("clicked", lambda b: self.action and self.action())
        self.get.set_no_show_all(True)
        box.pack_start(self.get, False, False, 2)
        self.action = None
        self.w.add(box)
        self.tr, self.shown, self.ended = None, 0.0, None

    def show(self, frm, title, detail=None, transfer=None, action=None):
        self.action = action
        self.get.set_visible(action is not None)
        mode = "every" if action else self.e.paste_notice()
        if mode == "off" or (mode == "slow" and transfer is None):
            return
        self.frm, self.tr, self.shown, self.ended = frm, transfer, time.time(), None
        self.head.set_markup(f"<b>{GLib.markup_escape_text(('Getting files from ' if transfer else 'Files from ' if action else 'Ready to paste from ') + frm)}</b>")
        self.title.set_text(title)
        self.detail.set_text(detail or "")
        self.detail.set_visible(bool(detail))
        GLib.timeout_add(100, self._step)
        self._step()

    def _step(self):
        t = self.tr
        if t is not None and t.state != "active" and self.ended is None:
            self.ended = time.time()
            if self.e.paste_notice() == "slow" and not self.w.get_visible():
                return False
        elif t is None and self.ended is None:
            self.ended = self.shown
        hold = 20 if self.action else 1.5 if t is None else (2 if t.state == "done" else 5)
        if self.ended and time.time() - self.ended > hold:
            self.w.hide()
            return False
        if self.e.paste_notice() == "slow" and t is not None and t.state == "active" and time.time() - self.shown < 1:
            return True
        self.bar.set_fraction(t.fraction if t else 1.0)
        if t is None:
            self.line.set_visible(False)
        else:
            self.line.set_visible(True)
            if t.state == "active":
                left = t.seconds_left()
                note = next((p.get("note") for p in t.peers.values() if p.get("note")), None)
                self.line.set_text(f"{human(t.done_bytes)} of {human(t.total_bytes)} · {human(t.rate())}/s"
                                   + (f" · about {left:.0f} s left" if left else "") + (f" · {note}" if note else ""))
            else:
                self.line.set_text(f"Done: {human(t.done_bytes)}" if t.state == "done" else "Stopped")
        scr = self.w.get_screen()
        self.w.move(scr.get_width() - 360, 36)
        self.w.show_all()
        self.detail.set_visible(bool(self.detail.get_text()))
        self.line.set_visible(t is not None)
        return True

class Clipboard:
    """GTK clipboard watcher. A password manager's hint marks a copy as secret. Text wins over a picture when
    both are offered."""

    def __init__(self):
        self.cb = Gtk.Clipboard.get(Gdk.SELECTION_CLIPBOARD)
        self.engine = None
        self.count = 0
        self.ignore_until = 0.0
        self.holds_remote = False           # 0.4.20: a copy from another machine is on the clipboard (green paperclip)
        self.look = preview.CopyLook(lambda **k: self.engine and self.engine._log(**k))
        self.lazy = None                    # the offer on the clipboard whose files are fetched by the paste
        self.pending = None                 # an offer waiting for Get Files: (meta, manifest)
        self.cb.connect("owner-change", self._changed)
        clean_received(0)                   # 0.4.14: received files from before a restart are gone
        self.from_name = "another machine"
        self.notice = None                  # 0.4.18: set by the shell; GTK from Python can't see a paste, so the notice
                                            # says when a copy is ready to paste, and shows fetches as they run

    # Dec 28, 2026: what the green copy is, and its preview in the hover
    def shown_preview(self):
        return self.look.shown(self.holds_remote, self.engine.last_copy if self.engine else None, self.engine.name_of if self.engine else None)

    def again(self):
        """The engine: the copy on the clipboard was made again on its machine, so its 2 minutes start afresh."""
        GLib.idle_add(lambda: self.look.again() and False)

    def _landed(self):
        self.holds_remote = True
        self.look.landed()

    def _kept(self, mark, was):
        """What is on the clipboard after a change here: the same copy, put back by a clipboard manager, stays green."""
        self.holds_remote = self.look.kept(mark, was)

    def _theirs(self, n):
        """Something was copied here while a copy was on its way to the clipboard: theirs wins."""
        if n == self.count:
            return False
        lc = self.engine.last_copy if self.engine else None
        if lc and lc["direction"] == "received":
            lc["note"] = "not kept: something was copied here"
        if self.engine:
            self.engine._log(what="note", note="not put on the clipboard: something newer was copied on this machine")
        return True

    def want_first_picture(self, p):
        """The hover is open on files that are sent when pasted: the first picture among them, if it is small, is
        fetched so it can be shown. A paste afterwards uses it again rather than fetching it twice."""
        f = p.files
        if p.here or p.asked or p.image is not None or f is None or f.first_picture is None:
            return
        man = parse_manifest(p.manifest)
        if not man or man[0][f.first_picture][1] >= preview.FIRST_MAX or self.engine.session_for(p.origin, "network") is None:
            return
        p.asked = True

        def go():
            d, _ = self._receive_dir()
            paths, _ = self.engine.fetch_offer(p.meta, p.manifest, d, only=f.first_picture)
            if paths:
                try:
                    with open(os.path.join(d, *man[0][f.first_picture][0].split("/")), "rb") as fh:
                        got = preview_draw.load(fh.read())
                    if got:
                        p.image, p.width, p.height = got
                except OSError:
                    pass
            self._later(d, OFFER_WINDOW)
        threading.Thread(target=go, daemon=True).start()

    def _later(self, d, secs):
        """Removes a receive folder after a while."""
        def go():
            _in_use.discard(d)
            __import__("shutil").rmtree(d, ignore_errors=True)
        _in_use.add(d)
        t = threading.Timer(secs, go)
        t.daemon = True
        t.start()

    def will_write(self, meta, name):
        self.from_name = name or "another machine"

    def _tell(self, title, detail=None, transfer=None, action=None):
        # 0.4.20: the notice says what arrived as it lands, and shows a fetch while it runs
        if self.notice:
            GLib.idle_add(lambda: (self.notice.show(self.from_name, title, detail, transfer, **({"action": action} if action else {})), False)[1])

    def _text_title(self, kind, text):
        detail = None
        if self.engine and self.engine.show_content:
            line = next((l.strip() for l in text.splitlines() if l.strip()), "")
            detail = (line[:79] + "\u2026") if len(line) > 80 else (line or None)
        return f"{kind}, {len(text):,} {'character' if len(text) == 1 else 'characters'}", detail

    def _changed(self, *a):
        if time.time() < self.ignore_until:
            return                      # our own write
        self.count += 1
        n = self.count
        was, self.pending = self.holds_remote, None
        look = self.look.wants(was)     # compare it with the copy that was green (below); green meanwhile
        if not look:
            self._kept(None, False)
        secret = self.cb.wait_is_target_available(Gdk.Atom.intern("x-kde-passwordManagerHint", False))

        if secret:
            self._kept(None, False)

        def got_text(cb, text):
            # December 2026: text copied here is shown in the hover too, once it was sent (never a secret)
            self.look.made(preview.CopyPreview("", text=preview.TextFacts(text)) if text is not None and not secret and not only_placeholders(text) else None)
            if look and not secret and text is not None and not (only_placeholders(text) and self.cb.wait_is_image_available()):
                self._kept(preview.text_mark(text), was)
            elif look and text is None and not self.cb.wait_is_image_available():
                self._kept(None, False)
            # 0.4.13: text that is only object placeholders (U+FFFC) or white space, copied with a picture, means
            # the picture was copied: send the picture
            if text is not None and not secret and only_placeholders(text) and self.cb.wait_is_image_available():
                self.cb.request_image(got_image)
                return
            if text is not None and not secret:
                # 0.4.15: the copy's formatting goes along when it has any
                html = rtf = None
                try:
                    for target, kind in (("text/html", "html"), ("text/rtf", "rtf"), ("application/rtf", "rtf")):
                        a = Gdk.Atom.intern(target, False)
                        if self.cb.wait_is_target_available(a):
                            sel = self.cb.wait_for_contents(a)
                            d = bytes(sel.get_data()) if sel is not None else b""
                            if d[:2] in (b"\xff\xfe", b"\xfe\xff"):
                                d = d.decode("utf-16").encode("utf-8")
                            if d and kind == "html":
                                html = html or d
                            elif d:
                                rtf = rtf or d
                except Exception:
                    html = rtf = None
                threading.Thread(target=self.engine.clipboard_rich, args=(text, html, rtf, False, "this machine", n),
                                 daemon=True).start()
            elif text is not None or secret:
                threading.Thread(target=self.engine.clipboard_changed, args=(text, bool(secret), "this machine", n),
                                 daemon=True).start()
            elif self.cb.wait_is_image_available():
                self.cb.request_image(got_image)

        def got_image(cb, pixbuf):
            if look:
                small = preview_draw.shrink(pixbuf) if pixbuf is not None else None
                self._kept(preview_draw.mark(*small) if small else None, was)
            if pixbuf is None:
                return
            ok, data = pixbuf.save_to_bufferv("png", [], [])
            if ok:
                threading.Thread(target=self.engine.clipboard_image, daemon=True,
                                 args=(bytes(data), "image/png", pixbuf.get_width(), pixbuf.get_height(), "this machine", n)).start()
        def got_uris(cb, uris):
            # 0.4.14: files copied in the file manager
            paths = [GLib.filename_from_uri(u)[0] for u in (uris or []) if u.startswith("file://")]
            if not paths:
                return self.cb.request_text(got_text)
            if look:
                self._kept(preview.names_mark(os.path.basename(p) for p in paths), was)
            if self.holds_remote and self.lazy and any(p.startswith(self.lazy.mount + "/") for p in paths):
                return                  # the files another machine offers, put back by a clipboard manager: not a new copy
            threading.Thread(target=self.engine.clipboard_paths, args=(paths, "this machine", n), daemon=True).start()

        if self.engine:
            if not secret and self.cb.wait_is_uris_available():
                self.cb.request_uris(got_uris)
            else:
                self.cb.request_text(got_text)

    def write_text(self, text, kind="Text", keep=False):
        """`keep`: the paths of received files, when nothing here can put files on the clipboard: the preview stays theirs."""
        self._tell(*self._text_title(kind, text))
        n, who = self.count, self.from_name

        def go():
            if not keep:
                self.look.coming(preview.text_mark(text), preview.CopyPreview(who, text=preview.TextFacts(text)))
            if self._theirs(n):
                return False
            self.ignore_until = time.time() + 0.5
            self._drop_lazy()
            self._landed()
            self.cb.set_text(text, -1)
            self.cb.store()
            return False
        GLib.idle_add(go)

    def write_rich(self, text, html, rtf):
        """0.4.15: formatted text. This Linux app pastes it as plain text (it still sends formatting it copies)."""
        self.write_text(text, "Formatted text")

    def _receive_dir(self):
        keep = self.engine.keep_seconds() if self.engine else 120
        clean_received(keep)
        d = os.path.join(RECEIVE_ROOT, time.strftime("%Y-%m-%d %H.%M.%S"))
        n = 2
        while os.path.exists(d):
            d = os.path.join(RECEIVE_ROOT, time.strftime("%Y-%m-%d %H.%M.%S") + f" {n}"); n += 1
        os.makedirs(d, exist_ok=True)
        return d, keep

    def _drop_lazy(self):
        """Something else goes on the clipboard: files offered for pasting are given up, unless they are being fetched
        (a new copy doesn't stop a transfer that has started)."""
        self.pending = None
        z, self.lazy = self.lazy, None
        if z and z.state == "waiting":
            threading.Thread(target=self._end_lazy, args=(z,), daemon=True).start()

    def _end_lazy(self, z):
        z.close()
        _in_use.discard(z.folder)
        __import__("shutil").rmtree(z.folder, ignore_errors=True)

    def _put_files(self, paths, d, keep):
        """Puts received files on the clipboard as files (text/uri-list through wl-copy or xclip, which the file
        manager pastes), or as their paths when neither is installed. They are removed when the keep time runs out."""
        _in_use.add(d)
        threading.Timer(keep, lambda: (_in_use.discard(d), __import__("shutil").rmtree(d, ignore_errors=True),
                                       self.engine and self.engine._log(what="files removed",
                                                                         note=f"received files no longer kept (after {keep:.0f} s)"))).start()
        if not paths:
            return
        self._drop_lazy()
        self._uris(paths, keep)

    def _uris(self, paths, keep):
        """Files on the clipboard, for `keep` seconds."""
        uris = "\r\n".join(GLib.filename_to_uri(p, None) for p in paths) + "\r\n"
        self.ignore_until = time.time() + 1.0
        self._landed()
        self.wgen = gen = getattr(self, "wgen", 0) + 1

        def over():
            if self.wgen == gen and self.holds_remote:
                self.holds_remote = False
                self.look.gone("the received files are no longer kept")
        threading.Timer(keep, over).start()
        for cmd in (["wl-copy", "--type", "text/uri-list"], ["xclip", "-selection", "clipboard", "-t", "text/uri-list"]):
            try:
                subprocess.run(cmd, input=uris.encode(), timeout=3, check=True,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                return
            except Exception:
                continue
        self.write_text("\n".join(paths), keep=True)

    def write_files(self, bundle):
        """Received files and folders: kept ready under their exact names (a .zip for any the disk refuses) and put
        on the clipboard as files."""
        u = unpack_bundle(bundle)
        if not u:
            return
        d, keep = self._receive_dir()
        tops, zipped = place_bundle(d, *u)
        self._tell(files_title([os.path.basename(t) for t in tops], len(u[0]), sum(len(x) for _, x, _ in u[0])))
        if zipped and self.engine:
            self.engine._log(what="note", note="kept in a .zip (the disk refused the name): " +
                             "; ".join(f"{o} -> {os.path.basename(z)}" for o, z in zipped))
        p = preview.CopyPreview(self.from_name, files=preview.FileFacts([(n, len(x), m) for n, x, m in u[0]], u[1]))
        if p.files.first_picture is not None:
            got = preview_draw.load(u[0][p.files.first_picture][1])
            if got:
                p.image, p.width, p.height = got
        self.look.coming(preview.names_mark(os.path.basename(t) for t in tops), p)
        self._put_files(tops, d, keep)

    def write_offer(self, meta, manifest):
        """Files another machine sends when pasted. Dec 28, 2026: they go on the clipboard as files that exist in name
        only (lazyfiles.py), and the paste fetches them. Where that isn't possible, nothing is fetched by itself: the
        notice and ClipBridge's window offer Get Files."""
        man = parse_manifest(manifest)
        if not man:
            return
        who, n = self.from_name, self.count
        tops = top_level(*man)
        title = files_title(tops, len(man[0]), sum(z for _, z, _ in man[0]))
        p = preview.CopyPreview(who, files=preview.FileFacts(*man))
        p.here, p.origin, p.meta, p.manifest = False, str(meta.get("origin")), meta, manifest
        self.look.coming(preview.names_mark(tops), p)

        def go():
            if self._theirs(n):
                return
            z = None
            if lazyfiles.available() and lazyfiles.fits(*man):
                d, _ = self._receive_dir()
                _in_use.add(d)
                try:
                    z = lazyfiles.LazyOffer(self.engine, meta, manifest, man[0], man[1], d,
                                            started=lambda tr: self._tell(title, None, tr), ended=lambda ok, why: self._lazy_ended(z, p, ok, why))
                except Exception as ex:
                    self.engine._log(what="note", note=f"files can't be fetched by the paste here ({ex}): Get Files instead")
                    self._later(d, 0)
            self._drop_lazy()
            if z is None:
                self.pending = (meta, manifest, title, p)
                p.on_paste = False
                self.holds_remote = False
                self.look.landed()
                self._tell(title, None, None, self.get_files)
                return
            self.lazy = z
            self._uris(z.paths(tops), OFFER_WINDOW)
            self._tell(title)
            self._watch_lazy(z)
        threading.Thread(target=go, daemon=True).start()

    def _lazy_ended(self, z, p, ok, why):
        if ok:
            p.here = True

    def _watch_lazy(self, z):
        """Ends an offer 15 minutes after nobody pasted it, or 15 minutes after its fetch ended."""
        def look():
            while z.state == "fetching" or time.time() - z.last < OFFER_WINDOW:
                time.sleep(5)
                if not z.fs.alive:
                    break
            if self.lazy is z:
                self.lazy = None
                if self.holds_remote:
                    self.holds_remote = False
                    self.look.gone("the offered files are over")
            self._end_lazy(z)
        threading.Thread(target=look, daemon=True).start()

    def get_files(self):
        """Get Files was pressed: fetches the offered files, then puts them on the clipboard."""
        if not self.pending:
            return
        (meta, manifest, title, p), self.pending = self.pending, None

        def go():
            d, _ = self._receive_dir()
            _in_use.add(d)
            paths, why = self.engine.fetch_offer(meta, manifest, d, started=lambda tr: self._tell(title, None, tr))
            if paths:
                p.here = p.on_paste = True
                self.look.coming(preview.names_mark(os.path.basename(x) for x in paths), p)
            # kept 15 minutes either way: a part that arrived is used again if the same files are copied again
            self._put_files(paths or [], d, OFFER_WINDOW)
        threading.Thread(target=go, daemon=True).start()

    def write_image(self, data, mime):
        fmt = {"image/png": "PNG", "image/jpeg": "JPEG", "image/gif": "GIF"}.get(mime, "Picture")
        self._tell(f"{fmt}, {human(len(data))}")
        n, who = self.count, self.from_name

        def go():
            try:
                p, m = preview_draw.picture(data, who)
                self.look.coming(m, p)
                if self._theirs(n):
                    return False
                loader = GdkPixbuf.PixbufLoader()
                loader.write(data)
                loader.close()
                self.ignore_until = time.time() + 0.5
                self._drop_lazy()
                self._landed()
                self.cb.set_image(loader.get_pixbuf())
                self.cb.store()
            except Exception as ex:
                self.engine._log(what="failed", note=f"could not put the picture on the clipboard: {ex}")
            return False
        GLib.idle_add(go)


class Shell:
    has_pause = True        # the standalone app; BoostBar's embedded shell sets it off, and has its own About and updates
    newer = None            # a newer version of the standalone app, when there is one

    def __init__(self, store, config_dir, transports):
        self.cache = os.path.join(config_dir, "icons")
        os.makedirs(self.cache, exist_ok=True)
        self.clip = Clipboard()
        self.e = Engine(store, self.clip, self, log_path=os.path.join(config_dir, "log.jsonl"))
        self.clip.engine = self.e
        self.clip.notice = Notice(self.e)
        self.lan, self.ble = transports(self.e)
        self._dirty = True
        self._last_icon = None
        self._looking = clipart.Looking()       # December 2026: the words for a copy that didn't go across
        self._build_window()
        self._build_tray()
        GLib.timeout_add(100, self._tick)

    # ---- engine callbacks (any thread) -------------------------------------------------------------------
    def state_changed(self): self._dirty = True
    def transfer(self, t): self._dirty = True
    def removed_from_group(self): GLib.idle_add(self._info, "This machine was removed from the group.")

    def log(self, line):
        GLib.idle_add(self._append_log, line)

    def join_request(self, peer, sas, respond):
        def ask():
            d = Gtk.MessageDialog(transient_for=self.win, modal=True, message_type=Gtk.MessageType.QUESTION,
                                  buttons=Gtk.ButtonsType.NONE,
                                  text=f"{peer['name']} wants to join")
            d.format_secondary_text(f"Check that it shows the same number:\n\n{sas[:3]} {sas[3:]}")
            d.add_buttons("Don't allow", Gtk.ResponseType.NO, "Approve", Gtk.ResponseType.YES)
            self.win.present()
            ok = d.run() == Gtk.ResponseType.YES
            d.destroy()
            respond(ok)
            return False
        GLib.idle_add(ask)

    # ---- window ------------------------------------------------------------------------------------------
    def _build_window(self):
        """0.4.21: the radar, then every setting in titled cards (everyday first, troubleshooting last): the same
        layout as the Mac and Windows settings windows and ClipBridge's tab in BoostBar."""
        w = self.win = Gtk.Window(title="ClipBridge")
        w.set_default_size(520, 760)
        w.connect("delete-event", lambda *a: w.hide() or True)
        sw = Gtk.ScrolledWindow()
        w.add(sw)
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8, margin=16)
        sw.add(box)
        self.radar = Radar(self.e)
        self.radar.clip = self.clip
        box.pack_start(self.radar, False, False, 0)
        self.get = Gtk.Button(label="Get Files")          # shown while files wait that a paste can't fetch here
        self.get.set_no_show_all(True)
        self.get.connect("clicked", lambda b: self.clip.get_files())
        box.pack_start(self.get, False, False, 0)
        # December 2026 (section 9b): a copy older than 2 minutes that another machine still holds. Nothing is
        # fetched, and the clipboard doesn't change, until Get is pressed.
        self.older_row = Gtk.Box(spacing=8)
        self.older_row.set_no_show_all(True)
        self.older_text = Gtk.Label(xalign=0)
        self.older_get = Gtk.Button(label="Get")
        self.older_get.connect("clicked", self._get_older)
        self.older_row.pack_start(self.older_text, True, True, 0)
        self.older_row.pack_start(self.older_get, False, False, 0)
        box.pack_start(self.older_row, False, False, 0)
        self._older_said = ("", 0.0)                    # what Get answered, shown for 5 seconds

        def card(title, *items):
            f = Gtk.Frame()
            lab = Gtk.Label()
            lab.set_markup(f"<b>{title}</b>")
            f.set_label_widget(lab)
            inner = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6, margin=10)
            for it in items:
                inner.pack_start(it, False, False, 0)
            f.add(inner)
            box.pack_start(f, False, False, 4)

        def row(*items):
            r = Gtk.Box(spacing=8)
            for it in items:
                r.pack_start(it, False, False, 0)
            return r

        def check(label, on, fn):
            c = Gtk.CheckButton(label=label)
            c.set_active(bool(on))
            c.connect("toggled", lambda b: fn(b.get_active()))
            return c

        def pick(label, items, current, fn):
            c = Gtk.ComboBoxText()
            for key, text in items:
                c.append(str(key), text)
            c.set_active_id(str(current))
            c.connect("changed", lambda x: x.get_active_id() and fn(x.get_active_id()))
            return row(Gtk.Label(label=label), c), c

        def button(label, fn):
            b = Gtk.Button(label=label)
            b.connect("clicked", fn)
            return b

        def note(text):
            l = Gtk.Label(label=text, xalign=0)
            l.set_line_wrap(True)
            l.get_style_context().add_class("dim-label")
            return l

        e = self.e
        self.status = Gtk.Label(xalign=0)
        self.status.set_line_wrap(True)
        # December 2026: Pair is the one thing to find here: first, big, in the theme's highlight colour. BoostBar's own
        # Enable ClipBridge is the on/off there, so only the standalone app has Pause.
        pair = button("Pair", self._hold)
        pair.get_style_context().add_class("suggested-action")
        pair.set_size_request(140, 38)
        self.pause = check("Pause ClipBridge", e.store.get("paused"), lambda on: (e.store.set("paused", on), self.state_changed()))
        card("Status", row(pair), note("Put the other machine next to this one and press Pair on both."), self.status,
             *([self.pause] if self.has_pause else []), row(button("Speed test...", self._speed_test)))
        if self.has_pause:
            card("ClipBridge " + about.version(),
                 note("Free. If you like it, buy Mac an energy drink to keep the boost coming."),
                 row(button("About ClipBridge", self._about), button("Check for updates...", self._check_updates)))
            threading.Thread(target=self._watch_updates, daemon=True).start()
        self.machines = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=4)
        self._machines_key = None
        card("Machines", self.machines)
        keep, _ = pick("Keep copies for", ((120, "2 minutes (like Apple's own sync)"), (300, "5 minutes"), (900, "15 minutes")),
                       e.keep_seconds(), lambda v: e.store.set("keep_time", int(v)))
        notice, _ = pick("Notice", (("every", "Every copy and paste"), ("slow", "Only transfers over 1 second"), ("off", "Off")),
                         e.paste_notice(), lambda v: e.store.set("paste_notice", v))
        card("Copying", check("Send formatting with text", not e.plain_only(), lambda on: e.store.set("plain_only", not on)),
             keep, notice, note("A copy from another machine turns the paperclip green while it's ready to paste, "
                                "and for 2 minutes the panel above shows it."))
        card("Big files", check("No size limit for files sent when pasted", e.unlimited_files(),
                                     lambda on: e.store.set("unlimited_files", on)),
             note("Small copies travel as soon as you copy: text, a picture up to 32 MB, files up to 8 MB. Bigger "
                  "pictures and files wait until they're pasted on another machine."
                  + ("" if lazyfiles.available() else " To fetch such files by pasting them here, install fuse3; without it, "
                     "ClipBridge offers Get Files.")))
        route, _ = pick("Send by", (("auto", "Fastest connection"), ("network", "Network only"), ("bluetooth", "Bluetooth only")),
                        e.route_mode(), lambda v: (e.store.set("route_mode", v), self.state_changed()))
        self.reach = check("Reachable from other networks", e.reachable_enabled(),
                           lambda on: (e.set_reachable(on), self.state_changed()))
        self.reach.set_tooltip_text("Asks your router to forward a port to this machine, so members on other networks "
                                    "can connect straight to it. Only group members can use the connection.")
        card("Connection", route, self.reach)
        level, _ = pick("Show in the tray", [(i + 1, t) for i, t in enumerate(LEVELS)], int(e.store.get("display_level", 2)),
                        lambda v: (e.store.set("display_level", int(v)), self.state_changed()))
        card("Tray", level)
        trace = button("Bluetooth trace for 5 minutes", lambda b: (
            e.trace_toggle(), b.set_label("Stop the Bluetooth trace" if e.tracing() else "Bluetooth trace for 5 minutes")))
        logsw = Gtk.ScrolledWindow()
        logsw.set_size_request(-1, 180)
        self.logview = Gtk.TextView(editable=False, monospace=True)
        logsw.add(self.logview)
        exp = Gtk.Expander(label="Log")
        exp.add(logsw)
        card("Troubleshooting", row(button("Export log...", self._export), trace),
             check("Show content in the log", e.show_content, lambda on: setattr(e, "show_content", on)),
             check("Watch only (log copies, send nothing)", e.watch_only, lambda on: setattr(e, "watch_only", on)), exp)
        sw.show_all()

    def _refresh_machines(self):
        e = self.e
        kinds = e.link_kinds()
        key = (tuple(kinds), bool(e.group))
        if key == self._machines_key:
            return
        self._machines_key = key
        for c in self.machines.get_children():
            self.machines.remove(c)
        if not kinds:
            l = Gtk.Label(label="No machines yet. Press Pair above." if not e.group
                          else "No other machines in the group yet.", xalign=0)
            self.machines.pack_start(l, False, False, 0)
        for mid, name, ble, net in kinds:
            how = "not linked" if not (ble or net) else "linked by " + " and ".join(
                x for x, on in (("network", net), ("Bluetooth", ble)) if on)
            r = Gtk.Box(spacing=8)
            lab = Gtk.Label(label=f"{name}: {how}", xalign=0)
            lab.set_ellipsize(3)
            r.pack_start(lab, True, True, 0)
            b = Gtk.Button(label="Remove...")
            b.connect("clicked", lambda _b, m=mid: self._remove(m))
            r.pack_start(b, False, False, 0)
            self.machines.pack_start(r, False, False, 0)
        if e.group:
            b = Gtk.Button(label="Leave group...")
            b.connect("clicked", self._leave)
            self.machines.pack_start(b, False, False, 0)
        self.machines.show_all()

    def _remove(self, mid):
        d = Gtk.MessageDialog(transient_for=self.win, modal=True, message_type=Gtk.MessageType.QUESTION,
                              buttons=Gtk.ButtonsType.OK_CANCEL, text=f"Remove {self.e.name_of(mid)} from the group?")
        d.format_secondary_text("It will be refused by every other machine from now on.")
        ok = d.run() == Gtk.ResponseType.OK
        d.destroy()
        if ok:
            threading.Thread(target=self.e.remove_member, args=(mid,), daemon=True).start()

    def _build_tray(self):
        self.ind = None
        if AppIndicator is None:
            self.win.present()
            return
        self.ind = AppIndicator.Indicator.new("clipbridge-beta", icon_file(self.cache, "alone"),
                                              AppIndicator.IndicatorCategory.APPLICATION_STATUS)
        self.ind.set_status(AppIndicator.IndicatorStatus.ACTIVE)
        m = Gtk.Menu()
        for label, fn in (("ClipBridge settings...", lambda *a: self.win.present()),
                          ("Pair...", lambda *a: self._hold()),
                          ("Pause / resume", lambda *a: self.pause.set_active(not self.pause.get_active())),
                          ("About ClipBridge", self._about),
                          ("Check for updates...", self._check_updates),
                          ("Quit", lambda *a: Gtk.main_quit())):
            it = Gtk.MenuItem(label=label)
            it.connect("activate", fn)
            m.append(it)
        m.show_all()
        self.newer_item = Gtk.MenuItem()                 # shown once a newer version is out
        self.newer_item.connect("activate", lambda *a: self._open(about.download_url(self.newer)))
        m.insert(self.newer_item, 0)
        self.ind.set_menu(m)

    # ---- refresh -----------------------------------------------------------------------------------------
    def _tick(self):
        tr = self.e.active_transfer()
        green = (bool(self.clip and self.clip.holds_remote), bool(self.e.not_delivered()), bool(self._looking.text))
        if green != getattr(self, "_green", None):
            self._green = green
            self._dirty = True
        if tr or self._dirty:
            self._dirty = False
            self._refresh(tr)
        return True

    def _recent(self):
        """The transfer to show: the active one, or one that ended within the last second."""
        tr = self.e.active_transfer()
        if tr:
            return tr
        done = [t for t in self.e.transfers.values() if t.finished and time.time() - t.finished < 1.0
                and (t.finished - t.started) > 0.3]
        return max(done, key=lambda t: t.finished) if done else None

    def _refresh(self, tr):
        e = self.e
        st = e.status()
        level = int(e.store.get("display_level", 2))
        show = self._recent()
        if show and (time.time() - show.started) < 0.3 and show.state == "active":
            show = None                      # the bar only appears for transfers longer than a third of a second
        if self.ind:
            if level == 1 or st == "off":
                self.ind.set_status(AppIndicator.IndicatorStatus.PASSIVE)
            else:
                self.ind.set_status(AppIndicator.IndicatorStatus.ACTIVE)
                state = {"ready": "ready", "alone": "alone", "paused": "paused"}[st]
                green = bool(self.clip and self.clip.holds_remote)
                bang = bool(e.not_delivered())           # December 2026: the last copy didn't go across
                icon = (icon_file(self.cache, state, int(show.fraction * 10), show.direction, green, bang) if show
                        else icon_file(self.cache, state, green=green, bang=bang))
                if icon != self._last_icon:
                    self._last_icon = icon
                    self.ind.set_icon_full(icon, "ClipBridge")
                left = show.seconds_left() if show and show.state == "active" else None
                self.ind.set_label(f"{int(left)}s" if (level >= 3 and left is not None) else "", "")
            if level == 4 and tr and (time.time() - tr.started) > 0.3 and not self.win.get_visible():
                self._auto_opened = True
                self.win.show()
            elif getattr(self, "_auto_opened", False) and not tr and not show:
                self._auto_opened = False
                self.win.hide()
        head = {"off": "On, no machines yet. Press Pair to add one.",
                "paused": "Paused: copies stay on this machine.", "alone": "On. No other machine is reachable right now.",
                "ready": clipart.linked_text(e.link_kinds()) + "."}[st]
        if self.win.get_visible():
            # December 2026: when the last copy didn't go across, the first line says why and what to do; the "!"
            # goes once the window has shown it
            said = self._looking.words(e, human, time.time())
            if said:
                head = said + "\n" + head
        inv = e.invite_open()
        if inv:
            head += f"\nInvite code: {inv['code'][:4]} {inv['code'][4:]}   ({int(inv['until'] - time.time())} s left)"
        if e.reachable_enabled():
            head += f"\nReachable from other networks: {e.reach_status()[1]}"
        if self.ble is not None and not getattr(self.ble, "ok", False):
            head += f"\n{self.ble.note}"
        self.status.set_text(head)
        self.get.set_visible(bool(self.clip and self.clip.pending))
        self._refresh_older()
        self._refresh_machines()

    def _refresh_older(self):
        offer = self.e.older_offer()
        said, at = self._older_said
        answer = said if time.time() - at < 5.0 else ""
        self.older_text.set_text(answer or clipart.older_text(offer))
        self.older_get.set_visible(bool(offer) and not answer)
        self.older_text.show()
        self.older_row.set_visible(bool(offer) or bool(answer))

    def _get_older(self, *_):
        def work():
            said = self.e.get_older()
            self._older_said = (said, time.time())
            self._dirty = True
            GLib.timeout_add(5200, lambda: setattr(self, "_dirty", True) and False)
        threading.Thread(target=work, daemon=True).start()

    def _draw_chart(self, area, ctx):
        tr = self.e.active_transfer()
        w, h = area.get_allocated_width(), area.get_allocated_height()
        ctx.set_source_rgb(0.1, 0.1, 0.12)
        ctx.paint()
        if not tr or len(tr.samples) < 2:
            return
        pts, prev = [], tr.samples[0]
        for s in tr.samples[1:]:
            if s[0] - prev[0] >= 0.25:
                pts.append((s[0], (s[1] - prev[1]) / (s[0] - prev[0])))
                prev = s
        if not pts:
            return
        top = max(r for _, r in pts) or 1
        span = max(pts[-1][0], 1.0)
        ctx.set_source_rgb(0.25, 0.75, 1.0)
        ctx.set_line_width(2)
        for i, (t, r) in enumerate(pts):
            x, y = t / span * (w - 8) + 4, h - 6 - r / top * (h - 24)
            ctx.line_to(x, y) if i else ctx.move_to(x, y)
        ctx.stroke()
        ctx.set_source_rgb(0.8, 0.8, 0.8)
        ctx.move_to(6, 14)
        ctx.show_text(f"peak {human(top)}/s")

    def _append_log(self, line):
        buf = self.logview.get_buffer()
        keys = ("what", "src", "kind", "peer_name", "size", "sha", "ctr", "clip_counter", "secs", "rate", "to", "note", "content")
        text = line["time"][11:] + "  " + "  ".join(f"{k}={line[k]}" for k in keys if k in line)
        buf.insert(buf.get_end_iter(), text + "\n")
        if buf.get_line_count() > 400:
            buf.delete(buf.get_start_iter(), buf.get_iter_at_line(100))
        return False

    # ---- actions -----------------------------------------------------------------------------------------
    def _info(self, text):
        d = Gtk.MessageDialog(transient_for=self.win, modal=True, message_type=Gtk.MessageType.INFO,
                              buttons=Gtk.ButtonsType.OK, text=text)
        d.run()
        d.destroy()
        return False

    # the standalone app's About and updates (about.py)
    def _open(self, url):
        Gtk.show_uri_on_window(self.win, url, Gdk.CURRENT_TIME)

    def _about(self, *a):
        self._open(about.about_url())

    def _watch_updates(self):
        while True:
            try:
                GLib.idle_add(self._found, about.newer())
            except Exception:
                pass                                     # no network now: tomorrow will do
            time.sleep(86400)

    def _found(self, v):
        self.newer = v
        it = getattr(self, "newer_item", None)
        if it is not None:
            it.set_label(f"ClipBridge {v} is available...")
            it.set_visible(bool(v))
        return False

    def _check_updates(self, *a):
        def run():
            try:
                v = about.newer()
            except Exception:
                GLib.idle_add(self._info, "GitHub could not be reached. Try again later.")
                return
            GLib.idle_add(self._found, v)
            if v:
                GLib.idle_add(self._open, about.download_url(v))
            else:
                GLib.idle_add(self._info, f"ClipBridge {about.version()} is the newest version.")
        threading.Thread(target=run, daemon=True).start()

    def _hold(self, *a):
        HoldWindow(self).win.present()

    def _add(self, *a):
        self.e.start_invite()
        self.win.present()

    def _leave(self, *a):
        self.e.leave_group()

    def _join(self, *a):
        d = Gtk.Dialog(title="Join a group", transient_for=self.win, modal=True)
        d.add_buttons("Cancel", Gtk.ResponseType.CANCEL, "Join", Gtk.ResponseType.OK)
        code = Gtk.Entry(placeholder_text="Invite code from the other machine")
        addr = Gtk.Entry(placeholder_text="Optional: its IP address")
        for x in (code, addr):
            d.get_content_area().pack_start(x, False, False, 6)
        d.show_all()
        ok = d.run() == Gtk.ResponseType.OK
        c, ip = code.get_text(), addr.get_text().strip()
        d.destroy()
        if not ok or len(C.normalize_code(c)) != 8:
            return
        number = {}

        def show_sas(sas, peer):
            number["d"] = True
            GLib.idle_add(self.status.set_text, f"Joining {peer['name']}. Check the number on that machine: {sas[:3]} {sas[3:]}\nWaiting for Approve there.")

        def run():
            if ip:
                pipe = self.lan.find_invite(C.invite_key(c), 5, address=(ip, 47866))
                res = "not found" if pipe is None else ("ok" if self.e.join_with_pipe(pipe, C.invite_key(c), show_sas) else "failed")
            else:
                res = self.e.join(c, show_sas)
            msg = {"ok": "Joined.", "failed": "Joining did not complete (declined, timed out, or the numbers did not match).",
                   "not found": "No machine with that code was found. If both machines are on the same network, "
                                "this network may block machines from talking to each other."}[res]
            GLib.idle_add(self._info, msg)
            self.state_changed()
        threading.Thread(target=run, daemon=True).start()

    def _speed_test(self, *a):
        SpeedWindow(self).win.present()

    def _export(self, *a):
        path = os.path.expanduser(f"~/clipbridge-log-{self.e.me['name'].replace(' ', '_')}-{time.strftime('%Y%m%d-%H%M%S')}.jsonl")
        with open(path, "w") as f:
            for line in self.e.log_lines:
                f.write(json.dumps(line) + "\n")
        self._info(f"Saved {path}")


def rate_text(v):
    if not v:
        return "-"
    return f"{v / 1048576:.2f} MB/s" if v >= 1048576 else f"{v / 1024:.1f} KB/s"


class SpeedWindow:
    """Live speed test: choose a machine, test the network or Bluetooth link, watch it run."""

    def __init__(self, shell):
        self.sh, self.e = shell, shell.e
        self.running = False
        self.stop = False
        w = self.win = Gtk.Window(title="ClipBridge Speed Test", transient_for=shell.win)
        w.set_default_size(520, 360)
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6, margin=12)
        w.add(box)
        row = Gtk.Box(spacing=6)
        box.pack_start(row, False, False, 0)
        row.pack_start(Gtk.Label(label="Machine"), False, False, 0)
        self.who = Gtk.ComboBoxText()
        for m in self.e.members():
            self.who.append(m["id"], m["name"])
        self.who.set_active(0)
        self.who.connect("changed", lambda *_: self._links())
        row.pack_start(self.who, True, True, 0)
        row = Gtk.Box(spacing=6)
        box.pack_start(row, False, False, 0)
        self.net = Gtk.Button(label="Test network (10 MB)")
        self.net.connect("clicked", lambda *_: self._start("network"))
        self.ble = Gtk.Button(label="Test Bluetooth (256 KB)")
        self.ble.connect("clicked", lambda *_: self._start("bluetooth"))
        self.both = Gtk.Button(label="Test both roles")
        self.both.set_tooltip_text("Bluetooth test with the current side connecting, then with the other side connecting")
        self.both.connect("clicked", lambda *_: self._both())
        self.halt = Gtk.Button(label="Stop")
        self.halt.connect("clicked", lambda *_: setattr(self, "stop", True))
        for x in (self.net, self.ble, self.both, self.halt):
            row.pack_start(x, False, False, 0)
        row = Gtk.Box(spacing=6)
        box.pack_start(row, False, False, 0)
        row.pack_start(Gtk.Label(label="Bluetooth role (testing)"), False, False, 0)
        self.role = Gtk.ComboBoxText()
        for k, v in (("auto", "Automatic"), ("me", "This machine connects"), ("other", "The other machine connects")):
            self.role.append(k, v)
        self.role.set_active_id(self.e.ble_role_setting())
        self.role.connect("changed", lambda c: threading.Thread(
            target=self.e.set_ble_role_setting, args=(c.get_active_id(),), daemon=True).start())
        row.pack_start(self.role, False, False, 0)
        self.links = Gtk.Label(xalign=0)
        self.status = Gtk.Label(xalign=0)
        self.bar = Gtk.ProgressBar()
        self.live = Gtk.Label(xalign=0)
        self.live.set_markup("<big> </big>")
        for x in (self.links, self.status, self.bar, self.live):
            box.pack_start(x, False, False, 0)
        sw = Gtk.ScrolledWindow()
        self.results = Gtk.TextView(editable=False)
        sw.add(self.results)
        box.pack_start(sw, True, True, 0)
        box.show_all()
        self._links()
        GLib.timeout_add(500, self._tick)

    def _mid(self):
        return self.who.get_active_id()

    def _links(self):
        mid = self._mid()
        if not mid:
            self.links.set_text("No other machine in the group yet.")
            self.net.set_sensitive(False)
            self.ble.set_sensitive(False)
            self.both.set_sensitive(False)
            return
        net, ble = self.e.has_session(mid, "network"), self.e.has_session(mid, "bluetooth")
        self.links.set_text(f"Network: {'connected' if net else 'not connected'}     "
                            f"Bluetooth: {'connected' if ble else 'not connected'}     "
                            f"Copies go by: {(self.e.route(mid) or 'nothing').capitalize()}")
        self.net.set_sensitive(net and not self.running)
        self.ble.set_sensitive(ble and not self.running)
        self.both.set_sensitive(ble and not self.running)
        self.halt.set_sensitive(self.running)

    def _tick(self):
        if not self.win.get_visible():
            return False
        if not self.running:
            self._links()
        return True

    def _both(self):
        mid = self._mid()
        if not mid or self.running:
            return
        self.running, self.stop = True, False
        self._links()

        def progress(phase, done, total, rate, elapsed, note):
            GLib.idle_add(lambda: (self.status.set_text(f"Bluetooth: {phase} {done // 1024} of {total // 1024} KB"
                                                        + (f"  ({note})" if note else "")),
                                   self.bar.set_fraction(done / total if total else 0),
                                   self.live.set_markup(f"<big><b>{rate_text(rate)}</b></big>"), False)[-1])

        def run():
            out = self.e.speed_test_both_roles(mid, progress, lambda: self.stop)
            name = self.e.name_of(mid)
            lines = [f"{time.strftime('%H:%M:%S')}  Bluetooth, both roles:"]
            for who, r in out:
                lines.append(f"    {who}: " + (f"ping {r['ping_ms']:.0f} ms, to {name} {rate_text(r.get('up'))}, "
                                                f"from {name} {rate_text(r.get('down'))}" if r and r.get("ping_ms")
                                                else (self.e.last_speed_note or "not tested")))

            def done():
                buf = self.results.get_buffer()
                buf.insert(buf.get_end_iter(), "\n".join(lines) + "\n")
                self.status.set_text("Stopped." if self.stop else "Done.")
                self.running = False
                self._links()
                return False
            GLib.idle_add(done)
        threading.Thread(target=run, daemon=True).start()

    def _start(self, kind):
        mid = self._mid()
        if not mid or self.running:
            return
        self.running, self.stop = True, False
        self._links()
        name = self.e.name_of(mid)
        words = {"ping": "Round trip", "up": "Sending", "down": "Receiving"}

        def progress(phase, done, total, rate, elapsed, note):
            def show():
                if phase == "ping":
                    self.status.set_text(f"{kind.capitalize()} to {name}: {note}")
                    self.bar.set_fraction(0)
                    return False
                self.status.set_text(f"{kind.capitalize()} to {name}: {words[phase]} {done / 1048576:.2f} of "
                                     f"{total / 1048576:.2f} MB, {elapsed:.1f} s" + (f"  ({note})" if note else ""))
                self.bar.set_fraction(done / total if total else 0)
                self.live.set_markup(f"<big><b>{words[phase]} {rate_text(rate)}</b></big>")
                return False
            GLib.idle_add(show)

        def run():
            r = self.e.speed_test(mid, kind, progress, lambda: self.stop)
            if r is None:
                line = f"{kind.capitalize()} to {name}: " + (self.e.last_speed_note or f"not connected by {kind}.")
            else:
                sz = lambda d: f"{r.get(d + '_size', 0) / 1048576:g} MB" if r.get(d + '_size', 0) >= 1048576 else f"{r.get(d + '_size', 0) // 1024} KB"
                line = (f"{time.strftime('%H:%M:%S')}  {kind.capitalize()} to {name}: "
                        f"ping {r['ping_ms']:.0f} ms, " if r["ping_ms"] else f"{time.strftime('%H:%M:%S')}  {kind.capitalize()} to {name}: ping failed, ")
                line += f"sending {rate_text(r.get('up'))} ({sz('up')}), receiving {rate_text(r.get('down'))} ({sz('down')})"
                if r["fallback"]:
                    line += ". Slow link: tested with the smaller size."
                if kind == "bluetooth" and r.get("up"):
                    line += f" A 4 MB copy would take about {4 * 1048576 / r['up']:.0f} s."

            def done():
                buf = self.results.get_buffer()
                buf.insert(buf.get_end_iter(), line + "\n")
                self.status.set_text("Stopped." if self.stop else "Done.")
                self.running = False
                self._links()
                return False
            GLib.idle_add(done)
        threading.Thread(target=run, daemon=True).start()
