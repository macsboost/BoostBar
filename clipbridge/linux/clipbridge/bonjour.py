"""Announces this machine on Bonjour (mDNS) through Avahi, over D-Bus, while it sends beacons: PROTOCOL.md section 3,
Bonjour. An iPhone may not hear our beacons, so it looks for this and sends its own to the address it finds. Only a random
name and the beacon port are told. Without Avahi or python3-gi nothing is announced, and an iPhone asks the addresses
around its own instead."""
import os
import threading
import time

TYPE = "_clipbridge._udp"
AVAHI, SERVER, GROUP = "org.freedesktop.Avahi", "org.freedesktop.Avahi.Server", "org.freedesktop.Avahi.EntryGroup"
LOOK = 30.0                     # is it still announced? (Avahi restarted, or a name was taken)
COLLISION, FAILURE = 3, 4       # Avahi's states of an entry group


class Announcer:
    def __init__(self, port, log=lambda note: None):
        self.port, self.log = port, log
        self.on = False
        self.bus = None                 # kept: Avahi drops an announcement when the connection that made it goes
        self.group = None               # Avahi's object while announced
        self.name = None
        self.said = set()
        self.turn = threading.Event()
        self.thread = None

    def want(self, on):
        """Called at every beacon: cheap, the work is done in a thread of its own."""
        if on == self.on:
            return
        self.on = on
        if self.thread is None:
            if not on:
                return
            self.thread = threading.Thread(target=self._run, daemon=True)
            self.thread.start()
        self.turn.set()

    def _say(self, note):
        if note not in self.said:
            self.said.add(note)
            self.log(note)

    def _call(self, path, iface, method, sig=None, args=None):
        from gi.repository import Gio, GLib
        if self.bus is None or self.bus.is_closed():
            self.bus = Gio.bus_get_sync(Gio.BusType.SYSTEM, None)
        r = self.bus.call_sync(AVAHI, path, iface, method, GLib.Variant(sig, args) if sig else None, None,
                          Gio.DBusCallFlags.NONE, 5000, None)
        return r.unpack()

    def _announce(self):
        self.name = "cb-" + os.urandom(4).hex()         # new each time, so it says nothing about the machine
        (g,) = self._call("/", SERVER, "EntryGroupNew")
        try:
            # every interface, IPv4 and IPv6, this machine's own host name; no TXT
            self._call(g, GROUP, "AddService", "(iiussssqaay)", (-1, -1, 0, self.name, TYPE, "", "", self.port, []))
            self._call(g, GROUP, "Commit")
        except Exception:
            self._free(g)
            raise
        self.group = g
        self._say("announced on Bonjour (Avahi)")

    def _free(self, g):
        try:
            self._call(g, GROUP, "Free")
        except Exception:
            pass

    def _step(self):
        if self.group is not None:
            try:
                (state,) = self._call(self.group, GROUP, "GetState")
            except Exception:
                self.group = None                       # Avahi was restarted: it has forgotten us
            else:
                if not self.on or state in (COLLISION, FAILURE):
                    self._free(self.group)
                    self.group = None
        if self.on and self.group is None:
            self._announce()

    def _run(self):
        while True:
            self.turn.clear()
            try:
                self._step()
            except Exception as ex:                     # no python3-gi, no D-Bus, no Avahi
                self._say(f"not announced on Bonjour: {str(ex).splitlines()[0] if str(ex) else type(ex).__name__}")
            self.turn.wait(LOOK)


def main():
    """python3 -m clipbridge.bonjour SECONDS: announces for that long (the build's check, and trying things out)."""
    import sys
    a = Announcer(47866, log=lambda n: print(n, flush=True))
    a.want(True)
    time.sleep(float(sys.argv[1]) if len(sys.argv) > 1 else 60)
    a.want(False)
    time.sleep(1)


if __name__ == "__main__":
    main()
