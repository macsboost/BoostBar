# ClipBridge: an open standard for one clipboard across every computer

**Copy on one machine, paste on another:** Mac, Windows and Linux in any mix, with no account and no server.
Text, formatted text, pictures, files and whole folders travel straight between your own machines, over the local
network or Bluetooth, encrypted end to end. Big files wait on the machine they were copied on until you paste them
somewhere else. A new machine joins by holding the same key on both keyboards and checking a number.

ClipBridge is published as an open specification with four working, interoperable implementations (Swift, C#, Kotlin
and Python) and a shared set of test vectors, so anyone can read it, check it and build on it.

| | |
|---|---|
| Specification version | 1 (wire format stable since implementation 0.4.11) |
| Implementations | macOS (Swift), Windows (C#, .NET Framework 4.8), Linux (Python, the reference), Android (Kotlin) |
| Shipping in | [BoostBar](../../README.md#clipbridge-) for Mac, Windows, Linux and Android, and by itself |
| Steward | macsboost incorporated, <https://macsboost.com> |
| IANA service name | [`clipbridge` (UDP)](https://www.iana.org/assignments/service-names-port-numbers?search=clipbridge), registered to MACSBOOST January 1, 2027; DNS-SD `_clipbridge._udp.local.`; no port assigned |
| Licence | Free for noncommercial use; commercial licences from macsboost incorporated ([NOTICE.md](../NOTICE.md)) |

## Why another clipboard standard

Every platform syncs its own clipboard with itself: Apple's Universal Clipboard between Apple devices, Windows
cloud clipboard between Windows PCs through a Microsoft account. Nothing open connects them, and nothing works
without an account, without the internet, or for a 50 GB folder. ClipBridge fills that gap:

- **Any mix of machines.** A group is a list of member keys; Macs, PCs and Linux machines are equal peers, in any
  number. iPhones and iPads join through any Mac on the same Apple Account, through Apple's own sync.
- **No server, no account.** Machines find each other with beacons that mean nothing outside the group, and talk
  directly over TCP or Bluetooth LE. Nothing is stored anywhere.
- **Native paste of anything.** Small copies arrive at once. Large files are *offered*: they appear on the other
  clipboard as a file promise (Mac) or virtual files (Windows) and travel only when pasted, resuming after a dropped
  link, up to 64 GB and 20,000 files.
- **Pairing a person can do in a few seconds.** [Key pairing](PAIRING.md): hold the same key on both keyboards, let go
  together, and check that both show the same number. Or show a code on one and type it on the other.
- **Checkable.** Every implementation must reproduce [`vectors/v1.json`](../vectors/v1.json) byte for byte.

## The documents

| Document | What it is |
|---|---|
| [PROTOCOL.md](../PROTOCOL.md) | The normative wire protocol: primitives, discovery, sessions, copies, pairing, files, offers |
| [PAIRING.md](PAIRING.md) | Both pairing methods, including key pairing, with the requirements on the pairing screen |
| [IMPLEMENTING.md](IMPLEMENTING.md) | How to build a conforming implementation, in order, with the conformance checklist |
| [vectors/v1.json](../vectors/v1.json) | Test vectors every implementation must reproduce |
| [llms-full.txt](../llms-full.txt) | All of the above in one plain-text file, for language models and offline reading |
| [NOTICE.md](../NOTICE.md) | Licence terms, commercial licensing and the ClipBridge name |

## Conformance levels

An implementation states which levels it meets. Each level includes the ones above it.

| Level | Must implement |
|---|---|
| **Core** | Primitives, identity and group (sections 1, 2), network discovery and member sessions (3, 4, 5), `text` and `image` copies, code pairing (6), the test vectors |
| **Paired by hand** | Core, plus key pairing with one key and the number (6a) |
| **Files** | Core, plus files and folders (9), formatted text (10), offers sent when pasted (11) and names the disk refuses (12) |
| **Bluetooth** | Core, plus the Bluetooth transport (3), including key pairing over Bluetooth if it claims that level |
| **Full** | All of the above, plus reachable from other networks (8) and Macs that share Apple's clipboard (13, Mac only) |

The three reference implementations are **Full**.

## Using the name

"ClipBridge" and "ClipBridge Compatible" identify implementations that interoperate. Noncommercial projects that
pass the test vectors may describe themselves as "compatible with ClipBridge". Commercial products need a licence to
use the name; see [NOTICE.md](../NOTICE.md).

## Contact

Licensing, questions and conformance claims: <https://macsboost.com>. Issues and proposed changes: GitHub issues on
macsboost/BoostBar with the label `clipbridge`.
