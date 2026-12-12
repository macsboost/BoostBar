"""What the running app tells the GNOME Shell extension (linux/gnome-extension), over the session bus.

The Gtk.Application already owns com.macsboost.boostbar; this adds one interface to its object:

  com.macsboost.boostbar.Bar1 at /com/macsboost/boostbar
    GetReadings() -> s          the readings as JSON (below)
    Action(s name)              a menu action (ACTIONS)
    Hello(s client)             the extension is showing BoostBar in the top bar; it says so every 10 s
    Goodbye(s client)           the extension was turned off
    signal Readings(s json)     once a second, while an extension has said Hello in the last 30 s

The extension only draws: the monitors stay here, sampled once a second as for the bar. This file has no GTK in
it, so the self-test can check the payload's shape.
"""
import json

from . import updater

BUS_NAME = 'com.macsboost.boostbar'
PATH = '/com/macsboost/boostbar'
IFACE = 'com.macsboost.boostbar.Bar1'
VERSION = 1
HISTORY = 40          # seconds of network and CPU history sent for the top bar's small graphs

ACTIONS = ['settings', 'check_updates', 'about', 'tip_jar', 'quit', 'keep_awake', 'lights', 'desktop_bar',
           'screensaver', 'lock']

XML = """<node>
  <interface name="%s">
    <method name="GetReadings"><arg type="s" name="json" direction="out"/></method>
    <method name="Action"><arg type="s" name="name" direction="in"/></method>
    <method name="Hello"><arg type="s" name="client" direction="in"/></method>
    <method name="Goodbye"><arg type="s" name="client" direction="in"/></method>
    <signal name="Readings"><arg type="s" name="json"/></signal>
  </interface>
</node>""" % IFACE


def _deg_text(c, fahrenheit):
    if c is None:
        return None
    return '%d°' % round(c * 9 / 5 + 32 if fahrenheit else c)


def payload(state, prefs, desktop_bar_shown=True):
    """A small dict of plain JSON types: numbers are floats or ints, fractions are 0..1, rates are bytes a second."""
    s, p = state, prefs
    net_hist = list(s.network.history)[-HISTORY:]
    cpu_hist = list(s.cpu.history)[-HISTORY:]
    e = s.eyes
    return {
        'v': VERSION,
        'version': updater.current_version(),
        'show': {k: bool(p['show_' + k]) for k in ('eyes', 'network', 'cpu', 'memory', 'temperature')},
        'cpu': {'total': float(s.cpu.total), 'user': float(s.cpu.user), 'system': float(s.cpu.system),
                'history': [[float(u), float(y)] for u, y in cpu_hist]},
        'memory': {'used': int(s.memory.used), 'total': int(s.memory.total), 'fraction': float(s.memory.fraction)},
        'network': {'up': float(s.network.up), 'down': float(s.network.down), 'peak': float(s.network.peak),
                    'history': [[float(u), float(d)] for u, d in net_hist]},
        'temperature': {'c': None if s.thermal.cpu is None else float(s.thermal.cpu),
                        'text': _deg_text(s.thermal.cpu, bool(p['fahrenheit']))},
        'fahrenheit': bool(p['fahrenheit']),
        # the Shell can see the pointer itself (even on Wayland), so it aims the pupils; these are the blinks and
        # the startle an alert gives them
        'eyes': {'closed': bool(e.closed), 'alarmed': bool(e.alarmed)},
        'keep_awake': bool(s.keep_awake and s.keep_awake.on),
        'lights_on': bool(p['lights_on']),
        'desktop_bar': bool(desktop_bar_shown),
        'alerts': [m for k, m in s.alerts.active],
    }


def to_json(d):
    return json.dumps(d, separators=(',', ':'))


def check_payload(d):
    """Problems with a payload's shape (the self-test runs this): an empty list when it's right."""
    bad = []

    def need(path, types, allow_none=False):
        cur = d
        for k in path.split('.'):
            if not isinstance(cur, dict) or k not in cur:
                bad.append('missing ' + path)
                return
            cur = cur[k]
        if cur is None and allow_none:
            return
        if not isinstance(cur, types) or (isinstance(cur, bool) and bool not in (types if isinstance(types, tuple) else (types,))):
            bad.append('%s is %s' % (path, type(cur).__name__))

    need('v', int)
    need('version', str)
    for k in ('eyes', 'network', 'cpu', 'memory', 'temperature'):
        need('show.' + k, bool)
    for k in ('total', 'user', 'system'):
        need('cpu.' + k, float)
    need('cpu.history', list)
    need('memory.used', int)
    need('memory.total', int)
    need('memory.fraction', float)
    for k in ('up', 'down', 'peak'):
        need('network.' + k, float)
    need('network.history', list)
    need('temperature.c', float, allow_none=True)
    need('temperature.text', str, allow_none=True)
    for k in ('fahrenheit', 'keep_awake', 'lights_on', 'desktop_bar'):
        need(k, bool)
    need('eyes.closed', bool)
    need('eyes.alarmed', bool)
    need('alerts', list)
    for row in (d.get('network', {}).get('history') or []) + (d.get('cpu', {}).get('history') or []):
        if not (isinstance(row, list) and len(row) == 2 and all(isinstance(x, float) for x in row)):
            bad.append('a history row is not two floats')
            break
    if len(d.get('network', {}).get('history') or []) > HISTORY:
        bad.append('network.history is longer than %d' % HISTORY)
    try:
        json.loads(to_json(d))
    except (TypeError, ValueError) as e:
        bad.append('not JSON: %s' % e)
    return bad
