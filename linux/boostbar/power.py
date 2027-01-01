"""Keep awake and the screen saver controls.

Keep awake asks the desktop not to sleep (and, with "Keep the display on too", not to blank or lock the screen),
the polite way: GTK's inhibit (GNOME's session manager or the desktop portal), the freedesktop ScreenSaver inhibit
(KDE, Xfce, Cinnamon, MATE) and a systemd-logind sleep lock. Nothing needs root, and it all ends when BoostBar quits.
Keep Awake itself is remembered (the app saves it): it comes back on the next time BoostBar starts, until it is turned
off or its time runs out.

The screen saver controls start the desktop's own screen saver or lock, since Linux has no one screen saver."""
import os
import shutil
import subprocess
import time

DURATIONS = [('Indefinitely', None), ('15 Minutes', 15), ('30 Minutes', 30), ('1 Hour', 60), ('2 Hours', 120),
             ('4 Hours', 240), ('8 Hours', 480)]


def desktop():
    return (os.environ.get('XDG_CURRENT_DESKTOP') or os.environ.get('DESKTOP_SESSION') or '').lower()


def wayland():
    return os.environ.get('XDG_SESSION_TYPE') == 'wayland' or bool(os.environ.get('WAYLAND_DISPLAY'))


def _run(cmd):
    try:
        return subprocess.run(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5).returncode == 0
    except Exception:
        return False


def _dbus(bus_name, path, iface, method, args=None, reply='()'):
    from gi.repository import Gio, GLib
    try:
        bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)
        return bus.call_sync(bus_name, path, iface, method, args, GLib.VariantType.new(reply) if reply else None,
                             Gio.DBusCallFlags.NONE, 3000, None)
    except Exception:
        return None


def resume(on, until, now):
    """What a saved Keep Awake means now: (on, minutes left or None for "until I turn it off"). Off if it wasn't on,
    or its time ran out while BoostBar wasn't running."""
    if not on:
        return False, None
    if not until:
        return True, None
    try:
        left = float(until) - now
    except (TypeError, ValueError):
        return True, None
    return (True, left / 60) if left > 1 else (False, None)


class KeepAwake:
    def __init__(self, app):
        self.app = app
        self.until = None          # time.time() when it ends, or None for "until I turn it off"
        self.on = False
        self._gtk = None
        self._ss = None
        self._logind = None
        self.display = True

    def start(self, minutes=None, display=None):
        if display is not None:
            self.display = display
        self.stop(quiet=True)
        from gi.repository import Gtk
        flags = Gtk.ApplicationInhibitFlags.SUSPEND
        if self.display:
            flags = flags | Gtk.ApplicationInhibitFlags.IDLE
        try:
            self._gtk = self.app.inhibit(None, flags, 'BoostBar: Keep Awake') or None
        except Exception:
            self._gtk = None
        if self.display:
            from gi.repository import GLib
            for name, path in (('org.freedesktop.ScreenSaver', '/org/freedesktop/ScreenSaver'),
                               ('org.freedesktop.ScreenSaver', '/ScreenSaver')):
                r = _dbus(name, path, 'org.freedesktop.ScreenSaver', 'Inhibit',
                          GLib.Variant('(ss)', ('BoostBar', 'Keep Awake')), '(u)')
                if r is not None:
                    self._ss = (path, r.unpack()[0])
                    break
        if shutil.which('systemd-inhibit'):
            try:
                self._logind = subprocess.Popen(
                    ['systemd-inhibit', '--what=sleep', '--who=BoostBar',
                     '--why=Keep Awake', '--mode=block',
                     # holds the lock only while BoostBar runs, even if it is killed
                     'sh', '-c', 'while kill -0 %d 2>/dev/null; do sleep 5; done' % os.getpid()],
                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            except Exception:
                self._logind = None
        self.on = True
        self.until = time.time() + minutes * 60 if minutes else None

    def stop(self, quiet=False):
        if self._gtk:
            try:
                self.app.uninhibit(self._gtk)
            except Exception:
                pass
            self._gtk = None
        if self._ss:
            from gi.repository import GLib
            _dbus('org.freedesktop.ScreenSaver', self._ss[0], 'org.freedesktop.ScreenSaver', 'UnInhibit',
                  GLib.Variant('(u)', (self._ss[1],)), None)
            self._ss = None
        if self._logind:
            self._logind.terminate()
            self._logind = None
        self.on = False
        self.until = None

    def toggle(self):
        if self.on:
            self.stop()
        else:
            self.start()
        return self.on

    def tick(self):
        """Once a second: end a timed keep-awake when its time is up. True if it just ended."""
        if self.on and self.until and time.time() >= self.until:
            self.stop()
            return True
        return False

    def describe(self):
        if not self.on:
            return 'Off'
        if self.until:
            return 'On until ' + time.strftime('%-I:%M %p', time.localtime(self.until))
        return 'On'


def start_screensaver():
    """The desktop's own screen saver (most desktops lock with it)."""
    from gi.repository import GLib
    if _dbus('org.freedesktop.ScreenSaver', '/org/freedesktop/ScreenSaver', 'org.freedesktop.ScreenSaver',
             'SetActive', GLib.Variant('(b)', (True,)), '(b)') is not None:
        return True
    if _dbus('org.gnome.ScreenSaver', '/org/gnome/ScreenSaver', 'org.gnome.ScreenSaver',
             'SetActive', GLib.Variant('(b)', (True,)), None) is not None:
        return True
    for cmd in (['xdg-screensaver', 'activate'], ['xscreensaver-command', '-activate'],
                ['xfce4-screensaver-command', '--activate'], ['mate-screensaver-command', '--activate'],
                ['cinnamon-screensaver-command', '--activate']):
        if shutil.which(cmd[0]) and _run(cmd):
            return True
    return lock_screen()


def lock_screen():
    if shutil.which('loginctl') and _run(['loginctl', 'lock-session']):
        return True
    return bool(shutil.which('xdg-screensaver')) and _run(['xdg-screensaver', 'lock'])


def display_off():
    """Turn the screen off now (X11 only; Wayland desktops don't allow it)."""
    if not wayland() and shutil.which('xset'):
        return _run(['xset', 'dpms', 'force', 'off'])
    return False


def suspend():
    return bool(shutil.which('systemctl')) and _run(['systemctl', 'suspend'])


def open_screensaver_settings():
    """The desktop's own screen saver / screen lock settings."""
    d = desktop()
    tries = []
    if 'gnome' in d or 'unity' in d or 'budgie' in d:
        tries = [['gnome-control-center', 'privacy'], ['gnome-control-center', 'power']]
    elif 'kde' in d or 'plasma' in d:
        tries = [['systemsettings', 'kcm_screenlocker'], ['kcmshell6', 'kcm_screenlocker'], ['kcmshell5', 'screenlocker']]
    elif 'xfce' in d:
        tries = [['xfce4-screensaver-preferences'], ['xfce4-power-manager-settings']]
    elif 'cinnamon' in d:
        tries = [['cinnamon-settings', 'screensaver']]
    elif 'mate' in d:
        tries = [['mate-screensaver-preferences']]
    tries.append(['xscreensaver-settings'])
    tries.append(['xscreensaver-demo'])
    for cmd in tries:
        if shutil.which(cmd[0]):
            try:
                subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                return True
            except Exception:
                pass
    return False


def on_battery():
    import glob
    for p in glob.glob('/sys/class/power_supply/*'):
        try:
            t = open(os.path.join(p, 'type')).read().strip()
            if t == 'Mains' and open(os.path.join(p, 'online')).read().strip() == '1':
                return False
            if t == 'Battery' and open(os.path.join(p, 'status')).read().strip() == 'Discharging':
                return True
        except OSError:
            pass
    return False
