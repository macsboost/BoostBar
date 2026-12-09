# BoostBar for Linux (beta)

The Linux edition of BoostBar, for Debian and Ubuntu on 64-bit Intel and AMD PCs (amd64). It's a beta: it runs, but
it's had far less use than the Mac and Windows apps.

## Install

Download `boostbar_<version>_amd64.deb` and install it with apt, which also installs what it needs:

```sh
sudo apt install ./boostbar_*_amd64.deb
```

Then open **BoostBar** from the app menu. Tested in CI on Debian 12, Ubuntu 22.04 and Ubuntu 24.04.

On GNOME (Debian's default desktop), the tray icon needs the AppIndicator extension:
`sudo apt install gnome-shell-extension-appindicator`, then log out and back in. KDE, Xfce, Cinnamon, MATE and
Ubuntu's own GNOME show it without anything extra. Without a tray, the bar on the desktop still works and has the menu.

## What it shows

Linux desktops don't let an app draw inside the top bar or the taskbar, so BoostBar puts its bar in a small window that
floats above the others. Drag it anywhere, click it for the menu, and point at a piece for its chart:

- googly eyes that watch the pointer
- network graph (upload above the line, download below)
- disk lights (reading, writing)
- battery (laptops)
- CPU (user and system), GPU (AMD, or NVIDIA with `nvidia-smi`), memory
- CPU temperature
- weather from Open-Meteo, for a city or US ZIP code you type in Settings (BoostBar never looks up where you are)

The tray icon shows three little bars (CPU, memory, network) and, next to it, the readout you pick in Settings.

## Known limits of the beta

- **Wayland** (GNOME and KDE's default): the desktop decides where windows go, so the bar opens at the top right
  each time, may not stay above other windows, and the googly eyes only follow the pointer while it's over the bar.
  On X11 sessions all of that works and the bar remembers where you put it.
- No screen savers, holiday lights, alerts, hot corners or keep-awake yet.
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
