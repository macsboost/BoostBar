"""The Bonjour announcement (PROTOCOL.md section 3, Bonjour): against a stand-in for Avahi, and when the network asks for it."""
import os
import shutil
import subprocess
import sys

import pytest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
from clipbridge import lan as L

HERE = os.path.dirname(os.path.abspath(__file__))


def python_with_gi():
    for p in ("/usr/bin/python3", "/usr/bin/python3.12", sys.executable):
        if os.path.exists(p) and subprocess.run([p, "-c", "from gi.repository import Gio"], capture_output=True).returncode == 0:
            return p


PY = python_with_gi()


@pytest.mark.skipif(not (PY and shutil.which("dbus-run-session")), reason="needs python3-gi and dbus")
def test_avahi():
    r = subprocess.run(["dbus-run-session", "--", PY, os.path.join(HERE, "fake_avahi.py")], capture_output=True, text=True, timeout=60)
    assert r.returncode == 0 and "OK" in r.stdout, r.stdout + r.stderr


def test_announced_only_while_there_are_beacons():
    class Said:
        def __init__(self): self.on = []
        def want(self, on): self.on.append(on)

    lan = L.Lan.__new__(L.Lan)
    lan.stop, lan.udp, lan.udp6, lan.bonjour, lan.tcps, lan.udps = False, None, None, Said(), [], []
    pkts = []
    lan._packets = lambda: pkts
    lan._send_beacons()                 # no group, no pairing screen: a machine with nothing to say isn't announced
    pkts.append(b"x")
    lan._send_beacons()
    lan.close()
    assert lan.bonjour.on == [False, True, False]
