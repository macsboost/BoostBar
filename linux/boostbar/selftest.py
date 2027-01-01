"""`boostbar --selftest`: the parsers, version comparison and notes cleanup, plus one real reading of this computer.
`boostbar --snapshot DIR`: draws the bar, the tray icon and a hover chart to PNGs from made-up readings (CI looks at
them). `boostbar --snapshot-ui DIR`: the same for the Settings pages, through GTK (needs a display; CI uses Xvfb)."""
import json
import os
import sys
import time

from . import alerts, corners, dbus_api, lights, logfile, monitors, prefs, radar, updater, weather


def selftest():
    checks, fails = 0, []

    def expect(ok, what):
        nonlocal checks
        checks += 1
        if not ok:
            fails.append(what)

    # Keep Awake comes back after a restart of BoostBar: on stays on, a timer keeps what it has left, and a timer that
    # ran out in the meantime (or Keep Awake turned off) stays off.
    from . import power
    expect(power.resume(False, None, 1000.0) == (False, None), 'Keep Awake off stays off')
    expect(power.resume(False, 1600.0, 1000.0) == (False, None), 'off stays off even with a time saved')
    expect(power.resume(True, None, 1000.0) == (True, None), 'Keep Awake on comes back on')
    expect(power.resume(True, 1600.0, 1000.0) == (True, 10.0), 'a timer keeps its time left')
    expect(power.resume(True, 995.0, 1000.0) == (False, None), 'a timer that ran out stays off')
    expect(power.resume(True, 1000.0, 1000.0) == (False, None), 'a timer ending now is off')
    expect(prefs.DEFAULTS['keep_awake_on'] is False and prefs.DEFAULTS['keep_awake_until'] is None, 'Keep Awake starts off')

    a = monitors.CPU.parse('cpu  100 0 50 800 50 0 0 0 0 0\ncpu0 1 2 3 4\n')
    expect(a == dict(user=100, system=50, idle=850, steal=0), 'CPU.parse')
    expect(abs(sum(v for k, v in monitors.CPU.parse('cpu  200 0 100 900 50 0 0 0').items()) - 1250) < 1e-9, 'CPU totals')
    total, used, swap = monitors.Memory.parse('MemTotal: 1000 kB\nMemFree: 100 kB\nMemAvailable: 400 kB\nSwapTotal: 50 kB\nSwapFree: 20 kB\n')
    expect((total, used, swap) == (1024000, 614400, 30720), 'Memory.parse')
    net = ('Inter-|\n face |\n    lo: 999 1 0 0 0 0 0 0 999 1 0 0 0 0 0 0\n'
           '  eth0: 1000 1 0 0 0 0 0 0 2000 1 0 0 0 0 0 0\n  wlan0: 500 1 0 0 0 0 0 0 30 1 0 0 0 0 0 0\n')
    expect(monitors.Network.parse(net, lambda n: n == 'lo') == (1500, 2030), 'Network.parse skips lo')
    disk = '   8       0 sda 10 0 100 0 20 0 200 0 0 0 0\n   8       1 sda1 10 0 100 0 20 0 200 0 0 0 0\n'
    expect(monitors.Disk.parse(disk, {'sda'}) == (100 * 512, 200 * 512), 'Disk.parse whole disks only')
    expect(monitors.fmt_bytes(1234567, True) == '1.2 MB/s', 'fmt_bytes')
    expect(monitors.fmt_rate_short(15300) == '15K', 'fmt_rate_short')
    for a_, b_, want in (('1.3.148', '1.3.147', True), ('1.3.147', '1.3.148', False), ('1.3.147', '1.3.147', False),
                         ('1.10.0', '1.9.9', True), ('1.3', '1.3.0', False), ('1.3.148-beta', '1.3.147', True)):
        expect(updater.is_newer(a_, b_) == want, 'is_newer(%s, %s)' % (a_, b_))
    expect(updater.plain_notes("## What's Changed\n* Fix in https://x/y\n\n**Full Changelog**: https://x") == 'Fix in', 'plain_notes')
    expect(updater.plain_notes('A **hat** on the [eyes](https://x).') == 'A hat on the eyes.', 'plain_notes links')
    import tempfile
    with tempfile.TemporaryDirectory() as d_:
        lst = os.path.join(d_, 'boostbar.list')
        with open(lst, 'w') as f_:
            f_.write('deb [signed-by=/etc/apt/keyrings/boostbar.gpg] https://macsboost.github.io/BoostBar/apt stable main\n')
        st = updater.apt_channel(lst)
        with open(lst, 'w') as f_:
            f_.write('deb [signed-by=/etc/apt/keyrings/boostbar.gpg] https://macsboost.github.io/BoostBar/apt beta main\n')
        expect(st == 'stable' and updater.apt_channel(lst) == 'beta' and updater.deb_newer('1.3.166', '1.3.166~beta3'),
               'apt channel from the sources line, and a release outranks its betas')
    assets = [{'name': 'BoostBar.zip', 'browser_download_url': 'z'}, {'name': 'other_1.3.150_amd64.deb', 'browser_download_url': 'x'},
              {'name': 'boostbar_1.3.149_amd64.deb', 'browser_download_url': 'old'},
              {'name': 'boostbar_1.3.150_amd64.deb.sha256', 'browser_download_url': 's'},
              {'name': 'boostbar_1.3.150_amd64.deb', 'browser_download_url': 'right'}]
    expect(updater.pick_deb(assets, '1.3.150') == 'right', 'pick_deb takes boostbar_<version>_amd64.deb')
    expect(updater.pick_deb(assets[:4], '1.3.150') is None and updater.pick_deb(None, '1') is None,
           'pick_deb offers no stray .deb (the release page instead)')
    expect(updater.pick_deb(assets + [{'name': 'boostbar_1.3.150_arm64.deb', 'browser_download_url': 'arm'}], '1.3.150', 'arm64') == 'arm',
           'pick_deb by kind of PC')
    for a_, b_, want in (('1.3.149~beta2', '1.3.149~beta1', True), ('1.3.149', '1.3.149~beta9', True), ('1.3.149~beta10', '1.3.149~beta9', True),
                         ('1.3.149~beta1', '1.3.149', False), ('1.3.150~beta1', '1.3.149', True), ('1.3.149', '1.3.149', False)):
        expect(updater.deb_newer(a_, b_) == want, 'deb_newer(%s, %s)' % (a_, b_))
    pk = 'Package: boostbar\nVersion: 1.3.149~beta1\n\nPackage: other\nVersion: 9\n\nPackage: boostbar\nVersion: 1.3.149~beta3\n'
    expect(updater.newest_in_packages(pk) == '1.3.149~beta3' and updater.newest_in_packages('') is None, 'newest_in_packages')
    expect(weather.describe(95) == ('Thunderstorm', 'storm') and weather.describe(None)[1] == 'cloud', 'weather codes')

    # alerts: CPU must stay busy for the minute; battery trips at once off power; a tripped one clears with room to spare
    clock = [0.0]
    store = {'alerts': {}, 'alert_notify': True}
    ac = alerts.AlertCenter(store, clock=lambda: clock[0])
    raised = []
    ac.on_raise = lambda k, m, n: raised.append((k, n))
    for t in range(0, 62):
        clock[0] = t
        ac.evaluate(0.95, 'normal', 50, 80, True, ('/', 0.5, 5e10), 0)
    expect([k for k, _ in ac.active] == ['cpu'] and raised == [('cpu', True)], 'CPU alert after a minute')
    clock[0] = 70
    ac.evaluate(0.85, 'normal', 50, 80, True, ('/', 0.5, 5e10), 0)
    expect([k for k, _ in ac.active] == ['cpu'], 'CPU alert holds until 10 points under')
    clock[0] = 71
    ac.evaluate(0.10, 'normal', 50, 12, False, ('/', 0.05, 1e9), 0)
    expect(sorted(k for k, _ in ac.active) == ['battery', 'disk'], 'battery and disk trip at once')
    expect(alerts.memory_pressure(0.03, '/nonexistent') == 'critical' and alerts.memory_pressure(0.5, '/nonexistent') == 'normal',
           'memory pressure from available memory')
    # hot corners
    r = (0, 0, 1920, 1080)
    expect(corners.corner_of(0, 0, r) == 'top_left' and corners.corner_of(1919, 1079, r) == 'bottom_right'
           and corners.corner_of(900, 0, r) is None and corners.corner_of(1919, 2, r) == 'top_right', 'corner_of')
    expect(set(prefs.default_corners().values()) == {'keep_awake', 'screensaver'}, 'default corners')
    # the eyes: bloodshot while Keep Awake is on, whatever the mood, and only then
    try:
        import cairo
    except ImportError:
        cairo = None
    if cairo:
        from . import render

        def reds(on, mood, alarmed=False):
            st = _Fake()
            st.keep_awake.on, st.eyes.mood, st.eyes.hat = on, mood, False
            if alarmed:
                st.eyes.alarm()
            surf = cairo.ImageSurface(cairo.FORMAT_ARGB32, 160, 80)
            cr = cairo.Context(surf)
            cr.scale(4, 4)
            render.Strip(st).draw_eyes(cr, 2, 1, 34, 18)
            surf.flush()
            d = surf.get_data()                 # B, G, R, A
            return sum(d[i + 2] > 190 and d[i] < 215 and d[i + 1] < 215 and d[i + 2] - d[i] > 35 for i in range(0, len(d), 4))
        for mood in ('normal', 'stressed', 'sleepy'):
            expect(reds(True, mood) > 300 and reds(False, mood) == 0, 'bloodshot eyes with Keep Awake on, clear with it off (%s)' % mood)
        expect(reds(True, 'normal', True) > reds(False, 'normal', True) + 300, 'bloodshot eyes with Keep Awake on during an alert')
    # lights: every pattern runs and keeps brightness in range
    for pat, _ in lights.PATTERNS:
        e = lights.LightsEngine()
        e.pattern = pat
        e.resize(40)
        for _ in range(120):
            e.step(1 / 30.0)
        expect(all(0 <= l.b <= 1.0001 for l in e.leds) and len(e.leds) == 40, 'lights pattern ' + pat)
    e = lights.LightsEngine()
    e.pattern, e.palette = 'steady', 'warm'
    expect(not e.moving, 'steady warm lights need no frames')
    # hanging: eases in and out and is done on time; the string reels out from its first bulb
    expect(lights.ease(0) == 0 and lights.ease(1) == 1 and abs(lights.ease(0.5) - 0.5) < 1e-9 and lights.ease(0.05) < 0.01
           and abs(lights.ease(0.3) + lights.ease(0.7) - 1) < 1e-9, 'hanging eases in and out')
    out, half, gone = lights.reel(20, 1.0), lights.reel(20, 0.5), lights.reel(20, 0.0)
    expect(all(p is not None and abs(p[0] - i) < 1e-9 and p[1] == 0 for i, p in enumerate(out))
           and all(p is None for p in gone) and sum(p is not None for p in half) == 10
           and half[-1][0] == 9 and half[-1][1] > half[-3][1] >= 0, 'the string reels out from its first bulb, the end sagging')

    # radar: the four tiles around a place, and RainViewer's frame list
    t = radar.tiles_for(33.7, -78.9)
    expect([(a_[0], a_[1]) for a_ in t] == [(17, 25), (18, 25), (17, 26), (18, 26)] and all(-256 < a_[2] <= 0 or 0 < a_[2] < 256 for a_ in t),
           'radar tiles around Myrtle Beach')
    maps = {'host': 'https://h', 'radar': {'past': [{'time': 1000 + 600 * i, 'path': '/p%d' % i} for i in range(13)]}}
    fl = radar.frame_list(maps)
    expect(len(fl) == 6 and fl[-1] == ('https://h/p12', 0) and fl[0][1] == 50 and radar.frame_list({}) == [], 'radar frame list')
    # radar zoom: Automatic closes in with rain; tiles stop at zoom 7, so the tightest view is fewer pixels, scaled up
    # the OpenStreetMap base map: a tiny vector tile (a city point and a water square) decodes, the scale matches,
    # and the radar window's page is packaged with a boot line that can't close its script tag
    import base64
    from . import osm_map, radar_window
    tl = osm_map.decode(base64.b64decode('GkIKBXBsYWNlEg8SBAAAAQEYASIFCYAggBAaBWNsYXNzGgRuYW1lIgYKBGNpdHkiDgoMTXlydGxlIEJlYWNoKIAgeAIaIAoFd2F0ZXISEhgDIg4JAAAayAEAAMgBxwEAByiAIHgC'))
    pl = tl.get('place', (0, []))[1]
    wa = tl.get('water', (0, []))[1]
    expect(pl and pl[0][1].get('name') == 'Myrtle Beach' and pl[0][2] == [[(2048, 1024)]] and wa and wa[0][0] == 3
           and len(wa[0][2][0]) == 4, 'map tiles decode')
    zf = osm_map.zoom(420000, 368, 33.69)
    across = (osm_map.world(33.69, -78.0, zf)[0] - osm_map.world(33.69, -78.89, zf)[0]) / 368 * 420000
    expect(6 < zf < 7 and abs(across - 82300) < 2000, 'map scale (%.0f m)' % across)
    expect('bbUpdate' in radar_window._page() and '</' not in radar_window.boot_script({'place': '</script>'}).split('=', 1)[1],
           'radar window page')
    class _W:                                   # the radar's Automatic zoom reads the weather like this
        kind, alerts, days, now, minutes_to_rain, next_hour_pop = 'rain', [], [], {}, None, None
    from .app import radar_width
    expect(radar_width('auto', _W()) == radar.METERS['close'], 'radar zoom follows the weather')
    expect(radar.width_for('auto', 'clear') == 420000 and radar.width_for('auto', 'raining') == 80500
           and radar.width_for('wide', 'raining') == 805000, 'radar zoom setting')
    z1, n1 = radar.zoom_for(420000, 33.7)
    z2, n2 = radar.zoom_for(40250, 33.7)
    expect(3 <= z1 <= 7 and 128 <= n1 <= 256 and z2 == 7 and n2 < 64, 'radar tile zoom for each width (%d/%d, %d/%d)' % (z1, n1, z2, n2))
    # forecast days and severe weather alerts
    days = weather.parse_days({'time': ['2026-12-09', '2026-12-10'], 'weather_code': [3, 61], 'temperature_2m_max': [60.1, 55],
                               'temperature_2m_min': [44, 40], 'precipitation_probability_max': [10, 80]})
    expect(days == [('Today', 3, 60.1, 44, 10), ('Thu', 61, 55, 40, 80)] and weather.parse_days({}) == [], 'forecast days')
    al = weather.parse_alerts({'features': [{'properties': {'event': 'Flood Watch', 'severity': 'Moderate'}},
                                            {'properties': {'event': 'Tornado Warning', 'severity': 'Extreme'}},
                                            {'properties': {'event': 'Flood Watch', 'severity': 'Moderate'}}]})
    expect(al == ['Tornado Warning', 'Flood Watch'] and weather.parse_alerts(None) == [], 'severe weather alerts')
    # weather stations, the forecast sources' helpers and the tile ladder (ports of the Mac's)
    from . import stations, wxmodel
    ts = stations.TempestState()
    obs = {'type': 'obs_st', 'serial_number': 'ST-1', 'obs': [[1765550000, 1.0, 3.2, 9.0, 220, 3, 1015.2, 21.5, 64, 0, 0, 0, 0.5, 1, 0, 0, 2.6, 1]]}
    ok = ts.apply(json.dumps(obs), now=1765550000)
    ts.apply(json.dumps({'type': 'evt_strike', 'evt': [1765550030, 12, 3000]}), now=1765550040)
    expect(ok and ts.reading['tempC'] == 21.5 and ts.reading['gustMS'] == 9.0 and abs(ts.reading['rainRateMMH'] - 30) < 1e-9
           and ts.strikes == [(1765550030, 12.0)] and not stations.TempestState(only={'ST-9'}).apply(json.dumps(obs)), 'tempest packets')
    ec = stations.EcowittState()
    eco = {'common_list': [{'id': '0x02', 'val': '68.0', 'unit': 'F'}, {'id': '0x07', 'val': '50%'}, {'id': '0x0B', 'val': '22.37 mph'}],
           'rain': [{'id': '0x0E', 'val': '0.10 in/Hr'}], 'wh25': [{'rel': '29.92 inHg'}]}
    expect(ec.apply(eco) and abs(ec.reading['tempC'] - 20) < 0.01 and abs(ec.reading['windMS'] - 10) < 0.01
           and abs(ec.reading['rainRateMMH'] - 2.54) < 0.01 and abs(ec.reading['pressureHPa'] - 1013.2) < 0.2, 'ecowitt readings')
    dv = stations.davis_parse({'data': {'conditions': [{'data_structure_type': 1, 'temp': 50, 'hum': 70, 'wind_speed_last': 10,
                                                        'rain_size': 1, 'rain_rate_last': 10}, {'data_structure_type': 3, 'bar_sea_level': 30.0}]}})
    expect(dv and abs(dv['tempC'] - 10) < 0.01 and abs(dv['rainRateMMH'] - 2.54) < 0.01 and abs(dv['pressureHPa'] - 1015.9) < 0.2, 'davis readings')
    got = stations.tempest_observation({'station_name': 'Home', 'obs': [{'air_temperature': 5.0, 'wind_avg': 2.0, 'precip': 0.02}]})
    expect(got and got[0]['tempC'] == 5.0 and abs(got[0]['rainRateMMH'] - 1.2) < 1e-9 and got[2] == 'Home', 'tempest online')
    expect(weather.kind_from_text('Chance Showers And Thunderstorms') == 'storm' and weather.kind_from_text('Mostly Sunny') == 'partly'
           and weather.kind_from_text('Patchy Fog') == 'fog' and weather.in_us(33.7, -78.9) and not weather.in_us(51.5, -0.1), 'weather service words')
    expect(weather.minutes_to_rain({'time': [1000, 1900, 2800], 'precipitation': [0, 0, 0.4]}, now=1000) == 30
           and weather.minutes_to_rain({'time': [1000], 'precipitation': [0]}, now=1000) is None, 'minutes to rain')
    lad = wxmodel.Ladder()
    calm = {'tempC': 20, 'windMS': 3, 'gustMS': 5, 'kind': 'clear', 'isDay': True}
    t0 = lad.evaluate(calm, 1000, now=1000)
    gusty = dict(calm, gustMS=20)                                  # 45 mph
    t1 = lad.evaluate(gusty, 1100, now=1100)
    t2 = lad.evaluate(calm, 1200, now=1200)                        # calm again, but the hold keeps it up
    t3 = lad.evaluate(calm, 2000, now=2000)                        # and lets go after ten minutes
    tw = wxmodel.Ladder().evaluate(calm, 1000, alerts=[{'event': 'Tornado Warning', 'expires': None}, {'event': 'Flood Watch', 'expires': None}], now=1000)
    tl = wxmodel.Ladder().evaluate(calm, 1000, strikes=[(990, 8.0)], has_lightning=True, now=1000)
    tp = wxmodel.Ladder().evaluate(calm, 1000, temperature_only=True, alerts=[{'event': 'Tornado Warning', 'expires': None}], now=1000)
    expect(t0.rung == 'baseline' and t0.text == '68°' and t1.rung == 'wind' and t1.text == '45' and t2.rung == 'wind'
           and t3.rung == 'baseline' and tw.rung == 'warning' and tw.text == 'TOR' and tw.dot and tl.rung == 'lightning'
           and tl.text == '5mi' and tp.rung == 'baseline' and tp.dot
           and wxmodel.Ladder().evaluate(calm, 0, now=7200).dim, 'weather tile ladder')
    # the bar: order, styles and the gauge
    from . import render
    st = _Fake()
    strip = render.Strip(st)
    w_slim = strip.layout()
    expect([k for k, _, _ in strip.pieces] == ['eyes', 'awake', 'network', 'disk', 'battery', 'cpu', 'gpu', 'memory', 'temperature', 'gauge', 'weather', 'clipbridge', 'lights'],
           'bar order: %s' % [k for k, _, _ in strip.pieces])
    st.prefs.update(order=['weather', 'cpu', 'eyes'] + [k for k in st.prefs['order'] if k not in ('weather', 'cpu', 'eyes')], memory_style='bar', stacked_labels=False)
    w_bar = strip.layout()
    expect([k for k, _, _ in strip.pieces][:4] == ['weather', 'cpu', 'eyes', 'awake'] and w_bar != w_slim, 'bar reorder and styles change the layout')
    st.prefs['gauge_reads'] = 'memory'
    expect(abs(strip.gauge_value() - st.memory.fraction) < 1e-9 and 0 <= render.Strip(_Fake()).gauge_value() <= 1, 'boost gauge value')
    import tempfile
    with tempfile.TemporaryDirectory() as d_:
        old = prefs.Prefs(os.path.join(d_, 's.json'))
        old.values['order'] = ['eyes', 'cpu', 'weather']        # saved before the gauge existed
        old.save()
        expect(prefs.Prefs(os.path.join(d_, 's.json'))['order'][-2:] == ['gauge', 'weather'] and len(prefs.Prefs(os.path.join(d_, 's.json'))['order']) == len(prefs.PIECES),
               'an older saved order gains the new pieces')
        lp = os.path.join(d_, 'log', 'boostbar.log')
        logfile.log('x' * 100, lp)
        with open(lp, 'a') as f:
            f.write('y' * (logfile.LIMIT + 1))
        logfile.log('after', lp)
        expect(os.path.getsize(lp) < 200 and os.path.exists(os.path.join(d_, 'log', 'boostbar.old.log')), 'the log rotates at 1 MB')

    # the top bar's D-Bus payload: its keys and types, and it survives JSON both ways
    st = _Fake()
    d = dbus_api.payload(st, st.prefs)
    expect(dbus_api.check_payload(d) == [], 'D-Bus payload shape: %s' % dbus_api.check_payload(d))
    st.thermal.cpu = None
    expect(dbus_api.check_payload(dbus_api.payload(st, st.prefs)) == [], 'D-Bus payload without a temperature')
    back = __import__('json').loads(dbus_api.to_json(d))
    expect(back['show']['eyes'] is True and back['network']['history'][0][1] >= 0 and len(back['cpu']['history']) == dbus_api.HISTORY,
           'D-Bus payload round trip')
    expect(dbus_api.check_payload({'v': 1}) != [], 'check_payload catches a bad payload')
    expect('<signal name="Readings">' in dbus_api.XML and all(a.isidentifier() for a in dbus_api.ACTIONS), 'D-Bus interface XML')

    # December 2026: the paperclip's states, drawn on the 24-point grid, and the words that go with them
    try:
        import cairo
        from . import clipbridge_host
        clipbridge_host._import()
        from clipbridge import clipart

        def alphas(fn, size=48):
            surf = cairo.ImageSurface(cairo.FORMAT_ARGB32, size, size)
            cr = cairo.Context(surf)
            cr.scale(size / 24.0, size / 24.0)
            fn(cr)
            surf.flush()
            data, stride = surf.get_data(), surf.get_stride()
            return lambda gx, gy: data[int(gy * size / 24.0) * stride + int(gx * size / 24.0) * 4 + 3]
        white, dim, grn = (1, 1, 1, 1), (1, 1, 1, 0.45), clipart.green() + (1,)
        wire = alphas(lambda cr: clipart.wire(cr, white))
        heavy = alphas(lambda cr: clipart.ready(cr, grn))
        half = alphas(lambda cr: clipart.filling(cr, dim, grn, 0.5))
        bang = alphas(lambda cr: clipart.bang(cr, clipart.amber() + (1,)))
        expect(wire(8, 12) > 200 and wire(9.4, 12) == 0 and wire(12, 12) == 0, 'the wire clip: a line, open between the loops')
        expect(heavy(8, 12) > 200 and heavy(9.4, 12) > 200 and heavy(14.8, 12) > 200, 'the heavy clip is filled between the loops')
        expect(heavy(10.5, 12) == 0 and heavy(13.5, 12) == 0 and heavy(12, 12) > 200, 'the heavy clip: the inner loop is a see-through line')
        expect(all(heavy(x, y) == 0 for x in (5.5, 18.5) for y in (4, 12, 20)) and heavy(12, 1) == 0 and heavy(12, 22.6) == 0,
               'the heavy clip stays in the 8-wide slot')
        expect(half(9.4, 17) > 200 and half(9.4, 9) == 0 and 60 < half(8, 9) < 160, 'half a transfer: heavy below, the dim wire above')
        expect(bang(12, 9) > 200 and bang(12, 19) > 200 and bang(12, 16.3) == 0 and bang(8, 12) == 0 and bang(16, 12) == 0,
               'the "!": a line and a dot in the middle of the slot')
        nd = {'direction': 'out', 'size': 6500000, 'peers': [{'id': 'a', 'name': 'Shop PC', 'why': 'too big for bluetooth'}]}
        expect(clipart.not_delivered_text(nd, lambda n: '6.2 MB') ==
               "Didn't reach Shop PC: 6.2 MB is too big for Bluetooth. Put both on the same network.", 'the words for a copy too big for Bluetooth')
        expect(clipart.state(True, nd, (0.5, 'send'), True) == 'paused' and clipart.state(False, nd, (0.5, 'send'), True) == 'bang'
               and clipart.state(False, None, (0.5, 'send'), True) == 'filling' and clipart.state(False, None, None, True) == 'ready'
               and clipart.state(False, None, (0.5, 'send'), True, True) == 'ready' and clipart.state(False, None, None, False) == 'wire',
               'which paperclip shows when several apply')
    except Exception as e:
        expect(False, 'the paperclip states raised %r' % e)

    # one real reading of this computer: nothing may throw
    ms = [monitors.CPU(), monitors.Memory(), monitors.Network(), monitors.Disk(), monitors.Battery(), monitors.Thermal(), monitors.GPU()]
    try:
        for m in ms:
            m.sample()
        time.sleep(0.5)
        for m in ms:
            m.sample()
        expect(0 <= ms[0].total <= 1 and ms[1].total > 0, 'real CPU and memory readings')
    except Exception as e:
        expect(False, 'real readings raised %r' % e)
    print('Readings here: CPU %.0f%%, memory %.1f of %.1f GB, battery %s, temperature %s, GPU %s' % (
        ms[0].total * 100, ms[1].used / 1e9, ms[1].total / 1e9, ms[4].percent, ms[5].cpu, ms[6].name))
    for f in fails:
        print('FAIL', f)
    print('self-test: all %d checks passed' % checks if not fails else 'self-test: %d of %d checks FAILED' % (len(fails), checks))
    return 0 if not fails else 1


class _Fake:
    """Made-up readings for the snapshots."""

    def __init__(self):
        import math
        import random
        from collections import deque
        from .prefs import DEFAULTS
        from .render import Eyes
        random.seed(4)
        n = 120
        self.prefs = dict(DEFAULTS, weather_lat=33.7, weather_lon=-78.9, weather_place='Myrtle Beach, SC')

        class O:
            pass
        self.cpu = O()
        self.cpu.history = deque([(0.15 + 0.12 * math.sin(i / 7) ** 2, 0.05 + 0.04 * random.random()) for i in range(n)])
        self.cpu.total, self.cpu.user, self.cpu.system, self.cpu.cores = 0.31, 0.24, 0.07, 8
        self.memory = O()
        self.memory.total, self.memory.used, self.memory.swap_used = 16e9, 9.3e9, 0.4e9
        self.memory.fraction = self.memory.used / self.memory.total
        self.memory.history = deque([0.55 + 0.03 * math.sin(i / 15) for i in range(n)])
        self.network = O()
        self.network.history = deque([(abs(math.sin(i / 5)) * 60e3 * random.random(), abs(math.sin(i / 9)) * 900e3 * random.random()) for i in range(n)])
        self.network.up, self.network.down = self.network.history[-1]
        self.network.peak = max(max(u, d) for u, d in self.network.history)
        self.disk = O()
        self.disk.read, self.disk.write = 2e6, 0
        self.disk.history = deque([(0, 0)] * n)
        self.battery = O()
        self.battery.percent, self.battery.charging, self.battery.on_power, self.battery.watts = 76, True, True, 18.2
        self.battery.history = deque([70 + i / 20 for i in range(n)])
        self.thermal = O()
        self.thermal.cpu = 46.0
        self.thermal.history = deque([43 + 3 * math.sin(i / 10) for i in range(n)])
        self.gpu = O()
        self.gpu.available, self.gpu.utilization, self.gpu.name = True, 0.22, 'AMD GPU'
        self.gpu.history = deque([0.2 + 0.1 * math.sin(i / 6) for i in range(n)])
        self.weather = O()
        self.weather.configured, self.weather.kind, self.weather.is_day, self.weather.text = True, 'partly', True, '74°'
        self.eyes = Eyes()
        self.eyes.pointer = (200, 40)
        self.prefs['lights_on'] = True
        self.keep_awake = O()
        self.keep_awake.on = True
        self.alerts = O()
        self.alerts.active = [('cpu', 'CPU above 90% for over 1 min')]

        class Clip:                         # ClipBridge's paperclip, as the bar draws it
            shows_piece = True

            def piece_width(self):
                return 8

            def draw(self, cr, x, y, w, h):
                from .clipbridge_host import paperclip
                paperclip(cr, x, y + h / 2 - 9, (0.92, 0.92, 0.92, 1))
        self.clipbridge = Clip()


def snapshot(out):
    import cairo
    from . import render
    os.makedirs(out, exist_ok=True)
    st = _Fake()
    strip = render.Strip(st)
    w = strip.layout()
    for scale, name in ((2, 'bar@2x.png'), (1, 'bar.png')):
        surf = cairo.ImageSurface(cairo.FORMAT_ARGB32, int(w * scale) + 20 * scale, int(render.H * scale) + 20 * scale)
        cr = cairo.Context(surf)
        cr.set_source_rgb(0.32, 0.45, 0.62)   # a desktop-ish background
        cr.paint()
        cr.scale(scale, scale)
        cr.translate(10, 10)
        strip.draw(cr)
        surf.write_to_png(os.path.join(out, name))
    render.tray_icon(os.path.join(out, 'tray.png'), 0.31, 0.58, 0.4)
    # the other styles: numbers, graphs, no stacked labels, sleepy eyes in a Santa hat, the gauge on memory
    st2 = _Fake()
    st2.prefs.update(network_style='text', cpu_style='slim', gpu_style='graph', memory_style='bar', gauge_reads='memory')
    st2.eyes.mood, st2.eyes.hat = 'sleepy', True
    st3 = _Fake()
    st3.prefs.update(network_style='slim', stacked_labels=False, order=['weather', 'gauge', 'eyes', 'cpu', 'memory', 'network', 'disk', 'battery', 'gpu', 'temperature'])
    st3.eyes.mood = 'stressed'
    st3.keep_awake.on = False
    surf = cairo.ImageSurface(cairo.FORMAT_ARGB32, 900, 140)
    cr = cairo.Context(surf)
    cr.set_source_rgb(0.32, 0.45, 0.62)
    cr.paint()
    cr.scale(2, 2)
    for i, s_ in enumerate((st2, st3)):
        sp = render.Strip(s_)
        sp.layout()
        cr.save()
        cr.translate(10, 6 + i * 34)
        sp.draw(cr)
        cr.restore()
    surf.write_to_png(os.path.join(out, 'bar_styles.png'))
    # the paperclip's looks: linked by network (white), Bluetooth alone (blue), a copy to paste (green), mid-transfer
    from .clipbridge_host import paperclip, transfer_bar
    surf = cairo.ImageSurface(cairo.FORMAT_ARGB32, 4 * 80 * 3, 26 * 3)
    cr = cairo.Context(surf)
    cr.set_source_rgb(0.13, 0.13, 0.13)
    cr.paint()
    cr.scale(3, 3)
    for k, rgba in enumerate([(0.92, 0.92, 0.92, 1), (0.24, 0.76, 1.0, 1), (0.20, 0.78, 0.35, 1), (0.92, 0.92, 0.92, 1)]):
        x = k * 80 + 20
        paperclip(cr, x, 13 - 9, rgba)
        if k == 3:
            transfer_bar(cr, x, 13, 0.45, 2.4e6, False)
    surf.write_to_png(os.path.join(out, 'clip_states.png'))
    # December 2026: the heavy green clip, a copy half received, half sent, and the "!"
    from clipbridge import clipart
    surf = cairo.ImageSurface(cairo.FORMAT_ARGB32, 4 * 40 * 6, 26 * 6)
    cr = cairo.Context(surf)
    cr.set_source_rgb(0.13, 0.13, 0.13)
    cr.paint()
    cr.scale(6, 6)
    ink, dim = (0.92, 0.92, 0.92, 1), (0.92, 0.92, 0.92, 0.45)
    for k, fn in enumerate([lambda c: clipart.ready(c, clipart.green() + (1,)), lambda c: clipart.filling(c, dim, clipart.green() + (1,), 0.5),
                            lambda c: clipart.filling(c, dim, ink, 0.5), lambda c: clipart.bang(c, clipart.amber() + (1,))]):
        cr.save()
        cr.translate(k * 40 + 20 - 5, 13 - 9)
        cr.scale(18 / 24.0, 18 / 24.0)
        fn(cr)
        cr.restore()
    surf.write_to_png(os.path.join(out, 'clip_states_new.png'))
    # the holiday lights, each bulb kind, over a desktop-ish background
    for bulb, palette, pattern in (('c9', 'classic', 'steady'), ('mini', 'candy', 'chase'), ('globe', 'warm', 'flicker')):
        e = lights.LightsEngine()
        e.pattern, e.palette = pattern, palette
        e.resize(1)
        surf = cairo.ImageSurface(cairo.FORMAT_ARGB32, 1200, 100)
        cr = cairo.Context(surf)
        cr.set_source_rgb(0.32, 0.45, 0.62)
        cr.paint()
        cr.scale(2, 2)
        lights.draw_string(cr, 600, e, bulb)          # sizes the string
        for _ in range(20):
            e.step(1 / 30.0)
        cr.set_source_rgb(0.32, 0.45, 0.62)
        cr.paint()
        lights.draw_string(cr, 600, e, bulb)
        surf.write_to_png(os.path.join(out, 'lights_%s.png' % bulb))
    for kind in ('clear', 'partly', 'cloud', 'fog', 'rain', 'snow', 'storm'):
        surf = cairo.ImageSurface(cairo.FORMAT_ARGB32, 64, 64)
        cr = cairo.Context(surf)
        cr.set_source_rgb(0.1, 0.1, 0.1)
        cr.paint()
        cr.scale(2, 2)
        render.weather_icon(cr, 16, 16, 11, kind)
        surf.write_to_png(os.path.join(out, 'weather_%s.png' % kind))
    surf = cairo.ImageSurface(cairo.FORMAT_ARGB32, 540, 300)
    cr = cairo.Context(surf)
    cr.scale(2, 2)
    render.rounded(cr, 0, 0, 270, 150, 9)
    cr.set_source_rgb(0.09, 0.10, 0.09)
    cr.fill()
    render.text(cr, 'Network', 12, 22, 13, bold=True)
    cr.translate(12, 40)
    render.history_chart(cr, 246, 98, ([u for u, d in st.network.history], [d for u, d in st.network.history]), (render.UP, render.DOWN))
    surf.write_to_png(os.path.join(out, 'chart_network.png'))
    print('snapshots written to', out)
    return 0


def snapshot_ui(out):
    """Settings pages and the bar window, drawn through GTK (offscreen)."""
    import gi
    gi.require_version('Gtk', '3.0')
    from gi.repository import Gtk
    os.makedirs(out, exist_ok=True)
    os.environ.setdefault('XDG_CONFIG_HOME', os.path.join(out, 'config'))
    from .app import App
    app = App()
    app.prefs = __import__('boostbar.prefs', fromlist=['Prefs']).Prefs(os.path.join(out, 'config', 'settings.json'))
    from .app import State
    from . import render
    app.state = State(app.prefs)
    app.state.sample()
    from . import power
    app.state.keep_awake = power.KeepAwake(app)
    app.strip = render.Strip(app.state)
    app.indicator = app.status_icon = None
    app.check_updates = lambda u: None
    app.about = lambda: None
    from . import clipbridge_host
    app.clipbridge = clipbridge_host.ClipBridgeHost(app)      # off, as on a fresh install
    from .settings_window import SettingsWindow
    win = SettingsWindow(app)
    # Keep Awake is the main switch: the display option is greyed out while it's off
    assert not win.display_check.get_sensitive() and not win.awake_check.get_active()
    app.state.keep_awake.on = True
    win.sync_awake()
    assert win.display_check.get_sensitive() and win.awake_check.get_active()
    app.state.keep_awake.on = False
    win.sync_awake()
    assert not win.display_check.get_sensitive() and not win.awake_check.get_active()
    nb = win.get_child()
    for i in range(nb.get_n_pages()):
        nb.set_current_page(i)
        while Gtk.events_pending():
            Gtk.main_iteration()
        page = nb.get_nth_page(i)
        off = Gtk.OffscreenWindow()
        win.remove(nb)
        off.add(nb)
        off.show_all()
        while Gtk.events_pending():
            Gtk.main_iteration()
        pb = off.get_pixbuf()
        pb.savev(os.path.join(out, 'settings_%d_%s.png' % (i, nb.get_tab_label_text(page).lower().replace(' ', '_'))), 'png', [], [])
        off.remove(nb)
        win.add(nb)
        off.destroy()
    # ClipBridge's radar sweep, with no machines: the beam and its wake, drawn by the radar's own code
    import math
    import cairo
    from . import clipbridge_host
    clipbridge_host._import()
    from clipbridge.app import Radar

    class Sweep:                            # the parts of the radar the wake needs, without a ClipBridge engine
        BLUE = Radar.BLUE
        _trail = None
        trail_alpha = staticmethod(Radar.trail_alpha)
    sw = Sweep()
    surf = cairo.ImageSurface(cairo.FORMAT_ARGB32, 480, 480)
    cr = cairo.Context(surf)
    cr.set_source_rgb(0.125, 0.125, 0.125)
    cr.paint()
    cr.scale(2, 2)
    cx = cy = 120
    R = 108
    cr.set_source_rgba(1, 1, 1, 0.13)
    cr.set_line_width(1)
    for k in (0.34, 0.68, 1.0):
        cr.arc(cx, cy, R * k, 0, 2 * math.pi)
        cr.stroke()
    cr.move_to(cx - R, cy); cr.line_to(cx + R, cy); cr.move_to(cx, cy - R); cr.line_to(cx, cy + R)
    cr.stroke()
    angle = -0.9
    cr.save()
    cr.translate(cx, cy)
    cr.rotate(angle)
    cr.scale(0.5, 0.5)
    cr.set_source_surface(Radar._trail_surface(sw, R), -2 * R, -2 * R)
    cr.paint()
    cr.restore()
    cr.set_source_rgba(0.59, 0.88, 1, 0.95)
    cr.set_line_width(1.5)
    cr.move_to(cx, cy)
    cr.line_to(cx + R * math.cos(angle), cy + R * math.sin(angle))
    cr.stroke()
    surf.write_to_png(os.path.join(out, 'radar_sweep.png'))

    # the pairing screen, with made-up machines in range
    from clipbridge.app import HoldWindow
    import time as _t

    class FakeEngine:
        def radar(self, pairing):
            return [('a', 'ready to pair', 0.5, 'ready', 'network'), ('macbook', "Mac's MacBook Air", 0.62, 'member', 'network'),
                    ('moto', 'moto g stylus 5G - 2024', 0.94, 'member', None)]

        def hold_ready(self):
            return [1]

        def hold_idle(self):
            return False

        def hold_note(self):
            return 'It joins your group: SHOP-PC.'

        def invite_open(self):
            return {'code': '48217730', 'until': _t.time() + 118}

        def open_hold(self):
            pass
        close_hold = open_hold

    class FakeShell:
        e = FakeEngine()
        _add = _join = state_changed = lambda self, *a: None
    hw = HoldWindow(FakeShell())
    hw._tick()
    hw._ask({'name': "Mac's MacBook Air"}, '482913', lambda yes: None)
    inner = hw.win.get_child()
    hw.win.remove(inner)
    off = Gtk.OffscreenWindow()
    off.add(inner)
    off.show_all()
    while Gtk.events_pending():
        Gtk.main_iteration()
    off.get_pixbuf().savev(os.path.join(out, 'pair.png'), 'png', [], [])
    from clipbridge import preview_draw
    preview_draw.snapshot(out)                    # every kind of copy preview, as the paperclip's hover shows it
    off.destroy()

    # the update window's contents, with the apt instructions
    from . import update_dialog, updater
    box = update_dialog.content('1.3.175', '1.3.174', "The radar window's right column: the next 24 hours of temperature and rain chance always, and your weather station's live readings in place of Now while it's reporting. The paperclip stands upright on Windows and Linux, like the Mac's.", updater.APT_COMMAND)
    for side in ('top', 'bottom', 'start', 'end'):
        getattr(box, 'set_margin_' + side)(20)
    off = Gtk.OffscreenWindow()
    off.add(box)
    off.show_all()
    while Gtk.events_pending():
        Gtk.main_iteration()
    off.get_pixbuf().savev(os.path.join(out, 'update.png'), 'png', [], [])
    off.destroy()
    print('UI snapshots written to', out)
    return 0


def snapshot_radar(out):
    """The real radar and forecast for Myrtle Beach, SC (needs the internet; CI looks at the picture)."""
    import cairo
    from . import render
    os.makedirs(out, exist_ok=True)
    r = radar.Radar()
    r._work(33.70, -78.89, (33.7, -78.89, radar.METERS['regional']))
    print('radar: %d frames, map %s, borders %s, %s' % (len(r.frames), 'OpenStreetMap' if r.base is not None else 'none', 'yes' if r.borders else 'no', r.problem or 'ok'))
    surf = cairo.ImageSurface(cairo.FORMAT_ARGB32, 540, 540)
    cr = cairo.Context(surf)
    cr.scale(2, 2)
    cr.set_source_rgb(0.09, 0.10, 0.09)
    cr.paint()
    r.draw(cr, 12, 12, 246, len(r.frames) - 1)
    surf.write_to_png(os.path.join(out, 'radar.png'))
    w = weather.Weather({'weather_lat': 33.70, 'weather_lon': -78.89, 'fahrenheit': True})
    w.refresh()
    for _ in range(40):
        if w.updated:
            break
        time.sleep(0.5)
    print('weather: %s %s, days %s, alerts %s, %s' % (w.text, w.words, w.days, w.alerts, w.problem or 'ok'))
    return 0 if r.frames and w.days else 1


def measure_ink():
    """`boostbar --measure-ink`: each piece drawn alone, with how much empty space it leaves inside its column on each
    side ("air"); then two sample bars, with the space you see between each pair of neighbours. 1 if a gap strays from
    Strip.PIECE_GAP (CI checks it)."""
    import cairo
    from . import render
    Z = 4

    def ink(st, keys):
        strip = render.Strip(st)
        strip.visible = lambda: list(keys)
        w = strip.layout()
        surf = cairo.ImageSurface(cairo.FORMAT_ARGB32, int(w * Z) + 4, int(render.H * Z))
        cr = cairo.Context(surf)
        cr.scale(Z, Z)
        strip.draw(cr, plate=False)
        surf.flush()
        data, stride = surf.get_data(), surf.get_stride()
        cols = [any(data[y * stride + x * 4 + 3] > 12 for y in range(surf.get_height())) for x in range(surf.get_width())]
        return strip, cols

    def fake(**prefs):
        st = _Fake()
        st.keep_awake.on = True
        st.eyes.hat = False
        st.alerts.active = []             # the alert dot sits in the corner, over the first piece
        from .clipbridge_host import paperclip

        class Clip:                       # ClipBridge's paperclip as the bar draws it
            shows_piece = True

            def piece_width(self):
                return 8

            def draw(self, cr, x, y, w, h):
                paperclip(cr, x, y + h / 2 - 9, (0.92, 0.92, 0.92, 1))
        st.clipbridge = Clip()
        st.prefs.update(stacked_labels=False)
        st.prefs.update(prefs)
        return st

    cases = [('eyes', 'eyes', {}), ('eyes+santa', 'eyes', {'_hat': True}), ('awake', 'awake', {}),
             ('network graph', 'network', {'network_style': 'graph'}), ('network slim', 'network', {'network_style': 'slim'}),
             ('network text', 'network', {'network_style': 'text'}), ('disk', 'disk', {}), ('battery', 'battery', {}),
             ('cpu graph', 'cpu', {'cpu_style': 'graph'}), ('cpu slim', 'cpu', {'cpu_style': 'slim'}),
             ('gpu graph', 'gpu', {'gpu_style': 'graph'}), ('gpu slim', 'gpu', {'gpu_style': 'slim'}),
             ('memory bar', 'memory', {'memory_style': 'bar'}), ('memory slim', 'memory', {'memory_style': 'slim'}),
             ('temperature', 'temperature', {}), ('gauge', 'gauge', {}), ('weather', 'weather', {}), ('lights', 'lights', {}), ('clipbridge', 'clipbridge', {}),
             ('label network', 'network', {'stacked_labels': True}), ('label cpu', 'cpu', {'stacked_labels': True}),
             ('label gpu slim', 'gpu', {'stacked_labels': True, 'gpu_style': 'slim'}),
             ('label memory slim', 'memory', {'stacked_labels': True, 'memory_style': 'slim'})]
    print('AIR piece: column start..end, ink start..end, air left / right (points)')
    for name, k, pr in cases:
        hat = pr.pop('_hat', False)
        st = fake(**pr)
        st.eyes.hat = hat
        strip, cols = ink(st, [k])
        _, x0, w = strip.pieces[0]
        on = [i for i, c in enumerate(cols) if c]
        if not on:
            print('AIR %s: nothing drawn' % name)
            continue
        il, ir = on[0] / Z, (on[-1] + 1) / Z
        print('AIR %s: %.2f..%.2f ink %.2f..%.2f air %.2f / %.2f' % (name, x0, x0 + w, il, ir, il - x0, x0 + w - ir))
    bad = False
    for pr, keys in (({'network_style': 'graph', 'gpu_style': 'slim', 'memory_style': 'slim', '_hat': True},
                      ['eyes', 'awake', 'network', 'gpu', 'memory', 'battery', 'weather', 'clipbridge', 'disk', 'gauge', 'lights']),
                     ({'stacked_labels': True, 'cpu_style': 'graph', 'memory_style': 'bar', 'network_style': 'slim'},
                      ['network', 'disk', 'cpu', 'memory', 'temperature', 'weather', 'lights'])):
        hat = pr.pop('_hat', False)
        st = fake(**pr)
        st.eyes.hat = hat
        strip, cols = ink(st, keys)
        gaps = []
        for (pk, px, pw), (nk, nx, nw) in zip(strip.pieces, strip.pieces[1:]):
            x = int((px + pw + nx) / 2 * Z)
            while x > 0 and cols[x]:
                x -= 1
            while x > 0 and not cols[x]:
                x -= 1
            y = x + 1
            while y < len(cols) - 1 and not cols[y]:
                y += 1
            g = (y - x - 1) / Z
            gaps.append('%s|%s %.2f' % (pk, nk, g))
            if pk != 'eyes' and abs(g - render.Strip.PIECE_GAP) > 0.75:
                bad = True
        print('GAPS ' + ', '.join(gaps))
    print('FAIL spacing' if bad else 'PASS spacing')
    return 1 if bad else 0


def run(argv):
    if '--selftest' in argv:
        return selftest()
    if '--clipbridge-selftest' in argv:
        from . import clipbridge_host
        return clipbridge_host.selftest()
    if '--measure-ink' in argv:
        return measure_ink()
    if '--snapshot' in argv:
        return snapshot(argv[argv.index('--snapshot') + 1])
    if '--snapshot-radar' in argv:
        return snapshot_radar(argv[argv.index('--snapshot-radar') + 1])
    if '--snapshot-ui' in argv:
        return snapshot_ui(argv[argv.index('--snapshot-ui') + 1])
    return None


if __name__ == '__main__':
    sys.exit(run(sys.argv) or 0)
