"""The ClipBridge core: group membership, the sync rules, transfers and their progress. No UI and no sockets
of its own; transports hand it Pipes and the shell hands it a clipboard. The Swift and C# cores follow the
same structure."""
import hashlib
import json
import os
import threading
import time

from . import crypto as C
from . import proto as P

LIMIT_NETWORK = 128 * 1024 * 1024          # default largest copy sent on the network; the user may choose more
NETWORK_CHOICES_MB = (128, 256, 512, 1024)
LIMIT_NETWORK_MAX = 1024 * 1024 * 1024     # largest copy a member accepts on the network, whatever the sender chose
ROUTE_MODES = ("auto", "network", "bluetooth")
SPEED_TEST_BYTES = 64 * 1024
MB = 1024 * 1024
# Speed test per path: first size, the smaller size used when the first would take too long, that limit in
# seconds, and the piece size.
SPEED_PLANS = {"network": (10 * MB, 1 * MB, 20.0, 256 * 1024), "bluetooth": (256 * 1024, 64 * 1024, 60.0, 4 * 1024)}
MY_OS = "linux"
SPEED_MAX = 16 * MB
SPEED_CHECK_AFTER = 2.0       # seconds into the first size before deciding it would take too long
LIMIT_BLUETOOTH = 4 * 1024 * 1024
LIMIT_BLUETOOTH_FILES = 1024 * 1024     # 0.4.14: files over Bluetooth (about 15 KB/s)
BLUETOOTH_SECONDS = 60
DEFAULT_BLE_RATE = 20_000.0
CHUNK = {"network": 32 * 1024, "bluetooth": 2 * 1024}
KEEP_DEFAULT = 120        # how long a copy stays available to hand to a machine that reconnects (0.4.11: 2 min, as Apple)
KEEP_CHOICES = (120, 300, 900)
INVITE_SECONDS = 120
INVITE_TRIES = 5
ROUTE_ORDER = {"network": 0, "bluetooth": 1}
IMAGE_MIMES = ("image/png", "image/jpeg")
SUMMARY_KEYS = ("chars", "words", "lines", "mime", "width", "height")



REPEAT_SECONDS = 30       # the same content arriving again this soon is not written again (PROTOCOL.md)


def ble_grade(ping_ms):
    """How fast a Bluetooth link is running, from the round trip of a small message (the same on every system:
    about one connection interval, 18 ms at 15 ms and 63-70 ms at 60 ms in tests)."""
    return "fast" if ping_ms < 30 else "ok" if ping_ms <= 50 else "slow"

def pack_files(files):
    """0.4.14: copied files travel as one bundle: b"CBF1", a 4-byte big-endian manifest length, the manifest
    {"files":[{"name","size","mtime"(ms)}]} as JSON, then each file's bytes in order. files: [(name, data, mtime_ms)]"""
    man = json.dumps({"files": [{"name": n, "size": len(d), "mtime": int(t)} for n, d, t in files]},
                     separators=(",", ":")).encode()
    return b"CBF1" + len(man).to_bytes(4, "big") + man + b"".join(d for _, d, _ in files)


def unpack_files(b):
    """The files in a bundle as [(safe name, data, mtime_ms)], or None if it isn't a whole, valid bundle."""
    if len(b) < 8 or b[:4] != b"CBF1":
        return None
    n = int.from_bytes(b[4:8], "big")
    if n <= 0 or 8 + n > len(b):
        return None
    try:
        lst = json.loads(b[8:8 + n].decode())["files"]
    except Exception:
        return None
    at, out = 8 + n, []
    for e in lst or []:
        size = int(e.get("size", -1))
        if size < 0 or at + size > len(b):
            return None
        out.append((safe_file_name(str(e.get("name", ""))), b[at:at + size], int(e.get("mtime", 0) or 0)))
        at += size
    return out if out and at == len(b) else None


def safe_file_name(s):
    """A received file name kept to its last part, without characters any of the three systems refuse."""
    last = [p for p in s.replace("\\", "/").split("/") if p]
    n = "".join("_" if c in '<>:"|?*' or ord(c) < 32 else c for c in (last[-1] if last else "")).strip().lstrip(".")
    return (n or "file")[:200]


def describe(kind, size, s):
    """One line for the hover and the log: what a copy was, never what it said."""
    sz = human(size)
    if kind == "files":                     # a files copy carries its count in "count" and in "lines"
        n = s.get("lines", 0)
        return f"{n} {'file' if n == 1 else 'files'}, {sz}"
    if kind == "image":
        fmt = {"image/png": "PNG", "image/jpeg": "JPEG"}.get(s.get("mime"), "image")
        return f"image ({fmt}), {sz}, {s.get('width', 0)} × {s.get('height', 0)}"
    return f"{kind}, {sz}, {s.get('chars', 0)} characters, {s.get('words', 0)} words, {s.get('lines', 0)} lines"


def human(n):
    n = float(n)
    if n < 1024:
        return f"{n:.0f} bytes"
    if n < 1024 * 1024:
        return f"{n / 1024:.1f} KB"
    return f"{n / 1024 / 1024:.1f} MB"


def now_ms() -> int:
    return int(time.time() * 1000)


class Transfer:
    def __init__(self, tid, direction, meta):
        self.id, self.direction = tid, direction
        self.kind, self.size = meta["kind"], meta["size"]
        self.summary = {k: meta.get(k, 0) for k in SUMMARY_KEYS}
        self.origin, self.ctr = meta.get("origin"), meta.get("ctr")
        self.peers = {}          # peer_id -> {"path", "done", "state"}
        self.started = time.time()
        self.finished = None
        self.samples = []        # (seconds since start, total bytes done)
        self.state = "active"    # active | done | failed | cancelled
        self.cancelled = False

    @property
    def done_bytes(self):
        return sum(p["done"] for p in self.peers.values())

    @property
    def total_bytes(self):
        return self.size * max(1, len(self.peers))

    @property
    def fraction(self):
        return 1.0 if self.total_bytes == 0 else min(1.0, self.done_bytes / self.total_bytes)

    def rate(self, over=1.0):
        """Bytes per second over the last `over` seconds."""
        if len(self.samples) < 2:
            return 0.0
        t1, b1 = self.samples[-1]
        for t0, b0 in reversed(self.samples):
            if t1 - t0 >= over:
                break
        return (b1 - b0) / (t1 - t0) if t1 > t0 else 0.0

    def avg_rate(self):
        dur = (self.finished or time.time()) - self.started
        return self.done_bytes / dur if dur > 0 else 0.0

    def seconds_left(self):
        r = self.rate(2.0) or self.avg_rate()
        return (self.total_bytes - self.done_bytes) / r if r > 0 else None

    def sample(self):
        self.samples.append((time.time() - self.started, self.done_bytes))
        if len(self.samples) > 2400:
            del self.samples[:1200]


class NullUI:
    def state_changed(self): pass
    def transfer(self, t: Transfer): pass
    def join_request(self, peer: dict, sas: str, respond): respond(False)
    def log(self, line: dict): pass
    def removed_from_group(self): pass


class Engine:
    def __init__(self, store, clipboard, ui=None, log_path=None):
        self.store, self.clip, self.ui = store, clipboard, ui or NullUI()
        self.lock = threading.RLock()
        self._write_lock = threading.Lock()   # clipboard writes, so an older copy never lands after a newer one
        self._local_pending = 0               # clipboard changes on this machine reported but not yet taken in
        self._deferred = None                 # an incoming copy whose clipboard write waits for those
        self.me = store.me
        self.sessions = {}            # peer_id -> [Session]
        self.transfers = {}           # tid -> Transfer (recent)
        self._recv = {}               # tid -> {"meta", "buf", "peer", "t"}
        self._out_current = None      # the outgoing Transfer in progress, if any
        self.latest = None            # {"meta", "data", "at"} newest copy seen, kept self.keep_seconds()
        self.ble_testing = 0          # Bluetooth speed tests running here: no dialing unknown devices meanwhile
        self.applied = (0, "")        # (ctr, origin) of the newest copy applied or sent
        self._wrote = {}              # sha256 hex -> time we wrote it to the clipboard
        self.last_copy = None         # summary for the idle hover
        self.ble_rate = {}            # peer_id -> bytes/s
        self._probes = {}             # probe id -> threading.Event, for the ping
        self._speed = {}              # speed tests this machine runs: id -> state
        self._speed_in = {}           # speed tests another machine sends us: id -> bytes so far
        self._speed_stop = set()      # speed tests another machine asked us to stop sending
        self.invite = None            # {"code", "key", "until", "tries"}
        self.portmap = None           # set by the network transport: portmap.PortMapper, the router forward
        self._where_sent = None       # the last `where` note sent, to send again only when it changes
        self.transports = []          # objects with invite_changed(), group_changed(), find_invite(...)
        self.log_lines = []
        self.log_path = log_path
        self.listen_port = None       # set by the network transport; told to members so they don't dial back
        self.show_content = False
        self.watch_only = False
        self.trace_until = 0.0        # Bluetooth trace runs until this time (set by a Bluetooth speed test)
        self._trace_n = 0
        self.peer_os = {}             # peer_id -> "mac", "windows" or "linux", from its hello
        self.ble_dev = {}             # Bluetooth device we may connect to -> dialing state (see ble_may_dial)
        self.ble_links = {}           # peer_id -> times a Bluetooth link to it was made, for the stability check
        self.last_speed_note = None   # why the last speed test did not run, for the window
        self.role_override = {}       # peer_id -> (id of the member that connects over Bluetooth, until or 0 = until changed)
        threading.Thread(target=self._keepalive, daemon=True).start()
        threading.Thread(target=self._where_loop, daemon=True).start()

    # ---- reachable from other networks (0.4.11) ------------------------------------------------------------
    def reachable_enabled(self):
        return self.store.get("reachable", True) is not False

    def set_reachable(self, on):
        self.store.set("reachable", bool(on))
        if self.portmap:
            self.portmap.poke()

    def reach_changed(self, pm):
        """The router forward changed (portmap.PortMapper): log it, tell members, refresh the menu."""
        note = {"ok": f"reachable from other networks at {pm.public}:{pm.external} ({pm.how})",
                "manual": f"the router did not forward a port: forward TCP {self.listen_port} to this machine by hand",
                "shared": f"not reachable from other networks: the router's address {pm.public} is shared by the "
                          "internet provider or by another router",
                "trying": "asking the router to forward a port", "off": "reachable from other networks: off"}[pm.state]
        self._log(what="reachable", note=note)
        self._send_where()
        self.ui.state_changed()

    def reach_status(self):
        """(state, text) for the menu."""
        pm = self.portmap
        if not self.reachable_enabled() or pm is None:
            return "off", "Off"
        return pm.state, {"ok": f"Yes, at {pm.public}:{pm.external}", "trying": "Asking the router...",
                          "manual": f"Router won't forward: forward TCP {self.listen_port} to this machine",
                          "shared": "No: the internet address is shared (provider or second router)",
                          "off": "Off"}[pm.state]

    def my_where(self):
        """The `where` note: where members can reach this machine directly (PROTOCOL.md section 8)."""
        from . import portmap
        port = self.listen_port
        lan = [f"{ip}:{port}" for ip in portmap.local_addresses()] if port else []
        pub = self.portmap.address() if self.portmap and self.reachable_enabled() else None
        return {"t": "where", "lan": lan[:8], "pub": pub}

    def _send_where(self):
        msg = self.my_where()
        self._where_sent = msg
        for ss in list(self.sessions.values()):
            if ss:
                self._send_quiet(ss[0], msg)

    def _got_where(self, mid, m):
        def ok(a):
            return isinstance(a, str) and len(a) < 64 and a.count(":") == 1 and a.split(":")[1].isdigit()
        lan = [a for a in (m.get("lan") or []) if ok(a)][:8]
        pub = m.get("pub") if ok(m.get("pub")) else None
        addrs = self.store.get("addrs", {}) or {}
        if addrs.get(mid, {}).get("lan") != lan or addrs.get(mid, {}).get("pub") != pub:
            self._log(what="where", peer=mid, note=f"reachable at {', '.join(lan + ([pub] if pub else [])) or 'no address'}")
        addrs[mid] = {"lan": lan, "pub": pub, "at": int(time.time())}
        self.store.set("addrs", addrs)
        if not self.has_session(mid, "network"):
            self._dial_where(mid)

    def _dial_where(self, mid):
        """Tries a member's addresses from its last `where` note: the local ones first, then the public one."""
        lan = next((t for t in self.transports if getattr(t, "kind", "") == "network" and hasattr(t, "connect")), None)
        a = (self.store.get("addrs", {}) or {}).get(mid)
        if not lan or not a:
            return
        for addr in a.get("lan", []) + ([a["pub"]] if a.get("pub") else []):
            ip, port = addr.split(":")
            lan.connect(ip, int(port))

    def _where_loop(self):
        """Every 30 s: send the `where` note again if this machine's addresses changed, and dial members that have no
        network connection at the addresses they last gave."""
        while True:
            time.sleep(30)
            try:
                if self.group and self.my_where() != self._where_sent:
                    self._send_where()
                for m in self.members():
                    if not self.has_session(m["id"], "network"):
                        self._dial_where(m["id"])
            except Exception:
                pass

    def keep_seconds(self):
        try:
            # 0.4.11 keeps it under a new name, so every machine starts again at the new 2-minute default
            return max(30, min(max(KEEP_CHOICES), int(self.store.get("keep_time", KEEP_DEFAULT))))
        except Exception:
            return KEEP_DEFAULT

    # ---- group -------------------------------------------------------------------------------------------
    @property
    def group(self):
        return self.store.get("group")

    def group_secret(self):
        g = self.group
        return C.unb64(g["secret"]) if g else None

    def members(self, include_me=False):
        g = self.group
        if not g:
            return []
        return [m for m in g["members"].values()
                if m["id"] not in g["removed"] and (include_me or m["id"] != self.me["id"])]

    def lookup_sign_pub(self, mid):
        g = self.group
        if not g or mid in g["removed"] or mid not in g["members"]:
            return None
        return C.unb64(g["members"][mid]["sign_pub"])

    def create_group(self):
        with self.lock:
            if self.group:
                return
            self.store.set("group", {"id": os.urandom(16).hex(), "secret": C.b64(os.urandom(32)),
                                     "members": {self.me["id"]: self.me}, "removed": {}, "ctr": 0})
        self._group_changed()

    def leave_group(self):
        with self.lock:
            self.store.set("group", None)
            sessions = [s for ss in self.sessions.values() for s in ss]
            self.sessions = {}
        for s in sessions:
            s.close()
        self._group_changed()

    def remove_member(self, mid):
        with self.lock:
            g = self.group
            if not g or mid == self.me["id"]:
                return
            g["removed"][mid] = now_ms()
            self.store.set("group", g)
            gone = self.sessions.pop(mid, [])
        self._broadcast_members(also=gone)
        for s in gone:
            s.close()
        self._group_changed()

    def _bundle(self):
        g = self.group
        return {"t": "members", "group_id": g["id"], "members": list(g["members"].values()), "removed": g["removed"]}

    def _merge_members(self, msg, from_id=None):
        changed = False
        with self.lock:
            g = self.group
            if not g or msg.get("group_id") != g["id"]:
                return
            for e in msg.get("members", []):
                try:
                    sp, ap = C.unb64(e["sign_pub"]), C.unb64(e["agree_pub"])
                    if e["id"] != C.member_id(sp, ap) or e["id"] in g["members"]:
                        continue
                except Exception:
                    continue
                g["members"][e["id"]] = {k: e.get(k) for k in ("id", "sign_pub", "agree_pub", "name", "platform", "added")}
                changed = True
            for mid, ts in msg.get("removed", {}).items():
                if mid not in g["removed"]:
                    g["removed"][mid] = ts
                    changed = True
            if changed:
                self.store.set("group", g)
            removed_me = self.me["id"] in g["removed"]
            drop = [s for mid in g["removed"] for s in self.sessions.pop(mid, [])]
        for s in drop:
            s.close()
        if removed_me:
            self.leave_group()
            self.ui.removed_from_group()
        elif changed:
            self._broadcast_members(skip=from_id)
            self._group_changed()

    def _broadcast_members(self, skip=None, also=()):
        g = self.group
        if not g:
            return
        msg = self._bundle()
        for s in list(also) + [ss[0] for mid, ss in list(self.sessions.items()) if ss and mid != skip]:
            try:
                s.send_json(msg)
            except Exception:
                pass

    def _group_changed(self):
        for t in self.transports:
            try:
                t.group_changed()
            except Exception:
                pass
        self.ui.state_changed()

    # ---- pairing -----------------------------------------------------------------------------------------
    def start_invite(self):
        if not self.group:
            self.create_group()
        code = C.new_code()
        self.invite = {"code": code, "key": C.invite_key(code), "until": time.time() + INVITE_SECONDS, "tries": 0}
        self._invite_changed()
        return code

    def cancel_invite(self):
        self.invite = None
        self._invite_changed()

    def invite_open(self):
        inv = self.invite
        if inv and time.time() > inv["until"]:
            self.invite = inv = None
            self._invite_changed()
        return inv

    def _invite_changed(self):
        for t in self.transports:
            try:
                t.invite_changed()
            except Exception:
                pass
        self.ui.state_changed()

    def handle_pairing_pipe(self, pipe: P.Pipe):
        """Inviter side: a pipe whose first frame is 0x21. Blocks until done."""
        inv = self.invite_open()
        if not inv:
            pipe.close()
            return
        key = inv["key"]
        hs = P.PairingInviter(pipe, key, self.me, self.store.sign)
        try:
            hs.start()
        except Exception as e:
            if "wrong code" in str(e) and self.invite:
                self.invite["tries"] += 1
                if self.invite["tries"] >= INVITE_TRIES:
                    self.cancel_invite()
            self._log(what="refused", src=pipe.kind, note=f"pairing: {e}")
            pipe.close()
            return
        done = threading.Event()
        answer = {}

        def respond(ok):
            answer["ok"] = bool(ok)
            done.set()
        self.ui.join_request(hs.peer, hs.sas, respond)
        done.wait(INVITE_SECONDS + 60)
        try:
            if answer.get("ok"):
                with self.lock:
                    g = self.group
                    g["members"][hs.peer["id"]] = hs.peer
                    g["removed"].pop(hs.peer["id"], None)
                    self.store.set("group", g)
                b = self._bundle()
                b["secret"] = g["secret"]
                hs.approve(b)
                self.cancel_invite()
                self._log(what="member added", src=pipe.kind, note=hs.peer["name"])
                self._broadcast_members()
                self._group_changed()
            else:
                hs.decline()
        finally:
            pipe.close()

    def join_with_pipe(self, pipe: P.Pipe, ikey: bytes, on_sas) -> bool:
        """Joiner side. `on_sas(sas, peer)` is called so the shell can show the number. Blocks until decided."""
        hs = P.PairingJoiner(pipe, ikey, self.me, self.store.sign)
        try:
            sas = hs.start()
            on_sas(sas, hs.peer)
            b = hs.finish()
            g = {"id": b["group_id"], "secret": b["secret"], "members": {}, "removed": b.get("removed", {}), "ctr": 0}
            for e in b["members"]:
                g["members"][e["id"]] = e
            g["members"][self.me["id"]] = self.me
            self.store.set("group", g)
            self._log(what="joined group", src=pipe.kind, note=hs.peer["name"])
            self._group_changed()
            return True
        except Exception as e:
            self._log(what="join failed", src=pipe.kind, note=str(e))
            return False
        finally:
            pipe.close()

    def join(self, code: str, on_sas, timeout=10.0) -> str:
        """Finds the inviting machine on every transport and joins. Returns 'ok', 'not found' or 'failed'."""
        ikey = C.invite_key(code)
        found = threading.Event()
        box = {}

        def search(t):
            try:
                p = t.find_invite(ikey, timeout)
            except Exception:
                p = None
            if p is None:
                return
            with self.lock:
                first = "pipe" not in box
                if first:
                    box["pipe"] = p
            if first:
                found.set()
            else:
                p.close()
        threads = [threading.Thread(target=search, args=(t,), daemon=True) for t in self.transports]
        for th in threads:
            th.start()
        found.wait(timeout + 1)
        pipe = box.get("pipe")
        if pipe is None:
            return "not found"
        return "ok" if self.join_with_pipe(pipe, ikey, on_sas) else "failed"

    # ---- sessions ----------------------------------------------------------------------------------------
    def handle_pipe(self, pipe: P.Pipe, initiator: bool):
        """Run by a transport for every new connection. Blocks for the life of the connection."""
        orig = pipe
        if not initiator:
            # Peek the first frame to tell a pairing attempt from a member session.
            try:
                first = pipe.recv(P.HS_TIMEOUT)
            except Exception:
                pipe.close()
                return
            replay = _Replay(pipe, first)
            if first[:1] == b"\x21":
                orig.pairing = True              # pairing has its own limit (five wrong tries close the invitation)
                return self.handle_pairing_pipe(replay)
            pipe = replay
        secret = self.group_secret()
        if secret is None:
            pipe.close()
            return
        try:
            s = P.session_handshake(pipe, initiator, self.me["id"], self.store.sign, secret, self.lookup_sign_pub)
        except Exception as e:
            self._log(what="refused", src=pipe.kind, note=str(e))
            pipe.close()
            return
        orig.peer_id = s.peer_id                # tells the transport which member was at the other end
        self._run_session(s)

    def _run_session(self, s: P.Session):
        with self.lock:
            lst = self.sessions.setdefault(s.peer_id, [])
            # Both ends may connect to each other at once. Keep one connection per path: the one started by
            # the member with the smaller id.
            init = lambda x: self.me["id"] if x.initiator else x.peer_id
            twin = next((e for e in lst if e.kind == s.kind), None)
            loser = None
            if twin is not None and s.kind == "bluetooth":
                # Bluetooth: a link not heard from for 10 s is replaced; otherwise the link whose connecting
                # side is the preferred one stays (see _prefers_me_central), and between equals the older one.
                pref = lambda x: x.initiator == self._prefers_me_central(s.peer_id)
                if time.time() - twin.last_recv > 10 or (pref(s) and not pref(twin)):
                    loser = twin
                else:
                    loser = s
            elif twin is not None:
                loser = s if init(twin) <= init(s) else twin
            lst.append(s)
            lst.sort(key=lambda x: (ROUTE_ORDER.get(x.kind, 9), init(x)))
        if loser is not None and loser is not s:
            loser.close()
        elif loser is s:
            with self.lock:
                self.sessions[s.peer_id].remove(s)
            s.close()
            return
        if s.kind == "bluetooth":
            with self.lock:
                self.ble_links.setdefault(s.peer_id, []).append(time.time())
                self.ble_links[s.peer_id] = [t for t in self.ble_links[s.peer_id] if time.time() - t < 300]
        self._log(what="connected", src=s.kind, peer=s.peer_id,
                  note=("we connected to it" if s.initiator else "it connected to us") if s.kind == "bluetooth" else None)
        if s.kind == "network" and self.ble_role_setting() != "auto":   # a fixed testing role survives restarts
            v = self.ble_role_setting()
            threading.Thread(target=self.set_ble_role, args=(s.peer_id, self.me["id"] if v == "me" else s.peer_id),
                             daemon=True).start()
        self.ui.state_changed()
        try:
            s.send_json(self._bundle())
            s.send_json({"t": "hello", "ctr": self.applied[0], "origin": self.applied[1], "port": self.listen_port,
                         "os": MY_OS})
            s.send_json(self.my_where())
            if s.kind == "bluetooth":
                if self.tracing():
                    s.tracer = self.trace
                if s.initiator:
                    self.probe(s)
            while True:
                typ, val = s.recv(None)
                if typ == "J":
                    self._on_json(s, val)
                else:
                    self._on_chunk(s, *val)
        except Exception as e:
            reason = str(e)
        finally:
            with self.lock:
                if s in self.sessions.get(s.peer_id, []):
                    self.sessions[s.peer_id].remove(s)
                    if not self.sessions[s.peer_id]:
                        del self.sessions[s.peer_id]
                dead = [tid for tid, r in self._recv.items() if r["session"] is s]
            for tid in dead:
                self._fail_recv(tid, "connection lost")
            s.close()
            self._log(what="disconnected", src=s.kind, peer=s.peer_id,
                      note=reason + (f" ({s.counters()})" if s.kind == "bluetooth" else ""))
            self.ui.state_changed()

    TRACE_MAX = 6000          # lines per trace, so a stuck test can't fill the disk

    def tracing(self):
        return time.time() < self.trace_until and self._trace_n < self.TRACE_MAX

    def trace(self, where, detail):
        """One line of the Bluetooth trace, written only while a trace runs."""
        if not self.tracing():
            return
        self._trace_n += 1
        self._log(what="ble trace", src=where, note=detail)

    def set_trace(self, secs, why):
        on = secs > 0
        self.trace_until = time.time() + secs if on else 0.0
        if on:
            self._trace_n = 0
        with self.lock:
            ble = [x for ss in self.sessions.values() for x in ss if x.kind == "bluetooth"]
        for s in ble:
            s.tracer = self.trace if on else None
        self._log(what="ble trace", src="trace", note=("on: " if on else "off: ") + why
                  + "".join(f"; link to {self.name_of(s.peer_id)} {s.counters()}" for s in ble))

    KEEPALIVE_AFTER = 10.0    # seconds of silence on a Bluetooth link before sending a ping
    ONE_WAY_AFTER = 5.0       # seconds after that ping went out with no answer: the link only works one way
    DEAD_AFTER = 40.0         # seconds of silence before the link is dropped, whatever else is going on
    STUCK_AFTER = 120.0       # ... even while the ping is still waiting behind a long send

    def _keepalive(self):
        """Bluetooth can stop carrying data, in one direction or both, without either side being told. A quiet
        link gets a ping; a link that doesn't answer is closed, so it is made again and the status shown is true."""
        while True:
            time.sleep(2.5)
            now = time.time()
            with self.lock:
                ble = [x for ss in self.sessions.values() for x in ss if x.kind == "bluetooth"]
            for s in ble:
                quiet = now - s.last_recv
                done = getattr(s, "ping_done", 0.0)
                sending_ping = s.last_ping > done and s.last_ping > s.last_recv
                if quiet > self.STUCK_AFTER or (quiet > self.DEAD_AFTER and not sending_ping):
                    self._log(what="bluetooth", peer=s.peer_id, note=f"no answer for {quiet:.0f} s, reconnecting ({s.counters()})")
                    s.close()
                elif done > s.last_recv and now - done > self.ONE_WAY_AFTER:
                    self._log(what="bluetooth", peer=s.peer_id,
                              note=f"one-way link: no answer to a ping sent {now - done:.0f} s ago, reconnecting ({s.counters()})")
                    s.close()
                elif quiet > self.KEEPALIVE_AFTER and now - s.last_ping > self.KEEPALIVE_AFTER:
                    s.last_ping = now
                    threading.Thread(target=self._send_ping, args=(s,), daemon=True).start()

    @staticmethod
    def _send_ping(s):
        try:
            s.send_json({"t": "probe", "n": "keepalive", "want": 0})
            s.ping_done = time.time()
        except Exception:
            pass

    # ---- Bluetooth: who connects to whom ----------------------------------------------------------------
    def _prefers_me_central(self, mid):
        """Which side of a Bluetooth link to this member should do the connecting. A Mac can't ask for a faster
        connection and Windows can, so a Mac lets a Windows or Linux machine connect to it; otherwise the
        member with the smaller id connects."""
        o = self.role_override.get(mid)
        if o and (o[1] == 0 or time.time() < o[1]):
            return o[0] == self.me["id"]
        po = self._os_of(mid)
        if MY_OS != "mac" and po == "mac":
            return True
        if MY_OS == "mac" and po and po != "mac":
            return False
        return self.me["id"] < mid

    def _role_fixed(self, mid):
        o = self.role_override.get(mid)
        return bool(o) and (o[1] == 0 or time.time() < o[1])

    def _os_of(self, mid):
        """A member's OS: from its hello, else from its member entry."""
        if mid in self.peer_os:
            return self.peer_os[mid]
        g = self.group
        p = ((g or {}).get("members", {}).get(mid) or {}).get("platform")
        return p if p in ("mac", "windows", "linux") else None

    def _pc_pair(self, mid):
        """0.4.13: between two PCs Bluetooth is a fallback only (one side has to be the Windows peripheral, which
        backs up): no Bluetooth while the network links them, and otherwise only the lower id connects."""
        o = self._os_of(mid)
        return MY_OS != "mac" and o is not None and o != "mac" and not self._role_fixed(mid)

    def _network_up(self, mid, now):
        return any(x.kind == "network" and now - x.last_recv < 60 for x in self.sessions.get(mid, []))

    YIELD_SECONDS = 20.0      # how long the side that shouldn't connect waits for the other one to

    def ble_may_dial(self, dev):
        """Asked by a Bluetooth transport before it connects to a machine advertising our group: whether to
        connect now. Spaces out attempts after short-lived links, doesn't dial a member we already have a live
        link to, and lets the preferred side connect first. Logs only when the answer changes."""
        now = time.time()
        with self.lock:
            d = self.ble_dev.setdefault(dev, {"mid": None, "next": 0.0, "fails": 0, "seen": now, "why": None})
            mid = d["mid"]
            if now < d["next"]:
                why, text = "wait", f"waiting {d['next'] - now:.0f} s before connecting again"
            elif mid and any(x.kind == "bluetooth" and now - x.last_recv < 20 for x in self.sessions.get(mid, [])):
                why, text = "linked", "already linked"
            elif mid is None and self._all_ble_linked(now):
                why, text = "unknown", "not trying an unknown device: every member is already linked"
            elif mid is None and self.ble_testing:
                why, text = "unknown", "not trying an unknown device during a Bluetooth speed test"
            elif mid and self._pc_pair(mid) and self._network_up(mid, now):
                why, text = "pcnet", "not connecting: the network links us, and between two PCs Bluetooth is only a fallback"
            elif mid and self._pc_pair(mid) and not self._prefers_me_central(mid):
                why, text = "yield", "the other PC connects (the one with the lower id)"
            elif mid and not self._prefers_me_central(mid) and self._role_fixed(mid):
                why, text = "yield", "the other side connects (Bluetooth role set for testing)"
            elif mid and not self._prefers_me_central(mid) and now - d["seen"] < self.YIELD_SECONDS:
                why, text = "yield", f"leaving it {self.YIELD_SECONDS:.0f} s to connect to us first"
            else:
                why, text = "dial", "connecting"
            changed = why != d["why"]
            d["why"] = why
        if changed:
            self._log(what="bluetooth", peer=mid, note=f"device {dev[-8:]}: {text}")
        return why == "dial"

    def _all_ble_linked(self, now):
        ms = self.members()
        return bool(ms) and all(any(x.kind == "bluetooth" and now - x.last_recv < 20 for x in self.sessions.get(m["id"], []))
                                for m in ms)

    def ble_keep_dialing(self, dev):
        """Asked about once a second by a Bluetooth transport while a connection it started is still being set up:
        False cancels it. A device not yet known to be a member is given up once every member is linked, or while
        a Bluetooth speed test runs, so it doesn't take radio time from the links in use."""
        with self.lock:
            d = self.ble_dev.get(dev)
            if d and d["mid"]:
                return True
            return not (self.ble_testing or self._all_ble_linked(time.time()))

    def ble_dial_done(self, dev, pipe, started):
        """Told by a Bluetooth transport when a link it made ends (or never got going)."""
        now = time.time()
        mid = getattr(pipe, "peer_id", None) if pipe is not None else None
        lasted = now - started
        with self.lock:
            d = self.ble_dev.setdefault(dev, {"mid": None, "next": 0.0, "fails": 0, "seen": now, "why": None})
            if mid:
                d["mid"] = mid
            if mid and lasted >= 10:              # a link that got going and lasted; a slow failure counts as a failure
                d["fails"], wait = 0, 1
            else:
                d["fails"] += 1
                wait = min(30, 2 ** d["fails"])
            d["next"], d["seen"], d["why"] = now + wait, now, None
        self._log(what="bluetooth", peer=mid, note=f"device {dev[-8:]}: " + ("link ended" if mid else "no link made")
                  + f" after {lasted:.1f} s, next try in {wait} s")

    # ---- Bluetooth roles, for testing (PROTOCOL.md: ble_role) ------------------------------------------------
    def set_ble_role(self, mid, central, secs=0, after_test=False):
        """Which member connects over Bluetooth to `mid`: `central` is a member id, or "" for automatic. `secs` 0
        means until changed. Both machines are told, the link in the wrong role is closed, and the side that should
        now connect dials at once."""
        with self.lock:
            ss = [x for x in self.sessions.get(mid, []) if x.kind == "network"] + \
                 [x for x in self.sessions.get(mid, []) if x.kind == "bluetooth"]
        for s in ss[:1]:
            msg = {"t": "ble_role", "central": central, "secs": secs}
            if after_test:
                msg["after_test"] = True
            self._send_quiet(s, msg)
        self._apply_role(mid, central, secs, "set here")

    def _apply_role(self, mid, central, secs, why):
        with self.lock:
            if central:
                self.role_override[mid] = (central, time.time() + secs if secs else 0)
            else:
                self.role_override.pop(mid, None)
            for d in self.ble_dev.values():         # dial now: no backoff, no waiting for the other side
                d.update(next=0.0, fails=0, seen=time.time(), why=None)
            wrong = [x for x in self.sessions.get(mid, []) if x.kind == "bluetooth"
                     and central and x.initiator != (central == self.me["id"])]
        who = "automatic" if not central else ("this machine connects" if central == self.me["id"] else
                                              f"{self.name_of(mid)} connects")
        self._log(what="bluetooth", peer=mid, note=f"Bluetooth role: {who}" + (f" for {secs:.0f} s" if central and secs else "")
                  + f" ({why})")
        for x in wrong:
            self._log(what="bluetooth", peer=mid, note="closing the Bluetooth link to swap roles")
            x.close()

    def ble_role_setting(self):
        v = self.store.get("ble_role") or "auto"
        return v if v in ("auto", "me", "other") else "auto"

    def set_ble_role_setting(self, v):
        """The testing menu's Bluetooth role, for every member: "auto", "me" (this machine connects) or "other"."""
        self.store.set("ble_role", v)
        for m in self.members():
            self.set_ble_role(m["id"], "" if v == "auto" else (self.me["id"] if v == "me" else m["id"]))

    def speed_test_both_roles(self, mid, progress=None, cancelled=None):
        """Bluetooth speed test with the current roles, then with the other member connecting, then automatic again.
        Returns [(who connected, result dict or None), ...] and logs a summary."""
        cancelled = cancelled or (lambda: False)
        out = []
        s = self.session_for(mid, "bluetooth")
        if s is None:
            return out
        first_me = s.initiator
        for i, me_connects in enumerate((first_me, not first_me)):
            who = (self.me["name"] if me_connects else self.name_of(mid)) + " connects"
            if i == 1:
                if cancelled():
                    break
                if progress:
                    progress(phase="ping", done=0, total=0, rate=0, elapsed=0, note=f"swapping roles: {who}")
                self.set_ble_role(mid, self.me["id"] if me_connects else mid, 180)
                t0 = time.time()
                while time.time() - t0 < 30 and not cancelled():
                    x = self.session_for(mid, "bluetooth")
                    if x is not None and x.initiator == me_connects:
                        break
                    time.sleep(0.5)
                else:
                    out.append((who, None))
                    self.last_speed_note = f"{who.replace(' connects', '')} couldn't connect within 30 s"
                    break
                time.sleep(2)
            out.append((who, self.speed_test(mid, "bluetooth", progress, cancelled, check_stable=False)))
        # 0.4.14: a Bluetooth test always ends in automatic roles, here and on the other machine
        if self.ble_role_setting() != "auto":
            self.store.set("ble_role", "auto")
        self.set_ble_role(mid, "", after_test=True)
        fmt = lambda v: f"{v / 1024:.1f} KB/s" if v else "failed"
        self._log(what="speed test", src="bluetooth", peer=mid, note="both roles: " + " · ".join(
            f"{who}: {self.me['name']} sends {fmt(r.get('up'))}, receives {fmt(r.get('down'))}" if r else f"{who}: not tested"
            for who, r in out))
        return out

    def trace_toggle(self):
        """The menu's Bluetooth trace item: five minutes of trace on this machine, or off."""
        if self.tracing():
            self.set_trace(0, "stopped from the menu")
        else:
            self.set_trace(300, "started from the menu for 5 minutes")

    @staticmethod
    def _send_quiet(s, msg):
        try:
            s.send_json(msg)
        except Exception:
            pass

    def network_link_to(self, key):
        """Whether a live network connection already goes to the member listening at this (ip, port)."""
        with self.lock:
            return any(x.kind == "network" and (getattr(x, "remote_listen", None) == key or
                                                getattr(x.pipe, "remote_listen", None) == key)
                       for ss in self.sessions.values() for x in ss)

    def is_live(self, s):
        return s in self.sessions.get(s.peer_id, [])

    def has_session(self, mid, kind=None):
        return any(kind is None or s.kind == kind for s in self.sessions.get(mid, []))

    def route_mode(self):
        m = self.store.get("route_mode", "auto")
        return m if m in ROUTE_MODES else "auto"

    def network_limit(self):
        try:
            mb = int(self.store.get("network_limit_mb", 128))
        except Exception:
            mb = 128
        return (mb if mb in NETWORK_CHOICES_MB else 128) * 1024 * 1024

    def route(self, mid):
        """The path a copy to this member takes: the fastest one connected, or only the one the user chose."""
        mode = self.route_mode()
        ss = list(self.sessions.get(mid, []))
        if mode in ("network", "bluetooth"):
            return mode if any(x.kind == mode for x in ss) else None
        if mode == "auto" and ss:
            return ss[0].kind
        return None

    def session_for(self, mid, kind):
        return next((x for x in self.sessions.get(mid, []) if x.kind == kind), None)

    # ---- receiving ---------------------------------------------------------------------------------------
    def _on_json(self, s, m):
        t = m.get("t")
        if t == "members":
            self._merge_members(m, from_id=s.peer_id)
        elif t == "hello":
            if m.get("os") in ("mac", "windows", "linux"):
                self.peer_os[s.peer_id] = m["os"]
            with self.lock:
                drop = s.kind == "bluetooth" and s.initiator and self._pc_pair(s.peer_id) and self._network_up(s.peer_id, time.time())
            if drop:                                # 0.4.13: the network already links these two PCs
                self.log({"what": "bluetooth", "peer": s.peer_id, "note": "closing: the network already links these two PCs"})
                s.close()
                return
            with self.lock:                         # learn the group's copy counter (a new member starts at 0)
                self._bump_ctr(int(m.get("ctr", 0) or 0))
            ip = getattr(s.pipe, "peer_ip", None)
            if s.kind == "network" and ip and m.get("port"):
                for tr_ in self.transports:
                    f = getattr(tr_, "peer_listening", None)
                    if f:
                        f(ip, int(m["port"]), s)
            lat = self.latest
            fits = s.kind == "network" or len(lat["data"] if lat else b"") <= (
                LIMIT_BLUETOOTH_FILES if lat and lat["meta"].get("kind") == "files" else LIMIT_BLUETOOTH)
            if lat and fits and time.time() - lat["at"] < self.keep_seconds() and \
                    (lat["meta"]["ctr"], lat["meta"]["origin"]) > (int(m.get("ctr", 0)), str(m.get("origin", ""))):
                threading.Thread(target=self._send_to_session, args=(s, lat["meta"], lat["data"], None), daemon=True).start()
        elif t == "start":
            size = int(m["size"])
            limit = LIMIT_NETWORK_MAX if s.kind == "network" else (
                LIMIT_BLUETOOTH_FILES if m.get("kind") == "files" else LIMIT_BLUETOOTH)
            ok_kind = m.get("kind") in ("text", "files") or (m.get("kind") == "image" and m.get("mime") in IMAGE_MIMES)
            if size > limit or not ok_kind:
                s.send_json({"t": "cancel", "id": m["id"]})
                return
            tr = Transfer(m["id"], "recv", m)
            tr.peers[s.peer_id] = {"path": s.kind, "done": 0, "state": "active"}
            with self.lock:
                self._recv[m["id"]] = {"meta": m, "buf": bytearray(), "session": s, "tr": tr}
                self.transfers[m["id"]] = tr
            tr.sample()
            self.ui.transfer(tr)
        elif t == "end":
            self._finish_recv(m["id"])
        elif t == "cancel":
            if m["id"] in self._recv:
                self._fail_recv(m["id"], "cancelled", state="cancelled")
            tr = self.transfers.get(m["id"])
            if tr and tr.direction == "send" and s.peer_id in tr.peers:
                tr.peers[s.peer_id]["state"] = "cancelled"
        elif t == "where":
            self._got_where(s.peer_id, m)
        elif t == "ack":
            with self.lock:                         # 0.4.9: the receiver's counter, so a copy dropped as old isn't repeated
                self._bump_ctr(int(m.get("ctr", 0) or 0))
            tr = self.transfers.get(m["id"])
            if tr and s.peer_id in tr.peers:
                tr.peers[s.peer_id]["acked"] = True
        elif t == "speed":
            h, size = str(m.get("id", "")), max(0, min(int(m.get("size", 0) or 0), SPEED_MAX))
            piece = max(512, min(int(m.get("piece", 2048) or 2048), 256 * 1024))
            if len(h) != 16:
                return
            if m.get("dir") == "up":
                self._speed_in[h] = [0, size]
            else:
                threading.Thread(target=self._speed_serve, args=(s, h, size, piece), daemon=True).start()
        elif t == "ble_role":
            c = str(m.get("central", ""))
            if c == "" and m.get("after_test") is True and self.ble_role_setting() != "auto":
                self.store.set("ble_role", "auto")    # 0.4.14: the other machine's test is over: back to automatic
                self._log(what="bluetooth", peer=s.peer_id, note="Bluetooth role setting back to automatic after a speed test")
            if c in ("", self.me["id"], s.peer_id):
                self._apply_role(s.peer_id, c, max(0.0, min(float(m.get("secs", 0) or 0), 3600)),
                                 f"asked by {self.name_of(s.peer_id)}")
        elif t == "trace":
            secs = max(0, min(float(m.get("secs", 0) or 0), 300))
            self.set_trace(secs, f"asked by {self.name_of(s.peer_id)}" if secs else f"{self.name_of(s.peer_id)} finished its test")
        elif t == "speed_got":
            st = self._speed.get(m.get("id"))
            if st:
                st["bytes"] = int(m.get("bytes", 0))
                st["samples"].append((time.time() - st["t0"], st["bytes"]))
                if st["bytes"] >= st["size"]:
                    st["ev"].set()
        elif t == "speed_stop":
            self._speed_stop.add(str(m.get("id")))
            self._speed_in.pop(m.get("id"), None)
        elif t == "probe":
            want = max(0, min(int(m.get("want", 0) or 0), SPEED_TEST_BYTES))
            s.send_json({"t": "probe_ack", "n": m.get("n"), "pad": "0" * want})
        elif t == "probe_ack":
            ev = self._probes.get(m.get("n"))
            if ev:
                ev.set()
            p = getattr(s, "_probe", None)
            if p and p[0] == m.get("n"):
                dt = time.time() - p[1]
                if dt > 0:
                    self.ble_rate[s.peer_id] = p[2] / dt
                s._probe = None

    def _on_chunk(self, s, tid_raw, data):
        tid = tid_raw.hex()
        inc = self._speed_in.get(tid)
        if inc is not None:                             # another machine's sending test
            inc[0] += len(data)
            if inc[0] >= inc[1]:
                self._speed_in.pop(tid, None)
            try:
                s.send_json({"t": "speed_got", "id": tid, "bytes": inc[0]})
            except Exception:
                pass
            return
        st = self._speed.get(tid)
        if st is not None:                              # our receiving test
            st["bytes"] += len(data)
            st["samples"].append((time.time() - st["t0"], st["bytes"]))
            if st["bytes"] >= st["size"]:
                st["ev"].set()
            return
        r = self._recv.get(tid)
        if not r or r["session"] is not s:
            return
        r["buf"] += data
        tr = r["tr"]
        if len(r["buf"]) > tr.size:
            return self._fail_recv(tid, "too long")
        tr.peers[s.peer_id]["done"] = len(r["buf"])
        tr.sample()
        self.ui.transfer(tr)

    def _fail_recv(self, tid, note, state="failed"):
        with self.lock:
            r = self._recv.pop(tid, None)
        if r:
            tr = r["tr"]
            tr.state, tr.finished = state, time.time()
            self.ui.transfer(tr)
            self._log(what=state, src=r["session"].kind, peer=r["session"].peer_id, size=tr.size, note=note)

    def _finish_recv(self, tid):
        with self.lock:
            r = self._recv.pop(tid, None)
        if not r:
            return
        tr, meta, s = r["tr"], r["meta"], r["session"]
        data = bytes(r["buf"])
        ok = len(data) == tr.size and hashlib.sha256(data).hexdigest() == meta.get("sha256")
        tr.finished = time.time()
        if not ok:
            tr.state = "failed"
            self.ui.transfer(tr)
            self._log(what="failed", src=s.kind, peer=s.peer_id, size=tr.size, note="hash mismatch")
            return
        what = self._apply(meta, data, s.kind, s.peer_id, tr)
        tr.state = "done"
        tr.peers[s.peer_id]["state"] = "done"
        self.ui.transfer(tr)
        try:
            s.send_json({"t": "ack", "id": tid, "what": what, "ctr": self.applied[0]})
        except Exception:
            pass

    def _apply(self, meta, data, path, peer, tr=None):
        """Applies a complete, verified copy from another member. Returns what was done."""
        key = (int(meta["ctr"]), str(meta["origin"]))
        sha = meta["sha256"]
        with self.lock:
            if key <= self.applied:
                what = "dropped as echo" if self.latest and self.latest["meta"]["sha256"] == sha else "dropped as old"
            elif abs(now_ms() - int(meta.get("ts", 0))) > self.keep_seconds() * 1000:
                what = "dropped as old"
            elif (self.latest and self.latest["meta"]["sha256"] == sha and self.latest["meta"]["origin"] != meta["origin"]
                  and time.time() - self.latest["at"] < REPEAT_SECONDS):
                # The same content from a different machine within moments: Apple's Universal Clipboard put it on
                # another Mac, whose ClipBridge sent it on as a new copy. It's already on the clipboard here, so it
                # isn't written again. (The same text copied again on purpose comes from the same machine: it goes.)
                what = "dropped as repeat"
                self.applied = key
                self._bump_ctr(key[0])
            else:
                what = "applied"
                self.applied = key
                self._bump_ctr(key[0])
                self.latest = {"meta": meta, "data": data, "at": time.time()}
                self._wrote[sha] = time.time()
                if meta.get("kind") == "image":
                    self._wrote[_image_key(meta)] = time.time()
        if what == "applied" and not self.watch_only:
            with self._write_lock:
                with self.lock:
                    current, pending = self.applied == key, self._local_pending > 0
                    if current and pending:
                        self._deferred = (key, meta, data)
                if not current:
                    what = "dropped as old"         # a newer copy was applied while this one waited
                elif not pending:
                    self._write(meta, data)
                # else: a copy just made on this machine is being taken in; it decides (see _finish_local)
            if what == "applied":
                self._set_last_copy(meta, "received", [peer], [path], tr)
        dur = (tr.finished - tr.started) if tr and tr.finished else 0
        self._log(what=what, src=path, peer=peer, size=len(data), sha=sha[:12], ctr=key[0],
                  secs=round(dur, 3), rate=int(len(data) / dur) if dur > 0 else 0,
                  kind=meta.get("kind"),
                  content=data.decode("utf-8", "replace") if self.show_content and meta.get("kind") == "text" else None)
        return what

    def _write(self, meta, data):
        if meta.get("kind") == "image":
            self.clip.write_image(data, meta.get("mime", "image/png"))
        elif meta.get("kind") == "files":
            self.clip.write_files(data)
        else:
            self.clip.write_text(data.decode("utf-8", "replace"))

    def local_change_started(self):
        """The clipboard watcher calls this the moment it sees a change, before reading it. Each call is matched
        by one clipboard_changed or clipboard_image call."""
        with self.lock:
            self._local_pending += 1

    def _finish_local(self):
        """A reported local change turned out not to be a new copy: write any incoming copy that waited for it."""
        with self.lock:
            self._local_pending = max(0, self._local_pending - 1)
            d = self._deferred if self._local_pending == 0 else None
            if d:
                self._deferred = None
        if d:
            with self._write_lock:
                with self.lock:
                    ok = self.applied == d[0] and self._local_pending == 0
                if ok:
                    self._write(d[1], d[2])

    def _bump_ctr(self, seen):
        g = self.group
        if g and seen > g.get("ctr", 0):
            g["ctr"] = seen
            self.store.set("group", g)

    def clipboard_changed(self, text, secret=False, source="this machine", counter=None):
        """Called by the shell's clipboard watcher for every text change it sees."""
        if text is None:
            return self._finish_local()
        self._offer("text", text.encode("utf-8"), C.text_summary(text), secret, source, counter,
                    content=text if self.show_content and not secret else None)

    def clipboard_image(self, data, mime, width, height, source="this machine", counter=None):
        """Called by the shell's clipboard watcher for a change that holds a picture and no text."""
        if mime not in IMAGE_MIMES or not data:
            self._finish_local()
            return self._log(what="seen", src=source, note=f"picture in a format not sent ({mime})")
        self._offer("image", data, {"mime": mime, "width": int(width), "height": int(height)}, False, source, counter)

    def clipboard_files(self, files, source="this machine", counter=None, note=None):
        """0.4.14: called by the shell's clipboard watcher for a copy of files: [(name, data, mtime_ms)]."""
        total = sum(len(d) for _, d, _ in files)
        if not files or total > self.network_limit():
            self._finish_local()
            return self._log(what="seen", src=source, size=total, files=len(files), note=note or (
                "no files to send" if not files else f"files too big: {human(total)}, more than the largest copy on the network"))
        if note:
            self._log(what="note", src=source, note=note)
        self._offer("files", pack_files(files), {"count": len(files), "lines": len(files)}, False, source, counter)

    def _offer(self, kind, data, summary, secret, source, counter, content=None):
        sha = hashlib.sha256(data).hexdigest()
        base = dict(src=source, kind=kind, size=len(data), sha=sha[:12], clip_counter=counter, content=content)
        now = time.time()
        ikey = _image_key(dict(summary, kind=kind)) if kind == "image" else None
        with self.lock:
            for h in [h for h, t in self._wrote.items() if now - t > self.keep_seconds()]:
                del self._wrote[h]
            wrote = self._wrote.get(sha)
            # A picture can come back re-encoded (Apple's or Windows' own clipboard sync), so the same size in
            # pixels counts as an echo when it arrives from another device.
            if wrote is None and ikey and source != "this machine":
                wrote = self._wrote.get(ikey)
        if wrote is not None and (now - wrote < 1.5 or source != "this machine"):
            self._finish_local()
            return self._log(what="dropped as echo", **base)
        if secret:
            self._finish_local()
            return self._log(what="skipped as secret", **dict(base, sha=None))
        if not data or self.watch_only or not self.group or self.store.get("paused") or not self.store.get("enabled"):
            self._finish_local()
            return self._log(what="seen", **base) if data else None
        with self.lock:
            # A new copy made here: newer than anything applied so far, so a waiting incoming write is dropped.
            self._local_pending = max(0, self._local_pending - 1)
            self._deferred = None
            g = self.group
            ctr = max(g.get("ctr", 0), self.applied[0]) + 1
            g["ctr"] = ctr
            self.store.set("group", g)
            meta = dict(summary, id=os.urandom(8).hex(), ctr=ctr, origin=self.me["id"], kind=kind,
                        size=len(data), sha256=sha, ts=now_ms())
            self.applied = (ctr, self.me["id"])
            self.latest = {"meta": meta, "data": data, "at": now}
            prev = self._out_current
            if prev and prev.state == "active":
                prev.cancelled = True
        self._send_copy(meta, data, base)

    def _limit_for(self, mid, path):
        if path == "network":
            return self.network_limit()
        return LIMIT_BLUETOOTH

    def _send_copy(self, meta, data, base):
        tr = Transfer(meta["id"], "send", meta)
        plan = []
        for m in self.members():
            path = self.route(m["id"])
            if path is None:
                continue
            if len(data) > (LIMIT_BLUETOOTH_FILES if meta.get("kind") == "files" and path == "bluetooth"
                            else self._limit_for(m["id"], path)):
                self._log(what=f"too big for {path}", peer=m["id"], **{k: base[k] for k in ("src", "size", "sha")})
                continue
            tr.peers[m["id"]] = {"path": path, "done": 0, "state": "active"}
            plan.append((m, path))
        if not plan:
            self._log(what="no one reachable", **base)
            self._set_last_copy(meta, "not sent", [], [], tr)
            return
        with self.lock:
            self.transfers[tr.id] = tr
            self._out_current = tr
            for old in sorted(self.transfers.values(), key=lambda x: x.started)[:-20]:
                self.transfers.pop(old.id, None)
        tr.sample()
        self.ui.transfer(tr)
        threads = []
        for m, path in plan:
            s = self.session_for(m["id"], path)
            th = threading.Thread(target=self._send_to_session, args=(s, meta, data, tr), daemon=True)
            th.start()
            threads.append(th)

        def finish():
            for th in threads:
                th.join()
            tr.finished = time.time()
            states = {p["state"] for p in tr.peers.values()}
            tr.state = "cancelled" if tr.cancelled else ("done" if "done" in states else "failed")
            tr.sample()
            self.ui.transfer(tr)
            dur = tr.finished - tr.started
            self._log(what="sent" if tr.state == "done" else tr.state, ctr=meta["ctr"], secs=round(dur, 3),
                      rate=int(tr.done_bytes / dur) if dur > 0 else 0,
                      to={mid: f'{p["path"]}:{p["state"]}' for mid, p in tr.peers.items()}, **base)
            self._set_last_copy(meta, "sent", list(tr.peers), [p["path"] for p in tr.peers.values()], tr)
        threading.Thread(target=finish, daemon=True).start()

    def _send_to_session(self, s, meta, data, tr):
        peer = tr.peers[s.peer_id] if tr else None
        t0 = time.time()
        try:
            s.send_json(dict(meta, t="start"))
            step = CHUNK.get(s.kind, 2048)
            tid = bytes.fromhex(meta["id"])
            for i in range(0, len(data), step):
                if tr and (tr.cancelled or peer["state"] == "cancelled"):
                    s.send_json({"t": "cancel", "id": meta["id"]})
                    peer["state"] = "cancelled"
                    return
                s.send_chunk(tid, data[i:i + step])
                if peer:
                    peer["done"] = min(len(data), i + step)
                    tr.sample()
                    self.ui.transfer(tr)
            s.send_json({"t": "end", "id": meta["id"]})
            if peer:
                peer["done"], peer["state"] = len(data), "done"
            dt = time.time() - t0
            if s.kind == "bluetooth" and len(data) >= 8192 and dt > 0:
                old = self.ble_rate.get(s.peer_id)
                r = len(data) / dt
                self.ble_rate[s.peer_id] = r if old is None else 0.5 * old + 0.5 * r
        except Exception:
            if peer:
                peer["state"] = "failed"

    def cancel_transfer(self, tid):
        tr = self.transfers.get(tid)
        if not tr or tr.state != "active":
            return
        if tr.direction == "send":
            tr.cancelled = True
        else:
            r = self._recv.get(tid)
            if r:
                try:
                    r["session"].send_json({"t": "cancel", "id": tid})
                except Exception:
                    pass
                self._fail_recv(tid, "cancelled here", state="cancelled")

    def ping(self, s, timeout=10.0):
        """Round trip of one small message, in milliseconds, or None."""
        n = os.urandom(4).hex()
        ev = threading.Event()
        self._probes[n] = ev
        t0 = time.time()
        try:
            s.send_json({"t": "probe", "n": n, "want": 0})
            ok = ev.wait(timeout)
        except Exception:
            ok = False
        finally:
            self._probes.pop(n, None)
        return (time.time() - t0) * 1000 if ok else None

    def speed_test(self, mid, kind="network", progress=None, cancelled=None, check_stable=True):
        """Tests this member's connection of the given kind: ping, then sending, then receiving. Blocks.
        `progress(**info)` is called about five times a second with phase ("ping", "up", "down"), done, total,
        rate (bytes/s over the last second), elapsed and note. Returns a dict, or None with no such connection."""
        progress = progress or (lambda **k: None)
        cancelled = cancelled or (lambda: False)
        s = self.session_for(mid, kind)
        self.last_speed_note = None
        if s is None:
            return None
        if kind == "bluetooth" and check_stable:
            with self.lock:
                n = len([t for t in self.ble_links.get(mid, []) if time.time() - t < 60])
            if n >= 3:
                self.last_speed_note = (f"not tested: the Bluetooth link to {self.name_of(mid)} reconnected {n} times "
                                        "in the last minute. Try again when it has settled.")
                self._log(what="speed test", src=kind, peer=mid, note=self.last_speed_note)
                return None
        if kind == "bluetooth":                     # trace this machine and the other one while the test runs
            self.set_trace(300, f"Bluetooth speed test with {self.name_of(mid)}")
            self._send_quiet(s, {"t": "trace", "secs": 300})
            with self.lock:
                self.ble_testing += 1
            try:
                return self._speed_test(s, mid, kind, progress, cancelled)
            finally:
                with self.lock:
                    self.ble_testing -= 1
                self._send_quiet(s, {"t": "trace", "secs": 0})
                self.set_trace(0, "speed test finished")
        return self._speed_test(s, mid, kind, progress, cancelled)

    def _speed_test(self, s, mid, kind, progress, cancelled):
        big, small, limit, piece = SPEED_PLANS[kind]
        progress(phase="ping", done=0, total=0, rate=0, elapsed=0, note="measuring the round trip")
        res = {"kind": kind, "ping_ms": self.ping(s), "fallback": False}
        progress(phase="ping", done=0, total=0, rate=0, elapsed=0, note=f"round trip {res['ping_ms']:.0f} ms" if res["ping_ms"] else "no answer")
        for d in ("up", "down"):
            if cancelled() or not self.is_live(s):
                res[d] = None
                continue
            r = self._speed_run(s, d, big, piece, limit, True, progress, cancelled)
            size = big
            if r == "slow":
                res["fallback"], size = True, small
                r = self._speed_run(s, d, small, piece, limit * 3, False, progress, cancelled)
            res[d] = r if isinstance(r, float) else None
            res[d + "_size"] = size
            if r is None or r == "no answer":
                res[d + "_note"] = "no answer" if r == "no answer" else "stopped"
        if kind == "bluetooth" and res.get("up"):
            self.ble_rate[mid] = res["up"]
        fmt = lambda v: f"{v / MB:.2f} MB/s" if v and v >= MB else (f"{v / 1024:.1f} KB/s" if v else "failed")
        ping = f"ping {res['ping_ms']:.0f} ms" if res["ping_ms"] else "ping failed"
        if kind == "bluetooth" and res["ping_ms"]:
            ping += f" ({ble_grade(res['ping_ms'])} link)"
        self._log(what="speed test", src=kind, peer=mid,
                  note=f"{ping}, sending {fmt(res.get('up'))}, receiving {fmt(res.get('down'))}"
                  + (" (slow link: smaller test)" if res["fallback"] else ""))
        return res

    def _speed_run(self, s, direction, size, piece, limit, may_fall_back, progress, cancelled):
        """One direction. Returns bytes/s, "slow" (would take longer than `limit`), "no answer" or None (stopped)."""
        tid = os.urandom(8)
        h = tid.hex()
        st = {"bytes": 0, "size": size, "ev": threading.Event(), "t0": time.time(), "samples": [(0.0, 0)], "stop": False}
        self._speed[h] = st
        result = None
        try:
            s.send_json({"t": "speed", "id": h, "dir": direction, "size": size, "piece": piece})
            if direction == "up":
                def send():
                    try:
                        for i in range(0, size, piece):
                            if st["stop"]:
                                return
                            s.send_chunk(tid, bytes(min(piece, size - i)))
                    except Exception:
                        st["stop"] = True
                threading.Thread(target=send, daemon=True).start()
            while True:
                finished = st["ev"].wait(0.2)
                el = time.time() - st["t0"]
                done = st["bytes"]
                smp = st["samples"]
                old = next((x for x in reversed(smp) if el - x[0] >= 1.0), smp[0])
                rate = (done - old[1]) / (el - old[0]) if el > old[0] else 0.0
                progress(phase=direction, done=done, total=size, rate=rate, elapsed=el, note="")
                if s.kind == "bluetooth":
                    self.trace("speed", f"{direction} {done} of {size} B at {el:.1f} s, {rate / 1024:.1f} KB/s over the last second")
                if finished:
                    result = size / el if el > 0 else None
                    return result
                if cancelled() or not self.is_live(s):
                    return None
                if may_fall_back and el > SPEED_CHECK_AFTER and done > 0 and el * size / done > limit:
                    progress(phase=direction, done=done, total=size, rate=rate, elapsed=el, note="slow link: trying a smaller test")
                    return "slow"
                if (done == 0 and el > 15) or el > max(limit * 3, 30):
                    return "no answer"
        finally:
            st["stop"] = True
            self._speed.pop(h, None)
            if result is None:
                try:
                    s.send_json({"t": "speed_stop", "id": h})
                except Exception:
                    pass

    def _speed_serve(self, s, h, size, piece):
        """The other machine asked us to send `size` bytes for its receiving test."""
        tid = bytes.fromhex(h)
        try:
            for i in range(0, size, piece):
                if h in self._speed_stop:
                    break
                s.send_chunk(tid, bytes(min(piece, size - i)))
        except Exception:
            pass
        self._speed_stop.discard(h)

    def probe(self, s, size=8192):
        """Measures a Bluetooth link's speed with one padded message."""
        n = os.urandom(4).hex()
        s._probe = (n, time.time(), size)
        s.send_json({"t": "probe", "n": n, "pad": "0" * size})

    # ---- status for the shell ----------------------------------------------------------------------------
    def _set_last_copy(self, meta, direction, peers, paths, tr):
        self.last_copy = {"at": time.time(), "direction": direction, "peers": peers, "paths": sorted(set(paths)),
                          "kind": meta["kind"], "size": meta["size"],
                          **{k: meta.get(k, 0) for k in SUMMARY_KEYS},
                          "secs": (tr.finished - tr.started) if tr and tr.finished else 0,
                          "rate": tr.avg_rate() if tr else 0}
        self.ui.state_changed()

    def active_transfer(self):
        act = [t for t in self.transfers.values() if t.state == "active"]
        return max(act, key=lambda t: t.started) if act else None

    def status(self):
        """'off' | 'paused' | 'alone' (no member reachable) | 'ready'."""
        if not self.store.get("enabled") or not self.group:
            return "off"
        if self.store.get("paused"):
            return "paused"
        return "ready" if any(self.route(m["id"]) for m in self.members()) else "alone"

    def name_of(self, mid):
        g = self.group
        m = g["members"].get(mid) if g else None
        return m["name"] if m else mid[:8]

    def _log(self, **kw):
        line = {"time": time.strftime("%Y-%m-%dT%H:%M:%S") + f".{int(time.time() * 1000) % 1000:03d}",
                "machine": self.me["name"]}
        line.update({k: v for k, v in kw.items() if v is not None})
        if "peer" in line:
            line["peer_name"] = self.name_of(line["peer"])
        self.log_lines.append(line)
        if len(self.log_lines) > 5000:
            del self.log_lines[:1000]
        if self.log_path:
            try:
                with open(self.log_path, "a") as f:
                    f.write(json.dumps(line) + "\n")
            except OSError:
                pass
        self.ui.log(line)


def _image_key(meta):
    return f"img:{meta.get('width', 0)}x{meta.get('height', 0)}"


class _Replay(P.Pipe):
    """A pipe with one frame pushed back onto the front."""

    def __init__(self, pipe, first):
        self.p, self.first, self.kind = pipe, first, pipe.kind
        self.peer_ip = getattr(pipe, "peer_ip", None)

    def send(self, b): self.p.send(b)

    def recv(self, timeout=None):
        if self.first is not None:
            f, self.first = self.first, None
            return f
        return self.p.recv(timeout)

    def close(self): self.p.close()
