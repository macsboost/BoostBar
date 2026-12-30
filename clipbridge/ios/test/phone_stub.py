"""Stands in for the iPhone app: the same rules as Phone.swift and Across.swift on the Python core, answering the same
commands as Drive.swift. It lets the random person be tried on any machine, without Xcode. It proves nothing about iOS."""
import base64
import hashlib
import os
import threading
import time

from pcs import C, Engine, Lan, NullUI, Store, png_size, shut, wait, png_look

CATCH_UP = 120.0


class Stub(NullUI):
    def __init__(self, folder):
        self.folder = folder
        self.pb, self.count = None, 0             # the clipboard: ("text", s) or ("picture", bytes)
        self.seen, self.seen_count, self.handled = None, None, None
        self.lan, self.lately = None, set()
        self.boot()

    def boot(self):
        """The app starts: only what it stored is left."""
        self.waiting, self.coming, self.greeted, self.sends, self.busy, self.front = None, None, set(), {}, 0, False
        self.aside = None                         # a computer's copy the phone's went across over: (copy, when, the clipboard's count)
        self.e = Engine(Store(os.path.join(self.folder, "phone.json"), "iPhone", "ios"), self, self)
        self.e.my_os = "ios"
        self.e.on_peer_up = lambda i: self.greeted.add(i)
        self.e.on_peer_down = lambda i: self.greeted.discard(i)

    def restart(self):
        self.front = False; self.stop(); self.e.clip = None; self.boot(); self.open()

    # links
    def start(self):
        if not self.lan:
            self.lan = Lan(self.e)
        self.call()

    def call(self):
        for m in self.e.members():
            if not self.e.has_session(m["id"], "network"):
                self.e._dial_where(m["id"])

    def stop(self):
        if self.front or self.busy or not self.lan:
            return
        lan, self.lan = self.lan, None
        self.e.transports.remove(lan); shut(lan)
        for ss in list(self.e.sessions.values()):
            for s in list(ss):
                s.close()

    def open(self): self.front = True; self.start(); self.incoming() and self.offer(self.waiting)
    def leave(self): self.front = False; self.stop()

    # the core's clipboard
    def will_write(self, meta, frm): self.coming = meta
    def write_text(self, t): self.arrived(("text", t))
    def write_rich(self, text, html, rtf): self.arrived(("text", text))
    def write_image(self, data, mime): self.arrived(("picture", data))
    def look(self, data, mime): return png_look(data)
    def write_files(self, d): pass
    def write_offer(self, m, d): pass

    def arrived(self, clip):
        meta = self.coming or self.e.latest["meta"]
        self.coming = None
        if meta["origin"] == self.e.me["id"] or meta["id"] == self.handled:
            return
        self.waiting = {"id": meta["id"], "at": meta["ts"] / 1000, "clip": clip, "from": self.e.name_of(meta["origin"])}
        self.aside = None
        if not self.busy:
            self.offer(self.waiting)

    def incoming(self):
        w = self.waiting
        return w if w and w["id"] != self.handled and time.time() - w["at"] < CATCH_UP else None

    def offer(self, w):
        if self.pb is not None and self.seen_count != self.count:
            return
        self.put(w)

    def set(self, clip): self.pb = clip; self.count += 1
    def put(self, w): self.set(w["clip"]); self.saw(w["clip"]); self.done(w)
    def saw(self, clip): self.seen, self.seen_count = clip, self.count
    def done(self, w): self.handled = w["id"]; self.waiting = None

    def transfer(self, t):
        if t.direction == "send":
            self.sends[t.id] = t

    def reach(self):
        self.start()
        n, t0 = len(self.e.members()), time.time()
        first = None
        last = t0
        while time.time() - t0 < 5:
            up = len(self.greeted)
            if up and first is None:
                first = time.time()
            if up == n or (first and time.time() - first > (0.7 if self.lately <= self.greeted else 2)):
                break
            if time.time() - last > 1:
                last = time.time(); self.call()
            time.sleep(0.02)
        self.lately = set(self.greeted)
        if self.greeted: time.sleep(0.3)

    def look(self):
        """The paperclip's color. (The phone asks without taking the copy; this stand-in links as usual, and says so.)"""
        asleep = not self.front
        if asleep:
            self.busy += 1
            try: self.reach()
            finally: self.busy -= 1; self.stop()
        return {"green": bool(self.incoming()), "linked": asleep}

    def tap(self, green):
        if not green: return self.press(None)
        self.busy += 1
        try:
            self.reach()
            w = self.incoming()
            if w: self.put(w)
            return {"message": f"From {w['from']}" if w else "Nothing new to copy"}
        finally:
            self.busy -= 1
            self.stop()

    def press(self, choice, photo=None, auto=False):
        self.busy += 1
        try:
            self.reach()
            if not self.greeted:
                return {"way": "nothing", "asked": False, "message": "None of your machines answered."}
            if photo:
                self.push(("picture", photo))
                return {"message": f"Photo sent to {len(self.greeted)}"}
            t = self.incoming()
            if t and t["clip"] == self.pb:
                self.saw(self.pb); self.done(t)
                return {"way": "nothing", "asked": False, "message": "Already on both"}
            theirs, new = self.incoming(), self.pb is not None and self.pb != self.seen
            # the last copy wins (December 29, 2026): the phone's, when it has something new. Opening doesn't send what
            # is the group's newest copy already; a computer's copy still comes then
            asked = False
            if new and auto and self.known(self.pb):
                new = False
                self.saw(self.pb)
                if not theirs:
                    return {"way": "nothing", "asked": False, "message": "Already on your machines"}
            way = "send" if new else "get" if theirs else "nothing"
            if way == "get":
                self.put(theirs)
            elif way == "send":
                self.push(self.pb)
                self.saw(self.pb)
                if theirs:                    # set aside for Get
                    self.done(theirs)
                    self.aside = (theirs, time.time(), self.count)
            return {"way": way, "asked": asked, "message": {"send": f"Sent to {len(self.greeted)}", "nothing": "Nothing new to copy"}.get(way, "")}
        finally:
            self.busy -= 1
            self.stop()

    def known(self, clip):
        d = clip[1].encode() if clip[0] == "text" else clip[1]
        meta = {"kind": "text" if clip[0] == "text" else "image", "sha256": hashlib.sha256(d).hexdigest()}
        if clip[0] != "text": meta["width"], meta["height"] = png_size(d)
        # (nothing here comes with Apple's mark, so only the group's newest copy counts)
        return self.e._not_new(meta, d, png_look(d) if clip[0] != "text" else None, "this machine", True, newest_only=True)

    def aside_now(self):
        a = self.aside
        return a[0] if a and time.time() - a[1] < CATCH_UP and a[2] == self.count else None

    def get_aside(self):
        w = self.aside_now()
        if w: self.set(w["clip"]); self.saw(w["clip"])
        self.aside = None
        return {"got": bool(w)}

    def push(self, clip):
        self.sends = {}
        for again in (False, True):           # what arrived within 1.5 s looks like an echo to the core
            if again:
                if self.sends: break
                time.sleep(1.6)
            self.e.local_change_started()
            if clip[0] == "text": self.e.clipboard_changed(clip[1], force=True)
            else: self.e.clipboard_image(clip[1], "image/png", *png_size(clip[1]), force=True)
        wait(lambda: self.sends and all(t.state != "active" for t in self.sends.values()), 10)
        time.sleep(0.1)

    def __call__(self, **m):
        d = m["do"]
        if d == "copy": self.set(("text", m["text"]))
        elif d == "picture": self.set(("picture", base64.b64decode(m["data"])))
        elif d == "paste":
            if self.pb is None: return {"kind": "nothing"}
            return {"kind": "text", "text": self.pb[1]} if self.pb[0] == "text" else {"kind": "picture", "sha": hashlib.sha256(self.pb[1]).hexdigest()}
        elif d == "press": return self.press(m.get("choice"))
        elif d == "also": return self.get_aside()
        elif d == "older": return {"said": self.e.get_older()}       # Get beside "Copied 6 min ago on Office PC"
        elif d == "opened":
            self.open()
            return self.press(m.get("choice"), auto=True) if self.pb is not None and self.seen_count != self.count else {"way": "nothing", "asked": False, "message": ""}
        elif d == "photo": return self.press(None, base64.b64decode(m["data"]))
        elif d == "look": return self.look()
        elif d == "tap": return self.tap(m["green"])
        elif d == "open": self.open()
        elif d == "leave": self.leave()
        elif d == "knows":
            a = self.e.store.get("addrs", {}) or {}
            a[m["id"]] = {"lan": [m["address"]], "at": int(time.time())}
            self.e.store.set("addrs", a)
            if self.front: self.call()
        elif d == "age":
            if self.waiting: self.waiting["at"] -= m["secs"]
            if self.aside: self.aside = (self.aside[0], self.aside[1] - m["secs"], self.aside[2])
            if self.e.latest:
                self.e.latest["meta"]["ts"] -= int(m["secs"] * 1000)
                self.e.latest["at"] -= m["secs"]
                self.e.latest["seen"] -= m["secs"]
        elif d == "state":
            o = self.e.older_offer()
            return {"waiting": bool(self.incoming()), "also": bool(self.aside_now()),
                    "older": f"Copied {max(1, int(o['age'] // 60))} min ago on {o['name']}" if o else "", "links": len(self.greeted), "members": len(self.e.members())}
        elif d == "pair":
            host, port = m["address"].split(":")
            r = {}
            self._num, self._ev, self._pairing = "", threading.Event(), "looking"
            def confirm(sas, peer):
                self._num = sas; self._ev.wait(60); return self._yes
            def go():
                p = self.lan.dial((host, int(port)))
                ok = self.e.join_with_pipe(p, C.invite_key(m["code"]), lambda s, x: None, confirm)
                self._pairing, self._num = ("paired" if ok else "not paired"), ""
            threading.Thread(target=go, daemon=True).start()
        elif d == "pairing": return {"state": self._pairing, "number": self._num}
        elif d == "match": self._yes = m["yes"]; self._ev.set()
        elif d == "log": return {"lines": self.e.log_lines[-m["last"]:]}
        return {"ok": True}
