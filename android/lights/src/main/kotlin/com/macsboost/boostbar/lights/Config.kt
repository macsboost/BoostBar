// BoostBar for Android. Copyright (c) 2026 Mac McAlpine / MacsBoost. MIT License (see the LICENSE file at the top).
package com.macsboost.boostbar.lights

/** What shows in one place (the home screen, over other apps, or the lock screen). */
class Pieces(
    var lights: Int = 1,              // 0 off, 1 a string along the top, 2 all round
    var bottom: Boolean = false,      // all round includes the bottom edge (off by default: it crosses the dock)
    var wires: Boolean = true,        // the string swags and the bulbs hang from it; off: bulbs sit at the edge
    var snow: Boolean = false,
    var sw: Boolean = false,          // the mini wall switch in the bar
    var eyes: Boolean = false,
    var net: Int = 0,                 // 0 off, 1 time chart, 2 slim bar
    var cpu: Int = 0,                 // 0 off, 1 bar graph (a bar per core), 2 slim chart, 3 boost gauge
    var brightness: Double = 1.0,
    var clip: Boolean = false         // ClipBridge's paperclip in the bar
) {
    fun copy() = Pieces(lights, bottom, wires, snow, sw, eyes, net, cpu, brightness, clip)
    val bar get() = sw || eyes || net != 0 || cpu != 0 || clip
    val anything get() = lights != 0 || snow || bar
}

enum class Place { home, apps, lock }

/** Every setting of the lights. Kept as plain text pairs so any store can hold it. */
class LightsConfig {
    var power = true                                   // the light switch: bulbs lit (snow goes with them)
    var home = Pieces(lights = 2, snow = true, sw = true, eyes = true, net = 1, cpu = 1)
    var apps = Pieces(lights = 0, net = 0)             // nothing over other apps until the person chooses it
    var lock = Pieces(lights = 1)
    var lockSame = true                                // the lock screen: the home lights, dimmer, no eyes or meters
    var pattern = LightPattern.cycle
    var palette = LightPalette.classic
    var speed = 0.5
    var intensity = 0.7
    var bells = true                                   // sleigh bells on a hard shake
    var bellSound = "ad"                               // "ad" (the bells with the ClipBridge line), "bells", or "custom"
    var bellName = ""                                  // the custom sound's file name, to show
    var barSize = 1.0                                  // the bar's size, 0.6 ... 1.8 of normal
    var bulb = BulbType.c9                             // the kind of bulb (the desktop's list, in its order)
    var charging = true                                // the charging animations
    var sync = true                                    // keep the lights in step with the person's other machines
    var hideUntil = 0L                                 // over apps: hidden until this time (ms), "Hide for an hour"

    fun of(p: Place): Pieces = when (p) {
        Place.home -> home
        Place.apps -> apps
        Place.lock -> if (lockSame) home.copy().also { it.sw = false; it.eyes = false; it.net = 0; it.cpu = 0; it.clip = false; it.brightness = home.brightness * 0.6 } else lock
    }

    /** The ready-made looks: everything for the home screen in one tap. */
    fun applyLook(name: String) {
        home = when (name) {
            "classic" -> Pieces(lights = 1, sw = true)
            "full" -> Pieces(lights = 2, snow = true, sw = true, eyes = true, net = 1, cpu = 1)
            "quiet" -> Pieces(lights = 1, wires = false, sw = true, brightness = 0.6)
            "meters" -> Pieces(lights = 0, sw = false, eyes = true, net = 1, cpu = 1)
            else -> return
        }
        if (name == "quiet") { pattern = LightPattern.steady; palette = LightPalette.warm }
        else if (pattern == LightPattern.steady && palette == LightPalette.warm) { pattern = LightPattern.cycle; palette = LightPalette.classic }
    }

    fun toMap(): Map<String, String> {
        val m = LinkedHashMap<String, String>()
        m["power"] = power.toString(); m["lockSame"] = lockSame.toString()
        m["pattern"] = pattern.name; m["palette"] = palette.name
        m["speed"] = speed.toString(); m["intensity"] = intensity.toString()
        m["bells"] = bells.toString(); m["charging"] = charging.toString(); m["sync"] = sync.toString(); m["hideUntil"] = hideUntil.toString()
        m["bellSound"] = bellSound; m["bellName"] = bellName; m["barSize"] = barSize.toString(); m["bulb"] = bulb.name
        for ((k, p) in listOf("home" to home, "apps" to apps, "lock" to lock))
            m[k] = listOf(p.lights, if (p.bottom) 1 else 0, if (p.wires) 1 else 0, if (p.snow) 1 else 0, if (p.sw) 1 else 0,
                if (p.eyes) 1 else 0, p.net, p.cpu, Math.round(p.brightness * 100), if (p.clip) 1 else 0).joinToString(",")
        return m
    }

    companion object {
        fun fromMap(m: Map<String, String>): LightsConfig {
            val c = LightsConfig()
            fun b(k: String, d: Boolean) = m[k]?.let { it == "true" } ?: d
            fun pieces(k: String, d: Pieces): Pieces {
                val a = m[k]?.split(",")?.mapNotNull { it.trim().toIntOrNull() } ?: return d
                if (a.size < 9) return d
                return Pieces(a[0].coerceIn(0, 2), a[1] == 1, a[2] == 1, a[3] == 1, a[4] == 1, a[5] == 1, a[6].coerceIn(0, 2), a[7].coerceIn(0, 3), (a[8] / 100.0).coerceIn(0.1, 1.0), a.getOrNull(9) == 1)
            }
            c.power = b("power", c.power); c.lockSame = b("lockSame", c.lockSame)
            c.pattern = LightPattern.values().firstOrNull { it.name == m["pattern"] } ?: c.pattern
            c.palette = LightPalette.values().firstOrNull { it.name == m["palette"] } ?: c.palette
            c.speed = m["speed"]?.toDoubleOrNull()?.coerceIn(0.0, 1.0) ?: c.speed
            c.intensity = m["intensity"]?.toDoubleOrNull()?.coerceIn(0.1, 1.0) ?: c.intensity
            c.bells = b("bells", c.bells); c.charging = b("charging", c.charging); c.sync = b("sync", c.sync)
            c.hideUntil = m["hideUntil"]?.toLongOrNull() ?: 0L
            c.bellSound = m["bellSound"]?.takeIf { it == "ad" || it == "bells" || it == "custom" } ?: c.bellSound
            c.bellName = m["bellName"] ?: ""
            c.barSize = m["barSize"]?.toDoubleOrNull()?.coerceIn(0.6, 1.8) ?: c.barSize
            c.bulb = BulbType.values().firstOrNull { it.name == m["bulb"] } ?: c.bulb
            c.home = pieces("home", c.home); c.apps = pieces("apps", c.apps); c.lock = pieces("lock", c.lock)
            return c
        }
    }
}

/** What the meters and the eyes are fed. All plain numbers, so the drawing needs nothing from Android. */
class Readings {
    var cores = FloatArray(0)                    // each core's speed, 0...1
    val cpuHistory = FloatArray(40)              // the average, oldest first
    val up = FloatArray(40)                      // network rates, 0...1 on the meter's own scale, oldest first
    val down = FloatArray(40)
    var online = 0                               // 0 online, 1 a sign-in page (network but no internet), 2 no internet
    var lookX = 0f                               // where the eyes look, -1...1
    var lookY = 0f
    var armed = false                            // the switch is held, waiting for a flick
    var clip = 0                                 // ClipBridge: 0 off or no machines, 1 on, 2 paused
    var clipProgress = -1f                       // a copy on its way, 0...1; below 0: none

    fun push(a: FloatArray, v: Float) { System.arraycopy(a, 1, a, 0, a.size - 1); a[a.size - 1] = v.coerceIn(0f, 1f) }
}

/** The kinds of bulb, the same list and order as the desktop's BulbType. For each: the gap between bulbs, how far the
 *  glass hangs from its socket, the glass's half-width and half-height, and how big its glow is (all in dp). */
enum class BulbType(val title: String, val spacing: Float, val hang: Float, val rx: Float, val ry: Float, val halo: Float) {
    c9("C9", 27f, 9.5f, 4.3f, 6.4f, 1.0f),
    c7("C7", 22f, 8f, 3.3f, 5.3f, 0.85f),
    mini("Mini", 15f, 5.5f, 2.1f, 3.7f, 0.6f),
    led("5 mm LED", 12f, 4f, 1.7f, 2.4f, 0.5f),
    globe("G40 globe", 25f, 9.5f, 5.2f, 5.2f, 0.95f),
    icicle("Icicle", 14f, 5.5f, 2.1f, 3.7f, 0.6f),
    strip("LED strip", 9f, 0f, 2.3f, 2.3f, 0.45f)
}
