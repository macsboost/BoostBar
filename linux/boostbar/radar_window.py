"""The big radar window, opened by clicking the weather piece: the live map with the radar loop, a time slider and the
controls the hover leaves out, plus warnings and rain timing. The page is radar_window.html (the same page the Mac and
Windows show). It opens in a WebKitGTK window when gir1.2-webkit2-4.1 (or 4.0) is installed, else in the browser."""
import json
import os
import time

_window = [None]
_view = [None]
_weather = [None]


def live(weather):
    """The readings the page shows: now (SI) and the station while it talks (else null)."""
    out = {}
    if weather is None:
        return out
    n = weather.now
    if n:
        out['now'] = {k: v for k, v in n.items() if isinstance(v, (int, float)) and not isinstance(v, bool)}
    st = weather.station if weather.station_live else None
    if st is None:
        out['station'] = None
    else:
        out['station'] = {'name': st.name, 'reading': dict(st.reading),
                          'strikes': [{'km': km} for ts, km in st.strikes if time.time() - ts < 3600],
                          'heardSecondsAgo': time.time() - st.last_heard}
    return out


def update(weather=None):
    """Fresh readings for an open window (called when the weather changes)."""
    if weather is not None:
        _weather[0] = weather
    v = _view[0]
    if v is None:
        return
    js = 'window.bbUpdate && window.bbUpdate(%s)' % json.dumps(live(_weather[0])).replace('</', '<\\/')
    try:
        if hasattr(v, 'evaluate_javascript'):
            v.evaluate_javascript(js, -1, None, None, None, None, None)
        else:
            v.run_javascript(js, None, None, None)
    except Exception:
        pass


def _webkit():
    import gi
    for v in ('4.1', '4.0'):
        try:
            gi.require_version('WebKit2', v)
            from gi.repository import WebKit2
            return WebKit2
        except (ValueError, ImportError):
            continue
    return None


def _config(prefs):
    return dict(live(_weather[0]), **{'lat': prefs.get('weather_lat'), 'lon': prefs.get('weather_lon'), 'place': prefs.get('weather_place') or '',
            'fahrenheit': bool(prefs.get('fahrenheit', True)), 'miles': bool(prefs.get('fahrenheit', True)), 'zoom': 7})


def _page():
    with open(os.path.join(os.path.dirname(__file__), 'radar_window.html'), encoding='utf-8') as f:
        return f.read()


def boot_script(cfg):
    """The line that hands the page its settings (</script> can't appear inside it)."""
    return 'window.boostbar = %s;' % json.dumps(cfg).replace('</', '<\\/')


def open_window(prefs, weather=None):
    if weather is not None:
        _weather[0] = weather
    cfg = _config(prefs)
    if cfg['lat'] is None or cfg['lon'] is None:
        return False
    if _window[0] is not None:
        _window[0].present()
        return True
    from gi.repository import Gtk
    WebKit2 = _webkit()
    if WebKit2 is None:
        # no WebKitGTK: the page in the browser, with the settings written into it
        folder = os.path.join(os.environ.get('XDG_CACHE_HOME') or os.path.expanduser('~/.cache'), 'boostbar', 'radar')
        os.makedirs(folder, exist_ok=True)
        path = os.path.join(folder, 'RadarWindow.html')
        with open(path, 'w', encoding='utf-8') as f:
            f.write(_page().replace('<head>', '<head><script>' + boot_script(cfg) + '</script>', 1))
        Gtk.show_uri_on_window(None, 'file://' + path, Gtk.get_current_event_time())
        return True
    manager = WebKit2.UserContentManager()
    manager.add_script(WebKit2.UserScript(boot_script(cfg), WebKit2.UserContentInjectedFrames.TOP_FRAME,
                                          WebKit2.UserScriptInjectionTime.START, None, None))
    view = WebKit2.WebView.new_with_user_content_manager(manager)

    def policy(v, decision, kind):
        # links in the page (the map credits) open in the browser
        if kind == WebKit2.PolicyDecisionType.NAVIGATION_ACTION:
            action = decision.get_navigation_action()
            uri = action.get_request().get_uri()
            if action.get_navigation_type() == WebKit2.NavigationType.LINK_CLICKED:
                Gtk.show_uri_on_window(None, uri, Gtk.get_current_event_time())
                decision.ignore()
                return True
        return False
    view.connect('decide-policy', policy)
    view.connect('load-changed', lambda v, ev: ev == WebKit2.LoadEvent.FINISHED and update())
    # a made-up https name, so the page's remembered choices stick between openings
    view.load_html(_page(), 'https://radar.boostbar.invalid/')
    win = Gtk.Window(title='Radar' + (' · ' + cfg['place'] if cfg['place'] else ''))
    win.set_default_size(1100, 720)
    win.add(view)

    def closed(*_):
        _window[0] = _view[0] = None
    win.connect('destroy', closed)
    win.show_all()
    _window[0], _view[0] = win, view
    return True
