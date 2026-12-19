# Notices

Required Notice: Copyright 2026 Mac McAlpine and macsboost incorporated (https://macsboost.com)

Everything in this `clipbridge/` folder is licensed under the PolyForm Noncommercial License 1.0.0. That covers the
specification ([`PROTOCOL.md`](PROTOCOL.md) and [`spec/`](spec/README.md)), the test vectors ([`vectors/`](vectors/)),
the [`llms-full.txt`](llms-full.txt) digest and the Mac, Windows and Linux implementations. The full terms are in
[LICENSE.md](LICENSE.md) and at <https://polyformproject.org/licenses/noncommercial/1.0.0>.

## What that means in short

**Free for noncommercial use.** You may read, run, copy, change and share all of this for noncommercial purposes:
personal use, study, research, hobby projects, testing and evaluation, and use by charities, schools, and public
research, safety and health organizations. That includes writing your own implementation of the ClipBridge protocol
for those purposes.

**Commercial use needs a licence from macsboost incorporated.** That includes:

- shipping ClipBridge, or an implementation of the ClipBridge protocol, in a product or service that is sold,
  licensed, bundled with something sold, or used to earn revenue;
- building on this code or these documents inside a company for its business;
- using the name "ClipBridge" or the words "ClipBridge Compatible" for a commercial product.

Licences are available for one product, for a platform (an operating system, a device family) and as a source or
reference-implementation licence. To ask, go to <https://macsboost.com>.

This summary is a convenience; the licence text is what governs.

## The ClipBridge name

"ClipBridge" and "ClipBridge Compatible" identify implementations that interoperate. The licence covers the software
and documents, not the name. Noncommercial projects that reproduce every entry in `vectors/v1.json` may say they are
"compatible with ClipBridge". Everything else needs permission.

## Earlier copies

Up to and including BoostBar 1.3.181 (December 2026), this folder was distributed under the MIT License with the rest
of BoostBar. Copies obtained then stay under the MIT License. Every later version is under the terms above.

## BoostBar

BoostBar's own code stays under the MIT License (the repository's top-level `LICENSE`). BoostBar includes ClipBridge,
and macsboost incorporated distributes it free of charge; anyone who builds on BoostBar commercially needs a licence
for the ClipBridge parts.

## Contributions

By offering a change to anything in this folder you agree that the copyright holder may license your contribution
under these terms and under separate commercial terms, and that changes to the specification are made by its steward,
macsboost incorporated.

## Other people's work

The implementations use only each platform's own libraries (CryptoKit and CoreBluetooth on the Mac, .NET Framework
and Windows Runtime on Windows, Python's `cryptography` package, GTK and BlueZ on Linux). The 2048-bit group in
two-finger key pairing is RFC 3526 group 14.
