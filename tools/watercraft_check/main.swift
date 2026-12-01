// Renders the native Watercraft Racing screen saver off-screen with Metal (SCNRenderer) — the same SceneKit code and
// game script the .saver runs — and writes JPEG frames, so CI can check it without a screen saver host.
//   swiftc -O tools/watercraft_check/main.swift Saver/native/WaterRace.swift Saver/native/WaterShaders.swift Saver/native/Canvas2D.swift -o watercraft_check
//   watercraft_check <resources dir> <out dir> [quick]     resources: watercraft.js (tools/build_watercraft.py), fish.png, word.png
import AppKit
import Metal
import SceneKit

let res = URL(fileURLWithPath: CommandLine.arguments[1]), outDir = URL(fileURLWithPath: CommandLine.arguments[2])
let device: MTLDevice = {
    guard let d = MTLCreateSystemDefaultDevice() else { print("NO METAL DEVICE"); exit(1) }
    return d
}()
print("METAL:", device.name)
let size = CGSize(width: 1280, height: 720)
var failed = false

/// A frame as JPEG, showing what reaches the screen. The frame buffer's alpha is dropped rather than flattened: a
/// screen saver's view is opaque, and JPEG conversion would otherwise wash every see-through thing (spray, wakes, the
/// scoreboard) towards white.
func jpeg(_ img: NSImage, quality: Double = 0.8) -> Data? {
    guard let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil), let space = cg.colorSpace, let provider = cg.dataProvider else { return nil }
    let first = [CGImageAlphaInfo.premultipliedFirst, .first, .noneSkipFirst].contains(cg.alphaInfo)
    let info = (cg.bitmapInfo.rawValue & ~CGBitmapInfo.alphaInfoMask.rawValue) | (first ? CGImageAlphaInfo.noneSkipFirst : CGImageAlphaInfo.noneSkipLast).rawValue
    guard let opaque = CGImage(width: cg.width, height: cg.height, bitsPerComponent: cg.bitsPerComponent, bitsPerPixel: cg.bitsPerPixel, bytesPerRow: cg.bytesPerRow,
                               space: space, bitmapInfo: CGBitmapInfo(rawValue: info), provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return nil }
    return NSBitmapImageRep(cgImage: opaque).representation(using: .jpeg, properties: [.compressionFactor: quality])
}

final class Take {
    let name: String
    let race: WaterRace
    let renderer: SCNRenderer
    var t = 0.0

    init(_ name: String, _ cfg: WaterRaceConfig) {
        self.name = name
        let start = Date()
        race = WaterRace(cfg: cfg, resources: res)
        if let e = race.error { print("SCENE ERROR \(name):", e); failed = true }
        for l in race.log.prefix(20) { print("  script:", l) }
        print("\(name): started in \(Int(Date().timeIntervalSince(start) * 1000)) ms")
        race.setView(size: size, scale: 1)
        renderer = SCNRenderer(device: device, options: nil)
        renderer.scene = race.scene
        renderer.pointOfView = race.camera
        race.step(to: 0)
    }

    var state: [String: Any] { (try? JSONSerialization.jsonObject(with: Data(race.state.utf8))) as? [String: Any] ?? [:] }
    var order: [Int] { (state["order"] as? [NSNumber] ?? []).map(\.intValue) }

    /// Plays on for a while, frame by frame.
    func run(_ seconds: Double) {
        let end = t + seconds
        while t < end { t += 1.0 / 30; race.step(to: t) }
    }

    /// Jumps the race ahead without drawing, then plays a moment so the picture catches up.
    func skip(_ seconds: Double, settle: Double = 2) { race.skip(seconds: seconds); run(settle) }

    /// With a winner chosen, the riders wait on the line until the background search has a race that rider wins.
    func waitForRace() {
        let start = Date()
        while (state["held"] as? Bool ?? false) && Date().timeIntervalSince(start) < 240 { run(0.5) }
        print(String(format: "\(name): held on the line %.1f s (%d winning races found so far)", Date().timeIntervalSince(start), race.seedsFound))
        run(1.5)   // (the fade to the race it found)
    }

    /// Jumps to the moment the first racer crosses the line.
    func toFinish() {
        waitForRace()
        var n = 0
        while order.isEmpty && n < 700 { race.skip(seconds: 0.5); n += 1 }
        run(1.0 / 30)
    }

    func shot(_ label: String) {
        let img = renderer.snapshot(atTime: t, with: size, antialiasingMode: .multisampling4X)
        guard let jpg = jpeg(img) else { print("NO IMAGE \(name)_\(label)"); failed = true; return }
        try? jpg.write(to: outDir.appendingPathComponent("\(name)_\(label).jpg"))
        let s = state
        print("\(name)_\(label): phase \(s["phase"] ?? "?") t \(s["t"] ?? 0) shot \(s["shot"] ?? "?") order \(order) celebration \(s["celeb"] ?? "?")")
    }
}

try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

/// What a shader modifier gets in _geometry.texcoords[0], [1] and _geometry.color, read back off the screen.
func probeVertexData() {
    func src(_ a: [Float], _ sem: SCNGeometrySource.Semantic, _ n: Int) -> SCNGeometrySource {
        SCNGeometrySource(data: a.withUnsafeBufferPointer { Data(buffer: $0) }, semantic: sem, vectorCount: a.count / n, usesFloatComponents: true, componentsPerVector: n, bytesPerComponent: 4, dataOffset: 0, dataStride: n * 4)
    }
    let pos: [Float] = [-1, -1, 0, 1, -1, 0, 1, 1, 0, -1, 1, 0]
    let t0: [Float] = Array(repeating: [0.25, 0.125], count: 4).flatMap { $0 }, t1: [Float] = Array(repeating: [0.75, 0.5], count: 4).flatMap { $0 }
    let col: [Float] = Array(repeating: [0.5, 0.25, 0.75, 1], count: 4).flatMap { $0 }
    let idx: [UInt32] = [0, 1, 2, 0, 2, 3]
    for (label, expr) in [("texcoords[0]", "float4(_geometry.texcoords[0], 0.0, 1.0)"), ("texcoords[1]", "float4(_geometry.texcoords[1], 0.0, 1.0)"), ("color", "_geometry.color")] {
        let g = SCNGeometry(sources: [src(pos, .vertex, 3), src(t0, .texcoord, 2), src(t1, .texcoord, 2), src(col, .color, 4)],
                            elements: [SCNGeometryElement(data: idx.withUnsafeBufferPointer { Data(buffer: $0) }, primitiveType: .triangles, primitiveCount: 2, bytesPerIndex: 4)])
        let m = SCNMaterial(); m.lightingModel = .constant; m.isDoubleSided = true
        m.shaderModifiers = [.geometry: "#pragma varyings\nfloat4 vP;\n#pragma body\nout.vP = \(expr);\n", .fragment: "#pragma varyings\nfloat4 vP;\n#pragma body\n_output.color = float4(in.vP.xyz, 1.0);\n"]
        g.materials = [m]
        let sc = SCNScene(); sc.background.contents = NSColor.black
        sc.rootNode.addChildNode(SCNNode(geometry: g))
        let cam = SCNNode(); cam.camera = SCNCamera(); cam.camera?.usesOrthographicProjection = true; cam.camera?.orthographicScale = 0.5; cam.position = SCNVector3(0, 0, 5); sc.rootNode.addChildNode(cam)
        let r = SCNRenderer(device: device, options: nil); r.scene = sc; r.pointOfView = cam
        let img = r.snapshot(atTime: 0, with: CGSize(width: 16, height: 16), antialiasingMode: .none)
        guard let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { print("probe: no image"); continue }
        var px = [UInt8](repeating: 0, count: 4)
        let c = CGContext(data: &px, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        c.draw(cg, in: CGRect(x: -8, y: -8, width: 16, height: 16))
        func lin(_ v: UInt8) -> Double { let x = Double(v) / 255; return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4) }
        print(String(format: "probe %@: screen %d %d %d -> as linear %.3f %.3f %.3f", label, px[0], px[1], px[2], lin(px[0]), lin(px[1]), lin(px[2])))
    }
}
probeVertexData()

let quick = CommandLine.arguments.count > 3

if quick {
    for (seed, water) in [(11, "flat"), (44, "flat"), (11, "mayhem"), (44, "surf")] {
        for cam in ["side", "chase"] {
            var c = WaterRaceConfig(); c.camera = cam; c.follow = "8"; c.water = water; c.testSeed = seed
            let k = Take("\(water)_\(cam)_\(seed)", c)
            k.run(1); k.skip(30, settle: 3); k.shot("a"); k.run(2.5); k.shot("b")
        }
    }
}
// a race as it plays by default (12 ft surf): the opening, the line-up, the start, and a few moments out on the course
do {
    let a = Take("race", WaterRaceConfig())
    a.run(1.5); a.shot("opening")
    print("  mirror:", a.race.summary)
    a.run(5); a.shot("lineup")
    var n = 0
    while (a.state["phase"] as? String) == "grid" && n < 900 { a.run(1.0 / 30); n += 1 }
    a.run(0.3); a.shot("start")
    a.skip(12); a.shot("lap_a")
    a.skip(14); a.shot("lap_b")
    let p0 = a.race.profile
    let start = Date(); var frames = 0
    for _ in 0..<300 { a.t += 1.0 / 60; a.race.step(to: a.t); frames += 1 }
    print(String(format: "race: %.2f ms per frame for the game script and scene updates (no drawing)", Date().timeIntervalSince(start) * 1000 / Double(frames)))
    for (k, v) in a.race.profile.sorted(by: { $0.value > $1.value }) { print(String(format: "  %@: %.2f ms a frame", k, (v - (p0[k] ?? 0)) / Double(frames))) }
    print("  script's own split (ms, summed):", a.race.scriptProfile)
    let s0 = Date(); a.race.skip(seconds: 10); print(String(format: "race: %.1f ms to run 10 s of racing (no drawing)", Date().timeIntervalSince(s0) * 1000))
    for l in a.race.log.prefix(20) { print("  script:", l) }
}
if quick {
    var c = WaterRaceConfig(); c.camera = "side"; c.follow = "8"; c.water = "flat"; c.testSeed = 11
    let k = Take("after_mayhem_flat_side_11", c)
    k.run(1); k.skip(30, settle: 3); k.shot("a"); k.run(2.5); k.shot("b")
    print(failed ? "FAILED" : "DONE"); exit(failed ? 1 : 0)
}

// the winner option and the celebrations: #8 set to win on 5 ft surf, backflip; the blimp's screen
do {
    var c = WaterRaceConfig(); c.winner = "8"; c.celebration = "backflip"; c.captions = true; c.water = "surf"
    let b = Take("win8", c)
    b.run(1); b.toFinish()
    if b.order.first != 8 { print("WRONG WINNER: wanted 8, got \(b.order)"); failed = true }
    b.run(2.0); b.shot("finish")
    b.run(3.0); b.shot("celebrate_a")
    b.run(3.0); b.shot("celebrate_b")
    b.run(4.0); b.shot("celebrate_c")
}
for (id, celebration, water) in [("16", "bow2", "flat"), ("3", "dab", "mayhem")] {
    var c = WaterRaceConfig(); c.winner = id; c.celebration = celebration; c.water = water
    let w = Take("win\(id)_\(water)", c)
    w.run(1); w.toFinish()
    if w.order.first != Int(id) { print("WRONG WINNER: wanted \(id), got \(w.order)"); failed = true }
    w.run(5.6); w.shot("a")
}

// the fixed cameras, mid-race
for cam in ["chase", "onboard", "side", "heli", "blimp", "helmet", "top", "marquee"] {
    var c = WaterRaceConfig(); c.camera = cam; c.follow = "16"; c.board = cam != "blimp"
    let k = Take("cam_\(cam)", c)
    k.run(1); k.skip(40, settle: 2.5); k.shot("a")
}
// wakes and spray on flat water, close up
for cam in ["chase", "side", "orbit"] {
    var c = WaterRaceConfig(); c.camera = cam; c.follow = "8"; c.water = "flat"
    let k = Take("flat_\(cam)", c)
    k.run(1); k.skip(30, settle: 3); k.shot("a")
}
print(failed ? "FAILED" : "DONE")
exit(failed ? 1 : 0)
