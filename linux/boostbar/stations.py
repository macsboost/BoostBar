"""Personal weather stations: their readings replace the forecast's for "now" (the forecast, alerts and radar still
come from the forecast source). A port of the Mac's WeatherStations.swift and TempestCloud.swift.

  Tempest          JSON broadcasts from the hub on UDP port 50222 (found automatically on the network)
  Tempest online   Tempest's own service, with the owner's station ID and access token (kept in the desktop's keyring)
  Ecowitt          GET http://<gateway>/get_livedata_info (also sold as Ambient Weather, Froggit)
  Davis            GET http://<WeatherLink Live>/v1/current_conditions

Readings are SI: tempC, feelsC, humidity, windMS, gustMS, windDir, pressureHPa, rainRateMMH, rainTodayMM."""
import json
import socket
import threading
import time
import urllib.parse
import urllib.request

from .wxmodel import HPA_PER_INHG, KMH_PER_MS, MI_PER_KM, MM_PER_INCH, MPH_PER_MS, f_to_c, feels_like

UA = 'BoostBar-Linux (github.com/macsboost/BoostBar)'
KINDS = [('none', 'None'), ('tempest', 'Tempest (found automatically on your network)'),
         ('tempest_online', 'Tempest, online (station ID and access token)'),
         ('ecowitt', 'Ecowitt gateway or console (also sold as Ambient Weather, Froggit)'),
         ('davis', 'Davis WeatherLink Live')]
NEEDS_HOST = {'ecowitt', 'davis'}
SILENCE = 10 * 60          # a station not heard from in this long no longer counts as "now"


def _feels(r):
    if r.get('tempC') is not None:
        r['feelsC'] = feels_like(r['tempC'], r.get('humidity'), r.get('windMS'))


# ---- Tempest on the network (UDP 50222)

class TempestState:
    """The hub's packets folded into a running state (separate from the socket, so it can be tested)."""
    def __init__(self, only=None):
        self.reading, self.strikes, self.last_heard, self.serial = {}, [], None, None
        self.only = set(only or ())
        self._rain_day = None

    def apply(self, data, now=None):
        now = time.time() if now is None else now
        try:
            o = json.loads(data if isinstance(data, str) else data.decode('utf-8', 'replace'))
        except ValueError:
            return False
        typ = o.get('type')
        if self.only and not ({o.get('serial_number'), o.get('hub_sn')} & self.only):
            return False                                    # another Tempest on the network
        r = self.reading
        if typ == 'obs_st':
            # [time, lull, avg, gust, dir, interval, pressure mb, air °C, humidity, lux, UV, solar, rain mm,
            #  precip type, strike km, strike count, battery V, report interval min]
            ob = (o.get('obs') or [[]])[0]
            if len(ob) < 13:
                return False
            if ob[2] is not None:
                r['windMS'] = ob[2]
            r['gustMS'] = ob[3]
            if ob[4] is not None:
                r['windDir'] = ob[4]
            r['pressureHPa'], r['tempC'], r['humidity'] = ob[6], ob[7], ob[8]
            _feels(r)
            minutes = max(1, (ob[17] if len(ob) > 17 and ob[17] else 1))
            if ob[12] is not None:
                r['rainRateMMH'] = ob[12] / minutes * 60
                day = time.localtime(ob[0] or now).tm_yday
                if day != self._rain_day:
                    self._rain_day, r['rainTodayMM'] = day, 0.0
                r['rainTodayMM'] = (r.get('rainTodayMM') or 0) + ob[12]
            self.serial = o.get('serial_number')
            self.last_heard = now
            return True
        if typ == 'rapid_wind':
            ob = o.get('ob') or []
            if len(ob) < 2 or ob[1] is None:
                return False
            r['windMS'] = ob[1]
            if len(ob) > 2 and ob[2] is not None:
                r['windDir'] = ob[2]
            r['gustMS'] = max(r.get('gustMS') or 0, ob[1])
            self.last_heard = now
            return True
        if typ == 'evt_strike':
            e = o.get('evt') or []
            if len(e) < 2 or e[1] is None:
                return False
            self.strikes.append((e[0] or now, float(e[1])))
            self.strikes = [s for s in self.strikes if now - s[0] <= 3600]
            self.last_heard = now
            return True
        if typ == 'evt_precip':
            if (r.get('rainRateMMH') or 0) <= 0:
                r['rainRateMMH'] = 0.1                       # rain has begun; the amount comes with the next observation
            self.last_heard = now
            return True
        if typ in ('hub_status', 'device_status'):
            self.last_heard = now
        return False


class Station:
    """The common face of every station kind."""
    name = 'Station'
    lightning = False

    def __init__(self, on_change=None):
        self.on_change = on_change
        self.reading, self.strikes, self.last_heard, self.problem = {}, [], None, ''
        self._stop = threading.Event()

    @property
    def live(self):
        return self.last_heard is not None and time.time() - self.last_heard < SILENCE

    def status(self):
        if self.problem:
            return self.problem
        if self.last_heard is None:
            return 'Waiting for the first reading…'
        ago = int(time.time() - self.last_heard)
        return 'Last heard %s ago' % ('%d s' % ago if ago < 90 else '%d min' % (ago // 60))

    def start(self):
        threading.Thread(target=self._run, daemon=True).start()

    def stop(self):
        self._stop.set()

    def _changed(self):
        if self.on_change:
            self.on_change()


class TempestStation(Station):
    name = 'Tempest'
    lightning = True

    def __init__(self, on_change=None, only=None):
        super().__init__(on_change)
        self.state = TempestState(only)

    def _run(self):
        try:
            s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            if hasattr(socket, 'SO_REUSEPORT'):
                s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)   # the Tempest app and others can listen too
            s.bind(('', 50222))
            s.settimeout(1.0)
        except OSError as e:
            self.problem = "Couldn't listen on UDP 50222 (%s)." % e.strerror
            self._changed()
            return
        while not self._stop.is_set():
            try:
                data, _ = s.recvfrom(4096)
            except socket.timeout:
                continue
            except OSError:
                break
            if self.state.apply(data):
                self.reading, self.strikes, self.last_heard = self.state.reading, self.state.strikes, self.state.last_heard
                self.problem = ''
                self._changed()
            elif self.state.last_heard:
                self.last_heard = self.state.last_heard
        s.close()

    def status(self):
        if not self.problem and self.last_heard is None:
            return 'Listening on UDP 50222 for a Tempest hub…'
        return super().status()


# ---- Ecowitt and Davis: polled over HTTP on the local network

def split_measure(s):
    """'23.4 °C' -> (23.4, '°c'); None if it doesn't start with a number."""
    t = str(s).strip()
    end = 0
    for i, ch in enumerate(t):
        if ch.isdigit() or ch == '.' or (ch == '-' and i == 0):
            end = i + 1
        else:
            break
    try:
        return float(t[:end]), t[end:].strip().lower()
    except ValueError:
        return None


class EcowittState:
    def __init__(self):
        self.reading, self.strikes, self.has_lightning, self._last_key = {}, [], False, None

    @staticmethod
    def temp_c(v, u):
        return f_to_c(v) if 'f' in u else v

    @staticmethod
    def speed_ms(v, u):
        if 'mph' in u:
            return v / MPH_PER_MS
        if 'km' in u:
            return v / KMH_PER_MS
        if 'kn' in u:
            return v * 0.514444
        if 'ft' in u:
            return v * 0.3048
        return v

    @staticmethod
    def mm(v, u):
        return v * MM_PER_INCH if u.startswith('in') else v

    @staticmethod
    def hpa(v, u):
        if 'inhg' in u:
            return v * HPA_PER_INHG
        if 'mmhg' in u:
            return v * 1.3332239
        return v

    def apply(self, o, now=None):
        now = time.time() if now is None else now
        common = o.get('common_list') or []
        if not common and not any(k in o for k in ('rain', 'piezoRain', 'wh25')):
            return False

        def item(lst, ident):
            for e in lst or []:
                if str(e.get('id', '')).lower() == ident.lower():
                    m = split_measure(e.get('val', ''))
                    if m and not m[1] and e.get('unit'):
                        m = (m[0], str(e['unit']).lower())
                    return m
            return None
        r = self.reading
        for ident, key, conv in (('0x02', 'tempC', self.temp_c), ('0x07', 'humidity', None), ('0x0A', 'windDir', None),
                                 ('0x0B', 'windMS', self.speed_ms), ('0x0C', 'gustMS', self.speed_ms)):
            m = item(common, ident)
            if m:
                r[key] = conv(m[0], m[1]) if conv else m[0]
        for key in ('rain', 'piezoRain'):        # a tipping-bucket gauge, or the newer haptic one
            m = item(o.get(key), '0x0E')
            if m:
                r['rainRateMMH'] = self.mm(*m)
            m = item(o.get(key), '0x10')
            if m:
                r['rainTodayMM'] = self.mm(*m)
        wh = (o.get('wh25') or [{}])[0]
        p = split_measure(wh.get('rel') or wh.get('abs') or '')
        if p:
            r['pressureHPa'] = self.hpa(*p)
        _feels(r)
        lt = (o.get('lightning') or [{}])[0]
        if lt.get('distance'):
            self.has_lightning = True
            when = lt.get('timestamp') or lt.get('date') or ''
            key = '%s|%s|%s' % (lt.get('distance'), when, lt.get('count', ''))
            m = split_measure(lt['distance'])
            if m and key != self._last_key and self._last_key is not None:
                km = m[0] / MI_PER_KM if 'mi' in m[1] else m[0]
                self.strikes.append((now, km))
            self._last_key = key
            self.strikes = [s for s in self.strikes if now - s[0] <= 3600]
        return True


def davis_parse(o):
    """WeatherLink Live's current conditions (US units, rain in bucket tips) -> a reading, or None."""
    conds = ((o or {}).get('data') or {}).get('conditions') or []
    n, found = {}, False
    for c in conds:
        t = c.get('data_structure_type')
        if t == 1 and 'tempC' not in n:
            if c.get('temp') is not None:
                n['tempC'] = f_to_c(c['temp'])
                found = True
            n['humidity'] = c.get('hum')
            w = c.get('wind_speed_last', c.get('wind_speed_avg_last_1_min'))
            if w is not None:
                n['windMS'] = w / MPH_PER_MS
            if c.get('wind_speed_hi_last_10_min') is not None:
                n['gustMS'] = c['wind_speed_hi_last_10_min'] / MPH_PER_MS
            n['windDir'] = c.get('wind_dir_last')
            hi = c.get('thsw_index', c.get('heat_index'))
            if hi is not None and c.get('temp') is not None and c['temp'] >= 80:
                n['feelsC'] = f_to_c(hi)
            elif c.get('wind_chill') is not None:
                n['feelsC'] = f_to_c(c['wind_chill'])
            tip = {2: 0.2, 3: 0.1, 4: 0.001 * MM_PER_INCH}.get(c.get('rain_size') or 1, 0.01 * MM_PER_INCH)
            if c.get('rain_rate_last') is not None:
                n['rainRateMMH'] = c['rain_rate_last'] * tip
            if c.get('rainfall_daily') is not None:
                n['rainTodayMM'] = c['rainfall_daily'] * tip
        elif t == 3 and c.get('bar_sea_level') is not None:
            n['pressureHPa'] = c['bar_sea_level'] * HPA_PER_INHG
            found = True
    return {k: v for k, v in n.items() if v is not None} if found else None


def _get_json(url, timeout=8):
    with urllib.request.urlopen(urllib.request.Request(url, headers={'User-Agent': UA}), timeout=timeout) as r:
        return json.loads(r.read().decode('utf-8', 'replace'))


class PolledStation(Station):
    interval = 30

    def __init__(self, host, on_change=None):
        super().__init__(on_change)
        self.host = host.strip()

    def url(self):
        raise NotImplementedError

    def ingest(self, o):
        raise NotImplementedError

    def _run(self):
        while not self._stop.is_set():
            try:
                if self.ingest(_get_json(self.url())):
                    self.last_heard, self.problem = time.time(), ''
                else:
                    self.problem = 'The station answered, but without readings.'
            except Exception as e:
                self.problem = "Couldn't reach %s (%s)." % (self.host or 'the station', e.__class__.__name__)
            self._changed()
            self._stop.wait(self.interval)


class EcowittStation(PolledStation):
    name = 'Ecowitt'

    def __init__(self, host, on_change=None):
        super().__init__(host, on_change)
        self.state = EcowittState()

    @property
    def lightning(self):
        return self.state.has_lightning

    def url(self):
        return 'http://%s/get_livedata_info?' % self.host

    def ingest(self, o):
        ok = self.state.apply(o)
        self.reading, self.strikes = self.state.reading, self.state.strikes
        return ok


class DavisStation(PolledStation):
    name = 'Davis WeatherLink Live'
    interval = 10

    def url(self):
        return 'http://%s/v1/current_conditions' % self.host

    def ingest(self, o):
        n = davis_parse(o)
        if n is None:
            return False
        self.reading = n
        return True


# ---- Tempest online (the owner's token, from tempestwx.com ▸ Settings ▸ Data Authorizations)

def tempest_observation(o, now=None):
    """observations/station/<id> -> (reading, strikes, station name) or None. Metric whatever the owner displays."""
    now = time.time() if now is None else now
    obs = (o or {}).get('obs') or []
    if not obs or not isinstance(obs[0], dict):
        return None
    ob = obs[0]
    r = {'tempC': ob.get('air_temperature'), 'humidity': ob.get('relative_humidity'), 'windMS': ob.get('wind_avg'),
         'gustMS': ob.get('wind_gust'), 'windDir': ob.get('wind_direction'),
         'pressureHPa': ob.get('sea_level_pressure', ob.get('barometric_pressure', ob.get('station_pressure'))),
         'rainTodayMM': ob.get('precip_accum_local_day')}
    if ob.get('precip') is not None:
        r['rainRateMMH'] = ob['precip'] * 60               # rain in the last minute
    r = {k: v for k, v in r.items() if v is not None}
    if r.get('tempC') is not None:
        r['feelsC'] = ob.get('feels_like') if ob.get('feels_like') is not None else feels_like(r['tempC'], r.get('humidity'), r.get('windMS'))
    strikes = []
    if ob.get('lightning_strike_last_epoch') and ob.get('lightning_strike_last_distance') is not None:
        if now - ob['lightning_strike_last_epoch'] < 3600:
            strikes = [(ob['lightning_strike_last_epoch'], float(ob['lightning_strike_last_distance']))]
    if r.get('tempC') is None and r.get('windMS') is None:
        return None
    return r, strikes, o.get('station_name') or o.get('public_name')


class TempestOnline(Station):
    name = 'Tempest'
    lightning = True
    interval = 60                                           # at most one request a minute (personal use)

    def __init__(self, station_id, token, on_change=None):
        super().__init__(on_change)
        self.station_id, self.token = str(station_id).strip(), token.strip()

    def _run(self):
        while not self._stop.is_set():
            if not self.station_id or not self.token:
                self.problem = 'Add the station ID and an access token in Settings.'
            else:
                try:
                    o = _get_json('https://swd.weatherflow.com/swd/rest/observations/station/%s?%s'
                                  % (urllib.parse.quote(self.station_id), urllib.parse.urlencode({'token': self.token})))
                    st = (o.get('status') or {})
                    if st.get('status_code'):
                        self.problem = 'Tempest says: %s' % (st.get('status_message') or 'error %s' % st['status_code'])
                    else:
                        got = tempest_observation(o)
                        if got:
                            self.reading, self.strikes, name = got
                            self.name = name or 'Tempest'
                            self.last_heard, self.problem = time.time(), ''
                        else:
                            self.problem = 'Tempest sent no observation for that station yet.'
                except Exception as e:
                    self.problem = "Couldn't reach Tempest's service (%s)." % e.__class__.__name__
            self._changed()
            self._stop.wait(self.interval)


# ---- the access token lives in the desktop's keyring (Secret Service), never in the settings file

_SCHEMA = None


def _secret():
    global _SCHEMA
    import gi
    gi.require_version('Secret', '1')
    from gi.repository import Secret
    if _SCHEMA is None:
        _SCHEMA = Secret.Schema.new('com.macsboost.boostbar.tempest', Secret.SchemaFlags.NONE,
                                    {'account': Secret.SchemaAttributeType.STRING})
    return Secret


def keyring_available():
    try:
        _secret()
        return True
    except Exception:
        return False


def get_token():
    try:
        Secret = _secret()
        return Secret.password_lookup_sync(_SCHEMA, {'account': 'access-token'}, None) or ''
    except Exception:
        return ''


def set_token(value):
    """Saves (or with an empty value, removes) the token; False if there's no keyring to keep it in."""
    try:
        Secret = _secret()
        v = (value or '').strip()
        if not v:
            Secret.password_clear_sync(_SCHEMA, {'account': 'access-token'}, None)
            return True
        return bool(Secret.password_store_sync(_SCHEMA, {'account': 'access-token'}, Secret.COLLECTION_DEFAULT,
                                               'BoostBar Tempest access token', v, None))
    except Exception:
        return False


def make(prefs, on_change=None):
    """The station the settings ask for, started; None for none."""
    kind = prefs.get('weather_station', 'none')
    s = None
    if kind == 'tempest':
        s = TempestStation(on_change)
    elif kind == 'tempest_online':
        s = TempestOnline(prefs.get('weather_tempest_id', ''), get_token(), on_change)
    elif kind == 'ecowitt' and prefs.get('weather_station_host'):
        s = EcowittStation(prefs['weather_station_host'], on_change)
    elif kind == 'davis' and prefs.get('weather_station_host'):
        s = DavisStation(prefs['weather_station_host'], on_change)
    if s:
        s.start()
    return s
