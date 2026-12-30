"""The ClipBridge core: group membership, the sync rules, transfers and their progress. No UI and no sockets
of its own; transports hand it Pipes and the shell hands it a clipboard. The Swift and C# cores follow the
same structure."""
import hashlib
import hmac
import json
import os
import shutil
import struct
import threading
import time

from . import crypto as C
from . import hold as H
from . import transfer as X
from . import proto as P

LIMIT_NETWORK = 128 * 1024 * 1024          # largest copy sent on the network at once (December 2026: fixed, no setting)
# December 2026: one picture up to this goes at once, as a picture; a bigger one, or several pictures in one copy, go
# as files (sent at once up to EAGER_FILES in all, otherwise sent when pasted), so nothing big is pushed unasked
PICTURE_PUSH = 32 * 1024 * 1024
PICTURE_EXT = {"image/png": "png", "image/jpeg": "jpg", "image/gif": "gif"}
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
RECV_TAKEOVER = 30.0     # a copy arriving from one member is not taken over by another offering it for this long
LIMIT_BLUETOOTH = 4 * 1024 * 1024
LIMIT_BLUETOOTH_FILES = 1024 * 1024     # 0.4.14: files over Bluetooth (about 15 KB/s)
# 0.4.15
EAGER_FILES = 8 * 1024 * 1024           # files up to this size in all are sent at once; more are sent when pasted
EAGER_FILE_COUNT = 500
OFFER_MAX = 64 * 1024 ** 3              # most that one paste may fetch
OFFER_FILE_COUNT = 20000
CATCH_UP = 120.0                        # a copy this new is sent to a member that (re)connects: 2 minutes from the copy
OLDER_MAX = 3600.0                      # December 2026: an older copy can still be fetched by hand for an hour (section 9b)
OLDER_KINDS = ("text", "rich", "image", "files")
NOT_DELIVERED_GRACE = 5.0               # a transfer that broke, or a member that just went, has this long to come right
NOT_DELIVERED_HEALS = ("failed", "gone")    # reasons that can come right by themselves; the others show at once
EXT_MAX = 1024                          # extension message bodies (PROTOCOL.md section 14): at most this many bytes
MANIFEST_MAX = 64 * 1024 * 1024         # 0.4.20: room for a list of several hundred thousand files
RICH_MAX = 2 * 1024 * 1024              # formatting (HTML and RTF together) beyond this is left out
RICH_BLUETOOTH = 32 * 1024              # formatted text bigger than this goes as plain text over Bluetooth
FETCH_STALL = 30.0                      # a fetch attempt with nothing arriving for this long is tried again
OFFER_WINDOW = 900                      # 0.4.16: an offer can be started, and a fetch can resume, for 15 min
APPLE_FRESH = 3600                      # 0.4.16: two Macs seen sharing Apple's clipboard this lately count as linked
APPLE_KINDS = ("text", "rich", "image", "files")   # what Apple's clipboard carries between Macs
BLUETOOTH_SECONDS = 60
DEFAULT_BLE_RATE = 20_000.0
CHUNK = {"network": 32 * 1024, "bluetooth": 2 * 1024}
KEEP_DEFAULT = 120        # how long a copy stays available to hand to a machine that reconnects (0.4.11: 2 min, as Apple)
KEEP_CHOICES = (120, 300, 900)
INVITE_SECONDS = 120
INVITE_TRIES = 5
ROUTE_ORDER = {"network": 0, "bluetooth": 1}
IMAGE_MIMES = ("image/png", "image/jpeg", "image/gif", "image/heic")       # HEIC since 0.5.4: sent as it is
SUMMARY_KEYS = ("chars", "words", "lines", "mime", "width", "height", "total")



REPEAT_SECONDS = 30       # (before December 2026: the same content arriving again this soon was not written again)
# December 2026, PROTOCOL.md section 9a: one copy goes round once, whatever else syncs the clipboards.
SAME_SECONDS = 120        # a change that is the group's newest copy again isn't sent, this long after it was last seen
LOOSE_SECONDS = 10        # after a picture was written here, the same picture in other bytes counts as that copy
SEEN_MAX, SEEN_SECONDS = 50, 86400      # marks of the last copies, kept in memory only
AGAIN_GAP, AGAIN_MAX = 5.0, 3           # "that copy, again": at most this often, and this many times in SAME_SECONDS
BURST_SENT, BURST_SENT_SECS, BURST_PAUSE = 5, 3.0, 30.0     # the breaker: copies made here by themselves
BURST_RECV, BURST_RECV_SECS, BURST_HOLD = 5, 2.0, 1.0        # ... and copies arriving from one machine
STALE_SECONDS = 1.5       # a copy replaced this lately that turns up again was carried here late by another system
SPEAK_STEP = 0.3          # a Mac that isn't first waits this long per place before passing on a copy Apple brought


def ble_grade(ping_ms):
    """How fast a Bluetooth link is running, from the round trip of a small message (the same on every system:
    about one connection interval, 18 ms at 15 ms and 63-70 ms at 60 ms in tests)."""
    return "fast" if ping_ms < 30 else "ok" if ping_ms <= 50 else "slow"

def safe_component(c):
    """One part of a received path. 0.4.16: kept exactly as sent; only what could step outside the folder ("", ".",
    "..") and the NUL character are replaced. A name the disk refuses goes into a .zip (see transfer.Placer)."""
    n = c.replace("\0", "_")
    return "_" if n in ("", ".", "..") else n


def safe_rel_path(s):
    """A received relative path ("folder/sub/a.txt") with every part made safe; None if nothing is left."""
    parts = [p for p in s.replace("\\", "/").split("/") if p]
    return "/".join(safe_component(p) for p in parts) if parts else None


def safe_file_name(s):
    """A received file name kept to its last part."""
    parts = [p for p in s.replace("\\", "/").split("/") if p]
    return safe_component(parts[-1]) if parts else "file"


def make_manifest(files, dirs=()):
    """files: [(relative name, size, mtime_ms)], dirs: relative folder names (parents before children)."""
    return json.dumps({"files": [{"name": n, "size": int(z), "mtime": int(t)} for n, z, t in files],
                       "dirs": list(dirs)}, separators=(",", ":")).encode()


def parse_manifest(b):
    """([(safe relative name, size, mtime_ms)], [safe relative folder names]) or None. Names are kept exact (see
    safe_component); a manifest naming exactly the same place twice, or a file inside a file, is refused. Names that
    differ only in case are allowed: the receiving disk decides, and a clash goes into a .zip."""
    try:
        m = json.loads(b.decode())
        files, dirs, seen = [], [], set()
        for d in m.get("dirs") or []:
            p = safe_rel_path(str(d))
            if p and p not in seen:
                seen.add(p); dirs.append(p)
        dset = set(seen)
        for e in m["files"]:
            p, size = safe_rel_path(str(e.get("name", ""))), int(e.get("size", -1))
            if not p or size < 0 or p in seen:
                return None
            seen.add(p)
            files.append((p, size, int(e.get("mtime", 0) or 0)))
        for p, _, _ in files:                      # a file can't sit inside another file
            parts = p.split("/")
            if any("/".join(parts[:k]) in seen - dset for k in range(1, len(parts))):
                return None
        return (files, dirs) if files or dirs else None
    except Exception:
        return None


def top_level(files, dirs):
    """The names at the top of a manifest, in order: what goes on the clipboard."""
    out = []
    for n in list(dirs) + [f[0] for f in files]:
        t = n.split("/")[0]
        if t not in out:
            out.append(t)
    return out


def pack_files(files, dirs=()):
    """Copied files as one bundle: b"CBF1", a 4-byte big-endian manifest length, the manifest
    {"files":[{"name","size","mtime"(ms)}],"dirs":[...]} as JSON, then each file's bytes in order.
    files: [(relative name, data, mtime_ms)]; 0.4.15: names may be relative paths, dirs lists folders."""
    man = make_manifest([(n, len(d), t) for n, d, t in files], dirs)
    return b"CBF1" + len(man).to_bytes(4, "big") + man + b"".join(d for _, d, _ in files)


def unpack_bundle(b):
    """([(safe relative name, data, mtime_ms)], [folders]) or None if it isn't a whole, valid bundle."""
    if len(b) < 8 or b[:4] != b"CBF1":
        return None
    n = int.from_bytes(b[4:8], "big")
    if n <= 0 or 8 + n > len(b):
        return None
    man = parse_manifest(b[8:8 + n])
    if not man:
        return None
    at, out = 8 + n, []
    for name, size, mtime in man[0]:
        if at + size > len(b):
            return None
        out.append((name, b[at:at + size], mtime))
        at += size
    return (out, man[1]) if at == len(b) else None


def unpack_files(b):
    """The files in a bundle as [(safe relative name, data, mtime_ms)], or None."""
    u = unpack_bundle(b)
    return u[0] if u and u[0] else None


def pack_rich(text, html=None, rtf=None):
    """0.4.15: formatted text as one bundle: b"CBR1", a 4-byte big-endian manifest length, the manifest
    {"parts":[{"type","size"}]} as JSON, then each part's bytes: text/plain (UTF-8) first, then text/html (UTF-8)
    and text/rtf when the copy had them."""
    parts = [("text/plain", text.encode("utf-8"))]
    if html:
        parts.append(("text/html", bytes(html)))
    if rtf:
        parts.append(("text/rtf", bytes(rtf)))
    man = json.dumps({"parts": [{"type": t, "size": len(d)} for t, d in parts]}, separators=(",", ":")).encode()
    return b"CBR1" + len(man).to_bytes(4, "big") + man + b"".join(d for _, d in parts)


def unpack_rich(b):
    """{"text": str, "html": bytes or None, "rtf": bytes or None}, or None."""
    if len(b) < 8 or b[:4] != b"CBR1":
        return None
    n = int.from_bytes(b[4:8], "big")
    if n <= 0 or 8 + n > len(b):
        return None
    try:
        parts = json.loads(b[8:8 + n].decode())["parts"]
    except Exception:
        return None
    at, got = 8 + n, {}
    for e in parts:
        size = int(e.get("size", -1))
        if size < 0 or at + size > len(b):
            return None
        got.setdefault(str(e.get("type")), b[at:at + size])
        at += size
    if at != len(b) or "text/plain" not in got:
        return None
    return {"text": got["text/plain"].decode("utf-8", "replace"), "html": got.get("text/html"), "rtf": got.get("text/rtf")}


def describe(kind, size, s):
    """One line for the hover and the log: what a copy was, never what it said."""
    sz = human(size)
    if kind == "files":                     # a files copy carries its count in "count" and in "lines"
        n = s.get("lines", 0)
        return f"{n} {'file' if n == 1 else 'files'}, {sz}"
    if kind == "offer":                     # 0.4.15: files sent when pasted; "total" is their size
        n = s.get("lines", 0)
        return f"{n} {'file' if n == 1 else 'files'}, {human(s.get('total', 0))}, sent when pasted"
    if kind == "rich":
        return f"formatted text, {sz}, {s.get('chars', 0)} characters, {s.get('words', 0)} words, {s.get('lines', 0)} lines"
    if kind == "image":
        fmt = {"image/png": "PNG", "image/jpeg": "JPEG", "image/gif": "GIF"}.get(s.get("mime"), "image")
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
        return sum(p.get("size", self.size) for p in self.peers.values()) if self.peers else self.size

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
        self._offers = {}             # 0.4.15: copy id -> files offered here, sent when another machine pastes
        self._fetch = {}              # fetch attempt id -> an attempt running here
        self._jobs = {}               # 0.4.16: transfer id -> a fetch running here (all its attempts)
        self._serving = {}            # fetch id -> the transfer of a fetch we are answering
        self._recent = []             # 0.4.16: files received lately, for reuse when the same files come again
        self.apple_pairs = {}         # 0.4.16: "id|id" (sorted) -> {"seen", "delay", "misses", "at"}: Macs linked by Apple's clipboard
        self._expects = {}            # copy id -> a copy Apple's clipboard should bring here: {"keys", "from", "via", "at", "ctr", "origin"}
        self._apple_ok = {}           # copy id -> set of Macs that said Apple's clipboard brought it
        self._applied_from = {}       # echo key -> (origin, time) of copies applied here, for learning which Macs Apple links
        self._load_offers()
        self.ble_testing = 0          # Bluetooth speed tests running here: no dialing unknown devices meanwhile
        self.applied = (0, "")        # (ctr, origin) of the newest copy applied or sent
        self._wrote = {}              # sha256 hex -> time we wrote it to the clipboard
        self._seen = {}               # December 2026: mark -> when (ms), of the last copies; memory only
        self._member_since = {}       # member -> when it joined while this machine ran (ms); it gets no marks from before
        self._replaced = {}           # mark -> when a copy stopped being the newest, for a moment
        self._ids = {}                # the ids of the last copies -> when
        self.my_os = MY_OS
        self._seen_remote = {}        # keyed marks other members told of -> when heard
        self._again = {}              # copy id -> times "again" was said for it
        self._auto_sent = []          # times of copies made here by themselves (the breaker)
        self.paused_itself = 0.0      # ... until when sending by itself is stopped
        self._recv_times = {}         # origin -> times of copies written from it (the breaker)
        self._also = set()            # earlier numbers of the newest copy: the same copy came again before it was written
        self._held = None             # a copy held back by the breaker: (key, meta, data)
        self._offer_held = None       # ... and one made here that waits to be sent
        self.apple_shares = False     # December 2026: every Mac gets a copy directly; Apple's clipboard isn't counted on
        self._other_here = False      # the clipboard here holds something that was not sent (a secret, while paused)
        # December 2026 (section 9b): copies older than 2 minutes, fetched by hand. `_older`: what other members said
        # they still hold (member id -> the note); `_asked`: copy id -> the member it was asked from; `_older_told`:
        # the members this machine told about its own newest copy (copy id, set of member ids).
        self._older, self._asked, self._older_told = {}, {}, (None, set())
        self.last_copy = None         # summary for the idle hover
        self._und = None              # December 2026: where the last copy made here didn't get to (see not_delivered)
        self._und_in = None           # and a copy that was coming here and broke off
        self._unlinked = {}           # member id -> when its last link went
        self.ble_rate = {}            # peer_id -> bytes/s
        self._probes = {}             # probe id -> threading.Event, for the ping
        self._speed = {}              # speed tests this machine runs: id -> state
        self._speed_in = {}           # speed tests another machine sends us: id -> bytes so far
        self._speed_stop = set()      # speed tests another machine asked us to stop sending
        self.invite = None            # {"code", "key", "until", "tries"}
        self.hold = None              # 0.4.21: the pairing screen is open (pairing by holding keys); see open_hold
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
        self._nudged = 0.0            # when a copy or other use last called the members (nudge)
        self._nudged_unknown = 0.0    # ... and last gave resting unknown Bluetooth devices an extra try
        self.ble_links = {}           # peer_id -> times a Bluetooth link to it was made, for the stability check
        self.last_speed_note = None   # why the last speed test did not run, for the window
        self.role_override = {}       # peer_id -> (id of the member that connects over Bluetooth, until or 0 = until changed)
        self.on_ext = None            # (peer_id, ns, body): another feature's small message (PROTOCOL.md section 14)
        self.on_peer_up = None        # (peer_id): a member's session is up and it has said hello
        self.on_peer_down = None      # (peer_id): a member's last session has gone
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
        lan = [f"{ip}:{port}" for ip in portmap.local_addresses()][:8] if port else []
        if port:                                  # December 2026: then up to 4 IPv6, after the IPv4 ones
            lan += [f"[{ip}]:{port}" for ip in portmap.local_addresses6()][:4]
        pub = self.portmap.address() if self.portmap and self.reachable_enabled() else None
        return {"t": "where", "lan": lan, "pub": pub}

    # ---- extensions (PROTOCOL.md section 14) -------------------------------------------------------------------
    def send_ext(self, ns, body, to=None):
        """Sends a small message of another feature of the app that hosts ClipBridge to one member (`to`), or to every
        connected member. One link per member (the network's before Bluetooth). Nothing over 1024 bytes is sent."""
        try:
            raw = json.dumps(body, separators=(",", ":")).encode()
        except (TypeError, ValueError):
            return False
        if len(raw) > EXT_MAX:
            return False
        with self.lock:
            lists = [self.sessions.get(to, [])] if to is not None else list(self.sessions.values())
        msg = {"t": "ext", "ns": ns, "b": body}
        for ss in lists:
            s = next((x for x in ss if x.kind == "network"), ss[0] if ss else None)
            if s is not None:
                threading.Thread(target=self._send_quiet, args=(s, msg), daemon=True).start()
        return True

    def _send_where(self):
        msg = self.my_where()
        self._where_sent = msg
        for ss in list(self.sessions.values()):
            if ss:
                self._send_quiet(ss[0], msg)

    def _got_where(self, mid, m):
        from .lan import parse_hostport
        raw = [a for a in (m.get("lan") or []) if parse_hostport(a)]
        lan = [a for a in raw if not a.startswith("[")][:8] + [a for a in raw if a.startswith("[")][:4]
        pub = m.get("pub") if parse_hostport(m.get("pub")) else None
        addrs = self.store.get("addrs", {}) or {}
        if addrs.get(mid, {}).get("lan") != lan or addrs.get(mid, {}).get("pub") != pub:
            self._log(what="where", peer=mid, note=f"reachable at {', '.join(lan + ([pub] if pub else [])) or 'no address'}")
        addrs[mid] = {"lan": lan, "pub": pub, "at": int(time.time())}
        self.store.set("addrs", addrs)
        if not self.has_session(mid, "network"):
            self._dial_where(mid)

    def _dial_where(self, mid):
        """Tries a member's addresses from its last `where` note: the local IPv4 ones first, then the local IPv6
        ones, then the public one."""
        from .lan import parse_hostport
        lan = next((t for t in self.transports if getattr(t, "kind", "") == "network" and hasattr(t, "connect")), None)
        a = (self.store.get("addrs", {}) or {}).get(mid)
        if not lan or not a:
            return
        local = a.get("lan", [])
        for addr in [x for x in local if not x.startswith("[")] + [x for x in local if x.startswith("[")] + \
                ([a["pub"]] if a.get("pub") else []):
            hp = parse_hostport(addr)
            if hp:
                lan.connect(*hp)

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
                self._member_since.setdefault(e["id"], now_ms())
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

    # ---- pairing by holding a key (0.4.21; many machines at once since 0.5.3) --------------------------------
    def open_hold(self):
        """The pairing screen opened: tell machines nearby."""
        self.hold = {"sid": os.urandom(7), "tries": H.TRIES, "wrong": {}, "peers": {}, "attempt": None, "busy": False,
                     "pair": None, "role": None, "used": time.monotonic()}
        self._invite_changed()

    def close_hold(self):
        self.hold = None
        self._invite_changed()

    def hold_idle(self) -> bool:
        """The pairing screen has been open with nothing pressed for too long: the shell closes it."""
        h = self.hold
        return bool(h and not h["busy"] and time.monotonic() - h["used"] > H.IDLE_SECS)

    def hold_note(self) -> str:
        """Shown with the 6-digit number: whose group it will be."""
        h = self.hold
        att = h and h.get("attempt")
        if not att or not att.get("fit"):
            return ""
        if att["fit"]["role"] == "J":
            return "This machine joins the other one's group." if att["fit"]["flag"] else ""
        names = [m.get("name") for m in self.members() if m.get("name")]
        return "It joins your group: " + ", ".join(names) + "." if names else ""

    def hold_flag(self) -> int:
        """1 when this machine is in a group with other machines (it then brings the other one in)."""
        return 1 if len(self.members(include_me=True)) >= 2 else 0

    def hold_seen(self, flag: int, sid: bytes, addr=None, rssi=None):
        """A machine whose pairing screen is open: from a network beacon (with its address) or a Bluetooth
        advertisement (without). Counted once whichever way it was seen."""
        h = self.hold
        if h is None or sid == h["sid"]:
            return
        old = h["peers"].get(sid)
        new = old is None or time.time() - old["at"] >= H.READY_SECS
        h["peers"][sid] = {"addr": addr or (old or {}).get("addr"), "flag": flag, "sid": sid, "at": time.time(),
                           "ble": (old or {}).get("ble", False) or addr is None,
                           "rssi": rssi if rssi is not None else (old or {}).get("rssi")}
        if new:
            self.ui.state_changed()

    def code_seen(self, instance: bytes, ip):
        """0.4.21: a machine on the network showing an invite code, for the pairing screen's radar."""
        h = self.hold
        if h is not None:
            h.setdefault("codes", {})[instance] = {"ip": ip, "at": time.time()}

    def radar(self, pairing=False):
        """0.4.21: what the radar shows: [(key, label, radius 0..1, kind, linked)]. kind is "member" (dim on the
        pairing screen), "ready" (another pairing screen) or "code" (a machine showing a code). The radius comes
        from the last ping, or for machines not yet paired the Bluetooth signal strength; else from how it is linked."""
        out = []
        for mid, name, ble, net in self.link_kinds():
            with self.lock:
                rtts = [x.rtt_ms for x in self.sessions.get(mid, []) if getattr(x, "rtt_ms", None)]
            r = H.radius_for_ping(min(rtts)) if rtts else (0.34 if ble else 0.62 if net else 0.94)
            out.append((mid, name, r, "member", "network" if net else "bluetooth" if ble else None))
        h = self.hold
        if h is not None and pairing:
            for p in self.hold_ready():
                r = H.radius_for_rssi(p["rssi"]) if p.get("rssi") is not None else 0.5
                out.append((p["sid"].hex(), "ready to pair", r, "ready", "bluetooth" if p.get("rssi") is not None else "network"))
            for inst, c in list(h.get("codes", {}).items()):
                if time.time() - c["at"] < H.READY_SECS:
                    out.append((inst.hex(), "showing a code", 0.55, "code", "network"))
        return out

    def hold_ble_uuid(self):
        """The Bluetooth service id to advertise while the pairing screen is open, or None."""
        h = self.hold
        if h is None:
            return None
        return h["pair"] or H.presence_uuid(self.hold_flag(), h["sid"])

    def hold_inviter_uuid(self):
        """The id this machine answers as the inviter, while a try runs (so it waits for the joiner to speak)."""
        h = self.hold
        return h["pair"] if h and h["role"] == "V" else None

    def hold_ready(self) -> list:
        """The other machines on their pairing screen right now that this one could pair with: two machines that are both
        in a group with others can't."""
        h = self.hold
        if h is None:
            return []
        mine = self.hold_flag()
        return [p for p in list(h["peers"].values()) if time.time() - p["at"] < H.READY_SECS and not (mine and p["flag"])]

    def _hold_role(self, h, flag, sid):
        """V (lets the other one in) or J, towards one other machine; None when the two can't pair."""
        mine = self.hold_flag()
        if mine and flag:
            return None
        return "V" if (bool(mine) if bool(mine) != bool(flag) else h["sid"] > sid) else "J"

    def hold_release(self, keys, dur_ms, done, ask=None):
        """The key was just let go. `done(result, note)` is called once, from another thread, with result 'paired', 'miss'
        (try again: note says why), 'closed' (the pairing screen is over) or 'refused' (nothing tried).
        A key is easy to guess, so after a match `ask(peer, number, respond)` is called on BOTH machines, from another
        thread: show the 6-digit number and call respond(True) only when the person says the other machine shows the
        same one. Neither machine pairs before its own person has."""
        h = self.hold
        keys = sorted(set(keys))
        if h is None:
            return done("refused", "The pairing screen is closed.")
        if h["busy"]:
            return
        h["used"] = time.monotonic()
        if len(keys) == 2 and set(keys) <= H.KEYS:
            return done("refused", "Use one key: the same one on both machines.")
        if len(keys) != 1 or not set(keys) <= H.KEYS:
            return done("refused", "Use a number key on the top row.")
        if dur_ms < H.MIN_MS:
            return done("refused", "Hold the key a little longer, then let go of both together.")
        ready = self.hold_ready()
        if not ready:
            both = any(time.time() - p["at"] < H.READY_SECS for p in list(h["peers"].values()))
            return done("refused", "Both machines are already in a group with other machines." if both else
                        "No other machine is on its pairing screen.")
        now = time.monotonic()
        att = {"cands": H.candidates(keys, dur_ms), "down": now - dur_ms / 1000, "up": now, "ask": ask, "open": True,
               "out": {}, "fits": [], "cond": threading.Condition(), "wait": H.LATER_SECS}
        near = [p for p in ready if p.get("ble")]
        if near:                                # Bluetooth: one pair at a time, the machine heard loudest
            p = max(near, key=lambda q: q["rssi"] if q.get("rssi") is not None else -999)
            h["pair"], h["role"] = H.pair_uuid(h["sid"], p["sid"]), self._hold_role(h, p["flag"], p["sid"])
            if not p.get("addr"):
                att["wait"] = H.WAIT_SECS + H.BLE_EXTRA
            att["near"] = p["sid"]
        h["attempt"], h["busy"] = att, True
        self._invite_changed()                  # Bluetooth: advertise and scan for the pair's id
        threading.Thread(target=self._hold_round, args=(h, att, ready, done), daemon=True).start()

    def _hold_round(self, h, att, ready, done):
        """One press: finds which machine pressed with us, checks the number with the person, and pairs."""
        def finish(result, why, note=""):
            h["busy"], h["attempt"] = False, None
            h["pair"], h["role"] = None, None
            h["used"] = time.monotonic()
            self._invite_changed()
            if result != "paired":
                self._log(what="hold pairing", note=why)
            if result in ("paired", "closed") and self.hold is h:
                self.close_hold()
            done(result, note or why)

        calls = [p for p in ready if h["wrong"].get(p["sid"], 0) < H.PEER_TRIES]
        if not calls:
            att["open"] = False
            return finish("closed", "too many misses", "Didn't pair. Open Pair again on both machines, or use a code.")
        for p in [p for p in calls if self._hold_role(h, p["flag"], p["sid"]) == "J"][:H.CROWD]:
            threading.Thread(target=self._hold_call, args=(h, att, p, len(calls) == 1), daemon=True).start()
        end = att["up"] + max(H.GATHER_SECS, att["wait"] + 1 if att["wait"] > H.LATER_SECS else 0)
        with att["cond"]:
            while time.monotonic() < end and not all(p["sid"] in att["out"] for p in calls):
                att["cond"].wait(max(0.01, min(0.25, end - time.monotonic())))
            att["open"] = False
            fits, out = list(att["fits"]), dict(att["out"])
        only = len(fits) == 1
        for f in fits:
            f["agreed"] = self._hold_verdict(f, only)
        if not only or not fits[0]["agreed"]:
            for f in fits:
                f["pipe"].close()
            if h["tries"] <= 0:
                return finish("closed", "too many wrong attempts", "Too many wrong tries here. Use a code instead.")
            if len(fits) > 1 or (fits and fits[0]["agreed"] is False):
                return finish("miss", "more than one machine fits", "Someone nearby pressed the same key. Try another number.")
            if fits or "miss" in out.values():
                return finish("miss", "no match", "Didn't match. Press the same key on both at the same moment, and let go together.")
            return finish("miss", "nobody pressed with us", "The other machine didn't press at the same time. Press both together.")
        f = att["fit"] = fits[0]
        try:
            if f["role"] == "J":
                name = self._hold_joined(f, att)
            else:
                name = self._hold_admitted(f, att)
        except Exception as e:
            f["pipe"].close()
            return finish("closed", str(e), "Not paired: the numbers were not confirmed on both machines. "
                                            "Open the pairing screen again to start over.")
        finish("paired", name)

    def _hold_out(self, h, att, sid, what, fit=None):
        """Notes how one machine turned out, once for each press. False when it came too late."""
        with att["cond"]:
            if not att["open"] or sid in att["out"]:
                return False
            att["out"][sid] = what
            if fit:
                att["fits"].append(fit)
            if what == "miss":
                h["wrong"][sid] = h["wrong"].get(sid, 0) + 1
                h["tries"] -= 1
            att["cond"].notify_all()
        return True

    def _hold_call(self, h, att, peer, alone):
        """J's side towards one machine: connects over every transport at once and keeps whichever comes first."""
        found, box, end = threading.Event(), {}, att["up"] + att["wait"]

        def take(p):
            with self.lock:
                first = "pipe" not in box
                if first:
                    box["pipe"] = p
            if first:
                found.set()
            else:
                p.close()

        def by_network(t):
            while not found.is_set() and time.monotonic() < end and att["open"]:
                p = t.dial(peer["addr"])
                if p:
                    return take(p)
                time.sleep(0.3)

        def by_bluetooth(t):
            p = t.find_hold(H.pair_uuid(h["sid"], peer["sid"]), max(0.5, end - time.monotonic()))
            if p:
                take(p)

        def connect():
            found.clear(); box.clear()
            for t in self.transports:
                if getattr(t, "dial", None) and peer.get("addr"):
                    threading.Thread(target=by_network, args=(t,), daemon=True).start()
                if getattr(t, "find_hold", None) and att.get("near") == peer["sid"]:
                    threading.Thread(target=by_bluetooth, args=(t,), daemon=True).start()
            found.wait(max(0.5, end - time.monotonic() + 0.5))
            return box.get("pipe")
        pipe = connect()
        if pipe is None:
            return
        try:
            what, fit = self._hold_ask(h, att, pipe, peer)
        except _OldHold:
            # up to 0.5.2: it knows only the older exchange, and only with one machine about
            pipe.close()
            pipe = connect() if alone else None
            if pipe is None:
                return
            try:
                what, fit = None, {"pipe": pipe, "ikey": self._hold_join(pipe, att["cands"]), "role": "J", "old": True, "flag": peer["flag"]}
            except Exception:
                what, fit = "miss", None
        except Exception:
            what, fit = "gone", None
        if not self._hold_out(h, att, peer["sid"], what or "fit", fit) or not fit:
            pipe.close()

    @staticmethod
    def _age(att):
        return struct.pack(">I", max(0, int((time.monotonic() - att["down"]) * 1000)))

    @staticmethod
    def _together(att, boxed):
        """Whether the other key went down at about the same moment as ours: it says how long ago it was."""
        theirs = time.monotonic() - struct.unpack(">I", boxed)[0] / 1000
        return abs(theirs - att["down"]) * 1000 <= H.TOGETHER_MS

    def _hold_ask(self, h, att, pipe, peer):
        mine = [H.Speke(c) for c in att["cands"]]
        hello = b"\x45" + bytes([self.hold_flag()]) + h["sid"] + peer["sid"] + mine[0].pub + mine[1].pub
        pipe.send(hello)
        try:
            r = pipe.recv(att["wait"] + 3)
        except Exception:
            raise _OldHold()                                # closed without a word
        if r == b"\x44":
            return "gone", None
        if r[:1] != b"\x46" or len(r) != 1 + 2 * H.SIZE + 64:
            raise P.ProtoError("unexpected answer")
        their, tags = [r[1:1 + H.SIZE], r[1 + H.SIZE:1 + 2 * H.SIZE]], r[1 + 2 * H.SIZE:]
        tr = hello[1:] + their[0] + their[1]
        for i in range(2):
            for j in range(2):
                k = H.key(tr, i, j, mine[i].shared(their[j]))
                if hmac.compare_digest(H.tag(k, b"V"), tags[(2 * i + j) * 16:(2 * i + j + 1) * 16]):
                    kj, kv = H.together_keys(k)
                    pipe.send(b"\x47" + bytes([i, j]) + H.tag(k, b"J") + C.seal(kj, 0, self._age(att)))
                    r = pipe.recv(5)
                    if r[:1] != b"\x48" or not self._together(att, C.open_(kv, 0, r[1:])):
                        pipe.send(b"\x44")
                        return "miss", None
                    return "fit", {"pipe": pipe, "ikey": H.invite_key(k), "role": "J", "send": kj, "recv": kv,
                                   "wait": att["wait"], "flag": peer["flag"]}
        pipe.send(b"\x44")
        return "miss", None

    def handle_hold_call(self, pipe, first):
        """V's side: a pipe whose first frame is 0x45, from a machine that let go of its key just now."""
        h, end = self.hold, time.monotonic() + H.LATER_SECS
        try:
            if len(first) != 16 + 2 * H.SIZE:
                raise P.ProtoError("bad hold call")
            flag, sid, me = first[1], first[2:9], first[9:16]
            if h is None or me != h["sid"] or self._hold_role(h, flag, sid) != "V" or h["wrong"].get(sid, 0) >= H.PEER_TRIES:
                raise P.ProtoError("not for this pairing screen")
            while h.get("attempt") is None and time.monotonic() < end and self.hold is h:
                time.sleep(0.02)                            # our own key may come up a moment after theirs
            att = h.get("attempt")
            if not att or not att["open"] or sid in att["out"]:
                raise P.ProtoError("not pressed at the same time")
        except Exception:
            try:
                pipe.send(b"\x44")
            except Exception:
                pass
            pipe.close()
            return
        fit, what = None, "gone"
        try:
            their = [first[16:16 + H.SIZE], first[16 + H.SIZE:]]
            mine = [H.Speke(c) for c in att["cands"]]
            tr = first[1:] + mine[0].pub + mine[1].pub
            ks = {(i, j): H.key(tr, i, j, mine[j].shared(their[i])) for i in range(2) for j in range(2)}
            pipe.send(b"\x46" + mine[0].pub + mine[1].pub + b"".join(H.tag(ks[(i, j)], b"V") for i in range(2) for j in range(2)))
            r = pipe.recv(5)
            what = "miss"
            if r[:1] == b"\x47" and len(r) == 19 + 20 and (r[1], r[2]) in ks \
                    and hmac.compare_digest(r[3:19], H.tag(ks[(r[1], r[2])], b"J")):
                k = ks[(r[1], r[2])]
                kj, kv = H.together_keys(k)
                if self._together(att, C.open_(kj, 0, r[19:])):
                    pipe.send(b"\x48" + C.seal(kv, 0, self._age(att)))
                    what, fit = "fit", {"pipe": pipe, "ikey": H.invite_key(k), "role": "V", "send": kv, "recv": kj,
                                        "wait": att["wait"], "flag": flag}
                else:
                    pipe.send(b"\x44")
        except Exception:
            pass
        if not self._hold_out(h, att, sid, what, fit) or not fit:
            pipe.close()

    def _hold_verdict(self, f, only):
        """Tells the other side whether it is the only one that fits here, and hears the same. True when both say so, False
        when either has more than one, None when it is gone (or found the moment didn't match)."""
        if f.get("old"):
            return True if only else None
        try:
            f["pipe"].send(b"\x49" + C.seal(f["send"], 1, b"\x01" if only else b"\x02"))
            r = f["pipe"].recv(f["wait"] + H.GATHER_SECS + 2)
            if r[:1] != b"\x49":
                return None
            return only and C.open_(f["recv"], 1, r[1:]) == b"\x01"
        except Exception:
            return None

    def _hold_joined(self, f, att):
        if not self.join_with_pipe(f["pipe"], f.get("ikey"), lambda sas, p: None, lambda sas, p: self._ask_number(att["ask"], p, sas),
                                   one=f.get("one")):
            raise P.ProtoError("joining failed")
        names = [m.get("name") for m in (self.group or {}).get("members", {}).values() if m["id"] != self.me["id"]]
        return ", ".join(n for n in names if n) or "the other machine"

    def _hold_admitted(self, f, att):
        if not self.group:
            self.create_group()
        if f.get("one"):
            hs = P.OneInviter(f["pipe"], f["one"][0], f["one"][1], self.me, self.store.sign)
        else:
            hs = P.PairingInviter(f["pipe"], f["ikey"], self.me, self.store.sign)
        hs.start()
        if not self._ask_number(att["ask"], hs.peer, hs.sas):
            hs.decline()
            raise P.ProtoError("the numbers were not confirmed here")
        # The joiner answers once its person confirms. A connection it already closed is a no as well.
        try:
            joined = self._admit(hs, f["pipe"], H.CONFIRM_SECS + 10)
        except Exception:
            joined = False
        if not joined:
            self.remove_member(hs.peer["id"])
            raise P.ProtoError("the numbers were not confirmed on the other machine")
        f["pipe"].close()
        return hs.peer.get("name") or "the other machine"

    # ---- December 2026 (section 6b): only one machine is ready: Pair, then the number ---------------------------
    # With exactly one other machine on its pairing screen, and that on both screens, the person presses Pair on
    # either one. Both show the 6-digit number at once and both people must say it matches; the key press, which
    # only ever served to pick the right machine out of several, is skipped. Over the network only: a machine seen
    # by Bluetooth alone keeps the keys.

    def hold_listen(self, done, ask):
        """The pairing screen says how it shows a number when the OTHER machine's person presses Pair:
        `ask(peer, number, respond)` and `done(result, note)` as for hold_release. Without this, Pair from the other
        machine is refused and its page shows the keys."""
        h = self.hold
        if h is not None:
            h["listen"] = (done, ask)

    def hold_one(self):
        """The one machine Pair would pair with, or None: exactly one other machine is ready, it was seen on the
        network, and nothing is being tried."""
        h = self.hold
        if h is None or h["busy"]:
            return None
        ready = self.hold_ready()
        if len(ready) != 1 or not ready[0].get("addr") or h["wrong"].get(ready[0]["sid"], 0) >= H.PEER_TRIES:
            return None
        if ready[0]["sid"] in h.get("one_off", ()):     # Pair failed with it before a number was shown: the keys only
            return None
        return ready[0]

    def _one_finish(self, h, done, result, why, note=""):
        h["busy"], h["attempt"] = False, None
        h["pair"], h["role"] = None, None
        h["used"] = time.monotonic()
        self._invite_changed()
        if result != "paired":
            self._log(what="hold pairing", note=why)
        if result in ("paired", "closed") and self.hold is h:
            self.close_hold()
        if done:
            done(result, note or why)

    def _one_pair(self, h, att, pipe, peer, done):
        """Both sides, once Pair was asked and answered: the number, both people, and the group."""
        role = self._hold_role(h, peer["flag"], peer["sid"])
        sids = (h["sid"], peer["sid"]) if role == "J" else (peer["sid"], h["sid"])
        f = att["fit"] = {"pipe": pipe, "role": role, "flag": peer["flag"], "one": sids}
        shown = []                                      # set once this machine's person was shown a number
        ask = att["ask"]

        def asking(p, sas, respond):
            # a second machine may have become ready while the exchange ran: then no number is shown
            if len(self.hold_ready()) != 1:
                shown.append("crowd")
                return respond(False)
            shown.append("number")
            ask(p, sas, respond)
        att["ask"] = asking if ask is not None else None
        try:
            if role is None or len(self.hold_ready()) != 1:
                raise _Crowd()
            name = self._hold_joined(f, att) if role == "J" else self._hold_admitted(f, att)
        except Exception as e:
            pipe.close()
            keys = " Press the same number key on both instead."
            if isinstance(e, _Crowd) or shown == ["crowd"]:
                return self._one_finish(h, done, "miss", "a second machine became ready", "Another machine is ready too." + keys)
            with self.lock:
                h["wrong"][peer["sid"]] = h["wrong"].get(peer["sid"], 0) + 1
                h["tries"] -= 1
                h.setdefault("one_off", set()).add(peer["sid"])
                spent = h["tries"] <= 0
            if "number" not in shown and not spent:
                # nothing was shown here, so nothing was refused by a person: the screen stays open (anyone on the
                # network can make a call fail), and Pair is off for that machine
                return self._one_finish(h, done, "miss", "Pair failed before a number: " + str(e), "Pair didn't work." + keys)
            return self._one_finish(h, done, "closed", str(e), "Not paired: the numbers were not confirmed on both machines. "
                                                                "Open the pairing screen again to start over.")
        self._one_finish(h, done, "paired", name)

    def hold_pair_one(self, done, ask):
        """Pair was pressed here. `done(result, note)` and `ask(peer, number, respond)` as for hold_release."""
        h = self.hold
        if h is None:
            return done("refused", "The pairing screen is closed.")
        with self.lock:                                 # one try at a time: checked and taken together
            if h["busy"]:
                return
            peer = self.hold_one()
            if peer is not None:
                att = {"ask": ask, "done": done, "open": False, "out": {}, "fits": [], "one": peer["sid"], "calling": True, "taken": False}
                h["attempt"], h["busy"] = att, True
                h["used"] = time.monotonic()
        if peer is None:
            return done("refused", "Press the same number key on both machines instead.")
        self._invite_changed()
        threading.Thread(target=self._one_call, args=(h, att, peer, done), daemon=True).start()

    def _one_call(self, h, att, peer, done):
        keys = "The other machine didn't answer Pair. Press the same number key on both instead."
        pipe, end = None, time.monotonic() + H.WAIT_SECS
        while pipe is None and time.monotonic() < end and not att["taken"]:
            for t in self.transports:
                if getattr(t, "dial", None):
                    pipe = t.dial(peer["addr"])
                    if pipe:
                        break
            if pipe is None:
                time.sleep(0.3)
        if att["taken"]:                                # the other person pressed Pair too, and theirs goes ahead
            if pipe:
                pipe.close()
            return
        if pipe is None:
            return self._one_finish(h, done, "miss", "could not connect for Pair", keys)
        try:
            pipe.send(b"\x4a" + bytes([self.hold_flag()]) + h["sid"] + peer["sid"])
            r = pipe.recv(5)
        except Exception:
            r = b""                                     # closed without a word: a version that doesn't know Pair
        if r != b"\x4b":
            pipe.close()
            # Pair may have been pressed on both at the same moment: then the larger screen id's call goes ahead, and
            # it reaches this machine within a moment of refusing ours
            end = time.monotonic() + 2.0
            while h["sid"] < peer["sid"] and not att["taken"] and time.monotonic() < end:
                time.sleep(0.02)
            att["calling"] = False
            if att["taken"]:
                return
            return self._one_finish(h, done, "miss", "Pair was not answered", keys)
        att["calling"] = False
        if att["taken"]:                                # (their call was taken while ours was being answered)
            pipe.close()
            return
        self._one_pair(h, att, pipe, peer, done)

    def handle_one_call(self, pipe, first):
        """A pipe whose first frame is 0x4a: the other machine's person pressed Pair, and says this is the only
        machine it sees. Answered only when this one sees only that machine too."""
        h = self.hold
        peer = None
        try:
            if len(first) != 16 or getattr(pipe, "kind", "network") != "network":
                raise P.ProtoError("bad Pair call")         # 16 bytes, and over the network only
            flag, sid, me = first[1], first[2:9], first[9:16]
            if h is None or me != h["sid"] or self._hold_role(h, flag, sid) is None or h["wrong"].get(sid, 0) >= H.PEER_TRIES \
                    or sid in h.get("one_off", ()):
                raise P.ProtoError("not for this pairing screen")
            ready = self.hold_ready()
            if len(ready) != 1 or ready[0]["sid"] != sid or ready[0]["flag"] != flag:
                raise P.ProtoError("not the only machine seen here")
            peer = ready[0]
            with self.lock:                             # one try at a time: checked and taken together
                att = h.get("attempt")
                if h["busy"]:
                    # Pair was pressed on both at the same moment: the larger screen id's call goes ahead
                    if not (att and att.get("one") == sid and att.get("calling") and not att.get("taken") and h["sid"] < sid):
                        raise P.ProtoError("busy")
                    att["taken"] = True
                    done, ask = att.get("done"), att["ask"]
                else:
                    if not h.get("listen"):
                        raise P.ProtoError("this screen can't show a number unasked")
                    done, ask = h["listen"]
                att = {"ask": ask, "open": False, "out": {}, "fits": [], "one": sid, "calling": False, "taken": False}
                h["attempt"], h["busy"] = att, True
                h["used"] = time.monotonic()
        except Exception:
            try:
                pipe.send(b"\x44")
            except Exception:
                pass
            pipe.close()
            return
        self._invite_changed()
        try:
            pipe.send(b"\x4b")
        except Exception:
            pipe.close()
            return self._one_finish(h, done, "miss", "the caller went away")
        self._one_pair(h, att, pipe, peer, done)

    def _ask_number(self, ask, peer, sas) -> bool:
        """One-key pairing: whether this machine's person says the other machine shows the same number."""
        if ask is None:
            return False
        done, box = threading.Event(), {}

        def respond(ok):
            box.setdefault("ok", bool(ok))
            done.set()
        ask(peer, sas, respond)
        done.wait(H.CONFIRM_SECS)
        return box.get("ok", False)

    def _hold_join(self, pipe, cands) -> bytes:
        """The exchange of 0.4.23 to 0.5.2, with one machine about: no check of when the key went down."""
        mine = [H.Speke(c) for c in cands]
        pipe.send(b"\x41" + mine[0].pub + mine[1].pub)
        r = P._expect(pipe, 0x42, 2 * H.SIZE + 64)
        their = [r[:H.SIZE], r[H.SIZE:2 * H.SIZE]]
        tags = r[2 * H.SIZE:]
        tr = mine[0].pub + mine[1].pub + their[0] + their[1]
        for i in range(2):
            for j in range(2):
                k = H.key(tr, i, j, mine[i].shared(their[j]))
                if hmac.compare_digest(H.tag(k, b"V"), tags[(2 * i + j) * 16:(2 * i + j + 1) * 16]):
                    pipe.send(b"\x43" + bytes([i, j]) + H.tag(k, b"J"))
                    return H.invite_key(k)
        try:
            pipe.send(b"\x44")
        except Exception:
            pass
        raise P.ProtoError("the keys or the timing didn't match")

    def handle_hold_pipe(self, pipe):
        """The same older exchange, called by a machine up to 0.5.2: a pipe whose first frame is 0x41. It doesn't say who it
        is, so it is answered only while one other machine is about."""
        h, end = self.hold, time.monotonic() + H.WAIT_SECS + H.BLE_EXTRA
        while h is not None and h.get("attempt") is None and time.monotonic() < end and self.hold is h:
            time.sleep(0.05)                                # our own key may come up a moment after theirs
        att, ready = h and h.get("attempt"), self.hold_ready()
        if not att or not att["open"] or len(ready) != 1 or self._hold_role(h, ready[0]["flag"], ready[0]["sid"]) != "V":
            pipe.close()
            return
        fit = None
        try:
            r = P._expect(pipe, 0x41, 2 * H.SIZE)
            their = [r[:H.SIZE], r[H.SIZE:]]
            mine = [H.Speke(c) for c in att["cands"]]
            tr = their[0] + their[1] + mine[0].pub + mine[1].pub
            ks = {(i, j): H.key(tr, i, j, mine[j].shared(their[i])) for i in range(2) for j in range(2)}
            pipe.send(b"\x42" + mine[0].pub + mine[1].pub + b"".join(H.tag(ks[(i, j)], b"V")
                                                                       for i in range(2) for j in range(2)))
            r = pipe.recv(P.HS_TIMEOUT)
            if r[:1] == b"\x43" and len(r) == 19 and (r[1], r[2]) in ks \
                    and hmac.compare_digest(r[3:], H.tag(ks[(r[1], r[2])], b"J")):
                fit = {"pipe": pipe, "ikey": H.invite_key(ks[(r[1], r[2])]), "role": "V", "old": True, "flag": ready[0]["flag"]}
        except Exception:
            pass
        if not self._hold_out(h, att, ready[0]["sid"], "fit" if fit else "miss", fit) or not fit:
            pipe.close()

    def _admit(self, hs, pipe, timeout=10) -> bool:
        with self.lock:
            g = self.group
            g["members"][hs.peer["id"]] = hs.peer
            g["removed"].pop(hs.peer["id"], None)
            self.store.set("group", g)
        b = self._bundle()
        b["secret"] = g["secret"]
        got = hs.approve(b, timeout)
        if timeout > 10 and not got:
            return False
        self._member_since.setdefault(hs.peer["id"], now_ms())
        self._log(what="member added", src=pipe.kind, note=hs.peer["name"])
        self._broadcast_members()
        self._group_changed()
        return True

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
                self._admit(hs, pipe)
                if (self.invite or {}).get("key") == key:       # not a newer invitation opened meanwhile
                    self.cancel_invite()
            else:
                hs.decline()
        finally:
            pipe.close()

    def join_with_pipe(self, pipe: P.Pipe, ikey: bytes, on_sas, confirm=None, one=None) -> bool:
        """Joiner side. `on_sas(sas, peer)` is called so the shell can show the number. Blocks until decided.
        With `confirm(sas, peer)` (one-key pairing) nothing is joined unless it returns True. `one`: the two screen
        ids (joiner's, inviter's) for section 6b, where there is no invite key."""
        hs = P.OneJoiner(pipe, one[0], one[1], self.me, self.store.sign) if one else P.PairingJoiner(pipe, ikey, self.me, self.store.sign)
        try:
            sas = hs.start()
            on_sas(sas, hs.peer)
            if confirm is not None and not confirm(sas, hs.peer):
                raise P.ProtoError("the numbers were not confirmed here")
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
            if first[:1] == b"\x41":
                orig.pairing = True              # pairing by holding a key has its own limits
                return self.handle_hold_pipe(replay)
            if first[:1] == b"\x4a":                    # December 2026: Pair with one machine ready (section 6b)
                orig.pairing = True
                return self.handle_one_call(pipe, first)
            if first[:1] == b"\x45":
                orig.pairing = True
                return self.handle_hold_call(pipe, first)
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
            elif twin is not None and twin.initiator and s.initiator:
                pass    # both are ours: we reached it at two of its addresses. It decides (it closes the one it got
                        # second). If both sides chose, each could close a different one, and neither link was left.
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
                         "os": self.my_os})
            s.send_json(self.my_where())
            self._send_seen(s)
            if self.apple_pairs:
                s.send_json({"t": "apple_pairs", "pairs": self.apple_pairs})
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
                down = s.peer_id not in self.sessions
                if down:
                    self._unlinked[s.peer_id] = time.time()
                    self._older.pop(s.peer_id, None)        # it is told again when it links, if the copy is still there
                dead = [tid for tid, r in self._recv.items() if r["session"] is s]
            for tid in dead:
                self._fail_recv(tid, "connection lost")
            s.close()
            self._log(what="disconnected", src=s.kind, peer=s.peer_id,
                      note=reason + (f" ({s.counters()})" if s.kind == "bluetooth" else ""))
            self.ui.state_changed()
            if down and self.on_peer_down:
                try:
                    self.on_peer_down(s.peer_id)
                except Exception:
                    pass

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
                ble = [x for ss in self.sessions.values() for x in ss]   # 0.4.21: network links too (sleep kills them)
            for s in ble:
                quiet = now - s.last_recv
                done = getattr(s, "ping_done", 0.0)
                sending_ping = s.last_ping > done and s.last_ping > s.last_recv
                if quiet > self.STUCK_AFTER or (quiet > self.DEAD_AFTER and not sending_ping):
                    self._log(what=s.kind, peer=s.peer_id, note=f"no answer for {quiet:.0f} s, reconnecting ({s.counters()})")
                    s.close()
                elif done > s.last_recv and now - done > self.ONE_WAY_AFTER:
                    self._log(what=s.kind, peer=s.peer_id,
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
            elif mid and any(x.kind == "network" and now - x.last_recv < 20 for x in self.sessions.get(mid, [])):
                why, text = "net", "not connecting: the network links us, Bluetooth is the fallback"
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
        """Every member has a live link, Bluetooth or network (as on the Mac, Windows and Android)."""
        ms = self.members()
        return bool(ms) and all(any(now - x.last_recv < 20 for x in self.sessions.get(m["id"], [])) for m in ms)

    def ble_keep_dialing(self, dev):
        """Asked about once a second by a Bluetooth transport while a connection it started is still being set up:
        False cancels it. A device not yet known to be a member is given up once every member is linked, or while
        a Bluetooth speed test runs, so it doesn't take radio time from the links in use."""
        with self.lock:
            d = self.ble_dev.get(dev)
            if d and d["mid"]:
                return True
            return not (self.ble_testing or self._all_ble_linked(time.time()))

    UNKNOWN_TRIES, UNKNOWN_REST = 3, 600        # an unknown Bluetooth device: tries, then seconds left alone

    # ---- a copy (or unlocking, waking, opening the paperclip) is the moment a lost link matters ----------------
    NUDGE_GAP = 10.0          # at most one nudge in this many seconds
    NUDGE_QUIET = 3.0         # a link silent this long is asked whether it is still there
    NUDGE_ANSWER = 2.0        # how long its answer, and the network's, are waited for
    NUDGE_UNKNOWN_GAP = 120.0 # a resting unknown Bluetooth device gets one extra try at most this often

    def nudge(self, why):
        """Something the person did means a link is about to be needed (PROTOCOL.md section 3, reconnecting on use).
        Nothing happens when every member is linked and no link has gone quiet. Otherwise, at most once in
        NUDGE_GAP seconds:
          1. the network first: beacons now, the pause before redialing a machine that just dropped is lifted, and the
             missing members' last addresses are dialed; quiet links are pinged;
          2. NUDGE_ANSWER s later, a quiet link that didn't answer is closed and remade over the network;
          3. NUDGE_ANSWER s after that, Bluetooth only for members still not linked at all: their devices' waits are
             cleared, and, at most once in NUDGE_UNKNOWN_GAP s, resting unknown devices (a member under a new
             Bluetooth address) get one more try. Returns whether it did anything."""
        now = time.time()
        with self.lock:
            if not self.group or not self.store.get("enabled") or now - self._nudged < self.NUDGE_GAP:
                return False
            missing = [m["id"] for m in self.members()
                       if not any(now - x.last_recv < 20 for x in self.sessions.get(m["id"], []))]
            quiet = [x for ss in self.sessions.values() for x in ss if now - x.last_recv > self.NUDGE_QUIET]
            if not missing and not quiet:
                return False
            self._nudged = now
        parts = []
        if missing:
            parts.append(f"{len(missing)} member{'s' if len(missing) != 1 else ''} not linked, calling now")
        if quiet:
            parts.append(f"checking {len(quiet)} quiet link{'s' if len(quiet) != 1 else ''}")
        self._log(what="nudge", note=f"{why}: " + ", ".join(parts))
        for t in self.transports:
            if getattr(t, "kind", "") == "network" and hasattr(t, "call_out"):
                t.call_out()
        for mid in missing:
            self._dial_where(mid)
        asked = time.time()
        for s in quiet:
            s.last_ping = asked
            threading.Thread(target=self._send_ping, args=(s,), daemon=True).start()   # a stuck link mustn't hold the copy
        threading.Thread(target=self._nudge_after, args=(quiet, asked), daemon=True).start()
        return True

    def _nudge_after(self, quiet, asked):
        time.sleep(self.NUDGE_ANSWER)
        for s in quiet:
            if s.last_recv < asked and not getattr(s, "closed", False):
                self._log(what=s.kind, peer=s.peer_id, note="no answer to a check made on use, reconnecting")
                s.close()
                if s.kind == "network":
                    self._dial_where(s.peer_id)
        time.sleep(self.NUDGE_ANSWER)
        now = time.time()
        with self.lock:
            still = {m["id"] for m in self.members()
                     if not any(now - x.last_recv < 20 for x in self.sessions.get(m["id"], []))}
            if not still:
                return
            cleared = 0
            for d in self.ble_dev.values():
                if d["mid"] in still and d["next"] > now:
                    d.update(next=0.0, fails=0, why=None); cleared += 1
            extra = now - self._nudged_unknown >= self.NUDGE_UNKNOWN_GAP
            if extra:
                self._nudged_unknown = now
                for d in self.ble_dev.values():
                    if d["mid"] is None and d["next"] > now:
                        d.update(next=0.0, why=None); cleared += 1
        self._log(what="nudge", note=f"{len(still)} member{'s' if len(still) != 1 else ''} still off the network: "
                  f"Bluetooth may try now" + (" (one more try for resting unknown devices)" if extra else ""))

    def ble_dial_done(self, dev, pipe, started):
        """Told by a Bluetooth transport when a link it made ends (or never got going)."""
        now = time.time()
        mid = getattr(pipe, "peer_id", None) if pipe is not None else None
        lasted = now - started
        with self.lock:
            d = self.ble_dev.setdefault(dev, {"mid": None, "next": 0.0, "fails": 0, "seen": now, "why": None})
            if mid:
                d["mid"] = mid
            rest = False
            if mid and lasted >= 10:              # a link that got going and lasted; a slow failure counts as a failure
                d["fails"], wait = 0, 1
            else:
                d["fails"] += 1
                wait = min(30, 2 ** d["fails"])
            # A device not known to be a member that made no link UNKNOWN_TRIES times is left alone for UNKNOWN_REST
            # seconds, then tried again only if it is still advertising (PROTOCOL.md section 6).
            if d["mid"] is None and not mid and d["fails"] >= self.UNKNOWN_TRIES:
                wait, d["fails"], rest = self.UNKNOWN_REST, 0, True
            d["next"], d["seen"], d["why"] = now + wait, now, None
        if rest:
            self._log(what="bluetooth", note=f"device {dev[-8:]}: no link made after {self.UNKNOWN_TRIES} tries, "
                      f"leaving it alone for {self.UNKNOWN_REST // 60} minutes")
            return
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
        """The largest copy sent on the network at once. December 2026: fixed at 128 MB (it was a setting)."""
        return LIMIT_NETWORK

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
            if m.get("os") in ("mac", "windows", "linux", "ios", "android"):
                self.peer_os[s.peer_id] = m["os"]
            with self.lock:
                drop = s.kind == "bluetooth" and s.initiator and self._pc_pair(s.peer_id) and self._network_up(s.peer_id, time.time())
            if drop:                                # 0.4.13: the network already links these two PCs
                self.log({"what": "bluetooth", "peer": s.peer_id, "note": "closing: the network already links these two PCs"})
                s.close()
                return
            s.last_ping = time.time()               # 0.4.21: a first ping now, so the radar has a distance at once
            threading.Thread(target=self._send_ping, args=(s,), daemon=True).start()
            with self.lock:                         # learn the group's copy counter (a new member starts at 0)
                self._bump_ctr(int(m.get("ctr", 0) or 0))
            ip = getattr(s.pipe, "peer_ip", None)
            if s.kind == "network" and ip and m.get("port"):
                for tr_ in self.transports:
                    f = getattr(tr_, "peer_listening", None)
                    if f:
                        f(ip, int(m["port"]), s)
            lat = self.latest
            lm, ld = self._for_path(lat["meta"], lat["data"], s.kind) if lat else (None, b"")
            hc, ho = int(m.get("ctr", 0)), str(m.get("origin", ""))
            if lat and lm and now_ms() - int(lat["meta"].get("ts", 0)) < CATCH_UP * 1000 and (
                    lat["meta"]["ctr"] > hc or (lat["meta"]["ctr"] == hc and lat["meta"]["origin"] != ho)):
                # newer, or made on the same counter while apart: the receiver keeps whichever was made later
                threading.Thread(target=self._send_to_session, args=(s, lm, ld, None), daemon=True).start()
            elif lat and lm and (lat["meta"]["ctr"] > hc or (lat["meta"]["ctr"] == hc and lat["meta"]["origin"] != ho)):
                self._tell_older(s, lat, fits=len(ld) <= self._limit_for(s.peer_id, s.kind))
            if self.on_peer_up:
                try:
                    self.on_peer_up(s.peer_id)
                except Exception:
                    pass
        elif t == "ext":                            # another feature's small message (section 14)
            b, ns = m.get("b"), m.get("ns")
            if isinstance(b, dict) and isinstance(ns, str) and ns and self.on_ext:
                try:
                    self.on_ext(s.peer_id, ns, b)
                except Exception:
                    pass
        elif t == "start":
            size = int(m["size"])
            limit = LIMIT_NETWORK_MAX if s.kind == "network" else (
                LIMIT_BLUETOOTH_FILES if m.get("kind") == "files" else LIMIT_BLUETOOTH)
            if m.get("kind") == "offer":            # 0.4.15: a list of files to fetch when pasted; network only
                limit = MANIFEST_MAX if s.kind == "network" else 0
            ok_kind = m.get("kind") in ("text", "files", "rich", "offer") or (
                m.get("kind") == "image" and m.get("mime") in IMAGE_MIMES)
            if size > limit or not ok_kind:
                s.send_json({"t": "cancel", "id": m["id"]})
                return
            with self.lock:
                asked = m.get("asked") is True and self._asked.get(m["id"]) == s.peer_id
            if not asked and m.get("asked"):
                s.send_json({"t": "cancel", "id": m["id"]})      # nobody here asked for it
                return
            if not asked and self._have_it(s, m):
                return
            with self.lock:
                cur = self._recv.get(m["id"])
            # The same copy offered by a second member while it still arrives from the first (catch-up from two
            # members at once): the first goes on, the second is ignored. Replacing it mid-way made the first one's
            # end check a half-filled copy (a hash mismatch) and lost the copy.
            if cur and cur["session"] is not s and time.time() - cur.get("at", 0) < RECV_TAKEOVER:
                return
            tr = Transfer(m["id"], "recv", m)
            tr.peers[s.peer_id] = {"path": s.kind, "done": 0, "state": "active"}
            with self.lock:
                self._recv[m["id"]] = {"meta": m, "buf": bytearray(), "session": s, "tr": tr, "at": time.time(), "asked": asked}
                self.transfers[m["id"]] = tr
            tr.sample()
            self.ui.transfer(tr)
        elif t == "end":
            if self._recv_from(m["id"], s):
                self._finish_recv(m["id"])
        elif t == "cancel":
            if self._recv_from(m["id"], s):
                self._fail_recv(m["id"], "cancelled", state="cancelled")
            tr = self.transfers.get(m["id"])
            if tr and tr.direction == "send" and s.peer_id in tr.peers and tr.peers[s.peer_id]["state"] != "have":
                tr.peers[s.peer_id]["state"] = "cancelled"
        elif t == "where":
            self._got_where(s.peer_id, m)
        elif t == "apple_pairs":                    # 0.4.16
            self._merge_pairs(m.get("pairs") or {})
        elif t == "expect":
            self._got_expect(s, m)
        elif t == "expect_ok":
            with self.lock:
                self._apple_ok.setdefault(str(m.get("id")), set()).add(s.peer_id)
        elif t == "fetch":                          # a member pasted files we offered (0.4.16: resumable)
            threading.Thread(target=self._serve_fetch, args=(s, m), daemon=True).start()
        elif t in ("fstart", "ffile", "fdone", "fsame", "fskip", "fend"):
            self._fetch_msg(s, t, m)
        elif t == "fcancel":
            self._fetch_msg(s, t, m)
            tr = self._serving.get(str(m.get("fid")))
            if tr:
                tr.cancelled = True
        elif t == "ack":
            with self.lock:                         # 0.4.9: the receiver's counter, so a copy dropped as old isn't repeated
                self._bump_ctr(int(m.get("ctr", 0) or 0))
            tr = self.transfers.get(m["id"])
            if tr and s.peer_id in tr.peers:
                tr.peers[s.peer_id]["acked"] = True
                if m.get("what") == "dropped as repeat":     # it had this copy already: nothing more to send it
                    tr.peers[s.peer_id]["state"] = "have"
        elif t == "again":
            self._got_again(s, m)
        elif t == "older":
            self._got_older(s, m)
        elif t == "get":
            threading.Thread(target=self._serve_get, args=(s, m), daemon=True).start()
        elif t == "seen":
            self._got_seen(s, m)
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
            if m.get("n") == "keepalive" and getattr(s, "ping_done", 0):
                s.rtt_ms = (time.time() - s.ping_done) * 1000     # 0.4.21: for the radar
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
        f = self._fetch.get(tid)
        if f is not None:                               # files being fetched for a paste, written as they arrive
            if f["session"] is s and f["end"] is None:
                self._fetch_chunk(s, f, data)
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

    def _recv_from(self, tid, s):
        """Whether the copy arriving under this id comes from this session (end and cancel act only on their own)."""
        with self.lock:
            r = self._recv.get(tid)
        return r is not None and r["session"] is s

    def _fail_recv(self, tid, note, state="failed"):
        with self.lock:
            r = self._recv.pop(tid, None)
        if r:
            tr = r["tr"]
            tr.state, tr.finished = state, time.time()
            self.ui.transfer(tr)
            self._log(what=state, src=r["session"].kind, peer=r["session"].peer_id, size=tr.size, note=note)
            if state == "failed":
                self._und_broke(r["meta"], r["session"].peer_id)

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
            self._und_broke(meta, s.peer_id)
            return
        if r.get("asked"):
            what = self._apply_asked(meta, data, s.kind, s.peer_id, tr)
        else:
            what = self._apply(meta, data, s.kind, s.peer_id, tr)
        tr.state = "done"
        tr.peers[s.peer_id]["state"] = "done"
        self.ui.transfer(tr)
        try:
            s.send_json({"t": "ack", "id": tid, "what": what, "ctr": self.applied[0]})
        except Exception:
            pass

    def _beats_applied(self, meta):
        """Whether a copy from another member comes after the newest one here. Order is (ctr, origin), except that
        between two copies with the same counter (made on two machines while they were apart) the one made later
        wins, so a copy just made here isn't replaced by an older one when the link comes back. Lock held."""
        key = (int(meta["ctr"]), str(meta["origin"]))
        if key == self.applied:
            return False
        lm = self.latest["meta"] if self.latest else None
        if lm is not None and key[0] == self.applied[0] and (int(lm["ctr"]), str(lm["origin"])) == self.applied:
            ta, tb = int(meta.get("ts", 0)), int(lm.get("ts", 0))
            if ta != tb:
                return ta > tb
        return key > self.applied

    def _apply(self, meta, data, path, peer, tr=None):
        """Applies a complete, verified copy from another member. Returns what was done."""
        key = (int(meta["ctr"]), str(meta["origin"]))
        sha = meta["sha256"]
        learn, again, hold = None, False, False
        with self.lock:
            if not self._beats_applied(meta):
                what = "dropped as echo" if self.latest and self.latest["meta"]["sha256"] == sha else "dropped as old"
            elif abs(now_ms() - int(meta.get("ts", 0))) > self.keep_seconds() * 1000:
                what = "dropped as old"
            elif self.latest and not self._other_here and self._same_counts() and (
                    self.latest["marks"] & set(copy_marks(meta, data)) or self._twin(meta, data)):
                # December 2026 (section 9a): the same copy again, from any machine and however much later. It is
                # still this machine's newest, so nothing is written, shown or announced; it takes the new number.
                what = "dropped as repeat"
                lat = self.latest
                if (lat.get("source") == "apple remote" and self._os_of(meta["origin"]) == "mac"
                        and lat["meta"]["origin"] != meta["origin"] and time.time() - lat["at"] < REPEAT_SECONDS):
                    learn = (meta["origin"], time.time() - lat["at"])
                self._also.add(self.applied)            # a write of it that still waits goes ahead under the new number
                self.applied = key
                self._bump_ctr(key[0])
                if lat["meta"]["sha256"] == sha:        # the very same bytes: it is that copy now, made again
                    lat["meta"], lat["at"], lat["seen"] = meta, time.time(), time.time()
                    again = True
            else:
                what = "applied"
                self.applied = key
                self._bump_ctr(key[0])
                self._set_latest(meta, data, wrote=True)
                self._wrote[sha] = time.time()
                for k in _echo_keys(meta, data) + [sha]:
                    self._wrote[k] = time.time()
                    self._applied_from[k] = (str(meta["origin"]), time.time())
                self._expects.pop(str(meta.get("id")), None)
        if learn:                                   # Apple's clipboard brought it here before ClipBridge did
            self._pair_seen(learn[0], self.me["id"], learn[1])
        if again and hasattr(self.clip, "again"):
            self.clip.again()
        if what == "applied" and not self.watch_only:
            with self._write_lock:
                with self.lock:
                    current, pending = self._is_newest(key), self._local_pending > 0
                    if current and pending:
                        self._deferred = (key, meta, data)
                    elif current:
                        hold = self._burst(key, meta, data)
                if not current:
                    what = "dropped as old"         # a newer copy was applied while this one waited
                elif not pending and not hold:
                    self._write(meta, data)
                # else: a copy just made on this machine is being taken in; it decides (see _finish_local)
            if what == "applied":
                self._set_last_copy(meta, "received", [peer], [path], tr)
        dur = (tr.finished - tr.started) if tr and tr.finished else 0
        self._log(what=what, src=path, peer=peer, size=len(data), sha=sha[:12], ctr=key[0],
                  secs=round(dur, 3), rate=int(len(data) / dur) if dur > 0 else 0,
                  kind=meta.get("kind"),
                  content=data.decode("utf-8", "replace") if self.show_content and meta.get("kind") == "text" else None,
                  files=meta.get("count") if meta.get("kind") in ("files", "offer") else None)
        return what

    def _write(self, meta, data):
        if hasattr(self.clip, "will_write"):
            self.clip.will_write(meta, self.name_of(meta.get("origin")))
        if meta.get("kind") == "image" and meta.get("mime") == "image/heic" and not getattr(self.clip, "opens_heic", False):
            # 0.5.4: a HEIC photo arrives as it was taken. This system can't open one, so it pastes as a file.
            self.clip.write_files(pack_files([("Photo.heic", data, now_ms())]))
        elif meta.get("kind") == "image":
            self.clip.write_image(data, meta.get("mime", "image/png"))
        elif meta.get("kind") == "files":
            self.clip.write_files(data)
        elif meta.get("kind") == "rich":
            u = unpack_rich(data)
            if u:
                self.clip.write_rich(u["text"], u["html"], u["rtf"])
        elif meta.get("kind") == "offer":
            if self.session_for(meta["origin"], "network") is None:
                return self._log(what="note", peer=meta["origin"], note="files offered for pasting can't be fetched: no network link to that machine")
            self.clip.write_offer(meta, data)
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
                    ok = self._is_newest(d[0]) and self._local_pending == 0
                if ok:
                    self._write(d[1], d[2])

    # --- December 2026: one copy goes round once (PROTOCOL.md section 9a)
    def _keyed(self, mark):
        """A mark made with the group's secret: outside the group it means nothing and can't be tested against guesses."""
        return C.hmac256(self.group_secret() or b"no group", mark.encode("utf-8")).hex()[:32]

    def _same_counts(self):
        """A computer sees when its clipboard changes; a phone doesn't, so there the same copy again counts for 2 minutes only."""
        return self.my_os not in ("ios", "android") or time.time() - self.latest["seen"] < SAME_SECONDS

    def _set_latest(self, meta, data, source=None, look=None, wrote=False):
        """This is the newest copy now. Lock held."""
        now = time.time()
        if look is None and meta.get("kind") == "image" and hasattr(self.clip, "look"):
            try:
                look = self.clip.look(data, meta.get("mime"))
            except Exception:
                look = None
        marks = set(copy_marks(meta, data))
        if self.latest:
            for m in self.latest["marks"] - marks:
                self._replaced[m] = now
            self._replaced = {m: t for m, t in self._replaced.items() if now - t < LOOSE_SECONDS}
        self.latest = {"meta": meta, "data": data, "at": now, "seen": now, "source": source, "marks": marks,
                       "loose": set(_echo_keys(meta, data)), "look": look, "wrote": now if wrote else 0}
        self._other_here = False
        self._also = set()
        self._und_in = None                     # whatever was coming here and broke off is behind this copy now
        if self._older_told[0] != meta.get("id"):
            self._older_told = (None, set())        # the older copy members were told about isn't the newest any more
        if meta.get("origin") != self.me["id"]:
            self._und = None                    # and so is a copy made here that didn't get everywhere
        self._ids[str(meta.get("id"))] = now
        if len(self._ids) > SEEN_MAX:
            del self._ids[min(self._ids, key=self._ids.get)]
        for m in marks:
            self._seen[m] = int(meta.get("ts", now_ms()))
        if len(self._seen) > SEEN_MAX * 3:
            for m, _ in sorted(self._seen.items(), key=lambda kv: kv[1])[:len(self._seen) - SEEN_MAX * 3]:
                del self._seen[m]

    def _same(self, lat, meta, data, look, loose, need_look=False):
        """Whether this content is the copy `lat`. Exact marks always count; the looser ones (a picture's size and
        look, files' names) only where another system may have changed the bytes. `need_look`: a picture of the same
        size counts only when both small grey versions are there and alike (a change made on this machine: it may be
        another picture of that size)."""
        if lat["marks"] & set(copy_marks(meta, data)):
            return True
        kind, was = meta.get("kind"), lat["meta"].get("kind")
        if not loose or not (kind == was or {kind, was} <= {"files", "offer"}):
            return False
        if meta.get("kind") == "image":
            if _image_key(meta) != _image_key(lat["meta"]) or not int(meta.get("width", 0) or 0):
                return False
            if look is None or lat.get("look") is None:
                return not need_look
            return looks_alike(look, lat["look"])
        return any(k.startswith("fname:") and k in lat["loose"] for k in _echo_keys(meta, data))

    def _is_newest(self, key):
        """Whether the copy with this number is still the newest one: under that number, or under a later one that the
        same copy took when it came again (so a write that waited is not lost). Lock held."""
        return self.applied == key or key in self._also

    def _twin(self, meta, data):
        """0.5.4: a picture from another machine that is the newest picture in other bytes, within 10 s of it: two
        machines were handed the same picture by another system (two Macs by Apple's clipboard) and both sent it.
        Counts only when the size is the same and both small grey versions are there and alike. Lock held."""
        lat = self.latest
        if not (meta.get("kind") == "image" == lat["meta"].get("kind") and lat["meta"].get("origin") != meta.get("origin")
                and time.time() - lat["at"] < LOOSE_SECONDS and lat.get("look") is not None
                and int(meta.get("width", 0) or 0) and _image_key(meta) == _image_key(lat["meta"]) and hasattr(self.clip, "look")):
            return False
        try:
            look = self.clip.look(data, meta.get("mime"))
        except Exception:
            return False
        return look is not None and looks_alike(look, lat["look"])

    def same_as_newest(self, meta, data, look=None):
        """For a shell that asks before sending (the phones): whether this is the group's newest copy already."""
        with self.lock:
            return bool(self.latest) and self._same(self.latest, meta, data, look, True)

    def _not_new(self, meta, data, look, source, auto, newest_only=False):
        """Why a clipboard change isn't a new copy, or None when it is one. newest_only: only the group's newest copy
        counts; an earlier one is taken for copied again (a phone's own clipboard when its app opens)."""
        now = time.time()
        again = None
        with self.lock:
            lat = self.latest
            if lat and now - lat["seen"] < SAME_SECONDS:
                mine = source == "this machine" and not auto
                if self._same(lat, meta, data, look, not mine or now - lat["wrote"] < LOOSE_SECONDS, need_look=source == "this machine"):
                    lat["seen"] = now
                    if lat["meta"]["origin"] == self.me["id"] and source == "this machine" and not auto:
                        ts = [t for t in self._again.get(lat["meta"]["id"], []) if now - t < SAME_SECONDS]
                        if len(ts) < AGAIN_MAX and now - max(ts + [lat["at"]]) >= AGAIN_GAP:
                            self._again = {lat["meta"]["id"]: ts + [now]}
                            lat["at"] = now
                            lat["meta"]["ts"] = now_ms()
                            again = dict(t="again", id=lat["meta"]["id"], ts=lat["meta"]["ts"])
                    why = "the newest copy again"
                else:
                    why = None
            else:
                why = None
            # another system's sync delivered a copy that was replaced a moment ago, late
            stale = STALE_SECONDS if source == "this machine" and not auto else LOOSE_SECONDS
            if why is None and not newest_only and any(now - self._replaced.get(m, 0) < stale for m in copy_marks(meta, data)):
                why = "an earlier copy coming round"
            if why is None and auto and not newest_only:
                for m in copy_marks(meta, data):
                    if now_ms() - self._seen.get(m, 0) < SEEN_SECONDS * 1000 or \
                            now - self._seen_remote.get(self._keyed(m), 0) < SEEN_SECONDS:
                        why = "an earlier copy coming round"
        if again:
            for m in self.members():
                path = self.route(m["id"])
                s = self.session_for(m["id"], path) if path else None
                if s:
                    self._send_quiet(s, again)
            if hasattr(self.clip, "again"):
                self.clip.again()
        return why

    def _breaker(self, now):
        """Copies made here by themselves, too many too fast: for a while they go out at most one a second, the
        newest one each time. Returns whether this one must wait."""
        note = None
        with self.lock:
            self._auto_sent = [t for t in self._auto_sent if now - t < BURST_SENT_SECS]
            if now >= self.paused_itself and len(self._auto_sent) >= BURST_SENT:
                self.paused_itself = now + BURST_PAUSE
                note = (f"ClipBridge slowed itself for {int(BURST_PAUSE)} s: the clipboard here changed "
                        f"{BURST_SENT + 1} times in {int(BURST_SENT_SECS)} seconds")
            wait = now < self.paused_itself and bool(self._auto_sent) and now - self._auto_sent[-1] < BURST_HOLD
            if not wait:
                self._auto_sent.append(now)
        if note:
            self._log(what="slowed", note=note)
            self.ui.state_changed()
        return wait

    def slowed_itself(self):
        """For the hover: whether the breaker is on now."""
        return time.time() < self.paused_itself

    def resume_itself(self):
        with self.lock:
            self.paused_itself, self._auto_sent = 0.0, []
        self.ui.state_changed()

    def _hold_offer(self, args):
        """A copy the breaker made wait: only the newest waiting one goes, after a moment."""
        with self.lock:
            first = self._offer_held is None
            self._offer_held = (args, self.applied)
        if not first:
            return

        def later():
            time.sleep(BURST_HOLD)
            with self.lock:
                a, self._offer_held = self._offer_held, None
                stale = a is not None and a[1] != self.applied
            if a and stale:                 # a newer copy came from another machine meanwhile: this one is older
                self._log(what="not sent", note="it waited, and a newer copy arrived meanwhile")
            elif a:
                self.local_change_started()
                self._offer(*a[0], held=True)
        threading.Thread(target=later, daemon=True).start()

    def _burst(self, key, meta, data):
        """Too many copies from one machine in a moment: they are held, and only the last one is written. Lock held."""
        now, o = time.time(), key[1]
        ts = [t for t in self._recv_times.get(o, []) if now - t < BURST_RECV_SECS] + [now]
        self._recv_times[o] = ts
        if len(ts) <= BURST_RECV:
            return False
        first = self._held is None
        self._held = (key, meta, data)
        if first:
            self._log(what="held", peer=o, note=f"more than {BURST_RECV} copies in {int(BURST_RECV_SECS)} s: only the last one is written")

            def later():
                time.sleep(BURST_HOLD)
                with self._write_lock:
                    with self.lock:
                        h, self._held = self._held, None
                        ok = h is not None and self._is_newest(h[0]) and self._local_pending == 0
                    if ok:
                        self._write(h[1], h[2])
            threading.Thread(target=later, daemon=True).start()
        return True

    def _mac_place(self):
        """This Mac's place among the Macs linked now, in a fixed order (by id): 0 speaks first."""
        macs = sorted([m["id"] for m in self.members() if self._os_of(m["id"]) == "mac" and self.route(m["id"])] + [self.me["id"]])
        return macs.index(self.me["id"])

    def apple_local(self, meta):
        """On an Apple device, whether a copy from the group goes on the clipboard for this device only, so Apple's own
        clipboard doesn't carry it on (section 9a). An iPhone or iPad: always. A Mac: when the copy was made on an Apple
        device (Apple has it already), when another Mac is the one that hands copies to Apple, or when that is switched
        off. One Mac, the first linked one in a fixed order, hands on copies from the other systems, so that an iPhone
        whose ClipBridge isn't open still gets them."""
        if self.my_os != "mac":
            return self.my_os == "ios"
        if self.store.get("apple_pass") is False or self._os_of(str(meta.get("origin"))) in ("mac", "ios"):
            return True
        return self._mac_place() != 0

    def clipboard_tagged(self, copy_id):
        """The watcher found ClipBridge's own tag on a clipboard change it didn't make (another system's sync carried
        it here): True when it is a copy this group already has, and then there is nothing more to do."""
        with self.lock:
            known = copy_id in self._ids
            if known and self.latest and self.latest["meta"].get("id") == copy_id:
                self.latest["seen"] = time.time()
        if known:
            self._finish_local()
            self._log(what="the same copy again, not sent", note="it carries this group's tag")
        return known

    # ---- December 2026 (section 9b): a copy older than 2 minutes, fetched by hand --------------------------------
    # Everything that happens by itself keeps its 2 minutes. A member that links later is only told that a copy exists
    # (kind, size, which machine, when), never its content; the person there can press Get, and only then is it sent.

    def _older_note(self, meta, get=True):
        note = {k: meta[k] for k in ("id", "ctr", "origin", "kind", "size", "ts", "chars", "words", "lines", "mime",
                                     "width", "height", "count") if k in meta}
        note.update(t="older", get=bool(get))
        return note

    def _tell_older(self, s, lat, fits=True):
        """This machine's own newest copy is too old to be sent by itself: say that it exists, if it is still on the
        clipboard here, under an hour old, and was made after that member joined."""
        meta = lat["meta"]
        age = now_ms() - int(meta.get("ts", 0))
        with self.lock:
            mine = meta.get("origin") == self.me["id"] and not self._other_here
            since = self._member_since.get(s.peer_id, 0)
        if not mine or age >= OLDER_MAX * 1000 or int(meta.get("ts", 0)) <= since:
            return
        get = fits and meta.get("kind") in OLDER_KINDS
        self._send_quiet(s, self._older_note(meta, get=get))
        if get:
            with self.lock:
                if self._older_told[0] != meta["id"]:
                    self._older_told = (meta["id"], set())
                self._older_told[1].add(s.peer_id)
            self._log(what="older copy", peer=s.peer_id, src=s.kind, size=int(meta.get("size", 0)), kind=meta.get("kind"),
                      note="told that it can be fetched")

    def _older_gone(self):
        """The clipboard here moved on to something that isn't shared: the members told about the older copy are told
        it can't be fetched any more. Called without the lock."""
        with self.lock:
            cid, who = self._older_told
            self._older_told = (None, set())
        for mid in who:
            path = self.route(mid)
            ses = self.session_for(mid, path) if path else None
            if ses is not None:
                self._send_quiet(ses, {"t": "older", "id": cid, "gone": True})

    def _got_older(self, s, m):
        cid = str(m.get("id", ""))
        if m.get("gone") is True:
            with self.lock:
                had = self._older.get(s.peer_id)
                if had and had["id"] == cid:
                    del self._older[s.peer_id]
                self._asked.pop(cid, None)
            return self.ui.state_changed()
        try:
            ctr, ts, size = int(m.get("ctr", 0)), int(m.get("ts", 0)), int(m.get("size", 0))
        except (TypeError, ValueError):
            return
        with self.lock:
            self._bump_ctr(ctr)                     # its number counts even when the copy never comes
            ok = (m.get("get") is True and len(cid) == 16 and m.get("origin") == s.peer_id and m.get("kind") in OLDER_KINDS
                  and 0 <= now_ms() - ts < OLDER_MAX * 1000 and 0 < size <= LIMIT_NETWORK_MAX
                  and not (self.latest and self.latest["meta"].get("id") == cid))
            if not ok:                              # a newer copy there that can't be fetched: the one before it is gone
                self._older.pop(s.peer_id, None)
            if ok:
                note = {k: m[k] for k in ("id", "ctr", "origin", "kind", "size", "ts", "chars", "words", "lines", "mime",
                                          "width", "height", "count") if k in m}
                self._older[s.peer_id] = note
        if ok:
            self._log(what="older copy", peer=s.peer_id, src=s.kind, size=size, kind=m.get("kind"), note="can be fetched with Get")
        self.ui.state_changed()

    def older_offer(self):
        """For the shells: None, or the newest older copy another machine still holds and this one can fetch:
        {"id", "from" (member id), "name", "kind", "size", "ts" (ms), "age" (seconds)}. Not while this machine has a
        copy made after it, and only while that machine is linked."""
        with self.lock:
            lat_ts = int(self.latest["meta"].get("ts", 0)) if self.latest else 0
            offers = [(mid, o) for mid, o in self._older.items()
                      if int(o["ts"]) > lat_ts and now_ms() - int(o["ts"]) < OLDER_MAX * 1000 and mid in self.sessions]
            if not offers:
                return None
            mid, o = max(offers, key=lambda x: int(x[1]["ts"]))
        return dict(o, **{"from": mid, "name": self.name_of(mid), "age": max(0.0, (now_ms() - int(o["ts"])) / 1000.0)})

    def get_older(self):
        """Get was pressed: ask the machine that holds the older copy for it. Returns what to tell the person."""
        o = self.older_offer()
        if not o:
            return "That copy is no longer there."
        path = self.route(o["from"])
        ses = self.session_for(o["from"], path) if path else None
        if ses is None:
            return f"{o['name']} isn't connected now."
        with self.lock:
            self._asked[o["id"]] = o["from"]
        self._log(what="get", peer=o["from"], src=ses.kind, size=int(o["size"]), kind=o["kind"], note="asked for an older copy")
        self._send_quiet(ses, {"t": "get", "id": o["id"]})
        return f"Getting it from {o['name']}\u2026"

    def _serve_get(self, s, m):
        """A member's person pressed Get for this machine's older copy: send it, if it is still the newest copy here,
        still on the clipboard and under an hour old. Otherwise say it has gone."""
        cid = str(m.get("id", ""))
        with self.lock:
            lat = self.latest
            ok = (lat is not None and lat["meta"].get("id") == cid and lat["meta"].get("origin") == self.me["id"]
                  and not self._other_here and now_ms() - int(lat["meta"].get("ts", 0)) < OLDER_MAX * 1000
                  and lat["meta"].get("kind") in OLDER_KINDS and not self.store.get("paused") and self.store.get("enabled"))
        pm, pd = self._for_path(lat["meta"], lat["data"], s.kind) if ok else (None, b"")
        if pm is None or len(pd) > self._limit_for(s.peer_id, s.kind):
            self._log(what="get refused", peer=s.peer_id, src=s.kind, note="that copy is no longer here" if not ok else "too big for this link")
            return self._send_quiet(s, {"t": "older", "id": cid, "gone": True})
        self._log(what="get", peer=s.peer_id, src=s.kind, size=len(pd), kind=pm.get("kind"), note="sending an older copy that was asked for")
        try:
            s.send_json(dict(pm, t="start", asked=True))
            step, tid = CHUNK.get(s.kind, 2048), bytes.fromhex(pm["id"])
            for i in range(0, len(pd), step):
                s.send_chunk(tid, pd[i:i + step])
            s.send_json({"t": "end", "id": pm["id"]})
        except Exception:
            pass

    def _apply_asked(self, meta, data, path, peer, tr=None):
        """A copy the person here asked for with Get: it goes on the clipboard whatever its age and place in the order
        (they chose it). It becomes this machine's newest copy; the order's number only ever goes up."""
        meta = {k: v for k, v in meta.items() if k != "asked"}
        key = (int(meta["ctr"]), str(meta["origin"]))
        sha = meta["sha256"]
        with self.lock:
            self._asked.pop(meta["id"], None)
            self._older.pop(peer, None)
            if self._beats_applied(meta):
                self.applied = key
            self._bump_ctr(key[0])
            self._set_latest(meta, data, wrote=True)
            for k in _echo_keys(meta, data) + [sha]:
                self._wrote[k] = time.time()
                self._applied_from[k] = (str(meta["origin"]), time.time())
            pending = self._local_pending > 0
        if not self.watch_only and not pending:
            with self._write_lock:
                self._write(meta, data)
        self._set_last_copy(meta, "received", [peer], [path], tr)
        dur = (tr.finished - tr.started) if tr and tr.finished else 0
        self._log(what="applied", src=path, peer=peer, size=len(data), sha=sha[:12], ctr=key[0], secs=round(dur, 3),
                  kind=meta.get("kind"), note="an older copy, fetched with Get")
        return "applied"

    def _have_it(self, s, m):
        """A copy is announced whose bytes are this machine's newest copy already: it says so, and the body isn't sent."""
        with self.lock:
            lat = self.latest
            if not (lat and not self._other_here and self._same_counts() and lat["meta"].get("sha256") == m.get("sha256") and self._beats_applied(m)
                    and abs(now_ms() - int(m.get("ts", 0))) <= self.keep_seconds() * 1000):
                return False
            self._also.add(self.applied)
            self.applied = (int(m["ctr"]), str(m["origin"]))
            self._bump_ctr(self.applied[0])
            lat["meta"], lat["at"], lat["seen"] = {k: v for k, v in m.items() if k != "t"}, time.time(), time.time()
        self._send_quiet(s, {"t": "ack", "id": m["id"], "what": "dropped as repeat", "ctr": self.applied[0]})
        self._send_quiet(s, {"t": "cancel", "id": m["id"]})
        self._log(what="dropped as repeat", src=s.kind, peer=s.peer_id, size=int(m.get("size", 0)), sha=str(m.get("sha256"))[:12],
                  ctr=int(m["ctr"]), kind=m.get("kind"), note="have it: not sent again")
        if hasattr(self.clip, "again"):
            self.clip.again()
        return True

    def _got_again(self, s, m):
        """The machine that made the newest copy copied the same thing again: its 2 minutes start afresh here."""
        with self.lock:
            lat = self.latest
            if not lat or lat["meta"].get("id") != m.get("id") or lat["meta"].get("origin") != s.peer_id:
                return
            lat["meta"]["ts"], lat["at"], lat["seen"] = now_ms(), time.time(), time.time()
        self._log(what="again", peer=s.peer_id, note="the same copy was made again: its time starts afresh")
        if hasattr(self.clip, "again"):
            self.clip.again()

    def _send_seen(self, s):
        """The marks of the last copies, for a member that was away: only copies made since it joined."""
        with self.lock:
            since = self._member_since.get(s.peer_id, 0)
            marks = [self._keyed(k) for k, ts in self._seen.items() if ts > since and now_ms() - ts < SEEN_SECONDS * 1000]
        if marks:
            s.send_json({"t": "seen", "marks": marks[:SEEN_MAX * 3]})

    def _got_seen(self, s, m):
        now = time.time()
        with self.lock:
            for k in (m.get("marks") or [])[:SEEN_MAX * 3]:
                if isinstance(k, str) and len(k) <= 64:
                    self._seen_remote[k] = now
            if len(self._seen_remote) > 1000:
                for k, _ in sorted(self._seen_remote.items(), key=lambda kv: kv[1])[:500]:
                    del self._seen_remote[k]

    def _bump_ctr(self, seen):
        g = self.group
        if g and seen > g.get("ctr", 0):
            g["ctr"] = seen
            self.store.set("group", g)

    def clipboard_changed(self, text, secret=False, source="this machine", counter=None, **how):
        """Called by the shell's clipboard watcher for every text change it sees. `how`: look, force, auto (see _offer)."""
        if text is None:
            self._other_here = True         # something is on the clipboard here that ClipBridge doesn't carry
            self._older_gone()
            return self._finish_local()
        self._offer("text", text.encode("utf-8"), C.text_summary(text), secret, source, counter, **how,
                    content=text if self.show_content and not secret else None)

    def clipboard_image(self, data, mime, width, height, source="this machine", counter=None, **how):
        """Called by the shell's clipboard watcher for a change that holds a picture and no text. December 2026: a
        picture over PICTURE_PUSH goes as a file instead, sent when pasted (clipboard_pictures)."""
        if mime not in IMAGE_MIMES or not data:
            self._finish_local()
            return self._log(what="seen", src=source, note=f"picture in a format not sent ({mime})")
        if len(data) > PICTURE_PUSH:
            return self.clipboard_pictures([(data, mime)], source, counter)
        self._offer("image", data, {"mime": mime, "width": int(width), "height": int(height)}, False, source, counter, **how)

    def copied_dir(self):
        """Where pictures copied here are kept as files while they are offered: beside the store, one folder per copy."""
        return self._side_path(".copied")

    def clean_copied(self, older_than=86400):
        """Removes the files of pictures copied here longer ago than `older_than` seconds (offers last 15 minutes
        after their last progress; a day leaves room for a fetch that keeps going)."""
        root = self.copied_dir()
        try:
            names = os.listdir(root)
        except OSError:
            return
        for n in names:
            p = os.path.join(root, n)
            try:
                if time.time() - os.path.getmtime(p) > older_than:
                    shutil.rmtree(p, ignore_errors=True)
            except OSError:
                pass

    def clipboard_pictures(self, pics, source="this machine", counter=None):
        """December 2026: one big picture, or several pictures copied together ([(data, mime)]), go as files: written
        here as "Picture.png" (or "Picture 1.png", "Picture 2.jpg", ...) and copied like files on disk, so they are sent
        at once when small and when pasted otherwise (PROTOCOL.md sections 9 and 11; nothing new on the wire)."""
        pics = [(d, m) for d, m in pics if d and m in IMAGE_MIMES]
        if not pics:
            self._finish_local()
            return self._log(what="seen", src=source, note="no picture in a format that is sent", clip_counter=counter)
        self.clean_copied()
        folder = os.path.join(self.copied_dir(), time.strftime("%Y%m%d-%H%M%S") + "-" + os.urandom(3).hex())
        paths = []
        try:
            os.makedirs(folder, exist_ok=True)
            for i, (d, m) in enumerate(pics):
                name = ("Picture" if len(pics) == 1 else f"Picture {i + 1}") + "." + PICTURE_EXT[m]
                p = os.path.join(folder, name)
                with open(p, "wb") as f:
                    f.write(d)
                paths.append(p)
        except OSError as x:
            self._finish_local()
            return self._log(what="seen", src=source, clip_counter=counter, note=f"the picture could not be kept to send: {x}")
        self._log(what="note", src=source, note=f"{len(paths)} picture{'s' if len(paths) > 1 else ''} sent as files"
                  + ("" if len(pics) > 1 else f": over {human(PICTURE_PUSH)}"))
        self.clipboard_paths(paths, source, counter)

    def plain_only(self):
        return bool(self.store.get("plain_only"))

    def unlimited_files(self):
        """0.4.20: files sent when pasted, with no limit on their size or number."""
        return bool(self.store.get("unlimited_files"))

    def paste_notice(self):
        """0.4.18: "every" (the default), "slow" (only a transfer still running after 1 s) or "off"."""
        v = self.store.get("paste_notice")
        return v if v in ("every", "slow", "off") else "every"

    def clipboard_rich(self, text, html=None, rtf=None, secret=False, source="this machine", counter=None, **how):
        """0.4.15: a text copy that also has formatting (HTML and/or RTF, as bytes). Formatting that is too big,
        or switched off, is left out and the copy goes as plain text."""
        if text is None:
            return self._finish_local()
        extra = len(html or b"") + len(rtf or b"")
        if secret or extra == 0 or extra > RICH_MAX or self.plain_only():
            return self.clipboard_changed(text, secret, source, counter, **how)
        summary = dict(C.text_summary(text), tsha=hashlib.sha256(text.encode("utf-8")).hexdigest())
        self._offer("rich", pack_rich(text, html, rtf), summary, False, source, counter,
                    content=text if self.show_content else None, **how)

    @staticmethod
    def walk_paths(paths):
        """Copied files and folders as ([(relative name, path on disk, size, mtime_ms)], [folders], note).
        Links, .DS_Store and anything unreadable are left out."""
        files, dirs, tops, skipped = [], [], set(), 0

        def add_file(rel, p):
            nonlocal skipped
            try:
                st = os.stat(p)
                files.append((rel, p, st.st_size, int(st.st_mtime * 1000)))
            except OSError:
                skipped += 1
        for p in paths:
            p = os.path.abspath(p)
            top = os.path.basename(p.rstrip("/\\")) or "file"
            if top.lower() in tops or os.path.islink(p):
                skipped += 1
                continue
            tops.add(top.lower())
            if os.path.isdir(p):
                dirs.append(top)
                for root, ds, fs in os.walk(p, followlinks=False):
                    rel = top if root == p else top + "/" + os.path.relpath(root, p).replace(os.sep, "/")
                    for d in sorted(ds):
                        if os.path.islink(os.path.join(root, d)):
                            skipped += 1
                        else:
                            dirs.append(rel + "/" + d)
                    ds[:] = sorted(d for d in ds if not os.path.islink(os.path.join(root, d)))
                    for f in sorted(fs):
                        fp = os.path.join(root, f)
                        if f == ".DS_Store":
                            continue
                        if os.path.islink(fp) or not os.path.isfile(fp):
                            skipped += 1
                        else:
                            add_file(rel + "/" + f, fp)
            elif os.path.isfile(p):
                add_file(top, p)
            else:
                skipped += 1
        note = f"{skipped} {'item' if skipped == 1 else 'items'} left out (links or unreadable)" if skipped else None
        return files, dirs, note

    def clipboard_paths(self, paths, source="this machine", counter=None, eager_max=EAGER_FILES, **how):
        """0.4.15: called by the shell's clipboard watcher for a copy of files and folders on disk. A small copy is
        sent at once; a bigger one is offered, and sent to a machine when it is pasted there."""
        files, dirs, note = self.walk_paths(paths)
        total = sum(f[2] for f in files)
        if not files and not dirs:
            self._finish_local()
            return self._log(what="seen", src=source, note=note or "no files to send", clip_counter=counter)
        if total <= min(eager_max, self.network_limit()) and len(files) <= EAGER_FILE_COUNT:
            loaded = []
            for rel, p, size, mtime in files:
                try:
                    with open(p, "rb") as f:
                        loaded.append((rel, f.read(), mtime))
                except OSError:
                    pass
            if note:
                self._log(what="note", src=source, note=note)
            return self._offer("files", pack_files(loaded, dirs), {"count": len(loaded), "lines": len(loaded)},
                               False, source, counter, **how)
        if not self.unlimited_files() and (total > OFFER_MAX or len(files) > OFFER_FILE_COUNT):
            self._finish_local()
            return self._log(what="seen", src=source, size=total, files=len(files), clip_counter=counter,
                             note=f"too much to copy: {len(files)} files, {human(total)}")
        if note:
            self._log(what="note", src=source, note=note)
        man = make_manifest([(rel, size, mtime) for rel, _, size, mtime in files], dirs)
        entries = [(rel, p, size) for rel, p, size, _ in files]

        def keep(meta):
            self._offers[meta["id"]] = {"entries": [list(e) + [m] for e, m in zip(entries, [f[3] for f in files])],
                                        "at": time.time(), "last": 0.0, "total": total}
            self._prune_offers()
        self._offer("offer", man, {"count": len(files), "lines": len(files), "total": total}, False, source, counter,
                    after=keep, **how)

    def clipboard_files(self, files, source="this machine", counter=None, note=None, **how):
        """0.4.14: called by the shell's clipboard watcher for a copy of files: [(name, data, mtime_ms)]."""
        total = sum(len(d) for _, d, _ in files)
        if not files or total > self.network_limit():
            self._finish_local()
            return self._log(what="seen", src=source, size=total, files=len(files), note=note or (
                "no files to send" if not files else f"files too big: {human(total)}, more than the largest copy on the network"))
        if note:
            self._log(what="note", src=source, note=note)
        self._offer("files", pack_files(files), {"count": len(files), "lines": len(files)}, False, source, counter, **how)

    def _offer(self, kind, data, summary, secret, source, counter, content=None, after=None, look=None, force=False,
               auto=False, held=False):
        """`look`: a picture's small grey version, when the shell can make one. `force`: a person pressed a button to
        send this, so it goes even when it is the newest copy again. `auto`: a phone found it on its clipboard."""
        self.nudge("a copy")
        sha = hashlib.sha256(data).hexdigest()
        base = dict(src=source, kind=kind, size=len(data), sha=sha[:12], clip_counter=counter, content=content)
        if kind in ("files", "offer"):
            base["files"] = summary.get("count")
        now = time.time()
        ikey = _image_key(dict(summary, kind=kind)) if kind == "image" else None
        tkey = _text_key(dict(summary, kind=kind, sha256=sha))
        with self.lock:
            for h in [h for h, t in self._wrote.items() if now - t > self.keep_seconds()]:
                del self._wrote[h]
            wrote = self._wrote.get(sha)
            # A picture can come back re-encoded (Apple's or Windows' own clipboard sync), so the same size in
            # pixels counts as an echo when it arrives from another device.
            if wrote is None and ikey and source != "this machine":
                wrote = self._wrote.get(ikey)
            if wrote is None and tkey:              # the same text with or without its formatting
                wrote = self._wrote.get(tkey)
        if wrote is not None and (now - wrote < 1.5 or source != "this machine"):
            self._finish_local()
            if source == "apple remote":
                self._apple_brought([sha] + _echo_keys(dict(summary, kind=kind, sha256=sha), data))
            return self._log(what="dropped as echo", **base)
        if secret:
            self._other_here = True
            self._older_gone()
            self._finish_local()
            return self._log(what="skipped as secret", **dict(base, sha=None))
        if not data or self.watch_only or not self.group or self.store.get("paused") or not self.store.get("enabled"):
            self._other_here = bool(data)
            self._finish_local()
            return self._log(what="seen", **base) if data else None
        meta0 = dict(summary, kind=kind, sha256=sha)
        if look is None and kind == "image" and hasattr(self.clip, "look"):
            try:
                look = self.clip.look(data, summary.get("mime"))
            except Exception:
                look = None
        if not force:
            why = self._not_new(meta0, data, look, source, auto)
            if why is None and source == "apple remote":
                # Apple's clipboard brought this to every Mac at once: the first in a fixed order passes it on, the
                # others wait their turn and stand down when it arrives from that one.
                place = self._mac_place()
                if place > 0:
                    time.sleep(place * SPEAK_STEP)
                    why = self._not_new(meta0, data, look, source, auto)
            if why:
                self._finish_local()
                return self._log(what="the same copy again, not sent", note=why, **base)
            if not held and self._breaker(now):
                self._finish_local()
                self._hold_offer((kind, data, summary, secret, source, counter, content, after, look, force, auto))
                return self._log(what="held", note="the clipboard here keeps changing: the newest copy goes in a moment", **base)
        with self.lock:
            # A new copy made here: newer than anything applied so far, so a waiting incoming write is dropped.
            self._local_pending = max(0, self._local_pending - 1)
            self._deferred = None
            self._offer_held = None         # anything the breaker made wait is older than this
            g = self.group
            ctr = max(g.get("ctr", 0), self.applied[0]) + 1
            g["ctr"] = ctr
            self.store.set("group", g)
            meta = dict(summary, id=os.urandom(8).hex(), ctr=ctr, origin=self.me["id"], kind=kind,
                        size=len(data), sha256=sha, ts=now_ms())
            self.applied = (ctr, self.me["id"])
            self._set_latest(meta, data, source=source, look=look)
            for k in _echo_keys(meta, data):
                self._wrote[k] = now
            if after:
                after(meta)
            prev = self._out_current
            if prev and prev.state == "active":
                prev.cancelled = True
        self._send_copy(meta, data, base)

    def _limit_for(self, mid, path):
        if path == "network":
            return self.network_limit()
        return LIMIT_BLUETOOTH

    def _for_path(self, meta, data, path):
        """What to send for this copy on this kind of connection: (meta, data), or (None, None) when it can't go.
        Formatted text that is big goes as its plain text over Bluetooth; an offer of files needs the network."""
        kind = meta.get("kind")
        if path == "network":
            return meta, data
        if kind == "offer":
            return None, None
        if kind == "rich" and len(data) > RICH_BLUETOOTH:
            u = unpack_rich(data)
            if not u:
                return None, None
            plain = u["text"].encode("utf-8")
            m = {k: v for k, v in meta.items() if k != "tsha"}
            m.update(kind="text", size=len(plain), sha256=hashlib.sha256(plain).hexdigest())
            meta, data = m, plain
        if len(data) > (LIMIT_BLUETOOTH_FILES if kind == "files" else LIMIT_BLUETOOTH):
            return None, None
        return meta, data

    def _send_copy(self, meta, data, base):
        tr = Transfer(meta["id"], "send", meta)
        plan = []
        self._und = {"id": meta["id"], "at": time.time(), "kind": meta.get("kind"), "size": meta.get("size", 0),
                     "to": {}, "seen": False}
        expected = self._apple_plan(meta)       # Macs that Apple's clipboard should reach: mid -> the Mac it comes from
        for mid, via in expected.items():
            self._send_expect(mid, via, meta, data)
        for m in self.members():
            path = self.route(m["id"])
            if path is None and m["id"] not in expected and time.time() - self._unlinked.get(m["id"], 0) < CATCH_UP:
                self._und_add(meta["id"], m["id"], "gone")       # it was here a moment ago: the person counts on it
            if path is None or m["id"] in expected:
                continue
            pm, pd = self._for_path(meta, data, path)
            if pm is None or (path == "network" and len(data) > self._limit_for(m["id"], path)):
                self._log(what=f"too big for {path}", peer=m["id"], **{k: base[k] for k in ("src", "size", "sha")})
                self._und_add(meta["id"], m["id"], "over the limit" if path == "network" else
                              "needs the network" if meta.get("kind") == "offer" else "too big for bluetooth")
                ses = self.session_for(m["id"], path)
                if ses is not None:                 # it still learns the copy's number, so its next copy isn't taken for old
                    self._send_quiet(ses, self._older_note(meta, get=False))
                continue
            tr.peers[m["id"]] = {"path": path, "done": 0, "state": "active", "size": len(pd)}
            plan.append((m, path, pm, pd))
        if expected:
            threading.Thread(target=self._await_apple, args=(meta, data, base, expected, tr), daemon=True).start()
        if not plan:
            if not expected:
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
        for m, path, pm, pd in plan:
            s = self.session_for(m["id"], path)
            th = threading.Thread(target=self._send_to_session, args=(s, pm, pd, tr), daemon=True)
            th.start()
            threads.append(th)

        def finish():
            for th in threads:
                th.join()
            tr.finished = time.time()
            states = {p["state"] for p in tr.peers.values()}
            tr.state = "cancelled" if tr.cancelled else ("done" if states & {"done", "have"} else "failed")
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
        if not s.claim_copy(meta["id"]):
            # already going on this connection (a catch-up got there first): the copy arrives once, from that send
            if peer:
                peer["done"], peer["state"] = len(data), "done"
            return
        t0 = time.time()
        try:
            s.send_json(dict(meta, t="start"))
            step = CHUNK.get(s.kind, 2048)
            tid = bytes.fromhex(meta["id"])
            for i in range(0, len(data), step):
                if peer and peer["state"] == "have":
                    self._und_done(meta["id"], s.peer_id)
                    return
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
            if peer and peer["state"] != "have":
                peer["done"], peer["state"] = len(data), "done"
            self._und_done(meta["id"], s.peer_id)
            dt = time.time() - t0
            if s.kind == "bluetooth" and len(data) >= 8192 and dt > 0:
                old = self.ble_rate.get(s.peer_id)
                r = len(data) / dt
                self.ble_rate[s.peer_id] = r if old is None else 0.5 * old + 0.5 * r
        except Exception:
            if peer:
                peer["state"] = "failed"
            self._und_add(meta["id"], s.peer_id, "failed")

    # ---- December 2026: saying when a copy didn't go across ---------------------------------------------------------
    # One fact for the shells, so that a paste of old content on another machine never comes as a surprise: the last
    # copy made here didn't reach a member the person counts on, or a copy that was coming here broke off. Nothing
    # of this goes between machines. The same rules in all four cores:
    #   too big for bluetooth / needs the network / over the limit: this core didn't send it on that link. At once.
    #   failed: the transfer broke.          gone: no link now, but one in the 2 minutes before the copy.
    #     Both can come right by themselves (the link returns and the copy catches up), so they count only after
    #     5 seconds, and stop counting when the copy does arrive.
    #   A member not linked for longer, a secret copy, a cancelled one and the same copy again never count.
    #   It ends with the next copy made here or arriving, when the shell says the person has looked, or 2 minutes
    #   after the copy.
    def _und_add(self, cid, mid, why):
        with self.lock:
            u = self._und
            if not u or u["id"] != cid or mid == self.me["id"]:
                return
            old = u["to"].get(mid)
            if old and old["why"] == why:
                return
            u["to"][mid] = {"why": why, "at": time.time()}
            u["seen"] = False
        self._log(what="didn't go across", peer=mid, note=why)
        self._und_tell(why in NOT_DELIVERED_HEALS)

    def _und_done(self, cid, mid):
        with self.lock:
            u = self._und
            gone = bool(u and u["id"] == cid and u["to"].pop(mid, None))
        if gone:
            self.ui.state_changed()

    def _und_broke(self, meta, mid):
        with self.lock:
            self._und_in = {"id": meta.get("id"), "at": time.time(), "from": mid, "kind": meta.get("kind"),
                            "size": int(meta.get("size", 0) or 0), "seen": False}
        self._und_tell(True)

    def _und_tell(self, later):
        """The shells draw from state_changed: now, or when the 5 seconds are up."""
        if later:
            t = threading.Timer(NOT_DELIVERED_GRACE + 0.05, self.ui.state_changed)
            t.daemon = True
            t.start()
        else:
            self.ui.state_changed()

    def not_delivered(self):
        """For the shells (the "!" in place of the paperclip, and the hover's first line): None, or
        {"direction": "out", "id", "kind", "size", "at", "peers": [{"id", "name", "why"}]} for the last copy made
        here, or the same with "direction": "in" and the one machine a copy was coming from, why "broke off"."""
        now = time.time()
        with self.lock:
            u, i = self._und, self._und_in
            g = self.group
            if u and not u["seen"] and now - u["at"] < CATCH_UP and g:
                peers = [{"id": mid, "name": self.name_of(mid), "why": e["why"]} for mid, e in u["to"].items()
                         if mid in g["members"] and (e["why"] not in NOT_DELIVERED_HEALS or now - e["at"] >= NOT_DELIVERED_GRACE)]
                if peers:
                    return {"direction": "out", "id": u["id"], "kind": u["kind"], "size": u["size"], "at": u["at"], "peers": peers}
            if i and not i["seen"] and NOT_DELIVERED_GRACE <= now - i["at"] < CATCH_UP:
                return {"direction": "in", "id": i["id"], "kind": i["kind"], "size": i["size"], "at": i["at"],
                        "peers": [{"id": i["from"], "name": self.name_of(i["from"]), "why": "broke off"}]}
        return None

    def not_delivered_seen(self):
        """The person has looked (the hover opened): the "!" goes, until there is something new to say."""
        with self.lock:
            for x in (self._und, self._und_in):
                if x:
                    x["seen"] = True
        self.ui.state_changed()

    # ---- 0.4.16: Macs that share Apple's clipboard get one copy between them ------------------------------------
    def _pair_key(self, a, b):
        return "|".join(sorted((a, b)))

    def _merge_pairs(self, pairs):
        with self.lock:
            for k, v in pairs.items():
                if not isinstance(v, dict) or k.count("|") != 1:
                    continue
                cur = self.apple_pairs.get(k)
                if cur is None or float(v.get("at", 0)) > float(cur.get("at", 0)):
                    nv = {"seen": float(v.get("seen", 0)), "delay": float(v.get("delay", 2.0)),
                          "misses": int(v.get("misses", 0)), "at": float(v.get("at", 0))}
                    if cur:
                        nv["seen"] = max(nv["seen"], cur["seen"])
                    self.apple_pairs[k] = nv

    def _pair_event(self, a, b, delay=None, miss=False):
        """Records that Apple's clipboard linked two Macs (or missed one), and tells every member."""
        k, now = self._pair_key(a, b), time.time()
        with self.lock:
            p = dict(self.apple_pairs.get(k) or {"seen": 0.0, "delay": 2.0, "misses": 0})
            if miss:
                p["misses"] = p.get("misses", 0) + 1
            else:
                p["seen"], p["misses"] = now, 0
                if delay is not None:
                    p["delay"] = 0.5 * p.get("delay", 2.0) + 0.5 * max(0.0, min(delay, 30.0))
            p["at"] = now
            self.apple_pairs[k] = p
            ss = [x for v in self.sessions.values() for x in v[:1]]
        for x in ss:
            self._send_quiet(x, {"t": "apple_pairs", "pairs": {k: p}})

    def _pair_seen(self, a, b, delay):
        if a != b:
            new = self._pair_key(a, b) not in self.apple_pairs
            self._pair_event(a, b, delay)
            if new:
                self._log(what="apple sync", peer=a, note=f"{self.name_of(a)} and {self.name_of(b)} share Apple's clipboard")

    def _pair_active(self, k):
        p = self.apple_pairs.get(k)
        return bool(p) and time.time() - p["seen"] <= APPLE_FRESH and p["misses"] < 2

    def apple_linked(self, mid=None):
        """Members Apple's clipboard links with this machine (or with `mid`) now."""
        mid = mid or self.me["id"]
        out = []
        with self.lock:
            for k in self.apple_pairs:
                a, b = k.split("|")
                if mid in (a, b) and self._pair_active(k):
                    out.append(b if a == mid else a)
        return out

    def _apple_plan(self, meta):
        """Which Macs get this copy from Apple's clipboard instead: {mid: the Mac it comes from}. Macs that Apple has
        been seen linking lately form a set; one Mac in each set gets the copy (this machine when it is one of them,
        else the one with the best connection) and the rest get a short note to expect it."""
        if meta.get("kind") not in APPLE_KINDS or not self.apple_shares:
            return {}
        me = self.me["id"]
        macs = [m["id"] for m in self.members() if self._os_of(m["id"]) == "mac" and self.route(m["id"])]
        if MY_OS == "mac":
            macs.append(me)
        parent = {x: x for x in macs}

        def find(x):
            while parent[x] != x:
                parent[x] = parent[parent[x]]
                x = parent[x]
            return x
        with self.lock:
            for k in list(self.apple_pairs):
                a, b = k.split("|")
                if a in parent and b in parent and self._pair_active(k):
                    parent[find(a)] = find(b)
        sets = {}
        for x in macs:
            sets.setdefault(find(x), []).append(x)
        out = {}
        for group in sets.values():
            if len(group) < 2:
                continue
            if me in group:
                relay = me
            else:
                def rank(x):
                    path = self.route(x)
                    s = self.session_for(x, path) if path else None
                    return (ROUTE_ORDER.get(path, 9), getattr(s, "rtt_ms", None) or 999)
                relay = min(group, key=rank)
            for x in group:
                if x not in (relay, me):
                    out[x] = relay
        return out

    def _send_expect(self, mid, via, meta, data):
        path = self.route(mid)
        s = self.session_for(mid, path) if path else None
        if s:
            keys = sorted(set([meta["sha256"]] + _echo_keys(meta, data)))
            self._send_quiet(s, {"t": "expect", "id": meta["id"], "ctr": meta["ctr"], "origin": meta["origin"],
                                 "kind": meta.get("kind"), "keys": keys, "via": via})

    def _got_expect(self, s, m):
        """A member says Apple's clipboard should bring this copy here: its marks are kept, so when it arrives it is
        recognised (not sent on as a new copy) and reported."""
        keys = [str(k) for k in (m.get("keys") or [])][:16]
        now = time.time()
        with self.lock:
            self._expects = {k: v for k, v in self._expects.items() if now - v["at"] < 60}
            self._expects[str(m.get("id"))] = {"keys": keys, "from": s.peer_id, "via": str(m.get("via")), "at": now,
                                               "ctr": int(m.get("ctr", 0) or 0), "origin": str(m.get("origin"))}
            for k in keys:
                self._wrote[k] = now

    def _apple_brought(self, keys):
        """Apple's clipboard brought a copy here that ClipBridge knows: report it, and learn which Macs Apple links."""
        now = time.time()
        with self.lock:
            hit = next(((i, e) for i, e in self._expects.items() if set(keys) & set(e["keys"])), None)
            if hit:
                del self._expects[hit[0]]
                key = (hit[1]["ctr"], hit[1]["origin"])
                if key > self.applied:
                    self.applied = key
                    self._bump_ctr(key[0])
            src = next((self._applied_from[k] for k in keys if k in self._applied_from), None)
        if hit:
            i, e = hit
            for x in self.sessions.get(e["from"], [])[:1]:
                self._send_quiet(x, {"t": "expect_ok", "id": i})
            self._pair_seen(e["via"], self.me["id"], now - e["at"])
            self._log(what="delivered by Apple", peer=e["via"], note=f"from {self.name_of(e['via'])}")
        elif src and now - src[1] < 30:
            # Which Mac did Apple bring it from? The one it was copied on, if that is a Mac; else, when this group has
            # only one other Mac, that one. (With more, copies made on a Mac teach it.)
            others = [m["id"] for m in self.members() if self._os_of(m["id"]) == "mac"]
            via = src[0] if self._os_of(src[0]) == "mac" else (others[0] if len(others) == 1 else None)
            if via and via != self.me["id"]:
                self._pair_seen(via, self.me["id"], now - src[1])

    def _await_apple(self, meta, data, base, expected, tr):
        """Waits for each Mac to say Apple's clipboard brought the copy; any that hasn't gets it directly."""
        cid, t0 = meta["id"], time.time()
        relays = set(expected.values())
        while any(v != self.me["id"] and tr.peers.get(v, {}).get("state") == "active" for v in relays) \
                and time.time() - t0 < 60:
            time.sleep(0.1)
        start = time.time()
        waits = {}
        for mid, via in expected.items():
            p = self.apple_pairs.get(self._pair_key(mid, via)) or {}
            relay_ok = via == self.me["id"] or tr.peers.get(via, {}).get("state") == "done"
            waits[mid] = (min(8.0, max(2.0, 2 * p.get("delay", 2.0) + 0.5))) if relay_ok else 0.0
        pending = dict(expected)
        while pending:
            with self.lock:
                got = self._apple_ok.get(cid, set())
            for mid in [x for x in pending if x in got]:
                del pending[mid]
                self._log(what="sent", peer=mid, note=f"delivered by Apple from {self.name_of(expected[mid])}", **base)
            late = [x for x in pending if time.time() - start >= waits[x]]
            for mid in late:
                via = pending.pop(mid)
                if via != self.me["id"] and tr.peers.get(via, {}).get("state") != "done":
                    why = f"{self.name_of(via)} didn't get it"
                else:
                    why = "Apple's clipboard missed it"
                    self._pair_event(mid, via, miss=True)
                path = self.route(mid)
                s = self.session_for(mid, path) if path else None
                pm, pd = self._for_path(meta, data, path) if s else (None, None)
                if pm is not None:
                    tr.peers[mid] = {"path": path, "done": 0, "state": "active", "size": len(pd)}
                    self._send_to_session(s, pm, pd, tr)
                self._log(what="sent" if pm is not None and tr.peers[mid]["state"] == "done" else "failed",
                          peer=mid, note=f"{why}: sent directly", **base)
            if pending:
                time.sleep(0.1)
        with self.lock:
            self._apple_ok.pop(cid, None)

    # ---- 0.4.15/0.4.16: files sent when pasted, resumable --------------------------------------------------
    def _side_path(self, ext):
        return (self.store.path or "clipbridge") + ext

    def _load_offers(self):
        """Offers made here survive a restart for their 15 minutes, so a fetch can resume."""
        try:
            with open(self._side_path(".offers")) as f:
                self._offers = {k: v for k, v in json.load(f).items()}
        except Exception:
            self._offers = {}
        try:
            with open(self._side_path(".recent")) as f:
                self._recent = json.load(f)
        except Exception:
            self._recent = []
        self._prune_offers()

    def _offer_alive(self, o):
        return time.time() - max(o.get("at", 0), o.get("last", 0)) <= OFFER_WINDOW

    def _prune_offers(self):
        with self.lock:
            for k in [k for k, o in self._offers.items() if not self._offer_alive(o)]:
                del self._offers[k]
            self._recent = [e for e in self._recent if time.time() - e.get("at", 0) <= OFFER_WINDOW
                            and os.path.exists(e.get("path", ""))]
            self._save_side(".offers", self._offers)
            self._save_side(".recent", self._recent)

    def _save_side(self, ext, obj):
        try:
            p = self._side_path(ext)
            with open(p + ".tmp", "w") as f:
                json.dump(obj, f)
            os.replace(p + ".tmp", p)
        except Exception:
            pass

    @staticmethod
    def _file_sha(path, n):
        """SHA-256 of the first n bytes of a file, or None if it is shorter."""
        h, left = hashlib.sha256(), n
        try:
            with open(path, "rb") as f:
                while left > 0:
                    b = f.read(min(1 << 20, left))
                    if not b:
                        return None
                    h.update(b)
                    left -= len(b)
        except OSError:
            return None
        return h

    def _serve_fetch(self, s, m):
        """A member pasted files this machine offered: send what it still needs, from where it stopped. Each file is
        checked against what was copied; a changed one is skipped, the rest still go."""
        oid, fid = str(m.get("id", "")), str(m.get("fid", ""))
        if len(fid) != 16:
            return

        def refuse(note):
            self._send_quiet(s, {"t": "fcancel", "fid": fid, "note": note})
            self._log(what="fetch refused", src=s.kind, peer=s.peer_id, note=note)
        o = self._offers.get(oid)
        if s.kind != "network":
            return refuse("files are only sent over the network")
        if not o or not self._offer_alive(o):
            return refuse("that copy is no longer available")
        entries = o["entries"]                  # [relative name, path, size, mtime_ms]
        need = m.get("need")
        if not isinstance(need, list):
            need = [[i, 0, None] for i in range(len(entries))]
        o["last"] = time.time()
        self._save_side(".offers", self._offers)
        left_total = sum(entries[n[0]][2] - int(n[1]) for n in need
                         if isinstance(n, list) and len(n) >= 2 and 0 <= int(n[0]) < len(entries))
        tr = Transfer(fid, "send", {"kind": "files", "size": max(0, left_total), "lines": len(need), "count": len(need)})
        peer = tr.peers[s.peer_id] = {"path": s.kind, "done": 0, "state": "active"}
        with self.lock:
            self.transfers[fid] = tr
            self._serving[fid] = tr
        self.ui.transfer(tr)
        tid, note, skipped, last_save = bytes.fromhex(fid), None, 0, time.time()
        try:
            s.send_json({"t": "fstart", "fid": fid})
            for n in need:
                if tr.cancelled:
                    note = "cancelled"
                    break
                try:
                    i, off, want = int(n[0]), int(n[1]), (n[2] if len(n) > 2 else None)
                    rel, path, size, mtime = entries[i]
                except Exception:
                    continue
                try:
                    st = os.stat(path)
                    if st.st_size != size or int(st.st_mtime * 1000) != mtime:
                        raise ValueError("changed")
                    if not 0 <= off <= size:
                        raise ValueError("changed")
                    h = self._file_sha(path, off) if off else hashlib.sha256()
                    if h is None or (off and h.hexdigest() != want):
                        raise ValueError("changed")
                    if off == size and size > 0:
                        s.send_json({"t": "fsame", "fid": fid, "i": i})
                        continue
                    s.send_json({"t": "ffile", "fid": fid, "i": i, "off": off})
                    with open(path, "rb") as f:
                        f.seek(off)
                        at = off
                        while at < size:
                            if tr.cancelled:
                                break
                            d = f.read(min(256 * 1024, size - at))
                            if not d:
                                raise ValueError("changed")
                            s.send_chunk(tid, d)
                            h.update(d)
                            at += len(d)
                            peer["done"] += len(d)
                            tr.sample()
                            self.ui.transfer(tr)
                            if time.time() - last_save > 60:
                                o["last"] = last_save = time.time()
                                self._save_side(".offers", self._offers)
                    if tr.cancelled:
                        note = "cancelled"
                        break
                    s.send_json({"t": "fdone", "fid": fid, "i": i, "sha256": h.hexdigest()})
                except (ValueError, OSError) as ex:
                    if isinstance(ex, P.PipeClosed):
                        raise
                    skipped += 1
                    s.send_json({"t": "fskip", "fid": fid, "i": i,
                                 "note": f"{rel} changed after it was copied" if str(ex) == "changed" else f"{rel} could not be read"})
            if note:
                s.send_json({"t": "fcancel", "fid": fid, "note": note})
            else:
                s.send_json({"t": "fend", "fid": fid})
        except Exception as ex:
            note = note or f"could not send: {ex}"
        o["last"] = time.time()
        self._save_side(".offers", self._offers)
        with self.lock:
            self._serving.pop(fid, None)
        tr.finished = time.time()
        peer["state"] = tr.state = "cancelled" if tr.cancelled else ("failed" if note else "done")
        tr.sample()
        self.ui.transfer(tr)
        dur = tr.finished - tr.started
        self._log(what="files sent" if not note else "files not sent", src=s.kind, peer=s.peer_id, size=peer["done"],
                  files=len(need), skipped=skipped or None, secs=round(dur, 3),
                  rate=int(peer["done"] / dur) if dur > 0 else 0, note=note)
        if not note:
            self._set_last_copy({"kind": "files", "size": peer["done"], "lines": len(need)}, "sent", [s.peer_id], [s.kind], tr)

    def _reuse(self, rel, size, mtime):
        """A file received lately with the same name, size and date: (path, bytes we have), or None."""
        with self.lock:
            for e in reversed(self._recent):
                if e["rel"] == rel and e["size"] == size and e["mtime"] == mtime and os.path.exists(e["path"]):
                    return e["path"], min(os.path.getsize(e["path"]), size)
        return None

    def _remember(self, rel, size, mtime, path):
        with self.lock:
            self._recent = [e for e in self._recent if e["path"] != path]
            self._recent.append({"rel": rel, "size": size, "mtime": mtime, "path": path, "at": time.time()})
            self._recent = self._recent[-5000:]

    def fetch_job(self, xid):
        """The running fetch behind a transfer (what has arrived of each file, and where)."""
        with self.lock:
            return self._jobs.get(xid)

    def fetch_offer(self, meta, manifest, dest, started=None, only=None):
        """Fetches offered files from the machine that copied them into the folder `dest` (empty), under their exact
        names; anything the disk refuses goes into a .zip in its place. Interruptions are retried, resuming where
        they stopped, for up to 15 minutes without progress. Blocks until done.
        Returns (top-level paths, None) or (None, why not). `only`: just that file, for the preview; it shows no transfer."""
        man = parse_manifest(manifest)
        origin = str(meta.get("origin"))
        if not man:
            return None, "the list of files could not be read"
        files, dirs = man
        total = sum(z for _, z, _ in files)
        xid = os.urandom(8).hex()
        tr = Transfer(xid, "recv", {"kind": "files", "size": total, "lines": len(files), "count": len(files),
                                    "origin": origin, "ctr": meta.get("ctr")})
        peer = tr.peers[origin] = {"path": "network", "done": 0, "state": "active", "note": None}
        try:
            pl = X.Placer(dest)
            for d in dirs if only is None else ():
                pl.add_dir(d)
        except OSError as ex:
            return None, f"could not write the files: {ex}"
        job = {"files": files, "pl": pl, "have": [0] * len(files), "state": ["todo"] * len(files),
               "notes": [None] * len(files), "tries": [0] * len(files), "tr": tr, "origin": origin,
               "last": time.time(), "lock": threading.Lock()}
        reused = 0
        for i, (rel, size, mtime) in enumerate(files):
            got = self._reuse(rel, size, mtime)
            if got:
                try:
                    try:
                        os.link(got[0], pl.staging(i))
                    except OSError:
                        __import__("shutil").copyfile(got[0], pl.staging(i))
                    job["have"][i] = got[1]
                    reused += got[1]
                except OSError:
                    pass
        peer["done"] = sum(job["have"])
        if only is not None:
            job["state"] = ["todo" if i == only else "left" for i in range(len(files))]
        with self.lock:
            self._jobs[xid] = job
            if only is None:
                self.transfers[xid] = tr
        self.ui.transfer(tr)
        if started:
            started(tr)
        note, attempts = None, 0
        while "todo" in job["state"]:
            now = time.time()
            if tr.cancelled:
                note = "cancelled here"
                break
            if now - job["last"] > OFFER_WINDOW:
                note = f"nothing arrived for {OFFER_WINDOW // 60} minutes"
                break
            s = self.session_for(origin, "network")
            if s is None:
                peer["note"] = f"waiting for {self.name_of(origin)}, canceled in {max(1, int((OFFER_WINDOW - (now - job['last'])) // 60) + 1)} min"
                self.ui.transfer(tr)
                time.sleep(1)
                continue
            needed = sum(files[i][1] - job["have"][i] for i, st in enumerate(job["state"]) if st == "todo")
            try:
                sv = os.statvfs(dest)
                if sv.f_bavail * sv.f_frsize < needed + 64 * 1024 * 1024:
                    peer["note"] = f"paused: not enough room on this disk for {human(needed)}"
                    self.ui.transfer(tr)
                    time.sleep(5)
                    continue
            except (OSError, AttributeError):
                pass
            attempts += 1
            peer["note"] = "reconnected, resuming" if attempts > 1 else None
            fid = os.urandom(8).hex()
            need = []
            for i, st in enumerate(job["state"]):
                if st != "todo":
                    continue
                h = self._file_sha(pl.staging(i), job["have"][i]) if job["have"][i] else None
                if job["have"][i] and h is None:
                    job["have"][i] = 0
                need.append([i, job["have"][i], h.hexdigest() if h else None])
            a = {"session": s, "job": job, "ev": threading.Event(), "end": None, "cur": None, "last": time.time()}
            with self.lock:
                self._fetch[fid] = a
            try:
                s.send_json({"t": "fetch", "id": meta["id"], "fid": fid, "need": need})
                while not a["ev"].wait(0.5):
                    if tr.cancelled:
                        self._send_quiet(s, {"t": "fcancel", "fid": fid})
                        break
                    if s not in self.sessions.get(origin, []):
                        a["end"] = "connection lost"
                        break
                    if time.time() - a["last"] > FETCH_STALL:
                        self._send_quiet(s, {"t": "fcancel", "fid": fid})
                        a["end"] = f"nothing arrived for {FETCH_STALL:.0f} s"
                        break
            except Exception as ex:
                a["end"] = str(ex)
            with self.lock:
                self._fetch.pop(fid, None)
            with job["lock"]:
                if a["cur"]:
                    a["cur"][1].close()
                    a["cur"] = None
            end = a["end"]
            if end and end != "ok" and "todo" in job["state"]:
                if "no longer available" in end or "only sent over the network" in end:
                    note = end
                    break
                peer["note"] = f"interrupted ({end}), reconnecting"
                self.ui.transfer(tr)
                self._log(what="fetch interrupted", peer=origin, note=end, done=sum(job["have"]), size=total)
                time.sleep(1)
        with self.lock:
            self._jobs.pop(xid, None)
        tops = pl.close()
        done = [i for i, st in enumerate(job["state"]) if st == "done"]
        skipped = [(files[i][0], job["notes"][i]) for i, st in enumerate(job["state"]) if st == "skip"]
        for i, st in enumerate(job["state"]):   # what is here now can be used again if the same files come again
            p = pl.staging(i) if st == "todo" else (os.path.join(dest, *files[i][0].split("/"))
                                                    if files[i][0] in pl.created else None)
            if p and os.path.exists(p) and (st == "done" or job["have"][i] > 0):
                self._remember(files[i][0], files[i][1], files[i][2], p)
        self._prune_offers()
        ok = note is None and (done or not files)
        tr.finished = time.time()
        tr.state = "done" if ok else ("cancelled" if tr.cancelled else "failed")
        peer["state"], peer["note"] = tr.state, None
        tr.sample()
        self.ui.transfer(tr)
        dur = tr.finished - tr.started
        got = sum(files[i][1] for i in done)
        self._log(what="picture fetched to show" if only is not None else "files fetched" if ok else "fetch failed", src="network", peer=origin, size=got,
                  files=len(done), secs=round(dur, 3), rate=int(got / dur) if dur > 0 else 0, note=note,
                  reused=reused or None, attempts=attempts if attempts > 1 else None,
                  skipped="; ".join(f"{n}: {w}" for n, w in skipped) or None,
                  zipped="; ".join(f"{o} -> {os.path.basename(z)}" for o, z in pl.zipped) or None)
        if not ok:
            return None, note or "nothing arrived"
        if only is not None:
            return tops, None
        self._set_last_copy({"kind": "files", "size": got, "lines": len(done)}, "received", [origin], ["network"], tr)
        return tops, None

    def _fetch_msg(self, s, t, m):
        """Messages and chunks of a fetch attempt running here."""
        a = self._fetch.get(str(m.get("fid")))
        if not a or a["session"] is not s:
            return
        job = a["job"]
        files, pl, tr = job["files"], job["pl"], job["tr"]
        a["last"] = time.time()
        if t == "fend":
            a["end"] = "ok"
            return a["ev"].set()
        if t == "fcancel":
            a["end"] = str(m.get("note") or "cancelled on the other machine")
            return a["ev"].set()
        try:
            i = int(m.get("i", -1))
        except (TypeError, ValueError):
            return
        if not 0 <= i < len(files) or job["state"][i] != "todo":
            return
        rel, size, mtime = files[i]
        with job["lock"]:
            if a["cur"]:
                a["cur"][1].close()
                a["cur"] = None
            if t == "ffile":
                off = int(m.get("off", 0))
                if off != job["have"][i]:
                    if off != 0:
                        a["end"] = "out of step"
                        return a["ev"].set()
                    job["have"][i] = 0
                h = self._file_sha(pl.staging(i), off) if off else hashlib.sha256()
                fh = open(pl.staging(i), "r+b" if off else "wb")
                fh.seek(off)
                fh.truncate()
                a["cur"] = (i, fh, h)
            elif t == "fdone" or t == "fsame":
                ok = job["have"][i] == size
                if ok and size == 0:
                    open(pl.staging(i), "ab").close()
                if ok and t == "fdone":
                    h = self._file_sha(pl.staging(i), size)
                    ok = h is not None and h.hexdigest() == m.get("sha256")
                if ok:
                    job["state"][i] = "done"
                    try:
                        pl.add_file(rel, pl.staging(i), mtime)
                    except OSError as ex:
                        job["state"][i], job["notes"][i] = "skip", f"could not be written: {ex}"
                else:
                    job["tries"][i] += 1
                    job["have"][i] = 0
                    if job["tries"][i] >= 2:
                        job["state"][i], job["notes"][i] = "skip", "did not arrive whole"
            elif t == "fskip":
                job["state"][i], job["notes"][i] = "skip", str(m.get("note") or "skipped")
                job["have"][i] = 0
                try:
                    os.remove(pl.staging(i))
                except OSError:
                    pass
            job["last"] = time.time()
        tr.peers[job["origin"]]["done"] = sum(job["have"])
        self.ui.transfer(tr)

    def _fetch_chunk(self, s, a, data):
        job = a["job"]
        with job["lock"]:
            cur = a["cur"]
            if not cur:
                return
            i, fh, h = cur
            if job["have"][i] + len(data) > job["files"][i][1]:
                a["end"] = "more arrived than was offered"
                return a["ev"].set()
            fh.write(data)
            job["have"][i] += len(data)
            a["last"] = job["last"] = time.time()
        tr = job["tr"]
        tr.peers[job["origin"]]["done"] = sum(job["have"])
        tr.sample()
        self.ui.transfer(tr)

    def cancel_transfer(self, tid):
        tr = self.transfers.get(tid)
        if not tr or tr.state != "active":
            return
        if tid in self._jobs or tid in self._serving:
            tr.cancelled = True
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

    def link_kinds(self):
        """0.4.21: (id, name, linked by Bluetooth, linked by network) for each member, for the radar."""
        out = []
        for m in self.members():
            with self.lock:
                ss = list(self.sessions.get(m["id"], []))
            out.append((m["id"], m.get("name") or m["id"][:8], any(x.kind == "bluetooth" for x in ss),
                        any(x.kind == "network" for x in ss)))
        return out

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
        if line.get("sha"):                 # never the plain fingerprint: a short text could be guessed from it
            line["sha"] = self._keyed("log:" + str(line["sha"]))[:12]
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


def norm_text(t):
    """Text as it is compared: line endings alike, and none at the ends."""
    return t.replace("\r\n", "\n").replace("\r", "\n").strip("\n")


def copy_marks(meta, data):
    """The exact marks of a copy (PROTOCOL.md section 9a): two copies with one in common are the same copy."""
    kind, marks, text = meta.get("kind"), ["sha:" + str(meta.get("sha256"))], None
    if kind == "text":
        text = data.decode("utf-8", "replace")
    elif kind == "rich":
        u = unpack_rich(data)
        text = u["text"] if u else None
    if text is not None:
        marks.append("txt:" + hashlib.sha256(norm_text(text).encode("utf-8")).hexdigest())
    man = None
    if kind == "offer":
        man = parse_manifest(data)
    elif kind == "files":
        u = unpack_bundle(data)
        man = ([(n, len(d), t) for n, d, t in u[0]], u[1]) if u else None
    if man:
        lines = sorted([f"{n}\t{size}" for n, size, _ in man[0]] + [f"{d}\t/" for d in man[1]])
        marks.append("fls:" + hashlib.sha256("\n".join(lines).encode("utf-8")).hexdigest())
    return marks


def looks_alike(a, b):
    """Two small grey versions of a picture (16 by 16, one byte each) that differ no more than re-encoding does."""
    return len(a) == len(b) and len(a) > 0 and sum(abs(x - y) for x, y in zip(a, b)) < 3 * len(a)


def _text_key(meta):
    """The same text with or without its formatting: a key from the plain text's hash."""
    if meta.get("kind") == "text":
        return "txt:" + str(meta.get("sha256"))
    if meta.get("kind") == "rich" and meta.get("tsha"):
        return "txt:" + str(meta.get("tsha"))
    return None


def _echo_keys(meta, data):
    """Other marks a copy leaves, besides its hash, for recognising it when it comes back."""
    keys = []
    if meta.get("kind") == "image":
        keys.append(_image_key(meta))
    if _text_key(meta):
        keys.append(_text_key(meta))
    if meta.get("kind") in ("files", "offer"):          # by the names at the top: see the Mac's remote file copies
        man = parse_manifest(data) if meta.get("kind") == "offer" else None
        if meta.get("kind") == "files":
            u = unpack_bundle(data)
            man = ([(n, len(d), t) for n, d, t in u[0]], u[1]) if u else None
        for t in top_level(*man) if man else []:
            keys.append("fname:" + t)
    return keys


def _image_key(meta):
    return f"img:{meta.get('width', 0)}x{meta.get('height', 0)}"


class _Crowd(Exception):
    """A second machine became ready while Pair was under way."""


class _OldHold(Exception):
    """The machine called while pairing closed the connection without a word: a version up to 0.5.2."""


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
