"""Local network transport: a small UDP beacon so members find each other, and TCP for the data.
Beacon (19 bytes, every 2 s, to multicast 239.255.77.66 and broadcast, and to ff02::7766 on every IPv6 interface,
port 47866):
  "CBR1" | type (1 group, 2 invite, 3 pairing screen open) | tag (8) | tcp port (u16 BE) | instance (4)
For type 3 the tag is: in a group with other machines (1 byte, 0 or 1) | pairing screen id (7 random bytes).
Every beacon heard is answered with ours, sent straight back to its sender (PROTOCOL.md section 3, IPv6).
While there are beacons to send the machine is announced on Bonjour too, for iPhones (bonjour.py)."""
import ipaddress
import os
import socket
import struct
import threading
import time

from . import crypto as C
from . import proto as P
from .bonjour import Announcer

MCAST = "239.255.77.66"
MCAST6 = "ff02::7766"
ALL_NODES = "ff02::1"       # every 10 s too: received by every IPv6 machine without joining (a phone's hidden hotspot)
ALL_NODES_EVERY = 10.0
PORT = 47866
INTERVAL = 2.0
ANSWER_GAP = 2.0          # at most one answer per sender address in this many seconds
IFACE_LOOK = 30.0         # IPv6 interfaces looked at again this often
PREFER_V4 = 6.0           # an IPv6 address is not dialed if the same machine's IPv4 beacon came this recently


def has_ipv6():
    try:
        socket.socket(socket.AF_INET6, socket.SOCK_DGRAM).close()
        return True
    except OSError:
        return False


def norm(ip):
    """An address as a dual-stack socket might report it, with IPv4-mapped IPv6 turned back into IPv4."""
    if ip and ip.startswith("::ffff:") and "." in ip:
        return ip[7:]
    return ip


def bare(ip):
    """The address without its interface (scope), for counting failures per address."""
    return ip.split("%", 1)[0] if ip else ip


def is_xlat(ip):
    """192.0.0.0/24: 464XLAT stand-in addresses on IPv6-only networks. They carry beacons but not TCP between
    machines, so they are never dialed or advertised."""
    return bool(ip) and ip.startswith("192.0.0.")


def is_v6(ip):
    return ip is not None and ":" in ip


def hostport(ip, port):
    """"ip:port", with IPv6 in brackets: the form used in the `where` note."""
    return f"[{ip}]:{port}" if is_v6(ip) else f"{ip}:{port}"


def parse_hostport(a):
    """(ip, port) from "a.b.c.d:port" or "[v6]:port", or None. Link-local IPv6 is refused: it means nothing off one
    interface. 192.0.0.0/24 is refused too."""
    if not isinstance(a, str) or len(a) >= 64:
        return None
    if a.startswith("["):
        host, sep, port = a[1:].partition("]:")
        if not sep or not port.isdigit():
            return None
        try:
            ad = ipaddress.IPv6Address(host)
        except ValueError:
            return None
        if ad.is_link_local or ad.is_loopback or ad.is_multicast or ad.is_unspecified:
            return None
        return host, int(port)
    if a.count(":") != 1:
        return None
    host, port = a.split(":")
    if not port.isdigit() or not host or is_xlat(host):
        return None
    return host, int(port)


NOT_LOCAL = ("tun", "tap", "wg", "ppp", "utun", "ipsec", "rmnet", "wwan", "docker", "veth", "virbr", "zt", "tailscale")


def not_local(name):
    """Interfaces that are never a local network to find machines on: tunnels and VPNs, point-to-point links,
    cellular data and container bridges."""
    if name.startswith(NOT_LOCAL):
        return True
    try:
        with open(f"/sys/class/net/{name}/flags") as f:
            return int(f.read(), 16) & 0x10 != 0          # IFF_POINTOPOINT
    except (OSError, ValueError):
        return False


def ipv6_interfaces():
    """{name: index} of interfaces with an IPv6 link-local address (Linux: /proc/net/if_inet6)."""
    out = {}
    try:
        with open("/proc/net/if_inet6") as f:
            for line in f:
                p = line.split()
                if len(p) >= 6 and p[0].startswith("fe80") and p[5] != "lo" and not not_local(p[5]):
                    out[p[5]] = int(p[1], 16)
    except OSError:
        try:
            for idx, name in socket.if_nameindex():
                if name != "lo" and not not_local(name):
                    out[name] = idx
        except OSError:
            pass
    return out


class Lan:
    kind = "network"

    def __init__(self, engine, port=PORT, loopback_only=False, ipv4=True, ipv6=True):
        """loopback_only keeps everything on 127.0.0.1 and ::1 (tests). ipv4=False leaves IPv4 out entirely (tests of
        an IPv6-only network)."""
        self.e, self.port, self.loop = engine, port, loopback_only
        self.instance = os.urandom(4)
        self.active = {}        # (ip, tcp port) -> "up", or the time it ended or failed
        self.failed = {}        # (ip, tcp port) -> time a connection to it last failed
        self.heard = {}         # instance -> {(ip, tcp port): time its beacon was last heard there}
        self.answered = {}      # sender ip -> time we last answered its beacon
        self.waiters = []       # (tag, callback(ip, port))
        self.fails = {}         # ip -> times of incoming connections that did not become a member session
        self.refused_until = {} # ip -> when its refusal ends
        self.xlat_logged = 0.0
        self.stop = False
        # (not on the loopback, nor on another port: those are tests)
        self.bonjour = None if loopback_only or port != PORT else \
            Announcer(port, lambda note: engine._log(what="network", note=note))
        self.ifaces = {}        # IPv6 interfaces joined: name -> index
        self.ifaces_at = 0.0
        self.all_nodes_at = 0.0
        self.tcps, self.udps = [], []
        self.udp = self.udp6 = None
        want6 = ipv6 and has_ipv6()
        # TCP: one socket per family on the same port (PROTOCOL.md section 3, IPv6: "else two sockets").
        port_ = port
        if ipv4:
            t = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            t.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            host = "127.0.0.1" if loopback_only else "0.0.0.0"
            try:
                t.bind((host, port))
            except OSError:
                t.bind((host, 0))
            t.listen(16)
            port_ = t.getsockname()[1]
            self.tcps.append(t)
        if want6:
            t = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
            t.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            t.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
            host = "::1" if loopback_only else "::"
            try:
                t.bind((host, port_))
            except OSError:
                if ipv4:
                    t.close()               # the IPv4 port is taken on IPv6: keep IPv4 only
                    t = None
                else:
                    t.bind((host, 0))
            if t is not None:
                t.listen(16)
                port_ = t.getsockname()[1]
                self.tcps.append(t)
        if not self.tcps:
            raise OSError("no network family available")
        self.tcp = self.tcps[0]
        self.tcp_port = port_
        engine.listen_port = self.tcp_port
        if ipv4:
            u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            u.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            if hasattr(socket, "SO_REUSEPORT"):
                u.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
            u.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
            u.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_LOOP, 1)
            u.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_TTL, 1)
            u.bind(("", port))
            try:
                iface = "127.0.0.1" if loopback_only else "0.0.0.0"
                u.setsockopt(socket.IPPROTO_IP, socket.IP_ADD_MEMBERSHIP,
                             socket.inet_aton(MCAST) + socket.inet_aton(iface))
                if loopback_only:
                    u.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_IF, socket.inet_aton(iface))
            except OSError:
                pass
            self.udp = u
            self.udps.append(u)
        if want6:
            try:
                u = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
                u.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                if hasattr(socket, "SO_REUSEPORT"):
                    u.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
                u.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
                u.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_MULTICAST_LOOP, 1)
                u.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_MULTICAST_HOPS, 1)
                u.bind(("::", port))
                self.udp6 = u
                self.udps.append(u)
                self._join6()
            except OSError:
                self.udp6 = None
        engine.transports.append(self)
        threads = [self._beacon] + [lambda t=t: self._accept(t) for t in self.tcps] + \
                  [lambda u=u: self._listen(u) for u in self.udps]
        for f in threads:
            threading.Thread(target=f, daemon=True).start()

    def close(self):
        self.stop = True
        if self.bonjour is not None:
            self.bonjour.want(False)
        for s in self.tcps + self.udps:
            try:
                s.close()
            except OSError:
                pass

    def group_changed(self): self._send_beacons()
    def invite_changed(self): self._send_beacons()

    # ---- IPv6 interfaces ---------------------------------------------------------------------------------
    def _join6(self):
        """Joins ff02::7766 on each interface with a link-local address (and loopback in tests); new ones as they
        appear, looked at again every IFACE_LOOK seconds."""
        if self.udp6 is None:
            return
        self.ifaces_at = time.time()
        now = {"lo": socket.if_nametoindex("lo")} if self.loop else ipv6_interfaces()
        for name, idx in now.items():
            if name in self.ifaces:
                continue
            try:
                self.udp6.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_JOIN_GROUP,
                                     socket.inet_pton(socket.AF_INET6, MCAST6) + struct.pack("@I", idx))
            except OSError:
                pass                    # already joined, or the interface can't multicast: answers still reach us
        if set(now) != set(self.ifaces):
            self.e._log(what="network", note="IPv6 beacons on " + (", ".join(sorted(now)) or "no interface"))
        self.ifaces = now

    # ---- beacon ------------------------------------------------------------------------------------------
    def _packet(self, typ, tag):
        return b"CBR1" + bytes([typ]) + tag + struct.pack(">H", self.tcp_port) + self.instance

    def _packets(self):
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
        return pkts

    def _send_beacons(self):
        if self.stop:
            return
        pkts = self._packets()
        if self.bonjour is not None:
            self.bonjour.want(bool(pkts))
        for p in pkts:
            if self.udp is not None:
                for dest in ([MCAST] if self.loop else [MCAST, "255.255.255.255"]):
                    try:
                        self.udp.sendto(p, (dest, self.port))
                    except OSError:
                        pass
        if self.udp6 is not None:
            groups = [MCAST6]
            if time.time() - self.all_nodes_at >= ALL_NODES_EVERY:
                self.all_nodes_at = time.time()
                groups.append(ALL_NODES)
            for p in pkts:
                for g in groups:
                    for idx in self.ifaces.values():
                        try:
                            self.udp6.sendto(p, (g, self.port, 0, idx))
                        except OSError:
                            pass

    def _answer(self, sock, addr):
        """Our beacons sent straight back to a machine whose beacon we heard, at most once in ANSWER_GAP seconds per
        address. Reaches machines whose multicast doesn't (an Android phone's hotspot interface is hidden from apps)."""
        key = addr[0]
        now = time.time()
        if now - self.answered.get(key, 0) < ANSWER_GAP:
            return
        self.answered[key] = now
        if len(self.answered) > 256:
            self.answered = {k: t for k, t in self.answered.items() if now - t < 60}
        dest = (addr[0], self.port) + tuple(addr[2:4])
        for p in self._packets():
            try:
                sock.sendto(p, dest)
            except OSError:
                pass

    def call_out(self):
        """A nudge (Engine.nudge): beacons now, and the 10 s pause before redialing an address whose connection just
        ended or failed is lifted, so a member's next beacon or answer is dialed at once."""
        for k, v in list(self.active.items()):
            if isinstance(v, float):
                self.active.pop(k, None)
        self._send_beacons()

    def _beacon(self):
        while not self.stop:
            if time.time() - self.ifaces_at >= IFACE_LOOK:
                self._join6()
            self._send_beacons()
            time.sleep(1.0 if self.e.hold is not None else INTERVAL)   # quicker while a pairing screen is open

    def dial(self, addr):
        """Pairing by holding keys: a connection to a machine whose pairing screen is open, or None."""
        try:
            return P.TcpPipe(socket.create_connection(tuple(addr), timeout=3))
        except OSError:
            return None

    def _listen(self, sock):
        while not self.stop:
            try:
                data, addr = sock.recvfrom(64)
            except OSError:
                return
            self.heard_packet(sock, data, addr)

    def heard_packet(self, sock, data, addr):
        """One datagram from addr (a socket address: (ip, port) or (ip, port, flow, scope))."""
        if len(data) != 19 or data[:4] != b"CBR1" or data[15:19] == self.instance:
            return
        ip = norm(addr[0])
        typ, tag, inst = data[4], data[5:13], data[15:19]
        (port,) = struct.unpack(">H", data[13:15])
        if sock is not None:
            self._answer(sock, addr)
        if typ == 3:
            self.e.hold_seen(tag[0], tag[1:], (ip, port))
        elif typ == 2:
            self.e.code_seen(inst, ip)
            for w in list(self.waiters):
                if w[0] == tag:
                    w[1](ip, port)
        elif typ == 1:
            secret = self.e.group_secret()
            if not secret or not self.e.store.get("enabled"):
                return
            w = C.window(time.time())
            if tag in (C.group_tag(secret, w), C.group_tag(secret, w - 1), C.group_tag(secret, w + 1)):
                rec = self.heard.setdefault(inst, {})
                rec[(ip, port)] = time.time()
                if len(self.heard) > 64:
                    old = time.time() - 120
                    self.heard = {i: r for i, r in self.heard.items() if max(r.values()) > old}
                self._maybe_connect(ip, port, inst)

    # ---- connections -------------------------------------------------------------------------------------
    def _maybe_connect(self, ip, port, inst=None):
        key = (ip, port)
        if is_xlat(ip):
            if time.time() - self.xlat_logged > 60:
                self.xlat_logged = time.time()
                self.e._log(what="network", note=f"not dialing {ip}: a 464XLAT stand-in address (IPv6-only network)")
            return
        st = self.active.get(key)
        if st == "up" or (isinstance(st, float) and time.time() - st < 10):
            return
        if self.e.network_link_to(key):
            return                      # already connected to that address, whoever dialed
        if inst is not None:
            now = time.time()
            for k, t in self.heard.get(inst, {}).items():
                if k == key:
                    continue
                if self.active.get(k) == "up" or self.e.network_link_to(k):
                    return              # the same machine is already linked at its other address
                if is_v6(ip) and not is_v6(k[0]) and not is_xlat(k[0]) and now - t < PREFER_V4 \
                        and now - self.failed.get(k, 0) > 30:
                    return              # IPv4 is preferred while it works
        self.active[key] = "up"

        def run():
            try:
                s = socket.create_connection(key, timeout=5)
            except OSError as ex:
                self.active[key] = self.failed[key] = time.time()
                self.e._log(what="network", note=f"no connection to {hostport(ip, port)}: {ex}")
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
        session.remote_listen = (norm(ip), port)

    def connect(self, ip, port=PORT):
        """Add by IP address."""
        self._maybe_connect(ip, port)

    def _accept(self, tcp):
        while not self.stop:
            try:
                s, addr = tcp.accept()
            except OSError:
                return
            ip = norm(addr[0])
            if self._blocked(ip):
                s.close()
                continue
            threading.Thread(target=self._serve, args=(s, ip), daemon=True).start()

    # The port may be forwarded from the internet (portmap.py): a connection that does not become a member session
    # counts as a failure, and an address with FAIL_LIMIT failures in FAIL_WINDOW seconds is refused for the
    # FAIL_WINDOW seconds after the last of them, closed on arrival with no handshake; then it starts again from none.
    # (Until Dec 21 the window slid along with the oldest failure, so after the first block every try got in.)
    FAIL_LIMIT, FAIL_WINDOW = 5, 600

    def _blocked(self, ip):
        until = self.refused_until.get(bare(ip))
        if until is None:
            return False
        if time.time() < until:
            return True
        self.refused_until.pop(bare(ip), None)
        return False

    def _failed(self, ip):
        """Counts a failed connection; returns True when it starts a block."""
        now = time.time()
        f = [t for t in self.fails.get(bare(ip), []) if now - t < self.FAIL_WINDOW] + [now]
        if len(f) >= self.FAIL_LIMIT:
            self.refused_until[bare(ip)] = now + self.FAIL_WINDOW
            self.fails[bare(ip)] = []
            return True
        self.fails[bare(ip)] = f
        return False

    def _serve(self, s, ip):
        pipe = P.TcpPipe(s)
        try:
            self.e.handle_pipe(pipe, False)
        finally:
            if getattr(pipe, "peer_id", None) is None and not getattr(pipe, "pairing", False):
                if self._failed(ip):
                    self.e._log(what="refused", src="network", note=f"{ip}: {self.FAIL_LIMIT} failed connections, "
                                f"refusing it for {self.FAIL_WINDOW // 60} minutes")

    def find_invite(self, ikey, timeout, address=None):
        """Looks for the one machine advertising this invite. Returns a connected Pipe or None."""
        if address:
            try:
                return P.TcpPipe(socket.create_connection(tuple(address), timeout=5))
            except OSError:
                return None
        tag = C.invite_tag(ikey)
        got = threading.Event()
        where = {}

        def cb(ip, port):
            if is_xlat(ip):
                return
            # an invite heard on both families: the IPv4 one is tried first when it came within PREFER_V4 seconds
            where.setdefault("all", []).append((ip, port))
            got.set()
        w = (tag, cb)
        self.waiters.append(w)
        try:
            if not got.wait(timeout):
                return None
            time.sleep(0.3)             # let the same beacon arrive on the other family too
        finally:
            self.waiters.remove(w)
        cands = sorted(dict.fromkeys(where["all"]), key=lambda a: is_v6(a[0]))
        for a in cands:
            try:
                return P.TcpPipe(socket.create_connection(a, timeout=5))
            except OSError:
                continue
        return None
