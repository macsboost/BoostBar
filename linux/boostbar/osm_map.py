"""The base map under the hover's radar: OpenStreetMap data from OpenFreeMap's free vector tiles (OpenMapTiles
schema), drawn here in a dark style: land and water, country and state lines, the main roads and a few city names.
No key, no account; tiles are cached on disk and fetched only while the weather hover wants the radar.
Credit: "© OpenMapTiles © OpenStreetMap". The same drawing as the Mac's OSMMap.swift and Windows' OsmMap.cs."""
import gzip
import math
import os
import struct
import time
import urllib.request

CREDIT = '© OpenMapTiles © OpenStreetMap'
TILEJSON = 'https://tiles.openfreemap.org/planet'
UA = 'BoostBar-Linux (github.com/macsboost/BoostBar)'
CACHE = os.path.join(os.environ.get('XDG_CACHE_HOME') or os.path.expanduser('~/.cache'), 'boostbar', 'osm')
WANTED = {'water', 'waterway', 'transportation', 'boundary', 'place'}


# ---- projection (web mercator, 256-pixel tiles)

def world(lat, lon, z):
    n = 256 * 2 ** z
    la = math.radians(max(-85.05112878, min(85.05112878, lat)))
    return (lon + 180) / 360 * n, (1 - math.log(math.tan(la) + 1 / math.cos(la)) / math.pi) / 2 * n


def zoom(width_m, px, lat):
    """The fractional zoom at which width_m metres of ground spans px pixels."""
    return math.log(156543.03392 * math.cos(math.radians(lat)) * px / max(width_m, 1), 2)


# ---- vector tiles (protobuf)

def _varint(d, i):
    v = s = 0
    while i < len(d):
        b = d[i]
        i += 1
        v |= (b & 0x7f) << s
        if b < 0x80:
            return v, i
        s += 7
    raise ValueError('truncated')


def _fields(d, i=0, end=None):
    """(field, wire, value) for each field in d[i:end]; length-delimited values are (start, end) pairs."""
    end = len(d) if end is None else end
    while i < end:
        k, i = _varint(d, i)
        f, w = k >> 3, k & 7
        if w == 0:
            v, i = _varint(d, i)
        elif w == 1:
            v, i = d[i:i + 8], i + 8
        elif w == 2:
            n, i = _varint(d, i)
            v, i = (i, i + n), i + n
        elif w == 5:
            v, i = d[i:i + 4], i + 4
        else:
            raise ValueError('wire type')
        yield f, w, v


def _packed(d, r):
    out, i = [], r[0]
    while i < r[1]:
        v, i = _varint(d, i)
        out.append(v)
    return out


def _zz(v):
    return (v >> 1) ^ -(v & 1)


def _value(d, r):
    out = ''
    for f, w, v in _fields(d, *r):
        if f == 1 and w == 2:
            out = d[v[0]:v[1]].decode('utf-8', 'replace')
        elif f == 2 and w == 5:
            out = struct.unpack('<f', v)[0]
        elif f == 3 and w == 1:
            out = struct.unpack('<d', v)[0]
        elif f in (4, 5) and w == 0:
            out = v
        elif f == 6 and w == 0:
            out = _zz(v)
        elif f == 7 and w == 0:
            out = bool(v)
    return out


def decode(d):
    """A vector tile -> {layer name: (extent, [(type, tags, rings)])}; only the layers the map draws are unpacked."""
    layers = {}
    for f, w, v in _fields(d):
        if f != 3 or w != 2:
            continue
        name, extent, keys, values, feats = '', 4096, [], [], []
        for lf, lw, lv in _fields(d, *v):
            if lf == 1 and lw == 2:
                name = d[lv[0]:lv[1]].decode('utf-8', 'replace')
            elif lf == 2 and lw == 2:
                feats.append(lv)
            elif lf == 3 and lw == 2:
                keys.append(d[lv[0]:lv[1]].decode('utf-8', 'replace'))
            elif lf == 4 and lw == 2:
                values.append(_value(d, lv))
            elif lf == 5 and lw == 0:
                extent = lv
        out = []
        if name in WANTED:
            for fr in feats:
                typ, tags, geom = 0, [], []
                for ff, fw, fv in _fields(d, *fr):
                    if ff == 2 and fw == 2:
                        tags = _packed(d, fv)
                    elif ff == 3 and fw == 0:
                        typ = fv
                    elif ff == 4 and fw == 2:
                        geom = _packed(d, fv)
                t = {}
                for a in range(0, len(tags) - 1, 2):
                    if tags[a] < len(keys) and tags[a + 1] < len(values):
                        t[keys[tags[a]]] = values[tags[a + 1]]
                rings, ring, x, y, g = [], None, 0, 0, 0
                while g < len(geom):        # MoveTo(1), LineTo(2), ClosePath(7), zigzag deltas
                    cmd, count = geom[g] & 7, geom[g] >> 3
                    g += 1
                    if cmd in (1, 2):
                        for _ in range(count):
                            if g + 1 >= len(geom):
                                break
                            x += _zz(geom[g])
                            y += _zz(geom[g + 1])
                            g += 2
                            if cmd == 1:
                                if ring:
                                    rings.append(ring)
                                ring = [(x, y)]
                                if typ == 1:
                                    rings.append(ring)
                                    ring = None
                            elif ring is not None:
                                ring.append((x, y))
                    elif cmd != 7:
                        break
                if ring:
                    rings.append(ring)
                out.append((typ, t, rings))
        layers[name] = (extent, out)
    return layers


def _int(t, k):
    v = t.get(k)
    try:
        return int(v)
    except (TypeError, ValueError):
        return None


# ---- tiles (OpenFreeMap), cached on disk

_template = [None, 0.0]


def _get(url, timeout=10):
    with urllib.request.urlopen(urllib.request.Request(url, headers={'User-Agent': UA}), timeout=timeout) as r:
        d = r.read()
    return gzip.decompress(d) if d[:2] == b'\x1f\x8b' else d


def template():
    """The versioned tile address from the TileJSON (looked up once a day; the last one is remembered on disk)."""
    import json
    if _template[0] and time.time() - _template[1] < 86400:
        return _template[0]
    saved = os.path.join(CACHE, 'template.txt')
    try:
        t = json.loads(_get(TILEJSON).decode('utf-8'))['tiles'][0]
        _template[:] = [t, time.time()]
        os.makedirs(CACHE, exist_ok=True)
        with open(saved, 'w') as f:
            f.write(t)
        return t
    except Exception:
        if not _template[0]:
            try:
                with open(saved) as f:
                    _template[0] = f.read().strip() or None
            except OSError:
                pass
        return _template[0]


def tile(z, x, y, tpl):
    """One tile: from the cache if under a day old, else downloaded (a copy up to 30 days old is used offline)."""
    path = os.path.join(CACHE, str(z), str(x), '%d.pbf' % y)
    stale = None
    try:
        age = time.time() - os.path.getmtime(path)
        with open(path, 'rb') as f:
            data = f.read()
        if age < 86400:
            return data
        if age < 30 * 86400:
            stale = data
    except OSError:
        pass
    try:
        data = _get(tpl.replace('{z}', str(z)).replace('{x}', str(x)).replace('{y}', str(y)))
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, 'wb') as f:
            f.write(data)
        return data
    except Exception:
        return stale


# ---- drawing

def render(lat, lon, width_m, size, scale=2):
    """The map as a cairo surface of size x size points (scale pixels a point) centred on the place, or None if no
    tiles could be had."""
    import cairo
    tpl = template()
    if not tpl:
        return None
    zf = zoom(width_m, size, lat)
    zt = max(0, min(14, int(math.floor(zf))))
    cx, cy = world(lat, lon, zf)
    left, top, k, n = cx - size / 2.0, cy - size / 2.0, 2 ** (zf - zt), 2 ** zt
    placed = []
    for ty in range(max(0, int(math.floor(top / k / 256))), min(n - 1, int(math.floor((top + size) / k / 256))) + 1):
        for tx in range(int(math.floor(left / k / 256)), int(math.floor((left + size) / k / 256)) + 1):
            data = tile(zt, tx % n, ty, tpl)
            if data:
                try:
                    placed.append((tx * 256 * k - left, ty * 256 * k - top, decode(data)))
                except Exception:
                    pass
    if not placed:
        return None
    surf = cairo.ImageSurface(cairo.FORMAT_ARGB32, int(size * scale), int(size * scale))
    cr = cairo.Context(surf)
    cr.scale(scale, scale)
    cr.set_source_rgb(0.118, 0.133, 0.153)
    cr.paint()
    cr.set_line_join(cairo.LINE_JOIN_ROUND)
    cr.set_line_cap(cairo.LINE_CAP_ROUND)

    def each(layer):
        for ox, oy, layers in placed:
            ext, feats = layers.get(layer, (4096, []))
            s = 256 * k / ext
            for typ, t, rings in feats:
                yield typ, t, rings, ox, oy, s

    def path(rings, ox, oy, s, closed):
        for ring in rings:
            if len(ring) < 2:
                continue
            cr.move_to(ox + ring[0][0] * s, oy + ring[0][1] * s)
            for px, py in ring[1:]:
                cr.line_to(ox + px * s, oy + py * s)
            if closed:
                cr.close_path()

    water = (0.059, 0.137, 0.2)
    cr.set_source_rgb(*water)
    cr.set_fill_rule(cairo.FILL_RULE_EVEN_ODD)
    for typ, t, rings, ox, oy, s in each('water'):
        if typ == 3:
            path(rings, ox, oy, s, True)
            cr.fill()
    if zt >= 8:
        cr.set_line_width(1)
        for typ, t, rings, ox, oy, s in each('waterway'):
            if t.get('class') == 'river':
                path(rings, ox, oy, s, False)
                cr.stroke()
    for cls, w, col, min_z in (('primary', 0.6, (0.33, 0.35, 0.38), 8), ('trunk', 0.9, (0.55, 0.46, 0.31), 5),
                               ('motorway', 1.2, (0.72, 0.54, 0.29), 4)):
        if zt < min_z:
            continue
        cr.set_source_rgb(*col)
        cr.set_line_width(w)
        for typ, t, rings, ox, oy, s in each('transportation'):
            if typ == 2 and t.get('class') == cls and t.get('brunnel') != 'tunnel':
                path(rings, ox, oy, s, False)
                cr.stroke()
    cr.set_source_rgb(0.42, 0.45, 0.49)
    cr.set_line_width(0.7)
    cr.set_dash([3, 2])
    for typ, t, rings, ox, oy, s in each('boundary'):
        a = _int(t, 'admin_level')
        if a is not None and 3 <= a <= 4 and _int(t, 'maritime') != 1:
            path(rings, ox, oy, s, False)
            cr.stroke()
    cr.set_dash([])
    cr.set_source_rgb(0.62, 0.65, 0.69)
    cr.set_line_width(1.1)
    for typ, t, rings, ox, oy, s in each('boundary'):
        if _int(t, 'admin_level') == 2 and _int(t, 'maritime') != 1:
            path(rings, ox, oy, s, False)
            cr.stroke()

    # city names: the most important first, none overlapping, none on top of the "you are here" dot
    classes = ['city', 'town', 'village'] if zt >= 9 else ['city', 'town']
    names = []
    for typ, t, rings, ox, oy, s in each('place'):
        name = t.get('name:latin') or t.get('name:en') or t.get('name')
        if typ != 1 or t.get('class') not in classes or not name or not rings:
            continue
        px, py = rings[0][0]
        names.append((classes.index(t['class']) * 100 + (_int(t, 'rank') or 50), name, ox + px * s, oy + py * s))
    names.sort(key=lambda a: a[0])
    cr.select_font_face('Sans', cairo.FONT_SLANT_NORMAL, cairo.FONT_WEIGHT_BOLD)
    cr.set_font_size(9)
    taken = [(size / 2 - 10, size / 2 - 10, size / 2 + 10, size / 2 + 10)]
    shown = 0
    for _, name, px, py in names:
        if shown >= 8:
            break
        ext = cr.text_extents(name)
        r = (px + 3, py - 6, px + 3 + ext.x_advance, py + 5)
        if r[0] < 2 or r[2] > size - 2 or r[1] < 16 or r[3] > size - 18:      # clear of the credit and the captions
            continue
        if any(not (r[2] < a[0] - 4 or r[0] > a[2] + 4 or r[3] < a[1] - 2 or r[1] > a[3] + 2) for a in taken):
            continue
        taken.append(r)
        shown += 1
        cr.set_source_rgba(1, 1, 1, 0.55)
        cr.arc(px, py, 1.3, 0, 2 * math.pi)
        cr.fill()
        cr.move_to(px + 3, py + 3)
        cr.text_path(name)
        cr.set_source_rgba(0, 0, 0, 0.85)
        cr.set_line_width(2)
        cr.stroke_preserve()
        cr.set_source_rgba(1, 1, 1, 0.75)
        cr.fill()
    return surf
