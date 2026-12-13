"""Local network transport: a small UDP beacon so members find each other, and TCP for the data.
Beacon (19 bytes, every 2 s, to multicast 239.255.77.66 and broadcast, port 47866):
  "CBR1" | type (1 group, 2 invite, 3 pairing screen open) | tag (8) | tcp port (u16 BE) | instance (4)
For type 3 the tag is: in a group with other machines (1 byte, 0 or 1) | pairing screen id (7 random bytes)."""
import os
import socket
import struct
import threading
import time

from . import crypto as C
from . import proto as P

MCAST = "239.255.77.66"
PORT = 47866
INTERVAL = 2.0


class Lan:
    kind = "network"

    def __init__(self, engine, port=PORT, loopback_only=False):
        self.e, self.port, self.loop = engine, port, loopback_only
        self.instance = os.urandom(4)
        self.active = {}        # (ip, tcp port) -> time connected or last failed
        self.waiters = []       # (tag, callback(ip, port))
        self.fails = {}         # ip -> times of incoming connections that did not become a member session
        self.stop = False
        self.tcp = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.tcp.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            self.tcp.bind(("127.0.0.1" if loopback_only else "0.0.0.0", port))
        except OSError:
            self.tcp.bind(("127.0.0.1" if loopback_only else "0.0.0.0", 0))
        self.tcp.listen(16)
        self.tcp_port = self.tcp.getsockname()[1]
        engine.listen_port = self.tcp_port
        self.udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.udp.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        if hasattr(socket, "SO_REUSEPORT"):
            self.udp.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
        self.udp.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
        self.udp.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_LOOP, 1)
        self.udp.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_TTL, 1)
        self.udp.bind(("", port))
        try:
            iface = "127.0.0.1" if loopback_only else "0.0.0.0"
            self.udp.setsockopt(socket.IPPROTO_IP, socket.IP_ADD_MEMBERSHIP,
                                socket.inet_aton(MCAST) + socket.inet_aton(iface))
            if loopback_only:
                self.udp.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_IF, socket.inet_aton(iface))
        except OSError:
            pass
        engine.transports.append(self)
        for f in (self._accept, self._listen, self._beacon):
            threading.Thread(target=f, daemon=True).start()

    def close(self):
        self.stop = True
        for s in (self.tcp, self.udp):
            try:
                s.close()
            except OSError:
                pass

    def group_changed(self): self._send_beacons()
    def invite_changed(self): self._send_beacons()

    # ---- beacon ------------------------------------------------------------------------------------------
    def _packet(self, typ, tag):
        return b"CBR1" + bytes([typ]) + tag + struct.pack(">H", self.tcp_port) + self.instance

    def _send_beacons(self):
        if self.stop:
            return
        pkts = []
        secret = self.e.group_secret()
        if secret and self.e.store.get("enabled"):
            pkts.append(self._packet(1, C.group_tag(secret, C.window(time.time()))))
        inv = self.e.invite_open()
        if inv:
            pkts.append(self._packet(2, C.invite_tag(inv["key"])))
        h = self.e.hold
        if h is not None:
            pkts.append(self._packet(3, bytes([self.e.hold_flag()]) + h["sid"]))
        for p in pkts:
            for dest in ([MCAST] if self.loop else [MCAST, "255.255.255.255"]):
                try:
                    self.udp.sendto(p, (dest, self.port))
                except OSError:
                    pass

    def _beacon(self):
        while not self.stop:
            self._send_beacons()
            time.sleep(1.0 if self.e.hold is not None else INTERVAL)   # quicker while a pairing screen is open

    def dial(self, addr):
        """Pairing by holding keys: a connection to a machine whose pairing screen is open, or None."""
        try:
            return P.TcpPipe(socket.create_connection(tuple(addr), timeout=3))
        except OSError:
            return None

    def _listen(self):
        while not self.stop:
            try:
                data, (ip, _) = self.udp.recvfrom(64)
            except OSError:
                return
            if len(data) != 19 or data[:4] != b"CBR1" or data[15:19] == self.instance:
                continue
            typ, tag = data[4], data[5:13]
            (port,) = struct.unpack(">H", data[13:15])
            if typ == 3:
                self.e.hold_seen(tag[0], tag[1:], (ip, port))
            elif typ == 2:
                self.e.code_seen(data[15:19], ip)
                for w in list(self.waiters):
                    if w[0] == tag:
                        w[1](ip, port)
            elif typ == 1:
                secret = self.e.group_secret()
                if not secret or not self.e.store.get("enabled"):
                    continue
                w = C.window(time.time())
                if tag in (C.group_tag(secret, w), C.group_tag(secret, w - 1), C.group_tag(secret, w + 1)):
                    self._maybe_connect(ip, port)

    # ---- connections -------------------------------------------------------------------------------------
    def _maybe_connect(self, ip, port):
        key = (ip, port)
        st = self.active.get(key)
        if st == "up" or (isinstance(st, float) and time.time() - st < 10):
            return
        if self.e.network_link_to(key):
            return                      # already connected to that address, whoever dialed
        self.active[key] = "up"

        def run():
            try:
                s = socket.create_connection(key, timeout=5)
            except OSError:
                self.active[key] = time.time()
                return
            pipe = P.TcpPipe(s)
            pipe.remote_listen = key
            try:
                self.e.handle_pipe(pipe, initiator=True)
            finally:
                self.active[key] = time.time()
        threading.Thread(target=run, daemon=True).start()

    def peer_listening(self, ip, port, session):
        """A member connected to us and said where it listens: don't dial it while that connection lives."""
        session.remote_listen = (ip, port)

    def connect(self, ip, port=PORT):
        """Add by IP address."""
        self._maybe_connect(ip, port)

    def _accept(self):
        while not self.stop:
            try:
                s, (ip, _) = self.tcp.accept()
            except OSError:
                return
            if self._blocked(ip):
                s.close()
                continue
            threading.Thread(target=self._serve, args=(s, ip), daemon=True).start()

    # The port may be forwarded from the internet (portmap.py): a connection that does not become a member session
    # counts as a failure, and an address with FAIL_LIMIT failures in FAIL_WINDOW seconds is refused for that long.
    FAIL_LIMIT, FAIL_WINDOW = 5, 600

    def _blocked(self, ip):
        now = time.time()
        f = [t for t in self.fails.get(ip, []) if now - t < self.FAIL_WINDOW]
        self.fails[ip] = f
        return len(f) >= self.FAIL_LIMIT

    def _serve(self, s, ip):
        pipe = P.TcpPipe(s)
        try:
            self.e.handle_pipe(pipe, False)
        finally:
            if getattr(pipe, "peer_id", None) is None and not getattr(pipe, "pairing", False):
                self.fails.setdefault(ip, []).append(time.time())
                if self._blocked(ip):
                    self.e._log(what="refused", src="network", note=f"{ip}: {self.FAIL_LIMIT} failed connections, "
                                f"refusing it for {self.FAIL_WINDOW // 60} minutes")

    def find_invite(self, ikey, timeout, address=None):
        """Looks for the one machine advertising this invite. Returns a connected Pipe or None."""
        if address:
            try:
                return P.TcpPipe(socket.create_connection(address, timeout=5))
            except OSError:
                return None
        tag = C.invite_tag(ikey)
        got = threading.Event()
        where = {}

        def cb(ip, port):
            where.setdefault("a", (ip, port))
            got.set()
        w = (tag, cb)
        self.waiters.append(w)
        try:
            if not got.wait(timeout):
                return None
        finally:
            self.waiters.remove(w)
        try:
            return P.TcpPipe(socket.create_connection(where["a"], timeout=5))
        except OSError:
            return None
