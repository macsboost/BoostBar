#!/usr/bin/env python3
"""A person with a phone and two computers, copying and pasting in no particular order.

    python3 human.py                          the stand-in phone (phone_stub.py): checks this test itself, anywhere
    python3 human.py --drive 47911            the real app in the iPhone simulator, started with "--drive 47911"
    python3 human.py --seed 7 --steps 300     the same run again, or a longer one

Each step is something a person does: copies on a computer or the phone, holds the button, pastes, opens ClipBridge or
goes to another app, lets time pass, closes a laptop. The person knows what they copied where, and so what should come
out when they paste. After every step all three clipboards must hold exactly that. Since December 2026 no question comes:
the last copy wins. What is on the phone's clipboard is taken for the last thing copied, so when the computer and the
phone both have something new the phone's goes across, and the computer's can still be had with Get for 2 minutes.
Opening the app doesn't send what is the group's newest copy already. A failure prints the story so far and the seed
that repeats it."""
import argparse
import base64
import hashlib
import json
import os
import random
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import zlib

from pcs import two_pcs, wait

FRESH = 120.0          # a copy older than this doesn't come across by itself
WORDS = "invoice boost gauge address jet ski harness tide chart serial number quote battery recipe ticket part list".split()


def png(rnd, size=32):
    """A small picture of its own: a photo-sized look isn't needed, only that no two are alike."""
    w, h = size, 32
    rows = b"".join(b"\0" + bytes(rnd.randrange(256) if (x // 24 + y // 8) % 2 else 40 for x in range(w * 3)) for y in range(h))
    def part(t, d): return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d))
    return b"\x89PNG\r\n\x1a\n" + part(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)) + part(b"IDAT", zlib.compress(rows)) + part(b"IEND", b"")


class Drive:
    """The real app, over its test port."""
    def __init__(self, port, bundle="com.macsboost.clipbridge", device="booted"):
        self.port, self.bundle, self.device, self.s = port, bundle, device, None
        self.connect()

    def connect(self):
        def go():
            try:
                self.s = socket.create_connection(("127.0.0.1", self.port), 2)
                return True
            except OSError:
                return False
        if not wait(go, 60, 0.3):
            raise SystemExit("the app's test port did not answer")
        self.s.settimeout(60)
        self.f = self.s.makefile("rb")

    def __call__(self, **m):
        self.s.sendall(json.dumps(m).encode() + b"\n")
        return json.loads(self.f.readline())

    def restart(self):
        self.s.close()
        subprocess.run(["xcrun", "simctl", "terminate", self.device, self.bundle], check=False, capture_output=True)
        subprocess.run(["xcrun", "simctl", "launch", self.device, self.bundle, "--drive", str(self.port)], check=True, capture_output=True)
        self.connect()


class Copy:
    n = 0
    def __init__(self, clip, name, origin, ctr):
        Copy.n += 1
        self.id, self.clip, self.name, self.origin, self.ctr, self.at = Copy.n, clip, name, origin, ctr, time.time()
    @property
    def age(self): return time.time() - self.at


STILL = [0.0]           # the longest this machine stood still since the step began


def watch():
    while True:
        t = time.time(); time.sleep(0.1)
        STILL[0] = max(STILL[0], time.time() - t - 0.1)


class Person:
    """What the person did, and what they expect. `clip` is what each machine should paste."""
    def __init__(self, phone, pcs, seed):
        self.phone, self.pcs, self.rnd = phone, {p.name: p for p in pcs}, random.Random(seed)
        self.all = list(self.pcs) + ["phone"]
        self.clip = {m: None for m in self.all}         # (kind, text or sha)
        self.last = {m: None for m in self.all}         # the newest Copy each ClipBridge holds
        self.ctr = {m: 0 for m in self.all}             # and how far it has counted
        self.awake = set(self.pcs)
        self.front, self.touched, self.known, self.waiting, self.handled = True, False, None, None, set()
        self.story, self.n, self.names, self.asked = [], 0, {None: "nothing"}, 0
        self.did, self.fresh = {}, []
        self.mac, self.data = ("MacBook" if "MacBook" in self.pcs else None), {}
        self.knows = {m: set() for m in self.all}       # the copies each ClipBridge has seen go round (it keeps their marks)
        self.seen_at = 0.0                              # when the phone's ClipBridge last saw its newest copy
        self.again = None                               # something copied on the phone a second time, not sent yet
        self.also, self.also_at = None, 0.0             # a computer's copy the phone's went across over: Get brings it

    # ---- Apple's Universal Clipboard, between the MacBook and the phone ----
    def apple(self, frm, first=False):
        """What was just copied on one turns up on the other by itself, if both are on. `first`: on the phone before
        ClipBridge brings it; otherwise after. (Until December 29, 2026 the order was left to chance, 20 ms apart, and
        the person couldn't know which it had been: then a copy from the MacBook was either taken or still waiting.)"""
        if not self.mac or self.mac not in self.awake or frm not in ("phone", self.mac): return
        clip = self.clip[frm]
        if not first:
            if frm == self.mac and self.clip["phone"] == clip: wait(lambda: self.read("phone") == clip, 5, 0.02)     # ClipBridge was there first
            time.sleep(self.rnd.choice([0.05, 0.2, 0.6]))
        if frm == self.mac:
            self.put_on("phone", self.data[clip], clip)
            self.clip["phone"], self.touched, self.also = clip, True, None
        elif self.clip[self.mac] != clip:
            self.pcs[self.mac].apple_brings(clip, self.data[clip])
            self.clip[self.mac] = clip
            self.made(self.mac, clip, self.names[clip])

    # ---- the rules a person can rely on ----
    def link(self, a, b):
        """Two ClipBridges meet: each hands over its copy if it is the newer one and under 2 minutes old."""
        self.ctr[a] = self.ctr[b] = max(self.ctr[a], self.ctr[b])
        self.knows[a] |= self.knows[b]; self.knows[b] |= self.knows[a]      # they tell each other the marks of the copies they have seen
        x, y = self.last[a], self.last[b]
        for frm, to, c, old in ((a, b, x, y), (b, a, y, x)):
            if c and c is not old and c.age < FRESH and (old is None or c.ctr > old.ctr):
                self.arrive(to, c)

    def arrive(self, m, c):
        self.last[m] = c
        self.knows[m].add(c.clip)
        self.ctr[m] = max(self.ctr[m], c.ctr)
        if m != "phone":
            self.clip[m] = c.clip
            return
        self.seen_at = time.time()
        if c.origin != "phone" and c.id not in self.handled:
            self.waiting, self.also = c, None
            if self.front and not self.touched:
                self.take(c)

    def take(self, c):
        self.clip["phone"] = self.known = c.clip
        self.touched, self.waiting, self.also = False, None, None
        self.handled.add(c.id)

    def sent(self, c):
        """The phone's copy went across. A computer's copy that was waiting (c) is set aside for Get."""
        self.known, self.touched = self.clip["phone"], False
        if self.clip["phone"] == self.again: self.did["an earlier copy again"] = self.did.get("an earlier copy again", 0) + 1
        self.again = None
        self.made("phone", self.clip["phone"], self.names[self.clip["phone"]])
        if c: self.handled.add(c.id)
        self.waiting, self.also, self.also_at = None, c, time.time()

    def reachable(self, m): return [x for x in self.all if x != m and (x in self.awake or x == "phone" and self.front)]

    def made(self, m, clip, name):
        """A copy ClipBridge sends out from machine m."""
        self.ctr[m] += 1
        c = Copy(clip, name, m, self.ctr[m])
        self.last[m] = c
        self.knows[m].add(clip)
        if m == "phone": self.seen_at = time.time()
        for x in (self.reachable(m) if m != "phone" else sorted(self.awake)):
            self.arrive(x, c)
        return c

    # ---- things a person does ----
    def something(self):
        self.n += 1
        if self.rnd.random() < 0.2:
            # All the same size, as one camera's photos are. Not with a MacBook: a Mac's ClipBridge takes a picture from
            # an iPhone for one it just had if the size in pixels is the same (PROTOCOL.md section 5), and doesn't send it.
            d = png(self.rnd, 32 + self.n if self.mac else 32)
            clip, name = ("picture", hashlib.sha256(d).hexdigest()), f"picture {self.n}"
        else:
            t = f"{self.rnd.choice(WORDS)} {self.n}" + self.rnd.choice(["", " é 😀", "\nsecond line", " https://macsboost.com/?p=" + str(self.n), " " + "x" * 40000])
            d, clip, name = t, ("text", t), f'"{t[:18].splitlines()[0]}"'
        self.names[clip], self.data[clip] = name, d
        return d, clip, name

    def put_on(self, m, d, clip):
        if m == "phone":
            if clip[0] == "text": self.phone(do="copy", text=d)
            else: self.phone(do="picture", data=base64.b64encode(d).decode())
        elif clip[0] == "text": self.pcs[m].copy_text(d)
        else: self.pcs[m].copy_picture(d)

    def copy_on_pc(self):
        if not self.awake: return
        m = self.rnd.choice(sorted(self.awake))
        d, clip, name = self.something()
        self.tell(f"copies {name} on {m}")
        self.clip[m] = clip
        early = m == self.mac and self.rnd.random() < 0.3      # Apple's clipboard has it on the phone before ClipBridge does
        if early: self.apple(m, first=True)
        self.put_on(m, d, clip)
        self.made(m, clip, name)
        if not early: self.apple(m)

    def copy_on_both(self):
        """Copies on one computer, turns to the other and copies there at once."""
        if len(self.awake) < 2 or self.mac: return
        a, b = self.rnd.sample(sorted(self.awake), 2)
        for i, m in enumerate((a, b)):
            d, clip, name = self.something()
            self.tell(f"copies {name} on {m}" + (", a moment later" if i else ""))
            self.clip[m] = clip
            self.put_on(m, d, clip)
            self.made(m, clip, name)
            if not i: time.sleep(self.rnd.choice([0.03, 0.1, 0.3]))

    def copy_on_phone(self):
        d, clip, name = self.something()
        self.tell(f"copies {name} on the phone")
        self.put_on("phone", d, clip)
        self.clip["phone"], self.touched, self.also = clip, True, None
        self.apple("phone")

    def copy_again_on_phone(self):
        """Copies again, on the phone, something that went across earlier. It is the last thing copied now, so the button
        and opening the app send it again (until December 29, 2026 opening left it: the group had seen it that day).
        Not with a MacBook, whose own ClipBridge may take what Apple's clipboard brings it for an earlier copy coming round."""
        if self.mac: return
        newest = {c.clip for c in self.last.values() if c}
        old = sorted(k for k in self.knows["phone"] if k[0] == "text" and k in self.data and k not in newest and k not in (self.clip["phone"], self.known))
        if not old: return
        clip = self.rnd.choice(old)
        self.tell(f"copies {self.names[clip]} on the phone again")
        self.put_on("phone", self.data[clip], clip)
        self.clip["phone"], self.touched, self.also = clip, True, None
        self.again = clip

    def hold_button(self):
        want = self.rnd.choice(["get", "send"])
        self.tell("holds the button" + ("" if self.front else ", in another app"))
        if not self.front:
            for m in sorted(self.awake): self.link("phone", m)
        c = self.waiting if self.waiting and self.waiting.age < FRESH and self.awake else None
        new = self.clip["phone"] is not None and self.clip["phone"] != self.known
        # the last copy wins, with no question: the phone's when it has something new (December 29, 2026)
        way = "nothing" if not self.awake else "send" if new else "get" if c else "nothing"
        already = bool(c) and self.clip["phone"] == c.clip      # Apple's clipboard was there first: nothing to do
        if already: way = "nothing"
        ask = False
        r = self.phone(do="press", choice=want)
        said = f"{r['way']}" + (" after asking" if r["asked"] else "")
        meant = way + (" after asking" if ask else "")
        self.story[-1] += f": {said} ({r.get('message') or ''})"
        if said != meant: self.fail(f"the button did '{said}', a person expects '{meant}'")
        self.did[meant] = self.did.get(meant, 0) + 1
        if already:
            self.known, self.touched, self.waiting = c.clip, False, None
            self.handled.add(c.id)
        elif way == "get": self.take(c)
        elif way == "send": self.sent(c)

    def get_other(self):
        """Taps Get beside "Office PC had a copy too": the computer's copy comes onto the phone. The computers keep the phone's."""
        if not self.front: return
        c = self.also if self.also and time.time() - self.also_at < FRESH else None
        self.tell("taps Get for the computer's copy" if c else "looks for Get: nothing was set aside")
        r = self.phone(do="also")
        if r["got"] != bool(c): self.fail(f"Get {'did nothing' if c else 'brought something'}, a person expects {'the copy from ' + c.origin if c else 'nothing'}")
        self.did["get the other"] = self.did.get("get the other", 0) + bool(c)
        if c: self.clip["phone"] = self.known = c.clip; self.touched = False
        self.also = None

    def look_also(self):
        """The line with Get is on the card exactly when a person expects it."""
        want = bool(self.also) and time.time() - self.also_at < FRESH
        if not wait(lambda: self.phone(do="state").get("also") == want, 10, 0.05): self.fail(f"the card {'does not show' if want else 'shows'} the Get line")

    def take_photo(self):
        """Takes a photo and holds the button in the Camera app: it goes to the computers. What is on the phone's own
        clipboard, and a computer's copy waiting for it, stay as they are."""
        self.leave_app()
        self.n += 1
        d = png(self.rnd, 32 + self.n if self.mac else 32)
        clip, name = ("picture", hashlib.sha256(d).hexdigest()), f"photo {self.n}"
        self.names[clip], self.data[clip] = name, d
        self.tell(f"takes {name} and holds the button in Camera")
        for m in sorted(self.awake): self.link("phone", m)
        r = self.phone(do="photo", data=base64.b64encode(d).decode())
        self.story[-1] += f": {r.get('message')}"
        want = f"Photo sent to {len(self.awake)}" if self.awake else "None of your machines answered."
        if not (r.get("message") or "").startswith(want): self.fail(f"a person expects '{want}'")
        self.did["photo"] = self.did.get("photo", 0) + 1
        if self.awake: self.made("phone", clip, name)

    def control_center(self):
        """Opens Control Center, looks at the ClipBridge paperclip, and mostly taps it. Green means a computer has a copy
        for this phone; the tap gets it. White sends the phone's, if there is something new."""
        self.tell("looks at the paperclip in Control Center" + ("" if self.front else ", from another app"))
        r = self.phone(do="look")
        before = (dict(self.last), dict(self.ctr), dict(self.clip), self.waiting)
        if not self.front:
            for m in sorted(self.awake): self.link("phone", m)
        c = self.waiting if self.waiting and self.waiting.age < FRESH else None
        self.story[-1] += f": {'green' if r['green'] else 'white'}"
        if r["green"] != bool(c): self.fail(f"a person expects it {'green, for ' + c.name if c else 'white'}")
        if self.rnd.random() < 0.3:
            if not self.front and not r.get("linked"): self.last, self.ctr, self.clip, self.waiting = before      # only looked: nothing was taken
            return
        r = self.phone(do="tap", green=bool(c))
        self.story[-1] += f", taps it: {r['message']}"
        new = self.clip["phone"] is not None and self.clip["phone"] != self.known
        want = f"From {c.origin}" if c else "None of your machines answered" if not self.awake else "Sent to " if new else "Nothing new"
        if not r["message"].startswith(want): self.fail(f"a person expects '{want}'")
        k = "green tap" if c else "white tap"
        self.did[k] = self.did.get(k, 0) + 1
        if c: self.take(c)
        elif self.awake and new:
            self.known, self.touched = self.clip["phone"], False
            self.made("phone", self.clip["phone"], self.names[self.clip["phone"]])

    def paste(self):
        m = self.rnd.choice(self.all)
        if m in self.pcs and m not in self.awake: return
        self.tell(f"pastes on {'the phone' if m == 'phone' else m}: gets {self.names.get(self.read(m), self.read(m))}")

    def open_app(self):
        if self.front: return
        self.tell("opens ClipBridge")
        self.front = True
        if self.waiting and self.waiting.age < FRESH and not self.touched: self.take(self.waiting)
        for m in sorted(self.awake): self.link("phone", m)
        self.phone(do="open")

    def open_and_send(self):
        """Copies something and just opens ClipBridge: that sends it, also when a computer has a new copy too."""
        if self.front: self.leave_app()
        want = self.rnd.choice(["get", "send"])
        self.tell("opens ClipBridge, which sends by itself")
        self.front = True
        if self.waiting and self.waiting.age < FRESH and not self.touched: self.take(self.waiting)
        changed = self.touched
        for m in sorted(self.awake): self.link("phone", m)
        c = self.waiting if self.waiting and self.waiting.age < FRESH and self.awake else None
        new = changed and self.clip["phone"] is not None and self.clip["phone"] != self.known
        already = changed and bool(c) and self.clip["phone"] == c.clip
        # the phone's copy wins; only what is the group's newest copy already isn't sent again by opening (the button
        # still sends it), and then a computer's copy comes as usual
        lp = self.last["phone"]
        went = bool(lp) and lp.clip == self.clip["phone"] and time.time() - self.seen_at < FRESH
        way = "nothing" if not changed or not self.awake or already else "send" if new and not went else "get" if c else "nothing"
        ask = False
        r = self.phone(do="opened", choice=want)
        said, meant = r["way"] + (" after asking" if r["asked"] else ""), way + (" after asking" if ask else "")
        self.story[-1] += f": {said} ({r.get('message') or ''})"
        if said != meant: self.fail(f"opening did '{said}', a person expects '{meant}'")
        self.did["opened: " + meant] = self.did.get("opened: " + meant, 0) + 1
        if already:
            self.known, self.touched, self.waiting = c.clip, False, None
            self.handled.add(c.id)
        elif way == "get": self.take(c)
        elif way == "send": self.sent(c)
        elif changed and self.awake and new and went:
            self.known, self.touched = self.clip["phone"], False       # looked at, and not new to the group
            self.seen_at = time.time()

    def leave_app(self):
        if not self.front: return
        self.tell("goes to another app")
        self.front = False
        self.phone(do="leave")

    def restart_app(self):
        self.tell("throws ClipBridge away and opens it again")
        self.last["phone"], self.waiting, self.front, self.also = None, None, True, None
        self.knows["phone"] = set()                 # the marks are kept in memory only
        for m in sorted(self.awake): self.link("phone", m)
        self.phone.restart()

    def time_passes(self, secs=None):
        s = secs or self.rnd.choice([5, 20, 45, 90, 150, 600])
        self.tell(f"does something else for {s} s")
        for c in {id(c): c for c in list(self.last.values()) + [self.waiting] if c}.values(): c.at -= s
        for p in self.pcs.values(): p.age(s)
        self.seen_at -= s; self.also_at -= s
        self.phone(do="age", secs=s)

    def laptop(self):
        if self.awake != set(self.pcs):
            m = (set(self.pcs) - self.awake).pop()
            self.tell(f"opens {m} again")
            self.pcs[m].wake(); self.awake.add(m)
            # It may have another address now. On real Wi-Fi the phone finds it by asking around; here it is told.
            self.phone(do="knows", id=self.pcs[m].engine.me["id"], address=f"127.0.0.1:{self.pcs[m].lan.tcp_port}")
            for x in self.awake - {m}: self.pcs[m].lan.connect("127.0.0.1", self.pcs[x].lan.tcp_port)      # GitHub's Macs carry no broadcasts
            for x in self.reachable(m): self.link(m, x)
        else:
            m = self.rnd.choice(sorted(self.awake))
            self.tell(f"closes {m}")
            self.awake.discard(m); self.pcs[m].sleep()

    # ---- checking ----
    def read(self, m):
        if m != "phone": return self.pcs[m].paste()
        r = self.phone(do="paste")
        return None if r["kind"] == "nothing" else (r["kind"], r.get("text", r.get("sha")))

    def tell(self, s): self.story.append(f"{len(self.story) + 1:4}. {s}")

    def links_up(self):
        ps = [self.pcs[m] for m in self.awake]
        if any(not a.linked_to(b) for a in ps for b in ps if a is not b): return False
        return not self.front or self.phone(do="state")["links"] == len(self.awake)

    def check(self):
        if not wait(self.links_up, 20): self.fail("the machines did not find each other again")
        def right(): return all(self.read(m) == self.clip[m] for m in self.all)
        ok = wait(right, 10, 0.05)
        if ok:
            time.sleep(0.12)                        # and nothing changes it afterwards
            ok = right()
        if ok: self.look_also()
        if not ok:
            self.fail("; ".join(f"{m} has {self.names.get(self.read(m), 'something else')}, a person expects {self.names.get(self.clip[m])}"
                                for m in self.all if self.read(m) != self.clip[m]))

    def fail(self, why):
        # A machine that stood still is not a wrong paste: a copy may have passed its 2 minutes meanwhile. Measured, not guessed.
        old = [c.name for c in self.fresh if c.age >= FRESH - 2]
        if old or STILL[0] > 3:
            print(f"STOOD STILL at step {len(self.story)}: this machine stopped for {STILL[0]:.1f} s"
                  + (f", and {', '.join(old)} passed the 2 minutes during the step" if old else "") + f" ({why})")
            raise SystemExit(3)
        print("\n".join(self.story[-25:]))
        print(f"\nFAIL at step {len(self.story)}: {why}")
        for l in self.phone(do="log", last=30).get("lines", []):
            print("   phone:", l.get("time", "")[11:], l.get("what"), l.get("peer_name", ""), l.get("note", ""), l.get("kind", ""), l.get("ctr", ""))
        for p in self.pcs.values():
            for l in p.engine.log_lines[-12:]:
                print(f"   {p.name}:", str(l.get("time", ""))[11:], l.get("what"), l.get("peer_name", ""), l.get("note", ""), l.get("kind", ""), l.get("ctr", ""))
        raise SystemExit(1)

    def live(self, steps):
        habits = [(self.copy_on_pc, 22), (self.copy_on_both, 5), (self.copy_on_phone, 17), (self.copy_again_on_phone, 5), (self.hold_button, 4), (self.get_other, 1), (self.take_photo, 6), (self.control_center, 9), (self.paste, 10),
                  (self.open_app, 3), (self.open_and_send, 7), (self.leave_app, 12), (self.time_passes, 8), (self.laptop, 4), (self.restart_app, 1)]
        self.check()
        while len(self.story) < steps:
            # too close to the 2 minutes to say which side of them the machines will find themselves on
            if any(c and FRESH - 12 < c.age < FRESH + 2 for c in list(self.last.values()) + [self.waiting]): self.time_passes(20)
            if any(FRESH - 12 < time.time() - t < FRESH + 2 for t in ([self.seen_at] + ([self.also_at] if self.also else []))): self.time_passes(20)
            self.fresh = [c for c in list(self.last.values()) + [self.waiting] if c and c.age < FRESH - 12]
            STILL[0] = 0
            # mostly the button is held for a reason: something was copied that isn't across yet
            reason = self.touched or any(c and c.origin != "phone" and c.id not in self.handled for c in self.last.values())
            other = self.front and self.also and time.time() - self.also_at < FRESH        # and Get, mostly while the line is there
            self.rnd.choices([h for h, _ in habits], [40 if reason and h == self.hold_button else 25 if other and h == self.get_other else w for h, w in habits])[0]()
            self.check()


def pair(phone, pc):
    """As a person does it: the code from the computer typed on the phone, the two numbers compared, yes on both. The
    first time the person sees a wrong number and says no, and nobody may be paired."""
    for wrong in (True, False):
        pc.ui.sas = pc.ui.respond = None
        code = pc.engine.start_invite()
        phone(do="pair", code=code, address=f"127.0.0.1:{pc.lan.tcp_port}")
        if not wait(lambda: phone(do="pairing")["number"] and pc.ui.sas, 15): raise SystemExit("FAIL pairing: no number appeared: " + str(phone(do="pairing")))
        mine, theirs = phone(do="pairing")["number"], pc.ui.sas
        if mine != theirs: raise SystemExit(f"FAIL pairing: the numbers differ, {mine} and {theirs}")
        phone(do="match", yes=not wrong)
        if wrong:
            wait(lambda: phone(do="pairing")["state"] == "not paired", 10)
            pc.ui.respond(False)
            if phone(do="state")["members"]: raise SystemExit("FAIL pairing: a no still paired the phone")
            pc.drop("iPhone"); pc.engine.cancel_invite()
        else:
            pc.ui.respond(True)
            if not wait(lambda: phone(do="pairing")["state"] == "paired", 15): raise SystemExit("FAIL pairing: " + str(phone(do="pairing")))
    print("PASS pairing: a wrong number refused, then the same 6-digit number on both")


def main():
    a = argparse.ArgumentParser()
    a.add_argument("--drive", type=int); a.add_argument("--device", default="booted")
    a.add_argument("--seed", type=int); a.add_argument("--steps", type=int, default=150)
    a.add_argument("--apple", action="store_true", help="the second computer is a MacBook sharing Apple's Universal Clipboard with the phone")
    a.add_argument("--story", help="write what the person did to this file")
    o = a.parse_args()
    seed = o.seed if o.seed is not None else random.SystemRandom().randrange(100000)
    folder = tempfile.mkdtemp(prefix="cb-human-")
    pcs = two_pcs(folder, o.apple)
    if o.drive:
        phone = Drive(o.drive, device=o.device)
    else:
        from phone_stub import Stub
        phone = Stub(folder); phone.open()
    pair(phone, pcs[0])
    phone(do="knows", id=pcs[1].engine.me["id"], address=f"127.0.0.1:{pcs[1].lan.tcp_port}")
    if not wait(lambda: phone(do="state")["links"] == 2, 30):
        for l in phone(do="log", last=40).get("lines", []) + [x for p in pcs for x in p.engine.log_lines[-15:]]: print("  ", {k: v for k, v in l.items() if k != "time"})
        raise SystemExit("FAIL: the phone did not link to both computers")
    phone(do="copy", text="before everything")
    p = Person(phone, pcs, seed)
    p.clip["phone"], p.touched, p.names[("text", "before everything")] = ("text", "before everything"), True, '"before everything"'
    p.data[("text", "before everything")] = "before everything"
    p.ctr = {m: 0 for m in p.all}
    t0 = time.time()
    threading.Thread(target=watch, daemon=True).start()
    try:
        p.live(o.steps)
    finally:
        if o.story:
            with open(o.story, "w") as f: f.write(f"seed {seed}\n" + "\n".join(p.story) + "\n")
    print(f"PASS a person copying and pasting: {len(p.story)} steps in {time.time() - t0:.0f} s, seed {seed}; the button: "
          + ", ".join(f"{k} {v}" for k, v in sorted(p.did.items())))


if __name__ == "__main__":
    main()
