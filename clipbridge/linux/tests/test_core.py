"""Core tests that need no display, Bluetooth or internet: three members on the loopback interface."""
import os
import sys
import tempfile
import threading
import time

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
from clipbridge import crypto as C
from clipbridge.engine import Engine, NullUI
from clipbridge.lan import Lan
from clipbridge.store import Store

PORT = 47000 + os.getpid() % 500


class FakeClip:
    """Behaves like a real clipboard watcher: every change, our own writes included, is reported to the engine,
    and the watcher tells the engine the moment it sees one."""
    def __init__(self): self.text, self.engine, self.writes = None, None, 0
    def write_text(self, t):
        self.text = t; self.writes += 1
        self.engine.local_change_started()
        self.engine.clipboard_changed(t)
    def write_image(self, data, mime):
        self.text = (mime, data); self.writes += 1
        self.engine.local_change_started()
        self.engine.clipboard_image(data, mime, 4032, 3024)
    def user_copies(self, t, secret=False):
        self.engine.local_change_started()
        self.text = t
        self.engine.clipboard_changed(t, secret=secret)


class UI(NullUI):
    def __init__(self): self.sas, self.approve, self.events, self.removed = None, True, [], False
    def join_request(self, peer, sas, respond): self.sas = sas; respond(self.approve)
    def transfer(self, t): self.events.append((t.id, t.direction, t.state, t.fraction))
    def removed_from_group(self): self.removed = True


def make(name, tmp):
    clip, ui = FakeClip(), UI()
    e = Engine(Store(os.path.join(tmp, name + ".json"), name, "linux"), clip, ui)
    clip.engine = e
    lan = Lan(e, port=PORT, loopback_only=True)
    return e, clip, ui, lan


def wait(cond, secs=8.0):
    end = time.time() + secs
    while time.time() < end:
        if cond(): return True
        time.sleep(0.02)
    return False


def whats(e): return [l.get("what") for l in e.log_lines]


def test_everything():
    tmp = tempfile.mkdtemp()
    a, ca, ua, la = make("alpha", tmp)
    b, cb, ub, lb = make("bravo", tmp)
    c, cc, uc, lc = make("charlie", tmp)
    out, co, uo, lo = make("outsider", tmp)

    # --- pairing with a code and matching numbers
    code = a.start_invite()
    seen = {}
    assert b.join(code, lambda sas, peer: seen.update(sas=sas, peer=peer)) == "ok"
    assert seen["sas"] == ua.sas and len(seen["sas"]) == 6 and seen["peer"]["name"] == "alpha"
    assert wait(lambda: a.invite is None), "an invitation is good for one machine"
    assert wait(lambda: a.has_session(b.me["id"]) and b.has_session(a.me["id"]))

    # --- wrong code: nothing found, and the right code five times wrong closes the invitation
    code = a.start_invite()
    assert c.join("AAAAAAAA", lambda *x: None, timeout=1.0) == "not found"
    from clipbridge import proto as P
    import socket
    for _ in range(5):
        p = P.TcpPipe(socket.create_connection(("127.0.0.1", la.tcp_port)))
        p.send(b"\x21" + b"\0" * 64)
        try: p.recv(2)
        except P.PipeClosed: pass
    assert wait(lambda: a.invite is None), "five wrong tries close the invitation"

    # --- a second member is added by bravo, not alpha, and everyone learns of it
    code = b.start_invite()
    assert c.join(code, lambda *x: None) == "ok"
    assert wait(lambda: all(len(x.members()) == 2 for x in (a, b, c)))
    assert wait(lambda: all(len(x.sessions) == 2 for x in (a, b, c))), "full mesh"
    assert all(len(ss) == 1 for x in (a, b, c) for ss in x.sessions.values()), "one connection per pair"
    time.sleep(3)           # let a duplicate connection still in its handshake finish and be resolved
    n_conn = sum(whats(x).count("connected") for x in (a, b, c))
    time.sleep(12)          # longer than the redial wait: no member should dial a member it is already connected to
    assert sum(whats(x).count("connected") for x in (a, b, c)) == n_conn, "no reconnecting once connected"

    # --- one copy anywhere is applied exactly once everywhere else
    ca.user_copies("hello from alpha")
    if not wait(lambda: cb.text == cc.text == "hello from alpha"):
        for x in (a, b, c):
            print("----", x.me["name"], {x.name_of(k): [(y.kind, y.initiator) for y in v] for k, v in x.sessions.items()})
            for l in x.log_lines[-14:]:
                print("  ", {k: l[k] for k in l if k in ("time", "what", "src", "peer_name", "note", "to")})
        assert False
    time.sleep(0.3)
    assert (cb.writes, cc.writes, ca.writes) == (1, 1, 0)
    assert whats(b).count("applied") == 1 and whats(c).count("applied") == 1
    assert "dropped as echo" in whats(b), "our own clipboard write is recognised"
    assert whats(a).count("sent") == 1

    # --- the same text copied again on purpose still goes
    time.sleep(1.6)
    ca.user_copies("hello from alpha")
    assert wait(lambda: cb.writes == 2 and cc.writes == 2)

    # --- secrets are skipped
    cb.user_copies("hunter2", secret=True)
    time.sleep(0.3)
    assert ca.text == "hello from alpha" and "skipped as secret" in whats(b)

    # --- a large copy arrives whole, with progress on both ends
    big = ("0123456789abcdef" * 64 + "\n") * 2000     # about 2 MB
    cc.user_copies(big)
    assert wait(lambda: ca.text == big and cb.text == big, 20)
    assert any(d == "recv" and 0 < f < 1 for _, d, s, f in ua.events), "receiver saw partial progress"
    assert any(d == "send" and 0 < f < 1 for _, d, s, f in uc.events), "sender saw partial progress"
    assert wait(lambda: a.last_copy["chars"] == len(big) and a.last_copy["lines"] == 2001)

    # --- a picture arrives whole, as a picture, with its size in pixels
    photo = os.urandom(3 * 1024 * 1024)
    a.local_change_started()
    ca.text = ("image/jpeg", photo)
    a.clipboard_image(photo, "image/jpeg", 4032, 3024)
    assert wait(lambda: cb.text == ("image/jpeg", photo) and cc.text == ("image/jpeg", photo), 20)
    assert wait(lambda: b.last_copy["kind"] == "image" and b.last_copy["width"] == 4032 and b.last_copy["mime"] == "image/jpeg")
    # the same picture coming back re-encoded from another device is an echo
    b.local_change_started()
    b.clipboard_image(b"re-encoded", "image/png", 4032, 3024, source="apple remote")
    assert "dropped as echo" == b.log_lines[-1]["what"]

    # --- speed test over the network connection, both directions
    seen_phases = set()
    r = a.speed_test(b.me["id"], kind="network", progress=lambda **k: seen_phases.add(k["phase"]))
    assert r and r["up"] and r["down"] and r["ping_ms"] is not None and r["up_size"] == 10 * 1024 * 1024, r
    assert {"ping", "up", "down"} <= seen_phases
    # a link too slow for 10 MB in the time allowed falls back to 1 MB
    from clipbridge import engine as E
    saved = E.SPEED_PLANS["network"]
    E.SPEED_PLANS["network"], E.SPEED_CHECK_AFTER = (16 * 1024 * 1024, saved[1], 0.001, 512), 0.0
    r = a.speed_test(b.me["id"], kind="network")
    E.SPEED_PLANS["network"], E.SPEED_CHECK_AFTER = saved, 2.0
    assert r["fallback"] and r["up_size"] == 1024 * 1024 and r["up"] and r["down"], r
    assert a.speed_test(b.me["id"], kind="bluetooth") is None

    # --- choosing a path: Bluetooth only, with no Bluetooth connection, leaves nobody reachable
    a.store.set("route_mode", "bluetooth")
    assert a.route(b.me["id"]) is None
    a.store.set("route_mode", "auto")
    assert a.route(b.me["id"]) == "network"

    # --- a sender that chose a larger network limit than the default is accepted
    a.store.set("network_limit_mb", 256)
    assert a.network_limit() == 256 * 1024 * 1024

    # --- two copies at nearly the same moment: everyone ends on the same one
    ca.user_copies("race-A"); cb.user_copies("race-B")
    if not wait(lambda: ca.text == cb.text == cc.text and ca.text in ("race-A", "race-B")):
        for x, cl in ((a, ca), (b, cb), (c, cc)):
            print("----", x.me["name"], x.me["id"][:6], repr(cl.text)[:30], x.applied, {x.name_of(k): len(v) for k, v in x.sessions.items()})
            for l in x.log_lines[-10:]:
                print("  ", {k: l[k] for k in l if k in ("what", "src", "peer_name", "ctr", "note", "to", "size")})
        assert False

    # --- an outsider with its own group is refused and learns nothing
    out.create_group()
    p = P.TcpPipe(socket.create_connection(("127.0.0.1", la.tcp_port)))
    try:
        P.session_handshake(p, True, out.me["id"], out.store.sign, out.group_secret(), out.lookup_sign_pub)
        assert False, "outsider got in"
    except Exception:
        pass
    assert wait(lambda: "refused" in whats(a))
    assert co.text is None

    # --- removing a member: it is dropped everywhere and told
    a.remove_member(c.me["id"])
    assert wait(lambda: uc.removed and c.group is None)
    assert wait(lambda: len(b.members()) == 1 and not b.has_session(c.me["id"]))
    ca.user_copies("after removal")
    assert wait(lambda: cb.text == "after removal")
    time.sleep(0.3)
    assert cc.text != "after removal"

    # --- a member that reconnects picks up the newest copy if it is fresh
    lb.close()          # first stop bravo listening, so it can't reconnect at once (which it rightly would)
    for s in [s for ss in list(b.sessions.values()) for s in ss]: s.close()
    assert wait(lambda: not a.sessions)
    ca.user_copies("while bravo was away")
    time.sleep(0.2)
    assert cb.text == "after removal"
    lb2 = Lan(b, port=PORT, loopback_only=True)
    assert wait(lambda: cb.text == "while bravo was away", 12)

    for l in (la, lb2, lc, lo): l.close()


def test_vectors():
    import json
    v = json.load(open(os.path.join(os.path.dirname(__file__), "..", "..", "vectors", "v1.json")))
    from clipbridge.vectors import check
    assert check(v) == []


if __name__ == "__main__":
    test_everything(); print("core ok")
    test_vectors(); print("vectors ok")


def test_bluetooth_dial_rules():
    """Who connects over Bluetooth, and how often: backoff after short links, the Mac yields to Windows and
    Linux, and no dialing a member we already hear from."""
    import clipbridge.engine as E
    with tempfile.TemporaryDirectory() as tmp:
        e = Engine(Store(os.path.join(tmp, "a.json"), "a", "linux"), FakeClip(), UI())
        peer = "f" * 32 if e.me["id"] < "f" * 32 else "0" * 32

        class Pipe:
            peer_id = peer
        dev = "/org/bluez/hci0/dev_AA_BB_CC_DD_EE_FF"
        assert e.ble_may_dial(dev)                                  # never seen: dial
        e.ble_dial_done(dev, Pipe(), time.time() - 1)               # a 1 s link: wait 2 s
        assert not e.ble_may_dial(dev)
        e.ble_dial_done(dev, Pipe(), time.time() - 1)               # again: wait 4 s
        assert e.ble_dev[dev]["next"] - time.time() > 3
        e.ble_dial_done(dev, None, time.time() - 15)                # a slow failed connect still backs off
        assert e.ble_dev[dev]["fails"] == 3
        e.ble_dial_done(dev, Pipe(), time.time() - 60)              # a long link resets the wait to 1 s
        assert e.ble_dev[dev]["fails"] == 0
        e.ble_dev[dev]["next"] = 0
        # This Linux machine is the side that should connect to a Mac, at once.
        e.peer_os[peer] = "mac"
        assert e._prefers_me_central(peer) and e.ble_may_dial(dev)
        # A Mac lets Windows connect first.
        E.MY_OS = "mac"
        try:
            e.peer_os[peer] = "windows"
            e.ble_dev[dev].update(seen=time.time(), why=None)
            assert not e._prefers_me_central(peer) and not e.ble_may_dial(dev)
            e.ble_dev[dev]["seen"] = time.time() - 30                # it didn't: now the Mac connects
            assert e.ble_may_dial(dev)
        finally:
            E.MY_OS = "linux"
        assert "device" in " ".join(l.get("note", "") for l in e.log_lines)


def test_bluetooth_unknown_devices():
    """A device not yet known as a member isn't dialed, and a pending connection to one is given up, during a
    Bluetooth speed test (and, as before, once every member is linked)."""
    import clipbridge.engine as E
    with tempfile.TemporaryDirectory() as tmp:
        e = Engine(Store(os.path.join(tmp, "a.json"), "a", "linux"), FakeClip(), UI())
        dev = "/org/bluez/hci0/dev_11_22_33_44_55_66"
        assert e.ble_may_dial(dev) and e.ble_keep_dialing(dev)
        e.ble_dev[dev]["why"] = None
        e.ble_testing = 1
        assert not e.ble_may_dial(dev) and not e.ble_keep_dialing(dev)
        e.ble_dev[dev]["mid"] = "f" * 32                            # a known member is still worth connecting to
        assert e.ble_keep_dialing(dev)
        e.ble_testing = 0
        assert E.ble_grade(18) == "fast" and E.ble_grade(45) == "ok" and E.ble_grade(63) == "slow"


def test_repeat_copy_not_written_again():
    """The same content arriving again as a new copy within moments (Universal Clipboard put it on another Mac,
    which sent it on) is not written again, but still counts as seen."""
    import hashlib
    with tempfile.TemporaryDirectory() as tmp:
        clip = FakeClip()
        e = Engine(Store(os.path.join(tmp, "a.json"), "a", "linux"), clip, UI())
        clip.engine = e
        data = b"same words"

        def meta(ctr, origin="o" * 32):
            return {"id": os.urandom(8).hex(), "ctr": ctr, "origin": origin, "kind": "text", "size": len(data),
                    "sha256": hashlib.sha256(data).hexdigest(), "ts": int(time.time() * 1000)}
        assert e._apply(meta(5), data, "network", "p" * 32) == "applied"
        writes = clip.writes
        assert e._apply(meta(6, "q" * 32), data, "network", "q" * 32) == "dropped as repeat"
        assert e.applied[0] == 6 and clip.writes == writes
        assert e._apply(meta(7), data, "network", "p" * 32) == "applied"   # copied again on purpose: it goes
        e.latest["at"] -= 60                                         # long after, from another machine: it goes
        assert e._apply(meta(8, "q" * 32), data, "network", "q" * 32) == "applied"


def test_new_member_learns_the_counter():
    """A member that just joined starts its copy counter at 0: it learns the group's counter from `hello` (and from
    an `ack`), so its first copy is newer than everything the others have applied, not dropped as old."""
    with tempfile.TemporaryDirectory() as tmp:
        e = Engine(Store(os.path.join(tmp, "a.json"), "a", "windows"), FakeClip(), UI())
        e.store.set("group", {"id": "g" * 32, "secret": "", "members": {}, "removed": {}, "ctr": 0})

        class S:
            peer_id, kind = "p" * 32, "network"

            class pipe:
                peer_ip = None
            def send_json(self, m): pass
        e._on_json(S(), {"t": "hello", "ctr": 32, "origin": "o" * 32, "os": "mac"})
        assert e.group["ctr"] == 32
        e._on_json(S(), {"t": "ack", "id": "x", "what": "dropped as old", "ctr": 40})
        assert e.group["ctr"] == 40


def test_bluetooth_role_override():
    """A testing role set by either member decides who connects, and clearing it goes back to automatic."""
    with tempfile.TemporaryDirectory() as tmp:
        e = Engine(Store(os.path.join(tmp, "a.json"), "a", "linux"), FakeClip(), UI())
        peer = "f" * 32 if e.me["id"] < "f" * 32 else "0" * 32
        auto = e._prefers_me_central(peer)
        e.set_ble_role(peer, peer, 180)
        assert not e._prefers_me_central(peer) and e._role_fixed(peer)
        dev = "dev_X"
        e.ble_dev[dev] = {"mid": peer, "next": 0.0, "fails": 0, "seen": 0.0, "why": None}
        assert not e.ble_may_dial(dev)                        # the other side connects, however long we wait
        e.set_ble_role(peer, e.me["id"], 180)
        assert e._prefers_me_central(peer) and e.ble_may_dial(dev)
        e.set_ble_role(peer, "")
        assert e._prefers_me_central(peer) == auto and not e._role_fixed(peer)
        assert any("Bluetooth role" in l.get("note", "") for l in e.log_lines)
