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


class Weather:
    def __init__(self, prefs, on_change=None):
        self.prefs = prefs
        self.on_change = on_change
        self.temp = None
        self.code = None
        self.is_day = True
        self.wind = None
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
                     'temperature_unit': 'fahrenheit' if f else 'celsius',
                     'wind_speed_unit': 'mph' if f else 'kmh'}
                d = _get('https://api.open-meteo.com/v1/forecast?' + urllib.parse.urlencode(q))['current']
                self.temp, self.code = d.get('temperature_2m'), d.get('weather_code')
                self.is_day, self.wind = bool(d.get('is_day', 1)), d.get('wind_speed_10m')
                self.problem = ''
            except Exception as e:  # offline, or the service is down: keep the last reading, try again later
                self.problem = 'Weather could not be reached (%s). BoostBar tries again in a few minutes.' % e.__class__.__name__
            self.updated = time.time()
            self._busy = False
            if self.on_change:
                self.on_change()

        threading.Thread(target=work, daemon=True).start()
