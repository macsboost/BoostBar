**Copy on one machine, paste on another**: Mac, Windows, Linux and Android, in any mix, with no account and no server.

This is ClipBridge by itself. [BoostBar](https://github.com/macsboost/BoostBar/releases/latest) has the same thing built in: use one or the other on a machine, not both.

- **Pairing**: hold the same number key on both machines at the same moment, let go together, and check that both show the same 6-digit number.
- **Text, pictures, files and folders**, over your own network or Bluetooth, encrypted between your machines.
- **Android**: a paperclip that floats over your apps. Tap it to send what you copied. Android 10 or later.

New in 0.5.4:

- **One copy goes round once.** A copy that comes back by another road (Apple's Universal Clipboard, Windows' clipboard sync, Phone Link) is recognised and not sent again, so machines no longer flash the same picture over and over. **Update all your machines.**
- **Copies from ClipBridge stay out of other sync**: Windows doesn't upload them to its cloud clipboard, and with several Macs only one hands them to Apple's clipboard (Settings: "Pass copies on to Apple's clipboard").
- **A machine that goes wrong slows itself down**: more than 5 copies in 3 seconds and it sends at most one a second for 30 seconds.
- **A preview of what you sent**, where the radar is, on Mac and Windows (text and pictures; text on Linux).
- **The radar works like a radar**: one turn in 2 seconds, and a machine's dot changes only when the beam passes it. Green is the network, blue is Bluetooth alone, yellow is a machine that isn't paired.
- **HEIC photos go across as they are**, not converted. Windows and Linux get one as a file, Photo.heic.

| | |
|---|---|
| Mac (13 or later) | `ClipBridge-macOS.zip`: open it and drag ClipBridge to Applications |
| Windows 10 and 11 | `ClipBridge-Windows.zip`: unpack it anywhere and run ClipBridge.exe |
| Debian and Ubuntu | `clipbridge_*_all.deb`: `sudo apt install ./clipbridge_*_all.deb` |
| Android | `ClipBridge-Android.apk` |

If you have the 0.1.0 test app on your phone, uninstall it first and pair again. The desktop test versions keep your machines.

Free for noncommercial use under the PolyForm Noncommercial License 1.0.0; commercial use needs a licence from macsboost incorporated.
