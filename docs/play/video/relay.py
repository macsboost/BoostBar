#!/usr/bin/env python3
"""Lets an Android emulator hear ClipBridge's beacons. The emulator is behind its own private network, which multicast does
not enter: each beacon this machine sends is handed on to the emulator's beacon port (forwarded by `adb emu redir`). The
phone then dials this machine by itself, at the address the emulator gives it (10.0.2.2). Neither app is changed."""
import socket
PORT, TO = 47866, ("127.0.0.1", 47900)
u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
u.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
u.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
u.bind(("", PORT))
u.setsockopt(socket.IPPROTO_IP, socket.IP_ADD_MEMBERSHIP, socket.inet_aton("239.255.77.66") + socket.inet_aton("0.0.0.0"))
out = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
n = 0
while True:
    d, a = u.recvfrom(64)
    if d[:4] == b"CBR1":
        out.sendto(d, TO)
        n += 1
        if n % 20 == 1:
            print("beacon", n, "type", d[4], "from", a, flush=True)
