# ClipBridge for Android

The Android implementation of the [ClipBridge open standard](../spec/README.md), in Kotlin: copy on your Mac, Windows
or Linux machine and paste on your phone, and the other way round, with no account and no server.

**Level: Core, plus two-finger key pairing over the network** ("Paired by hand" without Bluetooth), shown on the
phone as two-number pairing. Files and
Bluetooth are not built yet. Nothing here has been published; the build only makes an APK to try.

Free for noncommercial use; commercial use needs a licence from macsboost incorporated. See [NOTICE.md](NOTICE.md).

## What it does

| | |
|---|---|
| Receive | In the background. A copy made on another machine is written to the phone's clipboard, ready to paste: text, formatted text (as text with its HTML) and pictures (PNG, JPEG, GIF). |
| Send | By one tap, because Android 10 and later let only the app in front (or the keyboard) read the clipboard: the **Send clipboard** Quick Settings tile, the **Send clipboard** action on the ClipBridge notification, **Share → Send with ClipBridge** (text or a picture), **ClipBridge** in the menu for selected text, or the button in the app. |
| Add a machine | **Two-number pairing**: the app draws the ten number keys; press the same two numbers on the phone and on the computer's top row (not the numeric keypad, which the standard does not count), hold a second or two, let go together. With a radar of what is in range. Or **Show a Code** / **Type a Code** with the 6-digit number check. |
| Copy size | **Largest copy to send** and **Largest copy to accept**, each 16 MB to 1 GB, 128 MB unless changed. A bigger copy is not sent, or is declined with `cancel`, and the notification says so. |
| Keys | The member's two P-256 keys and the group secret are kept in a file sealed with an AES-256-GCM key that lives in the Android Keystore. |

## How Android differs from the desktop apps

- **Sending is never automatic.** A desktop app watches the clipboard; Android does not let a background app read it.
- **An arriving copy always replaces the phone's clipboard.** The rule "never overwrite a copy the user just made"
  needs a look at the clipboard first, which Android does not allow from the background.
- **Two-number pairing is two-finger key pairing with ten of the 48 keys.** The wire protocol is unchanged, and the
  hold must still match in length and be let go at the same moment. Ten keys give 45 pairs instead of about 1,100,
  so a machine in the middle has a better chance with its one guess per try than against a full keyboard. A real
  keyboard attached to the phone still takes any of the 48 keys.
- **The phone accepts copies up to a limit the person sets** (128 MB unless changed, up to the standard's 1 GB).
  Pictures over 4 MB arrive straight into a file, so they need no memory; text is held in memory and is also limited
  by what the phone can hold. What the phone sends is limited the same way, and by its memory.
- **Files, folders and offers are declined** (`cancel`) until the Files level is built. Formatted text is taken.
- **`os` in `hello` is `android`**, and `platform` in the member entry is `android`. The standard lists `mac`,
  `windows` and `linux`; the reference apps ignore a value they don't know.
- **Not reachable from other networks**: the phone does not ask a router to forward a port (`pub` is always null).
  It still dials members at the addresses in their `where` notes.

## Layout

| Folder | What |
|---|---|
| `core/` | The protocol in plain Kotlin on the Java standard library only: `Crypto`, `Proto`, `Hold`, `Lan`, `Engine`, `Store`, a small `Json`, the vector check (`Vectors`), the self-test (`SelfTest`) and a command line (`Cli`). A port of `clipbridge/linux/clipbridge`, file for file. No Android in it, so it is tested on the build machine. |
| `app/` | The Android shell: the service that receives, the tile, the notification action, the share sheet, the main screen and the pairing screen (keyboard and radar), the Keystore-sealed store. No libraries beyond Android's own. |
| `interop/` | `interop.py` runs the core against the Python reference over the loopback network; `device-selftest.sh` runs the app's self-test on a phone or emulator. |

## Building and testing

Needs JDK 17 and the Android SDK (platform 35). From this folder:

```
./gradlew :core:selftest       # every entry of ../vectors/v1.json, then pairing and syncing in one process
./gradlew :core:interop        # against the Python reference (needs python3 and python3-cryptography)
./gradlew :app:assembleDebug   # app/build/outputs/apk/debug/app-debug.apk
interop/device-selftest.sh app/build/outputs/apk/debug/app-debug.apk   # the self-test on a connected phone
```

The app's **Run Self-Test** button runs the same vectors with the phone's own cryptography, pairs and syncs engines
inside the app, and checks the Keystore-sealed store and the picture provider.

The version is in `VERSION` (its own number, not `../VERSION`, since this app is not yet at the level of the others).

## Not done yet

In the order planned: big files through the share sheet and Downloads (the Files level: files, folders, offers
fetched on demand); then Bluetooth LE. Also not done: reachable from other networks, a speed test started from the
phone (it answers one started elsewhere), and a setting for the keep time.
