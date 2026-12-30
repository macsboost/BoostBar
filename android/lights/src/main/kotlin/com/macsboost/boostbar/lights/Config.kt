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
    var cpu: Int = 0,                 // 0 off, 1 bar graph (a bar per core), 2 slim bar, 3 boost gauge (the Mac's three)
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
    /** Holiday mode, the desktop's "Hang holiday lights" with "In December, hang the lights without being asked":
     *  0 in December (the default), 1 on all year, 2 off all year. Off takes down the lights, the wires, the snow,
     *  the wall switch and the plug-in run; the bar, its eyes and meters, the impact sound, ClipBridge and the photo stay.
     *  This phone's own: light sync does not share it, as on the desktop. */
    var holiday = 0
    var power = true                                   // the light switch: bulbs lit (snow goes with them)
    var home = Pieces(lights = 2, snow = true, sw = true, eyes = true, net = 1, cpu = 1)
    var apps = Pieces(lights = 0, net = 0)             // nothing over other apps until the person chooses it
    var lock = Pieces(lights = 1)
    var lockSame = true                                // the lock screen: the home lights, dimmer, no eyes or meters
    var pattern = LightPattern.cycle
    var palette = LightPalette.classic
    var speed = 0.5
    var intensity = 0.7
    var bells = true                                   // the impact sound effect, on a hard shake
    var bellSound = "ad"                               // "ad" (the bells with the ClipBridge line), "bells", or "custom"
    var bellName = ""                                  // the custom sound's file name, to show
    var barSize = 1.8                                  // the bar's size, 0.6 of normal up to the screen's width (the scene keeps it inside)
    var bulb = BulbType.c9                             // the kind of bulb (the desktop's list, in its order)
    var charging = true                                // the charging animations
    var sync = true                                    // keep the lights in step with the person's other machines
    var hideUntil = 0L                                 // over apps: hidden until this time (ms), "Hide for an hour"

    // the Mac's bulb settings (LightPrefs in Lights.swift), the same ranges and defaults
    var retro = false                                  // Style: realistic or 8-bit retro
    var warmWhite = false                              // warm-white bulbs: a fourth, warm white light makes the white
    var glass = 85.0                                   // Bulb glass, 0...100 %: lower lets the background show through
    var transparency = 0.0                             // 0...90 %: fades the whole string, wire and glow included
    var glow = 70.0                                    // 0...100 %
    var bulbSize = 100.0                               // 60...160 %
    var spacing = 100.0                                // 60...200 %
    var droop = 14.0                                   // Droop between hooks, 0...30
    var filament = 0.25                                // Filament glow, 0...1 s (LEDs and the strip switch at once)
    var plate = -0.6                                   // the meters' Backdrop, -1 black ... 1 white (the Mac's default)
    // snow, as on the Mac
    var snowOwnSwitch = false                          // on: snow is its own switch and falls with the lights off
    var snowAmount = 2                                 // 1 light, 2 medium, 3 heavy
    var snowStir = true                                // a finger stirs the snow, as the Mac's pointer does
    var snowWind = false                               // the weather's wind blows it (needs the approximate location)
    // the wallpaper's background
    var photo = false                                  // the person's own photo under the lights and snow
    var photoDim = 25.0                                // 0...60 %
    var clipDefaulted = false                          // the paperclip was put on every bar once when ClipBridge went on
    // the eyes, as the Mac's Settings ▸ Eyes
    var eyeSize = 1                                    // 0 small, 1 medium, 2 large
    var googly = true
    var eyeBlink = true
    var santa = 0                                      // the Santa hat: 0 in December, 1 always, 2 never
    var moodsOff = ""                                  // the moods switched off, by name, comma-separated

    /** The number settings, by name, for storing. */
    fun nums(): Map<String, Double> = linkedMapOf("glass" to glass, "transparency" to transparency, "glow" to glow, "bulbSize" to bulbSize,
        "spacing" to spacing, "droop" to droop, "filament" to filament, "plate" to plate, "photoDim" to photoDim)

    /** Set one number setting, kept in its range. */
    fun setNum(k: String, v: Double) {
        when (k) {
            "glass" -> glass = v.coerceIn(0.0, 100.0); "transparency" -> transparency = v.coerceIn(0.0, 90.0)
            "glow" -> glow = v.coerceIn(0.0, 100.0); "bulbSize" -> bulbSize = v.coerceIn(60.0, 160.0)
            "spacing" -> spacing = v.coerceIn(60.0, 200.0); "droop" -> droop = v.coerceIn(0.0, 30.0)
            "filament" -> filament = v.coerceIn(0.0, 1.0); "plate" -> plate = v.coerceIn(-1.0, 1.0)
            "photoDim" -> photoDim = v.coerceIn(0.0, 60.0)
        }
    }

    /** Holiday mode is on now: chosen on, or "In December" and it is December on this phone's clock. */
    fun holidayActive(month: Int = monthNow()) = holiday == 1 || (holiday == 0 && month == 12)

    /** One line saying where Holiday mode stands, for the settings card. */
    fun holidayNote(month: Int = monthNow()): String = when (holiday) {
        1 -> "On all year."
        2 -> "Off all year. The bar, its eyes and meters, ClipBridge and your photo stay."
        else -> if (month == 12) "On for December. Comes down on 1 January." else "Off until 1 December. The bar, ClipBridge and your photo stay."
    }

    /** Snow falls: snow is chosen there, and the lights are on, or snow has its own switch. */
    fun snowing(pc: Pieces) = pc.snow && (power || snowOwnSwitch)
    fun moodOn(e: Emotion) = e.name !in moodsOff.split(',')
    fun setMood(e: Emotion, on: Boolean) {
        val off = moodsOff.split(',').filter { it.isNotEmpty() && it != e.name }.toMutableList(); if (!on) off.add(e.name)
        moodsOff = off.joinToString(",")
    }

    /** What shows in a place now. With Holiday mode off, the lights, the snow and the wall switch are taken out. */
    fun of(p: Place, month: Int = monthNow()): Pieces {
        val pc = when (p) {
            Place.home -> home
            Place.apps -> apps
            Place.lock -> if (lockSame) home.copy().also { it.sw = false; it.eyes = false; it.net = 0; it.cpu = 0; it.clip = false; it.brightness = home.brightness * 0.6 } else lock
        }
        if (holidayActive(month)) return pc
        return pc.copy().also { it.lights = 0; it.snow = false; it.sw = false }
    }

    /** The Santa hat as the eyes take it: "In December" follows Holiday mode, so it is up whenever the lights are. */
    fun santaFor(month: Int = monthNow()) = if (santa == 0) (if (holidayActive(month)) 1 else 2) else santa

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
        m["holiday"] = holiday.toString(); m["power"] = power.toString(); m["lockSame"] = lockSame.toString()
        m["pattern"] = pattern.name; m["palette"] = palette.name
        m["speed"] = speed.toString(); m["intensity"] = intensity.toString()
        m["bells"] = bells.toString(); m["charging"] = charging.toString(); m["sync"] = sync.toString(); m["hideUntil"] = hideUntil.toString()
        m["bellSound"] = bellSound; m["bellName"] = bellName; m["barSize"] = barSize.toString(); m["barSizeChosen"] = "true"; m["bulb"] = bulb.name
        for ((k, v) in nums()) m[k] = v.toString()
        m["retro"] = retro.toString(); m["warmWhite"] = warmWhite.toString(); m["snowOwnSwitch"] = snowOwnSwitch.toString()
        m["snowAmount"] = snowAmount.toString(); m["snowStir"] = snowStir.toString(); m["snowWind"] = snowWind.toString(); m["photo"] = photo.toString(); m["clipDefaulted"] = clipDefaulted.toString()
        m["eyeSize"] = eyeSize.toString(); m["googly"] = googly.toString(); m["eyeBlink"] = eyeBlink.toString()
        m["santa"] = santa.toString(); m["moodsOff"] = moodsOff
        for ((k, p) in listOf("home" to home, "apps" to apps, "lock" to lock))
            m[k] = listOf(p.lights, if (p.bottom) 1 else 0, if (p.wires) 1 else 0, if (p.snow) 1 else 0, if (p.sw) 1 else 0,
                if (p.eyes) 1 else 0, p.net, p.cpu, Math.round(p.brightness * 100), if (p.clip) 1 else 0).joinToString(",")
        return m
    }

    companion object {
        @Volatile private var monthAt = 0L
        @Volatile private var month = 0
        /** This phone's month, 1...12, looked up at most once a minute (the scene asks every frame). */
        fun monthNow(now: Long = System.currentTimeMillis()): Int {
            if (month == 0 || now - monthAt > 60_000 || now < monthAt) { month = monthOf(now); monthAt = now }
            return month
        }

        /** The month, 1...12, at a moment, on this phone's clock and in its time zone. */
        fun monthOf(ms: Long): Int = java.util.Calendar.getInstance().apply { timeInMillis = ms }.get(java.util.Calendar.MONTH) + 1

        fun fromMap(m: Map<String, String>): LightsConfig {
            val c = LightsConfig()
            fun b(k: String, d: Boolean) = m[k]?.let { it == "true" } ?: d
            fun pieces(k: String, d: Pieces): Pieces {
                val a = m[k]?.split(",")?.mapNotNull { it.trim().toIntOrNull() } ?: return d
                if (a.size < 9) return d
                return Pieces(a[0].coerceIn(0, 2), a[1] == 1, a[2] == 1, a[3] == 1, a[4] == 1, a[5] == 1, a[6].coerceIn(0, 2), a[7].coerceIn(0, 3), (a[8] / 100.0).coerceIn(0.1, 1.0), a.getOrNull(9) == 1)
            }
            c.holiday = (m["holiday"]?.toIntOrNull() ?: c.holiday).coerceIn(0, 2)
            c.power = b("power", c.power); c.lockSame = b("lockSame", c.lockSame)
            c.pattern = LightPattern.values().firstOrNull { it.name == m["pattern"] } ?: c.pattern
            c.palette = LightPalette.values().firstOrNull { it.name == m["palette"] } ?: c.palette
            c.speed = m["speed"]?.toDoubleOrNull()?.coerceIn(0.0, 1.0) ?: c.speed
            c.intensity = m["intensity"]?.toDoubleOrNull()?.coerceIn(0.1, 1.0) ?: c.intensity
            c.bells = b("bells", c.bells); c.charging = b("charging", c.charging); c.sync = b("sync", c.sync)
            c.hideUntil = m["hideUntil"]?.toLongOrNull() ?: 0L
            c.bellSound = m["bellSound"]?.takeIf { it == "ad" || it == "bells" || it == "custom" } ?: c.bellSound
            c.bellName = m["bellName"] ?: ""
            c.barSize = m["barSize"]?.toDoubleOrNull()?.coerceIn(0.6, 8.0) ?: c.barSize
            // saved before 0.6.1, when 100% was the size nobody had chosen: take the new 180%
            if (m["barSizeChosen"] != "true" && c.barSize == 1.0) c.barSize = 1.8
            c.bulb = BulbType.values().firstOrNull { it.name == m["bulb"] } ?: c.bulb
            for ((k, _) in c.nums()) m[k]?.toDoubleOrNull()?.let { c.setNum(k, it) }
            c.retro = b("retro", c.retro); c.warmWhite = b("warmWhite", c.warmWhite); c.snowOwnSwitch = b("snowOwnSwitch", c.snowOwnSwitch)
            c.snowAmount = m["snowAmount"]?.toIntOrNull()?.coerceIn(1, 3) ?: c.snowAmount
            c.snowStir = b("snowStir", c.snowStir); c.snowWind = b("snowWind", c.snowWind)
            c.photo = b("photo", c.photo); c.clipDefaulted = b("clipDefaulted", c.clipDefaulted)
            c.eyeSize = (m["eyeSize"]?.toIntOrNull() ?: c.eyeSize).coerceIn(0, 2); c.googly = b("googly", c.googly)
            c.eyeBlink = b("eyeBlink", c.eyeBlink); c.santa = (m["santa"]?.toIntOrNull() ?: c.santa).coerceIn(0, 2)
            c.moodsOff = m["moodsOff"] ?: c.moodsOff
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
    var clipSending = false                      // that copy is going out from here (it fills in the bar's ink, not green)
    var clipBang = false                         // December 2026: the last copy didn't go across (an amber "!")
    var clipOn = false                           // ClipBridge is switched on (the paperclip shows only then)
    var battery = -1                             // percent; below 0 unknown
    var charging = true
    var hot = false                              // the phone running hot (battery temperature or thermal status)
    var idle = 0.0                               // seconds since the screen was last touched
    var wall = 0.0                               // wall-clock seconds (UTC), for the once-a-minute battery reminder
    val upBps = DoubleArray(30)                  // network, bytes a second, one a second, oldest first (as the Mac keeps)
    val downBps = DoubleArray(30)

    fun pushRates(up: Double, down: Double) {
        System.arraycopy(upBps, 1, upBps, 0, 29); upBps[29] = Math.max(0.0, up)
        System.arraycopy(downBps, 1, downBps, 0, 29); downBps[29] = Math.max(0.0, down)
    }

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
