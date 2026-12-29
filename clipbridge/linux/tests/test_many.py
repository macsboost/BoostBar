"""December 2026 (PROTOCOL.md section 9a): one copy goes round once, in a big group, beside other systems that sync
clipboards by themselves. Twelve real engines: 3 iPhones and 3 Macs on one Apple account (a pretend Universal Clipboard
between them), 3 Windows PCs (a pretend Windows clipboard sync, and Phone Link to one Android phone) and 3 Android
phones. People copy in random places; the other systems deliver late, early, without their mark and with other bytes.
After each copy every machine must have written its clipboard once at most and hold the same thing."""
import hashlib
import os
import random
import struct
import tempfile
import threading
import time
import zlib

from clipbridge.engine import copy_marks
from test_core import make, wait, whats

APPLE = ("mac", "ios")


def png(w, h, salt):
    def chunk(t, d): return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d))
    raw = b"".join(b"\0" + bytes((x * 7 + y * 3 + salt) % 256 for x in range(w * 3)) for y in range(h))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))


def other_bytes(data):
    """The same picture as another system hands it on: other bytes, the same size in pixels."""
    return data[:-12] + struct.pack(">I", 4) + b"tEXt" + b"sync" + struct.pack(">I", zlib.crc32(b"tEXtsync")) + data[-12:]


def content(v):
    """What a clipboard holds, as a person would say: the words, or the picture (whatever its bytes)."""
    return ("text", v[1].replace("\r\n", "\n")) if v[0] == "text" else ("image", v[2], v[3])


class Clip:
    """A machine's clipboard with its watcher. Computers tell their engine of every change, their own writes included;
    phones don't (their apps can't watch the clipboard)."""
    def __init__(self, box):
        self.box, self.value, self.writes, self.meta = box, None, 0, {}

    def will_write(self, meta, name): self.meta = meta

    def _wrote(self, value):
        self.value = value
        self.writes += 1
        b = self.box
        if b.os in ("ios", "android"):
            b.seen = value
        else:
            b.tell(value, "this machine")
        b.sim.changed(b, value, by_clipbridge=True, local=b.engine.apple_local(self.meta))

    def write_text(self, t): self._wrote(("text", t))
    def write_rich(self, text, html, rtf): self._wrote(("text", text))
    def write_image(self, data, mime): self._wrote(("image", data, int(self.meta.get("width", 0)), int(self.meta.get("height", 0))))
    def write_files(self, data): pass
    def write_offer(self, meta, manifest): pass

    def look(self, data, mime):
        """The picture's small grey version: here simply its pixels, which `other_bytes` leaves as they are."""
        i = data.find(b"IDAT")
        return hashlib.sha256(data[i:i + struct.unpack(">I", data[i - 4:i])[0] + 4]).digest() * 8


class Box:
    def __init__(self, sim, name, os_, tmp):
        self.sim, self.name, self.os, self.seen = sim, name, os_, None
        self.engine, _, self.ui, self.lan = make(name, tmp)
        self.clip = Clip(self)
        self.engine.clip = self.clip
        self.engine.my_os = os_

    def tell(self, value, source, **how):
        e = self.engine
        e.local_change_started()
        if value[0] == "text":
            e.clipboard_changed(value[1], source=source, **how)
        else:
            e.clipboard_image(value[1], "image/png", value[2], value[3], source=source, **how)

    # a person
    def copy(self, value):
        self.clip.value = value
        if self.os in ("ios", "android"):
            pass                                    # nothing happens until the person opens the app, or presses Send
        else:
            threading.Thread(target=self.tell, args=(value, "this machine"), daemon=True).start()
        self.sim.changed(self, value, by_clipbridge=False, local=False)

    def open_app(self):
        """The iPhone app comes on screen (or Send is pressed on Android): what is new on the phone goes across."""
        v = self.clip.value
        if v is not None and v != self.seen:
            self.seen = v
            self.tell(v, "this machine", auto=self.os == "ios")

    # another system's sync
    def arrives(self, value, marked):
        if self.os in ("ios", "android"):
            self.clip.value = value                 # the phone's clipboard changed; its app isn't told
            return
        self.clip.value = value
        self.tell(value, "apple remote" if marked and self.os == "mac" else "this machine")


class Sim:
    def __init__(self, rnd, lose_marks=0.3, other_bytes=0.5):
        self.rnd, self.lose_marks, self.other, self.boxes, self.quiet = rnd, lose_marks, other_bytes, [], time.time()
        self.old_iphone = set()                     # iPhones that still hand ClipBridge's copies to Apple (0.5.3)

    def later(self, f, *a):
        d = self.rnd.choice((0.02, 0.1, 0.3, 0.7, 1.2))
        self.quiet = max(self.quiet, time.time() + d)
        threading.Timer(d, f, a).start()

    def changed(self, box, value, by_clipbridge, local):
        """A clipboard changed: the other systems that sync clipboards carry it on."""
        self.quiet = max(self.quiet, time.time())
        if box.os in APPLE and not (by_clipbridge and (local and box.name not in self.old_iphone)):
            for b in self.boxes:                    # Apple's Universal Clipboard: to every other Apple device
                if b is not box and b.os in APPLE:
                    v = value
                    if v[0] == "image" and self.rnd.random() < self.other:
                        v = ("image", other_bytes(v[1]), v[2], v[3])
                    self.later(b.arrives, v, self.rnd.random() >= self.lose_marks)
        if box.os == "windows" and not by_clipbridge and value[0] == "text":
            for b in self.boxes:                    # Windows' own sync, between the PCs (ClipBridge marks its copies: not for it)
                if b is not box and b.os == "windows":
                    self.later(b.arrives, value, False)
        link = {"PC 1": "Android 1", "Android 1": "PC 1"}.get(box.name)
        if link and value[0] == "text":             # Phone Link, one PC and one Android phone, both ways
            self.later(next(b for b in self.boxes if b.name == link).arrives, value, False)

    def settle(self, secs=20):
        end = time.time() + secs
        while time.time() < end:
            if time.time() > self.quiet + 1.2 and not any(b.engine._local_pending or b.engine._held or b.engine._offer_held
                                                          for b in self.boxes):
                busy = any(t.state == "active" for b in self.boxes for t in list(b.engine.transfers.values()))
                if not busy:
                    return
            time.sleep(0.05)


def group(rnd, names, **kw):
    tmp = tempfile.mkdtemp()
    sim = Sim(rnd, **kw)
    for name, os_ in names:
        sim.boxes.append(Box(sim, name, os_, tmp))
    first = sim.boxes[0].engine
    for b in sim.boxes[1:]:
        assert b.engine.join(first.start_invite(), lambda *x: None) == "ok", b.name
    n = len(sim.boxes) - 1
    assert wait(lambda: all(len(b.engine.sessions) == n for b in sim.boxes), 90), "everyone linked"
    assert wait(lambda: all(len(b.engine.peer_os) == n for b in sim.boxes), 30)
    return sim


TWELVE = [(f"{kind} {i}", os_) for kind, os_ in (("PC", "windows"), ("Mac", "mac"), ("iPhone", "ios"), ("Android", "android"))
          for i in (1, 2, 3)]


def close(sim):
    for b in sim.boxes:
        b.lan.close()


def check(sim, who, value, n):
    """After one copy: one write a machine at most, and the same thing everywhere."""
    bad = []
    for b in sim.boxes:
        # (the machine it was copied on: a PC never; an Apple device or a phone may get its own copy back once, from a
        # Mac that Apple took it to, or that passed it on before the phone's app was opened)
        if b.clip.writes > (0 if b is who and b.os == "windows" else 1):
            bad.append(f"{b.name} wrote its clipboard {b.clip.writes} times")
        if b.clip.value is None or content(b.clip.value) != content(value):
            bad.append(f"{b.name} holds {str(b.clip.value)[:40]!r}")
    keys = {b.engine.applied for b in sim.boxes}
    if len(keys) != 1:
        bad.append(f"{len(keys)} different newest copies: {sorted(keys)}")
    if bad:
        for b in sim.boxes:
            print("----", b.name, b.os, b.engine.applied)
            for l in b.engine.log_lines[-8:]:
                print("   ", {k: l[k] for k in l if k in ("time", "what", "src", "peer_name", "ctr", "note", "kind")})
    assert not bad, f"copy {n}, {content(value)[0]} on {who.name}: " + "; ".join(bad)


def test_twelve_machines_one_copy_goes_round_once():
    seed = int(os.environ.get("CLIPBRIDGE_SEED", "0")) or random.randrange(1, 10 ** 6)
    print("seed", seed)
    rnd = random.Random(seed)
    sim = group(rnd, TWELVE)
    sent = []
    for n in range(int(os.environ.get("CLIPBRIDGE_COPIES", "18"))):
        who = rnd.choice(sim.boxes)
        value = ("text", f"copy {n} of {seed}\r\nsecond line") if rnd.random() < 0.5 else ("image", png(64 + n, 48, n), 64 + n, 48)
        for b in sim.boxes:
            b.clip.writes = 0
        before = sum(whats(b.engine).count("sent") for b in sim.boxes)
        who.copy(value)
        if who.os in ("ios", "android"):
            time.sleep(rnd.choice((0.0, 0.4, 1.5)))         # Apple may carry it to the Macs first
            who.open_app()
        sim.settle()
        check(sim, who, value, n)
        sent.append(sum(whats(b.engine).count("sent") for b in sim.boxes) - before)
    print("times a copy's body was sent out, per copy:", sent)
    assert max(sent) <= 3, "one copy is sent out by one machine, or in a tie by the Macs Apple brought it to"
    assert not any("slowed" in whats(b.engine) for b in sim.boxes), "the breaker was never needed"
    close(sim)


def test_a_machine_that_breaks_the_rules_is_contained():
    """One Mac and one iPhone still behave as 0.5.3 did: the Mac sends whatever lands on its clipboard as a new copy and
    the iPhone hands ClipBridge's copies back to Apple. That made the loop of December 28. The others stay calm."""
    rnd = random.Random(7)
    sim = group(rnd, [("PC 1", "windows"), ("Mac 1", "mac"), ("iPhone 1", "ios"), ("Android 1", "android"), ("Mac 2", "mac")],
                lose_marks=1.0, other_bytes=0.0)
    old = next(b for b in sim.boxes if b.name == "Mac 1")
    old.engine._not_new = lambda *a, **k: None
    old.engine._breaker = lambda now: False
    old.engine.apple_local = lambda meta: False
    sim.old_iphone.add("iPhone 1")
    value = ("image", png(92, 92, 1), 92, 92)
    old.copy(value)
    time.sleep(12)
    for b in sim.boxes:
        if b is not old:
            assert b.clip.writes <= 2, f"{b.name} wrote its clipboard {b.clip.writes} times"
    assert whats(old.engine).count("sent") <= 3, "with nothing writing it back, the old Mac stops by itself"
    close(sim)


def test_a_burst_from_one_machine_is_written_once():
    rnd = random.Random(3)
    sim = group(rnd, [("PC 7", "windows"), ("Linux 1", "linux"), ("Android 7", "android")])
    a, b, c = sim.boxes
    for i in range(30):                                     # a program that copies 30 different things in 3 seconds
        a.tell(("text", f"burst {i}"), "this machine", force=True)
        time.sleep(0.1)
    sim.settle()
    assert b.clip.value == ("text", "burst 29") and c.clip.value == ("text", "burst 29")
    assert b.clip.writes < 15 and c.clip.writes < 15, (b.clip.writes, c.clip.writes)
    assert "held" in whats(b.engine)
    # ... and made by itself (not by a person pressing Send), the sender slows down too
    for x in sim.boxes:
        x.clip.writes = 0
    for i in range(30):
        a.clip.value = ("text", f"again {i}")
        a.tell(a.clip.value, "this machine")
        time.sleep(0.1)
    sim.settle()
    assert "slowed" in whats(a.engine) and a.engine.slowed_itself()
    assert b.clip.value == ("text", "again 29"), b.clip.value
    assert whats(a.engine).count("sent") < 30 + 12
    close(sim)


def test_marks():
    t = b"two\r\nlines\r\n"
    a = copy_marks({"kind": "text", "sha256": hashlib.sha256(t).hexdigest()}, t)
    u = b"two\nlines"
    b = copy_marks({"kind": "text", "sha256": hashlib.sha256(u).hexdigest()}, u)
    assert a[0] != b[0] and a[1] == b[1] == "txt:" + hashlib.sha256(u).hexdigest()
