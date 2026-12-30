"""Core tests that need no display, Bluetooth or internet: three members on the loopback interface."""
import os
import sys
import tempfile
import threading
import time

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
from clipbridge import crypto as C
import clipbridge.engine as engine_mod  # noqa: E402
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
    def write_files(self, data):
        self.text = ("files", data); self.writes += 1
    def write_rich(self, text, html, rtf):
        self.text = ("rich", text, html, rtf); self.writes += 1
    def write_offer(self, meta, manifest):
        self.text = ("offer", meta, manifest); self.writes += 1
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
    assert wait(lambda: all(len(ss) == 1 for x in (a, b, c) for ss in x.sessions.values())), "one connection per pair"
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

    # --- December 2026: the same text copied again is the same copy: nothing is sent or written again
    time.sleep(1.6)
    ca.user_copies("hello from alpha")
    assert wait(lambda: "the same copy again, not sent" in whats(a))
    time.sleep(0.3)
    assert (cb.writes, cc.writes) == (1, 1) and whats(a).count("sent") == 1
    # ... but something else, and then the first text again, are new copies
    ca.user_copies("something else")
    assert wait(lambda: cb.text == cc.text == "something else")
    time.sleep(1.6)             # (at once, it would count as the first copy carried here late by another system's sync)
    ca.user_copies("hello from alpha")
    assert wait(lambda: cb.text == cc.text == "hello from alpha")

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

    # --- December 2026: the largest copy sent at once is fixed (an old setting is ignored)
    a.store.set("network_limit_mb", 256)
    assert a.network_limit() == 128 * 1024 * 1024

    # --- a picture over 32 MB goes as a file, sent when pasted; several pictures go as files, here at once
    from clipbridge import engine as E
    big = b"\x89PNG\r\n\x1a\n" + os.urandom(E.PICTURE_PUSH + 1024)
    a.local_change_started(); a.clipboard_image(big, "image/png", 9000, 9000)
    assert wait(lambda: isinstance(cb.text, tuple) and cb.text[0] == "offer" and isinstance(cc.text, tuple) and cc.text[0] == "offer", 20), cb.text
    assert [f[0] for f in E.parse_manifest(cb.text[2])[0]] == ["Picture.png"], E.parse_manifest(cb.text[2])
    a.local_change_started(); a.clipboard_pictures([(b"\x89PNG\r\n\x1a\n" + b"1" * 100, "image/png"), (b"\xff\xd8\xff" + b"2" * 100, "image/jpeg")])
    assert wait(lambda: isinstance(cb.text, tuple) and cb.text[0] == "files" and isinstance(cc.text, tuple) and cc.text[0] == "files", 10), cb.text
    assert sorted(os.listdir(a.copied_dir()))                      # kept beside the store while offered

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

    # --- 0.4.14: copied files arrive as one bundle with names, contents and dates
    from clipbridge.engine import unpack_files
    a.local_change_started()
    a.clipboard_files([("notes.txt", b"hello file", 1700000000000), ("pic.png", b"\x89PNG" + b"x" * 5000, 1700000001000)])
    assert wait(lambda: isinstance(cb.text, tuple) and cb.text[0] == "files"), "files arrive"
    got = unpack_files(cb.text[1])
    assert [(n, len(d), t) for n, d, t in got] == [("notes.txt", 10, 1700000000000), ("pic.png", 5004, 1700000001000)]

    # --- 0.4.15: formatting travels with the text
    a.local_change_started()
    a.clipboard_rich("bold move", b"<b>bold</b> move", b"{\\rtf1 bold move}")
    assert wait(lambda: isinstance(cb.text, tuple) and cb.text[0] == "rich"), "formatted text arrives"
    assert cb.text[1:] == ("bold move", b"<b>bold</b> move", b"{\\rtf1 bold move}")
    a.store.set("plain_only", True)
    a.local_change_started()
    a.clipboard_rich("plain please", b"<i>plain please</i>", None)
    assert wait(lambda: cb.text == "plain please"), "formatting can be switched off"
    a.store.set("plain_only", False)

    # --- 0.4.15: a folder goes with everything in it
    from clipbridge.engine import unpack_bundle
    tree = os.path.join(tmp, "Project")
    os.makedirs(os.path.join(tree, "src", "deep"))
    os.makedirs(os.path.join(tree, "empty"))
    open(os.path.join(tree, "readme.txt"), "w").write("read me")
    open(os.path.join(tree, "src", "deep", "x.bin"), "wb").write(os.urandom(70000))
    open(os.path.join(tree, "src", ".hidden"), "w").write("")
    open(os.path.join(tree, ".DS_Store"), "w").write("junk")
    os.utime(os.path.join(tree, "readme.txt"), (1700000000, 1700000000))
    lone = os.path.join(tmp, "lone.txt")
    open(lone, "w").write("alone")
    a.local_change_started()
    a.clipboard_paths([tree, lone])
    assert wait(lambda: isinstance(cb.text, tuple) and cb.text[0] == "files" and b"Project" in cb.text[1]), "folder arrives"
    fs, ds = unpack_bundle(cb.text[1])
    assert sorted(ds) == ["Project", "Project/empty", "Project/src", "Project/src/deep"]
    assert sorted(n for n, _, _ in fs) == ["Project/readme.txt", "Project/src/.hidden", "Project/src/deep/x.bin", "lone.txt"]

    # --- 0.4.15: a big copy is only offered, and sent when the other machine pastes it
    big = os.path.join(tree, "src", "big.bin")
    blob = os.urandom(3 * 1024 * 1024 + 17)
    open(big, "wb").write(blob)
    a.local_change_started()
    a.clipboard_paths([tree, lone], eager_max=0)
    assert wait(lambda: isinstance(cb.text, tuple) and cb.text[0] == "offer"), "offer arrives"
    _, ometa, oman = cb.text
    assert ometa["total"] == 3 * 1024 * 1024 + 17 + 70000 + 7 + 5 and ometa["count"] == 5
    dest = os.path.join(tmp, "pasted")
    os.makedirs(dest)
    paths, why = b.fetch_offer(ometa, oman, dest)
    assert why is None and sorted(os.path.basename(x) for x in paths) == ["Project", "lone.txt"], why
    assert open(os.path.join(dest, "Project", "src", "big.bin"), "rb").read() == blob
    assert open(os.path.join(dest, "Project", "readme.txt")).read() == "read me"
    assert os.path.isdir(os.path.join(dest, "Project", "empty")) and os.path.exists(os.path.join(dest, "Project", "src", ".hidden"))
    assert not os.path.exists(os.path.join(dest, "Project", ".DS_Store"))
    assert abs(os.path.getmtime(os.path.join(dest, "Project", "readme.txt")) - 1700000000) < 2
    assert "files fetched" in whats(b) and wait(lambda: "files sent" in whats(a))
    # a file that changed since it was copied is not sent
    open(big, "ab").write(b"more")
    dest2 = os.path.join(tmp, "pasted2")
    os.makedirs(dest2)
    paths, why = b.fetch_offer(ometa, oman, dest2)
    assert why is None, why                          # 0.4.16: the changed file is skipped, the rest arrive
    assert not os.path.exists(os.path.join(dest2, "Project", "src", "big.bin"))
    assert open(os.path.join(dest2, "Project", "readme.txt")).read() == "read me"
    last = [l for l in b.log_lines if l.get("what") == "files fetched"][-1]
    assert "changed" in last.get("skipped", "") and last.get("reused"), last

    # --- 0.4.16: an interrupted fetch resumes where it stopped
    blob2 = os.urandom(2 * 1024 * 1024 + 99)
    open(big, "wb").write(blob2)
    a.local_change_started()
    a.clipboard_paths([big], eager_max=0)
    assert wait(lambda: isinstance(cb.text, tuple) and cb.text[0] == "offer" and cb.text[1]["total"] == len(blob2))
    _, ometa, oman = cb.text
    real, cut = b._fetch_chunk, {"done": False}
    def chunk(s, f, data):
        real(s, f, data)
        if not cut["done"] and sum(f["job"]["have"]) >= 512 * 1024:
            cut["done"] = True
            s.close()                                   # the connection drops partway through
    b._fetch_chunk = chunk
    dest3 = os.path.join(tmp, "pasted3")
    os.makedirs(dest3)
    paths, why = b.fetch_offer(ometa, oman, dest3)
    b._fetch_chunk = real
    assert why is None, why
    assert open(os.path.join(dest3, "big.bin"), "rb").read() == blob2
    last = [l for l in b.log_lines if l.get("what") == "files fetched"][-1]
    assert last.get("attempts", 1) >= 2 and "fetch interrupted" in whats(b), last
    sent = [l for l in a.log_lines if l.get("what") == "files sent"][-1]
    assert sent["size"] < len(blob2), "only the rest was sent again"
    # an offer nobody made is refused
    paths, why = b.fetch_offer(dict(ometa, id="00" * 8), oman, dest2)
    assert paths is None and "no longer available" in why, why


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
        # December 2026: from the same machine too, and however much later, while it is still the newest copy here
        assert e._apply(meta(7), data, "network", "p" * 32) == "dropped as repeat"
        e.latest["at"] -= 600
        e.latest["seen"] -= 600
        assert e._apply(meta(8, "q" * 32), data, "network", "q" * 32) == "dropped as repeat"
        assert e.applied[0] == 8 and clip.writes == writes and e.latest["meta"]["ctr"] == 8
        # the same words with other line endings are the same copy
        other = b"same words\r\n"
        m9 = dict(meta(9), size=len(other), sha256=hashlib.sha256(other).hexdigest())
        assert e._apply(m9, other, "network", "p" * 32) == "dropped as repeat" and clip.writes == writes
        # something was copied here that wasn't sent (a password): then the copy is written again
        e.local_change_started()
        e.clipboard_changed("hunter2", secret=True)
        assert e._apply(meta(10), data, "network", "p" * 32) == "applied" and clip.writes == writes + 1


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


def test_keep_default_and_no_relay():
    """0.4.11: copies are kept 2 minutes by default (as Apple's Universal Clipboard), and there is no relay path."""
    import clipbridge.engine as E
    with tempfile.TemporaryDirectory() as tmp:
        e = Engine(Store(os.path.join(tmp, "a.json"), "a", "linux"), FakeClip(), UI())
        assert e.keep_seconds() == 120
        e.store.set("keep_time", 900)                    # a choice made after 0.4.11 is kept
        assert e.keep_seconds() == 900
        assert "relay" not in E.ROUTE_MODES and not hasattr(e, "relay")


def test_where_note():
    """Members tell each other where they can be reached; a member without a network link is dialed there."""
    with tempfile.TemporaryDirectory() as tmp:
        e = Engine(Store(os.path.join(tmp, "a.json"), "a", "linux"), FakeClip(), UI())
        dialed = []

        class Lan:
            kind = "network"
            def connect(self, ip, port): dialed.append((ip, port))
        e.transports.append(Lan())
        e.listen_port = 47866
        w = e.my_where()
        assert w["t"] == "where" and all(a.endswith(":47866") for a in w["lan"]) and w["pub"] is None
        mid = "m" * 32
        e._got_where(mid, {"t": "where", "lan": ["192.168.1.20:47866", "bad", "x:y"], "pub": "73.1.2.3:47867"})
        assert e.store.get("addrs")[mid]["lan"] == ["192.168.1.20:47866"]
        assert dialed == [("192.168.1.20", 47866), ("73.1.2.3", 47867)]


def test_portmap_messages():
    """The router requests and answers used to forward the port (NAT-PMP, UPnP) and the shared-address check."""
    from clipbridge import portmap as M
    assert M.natpmp_map_request(47866, 47866, 3600) == bytes.fromhex("000200 00bafa bafa 00000e10".replace(" ", ""))
    assert M.natpmp_parse_external(bytes.fromhex("0080 0000 00000001 49010203".replace(" ", ""))) == "73.1.2.3"
    assert M.natpmp_parse_map(bytes.fromhex("0082 0000 00000001 bafa bafb 00000e10".replace(" ", ""))) == (47867, 3600)
    assert M.natpmp_parse_map(bytes.fromhex("0082 0003 00000001 bafa 0000 00000000".replace(" ", ""))) is None
    desc = ("<root><URLBase>http://192.168.1.1:5000/</URLBase><device><serviceList>"
            "<service><serviceType>urn:schemas-upnp-org:service:Layer3Forwarding:1</serviceType>"
            "<controlURL>/l3f</controlURL></service>"
            "<service><serviceType>urn:schemas-upnp-org:service:WANIPConnection:1</serviceType>"
            "<controlURL>/ctl/IPConn</controlURL></service></serviceList></device></root>")
    assert M.upnp_control(desc, "http://192.168.1.1:5000/rootDesc.xml") == (
        "urn:schemas-upnp-org:service:WANIPConnection:1", "http://192.168.1.1:5000/ctl/IPConn")
    assert "<NewExternalPort>47866</NewExternalPort>" in M.soap_body("urn:x", "AddPortMapping", [("NewExternalPort", 47866)])
    assert M.soap_error("<UPnPError><errorCode>718</errorCode></UPnPError>") == 718
    assert M.shared_address("100.72.1.1") and M.shared_address("192.168.0.2") and not M.shared_address("73.1.2.3")


def test_failed_connections_are_limited():
    """An address whose connections keep failing (not a member) is refused for the 10 minutes after the fifth,
    not along a sliding window that lets every later try back in, and needs five new failures to be refused again."""
    from clipbridge.lan import Lan
    l = Lan.__new__(Lan)
    l.fails, l.refused_until = {}, {}
    ip = "203.0.113.9"
    real = time.time
    t = [1000.0]
    time.time = lambda: t[0]
    try:
        started = [l._failed(ip) for _ in range(4)]
        assert started == [False] * 4 and not l._blocked(ip)
        t[0] += 30
        assert l._failed(ip) and l._blocked(ip) and not l._blocked("203.0.113.10")
        t[0] += 599
        assert l._blocked(ip)                       # still refused just before the 10 minutes are up
        t[0] += 2
        assert not l._blocked(ip)                   # then let in again, with no failures counted
        assert not l._failed(ip) and not l._blocked(ip)
        for _ in range(3):
            t[0] += 30
            assert not l._failed(ip)
        t[0] += 30
        assert l._failed(ip) and l._blocked(ip)     # five new failures start a new block
    finally:
        time.time = real


def test_unknown_bluetooth_device_is_left_alone():
    """A Bluetooth device not known to be a member that makes no link 3 times is left alone for 10 minutes; a member's
    device keeps its usual quick retries."""
    with tempfile.TemporaryDirectory() as tmp:
        e = Engine(Store(os.path.join(tmp, "a.json"), "a", "linux"), FakeClip(), UI())
        waits = []
        for _ in range(3):
            e.ble_dial_done("AA:BB:CC:DD:EE:01", None, time.time() - 15)
            waits.append(e.ble_dev["AA:BB:CC:DD:EE:01"]["next"] - time.time())
        assert waits[0] < 5 and waits[1] < 5 and 590 < waits[2] <= 600
        assert e.ble_dev["AA:BB:CC:DD:EE:01"]["fails"] == 0
        e.ble_dev["AA:BB:CC:DD:EE:02"] = {"mid": "m" * 32, "next": 0.0, "fails": 0, "seen": time.time(), "why": None}
        for _ in range(3):
            e.ble_dial_done("AA:BB:CC:DD:EE:02", None, time.time() - 15)
        assert e.ble_dev["AA:BB:CC:DD:EE:02"]["next"] - time.time() <= 30


def test_use_calls_lost_members_network_first():
    """A copy (or another use) when a member isn't linked calls it at once over the network; Bluetooth only for
    members the network still hasn't reached a moment later, and nothing at all when every member is linked."""
    class S:
        def __init__(self, kind, peer, ago=0.0):
            self.kind, self.peer_id, self.last_recv, self.last_ping, self.closed, self.sent = kind, peer, time.time() - ago, 0.0, False, []
        def send_json(self, m): self.sent.append(m)
        def close(self): self.closed = True
        def counters(self): return ""

    class Net:
        kind = "network"
        def __init__(self): self.calls = 0
        def call_out(self): self.calls += 1

    with tempfile.TemporaryDirectory() as tmp:
        e = Engine(Store(os.path.join(tmp, "a.json"), "a", "linux"), FakeClip(), UI())
        e.create_group(); e.store.set("enabled", True)
        peer = "f" * 32
        e.members = lambda include_me=False: [{"id": peer, "name": "phone"}]
        dialed = []
        e._dial_where = lambda mid: dialed.append(mid)
        net = Net(); e.transports.append(net)
        e.NUDGE_ANSWER = 0.15
        known, unknown = "dev_KNOWN", "dev_UNKNOWN"
        far = time.time() + 500
        e.ble_dev[known] = {"mid": peer, "next": far, "fails": 3, "seen": time.time(), "why": None}
        e.ble_dev[unknown] = {"mid": None, "next": far, "fails": 0, "seen": time.time(), "why": None}

        # every member linked and nothing quiet: nothing to do
        e.sessions[peer] = [S("network", peer)]
        assert not e.nudge("a copy") and net.calls == 0

        # the network reaches the member before Bluetooth's turn: Bluetooth is left alone
        e.sessions[peer] = []
        assert e.nudge("a copy") and net.calls == 1 and dialed == [peer]
        assert not e.nudge("a copy")                                   # at most once in 10 s
        e.sessions[peer] = [S("network", peer)]
        time.sleep(0.6)
        assert e.ble_dev[known]["next"] == far and e.ble_dev[unknown]["next"] == far

        # it doesn't: the member's own device, and once a resting unknown device, may try now
        e.sessions[peer] = []; e._nudged = 0.0
        assert e.nudge("unlocked")
        assert wait(lambda: e.ble_dev[known]["next"] == 0.0 and e.ble_dev[unknown]["next"] == 0.0, 2)
        assert any("still off the network" in l.get("note", "") for l in e.log_lines)
        e.ble_dev[unknown]["next"] = far; e.ble_dev[known]["next"] = far; e._nudged = 0.0
        assert e.nudge("a copy")
        assert wait(lambda: e.ble_dev[known]["next"] == 0.0, 2)
        time.sleep(0.2)
        assert e.ble_dev[unknown]["next"] == far                       # the extra try is at most once in 2 minutes

        # a link that has gone quiet is asked; no answer, so it is closed and remade over the network
        quiet = S("network", peer, ago=8)
        e.sessions[peer] = [quiet]; e._nudged = 0.0; dialed.clear()
        assert e.nudge("a copy")
        assert wait(lambda: quiet.closed, 2) and quiet.sent and quiet.sent[0].get("t") == "probe" and peer in dialed

        # a copy made here is such a use
        e.sessions[peer] = []; e._nudged = 0.0
        e.clipboard_changed("hello")
        assert e._nudged > 0 and any(l.get("what") == "nudge" and "a copy" in l.get("note", "") for l in e.log_lines)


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


def test_placeholder_text_means_picture():
    """0.4.13: a copy whose text is only object placeholders or white space is a picture copy."""
    import importlib.util, ast
    src = open(os.path.join(os.path.dirname(__file__), "..", "clipbridge", "app.py")).read()
    fn = next(n for n in ast.parse(src).body if isinstance(n, ast.FunctionDef) and n.name == "only_placeholders")
    ns = {}
    exec(compile(ast.Module(body=[fn], type_ignores=[]), "app.py", "exec"), ns)
    f = ns["only_placeholders"]
    assert f("￼") and f("\n") and f(" ￼\n￼ ") and f("")
    assert not f("a￼") and not f("hello")


def test_two_pcs_use_the_network_first():
    """0.4.13: two PCs don't connect over Bluetooth while the network links them; without it only the lower id dials."""
    class S:
        def __init__(self, kind): self.kind, self.last_recv, self.last_ping, self.peer_id = kind, time.time(), time.time(), None
        def send_json(self, m): pass
        def close(self): pass
        def counters(self): return ""
    with tempfile.TemporaryDirectory() as tmp:
        e = Engine(Store(os.path.join(tmp, "a.json"), "a", "linux"), FakeClip(), UI())
        lower = "0" * 32 if e.me["id"] > "0" * 32 else None
        peer = "f" * 32 if e.me["id"] < "f" * 32 else "0" * 32
        e.peer_os[peer] = "windows"
        dev = "dev_P"
        e.ble_dev[dev] = {"mid": peer, "next": 0.0, "fails": 0, "seen": 0.0, "why": None}
        e.sessions[peer] = [S("network")]
        assert not e.ble_may_dial(dev)
        assert "network links us" in e.log_lines[-1]["note"]
        e.sessions[peer] = []
        assert e.ble_may_dial(dev) == (e.me["id"] < peer)
        e.peer_os[peer] = "mac"                              # a Mac is not a PC pair: we connect to it
        e.ble_dev[dev]["why"] = None
        assert e.ble_may_dial(dev)
        e.sessions[peer] = [S("network")]                    # ... unless the network links it (any member, Dec 21)
        e.ble_dev[dev]["why"] = None
        assert not e.ble_may_dial(dev)


def test_files_bundle():
    """The files bundle round-trips, refuses damage, and keeps received names safe."""
    from clipbridge.engine import (pack_files, unpack_files, unpack_bundle, safe_file_name, safe_rel_path, describe,
                                   parse_manifest, make_manifest, pack_rich, unpack_rich)
    b = pack_files([("a.txt", b"one", 5), ("b.bin", b"", 6)])
    assert b[:4] == b"CBF1" and unpack_files(b) == [("a.txt", b"one", 5), ("b.bin", b"", 6)]
    assert unpack_files(b[:-1]) is None and unpack_files(b + b"x") is None and unpack_files(b"nope") is None
    assert safe_file_name("../../etc/passwd") == "passwd" and safe_file_name("C:\\x\\a:b?.txt") == "a:b?.txt"
    assert safe_file_name("...") == "..." and safe_file_name(".hidden") == ".hidden" and safe_file_name("CON.txt") == "CON.txt"
    assert safe_rel_path("../../x/./y") == "_/_/x/_/y" and safe_rel_path("//") is None
    assert describe("files", 2048, {"lines": 2}) == "2 files, 2.0 KB"
    assert describe("offer", 90, {"lines": 1, "total": 3 * 1024 * 1024}) == "1 file, 3.0 MB, sent when pasted"
    # folders, and manifests that name a place twice or put a file inside a file
    fs, ds = unpack_bundle(pack_files([("d/a.txt", b"x", 1)], ["d", "d/e"]))
    assert fs == [("d/a.txt", b"x", 1)] and ds == ["d", "d/e"]
    assert parse_manifest(make_manifest([("a", 1, 0), ("a", 1, 0)])) is None
    assert parse_manifest(make_manifest([("a", 1, 0), ("A", 1, 0)])) is not None     # the disk decides
    assert parse_manifest(make_manifest([("a", 1, 0), ("a/b", 1, 0)])) is None
    assert parse_manifest(b"{}") is None
    # formatted text
    u = unpack_rich(pack_rich("h\u00e9", b"<p>h</p>", None))
    assert u == {"text": "h\u00e9", "html": b"<p>h</p>", "rtf": None} and unpack_rich(b"CBR1") is None

def test_formatted_text_over_bluetooth():
    """0.4.15: big formatted text goes as its plain text over Bluetooth, and offers of files don't go at all."""
    from clipbridge.engine import pack_rich, RICH_BLUETOOTH
    import hashlib
    with tempfile.TemporaryDirectory() as tmp:
        e = Engine(Store(os.path.join(tmp, "a.json"), "a", "linux"), FakeClip(), UI())
        data = pack_rich("hi", b"<b>" + b"x" * RICH_BLUETOOTH + b"</b>", None)
        meta = {"kind": "rich", "size": len(data), "sha256": "s", "tsha": hashlib.sha256(b"hi").hexdigest(), "chars": 2}
        m, d = e._for_path(meta, data, "bluetooth")
        assert d == b"hi" and m["kind"] == "text" and m["sha256"] == meta["tsha"] and "tsha" not in m and m["size"] == 2
        assert e._for_path(meta, data, "network") == (meta, data)
        small = pack_rich("hi", b"<b>hi</b>", None)
        assert e._for_path(dict(meta, size=len(small)), small, "bluetooth")[1] == small
        assert e._for_path({"kind": "offer", "size": 2}, b"{}", "bluetooth") == (None, None)


def test_names_the_disk_refuses_go_in_a_zip():
    """0.4.16: exact names first; a name the disk refuses (here: too long for Linux) goes into a .zip in its place,
    with the exact name inside. A folder that is refused takes everything in it along."""
    import zipfile
    from clipbridge.transfer import place_bundle, zip_name
    long_file = "R" * 300 + ".txt"
    long_dir = "\u6587" * 100                      # 300 bytes: refused by Linux
    with tempfile.TemporaryDirectory() as tmp:
        tops, zipped = place_bundle(tmp, [("ok.txt", b"fine", 1700000000000), (long_file, b"long", 0),
                                          (long_dir + "/inner/a.txt", b"inside", 0)], [long_dir, long_dir + "/inner"])
        names = sorted(os.path.basename(t) for t in tops)
        assert "ok.txt" in names and open(os.path.join(tmp, "ok.txt"), "rb").read() == b"fine"
        assert len(zipped) == 2 and all(z.endswith(".zip") for _, z in zipped)
        for orig, zp in zipped:
            with zipfile.ZipFile(zp) as z:
                assert z.testzip() is None
                got = z.namelist()
                if orig == long_file:
                    assert got == [long_file] and z.read(long_file) == b"long"
                else:
                    assert long_dir + "/inner/a.txt" in got and z.read(long_dir + "/inner/a.txt") == b"inside"
                    assert long_dir + "/" in got and long_dir + "/inner/" in got
        assert not os.path.exists(os.path.join(tmp, ".cb-staging"))
    assert zip_name("Meeting 10:30.docx") == "Meeting 10_30.docx.zip" and zip_name("CON.txt") == "_CON.txt.zip"
    assert zip_name("end. ") == "end.zip" and len(zip_name("\u6587" * 200).encode()) <= 244


def test_apple_linked_macs_share_one_copy():
    """0.4.16: Macs that Apple's clipboard links get one copy between them: the best one gets it, the other a note to
    expect it. When Apple brings it, nothing more is sent; when Apple misses, it is sent directly."""
    tmp = tempfile.mkdtemp()
    pc, cp, _, lp = make("pc", tmp)
    m1, c1, _, l1 = make("mac1", tmp)
    m2, c2, _, l2 = make("mac2", tmp)
    for joiner in (m1, m2):
        code = pc.start_invite()
        assert joiner.join(code, lambda *x: None) == "ok"
    assert wait(lambda: all(len(x.members()) == 2 for x in (pc, m1, m2)))
    assert wait(lambda: all(len(x.sessions) == 2 for x in (pc, m1, m2)))
    ids = {x: x.me["id"] for x in (pc, m1, m2)}
    macs = {ids[m1], ids[m2]}
    for e in (pc, m1, m2):                              # pretend the two are Macs (a late hello can't undo it)
        e._os_of = lambda mid, macs=macs: "mac" if mid in macs else "linux"

    # learning: mac1 gets a copy from ClipBridge, then Apple's clipboard brings the same copy to mac2
    cp.user_copies("first copy")
    assert wait(lambda: c1.text == "first copy" and c2.text == "first copy")
    m2.local_change_started()
    m2.clipboard_changed("first copy", source="apple remote")      # recognised: not sent on, and the link learned
    key = m2._pair_key(ids[m1], ids[m2])
    assert key in m2.apple_pairs
    assert wait(lambda: key in pc.apple_pairs and key in m1.apple_pairs), "every member learns the link"
    assert m2.apple_linked() == [ids[m1]]

    # December 2026: Apple's clipboard isn't counted on any more: every Mac gets each copy directly
    c1.writes = c2.writes = 0
    cp.user_copies("second copy")
    assert wait(lambda: c1.text == "second copy" and c2.text == "second copy")
    assert not m1._expects and not m2._expects
    # ... and when Apple brings it as well, it is that copy: nothing is sent or written again
    m2.local_change_started()
    m2.clipboard_changed("second copy", source="apple remote")
    time.sleep(0.5)
    assert (c1.writes, c2.writes) == (1, 1) and whats(m2).count("sent") == 0
    for l in (lp, l1, l2): l.close()


def test_offers_survive_a_restart():
    """0.4.16: files offered here are still served after the app restarts, for their 15 minutes."""
    with tempfile.TemporaryDirectory() as tmp:
        st = os.path.join(tmp, "a.json")
        e = Engine(Store(st, "a", "linux"), FakeClip(), UI())
        e._offers["abc"] = {"entries": [["x.txt", "/tmp/x.txt", 1, 0]], "at": time.time(), "last": 0.0, "total": 1}
        e._offers["old"] = {"entries": [], "at": time.time() - 2000, "last": 0.0, "total": 0}
        e._prune_offers()
        e2 = Engine(Store(st, "a", "linux"), FakeClip(), UI())
        assert list(e2._offers) == ["abc"]


def _press(e, out, name, key, ms=1500, say=True, after=0.0, seen=None):
    """This machine's person lets go of a key held for ms, and later answers the number (say: yes, no, or None for nothing)."""
    def ask(peer, sas, respond):
        if seen is not None:
            seen[name] = (peer["name"], sas, e.hold_note())
        if say is not None:
            threading.Timer(after, lambda: respond(say)).start()
    e.hold_release([key] if isinstance(key, int) else key, ms, lambda r, n: out.__setitem__(name, (r, n)), ask)


def test_pairing_with_one_key():
    """The same key held on both: a match shows the same number on both, and neither pairs before its own person confirms."""
    tmp = tempfile.mkdtemp()
    a, ca, ua, la = make("one-a", tmp)
    b, cb, ub, lb = make("one-b", tmp)
    try:
        out, seen = {}, {}
        _press(a, out, "a", 0x06)
        assert out["a"][0] == "refused"                      # the pairing screen isn't open

        def both(ka, kb, ms_a=1500, ms_b=1600, late=0.0, **kw):
            out.clear(); seen.clear()
            for e in (a, b):
                if e.hold is None:
                    e.open_hold()
            assert wait(lambda: len(a.hold_ready()) == 1 and len(b.hold_ready()) == 1)
            _press(a, out, "a", ka, ms_a, kw.get("a", True), kw.get("a_after", 0.0), seen)
            time.sleep(late)
            _press(b, out, "b", kb, ms_b, kw.get("b", True), kw.get("b_after", 0.0), seen)
            assert wait(lambda: "a" in out and "b" in out, 25), out
        # two keys, or Shift: nothing is tried, and no try is lost
        both([0x06, 0x07], [0x2A])
        assert out["a"][0] == "refused" and "one key" in out["a"][1] and out["b"][0] == "refused", out
        # another key: a miss, and no number is shown
        both(0x06, 0x07)
        assert out["a"][0] == "miss" and out["b"][0] == "miss" and not seen, (out, seen)
        # the same key held as long, but pressed 0.9 s later: not together
        both(0x06, 0x06, 1500, 1500, late=0.9)
        assert out["a"][0] == "miss" and out["b"][0] == "miss" and not seen, (out, seen)
        assert a.hold["wrong"][b.hold["sid"]] == 2 and b.hold["wrong"][a.hold["sid"]] == 2
        # only one person presses: nobody's try
        out.clear(); _press(a, out, "a", 0x06)
        assert wait(lambda: "a" in out, 10) and out["a"][0] == "miss" and "same time" in out["a"][1], out
        out.clear(); _press(b, out, "b", 0x06)
        assert wait(lambda: "b" in out, 10) and out["b"][0] == "miss" and "same time" in out["b"][1], out
        assert a.hold["tries"] == b.hold["tries"] == 18
        # the same key, but one person says the numbers differ: nobody is let in, whichever side it is
        for no in ("a", "b", "a", "b"):
            # the other person answers a moment later, so their yes can land on a connection already closed
            both(0x06, 0x06, **{no: False, ("b" if no == "a" else "a") + "_after": 0.3})
            assert out["a"][0] == "closed" and out["b"][0] == "closed", out
            assert len(a.members(include_me=True)) <= 1 and len(b.members(include_me=True)) <= 1
            assert a.hold is None and b.hold is None
        # the same key and both confirm, one of them slower than the other: paired, and both saw the same number
        for slow in ("a_after", "b_after"):
            both(0x06, 0x06, late=0.1, **{slow: 12.0 if slow == "a_after" else 1.0})
            assert out["a"][0] == "paired" and out["b"][0] == "paired", out
            assert seen["a"][1] == seen["b"][1] and len(seen["a"][1]) == 6
            assert seen["a"][0] == "one-b" and seen["b"][0] == "one-a"
            assert a.group["id"] == b.group["id"]
            assert a.hold is None and b.hold is None, "the pairing screen closes once paired"
            assert wait(lambda: a.has_session(b.me["id"]) and b.has_session(a.me["id"]))
            la.close(); lb.close()
            a, ca, ua, la = make("one-a", tempfile.mkdtemp())          # two fresh machines for the next one
            b, cb, ub, lb = make("one-b", tempfile.mkdtemp())
        # five misses with the only machine about: over
        for n in range(5):
            both(0x06, 0x07)
            assert out["a"][0] == "miss", out
        out.clear(); _press(a, out, "a", 0x06)
        assert wait(lambda: "a" in out) and out["a"][0] == "closed" and a.hold is None, out
        # a shell that can't show the number never pairs
        a.open_hold(); b.close_hold(); b.open_hold(); out.clear()
        assert wait(lambda: len(a.hold_ready()) >= 1 and len(b.hold_ready()) == 1)
        a.hold_release([0x06], 1500, lambda r, n: out.__setitem__("a", (r, n)))
        _press(b, out, "b", 0x06)
        assert wait(lambda: "a" in out and "b" in out, 25), out
        assert out["a"][0] == "closed" and out["b"][0] == "closed"
    finally:
        la.close(); lb.close()


def test_pairing_in_a_crowd():
    """Several pairs at once, for different groups, with a machine left on its pairing screen: each finds its own."""
    tmp = tempfile.mkdtemp()
    ms = {n: make("crowd-" + n, tmp) for n in ("a", "b", "c", "d", "idle", "old")}
    e = {n: m[0] for n, m in ms.items()}
    try:
        def ready(*names):
            for n in names:
                if e[n].hold is None:
                    e[n].open_hold()
            assert wait(lambda: all(e[n].hold_ready() for n in names))
        # c is already in a group with "old"; "old" keeps Pair open too, and can't pair with c
        out, seen = {}, {}
        ready("c", "old")
        _press(e["c"], out, "c", 0x03); _press(e["old"], out, "old", 0x03)
        assert wait(lambda: len(out) == 2, 15) and out["c"][0] == "paired", out
        ready("a", "b", "c", "d", "idle", "old")
        assert wait(lambda: len(e["a"].hold_ready()) == 5 and len(e["c"].hold_ready()) == 4, 10)
        # both pairs press at the very same moment, different keys: two groups, nobody's try lost to a stranger
        out.clear()
        for n, k in (("a", 0x06), ("b", 0x06), ("c", 0x08), ("d", 0x08)):
            _press(e[n], out, n, k, 1500, seen=seen)
        assert wait(lambda: len(out) == 4, 20), out
        assert all(r == "paired" for r, _ in out.values()), out
        assert e["a"].group["id"] == e["b"].group["id"] != e["c"].group["id"] == e["d"].group["id"]
        assert seen["a"][1] == seen["b"][1] != seen["c"][1] == seen["d"][1]
        assert "joins your group: crowd-old" in seen["c"][2] and "joins the other one's group" in seen["d"][2], seen
        assert e["idle"].hold["tries"] == 20 and not e["idle"].group
    finally:
        for m in ms.values():
            m[3].close()


def test_pairing_two_fit():
    """A stranger pressing the same key along with the two: three fit, so nobody is paired and no number is shown."""
    tmp = tempfile.mkdtemp()
    ms = [make("fit-" + n, tmp) for n in "abc"]
    es = [m[0] for m in ms]
    try:
        for x in es: x.open_hold()
        assert wait(lambda: all(len(x.hold_ready()) == 2 for x in es))
        out, seen = {}, {}
        for n, x in zip("abc", es): _press(x, out, n, 0x06, seen=seen)
        assert wait(lambda: len(out) == 3, 20), out
        assert all(r == "miss" for r, _ in out.values()) and not seen and not any(x.group for x in es), (out, seen)
        assert any("same key" in n for _, n in out.values()) and all(x.hold["tries"] == 20 for x in es), out
    finally:
        for m in ms: m[3].close()


def test_pairing_with_an_older_version():
    """December 2026: the number in key pairing is made so that neither side can steer it, and the earlier exchanges,
    where it could be steered, are no longer used. With an older version on the other machine nobody is paired by a
    key, and the page says why."""
    from clipbridge import hold as H
    tmp = tempfile.mkdtemp()
    for older_calls in (True, False):
        a, ca, ua, la = make("new", tempfile.mkdtemp(dir=tmp))
        b, cb, ub, lb = make("older", tempfile.mkdtemp(dir=tmp))
        try:
            while True:                                      # the larger screen id lets the other one in
                a.open_hold(); b.open_hold()
                if (a.hold["sid"] > b.hold["sid"]) == older_calls: break
            assert wait(lambda: len(a.hold_ready()) == 1 and len(b.hold_ready()) == 1)
            b.handle_hold_call = lambda pipe, first: pipe.close()          # up to 0.5.2: 0x45 is closed without a word
            out, seen = {}, {}
            _press(a, out, "a", 0x06, 1500, seen=seen)
            if older_calls:                                  # and it calls with the first exchange, 0x41
                pipe = lb.dial(b.hold["peers"][a.hold["sid"]]["addr"])
                pipe.send(b"\x41" + bytes(2 * H.SIZE))
                assert pipe.recv(5) == b"\x44"
            assert wait(lambda: "a" in out, 25), out
            assert out["a"][0] == "miss" and "older version" in out["a"][1], out
            assert not seen and a.group is None and a.hold is not None and a.hold["tries"] == H.TRIES
        finally:
            la.close(); lb.close()


def _wired():
    from clipbridge import proto as P
    wires = {}
    x = P.QueuePipe(lambda f: wires["y"].feed(f), "network")
    y = P.QueuePipe(lambda f: wires["x"].feed(f), "network")
    wires["x"], wires["y"] = x, y
    return x, y


def test_the_number_in_key_pairing_cannot_be_steered():
    """Both signing keys are fixed before the joiner opens its commitment. A side that shows one key and then signs
    with another (which is how the number could be chosen before) is caught, on either side."""
    import json
    from clipbridge import proto as P
    tmp = tempfile.mkdtemp()
    sj, sv, sx = (Store(os.path.join(tmp, n + ".json"), n, "linux") for n in ("j", "v", "x"))
    ikey, sid_j, sid_v = os.urandom(32), os.urandom(7), os.urandom(7)
    # honest on both sides: the same number
    x, y = _wired()
    box = {}
    hv = P.KeyInviter(y, ikey, sid_j, sid_v, sv.me, sv.sign)
    t = threading.Thread(target=lambda: box.__setitem__("v", hv.start()), daemon=True); t.start()
    hj = P.KeyJoiner(x, ikey, sid_j, sid_v, sj.me, sj.sign)
    assert hj.start() == (t.join(5), box["v"])[1] and len(box["v"]) == 6
    # a bare 27 from the path doesn't count; the joiner's own does
    y.feed(b"\x27")
    bundle = {"group_id": "g", "secret": "s", "members": [], "removed": {}}
    assert hv.approve(bundle, timeout=1) is False
    t = threading.Thread(target=lambda: box.__setitem__("ok", hv.approve(bundle, timeout=3)), daemon=True); t.start()
    assert x.recv(3)[0] == 0x25 and hj.finish(3)["group_id"] == "g"
    t.join(5)
    assert box["ok"] is True
    # an inviter that holds the invite key, shows one signing key in 4D and signs with another in 24
    x, y = _wired()
    err = {}

    def joiner():
        try:
            P.KeyJoiner(x, ikey, sid_j, sid_v, sj.me, sj.sign).start()
        except Exception as e:
            err["j"] = str(e)
    t = threading.Thread(target=joiner, daemon=True); t.start()
    f = y.recv(5); commit = f[1:33]
    e, n = C.Key(), os.urandom(16)
    y.send(b"\x4d" + e.pub + n + sv.sign.pub)
    r = y.recv(5); eJ, nJ, spJ = r[1:66], r[66:82], r[82:]
    th = P._key_th(sid_j, sid_v, commit, e.pub, n, sv.sign.pub, eJ, nJ, spJ)
    k = C.hkdf(e.dh(eJ), ikey, th, 64)
    y.recv(5)
    me = dict(sx.me, sig=C.b64(sx.sign.sign(b"CB1 key V" + th)))                # another identity, well signed
    y.send(b"\x24" + C.seal(k[32:], 0, json.dumps(me, separators=(",", ":")).encode()))
    t.join(5)
    assert err.get("j") == "not the identity it showed first"
    # a joiner that commits to one signing key and signs with another
    x, y = _wired()
    hv = P.KeyInviter(y, ikey, sid_j, sid_v, sv.me, sv.sign)

    def inviter():
        try:
            hv.start()
        except Exception as e:
            err["v"] = str(e)
    t = threading.Thread(target=inviter, daemon=True); t.start()
    e, n = C.Key(), os.urandom(16)
    commit = P._key_commit(e.pub, n, sj.sign.pub)
    x.send(b"\x4f" + commit + C.hmac256(ikey, b"CB1 key" + commit))
    r = x.recv(5); eV, nV, spV = r[1:66], r[66:82], r[82:]
    x.send(b"\x4e" + e.pub + n + sj.sign.pub)
    th = P._key_th(sid_j, sid_v, commit, eV, nV, spV, e.pub, n, sj.sign.pub)
    k = C.hkdf(e.dh(eV), ikey, th, 64)
    me = dict(sx.me, sig=C.b64(sx.sign.sign(b"CB1 key J" + th)))
    x.send(b"\x24" + C.seal(k[:32], 0, json.dumps(me, separators=(",", ":")).encode()))
    t.join(5)
    assert err.get("v") == "not the identity it committed to"
    # without the invite key nothing is answered, and a caller with the earlier exchange is told apart
    for first, why in ((b"\x4f" + bytes(64), "wrong key"), (b"\x21" + bytes(64), P.OLDER)):
        x, y = _wired()
        hv = P.KeyInviter(y, ikey, sid_j, sid_v, sv.me, sv.sign)
        x.send(first)
        try:
            hv.start(); assert False
        except P.ProtoError as e2:
            assert str(e2) == why


def test_hold_tracker():
    from clipbridge import hold as H
    t = H.Tracker()
    t.key_down(6, 1.0); t.key_down(6, 1.1)
    assert t.key_up(6, 2.5) == ([6], 1500)
    t.key_down(4, 1.0); t.key_down(8, 1.2)               # two keys: timed from the second one down
    assert t.key_up(4, 2.2) == ([4, 8], 1000) and t.key_up(8, 2.3) is None
    t.key_down(4, 1.0); t.key_down(8, 1.2); t.key_down(9, 1.3)      # a third spoils it until all are up
    assert t.key_up(9, 2.0) is None and t.key_up(4, 2.0) is None and t.key_up(8, 2.0) is None
    t.key_down(6, 3.0)
    assert t.key_up(6, 4.0) == ([6], 1000)
    # one key and two keys never share a secret
    assert not set(H.candidates([6], 1500)) & set(H.candidates([6, 7], 1500))


def test_hold_secret():
    from clipbridge import hold as H
    # holds less than a step apart always share a candidate; keys are order-free
    for d in range(500, 4000, 7):
        for e in (d - 290, d + 290, d):
            if e >= 500:
                assert set(H.candidates([0x21, 0x24], d)) & set(H.candidates([0x24, 0x21], e))
    x, y = H.Speke(b"pw"), H.Speke(b"pw")
    assert x.shared(y.pub) == y.shared(x.pub)
    assert H.Speke(b"pw").shared(H.Speke(b"other").pub) != H.Speke(b"other").shared(H.Speke(b"pw").pub)
    for bad in (b"\x00" * 256, (H.P - 1).to_bytes(256, "big"), b"\x01" * 255):
        try:
            x.shared(bad); assert False
        except ValueError:
            pass


def test_hold_tracker():
    from clipbridge import hold as H
    t = H.Tracker()
    t.key_down(0x21, 0.0); t.key_down(0x24, 0.05); t.key_down(0x24, 0.5)    # auto-repeat ignored
    assert t.key_up(0x24, 2.05) == ([0x21, 0x24], 2000)
    assert t.key_up(0x21, 2.06) is None
    t.key_down(0x21, 3.0); t.key_down(0x24, 3.0); t.key_down(0x25, 3.1)       # a third key spoils it
    assert t.key_up(0x25, 4.0) is None and t.key_up(0x21, 4.0) is None and t.key_up(0x24, 4.0) is None
    t.key_down(0x10, 5.0); t.key_down(0x11, 5.2)
    assert t.key_up(0x10, 6.2) == ([0x10, 0x11], 1000)


def test_hold_bluetooth_ids():
    from clipbridge import hold as H
    sid = bytes(range(7))
    u = H.presence_uuid(1, sid)
    assert H.parse_presence(u) == (1, sid) and H.parse_presence(H.pair_uuid(sid, b"x" * 7)) is None
    assert H.pair_uuid(sid, b"x" * 7) == H.pair_uuid(b"x" * 7, sid)
    tmp = tempfile.mkdtemp()
    e = Engine(Store(os.path.join(tmp, "s.json"), "s", "linux"), FakeClip(), UI())
    e.open_hold()
    e.hold_seen(0, sid)                         # over Bluetooth
    e.hold_seen(0, sid, ("10.0.0.5", 47866))    # the same machine over the network: still one
    e.hold_seen(0, e.hold["sid"])               # ourselves: never counted
    r = e.hold_ready()
    assert len(r) == 1 and r[0]["addr"] == ("10.0.0.5", 47866) and r[0]["ble"]
    assert H.parse_presence(e.hold_ble_uuid()) == (0, e.hold["sid"])


def test_preview_facts():
    """What the paperclip's hover says about a copy (the same on the Mac and Windows)."""
    from clipbridge import preview as V
    f = V.FileFacts([("a/1.jpg", 10, 0), ("a/2.jpg", 10, 0), ("b.pdf", 3000000, 0)], ["a"])
    assert f.title == "3 files, 1 folder, 2.9 MB" and f.pictures == 2 and f.first_picture == 0 and f.rows[0][0] == "b.pdf"
    f = V.FileFacts([(f"Race day/p{i}.jpg", 1, 0) for i in range(142)] + [("Race day/v.mov", 5, 0), ("Race day/x", 1, 0)], ["Race day"])
    assert f.title == "Race day" and f.line == "144 files, 148 bytes\n142 photos, 1 video, 1 other", f.line
    assert V.kind_name("a/B.HEIC") == "HEIC photo" and V.kind_name("x") == "file" and V.kind_name("r.pdf") == "PDF"
    t = V.TextFacts("https://www.macsboost.com/a?b=1\n")
    assert (t.site, t.rest) == ("macsboost.com", "/a?b=1")
    assert V.TextFacts("a\r\nb").count == "3 characters, 2 lines" and V.TextFacts("see https://x.com now").site is None
    assert V.status(False, 40 << 20, "Office PC", True, 1 << 20, None) == "Sent when you paste, about 40 s"
    assert V.status(False, 1, "Office PC", False, 0, None) == "Office PC isn't connected"
    assert V.status(False, 3 << 30, "Office PC", True, 0, 1 << 30) == "Not enough room on this disk: needs 3.0 GB"
    said = []
    look = V.CopyLook(lambda **k: said.append(k["what"]))
    look.coming(V.text_mark("hello\nthere"), V.CopyPreview("Office PC", text=V.TextFacts("hello\nthere")))
    look.landed()
    assert look.shown(True).tag == "ClipBridge \u00b7 Office PC"
    assert look.kept(V.text_mark("hello\r\nthere"), True), "put back by a clipboard manager: still green"
    look.preview.at -= 121
    assert look.shown(True) is None, "the radar again after 2 minutes"
    assert not look.kept(V.text_mark("other"), True) and said == ["green on", "green off"]


def test_large_files_only_when_pasted():
    """Offered files are listed with nothing fetched; the paste (cp, from the private folder) fetches them, through a
    lost link too; an indexer's read, a listing and a canceled paste don't."""
    import pytest
    import shutil
    import subprocess
    from clipbridge import lazyfiles
    if not lazyfiles.available():
        pytest.skip("no FUSE here")
    tmp = tempfile.mkdtemp()
    a, ca, ua, la = make("lazy-a", tmp)
    b, cb, ub, lb = make("lazy-b", tmp)
    z = None
    try:
        assert b.join(a.start_invite(), lambda *x: None) == "ok"
        assert wait(lambda: b.session_for(a.me["id"], "network") and a.session_for(b.me["id"], "network"))
        tree = os.path.join(tmp, "Big one")
        os.makedirs(os.path.join(tree, "empty"))
        blob = os.urandom(24 * 1024 * 1024)
        for n, d in (("film.mov", blob), ("h\u00e9llo.txt", b"hello"), ("nothing", b"")):
            with open(os.path.join(tree, n), "wb") as f:
                f.write(d)
        a.clipboard_paths([tree], eager_max=0)
        assert wait(lambda: isinstance(cb.text, tuple) and cb.text[0] == "offer")
        _, meta, man = cb.text
        from clipbridge.engine import parse_manifest, top_level
        m = parse_manifest(man)
        began = []
        try:
            z = lazyfiles.LazyOffer(b, meta, man, m[0], m[1], os.path.join(tmp, "2026-12-28 10.00.00"), started=began.append)
        except OSError as ex:
            pytest.skip(f"FUSE can't mount here: {ex}")
        src = z.paths(top_level(*m))[0]
        assert sorted(os.listdir(src)) == ["empty", "film.mov", "h\u00e9llo.txt", "nothing"]
        assert os.path.getsize(os.path.join(src, "film.mov")) == len(blob)
        # an indexer reading them (by its name) is refused, and starts nothing
        ix = os.path.join(tmp, "tracker-extract")
        shutil.copy(shutil.which("cat"), ix)
        assert subprocess.run([ix, os.path.join(src, "film.mov")], capture_output=True).returncode != 0
        time.sleep(0.5)
        assert not began and not [t for t in b.transfers.values() if t.kind == "files"], "listing and indexing fetch nothing"
        # the paste, with the link lost half-way
        real, cut = b._fetch_chunk, {"n": 0}

        def chunk(sess, at, d):
            cut["n"] += 1
            real(sess, at, d)
            if cut["n"] == 5:
                sess.close()
            if cut["n"] == 9:                        # a new copy on either machine doesn't stop a transfer that is running
                threading.Thread(target=lambda: (ca.user_copies("copied on the sender meanwhile"), cb.user_copies("and here"))).start()
        b._fetch_chunk = chunk
        out = os.path.join(tmp, "Desktop")
        os.makedirs(out)
        r = subprocess.run(["cp", "-r", src, out], capture_output=True, timeout=60)
        assert r.returncode == 0, r.stderr
        with open(os.path.join(out, "Big one", "film.mov"), "rb") as f:
            assert f.read() == blob
        with open(os.path.join(out, "Big one", "h\u00e9llo.txt"), "rb") as f:
            assert f.read() == b"hello"
        assert os.path.isdir(os.path.join(out, "Big one", "empty")) and len(began) == 1 and cut["n"] > 5
        assert subprocess.run(["cp", "-r", src, os.path.join(tmp, "again")], capture_output=True, timeout=30).returncode == 0
        assert len(began) == 1, "a second paste fetches nothing again"
        z.close()
        assert not os.path.exists(z.mount)
        # canceled in ClipBridge: the paste stops with an error rather than a broken file; pasting again goes on
        b._recent = []
        b._fetch_chunk = lambda sess, at, d: (time.sleep(0.05), real(sess, at, d))[1]
        z = lazyfiles.LazyOffer(b, meta, man, m[0], m[1], os.path.join(tmp, "2026-12-28 11.00.00"), started=began.append)
        src = z.paths(top_level(*m))[0]
        p = subprocess.Popen(["cp", "-r", src, os.path.join(tmp, "third")], stderr=subprocess.PIPE)
        assert wait(lambda: len(began) == 2 and began[1].done_bytes > 0)
        began[1].cancelled = True
        assert p.wait(20) != 0 and len(began) == 2
        b._fetch_chunk = real
        time.sleep(2.2)
        assert subprocess.run(["cp", "-r", src, os.path.join(tmp, "fourth")], capture_output=True, timeout=60).returncode == 0
        with open(os.path.join(tmp, "fourth", "film.mov"), "rb") as f:
            assert f.read() == blob
    finally:
        if z:
            z.close()
        a.stop() if hasattr(a, "stop") else None
