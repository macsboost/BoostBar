**Copy on one machine, paste on another**: Mac, Windows, Linux and Android, in any mix, with no account and no server.

This is ClipBridge by itself. [BoostBar](https://github.com/macsboost/BoostBar/releases/latest) has the same thing built in: use one or the other on a machine, not both.

- **Pairing**: hold the same number key on both machines at the same moment, let go together, and check that both show the same 6-digit number.
- **Text, pictures, files and folders**, over your own network or Bluetooth, encrypted between your machines.
- **Android**: a paperclip that floats over your apps. Tap it to send what you copied. Android 10 or later.

New in 0.5.5:

- **Pairing is safer. Update all your machines.** The 6-digit number is now made so that neither machine can steer it. In earlier versions a machine that had guessed the key you pressed could make the two numbers agree. Because of that, 0.5.5 no longer pairs by a key with earlier versions: update the other machine, or pair with a code. Machines that are already paired stay paired.
- **The paperclip says more.** Heavy green when a copy is ready to paste, filling from the bottom while one moves, and an amber **!** when the last copy didn't reach a machine. Its hover says which machine and why.
- **Get an older copy.** Something copied more than 2 minutes ago isn't sent by itself. The other machine now says "Copied 6 min ago on Office PC" with **Get**, for up to an hour.
- **Android: opening ClipBridge sends** what you just copied, with nothing to tap. The last copy wins.
- **Radar**: who is away is said in words; a machine on Bluetooth alone is a ring, one on the network a filled dot.

| | |
|---|---|
| Mac (13 or later) | `ClipBridge-macOS.zip`: open it and drag ClipBridge to Applications |
| Windows 10 and 11 | `ClipBridge-Windows.zip`: unpack it anywhere and run ClipBridge.exe |
| Debian and Ubuntu | `clipbridge_*_all.deb`: `sudo apt install ./clipbridge_*_all.deb` |
| Android | `ClipBridge-Android.apk` |

If you have the 0.1.0 test app on your phone, uninstall it first and pair again. The desktop test versions keep your machines.

Free for noncommercial use under the PolyForm Noncommercial License 1.0.0; commercial use needs a licence from macsboost incorporated.
