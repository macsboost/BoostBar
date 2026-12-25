#!/usr/bin/env python3
"""Lets an Android emulator hear ClipBridge's beacons. The emulator is on a private network that multicast does not enter,
so the two are joined as over a USB cable: `adb reverse` gives the phone a port that leads to this machine's ClipBridge,
and each beacon this machine sends is repeated inside the phone, naming that port. Neither app is changed: the phone
hears the beacon, dials, and everything after that is their own encrypted session."""
import base64
import socket
import struct
import subprocess
import time
PORT, REV = 47866, 47999
u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
u.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
u.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
u.bind(("", PORT))
u.setsockopt(socket.IPPROTO_IP, socket.IP_ADD_MEMBERSHIP, socket.inet_aton("239.255.77.66") + socket.inet_aton("0.0.0.0"))
sh = subprocess.Popen(["adb", "shell", "while read l; do (echo $l | base64 -d | timeout 1 toybox nc -u 127.0.0.1 %d) & done" % PORT],
                      stdin=subprocess.PIPE, text=True)
last, n = {}, 0
while True:
    d, a = u.recvfrom(64)
    if d[:4] != b"CBR1" or a[1] != PORT or time.time() - last.get(d[4], 0) < 1:
        continue
    last[d[4]] = time.time()
    sh.stdin.write(base64.b64encode(d[:13] + struct.pack(">H", REV) + d[15:]).decode() + "\n")
    sh.stdin.flush()
    n += 1
    if n % 20 == 1:
        print("beacon", n, "type", d[4], "from", a, flush=True)
