"""The radar picture in the weather's hover: the last hour of rain around the typed place, as a short loop.

Rain comes from RainViewer (worldwide; its free tiles stop at zoom 7 and ask for credit, which the picture
carries). State lines come from the Iowa Environmental Mesonet, so they show in the US only; elsewhere the rain is
drawn on a plain background. Nothing is fetched until the hover first opens, and then at most every ten minutes."""
import io
import json
import math
import threading
import time
import urllib.request

ZOOM = 6                 # about 300 miles (500 km) across at US latitudes
SIZE = 256               # the picture, in pixels
FRAMES = 6
UA = 'BoostBar-Linux (github.com/macsboost/BoostBar)'
BORDERS = 'https://mesonet.agron.iastate.edu/c/tile.py/1.0.0/usstates/%d/%d/%d.png'


def tiles_for(lat, lon, zoom=ZOOM, size=SIZE):
    """The map tiles that cover a size x size picture centred on the place: [(tile x, tile y, draw at x, draw at y)].
    Web Mercator, 256-pixel tiles."""
    world = 256 * 2 ** zoom
    px = (lon + 180.0) / 360.0 * world
    py = (1 - math.asinh(math.tan(math.radians(max(-85.0, min(85.0, lat))))) / math.pi) / 2 * world
    left, top = px - size / 2.0, py - size / 2.0
    out = []
    n = 2 ** zoom
    for ty in range(int(math.floor(top / 256)), int(math.floor((top + size - 1) / 256)) + 1):
        for tx in range(int(math.floor(left / 256)), int(math.floor((left + size - 1) / 256)) + 1):
            if 0 <= ty < n:
                out.append((tx % n, ty, tx * 256 - left, ty * 256 - top))
    return out


def frame_list(maps, count=FRAMES):
    """RainViewer's weather-maps.json -> [(address of the frame's tiles, minutes old)], oldest first."""
    host = maps.get('host')
    past = [f for f in (maps.get('radar') or {}).get('past') or [] if f.get('path') and f.get('time')]
    if not host or not past:
        return []
    newest = past[-1]['time']
    return [(host + f['path'], int(round((newest - f['time']) / 60.0))) for f in past[-count:]]


def _get(url, timeout=10):
    with urllib.request.urlopen(urllib.request.Request(url, headers={'User-Agent': UA}), timeout=timeout) as r:
        return r.read()


class Radar:
    def __init__(self, on_change=None):
        self.on_change = on_change
        self.frames = []          # [(cairo surface, minutes old)]
        self.borders = None
        self.where = None
        self.fetched = 0.0
        self.busy = False
        self.problem = ''

    def want(self, lat, lon):
        """Called when the hover shows: fetch if there's nothing yet, the place moved, or it's ten minutes old."""
        where = (round(lat, 2), round(lon, 2))
        if self.busy or (where == self.where and time.time() - self.fetched < 600):
            return
        self.busy = True
        if where != self.where:
            self.frames, self.borders = [], None
        threading.Thread(target=self._work, args=(lat, lon, where), daemon=True).start()

    def _compose(self, lat, lon, url_of):
        import cairo
        surf = cairo.ImageSurface(cairo.FORMAT_ARGB32, SIZE, SIZE)
        cr = cairo.Context(surf)
        got = 0
        for tx, ty, dx, dy in tiles_for(lat, lon):
            try:
                tile = cairo.ImageSurface.create_from_png(io.BytesIO(_get(url_of(tx, ty))))
            except Exception:
                continue
            cr.set_source_surface(tile, dx, dy)
            cr.paint()
            got += 1
        return surf if got else None

    def _work(self, lat, lon, where):
        try:
            maps = json.loads(_get('https://api.rainviewer.com/public/weather-maps.json').decode('utf-8'))
            frames = []
            for base, age in frame_list(maps):
                s = self._compose(lat, lon, lambda x, y, b=base: '%s/256/%d/%d/%d/2/1_1.png' % (b, ZOOM, x, y))
                if s is not None:
                    frames.append((s, age))
            borders = self.borders or self._compose(lat, lon, lambda x, y: BORDERS % (ZOOM, x, y))
            self.frames, self.borders, self.where = frames, borders, where
            self.problem = '' if frames else 'No radar for this place right now.'
        except Exception as e:
            self.problem = "The radar couldn't be reached (%s)." % e.__class__.__name__
        self.fetched = time.time()
        self.busy = False
        if self.on_change:
            self.on_change()

    def draw(self, cr, x, y, size, index):
        """Frame `index` (it wraps) at x, y, scaled to size x size, with the place marked and the credit."""
        from .render import rounded, text
        cr.save()
        rounded(cr, x, y, size, size, 6)
        cr.clip()
        cr.set_source_rgb(0.30, 0.35, 0.40)     # light enough for the state lines (drawn in black) to show
        cr.paint()
        k = size / float(SIZE)
        cr.translate(x, y)
        cr.scale(k, k)
        age = None
        if self.frames:
            surf, age = self.frames[index % len(self.frames)]
            cr.set_source_surface(surf, 0, 0)
            cr.paint_with_alpha(0.85)
        if self.borders is not None:            # over the rain, so the coast and state lines stay readable
            cr.set_source_surface(self.borders, 0, 0)
            cr.paint()
        cr.arc(SIZE / 2, SIZE / 2, 3.5, 0, 2 * math.pi)
        cr.set_source_rgb(1, 1, 1)
        cr.fill_preserve()
        cr.set_source_rgb(0, 0, 0)
        cr.set_line_width(1)
        cr.stroke()
        cr.restore()
        msg = 'Loading the radar…' if self.busy and not self.frames else (self.problem if not self.frames else
              ('Now' if not age else '%d min ago' % age))
        text(cr, msg, x + 6, y + 13, 9, color=(1, 1, 1, 0.9), bold=True)
        text(cr, 'Radar: RainViewer', x, y + size - 5, 7.5, color=(1, 1, 1, 0.6), w=size - 6, align='right')
