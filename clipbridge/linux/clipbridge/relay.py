"""The optional biz-cord account: linking this machine, the relay for copies between networks, and joining a
group from somewhere else. Interface: clipbridge/docs/RELAY-API.md. Nothing here runs unless the machine is
linked, and the inbox is only polled while something actually needs the relay."""
import json
import os
import struct
import threading
import time
import urllib.error
import urllib.request
from urllib.parse import urlparse

from . import crypto as C
from . import proto as P


class RelayError(Exception):
    def __init__(self, code, error, usage=None):
        super().__init__(error)
        self.code, self.error, self.usage = code, error, usage


class RelayClient:
    kind = "relay"

    def __init__(self, engine):
        self.e = engine
        self.machines = {}        # machine_id -> record (same account)
        self.usage = None         # {"used", "limit", "resets_at"}
        self.pipes = {}           # pipe_id hex -> _RelayPipe
        self.probes = {}          # pipe_id hex -> (event, box)
        self.link_state = None    # None | {"code", "url"} while waiting for approval
        self.error = None
        self._wake = threading.Event()
        self._busy = 0            # joins in progress
        self._refreshed = 0
        self.stop = False
        engine.relay = self
        engine.transports.append(self)
        threading.Thread(target=self._loop, daemon=True).start()

    # ---- http --------------------------------------------------------------------------------------------
    @property
    def base(self):
        return self.e.store.get("relay_url").rstrip("/")

    @property
    def linked(self):
        return bool(self.e.store.get("linked"))

    def _call(self, method, path, obj=None, auth=True, timeout=30):
        url = self.base + path
        body = json.dumps(obj, separators=(",", ":")).encode() if obj is not None else b""
        req = urllib.request.Request(url, data=body if method == "POST" else None, method=method)
        req.add_header("Content-Type", "application/json")
        if auth:
            u = urlparse(url)
            t = int(time.time())
            full = u.path + ("?" + u.query if u.query else "")
            sig = self.e.store.sign.sign(C.http_sig_message(method, full, t, body))
            req.add_header("X-CB-Machine", self.e.me["id"])
            req.add_header("X-CB-Time", str(t))
            req.add_header("X-CB-Sig", C.b64(sig))
        try:
            with urllib.request.urlopen(req, timeout=timeout) as r:
                out = json.loads(r.read() or b"{}")
        except urllib.error.HTTPError as ex:
            try:
                d = json.loads(ex.read() or b"{}")
            except Exception:
                d = {}
            if d.get("usage"):
                self.usage = d["usage"]
            if ex.code == 401 and auth:
                self.e.store.set("linked", False)
                self.e.ui.state_changed()
            raise RelayError(ex.code, d.get("error", f"http {ex.code}"), d.get("usage"))
        except Exception as ex:
            raise RelayError(0, f"offline: {ex}")
        if out.get("usage"):
            self.usage = out["usage"]
        return out

    # ---- linking -----------------------------------------------------------------------------------------
    def link(self, open_url):
        """Starts linking. `open_url(url)` opens the browser. Returns the code shown on the web page."""
        me = self.e.me
        r = self._call("POST", "/link/start", {"machine_id": me["id"], "sign_pub": me["sign_pub"],
                                               "agree_pub": me["agree_pub"], "name": me["name"],
                                               "platform": me["platform"]}, auth=False)
        self.link_state = {"code": r["code"], "url": r["url"]}
        self.e.ui.state_changed()
        open_url(r["url"])

        def poll():
            end = time.time() + r.get("expires_in", 600)
            while time.time() < end and self.link_state:
                time.sleep(r.get("interval", 3))
                try:
                    s = self._call("GET", "/link/status?link_id=" + r["link_id"], auth=False)["status"]
                except RelayError:
                    continue
                if s == "approved":
                    self.e.store.set("linked", True)
                    self.e._log(what="linked to account", src="relay")
                    break
                if s in ("denied", "expired"):
                    break
            self.link_state = None
            self.refresh(force=True)
            self._wake.set()
            self.e.ui.state_changed()
        threading.Thread(target=poll, daemon=True).start()
        return r["code"]

    def unlink(self):
        try:
            self._call("POST", "/unlink", {})
        except RelayError:
            pass
        self.e.store.set("linked", False)
        self.machines = {}
        self.e.ui.state_changed()

    def refresh(self, force=False):
        if not self.linked or (not force and time.time() - self._refreshed < 60):
            return
        self._refreshed = time.time()
        try:
            r = self._call("GET", "/machines")
            self.machines = {m["machine_id"]: m for m in r.get("machines", [])}
            self.error = None
        except RelayError as ex:
            self.error = ex.error
        self.e.ui.state_changed()

    def can_reach(self, mid):
        return self.linked and mid in self.machines

    # ---- sending -----------------------------------------------------------------------------------------
    def send_copy(self, member, obj):
        boxed = C.seal_to(self.e.store.agree, self.e.me["id"], C.unb64(member["agree_pub"]), member["id"],
                          json.dumps(obj, separators=(",", ":")).encode())
        self._call("POST", "/send", {"to": [member["id"]], "kind": "copy", "payload": C.b64(boxed)})

    def send_members(self, msg):
        if not self.linked:
            return
        for m in self.e.members():
            if m["id"] in self.machines and not self.e.has_session(m["id"]):
                boxed = C.seal_to(self.e.store.agree, self.e.me["id"], C.unb64(m["agree_pub"]), m["id"],
                                  json.dumps(msg, separators=(",", ":")).encode())
                try:
                    self._call("POST", "/send", {"to": [m["id"]], "kind": "control", "payload": C.b64(b"\x43" + boxed)})
                except RelayError:
                    pass

    def _control(self, to, payload):
        self._call("POST", "/send", {"to": to, "kind": "control", "payload": C.b64(payload)})

    # ---- polling -----------------------------------------------------------------------------------------
    def _needed(self):
        if not self.linked or not self.e.store.get("enabled"):
            return False
        if self._busy or self.pipes or self.e.invite_open():
            return True
        return any(m["id"] in self.machines and not self.e.has_session(m["id"]) for m in self.e.members())

    def group_changed(self): self._wake.set()
    def invite_changed(self): self._wake.set()

    def _loop(self):
        while not self.stop:
            if not self.linked:
                self._wake.wait(5)
                self._wake.clear()
                continue
            self.refresh()
            if not self._needed():
                self._wake.wait(5)
                self._wake.clear()
                continue
            try:
                r = self._call("GET", "/inbox?wait=20", timeout=40)
                self.error = None
            except RelayError as ex:
                self.error = ex.error
                self._wake.wait(10)
                self._wake.clear()
                continue
            for m in r.get("messages", []):
                try:
                    self._on_message(m)
                except Exception as ex:
                    self.e._log(what="failed", src="relay", note=f"bad relay message: {ex}")
            wait = float(r.get("retry_after", 3))
            if wait > 0:
                self._wake.wait(wait)
                self._wake.clear()

    def _on_message(self, m):
        frm, payload = m["from"], C.unb64(m["payload"])
        if m["kind"] == "copy" or payload[:1] == b"\x43":
            boxed = payload[1:] if payload[:1] == b"\x43" else payload
            g = self.e.group
            ent = g["members"].get(frm) if g and frm not in g["removed"] else None
            if not ent:
                return self.e._log(what="refused", src="relay", note="not a member of this group")
            obj = json.loads(C.open_from(self.e.store.agree, self.e.me["id"], C.unb64(ent["agree_pub"]), frm, boxed))
            if obj.get("t") == "copy" and m["kind"] == "copy":
                self.e.on_relay_copy(frm, obj)
            elif obj.get("t") == "members":
                self.e._merge_members(obj, from_id=frm)
            return
        typ, pid = payload[0], payload[1:9].hex()
        if typ == 0x41:      # "is this invite yours?"
            inv = self.e.invite_open()
            if inv and payload[9:17] == C.invite_tag(inv["key"]) and pid not in self.pipes:
                pipe = _RelayPipe(self, frm, pid)
                self.pipes[pid] = pipe
                self._control([frm], b"\x42" + bytes.fromhex(pid))
                threading.Thread(target=self._serve_pairing, args=(pipe,), daemon=True).start()
        elif typ == 0x42:
            w = self.probes.get(pid)
            if w:
                w[1].setdefault("from", frm)
                w[0].set()
        elif typ == 0x40:
            p = self.pipes.get(pid)
            if p and p.peer == frm:
                (seq,) = struct.unpack(">I", payload[9:13])
                p.arrived(seq, payload[13:])

    def _serve_pairing(self, pipe):
        try:
            first = pipe.recv(P.HS_TIMEOUT)
            from .engine import _Replay
            self.e.handle_pairing_pipe(_Replay(pipe, first))
        except Exception:
            pipe.close()

    def find_invite(self, ikey, timeout):
        """Asks this account's other machines which one has this invite open. Returns a Pipe or None."""
        if not self.linked:
            return None
        self.refresh(force=True)
        others = [m for m in self.machines if m != self.e.me["id"]]
        if not others:
            return None
        pid = os.urandom(8)
        ev, box = threading.Event(), {}
        self.probes[pid.hex()] = (ev, box)
        self._busy += 1
        self._wake.set()
        try:
            self._control(others, b"\x41" + pid + C.invite_tag(ikey))
            if not ev.wait(timeout):
                return None
            pipe = _RelayPipe(self, box["from"], pid.hex())
            self.pipes[pid.hex()] = pipe
            return pipe
        except RelayError:
            return None
        finally:
            self.probes.pop(pid.hex(), None)
            self._busy -= 1


class _RelayPipe(P.QueuePipe):
    """An ordered pipe carried as relay control messages: 0x40 | pipe id (8) | seq (u32) | frame."""

    def __init__(self, client, peer, pid):
        super().__init__(self._out, "relay")
        self.c, self.peer, self.pid = client, peer, pid
        self._sseq, self._rseq, self._held = 0, 0, {}

    def _out(self, frame):
        seq = self._sseq
        self._sseq += 1
        try:
            self.c._control([self.peer], b"\x40" + bytes.fromhex(self.pid) + struct.pack(">I", seq) + frame)
        except RelayError as ex:
            raise P.PipeClosed(str(ex))

    def arrived(self, seq, frame):
        self._held[seq] = frame
        while self._rseq in self._held:
            self.feed(self._held.pop(self._rseq))
            self._rseq += 1

    def close(self):
        self.c.pipes.pop(self.pid, None)
        super().close()
        self.c._wake.set()
