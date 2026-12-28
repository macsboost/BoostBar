"""Draws a copy's preview (preview.py) with cairo and Pango, in the radar's place."""
import math

import gi
gi.require_version("Gtk", "3.0")
gi.require_version("PangoCairo", "1.0")
from gi.repository import Gdk, GdkPixbuf, Gio, GLib, Gtk, Pango, PangoCairo  # noqa: E402

from . import preview as P  # noqa: E402

SIDE = 760                       # pixels kept of a picture's longer side: sharp at 200%
_icons = {}


def load(data):
    """(small upright pixbuf, width, height) of picture data, or None. Never enlarged."""
    try:
        loader = GdkPixbuf.PixbufLoader()
        loader.write(data)
        loader.close()
        return shrink(loader.get_pixbuf())
    except GLib.Error:
        return None


def shrink(pb):
    if pb is None:
        return None
    pb = pb.apply_embedded_orientation() or pb
    w, h = pb.get_width(), pb.get_height()
    f = min(1.0, SIDE / max(w, h))
    small = pb if f == 1 else pb.scale_simple(max(1, round(w * f)), max(1, round(h * f)), GdkPixbuf.InterpType.BILINEAR)
    return small, w, h


def mark(small, w, h):
    """The picture as 16 by 16 greys, for preview.picture_mark."""
    t = small.scale_simple(16, 16, GdkPixbuf.InterpType.BILINEAR)
    px, step, n, a = t.get_pixels(), t.get_rowstride(), t.get_n_channels(), t.get_has_alpha()
    out = bytearray()
    for y in range(16):
        for x in range(16):
            i = y * step + x * n
            g = (px[i] * 3 + px[i + 1] * 6 + px[i + 2]) // 10
            out.append(g * px[i + 3] // 255 if a else g)
    return P.picture_mark(w, h, out)


def picture(data, who):
    """(CopyPreview, its mark) for picture data; (None, None) if it can't be read."""
    got = load(data)
    if not got:
        return None, None
    return P.CopyPreview(who, image=got[0], width=got[1], height=got[2]), mark(*got)


def _round(cr, x, y, w, h, r):
    cr.new_sub_path()
    for ax, ay, q in ((x + w - r, y + r, -1), (x + w - r, y + h - r, 0), (x + r, y + h - r, 1), (x + r, y + r, 2)):
        cr.arc(ax, ay, r, q * math.pi / 2, (q + 1) * math.pi / 2)
    cr.close_path()


def _put(cr, s, x, y, w, h, size, alpha=1.0, bold=False, wrap=False, middle=False, right=False):
    """Text in a box, cut with an ellipsis. Returns its natural size."""
    lay = PangoCairo.create_layout(cr)
    f = Pango.FontDescription("Sans")
    f.set_absolute_size(size * Pango.SCALE)
    f.set_weight(Pango.Weight.SEMIBOLD if bold else Pango.Weight.NORMAL)
    lay.set_font_description(f)
    lay.set_text(s, -1)
    lay.set_width(int(w * Pango.SCALE))
    if wrap:
        lay.set_wrap(Pango.WrapMode.WORD_CHAR)
        lay.set_height(int(h * Pango.SCALE))
    lay.set_ellipsize(Pango.EllipsizeMode.MIDDLE if middle else Pango.EllipsizeMode.END)
    if right:
        lay.set_alignment(Pango.Alignment.RIGHT)
    cr.save()
    cr.rectangle(x, y, w, h)
    cr.clip()
    cr.set_source_rgba(1, 1, 1, alpha)
    cr.move_to(x, y)
    PangoCairo.show_layout(cr, lay)
    cr.restore()
    return lay


def _width(cr, s, size):
    lay = PangoCairo.create_layout(cr)
    f = Pango.FontDescription("Sans")
    f.set_absolute_size(size * Pango.SCALE)
    lay.set_font_description(f)
    lay.set_text(s, -1)
    return lay.get_pixel_size()[0]


def _icon(cr, name, folder, x, y, size):
    key = ("/" if folder else P.ending(name), size)
    if key not in _icons:
        pb = None
        try:
            gicon = Gio.ThemedIcon.new("folder") if folder else Gio.content_type_get_icon(Gio.content_type_guess(name, None)[0])
            info = Gtk.IconTheme.get_default().lookup_by_gicon(gicon, size * 2, Gtk.IconLookupFlags.FORCE_SIZE)
            pb = info.load_icon() if info else None
        except Exception:
            pb = None
        _icons[key] = pb
    pb = _icons[key]
    cr.save()
    if pb is not None:
        cr.translate(x, y)
        cr.scale(size / pb.get_width(), size / pb.get_height())
        Gdk.cairo_set_source_pixbuf(cr, pb, 0, 0)
        cr.paint()
    else:                                    # no icon theme: a plain sheet
        cr.set_source_rgba(1, 1, 1, 0.35)
        _round(cr, x + size * 0.15, y, size * 0.7, size, 1.5)
        cr.fill()
    cr.restore()


def draw(cr, p, x, y, w, h, engine=None):
    cr.save()
    _round(cr, x, y, w, h, 6)
    cr.set_source_rgba(1, 1, 1, 0.06)
    cr.fill_preserve()
    cr.clip()
    if p.image is not None:
        _picture(cr, p, x, y, w, h)
    elif p.text is not None:
        _text(cr, p.text, x, y, w, h)
    elif p.files is not None:
        _files(cr, p.files, x, y, w, h, p.status(engine))
    taken = _tag(cr, p.tag, x, y, w, h, 200, True)
    if p.picture_tag:
        _tag(cr, p.picture_tag, x, y, w, h, w - taken - 32, False)
    cr.restore()


def _picture(cr, p, x, y, w, h):
    """Whole and centred: shrunk to fit, never enlarged; one smaller than the box gets a thin border."""
    f = min(1.0, w / p.width, h / p.height)
    pw, ph = max(1, round(p.width * f)), max(1, round(p.height * f))
    px, py = round(x + (w - pw) / 2), round(y + (h - ph) / 2)
    cr.save()
    cr.translate(px, py)
    cr.scale(pw / p.image.get_width(), ph / p.image.get_height())
    Gdk.cairo_set_source_pixbuf(cr, p.image, 0, 0)
    cr.paint()
    cr.restore()
    if pw < w - 2 and ph < h - 2:
        cr.set_source_rgba(1, 1, 1, 0.45)
        cr.set_line_width(1)
        cr.rectangle(px - 0.5, py - 0.5, pw + 1, ph + 1)
        cr.stroke()


def _text(cr, t, x, y, w, h):
    tx, tw = x + 14, w - 28
    if t.site:
        _put(cr, t.site, tx, y + 42, tw, 32, 22, 0.95, bold=True, middle=True)
        _put(cr, t.rest, tx, y + 78, tw, 62, 12, 0.6, wrap=True)
        return
    if t.lines <= 2 and t.chars <= 70:
        _put(cr, t.head, tx, y + 28, tw, 110, 20, 0.95, bold=True, wrap=True)
        return
    _put(cr, t.head, tx, y + 9, tw, 147, 12, 0.9, wrap=True)       # more than fits ends in an ellipsis
    _put(cr, t.count, tx, y + h - 23, 170, 16, 11, 0.5)


def _files(cr, f, x, y, w, h, status):
    tx, tw = x + 14, w - 28
    if len(f.rows) == 1 and not f.more:
        name, _, folder = f.rows[0]
        _icon(cr, name, folder, tx, y + 34, 56)
        _put(cr, name, tx + 70, y + 33, tw - 70, 21, 14, 0.95, bold=True, middle=True)
        _put(cr, f.line, tx + 70, y + 56, tw - 70, 52, 12, 0.65, wrap=True)
    else:
        _put(cr, f.title, tx, y + 10, tw, 20, 13, 0.95, bold=True)
        ry = y + 34
        for name, size, folder in f.rows:
            _icon(cr, name, folder, tx, ry, 15)
            _put(cr, name, tx + 22, ry - 1, tw - 100, 17, 12, 0.85, middle=True)
            _put(cr, P.size_text(size), tx + tw - 76, ry - 1, 76, 17, 12, 0.55, right=True)
            ry += 18
        if f.more:
            _put(cr, f"and {f.more:,} more", tx + 22, ry - 1, tw - 22, 17, 12, 0.55)
    _put(cr, status, tx, y + h - 45, tw, 17, 11, 0.8, bold=True)


def _tag(cr, s, x, y, w, h, most, right):
    """A small label in the bottom corner."""
    tw = min(_width(cr, s, 10.5) + 1, most)
    bx, by = (x + w - 6 - tw - 14) if right else x + 6, y + h - 24
    cr.set_source_rgba(14 / 255, 14 / 255, 18 / 255, 0.82)
    _round(cr, bx, by, tw + 14, 18, 5)
    cr.fill()
    _put(cr, s, bx + 7, by + 2, tw, 15, 10.5, 0.92, middle=True)
    return tw + 14


# ---- checks in the build --------------------------------------------------------------------------------------

def samples():
    def made(w, h, clear=False):
        pb = GdkPixbuf.Pixbuf.new(GdkPixbuf.Colorspace.RGB, True, 8, w, h)
        pb.fill(0x00000000 if clear else 0xE8935AFF)
        pb.new_subpixbuf(w // 2, h // 5, max(1, w // 4), max(1, h // 4)).fill(0xFFF2BEFF)
        return pb

    def pic(w, h, clear=False):
        return P.CopyPreview("Office PC", image=made(w, h, clear), width=w, height=h)

    def files(l, d=(), here=True, on_paste=True):
        p = P.CopyPreview("Mac's MacBook Air", files=P.FileFacts(l, list(d)))
        p.here, p.on_paste = here, on_paste
        return p

    def text(s):
        return P.CopyPreview("Office PC", text=P.TextFacts(s))
    six = files([(f"IMG_{i}.JPG", 900000, 0) for i in range(6)] + [("notes.txt", 900, 0), ("plan.pdf", 90000, 0)])
    six.image, six.width, six.height = made(1200, 900), 1200, 900
    parts = [(f"Part {i}.step", i * 9000000, 0) for i in range(1, 18)] + [("Photos/a.jpg", 4000000, 0)]
    return {"wide": pic(1600, 700), "upright": pic(900, 1200), "tiny": pic(32, 32), "clear": pic(200, 120, True), "images": six,
            "words": text("Gate code 4417#"),
            "text": text("\n".join(f"Line {i}: the pump runs at 2,400 rpm with the bypass shut, so check it again when warm." for i in range(1, 19))),
            "arabic": text("مرحبا بالعالم، هذا نص منسوخ من جهاز آخر 🚤 ويظهر من اليمين إلى اليسار في المعاينة كما هو مكتوب."),
            "link": text("https://www.macsboost.com/products/boost-gauge?variant=42#reviews"),
            "file": files([("Intercooler drawing revision 7 with every dimension marked for the shop.pdf", 3355443, 1766800000000)]),
            "many": files(parts, ["Photos"], here=False), "getfiles": files(parts, ["Photos"], here=False, on_paste=False),
            "folder": files([(f"Race day/p{i}.jpg", 3000000, 0) for i in range(142)] + [("Race day/v1.mov", 900000000, 0), ("Race day/r.pdf", 9000, 0)],
                            ["Race day"], here=False)}


def snapshot(folder):
    import os
    import cairo
    for name, p in samples().items():
        surf = cairo.ImageSurface(cairo.FORMAT_RGB24, 576, 309)
        cr = cairo.Context(surf)
        cr.scale(1.5, 1.5)
        cr.set_source_rgb(32 / 255, 32 / 255, 36 / 255)
        cr.paint()
        draw(cr, p, 8, 8, 368, 190)
        surf.write_to_png(os.path.join(folder, f"preview_{name}.png"))
