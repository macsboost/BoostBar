"""Weather readings in SI units, the sums on them, and the ladder that decides what the weather tile shows.
A port of the Mac's WeatherModel.swift: the same rungs, thresholds and hold times, so the tile behaves the same."""
import math
import time

MPH_PER_MS = 2.2369362921
KMH_PER_MS = 3.6
MI_PER_KM = 0.621371192
MM_PER_INCH = 25.4
HPA_PER_INHG = 33.8638866667


def c_to_f(c):
    return c * 9 / 5 + 32


def f_to_c(f):
    return (f - 32) * 5 / 9


def feels_like(temp_c, humidity=None, wind_ms=None):
    """The heat index when hot and humid, the wind chill when cold and windy, else the air temperature (NWS formulas)."""
    f = c_to_f(temp_c)
    if f >= 80 and humidity is not None and humidity >= 40:
        rh = humidity
        hi = (-42.379 + 2.04901523 * f + 10.14333127 * rh - 0.22475541 * f * rh - 0.00683783 * f * f
              - 0.05481717 * rh * rh + 0.00122874 * f * f * rh + 0.00085282 * f * rh * rh - 0.00000199 * f * f * rh * rh)
        return f_to_c(max(hi, f))
    if f <= 50 and wind_ms is not None and wind_ms * MPH_PER_MS >= 3:
        v = (wind_ms * MPH_PER_MS) ** 0.16
        return f_to_c(min(f, 35.74 + 0.6215 * f - 35.75 * v + 0.4275 * f * v))
    return temp_c


def compass(deg):
    return ['N', 'NNE', 'NE', 'ENE', 'E', 'ESE', 'SE', 'SSE', 'S', 'SSW', 'SW', 'WSW', 'W', 'WNW', 'NW', 'NNW'][int(round(deg / 22.5)) % 16]


class Fmt:
    """Readings as text, in the person's units (us=True: °F, mph, miles, inches, inHg)."""
    def __init__(self, us=True):
        self.us = us

    def temp(self, c):
        return '%d°' % round(c_to_f(c) if self.us else c)

    def speed_value(self, ms):
        return ms * MPH_PER_MS if self.us else ms * KMH_PER_MS

    def speed(self, ms):
        return '%d %s' % (round(self.speed_value(ms)), 'mph' if self.us else 'km/h')

    def distance(self, km):
        return ('%.0f mi' % (km * MI_PER_KM)) if self.us else ('%.0f km' % km)

    def distance_short(self, km):
        return ('%dmi' % round(km * MI_PER_KM)) if self.us else ('%dkm' % round(km))

    def rate(self, mmh):
        return ('%.2f in/hr' % (mmh / MM_PER_INCH)) if self.us else ('%.1f mm/hr' % mmh)

    def rate_short(self, mmh):
        return ('%.1f"' % (mmh / MM_PER_INCH)).replace('0.', '.') if self.us else ('%dmm' % round(mmh))

    def rain(self, mm):
        return ('%.2f in' % (mm / MM_PER_INCH)) if self.us else ('%.1f mm' % mm)

    def pressure(self, hpa):
        return ('%.2f inHg' % (hpa / HPA_PER_INHG)) if self.us else ('%d hPa' % round(hpa))


def warning_code(event):
    """Life-safety warnings by their short code (TOR, SVR...), None for watches, advisories and statements."""
    e = (event or '').lower()
    if 'warning' not in e:
        return None
    for word, code in (('tornado', 'TOR'), ('severe thunderstorm', 'SVR'), ('flash flood', 'FFW'), ('hurricane', 'HUR'),
                       ('storm surge', 'SRG'), ('extreme wind', 'EWW'), ('tsunami', 'TSU')):
        if word in e:
            return code
    return None


# The rungs, most urgent first. Each can be turned off in Settings except the baseline.
RUNGS = [
    ('warning', 'Life-safety warnings (tornado, severe thunderstorm, flash flood, hurricane)'),
    ('lightning', 'Lightning nearby (needs a station with a lightning sensor)'),
    ('heavy_rain', 'Heavy rain right now'),
    ('wind', 'Strong gusts'),
    ('rain_soon', 'Rain arriving within the hour'),
    ('temperature', 'Dangerous heat, wind chill or a freeze'),
    ('advisory', 'Watches and advisories (a dot on the glyph, never the number)'),
]
ORDER = {r: i for i, (r, _) in enumerate(RUNGS)}
HOLD = {'heavy_rain': 300, 'wind': 600, 'rain_soon': 300, 'temperature': 600}
STALE_AFTER, DEAD_AFTER = 20 * 60, 60 * 60
HEAVY_RAIN_MMH = 7.6            # 0.3 in an hour: the Weather Service's "heavy"


class Tile:
    """What the weather tile shows: a picture (kind), its text, a tint, whether a dot marks more going on, and why."""
    def __init__(self):
        self.rung = 'baseline'
        self.kind = 'cloud'          # clear, partly, cloud, fog, rain, snow, storm, or warning, bolt, umbrella, wind, hot, cold
        self.day = True
        self.text = '--°'
        self.tint = None             # None, 'red', 'yellow', 'amber', 'blue'
        self.dot = False
        self.dim = False
        self.reason = ''
        self.active = []             # [(rung, sentence)], most urgent first, for the hover
        self.base_kind, self.base_text = 'cloud', '--°'


class Ladder:
    """Decides what the tile shows. A rung escalates at once but only lets go after its condition has stayed clear
    for a hold time, and enter and exit thresholds differ, so the tile never flickers at a boundary."""
    def __init__(self):
        self.reset()

    def reset(self):
        self.last_held = {}
        self.active = set()
        self.cold_kind = 0           # what tripped the temperature rung: 1 heat, 2 wind chill, 3 freeze

    def _latched(self, rung, enter, stay, now):
        was = rung in self.active
        if enter or (was and stay):
            self.last_held[rung] = now
            self.active.add(rung)
            return True
        if was and now - self.last_held.get(rung, 0) < HOLD.get(rung, 0):
            return True
        self.active.discard(rung)
        return False

    def evaluate(self, current, updated_at, alerts=(), next_hour_pop=None, minutes_to_rain=None, strikes=(),
                 has_lightning=False, us=True, disabled=(), temperature_only=False, gust_mph=30, lightning_mi=10,
                 pop_percent=60, now=None):
        """current: {'tempC', 'feelsC', 'humidity', 'windMS', 'gustMS', 'rainRateMMH', 'kind', 'isDay'} or None;
        alerts: [{'event', 'expires' (epoch or None)}]; strikes: [(epoch, km)]."""
        now = time.time() if now is None else now
        fmt = Fmt(us)
        t = Tile()
        age = (now - updated_at) if updated_at else float('inf')
        dead = current is None or age > DEAD_AFTER
        t.dim = age > STALE_AFTER
        c = None if dead else current
        gust_ms, lightning_km = gust_mph / MPH_PER_MS, lightning_mi / MI_PER_KM

        kind = (c or {}).get('kind') or 'cloud'
        rate = (c or {}).get('rainRateMMH')
        wet = kind in ('rain', 'snow', 'storm')
        if rate is not None and rate > 0.05 and not wet:
            kind = 'rain'                                   # the station feels rain the forecast didn't call
        t.base_kind, t.day = kind, (c or {}).get('isDay', True)
        t.base_text = fmt.temp(c['tempC']) if c and c.get('tempC') is not None else '--°'
        found = []                                          # (rung, kind, text, tint, why)

        def on(r):
            return r not in disabled

        live = [a for a in alerts if not a.get('expires') or a['expires'] > now]
        warnings = [a for a in live if warning_code(a.get('event'))]
        if on('warning') and warnings:
            code = warning_code(warnings[0]['event'])
            found.append(('warning', 'warning', code, 'red',
                          warnings[0]['event'] + (' (+%d more)' % (len(warnings) - 1) if len(warnings) > 1 else '')))

        if on('lightning') and has_lightning:
            near = [(ts, km) for ts, km in strikes if km <= lightning_km and now - ts < 1800 and ts <= now + 60]
            if near:
                recent = [s for s in near if now - s[0] < 600]
                show = min(recent, key=lambda s: s[1]) if recent else max(near, key=lambda s: s[0])
                mins = max(0, int((now - show[0]) / 60))
                found.append(('lightning', 'bolt', fmt.distance_short(show[1]), 'yellow',
                              'lightning: %s, %s' % (fmt.distance(show[1]), 'just now' if mins == 0 else '%d min ago' % mins)))

        if on('heavy_rain') and rate is not None:
            if self._latched('heavy_rain', rate >= HEAVY_RAIN_MMH, rate >= HEAVY_RAIN_MMH * 0.65, now):
                found.append(('heavy_rain', 'rain', fmt.rate_short(rate), None, 'heavy rain: ' + fmt.rate(rate)))
        else:
            self.active.discard('heavy_rain')

        g = None if not c else (c.get('gustMS') if c.get('gustMS') is not None else c.get('windMS'))
        if on('wind') and g is not None:
            if self._latched('wind', g >= gust_ms, g >= gust_ms - 5 / MPH_PER_MS, now):
                found.append(('wind', 'wind', '%d' % round(fmt.speed_value(g)), None, 'gusts: ' + fmt.speed(g)))
        else:
            self.active.discard('wind')

        raining = (rate or 0) > 0.05 or wet
        if on('rain_soon') and not raining and c is not None:
            if minutes_to_rain is not None and 0 < minutes_to_rain <= 60:
                self.last_held['rain_soon'] = now
                self.active.add('rain_soon')
                found.append(('rain_soon', 'umbrella', '%dm' % minutes_to_rain, None, 'rain in about %d min' % minutes_to_rain))
            elif next_hour_pop is not None and self._latched('rain_soon', next_hour_pop >= pop_percent,
                                                              next_hour_pop >= pop_percent - 10, now):
                found.append(('rain_soon', 'umbrella', '%d%%' % round(next_hour_pop), None,
                              'rain likely within the hour: %d%%' % round(next_hour_pop)))
        else:
            self.active.discard('rain_soon')

        if on('temperature') and c and c.get('tempC') is not None:
            tc = c['tempC']
            feels = c.get('feelsC') if c.get('feelsC') is not None else feels_like(tc, c.get('humidity'), c.get('windMS'))
            margin = 2 * 5.0 / 9
            hot, chill, frozen = feels >= f_to_c(100), feels <= f_to_c(20), tc <= 0
            stay_hot = self.cold_kind == 1 and feels >= f_to_c(100) - margin
            stay_chill = self.cold_kind == 2 and feels <= f_to_c(20) + margin
            stay_frozen = self.cold_kind == 3 and tc <= margin
            if hot:
                self.cold_kind = 1
            elif chill:
                self.cold_kind = 2
            elif frozen and not stay_hot and not stay_chill:
                self.cold_kind = 3
            if self._latched('temperature', hot or chill or frozen, stay_hot or stay_chill or stay_frozen, now):
                if self.cold_kind == 1:
                    found.append(('temperature', 'hot', fmt.temp(feels), 'amber', 'feels like %s (heat index)' % fmt.temp(feels)))
                elif self.cold_kind == 2:
                    found.append(('temperature', 'cold', fmt.temp(feels), 'blue', 'feels like %s (wind chill)' % fmt.temp(feels)))
                else:
                    found.append(('temperature', 'cold', fmt.temp(tc), 'blue', 'freezing: ' + fmt.temp(tc)))
            else:
                self.cold_kind = 0
        else:
            self.active.discard('temperature')
            self.cold_kind = 0

        lesser = [a for a in live if not warning_code(a.get('event'))]
        if on('advisory') and lesser:
            found.append(('advisory', kind, t.base_text, None, ', '.join(a['event'] for a in lesser)))

        t.active = [(f[0], f[4][:1].upper() + f[4][1:]) for f in found]
        winner = None if temperature_only else next((f for f in found if f[0] != 'advisory'), None)
        if winner:
            t.rung, t.kind, t.text, t.tint = winner[0], winner[1], winner[2], winner[3]
            t.reason = 'Showing ' + winner[4]
            t.dot = any(ORDER[f[0]] > ORDER[winner[0]] for f in found)
        else:
            t.kind, t.text = kind, t.base_text
            t.dot = bool(found)
            if dead:
                t.reason = 'Waiting for the first reading' if current is None else 'No fresh reading for over an hour'
        if dead:
            t.dim = True
        return t
