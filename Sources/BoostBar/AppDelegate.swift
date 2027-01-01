import AppKit
import ServiceManagement
import UniformTypeIdentifiers

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let graphView = StatusGraphView(frame: .zero)
    private let net = NetworkMonitor(capacity: 30)
    private let cpu = CPUMonitor()
    private let gpu = GPUMonitor()
    private let memory = MemoryMonitor()
    private let thermal = ThermalMonitor()
    let weather = WeatherCenter()
    private let peek = ProcessPeek()
    let alerts = AlertCenter()
    /// The memory gauge's and the extra boost gauge's needles glide to each reading like the GPU's.
    private var memShown = 0.0, boostShown = 0.0, boostTarget = 0.0
    private var startupDisk: (name: String, freeFraction: Double, free: Int64)?
    /// The fullest disk the almost-full alert watches: the startup disk, or an external drive when those are included.
    private var fullestDisk: (name: String, freeFraction: Double, free: Int64)?
    private var diskCheckedAt: TimeInterval = -100
    /// The CPU meter runs on its own fast clock: load is sampled Prefs.cpuRate times a second and the needle and bars
    /// glide toward each reading at 20 frames a second, redrawing only the meter (and only while something moves).
    /// The damping is automatic: the glide's time constant follows the update rate (slow updates get a long, smooth
    /// sweep; fast ones a quick one), with a floor so the kernel's coarse tick counts don't make the needle jitter.
    /// Glides at 20 frames a second (or as fast as readings come, up to 60) while the meter moves; with nothing
    /// moving it only takes readings, at the rate set, and glides again as soon as one is visibly different.
    private lazy var cpuPacer = Pacer("cpu meter", fast: 0.05, slow: 0.2, settle: 4) { [weak self] in self?.cpuStep() ?? false }
    private var cpuSince = 1.0
    private var cpuLastFrame = ProcessInfo.processInfo.systemUptime
    private var cpuShown = 0.0, cpuCoresShown: [Double] = []
    /// Peak hold: each core's marker jumps up with the bar, stays for the hold time, then falls.
    private var cpuPeaks: [Double] = [], cpuPeakAt: [TimeInterval] = []

    private func setCPUMeterRunning(_ on: Bool) {
        if !on { cpuPacer.stop(); return }
        // animate at 20 fps, or as fast as the readings come in, up to 60 fps; between moves, a reading's interval
        let rate = Prefs.cpuRate
        cpuPacer.setIntervals(fast: 1 / min(60, max(20, rate)), slow: 1 / rate)
        cpuPacer.start()
    }

    /// The GPU boost gauge reads once a second; its needle glides to each reading at 20 frames a second, redrawing
    /// only the gauge, and the timer stops once the needle is there (each new reading wakes it).
    private lazy var gpuPacer = Pacer("gpu gauge", fast: 0.05, slow: nil, settle: 4) { [weak self] in
        guard let self else { return false }
        let d = self.gpu.utilization - self.gpuShown
        guard abs(d) > 0.002 else { return false }
        self.gpuShown += d * 0.14
        self.graphView.gpuLevel = self.gpuShown
        self.graphView.setNeedsDisplay(self.graphView.gpuRect.insetBy(dx: -2, dy: 0))
        return true
    }
    private var gpuShown = 0.0

    private func setGPUGaugeRunning(_ on: Bool) {
        if on { gpuPacer.start() } else { gpuPacer.stop() }
    }

    /// The memory and extra boost gauges' needles: like the GPU's, they glide to each reading and then stop
    /// (the boost gauge "just for show" never stops: its idle wobble is always moving).
    private lazy var needlePacer = Pacer("gauges", fast: 0.05, slow: nil, settle: 4) { [weak self] in self?.needleStep() ?? false }

    private func setNeedlesRunning(_ on: Bool) {
        if on { needlePacer.start() } else { needlePacer.stop() }
    }

    private func needleStep() -> Bool {
        var moved = false
        if graphView.showMemory, Prefs.memoryStyle == 1 {
            let d = memory.usedFraction - memShown
            if abs(d) > 0.002 {
                memShown += d * 0.14
                graphView.memoryLevel = memShown
                graphView.setNeedsDisplay(graphView.memoryRect.insetBy(dx: -2, dy: 0))
                moved = true
            }
        }
        if graphView.showBoost {
            var target = boostTarget
            if Prefs.boostMetric == .show {
                // just for show: a lively idle with a little wobble, revving up with whatever the Mac is doing
                let t = ProcessInfo.processInfo.systemUptime
                target = min(1, target + 0.025 * sin(t * 7.3) + 0.015 * sin(t * 2.1))
            }
            let d = target - boostShown
            if abs(d) > 0.002 {
                boostShown += d * (Prefs.boostMetric == .show ? 0.22 : 0.14)
                graphView.boostLevel = boostShown
                graphView.setNeedsDisplay(graphView.boostRect.insetBy(dx: -2, dy: 0))
                moved = true
            }
        }
        return moved
    }

    /// While the screen sleeps (or another user's session is in front) nothing in the bar can be seen: the eyes,
    /// meters and disk lights stop until it wakes.
    private func watchScreenSleep() {
        let nc = NSWorkspace.shared.notificationCenter
        let pauses: [(Notification.Name, String)] = [(NSWorkspace.screensDidSleepNotification, "screen asleep"),
                                                     (NSWorkspace.sessionDidResignActiveNotification, "session switched away")]
        let resumes: [(Notification.Name, String)] = [(NSWorkspace.screensDidWakeNotification, "screen awake"),
                                                      (NSWorkspace.sessionDidBecomeActiveNotification, "session back")]
        for (name, why) in pauses {
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.pauseAnimations(why) }
        }
        for (name, why) in resumes {
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.resumeAnimations(why) }
        }
    }

    private func pauseAnimations(_ why: String) {
        eyes.pause(why); cpuPacer.pause(why); gpuPacer.pause(why); needlePacer.pause(why); disk.pause(why)
    }

    private func resumeAnimations(_ why: String) {
        eyes.resume(why); cpuPacer.resume(why); gpuPacer.resume(why); needlePacer.resume(why); disk.resume(why)
        refreshStatus()
    }

    /// New readings arrived (once a second): wake the needles that have somewhere to go.
    private func wakeNeedles() {
        if abs(gpu.utilization - gpuShown) > 0.002 { gpuPacer.wake() }
        let memMoves = graphView.showMemory && Prefs.memoryStyle == 1 && abs(memory.usedFraction - memShown) > 0.002
        let boostMoves = graphView.showBoost && (Prefs.boostMetric == .show || abs(boostTarget - boostShown) > 0.002)
        if memMoves || boostMoves { needlePacer.wake() }
    }

    /// One frame of the CPU meter; true if it moved.
    private func cpuStep() -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = max(0.001, now - cpuLastFrame), dt = min(0.1, elapsed), rate = Prefs.cpuRate
        cpuLastFrame = now
        cpuSince += elapsed
        if cpuSince >= 1 / rate - 0.004 { cpuSince = 0; cpu.sample() }
        // automatic damping: a glide of about two-thirds of a reading's interval, never shorter than 60 ms (the
        // kernel counts CPU time in 10 ms ticks, so very fast readings of one core are coarse and need smoothing)
        let k = 1 - exp(-dt / max(0.06, 0.65 / rate))
        // The meter glides while a reading is visibly away from what is shown (0.6% of the dial, 1% of a core's
        // bar: a fifth of a point); closer than that it holds still, so a quiet Mac's jitter doesn't keep it busy.
        var moved = false
        if abs(cpu.total - cpuShown) > 0.006 { cpuShown += (cpu.total - cpuShown) * k; moved = true }
        if cpuCoresShown.count != cpu.cores.count { cpuCoresShown = cpu.cores; moved = true }
        for i in cpuCoresShown.indices where abs(cpu.cores[i] - cpuCoresShown[i]) > 0.01 {
            cpuCoresShown[i] += (cpu.cores[i] - cpuCoresShown[i]) * k
            moved = true
        }
        let hold = Prefs.cpuStyle == 1 ? Prefs.cpuPeakHold : 0
        if hold > 0 {
            if cpuPeaks.count != cpuCoresShown.count {
                cpuPeaks = cpuCoresShown; cpuPeakAt = Array(repeating: now, count: cpuCoresShown.count)
            }
            for i in cpuPeaks.indices {
                if cpuCoresShown[i] >= cpuPeaks[i] { cpuPeaks[i] = cpuCoresShown[i]; cpuPeakAt[i] = now }
                else if now - cpuPeakAt[i] > hold {
                    cpuPeaks[i] = max(cpuCoresShown[i], cpuPeaks[i] - 0.9 * dt)     // let go: fall at 90% a second
                    moved = true
                }
            }
        } else if !cpuPeaks.isEmpty { cpuPeaks = []; moved = true }
        graphView.cpuPeaks = cpuPeaks
        guard moved else { return false }
        graphView.cpu = cpuShown
        graphView.cpuCores = cpuCoresShown
        graphView.setNeedsDisplay(graphView.cpuRect.insetBy(dx: -1, dy: 0))
        return true
    }
    private let eyes = EyesAnimator()
    #if !APPSTORE
    let shake = ShakeDetector()
    #endif
    private let corners = HotCorners()
#if !APPSTORE
    private let scroll = ScrollReverser()
    private let updater = Updater()
#endif
    let sleep = SleepManager()
    let disk = DiskMonitor()
    let diskSettings = DiskLightSettings()
    private(set) var lidSleepDisabled = false

    private var battery: BatteryReading?
    private var batteryHistory = History(capacity: 3600)   // watts, 1 h at 1 Hz
    private var lastLayoutKey = ""
    // the bar as two menu bar items (Settings ▸ Menu Bar ▸ Split…), keyed "left" and "right"
    private var slices: [String: (item: NSStatusItem, view: BarSliceView)] = [:]
    private var splitActive = false
    private weak var menuHost: NSStatusItem?
    // squeezing the bar to fit beside the notch
    private var fitTimer: Timer?
    /// The distance from the bar's right edge to the notch, and a new reading waiting to be confirmed.
    private var barRoom: CGFloat?
    private var roomCandidate: (room: CGFloat, at: Date)?
    /// The space macOS adds around each menu bar item, beyond the length asked for (16 points on macOS 27).
    private var itemPad: CGFloat = 16
    /// Extra room kept clear of the notch, learned each time macOS put the whole bar away anyway (reset when the
    /// clearance is changed in Settings).
    private var learnedMargin: CGFloat = min(24, CGFloat(UserDefaults.standard.double(forKey: "barLearnedMargin")))
    private var hiddenSeen = 0
    private var marginChangedAt = Date.distantPast
    /// No joining the halves again until then (joined once and macOS put the bar away).
    private var joinBlockedUntil = Date.distantPast
    #if !APPSTORE
    /// The left half in BoostBar's own window beside the notch (Settings ▸ Menu Bar ▸ Keep the left half beside the
    /// notch), the spans it shows, and why it was last hidden (logged once per change).
    private var pinned: PinnedHalfWindow?
    private var pinnedSpans: [StatusGraphView.Span]?
    private var pinnedState = ""
    private var pinnedTimer: Timer?
    #endif

    private lazy var settingsWindow = SettingsWindow(app: self)

    private var hoverTarget: StatusGraphView.Target?
    /// The paperclip's hover was opened by a transfer, not the pointer.
    private var clipHoverAuto = false
    private var hoverTimer: Timer?
    private var menuIsOpen = false
    private let statusMenu = NSMenu()
    private var mouseMonitor: Any?
    private var globalMouseMonitor: Any?
    private var globalMoveMonitor: Any?
    private var menuClosedAt = Date.distantPast

    static let awakeDurations: [(label: String, minutes: Int?)] = [
        ("Indefinitely", nil), ("15 Minutes", 15), ("30 Minutes", 30), ("1 Hour", 60),
        ("2 Hours", 120), ("4 Hours", 240), ("8 Hours", 480),
    ]

    // MARK: - Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        watchScreenSleep()
        Motion.watch()
        Online.watch()
        InternetCheck.shared.onChange = { [weak self] in
            BarLog.shared.event(InternetCheck.shared.noInternet ? "no internet" : "internet back")
            self?.refreshStatus()
        }
        Prefs.registerDefaults()
        LightPrefs.migrate()
        if let i = CommandLine.arguments.firstIndex(of: "--snapshot-settings"), i + 1 < CommandLine.arguments.count {
            settingsWindow.snapshot(to: CommandLine.arguments[i + 1])   // layout check: render every Settings tab, then quit
            SupportWindow.shared.snapshot(to: CommandLine.arguments[i + 1])
            ClipHoldWindow.snapshot(to: CommandLine.arguments[i + 1])
            PreviewDrawing.snapshot(to: CommandLine.arguments[i + 1])
            #if APPSTORE
            EditionNotice.shared.snapshot(to: CommandLine.arguments[i + 1])
            #endif
            exit(0)
        }
        #if !APPSTORE
        if MoveToApplications.offerIfNeeded() { return }
        #endif
        // First run: one short welcome. Every later prompt waits in PromptQueue, so only one is up at a time.
        WelcomeWindow.shared.openSettings = { [weak self] in self?.openSettings() }
        WelcomeWindow.showIfFreshInstall()
        #if APPSTORE
        EditionNotice.showOnceAfterInstall()     // what this edition leaves out, once, after the welcome
        SaverFolder.restore()                    // the Screen Savers folder, if the person connected it before
        #endif
        #if !APPSTORE
        DispatchQueue.global(qos: .utility).async { BundledSaver.migrateRenamed() }
        // the screensaver pack is its own download: offer it once (in turn), and keep an installed one at this version
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { SaverPack.checkAtLaunch() }
        #endif

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            graphView.frame = button.bounds
            graphView.autoresizingMask = [.width, .height]
            button.addSubview(graphView)
            button.setAccessibilityLabel("BoostBar")
        }
        graphView.onHover = { [weak self] t in self?.hoverChanged(t) }
        graphView.onExit = { [weak self] in self?.hideHover() }
        // a click opens the menu under whichever of the split bar's two items was pressed (or under the bar)
        graphView.onClick = { [weak self] in
            guard let self else { return }
            let pt = NSEvent.mouseLocation
            let under = self.slices.values.first { $0.item.isVisible && ($0.item.button?.window?.frame.insetBy(dx: 0, dy: -4).contains(pt) ?? false) }?.item
            self.openMenu(on: self.splitActive ? (self.pressedSlice ?? under) : nil)
            self.pressedSlice = nil
        }
        graphView.onEyesClick = { [weak self] in self?.hideHover(); self?.eyesClicked() }
        graphView.onWeatherClick = { [weak self] in
            guard let self else { return }
            self.hideHover(); RadarWindow.shared.show(weather: self.weather)
        }
        graphView.onLightsClick = { [weak self] in self?.hideHover(); self?.toggleLights() }
        graphView.onSnowClick = { [weak self] in self?.hideHover(); self?.toggleSnowMenu() }
        #if !APPSTORE
        // ClipBridge: the paperclip piece opens its Settings tab; its look and hover follow ClipBridge's state
        graphView.onClipClick = { [weak self] in self?.hideHover("the paperclip was clicked"); self?.settingsWindow.show(tab: "ClipBridge") }
        let clipBridge = ClipBridgeHost.shared
        clipBridge.relayout = { [weak self] in self?.refreshStatus() }
        clipBridge.redraw = { [weak self] in
            guard let self else { return }
            self.syncClip()
            self.graphView.setNeedsDisplay(self.graphView.clipRect.insetBy(dx: -2, dy: 0))   // the pause slash reaches a point past each side
        }
        clipBridge.anchor = { [weak self] in
            guard let self, self.graphView.showClip else { return nil }
            return self.graphView.screenRect(for: .clipbridge)
        }
        // a transfer that takes a while opens the paperclip's hover with its pie (Settings ▸ ClipBridge), and lets it go
        // a moment after it ends unless the pointer is on the paperclip or the panel
        clipBridge.autoHover = { [weak self] open in
            guard let self, self.graphView.showClip else { return }
            if open {
                guard !self.menuIsOpen, self.hoverTarget == nil || self.hoverTarget == .clipbridge else { return }
                self.hoverTimer?.invalidate()
                self.hoverTarget = .clipbridge
                self.clipHoverAuto = true
                self.showHover(.clipbridge)
            } else if self.clipHoverAuto {
                self.clipHoverAuto = false
                let p = NSEvent.mouseLocation
                let onClip = self.graphView.screenRect(for: .clipbridge)?.insetBy(dx: -4, dy: -4).contains(p) ?? false
                if self.hoverTarget == .clipbridge && !onClip && !HoverPanel.shared.contains(p) { self.hideHover("its transfer ended") }
            }
        }
        clipBridge.hoverFrame = { [weak self] in
            MainWatch.shared.doing("hover")
            defer { MainWatch.shared.done() }
            guard let self, self.hoverTarget == .clipbridge, HoverPanel.shared.isVisible, let c = clipBridge.hoverContent() else { return }
            HoverPanel.shared.update(c)
        }
        // a lights change made on another machine: apply it here as if it had been made in Settings
        LightsSyncHost.shared.onApplied = { [weak self] in
            self?.applySettings()
            NotificationCenter.default.post(name: .boostBarStateChanged, object: nil)
        }
        clipBridge.setUp()
        #endif
        LightsController.shared.reading = { [weak self] m in self?.reading(BoostMetric(rawValue: m) ?? Prefs.boostMetric) ?? 0 }
        LightsController.shared.weatherSnow = { [weak self] in
            guard Prefs.showWeather, let c = self?.weather.current else { return 0 }
            return LightPrefs.snowFor(snowing: c.sky == .snow, sleet: c.sky == .sleet, rateMMH: c.rainRateMMH)
        }
        LightsController.shared.weatherWind = { [weak self] in
            guard Prefs.showWeather, let c = self?.weather.current, let w = c.windMS else { return nil }
            return (w, c.windDir ?? 270, c.gustMS ?? w)
        }
        LightsController.shared.onStatus = { NotificationCenter.default.post(name: .boostBarStateChanged, object: nil) }
        graphView.onDragBegan = { [weak self] in self?.hideHover("a piece was dragged") }
        graphView.onReorder = { [weak self] order in self?.setOrder(order) }
        graphView.onLeftSetChanged = { set in
            Prefs.leftPieces = set
            BarLog.shared.event("kept left of the notch: " + (set.isEmpty ? "nothing" : set.map(\.rawValue).sorted().joined(separator: "+")))
        }
        // a drag's side of the notch: the pointer against the middle of the notch on the bar's display
        graphView.dragSide = { [weak self] in
            guard let self, let w = self.anchorButton?.window, let (screen, end) = BarFit.notchEdge(for: [w]),
                  let start = BarFit.notchStart(on: screen) else { return nil }
            let m = NSEvent.mouseLocation
            guard m.x >= screen.frame.minX, m.x <= screen.frame.maxX else { return nil }
            return m.x < (start + end) / 2
        }
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusButtonDown(_:))
            button.sendAction(on: [.leftMouseDown, .rightMouseDown])
        }
        eyes.view = graphView
        NotificationCenter.default.addObserver(forName: .boostBarTipClicked, object: nil, queue: .main) { [weak self] _ in
            self?.eyes.trigger(.hearts, for: 5)
            self?.maximumBoost()
        }
        alerts.onRaise = { [weak self] k in
            guard let self, Prefs.alertEyes, Prefs.showEyes else { return }
            self.eyes.trigger(k.emotion, for: 6, force: true)
        }
        alerts.onChange = { [weak self] in
            self?.refreshStatus()
            NotificationCenter.default.post(name: .boostBarStateChanged, object: nil)
        }
        #if !APPSTORE
        shake.onShake = { [weak self] on in self?.eyes.shaking = on }
        shake.onMotion = { g, m in LightsController.shared.motion(gravityX: g[0], shakeX: m[0]) }
        LightsController.shared.wantMotion = { [weak self] on in if on { self?.shake.start(for: "lights") } else { self?.shake.stop(for: "lights") } }
        #endif
        corners.onCorner = { [weak self] c, screen in self?.hotCorner(c, screen) }
        weather.onChange = { [weak self] in
            RadarWindow.shared.update()
            self?.refreshStatus()
            NotificationCenter.default.post(name: .boostBarStateChanged, object: nil)
        }
        weather.onStationReading = {
            NotificationCenter.default.post(name: .boostBarWeatherReading, object: nil)
            RadarWindow.shared.update()        // the radar window's station card stays live while it's open
        }
        weather.onHoverFrame = { [weak self] in
            // the radar loop stepped (or finished loading): redraw the open panel
            guard let self, self.hoverTarget == .weather, HoverPanel.shared.isVisible, let c = self.weather.hoverContent() else { return }
            HoverPanel.shared.update(c)
        }

        // The menu is attached only while it's open, so a drag on the bar can reorder pieces instead.
        statusMenu.delegate = self
        statusMenu.autoenablesItems = false

        // Catch mouse-downs on our status item before the status button does, so we can tell a
        // click (open the menu) from a drag (reorder pieces). ⌘-drag is left to macOS.
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] e in
            guard let self, !e.modifierFlags.contains(.command), !self.menuIsOpen, let w = e.window else { return e }
            if w === self.statusItem.button?.window, !self.splitActive {
                self.graphView.trackMouse(from: e)
                return nil
            }
            #if !APPSTORE
            // the pinned left half: the same click-or-drag (a click's menu opens under the right-hand item)
            if let pw = self.pinned, w === pw, let p = pw.slice.masterPoint(pw.slice.convert(e.locationInWindow, from: nil)) {
                self.pressedSlice = self.slices["right"]?.item
                self.graphView.trackMouse(at: p)
                return nil
            }
            #endif
            // one of the split bar's two items: the same click-or-drag, on the strip they both show
            if let hit = self.slices.values.first(where: { $0.item.isVisible && $0.item.button?.window === w }),
               let p = hit.view.masterPoint(hit.view.convert(e.locationInWindow, from: nil)) {
                self.pressedSlice = hit.item
                self.graphView.trackMouse(at: p)
                return nil
            }
            return e
        }
        // macOS 27 can keep the mouse-down to itself; a press anywhere is checked against the bar's position instead.
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] _ in
            self?.graphView.pointerPressed()
        }
        // After a long rest the bar can stop getting its own hover events until a click; a move over it is noticed here.
        globalMoveMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] _ in
            self?.graphView.pointerMovedAnywhere()
        }
        // The click that closes the open menu must not count as a new press (it would open the menu again).
        graphView.canBeginPress = { [weak self] in
            guard let self else { return false }
            return !self.menuIsOpen && Date().timeIntervalSince(self.menuClosedAt) > 0.3
        }

#if !APPSTORE
        scroll.reverseTrackpad = Prefs.reverseTrackpad
        scroll.reverseHorizontal = Prefs.reverseHorizontal
        scroll.onNeedsPermission = {
            guard Prefs.reverseScroll else { return }
            PermissionGuide.shared.show()
        }
        PermissionGuide.shared.onLater = { [weak self] in self?.scroll.stopWaiting() }   // no polling after Later
        scroll.onStateChange = {
            if ScrollReverser.hasPermission { PermissionGuide.shared.close() }
            NotificationCenter.default.post(name: .boostBarStateChanged, object: nil)
        }
        if Prefs.reverseScroll { scroll.start() }
        lidSleepDisabled = LidSleep.isDisabled
#endif

        sleep.keepDisplayAwake = Prefs.keepDisplayAwake
        sleep.restoreSaved()      // Keep Awake left on comes back after an update, a crash or a restart
        #if !APPSTORE
        syncLid()      // lid-closed mode outlives a restart, and it is part of Keep Awake
        sleep.onExpire = { [weak self] in self?.keepAwakeTimeUp() }
        #endif
        sleep.onChange = { [weak self] in
            self?.refreshStatus()
            NotificationCenter.default.post(name: .boostBarStateChanged, object: nil)
        }

        disk.onLEDChange = { [weak self] in
            guard let self else { return }
            self.graphView.litKeys = self.disk.lit
            self.graphView.setNeedsDisplay(self.graphView.diskRect.insetBy(dx: -3, dy: 0))   // just the LEDs
        }
        disk.onDrivesChanged = { [weak self] in
            self?.applySettings()
            NotificationCenter.default.post(name: .boostBarStateChanged, object: nil)
        }
        disk.start()

        net.onUpdate = { [weak self] in self?.tick() }
        net.start()
        applySettings()

        #if APPSTORE
        TipJar.startObserving()
        #endif
        SupportWindow.shared.showAfterAFewDays()
        InstallPing.sendIfNeeded()

#if !APPSTORE
        Updater.reportFailedSwap()
        if Prefs.checkOnLaunch {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                self?.updater.check(userInitiated: false)
            }
        }
#endif
        // Once a day while running: check for updates (menu bar apps run for weeks), and the tip jar's one showing.
        let daily = Timer(timeInterval: 24 * 3600, repeats: true) { [weak self] _ in
#if !APPSTORE
            if Prefs.checkOnLaunch { self?.updater.check(userInitiated: false) }
#endif
            SupportWindow.shared.showAfterAFewDays()
        }
        daily.tolerance = 3600
        RunLoop.main.add(daily, forMode: .common)
    }

    func applicationWillTerminate(_ notification: Notification) {
        sleep.releaseForQuit()    // not allow(): Keep Awake is remembered for the next launch
        #if !APPSTORE
        ClipBridgeHost.shared.willTerminate()
        scroll.stop()
        #endif
    }

    // MARK: - Settings

    /// Re-read every preference and apply it to the monitors and the status item.
    func applySettings() {
        disk.ledDurationMs = Double(diskSettings.durationMs)
        disk.enabledKeys = Set(disk.drives.filter { diskSettings.isEnabled($0) }.map(\.key))
        disk.isActive = diskSettings.showDisks

        eyes.googly = Prefs.googly
        eyes.emotions = Prefs.emotions
        eyes.lazy = Prefs.lazyEyes
        eyes.blink = Prefs.eyeBlink
        eyes.allowCrossEye = Prefs.allowCrossEye
        eyes.setRunning(Prefs.showEyes)
        #if !APPSTORE
        if Prefs.showEyes { shake.start(for: "eyes") } else { shake.stop(for: "eyes") }
        #endif

        var watch: Set<Corner> = [Prefs.cornerAwake]
        watch.insert(Prefs.cornerSaver)
        #if !APPSTORE
        watch.insert(Prefs.cornerSleep)
        #endif
        corners.watched = watch
        weather.applySettings()
        LightsController.shared.apply()

        if statusItem != nil { refreshStatus() }
    }

    private func hotCorner(_ c: Corner, _ screen: NSScreen) {
        if c == Prefs.cornerSaver && c != .none {
            Toast.shared.show("Screen saver…", symbol: "sparkles.tv", near: c, on: screen)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { BundledSaver.startNow() }
            return
        }
        #if !APPSTORE
        if c == Prefs.cornerSleep && c != .none {
            guard endKeepAwake() else { return }      // lid-closed mode blocks this too, so it has to end first
            Toast.shared.show("Sleeping…", symbol: "moon.zzz.fill", near: c, on: screen)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                Shell.run("/usr/bin/pmset", ["sleepnow"])
            }
            return
        }
        #endif
        if c == Prefs.cornerAwake && c != .none {
            toggleKeepAwake()
            Toast.shared.show(sleep.isPreventing ? "Keep Awake ON" : "Keep Awake OFF",
                              symbol: sleep.isPreventing ? "cup.and.saucer.fill" : "moon.fill", near: c, on: screen)
        }
    }

    func keepAwake(minutes: Int?) {
        sleep.prevent(for: minutes.map { TimeInterval($0 * 60) })
    }

    /// Keep Awake is the main switch: turning it off ends lid-closed mode with it, so nothing keeps the Mac awake while
    /// the menu says it's off. False (and still on) when the admin password for that was cancelled.
    @discardableResult
    func endKeepAwake() -> Bool {
        #if !APPSTORE
        lidSleepDisabled = LidSleep.isDisabled
        if lidSleepDisabled {
            LidSleep.set(disabled: false)
            lidSleepDisabled = LidSleep.isDisabled
            if lidSleepDisabled {
                syncLid()
                refreshStatus()
                NotificationCenter.default.post(name: .boostBarStateChanged, object: nil)
                return false
            }
        }
        #endif
        sleep.allow()
        return true
    }

    #if !APPSTORE
    /// Lid-closed mode found on (from before a restart, or set with pmset) means the Mac is being kept awake: show it so.
    private func syncLid() {
        if lidSleepDisabled && !sleep.isPreventing { sleep.prevent(for: nil) }
    }

    /// The Keep Awake timer ran out, maybe with nobody there: a password for lid-closed mode is asked for without
    /// holding up the bar, and Keep Awake stays on until it is given.
    private func keepAwakeTimeUp() {
        lidSleepDisabled = LidSleep.isDisabled
        if !lidSleepDisabled || LidSleep.setQuietly(disabled: false) {
            lidSleepDisabled = LidSleep.isDisabled
            if !lidSleepDisabled { sleep.allow(); return }
        }
        sleep.prevent(for: nil)
        Shell.runAsAdminInBackground("/usr/bin/pmset -a disablesleep 0",
                                     prompt: "Keep Awake's time is up. BoostBar wants to turn off staying awake with the lid closed.") { [weak self] _ in
            guard let self else { return }
            self.lidSleepDisabled = LidSleep.isDisabled
            if !self.lidSleepDisabled { self.sleep.allow() }
        }
    }
    #endif

    func setKeepDisplayAwake(_ on: Bool) {
        sleep.keepDisplayAwake = on
        Prefs.keepDisplayAwake = on
    }

    // MARK: - Status item

    /// Once per second: sample battery history, redraw, and refresh an open hover panel.
    private func tick() {
        if BatteryMonitor.hasBattery, let b = BatteryMonitor.read() {
            batteryHistory.append(b.watts)
        }
        if !Prefs.showCPU { cpu.sample() }                     // the meter's own clock isn't running
        if Prefs.showGPU || (Prefs.showBoost && Prefs.boostMetric == .gpu) || hoverTarget == .gpu { gpu.sample() }
        memory.sample()
        if needsThermal { thermal.sample() }
        weather.tick()
        feedEmotions()
        checkAlerts()
        refreshStatus()
        wakeNeedles()
        updateAccessibility()
        if HoverPanel.shared.isVisible, let t = hoverTarget, let c = hoverContent(for: t) {
            HoverPanel.shared.update(c)
        }
    }

    /// VoiceOver: the bar is one picture, so its button carries a label and a value that reads out every piece shown
    /// ("CPU 23 percent, memory 61 percent, ..."). Updated once a second, only when it changes.
    private var lastAccessibilityValue = ""
    private func updateAccessibility() {
        var parts: [String] = []
        func percent(_ x: Double) -> String { "\(Int((x * 100).rounded())) percent" }
        func rate(_ x: Double) -> String { DiskMonitor.formatBytes(Int64(x)) + " per second" }
        if Prefs.showNetwork { parts.append("network up \(rate(net.currentUp)), down \(rate(net.currentDown))") }
        if Prefs.showBattery, let b = battery, let p = b.percent {
            parts.append("battery \(p) percent" + (b.externalConnected ? ", on power" : ""))
        }
        if Prefs.showCPU { parts.append("CPU \(percent(cpu.total))") }
        if Prefs.showGPU, gpu.available { parts.append("GPU \(percent(gpu.utilization))") }
        if Prefs.showMemory, memory.total > 0 { parts.append("memory \(percent(Double(memory.used) / Double(memory.total)))") }
        if graphView.showThermal, let t = thermal.cpu { parts.append("temperature \(Self.deg(t))") }
        if Prefs.showWeather { let t = weather.tile; parts.append("weather \(t.text)" + (t.reason.isEmpty ? "" : ", \(t.reason)")) }
        #if !APPSTORE
        if graphView.showClip {
            let cb = ClipBridgeHost.shared
            parts.append("ClipBridge " + (cb.pieceMissed ? "the last copy didn't go across" : cb.pieceGlow ? "copy ready to paste" : cb.pieceState == "alone" ? "no machine linked" : cb.pieceState)
                         + (cb.pieceBar.map { ", transfer \(Int($0.fraction * 100)) percent" } ?? ""))
        }
        #endif
        let value = parts.joined(separator: ", ")
        guard value != lastAccessibilityValue else { return }
        lastAccessibilityValue = value
        statusItem?.button?.setAccessibilityValue(value)
        statusItem?.button?.setAccessibilityHelp("Click for the BoostBar menu. Point at a piece for its chart.")
        for s in slices.values { s.item.button?.setAccessibilityValue(value) }
    }

    // What the eyes' emotions react to, gathered once a second.
    private var wasOnCharger: Bool?
    private var knownDrives: Int?
    private var fastDownloadSeconds = 0

    /// Temperatures are read only while something uses them.
    private var needsThermal: Bool {
        Prefs.showThermal || Prefs.alertOn(.heat) || hoverTarget == .thermal
            || (Prefs.showBoost && [.temperature, .fan].contains(Prefs.boostMetric))
            || (Prefs.showEyes && Prefs.emotions.contains(.sweating))
    }

    private func checkAlerts() {
        let now = ProcessInfo.processInfo.systemUptime
        if now - diskCheckedAt > 30 {
            diskCheckedAt = now
            let keys: Set<URLResourceKey> = [.volumeNameKey, .volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey]
            if let v = try? URL(fileURLWithPath: "/").resourceValues(forKeys: keys),
               let free = v.volumeAvailableCapacityForImportantUsage, let total = v.volumeTotalCapacity, total > 0 {
                startupDisk = (name: v.volumeName ?? "Startup disk", freeFraction: Double(free) / Double(total), free: free)
            }
            fullestDisk = startupDisk
            if Prefs.alertExternalDisks {
                // external drives too: the fullest of them all is the one the alert speaks for. Not read-only ones,
                // network shares, Time Machine backups or anything under a gigabyte (installers, disk images).
                let more: [URLResourceKey] = [.volumeNameKey, .volumeAvailableCapacityKey, .volumeTotalCapacityKey, .volumeIsInternalKey,
                                              .volumeIsReadOnlyKey, .volumeIsLocalKey, .volumeIsRootFileSystemKey]
                for u in FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: more, options: [.skipHiddenVolumes]) ?? [] {
                    guard let v = try? u.resourceValues(forKeys: Set(more)), v.volumeIsRootFileSystem != true, v.volumeIsInternal != true,
                          v.volumeIsReadOnly != true, v.volumeIsLocal != false, let total = v.volumeTotalCapacity, total > 1_000_000_000,
                          let free = v.volumeAvailableCapacity else { continue }
                    let name = v.volumeName ?? u.lastPathComponent
                    if name.localizedCaseInsensitiveContains("time machine") || name.hasPrefix("Backups of ") { continue }
                    let f = Double(free) / Double(total)
                    if fullestDisk == nil || f < fullestDisk!.freeFraction { fullestDisk = (name: name, freeFraction: f, free: Int64(free)) }
                }
            }
        }
        let b = battery
        alerts.evaluate(AlertInputs(cpu: cpu.total, memory: memory.pressure, cpuTemp: thermal.cpu, batteryPercent: b?.percent,
                                    onCharger: b?.externalConnected ?? true, disk: fullestDisk ?? startupDisk,
                                    netBytesPerSecond: net.currentUp + net.currentDown))
    }

    /// A tip: hearts in the eyes and a "Maximum Boost!" banner under the menu bar item.
    private func maximumBoost() {
        guard let b = anchorButton, let w = b.window else { return }
        let anchor = w.convertToScreen(b.convert(b.bounds, to: nil))
        Toast.shared.show("Maximum Boost! Thanks ⚡", symbol: "bolt.heart.fill", under: anchor, seconds: 3)
    }

    private func feedEmotions() {
        guard Prefs.showEyes else { return }
        eyes.cpuLoad = cpu.total
        eyes.cpuTemp = thermal.cpu
        eyes.hotAt = Prefs.alertThreshold(.heat)
        let b = battery
        eyes.batteryPercent = b?.percent
        let charger = b?.externalConnected ?? true
        eyes.onCharger = charger
        if let was = wasOnCharger, !was, charger { eyes.trigger(.happy, for: 4) }          // charger plugged in
        wasOnCharger = charger
        // a big download finishing: fast for a while, then quiet
        if net.currentDown > 1_000_000 { fastDownloadSeconds += 1 }
        else {
            if net.currentDown < 100_000, fastDownloadSeconds >= 10 { eyes.trigger(.happy, for: 4) }
            if net.currentDown < 100_000 { fastDownloadSeconds = 0 }
        }
        // a drive plugged in
        let n = disk.drives.count
        if let k = knownDrives, n > k { eyes.trigger(.startled, for: 0.9) }
        knownDrives = n
    }

    /// Settings ▸ Eyes ▸ Emotions: hovering a checkbox previews that emotion until the pointer leaves it.
    func previewEmotion(_ e: Emotion, _ on: Bool) {
        if on { eyes.trigger(e, for: 3600, force: true) } else { eyes.endPreview(e) }
    }

    private func refreshStatus() {
        let bits = Prefs.useBits
        battery = BatteryMonitor.hasBattery ? BatteryMonitor.read() : nil

        if !graphView.isDragging { graphView.order = Prefs.segmentOrder; graphView.leftSet = Prefs.leftPieces }  // don't yank a piece mid-drag
        graphView.showNetwork = Prefs.showNetwork
        graphView.showBattery = Prefs.showBattery
        graphView.showDisks = diskSettings.showDisks
        graphView.showEyes = Prefs.showEyes
        graphView.showCPU = Prefs.showCPU
        graphView.netUnit = Prefs.netUnit
        graphView.netBits = Prefs.useBits
        graphView.netDisplay = Prefs.netDisplay
        graphView.cpuStyle = Prefs.cpuStyle
        graphView.cpuPlate = Prefs.cpuPlate
        graphView.gpuPlate = Prefs.gpuPlate
        graphView.netPlate = Prefs.netPlate
        if cpuCoresShown.count != cpu.cores.count { cpuCoresShown = cpu.cores }
        graphView.cpu = cpuShown
        graphView.cpuCores = cpuCoresShown
        setCPUMeterRunning(Prefs.showCPU)
        graphView.showGPU = Prefs.showGPU && gpu.available
        graphView.gpu = gpu.history.suffix(StatusGraphView.gpuGraphPoints)
        graphView.gpuMemory = gpu.memoryFraction
        graphView.gpuStyle = Prefs.gpuStyle
        let gpuGauge = graphView.showGPU && Prefs.gpuStyle == 1
        if !gpuGauge { gpuShown = gpu.utilization }
        graphView.gpuLevel = gpuShown
        setGPUGaugeRunning(gpuGauge)
        // memory
        graphView.showMemory = Prefs.showMemory
        graphView.memoryStyle = Prefs.memoryStyle
        graphView.memPlate = Prefs.memPlate
        let total = Double(max(memory.total, 1))
        graphView.memory = memory.history.suffix(StatusGraphView.gpuGraphPoints).map { $0 / total }
        graphView.memoryPressure = memory.pressure.rawValue
        graphView.memorySwap = memory.swapFraction
        if !(Prefs.showMemory && Prefs.memoryStyle == 1) { memShown = memory.usedFraction }
        graphView.memoryLevel = memShown
        // temperature
        graphView.showThermal = Prefs.showThermal && thermal.available
        if graphView.showThermal { setThermalText() }
        // weather
        graphView.showWeather = Prefs.showWeather
        if graphView.showWeather {
            let t = weather.tile
            graphView.weatherSymbol = t.symbol
            graphView.weatherText = t.text
            graphView.weatherTint = graphView.weatherColor(t.tint)
            graphView.weatherDot = t.dot
            graphView.weatherDim = t.dim
        }
        // the extra boost gauge
        graphView.showBoost = Prefs.showBoost
        graphView.boostLabel = Prefs.boostMetric.label
        graphView.boostPlate = Prefs.boostPlate
        boostTarget = boostReading()
        if !Prefs.showBoost { boostShown = boostTarget }
        graphView.boostLevel = boostShown
        setNeedlesRunning((Prefs.showMemory && Prefs.memoryStyle == 1) || Prefs.showBoost)
        // alerts
        graphView.alertBadge = Prefs.alertBadge && !alerts.isEmpty
        graphView.eyeSize = Prefs.eyeSize
        graphView.singleEye = Prefs.singleEye
        // bloodshot whenever anything keeps the Mac awake: the menu, Settings, a timer, the hot corner or lid-closed mode.
        // Heat only sweats: red means awake.
        graphView.bloodshot = sleep.isPreventing || lidSleepDisabled
        graphView.verticalLabels = Prefs.verticalLabels
        graphView.gaugeLabels = Prefs.gaugeLabels
        graphView.cpuBarColor = Prefs.barColor("cpu"); graphView.gpuBarColor = Prefs.barColor("gpu"); graphView.memBarColor = Prefs.barColor("memory")
        graphView.pirate = Prefs.pirate
        graphView.lashes = Prefs.lashes
        graphView.santaMode = Prefs.santaHat
        syncClip()
        graphView.showLights = LightPrefs.enabled || LightPrefs.snowOwnSwitch
        graphView.showLightSwitch = LightPrefs.enabled
        graphView.showSnowSwitch = LightPrefs.snowOwnSwitch
        graphView.snowOn = LightPrefs.snowOn
        graphView.lightsOn = LightPrefs.on
        graphView.lightsDecorator = LightPrefs.switchStyle == 1
        graphView.ledSize = diskSettings.ledSize
        graphView.upColor = Prefs.upColor
        graphView.downColor = Prefs.downColor
        graphView.battery = battery
        InternetCheck.shared.setEnabled(Prefs.netInternetGlow && Prefs.showNetwork)
        graphView.noInternet = Prefs.netInternetGlow && InternetCheck.shared.noInternet
        graphView.up = net.upHistory
        graphView.down = net.downHistory
        graphView.upText = NetworkMonitor.format(net.currentUp, bits: bits, unit: Prefs.netUnit)
        graphView.downText = NetworkMonitor.format(net.currentDown, bits: bits, unit: Prefs.netUnit)
        let links = Prefs.netSplit ? net.activeLinks : []
        graphView.netRows = links.count >= 2 ? links.map {
            .init(id: $0.id, symbol: $0.symbol, up: $0.up, down: $0.down,
                  upText: NetworkMonitor.format($0.currentUp, bits: bits, unit: Prefs.netUnit), downText: NetworkMonitor.format($0.currentDown, bits: bits, unit: Prefs.netUnit))
        } : []
        graphView.leds = disk.drives.filter { diskSettings.isEnabled($0) }
            .map { StatusGraphView.LED(key: $0.key, color: diskSettings.color($0)) }
        graphView.litKeys = disk.lit
        graphView.awake = lidSleepDisabled ? .lidAwake : (sleep.isPreventing ? .keepAwake : .normal)

        let h = barHeight
        if !Prefs.fitBar { graphView.compact = 0 }
        let width = graphView.layoutSegments(height: h)
        let split = Prefs.splitBar
        if !split || pinEligible { graphView.joinWhole = false }
        // the room beside the notch is measured by the fit check (see runFitCheck), not on every tick
        if split || Prefs.fitBar { if graphView.splitBudget == nil { updateBudget() } } else { graphView.splitBudget = nil }
        let slots = split ? graphView.slots(totalWidth: width) : []
        let layoutKey = "\(split)|\(graphView.isDragging)|\(graphView.compact)|\(slots.map { "\($0.id):\($0.spans)" }.joined(separator: ","))|\(width)|\(graphView.networkRect)|\(graphView.batteryRect)|\(graphView.diskRect)|\(graphView.eyesRect)|\(graphView.cpuRect)|\(graphView.gpuRect)|\(graphView.memoryRect)|\(graphView.thermalRect)|\(graphView.boostRect)|\(graphView.weatherRect)|\(graphView.clipRect)|\(graphView.alertRect)|\(Prefs.netUnit.rawValue)|pin=\(pinEligible)|join=\(graphView.joinWhole)|left=\(graphView.leftSet.map(\.rawValue).sorted())"
        if layoutKey != lastLayoutKey {
            lastLayoutKey = layoutKey
            if split { showSplit(slots, width: width, height: h) } else { showSingle(width: width) }
            if split || Prefs.fitBar {
                BarLog.shared.event("laid out: width \(Int(width)), compact \(graphView.compact), " + slots.map { s in
                    "\(s.id) \(Int(BarSliceView.length(for: s.spans)))pt " + graphView.extents.filter { e in s.spans.contains { e.minX >= $0.minX - 0.5 && e.maxX <= $0.maxX + 0.5 } }.map { $0.seg.rawValue }.joined(separator: "+")
                }.joined(separator: " | "))
            }
            if split || Prefs.fitBar { scheduleFitCheck(soon: true) }
        }
        setFitWatching(Prefs.fitBar || Prefs.splitBar)
        graphView.needsDisplay = true
    }

    // MARK: - The bar as separate menu bar items

    /// macOS hides whole menu bar items when there's no room beside the notch, leftmost first. In two halves, the
    /// right-hand one stays when the whole bar wouldn't fit. Two items rather than one per piece keeps the bar as
    /// tight as it is in one piece (macOS spaces separate items apart).
    private func showSplit(_ slots: [(id: String, spans: [StatusGraphView.Span])], width: CGFloat, height: CGFloat) {
        if !splitActive {
            splitActive = true
            graphView.removeFromSuperview()
            statusItem.isVisible = false
            graphView.screenToStrip = { [weak self] pt in self?.stripPoint(fromScreen: pt) }
            graphView.onDragMoved = { [weak self] in self?.refreshStatus() }      // pieces can move between the two items
            graphView.toScreen = { [weak self] r in
                guard let self else { return nil }
                for v in self.liveSliceViews { if let out = v.screenRect(forMaster: r) { return out } }
                return nil
            }
            graphView.onInvalidate = { [weak self] r in
                guard let self else { return }
                for v in self.liveSliceViews {
                    // a module's rect goes through as a rect, so only that module is repainted
                    if let r { v.setNeedsDisplay(forMaster: r) } else { v.needsDisplay = true }
                }
            }
        }
        graphView.frame = NSRect(x: 0, y: 0, width: width, height: height)
        // with the left half pinned beside the notch, it isn't a menu bar item at all
        let pin = pinEligible
        let asItems = slots.filter { !(pin && $0.id == "left") }
        // new items appear to the left of the ones already there, so make the missing ones from the right end first
        for slot in asItems.reversed() where slices[slot.id] == nil {
            let item = NSStatusBar.system.statusItem(withLength: BarSliceView.length(for: slot.spans))
            item.autosaveName = "BoostBar-\(slot.id)"
            let view = BarSliceView(frame: item.button?.bounds ?? .zero)
            view.master = graphView
            view.autoresizingMask = [.width, .height]
            if let b = item.button {
                b.addSubview(view)
                b.setAccessibilityLabel("BoostBar \(slot.id)")
                b.target = self
                b.action = #selector(sliceDown(_:))
                b.sendAction(on: [.leftMouseDown, .rightMouseDown])
            }
            slices[slot.id] = (item, view)
        }
        let showing = Set(asItems.map { $0.id })
        for (id, s) in slices where !showing.contains(id) && s.item.isVisible {
            // Empty it first, so no picture of a piece can stay behind in it. And not in the middle of a drag: the
            // press may have started on this very item, and an item hidden while its button is still tracking the
            // press could leave its last picture (a dragged piece, highlighted) on the menu bar. It waits, empty and
            // narrow, and goes once the piece is dropped (the drop lays the bar out again).
            s.view.spans = []
            s.view.display()
            if graphView.isDragging { s.item.length = BarSliceView.length(for: []); continue }
            s.item.isVisible = false
        }
        for slot in asItems {
            guard let s = slices[slot.id] else { continue }
            s.view.spans = slot.spans
            s.item.length = BarSliceView.length(for: slot.spans)
            if !s.item.isVisible { s.item.isVisible = true }
        }
        #if !APPSTORE
        pinnedSpans = pin ? slots.first { $0.id == "left" }?.spans : nil
        syncPinned()
        #endif
    }

    /// The views now showing the split bar: its visible menu bar items, and the pinned left half when it is up.
    private var liveSliceViews: [BarSliceView] {
        var views = slices.values.filter { $0.item.isVisible }.map { $0.view }
        #if !APPSTORE
        if let p = pinned, p.isVisible { views.append(p.slice) }
        #endif
        return views
    }

    /// Keep the left half beside the notch: asked for, split, and Accessibility allowed (to keep clear of the front
    /// app's menus). Without Accessibility the left half stays a menu bar item, as before.
    private var pinEligible: Bool {
        #if APPSTORE
        return false
        #else
        return Prefs.splitBar && Prefs.pinLeftHalf && Self.axAllowed
        #endif
    }

    /// Whether Accessibility is allowed, asked of the system at most every 5 seconds (the bar asks on every redraw).
    static var axAllowed: Bool {
        if Date().timeIntervalSince(axCheckedAt) > 5 { axCached = AXIsProcessTrusted(); axCheckedAt = Date() }
        return axCached
    }
    private static var axCached = false
    private static var axCheckedAt = Date.distantPast

    #if !APPSTORE
    /// Puts the pinned left half just left of the notch, level with the right-hand item, or takes it away (full
    /// screen, the menu bar hidden, the right-hand item put away, or the front app's menus reaching it).
    private func syncPinned() {
        guard let spans = pinnedSpans, splitActive else { hidePinned("not split, or everything fits right of the notch"); return }
        guard let right = slices["right"]?.item, right.isVisible, let rw = right.button?.window,
              let (screen, end) = BarFit.notchEdge(for: [rw]), let start = BarFit.notchStart(on: screen) else {
            hidePinned("no right-hand item on a display with a notch"); return
        }
        let rf = rw.frame
        guard rf.minX >= end - 1 else { hidePinned("the right-hand item is put away"); return }
        guard rf.minY < screen.frame.maxY - 2, rf.maxY > screen.frame.maxY - 60, rw.occlusionState.contains(.visible) else {
            hidePinned("the menu bar is hidden (full screen or auto-hide)"); return
        }
        let w = BarSliceView.length(for: spans)
        // level with the right-hand item's button, not its window: on macOS 27 the window is the full height of the
        // menu bar and the button sits inside it, so matching the window put the left pieces a few points low
        let band = right.button.map { rw.convertToScreen($0.convert($0.bounds, to: nil)) } ?? rf
        let frame = NSRect(x: (start - 8 - w).rounded(), y: band.minY, width: w, height: band.height)
        if let menus = BarFit.frontMenusEnd(), menus > frame.minX - 6 {
            hidePinned("the front app's menus reach it (they end at \(Int(menus)), it starts at \(Int(frame.minX)))"); return
        }
        let p = pinned ?? makePinned()
        p.slice.master = graphView
        p.slice.spans = spans
        if let a = right.button?.effectiveAppearance, p.appearance?.name != a.name { p.appearance = a }
        if p.frame != frame { p.setFrame(frame, display: true) }
        if !p.isVisible { p.orderFrontRegardless() }
        let state = "pinned left half shown at \(Int(frame.minX))..\(Int(frame.maxX)), notch starts at \(Int(start))"
        if state != pinnedState { pinnedState = state; BarLog.shared.event(state) }
        if pinnedTimer == nil {
            // the front app's menus can grow while it stays in front (another window, another document)
            let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.syncPinned() }
            t.tolerance = 0.5
            RunLoop.main.add(t, forMode: .common)
            pinnedTimer = t
        }
    }

    private func hidePinned(_ why: String) {
        pinnedTimer?.invalidate(); pinnedTimer = nil
        guard let p = pinned, p.isVisible else { return }
        p.slice.spans = []      // empty it first, so no picture of a piece stays behind in it
        p.slice.display()
        p.orderOut(nil)
        let state = "pinned left half hidden: \(why)"
        if state != pinnedState { pinnedState = state; BarLog.shared.event(state) }
    }

    private func makePinned() -> PinnedHalfWindow {
        let p = PinnedHalfWindow()
        p.onRightClick = { [weak self] in self?.openMenu(on: self?.slices["right"]?.item) }
        pinned = p
        return p
    }
    #endif

    /// The halves were seen side by side right of the notch (so the gap macOS keeps between two items showed between
    /// them): lay the bar out as one item. Undone when the room shrinks, and if macOS then puts the bar away, not
    /// tried again for ten minutes.
    private func updateJoin() {
        if graphView.joinWhole {
            if !splitActive || pinEligible { graphView.joinWhole = false; return }
            if let room = barRoom, room.isFinite, barLength(compact: graphView.compact) + itemPad > room - 4 {
                graphView.joinWhole = false
                BarLog.shared.event("halves apart again: the room beside the notch is down to \(Int(room))")
                refreshStatus()
            }
            return
        }
        guard splitActive, !pinEligible, Date() > joinBlockedUntil,
              let l = slices["left"]?.item, l.isVisible, let lw = l.button?.window,
              let r = slices["right"]?.item, r.isVisible, let rw = r.button?.window,
              let (_, end) = BarFit.notchEdge(for: [rw]),
              lw.frame.minX >= end - 1, abs(lw.frame.maxX - rw.frame.minX) <= 2 else { return }
        graphView.joinWhole = true
        BarLog.shared.event("halves joined: both sat right of the notch (\(Int(lw.frame.minX))..\(Int(rw.frame.maxX)), notch ends \(Int(end)))")
        refreshStatus()
    }

    /// How much room the bar has: from its own right edge (which stays put, since items grow leftwards) to the
    /// notch, less the clearance set in Settings. The distance is kept as it was whenever the item isn't sitting to
    /// the right of the notch (not placed yet, or slid out to the left of the notch because macOS 27's expand button
    /// was clicked), and a new distance is only believed once it has been read twice running: an item can pass
    /// through odd places while macOS is arranging the bar, and one bad reading made the bar too long, which got it
    /// put away. The last good distance is remembered between launches, so a bar that starts out too long still fits.
    private func updateBudget() {
        let item: NSStatusItem? = splitActive ? slices["right"]?.item : statusItem
        if barRoom == nil, let saved = UserDefaults.standard.object(forKey: "barRoom") as? Double, saved > 40,
           NSScreen.screens.contains(where: { $0.auxiliaryTopRightArea != nil }) {
            barRoom = CGFloat(saved)
        }
        // An item's length is what's inside it; macOS draws it itemPad wider. The clearance (and anything learned) is
        // kept between the notch and the item's outer edge, where macOS 27 puts its » button.
        defer { graphView.splitBudget = barRoom.map { $0.isFinite ? max(20, ($0 - CGFloat(Prefs.notchClearance) - learnedMargin - itemPad).rounded(.down)) : $0 } }
        guard let item, item.isVisible, let w = item.button?.window else { return }
        guard let (screen, edge) = BarFit.notchEdge(for: [w]) else {
            if w.screen != nil { barRoom = .infinity }      // no notch on this display: nothing to make way for
            return
        }
        // Readings are only taken while every BoostBar item is placed in the menu bar and none overlap: macOS stacks
        // put-away items on top of one another, and a reading taken then (an edge 8 points short) stuck before.
        let frames = (splitActive ? slices.values.filter { $0.item.isVisible }.map { $0.item } : [item]).compactMap { $0.button?.window?.frame }
        let top = screen.frame.midY
        let placed = frames.allSatisfy { $0.minY > top }
        let overlap = frames.count == 2 && frames[0].insetBy(dx: 1, dy: 0).intersects(frames[1].insetBy(dx: 1, dy: 0))
        guard placed, !overlap else { roomCandidate = nil; return }
        let pad = w.frame.width - item.length
        if pad >= 0, pad <= 40, abs(pad - itemPad) >= 1 {
            BarLog.shared.event("menu bar item padding is \(Int(pad)) (was \(Int(itemPad)))")
            itemPad = pad
        }
        let right = w.frame.maxX
        guard right > edge + 20, right <= screen.frame.maxX + 1 else { roomCandidate = nil; return }
        let room = (right - edge).rounded()
        // a point or two of jitter is ignored so nothing hops
        if let was = barRoom, was.isFinite, abs(was - room) < 3 { roomCandidate = nil; return }
        // Less room is believed quickly (the bar must give way before macOS puts it away); more room only once it has
        // held for 4 seconds, since another app's icon changing width for a moment shouldn't reshuffle the bar.
        let hold: TimeInterval = (barRoom.map { $0.isFinite && room > $0 } ?? false) ? 4 : 0.8
        guard let seen = roomCandidate, abs(seen.room - room) < 1, Date().timeIntervalSince(seen.at) >= hold else {
            if roomCandidate.map({ abs($0.room - room) >= 1 }) ?? true { roomCandidate = (room, Date()) }
            return
        }
        roomCandidate = nil
        BarLog.shared.event("room beside the notch taken as \(Int(room)) (was \(barRoom.map { $0.isFinite ? String(Int($0)) : "inf" } ?? "unknown")): right edge \(Int(right)), notch ends \(Int(edge))")
        barRoom = room
        UserDefaults.standard.set(Double(room), forKey: "barRoom")
    }

    // MARK: - The bar log

    private func describe(_ item: NSStatusItem?) -> String {
        guard let item else { return "none" }
        guard let w = item.button?.window else { return "vis=\(item.isVisible) len=\(Int(item.length)) nowindow" }
        let f = w.frame
        return String(format: "vis=%@ len=%.0f x=%.0f..%.0f y=%.0f onscreen=%@ occl=%@ scr=%@", item.isVisible ? "1" : "0", item.length, f.minX, f.maxX, f.minY,
                      w.isVisible ? "1" : "0", w.occlusionState.contains(.visible) ? "1" : "0", w.screen == nil ? "nil" : "ok")
    }

    /// Everything the fitting goes by, in one line.
    private func logBar(_ why: String) {
        var parts: [String] = []
        parts.append("split=\(Prefs.splitBar ? 1 : 0) fit=\(Prefs.fitBar ? 1 : 0) clearance=\(Int(Prefs.notchClearance))")
        parts.append("pad=\(Int(itemPad)) learned=\(Int(learnedMargin))")
        parts.append("room=\(barRoom.map { $0.isFinite ? String(Int($0)) : "inf" } ?? "nil") pending=\(roomCandidate.map { String(Int($0.room)) } ?? "-") budget=\(graphView.splitBudget.map { $0.isFinite ? String(Int($0)) : "inf" } ?? "nil") compact=\(graphView.compact) barLength=\(Int(barLength(compact: graphView.compact)))")
        let screens = NSScreen.screens.map { s -> String in
            let a = s.auxiliaryTopRightArea, l = s.auxiliaryTopLeftArea
            return String(format: "[%.0f..%.0f notch=%@ menubar=%.0f]", s.frame.minX, s.frame.maxX,
                          a.map { String(format: "%.0f..%.0f", l?.maxX ?? -1, $0.minX) } ?? "none", s.frame.maxY - s.visibleFrame.maxY)
        }.joined()
        parts.append("screens=\(screens)")
        if splitActive {
            parts.append("LEFT{\(describe(slices["left"]?.item))}")
            parts.append("RIGHT{\(describe(slices["right"]?.item))}")
            parts.append("join=\(graphView.joinWhole ? 1 : 0)")
            #if !APPSTORE
            if let p = pinned, p.isVisible { parts.append(String(format: "PIN{x=%.0f..%.0f y=%.0f}", p.frame.minX, p.frame.maxX, p.frame.minY)) }
            else { parts.append("PIN{\(pinEligible ? "off" : Prefs.pinLeftHalf && Prefs.splitBar ? "needs-ax" : "not-used")}") }
            #endif
        } else {
            parts.append("BAR{\(describe(statusItem))}")
        }
        // other apps' menu bar items, left to right (positions only), so the » button and neighbors can be seen coming
        // and going: only when the log is copied (asking the window server for every window is too costly to do often)
        let mine = Int(ProcessInfo.processInfo.processIdentifier)
        if why == "copied", let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            var spans: [(Double, String)] = []
            for info in list {
                guard (info[kCGWindowLayer as String] as? Int) == 25, let b = info[kCGWindowBounds as String] as? [String: Any],
                      let x = (b["X"] as? NSNumber)?.doubleValue, let wd = (b["Width"] as? NSNumber)?.doubleValue,
                      let y = (b["Y"] as? NSNumber)?.doubleValue, y < 60, wd < 700 else { continue }
                let own = (info[kCGWindowOwnerPID as String] as? Int) == mine
                spans.append((x, String(format: "%@%.0f..%.0f", own ? "me:" : "", x, x + wd)))
            }
            parts.append("items=" + spans.sorted { $0.0 < $1.0 }.map { $0.1 }.joined(separator: " "))
        }
        BarLog.shared.note(why, parts.joined(separator: " "))
    }

    /// Puts the bar log on the clipboard, for pasting into a message.
    func copyBarLog() {
        logBar("copied")
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let text = BarLog.shared.report(header: "BoostBar \(v), macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func showSingle(width: CGFloat) {
        #if !APPSTORE
        pinnedSpans = nil
        hidePinned("the bar is in one piece")
        #endif
        if splitActive {
            splitActive = false
            for s in slices.values { s.item.isVisible = false }
            graphView.toScreen = nil
            graphView.screenToStrip = nil
            graphView.onDragMoved = nil
            graphView.onInvalidate = nil
            graphView.appearance = nil
            statusItem.isVisible = true
            if let button = statusItem.button {
                graphView.frame = button.bounds
                graphView.autoresizingMask = [.width, .height]
                button.addSubview(graphView)
            }
        }
        statusItem.length = width
        statusItem.button?.toolTip = nil
    }

    private var barHeight: CGFloat {
        let b = splitActive ? slices.values.first(where: { $0.item.isVisible })?.item.button : statusItem.button
        return b.map(\.bounds.height).flatMap { $0 > 0 ? $0 : nil } ?? NSStatusBar.system.thickness
    }

    /// The button a banner or the menu hangs from: the bar itself, or its rightmost piece when it's split.
    private var anchorButton: NSStatusBarButton? {
        guard splitActive else { return statusItem.button }
        let shown = slices.values.filter { $0.item.isVisible }.compactMap { $0.item.button }
        return shown.max { ($0.window?.frame.minX ?? 0) < ($1.window?.frame.minX ?? 0) } ?? statusItem.button
    }

    /// The split bar's item a click landed on (the menu opens under it).
    private weak var pressedSlice: NSStatusItem?

    /// A split bar's item was pressed and the app's own event monitor didn't see it (macOS 27 can keep the
    /// mouse-down to itself): a left press goes to the same click-or-drag tracking as the one-piece bar (a click on
    /// the eyes opens About, a drag reorders); a right press opens the menu.
    @objc private func sliceDown(_ sender: Any?) {
        guard !menuIsOpen, let button = sender as? NSStatusBarButton,
              let hit = slices.first(where: { $0.value.item.button === button }) else { return }
        let e = NSApp.currentEvent
        if e?.type == .rightMouseDown { openMenu(on: hit.value.item); return }
        let view = hit.value.view
        let local: NSPoint
        if let e, e.window === button.window { local = view.convert(e.locationInWindow, from: nil) }
        else if let w = button.window { local = view.convert(w.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil) }
        else { openMenu(on: hit.value.item); return }
        guard let p = view.masterPoint(local) else { openMenu(on: hit.value.item); return }
        pressedSlice = hit.value.item
        graphView.trackMouse(at: p)
    }

    /// A point on screen, on the strip, through whichever of the split bar's two items is under it.
    private func stripPoint(fromScreen pt: NSPoint) -> NSPoint? {
        for v in liveSliceViews {
            guard let w = v.window else { continue }
            let local = v.convert(w.convertPoint(fromScreen: pt), from: nil)
            guard v.bounds.insetBy(dx: 0, dy: -4).contains(local) else { continue }
            if let p = v.masterPoint(local) { return p }
        }
        return nil
    }

    /// Puts the two halves back side by side (forgetting where they were ⌘-dragged to).
    private func resetSplitPositions() {
        guard !slices.isEmpty else { return }
        for (id, s) in slices {
            NSStatusBar.system.removeStatusItem(s.item)
            UserDefaults.standard.removeObject(forKey: "NSStatusItem Preferred Position BoostBar-\(id)")
        }
        slices = [:]
    }

    // MARK: - Fitting beside the notch

    // The fit check runs when something may have moved the bar: its items' windows moving, resizing or changing
    // visibility, the displays changing, or the bar's own layout changing. Between those it looks again every 2
    // seconds, doubling up to every 16 seconds while nothing is changing.
    private var fitInterval: TimeInterval = 2
    private var fitObservers: [NSObjectProtocol] = []
    private var lastFitState = ""

    private func setFitWatching(_ on: Bool) {
        if !on {
            fitTimer?.invalidate(); fitTimer = nil
            fitObservers.forEach { NotificationCenter.default.removeObserver($0); NSWorkspace.shared.notificationCenter.removeObserver($0) }
            fitObservers = []
            return
        }
        if fitObservers.isEmpty {
            let nc = NotificationCenter.default
            let ours: (Notification) -> Bool = { [weak self] n in
                guard let self, let w = n.object as? NSWindow else { return false }
                return w === self.statusItem.button?.window || self.slices.values.contains { $0.item.button?.window === w }
            }
            for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification, NSWindow.didChangeOcclusionStateNotification] {
                fitObservers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] n in
                    guard ours(n) else { return }
                    self?.scheduleFitCheck(soon: true)
                    #if !APPSTORE
                    self?.syncPinned()      // follow the menu bar as it hides and shows, without waiting
                    #endif
                })
            }
            fitObservers.append(nc.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                self?.scheduleFitCheck(soon: true)
            })
            #if !APPSTORE
            // another app in front brings its own menus: check they don't reach the pinned half (again a moment
            // later, once that app has put its menus up)
            let wnc = NSWorkspace.shared.notificationCenter
            for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification] {
                fitObservers.append(wnc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    self?.syncPinned()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { self?.syncPinned() }
                })
            }
            #endif
        }
        if fitTimer == nil { scheduleFitCheck(soon: true) }
    }

    /// Soon: a second from now (a burst of moves while macOS rearranges the bar ends up as one check), and back to
    /// checking every 2 seconds. Otherwise: after the current interval.
    private func scheduleFitCheck(soon: Bool) {
        if soon { fitInterval = 2 }
        let delay = soon ? 1 : fitInterval
        fitTimer?.invalidate()
        let t = Timer(timeInterval: delay, repeats: false) { [weak self] _ in self?.runFitCheck() }
        t.tolerance = delay * 0.2
        RunLoop.main.add(t, forMode: .common)
        fitTimer = t
    }

    /// Where the bar stands, for telling whether a check found anything new.
    private var fitState: String {
        let frames = ([statusItem] + slices.values.map { $0.item }).filter { $0.isVisible }
            .compactMap { $0.button?.window?.frame }.map { "\(Int($0.minX))..\(Int($0.maxX)),\(Int($0.minY))" }.sorted()
        var pin = ""
        #if !APPSTORE
        if let p = pinned, p.isVisible { pin = "pin \(Int(p.frame.minX))..\(Int(p.frame.maxX)),\(Int(p.frame.minY))|" }
        #endif
        return "\(barRoom ?? -1)|\(graphView.splitBudget ?? -1)|\(graphView.compact)|\(learnedMargin)|\(itemPad)|\(graphView.joinWhole)|" + pin + frames.joined(separator: " ")
    }

    private func runFitCheck() {
        fitTimer = nil
        guard Prefs.fitBar || Prefs.splitBar else { return }
        checkFit()
        updateJoin()
        #if !APPSTORE
        syncPinned()
        #endif
        let state = fitState
        let was = fitInterval
        // still settling (a reading waiting to be confirmed, or the bar seen put away once): keep looking closely
        if state != lastFitState || roomCandidate != nil || hiddenSeen > 0 { fitInterval = 2 } else { fitInterval = min(16, fitInterval * 2) }
        lastFitState = state
        if fitInterval != was, fitInterval == 16 || fitInterval == 2 {
            BarLog.shared.event(fitInterval == 16 ? "layout check: nothing changing, now every 16 s" : "layout check: back to every 2 s")
        }
        scheduleFitCheck(soon: false)
    }

    /// The most the bar may be squeezed. Split, only the look is squeezed (labels, slim bars) and what still doesn't
    /// fit goes to the left-hand item; in one piece, pieces are put away too, down to the last one.
    private var compactLimit: Int {
        StatusGraphView.compactStyleSteps + (Prefs.splitBar ? 0 : max(0, graphView.enabledSegmentCount - 1))
    }

    /// The bar's whole length at a squeeze step, as one menu bar item.
    private func barLength(compact level: Int) -> CGFloat { graphView.width(compact: level, height: barHeight) + BarSliceView.pad }

    /// Picks the squeeze step from the room there is: the least squeezing at which the whole bar fits. Worked out
    /// from widths alone, so it settles in one go and never chases what macOS does with the items.
    private func checkFit() {
        guard !menuIsOpen else { return }
        let before = graphView.splitBudget
        updateBudget()
        logBar("tick")
        if graphView.splitBudget != before { refreshStatus() }      // more or less room: lay the bar out again
        checkHidden()
        guard Prefs.fitBar, let budget = graphView.splitBudget else { return }
        let limit = compactLimit
        let now = min(graphView.compact, limit)
        var level = 0
        while level < limit, barLength(compact: level) > budget { level += 1 }
        // growing back needs a little slack, so a bar right at the edge doesn't flip between two steps
        if level < now { while level < now, barLength(compact: level) + 10 > budget { level += 1 } }
        guard level != graphView.compact else { return }
        BarLog.shared.event("squeeze step \(graphView.compact) -> \(level): budget \(Int(budget)), lengths by step " + (0...limit).map { String(Int(barLength(compact: $0))) }.joined(separator: ","))
        graphView.compact = level
        refreshStatus()
        NotificationCenter.default.post(name: .boostBarStateChanged, object: nil)
    }

    /// macOS put the bar's right-hand item (or the one-piece bar) away behind its » button: it now sits to the left of
    /// the notch even with the menu bar collapsed. The room it measured wasn't enough after all, so keep 8 more points
    /// clear and lay the bar out again (up to 24 extra; seen twice running, at least 4 seconds after the last change).
    private func checkHidden() {
        guard let item = splitActive ? slices["right"]?.item : statusItem, item.isVisible, let w = item.button?.window,
              let screen = w.screen, let right = screen.auxiliaryTopRightArea, let left = screen.auxiliaryTopLeftArea,
              w.frame.minY > screen.frame.midY else { hiddenSeen = 0; return }
        let shift = right.minX >= screen.frame.minX + 1 ? 0 : screen.frame.minX     // local or global coordinates (see BarFit)
        guard w.frame.maxX <= left.maxX + shift + 1 else { hiddenSeen = 0; return }
        hiddenSeen += 1
        if graphView.joinWhole, hiddenSeen >= 2 {
            hiddenSeen = 0
            graphView.joinWhole = false
            joinBlockedUntil = Date().addingTimeInterval(600)
            BarLog.shared.event("joined bar put away by macOS: halves apart again, not joining for 10 minutes")
            refreshStatus()
            return
        }
        guard hiddenSeen >= 2, Date().timeIntervalSince(marginChangedAt) > 4, learnedMargin < 24 else { return }
        hiddenSeen = 0
        marginChangedAt = Date()
        learnedMargin += 8
        UserDefaults.standard.set(Double(learnedMargin), forKey: "barLearnedMargin")
        BarLog.shared.event("whole bar put away by macOS (right item at \(Int(w.frame.minX))..\(Int(w.frame.maxX)), length \(Int(item.length))): keeping \(Int(learnedMargin)) more points clear")
        refreshStatus()
        NotificationCenter.default.post(name: .boostBarStateChanged, object: nil)
    }

    /// The clearance was changed by hand: forget what was learned on top of it.
    func notchClearanceChanged() {
        learnedMargin = 0
        UserDefaults.standard.removeObject(forKey: "barLearnedMargin")
        applySettings()
    }

    /// One line for Settings on how the bar sits against the notch.
    var fitSummary: String {
        guard Prefs.fitBar || Prefs.splitBar else { return "" }
        guard let budget = graphView.splitBudget else { return "Still measuring the room beside the notch." }
        guard budget.isFinite else { return "This display has no notch, so there is nothing to fit around." }
        let step = graphView.compact
        let state = step == 0 ? "" : step == 1 ? " The stacked labels are hidden to fit."
            : step == 2 ? " Labels are hidden and dials are slim bars to fit."
            : " Labels are hidden, dials are slim bars and \(step - 2) piece\(step == 3 ? " is" : "s are") put away to fit."
        let room = barRoom.map { $0.isFinite ? String(format: "%.0f", $0) : "?" } ?? "?"
        let learned = learnedMargin > 0 ? String(format: " (%.0f more learned)", learnedMargin) : ""
        return "Room beside the notch: \(room) points, \(Int(Prefs.notchClearance))\(learned) kept clear. BoostBar is \(Int(barLength(compact: step))) points long." + state
    }

    /// "62°" over the fan, the GPU or "CPU", for the temperature readout.
    private func setThermalText() {
        func deg(_ c: Double) -> String { String(format: "%.0f°", Prefs.fahrenheit ? c * 9 / 5 + 32 : c) }
        graphView.thermalTop = thermal.cpu.map(deg) ?? "--°"
        switch Prefs.thermalSecond {
        case 0 where thermal.hasFans:
            let rpm = thermal.fanRPM ?? 0
            graphView.thermalBottom = rpm < 50 ? "FAN OFF" : rpm < 1000 ? String(format: "%.0f rpm", rpm) : String(format: "%.1fk rpm", rpm / 1000)
        case 1 where thermal.gpu != nil: graphView.thermalBottom = "GPU " + deg(thermal.gpu!)
        default: graphView.thermalBottom = "CPU"
        }
        graphView.thermalHeat = thermal.cpu.map { min(1, max(0, ($0 - 70) / 30)) } ?? 0
        graphView.thermalSpark = Prefs.thermalSpark ? thermal.cpuHistory.suffix(30).map { min(1, max(0, ($0 - 30) / 75)) } : []
    }

    /// The extra boost gauge's reading, 0…1.
    private func boostReading() -> Double { reading(Prefs.boostMetric) }

    /// Any of the meters as 0...1 (the boost gauge reads one of them; the holiday lights can follow any).
    func reading(_ metric: BoostMetric) -> Double {
        switch metric {
        case .memory: return memory.usedFraction
        case .network: return min(1, max(0, log10(max(net.currentUp + net.currentDown, 1000) / 1000) / 6))
        case .download: return min(1, max(0, log10(max(net.currentDown, 1000) / 1000) / 6))
        case .battery: return min(1, abs(battery?.watts ?? 0) / 100)
        case .temperature: return thermal.cpu.map { min(1, max(0, ($0 - 30) / 75)) } ?? 0
        case .fan: return thermal.fanFraction ?? 0
        case .cpu: return cpu.total
        case .gpu: return gpu.utilization
        case .show:
            let busy = max(cpu.total, gpu.utilization, min(1, log10(max(net.currentUp + net.currentDown, 1000) / 1000) / 6),
                           disk.lit.isEmpty ? 0 : 0.55)
            return min(1, 0.12 + 0.85 * busy)
        }
    }

    // MARK: - Hover panel

    private func hoverChanged(_ t: StatusGraphView.Target?) {
        if t != nil, t == hoverTarget, !menuIsOpen, !HoverPanel.shared.isVisible, !(hoverTimer?.isValid ?? false) {
            // still on the same piece but its panel isn't up (it didn't open, or something closed it): try again
            hoverTimer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: false) { [weak self] _ in self?.showHover(t!) }
            return
        }
        guard t != hoverTarget else { return }
        hoverTarget = t
        hoverTimer?.invalidate()
        guard let t else {
            hoverTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: false) { [weak self] _ in self?.hideHover() }
            return
        }
        if HoverPanel.shared.isVisible {
            showHover(t)
        } else {
            hoverTimer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: false) { [weak self] _ in self?.showHover(t) }
        }
    }

    private func showHover(_ t: StatusGraphView.Target) {
        MainWatch.shared.doing("hover")
        defer { MainWatch.shared.done() }
        if t == .weather { weather.hoverBegan() } else { weather.hoverEnded() }
        guard !menuIsOpen, hoverTarget == t, let c = hoverContent(for: t), let anchor = graphView.screenRect(for: t) else { return }
        HoverPanel.shared.show(c, below: anchor)
        #if !APPSTORE
        if t == .clipbridge { ClipBridgeHost.shared.nudge("the paperclip was opened") }
        if t == .clipbridge && !ClipBridgeHost.shared.hoverOpen {
            ClipBridgeHost.shared.noteHover("opened by " + (clipHoverAuto ? "the transfer pop-up" : "the pointer"))
        }
        ClipBridgeHost.shared.hoverOpen = t == .clipbridge      // its radar sweeps while it is open
        #endif
    }

    /// `why` goes in ClipBridge's log when the paperclip's hover is the one closing.
    private func hideHover(_ why: String = "the pointer left") {
        #if !APPSTORE
        if ClipBridgeHost.shared.hoverOpen { ClipBridgeHost.shared.noteHover("closed: " + why) }
        ClipBridgeHost.shared.hoverOpen = false
        #endif
        hoverTimer?.invalidate()
        hoverTarget = nil
        peek.resetCPU()
        weather.hoverEnded()
        HoverPanel.shared.hide()
    }

    /// How far back the hover graphs reach, and the label under them.
    private var spanSeconds: Int { Prefs.hoverMinutes * 60 }
    private var spanLabel: String { Prefs.hoverMinutes == 60 ? "last hour" : "last \(Prefs.hoverMinutes) min" }

    /// The last `seconds` of a once-a-second history, thinned to at most 360 points for the chart (each point the
    /// highest in its stretch, so no peak is lost).
    private func span(_ v: [Double], seconds: Int? = nil) -> [Double] {
        let s = Array(v.suffix(seconds ?? spanSeconds))
        let most = 360
        guard s.count > most else { return s }
        let k = Int((Double(s.count) / Double(most)).rounded(.up))
        return stride(from: 0, to: s.count, by: k).map { s[$0..<min($0 + k, s.count)].max() ?? 0 }
    }

    private static func pct(_ x: Double) -> String { String(format: "%.0f%%", x * 100) }
    private static func bytes(_ x: Double) -> String { DiskMonitor.formatBytes(Int64(x)) }
    private static func deg(_ c: Double) -> String { AlertCenter.temperatureText(c) }

    /// "Top apps: Safari 1.8 GB · Xcode 1.2 GB · Mail 420 MB" — wrapped to two lines when long.
    private func appLines(_ title: String, _ list: [ProcessPeek.Entry], _ format: (Double) -> String) -> [String] {
        guard !list.isEmpty else { return [] }
        let items = list.map { "\($0.name.count > 22 ? String($0.name.prefix(21)) + "…" : $0.name) \(format($0.value))" }
        let first = items.prefix(3).joined(separator: "  ·  "), rest = items.dropFirst(3).joined(separator: "  ·  ")
        return ["\(title): \(first)"] + (rest.isEmpty ? [] : ["      \(rest)"])
    }

    /// The network panel's extra lines: this Mac's address and VPN, the latency, and the apps moving the most data.
    private func networkExtras(_ rate: (Double) -> String) -> [String] {
        var lines: [String] = []
        if Prefs.netDetails { lines.append(NetAddresses.line); lines.append(LatencyProbe.shared.line) }
        #if !APPSTORE
        if Prefs.topApps { lines += NetTop.shared.lines(rate) }
        #endif
        return lines
    }

    private func hoverContent(for t: StatusGraphView.Target) -> HoverContent? {
        let bits = Prefs.useBits
        let rate: (Double) -> String = { NetworkMonitor.format($0, bits: bits) }
        let pct = Self.pct, bytes = Self.bytes
        switch t {
        case .network(let id):
            if let id, let l = net.link(id) {
                let sent = l.longUp.values.suffix(spanSeconds).reduce(0, +), received = l.longDown.values.suffix(spanSeconds).reduce(0, +)
                var lines = [
                    "Upload \(rate(l.currentUp))  ·  Download \(rate(l.currentDown))",
                    "\(spanLabel.prefix(1).uppercased() + spanLabel.dropFirst()): \(bytes(sent)) sent · \(bytes(received)) received",
                    "All connections: ▲ \(rate(net.currentUp))  ▼ \(rate(net.currentDown))",
                ]
                if l.kind == .wifi, let w = WiFiInfo.shared.line(for: l.id) { lines.insert(w, at: 0) }
                lines += networkExtras(rate)
                return HoverContent(
                    title: "\(l.short): \(l.name) (\(l.id))",
                    lines: lines,
                    top: .init(label: "Upload", values: span(l.longUp.values), color: Prefs.upColor, format: rate),
                    bottom: .init(label: "Download", values: span(l.longDown.values), color: Prefs.downColor, format: rate),
                    timespan: spanLabel)
            }
            let sent = net.longUp.values.suffix(spanSeconds).reduce(0, +), received = net.longDown.values.suffix(spanSeconds).reduce(0, +)
            var lines = [
                "Upload \(rate(net.currentUp))  ·  Download \(rate(net.currentDown))",
                "\(spanLabel.prefix(1).uppercased() + spanLabel.dropFirst()): \(bytes(sent)) sent · \(bytes(received)) received",
            ]
            let active = net.activeLinks
            if let wifi = active.first(where: { $0.kind == .wifi }), let w = WiFiInfo.shared.line(for: wifi.id) {
                lines.insert(active.count > 1 ? w.replacingOccurrences(of: "Network: ", with: "Wi‑Fi network: ") : w, at: 0)
            }
            if active.count > 1 {
                for l in active { lines.append("\(l.short): ▲ \(rate(l.currentUp))  ▼ \(rate(l.currentDown))") }
            }
            lines += networkExtras(rate)
            if lidSleepDisabled { lines.append("Sleep disabled (incl. lid closed)") }
            else if sleep.isPreventing { lines.append("Keeping Mac awake") }
            return HoverContent(
                title: "Network",
                lines: lines,
                top: .init(label: "Upload", values: span(net.longUp.values), color: Prefs.upColor, format: rate),
                bottom: .init(label: "Download", values: span(net.longDown.values), color: Prefs.downColor, format: rate),
                timespan: spanLabel)

        case .battery:
            guard let b = battery ?? BatteryMonitor.read() else { return nil }
            let watts: (Double) -> String = { BatteryMonitor.formatWatts($0) }
            let secs = Prefs.hoverMinutes == 5 ? 600 : spanSeconds
            let vals = span(batteryHistory.values, seconds: secs)
            var lines = BatteryMonitor.describe(b).split(separator: "\n").map(String.init)
            var health: [String] = []
            if let c = b.cycleCount { health.append("Cycle count: \(c)") }
            if let h = b.healthPercent { health.append("Health: \(h)% of original capacity") }
            if !health.isEmpty { lines.append(health.joined(separator: "  ·  ")) }
            #if !APPSTORE
            if Prefs.bluetoothBatteries { lines += BluetoothBatteries.shared.lines }
            #endif
            return HoverContent(
                title: "Battery" + (b.percent.map { ": \($0)%" } ?? ""),
                lines: lines,
                top: .init(label: "Charging", values: vals.map { max($0, 0) }, color: StatusGraphView.chargeColor, format: watts),
                bottom: .init(label: "Discharging", values: vals.map { max(-$0, 0) }, color: StatusGraphView.dischargeColor, format: watts),
                timespan: secs == 600 ? "last 10 min" : spanLabel)

        case .cpu:
            var lines = ["User \(pct(cpu.user))  ·  System \(pct(cpu.system))  ·  \(cpu.cores.count) cores"]
            if !cpu.cores.isEmpty {
                let busiest = cpu.cores.enumerated().max { $0.element < $1.element }!
                lines.append("Busiest core: #\(busiest.offset + 1) at \(pct(busiest.element))")
            }
            if Prefs.topApps {
                // 100% = one core flat out, as in Activity Monitor
                if let top = peek.topCPU() { lines += appLines("Top apps", top, { String(format: "%.0f%%", $0 * 100) }) }
                else { lines.append("Top apps: measuring…") }
            }
            if let c = thermal.cpu, thermal.available { lines.append("Temperature: \(Self.deg(c))") }
            return HoverContent(
                title: "CPU: \(pct(cpu.total))",
                lines: lines,
                top: .init(label: "User", values: span(cpu.userHistory.values), color: .systemGreen, format: pct),
                bottom: .init(label: "System", values: span(cpu.systemHistory.values), color: .systemOrange, format: pct),
                timespan: spanLabel)

        case .gpu:
            guard gpu.available else { return nil }
            var lines = [gpu.name]
            if gpu.memoryTotal > 0 {
                lines.append("Memory in use: \(bytes(Double(gpu.memoryUsed))) of \(bytes(Double(gpu.memoryTotal)))"
                             + (gpu.unifiedMemory ? " shared with the Mac" : " VRAM"))
            }
            lines.append("Peak in the \(spanLabel): \(pct(gpu.history.values.suffix(spanSeconds).max() ?? 0))")
            if Prefs.topApps { lines += GPUTop.shared.lines(appLines) }
            if let g = thermal.gpu, thermal.available { lines.append("Temperature: \(Self.deg(g))") }
            return HoverContent(
                title: "GPU: \(pct(gpu.utilization))",
                lines: lines,
                top: .init(label: "Load", values: span(gpu.history.values), color: StatusGraphView.gpuColor, format: pct),
                bottom: .init(label: "Memory", values: span(gpu.memoryHistory.values), color: StatusGraphView.gpuMemoryColor, format: bytes),
                timespan: spanLabel)

        case .memory:
            let m = memory
            var lines = [
                "Pressure: \(m.pressure.name)  ·  \(m.availableLevel)% available to apps",
                "App \(bytes(Double(m.app)))  ·  Wired \(bytes(Double(m.wired)))  ·  Compressed \(bytes(Double(m.compressed)))",
                "Cached files \(bytes(Double(m.cached)))  ·  Free \(bytes(Double(m.free)))",
                m.swapTotal > 0 ? "Swap: \(bytes(Double(m.swapUsed))) used of \(bytes(Double(m.swapTotal)))" : "Swap: none in use",
            ]
            if Prefs.topApps { lines += appLines("Top apps", peek.topMemory(), bytes) }
            return HoverContent(
                title: "Memory: \(bytes(Double(m.used))) of \(bytes(Double(m.total))) used",
                lines: lines,
                top: .init(label: "Used", values: span(m.history.values), color: graphView.pressureColor(m.pressure.rawValue, onLight: false), format: bytes),
                bottom: .init(label: "Swap", values: span(m.swapHistory.values), color: StatusGraphView.swapColor, format: bytes),
                timespan: spanLabel)

        case .thermal:
            guard thermal.available else { return nil }
            var lines: [String] = []
            if let c = thermal.cpu { lines.append("CPU: \(Self.deg(c))" + (thermal.gpu.map { "  ·  GPU: \(Self.deg($0))" } ?? "")) }
            if let h = thermal.hottest, h.name != "CPU" { lines.append("Hottest sensor: \(h.name) at \(Self.deg(h.value))") }
            if thermal.fans.isEmpty { lines.append("No fans (or they aren't shared)") }
            for f in thermal.fans {
                lines.append("Fan \(f.index + 1): " + (f.rpm < 50 ? "off" : String(format: "%.0f rpm", f.rpm))
                             + (f.max > 0 ? String(format: " (%.0f to %.0f)", f.min, f.max) : ""))
            }
            lines.append("macOS thermal state: \(ThermalMonitor.thermalStateName)")
            let hasGPU = thermal.gpu != nil
            let fanFormat: (Double) -> String = { String(format: "%.0f rpm", $0) }
            return HoverContent(
                title: "Temperature" + (thermal.cpu.map { ": \(Self.deg($0))" } ?? ""),
                lines: lines,
                top: .init(label: "CPU", values: span(thermal.cpuHistory.values), color: .systemOrange, format: Self.deg),
                bottom: hasGPU || thermal.fans.isEmpty
                    ? HoverContent.Series(label: "GPU", values: span(thermal.gpuHistory.values), color: StatusGraphView.gpuColor, format: Self.deg)
                    : HoverContent.Series(label: "Fan", values: span(thermal.fanHistory.values), color: .systemTeal, format: fanFormat),
                timespan: spanLabel)

        case .boost:
            switch Prefs.boostMetric {
            case .memory: return hoverContent(for: .memory)
            case .network, .download: return hoverContent(for: .network(nil))
            case .battery: return hoverContent(for: .battery)
            case .temperature, .fan: return hoverContent(for: .thermal)
            case .gpu: return hoverContent(for: .gpu)
            case .cpu, .show: return hoverContent(for: .cpu)
            }

        case .weather:
            return weather.hoverContent()

        case .clipbridge:
            #if APPSTORE
            return nil
            #else
            return ClipBridgeHost.shared.hoverContent()
            #endif

        case .lightSwitch, .snowSwitch:
            let s = Self.switchHover(snow: t == .snowSwitch, level: LightsController.shared.snowLevel)
            var c = HoverContent(title: s.title, lines: s.lines,
                                 top: .init(label: "", values: [], color: .clear, format: { _ in "" }),
                                 bottom: .init(label: "", values: [], color: .clear, format: { _ in "" }), timespan: "")
            c.showsChart = false
            return c

        case .alerts:
            guard !alerts.isEmpty else { return nil }
            var c = HoverContent(title: alerts.active.count == 1 ? "Alert" : "\(alerts.active.count) alerts",
                                 lines: alerts.active.map { "⚠︎ \($0.message)" } + ["Change these in Settings ▸ Alerts."],
                                 top: .init(label: "", values: [], color: .clear, format: { _ in "" }),
                                 bottom: .init(label: "", values: [], color: .clear, format: { _ in "" }), timespan: "")
            c.showsChart = false
            return c

        case .disk(let key):
            guard let d = disk.drives.first(where: { $0.key == key }) else { return nil }
            let r = disk.readHistory[key] ?? History(capacity: 60)
            let w = disk.writeHistory[key] ?? History(capacity: 60)
            let diskRate: (Double) -> String = { NetworkMonitor.format($0, bits: false) }
            var lines = ["\(d.bsd)  ·  \(d.kind)  ·  \(DiskMonitor.formatBytes(d.size))"]
            let vols = disk.volumes(on: d)
            if vols.isEmpty {
                lines.append("No mounted volumes")
            } else {
                for v in vols.prefix(4) {
                    lines.append("\(v.name) (\(v.mountPoint)), \(DiskMonitor.formatBytes(v.available)) free of \(DiskMonitor.formatBytes(v.total))")
                }
            }
            lines.append("Last second: read \(diskRate(r.last)) · write \(diskRate(w.last))")
            return HoverContent(
                title: d.name,
                lines: lines,
                top: .init(label: "Read", values: r.values, color: diskSettings.color(d), format: diskRate),
                bottom: .init(label: "Write", values: w.values, color: .systemPink, format: diskRate),
                timespan: "last 60 s")
        }
    }

    // MARK: - Menu (readouts, keep-awake, and the way into Settings)

    /// Readouts in the menu, only for what the menu bar isn't already showing: a gauge that's on screen doesn't
    /// need repeating here, and one that's hidden still gets a line.
    private func addReadouts(to menu: NSMenu) {
        func info(_ title: String) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            i.isEnabled = false
            menu.addItem(i)
            return i
        }
        if !isSegmentShown(.network) {
            let bits = Prefs.useBits
            _ = info("▲ \(NetworkMonitor.format(net.currentUp, bits: bits, unit: Prefs.netUnit))    ▼ \(NetworkMonitor.format(net.currentDown, bits: bits, unit: Prefs.netUnit))")
        }
        if !isSegmentShown(.battery), let b = battery {
            for line in BatteryMonitor.describe(b).split(separator: "\n") { _ = info(String(line)) }
        }
        if !isSegmentShown(.cpu) {
            // the meter isn't running, so take a fresh half-second reading now (the menu keeps it updated while open)
            cpu.sample()
            let line = info("CPU: measuring…")
            let pct: (Double) -> String = { String(format: "%.0f%%", $0 * 100) }
            let t = Timer(timeInterval: 0.5, repeats: true) { [weak self, weak line] t in
                guard let self, let line, self.menuIsOpen else { t.invalidate(); return }
                self.cpu.sample()
                line.title = "CPU: \(pct(self.cpu.total))  ·  User \(pct(self.cpu.user))  ·  System \(pct(self.cpu.system))"
            }
            RunLoop.main.add(t, forMode: .common)
        }
        if !isSegmentShown(.gpu) {
            gpu.sample()
            if gpu.available {
                var t = "GPU: \(String(format: "%.0f%%", gpu.utilization * 100))"
                if gpu.memoryUsed > 0 { t += "  ·  \(DiskMonitor.formatBytes(gpu.memoryUsed)) memory" }
                _ = info(t)
            }
        }
        if !isSegmentShown(.memory) {
            _ = info("Memory: \(Self.bytes(Double(memory.used))) of \(Self.bytes(Double(memory.total))) used  ·  pressure \(memory.pressure.name.lowercased())")
        }
        if !isSegmentShown(.thermal), thermal.available, Prefs.showThermal || needsThermal {
            var t = thermal.cpu.map { "CPU \(Self.deg($0))" } ?? "Temperature"
            if let rpm = thermal.fanRPM { t += rpm < 50 ? "  ·  fan off" : String(format: "  ·  fan %.0f rpm", rpm) }
            _ = info(t)
        }
        if !isSegmentShown(.disks),
           let v = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeNameKey, .volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey]),
           let free = v.volumeAvailableCapacityForImportantUsage, let total = v.volumeTotalCapacity {
            _ = info("\(v.volumeName ?? "Startup disk"), \(DiskMonitor.formatBytes(free)) free of \(DiskMonitor.formatBytes(Int64(total)))")
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        menuIsOpen = true
        hideHover("the menu opened")
    }

    func menuDidClose(_ menu: NSMenu) {
        menuIsOpen = false
        menuClosedAt = Date()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let host = self.menuHost ?? self.statusItem
            host?.menu = nil
            host?.button?.action = host === self.statusItem ? #selector(AppDelegate.statusButtonDown(_:)) : #selector(AppDelegate.sliceDown(_:))
            self.menuHost = nil
        }
    }

    /// Opens the menu under the bar, or under one piece of it when it's split.
    private func openMenu(on item: NSStatusItem? = nil) {
        hideHover("the menu opened")
        let shown = slices.values.filter { $0.item.isVisible }.map { $0.item }
        guard let host = item ?? (splitActive ? shown.max { ($0.button?.window?.frame.minX ?? 0) < ($1.button?.window?.frame.minX ?? 0) } : statusItem) else { return }
        menuHost = host
        host.button?.action = nil   // the menu handles this click, not our own tracking
        host.menu = statusMenu
        host.button?.performClick(nil)
    }

    func resetOrder() {
        Prefs.leftPieces = []
        graphView.leftSet = []
        resetSplitPositions()
        setOrder(StatusGraphView.defaultOrder)
    }

    func setOrder(_ order: [StatusGraphView.Segment]) {
        Prefs.segmentOrder = order
        lastLayoutKey = ""
        refreshStatus()
        NotificationCenter.default.post(name: .boostBarStateChanged, object: nil)
    }

    /// "Connected now: LAN (en7), Wi‑Fi (en0)" for Settings ▸ Network & Disks.
    func networkSummary() -> String {
        let l = net.activeLinks
        if l.isEmpty { return "No active connections right now." }
        let list = l.map { "\($0.short) (\($0.id))" }.joined(separator: ", ")
        return l.count > 1 ? "Connected now: \(list). Separate graphs show when two or more are connected."
                           : "Connected now: \(list). A second connection gets its own graph."
    }

    func isSegmentShown(_ s: StatusGraphView.Segment) -> Bool {
        switch s {
        case .eyes: return Prefs.showEyes
        case .network: return Prefs.showNetwork
        case .battery: return Prefs.showBattery && BatteryMonitor.hasBattery
        case .disks: return diskSettings.showDisks
        case .cpu: return Prefs.showCPU
        case .gpu: return Prefs.showGPU && gpu.available
        case .memory: return Prefs.showMemory
        case .thermal: return Prefs.showThermal && thermal.available
        case .boost: return Prefs.showBoost
        case .weather: return Prefs.showWeather
        case .lights: return LightPrefs.enabled || LightPrefs.snowOwnSwitch
        case .clipbridge:
            #if APPSTORE
            return false
            #else
            return ClipBridgeHost.shared.showsPiece
            #endif
        }
    }

    /// ClipBridge's paperclip piece: shown, its state, the green of a copy ready to paste, and a transfer's bar.
    private func syncClip() {
        #if !APPSTORE
        let cb = ClipBridgeHost.shared
        graphView.showClip = cb.showsPiece
        graphView.clipState = cb.pieceState
        graphView.clipGlow = cb.pieceGlow
        graphView.clipLink = cb.pieceLink
        graphView.clipBar = cb.pieceBar
        graphView.clipMissed = cb.pieceMissed
        graphView.clipFill = cb.pieceFill
        #endif
    }

    /// Whether this Mac shares any temperature or fan reading (Settings ▸ System).
    var thermalAvailable: Bool { thermal.available }
    var thermalSummary: String {
        guard thermal.available else {
            #if APPSTORE
            return "The App Store edition can't read temperatures or fans (the sensors are outside its sandbox). " + Edition.fullVersionHasThem
            #else
            return "This Mac doesn't share its temperatures or fan speeds (a virtual machine, or a model BoostBar doesn't know yet)."
            #endif
        }
        var parts: [String] = []
        if let c = thermal.cpu { parts.append("CPU \(AlertCenter.temperatureText(c))") }
        if let g = thermal.gpu { parts.append("GPU \(AlertCenter.temperatureText(g))") }
        parts.append(thermal.fans.isEmpty ? "no fans" : thermal.fans.count == 1 ? "1 fan" : "\(thermal.fans.count) fans")
        return "Reading now: " + parts.joined(separator: " · ") + "."
    }

    /// Settings ▸ Alerts ▸ Notify: ask macOS first; if it says no, the switch goes back off.
    func setAlertNotify(_ on: Bool, done: @escaping () -> Void) {
        guard on else { Prefs.alertNotify = false; done(); return }
        alerts.requestPermission { ok in
            Prefs.alertNotify = ok
            if !ok {
                Updater.alert("Notifications are off for BoostBar",
                              "Turn them on in System Settings ▸ Notifications ▸ BoostBar, then try again.")
            }
            done()
        }
    }

    /// Settings ▸ Menu Bar ▸ Hover Graphs ▸ Export: the last hour, one row a second, as a CSV file.
    func exportHistory() {
        let panel = NSSavePanel()
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HHmm"
        panel.nameFieldStringValue = "BoostBar history \(f.string(from: Date())).csv"
        panel.allowedContentTypes = [.commaSeparatedText]
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let n = 3600
        func col(_ v: [Double]) -> [Double] { let s = Array(v.suffix(n)); return Array(repeating: .nan, count: n - s.count) + s }
        let cols: [(String, [Double], (Double) -> String)] = [
            ("cpu_percent", col(cpu.history.values), { String(format: "%.1f", $0 * 100) }),
            ("cpu_user_percent", col(cpu.userHistory.values), { String(format: "%.1f", $0 * 100) }),
            ("cpu_system_percent", col(cpu.systemHistory.values), { String(format: "%.1f", $0 * 100) }),
            ("gpu_percent", col(gpu.history.values), { String(format: "%.1f", $0 * 100) }),
            ("memory_used_bytes", col(memory.history.values), { String(format: "%.0f", $0) }),
            ("swap_used_bytes", col(memory.swapHistory.values), { String(format: "%.0f", $0) }),
            ("net_up_bytes_per_s", col(net.longUp.values), { String(format: "%.0f", $0) }),
            ("net_down_bytes_per_s", col(net.longDown.values), { String(format: "%.0f", $0) }),
            ("battery_watts", col(batteryHistory.values), { String(format: "%.2f", $0) }),
            ("cpu_temp_c", col(thermal.cpuHistory.values), { $0 > 0 ? String(format: "%.1f", $0) : "" }),
            ("gpu_temp_c", col(thermal.gpuHistory.values), { $0 > 0 ? String(format: "%.1f", $0) : "" }),
            ("fan_rpm", col(thermal.fanHistory.values), { String(format: "%.0f", $0) }),
        ]
        let iso = ISO8601DateFormatter()
        let end = Date()
        var out = "time," + cols.map { $0.0 }.joined(separator: ",") + "\n"
        for i in 0..<n {
            let row = cols.map { c -> String in let v = c.1[i]; return v.isNaN ? "" : c.2(v) }
            if row.allSatisfy(\.isEmpty) { continue }       // before BoostBar started
            out += iso.string(from: end.addingTimeInterval(Double(i - n + 1))) + "," + row.joined(separator: ",") + "\n"
        }
        do { try out.write(to: url, atomically: true, encoding: .utf8) }
        catch { Updater.alert("Couldn't save the history", error.localizedDescription) }
    }

    /// Fallback path: if the local event monitor didn't see the mouse-down (it can miss status-bar
    /// clicks on some macOS versions), the button fires this on mouse-down instead.
    @objc private func statusButtonDown(_ sender: Any?) {
        guard !menuIsOpen, let e = NSApp.currentEvent else { return }
        if e.type == .rightMouseDown { openMenu(); return }
        if e.type == .leftMouseDown { graphView.trackMouse(from: e) }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        #if !APPSTORE
        lidSleepDisabled = LidSleep.isDisabled
        syncLid()
        #endif
        refreshStatus()
        menu.removeAllItems()

        menu.addItem(item("About BoostBar \(Updater.currentVersion)…", #selector(showAbout), on: false))
        for a in alerts.active {
            let i = NSMenuItem(title: a.message, action: #selector(openAlertSettings), keyEquivalent: "")
            i.target = self
            i.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Alert")?
                .withSymbolConfiguration(.init(paletteColors: [.systemRed]))
            menu.addItem(i)
        }
        #if !APPSTORE
        // December 2026: a copy made more than 2 minutes ago on another machine is fetched from here
        if let title = ClipBridgeHost.shared.olderMenuTitle {
            let i = NSMenuItem(title: title, action: #selector(ClipBridgeHost.getOlder), keyEquivalent: "")
            i.target = ClipBridgeHost.shared
            menu.addItem(i)
        }
        #endif
        addReadouts(to: menu)

        // Keep awake stays one click away
        menu.addItem(.separator())
        menu.addItem(sectionHeader("Keep Awake"))
        var awakeTitle = "Keep Mac Awake"
        if let until = sleep.until {
            awakeTitle += " (until \(DateFormatter.localizedString(from: until, dateStyle: .none, timeStyle: .short)))"
        }
        menu.addItem(item(awakeTitle, #selector(toggleKeepAwake), on: sleep.isPreventing, key: "k"))
        let forItem = NSMenuItem(title: "Keep Awake For", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        for d in Self.awakeDurations.dropFirst() {
            let i = item(d.label, #selector(keepAwakeFor(_:)), on: false)
            i.representedObject = d.minutes
            sub.addItem(i)
        }
        forItem.submenu = sub
        var options = [forItem, item("Keep Display On Too", #selector(toggleDisplayAwakeMenu), on: sleep.keepDisplayAwake)]
#if !APPSTORE
        options.append(item("Stay Awake With Lid Closed", #selector(toggleLidSleep), on: lidSleepDisabled, key: "l"))
#endif
        for i in options {                         // these go with Keep Mac Awake: greyed out while it's off
            i.indentationLevel = 1
            i.isEnabled = sleep.isPreventing
            menu.addItem(i)
        }

        if LightPrefs.enabled || LightPrefs.snowOwnSwitch {
            menu.addItem(.separator())
            if LightPrefs.enabled { menu.addItem(item("Holiday Lights", #selector(toggleLightsMenu), on: LightPrefs.on)) }
            if LightPrefs.snowOwnSwitch { menu.addItem(item("Snow", #selector(toggleSnowMenu), on: LightPrefs.snowOn)) }
        }

        menu.addItem(.separator())
        menu.addItem(item("Settings…", #selector(openSettings), on: false, key: ","))
#if APPSTORE
        menu.addItem(item("What's Different in This Edition…", #selector(showEditionNotice), on: false))
#else
        menu.addItem(item("Check for Updates…", #selector(checkForUpdates), on: false, key: "u"))
#endif
        menu.addItem(item("Buy Mac an Energy Drink ⚡…", #selector(showAbout), on: false))
        menu.addItem(.separator())
        menu.addItem(item("Quit BoostBar", #selector(quit), on: false, key: "q"))
    }

    private func item(_ title: String, _ action: Selector, on: Bool, key: String = "", indent: Int = 0) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.target = self
        i.state = on ? .on : .off
        i.indentationLevel = indent
        return i
    }

    private func sectionHeader(_ title: String) -> NSMenuItem {
        let i = NSMenuItem(title: title.uppercased(), action: nil, keyEquivalent: "")
        i.attributedTitle = NSAttributedString(string: title.uppercased(), attributes: [
            .font: NSFont.systemFont(ofSize: 10, weight: .semibold),
            .foregroundColor: NSColor.secondaryLabelColor,
        ])
        i.isEnabled = false
        return i
    }

    // MARK: - Actions (menu + Settings)

    @objc func openSettings() { settingsWindow.show() }
    @objc private func openAlertSettings() { settingsWindow.show(tab: "Alerts") }

    @objc func toggleKeepAwake() {
        if sleep.isPreventing { endKeepAwake() } else { sleep.prevent(for: nil) }
    }

    @objc private func keepAwakeFor(_ sender: NSMenuItem) {
        keepAwake(minutes: sender.representedObject as? Int)
    }

    @objc private func toggleDisplayAwakeMenu() {
        setKeepDisplayAwake(!sleep.keepDisplayAwake)
        NotificationCenter.default.post(name: .boostBarStateChanged, object: nil)
    }

#if !APPSTORE
    @objc func toggleLidSleep() {
        let disable = !LidSleep.isDisabled
        if disable && !Prefs.bool(Prefs.K.lidWarningShown) {
            NSApp.activate(ignoringOtherApps: true)
            let a = NSAlert()
            a.messageText = "Stay awake with the lid closed?"
            a.informativeText = """
            This runs “pmset -a disablesleep 1”: your Mac won’t sleep at all — including when the lid \
            is closed — until you turn it off here. It stays in effect after quitting or restarting.

            Don’t put a running Mac in a bag with this on; it can overheat and drain the battery.

            macOS will ask for your admin password (turn on “Toggle lid mode without a password” in Settings ▸ \(SettingsWindow.sleepTab) to skip that).
            """
            a.addButton(withTitle: "Disable Sleep")
            a.addButton(withTitle: "Cancel")
            guard a.runModal() == .alertFirstButtonReturn else {
                NotificationCenter.default.post(name: .boostBarStateChanged, object: nil)
                return
            }
            Prefs.set(true, Prefs.K.lidWarningShown)
        }
        LidSleep.set(disabled: disable)
        lidSleepDisabled = LidSleep.isDisabled
        refreshStatus()
        NotificationCenter.default.post(name: .boostBarStateChanged, object: nil)
    }

    func toggleLidHelper() {
        let ok = LidSleep.helperInstalled ? LidSleep.removeHelper() : LidSleep.installHelper()
        if !ok {
            Updater.alert("Couldn't change the password-free rule", "The admin request was cancelled or failed.")
        }
        NotificationCenter.default.post(name: .boostBarStateChanged, object: nil)
    }

    func setReverseScroll(_ on: Bool) {
        Prefs.reverseScroll = on
        on ? scroll.start() : scroll.stop()
    }

    func setReverseTrackpad(_ on: Bool) {
        Prefs.reverseTrackpad = on
        scroll.reverseTrackpad = on
    }

    func setReverseHorizontal(_ on: Bool) {
        Prefs.reverseHorizontal = on
        scroll.reverseHorizontal = on
    }

    @objc func checkForUpdates() { updater.check(userInitiated: true) }

    func openGitHub() { NSWorkspace.shared.open(Updater.repoPage) }
#endif

    func toggleLaunchAtLogin() {
        do {
            try LoginItem.set(!LoginItem.isEnabled)
            if LoginItem.needsApproval { SMAppService.openSystemSettingsLoginItems() }
        } catch {
            Updater.alert("Couldn't change Launch at Login",
                          "\(error.localizedDescription)\n\nTip: move BoostBar.app into /Applications first.")
        }
        NotificationCenter.default.post(name: .boostBarStateChanged, object: nil)
    }

    /// About, from the menu or Settings: the About window, and (online) MacsBoost's About page on biz-cord.com in the
    /// browser, where the Shop at Amazon links live. The window shown by itself a few days after install doesn't open it.
    #if APPSTORE
    /// The menu and Settings ▸ General: what this edition leaves out, with the reasons.
    @objc func showEditionNotice() { EditionNotice.shared.show(reasons: true) }
    #endif

    @objc func showAbout() {
        SupportWindow.shared.show()
        #if !APPSTORE
        if Online.up { NSWorkspace.shared.open(Self.aboutShopPage) }
        #endif
    }

    /// The wall switch in the bar: the lights on or off (or hung and taken down, as set).
    func toggleLights() {
        LightsController.shared.toggle()
        refreshStatus()
        NotificationCenter.default.post(name: .boostBarStateChanged, object: nil)
    }
    @objc private func toggleLightsMenu() { toggleLights() }
    @objc private func toggleSnowMenu() {
        LightsController.shared.toggleSnow()
        refreshStatus()
        NotificationCenter.default.post(name: .boostBarStateChanged, object: nil)
    }

    /// What the bar's two switches say when the pointer rests on them: what a click does, and how things stand.
    static func switchHover(snow: Bool, level: Int) -> (title: String, lines: [String]) {
        let settings = "Change these in Settings ▸ Lights."
        if snow {
            var lines = [LightPrefs.snowOn ? "Click to stop the snow." : "Click to let it snow.",
                         "Snow has its own switch, so it falls whether the lights are on, off or put away."]
            if LightPrefs.snowOn {
                if LightPrefs.snow >= 4 { lines.append(level > 0 ? "Following the weather: it is snowing." : "Following the weather: it snows when the weather gauge reports snow.") }
            }
            let amount = ["Light", "Medium", "Heavy", "Use the weather"][max(1, min(4, LightPrefs.snow)) - 1]
            let state = !LightPrefs.snowOn ? "off (\(amount) when on)" : level > 0 ? "on, falling (\(amount))" : "on, waiting for snow (\(amount))"
            return ("Snow: \(state)", lines + [settings])
        }
        let takes = LightPrefs.switchMode == 1
        var lines = [LightPrefs.on ? (takes ? "Click to switch the lights off and take them down." : "Click to switch the lights off.")
                                   : (takes ? "Click to hang the lights and switch them on." : "Click to switch the lights on.")]
        if !LightPrefs.snowOwnSwitch {
            if LightPrefs.snowOn { lines.append(LightPrefs.on ? "The snow goes off with them." : "The snow comes back with them.") }
            else { lines.append("Snow is off in Settings.") }
        }
        return ("Holiday lights: \(LightPrefs.on ? "on" : "off")", lines + [settings])
    }

    /// MacsBoost's pages on biz-cord.com, opened in the browser: the About page with Shop at Amazon, and the Santa toy
    /// picks. The Amazon links (with the Associates tag) live on those pages, not in the app: Amazon doesn't allow them
    /// in installed software.
    static let aboutShopPage = URL(string: "https://biz-cord.com/boostbar/about.html?ref=boostbar")!
    static let santaShopPage = URL(string: "https://biz-cord.com/boostbar/santa.html?ref=boostbar")!

    /// Clicking the eyes: online, the browser opens MacsBoost's page (the Santa toy picks while they wear the Santa hat,
    /// the About page the rest of the year); offline, the About window.
    func eyesClicked() {
        #if !APPSTORE
        if Online.up {
            NSWorkspace.shared.open(StatusGraphView.santaWanted(Prefs.santaHat) ? Self.santaShopPage : Self.aboutShopPage)
            return
        }
        #endif
        SupportWindow.shared.show()
    }

    func toggleInstallPing() {
        InstallPing.isEnabled.toggle()
        if InstallPing.isEnabled { InstallPing.sendIfNeeded() }
    }

    @objc private func quit() { NSApp.terminate(nil) }
}
