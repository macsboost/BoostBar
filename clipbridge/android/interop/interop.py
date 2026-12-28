#!/usr/bin/env python3
"""Interoperation test: the Android core (Kotlin, run on the JVM) against the ClipBridge reference (the Python core in
clipbridge/linux), on the loopback network with the real beacons, TCP sessions and pairing messages.

    python3 interop.py <java class path of the built core>

Run by the android job in .github/workflows/clipbridge.yml. Prints one PASS or FAIL line per step and exits 1 on any
failure. Needs python3-cryptography (as the reference does)."""
import base64
import hashlib
import json
import os
import queue
import subprocess
import sys
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "..", "linux"))
from clipbridge.engine import Engine, NullUI      # noqa: E402
from clipbridge.lan import Lan                    # noqa: E402
from clipbridge.store import Store                # noqa: E402

PORT = 46000 + os.getpid() % 900
PORT6 = PORT + 1000          # the IPv6-only part's beacon port
TMP = tempfile.mkdtemp(prefix="cb-interop-")
RESULTS = []
REFS = {}
NODES = []


class FakeClip:
    """As in the reference's own tests: behaves like a clipboard watcher, reporting every change (its own writes too)."""
    def __init__(self): self.value, self.engine, self.writes = None, None, 0
    def write_text(self, t):
        self.value = t; self.writes += 1
        self.engine.local_change_started(); self.engine.clipboard_changed(t)
    def write_image(self, data, mime):
        self.value = (mime, data); self.writes += 1
        self.engine.local_change_started(); self.engine.clipboard_image(data, mime, 640, 480)
    def write_files(self, data): self.value = ("files", data); self.writes += 1
    def write_rich(self, text, html, rtf): self.value = ("rich", text, html, rtf); self.writes += 1
    def write_offer(self, meta, manifest): self.value = ("offer", meta, manifest); self.writes += 1
    def user_copies(self, t):
        self.engine.local_change_started(); self.value = t; self.engine.clipboard_changed(t)


class UI(NullUI):
    def __init__(self): self.sas, self.approve, self.removed = None, True, False
    def join_request(self, peer, sas, respond): self.sas = sas; respond(self.approve)
    def removed_from_group(self): self.removed = True


def reference(name, v6only=False):
    clip, ui = FakeClip(), UI()
    e = Engine(Store(os.path.join(TMP, name + ".json"), name, "linux"), clip, ui)
    clip.engine = e
    lan = Lan(e, port=PORT6 if v6only else PORT, loopback_only=True, ipv4=not v6only)
    REFS[name] = e
    return e, clip, ui, lan


class Kotlin:
    """One Android-core member in its own process, driven over standard input and output."""
    def __init__(self, classpath, name, v6only=False):
        self.name, self.q, self.log = name, {}, []
        NODES.append(self)
        java = ["java", "-cp", classpath] if v6only else ["java", "-Djava.net.preferIPv4Stack=true", "-cp", classpath]
        self.p = subprocess.Popen(java + ["com.macsboost.clipbridge.core.Cli", "node", TMP, name,
                                          str(PORT6 if v6only else PORT)] + (["v6only"] if v6only else []),
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1)
        threading.Thread(target=self._read, daemon=True).start()
        ready = self.expect("ready", 30)
        self.id, self.tcp = ready["id"], ready["tcp"]

    def _read(self):
        for line in self.p.stdout:
            try:
                ev = json.loads(line)
            except ValueError:
                continue
            if ev.get("ev") == "log":
                self.log.append(ev["line"])
            else:
                self.queue(ev.get("ev")).put(ev)

    def queue(self, ev):
        return self.q.setdefault(ev, queue.Queue())

    def cmd(self, line):
        self.p.stdin.write(line + "\n"); self.p.stdin.flush()

    def expect(self, ev, secs=10, **match):
        """The next event of this kind."""
        end = time.time() + secs
        while time.time() < end:
            try:
                e = self.queue(ev).get(timeout=max(0.01, end - time.time()))
            except queue.Empty:
                break
            if all(e.get(k) == v for k, v in match.items()):
                return e
        raise AssertionError(f"{self.name}: no '{ev}' {match or ''} within {secs} s")

    def status(self):
        self.cmd("status")
        return self.expect("status")

    def whats(self): return [l.get("what") for l in self.log]

    def text(self, t):
        self.cmd("text " + base64.b64encode(t.encode()).decode())
        return self.expect("said")["said"]

    def quit(self):
        try:
            self.cmd("quit"); self.p.wait(5)
        except Exception:
            self.p.kill()


def wait(cond, secs=10.0):
    end = time.time() + secs
    while time.time() < end:
        if cond(): return True
        time.sleep(0.02)
    return cond()


def step(name, f):
    try:
        ok = f()
        note = ""
    except Exception as x:
        ok, note = False, f"  ({type(x).__name__}: {x})"
    RESULTS.append(bool(ok))
    print(("PASS " if ok else "FAIL ") + name + note, flush=True)
    return ok


def main():
    cp = sys.argv[1]
    a, ca, ua, la = reference("alpha")
    k = Kotlin(cp, "pixel")
    print(f"reference alpha {a.me['id'][:8]} and Android core pixel {k.id[:8]} on 127.0.0.1, beacon port {PORT}", flush=True)

    def join_reference():
        code = a.start_invite()
        k.cmd("join " + code[:4].lower() + "-" + code[4:])
        sas = k.expect("sas", 12)
        joined = k.expect("joined", 12)
        return (sas["sas"] == ua.sas and len(sas["sas"]) == 6 and sas["name"] == "alpha" and joined["result"] == "ok"
                and wait(lambda: a.invite is None))
    step("Android joins the reference's group with a code; both show the same 6-digit number", join_reference)
    step("found by beacon and linked by a member session, both ways",
         lambda: wait(lambda: a.has_session(k.id) and k.status()["linked"] == 1, 15))

    def text_in():
        ca.user_copies("from the reference: ünïcödé ✓")
        e = k.expect("clip", 10)
        return e["kind"] == "text" and e["text"] == "from the reference: ünïcödé ✓" and e["from"] == "alpha"
    step("text from the reference arrives on Android", text_in)

    def text_out():
        n = ca.writes
        said = k.text("from Android")
        return said.startswith("Sending to 1") and wait(lambda: ca.value == "from Android") and ca.writes == n + 1
    step("text from Android arrives on the reference, written once", text_out)

    def image_in():
        data = os.urandom(300_000)
        a.local_change_started(); a.clipboard_image(data, "image/png", 640, 480)
        e = k.expect("clip", 15)
        return e["kind"] == "image" and e["mime"] == "image/png" and e["sha256"] == hashlib.sha256(data).hexdigest()
    step("a picture from the reference arrives on Android, byte for byte", image_in)

    def image_out():
        k.cmd("image image/jpeg 2500000")
        sha = k.expect("said")["sha256"]
        return wait(lambda: isinstance(ca.value, tuple) and ca.value[0] == "image/jpeg"
                    and hashlib.sha256(ca.value[1]).hexdigest() == sha, 20)
    step("a 2.5 MB picture from Android arrives on the reference, byte for byte", image_out)

    def rich_in():
        a.local_change_started(); a.clipboard_rich("bold move", html=b"<b>bold</b> move", rtf=b"{\\rtf1 bold move}")
        e = k.expect("clip", 10)
        return e["kind"] == "text" and e["text"] == "bold move" and e["html"] == "<b>bold</b> move"
    step("formatted text from the reference arrives on Android as text with its HTML", rich_in)

    def limit_receive():
        k.cmd("limit receive 2"); k.expect("limit")
        before = k.whats().count("refused a copy")
        a.local_change_started(); a.clipboard_image(os.urandom(2 * 1024 * 1024 + 1), "image/png", 640, 480)
        declined = wait(lambda: k.whats().count("refused a copy") == before + 1, 10) and k.queue("clip").empty()
        k.cmd("limit receive 16"); k.expect("limit")
        data = os.urandom(6 * 1024 * 1024)             # over 4 MB: written to a file as it arrives, not held in memory
        a.local_change_started(); a.clipboard_image(data, "image/jpeg", 640, 480)
        e = k.expect("clip", 20)
        k.cmd("limit receive 128"); k.expect("limit")
        return declined and e["file"] is True and e["size"] == len(data) and e["sha256"] == hashlib.sha256(data).hexdigest()
    step("copy limit: Android declines a picture over what it is set to accept, and takes a 6 MB one into a file", limit_receive)

    def limit_send():
        n = ca.writes
        k.cmd("limit send 1"); k.expect("limit")
        k.cmd("image image/png 1500000")
        said = k.expect("said")["said"]
        k.cmd("limit send 128"); k.expect("limit")
        time.sleep(0.3)
        return said.startswith("Too big to send") and ca.writes == n
    step("copy limit: Android does not send a picture over what it is set to send", limit_send)

    # ---- files and folders (PROTOCOL.md sections 9 and 11) -----------------------------------------------------
    def tree(root, spec):
        """Makes files under root: {relative path: bytes}; returns the top-level paths."""
        for rel, data in spec.items():
            p = os.path.join(root, *rel.split("/"))
            os.makedirs(os.path.dirname(p), exist_ok=True)
            with open(p, "wb") as f:
                f.write(data)
        return sorted({os.path.join(root, rel.split("/")[0]) for rel in spec})

    def digests(spec):
        return sorted((rel, hashlib.sha256(d).hexdigest()) for rel, d in spec.items())

    def files_in():
        spec = {"Trip/notes.txt": "ünïcödé notes".encode(), "Trip/maps/route.gpx": os.urandom(40_000), "photo.jpg": os.urandom(200_000)}
        root = tempfile.mkdtemp(dir=TMP)
        a.local_change_started(); a.clipboard_paths(tree(root, spec))
        e = k.expect("clip", 15)
        got = sorted((f["name"], f["sha256"]) for f in e["files"])
        return e["kind"] == "files" and sorted(e["tops"]) == ["Trip", "photo.jpg"] and got == digests(spec)
    step("a small copy of files and a folder from the reference arrives on Android, under exact names", files_in)

    def offer_in():
        spec = {"Big/video.mp4": os.urandom(12 * 1024 * 1024), "Big/sub/b.bin": os.urandom(300_000), "readme.txt": b"hi"}
        root = tempfile.mkdtemp(dir=TMP)
        a.local_change_started(); a.clipboard_paths(tree(root, spec))
        e = k.expect("clip", 15)
        if e["kind"] != "offer" or e["count"] != 3:
            return False
        k.cmd("fetch")
        f = k.expect("fetched", 60)
        got = sorted((x["name"], x["sha256"]) for x in f["files"])
        return f["note"] is None and got == digests(spec)
    step("a 12 MB copy from the reference is offered, and fetched by Android when pasted, byte for byte", offer_in)

    def files_out():
        spec = {"Notes/a.txt": b"from the phone", "Notes/empty/.keep": b"", "pic.png": os.urandom(100_000)}
        root = tempfile.mkdtemp(dir=TMP)
        k.cmd("files " + " ".join(tree(root, spec)))
        said = k.expect("said")["said"]
        if not wait(lambda: isinstance(ca.value, tuple) and ca.value[0] == "files", 15):
            return False
        from clipbridge.engine import unpack_bundle
        files, dirs = unpack_bundle(ca.value[1])
        got = sorted((n, hashlib.sha256(d).hexdigest()) for n, d, _ in files)
        return said.startswith("Sending") and got == digests(spec) and "Notes/empty" in dirs
    step("a small copy of files and folders from Android arrives on the reference as one bundle", files_out)

    def offer_out():
        spec = {"Album/one.jpg": os.urandom(6 * 1024 * 1024), "Album/two.jpg": os.urandom(5 * 1024 * 1024)}
        root = tempfile.mkdtemp(dir=TMP)
        k.cmd("files " + " ".join(tree(root, spec)))
        said = k.expect("said")["said"]
        if not wait(lambda: isinstance(ca.value, tuple) and ca.value[0] == "offer", 15):
            return False
        dest = tempfile.mkdtemp(dir=TMP)
        tops, why = a.fetch_offer(ca.value[1], ca.value[2], dest)
        got = []
        for d, _, fs in os.walk(dest):
            for n in fs:
                p = os.path.join(d, n)
                got.append((os.path.relpath(p, dest).replace(os.sep, "/"), hashlib.sha256(open(p, "rb").read()).hexdigest()))
        return "ready to paste" in said and why is None and sorted(got) == digests(spec)
    step("an 11 MB copy from Android is offered, and the reference fetches it when pasted, byte for byte", offer_out)

    def big_picture_out():
        k.cmd("image image/png 34000000")
        k.expect("said")
        from clipbridge.engine import parse_manifest
        return wait(lambda: isinstance(ca.value, tuple) and ca.value[0] == "offer"
                    and [f[0] for f in parse_manifest(ca.value[2])[0]] == ["Picture.png"], 30)
    step("a 34 MB picture from Android goes as a file, Picture.png, sent when pasted", big_picture_out)

    def after_files():
        ca.user_copies("after the files")
        return k.expect("clip", 10)["text"] == "after the files"
    step("the next copy still flows after files", after_files)

    # ---- a third member, invited by Android -------------------------------------------------------------------
    b, cb, ub, lb = reference("bravo")

    def invite_reference():
        k.cmd("invite")
        code = k.expect("code")["code"]
        seen, done = {}, {}
        threading.Thread(target=lambda: done.update(r=b.join(code, lambda sas, peer: seen.update(sas=sas, name=peer["name"]))),
                         daemon=True).start()
        req = k.expect("join_request", 12)
        k.cmd("approve")
        return (wait(lambda: "r" in done, 12) and done["r"] == "ok" and req["sas"] == seen["sas"] and req["name"] == "bravo"
                and seen["name"] == "pixel")
    step("a reference machine joins with a code shown by Android, approved on Android", invite_reference)
    step("the member list spreads: all three are linked to each other",
         lambda: wait(lambda: a.has_session(b.me["id"]) and b.has_session(a.me["id"]) and b.has_session(k.id)
                      and k.status()["linked"] == 2, 20))

    def mesh():
        # A member that just joined starts counting copies at 0 and learns the group's counter from the others' hello
        # (PROTOCOL.md, `hello`); a copy made before that would rightly be dropped as old. Wait for it, as a person would.
        wait(lambda: b.group.get("ctr", 0) >= a.group.get("ctr", 0), 5)
        na = ca.writes
        while not k.queue("clip").empty(): k.queue("clip").get()
        cb.user_copies("from bravo")
        e = k.expect("clip", 10)
        time.sleep(0.5)
        return e["text"] == "from bravo" and wait(lambda: ca.value == "from bravo") and ca.writes == na + 1 and k.queue("clip").empty()
    step("a copy made on one member is applied exactly once on the others", mesh)

    def both_at_once():
        cb.user_copies("same moment, from bravo")
        k.text("same moment, from Android")
        time.sleep(2.5)
        last = list(k.queue("clip").queue)
        mine = last[-1]["text"] if last else "same moment, from Android"
        # Android can't see its own clipboard in the background, so what counts is that the two references agree and
        # that Android either kept its own copy or took the same one they hold.
        return ca.value == cb.value and ca.value in ("same moment, from bravo", "same moment, from Android") and \
            (mine == ca.value or ca.value == "same moment, from Android")
    step("two copies made within a moment on two machines end the same on all members", both_at_once)

    def outsider():
        o, co, uo, lo = reference("outsider")
        o.create_group()
        before = k.whats().count("refused")
        lo.connect("127.0.0.1", k.tcp)
        ok = wait(lambda: k.whats().count("refused") > before, 8) and not o.has_session(k.id)
        lo.close()
        return ok and k.status()["linked"] == 2
    step("a machine outside the group is refused before any copy moves", outsider)

    # ---- key pairing ------------------------------------------------------------------------------------------
    def hold(ref, kt, ref_keys, ref_ms, kt_keys, kt_ms, ref_yes=True, kt_yes=True, seen=None):
        got = {}

        def ask(peer, sas, respond):
            if seen is not None:
                seen["ref"] = sas
            respond(ref_yes)
        ref.hold_release(ref_keys, ref_ms, lambda r, note: got.update(r=r, note=note), ask)
        kt.cmd("hold-release %s %d%s" % ("+".join("%02x" % c for c in kt_keys), kt_ms, "" if kt_yes else " no"))
        res = kt.expect("hold_result", 20)
        wait(lambda: "r" in got, 20)
        return got.get("r"), res["result"]

    k2 = Kotlin(cp, "tablet")
    d, cd, ud, ld = reference("delta")

    def ready():
        d.open_hold(); k2.cmd("hold-open")
        return wait(lambda: len(d.hold_ready()) == 1 and k2.status()["ready"] == 1, 10)
    step("both pairing screens see one other machine", ready)
    step("key pairing: a different key misses on both machines, and is counted",
         lambda: hold(d, k2, [0x06], 2140, [0x07], 2140) == ("miss", "miss") and d.hold["tries"] == 19
         and k2.status()["tries"] == 19)
    step("key pairing: the same key pressed a second apart misses",
         lambda: hold(d, k2, [0x06], 2700, [0x06], 1500) == ("miss", "miss"))

    # a third machine is left on its pairing screen the whole time: it changes nothing
    idle, ci, ui_, li = reference("idle")

    def paired():
        idle.open_hold()
        if not wait(lambda: len(d.hold_ready()) == 2 and k2.status()["ready"] == 2, 10):
            return False
        r = hold(d, k2, [0x06], 2140, [0x06], 1930)
        return r == ("paired", "paired") and wait(lambda: d.has_session(k2.id) and k2.status()["linked"] == 1, 15) \
            and k2.status()["group"] == d.group["id"] and idle.hold["tries"] == 20 and not idle.group
    step("key pairing: a new reference machine and a new Android pair with a third one about", paired)
    li.close()

    def after_hold():
        cd.user_copies("paired by hand")
        return k2.expect("clip", 10)["text"] == "paired by hand"
    step("a copy flows across the pair made by key pairing", after_hold)

    # ---- one-key pairing: the same key on both, then the same 6-digit number confirmed on both -------------------
    k3 = Kotlin(cp, "phone1")
    o1, co1, uo1, lo1 = reference("oscar")

    def one_ready():
        o1.open_hold(); k3.cmd("hold-open"); k3.expect("hold", 10)
        return wait(lambda: len(o1.hold_ready()) == 1 and k3.status()["ready"] == 1, 10)

    def one_miss():
        d.close_hold(); k2.cmd("hold-close")
        return one_ready() and hold(o1, k3, [0x06], 1500, [0x07], 1500) == ("miss", "miss") and \
            hold(o1, k3, [0x06], 1500, [0x06, 0x07], 1500) == ("miss", "refused")
    step("one-key pairing: another key misses on both, and two keys are refused", one_miss)

    def one_refused():
        ok = hold(o1, k3, [0x06], 1500, [0x06], 1500, ref_yes=False) == ("closed", "closed") and one_ready()
        ok = ok and hold(o1, k3, [0x06], 1500, [0x06], 1500, kt_yes=False) == ("closed", "closed")
        return ok and not o1.members() and k3.status()["members"] == []
    step("one-key pairing: a no on either machine lets nobody in", one_refused)

    def one_paired():
        seen = {}
        if not one_ready():
            return False
        k3.queue("hold_number").queue.clear()
        r = hold(o1, k3, [0x06], 1500, [0x06], 1690, seen=seen)
        num = k3.expect("hold_number", 5)
        return r == ("paired", "paired") and seen["ref"] == num["sas"] and num["peer"] == "oscar" and \
            wait(lambda: o1.has_session(k3.id) and k3.status()["linked"] == 1, 20) and k3.status()["group"] == o1.group["id"]
    step("one-key pairing: key 5 held on both shows the same number, and two yeses pair them", one_paired)
    o1.close_hold()

    def hold_into_group():
        # Android is in a group with others, so it must be the inviter and bring the new machine in.
        e2, ce, ue, le = reference("echo")
        d.close_hold(); k2.cmd("hold-close")
        e2.open_hold(); k.cmd("hold-open")
        if not wait(lambda: len(e2.hold_ready()) == 1 and k.status()["ready"] == 1, 10):
            return False
        r = hold(e2, k, [0x08], 1500, [0x08], 1650)
        return r == ("paired", "paired") and wait(lambda: e2.group and e2.group["id"] == a.group["id"]
                                                  and e2.has_session(k.id) and a.has_session(e2.me["id"]), 20)
    step("key pairing: an Android already in a group brings in a new reference machine", hold_into_group)

    # ---- catching up, and removal ------------------------------------------------------------------------------
    def catch_up():
        nonlocal k
        k.quit()
        wait(lambda: not a.has_session(k.id), 10)
        ca.user_copies("copied while Android was away")
        time.sleep(1.0)
        k = Kotlin(cp, "pixel")                     # the same member: its state was kept
        return k.expect("clip", 25)["text"] == "copied while Android was away"
    step("a copy made while Android was away arrives when it comes back", catch_up)

    def removal():
        a.remove_member(k.id)
        k.expect("removed", 10)
        return k.status()["group"] is None and wait(lambda: not b.has_session(k.id), 10)
    step("removed by one member: Android leaves the group and every member drops it", removal)

    for x in (k, k2, k3):
        x.quit()

    # ---- an IPv6-only network (a phone's hotspot): no IPv4 on either side (PROTOCOL.md section 3, IPv6) ----------
    import socket as _s
    try:
        _t = _s.socket(_s.AF_INET6, _s.SOCK_STREAM); _t.bind(("::1", 0)); _t.close()
        have6 = True
    except OSError:
        have6 = False
    if not have6:
        print("SKIP IPv6-only steps: this machine has no ::1", flush=True)
    else:
        f, cf, uf, lf = reference("foxtrot6", v6only=True)
        k6 = Kotlin(cp, "hotspot", v6only=True)
        print(f"IPv6 only: reference foxtrot6 on [::1]:{lf.tcp_port}, Android core hotspot on [::1]:{k6.tcp}", flush=True)

        def listens6():
            _s.create_connection(("::1", k6.tcp), timeout=3).close()
            try:
                _s.create_connection(("127.0.0.1", k6.tcp), timeout=1).close()
                return False                     # it must not be on IPv4 in this mode
            except OSError:
                return True
        step("IPv6 only: Android listens on ::1 and not on 127.0.0.1", listens6)

        def join6():
            code = f.start_invite()
            k6.cmd(f"join-at {code} ::1 {lf.tcp_port}")
            sas = k6.expect("sas", 12)
            return sas["sas"] == uf.sas and k6.expect("joined", 12)["result"] == "ok"
        step("IPv6 only: Android joins the reference's group with a code over TCP on ::1", join6)

        def linked6():
            if not wait(lambda: f.has_session(k6.id) and k6.status()["linked"] == 1, 5):
                k6.cmd(f"connect ::1 {lf.tcp_port}"); k6.expect("connecting")
            if not wait(lambda: f.has_session(k6.id) and k6.status()["linked"] == 1, 15):
                return False
            k6.cmd("sessions")
            ips = k6.expect("sessions")["ips"]
            ref_ip = getattr(f.sessions[k6.id][0].pipe, "peer_ip", "")
            return ips and all(":" in i for i in ips) and ":" in (ref_ip or "")
        step("IPv6 only: a member session links them, over IPv6 on both ends", linked6)

        def text6():
            cf.user_copies("over IPv6 to Android")
            ok_in = k6.expect("clip", 10)["text"] == "over IPv6 to Android"
            return ok_in and k6.text("over IPv6 from Android").startswith("Sending to 1") and \
                wait(lambda: cf.value == "over IPv6 from Android")
        step("IPv6 only: text both ways", text6)

        def invite6():
            g, cg, ug, lg = reference("golf6", v6only=True)
            from clipbridge import crypto as CR
            k6.cmd("invite")
            code = k6.expect("code")["code"]
            done = {}

            def go():
                p = lg.find_invite(CR.invite_key(code), 5, address=("::1", k6.tcp))
                done["r"] = p is not None and g.join_with_pipe(p, CR.invite_key(code), lambda *x: None)
            threading.Thread(target=go, daemon=True).start()
            k6.expect("join_request", 12)
            k6.cmd("approve")
            return wait(lambda: done.get("r") is True, 12) and wait(lambda: len(g.members()) == 2, 10)
        step("IPv6 only: a reference machine joins with a code shown by Android, over ::1", invite6)
        k6.quit()
    ok = all(RESULTS)
    if not ok:                                     # what each Android core logged, to see why
        for x in NODES:
            print(f"--- log of {x.name}")
            for l in x.log[-80:]:
                print("   ", l)
        for name, eng in REFS.items():
            print(f"--- log of the reference {name}")
            for l in eng.log_lines[-40:]:
                print("   ", l)
    print(("PASS" if ok else "FAIL") + f" interoperation with the reference: {sum(RESULTS)} of {len(RESULTS)} steps", flush=True)
    os._exit(0 if ok else 1)


if __name__ == "__main__":
    main()
