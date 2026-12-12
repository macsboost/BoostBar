"""Weather for the bar: the forecast from the US National Weather Service or Open-Meteo (worldwide, free, no key),
"now" from a personal weather station when there is one (stations.py), alerts from the Weather Service (US only), and
the tile chosen by the same ladder as the Mac's (wxmodel.py). The place is typed in Settings (a city or a US ZIP
code); BoostBar never looks up where the computer is on its own. Fetches run on a worker thread."""
import json
import threading
import time
import urllib.parse
import urllib.request

UA = 'BoostBar-Linux (github.com/macsboost/BoostBar)'

# WMO weather codes -> (words, kind) ; kind picks the little picture: clear, partly, cloud, fog, rain, snow, storm
CODES = {
    0: ('Clear', 'clear'), 1: ('Mostly clear', 'partly'), 2: ('Partly cloudy', 'partly'), 3: ('Cloudy', 'cloud'),
    45: ('Fog', 'fog'), 48: ('Freezing fog', 'fog'),
    51: ('Light drizzle', 'rain'), 53: ('Drizzle', 'rain'), 55: ('Heavy drizzle', 'rain'),
    56: ('Freezing drizzle', 'rain'), 57: ('Freezing drizzle', 'rain'),
    61: ('Light rain', 'rain'), 63: ('Rain', 'rain'), 65: ('Heavy rain', 'rain'),
    66: ('Freezing rain', 'rain'), 67: ('Freezing rain', 'rain'),
    71: ('Light snow', 'snow'), 73: ('Snow', 'snow'), 75: ('Heavy snow', 'snow'), 77: ('Snow grains', 'snow'),
    80: ('Showers', 'rain'), 81: ('Showers', 'rain'), 82: ('Heavy showers', 'rain'),
    85: ('Snow showers', 'snow'), 86: ('Snow showers', 'snow'),
    95: ('Thunderstorm', 'storm'), 96: ('Thunderstorm with hail', 'storm'), 99: ('Thunderstorm with hail', 'storm'),
}


def describe(code):
    """A WMO code (Open-Meteo) -> (words, kind); a kind name (from the Weather Service's words) passes through."""
    if isinstance(code, str):
        return code.capitalize(), code
    return CODES.get(int(code) if code is not None else -1, ('Unknown', 'cloud'))


def kind_from_text(s):
    """The Weather Service's words ("Chance Showers And Thunderstorms") -> the little picture's kind."""
    t = (s or '').lower()
    for words, kind in ((('thunder', 't-storm', 'tstorm'), 'storm'), (('snow', 'sleet', 'flurr', 'ice', 'blizzard'), 'snow'),
                        (('rain', 'shower', 'drizzle'), 'rain'), (('fog', 'haze', 'smoke', 'mist'), 'fog'),
                        (('partly', 'mostly sunny', 'mostly clear'), 'partly'), (('sunny', 'clear', 'fair'), 'clear'),
                        (('cloud', 'overcast'), 'cloud')):
        if any(w in t for w in words):
            return kind
    return 'cloud'


def _iso(s):
    """'2026-12-12T09:00:00-05:00' -> epoch seconds (None if unreadable)."""
    if not s:
        return None
    try:
        from datetime import datetime
        return datetime.fromisoformat(s.replace('Z', '+00:00')).timestamp()
    except ValueError:
        return None


def parse_alert_list(geojson):
    """The Weather Service's active alerts -> [{'event', 'expires'}], tests, exercises and cancellations left out."""
    out = []
    for f in (geojson or {}).get('features') or []:
        p = f.get('properties') or {}
        if not p.get('event') or p.get('messageType') == 'Cancel' or p.get('status', 'Actual') != 'Actual':
            continue
        out.append({'event': p['event'], 'expires': _iso(p.get('ends')) or _iso(p.get('expires'))})
    return out


def minutes_to_rain(minutely, now=None):
    """Open-Meteo's 15-minute precipitation -> minutes until it starts (0 = now), None if dry for the next hours."""
    now = time.time() if now is None else now
    times, amounts = (minutely or {}).get('time') or [], (minutely or {}).get('precipitation') or []
    for ts, mm in zip(times, amounts):
        when = _iso(ts if ('+' in ts or ts.endswith('Z')) else ts + 'Z') if isinstance(ts, str) else ts
        if mm is not None and mm >= 0.1 and when is not None:
            return max(0, int(round((when - now) / 60.0)))
    return None


def _get(url, timeout=10, accept=None):
    req = urllib.request.Request(url, headers=dict({'User-Agent': UA}, **({'Accept': accept} if accept else {})))
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read().decode('utf-8'))


def geocode(place):
    """A typed place -> (lat, lon, 'Name, Region'). A 5-digit US ZIP goes to zippopotam.us; anything else to
    Open-Meteo's geocoder. Raises ValueError when nothing matches."""
    place = place.strip()
    if place.isdigit() and len(place) == 5:
        d = _get('https://api.zippopotam.us/us/' + place)
        p = d['places'][0]
        return float(p['latitude']), float(p['longitude']), '%s, %s' % (p['place name'], p['state abbreviation'])
    name = place.split(',')[0].strip()
    d = _get('https://geocoding-api.open-meteo.com/v1/search?' + urllib.parse.urlencode({'name': name, 'count': 10}))
    results = d.get('results') or []
    if not results:
        raise ValueError('No place called "%s" was found.' % place)
    # "Myrtle Beach, SC": prefer a result whose region or country matches what follows the comma
    rest = place.split(',', 1)[1].strip().lower() if ',' in place else ''
    pick = results[0]
    if rest:
        for r in results:
            if rest in ' '.join(str(r.get(k, '')).lower() for k in ('admin1', 'country', 'country_code')):
                pick = r
                break
    label = ', '.join(x for x in (pick.get('name'), pick.get('admin1') or pick.get('country')) if x)
    return float(pick['latitude']), float(pick['longitude']), label


def parse_days(daily):
    """Open-Meteo's daily block -> [(day name, code, high, low, chance of rain)], today first ("Today")."""
    out = []
    for i, date in enumerate(daily.get('time') or []):
        try:
            if isinstance(date, (int, float)):
                name = 'Today' if i == 0 else time.strftime('%a', time.localtime(date + 12 * 3600))
            else:
                name = 'Today' if i == 0 else time.strftime('%a', time.strptime(date, '%Y-%m-%d'))
            pop = (daily.get('precipitation_probability_max') or [None] * 9)[i]
            out.append((name, daily['weather_code'][i], daily['temperature_2m_max'][i], daily['temperature_2m_min'][i], pop))
        except (ValueError, KeyError, IndexError, TypeError):
            break
    return out


def parse_alerts(geojson):
    """The National Weather Service's active alerts -> [event names], the most severe first, no repeats."""
    rank = {'Extreme': 0, 'Severe': 1, 'Moderate': 2, 'Minor': 3}
    rows = []
    for f in (geojson or {}).get('features') or []:
        p = f.get('properties') or {}
        if p.get('event'):
            rows.append((rank.get(p.get('severity'), 4), p['event']))
    out = []
    for _, e in sorted(rows):
        if e not in out:
            out.append(e)
    return out


def locate(done, timeout=20):
    """Asks the desktop's location service (GeoClue) where this computer is, once, to city accuracy, and only when
    the person clicks "Use My Location". Calls done(lat, lon, None) or done(None, None, why) on the main loop."""
    from gi.repository import Gio, GLib
    state = {'finished': False}

    def finish(lat, lon, why):
        if not state['finished']:
            state['finished'] = True
            done(lat, lon, why)
        return False

    try:
        bus = Gio.bus_get_sync(Gio.BusType.SYSTEM, None)
        name = 'org.freedesktop.GeoClue2'
        client = bus.call_sync(name, '/org/freedesktop/GeoClue2/Manager', name + '.Manager', 'GetClient', None,
                               GLib.VariantType.new('(o)'), Gio.DBusCallFlags.NONE, 5000, None).unpack()[0]

        def setp(prop, variant):
            bus.call_sync(name, client, 'org.freedesktop.DBus.Properties', 'Set',
                          GLib.Variant('(ssv)', (name + '.Client', prop, variant)), None, Gio.DBusCallFlags.NONE, 5000, None)
        setp('DesktopId', GLib.Variant('s', 'com.macsboost.boostbar'))
        setp('RequestedAccuracyLevel', GLib.Variant('u', 4))        # city

        def updated(_c, _s, _p, _i, _n, params):
            new = params.unpack()[1]
            try:
                props = bus.call_sync(name, new, 'org.freedesktop.DBus.Properties', 'GetAll',
                                      GLib.Variant('(s)', (name + '.Location',)), GLib.VariantType.new('(a{sv})'),
                                      Gio.DBusCallFlags.NONE, 5000, None).unpack()[0]
                finish(float(props['Latitude']), float(props['Longitude']), None)
            except Exception as e:
                finish(None, None, str(e))
            bus.call(name, client, name + '.Client', 'Stop', None, None, Gio.DBusCallFlags.NONE, 3000, None, None)

        bus.signal_subscribe(name, name + '.Client', 'LocationUpdated', client, None, Gio.DBusSignalFlags.NONE, updated)
        bus.call_sync(name, client, name + '.Client', 'Start', None, None, Gio.DBusCallFlags.NONE, 5000, None)
        GLib.timeout_add_seconds(timeout, lambda: finish(None, None, "The location service didn't answer."))
    except Exception:
        GLib.idle_add(finish, None, None, "This desktop's location service isn't available, or location is turned off. "
                                          "Type a place instead.")



SOURCES = [('auto', 'Automatic: the National Weather Service in the US, Open-Meteo elsewhere'),
           ('nws', 'US National Weather Service'), ('open-meteo', 'Open-Meteo (worldwide)')]


def in_us(lat, lon):
    """Roughly where the Weather Service forecasts: the states, Alaska, Hawaii, Puerto Rico and Guam."""
    return ((24 <= lat <= 50 and -125.5 <= lon <= -66) or (51 <= lat <= 72 and -170 <= lon <= -129)
            or (18.5 <= lat <= 22.5 and -161 <= lon <= -154) or (17.5 <= lat <= 18.6 and -67.5 <= lon <= -65)
            or (13 <= lat <= 14 and 144 <= lon <= 145.2))


def open_meteo(lat, lon):
    """-> (now, hours [(epoch, tempC, pop)], days in °C, minutes to rain). SI units throughout."""
    q = {'latitude': '%.4f' % lat, 'longitude': '%.4f' % lon,
         'current': 'temperature_2m,relative_humidity_2m,apparent_temperature,is_day,precipitation,weather_code,'
                    'pressure_msl,wind_speed_10m,wind_gusts_10m,wind_direction_10m',
         'hourly': 'temperature_2m,precipitation_probability', 'forecast_hours': 25,
         'minutely_15': 'precipitation', 'forecast_minutely_15': 8,
         'daily': 'weather_code,temperature_2m_max,temperature_2m_min,precipitation_probability_max',
         'forecast_days': 5, 'timezone': 'auto', 'timeformat': 'unixtime', 'wind_speed_unit': 'ms'}
    full = _get('https://api.open-meteo.com/v1/forecast?' + urllib.parse.urlencode(q))
    c = full.get('current') or {}
    words, kind = describe(c.get('weather_code'))
    now = {'tempC': c.get('temperature_2m'), 'feelsC': c.get('apparent_temperature'), 'humidity': c.get('relative_humidity_2m'),
           'windMS': c.get('wind_speed_10m'), 'gustMS': c.get('wind_gusts_10m'), 'windDir': c.get('wind_direction_10m'),
           'pressureHPa': c.get('pressure_msl'), 'kind': kind, 'words': words, 'code': c.get('weather_code'),
           'isDay': bool(c.get('is_day', 1))}
    if c.get('precipitation') is not None:
        now['rainRateMMH'] = c['precipitation'] * 4        # the last 15 minutes, as an hourly rate
    h = full.get('hourly') or {}
    hours = [(ts, tc, pp) for ts, tc, pp in zip(h.get('time') or [], h.get('temperature_2m') or [], h.get('precipitation_probability') or [])
             if ts >= time.time() - 3600][:25]
    return ({k: v for k, v in now.items() if v is not None}, hours, parse_days(full.get('daily') or {}),
            minutes_to_rain(full.get('minutely_15')))


class NWS:
    """The Weather Service: the forecast grid for the point, its hourly and daily forecasts, and the nearest station's
    latest observation (with the first forecast hour filling in what the station left out)."""
    def __init__(self):
        self.point = None            # (lat, lon, hourly url, daily url, stations url)
        self.station = None          # (stations url, id)

    def fetch(self, lat, lon):
        g = 'application/geo+json'
        if not self.point or abs(self.point[0] - lat) > 0.02 or abs(self.point[1] - lon) > 0.02:
            try:
                p = _get('https://api.weather.gov/points/%.4f,%.4f' % (lat, lon), accept=g)['properties']
            except Exception as e:
                if '404' in str(e):
                    raise RuntimeError('The Weather Service only covers the United States; choose Open-Meteo in Settings.')
                raise
            self.point = (lat, lon, p['forecastHourly'], p['forecast'], p['observationStations'])
        _, _, hourly_url, daily_url, stations_url = self.point
        periods = _get(hourly_url, accept=g)['properties']['periods'][:25]
        hours, first = [], None
        for p in periods:
            ts, temp = _iso(p.get('startTime')), p.get('temperature')
            if ts is None or temp is None:
                continue
            tc = temp if p.get('temperatureUnit') == 'C' else (temp - 32) * 5 / 9
            pop = (p.get('probabilityOfPrecipitation') or {}).get('value')
            hours.append((ts, tc, pop))
            if first is None:
                first = (kind_from_text(p.get('shortForecast')), bool(p.get('isDaytime', True)), p.get('shortForecast') or '', tc)
        days = []
        try:
            dp = _get(daily_url, accept=g)['properties']['periods']
            i = 0
            while i < len(dp) and len(days) < 5:
                d = dp[i]
                night = dp[i + 1] if d.get('isDaytime') and i + 1 < len(dp) else None
                f2c = (lambda v: v) if d.get('temperatureUnit') == 'C' else (lambda v: (v - 32) * 5 / 9)
                hi = f2c(d['temperature']) if d.get('isDaytime') else None
                lo = f2c(night['temperature']) if night else (f2c(d['temperature']) if not d.get('isDaytime') else None)
                pop = (d.get('probabilityOfPrecipitation') or {}).get('value')
                name = 'Today' if not days else time.strftime('%a', time.localtime(_iso(d.get('startTime')) or time.time()))
                days.append((name, kind_from_text(d.get('shortForecast')), hi if hi is not None else lo, lo if lo is not None else hi, pop))
                i += 2 if night else 1
        except Exception:
            pass
        now = {}
        try:
            if not self.station or self.station[0] != stations_url:
                sid = _get(stations_url, accept=g)['features'][0]['properties']['stationIdentifier']
                self.station = (stations_url, sid)
            ob = _get('https://api.weather.gov/stations/%s/observations/latest' % self.station[1], accept=g)['properties']
            v = lambda k: (ob.get(k) or {}).get('value')
            now = {'tempC': v('temperature'), 'humidity': v('relativeHumidity'),
                   'windMS': v('windSpeed') / KMH if v('windSpeed') is not None else None,
                   'gustMS': v('windGust') / KMH if v('windGust') is not None else None, 'windDir': v('windDirection'),
                   'pressureHPa': (v('seaLevelPressure') or v('barometricPressure') or 0) / 100 or None,
                   'feelsC': v('heatIndex') if v('heatIndex') is not None else v('windChill'),
                   'words': ob.get('textDescription') or ''}
            if ob.get('textDescription'):
                now['kind'] = kind_from_text(ob['textDescription'])
            now['isDay'] = '/night/' not in (ob.get('icon') or '')
            now = {k: x for k, x in now.items() if x is not None}
        except Exception:
            pass
        if first:
            now.setdefault('kind', first[0])
            now.setdefault('words', first[2])
            now['isDay'] = first[1]
            if now.get('tempC') is None:
                now['tempC'] = first[3]
        if now.get('tempC') is not None and now.get('feelsC') is None:
            now['feelsC'] = feels_like(now['tempC'], now.get('humidity'), now.get('windMS'))
        if not hours:
            raise RuntimeError('The Weather Service sent no forecast.')
        return now, hours, days, None


KMH = 3.6


class Weather:
    def __init__(self, prefs, on_change=None):
        self.prefs = prefs
        self.on_change = on_change
        self.report = None        # the forecast source's "now" (SI)
        self.hours = []           # the next hours: (epoch, tempC, chance of rain %)
        self._days_c = []         # the next days, °C: (name, code or kind, high, low, chance of rain %)
        self.minutes_to_rain = None
        self.alert_list = []      # [{'event', 'expires'}] (US, from the National Weather Service)
        self.source_name = ''
        self.updated = 0.0
        self.report_at = None
        self.problem = ''
        self.station = None
        self._station_key = None
        self.ladder = Ladder()
        self._nws = NWS()
        self._busy = False

    # ---- what the rest of the app reads

    @property
    def configured(self):
        return self.prefs['weather_lat'] is not None and self.prefs['weather_lon'] is not None

    @property
    def us(self):
        return bool(self.prefs['fahrenheit'])

    @property
    def station_live(self):
        return self.station is not None and self.station.live

    @property
    def now(self):
        """Current conditions (SI): the forecast source's, with the station's readings laid over them while it talks."""
        if self.report is None and not self.station_live:
            return None
        n = dict(self.report or {})
        if self.station_live:
            for k, v in self.station.reading.items():
                if v is not None:
                    n[k] = v
        return n

    @property
    def temp(self):
        n = self.now
        if not n or n.get('tempC') is None:
            return None
        return c_to_f(n['tempC']) if self.us else n['tempC']

    @property
    def wind(self):
        n = self.now
        if not n or n.get('windMS') is None:
            return None
        return n['windMS'] * (MPH_PER_MS if self.us else KMH)

    @property
    def text(self):
        return '--°' if self.temp is None else '%d°' % round(self.temp)

    @property
    def words(self):
        return (self.now or {}).get('words', '')

    @property
    def kind(self):
        return (self.now or {}).get('kind', 'cloud')

    @property
    def is_day(self):
        return (self.now or {}).get('isDay', True)

    @property
    def code(self):
        return (self.now or {}).get('code')

    @property
    def alerts(self):
        return [a['event'] for a in self.alert_list if not a.get('expires') or a['expires'] > time.time()]

    @property
    def days(self):
        conv = (lambda v: None if v is None else c_to_f(v)) if self.us else (lambda v: v)
        return [(n, c, conv(h), conv(l), p) for n, c, h, l, p in self._days_c]

    @property
    def next_hour_pop(self):
        later = [p for ts, _, p in self.hours if ts > time.time() - 1800 and p is not None]
        return max(later[:2]) if later else None

    @property
    def updated_at(self):
        live = self.station.last_heard if self.station_live else None
        return max([t for t in (self.report_at, live) if t] or [0]) or None

    def tile(self):
        p = self.prefs
        st = self.station if self.station_live else None
        return self.ladder.evaluate(self.now, self.updated_at, alerts=self.alert_list, next_hour_pop=self.next_hour_pop,
                                    minutes_to_rain=self.minutes_to_rain, strikes=st.strikes if st else (),
                                    has_lightning=bool(st and st.lightning), us=self.us,
                                    disabled=set(p.get('weather_rungs_off') or ()), temperature_only=p.get('weather_temp_only', False),
                                    gust_mph=p.get('weather_gust_mph', 30), lightning_mi=p.get('weather_lightning_mi', 10),
                                    pop_percent=p.get('weather_pop', 60))

    def readings(self):
        """The hover's lines about now: feels like, wind, humidity, pressure, rain."""
        n, fmt, out = self.now or {}, Fmt(self.us), []
        if n.get('feelsC') is not None and n.get('tempC') is not None and abs(n['feelsC'] - n['tempC']) >= 1:
            out.append('Feels like ' + fmt.temp(n['feelsC']))
        if n.get('windMS') is not None:
            w = 'Wind %s' % fmt.speed(n['windMS'])
            if n.get('windDir') is not None:
                w += ' from the ' + compass(n['windDir'])
            if n.get('gustMS') is not None and n['gustMS'] > n['windMS'] + 1:
                w += ', gusts ' + fmt.speed(n['gustMS'])
            out.append(w)
        bits = []
        if n.get('humidity') is not None:
            bits.append('%d%% humidity' % round(n['humidity']))
        if n.get('pressureHPa') is not None:
            bits.append(fmt.pressure(n['pressureHPa']))
        if bits:
            out.append(', '.join(bits))
        if (n.get('rainRateMMH') or 0) > 0.05:
            out.append('Rain ' + fmt.rate(n['rainRateMMH']) + (', %s today' % fmt.rain(n['rainTodayMM']) if n.get('rainTodayMM') else ''))
        elif self.minutes_to_rain is not None and self.minutes_to_rain <= 120:
            out.append('Rain starting now' if self.minutes_to_rain == 0 else 'Rain in about %d min' % self.minutes_to_rain)
        if self.station_live:
            out.append('Now: your %s station (%s)' % (self.station.name, self.station.status().lower()))
        return out

    # ---- the station

    def sync_station(self):
        """Starts, swaps or stops the station to match the settings (call after Settings change)."""
        p = self.prefs
        key = (p.get('weather_station', 'none'), p.get('weather_station_host', ''), p.get('weather_tempest_id', ''),
               p.get('weather_station_rev', 0))
        if key == self._station_key:
            return
        self._station_key = key
        if self.station:
            self.station.stop()
        self.station = stations.make(p, self._station_changed)
        self.ladder.reset()

    def _station_changed(self):
        if self.on_change:
            self.on_change()

    # ---- the forecast

    def refresh_if_due(self, every=600):
        self.sync_station()
        if self.configured and not self._busy and time.time() - self.updated > every:
            self.refresh()

    def source(self):
        s = self.prefs.get('weather_source', 'auto')
        if s == 'auto':
            return 'nws' if in_us(self.prefs['weather_lat'], self.prefs['weather_lon']) else 'open-meteo'
        return s

    def refresh(self):
        if self._busy or not self.configured:
            return
        self._busy = True
        lat, lon = self.prefs['weather_lat'], self.prefs['weather_lon']
        src = self.source()

        def work():
            try:
                try:
                    if src == 'nws':
                        got, name = self._nws.fetch(lat, lon), 'National Weather Service'
                    else:
                        got, name = open_meteo(lat, lon), 'Open-Meteo'
                except Exception:
                    if src != 'nws' or self.prefs.get('weather_source', 'auto') != 'auto':
                        raise
                    got, name = open_meteo(lat, lon), 'Open-Meteo'      # the Weather Service is down: Open-Meteo stands in
                self.report, self.hours, self._days_c, self.minutes_to_rain = got
                self.source_name, self.report_at, self.problem = name, time.time(), ''
                try:    # severe weather alerts: the US only; anywhere else this finds nothing
                    self.alert_list = parse_alert_list(_get('https://api.weather.gov/alerts/active?point=%.3f,%.3f' % (lat, lon),
                                                            accept='application/geo+json'))
                except Exception:
                    self.alert_list = []
            except Exception as e:  # offline, or the service is down: keep the last reading, try again later
                self.problem = 'Weather could not be reached (%s). BoostBar tries again in a few minutes.' % (
                    str(e) if isinstance(e, RuntimeError) else e.__class__.__name__)
            self.updated = time.time()
            self._busy = False
            if self.on_change:
                self.on_change()

        threading.Thread(target=work, daemon=True).start()


from . import stations  # noqa: E402
from .wxmodel import Fmt, Ladder, MPH_PER_MS, c_to_f, compass, feels_like  # noqa: E402
