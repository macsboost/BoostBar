"""Two pretend computers for the iPhone tests: the Python ClipBridge (clipbridge/linux, the reference) with a pretend
clipboard. Real beacons, connections, pairing and encryption; nothing of this machine's own clipboard is touched."""
import hashlib
import os
import sys
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "..", "linux"))
from clipbridge import crypto as C, portmap       # noqa: E402
from clipbridge.engine import Engine, NullUI      # noqa: E402
from clipbridge.lan import Lan                    # noqa: E402
from clipbridge.store import Store                # noqa: E402

# Everything here is on one machine: the pretend PCs say they are reachable at 127.0.0.1, which macOS never blocks.
portmap.local_addresses = lambda: ["127.0.0.1"]
portmap.local_addresses6 = lambda: []


class Clip:
    """Like a real clipboard with ClipBridge's watcher on it: every change is reported, ClipBridge's own writes too."""
    def __init__(self):
        self.value, self.engine = None, None      # ("text", str) or ("picture", sha256)

    def write_text(self, t):
        self.value = ("text", t)
        self.engine.local_change_started()
        self.engine.clipboard_changed(t)

    def write_image(self, data, mime):
        self.value = ("picture", hashlib.sha256(data).hexdigest())
        self.engine.local_change_started()
        self.engine.clipboard_image(data, mime, *png_size(data))

    def look(self, data, mime): return png_look(data)
    def write_files(self, data): self.value = ("files", len(data))
    def write_rich(self, text, html, rtf): self.value = ("text", text)
    def write_offer(self, meta, manifest): self.value = ("files", len(manifest))


def png_size(d):
    return (int.from_bytes(d[16:20], "big"), int.from_bytes(d[20:24], "big")) if d[:4] == b"\x89PNG" else (1, 1)


class UI(NullUI):
    def __init__(self): self.sas, self.respond, self.auto = None, None, False

    def join_request(self, peer, sas, respond):
        self.sas, self.respond = sas, respond
        if self.auto:
            respond(True)


def shut(lan):
    """Closes a machine's network for good. Closing alone leaves a thread waiting in accept(), and with it the
    listening socket, alive for one more connection."""
    for x in lan.tcps + lan.udps:
        try:
            x.shutdown(2)
        except OSError:
            pass
    lan.close()


def png_look(data, mime=None):
    """A picture's small grey version (16 by 16, one byte each), for the plain 8-bit RGB PNGs these tests make."""
    import struct, zlib
    try:
        if data[:8] != b"\x89PNG\r\n\x1a\n": return None
        i, idat, w, h = 8, b"", 0, 0
        while i + 8 <= len(data):
            n, t = struct.unpack(">I", data[i:i + 4])[0], data[i + 4:i + 8]
            if t == b"IHDR":
                w, h, depth, color, _, _, lace = struct.unpack(">IIBBBBB", data[i + 8:i + 21])
                if (depth, color, lace) != (8, 2, 0): return None
            elif t == b"IDAT": idat += data[i + 8:i + 8 + n]
            i += 12 + n
        raw, row = zlib.decompress(idat), 1 + 3 * w
        if any(raw[y * row] for y in range(h)): return None             # only rows stored as they are
        return bytes(sum(raw[(y * h // 16) * row + 1 + 3 * (x * w // 16) + k] for k in range(3)) // 3 for y in range(16) for x in range(16))
    except Exception:
        return None


class PC:
    def __init__(self, name, folder, platform="linux"):
        self.name = name
        self.clip, self.ui = Clip(), UI()
        self.engine = Engine(Store(os.path.join(folder, name + ".json"), name, platform), self.clip, self.ui)
        self.clip.engine = self.engine
        self.wake()

    # what a person does
    def copy_text(self, t):
        self.engine.local_change_started()
        self.clip.value = ("text", t)
        self.engine.clipboard_changed(t)

    def copy_picture(self, data):
        self.engine.local_change_started()
        self.clip.value = ("picture", hashlib.sha256(data).hexdigest())
        self.engine.clipboard_image(data, "image/png", *png_size(data))

    def copy_file(self, name, size, folder):
        """A file of this size, copied in the file manager. Over 8 MB only its name and size go to the phone."""
        p = os.path.join(folder, name)
        with open(p, "wb") as f: f.write(os.urandom(1024) * (size // 1024))
        self.engine.local_change_started()
        self.clip.value = ("files", size)
        self.engine.clipboard_paths([p])

    def paste(self): return self.clip.value

    # what happens to a machine
    @property
    def awake(self): return self.lan is not None

    def sleep(self):
        lan, self.lan = self.lan, None
        self.engine.transports.remove(lan)
        shut(lan)
        for ss in list(self.engine.sessions.values()):
            for s in list(ss):
                s.close()

    def wake(self):
        self.lan = Lan(self.engine)
        self.lan._blocked = lambda ip: False          # every machine here has the same address: one's failures aren't another's

    def apple_brings(self, clip, data):
        """Universal Clipboard puts the phone's copy on this Mac; its ClipBridge sees a copy from another Apple device."""
        if self.clip.value == clip: return
        self.engine.local_change_started()
        self.clip.value = clip
        if clip[0] == "text": self.engine.clipboard_changed(clip[1], source="apple remote")
        else: self.engine.clipboard_image(data, "image/png", *png_size(data), source="apple remote")

    def age(self, secs):
        """Time passes: the copy it holds gets older."""
        lat = self.engine.latest
        if lat:
            lat["meta"]["ts"] -= int(secs * 1000)
            lat["at"] -= secs
            lat["seen"] -= secs
            if lat["wrote"]: lat["wrote"] -= secs

    def linked_to(self, other): return self.engine.has_session(other.engine.me["id"])
    def drop(self, name):
        for m in self.engine.members():
            if m["name"] == name:
                self.engine.remove_member(m["id"])


def wait(cond, secs=10.0, step=0.02):
    end = time.time() + secs
    while time.time() < end:
        if cond():
            return True
        time.sleep(step)
    return bool(cond())


def two_pcs(folder, mac=False):
    """Office PC and Shop PC (or a MacBook), paired with each other."""
    a, b = PC("Office PC", folder, "windows"), PC("MacBook", folder, "mac") if mac else PC("Shop PC", folder, "linux")
    a.ui.auto = True
    code = a.engine.start_invite()
    pipe = b.lan.dial(("127.0.0.1", a.lan.tcp_port))        # by address: what is tested here is the phone, not finding
    got = pipe is not None and b.engine.join_with_pipe(pipe, C.invite_key(code), lambda sas, peer: None)
    a.ui.auto = False
    b.lan.connect("127.0.0.1", a.lan.tcp_port)
    if not got or not wait(lambda: a.linked_to(b) and b.linked_to(a), 15):
        for p in (a, b):
            for l in p.engine.log_lines[-15:]:
                print(f"   {p.name}:", {k: v for k, v in l.items() if k != "machine"})
        raise SystemExit(f"the two pretend PCs did not pair with each other (joined: {bool(got)})")
    return a, b
