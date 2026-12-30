# ClipBridge pairing

Part of the [ClipBridge open standard](README.md). Normative wire details are in [PROTOCOL.md](../PROTOCOL.md)
sections 6 and 6a; this document explains both pairing methods, what an implementation must show the person, and
why each step is there. The key words MUST, MUST NOT, SHOULD and MAY are used as in RFC 2119.

ClipBridge has no accounts and no server. A *group* is a list of member keys (PROTOCOL.md section 2), and pairing is
how a new machine gets onto that list. There are two ways:

| Method | When | What the person does | What proves it's the right machine |
|---|---|---|---|
| **Key pairing** | The machines are side by side | Holds the same number key on both machines, lets go together, and checks that both show the same 6-digit number | The key and the hold time, checked by a password key exchange (SPEKE), find the machine; the number, confirmed on both, proves it |
| **Code pairing** | The machines are apart (another room, another network) | Shows an 8-character code on one machine and types it on the other | The code finds the machine; a 6-digit number shown on both proves the key exchange |

Both end the same way: the new machine receives the group (id, secret, members) and every member learns of it.

---

## 1. Key pairing

### 1.1 What the person does

1. Open **Pair** on both machines (BoostBar; the standalone ClipBridge apps for Mac and Windows call it **Add a Machine**). (On a Mac this first asks for Touch ID or the login password.)
2. Each screen says **"1 other machine is ready"** once it sees the other. More may be ready, for other groups; that
   doesn't matter.
3. Press the same number key (say **5**) on **both** machines **at the same moment**, one finger on each. Hold it for a
   second or two, then let go of both together. On a computer use the top row of numbers. A phone shows the ten number
   keys on its screen. Between two computers any of the 48 keys in 1.3 works, letters too.
4. Both screens show the other machine's name and a **6-digit number**. If they are the same, press **They match** on
   **both** machines.
5. Both screens say **"Paired with <name>"** and close.

**With only one machine ready (December 2026).** When each of the two screens sees exactly one other machine, and
they are on the same network, step 3 is one press: **Pair**, on either machine. Both go straight to step 4. The key
press only ever served to pick the right machine out of several, and here there is one. If a second machine becomes
ready, or the other machine is an older version, the page says to use the number keys. How it works: PROTOCOL.md
section 6b. The number is then the only check, so read it on both screens: a stranger could be the one machine seen,
and its number would not appear on your other machine.

| What went wrong | What the screen says |
|---|---|
| Nobody else pressed at that moment | "The other machine didn't press at the same time. Press both together." |
| Another key, hold or moment | "Didn't match. Press the same key on both at the same moment, and let go together." |
| More than one machine fits | "Someone nearby pressed the same key. Try another number." |
| Two keys | "Use one key: the same one on both machines." |

The person can try again after each. If either person presses **They don't**, or doesn't answer within 120 seconds, nobody
is paired and both screens close.

### 1.2 Requirements on the pairing screen

An implementation MUST:

- Read keys **only while its own pairing screen is open and in front**. It MUST NOT install a global keyboard hook
  for this. (This is also why it needs no keyboard permission on macOS or Windows.)
- Announce itself only while the screen is open: a type 3 network beacon every second, and the Bluetooth presence
  id (PROTOCOL.md 6a). Closing the screen stops both.
- Count another machine as **ready** for 5 seconds after its last beacon or advertisement, counting a machine seen
  over both the network and Bluetooth once (by its screen id).
- Work with **any number** of ready machines. Leave out those that can't pair with this one (both in a group with others).
  A press considers only machines that let a key go at the same moment, and pairs only if **exactly one fits on both
  sides**: same key, about the same hold, and both keys down within **500 ms** of each other. With more than one it MUST
  pair nobody and show no number. This stops a stranger from sitting on a pairing screen waiting for someone else's
  attempt, and one who copies the person's press.
- Count wrong attempts **against the machine that made them**: after 5 it is ignored, and after 20 in all the screen
  closes and offers a code. A press that nobody else made MUST NOT count.
- Close a screen with nothing pressed for 5 minutes.
- Never reveal which part of a miss was wrong (keys or timing); it cannot know, and it must not try to find out.
- After a match, show the 6-digit number and the other machine's name on **both** machines and ask **each**
  machine's person whether the numbers match. The inviter MUST NOT send the group, and the joiner MUST NOT accept it,
  before its own person has said yes. An answer that doesn't come within **120 seconds**, a closed screen or a lost
  connection is a no.
- After a no on either machine, pair nobody and close the screen (no further tries). The inviter MUST take the joiner
  back out of its member list if the joiner's `0x27` never comes.
- Keep a key that is still held from pressing the yes button (the reference apps give the buttons no keyboard focus).
- Say with the number that the other machine must show it **now**, and SHOULD keep the yes button off for 2 seconds, so it
  isn't pressed by habit. SHOULD say whose group is being joined.
- Refuse a hold of two keys (up to 0.5.2 it paired without a number).
- Show what is in range. The reference apps draw a radar: machines on a pairing screen or showing a code in amber,
  machines already in the group very dim, distance from the last ping or the Bluetooth signal strength.
- Suggest **number keys** (top row) in its instructions, since a phone offers only those.
- Offer code pairing on the same screen ("Show a code", "Type a code") for machines that are not side by side.

### 1.3 Which keys count

Keys are identified by **physical position**, so a Mac keyboard and a PC keyboard agree, and so do QWERTY, AZERTY
and other layouts: the person presses the keys in the same places, whatever is printed on them.

Only these 48 keys count: letters, digits, punctuation and the space bar. Shift, Control, Option/Alt, Command,
Windows, function keys, arrows and the numeric keypad MUST NOT count; they trigger system shortcuts. The canonical
number of a key is its **PC scan code, set 1**. Linux evdev numbers are the same for these keys (an X11 or GTK
hardware keycode is the evdev number + 8). A Mac maps its virtual key code (`kVK_ANSI_*`) with the last column.

Printed labels are the US layout.

| Key (US) | Scan code (set 1) | Linux evdev | X11 keycode | Mac virtual key |
|---|---|---|---|---|
| `1` | `0x02` | 2 | 10 | `0x12` |
| `2` | `0x03` | 3 | 11 | `0x13` |
| `3` | `0x04` | 4 | 12 | `0x14` |
| `4` | `0x05` | 5 | 13 | `0x15` |
| `5` | `0x06` | 6 | 14 | `0x17` |
| `6` | `0x07` | 7 | 15 | `0x16` |
| `7` | `0x08` | 8 | 16 | `0x1A` |
| `8` | `0x09` | 9 | 17 | `0x1C` |
| `9` | `0x0A` | 10 | 18 | `0x19` |
| `0` | `0x0B` | 11 | 19 | `0x1D` |
| `-` | `0x0C` | 12 | 20 | `0x1B` |
| `=` | `0x0D` | 13 | 21 | `0x18` |
| `Q` | `0x10` | 16 | 24 | `0x0C` |
| `W` | `0x11` | 17 | 25 | `0x0D` |
| `E` | `0x12` | 18 | 26 | `0x0E` |
| `R` | `0x13` | 19 | 27 | `0x0F` |
| `T` | `0x14` | 20 | 28 | `0x11` |
| `Y` | `0x15` | 21 | 29 | `0x10` |
| `U` | `0x16` | 22 | 30 | `0x20` |
| `I` | `0x17` | 23 | 31 | `0x22` |
| `O` | `0x18` | 24 | 32 | `0x1F` |
| `P` | `0x19` | 25 | 33 | `0x23` |
| `[` | `0x1A` | 26 | 34 | `0x21` |
| `]` | `0x1B` | 27 | 35 | `0x1E` |
| `A` | `0x1E` | 30 | 38 | `0x00` |
| `S` | `0x1F` | 31 | 39 | `0x01` |
| `D` | `0x20` | 32 | 40 | `0x02` |
| `F` | `0x21` | 33 | 41 | `0x03` |
| `G` | `0x22` | 34 | 42 | `0x05` |
| `H` | `0x23` | 35 | 43 | `0x04` |
| `J` | `0x24` | 36 | 44 | `0x26` |
| `K` | `0x25` | 37 | 45 | `0x28` |
| `L` | `0x26` | 38 | 46 | `0x25` |
| `;` | `0x27` | 39 | 47 | `0x29` |
| `'` | `0x28` | 40 | 48 | `0x27` |
| `` ` `` | `0x29` | 41 | 49 | `0x32` |
| `\` | `0x2B` | 43 | 51 | `0x2A` |
| `Z` | `0x2C` | 44 | 52 | `0x06` |
| `X` | `0x2D` | 45 | 53 | `0x07` |
| `C` | `0x2E` | 46 | 54 | `0x08` |
| `V` | `0x2F` | 47 | 55 | `0x09` |
| `B` | `0x30` | 48 | 56 | `0x0B` |
| `N` | `0x31` | 49 | 57 | `0x2D` |
| `M` | `0x32` | 50 | 58 | `0x2E` |
| `,` | `0x33` | 51 | 59 | `0x2B` |
| `.` | `0x34` | 52 | 60 | `0x2F` |
| `/` | `0x35` | 53 | 61 | `0x2C` |
| `Space` | `0x39` | 57 | 65 | `0x31` |

On Windows the scan code is bits 16 to 23 of a key message's `lParam`; a key with the extended bit (bit 24) set is
never one of these keys. Any key outside the table MUST still be tracked (it spoils the hold, below) but never counts.

### 1.4 Measuring the hold

The hold runs from the moment the key goes down to the moment it goes up. A second key going down meanwhile spoils it.

- Auto-repeat key-down events are ignored.
- A spoiled hold counts for nothing, and neither does anything else until every key is up again.
- Each press gives at most one hold: after it, nothing counts until every key is up again.
- Holds under 500 ms don't count.
- Timestamps SHOULD come from a monotonic clock (the event's own timestamp where the platform gives one).

Reference: `Tracker` in `linux/clipbridge/hold.py`, `Hold.Tracker` in the Swift and C# cores.

### 1.5 Who joins whom

From the ready machine's beacon each side knows whether the other is already in a group with other machines, and
its random 7-byte screen id.

| This machine | Other machine | Result |
|---|---|---|
| In a group with others | Not | This machine invites (V); the other joins (J) |
| Not | In a group with others | The other invites; this machine joins |
| In a group with others | In a group with others | Refused: "Both machines are already in a group with other machines" |
| Not | Not | The larger screen id invites (and makes a new group) |

### 1.6 The secret and the check

Each side turns its key `a` (its scan code) and its hold time `ms` into two candidate secrets:

```
step = ms div 300
near = step - 1 if (ms mod 300) < 150 else step + 1

pw_0 = "CB1 hold one|" + hex2(a) + "|" + decimal(step)
pw_1 = "CB1 hold one|" + hex2(a) + "|" + decimal(near)
```

`hex2` is two lower-case hex digits. Two holds less than 300 ms apart always share a candidate, and may match up to
600 ms apart.

The candidates are checked with **SPEKE** in the RFC 3526 2048-bit MODP group (a safe prime `p`):

```
g(pw) = ( int( SHA-512("CB1 speke" || 00 || pw) || SHA-512("CB1 speke" || 01 || pw) || ... || 04 ) mod p )^2 mod p
private exponent: 32 random bytes with the lowest bit set
public value A = g(pw)^a mod p, 256 bytes big-endian; a received value MUST lie in [2, p-2]
```

Messages (on a TCP or Bluetooth pipe, PROTOCOL.md section 4), between J and each ready machine that is V to it:

```
J -> V   45 || J in a group || screen id of J || screen id of V || AJ0 || AJ1
V -> J   46 || AV0 || AV1 || tagV(0,0) || tagV(0,1) || tagV(1,0) || tagV(1,1)        or 44: not now
J -> V   47 || i || j || tagJ(i,j) || seal(kJ, 0, age)                               or 44: a wrong attempt
V -> J   48 || seal(kV, 0, age)                                                      or 44: not together
both     49 || seal(kJ or kV, 1, 01 or 02)      01: only you fit here; 02: more than one does

T       = everything in 45 after its type || AV0 || AV1
Z(i,j)  = AVj ^ aJi = AJi ^ aVj          (the same on both sides only when pwJi = pwVj)
K(i,j)  = SHA-256("CB1 hold" || T || i || j || Z(i,j))
tagV    = first 16 bytes of HMAC-SHA-256(K, "CB1 hold V")
tagJ    = first 16 bytes of HMAC-SHA-256(K, "CB1 hold J")
kJ, kV  = HKDF-SHA-256(ikm = K(i,j), salt = "", info = "CB1 hold together", 64 bytes), split in two
invite_key = HKDF-SHA-256(ikm = K(i,j), salt = "", info = "CB1 hold invite", 32 bytes)
age     = ms since the sender's key went down, u32 big-endian
```

V MUST compare tags in constant time and MUST check that `i` and `j` are 0 or 1. `age` stands in for clocks, which needn't
agree: the receiver subtracts it from its own and compares with its own key. It goes sealed, so nobody listening learns when
a key was pressed or for how long.

When both have said 01, the ordinary pairing of section 2 below runs **on the same connection** with that `invite_key`, and
both machines show its 6-digit number. V sends the group (`0x25`) only after its own person says the numbers match. J opens
it and answers `0x27` only after its own person has said so too; otherwise J closes the connection. Because each side may
wait for a person, each waits at least 130 s for the other (V for `0x27`, J for `0x25`).

Versions 0.4.23 to 0.5.2 know only `0x41` to `0x43` with exactly one other machine ready, and no check of the moment; how to
pair with them is in PROTOCOL.md 6a.

Why both sides ask: with only V asking, a machine that guessed J's key could answer in V's place and bring J into the
wrong group without J's person ever being asked.

### 1.7 Finding each other

- **Network.** While its screen is open a machine sends, every second, the 19-byte beacon of PROTOCOL.md section 3
  with type `3` and tag `in a group with others (1 byte) || screen id (7 bytes)`. J connects by TCP to V's address
  and port from that beacon.
- **Bluetooth.** While its screen is open a machine advertises the service id
  `first 8 bytes of SHA-256("CB1 hold ble") || in a group with others || screen id` (first among its ids, so it fits
  the advertisement) and scans every advertisement to see the others. After the keys go up both switch to the pair
  id, the first 16 bytes of `SHA-256("CB1 hold pair" || lower screen id || higher screen id)`, and treat it like an
  invitation id: both advertise and scan for it, and the joiner speaks first whichever end connected.
- J tries the network and Bluetooth at once and keeps the first connection. A round lasts 2.5 s after the key goes up, or
  13 s when the machine heard loudest was seen only over Bluetooth. V keeps a caller waiting up to 1.5 s for its own key to
  go up, since the other finger may leave its key a moment earlier.
- Bluetooth carries one pair at a time: the ready machine with the strongest signal.

### 1.8 Why it is safe enough

- **Nothing secret travels.** The keys and the hold time never leave either machine. SPEKE lets the two sides learn
  only whether their secrets matched; a recording of the exchange cannot be tested offline.
- **An attacker gets one guess per press, and then has to beat the number.** A machine in the middle must commit to a
  guess of the key and the hold before either side answers. One key is easy to guess, so on its own it would not be
  enough; it finds the right machine. What proves it is the 6-digit number: the joiner commits to its key before
  either side can steer the number, so the numbers agree by luck once in a million.
- **The odds of guessing**, for an attacker who knows that people hold for about 1 to 2.5 seconds: 1 in 11 for one of
  the ten number keys, 1 in 54 for one of the 48. That is why the number is always shown, on both machines, and never
  answered for the person. It protects only people who look at it.
- **A stranger who fits alone** (the person's other machine missed) makes the number appear on only one of the person's two
  machines. A stranger who copies the press makes two fit, so nobody pairs.
- **Many pairs at once** find their own. Simulated with ten number keys, how often a stranger's press fits as well, so that
  the person has to try again:

  | Other pairs about | Each in its own time | All told "now" |
  |---|---|---|
  | 5 | 0.5% | 12% |
  | 15 | 1.1% | 31% |

- **Limits.** This method is for machines side by side, where the person can see both screens. For anything else use
  code pairing.

### 1.9 Test vectors

`vectors/v1.json` key `hold` holds a complete worked example of the arithmetic, from before 0.5.3 and so with a two-key
secret, which is only a string here: keys `0x24` and `0x21` (J and F) held 2140 ms give
`pw0 = "CB1 hold 1|21+24|7"` and `pw1 = "CB1 hold 1|21+24|6"`, then the generator, both public values from fixed
private exponents, the shared value, `K`, both tags, the invite key, the Mac key mapping for F and J, a presence id
and a pair id. Key `hold_one` holds the one-key secret: key `0x06` (the `5` key) held 2140 ms gives
`pw0 = "CB1 hold one|06|7"` and `pw1 = "CB1 hold one|06|6"`, and the generator. Every implementation MUST reproduce
them.

---

## 2. Code pairing

### 2.1 What the person does

1. On a machine already in the group (or the first machine), choose **Show a code**. It shows an 8-character code,
   such as `K7QM 4TZP`, good for 2 minutes and one machine.
2. On the new machine choose **Type a code** and type it (case, spaces and dashes don't matter).
3. Both machines show the **same 6-digit number**. The person checks they match and presses **Approve** on the
   machine that showed the code.

### 2.2 How it works

- The code uses the 30 characters `ABCDEFGHJKMNPQRSTVWXYZ23456789`; `invite_key = HKDF(code, "CB1 invite", "", 32)`.
- The inviting machine announces an *invite tag* derived from the key, on the network (beacon type 2) and as a
  Bluetooth service id; the joiner looks for exactly that tag, so it finds one machine among hundreds and strangers
  never see a group.
- Messages `0x21` to `0x27` (PROTOCOL.md section 6): J first sends a commitment to its key and a proof that it knows
  the code; V answers only to a right proof, and five wrong proofs close the invitation. Then both exchange signed
  member entries and compute the 6-digit number from the transcript. The commitment stops a machine in the middle
  from choosing its key to make the numbers match.
- On approval V sends the group (`0x25`); J confirms (`0x27`).

An implementation MUST show the number on both machines and MUST NOT admit a machine without the person's approval
when pairing by code.

---

## 3. After pairing

The new member's entry spreads to every member in `members` messages (PROTOCOL.md section 5). Any member can remove
another; removal is signed in the member list and wins over addition. A removed member is refused by everyone.
