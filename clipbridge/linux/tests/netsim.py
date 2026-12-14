"""A virtual link between two real ClipBridge engines that misbehaves on purpose: bad Wi-Fi, a dropped network,
a dead link that never says so, Bluetooth that only works one way. The engines run the real protocol through it;
only the wire is fake. Every random choice comes from a seed, so a failing run can be replayed.

    link = SimLink(a, b, "network", BAD_WIFI, seed=7)   # two QueuePipes, a scheduler thread per direction
    link.blackhole(True)                                # frames vanish, nobody is told (dead Wi-Fi)
    link.reset()                                        # the connection drops and both ends see it
    Redialer(a, b, "network", lambda: BAD_WIFI)         # makes the link again after a drop, like Lan or Ble would
"""
import os
import queue
import random
import sys
import tempfile
import threading
import time
from dataclasses import dataclass, field, replace

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
from clipbridge import crypto as C
from clipbridge import proto as P
from clipbridge.engine import Engine, NullUI
from clipbridge.store import Store


@dataclass
class Profile:
    """How one direction of a link behaves."""
    name: str = "good"
    latency: float = 0.005          # seconds, before a frame arrives
    jitter: float = 0.0             # up to this much more, at random (order is kept, like TCP and Bluetooth)
    rate: float = 20e6              # bytes per second
    window: int = 256 * 1024        # bytes in flight before the sender is held up (a socket buffer, or Bluetooth's queue)
    stall_every: float = 0.0        # seconds between stalls, at random around this (0: none)
    stall_for: tuple = (0.0, 0.0)   # how long a stall lasts, at random in this range
    corrupt: float = 0.0            # chance a frame has one byte changed

    def scaled(self, **kw):
        return replace(self, **kw)


GOOD_WIFI = Profile("good-wifi")
BAD_WIFI = Profile("bad-wifi", latency=0.08, jitter=0.5, rate=300e3, window=64 * 1024, stall_every=4.0, stall_for=(0.5, 2.0))
SLOW_WIFI = Profile("slow-wifi", latency=0.02, rate=1e6, window=128 * 1024)
GOOD_BLE = Profile("ble-good", latency=0.03, rate=25e3, window=16 * 1024)
SPOTTY_BLE = Profile("ble-spotty", latency=0.03, jitter=0.37, rate=15e3, window=16 * 1024, stall_every=3.0, stall_for=(0.5, 3.0))


class _Dir:
    """One direction: frames wait their turn, pay latency and bandwidth, sit out stalls, or vanish in a blackhole."""

    def __init__(self, link, prof, rng, label):
        self.link, self.prof, self.rng, self.label = link, prof, rng, label
        self.q = []                       # (deliver_at, frame)
        self.cv = threading.Condition()
        self.inflight = 0
        self.free_at = time.time()        # when the wire is next free (bandwidth)
        self.next_stall = self._stall_time(time.time())
        self.black = False                # frames vanish (a Bluetooth link that stopped carrying one way)
        self.hold = False                 # frames wait, as TCP holds and resends them while Wi-Fi is dead
        self.target = None                # the receiving SimPipe
        self.closed = False
        self.sent_frames = self.dropped_frames = 0
        threading.Thread(target=self._run, daemon=True, name="netsim-" + label).start()

    def _stall_time(self, now):
        p = self.prof
        return now + self.rng.uniform(0.5, 1.5) * p.stall_every if p.stall_every else float("inf")

    def put(self, frame):
        with self.cv:
            # a full window holds the sender, as a socket or the Bluetooth queue would
            while not self.closed and not self.black and self.inflight + len(frame) > self.prof.window and self.inflight:
                self.cv.wait(0.05)
            if self.closed:
                raise P.PipeClosed("link down")
            if self.black:                # dead Wi-Fi: the bytes leave and never arrive, and nobody is told
                self.dropped_frames += 1
                return
            p, now = self.prof, time.time()
            if now >= self.next_stall:     # a stall: nothing moves for a while
                self.free_at = max(self.free_at, now) + self.rng.uniform(*p.stall_for)
                self.next_stall = self._stall_time(now)
            start = max(self.free_at, now)
            self.free_at = start + len(frame) / p.rate
            at = self.free_at + p.latency + (self.rng.uniform(0, p.jitter) if p.jitter else 0)
            if self.q:
                at = max(at, self.q[-1][0])  # in order
            if p.corrupt and self.rng.random() < p.corrupt and len(frame) > 8:
                i = self.rng.randrange(4, len(frame))
                frame = frame[:i] + bytes([frame[i] ^ 0x5A]) + frame[i + 1:]
                self.link.corrupted += 1
            self.q.append((at, frame))
            self.inflight += len(frame)
            self.sent_frames += 1
            self.cv.notify_all()

    def _run(self):
        while True:
            with self.cv:
                while not self.closed and (not self.q or self.hold or self.q[0][0] > time.time()):
                    self.cv.wait(max(0.001, self.q[0][0] - time.time()) if self.q else 0.1)
                if self.closed:
                    return
                if self.black:               # frames already on the way are lost too
                    self.dropped_frames += len(self.q)
                    self.q.clear()
                    self.inflight = 0
                    self.cv.notify_all()
                    continue
                at, frame = self.q.pop(0)
                self.inflight -= len(frame)
                self.cv.notify_all()
            if self.target is not None:
                self.target.feed(frame)

    def set_black(self, on):
        with self.cv:
            self.black = on
            self.cv.notify_all()

    def set_hold(self, on):
        with self.cv:
            self.hold = on
            if not on:                    # what waited goes now, in order
                now = time.time()
                self.q = [(max(at, now), f) for at, f in self.q]
                self.free_at = max(self.free_at, now)
            self.cv.notify_all()

    def close(self):
        with self.cv:
            self.closed = True
            self.q.clear()
            self.inflight = 0
            self.cv.notify_all()


class SimPipe(P.QueuePipe):
    """One end of a SimLink. Closing it tells the other end, as a TCP reset or a Bluetooth disconnect does, unless
    the link is a blackhole, where a close goes unnoticed like everything else."""

    def __init__(self, link, d, kind):
        super().__init__(d.put, kind)
        self.link = link
        self.twin = None

    def close(self):
        was = self.closed
        super().close()
        if not was:
            self.link._end_closed(self)


class SimLink:
    links = 0

    def __init__(self, a, b, kind, prof_ab, prof_ba=None, seed=0, start=True):
        SimLink.links += 1
        self.a, self.b, self.kind = a, b, kind
        self.rng = random.Random(seed)
        self.corrupted = 0
        self.closed_while_dead = False
        self.ab = _Dir(self, prof_ab, random.Random(self.rng.random()), f"{kind}-ab")
        self.ba = _Dir(self, prof_ba or prof_ab, random.Random(self.rng.random()), f"{kind}-ba")
        self.pa = SimPipe(self, self.ab, kind)      # a sends into ab, reads what ba delivers
        self.pb = SimPipe(self, self.ba, kind)
        self.ab.target, self.ba.target = self.pb, self.pa
        self.pa.twin, self.pb.twin = self.pb, self.pa
        self.down = threading.Event()
        self.ta = threading.Thread(target=a.handle_pipe, args=(self.pa, True), daemon=True)
        self.tb = threading.Thread(target=b.handle_pipe, args=(self.pb, False), daemon=True)
        if start:
            self.ta.start()
            self.tb.start()

    def _end_closed(self, end):
        if self.ab.black or self.ba.black or self.ab.hold:
            # the other end hears nothing about it (yet), but this end's sends now fail
            self.closed_while_dead = True
            return
        self.reset()

    def blackhole(self, on, direction="both"):
        """Frames vanish without an error. direction: "both", "ab" (a to b) or "ba"."""
        if direction in ("both", "ab"):
            self.ab.set_black(on)
        if direction in ("both", "ba"):
            self.ba.set_black(on)

    def hold(self, on):
        """Wi-Fi that stops forwarding: nothing arrives either way and nobody is told, but nothing is lost either.
        When it comes back, what waited arrives, and an end that hung up meanwhile is then seen to have gone."""
        self.ab.set_hold(on)
        self.ba.set_hold(on)
        if not on and self.closed_while_dead:
            threading.Timer(0.2, self.reset).start()

    def reset(self):
        """The link drops and both ends find out (a TCP reset, a Bluetooth disconnect)."""
        if self.down.is_set():
            return
        self.down.set()
        self.ab.close()
        self.ba.close()
        P.QueuePipe.close(self.pa)
        P.QueuePipe.close(self.pb)

    def set_profile(self, prof_ab, prof_ba=None):
        self.ab.prof, self.ba.prof = prof_ab, prof_ba or prof_ab

    @property
    def alive(self):
        return not self.down.is_set() and self.ta.is_alive() and self.tb.is_alive()


class Redialer:
    """Keeps a link of one kind between two engines, making it again `delay` seconds after it ends, while `up`.
    Stands in for Lan's beacons and Ble's scanning. Counts every link it makes."""

    def __init__(self, a, b, kind, profile, delay=0.6, seed=0):
        self.a, self.b, self.kind = a, b, kind
        self.profile = profile if callable(profile) else (lambda: profile)
        self.delay, self.seed = delay, seed
        self.up = True
        self.dead = False                 # links made now carry nothing (the network is there but dead)
        self.link = None
        self.made = 0
        self.stopped = False
        self.lock = threading.Lock()
        threading.Thread(target=self._run, daemon=True, name="redial-" + kind).start()

    def _run(self):
        while not self.stopped:
            with self.lock:
                l = self.link
                if self.up and (l is None or l.down.is_set() or not (l.ta.is_alive() or l.tb.is_alive())):
                    if l is not None and not l.down.is_set():
                        l.reset()
                    self.made += 1
                    p = self.profile()
                    self.link = SimLink(self.a, self.b, self.kind, p, seed=self.seed * 1000 + self.made)
                    if self.dead:
                        self.link.hold(True)
            time.sleep(self.delay)

    def set_up(self, on):
        """The path exists or not: off drops the link (with a reset) and stops redialing."""
        with self.lock:
            self.up = on
            if not on and self.link is not None:
                self.link.reset()

    def set_dead(self, on):
        """Wi-Fi that stops forwarding, on this link and on any made while it lasts (see SimLink.hold)."""
        with self.lock:
            self.dead = on
            if self.link is not None:
                self.link.hold(on)

    def stop(self):
        self.stopped = True
        self.set_up(False)


# ---- engines ----------------------------------------------------------------------------------------------------

class FakeClip:
    """A clipboard watcher: our own writes are reported back to the engine, as a real one does."""

    def __init__(self):
        self.text, self.engine, self.writes, self.history = None, None, 0, []

    def write_text(self, t):
        self.text = t
        self.writes += 1
        self.history.append(t)
        self.engine.local_change_started()
        self.engine.clipboard_changed(t)

    def write_image(self, data, mime):
        self.text = (mime, data)
        self.writes += 1

    def write_files(self, data):
        self.text = ("files", data)
        self.writes += 1

    def write_rich(self, text, html, rtf):
        self.text = ("rich", text, html, rtf)
        self.writes += 1

    def write_offer(self, meta, manifest):
        self.text = ("offer", meta, manifest)
        self.writes += 1
        self.history.append(("offer", meta.get("id")))

    def user_copies(self, t):
        self.engine.local_change_started()
        self.text = t
        self.engine.clipboard_changed(t)


class UI(NullUI):
    def __init__(self):
        self.events = []

    def join_request(self, peer, sas, respond):
        respond(True)

    def transfer(self, t):
        self.events.append((t.id, t.direction, t.state, t.fraction))


FAST_TIMERS = dict(KEEPALIVE_AFTER=2.0, ONE_WAY_AFTER=1.5, DEAD_AFTER=8.0, STUCK_AFTER=20.0)


def make(name, tmp, os_name="linux"):
    clip, ui = FakeClip(), UI()
    e = Engine(Store(os.path.join(tmp, name + ".json"), name, os_name), clip, ui)
    clip.engine = e
    for k, v in FAST_TIMERS.items():
        setattr(e, k, v)
    return e, clip, ui


def pair(inviter, joiner):
    """Pairs two engines over a clean virtual link, as a code typed on the joiner would."""
    code = inviter.start_invite()
    link = SimLink(joiner, inviter, "network", GOOD_WIFI, start=False)
    threading.Thread(target=inviter.handle_pipe, args=(link.pb, False), daemon=True).start()
    ok = joiner.join_with_pipe(link.pa, C.invite_key(code), lambda *x: None)
    link.reset()
    return ok


def wait(cond, secs=10.0, step=0.02):
    end = time.time() + secs
    while time.time() < end:
        if cond():
            return True
        time.sleep(step)
    return cond()


def whats(e, what=None):
    return [l for l in e.log_lines if what is None or l.get("what") == what]
