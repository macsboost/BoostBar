"""Relay tests against the reference relay: linking, remote join with the same code, sealed copies, the
allowance, and staying off the server when it is not needed."""
import os
import sys
import tempfile
import time
import urllib.request

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "tools"))
import mock_relay
from clipbridge.engine import Engine
from clipbridge.relay import RelayClient
from clipbridge.store import Store
from test_core import FakeClip, UI, wait, whats


def make(name, tmp, url):
    clip, ui = FakeClip(), UI()
    st = Store(os.path.join(tmp, name + ".json"), name, "linux")
    st.set("relay_url", url)
    e = Engine(st, clip, ui)
    clip.engine = e
    return e, clip, ui, RelayClient(e)


def link(r, url):
    code = r.link(lambda u: None)
    urllib.request.urlopen(f"{url}/link/approve?code={code}&account=mac").read()
    assert wait(lambda: r.linked and r.link_state is None)
    r.refresh(force=True)


def test_relay():
    srv, st = mock_relay.serve(0, limit=3000)
    url = f"http://127.0.0.1:{srv.server_address[1]}/api/clipbridge/v1"
    tmp = tempfile.mkdtemp()
    a, ca, ua, ra = make("home", tmp, url)
    b, cb, ub, rb = make("office", tmp, url)

    link(ra, url); link(rb, url)
    ra.refresh(force=True)
    assert set(ra.machines) == {a.me["id"], b.me["id"]}

    # no group yet, nothing needs the relay: the inbox is not polled
    n = st.requests
    time.sleep(1.5)
    assert st.requests - n <= 1, "idle machines stay off the server"

    # remote join: same code, same matching number, carried by the relay
    code = a.start_invite()
    seen = {}
    assert b.join(code, lambda sas, peer: seen.update(sas=sas), timeout=8) == "ok"
    assert seen["sas"] == ua.sas
    assert len(a.members()) == 1 and len(b.members()) == 1
    rb.refresh(force=True); ra.refresh(force=True)
    assert a.route(b.me["id"]) == "relay" and b.route(a.me["id"]) == "relay"

    # a sealed copy through the relay
    ca.user_copies("across town")
    assert wait(lambda: cb.text == "across town", 10)
    assert "applied" in whats(b) and rb.usage["used"] > 0
    cb.user_copies("and back")
    assert wait(lambda: ca.text == "and back", 10)

    # pictures stay off the relay
    a.local_change_started()
    ca.text = ("image/png", b"x" * 100)
    a.clipboard_image(b"x" * 100, "image/png", 10, 10)
    assert wait(lambda: any(l.get("what") == "pictures do not go through the relay" for l in a.log_lines))

    # the server never saw the text
    assert b"across town" not in repr(st.inbox).encode()

    # the allowance: once used up, relay copies are refused and say why
    for i in range(12):
        ca.user_copies("x" * 400 + str(i)); time.sleep(0.05)
    assert wait(lambda: any(p.get("note") == "allowance_exceeded"
                            for t in a.transfers.values() for p in t.peers.values()), 10)
    assert ra.usage["used"] <= ra.usage["limit"] == 3000

    # a machine from another account cannot message this one
    c, cc, uc, rc = make("stranger", tmp, url)
    code = rc.link(lambda u: None)
    urllib.request.urlopen(f"{url}/link/approve?code={code}&account=someone-else").read()
    assert wait(lambda: rc.linked)
    try:
        rc._control([a.me["id"]], b"\x41" + b"\0" * 16)
        assert False
    except Exception as ex:
        assert "unknown_recipient" in str(ex)
    for r in (ra, rb, rc): r.stop = True
    srv.shutdown()


if __name__ == "__main__":
    test_relay(); print("relay ok")
