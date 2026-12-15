"""A stand-in for BlueZ on a private D-Bus, for testing ClipBridge's Bluetooth code without a radio.
Like the real BlueZ, it calls back into the app before answering RegisterApplication (GetManagedObjects on the app's
object manager) and RegisterAdvertisement (Properties.GetAll on the advertisement): an app that waits for the
answer on the thread that would serve those calls freezes. It writes what happened, one line per call, to the file
named in FAKE_BLUEZ_LOG.

    dbus-run-session -- python3 fake_bluez.py   (owns org.bluez on the session bus, runs until killed)"""
import os
import sys
import threading

from gi.repository import Gio, GLib

ADAPTER = "/org/bluez/hci0"
LOG = os.environ.get("FAKE_BLUEZ_LOG", "/dev/null")

XML = """<node>
 <interface name="org.freedesktop.DBus.ObjectManager">
  <method name="GetManagedObjects"><arg type="a{oa{sa{sv}}}" direction="out"/></method>
 </interface>
 <interface name="org.bluez.Adapter1">
  <method name="SetDiscoveryFilter"><arg type="a{sv}" direction="in"/></method>
  <method name="StartDiscovery"/><method name="StopDiscovery"/>
 </interface>
 <interface name="org.bluez.GattManager1">
  <method name="RegisterApplication"><arg type="o" direction="in"/><arg type="a{sv}" direction="in"/></method>
  <method name="UnregisterApplication"><arg type="o" direction="in"/></method>
 </interface>
 <interface name="org.bluez.LEAdvertisingManager1">
  <method name="RegisterAdvertisement"><arg type="o" direction="in"/><arg type="a{sv}" direction="in"/></method>
  <method name="UnregisterAdvertisement"><arg type="o" direction="in"/></method>
 </interface>
</node>"""


def log(line):
    with open(LOG, "a") as f:
        f.write(line + "\n")


def main():
    bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)
    node = Gio.DBusNodeInfo.new_for_xml(XML)

    def om_call(conn, sender, path, iface, method, params, inv):
        objs = {ADAPTER: {"org.bluez.Adapter1": {"Address": GLib.Variant("s", "00:11:22:33:44:55")},
                          "org.bluez.GattManager1": {}, "org.bluez.LEAdvertisingManager1": {}}}
        inv.return_value(GLib.Variant("(a{oa{sa{sv}}})", (objs,)))

    def call_back(sender, path, iface, method, args, sig):
        """Asks the app something before answering it, from another thread, as BlueZ's own event loop would."""
        try:
            r = bus.call_sync(sender, path, iface, method, args, GLib.VariantType(sig), Gio.DBusCallFlags.NONE,
                              int(os.environ.get("FAKE_BLUEZ_CALLBACK_MS", "8000")), None)
            return r, None
        except Exception as ex:
            return None, ex

    def adapter_call(conn, sender, path, iface, method, params, inv):
        args = params.unpack()
        log(f"{method} {args[0] if args else ''}".strip())

        def work():
            if method == "RegisterApplication":
                r, err = call_back(sender, args[0], "org.freedesktop.DBus.ObjectManager", "GetManagedObjects", None,
                                   "(a{oa{sa{sv}}})")
                if err:
                    log(f"RegisterApplication: the app did not answer GetManagedObjects: {err}")
                    inv.return_dbus_error("org.bluez.Error.Failed", "No object received")
                    return
                log(f"RegisterApplication ok: {len(r.unpack()[0])} objects")
            elif method == "RegisterAdvertisement" and os.environ.get("FAKE_BLUEZ_NO_ADV"):
                inv.return_dbus_error("org.bluez.Error.NotPermitted", "Maximum advertisements reached")
                return
            elif method == "RegisterAdvertisement":
                r, err = call_back(sender, args[0], "org.freedesktop.DBus.Properties", "GetAll",
                                   GLib.Variant("(s)", ("org.bluez.LEAdvertisement1",)), "(a{sv})")
                if err:
                    log(f"RegisterAdvertisement: the app did not answer GetAll: {err}")
                    inv.return_dbus_error("org.bluez.Error.Failed", "Failed to parse advertisement")
                    return
                log(f"RegisterAdvertisement ok: {sorted(r.unpack()[0])}")
            inv.return_value(None)
        threading.Thread(target=work, daemon=True).start()

    bus.register_object("/", node.lookup_interface("org.freedesktop.DBus.ObjectManager"), om_call, None, None)
    for name in ("org.bluez.Adapter1", "org.bluez.GattManager1", "org.bluez.LEAdvertisingManager1"):
        bus.register_object(ADAPTER, node.lookup_interface(name), adapter_call, None, None)
    Gio.bus_own_name_on_connection(bus, "org.bluez", Gio.BusNameOwnerFlags.NONE, None, None)
    log("ready")
    GLib.MainLoop().run()


if __name__ == "__main__":
    sys.exit(main())
