"""Extension messages (PROTOCOL.md section 14): another feature of the app that hosts ClipBridge sends small messages
of its own over the member sessions. Two real paired engines over a virtual link (netsim.py): a message arrives with
its name and body, the host hears when a member comes up and when its last session goes, and nothing a member doesn't know (an unknown name, an
unknown message type, a host that fails) harms the link or the copies."""
import os
import sys
import tempfile
import threading

import pytest

sys.path.insert(0, os.path.dirname(__file__))
from netsim import GOOD_WIFI, Redialer, make, pair, wait


@pytest.fixture
def two():
    tmp = tempfile.mkdtemp()
    a, ca, _ = make("alpha", tmp)
    b, cb, _ = make("bravo", tmp)
    assert pair(a, b)
    assert wait(lambda: a.members() and b.members())
    got = {"a": [], "b": [], "up_a": [], "up_b": [], "down_a": [], "down_b": []}
    lock = threading.Lock()

    def keep(k):
        def f(*x):
            with lock:
                got[k].append(x)
        return f
    a.on_ext, b.on_ext = keep("a"), keep("b")
    a.on_peer_up, b.on_peer_up = keep("up_a"), keep("up_b")
    a.on_peer_down, b.on_peer_down = keep("down_a"), keep("down_b")
    d = Redialer(a, b, "network", GOOD_WIFI)
    assert wait(lambda: a.has_session(b.me["id"]) and b.has_session(a.me["id"]), 10)
    got["dialer"] = d
    yield a, ca, b, cb, got
    d.stop()


def test_ext_arrives_and_peer_up_is_told(two):
    a, ca, b, cb, got = two
    assert wait(lambda: got["up_a"] and got["up_b"]), "both hosts hear that the other member is up"
    assert got["up_a"][0] == (b.me["id"],) and got["up_b"][0] == (a.me["id"],)
    body = {"k": "state", "n": 3, "by": a.me["id"], "on": True, "speed": 0.5, "seed": 2 ** 47 + 5}
    assert a.send_ext("boostbar.lights", body)
    assert wait(lambda: got["b"]), "the message arrives"
    assert got["b"][0] == (a.me["id"], "boostbar.lights", body)
    assert b.send_ext("boostbar.lights", {"k": "ping", "a": 12}, to=a.me["id"])
    assert wait(lambda: got["a"]) and got["a"][0] == (b.me["id"], "boostbar.lights", {"k": "ping", "a": 12})


def test_too_big_is_not_sent(two):
    a, ca, b, cb, got = two
    assert not a.send_ext("boostbar.lights", {"x": "y" * 1100})
    assert a.send_ext("boostbar.lights", {"x": "y" * 900})
    assert wait(lambda: got["b"])
    assert len(got["b"]) == 1 and len(got["b"][0][2]["x"]) == 900


def test_unknown_names_types_and_failing_hosts_harm_nothing(two):
    a, ca, b, cb, got = two
    # a host that doesn't know the name ignores it; one that fails on it must not take the link down
    b.on_ext = lambda *x: 1 / 0
    a.send_ext("someone.else", {"anything": [1, 2, 3]})
    # a message type nobody knows (a newer member's), and an ext with no body or no name
    s = a.sessions[b.me["id"]][0]
    s.send_json({"t": "from-the-future", "x": 1})
    s.send_json({"t": "ext", "ns": "boostbar.lights"})
    s.send_json({"t": "ext", "b": {"k": "state"}})
    s.send_json({"t": "ext", "ns": "boostbar.lights", "b": "not an object"})
    ca.user_copies("still works")
    assert wait(lambda: cb.text == "still works"), "copies still go through"
    assert a.has_session(b.me["id"]) and b.has_session(a.me["id"]), "the link stayed up"
    seen = []
    b.on_ext = lambda *x: seen.append(x)
    a.send_ext("boostbar.lights", {"k": "pong", "a": 1, "b": 2})
    assert wait(lambda: seen) and seen == [(a.me["id"], "boostbar.lights", {"k": "pong", "a": 1, "b": 2})], \
        "only the well-formed message reached the host"


def test_peer_down_when_the_last_session_goes(two):
    a, ca, b, cb, got = two
    assert wait(lambda: got["up_a"] and got["up_b"])
    assert not got["down_a"] and not got["down_b"], "nobody is down while the link is up"
    got["dialer"].set_up(False)
    assert wait(lambda: got["down_a"] and got["down_b"], 10), "both hosts hear that the other member has gone"
    assert got["down_a"][0] == (b.me["id"],) and got["down_b"][0] == (a.me["id"],)
    assert not a.has_session(b.me["id"]) and not b.has_session(a.me["id"])
    got["dialer"].set_up(True)
    assert wait(lambda: len(got["up_a"]) >= 2 and len(got["up_b"]) >= 2, 10), "and when it is back, that it is up again"
