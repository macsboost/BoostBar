"""December 2026 (PROTOCOL.md section 6b): with exactly one machine ready, Pair on either one goes straight to the
6-digit number. Nobody is paired unless both people say the numbers match. Real engines on the loopback network."""
import os
import sys
import tempfile
import threading
import time

sys.path.insert(0, os.path.dirname(__file__))
from test_core import make, wait

from clipbridge import crypto as C
from clipbridge import proto as P
from clipbridge.store import Store


class Person:
    """Someone at one machine: remembers what the page showed, and answers the number (yes, no, or not at all)."""

    def __init__(self, e, say=True, after=0.0):
        self.e, self.say, self.after = e, say, after
        self.seen, self.out = None, None

    def ask(self, peer, sas, respond):
        self.seen = (peer["name"], sas, self.e.hold_note())
        if self.say is not None:
            threading.Timer(self.after, lambda: respond(self.say)).start()

    def done(self, result, note):
        self.out = (result, note)

    def opens(self):
        self.e.open_hold()
        self.e.hold_listen(self.done, self.ask)
        return self

    def pair(self):
        self.e.hold_pair_one(self.done, self.ask)


def machines(*names):
    tmp = tempfile.mkdtemp()
    return [make(n, tmp) for n in names]


def close(ms):
    for m in ms:
        m[3].close()


def test_pair_goes_straight_to_the_number_and_both_must_agree():
    ms = machines("p-a", "p-b")
    (a, _, _, _), (b, _, _, _) = ms
    try:
        pa, pb = Person(a).opens(), Person(b, after=0.4).opens()
        assert wait(lambda: a.hold_one() and b.hold_one())
        pa.pair()                                       # one press, on one machine
        assert wait(lambda: pa.seen and pb.seen, 10), (pa.out, pb.out)
        assert pa.seen[1] == pb.seen[1] and len(pa.seen[1]) == 6
        assert (pa.seen[0], pb.seen[0]) == ("p-b", "p-a")
        assert wait(lambda: pa.out and pb.out, 10)
        assert pa.out[0] == "paired" and pb.out[0] == "paired", (pa.out, pb.out)
        assert a.group["id"] == b.group["id"] and a.hold is None and b.hold is None
        assert wait(lambda: a.has_session(b.me["id"]) and b.has_session(a.me["id"]))
    finally:
        close(ms)


def test_a_no_on_either_side_pairs_nobody():
    for no in (0, 1):
        ms = machines("n-a", "n-b")
        (a, _, _, _), (b, _, _, _) = ms
        try:
            people = [Person(a, say=(no != 0), after=0.3 if no == 1 else 0.0).opens(),
                      Person(b, say=(no != 1), after=0.3 if no == 0 else 0.0).opens()]
            assert wait(lambda: a.hold_one() and b.hold_one())
            people[1].pair()
            assert wait(lambda: people[0].out and people[1].out, 15), [p.out for p in people]
            assert people[0].out[0] == "closed" and people[1].out[0] == "closed"
            assert len(a.members(include_me=True)) <= 1 and len(b.members(include_me=True)) <= 1
        finally:
            close(ms)


def test_no_answer_on_one_side_pairs_nobody(monkeypatch):
    import clipbridge.hold as H
    monkeypatch.setattr(H, "CONFIRM_SECS", 1.0)
    ms = machines("q-a", "q-b")
    (a, _, _, _), (b, _, _, _) = ms
    try:
        pa, pb = Person(a).opens(), Person(b, say=None).opens()
        assert wait(lambda: a.hold_one() and b.hold_one())
        pa.pair()
        assert wait(lambda: pa.out and pb.out, 30), (pa.out, pb.out)
        assert pa.out[0] == "closed" and pb.out[0] == "closed"
        assert len(a.members(include_me=True)) <= 1 and len(b.members(include_me=True)) <= 1
    finally:
        close(ms)


def test_a_page_that_cannot_show_a_number_unasked_keeps_the_keys():
    ms = machines("k-a", "k-b")
    (a, _, _, _), (b, _, _, _) = ms
    try:
        pa = Person(a).opens()
        b.open_hold()                                   # an older page: it never said how to show a number
        assert wait(lambda: a.hold_one() and b.hold_one())
        pa.pair()
        assert wait(lambda: pa.out, 10)
        assert pa.out[0] == "miss" and "number key" in pa.out[1], pa.out
        assert a.hold is not None and a.hold["tries"] == 20, "the page stays open, and no try is lost"
        assert b.group is None
    finally:
        close(ms)


def test_with_two_machines_ready_there_is_no_pair():
    ms = machines("t-a", "t-b", "t-c")
    (a, _, _, _), (b, _, _, _), (c, _, _, _) = ms
    try:
        pa, pb, pc = Person(a).opens(), Person(b).opens(), Person(c).opens()
        assert wait(lambda: all(len(x.hold_ready()) == 2 for x in (a, b, c)))
        assert a.hold_one() is None and b.hold_one() is None and c.hold_one() is None
        pa.pair()
        assert pa.out and pa.out[0] == "refused" and "number key" in pa.out[1]
        # and a call from a machine that claims to see only this one is refused while this one sees two
        addr = a.hold["peers"][b.hold["sid"]]["addr"]
        pipe = ms[0][3].dial(addr)
        pipe.send(b"\x4a" + bytes([0]) + a.hold["sid"] + b.hold["sid"])
        assert pipe.recv(5) == b"\x44"
        assert pb.seen is None and pc.seen is None
    finally:
        close(ms)


def test_pair_pressed_on_both_at_once_pairs_once():
    ms = machines("b-a", "b-b")
    (a, _, _, _), (b, _, _, _) = ms
    try:
        pa, pb = Person(a, after=0.2).opens(), Person(b, after=0.2).opens()
        assert wait(lambda: a.hold_one() and b.hold_one())
        pa.pair(); pb.pair()
        assert wait(lambda: pa.out and pb.out, 15), (pa.out, pb.out)
        assert pa.out[0] == "paired" and pb.out[0] == "paired", (pa.out, pb.out)
        assert a.group["id"] == b.group["id"] and len(a.members()) == 1 and len(b.members()) == 1
    finally:
        close(ms)


def test_a_machine_in_a_group_brings_the_new_one_in():
    ms = machines("g-a", "g-b", "g-new")
    (a, _, _, _), (b, _, _, _), (n, _, _, _) = ms
    try:
        pa, pb = Person(a).opens(), Person(b).opens()
        assert wait(lambda: a.hold_one() and b.hold_one())
        pa.pair()
        assert wait(lambda: pa.out and pb.out, 10) and pa.out[0] == "paired"
        pa2, pn = Person(a).opens(), Person(n).opens()
        assert wait(lambda: a.hold_one() and n.hold_one())
        pn.pair()                                       # pressed on the new machine
        assert wait(lambda: pa2.out and pn.out, 10), (pa2.out, pn.out)
        assert pn.out[0] == "paired" and n.group["id"] == a.group["id"]
        assert "joins the other one's group" in pn.seen[2] and "It joins your group" in pa2.seen[2]
        assert wait(lambda: len(b.members()) == 2), "bravo hears of the new machine"
    finally:
        close(ms)


# ---- the exchange itself --------------------------------------------------------------------------------------------

def test_the_exchange_gives_both_the_same_number_and_binds_the_screens():
    tmp = tempfile.mkdtemp()
    sj, sv = Store(os.path.join(tmp, "j.json"), "j", "linux"), Store(os.path.join(tmp, "v.json"), "v", "linux")
    wires = {}
    a = P.QueuePipe(lambda f: wires["b"].feed(f), "network")
    b = P.QueuePipe(lambda f: wires["a"].feed(f), "network")
    wires["a"], wires["b"] = a, b
    sid_j, sid_v = os.urandom(7), os.urandom(7)
    box = {}

    def inviter():
        try:
            hs = P.OneInviter(b, sid_j, sid_v, sv.me, sv.sign)
            box["v"] = hs.start()
        except Exception as e:
            box["v_err"] = e
    t = threading.Thread(target=inviter, daemon=True)
    t.start()
    hj = P.OneJoiner(a, sid_j, sid_v, sj.me, sj.sign)
    box["j"] = hj.start()
    t.join(5)
    assert box["j"] == box["v"] and len(box["j"]) == 6
    # the screen ids are part of it: a different pair of screens gives another number even with the same keys
    assert C.sha256(P._one_th(sid_j, sid_v, b"c" * 32, b"e" * 65, b"n" * 16, b"s" * 65, b"E" * 65, b"N" * 16, b"S" * 65)) != \
        C.sha256(P._one_th(sid_v, sid_j, b"c" * 32, b"e" * 65, b"n" * 16, b"s" * 65, b"E" * 65, b"N" * 16, b"S" * 65))
