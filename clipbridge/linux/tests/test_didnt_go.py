"""December 2026: when a copy didn't go across, the engine says so (Engine.not_delivered), so that a paste of old
content on another machine never comes as a surprise. Real engines over the virtual wire of netsim.py.

The rules, the same in all four cores:
  too big for bluetooth / needs the network / over the limit   this core didn't send it on that link: said at once
  failed (the transfer broke), gone (linked in the 2 minutes before the copy, not now)   said after 5 seconds,
      and no longer once the copy does arrive
  broke off   the same, on the machine a copy was coming to
  never: a member not linked for longer, a secret copy, the same copy again
  it ends with the next copy made here or arriving, when the person has looked, or 2 minutes after the copy."""
import os
import sys
import tempfile
import time

import pytest

sys.path.insert(0, os.path.dirname(__file__))
from netsim import GOOD_BLE, GOOD_WIFI, SLOW_WIFI, Redialer, make, pair, wait

import clipbridge.engine as E

GRACE = 1.0


@pytest.fixture
def three(monkeypatch):
    """alpha paired with bravo and charlie, no links yet. The 5 seconds are 1 here."""
    monkeypatch.setattr(E, "NOT_DELIVERED_GRACE", GRACE)
    tmp = tempfile.mkdtemp()
    a, ca, ua = make("alpha", tmp)
    b, cb, _ = make("bravo", tmp)
    c, cc, _ = make("charlie", tmp)
    assert pair(a, b) and pair(a, c), "pairing over a clean link"
    assert wait(lambda: len(a.members()) == 2 and b.members() and c.members())
    for e in (a, b, c):
        e._unlinked.clear()                 # pairing isn't "linked a moment ago"
    dialers = []
    yield a, ca, b, cb, c, cc, dialers
    for d in dialers:
        d.stop()


def said(e):
    r = e.not_delivered()
    return None if r is None else (r["direction"], sorted((p["name"], p["why"]) for p in r["peers"]))


def linked(a, b, kind=None):
    return a.has_session(b.me["id"], kind) and b.has_session(a.me["id"], kind)


def test_too_big_for_bluetooth_is_said_at_once_and_names_only_that_machine(three):
    a, ca, b, cb, c, cc, ds = three
    ds += [Redialer(a, b, "network", GOOD_WIFI), Redialer(a, c, "bluetooth", GOOD_BLE)]
    assert wait(lambda: linked(a, b, "network") and linked(a, c, "bluetooth"), 10)
    ca.user_copies("small")
    assert wait(lambda: cb.text == cc.text == "small")
    assert said(a) is None
    big = "0123456789abcdef" * (E.LIMIT_BLUETOOTH // 16 + 1)
    ca.user_copies(big)
    assert said(a) == ("out", [("charlie", "too big for bluetooth")]), "at once, before anything is pasted elsewhere"
    r = a.not_delivered()
    assert r["kind"] == "text" and r["size"] == len(big) and r["id"] == a.latest["meta"]["id"]
    assert wait(lambda: cb.text == big, 20) and cc.text == "small", "it reached bravo, and not charlie"
    assert said(a) == ("out", [("charlie", "too big for bluetooth")])
    assert any(l.get("what") == "didn't go across" and l.get("note") == "too big for bluetooth" for l in a.log_lines)
    # the next copy made here ends it
    ca.user_copies("small again")
    assert wait(lambda: cb.text == cc.text == "small again") and said(a) is None


def test_a_machine_that_just_went_counts_after_the_grace_and_not_once_the_copy_catches_up(three):
    a, ca, b, cb, c, cc, ds = three
    d = Redialer(a, b, "network", GOOD_WIFI)
    ds.append(d)
    assert wait(lambda: linked(a, b), 10)
    ca.user_copies("one")
    assert wait(lambda: cb.text == "one")
    d.set_up(False)
    assert wait(lambda: not a.has_session(b.me["id"]) and not b.has_session(a.me["id"]), 5)
    ca.user_copies("while bravo was away")
    assert said(a) is None, "not in the first moments: the link may be right back"
    time.sleep(GRACE + 0.3)
    assert said(a) == ("out", [("bravo", "gone")]), "charlie, never linked, isn't named"
    d.set_up(True)
    assert wait(lambda: cb.text == "while bravo was away", 10), "caught up on linking again"
    assert wait(lambda: said(a) is None, 3), "and then nothing is wrong any more"


def test_a_machine_not_linked_for_longer_never_counts(three):
    a, ca, b, cb, c, cc, ds = three
    ca.user_copies("alone")                         # nobody was ever linked: a laptop used by itself
    a._unlinked[b.me["id"]] = time.time() - E.CATCH_UP - 5      # and one that went more than 2 minutes ago
    ca.user_copies("still alone")
    time.sleep(GRACE + 0.3)
    assert said(a) is None
    assert not any(l.get("what") == "didn't go across" for l in a.log_lines)


def test_a_transfer_that_breaks_is_said_on_both_machines_until_it_arrives(three):
    a, ca, b, cb, c, cc, ds = three
    d = Redialer(a, b, "network", SLOW_WIFI)
    ds.append(d)
    assert wait(lambda: linked(a, b), 10)
    big = ("0123456789abcdef" * 64 + "\n") * 1450       # 1.5 MB at 1 MB/s
    ca.user_copies(big)
    assert wait(lambda: any(t.direction == "recv" and t.fraction > 0.3 for t in b.transfers.values()), 10)
    d.set_up(False)
    assert wait(lambda: not a.has_session(b.me["id"]) and not b.has_session(a.me["id"]), 5)
    assert said(a) is None and said(b) is None, "not yet"
    assert wait(lambda: said(a) == ("out", [("bravo", "failed")]), GRACE + 3), said(a)
    assert wait(lambda: said(b) == ("in", [("alpha", "broke off")]), GRACE + 3), said(b)
    assert cb.text != big
    d.set_up(True)
    assert wait(lambda: cb.text == big, 20), "caught up whole"
    assert wait(lambda: said(a) is None and said(b) is None, 3)


def test_secret_looked_at_two_minutes_and_a_copy_from_elsewhere(three):
    a, ca, b, cb, c, cc, ds = three
    ds.append(Redialer(a, c, "bluetooth", GOOD_BLE))
    assert wait(lambda: linked(a, c, "bluetooth"), 10)
    big = "0123456789abcdef" * (E.LIMIT_BLUETOOTH // 16 + 1)
    # a password, however big, is not sent and is nobody's surprise
    a.local_change_started()
    a.clipboard_changed(big, secret=True)
    assert said(a) is None
    # a copy arriving from another machine is the newest now: what didn't go is behind it.
    # (One unsent copy only before it: charlie isn't told alpha's counter for a copy it never gets, so after two
    # of them its next copy would be dropped here as old. That is older than this change and not part of it.)
    ca.user_copies("small")
    assert wait(lambda: cc.text == "small")
    ca.user_copies(big + "0")
    assert said(a) == ("out", [("charlie", "too big for bluetooth")])
    time.sleep(0.05)
    cc.user_copies("from charlie")
    assert wait(lambda: ca.text == "from charlie"), [l.get("what") for l in a.log_lines[-6:]]
    assert said(a) is None
    # the person looked (the hover opened): it goes
    ca.user_copies(big + "1")
    assert said(a) == ("out", [("charlie", "too big for bluetooth")])
    a.not_delivered_seen()
    assert said(a) is None
    # the same copy again isn't a new copy, and says nothing new
    ca.user_copies(big + "1")
    assert said(a) is None
    # 2 minutes after the copy it goes by itself
    ca.user_copies(big + "2")
    assert said(a) is not None
    a._und["at"] -= E.CATCH_UP + 1
    assert said(a) is None
