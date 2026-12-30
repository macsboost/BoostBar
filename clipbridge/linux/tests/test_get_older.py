"""December 2026 (PROTOCOL.md section 9b): a copy older than 2 minutes can still be fetched by hand.

Everything that happens by itself keeps its 2 minutes. A machine that links later is only told that a copy exists;
the person presses Get, and only then is it sent. Real engines over the virtual wire of netsim.py; the 2 minutes are
1 second here."""
import os
import sys
import tempfile
import time

import pytest

sys.path.insert(0, os.path.dirname(__file__))
from netsim import GOOD_BLE, GOOD_WIFI, Redialer, make, pair, wait, whats

import clipbridge.engine as E


@pytest.fixture
def two(monkeypatch):
    monkeypatch.setattr(E, "CATCH_UP", 1.0)
    tmp = tempfile.mkdtemp()
    a, ca, _ = make("alpha", tmp)
    b, cb, _ = make("bravo", tmp)
    assert pair(a, b)
    assert wait(lambda: a.members() and b.members())
    time.sleep(0.05)                                 # a copy counts as made after bravo joined from the next millisecond
    dialers = []
    yield a, ca, b, cb, dialers, tmp
    for d in dialers:
        d.stop()


def linked(a, b, kind=None):
    return a.has_session(b.me["id"], kind) and b.has_session(a.me["id"], kind)


def old_copy_then_link(a, ca, b, ds, text="made a while ago", profile=GOOD_WIFI, kind="network"):
    ca.user_copies(text)
    assert wait(lambda: a.latest and a.latest["data"] == text.encode())
    time.sleep(1.3)                                  # older than the "2 minutes"
    ds.append(Redialer(a, b, kind, profile))
    assert wait(lambda: linked(a, b, kind), 10)


def test_an_older_copy_is_only_announced_and_get_brings_it(two):
    a, ca, b, cb, ds, _ = two
    old_copy_then_link(a, ca, b, ds)
    assert wait(lambda: b.older_offer() is not None)
    o = b.older_offer()
    assert (o["name"], o["kind"], o["size"]) == ("alpha", "text", len("made a while ago")) and o["age"] >= 1.0
    time.sleep(0.3)
    assert cb.text != "made a while ago", "nothing arrives by itself"
    assert b.get_older().startswith("Getting it from alpha")
    assert wait(lambda: cb.text == "made a while ago")
    assert b.older_offer() is None
    # and the order still works both ways afterwards
    cb.user_copies("bravo answers")
    assert wait(lambda: ca.text == "bravo answers")
    ca.user_copies("alpha again")
    assert wait(lambda: cb.text == "alpha again")


def test_no_offer_once_the_clipboard_there_moved_on(two):
    a, ca, b, cb, ds, _ = two
    old_copy_then_link(a, ca, b, ds)
    assert wait(lambda: b.older_offer() is not None)
    a.clipboard_changed("a password", secret=True)   # something that isn't shared is on alpha's clipboard now
    assert wait(lambda: b.older_offer() is None)
    assert b.get_older() == "That copy is no longer there."
    assert cb.text != "made a while ago"


def test_get_after_the_copy_went_is_refused(two):
    a, ca, b, cb, ds, _ = two
    old_copy_then_link(a, ca, b, ds)
    assert wait(lambda: b.older_offer() is not None)
    with a.lock:
        a._other_here = True                         # gone there, and the note about it lost on the way
    b.get_older()
    assert wait(lambda: b.older_offer() is None)
    assert whats(a, "get refused") and cb.text != "made a while ago"


def test_only_the_later_of_two_older_copies_is_offered(two):
    a, ca, b, cb, ds, _ = two
    cb.user_copies("bravo's own, later")             # made after alpha's, while apart
    ca.user_copies("made a while ago")
    time.sleep(0.05)
    cb.user_copies("bravo's own, later still")
    time.sleep(1.3)
    ds.append(Redialer(a, b, "network", GOOD_WIFI))
    assert wait(lambda: linked(a, b, "network"), 10)
    time.sleep(0.4)
    assert b.older_offer() is None, "bravo has a copy made after alpha's"
    o = a.older_offer()
    assert o and o["name"] == "bravo", "and alpha can get bravo's"
    a.get_older()
    assert wait(lambda: ca.text == "bravo's own, later still")


def test_older_than_an_hour_is_not_told(two, monkeypatch):
    a, ca, b, cb, ds, _ = two
    monkeypatch.setattr(E, "OLDER_MAX", 1.1)
    old_copy_then_link(a, ca, b, ds)
    time.sleep(0.4)
    assert b.older_offer() is None and not whats(b, "older copy")


def test_a_machine_that_joined_after_the_copy_is_told_nothing(two):
    a, ca, b, cb, ds, tmp = two
    ca.user_copies("made before charlie joined")
    time.sleep(0.2)
    c, cc, _ = make("charlie", tmp)
    assert pair(a, c)
    assert wait(lambda: len(a.members()) == 2 and c.members())
    time.sleep(1.3)
    ds.append(Redialer(a, c, "network", GOOD_WIFI))
    assert wait(lambda: linked(a, c, "network"), 10)
    time.sleep(0.4)
    assert c.older_offer() is None and not whats(c, "older copy")
    assert cc.text != "made before charlie joined"


def test_a_copy_too_big_for_the_link_still_passes_its_number_on(two):
    """Found December 29: after copies that weren't sent (too big for Bluetooth), the other machine's next copy was
    dropped as old, because it never learned their numbers."""
    a, ca, b, cb, ds, _ = two
    ds.append(Redialer(a, b, "bluetooth", GOOD_BLE))
    assert wait(lambda: linked(a, b, "bluetooth"), 10)
    big = "0123456789abcdef" * (E.LIMIT_BLUETOOTH // 16 + 1)
    for n in range(3):
        ca.user_copies(big + str(n))
        assert wait(lambda: a.latest and a.latest["data"] == (big + str(n)).encode())
        time.sleep(0.1)
    assert wait(lambda: b.group.get("ctr", 0) >= a.applied[0]), "bravo learned the numbers of copies it wasn't sent"
    assert b.older_offer() is None, "too big for this link: nothing to get"
    cb.user_copies("bravo's next copy")
    assert wait(lambda: ca.text == "bravo's next copy"), "not dropped as old"
