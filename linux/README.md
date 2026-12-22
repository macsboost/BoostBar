# BoostBar for Linux

The Linux edition of BoostBar, for Debian and Ubuntu on 64-bit Intel and AMD PCs (amd64) and ARM ones (arm64,
which is also what an Ubuntu virtual machine on an Apple silicon Mac uses). It comes out with each release, alongside
the Mac and Windows apps; it's had less use than they have, so tell us what you find.

## Install

Download `boostbar_<version>_amd64.deb` from [Releases](https://github.com/macsboost/BoostBar/releases), once a
release lists one (until then, build it yourself below), and install it with apt, which also installs what it needs:

```sh
sudo apt install ./boostbar_*_amd64.deb
```

Each release's `boostbar_<version>_amd64.deb.sha256` holds the checksum (`sha256sum -c` checks it).

### With apt

Add the apt repository at <https://macsboost.github.io/BoostBar/apt> once (that page has these lines too), and apt
installs BoostBar and keeps it up to date with each release, along with the rest of the system:

```sh
sudo install -d -m 0755 /etc/apt/keyrings
sudo curl -fsSL -o /etc/apt/keyrings/boostbar.gpg https://macsboost.github.io/BoostBar/apt/boostbar-archive-keyring.gpg
echo "deb [signed-by=/etc/apt/keyrings/boostbar.gpg] https://macsboost.github.io/BoostBar/apt stable main" | sudo tee /etc/apt/sources.list.d/boostbar.list
sudo apt update
sudo apt install boostbar
```

Two channels: `stable` has the releases (`1.3.166`), and `beta` has the betas (`1.3.167~beta1`, which apt treats as
older than the final `1.3.167`) plus every release, so a beta tester moves on to each release too. Use `beta` in
place of `stable` in the line above for it.

How the signing works, for whoever maintains it: apt doesn't check a signature on each .deb. It checks the
signature on the repository's `Release` file, which lists the checksum of the package list, which lists the
checksum of every .deb. `linux/packaging/build-apt-repo.sh` builds the repository and signs that one file with a
GPG key; the "Linux apt repository" workflow tests it on every change with a throwaway key, and publishes to the
`gh-pages` branch only when the repository has the `APT_SIGNING_KEY` secret:

- **stable**: when Publish Release publishes a version, it calls the apt workflow with that version. (It can also be
  run by hand: Actions ▸ Linux apt repository ▸ Run workflow, with the version; its `v` tag must exist.)
- **beta**: on a push to `main` that raises the number in `linux/BETA` to one not published yet.

Installed this way, BoostBar's own update check reads the apt repository and tells you the apt command to run.

Then open **BoostBar** from the app menu. Tested in CI on Debian 12, Ubuntu 22.04 and Ubuntu 24.04.

On GNOME (Debian's default desktop), the tray icon needs the AppIndicator extension:
`sudo apt install gnome-shell-extension-appindicator`, then log out and back in. KDE, Xfce, Cinnamon, MATE and
Ubuntu's own GNOME show it without anything extra. Without a tray, the bar on the desktop still works and has the menu.

## What it shows

Most Linux desktops don't let an app draw inside the top bar or the taskbar, so BoostBar puts its bar in a small
window that floats above the others (on GNOME 46, the extension below puts it in the top bar instead). Drag the
floating bar anywhere, click it for the menu, and point at a piece for its chart:

- googly eyes that watch the pointer, bloodshot whenever Keep Awake is on, with moods (sweating when the
  CPU is busy, sleepy when nothing is happening) and a Santa hat in December
- network (a graph, a slim bar or numbers; upload above the line, download below)
- disk lights (reading, writing)
- battery (laptops)
- CPU (user and system), GPU (AMD, or NVIDIA with `nvidia-smi`) and memory, each as a graph or a slim bar
- CPU temperature
- the boost gauge: a needle for CPU, memory, network, GPU, temperature or battery, or just for show
- weather from Open-Meteo, for a city or US ZIP code you type in Settings, or "Use My Location" (asked once, only
  when you click it). Its hover has the next five days, severe weather alerts (US) and a radar loop of the last
  hour's rain from RainViewer.

Settings > Bar turns pieces on and off and moves them left or right; Settings > Style picks how each looks and how
often the readings update. Problems are written to `~/.local/state/boostbar/boostbar.log` (Settings > General >
Open Log Folder).

The tray icon shows three little bars (CPU, memory, network) and, next to it, the readout you pick in Settings.

## Also in the beta

- **Keep awake:** from the menu, until you turn it off or for 15 minutes to 8 hours. "Keep the display on too"
  stops the screen blanking and locking as well. A coffee cup shows in the bar while it's on. BoostBar asks the
  desktop (GNOME's session manager, the freedesktop screen saver interface, systemd-logind), so nothing needs root,
  and it all ends when BoostBar quits.
- **Hot corners:** rest the pointer in a screen corner to toggle keep awake, start the screen saver, lock the
  screen, turn the display off or sleep. Out of the box: keep awake top left (bottom left on GNOME, whose top-left
  corner opens Activities) and the screen saver top right. X11 sessions only.
- **Screen saver controls:** Start Screen Saver and Lock Screen in the menu, plus a button for your desktop's own
  screen saver settings. They use the desktop's screen saver and lock; BoostBar's screen saver pack isn't on Linux yet.
- **Alerts:** CPU stays busy, memory pressure, running hot, battery low, system disk almost full, network spike.
  A tripped alert puts a red dot on the bar, startles the eyes and lists itself in the menu; desktop notifications
  are optional (Settings > Alerts).
- **Holiday lights:** a string of bulbs along the top of each screen that clicks pass straight through, with the Mac
  and Windows patterns and colors (C9, mini or globe bulbs). Turn them on from the menu, Settings > Lights, or the
  switch at the end of the bar. They rest when nothing moves, slow down on battery and hold still when the
  desktop's animations are off.
- **ClipBridge:** copy on one of your machines and paste on another: Macs, Windows PCs and Linux machines running
  ClipBridge. Copies go straight between your own machines, over your network or by Bluetooth, encrypted. Off until
  you turn it on in Settings > ClipBridge. Then a paperclip sits at the right end of the bar: point at it for the
  radar of your machines and the last transfer, click it for ClipBridge's own window (pairing, the machines in your
  group and every setting). It turns green while a copy from another machine is ready to paste. It needs
  `python3-cryptography` (apt installs it with BoostBar) and uses Bluetooth through BlueZ when it's there. While the
  standalone ClipBridge Beta app is running, ClipBridge in BoostBar stays off; it takes over the beta's group, so
  nothing has to be paired again.

## GNOME top bar (beta)

On GNOME 46 (Ubuntu 24.04), a GNOME Shell extension that comes with the .deb shows BoostBar in GNOME's own top bar:
googly eyes, the network graph, CPU, memory and CPU temperature, with BoostBar's menu on a click. It avoids the
floating bar's Wayland limits, and the eyes follow the pointer everywhere, Wayland included. The readings come from
the BoostBar app, so the app has to be running (the extension shows a dim "BoostBar" and a Start BoostBar item when
it isn't).

Turn it on:

```sh
gnome-extensions enable boostbar@macsboost.com
```

then log out and back in (Wayland), or press Alt+F2, type `r` and press Enter (X11). The Extensions app works too.
The first time it shows, the floating bar steps aside and the tray icon hides; "Show the Bar on the Desktop" in the
menu brings the floating bar back. Turn it off with `gnome-extensions disable boostbar@macsboost.com`; the floating
bar and tray icon come back, and work as before on every other desktop.

Not in the top bar yet: disk, battery, GPU, weather, alerts and the lights (they're on the floating bar and in the
menu). GNOME 42 (Ubuntu 22.04), 43 (Debian 12) and 45, 47 and later aren't supported yet: the extension is only
marked for the version it was tested on.

## Known limits of the beta

- **Wayland** (GNOME and KDE's default): the desktop decides where windows go, so the bar opens at the top right
  each time, may not stay above other windows, and the googly eyes only follow the pointer while it's over the bar.
  On X11 sessions all of that works and the bar remembers where you put it.
- Not yet: the screen saver pack, snow, the holiday lights' light stream and DMX, and hanging lights over windows.
- Hot corners need X11. On Wayland the holiday lights may not sit at the very top of the screen.
- Intel graphics don't publish how busy they are without root, so the GPU piece hides on Intel-only PCs.
- Updates: BoostBar tells you when a new .deb is out and opens its download. It doesn't install it for you.

## Build it yourself

From the repository root, with `python3-gi`, `python3-gi-cairo` and `gir1.2-gtk-3.0` installed:

```sh
python3 -m boostbar --selftest      # run from linux/
PYTHONPATH=linux python3 -m boostbar # run it without installing
linux/packaging/build-deb.sh         # writes build/linux/boostbar_<version>_amd64.deb
```

Settings live in `~/.config/boostbar/settings.json`. "Start BoostBar when I log in" adds
`~/.config/autostart/boostbar.desktop`.
