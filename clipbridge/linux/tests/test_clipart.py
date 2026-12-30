"""December 2026: the words for a copy that didn't go across, and the line above the radar."""
from clipbridge import clipart


def human(n):
    return f"{n / 1048576:.1f} MB"


def nd(*peers, size=6500000, direction="out"):
    return {"direction": direction, "size": size, "peers": [{"id": n, "name": n, "why": w} for n, w in peers]}


def test_each_reason_has_its_words():
    t = clipart.not_delivered_text
    assert t(nd(("Shop PC", "too big for bluetooth")), human) == \
        "Didn't reach Shop PC: 6.2 MB is too big for Bluetooth. Put both on the same network."
    assert t(nd(("Shop PC", "needs the network")), human) == \
        "Didn't reach Shop PC: files this size need the network. Put both on the same network."
    assert t(nd(("Shop PC", "over the limit")), human) == \
        "Didn't reach Shop PC: 6.2 MB is over the copy limit. Raise it in ClipBridge's settings."
    assert t(nd(("Shop PC", "failed")), human) == "Didn't reach Shop PC: the transfer broke off. Copy it again."
    assert t(nd(("Shop PC", "gone")), human) == \
        "Didn't reach Shop PC: it isn't connected now. It gets the copy if it is back within 2 minutes."
    assert t(nd(("Shop PC", "broke off"), direction="in"), human) == \
        "A copy from Shop PC broke off before it arrived. Copy it again there."
    assert t(None, human) == "" and t(nd(), human) == ""


def test_several_machines():
    t = clipart.not_delivered_text(nd(("Shop PC", "gone"), ("Den Mac", "gone"), ("Lap", "failed")), human)
    assert t == ("Didn't reach Shop PC, Den Mac: they aren't connected now. They get the copy if they are back within 2 minutes. "
                 "Didn't reach Lap: the transfer broke off. Copy it again.")


def test_the_line_above_the_radar():
    k = lambda name, ble, net: (name, name, ble, net)
    assert clipart.linked_text([k("A", 0, 1), k("B", 1, 0), k("Shop PC", 0, 0)]) == "On \u00b7 2 of 3 linked \u00b7 Shop PC away"
    assert clipart.linked_text([k("A", 0, 1), k("B", 0, 0), k("C", 0, 0)]) == "On \u00b7 1 of 3 linked \u00b7 B and C away"
    assert clipart.linked_text([k("A", 0, 1), k("B", 0, 0), k("C", 0, 0), k("D", 0, 0)]) == "On \u00b7 1 of 4 linked \u00b7 B and 2 more away"
    assert clipart.linked_text([k("A", 0, 1)]) == "On \u00b7 1 of 1 linked"


def test_which_clip_shows():
    s = clipart.state
    assert s(True, {"x": 1}, (0.5, "send"), True) == "paused"
    assert s(False, {"x": 1}, (0.5, "send"), True) == "bang"
    assert s(False, None, (0.5, "send"), True) == "filling"
    assert s(False, None, (0.5, "send"), True, progress_beside=True) == "ready"
    assert s(False, None, None, True) == "ready"
    assert s(False, None, None, False) == "wire"


def test_looking_takes_the_mark_away_and_keeps_the_words():
    class E:
        def __init__(self):
            self.v, self.seen = nd(("Shop PC", "failed")), 0

        def not_delivered(self):
            return self.v

        def not_delivered_seen(self):
            self.seen += 1
            self.v = None
    e, look = E(), clipart.Looking()
    first = look.words(e, human, 100.0)
    assert first.startswith("Didn't reach Shop PC") and e.seen == 1
    assert look.words(e, human, 102.0) == first          # still looking
    assert look.words(e, human, 110.0) == ""             # looked away for more than 3 s


def test_the_line_for_an_older_copy():
    assert clipart.older_text({"age": 372.0, "name": "Office PC"}) == "Copied 6 min ago on Office PC"
    assert clipart.older_text({"age": 20.0, "name": "Office PC"}) == "Copied 1 min ago on Office PC"
    assert clipart.older_text(None) == ""
