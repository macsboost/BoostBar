#!/usr/bin/env python3
"""Send test frames to BoostBar's holiday lights (or to a real NightDriverStrip).

BoostBar ▸ Settings ▸ Lights ▸ Driven by: "A light stream over the network", then:

    python3 tools/lights_sender.py --leds 44                 # a rainbow chasing along the string
    python3 tools/lights_sender.py --leds 44 --effect walk   # one white bulb walking, to check the mapping
    python3 tools/lights_sender.py --big-endian              # with BoostBar's byte-order switch on
    python3 tools/lights_sender.py --compressed

A frame: WORD command (3), WORD channel, DWORD LED count, 64-bit seconds, 64-bit microseconds, then R, G, B per LED.
Compressed: DWORD 0x44415645, DWORD compressed length, DWORD original length, DWORD 0x12345678, then a zlib stream.
"""
import argparse, colorsys, socket, struct, time, zlib

ap = argparse.ArgumentParser()
ap.add_argument("--host", default="127.0.0.1")
ap.add_argument("--port", type=int, default=49152)
ap.add_argument("--leds", type=int, default=44)
ap.add_argument("--fps", type=float, default=30)
ap.add_argument("--seconds", type=float, default=20)
ap.add_argument("--effect", choices=["rainbow", "chase", "walk"], default="rainbow")
ap.add_argument("--big-endian", action="store_true")
ap.add_argument("--compressed", action="store_true")
ap.add_argument("--ahead", type=float, default=0.0, help="timestamp frames this many seconds ahead (0: show at once)")
a = ap.parse_args()

e = ">" if a.big_endian else "<"
s = socket.create_connection((a.host, a.port))
start = time.time()
n = 0
while time.time() - start < a.seconds:
    t = time.time() - start
    px = bytearray()
    for i in range(a.leds):
        if a.effect == "rainbow":
            r, g, b = colorsys.hsv_to_rgb((i / a.leds + t * 0.2) % 1, 1, 1)
        elif a.effect == "chase":
            on = (i + int(t * 8)) % 4 == 0
            r, g, b = (1, 0.1, 0.1) if on else (0, 0.05, 0)
        else:
            r = g = b = 1.0 if i == int(t * 6) % a.leds else 0.0
        px += bytes((int(r * 255), int(g * 255), int(b * 255)))
    when = time.time() + a.ahead if a.ahead > 0 else 0
    frame = struct.pack(e + "HHIQQ", 3, 0, a.leds, int(when), int((when % 1) * 1_000_000)) + bytes(px)
    if a.compressed:
        z = zlib.compress(frame)
        frame = struct.pack(e + "IIII", 0x44415645, len(z), len(frame), 0x12345678) + z
    s.sendall(frame)
    n += 1
    time.sleep(1 / a.fps)
print(f"sent {n} frames of {a.leds} LEDs to {a.host}:{a.port}")
