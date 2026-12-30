"""December 2026: the paperclip's states and the words that go with them, the same on every system.

The clip stands upright on a 24-point grid (y down), about 7 wide and 14 tall. Its outline and its slot never change;
what changes is how it is drawn:

    wire      today's clip, a line of 1.8: linked (ink), Bluetooth only (blue), not connected (45%)
    ready     the heavy clip: the outline filled, the inner loop left open. A copy is ready to paste
    filling   the dim wire, and over it the heavy clip from the bottom up, as far as a transfer has come
    bang      an amber "!" of the same height in the same slot: the last copy didn't go across

Nothing here needs GTK: a cairo context is passed in, and the words are plain functions.
"""

import math

GREEN_DARK, GREEN_LIGHT = (0x30 / 255, 0xD1 / 255, 0x58 / 255), (0x1F / 255, 0x9D / 255, 0x3A / 255)
AMBER_DARK, AMBER_LIGHT = (0xFF / 255, 0x9F / 255, 0x0A / 255), (0xC2 / 255, 0x5E / 255, 0x00 / 255)
TOP, BOTTOM = 2.75, 21.3             # the clip's ink on the grid, line width included
FILL_SPAN = 18.55


def green(light_bar=False):
    return GREEN_LIGHT if light_bar else GREEN_DARK


def amber(light_bar=False):
    return AMBER_LIGHT if light_bar else AMBER_DARK


def _round(cr):
    cr.set_line_cap(1)
    cr.set_line_join(1)


def _outer(cr):
    cr.move_to(8, 7.9)
    cr.line_to(8, 16.4)
    cr.arc_negative(12, 16.4, 4, math.pi, 0)
    cr.line_to(16, 6.4)
    cr.arc_negative(13.25, 6.4, 2.75, 0, math.pi)


def _inner(cr, top):
    cr.move_to(10.5, top)
    cr.line_to(10.5, 15.4)
    cr.arc_negative(12, 15.4, 1.5, math.pi, 0)
    cr.line_to(13.5, 8.9)


def wire(cr, rgba):
    """Today's clip."""
    cr.save()
    cr.set_source_rgba(*rgba)
    cr.set_line_width(1.8)
    _round(cr)
    _outer(cr)
    cr.line_to(10.5, 15.4)
    cr.arc_negative(12, 15.4, 1.5, math.pi, 0)
    cr.line_to(13.5, 8.9)
    cr.stroke()
    cr.restore()


def ready(cr, rgba, fraction=1.0):
    """The heavy clip, with the inner loop cut out of it (see-through, not painted in the bar's colour). With a
    fraction under 1, only the part below that height shows."""
    f = max(0.0, min(1.0, fraction))
    cr.save()
    cr.rectangle(0, BOTTOM - FILL_SPAN * f, 24, FILL_SPAN * f + 3)
    cr.clip()
    cr.push_group()
    cr.set_source_rgba(*rgba)
    cr.set_line_width(1.8)
    _round(cr)
    _outer(cr)
    cr.line_to(10.5, 7.9)
    cr.close_path()
    cr.fill_preserve()
    cr.stroke()
    cr.set_operator(0)               # CLEAR
    cr.set_line_width(1.5)
    _inner(cr, 8.6)
    cr.stroke()
    cr.pop_group_to_source()
    cr.paint()
    cr.restore()


def filling(cr, dim_rgba, fill_rgba, fraction):
    wire(cr, dim_rgba)
    ready(cr, fill_rgba, fraction)


def bang(cr, rgba):
    cr.save()
    cr.set_source_rgba(*rgba)
    cr.set_line_width(4)
    _round(cr)
    cr.move_to(12, 4.9)
    cr.line_to(12, 13.9)
    cr.stroke()
    cr.arc(12, 19, 2.25, 0, 2 * math.pi)
    cr.fill()
    cr.restore()


def state(paused, not_delivered, transfer, holds_copy, progress_beside=False):
    """Which drawing shows, when several apply: paused, didn't go across, a transfer, ready, then the link.
    `transfer` is None or (fraction, direction); it is None for one shorter than 0.3 s, and it doesn't fill the clip
    when its progress is shown beside it."""
    if paused:
        return "paused"
    if not_delivered:
        return "bang"
    if transfer is not None and not progress_beside:
        return "filling"
    if holds_copy:
        return "ready"
    return "wire"


# ---- the words --------------------------------------------------------------------------------------------------

def _names(names):
    names = list(names)
    if len(names) <= 2:
        return " and ".join(names)
    return f"{names[0]} and {len(names) - 1} more"


def not_delivered_text(nd, human):
    """The hover's first line when the last copy didn't go across: the reason, and what to do."""
    if not nd or not nd.get("peers"):
        return ""
    if nd.get("direction") == "in":
        return f"A copy from {nd['peers'][0]['name']} broke off before it arrived. Copy it again there."
    size = human(nd.get("size") or 0)
    why = {"too big for bluetooth": f"{size} is too big for Bluetooth. Put both on the same network.",
           "needs the network": "files this size need the network. Put both on the same network.",
           "over the limit": f"{size} is over the copy limit. Raise it in ClipBridge's settings.",
           "failed": "the transfer broke off. Copy it again.",
           "gone": "it isn't connected now. It gets the copy if it is back within 2 minutes."}
    order = []
    for p in nd["peers"]:
        if p["why"] not in order:
            order.append(p["why"])
    out = []
    for w in order[:2]:
        who = [p["name"] for p in nd["peers"] if p["why"] == w]
        tail = why.get(w, w + ".")
        if len(who) > 1:
            tail = tail.replace("it isn't", "they aren't").replace("It gets the copy if it is", "They get the copy if they are")
        out.append(f"Didn't reach {', '.join(who)}: {tail}")
    if len(order) > 2:
        out.append(f"and {len(order) - 2} more")
    return " ".join(out)


def older_text(offer):
    """December 2026 (section 9b): the line for a copy older than 2 minutes that another machine still holds:
    "Copied 6 min ago on Office PC"."""
    if not offer:
        return ""
    return f"Copied {max(1, int(offer.get('age', 0) // 60))} min ago on {offer.get('name', 'another machine')}"


def linked_text(kinds):
    """The line above the radar: how many machines are linked, and who is missing. `kinds` is the engine's
    link_kinds(): (id, name, by Bluetooth, by network)."""
    kinds = list(kinds)
    n = len(kinds)
    up = sum(1 for k in kinds if k[2] or k[3])
    away = [k[1] for k in kinds if not (k[2] or k[3])]
    if n == 0:
        return "On"
    s = f"On \u00b7 {up} of {n} linked"
    if away and up:
        s += f" \u00b7 {_names(away)} away"
    return s


class Looking:
    """The "!" goes once the person looks at the words; the words stay for as long as they keep looking (the screen
    asks for them again at least every 3 seconds), and for 2 minutes at most."""

    def __init__(self):
        self.text, self.at, self.since = "", 0.0, 0.0

    def words(self, engine, human, now):
        nd = engine.not_delivered()
        if nd:
            self.text, self.at, self.since = not_delivered_text(nd, human), now, now
            engine.not_delivered_seen()
        elif self.text and now - self.at < 3.0 and now - self.since < 120.0:
            self.at = now
        else:
            self.text = ""
        return self.text
