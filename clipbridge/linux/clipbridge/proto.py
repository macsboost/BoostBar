"""Handshakes and the encrypted session, written as blocking calls over a Pipe (an ordered message pipe).
TCP and Bluetooth each provide a Pipe; everything above is the same for both."""
import json
import os
import queue
import socket
import struct
import threading
import time

from . import crypto as C

MAX_FRAME = 1 << 20


class PipeClosed(Exception):
    pass


class ProtoError(Exception):
    pass


class Pipe:
    kind = "?"

    def send(self, b: bytes): raise NotImplementedError
    def recv(self, timeout: float | None = None) -> bytes: raise NotImplementedError
    def close(self): pass


class TcpPipe(Pipe):
    kind = "network"

    def __init__(self, sock: socket.socket):
        self.s = sock
        self.s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        try:
            self.peer_ip = sock.getpeername()[0]
        except OSError:
            self.peer_ip = None
        self._wl = threading.Lock()

    def send(self, b):
        try:
            with self._wl:
                self.s.sendall(struct.pack(">I", len(b)) + b)
        except OSError as e:
            raise PipeClosed(str(e))

    def _read(self, n):
        buf = b""
        while len(buf) < n:
            try:
                part = self.s.recv(n - len(buf))
            except socket.timeout:
                raise PipeClosed("timeout")
            except OSError as e:
                raise PipeClosed(str(e))
            if not part:
                raise PipeClosed("eof")
            buf += part
        return buf

    def recv(self, timeout=None):
        self.s.settimeout(timeout)
        (n,) = struct.unpack(">I", self._read(4))
        if n > MAX_FRAME:
            raise PipeClosed("frame too big")
        return self._read(n)

    def close(self):
        try:
            self.s.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        self.s.close()


class QueuePipe(Pipe):
    """A Pipe fed by callbacks (Bluetooth fragments). `out` is called with each frame to send."""

    def __init__(self, out, kind):
        self.kind = kind
        self._out = out
        self._q: queue.Queue = queue.Queue()
        self.closed = False

    def feed(self, frame: bytes):
        self._q.put(frame)

    def send(self, b):
        if self.closed:
            raise PipeClosed("closed")
        self._out(b)

    def recv(self, timeout=None):
        try:
            f = self._q.get(timeout=timeout)
        except queue.Empty:
            raise PipeClosed("timeout")
        if f is None:
            raise PipeClosed("closed")
        return f

    def close(self):
        if not self.closed:
            self.closed = True
            self._q.put(None)


class Deframer:
    """Turns a byte stream (Bluetooth fragments) back into length-prefixed frames."""

    def __init__(self):
        self.buf = b""

    def push(self, data: bytes):
        self.buf += data
        out = []
        while len(self.buf) >= 4:
            (n,) = struct.unpack(">I", self.buf[:4])
            if n > MAX_FRAME:
                raise ProtoError("frame too big")
            if len(self.buf) < 4 + n:
                break
            out.append(self.buf[4:4 + n])
            self.buf = self.buf[4 + n:]
        return out


def frame(b: bytes) -> bytes:
    return struct.pack(">I", len(b)) + b


def describe_plain(plain):
    """A short label for a frame in the Bluetooth trace: the message type, or the piece size."""
    if plain[:1] == b"J":
        i = plain.find(b'"t":"')
        return "msg " + (plain[i + 5:plain.find(b'"', i + 5)].decode("ascii", "replace") if i >= 0 else "?")
    return f"data {len(plain) - 9} B"


class Session:
    """An authenticated, encrypted connection to one member."""

    def __init__(self, pipe: Pipe, peer_id: str, k_send: bytes, k_recv: bytes, initiator: bool):
        self.pipe, self.peer_id, self.initiator = pipe, peer_id, initiator
        self._ks, self._kr = k_send, k_recv
        self._ns, self._nr = 1, 1
        self._wl = threading.Lock()
        self.sent_bytes = self.recv_bytes = 0
        self.last_recv = self.last_ping = time.time()
        self.tracer = None            # set while a Bluetooth trace runs: tracer(where, detail)
        self._copies = set()          # ids of the copies started on this connection
        self._cl = threading.Lock()

    def claim_copy(self, cid) -> bool:
        """True the first time a copy is started on this connection, False after: a late hello's catch-up must not
        send again a copy already going, or the receiver gets both mixed into one and refuses it as too long."""
        with self._cl:
            if cid in self._copies:
                return False
            self._copies.add(cid)
            return True

    @property
    def kind(self):
        return self.pipe.kind

    def counters(self):
        return f"in {self.recv_bytes} B, out {self.sent_bytes} B, last heard {time.time() - self.last_recv:.0f} s ago"

    def send_json(self, obj: dict):
        self._send(b"J" + json.dumps(obj, separators=(",", ":")).encode())

    def send_chunk(self, tid: bytes, data: bytes):
        self._send(b"C" + tid + data)

    def _send(self, plain: bytes):
        with self._wl:
            n = self._ns
            self._ns += 1
            f = b"\x10" + C.seal(self._ks, n, plain)
            t0 = time.time()
            try:
                self.pipe.send(f)
            except Exception:
                # Part of the frame may be on the wire: the stream can't be trusted any more, so the connection
                # ends (and is made again) instead of jamming silently.
                if self.tracer:
                    self.tracer("frame out", f"#{n} {describe_plain(plain)} {len(f)} B FAILED after {(time.time() - t0) * 1000:.0f} ms")
                self.pipe.close()
                raise
            self.sent_bytes += len(f)
            if self.tracer:
                self.tracer("frame out", f"#{n} {describe_plain(plain)} {len(f)} B sent in {(time.time() - t0) * 1000:.1f} ms")

    def recv(self, timeout=None):
        """Returns ('J', dict) or ('C', (tid, data))."""
        f = self.pipe.recv(timeout)
        gap = time.time() - self.last_recv
        self.last_recv = time.time()
        self.recv_bytes += len(f)
        if not f or f[0] != 0x10:
            raise ProtoError("unexpected frame")
        try:
            plain = C.open_(self._kr, self._nr, f[1:])
        except Exception:
            raise ProtoError("bad seal")
        self._nr += 1
        if self.tracer:
            self.tracer("frame in", f"#{self._nr - 1} {describe_plain(plain)} {len(f)} B, {gap * 1000:.0f} ms after the last")
        if plain[:1] == b"J":
            return "J", json.loads(plain[1:])
        if plain[:1] == b"C" and len(plain) >= 9:
            return "C", (plain[1:9], plain[9:])
        raise ProtoError("bad payload")

    def close(self):
        self.pipe.close()


HS_TIMEOUT = 15


def _expect(pipe: Pipe, typ: int, length: int | None = None, timeout=HS_TIMEOUT) -> bytes:
    f = pipe.recv(timeout)
    if not f or f[0] != typ or (length is not None and len(f) != 1 + length):
        raise ProtoError(f"expected frame {typ:#x}")
    return f[1:]


def session_handshake(pipe: Pipe, initiator: bool, me_id: str, sign: C.Key, group_secret: bytes, lookup,
                      eph: C.Key | None = None, nonce: bytes | None = None) -> Session:
    """`lookup(member_id)` returns that member's sign_pub, or None if it is not a current member."""
    e = eph or C.Key()
    n = nonce or os.urandom(16)
    if initiator:
        pipe.send(b"\x01" + e.pub + n)
        r = _expect(pipe, 0x02, 81)
        eI, nI, eR, nR = e.pub, n, r[:65], r[65:]
        peer_e = eR
    else:
        r = _expect(pipe, 0x01, 81)
        pipe.send(b"\x02" + e.pub + n)
        eI, nI, eR, nR = r[:65], r[65:], e.pub, n
        peer_e = eI
    th = C.sha256(b"CB1 session" + eI + nI + eR + nR)
    try:
        k = C.hkdf(e.dh(peer_e), group_secret, th, 64)
    except Exception:
        raise ProtoError("bad key")
    kI, kR = k[:32], k[32:]
    mine, theirs = (b"CB1 auth I", b"CB1 auth R") if initiator else (b"CB1 auth R", b"CB1 auth I")
    k_send, k_recv = (kI, kR) if initiator else (kR, kI)
    auth = json.dumps({"id": me_id, "sig": C.b64(sign.sign(mine + th))}, separators=(",", ":")).encode()
    pipe.send(b"\x03" + C.seal(k_send, 0, auth))
    try:
        peer = json.loads(C.open_(k_recv, 0, _expect(pipe, 0x03)))
        pid = str(peer["id"])
        sig = C.unb64(peer["sig"])
    except ProtoError:
        raise
    except Exception:
        raise ProtoError("not a member of this group")
    pub = lookup(pid)
    if pub is None or pid == me_id or not C.verify(pub, theirs + th, sig):
        raise ProtoError("not a member of this group")
    return Session(pipe, pid, k_send, k_recv, initiator)


class PairingJoiner:
    """Joiner side. Call start(), show .sas, then finish() which blocks until the inviter approves."""

    def __init__(self, pipe: Pipe, ikey: bytes, me_entry: dict, sign: C.Key):
        self.pipe, self.ikey, self.me, self.sign = pipe, ikey, me_entry, sign
        self.sas = None
        self.peer = None

    def start(self, eph: C.Key | None = None, nonce: bytes | None = None):
        e, n = eph or C.Key(), nonce or os.urandom(16)
        commit = C.sha256(e.pub + n)
        self.pipe.send(b"\x21" + commit + C.hmac256(self.ikey, b"CB1 pair" + commit))
        r = _expect(self.pipe, 0x22, 81)
        eV, nV = r[:65], r[65:]
        self.pipe.send(b"\x23" + e.pub + n)
        th = C.sha256(b"CB1 pairing" + commit + eV + nV + e.pub + n)
        k = C.hkdf(e.dh(eV), self.ikey, th, 64)
        self.kJ, self.kV = k[:32], k[32:]
        me = dict(self.me, sig=C.b64(self.sign.sign(b"CB1 pair J" + th)))
        self.pipe.send(b"\x24" + C.seal(self.kJ, 0, json.dumps(me, separators=(",", ":")).encode()))
        peer = json.loads(C.open_(self.kV, 0, _expect(self.pipe, 0x24)))
        self.peer = check_entry(peer, b"CB1 pair V" + th)
        self.sas = C.sas(th, C.unb64(self.me["sign_pub"]), C.unb64(self.peer["sign_pub"]))
        return self.sas

    def finish(self, timeout=180) -> dict:
        f = self.pipe.recv(timeout)
        if not f or f[0] != 0x25:
            raise ProtoError("declined")
        bundle = json.loads(C.open_(self.kV, 1, f[1:]))
        self.pipe.send(b"\x27")
        return bundle


class PairingInviter:
    """Inviter side. Call start() (raises on a wrong code), show .sas and .peer, then approve(bundle) or decline()."""

    def __init__(self, pipe: Pipe, ikey: bytes, me_entry: dict, sign: C.Key):
        self.pipe, self.ikey, self.me, self.sign = pipe, ikey, me_entry, sign
        self.sas = None
        self.peer = None

    def start(self, eph: C.Key | None = None, nonce: bytes | None = None):
        r = _expect(self.pipe, 0x21, 64)
        commit, proof = r[:32], r[32:]
        import hmac as _h
        if not _h.compare_digest(proof, C.hmac256(self.ikey, b"CB1 pair" + commit)):
            raise ProtoError("wrong code")
        e, n = eph or C.Key(), nonce or os.urandom(16)
        self.pipe.send(b"\x22" + e.pub + n)
        r = _expect(self.pipe, 0x23, 81)
        eJ, nJ = r[:65], r[65:]
        if C.sha256(eJ + nJ) != commit:
            raise ProtoError("commit mismatch")
        th = C.sha256(b"CB1 pairing" + commit + e.pub + n + eJ + nJ)
        k = C.hkdf(e.dh(eJ), self.ikey, th, 64)
        self.kJ, self.kV = k[:32], k[32:]
        peer = json.loads(C.open_(self.kJ, 0, _expect(self.pipe, 0x24)))
        self.peer = check_entry(peer, b"CB1 pair J" + th)
        me = dict(self.me, sig=C.b64(self.sign.sign(b"CB1 pair V" + th)))
        self.pipe.send(b"\x24" + C.seal(self.kV, 0, json.dumps(me, separators=(",", ":")).encode()))
        self.sas = C.sas(th, C.unb64(self.peer["sign_pub"]), C.unb64(self.me["sign_pub"]))
        return self.sas

    def approve(self, bundle: dict, timeout=10) -> bool:
        """Send the group. True once the joiner says it has it (in one-key pairing, only after its person confirms)."""
        self.pipe.send(b"\x25" + C.seal(self.kV, 1, json.dumps(bundle, separators=(",", ":")).encode()))
        try:
            _expect(self.pipe, 0x27, 0, timeout=timeout)
            return True
        except Exception:
            return False

    def decline(self):
        try:
            self.pipe.send(b"\x26")
        except Exception:
            pass


# ---- December 2026: the number in key pairing (section 6a) --------------------------------------------------------
# The 6-digit number is made from the two signing keys. Here both are fixed before the joiner opens its commitment
# (its own is inside the commitment, the inviter's comes in 4D), so neither side can choose a key afterwards to make
# the number come out as it likes. The joiner's "received" is sealed, so nobody on the path can say it.

OLDER = "the other machine has an older version"


def _key_commit(e_pub: bytes, n: bytes, sign_pub: bytes) -> bytes:
    return C.sha256(b"CB1 key commit" + e_pub + n + sign_pub)


def _key_th(sid_j: bytes, sid_v: bytes, commit: bytes, eV: bytes, nV: bytes, spV: bytes, eJ: bytes, nJ: bytes, spJ: bytes) -> bytes:
    return C.sha256(b"CB1 pairing key" + sid_j + sid_v + commit + eV + nV + spV + eJ + nJ + spJ)


class KeyJoiner:
    """Joiner side after the key check. Call start(), show .sas, then finish() which blocks until the inviter approves."""

    def __init__(self, pipe: Pipe, ikey: bytes, sid_j: bytes, sid_v: bytes, me_entry: dict, sign: C.Key):
        self.pipe, self.ikey, self.sids, self.me, self.sign = pipe, ikey, (sid_j, sid_v), me_entry, sign
        self.sas = None
        self.peer = None

    def start(self, eph: C.Key | None = None, nonce: bytes | None = None):
        import hmac as _h
        e, n = eph or C.Key(), nonce or os.urandom(16)
        spJ = C.unb64(self.me["sign_pub"])
        commit = _key_commit(e.pub, n, spJ)
        self.pipe.send(b"\x4f" + commit + C.hmac256(self.ikey, b"CB1 key" + commit))
        try:
            r = _expect(self.pipe, 0x4D, 65 + 16 + 65)
        except Exception:
            raise ProtoError(OLDER)                     # a version that expects the earlier exchange hangs up here
        eV, nV, spV = r[:65], r[65:81], r[81:]
        self.pipe.send(b"\x4e" + e.pub + n + spJ)
        th = _key_th(self.sids[0], self.sids[1], commit, eV, nV, spV, e.pub, n, spJ)
        k = C.hkdf(e.dh(eV), self.ikey, th, 64)
        self.kJ, self.kV = k[:32], k[32:]
        me = dict(self.me, sig=C.b64(self.sign.sign(b"CB1 key J" + th)))
        self.pipe.send(b"\x24" + C.seal(self.kJ, 0, json.dumps(me, separators=(",", ":")).encode()))
        peer = check_entry(json.loads(C.open_(self.kV, 0, _expect(self.pipe, 0x24))), b"CB1 key V" + th)
        if not _h.compare_digest(C.unb64(peer["sign_pub"]), spV):
            raise ProtoError("not the identity it showed first")
        self.peer = peer
        self.sas = C.sas(th, spJ, spV)
        return self.sas

    def finish(self, timeout=180) -> dict:
        f = self.pipe.recv(timeout)
        if not f or f[0] != 0x25:
            raise ProtoError("declined")
        bundle = json.loads(C.open_(self.kV, 1, f[1:]))
        self.pipe.send(b"\x27" + C.seal(self.kJ, 1, b""))       # sealed: only the joiner itself can say "received"
        return bundle


class KeyInviter(PairingInviter):
    """Inviter side after the key check. start(), show .sas and .peer, then approve(bundle) or decline()."""

    def __init__(self, pipe: Pipe, ikey: bytes, sid_j: bytes, sid_v: bytes, me_entry: dict, sign: C.Key):
        super().__init__(pipe, ikey, me_entry, sign)
        self.sids = (sid_j, sid_v)

    def start(self, eph: C.Key | None = None, nonce: bytes | None = None):
        import hmac as _h
        f = self.pipe.recv(HS_TIMEOUT)
        if f and f[0] == 0x21:
            raise ProtoError(OLDER)
        if not f or f[0] != 0x4F or len(f) != 65:
            raise ProtoError("expected frame 0x4f")
        commit, proof = f[1:33], f[33:]
        if not _h.compare_digest(proof, C.hmac256(self.ikey, b"CB1 key" + commit)):
            raise ProtoError("wrong key")
        e, n = eph or C.Key(), nonce or os.urandom(16)
        spV = C.unb64(self.me["sign_pub"])
        self.pipe.send(b"\x4d" + e.pub + n + spV)
        r = _expect(self.pipe, 0x4E, 65 + 16 + 65)
        eJ, nJ, spJ = r[:65], r[65:81], r[81:]
        if not _h.compare_digest(_key_commit(eJ, nJ, spJ), commit):
            raise ProtoError("commit mismatch")
        th = _key_th(self.sids[0], self.sids[1], commit, e.pub, n, spV, eJ, nJ, spJ)
        k = C.hkdf(e.dh(eJ), self.ikey, th, 64)
        self.kJ, self.kV = k[:32], k[32:]
        peer = check_entry(json.loads(C.open_(self.kJ, 0, _expect(self.pipe, 0x24))), b"CB1 key J" + th)
        if not _h.compare_digest(C.unb64(peer["sign_pub"]), spJ):
            raise ProtoError("not the identity it committed to")
        self.peer = peer
        me = dict(self.me, sig=C.b64(self.sign.sign(b"CB1 key V" + th)))
        self.pipe.send(b"\x24" + C.seal(self.kV, 0, json.dumps(me, separators=(",", ":")).encode()))
        self.sas = C.sas(th, spJ, spV)
        return self.sas

    def approve(self, bundle: dict, timeout=10) -> bool:
        """As in section 6, but only a 27 sealed with the joiner's key counts."""
        self.pipe.send(b"\x25" + C.seal(self.kV, 1, json.dumps(bundle, separators=(",", ":")).encode()))
        try:
            f = self.pipe.recv(timeout)
            return bool(f) and f[0] == 0x27 and C.open_(self.kJ, 1, f[1:]) == b""
        except Exception:
            return False


def check_entry(e: dict, signed: bytes) -> dict:
    """Validates a member entry received during pairing and returns it without the signature."""
    try:
        sp, ap = C.unb64(e["sign_pub"]), C.unb64(e["agree_pub"])
        ok = (len(sp) == 65 and len(ap) == 65 and e["id"] == C.member_id(sp, ap)
              and C.verify(sp, signed, C.unb64(e["sig"])))
    except Exception:
        ok = False
    if not ok:
        raise ProtoError("bad identity")
    return {"id": e["id"], "sign_pub": e["sign_pub"], "agree_pub": e["agree_pub"],
            "name": str(e.get("name", ""))[:64], "platform": str(e.get("platform", ""))[:16],
            "added": int(e.get("added", 0))}
