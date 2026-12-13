"""The "BoostBar x.y.z is available" window, laid out like the Mac's: the title, the version you have, the release
notes wrapped to the window's width (scrolling only when they're long), how to install it, and the buttons along the
bottom. Its contents are built by content(), which the UI snapshots draw too."""
import gi

gi.require_version('Gtk', '3.0')
from gi.repository import Gtk, Pango  # noqa: E402

WIDTH_CHARS = 62          # about 440 pixels of body text


def _label(text, markup=False, dim=False, selectable=False):
    l = Gtk.Label(xalign=0, yalign=0)
    if markup:
        l.set_markup(text)
    else:
        l.set_text(text)
    l.set_line_wrap(True)
    l.set_line_wrap_mode(Pango.WrapMode.WORD_CHAR)
    l.set_max_width_chars(WIDTH_CHARS)
    l.set_width_chars(WIDTH_CHARS)
    l.set_selectable(selectable)
    if dim:
        l.get_style_context().add_class('dim-label')
    return l


def content(version, mine, notes, apt_command=None, has_deb=False):
    """The window's text, top to bottom, as one box."""
    from gi.repository import GLib
    box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=0)
    box.pack_start(_label('<span size="x-large" weight="bold">BoostBar %s is available</span>' % GLib.markup_escape_text(version), markup=True), False, False, 0)
    sub = _label('You have %s.' % mine, dim=True)
    sub.set_margin_top(4)
    box.pack_start(sub, False, False, 0)
    if notes:
        body = _label(notes, selectable=True)
        body.set_can_focus(False)
        if len(notes) > 500:                # a long set scrolls in a box about 12 lines tall
            sw = Gtk.ScrolledWindow()
            sw.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
            sw.set_min_content_height(220)
            sw.add(body)
            sw.set_margin_top(14)
            box.pack_start(sw, False, False, 0)
        else:
            body.set_margin_top(14)
            box.pack_start(body, False, False, 0)
    if apt_command:
        how = _label('BoostBar came from its apt repository, so apt updates it. Run this in a terminal:')
        how.set_margin_top(14)
        box.pack_start(how, False, False, 0)
        frame = Gtk.Frame()
        frame.set_margin_top(6)
        cmd = Gtk.Label(xalign=0)
        cmd.set_markup('<tt>%s</tt>' % GLib.markup_escape_text(apt_command))
        cmd.set_selectable(True)
        cmd.set_can_focus(False)
        cmd.set_line_wrap(True)
        cmd.set_line_wrap_mode(Pango.WrapMode.CHAR)
        cmd.set_max_width_chars(WIDTH_CHARS)
        for side in ('top', 'bottom', 'start', 'end'):
            getattr(cmd, 'set_margin_' + side)(8)
        frame.add(cmd)
        box.pack_start(frame, False, False, 0)
    elif has_deb:
        how = _label('Download the .deb, then open it (or run: sudo apt install ./boostbar_*.deb).')
        how.set_margin_top(14)
        box.pack_start(how, False, False, 0)
    return box


def run(parent_app, rel, mine, apt_command):
    """Shows the window; returns True for the main button (Copy Command or Download), False for Later."""
    d = Gtk.Dialog(title='BoostBar Update', modal=True)
    d.set_resizable(False)
    d.set_position(Gtk.WindowPosition.CENTER)
    area = d.get_content_area()
    area.set_border_width(0)
    inner = content(rel['version'], mine, rel.get('notes') or '', apt_command if rel.get('apt') else None, rel.get('has_deb'))
    for side in ('top', 'start', 'end'):
        getattr(inner, 'set_margin_' + side)(20)
    inner.set_margin_bottom(8)
    area.pack_start(inner, True, True, 0)
    d.add_button('Later', Gtk.ResponseType.CANCEL)
    d.add_button('Copy Command' if rel.get('apt') else 'Download', Gtk.ResponseType.OK)
    d.set_default_response(Gtk.ResponseType.OK)
    actions = d.get_action_area() if hasattr(d, 'get_action_area') else None
    if actions is not None:
        actions.set_border_width(12)
    d.show_all()
    r = d.run()
    d.destroy()
    return r == Gtk.ResponseType.OK
