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
AROUND = 40075017.0      # the equator, in metres

# How much ground the picture spans, side to side, as on the Mac and Windows. 'auto' is the regional view, closing in
# as rain gets nearer: 260 miles, 100 with rain in the forecast, 50 when it's raining.
SPANS = [('auto', "Automatic: 260 miles, 100 with rain in the forecast, 50 when it's raining"),
         ('wide', '500 miles across (800 km)'), ('regional', '260 miles across (420 km)'),
         ('local', '100 miles across (160 km)'), ('close', '50 miles across (80 km)'), ('tight', '25 miles across (40 km)')]
METERS = {'wide': 805000, 'regional': 420000, 'local': 161000, 'close': 80500, 'tight': 40250}


def width_for(span, outlook):
    """Metres across for a span setting; outlook is 'clear', 'rain_forecast' or 'raining' (used by 'auto')."""
    if span in METERS:
        return METERS[span]
    return METERS[{'raining': 'close', 'rain_forecast': 'local'}.get(outlook, 'regional')]


def zoom_for(width, lat, size=SIZE):
    """The closest tile zoom whose pixels are no finer than the picture needs (RainViewer's free tiles stop at 7):
    (zoom, how many of its pixels the width spans)."""
    around = AROUND * math.cos(math.radians(max(-85.0, min(85.0, lat))))
    z = int(math.floor(math.log(around * size / (256.0 * max(width, 1)), 2)))
    z = max(3, min(7, z))
    return z, max(16, int(round(width / (around / (256.0 * 2 ** z)))))
FRAMES = 6
STYLES = [('rainviewer', 'RainViewer (worldwide)'), ('nexrad', 'NEXRAD, enhanced (contiguous US, the Iowa Mesonet)')]
NEXRAD = 'https://mesonet.agron.iastate.edu/cache/tile.py/1.0.0/%s/%d/%d/%d.png'
LAGS = [50, 40, 30, 20, 10, 0]          # NEXRAD frames: minutes back, oldest first


def covers_nexrad(lat, lon):
    """NEXRAD's mosaic covers the contiguous United States."""
    return 23 < lat < 51 and -127 < lon < -65
BASE_PT = 246            # the OpenStreetMap map's size: the hover's radar picture, drawn at twice that in pixels
BASE_PX = BASE_PT * 2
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
        self.base = None          # the OpenStreetMap map under the rain (osm_map); the state lines are the fallback
        self.where = None
        self.zoom, self.px, self.width = ZOOM, SIZE, 0
        self.credit = 'Radar: RainViewer'
        self.fetched = 0.0
        self.busy = False
        self.problem = ''

    def want(self, lat, lon, width=METERS['regional'], style='rainviewer'):
        """Called when the hover shows: fetch if there's nothing yet, the place or the view moved, or it's ten minutes
        old. `width`: metres across."""
        if style == 'nexrad' and not covers_nexrad(lat, lon):
            style = 'rainviewer'                    # outside the US, RainViewer stands in
        where = (round(lat, 2), round(lon, 2), int(width), style)
        if self.busy or (where == self.where and time.time() - self.fetched < 600):
            return
        self.busy = True
        if where != self.where:
            self.frames, self.borders, self.base = [], None, None
        threading.Thread(target=self._work, args=(lat, lon, where), daemon=True).start()

    def _compose(self, lat, lon, url_of):
        import cairo
        surf = cairo.ImageSurface(cairo.FORMAT_ARGB32, self.px, self.px)
        cr = cairo.Context(surf)
        got = 0
        for tx, ty, dx, dy in tiles_for(lat, lon, self.zoom, self.px):
            try:
                tile = cairo.ImageSurface.create_from_png(io.BytesIO(_get(url_of(tx, ty))))
            except Exception:
                continue
            cr.set_source_surface(tile, dx, dy)
            cr.paint()
            got += 1
        return surf if got else None

    def _work(self, lat, lon, where):
        self.zoom, self.px = zoom_for(where[2], lat)
        self.width = where[2]
        try:
            frames = []
            if len(where) > 3 and where[3] == 'nexrad':
                for lag in LAGS:
                    layer = 'nexrad-n0q-900913' + ('' if lag == 0 else '-m%02dm' % lag)
                    s = self._compose(lat, lon, lambda x, y, l=layer: NEXRAD % (l, self.zoom, x, y))
                    if s is not None:
                        frames.append((s, lag))
                self.credit = 'Radar: NEXRAD, Iowa Mesonet'
            else:
                maps = json.loads(_get('https://api.rainviewer.com/public/weather-maps.json').decode('utf-8'))
                for base, age in frame_list(maps):
                    s = self._compose(lat, lon, lambda x, y, b=base: '%s/256/%d/%d/%d/2/1_1.png' % (b, self.zoom, x, y))
                    if s is not None:
                        frames.append((s, age))
                self.credit = 'Radar: RainViewer'
            base = self.base
            if base is None:
                try:
                    from . import osm_map
                    base = osm_map.render(lat, lon, where[2], BASE_PT, 2)   # drawn sharp, whatever the radar's zoom
                except Exception:
                    base = None
            borders = None if base is not None else (self.borders or self._compose(lat, lon, lambda x, y: BORDERS % (self.zoom, x, y)))
            self.frames, self.borders, self.base, self.where = frames, borders, base, where
            self.problem = '' if frames else 'No radar for this place right now.'
        except Exception as e:
            self.problem = "The radar couldn't be reached (%s)." % e.__class__.__name__
        self.fetched = time.time()
        self.busy = False
        if self.on_change:
            self.on_change()

    def draw(self, cr, x, y, size, index, miles=True):
        """Frame `index` (it wraps) at x, y, scaled to size x size, with the place marked and the credit."""
        from .render import rounded, text
        cr.save()
        rounded(cr, x, y, size, size, 6)
        cr.clip()
        cr.set_source_rgb(0.30, 0.35, 0.40)     # light enough for the state lines (drawn in black) to show
        cr.paint()
        k = size / float(self.px)
        cr.translate(x, y)
        cr.scale(k, k)
        if self.base is not None:               # the OpenStreetMap map goes under the rain
            cr.save()
            cr.scale(self.px / float(BASE_PX), self.px / float(BASE_PX))
            cr.set_source_surface(self.base, 0, 0)
            cr.paint()
            cr.restore()
        age = None
        if self.frames:
            surf, age = self.frames[index % len(self.frames)]
            cr.set_source_surface(surf, 0, 0)
            cr.paint_with_alpha(0.85)
        if self.borders is not None:            # over the rain, so the coast and state lines stay readable
            cr.set_source_surface(self.borders, 0, 0)
            cr.paint()
        cr.arc(self.px / 2.0, self.px / 2.0, 3.5 / k, 0, 2 * math.pi)
        cr.set_source_rgb(1, 1, 1)
        cr.fill_preserve()
        cr.set_source_rgb(0, 0, 0)
        cr.set_line_width(1 / k)
        cr.stroke()
        cr.restore()
        msg = 'Loading the radar…' if self.busy and not self.frames else (self.problem if not self.frames else
              ('Now' if not age else '%d min ago' % age))
        text(cr, msg, x + 6, y + 13, 9, color=(1, 1, 1, 0.9), bold=True)
        text(cr, self.credit, x, y + size - 5, 7.5, color=(1, 1, 1, 0.6), w=size - 6, align='right')
        if self.base is not None:
            from .osm_map import CREDIT
            text(cr, CREDIT, x, y + 11, 6.5, color=(1, 1, 1, 0.5), w=size - 6, align='right')
        if self.width and self.frames:
            across = ('%d mi' % (round(self.width / 1609.344 / 10) * 10)) if miles else ('%d km' % (round(self.width / 1000.0 / 10) * 10))
            text(cr, across + ' across', x + 6, y + size - 5, 7.5, color=(1, 1, 1, 0.6))
