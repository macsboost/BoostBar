// BoostBar in GNOME's top bar (beta, GNOME 46).
//
// This only draws. The BoostBar app (linux/boostbar) samples everything once a second and sends the readings over
// the session bus (com.macsboost.boostbar.Bar1, see linux/boostbar/dbus_api.py); the menu's actions go back the
// same way. When the app isn't running, the top bar shows a dim "BoostBar" and a menu that can start it.
//
// The googly eyes aim at the pointer themselves: the Shell can see it everywhere, Wayland included, which the app
// can't. Blinks are animated here; the app's startle (an alert) comes with the readings.

import GObject from 'gi://GObject';
import GLib from 'gi://GLib';
import Gio from 'gi://Gio';
import St from 'gi://St';
import Clutter from 'gi://Clutter';
import Pango from 'gi://Pango';
import PangoCairo from 'gi://PangoCairo';

import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';
import * as Main from 'resource:///org/gnome/shell/ui/main.js';
import * as PanelMenu from 'resource:///org/gnome/shell/ui/panelMenu.js';
import * as PopupMenu from 'resource:///org/gnome/shell/ui/popupMenu.js';

const BUS_NAME = 'com.macsboost.boostbar';
const PATH = '/com/macsboost/boostbar';
const IFACE = 'com.macsboost.boostbar.Bar1';
const DESKTOP_ID = 'com.macsboost.boostbar.desktop';

// the drawing's own units; it is scaled to the top bar's height
const H = 22;
const WIDTHS = {eyes: 28, network: 42, cpu: 32, memory: 26, temperature: 32};
const ORDER = ['eyes', 'network', 'cpu', 'memory', 'temperature'];
const GAP = 5;
const PAD = 2;

const UP = [1.0, 0.36, 0.33];
const DOWN = [0.33, 0.86, 0.40];
const USER = [0.33, 0.86, 0.40];
const SYSTEM = [1.0, 0.36, 0.33];
const MEMORY = [0.72, 0.52, 0.98];

function fmtRate(n) {
    n = n || 0;
    for (const unit of ['B', 'KB', 'MB', 'GB']) {
        if (n < 1000 || unit === 'GB')
            return `${unit === 'B' || n >= 100 ? n.toFixed(0) : n.toFixed(1)} ${unit}/s`;
        n /= 1000;
    }
    return '';
}

function text(cr, s, x, y, size, rgba, bold = true, align = 'left', w = 0) {
    const layout = PangoCairo.create_layout(cr);
    layout.set_font_description(Pango.FontDescription.from_string(`Sans ${bold ? 'Bold ' : ''}${size}px`));
    layout.set_text(s, -1);
    const [, logical] = layout.get_pixel_extents();
    if (align === 'center')
        x += (w - logical.width) / 2;
    else if (align === 'right')
        x += w - logical.width;
    cr.setSourceRGBA(...rgba);
    cr.moveTo(x, y - logical.height / 2);
    PangoCairo.show_layout(cr, layout);
}

function label(cr, s, x, y, h) {
    const step = h / (s.length + 0.2);
    for (let i = 0; i < s.length; i++)
        text(cr, s[i], x, y + step * (i + 0.6), 5, [1, 1, 1, 0.55], true, 'center', 5);
}

const BoostBarButton = GObject.registerClass(
class BoostBarButton extends PanelMenu.Button {
    _init(ext) {
        super._init(0.5, 'BoostBar', false);
        this._ext = ext;
        this._data = null;        // the app's last readings, or null when it isn't running
        this._pointer = null;     // [x, y] in the drawing's units
        this._blinkUntil = 0;
        this._nextBlink = GLib.get_monotonic_time() + 4e6;
        this.add_style_class_name('boostbar-button');
        this._area = new St.DrawingArea({style_class: 'boostbar-area', y_align: Clutter.ActorAlign.CENTER});
        this._area.connect('repaint', area => this._repaint(area));
        this.add_child(this._area);
        this._buildMenu();
    }

    get _scale() {
        // fill the top bar's height, less a little air
        const panelH = Main.panel.height || 32;
        const sf = St.ThemeContext.get_for_stage(global.stage).scale_factor;
        return Math.max(0.8, (panelH - 6 * sf) / H);
    }

    _pieces() {
        if (!this._data)
            return [];
        const out = [];
        let x = PAD;
        for (const k of ORDER) {
            if (!this._data.show?.[k])
                continue;
            if (k === 'temperature' && this._data.temperature?.c == null)
                continue;
            out.push([k, x, WIDTHS[k]]);
            x += WIDTHS[k] + GAP;
        }
        return out;
    }

    _logicalWidth() {
        const p = this._pieces();
        if (!p.length)
            return 62;          // room for "BoostBar"
        const [, x, w] = p[p.length - 1];
        return x + w + PAD;
    }

    _resize() {
        const s = this._scale;
        const w = Math.round(this._logicalWidth() * s), h = Math.round(H * s);
        if (this._area.width !== w || this._area.height !== h)
            this._area.set_size(w, h);
        this._area.queue_repaint();
    }

    setData(d) {
        this._data = d;
        this._resize();
        this._updateMenu();
    }

    // Called by the extension a few times a second: aim the eyes and blink. True if something changed.
    tickEyes() {
        if (!this._data?.show?.eyes)
            return false;
        const now = GLib.get_monotonic_time();
        let changed = false;
        if (now >= this._nextBlink) {
            this._blinkUntil = now + 140000;
            this._nextBlink = now + 3e6 + Math.random() * 5e6;
        }
        const closed = now < this._blinkUntil;
        if (closed !== this._closed) {
            this._closed = closed;
            changed = true;
        }
        const [px, py] = global.get_pointer();
        const [ax, ay] = this._area.get_transformed_position();
        const s = this._scale;
        const p = [(px - ax) / s, (py - ay) / s];
        if (!this._pointer || Math.abs(p[0] - this._pointer[0]) > 0.5 || Math.abs(p[1] - this._pointer[1]) > 0.5) {
            this._pointer = p;
            changed = true;
        }
        if (changed)
            this._area.queue_repaint();
        return changed;
    }

    // -- drawing --------------------------------------------------------------------------------------------------

    _repaint(area) {
        const cr = area.get_context();
        try {
            const s = this._scale;
            cr.scale(s, s);
            if (!this._data) {
                text(cr, 'BoostBar', 0, H / 2, 11, [1, 1, 1, 0.45], true, 'center', this._logicalWidth());
                return;
            }
            for (const [k, x, w] of this._pieces()) {
                cr.save();
                this[`_draw_${k}`](cr, x, 2, w, H - 4);
                cr.restore();
            }
            if (this._data.alerts?.length) {
                cr.arc(3, 3, 2.6, 0, 2 * Math.PI);
                cr.setSourceRGBA(1.0, 0.23, 0.19, 1);
                cr.fill();
            }
        } catch (e) {
            logError(e, 'BoostBar: drawing');
        } finally {
            cr.$dispose();
        }
    }

    // Red veins from the rim toward the pupil, as in the app's own bar.
    _veins(cr, cx, cy, r, i) {
        cr.setSourceRGBA(0.85, 0.07, 0.10, 0.85);
        (i === 0 ? [0.25, 1.9, 3.3, 4.6, 5.6] : [0.9, 2.6, 3.9, 5.0, 6.0]).forEach((a, k) => {
            const c = Math.cos(a), s = Math.sin(a);
            const ex = cx + c * r * 0.8, ey = cy + s * r, nx = cx + c * r * 0.27, ny = cy + s * r * 0.34;
            const wig = (k % 2 === 0 ? 1 : -1) * r * 0.19;
            cr.setLineWidth(0.6);
            cr.moveTo(ex, ey);
            cr.curveTo((ex * 2 + nx) / 3 - s * wig, (ey * 2 + ny) / 3 + c * wig,
                (ex + nx * 2) / 3 + s * wig, (ey + ny * 2) / 3 - c * wig, nx, ny);
            cr.stroke();
            if (k % 2 === 0) {
                const mx = (ex + nx) / 2, my = (ey + ny) / 2;
                cr.setLineWidth(0.45);
                cr.moveTo(mx, my);
                cr.lineTo(mx + Math.cos(a + 0.9) * r * 0.22, my + Math.sin(a + 0.9) * r * 0.28);
                cr.stroke();
            }
        });
    }

    _draw_eyes(cr, x, y, w, h) {
        const alarmed = this._data.eyes?.alarmed;
        const red = Boolean(this._data.keep_awake) && !this._closed;   // bloodshot whenever Keep Awake is on
        const r = h / 2;
        for (const i of [0, 1]) {
            const cx = x + r + i * (w - 2 * r), cy = y + h / 2;
            cr.save();
            cr.translate(cx, cy);
            cr.scale(0.8, 1);
            cr.arc(0, 0, r, 0, 2 * Math.PI);
            cr.restore();
            cr.setSourceRGBA(1, red ? 0.8 : 1, red ? 0.8 : 1, 1);
            cr.fillPreserve();
            cr.setSourceRGBA(red ? 0.6 : 0, red ? 0.05 : 0, red ? 0.08 : 0, red ? 1 : 0.8);
            cr.setLineWidth(0.8);
            cr.stroke();
            if (red)
                this._veins(cr, cx, cy, r, i);
            if (this._closed) {
                cr.setSourceRGBA(0.2, 0.2, 0.2, 1);
                cr.setLineWidth(1.4);
                cr.moveTo(cx - r * 0.7, cy);
                cr.lineTo(cx + r * 0.7, cy);
                cr.stroke();
                continue;
            }
            let dx = 0, dy = 0.1;
            if (alarmed) {
                dx = dy = 0;
                cr.save();
                cr.translate(cx, cy);
                cr.scale(0.8, 1);
                cr.arc(0, 0, r - 0.6, 0, 2 * Math.PI);
                cr.restore();
                cr.setSourceRGBA(0.85, 0.1, 0.12, 1);
                cr.setLineWidth(1.2);
                cr.stroke();
            } else if (this._pointer) {
                const ex = this._pointer[0] - cx, ey = this._pointer[1] - cy;
                const d = Math.hypot(ex, ey);
                if (d > 1) {
                    const k = Math.min(1, d / 60);
                    dx = ex / d * k;
                    dy = ey / d * k;
                }
            }
            const px = cx + dx * r * 0.42, py = cy + dy * r * 0.5;
            cr.arc(px, py, r * (alarmed ? 0.24 : 0.42), 0, 2 * Math.PI);
            cr.setSourceRGBA(0.05, 0.05, 0.05, 1);
            cr.fill();
            cr.arc(px - r * 0.13, py - r * 0.16, r * 0.12, 0, 2 * Math.PI);
            cr.setSourceRGBA(1, 1, 1, 0.9);
            cr.fill();
        }
    }

    _draw_network(cr, x, y, w, h) {
        const n = this._data.network;
        label(cr, 'NET', x, y, h);
        const gx = x + 6, gw = w - 6, mid = y + h / 2;
        const hist = (n.history || []).slice(-Math.floor(gw));
        const peak = n.peak || 1;
        cr.setLineWidth(1);
        hist.forEach(([up, down], i) => {
            const px = gx + gw - hist.length + i + 0.5;
            const hu = Math.min(1, up / peak) * (h / 2 - 1), hd = Math.min(1, down / peak) * (h / 2 - 1);
            if (hu > 0.3) {
                cr.setSourceRGBA(...UP, 1);
                cr.moveTo(px, mid - 0.5);
                cr.lineTo(px, mid - 0.5 - hu);
                cr.stroke();
            }
            if (hd > 0.3) {
                cr.setSourceRGBA(...DOWN, 1);
                cr.moveTo(px, mid + 0.5);
                cr.lineTo(px, mid + 0.5 + hd);
                cr.stroke();
            }
        });
        cr.setSourceRGBA(1, 1, 1, 0.35);
        cr.setLineWidth(0.6);
        cr.moveTo(gx, mid);
        cr.lineTo(gx + gw, mid);
        cr.stroke();
    }

    _draw_cpu(cr, x, y, w, h) {
        const c = this._data.cpu;
        label(cr, 'CPU', x, y, h);
        const gx = x + 6, gw = w - 6;
        cr.setSourceRGBA(1, 1, 1, 0.08);
        cr.rectangle(gx, y, gw, h);
        cr.fill();
        const hist = (c.history || []).slice(-Math.floor(gw));
        hist.forEach(([user, system], i) => {
            const px = gx + gw - hist.length + i;
            let stack = 0;
            for (const [part, col] of [[user, USER], [system, SYSTEM]]) {
                const ph = part * h;
                cr.setSourceRGBA(...col, 1);
                cr.rectangle(px, y + h - stack - ph, 1, ph);
                cr.fill();
                stack += ph;
            }
        });
        text(cr, `${Math.round(c.total * 100)}`, gx, y + 5, 8, [1, 1, 1, 0.92], true, 'right', gw - 1);
    }

    _draw_memory(cr, x, y, w, h) {
        const f = this._data.memory.fraction;
        label(cr, 'MEM', x, y, h);
        const gx = x + 6, gw = w - 6;
        cr.setSourceRGBA(1, 1, 1, 0.08);
        cr.rectangle(gx, y, gw, h);
        cr.fill();
        cr.setSourceRGBA(...(f >= 0.85 ? [0.98, 0.26, 0.24] : MEMORY), 1);
        cr.rectangle(gx, y + h * (1 - f), gw, h * f);
        cr.fill();
        text(cr, `${Math.round(f * 100)}`, gx, y + 5, 8, [1, 1, 1, 0.95], true, 'right', gw - 1);
    }

    _draw_temperature(cr, x, y, w, h) {
        const t = this._data.temperature;
        const c = t.c;
        const rgba = c >= 90 ? [0.98, 0.26, 0.24, 1] : c >= 75 ? [0.99, 0.80, 0.16, 1] : [1, 1, 1, 1];
        text(cr, t.text || '--', x, y + h / 2, 11, rgba, true, 'center', w);
    }

    // -- the menu ---------------------------------------------------------------------------------------------------

    _buildMenu() {
        const m = this.menu;
        this._status = new PopupMenu.PopupMenuItem('', {reactive: false});
        this._readouts = ['cpu', 'memory', 'network', 'temperature'].map(() => {
            const it = new PopupMenu.PopupMenuItem('', {reactive: false});
            m.addMenuItem(it);
            return it;
        });
        m.addMenuItem(this._status);
        this._start = new PopupMenu.PopupMenuItem('Start BoostBar');
        this._start.connect('activate', () => this._launch());
        m.addMenuItem(this._start);
        this._sep1 = new PopupMenu.PopupSeparatorMenuItem();
        m.addMenuItem(this._sep1);
        this._switches = {};
        for (const [key, title] of [['keep_awake', 'Keep Awake'], ['lights', 'Holiday Lights'],
            ['desktop_bar', 'Show the Bar on the Desktop']]) {
            const it = new PopupMenu.PopupSwitchMenuItem(title, false);
            it.connect('toggled', () => this._ext.action(key));
            m.addMenuItem(it);
            this._switches[key] = it;
        }
        this._actions = [];
        this._actions.push(new PopupMenu.PopupSeparatorMenuItem());
        for (const [key, title] of [['screensaver', 'Start Screen Saver'], ['lock', 'Lock Screen'], [null, null],
            ['settings', 'Settings…'], ['check_updates', 'Check for Updates…'], ['about', 'About BoostBar'],
            ['tip_jar', 'Buy Mac an Energy Drink…'], [null, null], ['quit', 'Quit BoostBar']]) {
            if (!key) {
                this._actions.push(new PopupMenu.PopupSeparatorMenuItem());
                continue;
            }
            const it = new PopupMenu.PopupMenuItem(title);
            it.connect('activate', () => this._ext.action(key));
            this._actions.push(it);
        }
        for (const it of this._actions)
            m.addMenuItem(it);
        this._updateMenu();
    }

    _updateMenu() {
        const d = this._data;
        const running = !!d;
        this._status.label.text = running ? '' : "BoostBar isn't running";
        this._status.visible = !running;
        this._start.visible = !running;
        for (const it of [...this._readouts, this._sep1, ...Object.values(this._switches), ...this._actions])
            it.visible = running;
        if (!running)
            return;
        const mem = d.memory;
        const lines = [
            `CPU  ${Math.round(d.cpu.total * 100)}%`,
            `Memory  ${(mem.used / 1e9).toFixed(1)} of ${(mem.total / 1e9).toFixed(1)} GB`,
            `Network  up ${fmtRate(d.network.up)}, down ${fmtRate(d.network.down)}`,
            d.temperature?.text ? `Temperature  ${d.temperature.text}` : null,
        ];
        lines.forEach((l, i) => {
            this._readouts[i].visible = !!l;
            if (l)
                this._readouts[i].label.text = l;
        });
        for (const [key, value] of [['keep_awake', d.keep_awake], ['lights', d.lights_on], ['desktop_bar', d.desktop_bar]]) {
            const it = this._switches[key];
            if (it.state !== value)
                it.setToggleState(value);
        }
    }

    _launch() {
        const info = Gio.DesktopAppInfo.new(DESKTOP_ID);
        try {
            if (info)
                info.launch([], null);
        } catch (e) {
            logError(e, 'BoostBar: starting the app');
        }
    }
});

export default class BoostBarExtension extends Extension {
    enable() {
        this._button = new BoostBarButton(this);
        Main.panel.addToStatusArea(this.uuid, this._button, 0, 'right');
        this._button.setData(null);     // sized once it's in the top bar (theme lookups need the stage)
        const bus = Gio.DBus.session;
        this._signal = bus.signal_subscribe(BUS_NAME, IFACE, 'Readings', PATH, null, Gio.DBusSignalFlags.NONE,
            (_c, _sender, _path, _iface, _name, params) => this._readings(params.deepUnpack()[0]));
        this._watch = Gio.bus_watch_name(Gio.BusType.SESSION, BUS_NAME, Gio.BusNameWatcherFlags.NONE,
            () => this._appeared(), () => this._vanished());
        this._stillTicks = 0;
        this._scheduleEyes(100);
    }

    disable() {
        // say goodbye so the app brings its own bar back, then stop every timer and watch
        if (this._running)
            this._call('Goodbye', new GLib.Variant('(s)', ['gnome-shell']));
        if (this._hello)
            GLib.Source.remove(this._hello);
        if (this._eyes)
            GLib.Source.remove(this._eyes);
        this._hello = this._eyes = null;
        if (this._watch)
            Gio.bus_unwatch_name(this._watch);
        if (this._signal)
            Gio.DBus.session.signal_unsubscribe(this._signal);
        this._watch = this._signal = null;
        this._running = false;
        this._button?.destroy();
        this._button = null;
    }

    action(name) {
        this._call('Action', new GLib.Variant('(s)', [name]));
    }

    _call(method, params, done = null) {
        Gio.DBus.session.call(BUS_NAME, PATH, IFACE, method, params, null, Gio.DBusCallFlags.NONE, 3000, null,
            (bus, res) => {
                try {
                    const reply = bus.call_finish(res);
                    done?.(reply);
                } catch (e) {
                    // the app went away mid-call: the name watch takes care of it
                }
            });
    }

    _appeared() {
        this._running = true;
        const hello = () => this._call('Hello', new GLib.Variant('(s)', ['gnome-shell']));
        hello();
        // every 10 s, so the app knows the top bar is still showing it
        this._hello = GLib.timeout_add_seconds(GLib.PRIORITY_DEFAULT, 10, () => {
            hello();
            return GLib.SOURCE_CONTINUE;
        });
        this._call('GetReadings', null, reply => this._readings(reply.deepUnpack()[0]));
    }

    _vanished() {
        this._running = false;
        if (this._hello)
            GLib.Source.remove(this._hello);
        this._hello = null;
        this._button?.setData(null);
    }

    _readings(json) {
        try {
            const d = JSON.parse(json);
            if (d.v === 1)
                this._button?.setData(d);
        } catch (e) {
            logError(e, 'BoostBar: readings');
        }
    }

    // the eyes: 10 looks a second while the pointer moves, then 2 a second once it has been still for 5 s
    _scheduleEyes(ms) {
        if (this._eyes)
            GLib.Source.remove(this._eyes);
        this._eyesMs = ms;
        this._eyes = GLib.timeout_add(GLib.PRIORITY_DEFAULT, ms, () => {
            const moved = this._button?.tickEyes();
            this._stillTicks = moved ? 0 : this._stillTicks + 1;
            const want = this._stillTicks > 50 ? 500 : 100;
            if (want !== this._eyesMs) {
                this._eyes = null;
                this._scheduleEyes(want);
                return GLib.SOURCE_REMOVE;
            }
            return GLib.SOURCE_CONTINUE;
        });
    }
}
