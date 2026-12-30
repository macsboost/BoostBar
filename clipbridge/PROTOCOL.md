# ClipBridge protocol, version 1

> Part of the [ClipBridge open standard](spec/README.md): this is its normative wire protocol. Start with the
> [overview](spec/README.md); pairing is explained for people and implementers in [spec/PAIRING.md](spec/PAIRING.md),
> and [spec/IMPLEMENTING.md](spec/IMPLEMENTING.md) gives a build order and the conformance checklist. Free for
> noncommercial use; commercial use needs a licence from macsboost incorporated ([NOTICE.md](NOTICE.md)).

The same protocol runs over TCP (the local network, or another network through a forwarded port) and over
Bluetooth. Since 0.4.11 there is no relay: no server carries clipboard data or helps machines find each other.
Three cores implement
it: Python (`linux/clipbridge`, the reference), Swift (`mac`) and C# (`windows`). All three must reproduce
`vectors/v1.json`; each app has a `--selftest` that checks it.

## 1. Primitives

| Thing | Definition |
|---|---|
| Curve | NIST P-256. Public keys are the 65-byte uncompressed form (`04 ‖ X ‖ Y`). |
| `dh(priv, pub)` | SHA-256 of the 32-byte shared X coordinate. (This is what .NET Framework can produce.) |
| `hkdf(ikm, salt, info, n)` | HKDF-SHA-256. |
| `seal(key, counter, plain, aad)` | AES-256-GCM. Nonce = 4 zero bytes ‖ counter as 8 bytes big-endian. Output = ciphertext ‖ 16-byte tag. |
| Signatures | ECDSA P-256 with SHA-256, as raw `r ‖ s` (64 bytes). |
| Text encodings | base64 with padding; hex in lower case; JSON without extra whitespace is not required (JSON is never signed). |

## 2. Identity and group

- A member has two P-256 keys: a signing key and an agreement key.
- `member_id` = first 16 bytes of `SHA-256(sign_pub ‖ agree_pub)`, as 32 hex characters.
- Member entry (JSON): `{"id","sign_pub","agree_pub","name","platform","added"}` (keys base64, `added` in ms).
- A group is `group_id` (16 random bytes, hex), `group_secret` (32 random bytes), a map of member entries and a
  map of removed ids to the time of removal. Any member may add or remove. Removal wins over addition.

## 3. Finding each other

Time windows are 300 s: `w = floor(unix_seconds / 300)`. A receiver accepts tags for `w-1`, `w` and `w+1`.

- Group tag = first 8 bytes of `HMAC-SHA-256(group_secret, "CB1 tag" ‖ u64be(w))`.
- Invite code: 8 characters from `ABCDEFGHJKMNPQRSTVWXYZ23456789`. Typed codes are upper-cased and every other
  character is dropped. `invite_key = hkdf(code, "CB1 invite", "", 32)`. Invite tag = first 8 bytes of
  `HMAC(invite_key, "tag")`.
- Bluetooth service ids: group = first 16 bytes of `HMAC(group_secret, "CB1 ble" ‖ u64be(0))` (version 1 does not
  rotate this id, because the id is also the GATT service id and changing it would drop live connections);
  invite = first 16 bytes of `HMAC(invite_key, "ble")`; written as a UUID.

### Local network beacon
UDP, 19 bytes, every 2 s and on change, to multicast `239.255.77.66` and to broadcast, port `47866`:

`"CBR1" ‖ type (1 group, 2 invite) ‖ tag (8) ‖ TCP port (u16 BE) ‖ instance (4 random bytes, to ignore our own)`

A member connects by TCP to the sender of a matching group beacon. A joiner connects to the sender of a matching
invite beacon. Each app listens for TCP on 47866 if free, else any port.

### IPv6 (added December 2026, still version 1)
Some networks give machines no usable IPv4 (phone hotspots and newer networks that are IPv6 only; there both
machines hold only 464XLAT stand-in addresses in `192.0.0.0/24`, which carry beacons but not TCP between them).
Everything below is added to IPv4, which is unchanged and preferred when both work. An implementation without it
still talks to one with it over IPv4 or Bluetooth.

- **Beacon.** The same 19-byte packet, at the same times, is also sent over UDP to the link-local multicast group
  `ff02::7766`, port `47866`, out of every interface that is up, can multicast and has an IPv6 link-local address
  (one send per interface, choosing it as the multicast interface). The group address is ClipBridge's own and is not
  assigned by IANA; a later version may add an assigned one alongside it. Every 10 s the same beacons also go to the
  all-nodes group `ff02::1` on those interfaces: every IPv6 machine receives it without joining anything, which
  reaches a phone whose hotspot interface its apps can't see (and so can't join `ff02::7766` on).
- **Answer straight back.** A machine that hears a beacon from another machine (any type, its own instance ignored)
  sends its own current beacons to that sender's address and port 47866, by unicast, over the family the beacon came
  on, at most once every 2 s per sender address. This reaches machines whose multicast does not (an Android phone's
  hotspot interface is hidden from apps). Answers are never answered: a machine answers an address only after
  hearing a beacon from it, and the 2 s limit bounds the exchange to one beacon each way per 2 s.
- **Listening.** TCP listens on IPv4 and IPv6 on the same port (one dual-stack socket where the system allows it,
  else two sockets). UDP listens on port 47866 for IPv6 too (`[::]`) and joins `ff02::7766` on each interface above;
  interfaces that come and go are joined when seen (looked at again every 30 s at most).
- **Dialing.** A machine connects to the address a beacon came from. An IPv6 link-local address (`fe80::/10`) is only
  meaningful with the interface it arrived on, so the receiver keeps that scope (`fe80::1%en0`, scope id 7) and
  dials with it. Addresses compare equal only with the same scope.
- **Never used:** `192.0.0.0/24` (464XLAT) is not advertised in `where` and not dialed; IPv4-mapped IPv6 addresses
  (`::ffff:a.b.c.d`) received by a dual-stack socket are treated as the IPv4 address they hold.
- Everything else is unchanged: the session rules (one network session per member; if both an IPv4 and an IPv6
  connection come up the existing rule keeps one), the refusal of an address after 5 failed connections in 10
  minutes (counted per address, scope ignored), pairing, and the `where` note's meaning (section 5).

### Bonjour (0.5.3, still version 1)
iOS lets an app neither send nor hear multicast and broadcast without a permission Apple gives app by app, so an iPhone or
iPad can't use the beacon to find anyone. It can use the system's own Bonjour (mDNS and DNS-SD, RFC 6762 and 6763), and
send to one address at a time. So Bonjour serves as an address book, and the beacon still does the talking:

- **Announcing.** Every machine, phones and tablets too, registers the service `_clipbridge._udp`, port 47866, in the domain
  `local`, on every interface, for exactly as long as it has beacons to send (it is in a group and switched on, or shows an
  invitation or its pairing screen). An iPhone's ends when its app leaves the screen, since iOS suspends it.
- **What is told.** The instance name is `cb-` and 8 random hex digits, new at each start. No TXT data, no tag, no name of
  a person or group. (Bonjour itself also tells the machine's host name.) The TCP port is not in it: the beacon has that.
- **Looking.** Only machines that can't hear beacons do it, while they are looking for someone. To each address found
  they send their ordinary beacons by unicast, port 47866, over IPv4 and IPv6 (link-local with its interface), and again
  while they look. The other machine answers straight back, as it does to any beacon, and everything goes on as above.
- **Trust.** Nothing learned from Bonjour is believed. Anyone can announce the service: the beacon's tag and the member
  session or pairing decide, as with a beacon from the network.
- Announcing is best effort: Linux needs Avahi. Where Bonjour finds nothing (a network that drops multicast, a machine
  that isn't announced), an iPhone sends its beacon to each of the 254 addresses next to its own, at most every 10 s.

### Bluetooth
A machine that can advertise publishes one GATT service per id it answers to (its group id, and the invite id
while an invitation is open) and advertises those ids. Each service has two characteristics:
- `c1b0b001-7a3c-4c1b-9b1d-626f6f737462`: write without response, and write (central to peripheral)
- `c1b0b002-7a3c-4c1b-9b1d-626f6f737462`: notify (peripheral to central)

Since 0.4.3 data goes without a reply per piece: the central writes without response and the peripheral notifies,
each waiting only for room in its system's send queue, so several pieces travel in each connection event. The
radio's link layer still acknowledges and resends every packet, and a missing or damaged piece breaks the next
frame's seal, which closes the link.

Since 0.4.4 every piece starts with a 1-byte piece number, counting from 0 in each direction of each pipe and
wrapping at 255; the rest of the piece is the stream. A receiver that sees a number other than the next one closes
the link at once and logs which piece was missing. Every 32nd piece (8th before 0.4.5) a central writes is a write with response:
writes are handled in order, so its reply means the peripheral has taken everything before it, and the central
never runs more than 32 pieces (about 16 KB) ahead (Windows reports a write without response as done when it is only queued). (0.4.2 and earlier wrote with response and indicated: one piece per round
trip, about 1.4 KB/s between a Mac and a PC.) Each direction is a byte stream of frames
(section 4), cut into pieces of at most MTU - 3 bytes. The central first sends the one-byte frame `00` (a knock,
discarded by the peripheral) to open the pipe. The knock is written on its own, as the 5 bytes
`00 00 00 00 01 00` (piece number 0, then the frame; `00 00 00 01 00` before 0.4.4); a peripheral that receives exactly those bytes closes any pipe it still holds for that central and
service and starts a fresh one, so leftovers from an earlier connection can never swallow the new one's frames. For a group id the central is the initiator. For an invite id the
joiner always speaks first, whichever end is the central: a joiner both scans for the invite id and advertises
it, so an inviter that cannot advertise can connect to the joiner instead. A new subscription to the
notify characteristic starts a new pipe; unsubscribing or disconnecting ends it. No system pairing or bonding.
Every machine scans for its group id (and, while joining, the invite id). Invitations are dialed at once. For the
group id the transport asks the core before each connection, and the core holds back:
- while the wait after the last link to that device runs: 1 s after a link that lasted 10 s or more, otherwise
  2, 4, 8, 16, then 30 s after each short one in a row;
- while a Bluetooth link to that member (known from an earlier link to the device) was heard from in the last 20 s;
- while the network links that member (heard from in the last 20 s): Bluetooth is the fallback for members the
  network can't reach (any member, December 2026; before, only between two PCs);
- for 20 s after first seeing the device, when the other side is the preferred central: a Mac lets a Windows or
  Linux machine connect to it (only Windows can ask for a faster connection), otherwise the member with the
  smaller id connects. The member's system comes from `os` in `hello`.
A Windows central asks Windows 11 for its throughput-optimized connection parameters and logs the connection
interval and PHY it gets. A Mac peripheral asks macOS for low connection latency for each central that subscribes,
and again when a trace starts (0.4.6; macOS otherwise renegotiates the link to about 60 ms).
The request is granted on a fresh link (at once, or within a second of asking again), but a link that comes up at
60 ms stays there however often it is asked, which is about 4 times slower (0.4.7 tests). So the Windows central
asks again while the interval is above 20 ms at 1, 5 and 35 s after connecting, and if it is still above 20 ms
after that, closes the link for a fresh one once nothing larger than 200 bytes has gone either way for 10 s and no
trace is running, at most once per 5 minutes per machine (0.4.8). When the Mac connects to a Windows machine
instead, Windows cannot ask, the link runs at 60 ms and Windows' notifications back up until the Mac's
acknowledged writes time out: one more reason Windows connects.
- A device not yet known to be a member that made no link 3 times running is left alone for 10 minutes, and is
  tried again after that only if it is still advertising (December 21, 2026). Before, it was dialed for 15 s of
  every 30 for as long as any member was away.
- A device not yet known to be a member is not dialed while this machine runs a Bluetooth speed test, and a
  connection to one that is still being set up is given up once every member is linked or such a test starts
  (0.4.8): each pending connection takes radio time from the links in use.

### Reconnecting on use (December 2026, still version 1)
A copy is the moment a lost link matters, so a machine checks its links when the person copies, unlocks it, wakes
it, or opens ClipBridge (the paperclip's hover or menu, or its screen on a phone). Nothing happens when every member
was heard from in the last 20 s and no link has been silent for 3 s. Otherwise, at most once every 10 s:
1. The network first: beacons go out at once, the 10 s pause before redialing an address whose connection just
   ended or failed is lifted, the missing members are dialed at the addresses of their last `where` note, and each
   link silent for 3 s gets a keepalive `probe`. No new message is needed: the other side's beacons, every 2 s,
   are answered as before.
2. 2 s later, a link that sent nothing since its probe is closed and, for the network, dialed again.
3. 2 s after that, Bluetooth only for members still not linked by any transport: the waits on their known devices
   are cleared, and at most once every 2 minutes a resting unknown device gets one more try.
The copy itself is not held back: it goes to the links up now, and a member that links within 2 minutes
gets it on connecting, as before.

- Speed test results for Bluetooth grade the link from the ping, about one connection interval on every system:
  fast under 30 ms, ok up to 50 ms, slow above.

## 4. Pipes and frames

A pipe is an ordered, reliable message channel. On TCP and Bluetooth a frame is `u32be length ‖ body`, at most
1 MiB. The first byte of the body is the type.

## 5. Member session (types 0x01 to 0x03, then 0x10)

```
I -> R   01 ‖ eI (65) ‖ nI (16)
R -> I   02 ‖ eR (65) ‖ nR (16)
th = SHA-256("CB1 session" ‖ eI ‖ nI ‖ eR ‖ nR)
kI ‖ kR = hkdf(dh(e, e'), salt = group_secret, info = th, 64)        kI protects I -> R, kR protects R -> I
I -> R   03 ‖ seal(kI, 0, {"id", "sig": sign("CB1 auth I" ‖ th)})
R -> I   03 ‖ seal(kR, 0, {"id", "sig": sign("CB1 auth R" ‖ th)})
```

Each side checks that `id` is a current member (not removed, not itself) and that the signature verifies with
that member's signing key; otherwise it closes. A machine without the group secret cannot get past the 03 frame.

After that every frame is `10 ‖ seal(k, n, payload)` with `n` counting from 1 in each direction. The payload is
`"J" ‖ JSON` (a control message) or `"C" ‖ transfer id (8) ‖ data` (a piece of a copy).

If two members connect to each other at the same time on the same path, both keep the connection started by the
member with the smaller id and close the other. When one member reached the other twice (at two of its addresses), only
the member that was called closes one, the one it got second: if both chose, each could close a different one, leaving no
link. On Bluetooth instead: an existing link not heard from for 10 s is
replaced by the new one; otherwise the link made by the preferred central (above) stays, and between two made the
same way the older one stays.

### Control messages
| `t` | Fields | Meaning |
|---|---|---|
| `members` | `group_id`, `members` (entries), `removed` (id to ms) | Sent first on every session and on every change. Merge: add unknown entries whose id matches their keys; add unknown removals. A member that finds itself removed leaves the group. |
| `where` | `lan`, `pub` | 0.4.11, sent after `hello` on every link (network and Bluetooth) and again when this machine's addresses change: where members can reach it over TCP. `lan`: up to 8 `"ip:port"` on its local networks (IPv4, never `192.0.0.0/24`), then (December 2026) up to 4 IPv6 written `"[addr]:port"`, global and unique-local only (never link-local, which means nothing off one interface); receivers that predate IPv6 already drop any entry with more than one `:`, and the IPv4 entries come first so a receiver that keeps only the first 8 keeps them all; `pub`: `"ip:port"` forwarded on its router to its listening port, or null (section 8). A member with no network connection to the sender dials those addresses, the local IPv4 ones first, then the local IPv6 ones, then the public one, and again every 30 s; it keeps the last note it got, so it can dial them after the two have parted. |
| `hello` | `ctr`, `origin`, `port`, `os` | `os` is `mac`, `windows` or `linux` (0.4.3 and later). The newest copy this side has applied. The receiver raises its own copy counter to at least `ctr` (0.4.9: a member that just joined starts at 0, and before this its copies were dropped as old everywhere until it saw a newer copy). If the receiver holds a newer copy made less than 2 minutes ago (by its `ts`) it sends it, so a copy made while the link was down can still be pasted when it comes back; it also sends a copy with the same counter from a different origin, and the receiver keeps whichever was made later (see Order below). (0.4.21 used 10 s; earlier versions the keep time. The same copy is never sent twice on one connection.) `port` is the sender's TCP listening port: a member that accepted the connection records that address so it does not dial the same member again while this connection lives. |
| `start` | `id` (16 hex), `ctr`, `origin`, `kind`, `size`, `sha256`, `ts` (ms), and for text `chars`, `words`, `lines`, or for a picture `mime`, `width`, `height` | A copy begins. |
| `end` | `id` | All pieces sent. |
| `cancel` | `id` | Either side stops a transfer. |
| `ack` | `id`, `what`, `ctr` | The receiver finished (`applied`, `dropped as echo`, `dropped as old`, `dropped as repeat`). `ctr` (0.4.9) is the newest copy counter the receiver has applied; the sender raises its own counter to at least that, so its next copy is never dropped as old. |
| `again` | `id`, `ts` | 0.5.4 (section 9a). The member that made the newest copy copied the same thing again: a receiver that still holds that copy as its newest starts the copy's time afresh (`ts` becomes now). Nothing is sent or written. At most once in 5 s and 3 times in 2 minutes for one copy. Older versions ignore it. |
| `older` / `get` | see section 9b | December 2026: a copy older than 2 minutes is announced without its content, and sent only when the person asks. Every member raises its copy counter from the `ctr` in `older`. Older versions ignore both. |
| `seen` | `marks` (list of strings) | 0.5.4 (section 9a), sent after `hello`: keyed marks of the copies this member has seen in the last day, at most 150, and only of copies made since the receiver joined. A phone uses them when it finds something on its clipboard, to tell an earlier copy from a new one. Kept in memory only. Older versions ignore it. |
| `probe` / `probe_ack` | `n`, `pad`, `want` | Round trip (ping), and the Bluetooth speed estimate at connect. The receiver answers `probe_ack` with the same `n` and a `pad` of `want` bytes (at most 64 KB). Timing a large `pad` measures sending; timing a large `want` measures receiving. |
| `speed` | `id` (16 hex), `dir` ("up" or "down"), `size` (at most 16 MB), `piece` | Speed test. "up": the tester then sends `size` bytes as pieces (`C` payloads with this `id` as the transfer id), and the receiver answers each piece with `speed_got`. "down": the receiver sends `size` bytes as pieces of `piece` bytes and the tester counts them. Speed-test pieces are never treated as copies. |
| `speed_got` | `id`, `bytes` | Bytes of an "up" test received so far. |
| `speed_stop` | `id` | The tester gave up (stopped, or falling back to a smaller size): stop sending and forget the test. |
| `ble_role` | `central`, `secs` | For testing (0.4.7): which member connects over Bluetooth on this pair, a member id of either side, or `""` for automatic; `secs` 0 means until changed, at most 3600. Both sides apply it at once: the link in the wrong role is closed, the side that should connect dials without backoff, and the other side does not dial while it lasts. The speed window's "Test both roles" uses it for 180 s. |
| `trace` | `secs` (0 to 300) | Turn the receiver's Bluetooth trace on for `secs` seconds, or off with 0. A Bluetooth speed test turns it on at both ends for the length of the test. |

### Copy rules
- Only the member where the copy happened sends it, to every member it can reach. Receivers never forward (the
  `hello` catch-up above is the one exception, and the ordering rule makes it loop-free).
- Order is `(ctr, origin)`, except between two copies with the same `ctr` (made on two members while they were
  apart): the one with the later `ts` comes after, so a copy just made on one machine isn't replaced by an older
  one when the link comes back; equal `ts` falls back to `origin`. A new local copy takes `ctr = max(seen) + 1`, where seen includes the counters in `hello` and `ack`. A receiver applies a copy only if it is
  greater than the newest it has applied and `ts` is within the keep time; it writes the clipboard only after the
  whole copy arrived and the SHA-256 matches.
- Keep time: each member keeps the newest copy in memory for 2 minutes by default, as Apple's own clipboard sync
  does (0.4.11; settable to 5 or 15 minutes, stored as `keep_time` so every machine started again at 2) so that a member that wakes, unlocks or reconnects inside that time still
  gets it. Once written to a machine's clipboard a copy can be pasted any number of times; ClipBridge never
  clears the clipboard.
- After writing text with hash H to the clipboard, a member ignores a clipboard change with hash H for 1.5 s (its
  own write), and for the keep time when the platform marks the change as coming from another device (Apple, Windows
  cloud clipboard).
- A copy that is the same copy as the newest one a member has (section 9a) is taken as seen (it updates the
  order) but not written again (`dropped as repeat`). Since 0.5.4 this holds from any origin and for as long as
  that copy is still the member's newest (before: the same SHA-256, from a different origin, within 30 s).
- A new local copy cancels this member's older outgoing transfer.
- Writing to the clipboard never undoes a copy the user just made: an incoming copy is written only while no
  local clipboard change is still being read; if one is, the write waits, and is made only if that change turns
  out not to be a new copy (an echo, a password, or nothing readable). A machine also skips the write when the
  clipboard changed since it last looked.
- A frame that fails part-way through being sent ends the connection: the receiver could never find the next
  frame boundary, so continuing would jam the link silently. The connection is then made again.
- Bluetooth keepalive: a Bluetooth link that has been silent for 10 s is sent a `probe`. If 5 s after that probe
  actually went out nothing has arrived, the link only works one way: it is closed and made again. One silent for
  40 s is closed too (120 s while the probe is still waiting behind a long send). The log records the bytes it
  carried each way.
- A member that accepts a connection does not dial back the same member while that connection lives (the `port`
  in `hello`), so a pair of members keeps one connection per path instead of replacing it every few seconds.
- Kinds: `text` (UTF-8) and `image` with `mime` `image/png`, `image/jpeg`, `image/gif` or (0.5.4) `image/heic`, the
  bytes as copied. A HEIC photo is never converted: a member that can't open one puts it on its clipboard as a file
  (`Photo.heic`); a member older than 0.5.4 refuses it. A receiver
  refuses any other kind or format with `cancel`. A machine that copies a picture in another format (TIFF, HEIC,
  a Windows bitmap) converts it to PNG, or to JPEG if the PNG would pass the 128 MB network limit. When a copy holds
  both text and a picture, the text is sent.
- A picture can come back re-encoded through Apple's or Windows' own clipboard sync, so a member also ignores,
  for the keep time, a picture from another device with the same width and height as one it just wrote.
- Limits, the same for text and pictures: network 128 MB by default, and each user may raise what their machine
  sends to 256 MB, 512 MB or 1 GB (every member accepts up to 1 GB on the network); Bluetooth 4 MB.
- Path: by default the fastest connected path (network, then Bluetooth). A user may fix their
  machine to one path; members not reachable on it are then skipped.
- Speed test (a tester's choice, not part of syncing): a ping, then sending, then receiving. Network: 10 MB each
  way in 256 KB pieces; if after 2 s the 10 MB would take longer than 20 s, it stops and tests 1 MB instead.
  Bluetooth: 256 KB each way in 4 KB pieces, falling back to 64 KB past 60 s. It is not run when the Bluetooth
  link to that member was made 3 or more times in the last minute. The `probe`
  message still measures a Bluetooth link's speed, for the log and the time-left estimate.
- Piece sizes: 32 KB on the network, 2 KB on Bluetooth.

## 6. Pairing (types 0x21 to 0x27)

J is the joiner (initiator), V the member that opened the invitation.

```
J -> V   21 ‖ commit (32) ‖ proof (32)          commit = SHA-256(eJ ‖ nJ), proof = HMAC(invite_key, "CB1 pair" ‖ commit)
V -> J   22 ‖ eV (65) ‖ nV (16)                 only if the proof is right; five wrong proofs close the invitation
J -> V   23 ‖ eJ (65) ‖ nJ (16)                 V checks the commit
th = SHA-256("CB1 pairing" ‖ commit ‖ eV ‖ nV ‖ eJ ‖ nJ)
kJ ‖ kV = hkdf(dh(e, e'), salt = invite_key, info = th, 64)
J -> V   24 ‖ seal(kJ, 0, entry of J + {"sig": sign("CB1 pair J" ‖ th)})
V -> J   24 ‖ seal(kV, 0, entry of V + {"sig": sign("CB1 pair V" ‖ th)})
number = u32be(SHA-256("CB1 sas" ‖ th ‖ sign_pub_J ‖ sign_pub_V)[0..4]) mod 1,000,000     shown on both as 6 digits
V -> J   25 ‖ seal(kV, 1, {"group_id","secret","members","removed"})    after the owner presses Approve
         26                                                               declined
J -> V   27                                                               received
```

An invitation lasts 120 s and admits one machine. The commitment stops a machine in the middle from choosing its
key to make the numbers match.

## 6a. Pairing by holding a key (0.4.21; types 0x41 to 0x44; many machines at once since 0.5.3, types 0x45 to 0x49)

Both machines open their pairing screen. While it is open each sends a network beacon of type 3 every second whose
tag is `in a group with other machines (1 byte, 0 or 1) ‖ screen id (7 random bytes)`. A machine counts another as
ready for 5 s after its last type 3 beacon, unless both are in a group with others: those two can't pair.

On the screen the person presses the same key on both machines at the same moment, holds it a second or two, lets go of
both together, then compares a 6-digit number. Keys are named by position: PC scan codes (set 1), which Linux's evdev
numbers share for these keys; a Mac maps its virtual key codes to them (`MAC_KEYS` in hold.py). Only letters, digits,
punctuation and the space bar count (48 keys). A hold runs from the key going down to it going up. A second key spoils
it (up to 0.5.2 two keys paired without a number; 0.5.3 dropped that). Holds under 500 ms don't count.

**Any number of machines may be ready, for any number of groups.** Letting go starts a round of 2.5 s, in which each
machine finds out which of the ready machines pressed together with it. Towards each of them, if one machine is in a
group with others it is the inviter (V) and the other the joiner (J); if neither, the larger screen id is V (and makes a
group if they pair). J connects to every ready machine that is V to it (at most 32); a V whose own key isn't up yet
waits up to 1.5 s for it. Each side turns its hold into two candidate secrets:

```
step = ms div 300; near = step - 1 if ms mod 300 < 150 else step + 1
pw_k = "CB1 hold one|" ‖ hex2(key) ‖ "|" ‖ decimal(step or near)                (k = 0, 1)
```

Two holds less than 300 ms apart always share a candidate. The check is SPEKE in the RFC 3526 2048-bit MODP group:
`g(pw) = (int(SHA-512("CB1 speke" ‖ 00 ‖ pw) ‖ … ‖ SHA-512("CB1 speke" ‖ 04 ‖ pw)) mod p)² mod p`. A private exponent
is 32 random bytes with the low bit set; public values are 256 bytes big-endian and must lie in [2, p-2].

```
J -> V   45 ‖ J in a group (1) ‖ screen id of J (7) ‖ screen id of V (7) ‖ AJ0 ‖ AJ1         AJk = g(pwJk)^aJk
V -> J   46 ‖ AV0 ‖ AV1 ‖ tagV(0,0) ‖ tagV(0,1) ‖ tagV(1,0) ‖ tagV(1,1)
         44                                     not for this screen, or no key let go here at this moment
J -> V   47 ‖ i ‖ j ‖ tagJ(i,j) ‖ seal(kJ, 0, age)     for the first (i, j) whose tagV is right; otherwise 44
V -> J   48 ‖ seal(kV, 0, age)                  if the keys went down together; otherwise 44
T = everything in 45 after the type ‖ AV0 ‖ AV1;  Z(i,j) = AVj^aJi = AJi^aVj (equal only when pwJi = pwVj)
K(i,j) = SHA-256("CB1 hold" ‖ T ‖ i ‖ j ‖ Z(i,j));  tagX = first 16 bytes of HMAC(K, "CB1 hold " ‖ "V" or "J")
kJ ‖ kV = hkdf(K(i,j), salt = "", info = "CB1 hold together", 64)
invite_key = hkdf(K(i,j), salt = "", info = "CB1 hold invite", 32)
```

`age` is a u32 (big-endian): how many ms ago the sender's key went down, as it sends. The receiver takes it from its own
clock; the two keys must have gone down within **500 ms** of each other, and each side checks. No clocks are compared, and
nobody listening learns when or how long a key was held.

A machine that passes **fits**. When its round is over (or every ready machine has answered) each side tells each one
that fits whether it was the only one, and waits for the same:

```
both     49 ‖ seal(kJ or kV, 1, 01)             only you fit here        (02: more than one does)
```

Only when both say 01 does section 6 run on the same connection with that invite key. Both machines then show the number of
section 6 and ask their own person whether the two are the same. V sends 25 (or 26) only after its person answers; J reads
25 and answers 27 only after its own person says yes, and otherwise closes the connection. Each person has 120 s, and each
side waits at least 130 s for the other. If 27 doesn't come, V removes J from its members again. A no, or no answer, on
either side pairs nobody and closes both pairing screens. If more than one fits, nobody is paired and the person tries
another key.

Wrong attempts (44 after 46, a wrong tag, keys not down together) are counted against the machine that made them: after 5
from one screen id it is ignored, and after 20 in all the screen closes and offers a code. A press that nobody else made
counts for nothing. A screen with nothing pressed for 5 minutes closes.

Someone in the middle has to guess the key and the hold before either side answers. Ten number keys make that a small
hurdle (spec/PAIRING.md 1.8): the number is what proves the machine.

**Versions 0.4.23 to 0.5.2** know only this, and only with exactly one other machine ready:

```
J -> V   41 ‖ AJ0 ‖ AJ1
V -> J   42 ‖ AV0 ‖ AV1 ‖ tagV(0,0) ‖ tagV(0,1) ‖ tagV(1,0) ‖ tagV(1,1)
J -> V   43 ‖ i ‖ j ‖ tagJ(i,j)      or 44;     T = AJ0 ‖ AJ1 ‖ AV0 ‖ AV1, the rest as above
```

then section 6 with the number. They close a connection that starts with 45 without a word. A machine that sees that, with
only one machine ready, connects again and sends 41; one that receives 41 answers it only while one other machine is ready.

Over Bluetooth, while the pairing screen is open a machine advertises the service id
`prefix ‖ in a group with others (1 byte) ‖ screen id (7 bytes)`, prefix = first 8 bytes of SHA-256("CB1 hold ble"),
first among its ids, and scans for every advertisement so it sees the others' ids. Once the key is up both sides
switch to the pair id of the ready machine heard loudest, first 16 bytes of SHA-256("CB1 hold pair" ‖ lower screen id ‖ higher screen id), and treat it
like an invitation id (section 3): both advertise and scan for it, the joiner speaks first whichever end connected.

## 6b. Pairing with one machine ready (December 2026; types 0x4A to 0x4E)

The key press of section 6a picks the right machine out of several. When each of two machines sees exactly one
machine ready (section 6a's type 3 beacons), and that is the other, there is nothing to pick: the person presses
**Pair** on either one, both show a 6-digit number at once, and both people say whether the two are the same. Network
only: a machine seen by Bluetooth alone keeps the keys.

```
A -> B   4A ‖ A in a group (1) ‖ screen id of A (7) ‖ screen id of B (7)      Pair was pressed on A
B -> A   4B                                     B's pairing screen is open, it sees exactly one ready machine, that is
                                                A with the same "in a group" flag as in its beacon, the two can pair
                                                (section 6a), nothing is being tried on B, and the connection is a
                                                network one
         44                                     otherwise
```

J and V are as in section 6a (the one in a group with others is V; if neither, the larger screen id). J speaks next,
whichever end connected:

```
J -> V   4C ‖ commit (32)                       commit = SHA-256("CB1 one commit" ‖ eJ ‖ nJ ‖ sign_pub_J)
V -> J   4D ‖ eV (65) ‖ nV (16) ‖ sign_pub_V (65)
J -> V   4E ‖ eJ (65) ‖ nJ (16) ‖ sign_pub_J (65)                             V checks the commit
th = SHA-256("CB1 pairing one" ‖ screen id of J ‖ screen id of V ‖ commit ‖ eV ‖ nV ‖ sign_pub_V ‖ eJ ‖ nJ ‖ sign_pub_J)
kJ ‖ kV = hkdf(dh(e, e'), salt = 32 zero bytes, info = th, 64)
J -> V   24 ‖ seal(kJ, 0, entry of J + {"sig": sign("CB1 one J" ‖ th)})       its sign_pub must be the one in 4E
V -> J   24 ‖ seal(kV, 0, entry of V + {"sig": sign("CB1 one V" ‖ th)})       its sign_pub must be the one in 4D
number = u32be(SHA-256("CB1 sas" ‖ th ‖ sign_pub_J ‖ sign_pub_V)[0..4]) mod 1,000,000
```

then 25, 26 and 27 as in section 6a after its number: V sends 25 only after its own person says the numbers match, J
answers 27 only after its own person does, each has 120 s, and a no or no answer on either side pairs nobody and
closes both pairing screens. One difference: here 27 is `27 ‖ seal(kJ, 1, "")`, and V counts no other 27, so that
nobody on the path can say "received" for J or have V keep a J whose person said no.

**Why the exchange differs from section 6.** No key was pressed, so there is no invite key and anyone on the network
can take part: the number alone has to prove the machine. So everything the number is made from, the two signing keys
included, is fixed before J opens its commitment: V shows its key in 4D before it can know J's `nJ`, and J's key is
inside the commitment. A machine in the middle must therefore commit to everything towards each
side before it can work out either number, and the two numbers then match by chance: one in a million for each
attempt, and every attempt needs both people to press They Match.

Rules:
- A machine that sent 4A and then receives 4A from the same machine (Pair pressed on both at once): the call from the
  larger screen id goes ahead; the other machine abandons its own.
- If a second machine becomes ready on either side before the number is shown (checked when the call is answered and
  again at the moment the number would be shown), nothing is paired, no number is shown, and the page shows the keys
  of section 6a.
- A run that ends without both people confirming counts as a wrong attempt against that screen id, with section 6a's
  limits (5 from one screen id, 20 in all). If it ended before this machine showed a number (anyone on the network can
  call and hang up), the pairing screen stays open and Pair is off for that screen id from then on: the page shows the
  keys, and a 4A from it is answered 44. Only a number that was shown and not confirmed closes the screen.
- One try at a time: a machine decides and marks "busy" in one step, so two calls arriving together can't both run.
- The page must keep saying, with the number: "<name> must show this same number now. If it doesn't, press They
  Don't." A stranger could be the only machine seen; its number then appears on a machine the person isn't looking at.
- Versions without this section close a connection that starts with 4A without a word; the calling page then says to
  use the keys.

## 7. Sealed messages (type 0x31): no longer used

Up to 0.4.10 copies and member lists could go through the biz-cord relay as sealed messages. 0.4.11 removed the
relay; `crypto.seal` stays only for the test vectors.

## 8. Reachable from other networks

A machine asks its router to forward its TCP listening port (47866, or the one it got) to itself, so members on
other networks can connect to it directly. Only one machine of a pair needs this: the other dials out.

- UPnP IGD first: SSDP `M-SEARCH` to 239.255.255.250:1900 for the WANIPConnection or WANPPPConnection service,
  `GetExternalIPAddress`, then `AddPortMapping` for TCP, description `ClipBridge`, lease 3600 s (0 if the router
  only takes permanent leases), trying external ports 47866 to 47875 while the router answers 718 (taken).
  Then NAT-PMP (RFC 6886) on the default gateway, UDP 5351, with the same lease.
- Renewed every 30 minutes, looked at again when the setting changes, and removed when the app quits.
- If the router's public address is private (10/8, 172.16/12, 192.168/16) or in the provider's shared range
  (100.64/10), the forward cannot be reached from outside (a second router, or carrier-grade NAT): the menu says
  so and `pub` stays null.
- Member addresses travel only in the `where` note, sealed inside member sessions.
- The listening port refuses an address for 10 minutes once 5 connections from it in 10 minutes did not become a
  member session (pairing attempts excepted; they have their own limit of five wrong tries). The 10 minutes run from
  the fifth failure and the count starts again from none afterwards (December 21, 2026; before, the window slid
  with the oldest failure, so after the first block every later try got in). A refused connection is closed on
  arrival, with no handshake and no log line; the block is logged once, when it starts.
- A setting turns it off ("Reachable from other networks", on by default).

## 9. Copied files and folders (0.4.14, folders 0.4.15)

A small copy of files has `kind` `"files"`. Its data is one bundle:

| Bytes | Content |
|---|---|
| 4 | `CBF1` |
| 4 | manifest length, big-endian |
| n | manifest, JSON: `{"files":[{"name":"Project/src/a.c","size":12345,"mtime":1765560000000}],"dirs":["Project","Project/src"]}` (`mtime` in ms) |
| … | each file's bytes, in manifest order |

`name` is a path relative to the copy, with `/` between parts; `dirs` lists every folder (parents first), so empty
folders arrive too. The `start` message carries `count` (number of files) and the same number in `lines`.

A receiver makes every path part safe: `<>:"|?*` and control characters become `_`, trailing dots and spaces go,
an empty part, `.` or `..` becomes `_`, and Windows device names get a `_` in front. It refuses a manifest that
names the same place twice (ignoring case) or puts a file inside a file, and a bundle whose sizes don't add up.
Links are not followed or sent, and `.DS_Store` is left out.

Sent at once when the files total at most 8 MB (and at most 500 files); over Bluetooth at most 1 MB. Anything
bigger is offered instead (section 11).

Received files are kept in a cache folder (Mac `~/Library/Caches/ClipBridge/Received`, Windows
`%LOCALAPPDATA%\ClipBridge\Received`, Linux `~/.cache/clipbridge/received`, Android the app's own
`clipfiles/Received`) and put on the clipboard as files, so
they paste wherever the user pastes. They are deleted when the keep time runs out (and the clipboard emptied if it
still holds them), and at start.

`ble_role` with `"central": ""` and `"after_test": true` ends a Bluetooth speed test: the receiver also sets its own
testing role setting back to automatic.

## 9a. One copy goes round once (0.5.4)

Other systems sync clipboards too: Apple's Universal Clipboard between the devices of one Apple Account, Windows'
clipboard sync between PCs, Phone Link between a PC and a phone. They deliver the copy ClipBridge has just delivered
a second time, earlier or later, sometimes in other bytes, and they hand a copy ClipBridge wrote back to where it
came from. Before 0.5.4 a member told its own copy coming back only by its exact bytes and for 1.5 s, and that
made a loop: on December 28, 2026 one Mac sent one picture 924 times in 4 minutes 37 seconds, each time written
again by an iPhone whose clipboard Apple carried straight back to the Mac. These rules stop that, each of them
alone, so that a member which breaks one (an older version) can't start it again.

**The same copy.** Every copy has marks. Two copies with a mark in common are the same copy.

| Mark | What |
|---|---|
| `sha:<sha256>` | The exact bytes. Every kind |
| `txt:<sha256>` | `text` and `rich`: SHA-256 of the plain text as UTF-8, with CR LF and CR made LF and every LF at its two ends taken off. So the same words are the same copy with or without formatting, and whatever the line endings |
| `fls:<sha256>` | `files` and `offer`: SHA-256 of the lines `<name> TAB <size>` for every file and `<name> TAB /` for every folder, sorted by their UTF-8 bytes and joined with LF |

Looser marks count only where another system may have changed the bytes, that is for a clipboard change the
platform marks as coming from another device, for something a phone's app finds on its clipboard, and for 10 s
after ClipBridge wrote the copy on this member: a picture with the same width and height (and, where the member
can open pictures, the same small grey version: 16 by 16, one byte each, differing by less than 3 a byte on
average), and files with the same top-level names. A picture copied by hand on a computer is compared by its
bytes, so two screenshots of one window that differ by a word are two copies.

**Sending.**
1. A clipboard change that is the same copy as the group's newest one is not sent, for 2 minutes after that copy
   was last seen on this member's clipboard. Every sighting starts the 2 minutes again, so a loop can't outlast
   it. If the member made that copy itself, it sends `again` so the others start the copy's time afresh.
2. A change that is the same as a copy this member's newest one replaced in the last 1.5 s (10 s when the
   platform marks it as coming from another device) is that earlier copy, delivered late by another system: not
   sent.
3. A phone that sends what it finds on its clipboard without the person having pressed anything (the iPhone and
   Android apps when they are opened) takes it for the last thing copied, and sends it: the last copy wins, also
   when another member has a newer-looking copy for the phone (December 29, 2026). Rule 1 still holds, so the
   group's newest copy isn't sent again. Only when the platform marks the content as coming from another device
   does the phone also leave a copy whose mark is among those of the last 50 copies it knows, its own or told by
   `seen` (in 0.5.4 it left every such copy, so something copied again on purpose didn't go). The person can still
   send it with a button. An iPhone, which holds another member's copy back while its own clipboard has something
   new, keeps that copy on offer for 2 minutes after its own went; Android writes every copy as it arrives, so
   there what is on the clipboard is the last copy already.
4. Something a person sends with a button always goes.
5. A Mac that gets a new copy from Apple's clipboard passes it on to the group; when several Macs get it at once,
   the first in a fixed order (by member id, among the Macs linked now) sends at once and each other one waits
   0.3 s for every place before it, and doesn't send when the copy has arrived meanwhile.

**Receiving.**
1. The same copy again is not written again (the copy rules above), from any origin and without a time limit
   while it is still the member's newest and its clipboard hasn't changed since. A phone can't see its clipboard
   change, so there this counts for 2 minutes.
2. When a `start` announces the exact bytes of the member's newest copy, the member takes the new `id`, `ctr`
   and `origin`, and answers `ack` with `dropped as repeat` and `cancel` at once: the body isn't sent. A sender
   counts that member as having the copy.
3. A picture from another origin that arrives within 10 s of the member's newest picture, with the same pixel size
   and a small grey version that is alike, is that copy in other bytes (two Macs were handed one picture by Apple's
   clipboard and both sent it): `dropped as repeat`. Computers do this; a phone may.

**Not feeding the other system.**
- An iPhone or iPad writes a copy from the group for that device only (`UIPasteboard`'s local-only option).
- A Mac writes it for that Mac only (`NSPasteboard`'s current-host-only option) when the copy was made on an Apple
  device, since Apple's clipboard has it already, and when another Mac is the one that hands copies on. One Mac,
  the first in the fixed order among those linked, writes copies from the other systems normally, so that Apple's
  clipboard carries them to an iPhone whose ClipBridge isn't open. A setting turns this off.
- Windows marks its copies `CanUploadToCloudClipboard` = 0.
- Section 13 (one copy shared between Macs through Apple's clipboard) is no longer used by senders: every Mac
  gets each copy directly.
- A copy ClipBridge writes on an Apple device carries one more type, `com.macsboost.clipbridge.copy.<id>`. A Mac
  that finds a type of that form on a change it didn't make, with the id of a copy the group has, has nothing to
  do. (Whether Apple's clipboard carries the type along is not known yet; nothing depends on it.)

**The breaker**, for whatever the rules above miss.
- A member that makes more than 5 copies by itself in 3 s sends, for the next 30 s, at most one copy a second,
  the newest waiting one each time, and says so.
- A member that gets more than 5 copies from one origin in 2 s holds them for 1 s and writes only the last.

**Marks never leave memory.** They are never stored or logged. Where they go to other members (`seen`) or into
a log line (the `sha` field), they are keyed: the first 32 (in the log 12) hex digits of
HMAC-SHA-256(group secret, mark), so outside the group a mark can't be tested against guesses.

## 9b. An older copy, fetched by hand (December 2026, still version 1)

Everything that happens by itself keeps its 2 minutes: a copy older than that is never sent to a member that links,
and never written to a clipboard unasked. This section lets a person fetch such a copy on purpose. Members without
it ignore both messages (an unknown `t`), and nothing changes for them.

| Message | Direction | Meaning |
|---|---|---|
| `{"t":"older","id":…,"ctr":…,"origin":…,"kind":…,"size":…,"ts":…,"get":true}` and, when the copy has them, `chars`, `words`, `lines`, `mime`, `width`, `height`, `count` | the member that made the copy → a member | A copy exists here that was not sent to you. No content. |
| `{"t":"older","id":…,"gone":true}` | the same | That copy can no longer be fetched. |
| `{"t":"get","id":…}` | a member → the member that made the copy | The person here asked for it. |

**Telling.** After `hello`, where a member would have sent its newest copy had it been under 2 minutes old, it sends
`older` instead when all of these hold: it made the copy itself (`origin` is its own id); the copy is under an hour
old; it is still what this machine's clipboard holds (nothing else has been copied here since, shared or not); and
it was made after the receiver joined the group. `get` is `true` when the copy could go on this link (kind `text`,
`rich`, `image` or `files`, within the link's size limit) and `false` otherwise.

A member also sends `older` with `"get":false` to a linked member at the moment it makes a copy it does not send
there (too big for the link). The receiver cannot fetch it, but it learns the copy's number.

**Receiving `older`.** Raise the copy counter to at least `ctr`, as for `hello` (so the next copy made here is not
taken for an old one by the member that sent it). With `get` true, `origin` equal to the sender's id, and `ts` less
than an hour ago: remember it as that member's offer, replacing an earlier one. With `get` false, or `gone`, forget
that member's offer. Forget it too when the member's last session ends (it tells again when it links, if the copy
is still there). Nothing is written, and the clipboard and the paperclip do not change.

**Showing.** A screen may show the newest remembered offer, for example "Copied 6 min ago on Office PC · Get", while
that member is linked, the copy is under an hour old, and this machine has no copy of its own made after it.

**Get.** The member sends `get`. The holder answers with the copy as an ordinary transfer (`start`, pieces, `end`)
whose `start` also carries `"asked":true`, if the copy is still its newest, still on its clipboard, under an hour
old, and fits the link; otherwise with `older` … `gone`. It never sends an asked copy to a member that did not ask.

A receiver takes a `start` with `asked` only for an id it asked that member for (anything else is answered with
`cancel`). When the copy has arrived whole and its hash matches, it is written to the clipboard whatever its age and
whatever its place in the order: the person chose it. It becomes this machine's newest copy. The newest applied
`(ctr, origin)` is raised to the copy's if the copy comes after it and otherwise left as it is, so the order only
ever moves forward. The receiver answers `ack` with `applied`.

**Never.** A copy a password manager marked secret is never the newest copy, so it is never told. A member that
joined after the copy was made is told nothing. Offers of files sent when pasted (section 11) keep their own
15 minutes and are not told. "Keep copies for" keeps its meaning: it governs what is sent and written unasked.

## 10. Formatted text (0.4.15)

A text copy that also had formatting has `kind` `"rich"`. Its data is one bundle:

| Bytes | Content |
|---|---|
| 4 | `CBR1` |
| 4 | manifest length, big-endian |
| n | manifest, JSON: `{"parts":[{"type":"text/plain","size":9},{"type":"text/html","size":40},{"type":"text/rtf","size":60}]}` |
| … | each part's bytes, in order |

`text/plain` (UTF-8) is always first. `text/html` is the page or fragment as UTF-8, without the Windows clipboard
header; `text/rtf` is the RTF as copied. The `start` message carries the plain text's `chars`, `words`, `lines`,
and `tsha`, the SHA-256 of the plain text: a copy with the same `tsha` (or a `text` copy with that `sha256`) is the
same text, for recognising echoes and repeats.

Formatting is left out (the copy goes as `text`) when HTML and RTF together exceed 2 MB or the user has switched
it off. Over Bluetooth a bundle above 32 KB goes as its plain text: same `id`, `ctr` and `origin`, `kind` `"text"`,
`sha256` equal to `tsha`. `image/gif` is also an accepted picture type from 0.4.15.

## 11. Files sent when pasted (0.4.15; resumable from 0.4.16)

A bigger copy of files (over 8 MB or 500 files, up to 64 GB and 20,000 files) has `kind` `"offer"`. Its data is
only the manifest of section 9; `start` carries `count`, `lines` and `total` (bytes of all files). It is sent on
network sessions only. The receiver puts the files on its clipboard without their data (a pasteboard promise on the
Mac, Explorer's virtual files on Windows, links its own provider serves on Android; the Linux app fetches at once)
and fetches them when they are pasted.

An offer can be started for 15 minutes after the copy; while a fetch makes progress it stays available, and it
stays available for 15 minutes after the last progress. The machine that copied the files keeps its offers on disk,
so it still serves them after a restart.

A fetch is made of attempts. Each attempt, on the network session to the offer's `origin`:

| Message | Direction | Meaning |
|---|---|---|
| `{"t":"fetch","id":<copy id>,"fid":<16 hex>,"need":[[i,have,sha],…]}` | receiver → origin | send these files of the offer: file `i` (manifest order), of which the receiver already has the first `have` bytes, whose SHA-256 is `sha` (null when `have` is 0) |
| `{"t":"fstart","fid":…}` | origin → receiver | the attempt begins |
| `{"t":"ffile","fid":…,"i":…,"off":…}` then chunk frames (id: the 8 bytes of `fid`, up to 256 KB each) | origin → receiver | file `i` from byte `off` to its end |
| `{"t":"fdone","fid":…,"i":…,"sha256":…}` | origin → receiver | file `i` complete; the hash is of the whole file |
| `{"t":"fsame","fid":…,"i":…}` | origin → receiver | the receiver already has all of file `i` (its hash matched) |
| `{"t":"fskip","fid":…,"i":…,"note":…}` | origin → receiver | file `i` won't come: it changed since it was copied (size, date or the receiver's part no longer match) or can't be read |
| `{"t":"fend","fid":…}` | origin → receiver | every file asked for has been answered |
| `{"t":"fcancel","fid":…,"note":…}` | either | stopped: refused (`no longer available`, `only sent over the network`), cancelled, or given up |

The receiver checks each file's hash when it is complete; a mismatch starts that file again (once). An attempt that
ends early (connection lost, 30 s with nothing arriving) is followed by a new attempt with a new `fid` as soon as a
network session is back, asking only for what is still missing. The fetch gives up after 15 minutes without
progress. Without disk space for what remains, it pauses. Files received lately (and parts of files) are kept for
15 minutes and reused when the same files (same name, size and date) are offered again; the sender's check of the
part's hash decides.

Both machines keep the computer from idle sleep while a fetch runs.

## 12. Names the disk refuses (0.4.16)

Received names are kept exactly as sent (only `""`, `.`, `..` and NUL are replaced). Each file and folder is first
written under its exact name. When the disk refuses it (a character or name Windows can't hold, a name too long,
or a name it treats as the same as one already written, such as `Report.txt` and `report.txt`), that file, or that
folder with everything in it, goes into a .zip in the same place, holding the exact name and date. The zip is
named after the original with `<>:"/\|?*` and control characters as `_`, trailing dots and spaces removed, a `_`
before a Windows device name, shortened (whole characters, then `…`) past 240 bytes, then `.zip`, with ` (2)` and
so on when taken. The zip has no compression, UTF-8 names, and ZIP64 when needed.

On Windows the virtual-file list Explorer receives applies the same rule ahead of time: every path part must be a
name Windows can hold, unique (ignoring case) in its folder, and the path shorter than 260 characters.

## 13. Macs that share Apple's clipboard (0.4.16; not used by senders since 0.5.4, see section 9a)

Macs signed in to one Apple Account pass copies to each other through Universal Clipboard. ClipBridge learns which
Macs these are and sends such a set one copy between them.

* **Learning.** When a Mac's clipboard gets a copy marked as coming from another Apple device and it matches a copy
  ClipBridge recently brought (by hash, plain-text hash, picture size, or top-level file names), the Mac records
  that it shares Apple's clipboard with the Mac the copy came from (the Mac it was copied on, or the only other Mac
  in the group), with how long Apple took. Members tell each other with
  `{"t":"apple_pairs","pairs":{"<id>|<id>":{"seen","delay","misses","at"}}}`, on connecting and on every change.
  A pair counts while seen within the last hour and missed fewer than 2 times in a row.
* **Sending** text, formatted text, pictures and small files (not offers): for each set of linked Macs, the sender
  sends the copy to one (itself when it is in the set, else the one with the best connection) and to each other Mac
  `{"t":"expect","id","ctr","origin","kind","keys":[…],"via":<mid>}`.
* A Mac that gets an `expect` keeps its keys, so when Apple's clipboard brings the copy it is recognised (not sent on
  as a new copy), and answers `{"t":"expect_ok","id"}`.
* The sender waits, after the chosen Mac has the copy, about twice the learned delay (2 to 8 s). A Mac that hasn't
  answered gets the copy directly, and the pair's misses go up.

## 14. Extensions

ClipBridge stays a clipboard standard: nothing in this section changes how copies are made, sent or kept. An app
that hosts ClipBridge may have other features that want to say something small to the same machines, and rather
than open links of their own they may use the member sessions ClipBridge already holds.

```
{"t":"ext","ns":"<name>","b":{...}}
```

* `ns` names whose message it is: the host app's own name and the feature's, dotted (BoostBar's holiday lights use
  `boostbar.lights`). `b` is a JSON object, at most 1024 bytes as sent; larger bodies are not sent.
* It goes as an ordinary control message on one session per member (the network's when there is one, else
  Bluetooth), to one member or to every connected member. It is not relayed and not kept: a member that is not
  connected does not get it, and the feature works out for itself what to send when a member comes up (a host is
  told when a member's session is up and has said `hello`, and when the member's last session has gone).
* A member passes `ns` and `b` to its host and does nothing else with them. A host that doesn't know the name
  ignores the message. A message with no `ns`, or a `b` that is not an object, is dropped. Nothing a host does
  with it may close the session.
* Every member ignores a control message whose `t` it doesn't know, so members without this section are
  unaffected.
* What goes in `b` is the feature's own business and is not part of this standard.
