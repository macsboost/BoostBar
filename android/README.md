# BoostBar for Android

The BoostBar holiday lights on a phone: a string of bulbs that hangs from its wire and swings as the phone tilts,
round the home screen (a live wallpaper, behind the icons), on the lock screen, and, if you choose it, over other
apps. With them, a small bar under the status bar holding a home-style wall switch, the eyes, a network meter with
the internet detector, and a CPU meter.

The patterns are the desktop's: `lights/…/Engine.kt` is a line-for-line port of `LightEngine` in
`Sources/BoostBar/Lights.swift`, and the self-test checks all nine against the numbers the Mac and Windows builds
print in the **Holiday Lights Check** workflow.

## What is in this version (0.1.0)

- **Home screen and lock screen**: a live wallpaper. Lights along the top or all round, wires on or off, snow.
- **Over other apps**: off until chosen, each piece chosen separately. Touches pass through; Android limits such a
  layer to 80% strength. A notification stays up while it is on, with *Hide for an hour*.
- **Lock screen**: same as home but dimmer with no eyes or meters, or set up on its own.
- **Wall switch**: hold for a moment, then flick up (on) or down (off). Two quick taps also flip it.
- **Eyes**: follow a touch, then the tilt; they droop when the internet is down.
- **Network**: time chart or slim bar; an amber frame for a sign-in page, red for no internet.
- **CPU speed**: a bar per core, a slim chart, or the boost gauge. Android does not let an app read how busy the
  whole phone is, so this shows how fast each core is running between its slowest and fastest speed.
- **Tilt and knocks**: the bulbs hang toward the ground and swing when the phone is bumped.
- **Sleigh bells**: a hard shake while the lights are on (and the ringer is on). The sound is made in the app.
- **Charging**: plugging in, unplugging, full and low battery each run their own light along the string.
- **Widgets**: *BoostBar switch* (1×1) and *BoostBar controls* (4×2), plus a Quick Settings tile.

Not in this version: lights synced with the desktop, notification animations, snow from the weather, your own
drawn strings, your own photo behind the wallpaper lights.

## Build

    ./gradlew :lights:selftest      # the checks, on the build machine
    ./gradlew :lights:snapshot      # pictures in lights/build/snapshots
    ./gradlew :app:assembleDebug    # the APK

Needs JDK 17 and the Android SDK (platform 35). Android 10 or later on the phone.

MIT License, as the rest of BoostBar (see `LICENSE` at the top of the repository). ClipBridge (`clipbridge/`) is
licensed separately and is not part of this app.
