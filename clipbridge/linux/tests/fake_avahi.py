"""A stand-in for Avahi's D-Bus service, as far as ClipBridge uses it, for test_bonjour.py:
    dbus-run-session -- python3 fake_avahi.py   (runs the checks itself, then prints OK)"""
import os
import sys
import threading
import time

os.environ["DBUS_SYSTEM_BUS_ADDRESS"] = os.environ["DBUS_SESSION_BUS_ADDRESS"]
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
from gi.repository import Gio, GLib  # noqa: E402

from clipbridge import bonjour  # noqa: E402

XML = """<node><interface name="org.freedesktop.Avahi.Server"><method name="EntryGroupNew"><arg type="o" direction="out"/></method></interface>
<interface name="org.freedesktop.Avahi.EntryGroup"><method name="AddService"><arg type="i" direction="in"/><arg type="i" direction="in"/>
<arg type="u" direction="in"/><arg type="s" direction="in"/><arg type="s" direction="in"/><arg type="s" direction="in"/><arg type="s" direction="in"/>
<arg type="q" direction="in"/><arg type="aay" direction="in"/></method><method name="Commit"/><method name="Free"/>
<method name="GetState"><arg type="i" direction="out"/></method></interface></node>"""
groups = {}         # path -> {"service": (...), "state": n}


def wait(cond, secs=5):
    end = time.time() + secs
    while time.time() < end:
        if cond():
            return True
        time.sleep(0.02)
    return False


def live():
    return [g for g in list(groups.values()) if g["state"] == 2]


def main():
    bus = Gio.DBusConnection.new_for_address_sync(os.environ["DBUS_SESSION_BUS_ADDRESS"],
        Gio.DBusConnectionFlags.AUTHENTICATION_CLIENT | Gio.DBusConnectionFlags.MESSAGE_BUS_CONNECTION, None, None)
    node = Gio.DBusNodeInfo.new_for_xml(XML)

    def call(_b, sender, path, _i, method, args, inv):
        if method == "EntryGroupNew":
            p = f"/Client/EntryGroup{len(groups) + 1}"
            groups[p] = {"state": 0, "sender": sender}
            bus.register_object(p, node.lookup_interface("org.freedesktop.Avahi.EntryGroup"), call, None, None)
            return inv.return_value(GLib.Variant("(o)", (p,)))
        g = groups[path]
        if g["sender"] != sender:                  # as Avahi: a group belongs to the connection that made it
            return inv.return_dbus_error("org.freedesktop.DBus.Error.UnknownObject", "not yours")
        if method == "GetState":
            return inv.return_value(GLib.Variant("(i)", (g["state"],)))
        if method == "AddService":
            g["service"] = args.unpack()
        g["state"] = {"Commit": 2, "Free": 0}.get(method, g["state"])
        inv.return_value(None)
    said = []
    loop = GLib.MainLoop()
    threading.Thread(target=loop.run, daemon=True).start()

    # no Avahi yet: said once, nothing breaks, and it is announced when Avahi comes
    bonjour.LOOK = 0.2
    a = bonjour.Announcer(47866, said.append)
    a.want(True)
    assert wait(lambda: said), "nothing said without Avahi"
    time.sleep(0.6)
    assert len(said) == 1 and said[0].startswith("not announced"), said
    bus.register_object("/", node.lookup_interface("org.freedesktop.Avahi.Server"), call, None, None)
    Gio.bus_own_name_on_connection(bus, "org.freedesktop.Avahi", Gio.BusNameOwnerFlags.NONE, None, None)
    assert wait(lambda: len(live()) == 1), f"not announced: {said}"
    iface, proto, _flags, name, typ, domain, host, port, txt = live()[0]["service"]
    assert (iface, proto, typ, domain, host, port, txt) == (-1, -1, "_clipbridge._udp", "", "", 47866, [])
    assert name.startswith("cb-") and len(name) == 11

    live()[0]["state"] = 3                                          # the name is taken: another one
    assert wait(lambda: len(live()) == 1 and live()[0]["service"][3] != name), "no new name after a collision"
    a.want(False)
    assert wait(lambda: not live()), "still announced after it was switched off"
    a.want(True)
    assert wait(lambda: len(live()) == 1), "not announced again"
    print("OK")


if __name__ == "__main__":
    main()
