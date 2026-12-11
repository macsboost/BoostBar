#!/usr/bin/env python3
"""Reference ClipBridge relay. It implements the interface in clipbridge/docs/RELAY-API.md in memory, for the
tests and as a working example of what biz-cord must do. It is not the production service.

  python3 mock_relay.py [port] [limit_bytes]

Test-only extra: GET /api/clipbridge/v1/link/approve?code=XXXX-XXXX&account=name stands in for the web page
where a signed-in person approves a machine."""
import base64
import hashlib
import json
import os
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "linux"))
from clipbridge import crypto as C  # noqa: E402

BASE = "/api/clipbridge/v1"
TTL = 120
MAX_PAYLOAD = 400 * 1024


class State:
    def __init__(self, limit=10 * 1024 * 1024):
        self.lock = threading.Lock()
        self.limit = limit
        self.links = {}      # link_id -> {code, machine, status, account, at}
        self.machines = {}   # machine_id -> {account, sign_pub, agree_pub, name, platform, last_seen}
        self.inbox = {}      # machine_id -> [message]
        self.used = {}       # account -> bytes this month
        self.next_id = 1
        self.requests = 0


def make_handler(st: State):
    class H(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *a): pass

        def _send(self, code, obj):
            body = json.dumps(obj).encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def _usage(self, account):
            return {"used": st.used.get(account, 0), "limit": st.limit, "resets_at": "next-month"}

        def _auth(self, body):
            mid = self.headers.get("X-CB-Machine", "")
            m = st.machines.get(mid)
            try:
                t = int(self.headers.get("X-CB-Time", "0"))
                sig = base64.b64decode(self.headers.get("X-CB-Sig", ""))
            except Exception:
                return None
            if not m or abs(time.time() - t) > 120:
                return None
            msg = C.http_sig_message(self.command, self.path, t, body)
            if not C.verify(base64.b64decode(m["sign_pub"]), msg, sig):
                return None
            m["last_seen"] = int(time.time())
            return mid, m

        def do_GET(self): self._handle(b"")

        def do_POST(self):
            n = int(self.headers.get("Content-Length", "0"))
            self._handle(self.rfile.read(n) if n else b"")

        def _handle(self, body):
            st.requests += 1
            u = urlparse(self.path)
            q = {k: v[0] for k, v in parse_qs(u.query).items()}
            path = u.path[len(BASE):] if u.path.startswith(BASE) else None
            if path is None:
                return self._send(404, {"error": "not_found"})
            try:
                data = json.loads(body) if body else {}
            except Exception:
                return self._send(400, {"error": "bad_json"})

            if path == "/link/start" and self.command == "POST":
                try:
                    sp, ap = base64.b64decode(data["sign_pub"]), base64.b64decode(data["agree_pub"])
                    assert data["machine_id"] == C.member_id(sp, ap)
                except Exception:
                    return self._send(400, {"error": "bad_machine"})
                raw = C.new_code()
                code = raw[:4] + "-" + raw[4:]
                lid = os.urandom(16).hex()
                with st.lock:
                    st.links[lid] = {"code": code, "machine": data, "status": "pending", "at": time.time()}
                return self._send(200, {"link_id": lid, "code": code, "expires_in": 600, "interval": 1,
                                        "url": f"http://{self.headers.get('Host')}/clipbridge/link?code={code}"})
            if path == "/link/status":
                l = st.links.get(q.get("link_id", ""))
                if not l:
                    return self._send(404, {"error": "not_found"})
                if l["status"] == "pending" and time.time() - l["at"] > 600:
                    l["status"] = "expired"
                return self._send(200, {"status": l["status"]})
            if path == "/link/approve":      # test-only stand-in for the web page
                for l in st.links.values():
                    if l["code"] == q.get("code") and l["status"] == "pending":
                        d = l["machine"]
                        l["status"] = "approved"
                        st.machines[d["machine_id"]] = {
                            "account": q.get("account", "test"), "sign_pub": d["sign_pub"], "agree_pub": d["agree_pub"],
                            "name": d.get("name", ""), "platform": d.get("platform", ""), "last_seen": int(time.time())}
                        return self._send(200, {"ok": True})
                return self._send(404, {"error": "not_found"})

            who = self._auth(body)
            if not who:
                return self._send(401, {"error": "unauthorized"})
            mid, me = who
            account = me["account"]
            if path == "/machines":
                ms = [dict(machine_id=k, **{f: v[f] for f in ("sign_pub", "agree_pub", "name", "platform", "last_seen")})
                      for k, v in st.machines.items() if v["account"] == account]
                return self._send(200, {"machines": ms, "usage": self._usage(account)})
            if path == "/unlink" and self.command == "POST":
                with st.lock:
                    st.machines.pop(mid, None)
                    st.inbox.pop(mid, None)
                return self._send(200, {"ok": True})
            if path == "/send" and self.command == "POST":
                try:
                    to, kind = list(data["to"]), data["kind"]
                    payload = base64.b64decode(data["payload"])
                    assert kind in ("copy", "control") and 0 < len(to) <= 32
                except Exception:
                    return self._send(400, {"error": "bad_request"})
                if len(payload) > MAX_PAYLOAD:
                    return self._send(413, {"error": "too_large", "usage": self._usage(account)})
                if any(t not in st.machines or st.machines[t]["account"] != account for t in to):
                    return self._send(404, {"error": "unknown_recipient"})
                with st.lock:
                    cost = len(payload) * len(to) if kind == "copy" else 0
                    if st.used.get(account, 0) + cost > st.limit:
                        return self._send(402, {"error": "allowance_exceeded", "usage": self._usage(account)})
                    st.used[account] = st.used.get(account, 0) + cost
                    for t in to:
                        st.inbox.setdefault(t, []).append(
                            {"id": st.next_id, "from": mid, "kind": kind, "payload": data["payload"], "ts": int(time.time())})
                        st.next_id += 1
                return self._send(200, {"ok": True, "usage": self._usage(account)})
            if path == "/inbox":
                end = time.time() + min(20, float(q.get("wait", "0") or 0))
                while True:
                    with st.lock:
                        msgs = [m for m in st.inbox.pop(mid, []) if time.time() - m["ts"] <= TTL]
                    if msgs or time.time() >= end:
                        break
                    time.sleep(0.05)
                return self._send(200, {"messages": msgs, "retry_after": 0 if msgs else 1, "usage": self._usage(account)})
            return self._send(404, {"error": "not_found"})
    return H


def serve(port=0, limit=10 * 1024 * 1024):
    st = State(limit)
    srv = ThreadingHTTPServer(("127.0.0.1", port), make_handler(st))
    srv.daemon_threads = True
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv, st


if __name__ == "__main__":
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 8787
    limit = int(sys.argv[2]) if len(sys.argv) > 2 else 10 * 1024 * 1024
    srv, _ = serve(port, limit)
    print(f"mock relay on http://127.0.0.1:{srv.server_address[1]}{BASE}")
    threading.Event().wait()
