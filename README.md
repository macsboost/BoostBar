<p align="center">
  <img src="Resources/AppIcon-1024.png" width="160" alt="BoostBar app icon">
</p>

<h1 align="center">BoostBar</h1>

<p align="center">
  <img src="docs/media/starships-starman.gif" width="720" alt="The BoostBar Starships screen saver: a fleet of Starships flying past, with Starman's red roadster tumbling among them">
</p>

<p align="center">
  <b>BoostBar: a free flying bread tribute for your Mac menu bar, Windows taskbar and Linux desktop, with a pack of four screen savers and ClipBridge, to copy on one of your machines and paste on another.</b>
</p>

<p align="center">
  <a href="#install">Install</a> ·
  <a href="#boostbar-for-windows-">Windows</a> ·
  <a href="#boostbar-for-linux-">Linux</a> ·
  <a href="#clipbridge-">ClipBridge</a> ·
  <a href="#screen-savers">Screen savers</a> ·
  <a href="#weather">Weather</a> ·
  <a href="#holiday-lights-and-snow">Holiday lights</a> ·
  <a href="https://biz-cord.com/boostbar">Download page</a>
</p>

<p align="center">
  <a href="https://github.com/macsboost/BoostBar/releases/latest/download/BoostBar.zip">
    <img src="https://img.shields.io/badge/⬇%20Download%20BoostBar-FREE%20for%20macOS-56BE37?style=for-the-badge&labelColor=0e0f0e" height="56" alt="Download BoostBar, free for macOS">
  </a>
</p>

<p align="center">
  <sub><b>BoostBar.zip</b> · macOS 13 or later · Apple silicon &amp; Intel · signed &amp; notarized by Apple</sub><br>
  <sub>Unzip, drag <b>BoostBar</b> to Applications, open it. It lives in your menu bar. <a href="https://github.com/macsboost/BoostBar/releases">All versions</a></sub>
</p>

<p align="center">
  <a href="https://github.com/macsboost/BoostBar/releases/latest/download/BoostBar-Setup.exe">
    <img src="https://img.shields.io/badge/⬇%20Download%20BoostBar-FREE%20for%20Windows-0078D4?style=for-the-badge&labelColor=0e0f0e" height="44" alt="Download BoostBar, free for Windows">
  </a><br>
  <sub><b><a href="https://github.com/macsboost/BoostBar/releases/latest/download/BoostBar-Setup.exe">BoostBar-Setup.exe</a></b> · Windows 10 (1809+) and 11 · <a href="#boostbar-for-windows-">details</a></sub><br>
  <sub>Signed by macsboost incorporated (from 1.3.181). Until it's better known, Windows may still say it protected your PC: click More info, then Run anyway.</sub>
</p>

<p align="center">
  <a href="#boostbar-for-linux-">
    <img src="https://img.shields.io/badge/⬇%20Install%20BoostBar-FREE%20for%20Linux-E95420?style=for-the-badge&labelColor=0e0f0e" height="44" alt="Install BoostBar, free for Linux">
  </a><br>
  <sub>Debian 12 · Ubuntu 22.04 and 24.04 · amd64 and arm64 · with apt, or the .deb from <a href="https://github.com/macsboost/BoostBar/releases/latest">the latest release</a> · <a href="#boostbar-for-linux-">details</a></sub>
</p>

<p align="center">
  <img src="https://img.shields.io/github/v/release/macsboost/BoostBar?label=latest&color=74FB4C&labelColor=0e0f0e" alt="Latest version">
  <img src="https://img.shields.io/github/downloads/macsboost/BoostBar/total?color=56BE37&labelColor=0e0f0e" alt="Downloads">
</p>

<p align="center">
  <img src="https://raw.githubusercontent.com/macsboost/BoostBar/counter/odometer.svg" height="96" alt="Visitor counter">
</p>

<p align="center">
  <i>“This is the greatest utility since flying bread.”</i><br><sub>SeaNet</sub>
</p>

<p align="center">
  <img src="docs/media/menubar.png" width="420" alt="BoostBar in the macOS menu bar: googly eyes, network graph with upload/download speeds, battery watts, the CPU boost gauge and a disk LED">
  <br><sub>Real menu bar: googly eyes · network · battery watts · CPU meter (boost gauge style) · disk light</sub>
</p>
<p align="center">
  <a href="docs/media/cpu-spectrum.mp4"><img src="docs/media/cpu-spectrum.gif" width="458" alt="Screen recording of BoostBar in the menu bar: the eyes look around, the network graph scrolls, and the CPU spectrum analyzer's per-core bars bounce on a dark backdrop"></a>
  <br><sub>Live: the CPU spectrum analyzer, one bar per core, here with the dark backdrop. Looks very cool on Apple silicon! · <a href="docs/media/cpu-spectrum.mp4">Watch in full quality (MP4)</a></sub>
</p>
<p align="center">
  <a href="#holiday-lights-and-snow"><img src="docs/media/holiday-lights.jpg" width="520" alt="BoostBar holiday lights strung across the desktop"></a>
  <br><sub>🎄 New: <a href="#holiday-lights-and-snow">holiday lights and snow</a> for your desktop, on Mac and Windows. The bulbs swing when you tilt your MacBook!</sub>
</p>
<p align="center">
  <img src="docs/media/menubar-hover.png" width="520" alt="Hovering the disk light opens a 60-second read/write chart for the drive">
  <br><sub>Hover any piece for its chart. Here, the disk light: the drive, free space, and the last minute of reads and writes</sub>
</p>

<p align="center">
  <a href="#screen-savers"><b>The Greatest Thing Since Flying Bread Screensaver Pack</b></a><br>
  <sub>Flying Cars · Starships · Starlink · Watercraft Racing: four screen savers, a separate free download from inside BoostBar</sub>
</p>

---

A small native app from [MacsBoost](https://macsboost.com) that lives in the Mac menu bar, on the [Windows taskbar](#boostbar-for-windows-), or on the [Linux desktop](#boostbar-for-linux-). It has no Dock icon, uses negligible CPU, and has been optimized for performance.

## What's in the bar

```
 ● ▕▔▔▔▔▔▔▔▔▔▔▏ ▲ 42 KB/s
   ▕▁▁▁▁▁▁▁▁▁▁▏ ▼ 1.3 MB/s
```

- **Live bandwidth graph:** the last 30 seconds of traffic in one box. Upload grows up from the center line and download grows down, in MacsBoost green and lime by default (Settings ▸ Network & Disks ▸ Network Colors has white, red/blue and any color you like). The current rates sit beside the graph. You can switch between KB/s and Kb/s. **Display ▸ Slim bar** shows the network as one slim bar instead, like the other slim meters: a black line across the middle, upload growing up from it and download down, on a scale from 1 KB/s to 1 GB/s, one bar for all connections, or one for each when **Connections** is set to separate.
- **One graph per connection:** with Ethernet and Wi‑Fi (or an iPhone hotspot, USB LAN adapter…) connected at once, each gets its own little graph with an icon, and hovering one shows that connection's 5-minute chart. Prefer one combined graph? Settings ▸ Network & Disks ▸ Graphs.
- **Battery power readout:** shows how many watts are going into the battery (green **IN**) or out of it (orange **OUT**). Hover over it to see the estimated time until full or empty, plus what the power adapter is supplying on Apple Silicon Macs.
- **Googly eyes:** a pair of eyes (or a single cyclops eye) that follow your mouse from the menu bar, with springy pupils and the occasional blink. Small, medium or large.
- **ClipBridge:** a paperclip at the end of the bar. Copy on one of your machines and paste on another, Mac, Windows or Linux. See [ClipBridge](#clipbridge-).
- **Settings window** (⌘, from the menu) with tabs for General, Menu Bar, CPU & GPU, System, Network & Disks, Weather, Alerts, Eyes, Screen Saver, Sleep & Scrolling, Lights and ClipBridge. Keep Awake stays in the menu for one-click access.
- **Keep it visible beside the notch (Mac):** when the menu bar runs out of room, macOS hides whole items from the left, and a wide BoostBar disappears completely. **Settings ▸ Menu Bar ▸ Split the bar into two menu bar items** breaks it in two so the right-hand item stays when the whole bar wouldn't fit: that item holds every piece that fits between it and the notch, and the left one only the overflow (keep what matters most on the right). **Squeeze the bar to fit beside the notch** shrinks it when it is longer than the room there is: stacked labels first, then dials and charts become slim bars, then (in one piece) pieces are put away from the left, and grows it back when there is room. **Notch clearance** sets how much room both leave there (macOS 27 puts its expand button beside the notch when anything overflows). Both are off until you turn them on.
- **Rearrange the pieces:** drag a piece left or right right in the menu bar. Settings ▸ Menu Bar ▸ Layout ▸ Reset Order puts it back. (On Windows a floating bar moves as a whole when dragged: hold Shift to rearrange its pieces.)
- **Choose what's shown:** the network graph and the battery readout can each be turned on or off from the menu.
- **Reverse mouse scrolling:** flips the wheel direction in every app. You can keep the trackpad's natural scrolling, or reverse it too, plus optional horizontal scrolling.
- **Keep Mac awake:** one click (⌘K in the menu) keeps the Mac awake indefinitely, or pick 15 min to 8 h. You can keep the display on too. No admin rights needed. The options under it are greyed out while it's off.
- **Stay awake with the lid closed:** goes with Keep Mac Awake, and ends when you turn that off. It toggles `pmset -a disablesleep`. It needs admin rights, so macOS asks for your password. Or turn on **Lid Toggle Without Password**. That installs a sudoers rule for your user that allows only `pmset -a disablesleep 0|1`.
- **Start at login:** Settings ▸ General ▸ Start BoostBar when I log in, using the native macOS login-item API.
- **Self-updating:** see [Updates](#updates).

## Install

On the Mac: download [BoostBar.zip](https://github.com/macsboost/BoostBar/releases/latest/download/BoostBar.zip), unzip it, drag **BoostBar** to Applications and open it. It needs macOS 13 Ventura or newer and runs natively on Apple silicon and Intel. Release builds are signed with a Developer ID and notarized by Apple. On Windows: see [BoostBar for Windows](#boostbar-for-windows-).

Or from a terminal:

```sh
curl -L https://github.com/macsboost/BoostBar/releases/latest/download/BoostBar.zip -o /tmp/BoostBar.zip
ditto -x -k /tmp/BoostBar.zip /Applications
open /Applications/BoostBar.app
```

Keep the app in /Applications: starting at login and in-place updates need it there. Older versions are on the [Releases](https://github.com/macsboost/BoostBar/releases) page.

### Video: install on macOS 27 and set up a screen saver

<p align="center">
  These steps are for macOS 27.<br>
  <a href="docs/boostbar-tutorial.mp4"><img src="docs/boostbar-tutorial-thumbnail.jpg" width="640" alt="How to install BoostBar and set up the Watercraft Racing screen saver on macOS 27"></a><br>
  <sub><a href="docs/boostbar-tutorial.mp4">Watch the walkthrough (MP4)</a></sub>
</p>

1. Install BoostBar as above and open it.
2. When it asks to download the screen savers, click **Download**. (Or later: **Settings ▸ Screen Saver ▸ Download & Install**.)
3. In **Settings ▸ Screen Saver**, pick **Watercraft Racing** and set its options.
4. Click **Use in System Settings…**, then in Wallpaper click **Screen Saver…** and pick **BoostBar Watercraft Racing** under Other.

### What a new install starts with

The first time it runs, BoostBar shows one short welcome (what's in the bar, and where Settings is). It starts set up the way MacsBoost runs it: large googly eyes; the network as a graph only; the CPU spectrum analyzer at 10 readings a second; GPU and memory as slim bars; the disk lights, weather and an extra boost gauge (just for show, named inside the dial), in that order; the display kept awake; and hot corners top left (keep awake) and top right (screen saver). On the Mac the bar is also split in two around the notch. Reverse scrolling starts off. Weather asks for your location, or you can type a place. Windows starts the same way wherever it has the feature. Everything can be changed in Settings, and updating keeps the settings you already have.

The screen savers start the same way (Mac and Windows): Flying Cars with 16 cars at 0.98× speed, angled 75° toward you, in the daytime sky with clouds; Starships with 15 ships at 0.97×, angled 40° away, with the roadster and close encounters; Starlink with 35 satellites in crossing lanes with laser links. Options you have already saved stay as they are.

### Permissions

- **Reverse scrolling** needs **System Settings ▸ Privacy & Security ▸ Accessibility ▸ BoostBar**. Whenever reverse scrolling is on but this permission is off (first run, after an update, or if it gets switched off), BoostBar shows a guide picture of exactly which switch to turn on, with a button that opens that settings page. The guide closes itself once the permission is on.
  If scrolling stops reversing, toggle BoostBar off and on in that list, or remove it and add it again.
- **Lid-closed sleep** asks for your admin password each time unless the password-free rule is installed.
- **Weather** asks for **Location Services** the first time you turn it on (or type a place instead), and for **Local Network** access if you choose a weather station.

## Notes

- Lid-closed sleep uses `pmset disablesleep`, a system-wide setting that **stays on after you quit or restart** until you turn it off. Don't put a running Mac in a bag with it on.
- Keep Awake uses an IOKit power assertion. It ends when you turn it off, when the timer runs out, or when BoostBar quits.
- Mouse vs. trackpad is detected from the scroll event's "continuous" flag. A Magic Mouse counts as a trackpad, so turn on "Include Trackpad / Magic Mouse" if you use one.
- Bandwidth counts physical interfaces (Wi-Fi, Ethernet, USB/Thunderbolt). It skips loopback and VPN tunnel interfaces so traffic isn't counted twice.
- "Start BoostBar when I log in" starts BoostBar when you log in. If your Mac logs in automatically, it starts at boot.

## BoostBar for Windows 🪟

The same strip, with the googly eyes, network graph, battery watts, CPU meter and disk lights, sits **on the Windows taskbar**, just left of the clock and tray icons. It follows the taskbar's light or dark theme, hovering any piece opens its chart, left-click opens the menu (click the eyes for About), and you can drag a piece along the taskbar to reorder it. Prefer it elsewhere? **Settings ▸ Taskbar ▸ Show BoostBar ▸ As a floating bar** gives a bar you can drag anywhere (hold Shift while dragging to rearrange its pieces instead). There's also a tray icon with the same menu. With more than one display, BoostBar sits on the main taskbar only.

- **Install:** download [BoostBar-Setup.exe](https://github.com/macsboost/BoostBar/releases/latest/download/BoostBar-Setup.exe) and run it. It installs just for you in `%LOCALAPPDATA%\Programs\BoostBar` with no admin prompt, and can start BoostBar when you sign in. A first install starts set up like the Mac's (see [What a new install starts with](#what-a-new-install-starts-with)). From 1.3.181 the installer, BoostBar, its uninstaller and the screen savers are code-signed by **macsboost incorporated** (Microsoft Artifact Signing). SmartScreen trusts a new publisher gradually, so for a while it may still say it "protected your PC": click **More info ▸ Run anyway**.
- **Keep Awake** keeps the PC (and optionally the display) awake, indefinitely or for 15 min to 8 h.
- **Stay awake with the lid closed** (laptops) sets the power plan's lid action to *Do nothing*, plugged in and on battery, and puts your old setting back when you turn it off. It goes with Keep PC Awake and ends when you turn that off. Like on the Mac it stays on after quitting until then.
- **Reverse mouse scrolling** in every app, with no permission needed. (Touchpads keep their own setting in Windows Settings.)
- **[Hot corners](#hot-corners)** for Keep Awake, Sleep now and the screen saver.
- **Screen savers:** the same four as on the Mac. The installer asks whether you want the pack and waits for your answer. In **Settings ▸ Screen Saver** pick one, set its options, **Preview** it, and click **Use as My Screen Saver**: Windows lets apps set it directly. They need the Microsoft Edge WebView2 Runtime, which is built into Windows 11 and nearly every Windows 10 PC. More under [Screen savers](#screen-savers).
- **Updates:** checked against the SHA-256 checksum published with each release before they install. See [Updates](#updates).
- Settings live in `HKEY_CURRENT_USER\Software\MacsBoost\BoostBar`. Not on Windows: the dizzy (shake) eyes, which need the MacBook's motion sensor.
- **Eye emotions** work on Windows too (Settings ▸ Eyes ▸ Emotions). There the eyes sweat after the CPU has run flat out for a minute, rather than by temperature.
- **Temperature and fan** (Settings ▸ System ▸ Show temperature): the hottest reading Windows shares without admin rights (the PC's own thermal zone, usually at or near the CPU, or the graphics card), with the graphics card's fan speed or temperature underneath. CPU and case fan speeds aren't readable without a driver, and a PC that shares no temperature at all keeps the readout hidden.
- **[ClipBridge](#clipbridge-)** (Settings ▸ ClipBridge): the same as on the Mac, so a Windows PC, a Mac and a Linux machine share one clipboard. A file copied on a Mac pastes in Explorer.
- **Weather** (Settings ▸ Weather): the same tile, priority ladder, hover panel, radar window, radar loop and weather stations as the Mac. See Weather below. Two differences: a typed place is looked up with Open-Meteo's place search (Windows has no geocoder of its own for apps), and the radar is drawn over state and county lines from the Iowa Environmental Mesonet rather than a map picture.

Build it yourself on Windows with the .NET SDK, Python 3 and Inno Setup 6: `pwsh windows/build.ps1` → `build/win/out/BoostBar-Setup.exe`. Source is in [`windows/`](windows); GitHub Actions builds it and adds the installer to each release.

## BoostBar for Linux 🐧

BoostBar runs on **Debian and Ubuntu**, on Intel and AMD PCs (amd64) and ARM ones (arm64, which is also what an Ubuntu virtual machine on an Apple silicon Mac uses). It comes out with every release, alongside the Mac and Windows apps, and is tested on Debian 12, Ubuntu 22.04 and Ubuntu 24.04. It has had less use than the Mac and Windows apps, so tell us what you find.

Install it with apt from BoostBar's own signed package repository, and apt keeps it up to date with the rest of the system:

```sh
sudo install -d -m 0755 /etc/apt/keyrings
sudo curl -fsSL -o /etc/apt/keyrings/boostbar.gpg https://macsboost.github.io/BoostBar/apt/boostbar-archive-keyring.gpg
echo "deb [signed-by=/etc/apt/keyrings/boostbar.gpg] https://macsboost.github.io/BoostBar/apt stable main" | sudo tee /etc/apt/sources.list.d/boostbar.list
sudo apt update
sudo apt install boostbar
```

Put `beta` in place of `stable` for the betas as well as every release. Or download `boostbar_<version>_amd64.deb` (or `_arm64.deb`) from [the latest release](https://github.com/macsboost/BoostBar/releases/latest) and install it with `sudo apt install ./boostbar_*.deb`; its `.sha256` file has the checksum.

Then open **BoostBar** from the app menu. Most Linux desktops don't let an app draw inside the top bar, so the bar floats in a small window you can drag anywhere. On GNOME 46 (Ubuntu 24.04) an extension that comes with it puts BoostBar in GNOME's own top bar instead: `gnome-extensions enable boostbar@macsboost.com`, then log out and back in. On GNOME the tray icon needs the AppIndicator extension (`sudo apt install gnome-shell-extension-appindicator`).

- **The bar:** googly eyes (with their moods and the December Santa hat), network, disk lights, battery, CPU, GPU (AMD, or NVIDIA with `nvidia-smi`), memory, CPU temperature and the boost gauge, each as a graph or a slim bar. Point at a piece for its chart.
- **Weather:** the tile, hover and radar window, from Open-Meteo, with US alerts and RainViewer radar.
- **[ClipBridge](#clipbridge-):** the same paperclip as on the Mac and Windows, in Settings ▸ ClipBridge, with Bluetooth through BlueZ.
- **Keep Awake**, **hot corners** (X11 sessions), **alerts**, and **holiday lights** along the top of each screen.
- **Not there yet:** the screen saver pack, snow on the desktop, lights over app windows, and lights driven from a light stream or DMX.

Full notes, including how the apt repository is signed, are in [`linux/README.md`](linux/README.md); the source is in [`linux/`](linux).

## ClipBridge 📎

**Copy on one of your machines and paste on another:** Macs, Windows PCs and Linux machines, in any mix. Text, formatted text, pictures, files and whole folders. Copies go straight between your own machines, over your network or by Bluetooth, encrypted end to end. No server carries them, and nothing leaves your machines except to each other.

Turn it on in **Settings ▸ ClipBridge** and press **Pair**. With the two machines side by side, hold the same number key on both at the same moment, one finger on each, then let go together. Other people pairing nearby don't get in the way. Otherwise, show a code on one and type it on the other. Either way both then show the same 6-digit number, so you know you paired the right two. Every machine you add joins the same group. After that, just copy and paste as usual.

- **The paperclip** sits at the end of the bar. It rests **white** while another machine is linked by the network, **blue** when the only links are Bluetooth, and turns **green** while there is a copy ready to paste.
- **A preview:** for 2 minutes the copy takes the radar's place: the picture, the start of the text, or the files' names and sizes, with the machine it came from.
- **Point at it** for the radar of your machines (green dots on the network, blue on Bluetooth alone), each one's link and speed, and the last transfers. A transfer that takes more than a moment opens it by itself, with a pie of its progress, the speed and the time left (Settings ▸ ClipBridge ▸ Transfers; off turns the pop-up off). **Show transfer progress in the menu bar** adds a small bar beside the paperclip, filling left to right, with the speed under it.
- **Big files wait until you paste.** Small copies travel the moment you copy. Bigger ones (up to 64 GB and 20,000 files) stay on the machine they were copied on until you paste them on another, over the network: as a pasteboard promise on the Mac and as Explorer's virtual files on Windows. A paste interrupted by a dropped network picks up where it stopped.
- **Network or Bluetooth.** Copies take the fastest link there is. With no network between two machines, small copies go by Bluetooth (turn it off with **Enable Bluetooth**). **Reachable from other networks** asks your router to forward a port, so your machines find each other away from home too.
- **A dropped link doesn't lose a copy.** If the link comes back within 2 minutes of the copy, the other machine gets it and you can still paste it. If both machines copied something while apart, both end up with the one copied last.
- **Notices:** a small "ready to paste" notice for every copy, only for transfers over a second, or none.

**ClipBridge also comes by itself**, for Mac, Windows, Linux and Android, in its own releases tagged `clipbridge-v…`. Use it or BoostBar on a machine, not both: while the standalone app runs, ClipBridge in BoostBar stays off.

**ClipBridge is an open standard.** The specification, the pairing methods (including key pairing) and a build guide are in [`clipbridge/spec`](clipbridge/spec/README.md), the wire protocol in [`clipbridge/PROTOCOL.md`](clipbridge/PROTOCOL.md), and all of it in one file for language models in [`clipbridge/llms-full.txt`](clipbridge/llms-full.txt). It is free for noncommercial use; commercial licences come from macsboost incorporated ([`clipbridge/NOTICE.md`](clipbridge/NOTICE.md)). The Mac, Windows and Linux versions are checked against the same test messages on every build. The Linux build also runs ClipBridge through a simulated bad network (stalls, drops, dead Wi-Fi, one-way Bluetooth) to check that every copy still arrives once and intact.

**IANA-registered discovery:** `clipbridge` is registered to MACSBOOST for UDP peer discovery, effective January 1, 2027. Bonjour/DNS-SD uses `_clipbridge._udp.local.`; the registration is for the service name only, not a port assignment. See the [IANA registry](https://www.iana.org/assignments/service-names-port-numbers?search=clipbridge) and [protocol section 3](clipbridge/PROTOCOL.md#3-finding-each-other).

## Screen savers

The four screen savers, Flying Cars, Starships, Starlink and Watercraft Racing, are their own download, so BoostBar itself stays small. On a Mac, BoostBar asks the first time it runs ("Screensavers not detected. Do you want to download them?"); on Windows the installer asks and waits for your answer (nothing is downloaded unless you click Yes). Either way, **Settings ▸ Screen Saver** has **Download & Install** and **Remove Screensavers from This Mac / PC**, which takes all four (and their options) off the computer in one click. An installed pack updates itself along with BoostBar. Downloads are checked before they're installed: on the Mac every saver must be signed by MacsBoost, on Windows the pack must match its published SHA-256 checksum.

### Flying Cars screen saver ✈️

<p align="center">
  <img src="docs/media/flying-cars.gif" width="720" alt="BoostBar Flying Cars screen saver: X1 SkyRacers in MacsBoost, Yonder and XXONE liveries flying across the screen">
  <br><sub><a href="docs/media/flying-cars.mp4">Watch in full quality (MP4)</a></sub>
</p>

**BoostBar Flying Cars** is a screen saver in the spirit of the classic Flying Bread. X1 SkyRacers fly across the screen in a loose flock with their rotors and thruster fans spinning, painted in MacsBoost, Yonder 01 and XXONE 51 liveries. Open **Settings ▸ Screen Saver** to preview it, install it or start it now. To pick liveries, number of cars, speed and stars, go to System Settings ▸ Screen Saver ▸ BoostBar Flying Cars ▸ Options. (Direct download only.) Tick **Clouds** for a blue daytime sky with puffy clouds drifting by at different depths, some behind the cars and some in front, in the spirit of the old After Dark screen savers.

### Options for all of them

Set them in **BoostBar ▸ Settings ▸ Screen Saver**: pick the screen saver at the top, then how many fly, **Speed** across the screen, **Flap speed** (fan speed for the flying cars), **Angle** (how far they're rolled toward you), **Z-axis angle** (Flying Cars and Starships: 0° is the classic sideways flight; turn it up to fly them toward you, down to fly them away), **Stunts** on/off (barrel rolls, veers, climbs and dives), stars, plus liveries (Flying Cars), V2/V3 (Starlink) and **Oxidation** (Starships). **Install & Show in System Settings** copies the screen saver into your Screen Savers folder and opens System Settings ▸ Wallpaper; click it under **Other** (at the end) to use it: macOS doesn't let apps choose the screen saver for you.

<table align="center">
  <tr>
    <td align="center"><a href="docs/media/flying-cars-toward.mp4"><img src="docs/media/flying-cars-toward.gif" width="400" alt="Flying Cars screen saver with the Z-axis angle turned up: X1 SkyRacers flying toward you"></a><br><b>Z-axis angle +60°</b><br><sub>flying toward you</sub></td>
    <td align="center"><a href="docs/media/starships-away.mp4"><img src="docs/media/starships-away.gif" width="400" alt="Starships screen saver with the Z-axis angle turned down: Starships flying away from you"></a><br><b>Z-axis angle −60°</b><br><sub>flying away from you</sub></td>
  </tr>
</table>

### Starships screen saver 🚀

<p align="center">
  <img src="docs/media/starships.gif" width="720" alt="BoostBar Starships screen saver: Starships gliding across the screen, flaps beating like wings">
  <br><sub><a href="docs/media/starships.mp4">Watch in full quality (MP4)</a></sub>
</p>

**BoostBar Starships**: a fleet of Starships glides across the screen Flying Bread style, all four flaps beating like the bread's wings, with the Raptors glowing. They barrel-roll, climb, dive and bump off each other just like the flying cars. An **Oxidation** slider in its Options takes the heat shield from fresh black tiles to a full post-re-entry look on the belly: frosty white streaks swept back from the nose, scorched dark tiles in the middle and rust-orange toward the rear. The model is Ship 42 from the X1 SkyRacer sim's Starbase world, built from code. Preview and install it in **Settings ▸ Screen Saver**, and set how many fly, how fast, and stars in its Options. (Direct download only. Not affiliated with SpaceX.) Tick **Roadster with Starman** to send a red open-top roadster through with them: a spacesuited driver at the wheel, one arm on the door, wheels spinning as it tumbles slowly along, or tick **Stabilized** to have it fly level with the ships (an original model, `tools/roadster_glb.py`). Tick **Close encounter** (off by default) and every few minutes one ship flaps by right in front of you, about as long as the screen is wide.

### Starlink screen saver 🛰

<p align="center">
  <img src="docs/media/starlink.gif" width="720" alt="BoostBar Starlink screen saver: Starlink V2 and V3 satellites flapping their solar wings like birds">
  <br><sub><a href="docs/media/starlink.mp4">Watch in full quality (MP4)</a></sub>
</p>

**BoostBar Starlink** sends Starlink V2 and V3 satellites across the screen Flying Bread style. The bus is the loaf; the long solar wings are chains of hinged modules that bend between panels, so each wingbeat rolls out from the body to the tips like a bird's: a quick downstroke, a slower upstroke, the body lifting a little on each beat. Pick **V1.5** (which creeps along in straight lines like an inchworm), **V2, V3** and/or **V3 deploying** in its Options. The deploying ones arrive with their arrays fan-folded in a stack on the bus, unfold them straight up, lay them out flat, then start flapping. Turn on **Crossing orbits** to send them along two sets of lanes that cross in an X, each leg at its own altitude, and **Laser links** for red, shimmering inter-satellite lasers that hop between neighbours, on screen and off, making each new link before breaking an old one. The models are original V2 and V3 satellites made for BoostBar (`tools/starlink_glb.py`). (Direct download only. Not affiliated with SpaceX.)

### Watercraft Racing screen saver 🏁

<p align="center">
  <img src="docs/media/jet-racers.jpg" width="720" alt="BoostBar Watercraft Racing screen saver: watercraft #8 and #16 racing past the beach">
</p>

**BoostBar Watercraft Racing** is the MACSBOOST Watercraft Racing game, playing itself. Skeeter (#16), Skison (#8) and Jorge (#3) line up behind a rubber band off a beach town (boardwalk, sky wheel, pier and billboards) while the MACSBOOST blimp drifts overhead with its LED screen calling the race. The band snaps and they race a new buoy course every time, in flat water or in surf: on **Mayhem** the 12 ft sets break right across the course, riders get thrown, swim back and climb on again. A director cuts between chase, trackside, onboard, helmet, helicopter, buoy, blimp and finish-line cameras, a leaderboard keeps the gaps (and marks the holeshot), and the winner celebrates under his name in lights on the blimp. It is the game's own scene and race code, under the game's licence ([PolyForm Noncommercial 1.0.0](Saver/watercraft/LICENSE.md)); on the Mac it is drawn natively with Metal.

<p align="center">
  <img src="docs/media/jet-racers-winner.jpg" width="720" alt="The winner of a Watercraft Racing race standing on the ski, celebrating, under a banner with the finishing time">
</p>

Its options, in **BoostBar ▸ Settings ▸ Screen Saver** (and in the saver's own Options on the Mac):

- **Winner:** *Random* runs a fair race that any of the three can win. Pick a racer and that racer wins every race. It's still a real race, with a different course and a different fight each time.
- **Celebration:** *Random*, or always one of: stand and shake arms, take a bow, the formal bow with one arm up, a backflip off the seat, the dab, the shopping cart dance, the lawn mower, the sprinkler, or the crane kick.
- **Water:** *Mayhem* (12 ft surf, the default), *Surf* (5 ft), *Flat*, or *Random* (a different sea each race).
- **Camera** and **Follow:** leave it to the director, or hold one camera, on the race leader or on one racer.
- **Leaderboard** and **Camera captions** on or off.

## The meters

### CPU spectrum analyzer and boost gauge

Between the battery readout and the disk light sits a **CPU spectrum analyzer**: every core gets its own slim bar, bouncing like an equalizer on a dark plate, coloured green through yellow and orange to red. On Apple silicon you can watch the efficiency and performance cores trade the load. **Peak hold** leaves a thin cap at the top of each core's last surge (1.5 s by default, up to 10 s) before it falls. Prefer a dial? **Settings ▸ CPU & GPU ▸ Style ▸ Boost gauge** swaps in a tiny half-round gauge for all cores together: a crescent that thickens toward full boost, lit up to the needle, like the gauge on the [X1 SkyRacer sim](https://x1racing.com/sim)'s loading screen. The plate behind it is the shared gauge backdrop (see Backdrop below). The colours adjust for a light or dark menu bar, hovering shows a 5-minute chart, and **Update rate** sets how often it reads the CPU, from once a second to 60 times a second on a logarithmic slider, and the damping follows it automatically.

### GPU meter

Next to the CPU meter sits its twin for the **GPU**: an amber chart of the last 30 seconds of GPU load on the same plate, with a slim teal strip on its right edge that fills with the memory the GPU has in use. On Apple silicon that's the GPU's share of the Mac's unified memory, on a Mac with a graphics card it's the card's VRAM. Hover over it for a 5-minute chart of load and memory, with the GPU's name and its peak. It is exactly as wide as the CPU's spectrum analyzer, with the memory strip one bar's gap from the chart. Prefer a dial? **Style ▸ Boost gauge** gives the GPU the same half-round gauge as the CPU's. It reads the graphics driver's own figures once a second and needs no permission. Turn it off in **Settings ▸ CPU ▸ GPU Meter**, and move it in General ▸ Menu Bar Layout.

Windows has the **GPU meter** too (Settings ▸ CPU & GPU ▸ GPU Meter): the last 30 seconds of GPU load (the busiest engine, as in Task Manager), with a strip for GPU memory in use, as a boost gauge, or as one slim bar. The CPU, GPU and memory meters all have that single-bar style, and each bar can take a color of your own in place of the automatic green-to-red. It reads Windows' own GPU performance counters (Windows 10 1709 or later), no admin rights needed.

### Memory meter

Beside the GPU meter sits a **memory meter**: the share of memory in use over the last 30 seconds, coloured by memory pressure (green, yellow, then red, like Activity Monitor's pressure graph), with a purple strip for swap. **Settings ▸ System ▸ Memory ▸ Style** swaps it for the boost gauge or one slim bar, on its own green plate (or the CPU's). Hover over it for memory in use and swap over time, with app, wired, compressed and cached memory, the pressure level and the apps using the most. On Windows it reads Task Manager's figures: load (green, yellow from 75%, red from 90%) and the commit charge.

### Temperature and fans

**Settings ▸ System ▸ Show temperature** adds a two-line readout: the hottest CPU sensor on top (amber past 70 °C, red toward 100 °C), and the fan speed (or the GPU's temperature) underneath, with an optional 30-second sparkline. Hover over it for CPU and GPU temperatures over time, the hottest sensor, each fan's speed and range, and macOS's own thermal state. BoostBar reads the same sensors as Activity Monitor-style tools, with no admin rights: the die and cluster sensors on Apple silicon, the SMC on Intel, and the fans on both. When the CPU reaches the **Running hot** temperature the eyes sweat. The App Store edition can't reach these sensors from Apple's sandbox, and Windows doesn't share them without admin rights, so there the eyes go by macOS's thermal state or a minute of flat-out CPU instead.

### Boost gauge for anything

**Settings ▸ Menu Bar ▸ Extra Boost Gauge** (Taskbar ▸ Extra Boost Gauge on Windows) adds one more half-round gauge that reads whatever you pick: memory in use, network speed (1 KB/s to 1 GB/s) or network download only, battery watts in or out, CPU temperature or fan speed (Mac), CPU or GPU load, or **Just for show**, a MacsBoost needle that idles with a little wobble and revs with everything the computer is doing. Hover over it for that reading's graph.

**Backdrop.** Every gauge and chart (the network graph, the CPU, GPU and memory meters and the extra boost gauge) sits on the same rounded plate, set once in **Settings ▸ Menu Bar ▸ Gauge Backdrop** (Taskbar ▸ Gauge Backdrop on Windows): a **Backdrop** slider (dark ← off → light) and a **Backdrop tint** to colour it. Whatever tint you pick is deepened on the dark side and paled on the light side, so the meters stay readable. (Before 1.3.121 each meter had its own; they now all follow the one that was the CPU meter's.)

### Longer hover graphs and CSV export

**Settings ▸ Menu Bar ▸ Hover Graphs ▸ Reach back** (Taskbar ▸ Hover Graphs on Windows) sets how far back the hover charts go: 5 minutes, 15 minutes or an hour. The CPU and memory charts also list the apps using the most (turn that off there too). BoostBar keeps the last hour of readings in memory (CPU, GPU, memory, swap, network, battery and temperatures, one a second), and **Export the Last Hour as CSV…** saves them for a spreadsheet. Nothing is written to disk unless you export it.

## Weather

**Settings ▸ Weather ▸ Show the weather** adds a glyph and one number: the sky and the temperature (`☀ 72°`), as small as the other meters. When the weather turns, the tile switches to whatever matters most. The glyph always shows the worst thing happening; the number only gives up the temperature for one worth acting on. The most urgent of these wins:

1. **A life-safety warning:** tornado, severe thunderstorm, flash flood, hurricane: `⚠ TOR`, in red, until it expires.
2. **Lightning nearby:** a strike within 10 miles: `⚡ 4mi`, the closest in the last 10 minutes, held for 30 minutes after the last one. Needs a weather station with a lightning sensor.
3. **Heavy rain right now:** the rate per hour. Light rain only changes the glyph.
4. **Strong gusts:** 30 mph and up.
5. **Rain on the way:** a 60% chance or more in the coming hour, or a minutes countdown with Open-Meteo.
6. **Dangerous temperature:** a heat index of 100 °F, a wind chill of 20 °F, or a freeze: the feels-like figure, in amber or blue.
7. **Watches and advisories:** a dot on the glyph; the number stays the temperature.

A reading takes the tile the moment it trips and lets go only after things have stayed calm for a while, so it never flickers at a threshold. Whatever is outranked becomes a dot on the glyph. The tile greys out after 20 minutes without a fresh reading and shows `--°` after an hour. Every rung can be switched off, the thresholds are adjustable, and **Always show the temperature** pins it.

**Hover** over the tile and the first line says why it shows what it shows, followed by everything else going on, the wind, humidity, pressure trend and rain, the next 24 hours (temperature as a line, chance of rain as bars) and a loop of the last 50 minutes of **radar** around you.

**Where the data comes from.** The forecast and the alerts come from the US **National Weather Service**: public-domain data, no key, United States only. **Open-Meteo** covers the rest of the world: without a key its free service is for non-commercial use only, and with a key from an Open-Meteo subscription BoostBar uses your account. The radar loop is drawn over an Apple Maps picture and downloaded only while the hover panel is open. **Radar** chooses the source: RainViewer (the default: a smoothed mosaic, worldwide on the Mac), or NEXRAD from the Iowa Environmental Mesonet (fine detail, contiguous United States only). RainViewer's free tiles stop at a coarser zoom, so its closest views are softer. RainViewer offers its free radar API for personal and educational use and asks for the credit BoostBar shows in the panel. **Radar zoom** (Settings ▸ Weather ▸ Hover Panel) sets how much ground it shows: 500, 260, 100, 50 or 25 miles across, or **Automatic**, which shows 260 miles when it's clear, 100 when rain is in the forecast for the next twelve hours, and 50 when it's raining or storming where you are. BoostBar asks macOS for your location to the nearest kilometre and sends it only to the source you chose. Or type a ZIP code, a town or a latitude and longitude instead.

**Click** the tile for the **radar window**: the live map with the radar loop and a time slider, the next 24 hours of temperature and rain chance in a column on the right, then any warnings and the radar's controls. While a weather station is reporting, its live readings take the place of "Now" at the top of that column, with how long ago its last reading came in; after a minute without one, the column goes back to the forecast's own.

**Weather stations.** A station on your own network takes over the "right now" readings, while the forecast, alerts and radar still come from the source above; if it falls silent for three minutes the tile falls back. Choose one in **Settings ▸ Weather ▸ Weather Station**; once it's being received, its own readings (temperature, humidity, wind, pressure, rain and lightning) are listed there and kept current:

- **Tempest:** found automatically (it broadcasts on UDP port 50222), including its lightning sensor.
- **Ecowitt** gateways and consoles (also sold as Ambient Weather and Froggit): type the gateway's address; BoostBar reads its local live-data page.
- **Davis WeatherLink Live:** type its address.

macOS asks once to let BoostBar find devices on your local network. `BoostBar --weather-selftest` checks the ladder and the parsers from a terminal.

## Holiday lights and snow

<p align="center">
  <img src="docs/media/holiday-lights.jpg" width="720" alt="BoostBar holiday lights: strings of C9, C7, mini, globe and icicle bulbs and a straight LED strip, as BoostBar draws them">
  <br><sub>New in 1.3.148, on Mac and Windows: C9, C7, mini, globe, icicle and LED strip, as BoostBar draws them</sub>
</p>

<p align="center">
  <a href="docs/media/holiday-lights-tilt.mp4"><img src="docs/media/holiday-lights-tilt.gif" width="300" alt="Tilting a MacBook makes the holiday light bulbs along the top of the screen lean and sway, then swing back and settle"></a>
  <br><sub>LEDs with physics that respond to the angle of your MacBook! They also respond to window movement and being brushed by the cursor. · <a href="docs/media/holiday-lights-tilt.mp4">Watch in full quality (MP4)</a></sub>
</p>

**Settings ▸ Lights** hangs holiday lights across the desktop and adds a wall switch to the bar. Clicks pass straight through the bulbs. In December the lights come on by themselves (there is a tick box to stop that).

- **Bulbs:** C9, C7, mini, LED, globe, icicle or a straight LED strip, each drawn realistic or 8-bit. Warm-white (RGBW) bulbs, see-through glass, glow, size, spacing, droop and an overall transparency slider.
- **Patterns and colors:** Show, twinkle, chase, meteor, scroll, stars, flicker, alternate or steady, in a dozen palettes.
- **Where they hang:** along the top of the screen or all the way around it, over the top of each app window (windows in front cover the bulbs behind, and the string follows a window as you drag it), or on strings you drag anywhere yourself. Hidden-wire mode leaves just the bulbs poking in from the edges.
- **Physics:** the bulbs swing. Tilt or sway your MacBook and they lean with it, then swing back and settle. Drag a window and its string swings along, and bulbs brushed by the pointer get knocked about. (The tilt needs a MacBook with Apple silicon, direct download only; windows and the pointer work on Mac and Windows.)
- **The switch:** a toggle or a decorator-style rocker on the bar. It turns the lights on and off, or reels the string in and hangs it back up.
- **Snow:** light to heavy, or let the weather gauge decide: it snows on your desktop when it snows outside, and the real wind blows the flakes sideways. The pointer stirs the falling snow and sheds little eddies, near flakes more than far ones, and snow can pile up in drifts.
- **Gauge mode:** any BoostBar reading can drive the string as a bargraph.
- **In step:** with ClipBridge on, your machines in its group show the same lights at the same moment and share the switch, pattern, colours, speed and brightness (Mac, Windows and Android; direct download only on the Mac). Untick **Sync** in Settings ▸ Lights to give one machine its own lights.

<p align="center">
  <img src="docs/media/holiday-lights-windows.jpg" width="640" alt="Hidden-wire bulbs around the edge of the screen, and strings of lights along the top of two overlapping app windows">
  <br><sub>Hidden wires around the screen, and strings along the tops of app windows</sub>
</p>
<p align="center">
  <img src="docs/media/holiday-lights-8bit.jpg" width="640" alt="The same bulbs in the 8-bit style">
  <br><sub>Every bulb also comes in 8-bit</sub>
</p>
<p align="center">
  <img src="docs/media/holiday-lights-switches.jpg" width="320" alt="The bar's light switch: toggle on and off, decorator rocker on and off">
  <br><sub>The switch on the bar: toggle or decorator</sub>
</p>

Under **Advanced**, the lights can also be driven from outside, or drive other lights:

- **Light stream:** BoostBar listens the way a NightDriverStrip does (TCP port 49152 unless you change it), so NightDriverServer or any other sender written for Dave Plummer's open-source NightDriverStrip LED project can drive the string. There is a switch for byte order. After five seconds without frames, the pattern takes over again.
- **DMX over IP:** Art-Net (UDP 6454) and sACN / E1.31 (UDP 5568), three channels a bulb (or four, with white).
- **OpenRGB:** BoostBar can send the same colors to your keyboard, fans, strips and memory through the free OpenRGB app (its SDK server, port 6742).

Settings shows this computer's address and port for senders. The stream and DMX listen on this computer only unless you turn on **Accept senders on the local network**. The lights rest while the screen is asleep or locked, step more slowly on battery, stop while a full-screen app covers the screen, and hold still with Reduce Motion on.

## Alerts

**Settings ▸ Alerts** watches for the things worth a heads-up: the CPU staying above 90% for a minute, memory pressure turning critical, the Mac running hot, the battery dropping to 15% on battery power, the startup disk down to 10% free, and (off by default) a network spike. Every threshold is adjustable. When one trips, the eyes react (angry, alarmed, sweating, sad or startled), a small red badge sits at the left end of BoostBar until it clears (hover over it, or open the menu, to see what tripped), and you can have macOS or Windows show a notification too, at most once every 15 minutes per alert.

## The googly eyes

**Emotions.** The eyes react to what the Mac is doing: **sleepy** lids that droop the longer it sits idle, **alarmed** pinprick pupils when the CPU pegs or the battery hits 10%, **angry** when the CPU stays in the red, a **sweat** drop when it runs hot, **happy** arcs when you plug in the charger or a big download finishes, **sad** with no network, a **suspicious** squint at a lingering pointer, a one-eyed **skeptical** squint when you whip the pointer across the screen (the eye on the pointer's side, harder the faster you go), **startled** by a new drive, a **bored** eye-roll now and then, and **heart and dollar eyes** for a tip. Each one has its own checkbox in **Settings ▸ Eyes ▸ Emotions**: hover over a name there to see the eyes do it.

<p align="center"><img src="docs/media/eye-emotions.png" width="720" alt="The eye emotions: plain, sleepy, alarmed, angry, sweating, happy, sad; suspicious, skeptical one-eye squint, startled, bored, hearts, dollar signs"></p>

The googly eyes go **bloodshot** whenever BoostBar is keeping the computer awake, on the Mac, Windows and Linux, so you can tell at a glance: from the menu, Settings, a timer, the hot corner, or lid-closed mode on the Mac and Windows. They clear up again when it turns off. The eyes can also wear **eyelashes**, natural or fake, under Settings ▸ Eyes ▸ Looks, on Mac and Windows.

**In December it is Santa season.** The eyes wear a Santa hat: a white fur brim across the top of them (the eyes stay the size you picked) and the red tail hanging down beside them to a pom. Move the pointer over the pom and it is batted about, then swings until it settles (Settings ▸ Eyes ▸ Santa hat: Auto, On or Off). Click the eyes for MacsBoost's toy picks on macsboost.com; the rest of the year a click opens MacsBoost's Amazon picks, or the About window if you turn that off in Settings ▸ Eyes. In the screen savers the Watercraft Racing riders wear Santa hats over their helmets, with a pom that streams back at speed and floats in the air; Santa himself flies the Flying Cars; and Starman's roadster driver gets a hat too. Each saver's Santa option is Auto (December only) or On (all year), in Settings ▸ Screen Saver.

### Spin the eyes

Circle the pointer right over the googly eyes in the menu bar two and a half times and the pupils hop onto an internal wheel: it spins on a vertical axis, so the pupils slide out of one eye and into the other, and it turns as fast (and the same way) as you're circling. Stop, and the wheel keeps coasting for a few seconds before the pupils snap back to following the pointer.

### Dizzy eyes

On MacBooks with Apple silicon, give the Mac a few firm shakes: the googly eyes squeeze shut while it's shaking, then pop open with their pupils spinning. Bumps, carrying it around and car rides don't trigger it. BoostBar reads the MacBook's built-in motion sensor (the undocumented IMU behind the Sensor Processing Unit) whenever the eyes are shown; there's no setting to turn on. Direct download only.

## Hot corners

In **Settings ▸ Sleep & Scrolling ▸ Hot Corners**, choose a screen corner to toggle **Keep Awake**, one to **Sleep now** and one to **start the screen saver**. Rest the pointer in the corner for a moment, and a small badge confirms the action.

## Updates

BoostBar checks GitHub for a newer release when it starts and once a day while it runs, and you can check any time from the menu (**Check for Updates…**). Since 1.3.177, **Settings ▸ General ▸ Install updates automatically** is on by default: new versions are downloaded, verified as Apple-notarized and signed by MacsBoost, swapped in and relaunched with no prompt. Turn it off to get the update prompt instead, with a short note of what's new and one click to install. On Windows the download is checked against the SHA-256 checksum published with each release before it installs. On Linux, apt updates BoostBar with the rest of the system, and BoostBar's own check tells you the command to run.

## Build from source

```sh
git clone https://github.com/macsboost/BoostBar && cd BoostBar
./scripts/build-app.sh          # -> dist/BoostBar.app (native arch)
UNIVERSAL=1 ./scripts/build-app.sh   # arm64 + x86_64, needs full Xcode
```

Windows: `pwsh windows/build.ps1` (see [BoostBar for Windows](#boostbar-for-windows-)). Linux: `linux/packaging/build-deb.sh` builds the .deb (see [`linux/README.md`](linux/README.md)).

## Releasing

Bump `VERSION` (e.g. `1.3.178`) and push to `main`. GitHub Actions builds the Mac zip, the Windows installer, both screen saver packs and the Linux .debs for amd64 and arm64, and puts them on a **draft** release `v1.3.178` (ten files with the checksums). Nothing reaches users until the draft is published: run **Actions ▸ Publish Release** with the version (it checks the draft has every file and that the checksums match, publishes it, and puts the .debs on the apt `stable` channel), or publish it by hand on the Releases page. Running copies pick it up the next time they check.

## Code signing & notarization (CI)

The workflow signs with a **Developer ID Application** certificate and notarizes with an App Store Connect API key when these repository secrets exist (Settings ▸ Secrets and variables ▸ Actions):

| Secret | Value |
|---|---|
| `MACOS_CERT_P12` | base64 of the exported Developer ID Application `.p12` (cert + private key) |
| `MACOS_CERT_PASSWORD` | the password you set when exporting the `.p12` |
| `APPLE_API_KEY_P8` | contents of `AuthKey_XXXXXXXXXX.p8` (raw text or base64) |
| `APPLE_API_KEY_ID` | the key's 10-character Key ID |
| `APPLE_API_ISSUER_ID` | the Issuer ID (UUID) shown above the keys list |

CI signs and notarizes every release with the secrets above. Only a build without them falls back to ad-hoc signing.

## Energydrinkware ⚡

BoostBar is free. If you like it, buy Mac an energy drink ($4.95):
[PayPal](https://www.paypal.com/cgi-bin/webscr?cmd=_xclick&business=mac@supermac.net&item_name=BoostBar%20energy%20drink&amount=4.95&currency_code=USD&no_shipping=1) ·
[Venmo](https://venmo.com/u/john-mcalpine-16) ·
[Card (Stripe)](https://biz-cord.com/boostbar/donate)

More from MacsBoost: [macsboost.com](https://macsboost.com) · [ssi-d.com](https://ssi-d.com) · [x1racing.com](https://x1racing.com) · [buildflyingcars.com](https://buildflyingcars.com) · [biz-cord.com](https://biz-cord.com)

### Thanks

Thanks to Dave Plummer for the HDD LED inspiration. Check out [TMOG (Task Manager OG)](https://tmog.org). The holiday lights' light stream speaks the same protocol as his open-source NightDriverStrip LED project.

### Install count

BoostBar sends one anonymous message to biz-cord.com per version per computer. It contains a random ID, the app version, the macOS version and the CPU type, with no personal info. Turn it off in **Settings ▸ General ▸ Share anonymous install count**. The server side is described in [docs/biz-cord-endpoints.md](docs/biz-cord-endpoints.md).

## License

BoostBar is MIT licensed: see [LICENSE](LICENSE). The Watercraft Racing screen saver ([Saver/watercraft](Saver/watercraft)) is the exception: it is under the PolyForm Noncommercial License 1.0.0. Other people's code that ships with BoostBar is listed in [THIRD-PARTY-NOTICES.txt](THIRD-PARTY-NOTICES.txt), also under **About ▸ Licenses**.
