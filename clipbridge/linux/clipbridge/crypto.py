"""ClipBridge protocol v1 primitives. See clipbridge/PROTOCOL.md. The Swift and C# cores mirror this file
function for function, and all three must pass clipbridge/vectors/v1.json."""
import base64
import hashlib
import hmac
import os
import struct

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.asymmetric.utils import decode_dss_signature, encode_dss_signature
from cryptography.hazmat.primitives.ciphers.aead import AESGCM

CODE_ALPHABET = "ABCDEFGHJKMNPQRSTVWXYZ23456789"  # no I L O U 0 1
TAG_WINDOW = 300


def sha256(b: bytes) -> bytes:
    return hashlib.sha256(b).digest()


def hmac256(key: bytes, msg: bytes) -> bytes:
    return hmac.new(key, msg, hashlib.sha256).digest()


def hkdf(ikm: bytes, salt: bytes, info: bytes, length: int) -> bytes:
    prk = hmac256(salt if salt else b"\0" * 32, ikm)
    out, t, i = b"", b"", 1
    while len(out) < length:
        t = hmac256(prk, t + info + bytes([i]))
        out += t
        i += 1
    return out[:length]


def b64(b: bytes) -> str:
    return base64.b64encode(b).decode()


def unb64(s: str) -> bytes:
    return base64.b64decode(s)


class Key:
    """A P-256 private key. The same class serves signing and agreement keys."""

    def __init__(self, raw: bytes | None = None):
        if raw is None:
            self._k = ec.generate_private_key(ec.SECP256R1())
        else:
            self._k = ec.derive_private_key(int.from_bytes(raw, "big"), ec.SECP256R1())

    @property
    def raw(self) -> bytes:
        return self._k.private_numbers().private_value.to_bytes(32, "big")

    @property
    def pub(self) -> bytes:
        return self._k.public_key().public_bytes(serialization.Encoding.X962,
                                                 serialization.PublicFormat.UncompressedPoint)

    def dh(self, peer_pub: bytes) -> bytes:
        """SHA-256 of the shared x coordinate (what .NET Framework's ECDH can produce)."""
        peer = ec.EllipticCurvePublicKey.from_encoded_point(ec.SECP256R1(), peer_pub)
        return sha256(self._k.exchange(ec.ECDH(), peer))

    def sign(self, msg: bytes) -> bytes:
        r, s = decode_dss_signature(self._k.sign(msg, ec.ECDSA(hashes.SHA256())))
        return r.to_bytes(32, "big") + s.to_bytes(32, "big")


def verify(pub: bytes, msg: bytes, sig: bytes) -> bool:
    try:
        if len(sig) != 64:
            return False
        key = ec.EllipticCurvePublicKey.from_encoded_point(ec.SECP256R1(), pub)
        der = encode_dss_signature(int.from_bytes(sig[:32], "big"), int.from_bytes(sig[32:], "big"))
        key.verify(der, msg, ec.ECDSA(hashes.SHA256()))
        return True
    except Exception:
        return False


def nonce(counter: int) -> bytes:
    return b"\0\0\0\0" + struct.pack(">Q", counter)


def seal(key: bytes, counter: int, plain: bytes, aad: bytes = b"") -> bytes:
    return AESGCM(key).encrypt(nonce(counter), plain, aad)


def open_(key: bytes, counter: int, boxed: bytes, aad: bytes = b"") -> bytes:
    return AESGCM(key).decrypt(nonce(counter), boxed, aad)


def member_id(sign_pub: bytes, agree_pub: bytes) -> str:
    return sha256(sign_pub + agree_pub)[:16].hex()


def window(now: float) -> int:
    return int(now) // TAG_WINDOW


def group_tag(group_secret: bytes, w: int) -> bytes:
    return hmac256(group_secret, b"CB1 tag" + struct.pack(">Q", w))[:8]


def group_ble_uuid(group_secret: bytes, w: int = 0) -> str:
    """Bluetooth service id for a group. Version 1 always uses w = 0 (the id does not rotate yet)."""
    return uuid_str(hmac256(group_secret, b"CB1 ble" + struct.pack(">Q", w))[:16])


def normalize_code(code: str) -> str:
    return "".join(c for c in code.upper() if c in CODE_ALPHABET)


def new_code() -> str:
    return "".join(CODE_ALPHABET[b % len(CODE_ALPHABET)] for b in os.urandom(8))


def invite_key(code: str) -> bytes:
    return hkdf(normalize_code(code).encode(), b"CB1 invite", b"", 32)


def invite_tag(ikey: bytes) -> bytes:
    return hmac256(ikey, b"tag")[:8]


def invite_ble_uuid(ikey: bytes) -> str:
    return uuid_str(hmac256(ikey, b"ble")[:16])


def uuid_str(b: bytes) -> str:
    h = b.hex()
    return f"{h[0:8]}-{h[8:12]}-{h[12:16]}-{h[16:20]}-{h[20:32]}"


def sas(th: bytes, sign_pub_joiner: bytes, sign_pub_inviter: bytes) -> str:
    n = int.from_bytes(sha256(b"CB1 sas" + th + sign_pub_joiner + sign_pub_inviter)[:4], "big") % 1000000
    return f"{n:06d}"


def seal_to(sender_agree: Key, sender_id: str, recip_agree_pub: bytes, recip_id: str, plain: bytes,
            eph: Key | None = None) -> bytes:
    """One-shot sealed message for the relay: 0x31 | eph_pub | AES-GCM(ct|tag)."""
    eph = eph or Key()
    ids = bytes.fromhex(sender_id) + bytes.fromhex(recip_id)
    key = hkdf(eph.dh(recip_agree_pub) + sender_agree.dh(recip_agree_pub), b"CB1 seal", ids, 32)
    return b"\x31" + eph.pub + seal(key, 0, plain, ids)


def open_from(recip_agree: Key, recip_id: str, sender_agree_pub: bytes, sender_id: str, boxed: bytes) -> bytes:
    if len(boxed) < 1 + 65 + 16 or boxed[0] != 0x31:
        raise ValueError("not a sealed message")
    eph_pub = boxed[1:66]
    ids = bytes.fromhex(sender_id) + bytes.fromhex(recip_id)
    key = hkdf(recip_agree.dh(eph_pub) + recip_agree.dh(sender_agree_pub), b"CB1 seal", ids, 32)
    return open_(key, 0, boxed[66:], ids)


def http_sig_message(method: str, path: str, time_s: int, body: bytes) -> bytes:
    return f"CB1 http\n{method.upper()}\n{path}\n{time_s}\n{sha256(body).hex()}".encode()


def text_summary(text: str) -> dict:
    """Counts shown in the hover. Words split on whitespace; lines = newline count + 1 (0 for empty)."""
    return {"chars": len(text), "words": len(text.split()),
            "lines": 0 if not text else text.count("\n") + 1}
