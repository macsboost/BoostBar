"""Bluetooth Low Energy transport on BlueZ, through D-Bus (Gio). Central and peripheral.
Written to PROTOCOL.md section 3; tests/test_ble_bluez.py runs it against a fake BlueZ. The calls to BlueZ made on the
main loop never wait for their answer: BlueZ calls back into us (the main loop serves that) before it answers.
Data goes without per-piece replies (notifications one way, writes without response the other), so several
pieces travel in each radio slot; the radio still resends anything lost, and the secure channel rejects any gap.
Peripheral limit on BlueZ: notifications go to every subscriber, so one central at a time per service."""
import threading
import time

from gi.repository import Gio, GLib

from . import crypto as C
from . import hold as H
from . import proto as P

RX = "c1b0b001-7a3c-4c1b-9b1d-626f6f737462"
TX = "c1b0b002-7a3c-4c1b-9b1d-626f6f737462"
KNOCK = b"\0\0\0\0\x01\0"    # piece number 0, then the frame 00: opens a pipe
BARRIER = 32                     # every 32nd piece a central writes asks for a reply (see PROTOCOL.md)


class Seq:
    """The 1-byte piece numbers on a Bluetooth link, so a missing piece is caught at once instead of stalling."""
    def __init__(self, expect=None):
        self.out, self.exp, self.got = 0, expect, 0

    def tag(self, chunk):
        b = bytes([self.out]) + chunk
        self.out = (self.out + 1) & 255
        return b

    def strip(self, data):
        if not data:
            raise ValueError("empty Bluetooth piece")
        if self.exp is not None and data[0] != self.exp:
            raise ValueError(f"Bluetooth piece {self.exp} missing (got {data[0]} after {self.got} B)")
        self.exp = (data[0] + 1) & 255
        self.got += len(data) - 1
        return data[1:]


RX_FLAGS = ["write", "write-without-response"]
TX_FLAGS = ["notify"]
BLUEZ = "org.bluez"
APP = "/com/macsboost/clipbridge"

XML = """<node>
 <interface name="org.freedesktop.DBus.ObjectManager">
  <method name="GetManagedObjects"><arg type="a{oa{sa{sv}}}" direction="out"/></method>
 </interface>
 <interface name="org.bluez.GattService1">
  <property name="UUID" type="s" access="read"/><property name="Primary" type="b" access="read"/>
 </interface>
 <interface name="org.bluez.GattCharacteristic1">
  <method name="ReadValue"><arg type="a{sv}" direction="in"/><arg type="ay" direction="out"/></method>
  <method name="WriteValue"><arg type="ay" direction="in"/><arg type="a{sv}" direction="in"/></method>
  <method name="StartNotify"/><method name="StopNotify"/><method name="Confirm"/>
  <property name="UUID" type="s" access="read"/><property name="Service" type="o" access="read"/>
  <property name="Flags" type="as" access="read"/><property name="Value" type="ay" access="read"/>
 </interface>
 <interface name="org.bluez.LEAdvertisement1">
  <method name="Release"/>
  <property name="Type" type="s" access="read"/><property name="ServiceUUIDs" type="as" access="read"/>
 </interface>
</node>"""


class Ble:
    kind = "bluetooth"

    def __init__(self, engine):
        self.e = engine
        self.ok = False
        self.can_advertise = False
        self.note = "starting"
        self.central_up = {}      # device path -> pipe
        self.services = {}        # uuid -> {"reg": [ids], "pipe": pipe or None, "deframer", "device", "confirm"}
        self.adv_id = None
        self.adv_uuids = []
        self.scanning_for = set()
        self.invite_waiter = None  # (uuid, event, box)
        self.syncing = False       # a sync's BlueZ calls are under way (they run without blocking the main loop)
        self.resync = False        # something changed meanwhile: sync again when it ends
        self.adv_failed = None     # (ids, time) of the last advertisement BlueZ refused: not retried for a while
        try:
            self.bus = Gio.bus_get_sync(Gio.BusType.SYSTEM, None)
            self.om = Gio.DBusObjectManagerClient.new_for_bus_sync(
                Gio.BusType.SYSTEM, Gio.DBusObjectManagerClientFlags.NONE, BLUEZ, "/", None, None, None)
            self.adapter = next((o.get_object_path() for o in self.om.get_objects()
                                 if o.get_interface("org.bluez.Adapter1")), None)
            if not self.adapter:
                raise RuntimeError("no Bluetooth adapter")
            self.node = Gio.DBusNodeInfo.new_for_xml(XML)
            self.om.connect("object-added", lambda m, o: self._device_seen(o, fresh=True))
            self.om.connect("interface-proxy-properties-changed", self._props_changed)
            self.bus.register_object(APP, self.node.lookup_interface("org.freedesktop.DBus.ObjectManager"),
                                     self._om_call, None, None)
            self.ok = True
            self.note = "on"
        except Exception as ex:
            self.note = f"Bluetooth not available: {ex}"
            self.e._log(what="bluetooth", note=self.note)
        engine.transports.append(self)
        if self.ok:
            self.group_changed()
            threading.Thread(target=self._tick, daemon=True).start()

    def _log(self, note):
        self.e._log(what="bluetooth", note=note)

    def _call(self, path, iface, method, args=None, timeout=20000):
        """A BlueZ call that waits for its answer. Only for the worker threads (connecting, writing): on the main
        loop it would freeze BoostBar, and BlueZ's calls back into us (which the main loop serves) would go unanswered."""
        return self.bus.call_sync(BLUEZ, path, iface, method, args, None, Gio.DBusCallFlags.NONE, timeout, None)

    def _steps(self, gen, done=None):
        """Runs BlueZ calls one after another without blocking the main loop. The generator yields
        (path, interface, method, args) and is sent back (result, error) when BlueZ answers."""
        def step(val):
            try:
                req = gen.send(val)
            except StopIteration:
                if done:
                    done()
                return
            except Exception as ex:
                self._log(f"sync failed: {ex}")
                if done:
                    done()
                return
            path, iface, method, args = req

            def answered(bus, res):
                try:
                    step((bus.call_finish(res), None))
                except Exception as ex:
                    step((None, ex))
            self.bus.call(BLUEZ, path, iface, method, args, None, Gio.DBusCallFlags.NONE, 20000, None, answered)
        step(None)

    # ---- what we advertise and scan for ------------------------------------------------------------------
    def _wanted(self):
        ids = []
        if self.e.store.get("bluetooth") is False:  # Bluetooth switched off on this machine (BoostBar's Enable Bluetooth)
            return ids
        hu = self.e.hold_ble_uuid()
        if hu:
            ids.append(hu)                          # 0.4.21: pairing screen open; first, so it fits the advertisement
        secret = self.e.group_secret()
        if secret and self.e.store.get("enabled"):
            ids.append(C.group_ble_uuid(secret))
        inv = self.e.invite_open()
        if inv:
            ids.append(C.invite_ble_uuid(inv["key"]))
        if self.invite_waiter and self.invite_waiter[0] not in ids:
            ids.append(self.invite_waiter[0])      # joining: advertise too, in case the inviter cannot
        return ids

    def _my_invite_uuid(self):
        hu = self.e.hold_inviter_uuid()
        if hu:
            return hu                               # pairing by holding keys, as the inviter: the joiner speaks first
        inv = self.e.invite_open()
        return C.invite_ble_uuid(inv["key"]) if inv else None

    def group_changed(self):
        if self.ok:
            GLib.idle_add(self._sync)

    invite_changed = group_changed

    def _tick(self):
        n = 0
        while True:
            time.sleep(2)
            n += 1
            if n % 8 == 0:
                GLib.idle_add(self._sync)
            GLib.idle_add(self._recheck)            # devices we held back from may be ready to dial now

    def _recheck(self):
        if self.scanning_for:
            for o in self.om.get_objects():
                self._device_seen(o)
        return False

    def _sync(self):
        """Brings the advertisement, our services and the scan in line with what we want. On the main loop; its
        BlueZ calls don't wait there, and a sync asked for while one runs happens when it ends."""
        if self.syncing:
            self.resync = True
            return False

        def all_steps():
            yield from self._sync_peripheral(self._wanted())
            yield from self._sync_scan()

        def finished():
            self.syncing = False
            if self.resync:
                self.resync = False
                GLib.idle_add(self._sync)
        self.syncing = True
        self._steps(all_steps(), finished)
        return False

    # ---- peripheral --------------------------------------------------------------------------------------
    def _om_call(self, conn, sender, path, iface, method, params, inv):
        out = {}
        for i, (uuid, s) in enumerate(self.services.items()):
            sp = s["path"]
            out[sp] = {"org.bluez.GattService1": {"UUID": GLib.Variant("s", uuid), "Primary": GLib.Variant("b", True)}}
            for cp, cu, flags in ((sp + "/rx", RX, RX_FLAGS), (sp + "/tx", TX, TX_FLAGS)):
                out[cp] = {"org.bluez.GattCharacteristic1": {
                    "UUID": GLib.Variant("s", cu), "Service": GLib.Variant("o", sp), "Flags": GLib.Variant("as", flags)}}
        inv.return_value(GLib.Variant("(a{oa{sa{sv}}})", (out,)))

    ADV_RETRY = 300      # seconds before an advertisement BlueZ refused is tried again (some adapters can't)

    def _sync_peripheral(self, want):
        """Steps for _steps: our services and advertisement registered with BlueZ for the ids in want."""
        if set(want) == set(self.services) and (self.adv_id or not want):
            return
        if (set(want) == set(self.services) and self.adv_failed and self.adv_failed[0] == set(want)
                and time.time() - self.adv_failed[1] < self.ADV_RETRY):
            return                                  # refused a moment ago: not every 16 s, which kept BlueZ busy
        yield (self.adapter, "org.bluez.GattManager1", "UnregisterApplication", GLib.Variant("(o)", (APP,)))
        for s in self.services.values():
            for rid in s["reg"]:
                self.bus.unregister_object(rid)
            if s["pipe"]:
                s["pipe"].close()
        self.services = {}
        if self.adv_id:
            yield (self.adapter, "org.bluez.LEAdvertisingManager1", "UnregisterAdvertisement",
                   GLib.Variant("(o)", (APP + "/adv",)))
            self.bus.unregister_object(self.adv_id)
            self.adv_id = None
        if not want:
            return
        svc_i, chr_i = (self.node.lookup_interface("org.bluez.GattService1"),
                        self.node.lookup_interface("org.bluez.GattCharacteristic1"))
        for i, uuid in enumerate(want):
            sp = f"{APP}/s{i}"
            s = {"path": sp, "pipe": None, "deframer": None, "device": None, "confirm": threading.Event(), "reg": []}
            s["reg"].append(self.bus.register_object(sp, svc_i, None, self._prop(
                {"UUID": GLib.Variant("s", uuid), "Primary": GLib.Variant("b", True)}), None))
            s["reg"].append(self.bus.register_object(sp + "/rx", chr_i, lambda *a, u=uuid: self._chr_call(u, *a), self._prop(
                {"UUID": GLib.Variant("s", RX), "Service": GLib.Variant("o", sp), "Flags": GLib.Variant("as", RX_FLAGS),
                 "Value": GLib.Variant("ay", b"")}), None))
            s["reg"].append(self.bus.register_object(sp + "/tx", chr_i, lambda *a, u=uuid: self._chr_call(u, *a), self._prop(
                {"UUID": GLib.Variant("s", TX), "Service": GLib.Variant("o", sp), "Flags": GLib.Variant("as", TX_FLAGS),
                 "Value": GLib.Variant("ay", b"")}), None))
            self.services[uuid] = s
        _, err = yield (self.adapter, "org.bluez.GattManager1", "RegisterApplication", GLib.Variant("(oa{sv})", (APP, {})))
        if err:
            self.can_advertise = False
            self.adv_failed = (set(want), time.time())
            self._log(f"cannot offer our services: {err}")
            return
        self.adv_uuids = list(want)
        self.adv_id = self.bus.register_object(
            APP + "/adv", self.node.lookup_interface("org.bluez.LEAdvertisement1"),
            lambda c, s, p, i, m, a, inv: inv.return_value(None),
            self._prop({"Type": GLib.Variant("s", "peripheral"), "ServiceUUIDs": GLib.Variant("as", want)}), None)
        _, err = yield (self.adapter, "org.bluez.LEAdvertisingManager1", "RegisterAdvertisement",
                        GLib.Variant("(oa{sv})", (APP + "/adv", {})))
        if err:
            self.bus.unregister_object(self.adv_id)
            self.adv_id = None
            self.can_advertise = False
            self.adv_failed = (set(want), time.time())
            self._log(f"cannot advertise (other machines can still find this one by connecting to them): {err}")
            return
        self.adv_failed = None
        self.can_advertise = True

    @staticmethod
    def _prop(values):
        return lambda conn, sender, path, iface, name: values.get(name)

    def _chr_call(self, uuid, conn, sender, path, iface, method, params, inv):
        s = self.services.get(uuid)
        if s is None:
            return inv.return_dbus_error("org.bluez.Error.Failed", "gone")
        if method == "WriteValue":
            data, opts = bytes(params.unpack()[0]), params.unpack()[1]
            dev = opts.get("device", "?")
            # The knock opens a new pipe: leftovers from an earlier connection can't swallow the new one's frames.
            knock = data == KNOCK
            if knock and s["pipe"] is not None:
                s["pipe"].close()
                s["pipe"] = None
            if s["pipe"] is None or s["device"] != dev or s["pipe"].closed:
                if s["pipe"]:
                    s["pipe"].close()
                mtu = int(opts.get("mtu", 23))
                s["device"], s["deframer"], s["seq"] = dev, P.Deframer(), Seq(1 if knock else None)
                s["pipe"] = P.QueuePipe(lambda frame, s=s, mtu=mtu: self._notify_out(s, frame, mtu), "bluetooth")
                s["knocked"] = knock
                self._log(f"connected as peripheral to {str(dev)[-17:]}, piece size {max(20, min(mtu - 3, 500))} bytes, "
                          f"fast mode (notifications)" + ("" if knock else ", no knock first"))
                w = self.invite_waiter
                if w and w[0] == uuid:              # we are the joiner and the inviter connected to us
                    w[2].setdefault("pipe", s["pipe"])
                    w[1].set()
                else:
                    threading.Thread(target=self.e.handle_pipe, args=(s["pipe"], False), daemon=True).start()
            if knock:
                return inv.return_value(None)
            self.e.trace("ble piece in", f"{len(data)} B written to us")
            try:
                for f in s["deframer"].push(s["seq"].strip(data)):
                    if not s["knocked"]:
                        s["knocked"] = True
                        if f == b"\x00":           # the central's opening knock
                            continue
                    s["pipe"].feed(f)
            except Exception as ex:
                self._log(f"closing the link: {ex}")
                s["pipe"].close()
            inv.return_value(None)
        elif method == "Confirm":
            s["confirm"].set()
            inv.return_value(None)
        elif method == "StartNotify":
            self._log("a machine subscribed to our notifications")
            inv.return_value(None)
        elif method == "StopNotify":
            self._log("a machine unsubscribed from our notifications")
            if s["pipe"]:
                s["pipe"].close()
            inv.return_value(None)
        elif method == "ReadValue":
            inv.return_value(GLib.Variant("(ay)", (b"",)))
        else:
            inv.return_value(None)

    def _notify_out(self, s, frame, mtu):
        data = P.frame(frame)
        step = max(20, min(mtu - 3, 500)) - 1          # one byte of each piece is its number
        for i in range(0, len(data), step):
            t0 = time.time()
            self.bus.emit_signal(None, s["path"] + "/tx", "org.freedesktop.DBus.Properties", "PropertiesChanged",
                                 GLib.Variant("(sa{sv}as)", ("org.bluez.GattCharacteristic1",
                                                             {"Value": GLib.Variant("ay", s["seq"].tag(data[i:i + step]))}, [])))
            self.e.trace("ble notify", f"{min(step, len(data) - i)} B handed to BlueZ in {(time.time() - t0) * 1000:.1f} ms")

    # ---- central -----------------------------------------------------------------------------------------
    def _sync_scan(self):
        """Steps for _steps: scanning for the ids we want (every advertisement while the pairing screen is open)."""
        want = set(self._wanted())
        every = self.e.hold is not None             # pairing screen open: see every advertisement, for the screen ids
        if want == self.scanning_for and every == getattr(self, "scanning_every", False):
            return
        self.scanning_every = every
        if self.scanning_for:
            yield (self.adapter, "org.bluez.Adapter1", "StopDiscovery", None)
        self.scanning_for = set()
        if not want:
            return
        f = {"Transport": GLib.Variant("s", "le")}
        if every:
            f["DuplicateData"] = GLib.Variant("b", True)
        else:
            f["UUIDs"] = GLib.Variant("as", sorted(want))
        _, err = yield (self.adapter, "org.bluez.Adapter1", "SetDiscoveryFilter", GLib.Variant("(a{sv})", (f,)))
        if not err:
            _, err = yield (self.adapter, "org.bluez.Adapter1", "StartDiscovery", None)
        if err and "InProgress" not in str(err):
            self._log(f"cannot scan: {err}")
            return
        self.scanning_for = want
        for o in self.om.get_objects():
            self._device_seen(o)

    def _props_changed(self, mgr, obj, iface, changed, invalidated):
        name = iface.get_interface_name()
        if name == "org.bluez.Device1":
            c = changed.unpack()
            self._device_seen(obj, fresh="RSSI" in c or "UUIDs" in c)
            if c.get("Connected") is False:
                self._log(f"link to {obj.get_object_path()[-17:]} dropped by the system")
                p = self.central_up.pop(obj.get_object_path(), None)
                if p:
                    p.close()
                for s in self.services.values():
                    if s["device"] == obj.get_object_path() and s["pipe"]:
                        s["pipe"].close()
        elif name == "org.bluez.GattCharacteristic1":
            c = changed.unpack()
            cb = getattr(self, "_notify", {}).get(obj.get_object_path())
            if cb and "Value" in c:
                cb(bytes(c["Value"]))

    def _device_seen(self, obj, fresh=False):
        dev = obj.get_interface("org.bluez.Device1")
        if dev is None:
            return
        path = obj.get_object_path()
        uu = dev.get_cached_property("UUIDs")
        uuids = set(u.lower() for u in (uu.unpack() if uu else []))
        if fresh and self.e.hold is not None:       # BlueZ keeps old ids: only a new advertisement counts
            for u in uuids:
                got = H.parse_presence(u)
                if got:
                    rs = dev.get_cached_property("RSSI")
                    self.e.hold_seen(got[0], got[1], rssi=rs.unpack() if rs else None)
        hit = uuids & self.scanning_for
        if not hit or path in self.central_up:
            return
        uuid = sorted(hit)[0]
        secret = self.e.group_secret()
        if secret and uuid == C.group_ble_uuid(secret) and not self.e.ble_may_dial(path):
            return                                  # invitations are always dialed at once
        self.central_up[path] = None
        threading.Thread(target=self._connect, args=(path, uuid), daemon=True).start()

    def _connect(self, path, uuid):
        started, pipe = time.time(), None
        try:
            self._call(path, "org.bluez.Device1", "Connect", None, 30000)
            rx = tx = None
            for _ in range(100):
                svc = [o.get_object_path() for o in self.om.get_objects()
                       if o.get_object_path().startswith(path + "/") and o.get_interface("org.bluez.GattService1")
                       and o.get_interface("org.bluez.GattService1").get_cached_property("UUID").unpack().lower() == uuid]
                for o in self.om.get_objects():
                    ch = o.get_interface("org.bluez.GattCharacteristic1")
                    if ch and svc and o.get_object_path().startswith(svc[0] + "/"):
                        cu = ch.get_cached_property("UUID").unpack().lower()
                        rx, tx = (o if cu == RX else rx), (o if cu == TX else tx)
                if rx and tx:
                    break
                time.sleep(0.2)
            if not (rx and tx):
                raise RuntimeError("ClipBridge service not found on the device")
            rxp, txp = rx.get_object_path(), tx.get_object_path()
            rxi = rx.get_interface("org.bluez.GattCharacteristic1")
            fl = rxi.get_cached_property("Flags")
            fast = "write-without-response" in (fl.unpack() if fl else [])

            def piece():
                # The MTU is agreed just after connecting, so it is read for every frame, not once.
                m = rxi.get_cached_property("MTU")
                return max(20, min((m.unpack() if m else 23) - 3, 500))
            self._log(f"connected as central to {path[-17:]}, piece size {piece()} bytes, "
                      + ("fast mode (writes without response)" if fast else "slow mode (acknowledged writes: older ClipBridge)"))

            seq, sent = Seq(0), [0]

            def out(frame):
                data = P.frame(frame)
                i = 0
                while i < len(data):
                    step = piece() - 1                 # one byte of each piece is its number
                    t0 = time.time()
                    # Every 8th piece asks for a reply: writes are handled in order, so the reply means the other
                    # side has taken everything before it, and we never run far ahead of it.
                    sent[0] += 1
                    wtype = "request" if not fast or sent[0] % BARRIER == 0 else "command"
                    try:
                        self._call(rxp, "org.bluez.GattCharacteristic1", "WriteValue", GLib.Variant(
                            "(aya{sv})", (seq.tag(data[i:i + step]), {"type": GLib.Variant("s", wtype)})))
                    except Exception as ex:
                        self.e.trace("ble write", f"{min(step, len(data) - i)} B FAILED after {(time.time() - t0) * 1000:.0f} ms: {ex}")
                        raise P.PipeClosed(str(ex))
                    self.e.trace("ble barrier" if fast and wtype == "request" else "ble write",
                                 f"{min(step, len(data) - i)} B " + ("sent" if wtype == "command" else "acknowledged")
                                 + f" in {(time.time() - t0) * 1000:.1f} ms")
                    i += step
            pipe = P.QueuePipe(out, "bluetooth")
            de = P.Deframer()

            def got(data):
                self.e.trace("ble piece in", f"{len(data)} B notified to us")
                try:
                    for f in de.push(seq.strip(data)):
                        pipe.feed(f)
                except Exception as ex:
                    self._log(f"closing the link: {ex}")
                    pipe.close()
            self._notify = getattr(self, "_notify", {})
            self._notify[txp] = got
            self._call(txp, "org.bluez.GattCharacteristic1", "StartNotify")
            self.central_up[path] = pipe
            out(b"\x00")                            # knock: opens the pipe on the peripheral
            w = self.invite_waiter
            if w and w[0] == uuid:                  # we are the joiner
                w[2].setdefault("pipe", pipe)
                w[1].set()
                return
            try:
                # Connecting to our own open invitation means the joiner is advertising: it speaks first.
                self.e.handle_pipe(pipe, initiator=(uuid != self._my_invite_uuid()))
            finally:
                self._notify.pop(txp, None)
                try:
                    self._call(path, "org.bluez.Device1", "Disconnect")
                except Exception:
                    pass
        except Exception as ex:
            self._log(f"connect failed: {ex}")
        finally:
            if not (self.invite_waiter and self.invite_waiter[0] == uuid):
                self.e.ble_dial_done(path, pipe, started)
            if self.central_up.get(path) is None or not (self.invite_waiter and self.invite_waiter[2].get("pipe")):
                self.central_up.pop(path, None)

    def find_invite(self, ikey, timeout):
        return self.find_hold(C.invite_ble_uuid(ikey), timeout)

    def find_hold(self, uuid, timeout):
        """Joins on this service id (an invitation's, or a pair's when pairing by holding keys)."""
        if not self.ok:
            return None
        ev, box = threading.Event(), {}
        self.invite_waiter = (uuid, ev, box)
        GLib.idle_add(self._sync)
        try:
            ev.wait(timeout)
            return box.get("pipe")
        finally:
            self.invite_waiter = None
            GLib.idle_add(self._sync)
