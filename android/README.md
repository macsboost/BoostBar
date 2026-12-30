# BoostBar for Android

The BoostBar holiday lights on a phone: a string of bulbs that hangs from its wire and swings as the phone tilts,
round the home screen (a live wallpaper, behind the icons), on the lock screen, and, if you choose it, over other
apps. With them, a small bar under the status bar holding a home-style wall switch, the eyes, a network meter with
the internet detector, and a CPU meter.

The patterns are the desktop's: `lights/…/Engine.kt` is a line-for-line port of `LightEngine` in
`Sources/BoostBar/Lights.swift`, and the self-test checks all nine against the numbers the Mac and Windows builds
print in the **Holiday Lights Check** workflow.

## What is in this version (0.6.12)

- **Pairing is safer. Update your other machines too.** The 6-digit number is now made so that neither machine can
  steer it. Earlier versions are no longer paired by a key: update the other machine, or pair with a code. Machines
  that are already paired stay paired.

## 0.6.11

- **The paperclip says more.** While a copy moves, the clip in the bar fills from the bottom: green for one coming
  in, the bar's colour for one going out (the ring round it is gone). When a copy didn't reach a machine, an amber
  **!** stands in its place, and the notification and ClipBridge setup say which machine and why. Opening ClipBridge
  setup takes the **!** away.
- **Radar**: a machine linked by Bluetooth alone is a ring; one on the network is a filled dot.
- **Get an older copy.** Something copied on another machine more than 2 minutes ago isn't sent by itself. ClipBridge
  setup now says "Copied 6 min ago on Office PC" with **Get**, for up to an hour, while it is still on that machine's
  clipboard. Nothing changes on the phone until Get is tapped.

## 0.6.10

- **Opening ClipBridge sends what you copied.** Copy something in any app and open ClipBridge setup: it goes to your
  other machines, with nothing to tap, and the page says where it went. The last copy wins. A copy from another
  machine, and one that was sent before, are left alone. **Advanced → Sending** has the switch. Opening BoostBar for
  the lights or the bar sends nothing.

## 0.6.9

- **One copy goes round once**: a copy that comes back by another road (Phone Link, another machine's clipboard sync)
  is recognised and not sent or written again.
- **The radar works like a radar**: one turn in 2 seconds, a dot changes only when the beam passes it. Green is the
  network, blue is Bluetooth alone, yellow is a machine that isn't paired.
- **HEIC photos** arrive as they are.

## 0.6.8

- **Pairing with others about**: hold the same number on both machines at the same moment. Several pairs can do it in
  one room without using up each other's tries. Two numbers no longer pair.
- **A preview of the copy** on the ClipBridge page for 2 minutes, with the machine it came from, and a page that says
  whether pairing worked.
- The phone announces ClipBridge on the network with Bonjour, for the coming iPhone app.

## 0.6.7

- **Pairing with one key**: hold the same number on both machines, let go together, then check that both show the same
  6-digit number and answer on both. Two numbers still pair with an older version.
- **ClipBridge setup is one short page**: the machines this phone is linked with, each with its status and a Remove
  button, and Pair. Everything else is under **Advanced**: sending by hand, Pause, Bluetooth, Leave Group, the
  self-test, the log and About.

From 0.6.6:

- The ClipBridge card's button for its machines and pairing screen now reads **ClipBridge setup**.
- **Impact sound effect** (was *Sleigh bells*) has its own switch and nothing else decides it: a hard shake plays the
  chosen sound with the lights or Holiday mode on or off, unless the phone is on silent or vibrate. Sounds is now in
  the settings all year.

## 0.6.5

- Targets Android 16 (API 36), as Google Play requires; still runs on Android 10 and later. Built with Android
  Gradle plugin 8.12 and Gradle 8.13. The build's emulator test now runs on Android 16 as well as 10 and 14.
- Each release also has **BoostBar-Android.aab**, the bundle Google Play takes, signed with the same key as the APK.

## 0.6.1

- The bar's size goes from 60% up to the full width of the screen ("Full width" at the top of the slider), and
  starts at 180%. A size chosen before is kept; 100% left as it came moves to 180%.
- "Set as wallpaper" sits right under About BoostBar until BoostBar is the wallpaper.

## 0.6.0

- **Holiday mode: In December, On or Off**, the desktop's *Hang holiday lights* with *In December, hang the lights
  without being asked*. In December (the default) the lights go up on 1 December and come down on 1 January by the
  phone's own clock. Off takes down the lights, wires, snow, wall switch, sleigh bells and plug-in run, and the
  settings show only what is left: ClipBridge, the bar (eyes, meters, paperclip), the eyes and the background photo.
  The Santa hat's "With Holiday mode" follows it. Each phone keeps its own; light sync does not share it. With it
  off, the widget's switch and the Quick Settings tile put the lights up again.
- **A settings screen made for a phone**: Home, Over apps and Lock tabs over a little phone that shrinks as you scroll;
  a chip for each section; each section a card with its everyday settings, and the rest folded under *Fine-tune*.
  Colours and bulbs are pictures to tap, patterns open in a sheet with a moving sample of each, sliders show their
  value (a long press on the name puts one back), switches are Android's own, and every control is at least 44 dp
  tall and named for TalkBack. Tapping a part of the little phone goes to its settings. Changing Holiday mode or a
  look offers Undo.
- **Home screen and lock screen**: a live wallpaper. Lights along the top or all round, wires on or off, snow.
- **Over other apps**: off until chosen, each piece chosen separately. Touches pass through; Android limits such a
  layer to 80% strength. A notification stays up while it is on, with *Hide for an hour*.
- **Lock screen**: same as home but dimmer with no eyes or meters, or set up on its own.
- **Wall switch**: hold for a moment, then flick up (on) or down (off). Two quick taps also flip it.
- **Eyes**: the Mac's eyes, ported: the same look (shaded eyeballs, lids, pupil highlights, sweat drop, hearts and
  dollar signs, the Santa hat in December) and the same eleven moods, set off by the phone's own signs (busy CPU,
  battery, heat, no internet, the charger, a touch after a while, a fast swipe, the About page's tip). Each mood can
  be switched off and tried in the preview; size, googly, blink and the hat are settings too.
- **Network**: the Mac's graph (upload up and download down from a middle line, each half on its own scale) or
  slim bar; an amber frame for a sign-in page, red for no internet.
- **CPU speed**: the Mac's bar graph (with peak hold), slim bar or gauge, on the same Backdrop plate. Android does not
  let an app read how busy the whole phone is, so this shows how fast each core is running between its slowest and
  fastest speed.
- **Bulbs**: the Mac's settings: Realistic or 8-bit retro, bulb type, warm-white, bulb size, glow, bulb glass,
  transparency, spacing, droop and filament glow.
- **ClipBridge files and folders**, as the standard has them (PROTOCOL.md sections 9 and 11): Share → ClipBridge with
  any file or several, or Send Files… and Send a Folder… in ClipBridge. Up to 8 MB goes at once; bigger copies (up
  to 64 GB) are offered and sent when pasted, resuming after a cut. Files from your other machines go on the
  clipboard as links: small copies are already here, bigger ones are fetched when an app opens them, and the
  notification's Save to Downloads keeps a copy with its folders in Downloads/ClipBridge. A picture over 32 MB goes
  as a file, Picture.png, as on the desktops. No size setting: the phone takes copies up to 1 GB at once, as far as
  its memory and storage allow.
- **Snow** moves 30 times a second (15 in battery saver), with Light/Medium/Heavy and its own switch; it can fall
  over your own photo behind the lights.
- **Tilt and knocks**, **sleigh bells** on a hard shake (recorded bells with the ClipBridge line by default, the
  sleigh bells alone, or your own sound file up to 30 seconds), **charging** animations.
- **Long presses**: the eyes open MacsBoost's About page in the browser (Shop at Amazon and the energy drink tip live
  there, not in the app); the network or CPU meter opens BoostBar.
- **Widgets**: *BoostBar switch* (1×1) and *BoostBar controls* (4×2), plus a Quick Settings tile.
- **ClipBridge** (off until turned on): one clipboard across this phone and your Mac, Windows and Linux machines,
  as in BoostBar on the desktop. Receives in the background; sends from the paperclip in the bar, the *Send
  clipboard* tile, the notification, or the share sheet (Android lets only the app in front read the clipboard).
  Pairing by holding the same number on both and checking a 6-digit number, or by a code. The paperclip is the desktop's: plain when on, slashed when paused, a ring while a
  copy is on its way.
- **ClipBridge over Bluetooth**: pairing with a machine side by side, and text and pictures up to 4 MB, with no
  network between them (a phone hotspot that keeps its guests apart, or no Wi-Fi at all). The network is used
  whenever it links the machines. Android 12 and later ask for *Nearby devices*; Android 10 and 11 only let an app
  look for Bluetooth devices with precise location, so they ask for that, and ClipBridge does not read it.
- The ClipBridge log scrolls in its own box, with a **Copy Log** button to paste it into a message.
- **ClipBridge over IPv6**: on networks that give no usable IPv4, such as the phone's own hotspot to a Mac, the
  machines find and link each other over IPv6 (IPv4 is still used whenever it works).
- A copy of one picture file (PNG, JPEG or GIF, up to 8 MB; 1 MB over Bluetooth) arrives as the picture. Other files
  are not taken yet.
- **Sync** (in the lights settings): with ClipBridge on, the switch, pattern, colours, speed and brightness are shared with the
  lights on your other machines, and every machine shows the same lights at the same moment
  (`docs/lights-sync.md`). A machine driven by a NightDriver stream, DMX or a gauge is left out of the shared pattern.

Not in this version: notification animations, snow from the weather, your own drawn strings, your own photo behind
the wallpaper lights, big files for ClipBridge.

## Build

    ./gradlew :lights:selftest      # the checks, on the build machine
    ./gradlew :lights:snapshot      # pictures in lights/build/snapshots
    ./gradlew :app:assembleDebug    # the APK

Needs JDK 17 and the Android SDK (platform 36). Android 10 or later on the phone.

MIT License, as the rest of BoostBar (see `LICENSE` at the top of the repository), except ClipBridge: its core and
its Android side (`clipbridge/android/core` and `clipbridge/android/shell`, compiled into this app unchanged) are under
the PolyForm Noncommercial License 1.0.0 with commercial licences from macsboost incorporated (`clipbridge/NOTICE.md`),
the same arrangement as BoostBar on the Mac and on Windows. The standalone ClipBridge app (`clipbridge/android/app`)
uses the same two.
