"""ClipBridge's Bluetooth code against a fake BlueZ on a private D-Bus (fake_bluez.py): the main loop, which draws
BoostBar and serves BlueZ's calls back into the app, must never be held up, and the services, advertisement and scan
must be set up. Before 1.3.179 each RegisterApplication froze the app for 20 s and then failed."""
import os
import shutil
import subprocess
import sys

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))


def python_with_gi():
    for py in (sys.executable, "/usr/bin/python3", "/usr/bin/python3.12"):
        if shutil.which(py) and subprocess.run([py, "-c", "from gi.repository import Gio"], capture_output=True).returncode == 0:
            return py
    return None


PY = python_with_gi()
pytestmark = pytest.mark.skipif(not (PY and shutil.which("dbus-run-session")), reason="needs python3-gi and dbus")


def run(seconds, **env):
    r = subprocess.run(["dbus-run-session", "--", PY, os.path.join(HERE, "ble_freeze_check.py")],
                       env=dict(os.environ, CHECK_SECONDS=str(seconds), **env), capture_output=True, text=True, timeout=120)
    print(r.stdout)
    return r


def test_setup_never_freezes_the_main_loop():
    r = run(6)
    assert r.returncode == 0, r.stdout + r.stderr


def test_an_adapter_that_cannot_advertise_is_not_retried_every_sync():
    r = run(36, FAKE_BLUEZ_NO_ADV="1")
    assert r.returncode == 0, r.stdout + r.stderr
