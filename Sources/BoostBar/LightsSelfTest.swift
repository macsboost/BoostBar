import AppKit

/// `BoostBar --lights-selftest` checks the holiday lights without a menu bar: the patterns, the stream parser in both
/// byte orders, the gauge driver and the layout. `--snapshot-lights <dir>` draws every bulb type in both styles.
enum LightsSelfTest {
    static func run() -> Never {
        var fails = 0
        func check(_ name: String, _ ok: Bool) { print(ok ? "PASS" : "FAIL", name); if !ok { fails += 1 } }

        // the patterns: every bulb stays in range, and a seeded run prints a number to compare with the Windows build
        for p in LightPattern.allCases {
            let e = LightEngine(seed: 42)
            e.resize(60); e.pattern = p
            var ok = true, litSum = 0.0
            for _ in 0..<240 {
                e.step(1.0 / 12)
                for l in e.leds { if !(l.b >= 0 && l.b <= 1.0001) || l.c.r < -0.01 || l.c.r > 255.01 || l.c.g > 255.01 || l.c.b > 255.01 { ok = false } }
                litSum += Double(e.leds.filter { $0.b > 0.5 }.count)
            }
            print("CHECK pattern \(p.rawValue) \(e.checksum)")
            check("pattern \(p.rawValue) stays in range", ok)
            if p == .steady { check("steady lights every bulb", litSum == 60 * 240) }
            if p == .chase { check("chase lights a third", abs(litSum / 240 - 20) < 0.01) }
            if p == .alternate { check("blink lights half", abs(litSum / 240 - 30) < 0.01) }
            if p == .twinkle { check("twinkle lights some, not all", litSum / 240 > 3 && litSum / 240 < 40) }
        }
        do {
            let e = LightEngine(seed: 7); e.resize(30); e.pattern = .cycle
            var seen = Set<LightPattern>()
            for _ in 0..<Int(LightEngine.showSeconds * 7.5 * 12) { e.step(1.0 / 12); seen.insert(e.showing) }
            check("the show visits all seven patterns", seen.count == LightEngine.order.count)
        }
        check("rainbow has a colour per bulb", { let e = LightEngine(); e.palette = .rainbow; e.resize(14); return e.colorAt(0) != e.colorAt(5) }())
        check("RGBW white turns warm", LRGB(255, 255, 255).rgbw == LRGB(255, 255 * 0.77, 255 * 0.43) && LRGB(255, 0, 0).rgbw == LRGB(255, 0, 0))

        // the stream
        let frame = StreamFrame(channel: 0, seconds: 1_800_000_000, micros: 250_000, rgb: (0..<30).map { UInt8($0 * 8) })
        for big in [false, true] {
            let name = big ? "big-endian" : "little-endian"
            var p = StreamParser(bigEndian: big)
            let bytes = StreamParser.encode(frame, bigEndian: big)
            check("\(name): a frame is 24 bytes and its colours", bytes.count == 24 + 30)
            check("\(name): a frame parses", (try? p.feed(bytes)) == [frame])
            var q = StreamParser(bigEndian: big)
            let first = (try? q.feed(Array(bytes[0..<11]))) ?? [frame]
            let rest = (try? q.feed(Array(bytes[11...]) + bytes)) ?? []
            check("\(name): split across reads, then two at once", first.isEmpty && rest == [frame, frame])
            var z = StreamParser(bigEndian: big)
            let packed = StreamParser.encode(frame, bigEndian: big, compressed: true)
            check("\(name): a compressed frame parses", packed.count != bytes.count && (try? z.feed(packed)) == [frame])
            var wrong = StreamParser(bigEndian: !big)
            var threw = false
            do { _ = try wrong.feed(bytes) } catch { threw = true }
            check("\(name): the other byte order is refused, and says so", threw && wrong.looksSwapped)
        }
        check("little-endian header starts 03 00", Array(StreamParser.encode(frame, bigEndian: false)[0..<2]) == [3, 0])
        do {
            var p = StreamParser(bigEndian: false)
            var huge = StreamParser.encode(StreamFrame(channel: 0, seconds: 0, micros: 0, rgb: []), bigEndian: false)
            huge[4] = 0x01; huge[5] = 0x20; huge[6] = 0x01      // 0x012001 LEDs
            var threw = false
            do { _ = try p.feed(huge) } catch { threw = true }
            check("too many LEDs is refused", threw)
            var g = StreamParser(bigEndian: false), junk = false
            do { _ = try g.feed([71, 69, 84, 32, 47, 32]) } catch { junk = true }
            check("anything else is refused", junk)
        }
        check("no timestamp shows now", StreamFrame(channel: 0, seconds: 0, micros: 0, rgb: []).due(now: 500) == 500)
        check("a near timestamp is kept", abs(StreamFrame(channel: 0, seconds: 500, micros: 500_000, rgb: []).due(now: 500) - 500.5) < 1e-6)
        check("a far timestamp shows now", StreamFrame(channel: 0, seconds: 9_000, micros: 0, rgb: []).due(now: 500) == 500)
        do {
            var leds = [LightEngine.Led](repeating: .init(), count: 4)
            StreamFrame(channel: 0, seconds: 0, micros: 0, rgb: [255, 0, 0, 0, 0, 128]).fill(&leds, stretch: false)
            check("one to one: red, half blue, then dark", leds[0].c == LRGB(255, 0, 0) && leds[0].b == 1 && abs(leds[1].b - 128.0 / 255) < 1e-9 && leds[2].b == 0 && leds[3].b == 0)
            StreamFrame(channel: 0, seconds: 0, micros: 0, rgb: [255, 0, 0, 0, 0, 255]).fill(&leds, stretch: true)
            check("stretched: two colours over four bulbs", leds[1].c == LRGB(255, 0, 0) && leds[2].c == LRGB(0, 0, 255) && leds[3].b == 1)
        }

        // the gauge
        do {
            let g = GaugeDriver()
            for _ in 0..<30 { g.feed(1, dt: 1.0 / 30) }
            let up = g.level
            for _ in 0..<6 { g.feed(0, dt: 1.0 / 30) }
            check("the gauge rises fast and falls slower", up > 0.99 && g.level > 0.5 && g.level < 0.7)
            let h = GaugeDriver()
            for _ in 0..<60 { h.feed(0.5, dt: 1.0 / 30) }
            var leds = [LightEngine.Led](repeating: .init(), count: 40)
            h.fill(&leds, mode: .bargraph)
            check("bargraph lights half the string", abs(leds.filter { $0.b > 0.9 }.count - 20) <= 1)
            h.fill(&leds, mode: .vu)
            check("VU lights the middle", leds[20].b == 1 && leds[0].b < 0.1)
        }

        // the layout and the renderer
        for retro in [false, true] { for t in BulbType.allCases {
            var look = LightLook(); look.type = t; look.retro = retro
            let top = LightScene.layout(w: 1470, top: 37, bottom: 900, look: look).bulbs.count
            look.perimeter = true
            let all = LightScene.layout(w: 1470, top: 37, bottom: 900, look: look).bulbs.count
            check("\(retro ? "8-bit" : "realistic") \(t): bulbs along the top (\(top)), more around the screen (\(all))", top >= 5 && (t == .icicle || all > top))
        } }
        do {
            let scene = LightScene(width: 800, height: 500, top: 24, bottom: 480, pixelScale: 2, look: LightLook())
            let e = LightEngine(seed: 3); e.resize(scene.bulbs.count); e.pattern = .steady; e.step(0.1)
            let first = scene.render(leds: e.leds, hang: 1, lit: 1, inten: 0.7, scaleBrightness: true)
            let again = scene.render(leds: e.leds, hang: 1, lit: 1, inten: 0.7, scaleBrightness: true)
            let inked = scene.strips[0].buf.contains { $0 != 0 }
            check("a frame draws, and an unchanged one is skipped", first && !again && inked)
            let gone = scene.render(leds: e.leds, hang: 0.0001, lit: 0, inten: 0.7, scaleBrightness: true)
            check("reeled in, the string is nearly gone", gone && scene.strips[0].buf.filter { $0 != 0 }.count < 4000)
        }
        do {
            var look = LightLook(); look.placement = 2
            let spans = [LightScene.Span(x0: 100, y0: 200, x1: 500, y1: 200, sag: 4), LightScene.Span(x0: 300, y0: 60, x1: 700, y1: 320, sag: 30)]
            let scene = LightScene(width: 800, height: 500, top: 24, bottom: 480, pixelScale: 2, look: look, spans: spans)
            let e = LightEngine(seed: 3); e.resize(scene.bulbs.count); e.pattern = .steady; e.step(0.1)
            check("two strings of their own: a strip each, bulbs on both", scene.strips.count == 2 && scene.bulbs.count > 20
                  && scene.render(leds: e.leds, hang: 1, lit: 1, inten: 0.7, scaleBrightness: true) && scene.strips.allSatisfy { $0.buf.contains { $0 != 0 } })
            do {
                let tagged = [LightScene.Span(x0: 100, y0: 200, x1: 500, y1: 200, sag: 4, tag: 7), LightScene.Span(x0: 300, y0: 60, x1: 700, y1: 60, sag: 4, tag: 9)]
                let s = LightScene(width: 800, height: 500, top: 24, bottom: 480, pixelScale: 2, look: look, spans: tagged)
                s.render(leds: e.leds, hang: 1, lit: 1, inten: 0.7, scaleBrightness: true)
                let before = s.strips[0].buf, x = s.strips[0].x, other = s.strips[1].x, bulb = s.bulbs[0].x
                let moved = s.translate(tag: 7, dx: 40, dy: -15)
                let redrawn = s.render(leds: e.leds, hang: 1, lit: 1, inten: 0.7, scaleBrightness: true)
                check("a dragged window's string slides without being redrawn, and the others stay put",
                      moved && !redrawn && s.strips[0].buf == before && s.strips[0].x == x + 40 && s.strips[1].x == other && s.bulbs[0].x == bulb + 40 && !s.translate(tag: 3, dx: 1, dy: 1))
                let off = LightScene(width: 800, height: 500, top: 24, bottom: 480, pixelScale: 2, look: look, spans: [LightScene.Span(x0: -200, y0: 100, x1: 300, y1: 100, sag: 4, tag: 5)])
                check("a window hanging off the screen keeps its whole strip", off.strips.count == 1 && off.strips[0].x < -200)
            }
            do {
                var behind = LightScene.Span(x0: 100, y0: 200, x1: 500, y1: 200, sag: 4, tag: 7)
                let open = LightScene(width: 800, height: 500, top: 24, bottom: 480, pixelScale: 2, look: look, spans: [behind])
                behind.holes = [[300, 205, 900, 400]]       // a window in front, starting just below this one's top edge
                let cut = LightScene(width: 800, height: 500, top: 24, bottom: 480, pixelScale: 2, look: look, spans: [behind])
                open.render(leds: e.leds, hang: 1, lit: 1, inten: 0.7, scaleBrightness: true); cut.render(leds: e.leds, hang: 1, lit: 1, inten: 0.7, scaleBrightness: true)
                let st = cut.strips[0], row = Int((215 - st.y) * 2), from = Int((310 - st.x) * 2)
                let hidden = st.buf[(row * st.pw + from) * 4..<(row * st.pw + st.pw) * 4].allSatisfy { $0 == 0 }
                check("a window in front hides the bulbs hanging behind it, and only those",
                      hidden && cut.strips[0].buf.filter { $0 != 0 }.count < open.strips[0].buf.filter { $0 != 0 }.count && cut.strips[0].buf.contains { $0 != 0 })
            }
            check("with no strings and no screen edge there is nothing to draw", LightScene(width: 800, height: 500, top: 24, bottom: 480, pixelScale: 2, look: look).bulbs.isEmpty)
            look.placement = 0; look.flush = true
            let flush = LightScene(width: 800, height: 500, top: 24, bottom: 480, pixelScale: 2, look: look)
            flush.render(leds: e.leds, hang: 1, lit: 1, inten: 0.7, scaleBrightness: true)
            let row0 = flush.strips[0].buf.prefix(flush.strips[0].pw * 4).contains { $0 != 0 }
            check("hidden wires: the bulbs start at the very edge", row0 && flush.bulbs.allSatisfy { $0.angle == 0 })
            check("a hung string is saved and read back", LightString(LightString(display: 1, x0: 0.25, y0: 0.5, x1: 0.75, y1: 0.125).text) == LightString(display: 1, x0: 0.25, y0: 0.5, x1: 0.75, y1: 0.125))
        }
        do {
            var levels = [UInt8](repeating: 0, count: 512); levels[0] = 255; levels[4] = 128; levels[509] = 9; levels[510] = 77
            check("Art-Net: an ArtDmx packet parses", DMXPacket.parse(DMXPacket.artNet(universe: 3, data: levels)) == DMXPacket(universe: 3, data: levels))
            check("sACN: an E1.31 data packet parses", DMXPacket.parse(DMXPacket.sacn(universe: 7, data: levels)) == DMXPacket(universe: 7, data: levels))
            check("DMX: anything else is ignored", DMXPacket.parse([UInt8](repeating: 0, count: 200)) == nil && DMXPacket.parse([65, 114, 116]) == nil)
            var ds = DMXState(); ds.take(DMXPacket(universe: 4, data: levels)); ds.take(DMXPacket(universe: 5, data: [0, 0, 255]))
            var dl = [LightEngine.Led](repeating: .init(), count: 172)
            ds.fill(&dl, first: ds.first(-1), rgbw: false)
            check("DMX: 170 RGB bulbs a universe, the next universe carries on", ds.first(-1) == 4 && dl[0].c == LRGB(255, 0, 0) && abs(dl[1].b - 128.0 / 255) < 1e-9
                  && dl[169].b > 0 && dl[170].c == LRGB(0, 0, 255) && dl[171].b == 0)
            var d4 = [LightEngine.Led](repeating: .init(), count: 2)
            ds.fill(&d4, first: 4, rgbw: true)
            check("DMX: four channels a bulb reads RGBW", d4[0].b == 1 && d4[1].c == LRGB(255, 0, 0))
        }
        check("snow from the weather: none, light, medium, heavy, and light for sleet",
              LightPrefs.snowFor(snowing: false, sleet: false, rateMMH: 5) == 0 && LightPrefs.snowFor(snowing: true, sleet: false, rateMMH: 0.2) == 1
              && LightPrefs.snowFor(snowing: true, sleet: false, rateMMH: nil) == 2 && LightPrefs.snowFor(snowing: true, sleet: false, rateMMH: 4) == 3
              && LightPrefs.snowFor(snowing: false, sleet: true, rateMMH: nil) == 1)
        do {
            var look = LightLook(); look.type = .strip; look.placement = 2
            let s = LightScene(width: 800, height: 500, top: 24, bottom: 480, pixelScale: 2, look: look, spans: [LightScene.Span(x0: 100, y0: 200, x1: 600, y1: 200, sag: 40)])
            check("an LED strip stays straight however much the string would droop", Set(s.bulbs.map(\.y)).count == 1)
        }
        do {
            let pkt = OpenRGBProto.packet(device: 2, id: OpenRGBProto.updateLEDs, data: OpenRGBProto.ledData([255, 128, 0, 1, 2, 3]))
            check("OpenRGB: a packet is ORGB, device, ID and size, low byte first", Array(pkt[0..<16]) == [79, 82, 71, 66, 2, 0, 0, 0, 0x1A, 0x04, 0, 0, 14, 0, 0, 0])
            check("OpenRGB: LED data is its size, a count, then four bytes a colour", Array(pkt[16...]) == [14, 0, 0, 0, 2, 0, 255, 128, 0, 0, 1, 2, 3, 0])
            check("OpenRGB: a device's description gives its name and LED count",
                  OpenRGBProto.parseController(OpenRGBProto.sampleController(name: "Test Keyboard", leds: 104)) == OpenRGBProto.Device(name: "Test Keyboard", leds: 104)
                  && OpenRGBProto.parseController([1, 2, 3]) == nil)
            var six = [LightEngine.Led](repeating: .init(), count: 6)
            for i in 0..<6 { six[i].c = LRGB(i < 3 ? 255 : 0, 0, i < 3 ? 0 : 255); six[i].b = 1 }
            let two = OpenRGBProto.colors(for: six, count: 2, on: true, scale: 1), off = OpenRGBProto.colors(for: six, count: 2, on: false, scale: 1)
            check("OpenRGB: the string is spread over a device's LEDs, and goes dark with the switch", two == [255, 0, 0, 0, 0, 255] && off == [0, 0, 0, 0, 0, 0])
        }
        check("the weather's wind: a west wind carries the snow right, an east wind left, a north wind neither, and a gale is capped",
              LightPrefs.snowDrift(speedMS: 5, fromDeg: 270) > 50 && LightPrefs.snowDrift(speedMS: 5, fromDeg: 90) < -50
              && abs(LightPrefs.snowDrift(speedMS: 5, fromDeg: 0)) < 0.001 && LightPrefs.snowDrift(speedMS: 40, fromDeg: 270) == 120)
        do {
            // a drop's point of the pattern lights up at t = 1: the top bulb shows it at once, each bulb below a delay later
            var off = LightEngine.Led(); off.b = 0
            var on = LightEngine.Led(); on.b = 1
            let h: [(t: Double, l: LightEngine.Led)] = [(0, off), (0.5, off), (1, on), (1.1, on), (1.2, on), (1.3, on)]
            let rows = (0..<4).map { LightScene.dripSample(h, at: 1.15 - Double($0) * 0.1).b }
            check("icicles drip: a change starts at a drop's top bulb and runs down it, one delay a bulb", rows == [1, 1, 0, 0])
            check("drip speeds: off has no delay, and high drips faster than medium, medium faster than low",
                  LightPrefs.dripDelay(0) == 0 && LightPrefs.dripDelay(3) < LightPrefs.dripDelay(2) && LightPrefs.dripDelay(2) < LightPrefs.dripDelay(1))
        }
        do {
            var lk = LightLook.current; lk.type = .c9; lk.placement = 1
            let sc = LightScene(width: 800, height: 500, top: 0, bottom: 500, pixelScale: 1, look: lk, spans: [LightScene.Span(x0: 100, y0: 200, x1: 400, y1: 200, sag: 0, tag: 0, holes: [])])
            check("the screen's own string is told apart from the ones on windows (it can hang behind them)",
                  sc.strips.filter(\.edge).count == 4 && sc.strips.filter { !$0.edge }.count == 1)
            // a string hung by hand shares the screen string's layer; one on a window stays in front
            let both = LightScene(width: 800, height: 500, top: 0, bottom: 500, pixelScale: 1, look: lk,
                                  spans: [LightScene.Span(x0: 100, y0: 300, x1: 400, y1: 300, sag: 0, tag: 7, holes: []),
                                          LightScene.Span(x0: 100, y0: 200, x1: 400, y1: 200, sag: 0, tag: 0, holes: [])])
            check("strings hung by hand go behind the windows with the screen's string; window strings don't",
                  both.strips.filter(\.mine).count == 1 && both.strips.filter(\.back).count == 5 && both.strips.filter { !$0.back }.count == 1)
        }
        do {
            // one bulb let go from the side: it swings through, loses height each swing, and comes to rest
            var th = 0.4, om = 0.0, crossings = 0, peak = 0.0, last = th
            for i in 0..<Int(6 / 0.004) {
                LightScene.swingAdvance(theta: &th, omega: &om, pace: 9, damping: 0.085, rest: 0, drive: 0, dt: 0.004)
                if (th > 0) != (last > 0) { crossings += 1 }
                last = th
                if i > Int(2 / 0.004) { peak = max(peak, abs(th)) }
            }
            var lean = 0.0, lv = 0.0
            for _ in 0..<Int(8 / 0.004) { LightScene.swingAdvance(theta: &lean, omega: &lv, pace: 9, damping: 0.085, rest: 0.3, drive: 0, dt: 0.004) }
            check("a bulb swings like a pendulum: back and forth, dying away, and it leans when down turns",
                  crossings >= 8 && peak < 0.12 && abs(th) < 0.01 && abs(lean - 0.3) < 0.01)
            var lk = LightLook.current; lk.type = .c9; lk.retro = false; lk.flush = false; lk.placement = 0
            let sc = LightScene(width: 800, height: 500, top: 0, bottom: 500, pixelScale: 1, look: lk)
            var push = LightScene.Push(); push.shake = 0.5
            var moved = false
            for _ in 0..<10 { if sc.swingStep(1.0 / 60, push) { moved = true } }
            let far = sc.swing.map(abs).max() ?? 0
            push.shake = 0
            var still = false
            for _ in 0..<(60 * 20) { if !sc.swingStep(1.0 / 60, push) { still = true; break } }
            var rk = lk; rk.retro = true
            let rigid = LightScene(width: 800, height: 500, top: 0, bottom: 500, pixelScale: 1, look: rk)
            check("a shake sets the string swinging, it settles again, and the 8-bit bulbs stay rigid",
                  moved && far > 0.02 && still && (sc.swing.map(abs).max() ?? 1) == 0 && !rigid.swingStep(1.0 / 60, LightScene.Push(shake: 0.5)))
        }
        do {
            // icicles: with the Mac leaning, every drop hangs along the new "down", cord and bulbs together
            var ik = LightLook.current; ik.type = .icicle; ik.retro = false; ik.flush = false; ik.placement = 0
            let ice = LightScene(width: 800, height: 500, top: 0, bottom: 500, pixelScale: 1, look: ik)
            let e = LightEngine(seed: 3); e.resize(ice.bulbs.count); e.pattern = .steady; e.step(0.1)
            ice.render(leds: e.leds, hang: 1, lit: 1, inten: 0.7, scaleBrightness: true)
            let straight = ice.strips[0].buf
            var push = LightScene.Push(); push.lean = 0.4
            for _ in 0..<(60 * 20) { if !ice.swingStep(1.0 / 60, push) { break } }
            let leaning = ice.swing.prefix(8).allSatisfy { abs($0 - 0.4) < 0.001 }
            let redrawn = ice.render(leds: e.leds, hang: 1, lit: 1, inten: 0.7, scaleBrightness: true)
            check("icicle drops hang with gravity: a lean turns every stretch of cord, and the picture follows",
                  leaning && redrawn && ice.strips[0].buf != straight)
        }
        do {
            // a string on a window that sits under the screen's string: the window's strip (always in front) must not
            // carry the screen's bulbs, or they would show over the window when the screen's string hangs behind
            var lk = LightLook.current; lk.type = .c9; lk.retro = false; lk.flush = false; lk.placement = 0
            let e = LightEngine(seed: 3); e.pattern = .steady
            func windowStrip(_ withEdge: Bool) -> [UInt8] {
                var k = lk; k.placement = withEdge ? 0 : 2
                let sc = LightScene(width: 800, height: 500, top: 0, bottom: 500, pixelScale: 1, look: k,
                                    spans: [LightScene.Span(x0: 100, y0: 12, x1: 700, y1: 12, sag: 0, tag: 7, holes: [])])
                e.resize(sc.bulbs.count); e.step(0.1)
                var leds = e.leds
                for i in leds.indices { leds[i].c = LRGB(255, 255, 255); leds[i].b = 1 }
                sc.render(leds: leds, hang: 1, lit: 1, inten: 0.7, scaleBrightness: false)
                return sc.strips.first { !$0.edge }?.buf ?? []
            }
            let alone = windowStrip(false), under = windowStrip(true)
            check("a window's strip carries only the window's string, never the screen's bulbs that hang across it",
                  !alone.isEmpty && alone == under)
        }
        do {
            // hidden wires: straight in and rigid, unless they are set to sway; then they slant and swing like wired ones
            var fk = LightLook.current; fk.type = .c9; fk.retro = false; fk.flush = true; fk.placement = 0
            fk.flushSways = false
            let still = LightScene(width: 800, height: 500, top: 0, bottom: 500, pixelScale: 1, look: fk)
            fk.flushSways = true
            let sways = LightScene(width: 800, height: 500, top: 0, bottom: 500, pixelScale: 1, look: fk)
            var shake = LightScene.Push(); shake.shake = 0.5
            var moved = false
            for _ in 0..<10 { if sways.swingStep(1.0 / 60, shake) { moved = true } }
            check("hidden-wire bulbs slant and swing only when set to, and never turn far enough to leave their holes",
                  still.bulbs.allSatisfy { $0.angle == 0 } && !still.swingStep(1.0 / 60, shake)
                  && sways.bulbs.contains { $0.angle != 0 } && moved && sways.swing.allSatisfy { abs($0) <= 0.45 })
        }
        do {
            // the filament: a third as quick to light as to fade; the light is down to 5% at the afterglow time, and down
            // by half much sooner (a fast drop, then a long dim tail)
            let fade = 0.6, p = LightScene.filamentPower, h = 0.004
            var heat = 0.0, t = 0.0, up = 0.0
            while heat < 1, t < 3 { heat = LightScene.filamentStep(heat, 1, h, fade); t += h; if up == 0, pow(heat, p) > 0.9 { up = t } }
            heat = 1; t = 0
            var half = 0.0, gone = 0.0
            while gone == 0, t < 5 {
                heat = LightScene.filamentStep(heat, 0, h, fade); t += h
                if half == 0, pow(heat, p) < 0.5 { half = t }
                if pow(heat, p) < 0.05 { gone = t }
            }
            check("a filament lights in about a third of its afterglow, drops fast, then fades to 5% at the afterglow time",
                  abs(up - fade / 3) < 0.05 && abs(gone - fade) < 0.06 && half < fade * 0.25)
        }
        do {
            // hanging eases in and out: flat at both ends, symmetric, and done on time
            let e = LightScene.ease
            check("hanging and taking down ease in and out, and finish on time",
                  e(0) == 0 && e(1) == 1 && abs(e(0.5) - 0.5) < 1e-9 && e(0.05) < 0.01 && e(0.95) > 0.99
                  && abs(e(0.3) + e(0.7) - 1) < 1e-9 && (0..<100).allSatisfy { e(Double($0 + 1) / 100) >= e(Double($0) / 100) })
        }
        syncChecks(check)
        print(fails == 0 ? "lights self-test: all passed" : "lights self-test: \(fails) FAILED")
        exit(fails == 0 ? 0 : 1)
    }

    // MARK: In step with other machines (LightsSync.swift; the same checks and numbers as Windows and Android)

    private static func syncChecks(_ check: (String, Bool) -> Void) {
        // the shared string: these numbers must come out the same on every platform
        for (p, ms, want) in [(1, 25_000, 484_435_509), (0, 125_000, 385_356_785), (3, 601_500, 625_796_322), (6, 59_990, 528_581_350)] {
            let got = SharedString.vector(pattern: p, afterMs: ms)
            print("CHECK shared \(p) \(ms) \(got)")
            check("shared string: pattern \(p) after \(ms) ms gives \(want) (got \(got))", got == want)
        }
        do {
            let s = LightsState(n: 1, by: "a", pattern: 0, palette: 0, speed: 0.5, intensity: 0.7, seed: 77, t0: 5000)
            let jump = SharedString(); jump.advance(s, groupNowMs: 705_000)
            let walk = SharedString()
            var t = 5000
            while t < 705_000 { walk.advance(s, groupNowMs: t); t += 16 }
            walk.advance(s, groupNowMs: 705_000)
            check("shared string: a machine that joins late shows what one that ran all along does", jump.engine.checksum == walk.engine.checksum)
        }
        do {
            let base = LightsState(n: 5, by: "b", pattern: 1, palette: 0, speed: 0.5, intensity: 0.7, seed: 9, t0: 1)
            var older = base; older.n = 4; older.by = "z"
            var tieHigh = base; tieHigh.by = "c"
            var tieLow = base; tieLow.by = "a"
            check("the newest change wins: the larger number, then the larger machine id",
                  !older.newer(than: base) && tieHigh.newer(than: base) && !tieLow.newer(than: base) && !base.newer(than: base))
            let back = LightsState(base.body)
            check("a state goes out and comes back the same", back == base && LightsState(["k": "state", "n": 0]) == nil)
        }
        do {
            // two machines whose clocks are 12.345 s apart, joined by a pretend link
            final class Box { var s = LightsState(); var applied = 0; var sent: [[String: Any]] = []; var saved: String? }
            var t = 2_000_000_000_000
            let a = LightsSync(), b = LightsSync(), ba = Box(), bb = Box()
            ba.s = LightsState(n: 0, by: "", on: true, pattern: 1, palette: 2, speed: 0.4, intensity: 0.8, seed: 0, t0: 0)
            bb.s = LightsState(n: 0, by: "", on: true, pattern: 3, palette: 0, speed: 0.9, intensity: 0.3, seed: 0, t0: 0)
            for (x, box, id, skew) in [(a, ba, "a", 0), (b, bb, "b", 12_345)] {
                x.allowed = { true }; x.linked = { true }; x.hasLights = { true }; x.me = { id }
                x.clock = { t + skew }
                x.read = { box.s }
                x.write = { box.s.on = $0.on; box.s.pattern = $0.pattern; box.s.palette = $0.palette; box.s.speed = $0.speed; box.s.intensity = $0.intensity }
                x.onApplied = { box.applied += 1 }
                x.load = { box.saved }; x.save = { box.saved = $0 }
            }
            // what is sent waits on the wire until it is delivered, so both can speak before either hears
            var wire: [(to: LightsSync, from: String, body: [String: Any])] = []
            func deliver() { while !wire.isEmpty { let m = wire.removeFirst(); m.to.receive(m.from, m.body) } }
            a.send = { body, _ in ba.sent.append(body); wire.append((to: b, from: "a", body: body)) }
            b.send = { body, _ in bb.sent.append(body); wire.append((to: a, from: "b", body: body)) }
            a.peerUp("b"); b.peerUp("a"); deliver()
            for _ in 0..<3 { t += 1000; a.tick(); b.tick(); deliver() }
            check("both make a state when they meet, and both end on the one from the larger id",
                  a.held == b.held && a.held.by == "b" && a.held.pattern == 3 && ba.s.pattern == 3 && ba.applied == 1 && bb.applied == 0)
            check("each knows how far the other's clock is ahead", a.offset("b") == 12_345 && b.offset("a") == -12_345 && a.groupNow == b.groupNow)
            t += 61_234
            let ca = a.sharedChecksum(), cb = b.sharedChecksum()
            var la = [LightEngine.Led](repeating: .init(), count: 200), lb = [LightEngine.Led](repeating: .init(), count: 150)
            check("both show the same string at the same moment, bulb i showing shared bulb i mod 96",
                  ca == cb && a.fill(&la) && b.fill(&lb) && la[5].c == la[101].c && la[5].b == la[101].b && la[37].c == lb[37].c && la[37].b == lb[37].b)
            // a change on a: b takes it, and taking it sends nothing back
            ba.sent = []; bb.sent = []
            ba.s.pattern = 6; ba.s.on = false; ba.s.speed = 0.37
            t += 1000; a.tick()
            let made = ba.sent.filter { $0["k"] as? String == "state" }.count
            deliver()
            t += 1000; b.tick(); deliver(); b.tick(); a.tick(); deliver()
            check("a change made here goes out once, and the other machine takes it",
                  made == 1 && b.held == a.held && a.held.n == 2 && bb.s.pattern == 6 && !bb.s.on && abs(bb.s.speed - 0.37) < 1e-9 && bb.applied == 1)
            check("taking an incoming change sends no change back", !bb.sent.contains { $0["k"] as? String == "state" } && ba.sent.filter { $0["k"] as? String == "state" }.count == 1)
            // what is kept survives a restart; an older state from elsewhere is answered with ours
            let c = LightsSync(), bc = Box()
            c.allowed = { true }; c.linked = { true }; c.me = { "c" }; c.clock = { t }
            c.load = { bb.saved }; c.save = { bc.saved = $0 }
            c.read = { bc.s }; c.write = { _ in }
            c.send = { body, _ in bc.sent.append(body) }
            c.loadHeld()
            var stale = c.held; stale.n = 1; stale.by = "zz"
            c.receive("x", stale.body)
            check("the held state is kept over a restart, and an older one is answered with it",
                  c.held == b.held && bc.sent.count == 1 && LightsState(bc.sent[0]) == b.held)
        }
    }

    // MARK: Pictures

    private static func canvas(_ w: Int, _ h: Int) -> CGContext? {
        let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        return c
    }

    private static func save(_ c: CGContext, _ dir: String, _ name: String) {
        guard let img = c.makeImage(), let png = NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:]) else { return }
        try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
        print("lights snapshot", name, img.width, "x", img.height)
    }

    /// A scene's strips pasted onto a picture `scale` pixels to the point, with the scene's top-left at (0, y) points.
    private static func paste(_ scene: LightScene, into c: CGContext, y: Double, scale: Double, canvasH: Int) {
        c.interpolationQuality = scene.look.retro ? .none : .high
        for st in scene.strips {
            guard let img = scene.image(st) else { continue }
            let r = CGRect(x: st.x * scale, y: Double(canvasH) - (y + st.y + st.h) * scale, width: st.w * scale, height: st.h * scale)
            c.draw(img, in: r)
        }
    }

    static func snapshot(to dir: String) -> Never {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let S = 2.0, W = 760.0
        func leds(_ n: Int, _ pattern: LightPattern, _ palette: LightPalette, steps: Int) -> LightEngine {
            let e = LightEngine(seed: 11); e.resize(n); e.pattern = pattern; e.palette = palette
            for _ in 0..<steps { e.step(1.0 / 12) }
            return e
        }
        // every bulb type, realistic then 8-bit: lit on a dark desk and on a light one
        for retro in [false, true] {
            let rowH = 74.0, rows = BulbType.allCases.count * 2
            guard let c = canvas(Int(W * S), Int(rowH * Double(rows) * S)) else { continue }
            for (i, t) in BulbType.allCases.enumerated() {
                for (j, light) in [false, true].enumerated() {
                    let row = Double(i * 2 + j)
                    c.setFillColor(light ? CGColor(red: 0.86, green: 0.88, blue: 0.9, alpha: 1) : CGColor(red: 0.07, green: 0.1, blue: 0.17, alpha: 1))
                    c.fill(CGRect(x: 0, y: (Double(rows) - row - 1) * rowH * S, width: W * S, height: rowH * S))
                    var look = LightLook(); look.type = t; look.retro = retro
                    if j == 1 { look.glass = 0.4 }
                    let scene = LightScene(width: W, height: 400, top: 0, bottom: 400, pixelScale: S, look: look)
                    let e = leds(scene.bulbs.count, j == 0 ? .steady : .twinkle, .classic, steps: 40)
                    scene.render(leds: e.leds, hang: 1, lit: 1, inten: 0.7, scaleBrightness: true)
                    paste(scene, into: c, y: row * rowH, scale: S, canvasH: c.height)
                }
            }
            save(c, dir, retro ? "lights_8bit" : "lights_realistic")
        }
        // around the screen, part-way through being reeled in, with snow caps; and the two switches
        if let c = canvas(Int(W * S), Int(460 * S)) {
            c.setFillColor(CGColor(red: 0.07, green: 0.1, blue: 0.17, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: W * S, height: 460 * S))
            var look = LightLook(); look.perimeter = true
            let a = LightScene(width: W, height: 220, top: 0, bottom: 220, pixelScale: S, look: look)
            a.cap = 2
            let e = leds(a.bulbs.count, .steady, .rainbow, steps: 4)
            a.render(leds: e.leds, hang: 1, lit: 1, inten: 0.8, scaleBrightness: true)
            paste(a, into: c, y: 0, scale: S, canvasH: c.height)
            look.retro = true; look.type = .c7
            let b = LightScene(width: W, height: 220, top: 0, bottom: 220, pixelScale: S, look: look)
            let e2 = leds(b.bulbs.count, .chase, .candy, steps: 30)
            b.render(leds: e2.leds, hang: 0.55, lit: 1, inten: 0.8, scaleBrightness: true)
            paste(b, into: c, y: 235, scale: S, canvasH: c.height)
            save(c, dir, "lights_perimeter_and_reel")
        }
        if let c = canvas(Int(W * S), Int(420 * S)) {
            c.setFillColor(CGColor(red: 0.07, green: 0.1, blue: 0.17, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: W * S, height: 420 * S))
            var look = LightLook(); look.placement = 1; look.flush = true
            let a = LightScene(width: W, height: 200, top: 0, bottom: 200, pixelScale: S, look: look)
            a.render(leds: leds(a.bulbs.count, .steady, .classic, steps: 4).leds, hang: 1, lit: 1, inten: 0.8, scaleBrightness: true)
            paste(a, into: c, y: 0, scale: S, canvasH: c.height)
            look = LightLook(); look.placement = 2
            // two app windows (the front one covering part of the back one's top edge) and a string hung by hand
            c.setFillColor(CGColor(red: 0.2, green: 0.24, blue: 0.3, alpha: 1)); c.fill(CGRect(x: 60 * S, y: 0, width: 380 * S, height: (420 - 250) * S))
            c.setFillColor(CGColor(red: 0.3, green: 0.33, blue: 0.4, alpha: 1)); c.fill(CGRect(x: 300 * S, y: 0, width: 400 * S, height: (420 - 290) * S))
            let spans = [LightScene.Span(x0: 308, y0: 80, x1: 692, y1: 80, sag: 4), LightScene.Span(x0: 68, y0: 40, x1: 292, y1: 40, sag: 4), LightScene.Span(x0: 30, y0: 120, x1: 250, y1: 60, sag: 30)]
            let b = LightScene(width: W, height: 210, top: 0, bottom: 210, pixelScale: S, look: look, spans: spans)
            b.render(leds: leds(b.bulbs.count, .steady, .redgreen, steps: 4).leds, hang: 1, lit: 1, inten: 0.8, scaleBrightness: true)
            paste(b, into: c, y: 210, scale: S, canvasH: c.height)
            save(c, dir, "lights_flush_and_windows")
        }
        if let c = canvas(8 * 16 * 8, 26 * 8) {
            let g = NSGraphicsContext(cgContext: c, flipped: false)
            NSGraphicsContext.current = g
            c.scaleBy(x: 8, y: 8)
            for k in 0..<8 {
                let dark = k >= 4
                (dark ? NSColor(calibratedWhite: 0.14, alpha: 1) : NSColor(calibratedWhite: 0.9, alpha: 1)).setFill()
                NSRect(x: CGFloat(k) * 16, y: 0, width: 16, height: 26).fill()
                LightSwitchArt.draw(in: NSRect(x: CGFloat(k) * 16 + 2, y: 2, width: 12, height: 22), on: k % 2 == 0, decorator: k % 4 >= 2)
            }
            NSGraphicsContext.current = nil
            save(c, dir, "lights_switches")
        }
        exit(0)
    }
}
