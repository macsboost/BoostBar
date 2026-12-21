"""IPv6 on the local network (PROTOCOL.md section 3, IPv6): addresses, the `where` note, answering beacons, which
address is dialed, and two engines that know only IPv6 pairing and syncing over ::1."""
import os
import socket
import struct
import sys
import tempfile
import time

import pytest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
from clipbridge import crypto as C
from clipbridge import lan as L
from clipbridge import portmap
from clipbridge import proto as P
from clipbridge.engine import Engine
from clipbridge.store import Store
from test_core import FakeClip, UI, wait

PORT6 = 46000 + os.getpid() % 500


def engine(tmp, name="a"):
    clip = FakeClip()
    e = Engine(Store(os.path.join(tmp, name + ".json"), name, "linux"), clip, UI())
    clip.engine = e
    return e, clip


def test_address_helpers():
    assert L.norm("::ffff:192.168.1.5") == "192.168.1.5" and L.norm("fe80::1%eth0") == "fe80::1%eth0"
    assert L.bare("fe80::1%eth0") == "fe80::1" and L.bare("10.0.0.2") == "10.0.0.2"
    assert L.is_xlat("192.0.0.4") and L.is_xlat("192.0.0.2") and not L.is_xlat("192.0.10.4")
    assert L.hostport("2001:db8::5", 47866) == "[2001:db8::5]:47866" and L.hostport("10.0.0.2", 1) == "10.0.0.2:1"
    assert L.parse_hostport("[2001:db8::5]:47866") == ("2001:db8::5", 47866)
    assert L.parse_hostport("[fd12:3456::9]:47870") == ("fd12:3456::9", 47870)       # unique-local
    assert L.parse_hostport("[fe80::1]:47866") is None, "link-local means nothing off one interface"
    assert L.parse_hostport("[fe80::1%en0]:47866") is None
    assert L.parse_hostport("192.0.0.4:47866") is None, "464XLAT stand-ins are never dialed"
    assert L.parse_hostport("[nonsense]:1") is None and L.parse_hostport("[::1]47866") is None
    assert L.parse_hostport("10.1.2.3:47866") == ("10.1.2.3", 47866)


def test_where_round_trip_with_ipv6(monkeypatch):
    monkeypatch.setattr(portmap, "local_addresses", lambda: ["192.168.1.20", "10.0.0.7"])
    monkeypatch.setattr(portmap, "local_addresses6", lambda: ["2001:db8::20", "fd00::20"])
    with tempfile.TemporaryDirectory() as tmp:
        e, _ = engine(tmp)
        dialed = []

        class Lan:
            kind = "network"
            def connect(self, ip, port): dialed.append((ip, port))
        e.transports.append(Lan())
        e.listen_port = 47866
        w = e.my_where()
        assert w["lan"] == ["192.168.1.20:47866", "10.0.0.7:47866", "[2001:db8::20]:47866", "[fd00::20]:47866"]

        # what a receiver from before IPv6 keeps (Python <= 0.4.21: one ':' only): the IPv4 entries, nothing broken
        def old_ok(a):
            return isinstance(a, str) and len(a) < 64 and a.count(":") == 1 and a.split(":")[1].isdigit()
        assert [a for a in w["lan"] if old_ok(a)][:8] == ["192.168.1.20:47866", "10.0.0.7:47866"]
        assert w["lan"][:8][:2] == ["192.168.1.20:47866", "10.0.0.7:47866"], "IPv4 first, for receivers that cut at 8"

        # a new receiver keeps both, IPv6 after IPv4, drops link-local and stand-ins, and dials in order
        mid = "m" * 32
        e._got_where(mid, {"t": "where", "pub": "73.1.2.3:47867",
                           "lan": ["[2001:db8::20]:47866", "192.168.1.20:47866", "[fe80::1]:47866", "192.0.0.2:47866",
                                   "[fd00::20]:47866"]})
        assert e.store.get("addrs")[mid]["lan"] == ["192.168.1.20:47866", "[2001:db8::20]:47866", "[fd00::20]:47866"]
        assert dialed == [("192.168.1.20", 47866), ("2001:db8::20", 47866), ("fd00::20", 47866), ("73.1.2.3", 47867)]

        # at most 8 IPv4 and 4 IPv6
        dialed.clear()
        e._got_where(mid, {"t": "where", "lan": [f"10.0.0.{i}:1" for i in range(10)] +
                           [f"[2001:db8::{i}]:1" for i in range(6)], "pub": None})
        got = e.store.get("addrs")[mid]["lan"]
        assert len(got) == 12 and sum(a.startswith("[") for a in got) == 4


class FakeSock:
    def __init__(self): self.sent = []
    def sendto(self, data, addr): self.sent.append((data, addr))


def lan_stub(e):
    """A Lan with no sockets or threads, to drive heard_packet by hand."""
    lan = L.Lan.__new__(L.Lan)
    lan.e, lan.port, lan.loop = e, 47866, False
    lan.instance, lan.tcp_port = b"MINE", 47866
    lan.active, lan.failed, lan.heard, lan.answered, lan.waiters, lan.fails = {}, {}, {}, {}, [], {}
    lan.refused_until = {}
    lan.xlat_logged, lan.stop = 0.0, False
    lan.dialed = []
    lan._maybe_connect_real = lan._maybe_connect

    def record(ip, port, inst=None):
        lan.dialed.append((ip, port))
    return lan, record


def group_beacon(e, inst, port=47866):
    tag = C.group_tag(e.group_secret(), C.window(time.time()))
    return b"CBR1" + bytes([1]) + tag + struct.pack(">H", port) + inst


def test_link_local_scope_kept_and_answered():
    with tempfile.TemporaryDirectory() as tmp:
        e, _ = engine(tmp)
        e.create_group()
        e.store.set("enabled", True)
        lan, record = lan_stub(e)
        sock = FakeSock()
        calls = []
        orig = lan._maybe_connect
        lan._maybe_connect = lambda ip, port, inst=None: calls.append((ip, port, inst))
        addr = ("fe80::1c2:3ff:fe44:5566%en0", 47866, 0, 7)
        lan.heard_packet(sock, group_beacon(e, b"PHON", 47870), addr)
        assert calls == [("fe80::1c2:3ff:fe44:5566%en0", 47870, b"PHON")], "dialed with its interface"
        assert sock.sent and sock.sent[0][1] == ("fe80::1c2:3ff:fe44:5566%en0", 47866, 0, 7), \
            "answered straight back, on the interface it came from, to the beacon port"
        assert sock.sent[0][0][:4] == b"CBR1" and sock.sent[0][0][15:19] == b"MINE"
        n = len(sock.sent)
        lan.heard_packet(sock, group_beacon(e, b"PHON", 47870), addr)
        assert len(sock.sent) == n, "at most one answer in 2 s per address"
        lan.answered[addr[0]] -= 2.1
        lan.heard_packet(sock, group_beacon(e, b"PHON", 47870), addr)
        assert len(sock.sent) > n
        # our own beacon is never answered, nor dialed
        n, c = len(sock.sent), len(calls)
        lan.heard_packet(sock, group_beacon(e, b"MINE"), ("fe80::9%en0", 47866, 0, 7))
        assert len(sock.sent) == n and len(calls) == c
        # an IPv4 peer seen through a dual-stack socket counts as its IPv4 address
        lan.heard_packet(sock, group_beacon(e, b"PCPC", 47866), ("::ffff:192.168.4.9", 47866, 0, 0))
        assert calls[-1][0] == "192.168.4.9"
        lan._maybe_connect = orig


def test_dial_preference_and_xlat(monkeypatch):
    with tempfile.TemporaryDirectory() as tmp:
        e, _ = engine(tmp)
        lan, _ = lan_stub(e)
        started = []
        monkeypatch.setattr(L.threading, "Thread", lambda target, daemon=True: type(
            "T", (), {"start": lambda self: started.append(lan.active.copy())})())
        now = time.time()
        # the same machine heard on IPv4 just now: its IPv6 address waits
        lan.heard[b"MAC1"] = {("192.168.1.9", 47866): now, ("fe80::9%en0", 47866): now}
        lan._maybe_connect("fe80::9%en0", 47866, b"MAC1")
        assert not started, "IPv4 is preferred while it works"
        lan._maybe_connect("192.168.1.9", 47866, b"MAC1")
        assert len(started) == 1 and lan.active[("192.168.1.9", 47866)] == "up"
        # IPv4 failed: IPv6 is tried
        lan.active[("192.168.1.9", 47866)] = lan.failed[("192.168.1.9", 47866)] = now
        lan._maybe_connect("fe80::9%en0", 47866, b"MAC1")
        assert len(started) == 2
        # an IPv6-only hotspot: the stand-in IPv4 never blocks IPv6, and is never dialed
        lan.heard[b"PHON"] = {("192.0.0.4", 47866): now, ("fe80::4%en0", 47866): now}
        lan._maybe_connect("192.0.0.4", 47866, b"PHON")
        assert len(started) == 2
        lan._maybe_connect("fe80::4%en0", 47866, b"PHON")
        assert len(started) == 3
        # a machine already linked at one address isn't dialed at its other
        lan.heard[b"WIN1"] = {("10.0.0.5", 47866): now - 30, ("2001:db8::5", 47866): now}
        lan.active[("10.0.0.5", 47866)] = "up"
        lan._maybe_connect("2001:db8::5", 47866, b"WIN1")
        assert len(started) == 3


def test_local_addresses_leave_out_stand_ins(monkeypatch):
    class S:
        def __init__(self, *a): pass
        def connect(self, a): pass
        def getsockname(self): return ("192.0.0.2", 5)
        def close(self): pass
    monkeypatch.setattr(portmap.socket, "socket", S)
    monkeypatch.setattr(portmap.socket, "gethostbyname_ex", lambda h: (h, [], ["192.0.0.2", "192.168.7.3"]))
    assert portmap.local_addresses() == ["192.168.7.3"]


needs6 = pytest.mark.skipif(not L.has_ipv6() or not socket.has_ipv6, reason="no IPv6 on this machine")


def ipv6_loopback_works():
    if not L.has_ipv6():
        return False
    try:
        s = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
        s.bind(("::1", 0))
        s.close()
        return True
    except OSError:
        return False


@pytest.mark.skipif(not ipv6_loopback_works(), reason="no IPv6 loopback on this machine")
def test_two_engines_over_ipv6_only():
    """Two engines with no IPv4 at all (as on a phone hotspot): pairing by code and a copy each way over ::1."""
    tmp = tempfile.mkdtemp()
    a, ca = engine(tmp, "alpha6")
    b, cb = engine(tmp, "bravo6")
    la = L.Lan(a, port=PORT6, loopback_only=True, ipv4=False)
    lb = L.Lan(b, port=PORT6, loopback_only=True, ipv4=False)
    try:
        assert all(t.family == socket.AF_INET6 for t in la.tcps), "IPv6 only"
        code = a.start_invite()
        pipe = lb.find_invite(C.invite_key(code), 5, address=("::1", la.tcp_port))
        assert pipe is not None, "TCP over IPv6"
        assert b.join_with_pipe(pipe, C.invite_key(code), lambda *x: None)
        assert wait(lambda: len(a.members()) == 1 and len(b.members()) == 1)
        b.store.set("enabled", True)
        a.store.set("enabled", True)
        # members find each other by beacon where ::1 multicast works, else from an address (as from `where`)
        if not wait(lambda: a.has_session(b.me["id"]) and b.has_session(a.me["id"]), 5):
            lb.connect("::1", la.tcp_port)
        assert wait(lambda: a.has_session(b.me["id"]) and b.has_session(a.me["id"]), 10), "member session over IPv6"
        s = a.sessions[b.me["id"]][0]
        assert ":" in (getattr(s.pipe, "peer_ip", "") or ""), "the session runs over IPv6"
        ca.user_copies("hello over IPv6")
        assert wait(lambda: cb.text == "hello over IPv6")
        time.sleep(1.6)
        cb.user_copies("and back")
        assert wait(lambda: ca.text == "and back")
        # a wrong-handshake flood from ::1 is counted per address and refused after five
        for _ in range(5):
            p = P.TcpPipe(socket.create_connection(("::1", la.tcp_port)))
            p.send(b"\x01" + b"\0" * 8)
            try:
                p.recv(2)
            except P.PipeClosed:
                pass
        assert wait(lambda: la._blocked("::1"), 5)
    finally:
        la.close()
        lb.close()


@pytest.mark.skipif(not ipv6_loopback_works(), reason="no IPv6 loopback on this machine")
def test_dual_stack_listens_on_both_families():
    tmp = tempfile.mkdtemp()
    a, _ = engine(tmp, "dual")
    la = L.Lan(a, port=PORT6 + 1, loopback_only=True)
    try:
        fams = sorted(t.family for t in la.tcps)
        assert fams == sorted([socket.AF_INET, socket.AF_INET6])
        assert len({t.getsockname()[1] for t in la.tcps}) == 1, "same port on both"
        for host in ("127.0.0.1", "::1"):
            socket.create_connection((host, la.tcp_port), timeout=2).close()
    finally:
        la.close()
