"""Builds and checks clipbridge/vectors/v1.json, the test messages every platform's core must reproduce."""
import json
import sys

from . import crypto as C

H = bytes.fromhex


def _fixed(i):  # a deterministic private key
    return C.Key(C.sha256(b"CB1 vector key %d" % i))


def build() -> dict:
    sA, aA, sB, aB, eI, eR, eph = (_fixed(i) for i in range(1, 8))
    nI, nR = C.sha256(b"nI")[:16], C.sha256(b"nR")[:16]
    secret = C.sha256(b"group secret")
    idA, idB = C.member_id(sA.pub, aA.pub), C.member_id(sB.pub, aB.pub)
    v = {"version": 1}
    v["keys"] = {k: {"priv": x.raw.hex(), "pub": x.pub.hex()} for k, x in
                 dict(signA=sA, agreeA=aA, signB=sB, agreeB=aB, ephI=eI, ephR=eR, ephSeal=eph).items()}
    v["hkdf"] = {"ikm": "0b" * 22, "salt": "000102030405060708090a0b0c", "info": "f0f1f2f3f4f5f6f7f8f9", "len": 42,
                 "out": C.hkdf(H("0b" * 22), H("000102030405060708090a0b0c"), H("f0f1f2f3f4f5f6f7f8f9"), 42).hex()}
    v["dh"] = {"priv": "ephI", "pub": "ephR", "out": eI.dh(eR.pub).hex()}
    v["member_id"] = {"A": idA, "B": idB}
    v["tags"] = {"group_secret": secret.hex(), "window": 5912345,
                 "group_tag": C.group_tag(secret, 5912345).hex(), "group_ble_uuid": C.group_ble_uuid(secret, 5912345)}
    from . import hold as Hd
    pw = Hd.candidates([0x24, 0x21], 2140)
    sj, sv = Hd.Speke(pw[0], C.sha256(b"hold J")), Hd.Speke(pw[0], C.sha256(b"hold V"))
    z = sj.shared(sv.pub)
    tr = C.sha256(b"transcript")
    hk = Hd.key(tr, 1, 0, z)
    v["hold"] = {"keys": [0x24, 0x21], "ms": 2140, "pw0": pw[0].decode(), "pw1": pw[1].decode(),
                 "mac_f": Hd.MAC_KEYS[0x03], "mac_j": Hd.MAC_KEYS[0x26],
                 "gen": Hd.to_bytes(Hd.generator(pw[0])).hex(), "privJ": C.sha256(b"hold J").hex(),
                 "privV": C.sha256(b"hold V").hex(), "pubJ": sj.pub.hex(), "pubV": sv.pub.hex(), "z": z.hex(),
                 "transcript": tr.hex(), "key": hk.hex(), "tagV": Hd.tag(hk, b"V").hex(), "tagJ": Hd.tag(hk, b"J").hex(),
                 "invite_key": Hd.invite_key(hk).hex(),
                 "sidA": "01020304050607", "sidB": "a1a2a3a4a5a6a7",
                 "presence": Hd.presence_uuid(1, H("a1a2a3a4a5a6a7")),
                 "pair": Hd.pair_uuid(H("a1a2a3a4a5a6a7"), H("01020304050607"))}
    # one-key pairing: the same exchange with its own secret (key 5, held 2140 ms)
    p1 = Hd.candidates([0x06], 2140)
    v["hold_one"] = {"key": 0x06, "ms": 2140, "pw0": p1[0].decode(), "pw1": p1[1].decode(),
                     "gen": Hd.to_bytes(Hd.generator(p1[0])).hex()}
    ik = C.invite_key("abcd-2345")
    v["invite"] = {"code_typed": "abcd-2345", "code": C.normalize_code("abcd-2345"), "key": ik.hex(),
                   "tag": C.invite_tag(ik).hex(), "ble_uuid": C.invite_ble_uuid(ik)}
    key = C.sha256(b"aead key")
    v["aead"] = {"key": key.hex(), "counter": 7, "plain": b"paperclip".hex(), "aad": b"aad".hex(),
                 "boxed": C.seal(key, 7, b"paperclip", b"aad").hex()}
    msg = b"CB1 sign me"
    v["sign"] = {"key": "signA", "msg": msg.hex(), "sig": sA.sign(msg).hex()}
    # session handshake
    th = C.sha256(b"CB1 session" + eI.pub + nI + eR.pub + nR)
    k = C.hkdf(eI.dh(eR.pub), secret, th, 64)
    v["session"] = {"nI": nI.hex(), "nR": nR.hex(), "th": th.hex(), "kI": k[:32].hex(), "kR": k[32:].hex(),
                    "auth_I_signed": (b"CB1 auth I" + th).hex(),
                    "frame_plain": (b"J" + b'{"t":"hello","ctr":3,"origin":""}').hex(),
                    "frame": (b"\x10" + C.seal(k[:32], 1, b"J" + b'{"t":"hello","ctr":3,"origin":""}')).hex()}
    # pairing handshake: joiner uses ephI/nI, inviter ephR/nR, A joins B's group
    commit = C.sha256(eI.pub + nI)
    pth = C.sha256(b"CB1 pairing" + commit + eR.pub + nR + eI.pub + nI)
    pk = C.hkdf(eI.dh(eR.pub), ik, pth, 64)
    v["pairing"] = {"commit": commit.hex(), "proof": C.hmac256(ik, b"CB1 pair" + commit).hex(), "th": pth.hex(),
                    "kJ": pk[:32].hex(), "kV": pk[32:].hex(), "sas": C.sas(pth, sA.pub, sB.pub)}
    # December 2026 (0.5.5): the number after a key press. A joins B; both signing keys are fixed before the joiner
    # opens its commitment
    from . import proto as Pr
    sidJ, sidV = C.sha256(b"sid J")[:7], C.sha256(b"sid V")[:7]
    kc = Pr._key_commit(eI.pub, nI, sA.pub)
    kth = Pr._key_th(sidJ, sidV, kc, eR.pub, nR, sB.pub, eI.pub, nI, sA.pub)
    kk = C.hkdf(eI.dh(eR.pub), ik, kth, 64)
    v["pair_key"] = {"sidJ": sidJ.hex(), "sidV": sidV.hex(), "commit": kc.hex(), "proof": C.hmac256(ik, b"CB1 key" + kc).hex(),
                     "th": kth.hex(), "kJ": kk[:32].hex(), "kV": kk[32:].hex(), "sas": C.sas(kth, sA.pub, sB.pub),
                     "signed_J": (b"CB1 key J" + kth).hex(), "signed_V": (b"CB1 key V" + kth).hex()}
    plain = b'{"t":"copy","data":"aGk="}'
    v["sealed"] = {"from": "A", "to": "B", "eph": "ephSeal", "plain": plain.hex(),
                   "boxed": C.seal_to(aA, idA, aB.pub, idB, plain, eph=eph).hex()}
    v["http"] = {"method": "POST", "path": "/api/clipbridge/v1/send", "time": 1797012000, "body": b'{"x":1}'.hex(),
                 "message": C.http_sig_message("POST", "/api/clipbridge/v1/send", 1797012000, b'{"x":1}').decode()}
    v["summary"] = {"text": "two words\nand a line", "chars": 20, "words": 5, "lines": 2}
    return v


def check(v: dict) -> list:
    """Returns a list of the names that failed (empty means all passed)."""
    bad = []

    def eq(name, got, want):
        if got != want:
            bad.append(name)
    K = {n: C.Key(H(d["priv"])) for n, d in v["keys"].items()}
    for n, d in v["keys"].items():
        eq("pub " + n, K[n].pub.hex(), d["pub"])
    h = v["hkdf"]
    eq("hkdf", C.hkdf(H(h["ikm"]), H(h["salt"]), H(h["info"]), h["len"]).hex(), h["out"])
    eq("dh", K["ephI"].dh(K["ephR"].pub).hex(), v["dh"]["out"])
    eq("dh other side", K["ephR"].dh(K["ephI"].pub).hex(), v["dh"]["out"])
    idA, idB = C.member_id(K["signA"].pub, K["agreeA"].pub), C.member_id(K["signB"].pub, K["agreeB"].pub)
    eq("member id A", idA, v["member_id"]["A"])
    eq("member id B", idB, v["member_id"]["B"])
    t = v["tags"]
    secret = H(t["group_secret"])
    eq("group tag", C.group_tag(secret, t["window"]).hex(), t["group_tag"])
    eq("group ble uuid", C.group_ble_uuid(secret, t["window"]), t["group_ble_uuid"])
    i = v["invite"]
    eq("code", C.normalize_code(i["code_typed"]), i["code"])
    ik = C.invite_key(i["code_typed"])
    eq("invite key", ik.hex(), i["key"])
    eq("invite tag", C.invite_tag(ik).hex(), i["tag"])
    eq("invite ble uuid", C.invite_ble_uuid(ik), i["ble_uuid"])
    a = v["aead"]
    eq("aead seal", C.seal(H(a["key"]), a["counter"], H(a["plain"]), H(a["aad"])).hex(), a["boxed"])
    try:
        eq("aead open", C.open_(H(a["key"]), a["counter"], H(a["boxed"]), H(a["aad"])).hex(), a["plain"])
    except Exception:
        bad.append("aead open")
    s = v["sign"]
    eq("verify", C.verify(K["signA"].pub, H(s["msg"]), H(s["sig"])), True)
    eq("verify rejects", C.verify(K["signB"].pub, H(s["msg"]), H(s["sig"])), False)
    eq("sign then verify", C.verify(K["signA"].pub, H(s["msg"]), K["signA"].sign(H(s["msg"]))), True)
    se = v["session"]
    nI, nR = H(se["nI"]), H(se["nR"])
    th = C.sha256(b"CB1 session" + K["ephI"].pub + nI + K["ephR"].pub + nR)
    eq("session th", th.hex(), se["th"])
    k = C.hkdf(K["ephI"].dh(K["ephR"].pub), secret, th, 64)
    eq("session kI", k[:32].hex(), se["kI"])
    eq("session kR", k[32:].hex(), se["kR"])
    eq("session frame", (b"\x10" + C.seal(k[:32], 1, H(se["frame_plain"]))).hex(), se["frame"])
    p = v["pairing"]
    commit = C.sha256(K["ephI"].pub + nI)
    eq("pair commit", commit.hex(), p["commit"])
    eq("pair proof", C.hmac256(ik, b"CB1 pair" + commit).hex(), p["proof"])
    pth = C.sha256(b"CB1 pairing" + commit + K["ephR"].pub + nR + K["ephI"].pub + nI)
    eq("pair th", pth.hex(), p["th"])
    pk = C.hkdf(K["ephI"].dh(K["ephR"].pub), ik, pth, 64)
    eq("pair kJ", pk[:32].hex(), p["kJ"])
    eq("pair kV", pk[32:].hex(), p["kV"])
    eq("pair sas", C.sas(pth, K["signA"].pub, K["signB"].pub), p["sas"])
    from . import proto as Pr
    pk_ = v["pair_key"]
    kc = Pr._key_commit(K["ephI"].pub, nI, K["signA"].pub)
    eq("pair key commit", kc.hex(), pk_["commit"])
    eq("pair key proof", C.hmac256(ik, b"CB1 key" + kc).hex(), pk_["proof"])
    kth = Pr._key_th(H(pk_["sidJ"]), H(pk_["sidV"]), kc, K["ephR"].pub, nR, K["signB"].pub, K["ephI"].pub, nI, K["signA"].pub)
    eq("pair key th", kth.hex(), pk_["th"])
    kk = C.hkdf(K["ephI"].dh(K["ephR"].pub), ik, kth, 64)
    eq("pair key kJ", kk[:32].hex(), pk_["kJ"])
    eq("pair key kV", kk[32:].hex(), pk_["kV"])
    eq("pair key sas", C.sas(kth, K["signA"].pub, K["signB"].pub), pk_["sas"])
    eq("pair key signed", (b"CB1 key J" + kth).hex() + (b"CB1 key V" + kth).hex(), pk_["signed_J"] + pk_["signed_V"])
    sl = v["sealed"]
    eq("seal_to", C.seal_to(K["agreeA"], idA, K["agreeB"].pub, idB, H(sl["plain"]), eph=K["ephSeal"]).hex(), sl["boxed"])
    try:
        eq("open_from", C.open_from(K["agreeB"], idB, K["agreeA"].pub, idA, H(sl["boxed"])).hex(), sl["plain"])
    except Exception:
        bad.append("open_from")
    hp = v["http"]
    eq("http message", C.http_sig_message(hp["method"], hp["path"], hp["time"], H(hp["body"])).decode(), hp["message"])
    from . import hold as Hd
    hv = v["hold"]
    pw = Hd.candidates(hv["keys"], hv["ms"])
    eq("hold pw0", pw[0].decode(), hv["pw0"])
    eq("hold pw1", pw[1].decode(), hv["pw1"])
    eq("hold mac keys", [Hd.MAC_KEYS[0x03], Hd.MAC_KEYS[0x26]], [hv["mac_f"], hv["mac_j"]])
    eq("hold gen", Hd.to_bytes(Hd.generator(pw[0])).hex(), hv["gen"])
    sj, sv = Hd.Speke(pw[0], H(hv["privJ"])), Hd.Speke(pw[0], H(hv["privV"]))
    eq("hold pubJ", sj.pub.hex(), hv["pubJ"])
    eq("hold pubV", sv.pub.hex(), hv["pubV"])
    eq("hold z", sj.shared(sv.pub).hex(), hv["z"])
    eq("hold z other side", sv.shared(sj.pub).hex(), hv["z"])
    hk = Hd.key(H(hv["transcript"]), 1, 0, H(hv["z"]))
    eq("hold key", hk.hex(), hv["key"])
    eq("hold tags", Hd.tag(hk, b"V").hex() + Hd.tag(hk, b"J").hex(), hv["tagV"] + hv["tagJ"])
    eq("hold invite key", Hd.invite_key(hk).hex(), hv["invite_key"])
    eq("hold presence", Hd.presence_uuid(1, H(hv["sidB"])), hv["presence"])
    eq("hold pair", Hd.pair_uuid(H(hv["sidA"]), H(hv["sidB"])), hv["pair"])
    h1 = v["hold_one"]
    p1 = Hd.candidates([h1["key"]], h1["ms"])
    eq("hold one pw0", p1[0].decode(), h1["pw0"])
    eq("hold one pw1", p1[1].decode(), h1["pw1"])
    eq("hold one gen", Hd.to_bytes(Hd.generator(p1[0])).hex(), h1["gen"])
    sm = v["summary"]
    eq("summary", C.text_summary(sm["text"]), {k: sm[k] for k in ("chars", "words", "lines")})
    return bad


if __name__ == "__main__":
    if len(sys.argv) > 2 and sys.argv[1] == "build":
        json.dump(build(), open(sys.argv[2], "w"), indent=1)
    else:
        bad = check(json.load(open(sys.argv[1])))
        print("FAIL: " + ", ".join(bad) if bad else "PASS vectors")
        sys.exit(1 if bad else 0)
