# Lights in step across machines (version 2)

BoostBar's holiday lights on several machines of one ClipBridge group show the same lights at the same moment. No
bulbs are sent: each machine works the same string out from a seed, the shared settings and a shared clock. The
reference is `android/lights/src/main/kotlin/com/macsboost/boostbar/lights/Sync.kt`, with its checks in
`LightsSelfTest.kt`; the Mac (`LightsSync.swift`) and Windows (`LightsSync.cs`) do the same sums.

Messages travel as ClipBridge extension messages (`clipbridge/PROTOCOL.md`, section 14) named `boostbar.lights`.

## Sums (64-bit, wrapping)

- `mix(x)`: splitmix64. `z = x + 0x9E3779B97F4A7C15; z = (z ^ (z >>> 30)) * 0xBF58476D1CE4E5B9;
  z = (z ^ (z >>> 27)) * 0x94D049BB133111EB; return z ^ (z >>> 31)` (unsigned shifts).
- `groupSeed(groupId)`: FNV-1a 64 of the group id's UTF-8 bytes (start `0xCBF29CE484222325`, for each byte
  `h ^= byte; h *= 0x100000001B3`). The group id is the `id` of the ClipBridge group (32 hex characters). Never sent.
- `slotSeed(groupSeed, slot, n) = mix(mix(mix(groupSeed) ^ slot) ^ n) | 1`.

## The shared string

- 96 bulbs; 30 steps a second, each `engine.step(1.0 / 30)`; group time is cut into slots of 126 000 ms (one full
  Show: 7 patterns of 18 s).
- At group time `T` with settings `S`: `slot = floor(T / 126000)`, `slotStart = slot * 126000`,
  `start = S.at if slotStart < S.at <= T else slotStart`, `steps = (T - start) * 30 / 1000` (whole division).
- A fresh engine whenever the slot, `start`, `S.n` or any setting changes, or `steps` falls more than 30 behind what
  has been done: `LightEngine(slotSeed(groupSeed, slot, S.n))`, then `resize(96)`, pattern, palette,
  `speed = S.speed / 100.0`, `intensity = S.intensity / 100.0`, in that order, then stepped to `steps`.
- A machine's bulb `i` shows shared bulb `i mod 96`.
- Only for the pattern source. A machine driven by the light stream (NightDriver), Art-Net/sACN or a gauge fill, or
  with Reduce Motion on, shows what it shows today; the shared settings (the switch included) still apply to it.

## Settings

`{"k":"set","n","by","on","pattern","palette","speed","intensity","at"}`

- `n` change number (1 up), `by` the member id that made it. Newest wins: larger `n`, then larger `by`.
- `pattern` and `palette` by position (cycle, twinkle, chase, meteor, scroll, stars, flicker, alternate, steady;
  classic, redgreen, candy, warm, icy, bluesilver, macsboost, rainbow, red, green, blue, cool).
- `speed`, `intensity`: whole percents, 10 to 100.
- `at`: group time in ms when it takes effect. The maker sets it 300 ms ahead.
- A receiver holds a newer `set` until group time reaches `at`, then takes it (writes its own light settings). If
  `at` has passed, or is more than 5 s ahead (clocks not agreed yet), it takes it at once; `at` itself is never
  altered.
- A receiver that holds something newer answers with its own.
- When a member comes up: send it the newest settings held. A machine with lights and no settings yet makes change 1
  from its own settings (`at` = now).
- Local changes: only a change of this machine's own settings since they were last looked at counts (so taking in
  a change never sends one back). It goes out once the settings have rested 250 ms, or 333 ms after the first
  unsent change: a dragged slider sends at most three a second.
- The newest settings are kept across restarts.

## The group clock

Group time = the machine's own clock (ms since 1970, UTC) + its offset. The offset starts at 0.

`{"k":"time","a","g","root","rank","via"[,"new":true]}` answered by `{"k":"time_ok","a","g","root","rank","via"}`

- `a`: the asker's own clock at sending (echoed in the answer). `g`: the sender's group time at sending.
- `root`: the lowest member id this machine's clock leads back to; `rank`: hops to it; `via`: the member it follows
  ("" when it follows no one).
- On an answer: `rtt = now - a` (ignored if below 0 or over 10 s); sample `= g - (a + rtt / 2)`. Keep the last 5
  per member; the one with the smallest `rtt` is that member's offset. A member's samples are dropped when its
  `root` or `via` changes or it sends `new`.
- Whom to follow: for each connected member, its claim is (`root`, `rank + 1`), or (its own id, 1) if it follows
  this machine or its rank + 1 is over 6. Take the smallest root, then the smallest rank; follow it if its root is
  below this machine's id, else follow no one (root = own id, rank 0).
- Moving: toward the followed member's offset. Under 100 ms away: `offset += diff * min(1, dt / 1500 ms)`; else
  take it at once. Within 1 ms: equal.
- When who is followed changes, or the offset has moved over 10 ms since others last heard and has arrived: send
  `time` with `new` to all. A machine that gets `new` from the member it follows checks it again (2 quick checks).
- Checks: 3 one second apart when a member comes up, then one per member every 10 minutes.
- A member going away changes nobody's offset.

## Check numbers

- `mix(1) = -7995527694508729151`, `mix(-5) = 1635312068028924514` (as signed 64-bit).
- `groupSeed("00112233445566778899aabbccddeeff") = -2443012293398396471`.
- `slotSeed(42, 14000000, 3) = 4139567448245037485`.
- Shared string checksums for that group id, palette 0, speed 50, intensity 70, `T = 1797700000000`:

| pattern | n | at | group time | checksum |
|---|---|---|---|---|
| 1 | 1 | 0 | T | 514505797 |
| 0 | 7 | 0 | T + 100000 | 829103160 |
| 3 | 2 | T + 40000 | T + 65500 | 231574881 |
| 6 | 5 | T - 500000 | T + 125990 | 597423419 |

## Traffic

On meeting: the settings (about 110 bytes) and 3 clock checks. With nothing changing: one clock check per member
every 10 minutes. A change: one settings message. Nothing per frame, per pattern or per slot.
