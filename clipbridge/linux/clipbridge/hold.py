"""Pairing by holding a key (0.4.21): both machines on their pairing screen, the same key pressed and let go together on
both. Which key and how long it was held make a short secret, checked with SPEKE (a password key exchange) so it never
travels and can't be tested offline. Any number of machines may be on their pairing screens (0.5.3): only those that
press at the same moment are considered, and exactly one must fit. See PROTOCOL.md section 6a."""
import hashlib
import hmac
import os

from . import crypto as C

# RFC 3526 group 14: the 2048-bit MODP prime (a safe prime).
P = int(
    "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DD"
    "EF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7ED"
    "EE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3DC2007CB8A163BF0598DA48361C55D39A69163FA8FD24CF5F"
    "83655D23DCA3AD961C62F356208552BB9ED529077096966D670C354E4ABC9804F1746C08CA18217C32905E462E36CE3B"
    "E39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9DE2BCBF6955817183995497CEA956AE515D2261898FA0510"
    "15728E5A8AACAA68FFFFFFFFFFFFFFFF", 16)
SIZE = 256                    # bytes in a group element

# The keys that count, by physical position: PC scan codes (set 1), which Linux's evdev numbers share for these keys.
# Letters, digits, punctuation and the space bar; never Shift, Ctrl, Alt, Cmd or Win (they trigger shortcuts).
KEYS = frozenset(list(range(0x02, 0x0E)) + list(range(0x10, 0x1C)) + list(range(0x1E, 0x2A))
                 + list(range(0x2B, 0x36)) + [0x39])
BIN_MS = 300                  # hold time is compared in steps of this size
MIN_MS = 500                  # shorter holds don't count
PEER_TRIES = 5                # wrong attempts one other machine gets, then this pairing screen ignores it
TRIES = 20                    # wrong attempts in all, whoever made them (a machine can pretend to be new ones)
TOGETHER_MS = 500             # the two keys must have gone down this close together
GATHER_SECS = 2.5             # after letting go: how long machines that let go too are listened for
LATER_SECS = 1.5              # how long a caller is kept waiting for our own key to come up
CROWD = 32                    # most machines called for one press
IDLE_SECS = 300.0             # a pairing screen with nothing pressed closes after this
READY_SECS = 5.0              # another machine counts as on its pairing screen this long after its last beacon
WAIT_SECS = 4.0               # how long each side waits for the other after letting go
CONFIRM_SECS = 120.0          # how long each person has to say the two 6-digit numbers match (one-key pairing)
BLE_EXTRA = 8.0               # more when the other machine was only seen over Bluetooth (connecting takes longer)

# Mac virtual key codes (kVK_ANSI_*) to the scan codes above.
MAC_KEYS = {0x00: 0x1E, 0x01: 0x1F, 0x02: 0x20, 0x03: 0x21, 0x04: 0x23, 0x05: 0x22, 0x06: 0x2C, 0x07: 0x2D,
            0x08: 0x2E, 0x09: 0x2F, 0x0B: 0x30, 0x0C: 0x10, 0x0D: 0x11, 0x0E: 0x12, 0x0F: 0x13, 0x10: 0x15,
            0x11: 0x14, 0x12: 0x02, 0x13: 0x03, 0x14: 0x04, 0x15: 0x05, 0x16: 0x07, 0x17: 0x06, 0x18: 0x0D,
            0x19: 0x0A, 0x1A: 0x08, 0x1B: 0x0C, 0x1C: 0x09, 0x1D: 0x0B, 0x1E: 0x1B, 0x1F: 0x18, 0x20: 0x16,
            0x21: 0x1A, 0x22: 0x17, 0x23: 0x19, 0x25: 0x26, 0x26: 0x24, 0x27: 0x28, 0x28: 0x25, 0x29: 0x27,
            0x2A: 0x2B, 0x2B: 0x33, 0x2C: 0x35, 0x2D: 0x31, 0x2E: 0x32, 0x2F: 0x34, 0x31: 0x39, 0x32: 0x29}


def candidates(keys, dur_ms):
    """The two secrets a hold could stand for: its own step of hold time first, then the nearer neighbouring step.
    Two holds less than BIN_MS apart always share one. `keys` is one key, or two; one and two never share a secret."""
    ks = sorted(keys)
    step, rest = divmod(int(dur_ms), BIN_MS)
    near = step - 1 if rest < BIN_MS // 2 else step + 1
    if len(ks) == 1:
        return [b"CB1 hold one|%02x|%d" % (ks[0], s) for s in (step, near)]
    return [b"CB1 hold 1|%02x+%02x|%d" % (ks[0], ks[1], s) for s in (step, near)]


def generator(pw: bytes) -> int:
    x = int.from_bytes(b"".join(hashlib.sha512(b"CB1 speke" + bytes([i]) + pw).digest() for i in range(5)), "big")
    g = pow(x % P, 2, P)
    if g < 2:
        raise ValueError("bad generator")
    return g


def to_bytes(n: int) -> bytes:
    return n.to_bytes(SIZE, "big")


class Speke:
    """One side of one SPEKE exchange for one candidate secret."""

    def __init__(self, pw: bytes, priv: bytes | None = None):
        self.a = int.from_bytes(priv or os.urandom(32), "big") | 1
        self.pub = to_bytes(pow(generator(pw), self.a, P))

    def shared(self, other: bytes) -> bytes:
        y = int.from_bytes(other, "big")
        if len(other) != SIZE or not 2 <= y <= P - 2:
            raise ValueError("bad public value")
        z = pow(y, self.a, P)
        if z < 2:
            raise ValueError("bad shared value")
        return to_bytes(z)


def key(transcript: bytes, i: int, j: int, z: bytes) -> bytes:
    """i: the joiner's candidate, j: the inviter's."""
    return C.sha256(b"CB1 hold" + transcript + bytes([i, j]) + z)


def tag(k: bytes, who: bytes) -> bytes:
    return hmac.new(k, b"CB1 hold " + who, hashlib.sha256).digest()[:16]


def together_keys(k: bytes):
    """What the two sides of a match say the rest with: (the joiner's key, the inviter's)."""
    b = C.hkdf(k, b"", b"CB1 hold together", 64)
    return b[:32], b[32:]


def invite_key(k: bytes) -> bytes:
    return C.hkdf(k, b"", b"CB1 hold invite", 32)


class Tracker:
    """Watches key presses on the pairing screen. A key down starts a hold. A second key makes it a two-key hold (no longer
    accepted since 0.5.3: the engine says to use one key). The first of them to go up ends it. A third key spoils it until
    every key is up again. key_up returns (keys, ms) when a hold ends."""

    def __init__(self):
        self.down, self.keys, self.start, self.spoiled = set(), None, None, False

    def key_down(self, code: int, t: float):
        if code in self.down:
            return                                  # auto-repeat
        self.down.add(code)
        if len(self.down) <= 2 and not self.spoiled:
            self.keys, self.start = set(self.down), t
        elif len(self.down) > 2:
            self.spoiled, self.start = True, None

    def key_up(self, code: int, t: float):
        got = None
        if self.start is not None and not self.spoiled and code in self.keys:
            got = (sorted(self.keys), int(round((t - self.start) * 1000)))
            self.start, self.spoiled = None, True   # one hold per press
        self.down.discard(code)
        if not self.down:
            self.keys, self.start, self.spoiled = None, None, False
        return got


# Bluetooth (0.4.21): while the pairing screen is open a machine advertises a service id that says what the network
# beacon says (prefix ‖ in a group with others ‖ screen id). After the keys go up both sides advertise and scan for
# one id made from both screen ids, and the usual invitation path connects them over it.
BLE_PREFIX = C.sha256(b"CB1 hold ble")[:8]


# The radar (0.4.21): how far out a machine sits. Ping on a log scale (1 ms near the middle, 300 ms at the edge), or
# Bluetooth signal strength (-35 dBm near the middle, -95 dBm at the edge).
def radius_for_ping(ms):
    import math
    return 0.18 + 0.77 * max(0.0, min(1.0, math.log10(max(1.0, ms)) / math.log10(300)))


def radius_for_rssi(dbm):
    return 0.18 + 0.77 * max(0.0, min(1.0, (-dbm - 35) / 60))


def presence_uuid(flag: int, sid: bytes) -> str:
    return C.uuid_str(BLE_PREFIX + bytes([flag]) + sid)


def parse_presence(u: str):
    """(flag, screen id) from a service id, or None."""
    try:
        b = bytes.fromhex(u.replace("-", ""))
    except ValueError:
        return None
    if len(b) != 16 or b[:8] != BLE_PREFIX or b[8] > 1:
        return None
    return b[8], b[9:]


def pair_uuid(sid_a: bytes, sid_b: bytes) -> str:
    lo, hi = sorted([sid_a, sid_b])
    return C.uuid_str(C.sha256(b"CB1 hold pair" + lo + hi)[:16])
