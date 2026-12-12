"""Weather for the bar from Open-Meteo (worldwide, free, no key). The place is typed in Settings (a city or a US ZIP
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
    return CODES.get(int(code) if code is not None else -1, ('Unknown', 'cloud'))


def _get(url, timeout=10):
    req = urllib.request.Request(url, headers={'User-Agent': UA})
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


class Weather:
    def __init__(self, prefs, on_change=None):
        self.prefs = prefs
        self.on_change = on_change
        self.temp = None
        self.code = None
        self.is_day = True
        self.wind = None
        self.days = []            # the next days: (name, code, high, low, chance of rain %)
        self.alerts = []          # severe weather alerts in force (US, from the National Weather Service)
        self.updated = 0.0
        self.problem = ''
        self._busy = False

    @property
    def configured(self):
        return self.prefs['weather_lat'] is not None and self.prefs['weather_lon'] is not None

    @property
    def text(self):
        if self.temp is None:
            return '--°'
        return '%d°' % round(self.temp)

    @property
    def words(self):
        return describe(self.code)[0] if self.code is not None else ''

    @property
    def kind(self):
        return describe(self.code)[1] if self.code is not None else 'cloud'

    def refresh_if_due(self, every=600):
        if self.configured and not self._busy and time.time() - self.updated > every:
            self.refresh()

    def refresh(self):
        if self._busy or not self.configured:
            return
        self._busy = True
        lat, lon, f = self.prefs['weather_lat'], self.prefs['weather_lon'], self.prefs['fahrenheit']

        def work():
            try:
                q = {'latitude': '%.3f' % lat, 'longitude': '%.3f' % lon,
                     'current': 'temperature_2m,weather_code,is_day,wind_speed_10m',
                     'daily': 'weather_code,temperature_2m_max,temperature_2m_min,precipitation_probability_max',
                     'forecast_days': 5, 'timezone': 'auto',
                     'temperature_unit': 'fahrenheit' if f else 'celsius',
                     'wind_speed_unit': 'mph' if f else 'kmh'}
                full = _get('https://api.open-meteo.com/v1/forecast?' + urllib.parse.urlencode(q))
                d = full['current']
                self.temp, self.code = d.get('temperature_2m'), d.get('weather_code')
                self.is_day, self.wind = bool(d.get('is_day', 1)), d.get('wind_speed_10m')
                self.days = parse_days(full.get('daily') or {})
                self.problem = ''
                try:    # severe weather alerts: the US only; anywhere else this finds nothing
                    a = _get('https://api.weather.gov/alerts/active?point=%.3f,%.3f' % (lat, lon))
                    self.alerts = parse_alerts(a)
                except Exception:
                    self.alerts = []
            except Exception as e:  # offline, or the service is down: keep the last reading, try again later
                self.problem = 'Weather could not be reached (%s). BoostBar tries again in a few minutes.' % e.__class__.__name__
            self.updated = time.time()
            self._busy = False
            if self.on_change:
                self.on_change()

        threading.Thread(target=work, daemon=True).start()
