import AppKit

/// All user settings in one place (UserDefaults-backed).
enum Prefs {
    private static let d = UserDefaults.standard

    enum K {
        static let reverseScroll = "reverseScroll"
        static let reverseTrackpad = "reverseTrackpad"
        static let reverseHorizontal = "reverseHorizontal"
        static let keepDisplayAwake = "keepDisplayAwake"
        static let useBits = "useBits"
        static let netUnit = "networkUnit"
        static let netDisplay = "networkDisplay"
        static let checkOnLaunch = "checkUpdatesOnLaunch"
        static let autoUpdate = "installUpdatesAutomatically"
        static let lidWarningShown = "lidWarningShown"
        static let showNetwork = "showNetwork"
        static let showBattery = "showBattery"
        static let upColor = "netUpColor"
        static let downColor = "netDownColor"
        static let showEyes = "showEyes"
        static let showCPU = "showCPU"
        static let showGPU = "showGPU"
        static let gpuStyle = "gpuStyle"
        static let cpuBackdropTint = "cpuBackdropTint"
        static let gpuBackdrop = "gpuBackdrop"
        static let gpuBackdropTint = "gpuBackdropTint"
        static let gpuBackdropSync = "gpuBackdropSameAsCPU"
        static let netBackdrop = "networkBackdrop"
        static let netBackdropTint = "networkBackdropTint"
        static let netBackdropSync = "networkBackdropSameAsCPU"
        static let cpuStyle = "cpuStyle"
        static let cpuRate = "cpuUpdatesPerSecond"
        static let cpuBackdrop = "cpuBackdrop"
        static let cpuPeakHold = "cpuPeakHoldSeconds"
        static let eyeSize = "eyeSize"
        static let singleEye = "singleEye"
        static let googly = "googlyEyes"
        static let lazyEyes = "lazyEyes"
        static let eyeBlink = "eyeBlink"
        static let segmentOrder = "segmentOrder"
        static let crossEye = "allowCrossEye"
        static let shakeEyes = "dizzyEyesOnShake"
        static let netSplit = "networkGraphPerConnection"
        static let verticalLabels = "verticalLabels"
        static let pirate = "pirateEyes"
        static let lashes = "eyeLashes"
        static let santaHat = "eyesSantaHat"
        static let cornerAwake = "hotCornerKeepAwake"
        static let cornerSleep = "hotCornerSleepNow"
        static let cornerSaver = "hotCornerScreenSaver"
        static let showMemory = "showMemory"
        static let memoryStyle = "memoryStyle"
        static let memBackdrop = "memoryBackdrop"
        static let memBackdropTint = "memoryBackdropTint"
        static let memBackdropSync = "memoryBackdropSameAsCPU"
        static let showThermal = "showTemperature"
        static let thermalSecond = "temperatureSecondLine"
        static let thermalSpark = "temperatureSparkline"
        static let fahrenheit = "temperatureFahrenheit"
        static let showBoost = "showBoostGauge"
        static let boostMetric = "boostGaugeReads"
        static let boostBackdrop = "boostGaugeBackdrop"
        static let boostBackdropTint = "boostGaugeBackdropTint"
        static let boostBackdropSync = "boostGaugeBackdropSameAsCPU"
        static let hoverMinutes = "hoverGraphMinutes"
        static let topApps = "hoverTopApps"
        static let showWeather = "showWeather"
        static let weatherUnits = "weatherUnits"
        static let weatherProvider = "weatherProvider"
        static let weatherOpenMeteoKey = "weatherOpenMeteoKey"
        static let weatherManual = "weatherLocationManual"
        static let weatherPlaceText = "weatherLocationText"
        static let weatherLat = "weatherLatitude"
        static let weatherLon = "weatherLongitude"
        static let weatherPlace = "weatherPlaceName"
        static let weatherResolved = "weatherLocationResolvedFrom"
        static let weatherStation = "weatherStation"
        static let weatherStationHost = "weatherStationHost"
        static let weatherTempOnly = "weatherTemperatureOnly"
        static let weatherCycle = "weatherCycleReadings"
        static let weatherRungsOff = "weatherRungsOff"
        static let weatherGust = "weatherGustThresholdMph"
        static let weatherLightning = "weatherLightningMiles"
        static let weatherPop = "weatherRainChancePercent"
        static let weatherRadar = "weatherHoverRadar"
        static let weatherRadarSpan = "weatherRadarSpan"
    }

    /// The bar's order before December 2026, kept for installs that never rearranged it.
    private static let formerOrder = ["eyes", "network", "battery", "cpu", "gpu", "memory", "thermal", "weather", "boost", "disks"]

    /// True for the first launch of a fresh install (set by registerDefaults).
    private(set) static var freshInstall = false

    static func registerDefaults() {
        let fresh = d.object(forKey: "supportShownOnce") == nil && d.object(forKey: K.showEyes) == nil
        freshInstall = fresh
        if fresh { d.set(Date(), forKey: "firstLaunchDate") }
        // Existing installs that never rearranged the bar keep the order they have always had (the default changed).
        if !fresh, d.object(forKey: K.segmentOrder) == nil { d.set(formerOrder, forKey: K.segmentOrder) }
        // Fresh install (BoostBar has never run here): start set up the way Mac McAlpine runs it (December 2026).
        // Existing users keep whatever they had.
        if fresh {
            d.set(true, forKey: K.showEyes)
            d.set(2, forKey: K.eyeSize)                     // large googly eyes
            if d.object(forKey: "ledSize") == nil { d.set(1, forKey: "ledSize") }   // medium disk LEDs
            d.set(1, forKey: K.netDisplay)                  // network: graph only
            d.set(10.0, forKey: K.cpuRate)                  // CPU: 10 readings a second
            d.set(-0.54, forKey: K.cpuBackdrop)
            d.set(2, forKey: K.gpuStyle)                    // GPU and memory: slim single bars
            d.set(2, forKey: K.memoryStyle)
            d.set(true, forKey: K.thermalSpark)
            d.set(true, forKey: K.showBoost)                // the extra boost gauge, just for show, named inside the dial
            d.set(BoostMetric.show.rawValue, forKey: K.boostMetric)
            d.set(true, forKey: "gaugeLabels")
            d.set(true, forKey: K.showWeather)
            d.set(true, forKey: "splitBar")                 // in two around the notch
            d.set(true, forKey: K.keepDisplayAwake)
            d.set(Corner.topLeft.rawValue, forKey: K.cornerAwake)
            d.set(Corner.topRight.rawValue, forKey: K.cornerSaver)
            // Reverse scrolling stays off on a fresh install (it needs Accessibility and surprises people).
        }
        // December 2026: updates install automatically by default. Every install, new or existing, is switched on
        // once; anyone who turns it off afterwards keeps it off.
        if d.object(forKey: "autoUpdateSwitchedOnOnce") == nil {
            d.set(true, forKey: K.autoUpdate)
            d.set(true, forKey: K.checkOnLaunch)
            d.set(true, forKey: "autoUpdateSwitchedOnOnce")
        }
        d.register(defaults: [
            K.reverseScroll: false,
            K.reverseTrackpad: false,
            K.reverseHorizontal: false,
            K.keepDisplayAwake: false,
            K.useBits: false,
            K.checkOnLaunch: true,
            K.showNetwork: true,
            K.showBattery: BatteryMonitor.hasBattery,
            K.upColor: "Boost Green",   // MacsBoost Green preset
            K.downColor: "Lime",
            K.showEyes: false,
            K.showCPU: true,
            K.showGPU: true,
            K.gpuStyle: 0,              // history chart
            K.gpuBackdrop: -0.6,
            K.gpuBackdropTint: "#1F6BFF",   // a navy plate, to tell it from the CPU's at a glance
            K.gpuBackdropSync: false,
            K.netBackdrop: -0.6,
            K.netBackdropSync: true,
            K.cpuStyle: 1,          // spectrum analyzer: a bar per core
            K.cpuRate: 5.0,
            K.cpuBackdrop: -0.6,    // a dark plate behind it
            K.cpuPeakHold: 1.5,
            K.eyeSize: 1,
            K.singleEye: false,
            K.googly: true,
            K.eyeBlink: true,
            K.crossEye: true,
            K.shakeEyes: true,
            K.netSplit: true,
            K.pirate: false,
            K.showMemory: true,
            K.memoryStyle: 0,           // history chart with a swap strip
            K.memBackdrop: -0.6,
            K.memBackdropTint: "#2E9E5B",   // a green plate
            K.memBackdropSync: false,
            K.showThermal: false,
            K.thermalSecond: 0,         // fan speed (the label on fanless Macs)
            K.thermalSpark: false,
            K.fahrenheit: Locale.current.measurementSystem == .us,
            K.showBoost: false,
            K.boostMetric: 0,
            K.boostBackdrop: -0.6,
            K.boostBackdropSync: true,
            K.hoverMinutes: 5,
            K.topApps: true,
            K.showWeather: false,       // opt-in: it needs a location and the network
            K.weatherUnits: Locale.current.measurementSystem == .us ? 0 : 1,
            K.weatherProvider: 0,       // National Weather Service
            K.weatherManual: false,
            K.weatherStation: 0,
            K.weatherTempOnly: false,
            K.weatherCycle: false,
            K.weatherGust: 30.0,
            K.weatherLightning: 10.0,
            K.weatherPop: 60.0,
            K.weatherRadar: true,
            K.weatherRadarSpan: 0,      // automatic
        ])
    }

    static func bool(_ k: String) -> Bool { d.bool(forKey: k) }
    static func set(_ v: Bool, _ k: String) { d.set(v, forKey: k) }

    static var useBits: Bool { get { bool(K.useBits) } set { set(newValue, K.useBits) } }
    /// Keep Awake also keeps the Mac and its Wi-Fi going with the lid closed, on the power adapter (on unless turned off).
    static var keepWifiLidClosed: Bool {
        get { d.object(forKey: "keepWifiLidClosed") == nil ? true : d.bool(forKey: "keepWifiLidClosed") }
        set { d.set(newValue, forKey: "keepWifiLidClosed") }
    }
    /// The network panel also shows this Mac's address, whether a VPN is up, and the latency to biz-cord.com.
    static var netDetails: Bool { get { d.object(forKey: "netDetails") == nil ? true : d.bool(forKey: "netDetails") } set { d.set(newValue, forKey: "netDetails") } }
    /// What the latency is measured to: 0 google.com, 1 biz-cord.com, 2 this network's router, 3 1.1.1.1, 4 the typed address.
    static var latencyPreset: Int { get { min(4, max(0, d.integer(forKey: "latencyPreset"))) } set { d.set(newValue, forKey: "latencyPreset") } }
    static var latencyAddress: String { get { d.string(forKey: "latencyAddress") ?? "" } set { d.set(newValue, forKey: "latencyAddress") } }
    /// The battery panel lists Bluetooth devices' batteries.
    static var bluetoothBatteries: Bool { get { d.object(forKey: "bluetoothBatteries") == nil ? true : d.bool(forKey: "bluetoothBatteries") } set { d.set(newValue, forKey: "bluetoothBatteries") } }
    /// The almost-full alert also watches external drives (off unless turned on).
    static var alertExternalDisks: Bool { get { d.bool(forKey: "alertExternalDisks") } set { d.set(newValue, forKey: "alertExternalDisks") } }
    /// A red glow around the network meter when there's no internet (off unless turned on).
    static var netInternetGlow: Bool { get { d.bool(forKey: "netInternetGlow") } set { d.set(newValue, forKey: "netInternetGlow") } }
    static var netUnit: NetworkMonitor.Unit {
        get { NetworkMonitor.Unit(rawValue: d.integer(forKey: K.netUnit)) ?? .auto }
        set { d.set(newValue.rawValue, forKey: K.netUnit) }
    }
    /// What the menu bar shows for the network: 0 = graph and numbers, 1 = graph only, 2 = numbers only.
    static var netDisplay: Int {
        get { min(3, max(0, d.integer(forKey: K.netDisplay))) }
        set { d.set(newValue, forKey: K.netDisplay) }
    }
    static var showNetwork: Bool { get { bool(K.showNetwork) } set { set(newValue, K.showNetwork) } }
    static var showBattery: Bool { get { bool(K.showBattery) } set { set(newValue, K.showBattery) } }
    static var checkOnLaunch: Bool { get { bool(K.checkOnLaunch) } set { set(newValue, K.checkOnLaunch) } }
    static var autoUpdate: Bool { get { bool(K.autoUpdate) } set { set(newValue, K.autoUpdate) } }
    static var keepDisplayAwake: Bool { get { bool(K.keepDisplayAwake) } set { set(newValue, K.keepDisplayAwake) } }
    /// Keep Awake as it was left, so it comes back on when BoostBar starts again (an update installing itself, a crash,
    /// a restart of the Mac). Cleared when it is turned off or its time runs out.
    static var keepAwakeOn: Bool { get { d.bool(forKey: "keepAwakeOn") } set { d.set(newValue, forKey: "keepAwakeOn") } }
    /// When a timed Keep Awake ends (nil: until it is turned off).
    static var keepAwakeUntil: Date? {
        get { d.object(forKey: "keepAwakeUntil") as? Date }
        set { if let newValue { d.set(newValue, forKey: "keepAwakeUntil") } else { d.removeObject(forKey: "keepAwakeUntil") } }
    }
    static var reverseScroll: Bool { get { bool(K.reverseScroll) } set { set(newValue, K.reverseScroll) } }
    static var reverseTrackpad: Bool { get { bool(K.reverseTrackpad) } set { set(newValue, K.reverseTrackpad) } }
    static var reverseHorizontal: Bool { get { bool(K.reverseHorizontal) } set { set(newValue, K.reverseHorizontal) } }

    /// Store a palette name (e.g. "Boost Green") rather than a hex value.
    static func setTraceColors(up: String, down: String) {
        d.set(up, forKey: K.upColor)
        d.set(down, forKey: K.downColor)
    }

    static var upColor: NSColor {
        get { Palette.resolve(d.string(forKey: K.upColor), default: .white) }
        set { d.set(newValue.hexString, forKey: K.upColor) }
    }
    static var downColor: NSColor {
        get { Palette.resolve(d.string(forKey: K.downColor), default: .white) }
        set { d.set(newValue.hexString, forKey: K.downColor) }
    }

    // Googly eyes
    static var showEyes: Bool { get { bool(K.showEyes) } set { set(newValue, K.showEyes) } }
    static var showCPU: Bool { get { bool(K.showCPU) } set { set(newValue, K.showCPU) } }
    static var showGPU: Bool { get { bool(K.showGPU) } set { set(newValue, K.showGPU) } }
    /// 0 = history chart with a memory strip, 1 = half-round boost gauge (the CPU's twin).
    static var gpuStyle: Int { get { min(2, max(0, d.integer(forKey: K.gpuStyle))) } set { d.set(newValue, forKey: K.gpuStyle) } }

    /// The gauges' backdrop: one level (-1 strong dark … 0 none … +1 strong light) and an optional tint, shared by
    /// every gauge and chart. (It is stored under the CPU meter's keys, where it began; each meter once had its own.)
    /// A backdrop's tint, or nil for plain black/white. (Stored as hex; "" = no tint, so a default tint can be cleared.)
    static func tint(_ k: String) -> NSColor? { d.string(forKey: k).flatMap { NSColor(hex: $0) } }
    static func setTint(_ c: NSColor?, _ k: String) { d.set(c?.hexString ?? "", forKey: k) }
    static var cpuPlate: StatusGraphView.Plate { .init(level: cpuBackdrop, tint: tint(K.cpuBackdropTint)) }
    static var gpuPlate: StatusGraphView.Plate { cpuPlate }
    static var netPlate: StatusGraphView.Plate { cpuPlate }
    /// 0 = half-round boost gauge, 1 = a vertical bar per core
    /// CPU readings per second, 1…60.
    static var cpuRate: Double {
        get { min(60, max(1, d.double(forKey: K.cpuRate))) }
        set { d.set(min(60, max(1, newValue)), forKey: K.cpuRate) }
    }
    /// Backdrop behind the CPU meter: -1 (strong dark) … 0 (none) … +1 (strong light).
    static var cpuBackdrop: Double {
        get { min(1, max(-1, d.double(forKey: K.cpuBackdrop))) }
        set { d.set(abs(newValue) < 0.04 ? 0 : min(1, max(-1, newValue)), forKey: K.cpuBackdrop) }
    }
    /// Spectrum analyzer: seconds each core's peak marker stays up before it falls; 0 = no peak markers.
    static var cpuPeakHold: Double {
        get { min(10, max(0, d.double(forKey: K.cpuPeakHold))) }
        set { d.set(newValue < 0.2 ? 0 : min(10, newValue), forKey: K.cpuPeakHold) }
    }
    static var cpuStyle: Int { get { d.integer(forKey: K.cpuStyle) } set { d.set(newValue, forKey: K.cpuStyle) } }
    /// 0 = small, 1 = medium, 2 = large
    static var eyeSize: Int { get { min(max(d.integer(forKey: K.eyeSize), 0), 2) } set { d.set(newValue, forKey: K.eyeSize) } }
    static var singleEye: Bool { get { bool(K.singleEye) } set { set(newValue, K.singleEye) } }
    static var googly: Bool { get { bool(K.googly) } set { set(newValue, K.googly) } }
    /// Eye emotions are all on unless switched off here (stored as the list of the ones turned off).
    static var emotionsOff: Set<Emotion> {
        get { Set((d.stringArray(forKey: "eyeEmotionsOff") ?? []).compactMap(Emotion.init(rawValue:))) }
        set { d.set(newValue.map(\.rawValue).sorted(), forKey: "eyeEmotionsOff") }
    }
    static var emotions: Set<Emotion> { Set(Emotion.allCases).subtracting(emotionsOff) }
    static var lazyEyes: Bool { get { bool(K.lazyEyes) } set { set(newValue, K.lazyEyes) } }
    static var eyeBlink: Bool { get { bool(K.eyeBlink) } set { set(newValue, K.eyeBlink) } }
    /// Each eye aims at the pointer on its own, so they cross when it's between them.
    /// The single-bar style's own colour for a meter ("cpu", "gpu", "memory"); nil = automatic.
    static func barColor(_ meter: String) -> NSColor? { tint("\(meter)BarColor") }
    static func setBarColor(_ meter: String, _ c: NSColor?) {
        if let c { d.set(c.hexString, forKey: "\(meter)BarColor") } else { d.removeObject(forKey: "\(meter)BarColor") }
    }
    /// Name each boost gauge inside its dial (CPU, GPU, MEM…).
    static var gaugeLabels: Bool { get { d.bool(forKey: "gaugeLabels") } set { d.set(newValue, forKey: "gaugeLabels") } }
    /// Mac: each piece is its own menu bar item, so macOS hides only the ones that don't fit beside the notch.
    /// Always on since 1.3.154: the bar is one item while it fits right of the notch, and what doesn't fit, or what was
    /// dragged there, sits left of the notch. (The stored switch is no longer read.)
    static var splitBar: Bool { get { true } set { d.set(newValue, forKey: "splitBar") } }
    /// Mac: the pieces dragged to the left of the notch, which stay there.
    static var leftPieces: Set<StatusGraphView.Segment> {
        get { Set((d.stringArray(forKey: "barLeftPieces") ?? []).compactMap(StatusGraphView.Segment.init(rawValue:))) }
        set { d.set(newValue.map(\.rawValue).sorted(), forKey: "barLeftPieces") }
    }
    /// Mac: a split bar's left half is kept in BoostBar's own window just left of the notch, so macOS 27's overflow
    /// can't fold it away (on by default; needs Accessibility to keep clear of the front app's menus).
    /// Always on since 1.3.154 (the stored switch is no longer read).
    static var pinLeftHalf: Bool { get { true } set { d.set(newValue, forKey: "pinLeftHalf") } }
    /// Mac: squeeze the bar (labels, then slim bars, then pieces from the left) when it doesn't fit beside the notch.
    static var fitBar: Bool { get { d.bool(forKey: "fitBar") } set { d.set(newValue, forKey: "fitBar") } }
    /// Mac: points kept clear between the bar and the notch (macOS 27 puts its expand button there when anything overflows).
    static var notchClearance: Double {
        // 20 unless the slider was moved (it was 45 while the left half was a menu bar item whose overflow brought up
        // macOS 27's expand button; BoostBar now holds the left pieces itself)
        get { d.object(forKey: "notchClearance") == nil ? 20 : d.double(forKey: "notchClearance") }
        set { d.set(newValue, forKey: "notchClearance") }
    }
    static var verticalLabels: Bool { get { bool(K.verticalLabels) } set { set(newValue, K.verticalLabels) } }
    static var netSplit: Bool { get { bool(K.netSplit) } set { set(newValue, K.netSplit) } }
    static var shakeEyes: Bool { get { bool(K.shakeEyes) } set { set(newValue, K.shakeEyes) } }
    static var cornerAwake: Corner {
        get { Corner(rawValue: d.integer(forKey: K.cornerAwake)) ?? .none }
        set { d.set(newValue.rawValue, forKey: K.cornerAwake) }
    }
    static var cornerSaver: Corner {
        get { Corner(rawValue: d.integer(forKey: K.cornerSaver)) ?? .none }
        set { d.set(newValue.rawValue, forKey: K.cornerSaver) }
    }
    static var cornerSleep: Corner {
        get { Corner(rawValue: d.integer(forKey: K.cornerSleep)) ?? .none }
        set { d.set(newValue.rawValue, forKey: K.cornerSleep) }
    }
    /// Eyelashes: 0 none, 1 natural, 2 fake.
    static var lashes: Int { get { min(max(d.integer(forKey: K.lashes), 0), 2) } set { d.set(newValue, forKey: K.lashes) } }
    static var pirate: Bool { get { bool(K.pirate) } set { set(newValue, K.pirate) } }
    /// Santa hat on the eyes: 0 in December (the default), 1 always, 2 never.
    static var santaHat: Int { get { min(max(d.integer(forKey: K.santaHat), 0), 2) } set { d.set(newValue, forKey: K.santaHat) } }
    static var allowCrossEye: Bool { get { bool(K.crossEye) } set { set(newValue, K.crossEye) } }

    static let sizeNames = ["Small", "Medium", "Large"]

    // Memory meter
    static var showMemory: Bool { get { bool(K.showMemory) } set { set(newValue, K.showMemory) } }
    /// 0 = history chart with a swap strip, 1 = boost gauge, 2 = a single slim bar.
    static var memoryStyle: Int { get { min(2, max(0, d.integer(forKey: K.memoryStyle))) } set { d.set(newValue, forKey: K.memoryStyle) } }
    static var memPlate: StatusGraphView.Plate { cpuPlate }

    // Temperature readout
    static var showThermal: Bool { get { bool(K.showThermal) } set { set(newValue, K.showThermal) } }
    /// Second line: 0 = fan speed (or "CPU" on a fanless Mac), 1 = GPU temperature, 2 = just "CPU".
    static var thermalSecond: Int { get { min(2, max(0, d.integer(forKey: K.thermalSecond))) } set { d.set(newValue, forKey: K.thermalSecond) } }
    static var thermalSpark: Bool { get { bool(K.thermalSpark) } set { set(newValue, K.thermalSpark) } }
    static var fahrenheit: Bool { get { bool(K.fahrenheit) } set { set(newValue, K.fahrenheit) } }

    // The extra boost gauge
    static var showBoost: Bool { get { bool(K.showBoost) } set { set(newValue, K.showBoost) } }
    /// What it reads; see BoostMetric.
    static var boostMetric: BoostMetric {
        get { BoostMetric(rawValue: d.integer(forKey: K.boostMetric)) ?? .memory }
        set { d.set(newValue.rawValue, forKey: K.boostMetric) }
    }
    static var boostPlate: StatusGraphView.Plate { cpuPlate }

    // Weather gauge
    static var showWeather: Bool { get { bool(K.showWeather) } set { set(newValue, K.showWeather) } }
    static var weatherUnits: WeatherUnits {
        get { WeatherUnits(rawValue: d.integer(forKey: K.weatherUnits)) ?? .us }
        set { d.set(newValue.rawValue, forKey: K.weatherUnits) }
    }
    /// 0 = US National Weather Service, 1 = Open-Meteo.
    static var weatherProvider: Int { get { min(1, max(0, d.integer(forKey: K.weatherProvider))) } set { d.set(newValue, forKey: K.weatherProvider) } }
    static var weatherOpenMeteoKey: String { get { d.string(forKey: K.weatherOpenMeteoKey) ?? "" } set { d.set(newValue, forKey: K.weatherOpenMeteoKey) } }
    /// False = this Mac's location (Location Services); true = the place typed into Settings.
    static var weatherManual: Bool { get { bool(K.weatherManual) } set { set(newValue, K.weatherManual) } }
    /// Weather for "My Tempest station": the station's own weather wherever this Mac is (its hub at home, Tempest's
    /// online service away), with the forecast, alerts and radar for the station's location.
    static var weatherFollowStation: Bool { get { d.bool(forKey: "weatherFollowStation") } set { d.set(newValue, forKey: "weatherFollowStation") } }
    static var weatherTempestID: String { get { d.string(forKey: "weatherTempestID") ?? "" } set { d.set(newValue, forKey: "weatherTempestID") } }
    /// The weather is for where this Mac is (not a typed place, not the station's place).
    static var weatherUsesMac: Bool { !weatherManual && !weatherStationPlace }
    /// "My Tempest station" with what it takes to learn the station's place (an ID and a token). Until both are in, the
    /// weather is for where this Mac is.
    static var weatherStationPlace: Bool {
        weatherFollowStation && !weatherTempestID.trimmingCharacters(in: .whitespaces).isEmpty && !TempestToken.value.isEmpty
    }
    static var weatherPlaceText: String { get { d.string(forKey: K.weatherPlaceText) ?? "" } set { d.set(newValue, forKey: K.weatherPlaceText) } }
    /// The manual text the stored coordinate was looked up from (so it's only looked up again when it changes).
    static var weatherResolved: String { get { d.string(forKey: K.weatherResolved) ?? "" } set { d.set(newValue, forKey: K.weatherResolved) } }
    static var weatherPlace: String { get { d.string(forKey: K.weatherPlace) ?? "" } set { d.set(newValue, forKey: K.weatherPlace) } }
    /// Where the weather is for, rounded to about a kilometre; nil until a location is known.
    static var weatherCoordinate: (lat: Double, lon: Double)? {
        get {
            guard d.object(forKey: K.weatherLat) != nil, d.object(forKey: K.weatherLon) != nil else { return nil }
            return (d.double(forKey: K.weatherLat), d.double(forKey: K.weatherLon))
        }
        set {
            if let c = newValue { d.set((c.lat * 100).rounded() / 100, forKey: K.weatherLat); d.set((c.lon * 100).rounded() / 100, forKey: K.weatherLon) }
            else { d.removeObject(forKey: K.weatherLat); d.removeObject(forKey: K.weatherLon) }
        }
    }
    static var weatherStation: StationKind {
        get { StationKind(rawValue: d.integer(forKey: K.weatherStation)) ?? .none }
        set { d.set(newValue.rawValue, forKey: K.weatherStation) }
    }
    static var weatherStationHost: String { get { d.string(forKey: K.weatherStationHost) ?? "" } set { d.set(newValue, forKey: K.weatherStationHost) } }
    static var weatherTempOnly: Bool { get { bool(K.weatherTempOnly) } set { set(newValue, K.weatherTempOnly) } }
    static var weatherCycle: Bool { get { bool(K.weatherCycle) } set { set(newValue, K.weatherCycle) } }
    static var weatherRadar: Bool { get { bool(K.weatherRadar) } set { set(newValue, K.weatherRadar) } }
    /// Where the radar comes from: RainViewer unless chosen otherwise. NEXRAD's standard (color band) picture was
    /// offered for a few versions; anyone who chose it gets NEXRAD's remaining one.
    static var weatherRadarStyle: WeatherRadar.Style {
        get {
            if d.object(forKey: "weatherRadarStyle") == nil { return d.bool(forKey: "weatherRadarStandard") ? .enhanced : .rainViewer }
            return d.integer(forKey: "weatherRadarStyle") >= 1 ? .enhanced : .rainViewer
        }
        set { d.set(newValue.rawValue, forKey: "weatherRadarStyle") }
    }
    static var weatherRadarSpan: WeatherRadar.Span {
        get { WeatherRadar.Span(rawValue: d.integer(forKey: K.weatherRadarSpan)) ?? .auto }
        set { d.set(newValue.rawValue, forKey: K.weatherRadarSpan) }
    }
    /// Ladder rungs switched off (stored as the list of the ones turned off, so new rungs start on).
    static var weatherRungsOff: Set<WeatherRung> {
        get { Set((d.array(forKey: K.weatherRungsOff) as? [Int] ?? []).compactMap(WeatherRung.init(rawValue:))) }
        set { d.set(newValue.map(\.rawValue).sorted(), forKey: K.weatherRungsOff) }
    }
    /// Gusts at or above this many mph take over the tile.
    static var weatherGust: Double { get { min(80, max(15, d.double(forKey: K.weatherGust))) } set { d.set(newValue, forKey: K.weatherGust) } }
    /// Lightning inside this many miles takes over the tile.
    static var weatherLightning: Double { get { min(25, max(3, d.double(forKey: K.weatherLightning))) } set { d.set(newValue, forKey: K.weatherLightning) } }
    /// A chance of rain in the coming hour at or above this takes over the tile.
    static var weatherPop: Double { get { min(95, max(30, d.double(forKey: K.weatherPop))) } set { d.set(newValue, forKey: K.weatherPop) } }

    /// How far back the hover graphs reach: 5, 15 or 60 minutes (the battery's is 10 at the 5-minute setting).
    static var hoverMinutes: Int {
        get { [5, 15, 60].contains(d.integer(forKey: K.hoverMinutes)) ? d.integer(forKey: K.hoverMinutes) : 5 }
        set { d.set(newValue, forKey: K.hoverMinutes) }
    }
    /// List the busiest apps in the CPU and memory hover panels.
    static var topApps: Bool { get { bool(K.topApps) } set { set(newValue, K.topApps) } }

    /// Left-to-right order of the menu bar pieces (eyes, network, battery, disks).
    static var segmentOrder: [StatusGraphView.Segment] {
        get {
            let saved = (d.stringArray(forKey: K.segmentOrder) ?? []).compactMap(StatusGraphView.Segment.init(rawValue:))
            var out: [StatusGraphView.Segment] = []
            for s in saved where !out.contains(s) { out.append(s) }
            // add any new pieces where the default order has them (the CPU gauge goes just before the disk lights)
            for s in StatusGraphView.defaultOrder where !out.contains(s) {
                if let i = StatusGraphView.defaultOrder.firstIndex(of: s), i + 1 < StatusGraphView.defaultOrder.count,
                   let at = out.firstIndex(of: StatusGraphView.defaultOrder[i + 1]) { out.insert(s, at: at) } else { out.append(s) }
            }
            return out
        }
        set { d.set(newValue.map(\.rawValue), forKey: K.segmentOrder) }
    }
}

extension Notification.Name {
    /// Posted whenever app state changes outside the Settings window (menu toggles, timers, etc.).
    static let boostBarStateChanged = Notification.Name("BoostBarStateChanged")
    /// A weather station's readings moved on (only the Weather tab cares).
    static let boostBarWeatherReading = Notification.Name("BoostBarWeatherReading")
    static let boostBarTipClicked = Notification.Name("BoostBarTipClicked")
}

/// What the extra boost gauge (Settings ▸ Menu Bar ▸ Extra Boost Gauge) reads.
enum BoostMetric: Int, CaseIterable {
    case memory, network, battery, temperature, fan, cpu, gpu, show, download

    var title: String {
        switch self {
        case .memory: return "Memory in use"
        case .network: return "Network (upload + download, 1 KB/s … 1 GB/s)"
        case .download: return "Network download only (1 KB/s … 1 GB/s)"
        case .battery: return "Battery power in or out (0 … 100 W)"
        case .temperature: return "CPU temperature (30 … 105 °C)"
        case .fan: return "Fan speed"
        case .cpu: return "CPU load"
        case .gpu: return "GPU load"
        case .show: return "Just for show (MacsBoost revs with everything)"
        }
    }

    /// The stacked label (Settings ▸ Menu Bar ▸ Layout ▸ stacked text).
    var label: String {
        switch self {
        case .memory: return "MEM"
        case .network: return "NET"
        case .download: return "DWN"
        case .battery: return "PWR"
        case .temperature: return "TMP"
        case .fan: return "FAN"
        case .cpu: return "CPU"
        case .gpu: return "GPU"
        case .show: return "BST"
        }
    }

    /// The readings this edition can offer (the App Store edition can't read temperatures or fans).
    static var offered: [BoostMetric] {
        let all: [BoostMetric] = [.memory, .network, .download, .battery, .temperature, .fan, .cpu, .gpu, .show]
        #if APPSTORE
        return all.filter { $0 != .temperature && $0 != .fan }
        #else
        return all
        #endif
    }
}
