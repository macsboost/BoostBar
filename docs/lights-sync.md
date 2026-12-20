# Lights in step across machines (version 3: UTC time only)

BoostBar's holiday lights show the same lights at the same moment on every machine with the same light settings.
No bulbs are sent, and there is no seed and no clock to share: each machine works the string out from UTC time
(milliseconds since 1 January 1970, as every phone and computer already keeps it, set by the network time service)
and the settings. Machines in one ClipBridge group share only the settings.

The reference is `android/lights/src/main/kotlin/com/macsboost/boostbar/lights/Sync.kt`, with its checks in
`LightsSelfTest.kt`; the Mac (`LightsSync.swift`) and Windows (`LightsSync.cs`) do the same sums.

Messages travel as ClipBridge extension messages (`clipbridge/PROTOCOL.md`, section 14) named `boostbar.lights`.

## Sums (64-bit, wrapping)

- `mix(x)`: splitmix64. `z = x + 0x9E3779B97F4A7C15; z = (z ^ (z >>> 30)) * 0xBF58476D1CE4E5B9;
  z = (z ^ (z >>> 27)) * 0x94D049BB133111EB; return z ^ (z >>> 31)` (unsigned shifts).
- `slotSeed(slot) = mix(slot) | 1`. Nothing else goes into the seed.

## The shared string

- 96 bulbs; 30 steps a second, each `engine.step(1.0 / 30)`; UTC time is cut into slots of 126 000 ms (one full
  Show: 7 patterns of 18 s).
- At UTC time `T` with settings `S`: `slot = floor(T / 126000)`, `slotStart = slot * 126000`,
  `start = S.at if slotStart < S.at <= T else slotStart`, `steps = (T - start) * 30 / 1000` (whole division).
- A fresh engine whenever the slot, `start` or any setting changes, or `steps` falls more than 30 behind what has
  been done: `LightEngine(slotSeed(slot))`, then `resize(96)`, pattern, palette, `speed = S.speed / 100.0`,
  `intensity = S.intensity / 100.0`, in that order, then stepped to `steps`.
- A machine's bulb `i` shows shared bulb `i mod 96`.
- Only for the pattern source. A machine driven by the light stream (NightDriver), Art-Net/sACN or a gauge fill, or
  with Reduce Motion on, shows what it shows today; the shared settings (the switch included) still apply to it.

## Settings

`{"k":"set","n","by","on","pattern","palette","speed","intensity","at","bulb","glow"}`

- `n` change number (1 up), `by` the member id that made it. Newest wins: larger `n`, then larger `by`.
- `pattern` and `palette` by position (cycle, twinkle, chase, meteor, scroll, stars, flicker, alternate, steady;
  classic, redgreen, candy, warm, icy, bluesilver, macsboost, rainbow, red, green, blue, cool).
- `speed`, `intensity`: whole percents, 10 to 100.
- `bulb` (bulb type by position: c9, c7, mini, led, globe, icicle, strip) and `glow` (0 to 100): the bulb's look,
  so the machines show the same bulbs. Optional: a machine that doesn't send them (an older build) leaves each
  receiver's own. Nothing else about the lights is shared: where they go, bulb size, spacing, droop, glass and each
  machine's own strings stay its own.
- `at`: UTC ms when it takes effect. The maker sets it 300 ms ahead, so every machine switches together.
- A receiver holds a newer `set` until its clock reaches `at`, then takes it (writes its own light settings). If
  `at` has passed, or is more than 5 s ahead (a clock is wrong), it takes it at once; `at` itself is never altered.
- A receiver that holds something newer answers with its own. Messages with any other `k` are ignored.
- When a member comes up: send it the newest settings held. A machine with lights and no settings yet makes change 1
  from its own settings (`at` = now).
- Local changes: only a change of this machine's own settings since they were last looked at counts (so taking in
  a change never sends one back). It goes out once the settings have rested 250 ms, or 333 ms after the first
  unsent change: a dragged slider sends at most three a second.
- The newest settings are kept across restarts.
- A machine shows the shared string once it has met another member and holds settings; on its own it behaves as
  it always has.
- Each machine has a setting to stay out (Mac and Windows: Settings ▸ Lights ▸ Sync;
  Android: Lights in step), on unless turned off. Turned off, the machine shows its own lights at once and sends and
  takes nothing. Turned back on, it starts again from its kept settings and treats the members already linked as
  just come up (sends them its newest; a member holding something newer answers with its own).

## How close is "the same moment"

As close as the machines' clocks. Phones and Macs keep within a few hundredths of a second of UTC; a step is 33 ms,
and a bulb's change is slower than that. Windows syncs its clock less often by default and can drift by up to about a
second between syncs; such a machine shows the same lights slightly early or late until its next sync.

## Check numbers

- `mix(1) = -7995527694508729151`, `mix(-5) = 1635312068028924514` (as signed 64-bit).
- `slotSeed(14267460) = 7914713528346773657`.
- Shared string checksums, palette 0, speed 50, intensity 70, `T = 1797700000000`:

| pattern | at | UTC time | checksum |
|---|---|---|---|
| 1 | 0 | T | 332072219 |
| 0 | 0 | T + 100000 | 651391261 |
| 3 | T + 40000 | T + 65500 | 505428525 |
| 6 | T - 500000 | T + 125990 | 295107619 |

## Traffic

On meeting: the settings (about 110 bytes). A change: one settings message. Nothing at all while nothing changes.
