# ClipBridge for Android

The Android implementation of the [ClipBridge open standard](../spec/README.md), in Kotlin: copy on your Mac, Windows
or Linux machine and paste on your phone, and the other way round, with no account and no server.

**Level: Core, plus key pairing, files and Bluetooth.** The same Android side (`shell/`) runs here and inside BoostBar
for Android, so the two never differ. This app adds two things: the paperclip over other apps, and About.

Free for noncommercial use; commercial use needs a licence from macsboost incorporated. See [NOTICE.md](NOTICE.md).

## What it does

| | |
|---|---|
| Receive | In the background. A copy made on another machine is written to the phone's clipboard, ready to paste: text, formatted text (as text with its HTML) and pictures (PNG, JPEG, GIF). |
| Send | By opening ClipBridge, which sends what was copied on the phone, or by one tap without opening it. Android 10 and later let only the app in front (or the keyboard) read the clipboard: the **Send clipboard** Quick Settings tile, the **Send clipboard** action on the ClipBridge notification, **Share → Send with ClipBridge** (text or a picture), **ClipBridge** in the menu for selected text, or the button in the app. |
| Add a machine | **One key and a number**: the app draws the ten number keys; hold the same number on the phone and on the computer's top row (not the numeric keypad, which the standard does not count) for a second or two, let go together, then check that both show the same 6-digit number and answer on both. With a radar of what is in range. Or **Show a Code** / **Type a Code** with the 6-digit number check. |
| The paperclip | Off until turned on (**Advanced → Paperclip**, and offered once after the first pairing). It floats over other apps: tap to send the clipboard, hold to open ClipBridge, drag to move. Slashed when paused, a ring while a copy moves. It needs Android's *Display over other apps*. |
| Files and folders | Up to 8 MB goes at once; bigger copies are offered and sent when pasted. Save to Downloads keeps a copy with its folders. |
| Bluetooth | Pairing side by side, and text and pictures up to 4 MB, when no network links the machines. |
| Keys | The member's two P-256 keys and the group secret are kept in a file sealed with an AES-256-GCM key that lives in the Android Keystore. |

## How Android differs from the desktop apps

- **Sending needs ClipBridge in front.** A desktop app watches the clipboard; Android does not let a background app
  read it. So opening ClipBridge sends what was copied on the phone (December 29, 2026; a switch under Advanced turns
  it off), and the tile, the notification action, the paperclip and the share sheet send without opening it. A copy
  is sent once: Android marks each copy with the time it was made, and one ClipBridge has looked at isn't sent again.
- **An arriving copy always replaces the phone's clipboard.** The rule "never overwrite a copy the user just made"
  needs a look at the clipboard first, which Android does not allow from the background.
- **Only ten of the 48 pairing keys are drawn.** With one key that costs nothing that matters, because the 6-digit
  number is what proves the machine. Two numbers still pair with an older version without a number to check, which is
  weaker (spec/PAIRING.md section 1.8). A real keyboard attached to the phone takes any of the 48 keys.
- **The phone takes copies up to 1 GB at once**, as far as its memory and storage allow. Pictures over 4 MB arrive
  straight into a file, so they need no memory.
- **Use ClipBridge in one app on a phone.** With BoostBar installed too, this app asks which one to use and stays off
  unless it is chosen: both at once would join the group as two machines.
- **`os` in `hello` is `android`**, and `platform` in the member entry is `android`. The standard lists `mac`,
  `windows` and `linux`; the reference apps ignore a value they don't know.
- **Not reachable from other networks**: the phone does not ask a router to forward a port (`pub` is always null).
  It still dials members at the addresses in their `where` notes.

## Layout

| Folder | What |
|---|---|
| `core/` | The protocol in plain Kotlin on the Java standard library only: `Crypto`, `Proto`, `Hold`, `Lan`, `Engine`, `Store`, a small `Json`, the vector check (`Vectors`), the self-test (`SelfTest`) and a command line (`Cli`). A port of `clipbridge/linux/clipbridge`, file for file. No Android in it, so it is tested on the build machine. |
| `shell/` | The Android side: the service that receives, the page, the pairing screen, Bluetooth, files, the send and share screens, the Keystore-sealed store. No libraries beyond Android's own. An app tells it who it is through `ShellHost` (`Shell.kt`). |
| `app/` | The standalone app around it: `ClipApp.kt` (About, one ClipBridge per phone) and `Paperclip.kt`. BoostBar's is `android/app/…/ClipHost.kt`. |
| `interop/` | `interop.py` runs the core against the Python reference over the loopback network; `device-selftest.sh` runs the app's self-test on a phone or emulator. |

## Building and testing

Needs JDK 17 and the Android SDK (platform 36). From this folder:

```
./gradlew :core:selftest       # every entry of ../vectors/v1.json, then pairing and syncing in one process
./gradlew :core:interop        # against the Python reference (needs python3 and python3-cryptography)
./gradlew :app:assembleDebug   # app/build/outputs/apk/debug/app-debug.apk
interop/device-selftest.sh app/build/outputs/apk/debug/app-debug.apk   # the self-test on a connected phone
```

The app's **Run Self-Test** button runs the same vectors with the phone's own cryptography, pairs and syncs engines
inside the app, and checks the Keystore-sealed store and the picture provider.

The version is in `VERSION`, the same number as `../VERSION`: all four standalone apps are released together by the
**Publish ClipBridge** workflow. Its release is never marked "latest", because BoostBar's updaters look there.

## Not done yet

Reachable from other networks, a speed test started from the phone (it answers one started elsewhere), and a setting for
the keep time.
