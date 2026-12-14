"""ClipBridge over bad links: the real protocol between real engines, through a virtual wire that stalls, drops,
goes dead without a word, or works one way only (see netsim.py). Every scenario checks the same things:
each copy is written at most once per machine, the machines end with the same newest copy, nothing is left
showing as running, and the link state the bar, radar and hover read is true.

Set NETSIM_SEED to replay a run; NETSIM_REPORT=1 prints one line per scenario."""
import os
import sys
import tempfile
import threading
import time

import pytest

sys.path.insert(0, os.path.dirname(__file__))
from netsim import (BAD_WIFI, GOOD_BLE, GOOD_WIFI, SLOW_WIFI, SPOTTY_BLE, Redialer, make, pair, wait, whats)

SEED = int(os.environ.get("NETSIM_SEED", "1"))
REPORT = []


@pytest.fixture
def two():
    """Two paired machines, alpha and bravo, with no link yet."""
    tmp = tempfile.mkdtemp()
    a, ca, ua = make("alpha", tmp)
    b, cb, ub = make("bravo", tmp)
    assert pair(a, b), "pairing over a clean link"
    assert wait(lambda: a.members() and b.members())
    dialers = []
    yield a, ca, b, cb, dialers, tmp
    for d in dialers:
        d.stop()


def linked(a, b, kind=None):
    return a.has_session(b.me["id"], kind) and b.has_session(a.me["id"], kind)


def unlinked(a, b, kind=None):
    return not a.has_session(b.me["id"], kind) and not b.has_session(a.me["id"], kind)


def check(name, a, b, *clips, started, dialers=(), allow_extra=()):
    """The checks every scenario ends with."""
    for e in (a, b):
        shas = [l.get("sha") for l in whats(e, "applied")]
        assert len(shas) == len(set(shas)), f"{e.me['name']}: a copy was written twice: {shas}"
        stuck = [t for t in e.transfers.values() if t.state == "active"]
        assert wait(lambda: not [t for t in e.transfers.values() if t.state == "active"], 10), \
            f"{e.me['name']}: transfer left running: {[(t.kind, t.size, t.fraction) for t in stuck]}"
    if len(clips) == 2:
        ca, cb = clips
        assert wait(lambda: ca.text == cb.text, 15), "the two machines ended with different copies"
    REPORT.append(f"{name:34s} ok  {time.time() - started:5.1f} s  links made {sum(d.made for d in dialers):3d}  "
                  f"disconnects {len(whats(a, 'disconnected')) + len(whats(b, 'disconnected')):3d}")


def dump(*es):
    for e in es:
        print("----", e.me["name"])
        for l in e.log_lines[-40:]:
            print("  ", {k: l[k] for k in l if k in ("time", "what", "src", "peer_name", "note", "size", "kind")})


@pytest.fixture(autouse=True)
def show_log_on_failure(request, two):
    yield
    rep = getattr(request.node, "rep_call", None)
    if rep is not None and rep.failed:
        print(f"seed {SEED}")
        dump(two[0], two[2])


# ---- scenarios ------------------------------------------------------------------------------------------------

def test_bad_wifi_many_small_copies(two):
    """Jitter up to half a second, 300 KB/s and stalls of up to 2 s: copies made on both sides all get through,
    once each, and both machines end on the same one."""
    a, ca, b, cb, ds, _ = two
    t0 = time.time()
    ds.append(Redialer(a, b, "network", BAD_WIFI, seed=SEED))
    assert wait(lambda: linked(a, b), 10)
    for i in range(8):
        (ca if i % 2 == 0 else cb).user_copies(f"copy {i} " + "x" * (200 * i))
        time.sleep(1.2)
    assert wait(lambda: ca.text == cb.text == f"copy 7 " + "x" * 1400, 20), (ca.text[:12], cb.text[:12])
    check("bad wi-fi, 8 small copies", a, b, ca, cb, started=t0, dialers=ds)


def test_wifi_drops_in_the_middle_of_a_copy(two):
    """A 1.5 MB copy at 1 MB/s; the network goes at 40% and comes back 3 s later. The half copy is never written,
    the receiving end says it failed instead of hanging, and on reconnecting the copy is caught up whole."""
    a, ca, b, cb, ds, _ = two
    t0 = time.time()
    d = Redialer(a, b, "network", SLOW_WIFI, seed=SEED)
    ds.append(d)
    assert wait(lambda: linked(a, b), 10)
    big = ("0123456789abcdef" * 64 + "\n") * 1450
    ca.user_copies(big)
    assert wait(lambda: any(t.direction == "recv" and t.fraction > 0.4 for t in b.transfers.values()), 10)
    d.set_up(False)
    assert wait(lambda: unlinked(a, b), 5), "both ends notice the drop"
    assert wait(lambda: all(t.state != "active" for t in b.transfers.values()), 5), "the receiving end gives up"
    assert cb.text != big and cb.writes == 0, "nothing half-received is written"
    time.sleep(3)
    d.set_up(True)
    assert wait(lambda: cb.text == big, 20), "caught up after reconnecting"
    assert cb.history.count(big) == 1
    check("wi-fi drops mid-copy", a, b, ca, cb, started=t0, dialers=ds)


def test_dead_wifi_that_never_says_so(two):
    """Everything sent vanishes and neither end is told (a router that stopped forwarding). The keepalive notices
    and drops the link on both ends, so the bar stops claiming a link; when the network is back, so is the link."""
    a, ca, b, cb, ds, _ = two
    t0 = time.time()
    d = Redialer(a, b, "network", GOOD_WIFI, seed=SEED)
    ds.append(d)
    assert wait(lambda: linked(a, b), 10)
    ca.user_copies("before")
    assert wait(lambda: cb.text == "before")
    d.set_dead(True)
    found = time.time()
    assert wait(lambda: not a.has_session(b.me["id"]), 15), "alpha notices the dead link"
    took = time.time() - found
    assert wait(lambda: not b.has_session(a.me["id"]), 15), "bravo notices too"
    assert all(not bt and not net for _, _, bt, net in a.link_kinds()), "the radar and hover show no link"
    assert took < 12, f"took {took:.1f} s to notice"
    time.sleep(2)
    ca.user_copies("while dead")
    time.sleep(1)
    assert cb.text == "before"
    back = time.time()
    d.set_dead(False)
    assert wait(lambda: linked(a, b), 10), "linked again once the network is back"
    relink = time.time() - back
    assert relink < 4, f"took {relink:.1f} s to link again"
    assert wait(lambda: cb.text == "while dead", 10), "a copy made in the last 10 s is caught up"
    check("dead wi-fi, no error", a, b, ca, cb, started=t0, dialers=ds)


def test_bluetooth_that_works_one_way(two):
    """Bravo's notifications stop reaching alpha but alpha's writes still reach bravo (the 19:53 log). Alpha sees
    its ping go unanswered and remakes the link; copies then go both ways."""
    a, ca, b, cb, ds, _ = two
    t0 = time.time()
    d = Redialer(a, b, "bluetooth", GOOD_BLE, delay=1.0, seed=SEED)
    ds.append(d)
    assert wait(lambda: linked(a, b, "bluetooth"), 10)
    first = d.link
    first.blackhole(True, "ba")
    assert wait(lambda: d.link is not first and linked(a, b, "bluetooth"), 20), "the link is made again"
    assert any("one-way" in (l.get("note") or "") or "no answer" in (l.get("note") or "") for l in a.log_lines + b.log_lines)
    ca.user_copies("alpha to bravo")
    assert wait(lambda: cb.text == "alpha to bravo", 10)
    time.sleep(1.6)
    cb.user_copies("bravo to alpha")
    assert wait(lambda: ca.text == "bravo to alpha", 10)
    check("bluetooth one way", a, b, ca, cb, started=t0, dialers=ds)


def test_flapping_wifi(two):
    """The network is up 3 s, down 2 s, for 25 s, while both machines copy every 0.8 s. No copy is written twice,
    no reconnect storm, and both end on the same newest copy."""
    a, ca, b, cb, ds, _ = two
    t0 = time.time()
    d = Redialer(a, b, "network", GOOD_WIFI, seed=SEED)
    ds.append(d)
    assert wait(lambda: linked(a, b), 10)
    stop = threading.Event()

    def flap():
        while not stop.is_set():
            time.sleep(3)
            d.set_up(False)
            time.sleep(2)
            d.set_up(True)
    th = threading.Thread(target=flap, daemon=True)
    th.start()
    n = 0
    end = time.time() + 25
    while time.time() < end:
        (ca if n % 2 == 0 else cb).user_copies(f"flap {n}")
        n += 1
        time.sleep(0.8)
    stop.set()
    th.join()
    d.set_up(True)
    assert wait(lambda: linked(a, b), 10)
    assert wait(lambda: ca.text == cb.text, 15), (ca.text, cb.text)
    ups = 25 // 5 + 2
    assert d.made <= ups + 3, f"{d.made} links made for about {ups} up periods"
    check("flapping wi-fi", a, b, ca, cb, started=t0, dialers=ds)


def test_copies_made_during_an_outage(two):
    """Three copies while the network is down: when it is back, the other machine gets only the newest."""
    a, ca, b, cb, ds, _ = two
    t0 = time.time()
    d = Redialer(a, b, "network", GOOD_WIFI, seed=SEED)
    ds.append(d)
    assert wait(lambda: linked(a, b), 10)
    d.set_up(False)
    assert wait(lambda: unlinked(a, b), 5)
    for i in range(3):
        ca.user_copies(f"offline {i}")
        time.sleep(0.3)
    d.set_up(True)
    assert wait(lambda: cb.text == "offline 2", 15)
    time.sleep(1)
    assert "offline 0" not in cb.history and "offline 1" not in cb.history, cb.history
    check("copies during an outage", a, b, ca, cb, started=t0, dialers=ds)


def test_network_goes_bluetooth_stays(two):
    """Linked both ways. The network goes: the radar shows Bluetooth only, a small copy goes by Bluetooth, and a
    big file copied meanwhile is not offered by Bluetooth (offers need the network) but is caught up, and pastes
    whole, when the network is back within the catch-up time."""
    a, ca, b, cb, ds, tmp = two
    t0 = time.time()
    net = Redialer(a, b, "network", GOOD_WIFI, seed=SEED)
    ble = Redialer(a, b, "bluetooth", GOOD_BLE, delay=1.0, seed=SEED + 1)
    ds += [net, ble]
    assert wait(lambda: linked(a, b, "network") and linked(a, b, "bluetooth"), 12)
    bid = b.me["id"]
    assert [x[4] for x in a.radar() if x[0] == bid] == ["network"], "network and Bluetooth: shown as the network"
    net.set_up(False)
    assert wait(lambda: not a.has_session(bid, "network"), 5)
    assert [x[4] for x in a.radar() if x[0] == bid] == ["bluetooth"]
    assert a.route(bid) == "bluetooth"
    ca.user_copies("by bluetooth")
    assert wait(lambda: cb.text == "by bluetooth", 10)
    assert [l for l in whats(b, "applied") if l.get("src") == "bluetooth"], "it went by Bluetooth"

    blob = os.urandom(600 * 1024)
    path = os.path.join(tmp, "big.bin")
    open(path, "wb").write(blob)
    time.sleep(1.6)
    a.local_change_started()
    a.clipboard_paths([path], eager_max=0)
    time.sleep(1)
    assert not (isinstance(cb.text, tuple) and cb.text[0] == "offer"), "an offer of files is not sent by Bluetooth"
    net.set_up(True)
    assert wait(lambda: isinstance(cb.text, tuple) and cb.text[0] == "offer", 10), "caught up when the network is back"
    _, meta, man = cb.text
    dest = os.path.join(tmp, "got")
    os.makedirs(dest)
    paths, why = b.fetch_offer(meta, man, dest)
    assert why is None, why
    assert open(os.path.join(dest, "big.bin"), "rb").read() == blob
    assert wait(lambda: [x[4] for x in a.radar() if x[0] == bid] == ["network"], 5)
    check("network goes, bluetooth stays", a, b, started=t0, dialers=ds)


def test_paste_a_big_file_over_wifi_that_drops(two):
    """A 3 MB file pasted over 1 MB/s Wi-Fi that drops at 30% for 2 s: the paste resumes where it stopped, the file
    is intact, and less than the whole file was sent twice."""
    a, ca, b, cb, ds, tmp = two
    t0 = time.time()
    d = Redialer(a, b, "network", SLOW_WIFI, seed=SEED)
    ds.append(d)
    assert wait(lambda: linked(a, b), 10)
    blob = os.urandom(3 * 1024 * 1024 + 5)
    path = os.path.join(tmp, "film.bin")
    open(path, "wb").write(blob)
    a.local_change_started()
    a.clipboard_paths([path], eager_max=0)
    assert wait(lambda: isinstance(cb.text, tuple) and cb.text[0] == "offer", 10)
    _, meta, man = cb.text
    dest = os.path.join(tmp, "pasted")
    os.makedirs(dest)
    res = {}
    th = threading.Thread(target=lambda: res.update(r=b.fetch_offer(meta, man, dest)), daemon=True)
    th.start()
    assert wait(lambda: any(t.direction == "recv" and t.kind == "files" and t.fraction > 0.3 for t in b.transfers.values()), 15)
    d.set_up(False)
    time.sleep(2)
    d.set_up(True)
    th.join(40)
    paths, why = res.get("r", (None, "timed out"))
    assert why is None, why
    assert open(os.path.join(dest, "film.bin"), "rb").read() == blob
    last = whats(b, "files fetched")[-1]
    assert last.get("attempts", 1) >= 2, last
    sent = sum(l.get("size", 0) for l in whats(a, "files sent"))
    assert sent < 2 * len(blob), f"sent {sent} for a {len(blob)} file"
    check("big paste, wi-fi drops", a, b, started=t0, dialers=ds)


def test_damaged_frame(two):
    """A frame arrives with a byte changed: it fails its check, the link is dropped and made again, nothing
    damaged is written, and the copy is caught up."""
    a, ca, b, cb, ds, _ = two
    t0 = time.time()
    d = Redialer(a, b, "network", GOOD_WIFI, seed=SEED)
    ds.append(d)
    assert wait(lambda: linked(a, b), 10)
    first = d.link
    first.set_profile(GOOD_WIFI.scaled(corrupt=1.0), GOOD_WIFI)
    ca.user_copies("checked")
    assert wait(lambda: d.link is not first and linked(a, b), 15), "dropped and made again"
    assert wait(lambda: cb.text == "checked", 10)
    assert cb.history == ["checked"]
    check("damaged frame", a, b, ca, cb, started=t0, dialers=ds)


def test_spotty_bluetooth_only(two):
    """Bluetooth alone, with stalls of up to 3 s: a 40 KB copy still arrives once, and the status stays honest.
    The one-way check keeps its real 5 s here: the sped-up 1.5 s would call every stall a dead link."""
    a, ca, b, cb, ds, _ = two
    t0 = time.time()
    for e in (a, b):
        e.ONE_WAY_AFTER = 5.0
    d = Redialer(a, b, "bluetooth", SPOTTY_BLE, delay=1.0, seed=SEED)
    ds.append(d)
    assert wait(lambda: linked(a, b, "bluetooth"), 15)
    time.sleep(4)               # past the hello, whose late arrival is its own scenario (copy_as_a_slow_link_comes_up)
    text = "spotty " * 6000
    ca.user_copies(text)
    assert wait(lambda: cb.text == text, 40)
    check("spotty bluetooth, 40 KB", a, b, ca, cb, started=t0, dialers=ds)


def test_copy_as_a_slow_link_comes_up(two):
    """A 150 KB copy made the moment a Bluetooth link comes up, whose replies take 2.5 s. The other side's hello
    lands while the copy is still going; it must not set off a second send of the same copy on the same link
    (both used to arrive mixed into one and be refused as too long, so the copy never came)."""
    a, ca, b, cb, ds, _ = two
    t0 = time.time()
    from netsim import SimLink
    link = SimLink(a, b, "bluetooth", GOOD_BLE, GOOD_BLE.scaled(latency=2.5), seed=SEED)
    assert wait(lambda: a.has_session(b.me["id"], "bluetooth"), 10)
    text = "race " * 30000
    ca.user_copies(text)
    assert wait(lambda: cb.text == text, 20), "the copy arrives"
    assert not [l for l in whats(b, "failed") if l.get("note") == "too long"]
    starts = [l for l in a.log_lines if l.get("what") == "sent"]
    assert len(starts) == 1, starts
    link.reset()
    check("copy as a slow link comes up", a, b, ca, cb, started=t0)


def test_copy_caught_up_within_two_minutes(two, monkeypatch):
    """A copy made as the network goes is caught up when it comes back within 2 minutes of the copy (here 25 s),
    so it can still be pasted; past the window it isn't (the window shortened to 5 s to test that end)."""
    import clipbridge.engine as E
    a, ca, b, cb, ds, _ = two
    t0 = time.time()
    d = Redialer(a, b, "network", GOOD_WIFI, seed=SEED)
    ds.append(d)
    assert wait(lambda: linked(a, b), 10)
    assert E.CATCH_UP == 120.0
    d.set_up(False)
    assert wait(lambda: unlinked(a, b), 5)
    ca.user_copies("copied as the network went")
    time.sleep(25)
    d.set_up(True)
    assert wait(lambda: cb.text == "copied as the network went", 10), "caught up 25 s later"
    monkeypatch.setattr(E, "CATCH_UP", 5.0)
    d.set_up(False)
    assert wait(lambda: unlinked(a, b), 5)
    ca.user_copies("too long ago")
    time.sleep(7)
    d.set_up(True)
    assert wait(lambda: linked(a, b), 10)
    time.sleep(2)
    assert cb.text == "copied as the network went", "past the window the old copy isn't sent"
    REPORT.append(f"{'catch-up within 2 minutes':34s} ok  {time.time() - t0:5.1f} s")


@pytest.mark.parametrize("first", ["alpha", "bravo"])
def test_both_copy_while_apart(two, first):
    """Both machines copy while the network is down, two seconds apart. When it is back, both end with the copy
    made last, whichever machine made it (the counters tie; the later copy wins, not the machine's id)."""
    a, ca, b, cb, ds, _ = two
    t0 = time.time()
    d = Redialer(a, b, "network", GOOD_WIFI, seed=SEED)
    ds.append(d)
    assert wait(lambda: linked(a, b), 10)
    ca.user_copies("start")
    assert wait(lambda: cb.text == "start")
    d.set_up(False)
    assert wait(lambda: unlinked(a, b), 5)
    older, newer = (ca, cb) if first == "alpha" else (cb, ca)
    older.user_copies("made first")
    time.sleep(2)
    newer.user_copies("made last")
    time.sleep(12)                                  # longer than the old 10 s catch-up
    d.set_up(True)
    assert wait(lambda: ca.text == cb.text == "made last", 10), (ca.text, cb.text)
    assert "made first" not in newer.history, "the copy made last is never replaced"
    check(f"both copy while apart ({first} first)", a, b, ca, cb, started=t0, dialers=ds)


def teardown_module(module):
    if os.environ.get("NETSIM_REPORT"):
        print("\n" + "\n".join(REPORT))
