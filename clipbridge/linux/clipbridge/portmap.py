"""Reachable from other networks (0.4.11): asks the home router to forward ClipBridge's TCP port to this machine,
with UPnP IGD and then NAT-PMP, and finds the router's public address. Members learn that address in the `where`
note (PROTOCOL.md section 8) over any direct link and dial it when they are away.

Nothing here touches the internet: every request goes to the router on the local network."""
import ipaddress
import re
import socket
import struct
import threading
import time
import urllib.parse
import urllib.request

SSDP = ("239.255.255.250", 1900)
WAN_SERVICES = ("urn:schemas-upnp-org:service:WANIPConnection:2", "urn:schemas-upnp-org:service:WANIPConnection:1",
                "urn:schemas-upnp-org:service:WANPPPConnection:1")
LEASE = 3600            # asked-for lease, renewed every RENEW seconds
RENEW = 1800
PORT_TRIES = 10         # external ports tried: the listening port, then the next 9


def shared_address(ip):
    """True when the router's "public" address is itself private or the provider's shared range (100.64/10):
    double NAT or carrier-grade NAT, so a forward on this router does not reach this machine from outside."""
    try:
        a = ipaddress.ip_address(ip)
    except ValueError:
        return True
    return a.is_private or a in ipaddress.ip_network("100.64.0.0/10") or a.is_loopback or a.is_link_local


def local_addresses():
    """This machine's IPv4 addresses that other machines might reach (not loopback, not link-local)."""
    out = []
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.connect(("192.0.2.1", 9))           # picks the outgoing interface; nothing is sent
        out.append(s.getsockname()[0])
        s.close()
    except OSError:
        pass
    try:
        out += socket.gethostbyname_ex(socket.gethostname())[2]
    except OSError:
        pass
    seen = []
    for ip in out:
        a = ipaddress.ip_address(ip)
        if not (a.is_loopback or a.is_link_local) and not ip.startswith("192.0.0.") and ip not in seen:
            seen.append(ip)            # 192.0.0.0/24: 464XLAT stand-ins on IPv6-only networks, not reachable
    return seen


def local_addresses6():
    """This machine's IPv6 addresses that other machines on its networks might reach: global and unique-local, not
    link-local, loopback, deprecated or still being checked (PROTOCOL.md section 5, `where`). At most 4."""
    out = []
    try:
        with open("/proc/net/if_inet6") as f:
            for line in f:
                p = line.split()
                if len(p) < 6 or p[5] == "lo":
                    continue
                flags = int(p[4], 16)
                if flags & (0x20 | 0x40 | 0x80):       # deprecated, tentative, dad failed
                    continue
                ip = str(ipaddress.IPv6Address(bytes.fromhex(p[0])))
                out.append((flags & 0x01, ip))         # permanent addresses before temporary (privacy) ones
    except (OSError, ValueError):
        pass
    if not out:
        try:
            s = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
            s.connect(("2001:db8::1", 9))            # picks the outgoing interface; nothing is sent
            out.append((0, s.getsockname()[0].split("%")[0]))
            s.close()
        except OSError:
            pass
    seen = []
    for _, ip in sorted(out):
        a = ipaddress.IPv6Address(ip)
        if a.is_link_local or a.is_loopback or a.is_multicast or a.ipv4_mapped or ip in seen:
            continue
        seen.append(ip)
    return seen[:4]


def default_gateway():
    try:
        with open("/proc/net/route") as f:
            for line in f.readlines()[1:]:
                p = line.split()
                if len(p) > 2 and p[1] == "00000000" and int(p[3], 16) & 2:
                    return socket.inet_ntoa(struct.pack("<L", int(p[2], 16)))
    except OSError:
        pass
    return None


# ---- NAT-PMP (RFC 6886) ------------------------------------------------------------------------------------
def natpmp_external_request():
    return b"\x00\x00"


def natpmp_map_request(internal, external, lease):
    return struct.pack(">BBHHHI", 0, 2, 0, internal, external, lease)       # op 2: TCP


def natpmp_parse_external(d):
    if len(d) < 12 or d[0] != 0 or d[1] != 128:
        return None
    (res,) = struct.unpack(">H", d[2:4])
    return socket.inet_ntoa(d[8:12]) if res == 0 else None


def natpmp_parse_map(d):
    if len(d) < 16 or d[0] != 0 or d[1] != 130:
        return None
    res, _, _internal, ext, life = struct.unpack(">HIHHI", d[2:16])
    return (ext, life) if res == 0 else None


def _udp_ask(host, port, pkt, timeout=1.0, tries=3):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        for i in range(tries):
            s.settimeout(timeout * (i + 1))
            try:
                s.sendto(pkt, (host, port))
                d, (src, _) = s.recvfrom(64)
                if src == host:
                    return d
            except OSError:
                continue
    finally:
        s.close()
    return None


# ---- UPnP IGD ----------------------------------------------------------------------------------------------
def ssdp_find(timeout=2.0):
    """The LOCATION URL of the router's UPnP description, or None."""
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.settimeout(timeout)
    try:
        for st in ("urn:schemas-upnp-org:device:InternetGatewayDevice:1",) + WAN_SERVICES:
            msg = (f"M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 2\r\n"
                   f"ST: {st}\r\n\r\n").encode()
            try:
                s.sendto(msg, SSDP)
            except OSError:
                return None
        end = time.time() + timeout
        while time.time() < end:
            try:
                d, _ = s.recvfrom(2048)
            except OSError:
                break
            m = re.search(rb"(?im)^location:\s*(\S+)", d)
            if m:
                return m.group(1).decode(errors="replace")
    finally:
        s.close()
    return None


def upnp_control(description_xml, base_url):
    """(service type, control URL) of the WAN connection service in a device description."""
    for svc in re.findall(r"<service>(.*?)</service>", description_xml, re.S | re.I):
        t = re.search(r"<serviceType>\s*(.*?)\s*</serviceType>", svc, re.I)
        c = re.search(r"<controlURL>\s*(.*?)\s*</controlURL>", svc, re.I)
        if t and c and t.group(1) in WAN_SERVICES:
            base = re.search(r"<URLBase>\s*(.*?)\s*</URLBase>", description_xml, re.I)
            return t.group(1), urllib.parse.urljoin(base.group(1) if base else base_url, c.group(1))
    return None


def soap_body(service, action, args):
    inner = "".join(f"<{k}>{v}</{k}>" for k, v in args)
    return ('<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" '
            's:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body>'
            f'<u:{action} xmlns:u="{service}">{inner}</u:{action}></s:Body></s:Envelope>')


def soap_error(xml):
    m = re.search(r"<errorCode>\s*(\d+)\s*</errorCode>", xml)
    return int(m.group(1)) if m else None


def _soap(url, service, action, args):
    req = urllib.request.Request(url, data=soap_body(service, action, args).encode(), method="POST", headers={
        "Content-Type": 'text/xml; charset="utf-8"', "SOAPAction": f'"{service}#{action}"'})
    try:
        with urllib.request.urlopen(req, timeout=4) as r:
            return 200, r.read().decode(errors="replace")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode(errors="replace")


class PortMapper:
    """Keeps a forward on the router while enabled. `state` for the menu: off, trying, ok, manual, shared."""

    def __init__(self, engine, port):
        self.e, self.port = engine, port
        self.state, self.public, self.how, self.external = "off", None, None, None
        self._upnp = None           # (service, control url, internal ip)
        self._stop = threading.Event()
        self._wake = threading.Event()
        threading.Thread(target=self._loop, daemon=True).start()

    def close(self):
        self._stop.set()
        self._wake.set()
        self._remove()

    def poke(self):
        """The setting changed: look again now."""
        self._wake.set()

    def _loop(self):
        while not self._stop.is_set():
            if self.e.reachable_enabled():
                self._refresh()
            elif self.state != "off":
                self._remove()
                self._set("off", None, None, None)
            self._wake.wait(RENEW if self.state == "ok" else 300)
            self._wake.clear()

    def _set(self, state, public, how, external):
        changed = (state, public, external) != (self.state, self.public, self.external)
        self.state, self.public, self.how, self.external = state, public, how, external
        if changed:
            self.e.reach_changed(self)

    def address(self):
        return f"{self.public}:{self.external}" if self.state == "ok" else None

    def _refresh(self):
        if self.state == "off":
            self._set("trying", None, None, None)
        for f in (self._try_upnp, self._try_natpmp):
            try:
                got = f()
            except Exception:
                got = None
            if got:
                ip, ext, how = got
                if shared_address(ip):
                    self._set("shared", ip, how, ext)
                else:
                    self._set("ok", ip, how, ext)
                return
        self._set("manual", None, None, None)

    def _try_upnp(self):
        loc = ssdp_find()
        if not loc:
            return None
        with urllib.request.urlopen(loc, timeout=4) as r:
            desc = r.read().decode(errors="replace")
        sc = upnp_control(desc, loc)
        if not sc:
            return None
        service, url = sc
        internal = urllib.parse.urlparse(loc).hostname
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            s.connect((internal, 9))
            me = s.getsockname()[0]
        finally:
            s.close()
        code, x = _soap(url, service, "GetExternalIPAddress", [])
        m = re.search(r"<NewExternalIPAddress>\s*([\d.]+)\s*</NewExternalIPAddress>", x)
        if code != 200 or not m:
            return None
        lease = LEASE
        for ext in range(self.port, self.port + PORT_TRIES):
            args = [("NewRemoteHost", ""), ("NewExternalPort", ext), ("NewProtocol", "TCP"),
                    ("NewInternalPort", self.port), ("NewInternalClient", me), ("NewEnabled", 1),
                    ("NewPortMappingDescription", "ClipBridge"), ("NewLeaseDuration", lease)]
            code, x = _soap(url, service, "AddPortMapping", args)
            err = soap_error(x) if code != 200 else None
            if code == 200:
                self._upnp = (service, url, ext)
                return m.group(1), ext, "UPnP"
            if err == 725:                       # only permanent leases: ask again with 0, removed on quit
                lease = 0
                code, x = _soap(url, service, "AddPortMapping", args[:-1] + [("NewLeaseDuration", 0)])
                if code == 200:
                    self._upnp = (service, url, ext)
                    return m.group(1), ext, "UPnP"
            if err not in (718, 725):            # 718: that external port is taken by another machine
                return None
        return None

    def _try_natpmp(self):
        gw = default_gateway()
        if not gw:
            return None
        ip = natpmp_parse_external(_udp_ask(gw, 5351, natpmp_external_request()) or b"")
        if not ip:
            return None
        got = natpmp_parse_map(_udp_ask(gw, 5351, natpmp_map_request(self.port, self.port, LEASE)) or b"")
        if not got:
            return None
        return ip, got[0], "NAT-PMP"

    def _remove(self):
        if self._upnp:
            service, url, ext = self._upnp
            self._upnp = None
            try:
                _soap(url, service, "DeletePortMapping", [("NewRemoteHost", ""), ("NewExternalPort", ext),
                                                          ("NewProtocol", "TCP")])
            except Exception:
                pass
        elif self.how == "NAT-PMP":
            gw = default_gateway()
            if gw:
                try:
                    _udp_ask(gw, 5351, natpmp_map_request(self.port, 0, 0), tries=1)
                except Exception:
                    pass
