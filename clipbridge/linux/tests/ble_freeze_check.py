"""Runs ClipBridge's Bluetooth transport against fake_bluez.py on a private D-Bus and checks that the main loop (the
one that draws BoostBar and serves BlueZ's calls into the app) is never held up, and that the services and the
advertisement get registered. Run inside dbus-run-session (test_ble_bluez.py does that).

    exit 0: fine; exit 1: the main loop froze or nothing got registered (details printed)"""
import os
import subprocess
import sys
import tempfile
import time

from gi.repository import Gio, GLib

here = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, here)
sys.path.insert(0, os.path.join(here, ".."))

log_path = os.path.join(tempfile.mkdtemp(), "bluez.log")
env = dict(os.environ, FAKE_BLUEZ_LOG=log_path)
fake = subprocess.Popen([sys.executable, os.path.join(here, "fake_bluez.py")], env=env)
for _ in range(100):
    if os.path.exists(log_path) and "ready" in open(log_path).read():
        break
    time.sleep(0.05)

# the app's Bluetooth code asks for the system bus; here it gets the private session bus with the fake BlueZ
real_bus_get_sync = Gio.bus_get_sync
Gio.bus_get_sync = lambda kind, c=None: real_bus_get_sync(Gio.BusType.SESSION, c)
real_om = Gio.DBusObjectManagerClient.new_for_bus_sync
Gio.DBusObjectManagerClient.new_for_bus_sync = staticmethod(
    lambda kind, *a: real_om(Gio.BusType.SESSION, *a))

from netsim import make, pair                       # noqa: E402
from clipbridge.ble import Ble                      # noqa: E402

tmp = tempfile.mkdtemp()
a, ca, _ = make("alpha", tmp)
b, cb, _ = make("bravo", tmp)
assert pair(a, b)
a.store.set("enabled", True)

loop = GLib.MainLoop()
gaps, last = [], [time.time()]


def beat():
    now = time.time()
    gaps.append(now - last[0])
    last[0] = now
    return True


GLib.timeout_add(50, beat)
started = time.time()
ble = Ble(a)
GLib.timeout_add(int(float(os.environ.get("CHECK_SECONDS", "6")) * 1000), loop.quit)
loop.run()
fake.terminate()

worst = max(gaps)
calls = open(log_path).read().splitlines()
print("BlueZ saw:")
for c in calls:
    print("  ", c)
print(f"Bluetooth: ok={ble.ok} note={ble.note!r} advertising={ble.can_advertise} scanning={sorted(ble.scanning_for)}")
print(f"longest the main loop was held up: {worst * 1000:.0f} ms")
bad = []
if worst > 0.5:
    bad.append(f"the main loop froze for {worst:.1f} s")
if not any(c.startswith("RegisterApplication ok") for c in calls):
    bad.append("the services were not registered")
if os.environ.get("FAKE_BLUEZ_NO_ADV"):
    n = sum(c == "RegisterApplication /com/macsboost/clipbridge" for c in calls)
    if n != 1:
        bad.append(f"an advertisement the adapter refuses was tried {n} times (should back off)")
elif not any(c.startswith("RegisterAdvertisement ok") for c in calls):
    bad.append("the advertisement was not registered")
if not ble.scanning_for:
    bad.append("not scanning")
for x in bad:
    print("FAIL:", x)
sys.exit(1 if bad else 0)
