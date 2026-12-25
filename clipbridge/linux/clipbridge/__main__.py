"""ClipBridge for Linux, the standalone app. ("beta" stays in its lock and settings folder names: BoostBar shares them,
and changing them would lose the group of everyone who has it.)

  clipbridge                 run the tray app
  clipbridge --selftest      check the shared test messages and run the core tests (no display needed)
  clipbridge --icons DIR     draw the paperclip icons to DIR (used by CI to look at them)
"""
import getpass
import os
import socket
import sys


def config_dir():
    return os.path.join(os.environ.get("XDG_CONFIG_HOME") or os.path.expanduser("~/.config"), "clipbridge-beta")


def selftest():
    import json
    from . import vectors
    here = os.path.dirname(os.path.abspath(__file__))
    for cand in (os.path.join(here, "v1.json"), os.path.join(here, "..", "..", "vectors", "v1.json")):
        if os.path.exists(cand):
            bad = vectors.check(json.load(open(cand)))
            print("FAIL vectors: " + ", ".join(bad) if bad else "PASS vectors")
            return 1 if bad else 0
    print("FAIL vectors: v1.json not found")
    return 1


def main():
    if "--selftest" in sys.argv:
        sys.exit(selftest())
    if "--icons" in sys.argv:
        from .app import icon_file
        out = sys.argv[sys.argv.index("--icons") + 1]
        os.makedirs(out, exist_ok=True)
        for st in ("ready", "alone", "paused"):
            icon_file(out, st)
        for step in (0, 3, 7, 10):
            icon_file(out, "ready", step, "send")
            icon_file(out, "ready", step, "recv")
        print("icons in", out)
        return
    import gi
    gi.require_version("Gtk", "3.0")
    from gi.repository import Gtk
    from .app import Shell
    from .lan import Lan
    from .portmap import PortMapper
    from .store import Store

    cfg = config_dir()
    lock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        lock.bind("\0clipbridge-beta-" + getpass.getuser())      # one copy per login
    except OSError:
        print("ClipBridge is already running for this login.")
        sys.exit(0)
    store = Store(os.path.join(cfg, "state.json"), f"{getpass.getuser()} on {socket.gethostname()}", "linux")

    def transports(engine):
        lan = Lan(engine)
        try:
            from .ble import Ble
            ble = Ble(engine)
        except Exception as ex:
            ble = type("NoBle", (), {"ok": False, "note": f"Bluetooth not available: {ex}"})()
        engine.portmap = PortMapper(engine, lan.tcp_port)
        return lan, ble

    shell = Shell(store, cfg, transports)
    if "--show" in sys.argv:
        shell.win.present()
    if "--quit-after" in sys.argv:
        from gi.repository import GLib
        GLib.timeout_add_seconds(int(sys.argv[sys.argv.index("--quit-after") + 1]), Gtk.main_quit)
    Gtk.main()


if __name__ == "__main__":
    main()
