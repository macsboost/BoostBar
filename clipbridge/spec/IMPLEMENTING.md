# Implementing ClipBridge

Part of the [ClipBridge open standard](README.md). This is the order that works, written for a person or a coding
agent starting from nothing. The normative details are in [PROTOCOL.md](../PROTOCOL.md); the reference code is the
Python core in `clipbridge/linux/clipbridge/`, which is short and readable.

## 0. Before you start

- Read PROTOCOL.md sections 1 to 6 and [PAIRING.md](PAIRING.md).
- Load [`vectors/v1.json`](../vectors/v1.json). Write a self-test that checks every entry from the start, and run it
  on every build. Nothing else matters until it passes: an implementation that is off by one byte cannot talk to
  anyone.

## 1. Primitives (PROTOCOL.md section 1)

P-256 keys (65-byte uncompressed), `dh` = SHA-256 of the shared X coordinate, HKDF-SHA-256, AES-256-GCM with an
8-byte big-endian counter nonce, ECDSA P-256 signatures as raw `r || s`. Vectors: `keys`, `hkdf`, `dh`, `aead`,
`sign`.

Pitfalls: DER-encoded signatures (convert to raw 64 bytes); a platform `dh` that returns the raw X coordinate (hash
it); GCM nonces in little-endian (they are big-endian).

## 2. Identity and the group (section 2)

Make the signing and agreement keys once, keep them in the platform's key store, derive `member_id`. A group is an
id, a 32-byte secret, members and removals. Vectors: `member_id`.

## 3. Finding members (section 3)

The 19-byte UDP beacon on port 47866 to `239.255.77.66` and broadcast, every 2 s; group tags from 300-second windows,
accepting the window before and after. Vectors: `tags`. Listen for TCP on 47866, or any free port.

Then IPv6 (section 3, IPv6), which IPv6-only networks such as phone hotspots need: listen for TCP on both families
(dual-stack where possible), send the same beacon to `ff02::7766` out of each interface with a link-local address,
answer every beacon you hear with your own sent straight back to its sender (at most once in 2 s per address), and
dial the address a beacon came from with its scope (`fe80::1%en0`). Test it with two instances over `::1`.

Bonjour/DNS-SD uses the IANA-registered UDP service name `clipbridge` as `_clipbridge._udp.local.` (section 3, Bonjour).
Registrations publish the UDP discovery endpoint, not the TCP transfer endpoint; use the normal beacon and member
session rules. IANA assigned the name, not port 47866; no TXT keys are defined.

Pitfalls: a link-local address without its interface can't be dialed; a dual-stack socket reports IPv4 peers as
`::ffff:a.b.c.d` (convert them, or the same member looks like two addresses); `192.0.0.0/24` is a 464XLAT stand-in,
never dial or advertise it; an IPv6 entry in `where` is `[addr]:port`, so split on the last `:`.

## 4. Sessions (sections 4 and 5)

Length-prefixed frames; the 01/02/03 handshake; then `10 || seal(...)` with a counter per direction. Vectors:
`session`. Then the control messages: `members`, `where`, `hello`, `start`/pieces/`end`, `ack`, `cancel`, `probe`.

Pitfalls: when two members dial each other at once, keep the connection started by the smaller id; a frame that
fails part-way MUST end the connection.

## 5. Copies (section 5, Copy rules)

Watch the clipboard; on a new local copy take `ctr = max(seen) + 1`, send `start`, pieces of 32 KB (2 KB on
Bluetooth), `end`. On receipt check order `(ctr, ts, origin)`, the keep time and the SHA-256, then write. Ignore your
own write for 1.5 s. Never overwrite a copy the user just made.

Keep one fact for your screens, and send nothing for it: where the last copy made here did not get to. A member
counts when this machine did not send to it (too big for the link, or over the limit), when the transfer broke, or
when its link went in the 2 minutes before the copy. The last two often come right by themselves, so count them only
after 5 seconds, and stop when the copy arrives. A member unlinked for longer does not count. Keep the same for a copy
that was coming here and broke off. Forget both at the next copy, when the person has looked, and after 2 minutes.
The four cores here call it `not_delivered` / `notDelivered`.

Optional, section 9b: a copy older than 2 minutes can be fetched by hand. Send `older` (facts, no content) where you
would have caught a member up had the copy been newer; show "Copied 6 min ago on Office PC · Get"; on Get send `get`
and write the copy that comes back with `asked`. Always raise your copy counter from an `older` you receive, even if
you show nothing.

## 6. Code pairing (section 6)

Invite codes, invite tags, the 0x21 to 0x27 exchange and the 6-digit number. Vectors: `invite`, `pairing`.

At this point the implementation is **Core**: it can join a group made by any reference app and sync text and
pictures with it. Test it against the Linux reference (`cd clipbridge/linux && python3 -m clipbridge`) or
BoostBar.

## 7. Key pairing (section 6a, PAIRING.md section 1)

The key table, the hold tracker, the candidate secrets, SPEKE in the 2048-bit MODP group, messages 0x45 to 0x49 with every
ready machine at once (and 0x41 to 0x44 with an older one), then section 6 with the derived key. After a match, ask the
person on **both** machines whether the 6-digit numbers are the same, and pair only on two yeses. Vectors: `hold`,
`hold_one`. Platforms without a big-integer library need modular exponentiation
on 2048-bit numbers; the Swift core (`Hold.swift`, class `Mod`) is a compact Montgomery implementation to follow.

## 8. Files, formatted text and offers (sections 9 to 12)

The `CBF1` and `CBR1` bundles, the `offer` kind and the resumable `fetch` exchange. Use the platform's lazy
clipboard (NSPasteboard promises, Windows virtual files) so big files move only when pasted.

## 9. Bluetooth (section 3, Bluetooth)

One GATT service per id with two characteristics; the 1-byte piece numbers; the knock; who connects to whom; the
keepalive. Test each platform pair by hand; it is the part most affected by operating-system quirks.

## Conformance checklist

- [ ] Self-test reproduces every entry in `vectors/v1.json`
- [ ] Joins a group made by a reference app with a code, and is joined by one
- [ ] Text and a picture each way, applied exactly once on every member
- [ ] Two copies made on two machines within a second end the same on all members
- [ ] A copy made while the link was down arrives when it comes back (within 2 minutes)
- [ ] A non-member is refused before any copy moves; a removed member is refused by everyone
- [ ] (Paired by hand) Pairs with a reference app with one key and the number; a no on either machine lets nobody in; a
      third machine left on its pairing screen changes nothing; when it presses the same key along, nobody pairs; the same
      key pressed a second apart misses
- [ ] (Files) A folder with an empty subfolder, a file named `Report.txt` next to `report.txt` on Windows, and a
      20 GB file pasted after a dropped link
- [ ] (Bluetooth) Text both ways with the network off
- [ ] (IPv6) Pairs and syncs with a reference app on a network with no IPv4 (or two instances over `::1` with IPv4
      off); an older app on the same network still links over IPv4

## Using a coding agent

The whole standard fits in [`llms-full.txt`](../llms-full.txt). A good start for an agent:

> Implement the ClipBridge protocol (llms-full.txt) in <language> for <platform>, Core level first. Write a
> self-test that reproduces every entry of vectors/v1.json before anything else, and check it after every step. Use
> the Python core in clipbridge/linux/clipbridge as the reference when the text is unclear.

Commercial use of what you build needs a licence; see [NOTICE.md](../NOTICE.md).
