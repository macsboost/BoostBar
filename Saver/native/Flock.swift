import AppKit
import SceneKit
import simd

/// Options shared by all three screen savers (from BoostBar ▸ Settings ▸ Screen Saver or the Options sheet).
struct SaverConfig {
    var liveries: [String] = []
    var count = 7
    var speed = 1.0
    var flapSpeed = 1.0
    var stunts = true
    var stars = true
    /// Flying Cars: a blue daytime sky with puffy clouds drifting by (after the classic After Dark look) instead of space.
    var clouds = false
    /// Starships: a red roadster with a spacesuited driver tumbling along among the ships, wheels spinning.
    var roadster = false
    /// …flying level along with the ships (bobbing, banking and doing stunts like them) instead of tumbling.
    var roadsterStable = false
    /// Starships: now and then one ship passes right in front of the camera, about as long as the view is wide.
    var closeEncounter = false
    var oxidation = 0.35
    var tilt: Double? = nil
    /// Flock angle in degrees (0 = right, 90 = up): the direction the flock flies across the screen. nil = the
    /// classic down-left (~207.5°).
    var heading: Double? = nil
    /// Flying Cars and Starships: Z-axis angle in degrees, how far the flight path is turned out of the screen.
    /// nil or 0 = the classic sideways flight; up to +90 they fly toward the viewer, down to -90 away.
    var approach: Double? = nil
    /// Starlink: fly in two crossing sets of orbital lanes (ascending and descending passes) — an X pattern.
    var crossing = false
    /// Starlink: red laser links between nearby satellites, make-before-break, from the four corner terminals.
    var lasers = false
    /// Flying Cars: Santa at the controls; Starships: a Santa hat on the roadster's driver. "auto" is December only,
    /// "on" is all year. (The models carry him as a node named Santa: tools/santa_glb.py.)
    var santa = "auto"
    var santaGlassTest = 0   // TEMP: canopy treatments to compare in the preview
    var santaOn: Bool { santa == "on" || (santa != "off" && Calendar.current.component(.month, from: Date()) == 12) }
}

/// BoostBar's Flying Bread screen savers, drawn natively with SceneKit (Metal): the same flock, stunts, bumping,
/// flapping and oxidation as the web version (Saver/src/saver.js), which stays for BoostBar's own Preview window.
final class Flock: NSObject, SCNSceneRendererDelegate {
    enum Kind: String { case cars, starships, starlink }

    let kind: Kind
    let cfg: SaverConfig
    let scene = SCNScene()
    let camera = SCNNode()
    private(set) var error: String?
    private var craft: [Craft] = []
    private var lastTime: TimeInterval?
    private var clock: TimeInterval = 0
    private var aspect: Float = 16.0 / 10.0
    var paused = false

    /// The classic heading, down and to the left like the flying bread.
    static let defaultHeading: Double = atan2(-0.52, -1) * 180 / .pi + 360
    /// Direction of travel from the flock angle; straight up or down is nudged a hair sideways so "look along the
    /// path" stays well defined.
    private lazy var dir: SIMD3<Float> = {
        let a = (cfg.heading ?? Self.defaultHeading) * .pi / 180
        var x = Float(cos(a)); let y = Float(sin(a))
        if abs(x) < 0.03 { x = x < 0 ? -0.03 : 0.03 }
        return simd_normalize(SIMD3(x, y, 0))
    }()
    /// How far the flock angle turns all the traffic from the default (used for the Starlink lanes).
    private var rot: Float { Float(((cfg.heading ?? Self.defaultHeading) - Self.defaultHeading) * .pi / 180) }
    private func rot2(_ x: Float, _ y: Float) -> SIMD3<Float> {
        let c: Float = cos(rot), s: Float = sin(rot)
        let rx: Float = x * c - y * s
        let ry: Float = x * s + y * c
        return simd_normalize(SIMD3<Float>(rx, ry, 0))
    }
    private var perp: SIMD3<Float> { SIMD3(-dir.y, dir.x, 0) }
    /// The Z-axis angle in radians (0 = sideways, + toward the viewer, − away); Starlink always flies sideways.
    private var app: Float {
        guard kind != .starlink, let a = cfg.approach, a.isFinite else { return 0 }
        return Float(max(-90, min(90, a)) * .pi / 180)
    }
    private var deep: Bool { abs(app) > 1e-4 }
    /// The direction the craft actually fly: `dir` turned out of the screen by the Z-axis angle (= dir at 0).
    private lazy var vel: SIMD3<Float> = {
        let a: Float = app
        let c: Float = cos(a), s: Float = sin(a)
        return simd_normalize(SIMD3<Float>(dir.x * c, dir.y * c, s))
    }()
    /// Half the view box (plus margins) along the flight direction and across it.
    private func alongHalf(_ w: Float, _ h: Float) -> Float { abs(dir.x) * w + abs(dir.y) * h }
    private func acrossHalf(_ w: Float, _ h: Float) -> Float { abs(perp.x) * w + abs(perp.y) * h }
    /// Past the downstream edge (or drifted far out to the side).
    private func offDownstream(_ x: Float, _ y: Float, _ w: Float, _ h: Float) -> Bool {
        let along: Float = x * dir.x + y * dir.y
        let side: Float = x * perp.x + y * perp.y
        return along > alongHalf(w, h) || abs(side) > acrossHalf(w, h) + 6
    }
    /// A point just past the upstream edge, anywhere across the flock's path.
    private func upstreamPoint(_ w: Float, _ h: Float, spread: Float) -> SIMD2<Float> {
        let u: Float = Float.random(in: -1...1) * acrossHalf(w, h) * spread
        let a: Float = alongHalf(w, h)
        let x: Float = perp.x * u - dir.x * a
        let y: Float = perp.y * u - dir.y * a
        return SIMD2(x, y)
    }
    private var lat: SIMD3<Float> { simd_normalize(perp * 0.45 + SIMD3(0, 0, 0.9)) }
    private let fov: Float = 28
    /// The roll eases off as the path turns into the screen: head-on, a craft flies level.
    private var tilt: Float {
        let roll = Float((cfg.tilt ?? (kind == .starlink ? -66 : kind == .starships ? -11.5 : -32)) * .pi / 180)
        let level: Float = cos(app)
        return roll * level
    }

    init(kind: Kind, cfg: SaverConfig, resources: URL) {
        self.kind = kind
        self.cfg = cfg
        super.init()
        setUpStage()
        do { try build(resources) } catch { self.error = "\(error)" }
    }

    func setAspect(_ a: CGFloat) { if a > 0 { aspect = Float(a) } }

    private var closeupZ: Float?

    /// For the CI check: park the first craft in front of the camera and hide the rest.
    /// For the CI check: show only the roadster, parked in front of the camera.
    func roadsterCloseup(distance: Float) {
        closeupZ = 52 - distance
        for c in craft {
            c.closeAt = .greatestFiniteMagnitude
            c.g.isHidden = !c.roadster
            if c.roadster { c.x = 0; c.y = 0; c.z = 52 - distance; c.speed = 0; c.tumbleRate = 0.25; c.tumbleAxis = SIMD3(0, 1, 0); c.phase = 0.9 }
        }
    }

    func closeup(distance: Float = 30, deploy: Float? = nil) {
        closeupZ = 52 - distance
        if let d = deploy, let c = craft.first { c.dep = d; c.depStarted = false }
        for (i, c) in craft.enumerated() {
            c.closeAt = .greatestFiniteMagnitude
            c.g.isHidden = i > 0
            if i == 0 { c.x = 0; c.y = 0; c.z = 52 - distance; c.speed = 0; c.man = nil; c.next = .greatestFiniteMagnitude; c.inchPh = 0 }
        }
    }

    // MARK: stage

    private func setUpStage() {
        scene.background.contents = NSColor.black
        let cam = SCNCamera()
        cam.fieldOfView = CGFloat(fov)
        cam.projectionDirection = .vertical
        cam.zNear = 1
        cam.zFar = 400
        cam.wantsHDR = true
        cam.wantsExposureAdaptation = false
        let exposure: Float = kind == .starships ? 0.85 : kind == .starlink ? 0.9 : 1.35
        cam.exposureOffset = CGFloat(log2(exposure))
        cam.bloomIntensity = 0
        camera.camera = cam
        camera.simdPosition = SIMD3(0, 0, 52)
        scene.rootNode.addChildNode(camera)

        // sky / ground fill (three.js HemisphereLight ≈ ambient) + a sun + a coloured rim
        let amb = SCNLight(); amb.type = .ambient; amb.intensity = 520
        amb.color = NSColor(calibratedRed: 0.85, green: 0.9, blue: 0.85, alpha: 1)
        let a = SCNNode(); a.light = amb; scene.rootNode.addChildNode(a)
        let sun = SCNLight(); sun.type = .directional; sun.intensity = 2100
        let s = SCNNode(); s.light = sun; s.simdPosition = SIMD3(-30, 40, 60); s.simdLook(at: .zero)
        scene.rootNode.addChildNode(s)
        let rim = SCNLight(); rim.type = .directional
        rim.intensity = kind == .cars ? 450 : 650
        rim.color = kind == .starships ? NSColor(calibratedRed: 1, green: 0.69, blue: 0.44, alpha: 1)
            : kind == .starlink ? NSColor(calibratedRed: 0.53, green: 0.67, blue: 1, alpha: 1)
            : NSColor(calibratedRed: 0.53, green: 1, blue: 0.4, alpha: 1)
        let r = SCNNode(); r.light = rim; r.simdPosition = SIMD3(40, -20, -30); r.simdLook(at: .zero)
        scene.rootNode.addChildNode(r)
        if kind == .starships {
            scene.lightingEnvironment.contents = studioEnvironment()
            scene.lightingEnvironment.intensity = 1.6
        }

        if kind == .cars && cfg.clouds { makeSky() }
        if cfg.stars && !(kind == .cars && cfg.clouds) {
            var pts: [Float] = []
            for _ in 0..<500 {
                pts += [Float.random(in: -150...150), Float.random(in: -100...100), -120 - Float.random(in: 0...60)]
            }
            let src = SCNGeometrySource(data: pts.withUnsafeBufferPointer { Data(buffer: $0) }, semantic: .vertex, vectorCount: 500,
                                        usesFloatComponents: true, componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0, dataStride: 12)
            let idx = (0..<UInt32(500)).map { $0 }
            let el = SCNGeometryElement(data: idx.withUnsafeBufferPointer { Data(buffer: $0) }, primitiveType: .point,
                                        primitiveCount: 500, bytesPerIndex: 4)
            el.pointSize = 1.4
            el.minimumPointScreenSpaceRadius = 0.6
            el.maximumPointScreenSpaceRadius = 1.4
            let g = SCNGeometry(sources: [src], elements: [el])
            let m = SCNMaterial(); m.lightingModel = .constant
            m.diffuse.contents = NSColor(calibratedRed: 0.53, green: 0.6, blue: 0.67, alpha: 1)
            g.materials = [m]
            scene.rootNode.addChildNode(SCNNode(geometry: g))
        }
    }

    // MARK: clouds

    private struct Cloud { let node: SCNNode; var x: Float, y: Float, z: Float, w: Float, h: Float, v: Float }
    private var clouds: [Cloud] = []

    /// Sky gradient behind everything and a field of soft cumulus clouds at many depths, some in front of the cars.
    private func makeSky() {
        // the background is an equirectangular map; the camera's 28° view only sees a band around the horizon,
        // so the gradient is packed into that band: deeper blue above, paler toward the bottom
        let sw = 64, sh = 512
        let sky = CGContext(data: nil, width: sw, height: sh, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let grad = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [
            CGColor(srgbRed: 0.46, green: 0.64, blue: 0.84, alpha: 1),
            CGColor(srgbRed: 0.40, green: 0.60, blue: 0.84, alpha: 1),
            CGColor(srgbRed: 0.22, green: 0.42, blue: 0.74, alpha: 1),
            CGColor(srgbRed: 0.14, green: 0.30, blue: 0.62, alpha: 1),
        ] as CFArray, locations: [0, 0.42, 0.58, 1])!
        sky.drawLinearGradient(grad, start: .zero, end: CGPoint(x: 0, y: sh), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        scene.background.contents = sky.makeImage()
        let tex = (0..<4).map { cloudImage(seed: $0) }
        for i in 0..<12 {
            let z = Float.random(in: -95...14)
            let w = Float.random(in: 16...40) * (z > 0 ? 0.7 : 1), h = w * 0.5
            let p = SCNPlane(width: CGFloat(w), height: CGFloat(h))
            let m = SCNMaterial()
            m.lightingModel = .constant
            m.diffuse.contents = tex[i % tex.count]
            m.writesToDepthBuffer = false
            m.isDoubleSided = true
            // nearer clouds are a touch more see-through so they don't blot out the cars passing behind
            m.transparency = CGFloat(z > 0 ? 0.68 : 0.95)
            p.materials = [m]
            let n = SCNNode(geometry: p)
            n.renderingOrder = 1000 + Int((z + 100) * 10)        // far ones first
            n.castsShadow = false
            scene.rootNode.addChildNode(n)
            let (vw, vh) = viewHalf(z)
            var c = Cloud(node: n, x: .random(in: -vw...vw) * 1.2, y: .random(in: -vh...vh) * 1.1, z: z, w: w, h: h,
                          v: .random(in: 1.0...2.2))
            n.simdPosition = SIMD3(c.x, c.y, c.z)
            c.node.simdPosition = n.simdPosition
            clouds.append(c)
        }
    }

    /// One puffy cumulus: overlapping soft puffs above a flat base, sunlit white on top, blue-grey underneath.
    private func cloudImage(seed: Int) -> CGImage {
        let W = 256, H = 128
        var rng = SystemRandomNumberGenerator()
        _ = seed
        var puffs: [(x: Float, y: Float, r: Float)] = []
        let n = 13 + Int.random(in: 0...6, using: &rng)
        let base: Float = 34
        for k in 0..<n {
            let u = (Float(k) + .random(in: 0...0.8)) / Float(n)
            let x = 30 + u * 196
            let mid = 1 - abs(u - 0.5) * 2                            // bigger in the middle
            let r = 10 + 22 * mid + .random(in: 0...9)
            puffs.append((x, base + r * .random(in: 0.35...0.8), r))
        }
        var px = [UInt8](repeating: 0, count: W * H * 4)
        func smooth(_ a: Float, _ b: Float, _ x: Float) -> Float { let t = max(0, min(1, (x - a) / (b - a))); return t * t * (3 - 2 * t) }
        for yy in 0..<H {
            let y = Float(H - 1 - yy)                                   // up
            for x in 0..<W {
                var d: Float = 0
                for p in puffs {
                    let dx = Float(x) - p.x, dy = y - p.y
                    d += exp(-(dx * dx + dy * dy) / (p.r * p.r))
                }
                var a = smooth(0.32, 0.75, d) * smooth(base - 5, base + 7, y)
                a *= smooth(0, 14, Float(x)) * smooth(0, 14, Float(W - 1 - x)) * smooth(0, 6, Float(H - 1) - y)
                if a <= 0.002 { continue }
                let lit = smooth(base, base + 50, y) * 0.75 + smooth(0.5, 1.6, d) * 0.25
                let R = 0.70 + 0.30 * lit, G = 0.76 + 0.24 * lit, B = 0.86 + 0.14 * lit
                let i = (yy * W + x) * 4
                px[i] = UInt8(R * a * 255); px[i + 1] = UInt8(G * a * 255); px[i + 2] = UInt8(B * a * 255); px[i + 3] = UInt8(a * 255)
            }
        }
        let ctx = CGContext(data: &px, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return ctx.makeImage()!
    }

    /// Clouds drift slowly down-left with the flock; one gone off the bottom or left comes back in from the top or right.
    private func driftClouds(_ dt: Float) {
        for k in clouds.indices {
            var c = clouds[k]
            c.x += dir.x * c.v * Float(cfg.speed) * dt
            c.y += dir.y * c.v * Float(cfg.speed) * dt
            let (w, h) = viewHalf(c.z)
            if offDownstream(c.x, c.y, w + c.w * 0.6, h + c.h * 0.7) {
                let p = upstreamPoint(w + c.w * 0.6, h + c.h * 0.7, spread: 1.1)
                c.x = p.x; c.y = p.y
            }
            c.node.simdPosition = SIMD3(c.x, c.y, c.z)
            clouds[k] = c
        }
    }

    // MARK: craft

    final class Craft {
        let g = SCNNode()
        var fans: [(node: SCNNode, q0: simd_quatf, sg: Float, rate: Float)] = []
        var flaps: [(node: SCNNode, q0: simd_quatf, s: Float, fwd: Bool)] = []
        var wings: [(node: SCNNode, q0: simd_quatf, s: Float, i: Int, n: Int)] = []
        var links: [(node: SCNNode, q0: simd_quatf, s: Float)] = []
        var plume: SCNNode?, core: SCNNode?
        /// Starlink "deploying": arrays start fan-folded on the bus, unfold straight up, lay flat, then flap.
        var deploys = false, dep: Float = 0, depStarted = false
        var x: Float = 0, y: Float = 0, z: Float = 0, speed: Float = 8, phase: Float = 0
        /// Direction of travel (crossing mode gives each lane its own), lane index, and a counter bumped on respawn.
        var d = simd_normalize(SIMD3<Float>(-1, -0.52, 0)), lane = -1, gen = 0, lvl = -1
        var terminals: [SCNNode] = []
        /// Starlink V1.5: its single array is a chain of segments that arches and stretches like an inchworm.
        var inch: [(node: SCNNode, q0: simd_quatf, i: Int, n: Int)] = [], inchPh: Float = 0, inchL: Float = -1
        /// The roadster: wheels spinning about their axles, and a slow tumble about a random axis.
        var wheels: [(node: SCNNode, q0: simd_quatf)] = [], roadster = false
        /// Close encounter: a ship kept out of sight until its next pass right in front of the camera.
        var close = false, closeOn = false, closeAt: TimeInterval = 0
        var tumbleAxis = SIMD3<Float>(0, 1, 0), tumbleRate: Float = 0.3
        var kx: Float = 0, ky: Float = 0, kz: Float = 0, wob: Float = 0
        var spin: Float = .random(in: 0...10), flapRate: Float = 1
        var man: Stunt?
        var next: TimeInterval = 0
    }

    struct Stunt { enum T { case roll, veer, alt }; let type: T; let t0: TimeInterval; let dur: Double; let dirn: Float; let amp: Float }

    private func build(_ res: URL) throws {
        let n = max(1, min(kind == .starlink ? 69 : 20, cfg.count))
        switch kind {
        case .cars:
            let all = ["macsboost", "yonder", "xxone"]
            var ids = cfg.liveries.filter(all.contains)
            if ids.isEmpty { ids = all }
            var tpl: [String: SCNNode] = [:]
            for id in ids {
                let root = try GLB.load(res.appendingPathComponent("X1_\(id).glb")).root
                root.childNode(withName: "Santa", recursively: true)?.isHidden = !cfg.santaOn   // Santa flies them in December
                if cfg.santaOn {   // …under clearer glass, so he can be seen at the controls
                    let canopy = root.childNode(withName: "Canopy", recursively: true)
                    print("santa canopy:", canopy?.name ?? "none", canopy?.geometry?.materials.map { "\($0.name ?? "?") t=\($0.transparency)" } ?? [], "santa:", root.childNode(withName: "Santa", recursively: true)?.childNodes.count ?? -1)
                    switch cfg.santaGlassTest {
                    case 1: canopy?.isHidden = true
                    case 2: canopy?.geometry?.materials.forEach { m in
                        m.transparency = 0.2; m.metalness.contents = NSNumber(value: 0); m.roughness.contents = NSNumber(value: 0.3)
                        m.diffuse.contents = NSColor(srgbRed: 0.05, green: 0.07, blue: 0.1, alpha: 1) }
                    case 3: canopy?.geometry?.materials.forEach { m in m.lightingModel = .constant; m.transparency = 0.15 }
                    default: canopy?.geometry?.materials.forEach { $0.transparency = 0.2 }
                    }
                }
                tpl[id] = root
            }
            for i in 0..<n {
                let c = Craft()
                let root = tpl[ids[i % ids.count]]!.clone()
                c.g.addChildNode(root)
                root.enumerateHierarchy { o, _ in
                    guard let name = o.name else { return }
                    if name.hasPrefix("Rotor_"), !name.contains("__decal") {
                        let up = ["FL_Upper", "FR_Lower", "RR_Upper", "RL_Lower"].contains { name.contains($0) }
                        c.fans.append((o, o.simdOrientation, up ? 1 : -1, 34))
                    } else if name.hasPrefix("Thruster_Fan_"), !name.contains("__decal") {
                        c.fans.append((o, o.simdOrientation, name.hasSuffix("L") ? 1 : -1, 40))
                    }
                }
                add(c)
            }
        case .starships:
            let m = try GLB.load(res.appendingPathComponent("Starship.glb"))
            guard let ship = m.root.childNode(withName: "ship", recursively: true) else { throw GLBError.badFile("no ship node") }
            let b = ship.deepBounds() ?? (SIMD3(0, 0, 0), SIMD3(0, 1, 0))
            let mid = (b.min + b.max) / 2
            ship.removeFromParentNode()
            ship.simdPosition -= mid
            // brushed steel, and the oxidation shader on the hull's heat shield
            ship.enumerateHierarchy { o, _ in
                for mat in o.geometry?.materials ?? [] {
                    mat.isDoubleSided = true
                    if mat.name == "steel" {
                        mat.metalness.contents = 0.92; mat.roughness.contents = 0.26
                        mat.diffuse.contents = NSColor(srgbRed: 0.80, green: 0.81, blue: 0.83, alpha: 1)
                    }
                }
            }
            // the hull's own copy of the tile material (the flaps share the original and stay unburnt)
            for o in [ship] + ship.childNodes where o === ship || o.name?.hasPrefix("ship_") == true {
                guard let g = o.geometry else { continue }
                g.materials = g.materials.map { mat in
                    guard mat.name == "tile" || mat.name == "steel", let own = mat.copy() as? SCNMaterial else { return mat }
                    if mat.name == "tile" { oxidise(own, y0: b.min.y, y1: b.max.y) } else { stainless(own, y0: b.min.y, y1: b.max.y) }
                    return own
                }
            }
            let scale: Float = 0.19
            let pivot = SCNNode()
            pivot.simdEulerAngles = SIMD3(.pi / 2, 0, 0)    // nose (+y) → +z, heat shield (+z) → down
            pivot.simdScale = SIMD3(repeating: scale)
            pivot.addChildNode(ship)
            let tpl = SCNNode()
            tpl.addChildNode(pivot)
            let tail = (b.min.y - mid.y) * scale
            shipLength = (b.max.y - b.min.y) * scale
            for i in 0..<(n + (cfg.closeEncounter ? 1 : 0)) {
                let c = Craft()
                let root = tpl.clone()
                c.g.addChildNode(root)
                root.enumerateHierarchy { o, _ in
                    guard let name = o.name, let e = m.extras[name], let kind = e["flap"] as? String else { return }
                    c.flaps.append((o, o.simdOrientation, Float(e["s"] as? Double ?? 1), kind == "fwd"))
                }
                let plume = exhaust(length: plumeLength, width: 1.25)
                plume.simdPosition = SIMD3(0, 0, tail + 0.05)
                let core = glow(inner: NSColor(srgbRed: 0.9, green: 0.94, blue: 1, alpha: 0.9), outer: NSColor(srgbRed: 0.47, green: 0.63, blue: 1, alpha: 0.35), size: 1.0)
                core.simdPosition = SIMD3(0, 0, tail - 0.1)
                root.addChildNode(plume); root.addChildNode(core)
                c.plume = plume; c.core = core
                c.flapRate = 5.2 + .random(in: 0...2.2)
                if i == n {
                    // the close-encounter ship waits off stage
                    c.close = true; c.closeAt = clock + .random(in: 45...120)
                    c.flapRate = 4.4
                    c.g.isHidden = true; c.z = closeZ; c.x = 0; c.y = 1000
                    scene.rootNode.addChildNode(c.g); craft.append(c)
                    continue
                }
                add(c)
            }
            if cfg.roadster { try addRoadster(res) }
        case .starlink:
            let m = try GLB.load(res.appendingPathComponent("Starlink.glb"))
            var want = cfg.liveries.map { $0.uppercased() }.filter { $0 == "V2" || $0 == "V3" || $0 == "DEPLOY" || $0 == "V15" }
            if want.isEmpty { want = ["V2", "V3", "DEPLOY"] }
            var tpl: [String: SCNNode] = [:]
            for kindName in want {
                let name = kindName == "DEPLOY" ? "V3" : kindName      // the deploying one is a V3, fresh off Starship
                if tpl[name] != nil { continue }
                guard let sat = m.root.childNode(withName: name, recursively: true) else { continue }
                sat.removeFromParentNode()
                sat.enumerateHierarchy { o, _ in o.geometry?.materials.forEach { $0.isDoubleSided = true } }
                let pivot = SCNNode(); pivot.simdScale = SIMD3(repeating: name == "V15" ? Self.inchScale : 0.4); pivot.addChildNode(sat)
                let root = SCNNode(); root.addChildNode(pivot)
                tpl[name] = root
            }
            let have = want.filter { tpl[$0 == "DEPLOY" ? "V3" : $0] != nil }
            guard !have.isEmpty else { throw GLBError.badFile("no satellites in Starlink.glb") }
            for i in 0..<n {
                let c = Craft()
                let pick = have[i % have.count]
                c.deploys = pick == "DEPLOY"
                let root = tpl[pick == "DEPLOY" ? "V3" : pick]!.clone()
                c.g.addChildNode(root)
                root.enumerateHierarchy { o, _ in
                    guard let name = o.name, let e = m.extras[name] else { return }
                    if let l = e["link"] as? String { c.links.append((o, o.simdOrientation, l == "R" ? 1 : -1)); return }
                    if e["laser"] != nil { c.terminals.append(o); return }
                    if let k = e["inch"] as? Int { c.inch.append((o, o.simdOrientation, k, e["n"] as? Int ?? 8)); return }
                    guard let w = e["wing"] as? String else { return }
                    c.wings.append((o, o.simdOrientation, w == "R" ? 1 : -1, e["i"] as? Int ?? 0, e["n"] as? Int ?? 1))
                }
                c.flapRate = 3.6 + .random(in: 0...1.6)
                c.terminals.sort { ($0.name ?? "") < ($1.name ?? "") }
                c.inchPh = .random(in: 0...(2 * .pi))
                add(c)
            }
            if cfg.crossing { makeLanes() }
            if cfg.lasers { makeBeamParts() }
        }
    }

    // MARK: crossing lanes

    /// One orbital lane across the screen: a straight line (direction d, sideways offset `off` as a fraction of the
    /// view) at depth z, all its satellites at one speed so they keep their spacing, like a string of Starlinks.
    private struct Lane { var d: SIMD3<Float>; var leg: Int; var off: Float; var z: Float; var speed: Float }
    /// Crossing orbits: each pass (leg) has its own altitude band, 50% deeper than before 1.3.76.
    private static let legZ: [(Float, Float)] = [(-12, 3), (-40, -25)]
    private var lanes: [Lane] = []

    private func laneLength(_ l: Lane) -> Float {
        let (w, h) = viewHalf(l.z)
        return (w * w + h * h).squareRoot() + 24
    }

    private func lanePoint(_ l: Lane, _ s: Float) -> SIMD2<Float> {
        let (_, h) = viewHalf(l.z)
        let k: Float = l.off * h
        let p = SIMD2<Float>(-l.d.y * k, l.d.x * k)
        return p + SIMD2<Float>(l.d.x * s, l.d.y * s)
    }

    private func makeLanes() {
        // ascending and descending passes cross on screen: half the lanes head down-left, half up-left
        // (turned with the flock angle; at the default they head down-left and up-left)
        let a = rot2(-1, -0.62), b = rot2(-1, 0.62)
        let perDir = max(1, min(6, Int((Double(craft.count) / 3).rounded())))
        for (k, d) in [a, b].enumerated() {
            // each leg at its own altitude band, its lanes spread evenly through it (no two lanes at one depth)
            let (lo, hi) = Self.legZ[k]
            let span: Float = hi - lo - 2, nf = Float(perDir)
            var depths: [Float] = []
            for i in 0..<perDir {
                let f: Float = (Float(i) + 0.5) / nf
                depths.append(lo + 1 + f * span)
            }
            depths.shuffle()
            for i in 0..<perDir {
                var off: Float = Float.random(in: -0.25...0.25)
                if perDir > 1 {
                    let f: Float = Float(i) / Float(perDir - 1)
                    off = (f * 2 - 1) * 0.8 + Float.random(in: -0.06...0.06)
                }
                let speed: Float = (6 + Float.random(in: 0...3)) * Float(cfg.speed)
                lanes.append(Lane(d: d, leg: k, off: off, z: depths[i], speed: speed))
            }
        }
        lanes.shuffle()
        var members: [[Craft]] = Array(repeating: [], count: lanes.count)
        // V2s and V3s round-robin over all the lanes; V1.5s alternate between the two legs of the X
        let legLanes = [lanes.indices.filter { lanes[$0].leg == 0 }, lanes.indices.filter { lanes[$0].leg == 1 }]
        var others = 0, v15 = 0
        for c in craft {
            if c.inch.isEmpty { members[others % lanes.count].append(c); others += 1 }
            else { let leg = legLanes[v15 % 2]; members[leg[(v15 / 2) % leg.count]].append(c); v15 += 1 }
        }
        for (li, group) in members.enumerated() {
            let l = lanes[li], L = laneLength(l)
            for (k, c) in group.enumerated() {
                c.lane = li
                c.d = l.d
                c.z = layerZ(c, l.z)
                c.speed = l.speed
                let s = -L + 2 * L * (Float(k) + .random(in: 0...0.35)) / Float(group.count)
                let p = lanePoint(l, s)
                c.x = p.x; c.y = p.y
            }
        }
    }

    /// Back to the start of its lane, off the right-hand edge.
    private func relane(_ c: Craft) {
        let l = lanes[c.lane]
        let p = lanePoint(l, -laneLength(l))
        c.x = p.x; c.y = p.y; c.z = layerZ(c, l.z)
        c.phase = .random(in: 0...(2 * .pi))
        c.dep = 0; c.depStarted = false
        c.man = nil
        c.kx = 0; c.ky = 0; c.kz = 0; c.wob = 0
        c.next = clock + 2 + .random(in: 0...9)
        c.gen += 1
    }

    // MARK: laser links

    /// A red optical link between two nodes of the mesh: satellites on screen (their corner terminals) or unseen
    /// satellites just off screen ("ghosts", which carry the mesh out past the edges). It grows from one end to the
    /// other when it's made and fades when it's dropped; a link is only dropped once both ends hold another (make
    /// before break), or when it's stretched far out of range.
    private final class Beam {
        let a: Int, b: Int, ta: Int, tb: Int, ga: Int, gb: Int
        let root = SCNNode(), line: SCNNode, endA: SCNNode, endB: SCNNode
        var grow: Float = 0, fade: Float = 1, dying = false
        /// Last drawn ends; a ghost end that jumped away stays put while its beam fades.
        var lastA = SIMD3<Float>.zero, lastB = SIMD3<Float>.zero, holdA = false, holdB = false
        init(a: Int, b: Int, ta: Int, tb: Int, ga: Int, gb: Int, line: SCNNode, endA: SCNNode, endB: SCNNode) {
            self.a = a; self.b = b; self.ta = ta; self.tb = tb; self.ga = ga; self.gb = gb
            self.line = line; self.endA = endA; self.endB = endB
            root.addChildNode(line); root.addChildNode(endA); root.addChildNode(endB)
        }
    }
    /// An unseen satellite off screen: flies with the flock in the band just outside the view, and jumps back
    /// upstream (dropping its links) before it would come into view.
    private struct Ghost { var p: SIMD3<Float>; var v: SIMD3<Float>; var gen = 0 }
    private var ghosts: [Ghost] = []
    private var beams: [Beam] = []
    private var beamLine: SCNNode?, beamEnd: SCNNode?
    private let makeR: Float = 34, breakR: Float = 46, hardR: Float = 64

    private func makeBeamParts() {
        // a traveling shimmer: bright ripples run along every beam and the whole beam flickers a little
        let shimmerGeo = """
        #pragma varyings
        float3 wp;
        #pragma body
        out.wp = (scn_node.modelTransform * _geometry.position).xyz;
        """
        let shimmerFrag = """
        #pragma varyings
        float3 wp;
        #pragma body
        float t = scn_frame.time;
        float along = dot(in.wp, float3(0.83, 0.47, 0.31));
        float ripple = 0.55 + 0.45 * sin(along * 2.6 - t * 21.0) * sin(along * 0.7 + t * 5.3);
        float flick = 0.78 + 0.22 * sin(t * 37.0 + in.wp.x * 0.9) * sin(t * 11.0 + in.wp.y * 1.3);
        _output.color.rgb *= ripple * flick;
        _output.color.a *= ripple * flick;
        """
        func tube(_ r: CGFloat, _ color: NSColor) -> SCNNode {
            let g = SCNCylinder(radius: r, height: 1)
            g.radialSegmentCount = 10
            let m = SCNMaterial()
            m.lightingModel = .constant
            m.diffuse.contents = color
            m.blendMode = .add
            m.writesToDepthBuffer = false
            m.shaderModifiers = [.geometry: shimmerGeo, .fragment: shimmerFrag]
            g.materials = [m]
            let n = SCNNode(geometry: g)
            n.simdPosition = SIMD3(0, 0.5, 0)       // the unit tube runs from 0 to 1 along y
            n.renderingOrder = 20
            return n
        }
        let line = SCNNode()
        line.addChildNode(tube(0.04, NSColor(srgbRed: 1, green: 0.45, blue: 0.4, alpha: 0.55)))
        line.addChildNode(tube(0.12, NSColor(srgbRed: 1, green: 0.07, blue: 0.04, alpha: 0.3)))
        line.addChildNode(tube(0.3, NSColor(srgbRed: 1, green: 0.02, blue: 0.02, alpha: 0.09)))
        beamLine = line
        beamEnd = glow(inner: NSColor(srgbRed: 1, green: 0.7, blue: 0.65, alpha: 0.8), outer: NSColor(srgbRed: 1, green: 0.05, blue: 0.03, alpha: 0.35), size: 1.1)
        // ghosts: about one unseen satellite for every on-screen one, at least eight
        for _ in 0..<max(8, craft.count) {
            var g = Ghost(p: .zero, v: .zero)
            placeGhost(&g, anywhere: true)
            ghosts.append(g)
        }
    }

    /// Puts a ghost in the band just outside the view: anywhere around it at the start, otherwise upstream.
    private func placeGhost(_ g: inout Ghost, anywhere: Bool) {
        let d: SIMD3<Float> = lanes.isEmpty ? dir : lanes.randomElement()!.d
        let z = Float.random(in: -46...4)
        let (w, h) = viewHalf(z)
        let band: Float = 6 + .random(in: 0...34)
        var x: Float, y: Float
        if anywhere {
            switch Int.random(in: 0..<4) {
            case 0: x = w + band; y = .random(in: -1...1) * (h + 30)
            case 1: x = -w - band; y = .random(in: -1...1) * (h + 30)
            case 2: x = .random(in: -1...1) * (w + 30); y = h + band
            default: x = .random(in: -1...1) * (w + 30); y = -h - band
            }
        } else {
            // upstream of its own direction of travel, anywhere across the view's width
            let across: Float = abs(d.y) * w + abs(d.x) * h + 30
            let u: Float = Float.random(in: -1...1) * across
            let a: Float = abs(d.x) * w + abs(d.y) * h + band
            x = -d.y * u - d.x * a
            y = d.x * u - d.y * a
        }
        g.p = SIMD3(x, y, z)
        g.v = d * (6 + .random(in: 0...3)) * Float(cfg.speed)
        g.gen += 1
    }

    private func ready(_ c: Craft) -> Bool { !c.terminals.isEmpty && !(c.deploys && c.dep < 7.8) }

    private func updateLasers(_ dt: Float) {
        guard cfg.lasers, let lineT = beamLine, let endT = beamEnd else { return }
        let n = craft.count
        // move the ghosts; one about to come into view (or far gone) goes back upstream
        for k in ghosts.indices {
            ghosts[k].p += ghosts[k].v * dt
            let p = ghosts[k].p
            let (w, h) = viewHalf(p.z)
            let inside = abs(p.x) < w + 4 && abs(p.y) < h + 4
            let d = simd_normalize(ghosts[k].v)
            let along: Float = p.x * d.x + p.y * d.y, side: Float = p.y * d.x - p.x * d.y
            let alongMax: Float = abs(d.x) * w + abs(d.y) * h + 48, sideMax: Float = abs(d.y) * w + abs(d.x) * h + 48
            let gone = along > alongMax || abs(side) > sideMax
            if inside || gone { placeGhost(&ghosts[k], anywhere: false) }
        }
        // the mesh's nodes: satellites first, then ghosts
        func center(_ i: Int) -> SIMD3<Float> { i < n ? craft[i].g.simdPosition : ghosts[i - n].p }
        func gen(_ i: Int) -> Int { i < n ? craft[i].gen : ghosts[i - n].gen }
        func isReady(_ i: Int) -> Bool { i < n ? ready(craft[i]) : true }
        func end(_ i: Int, _ t: Int) -> SIMD3<Float> { i < n ? craft[i].terminals[t].simdWorldPosition : ghosts[i - n].p }
        let total = n + ghosts.count
        func cap(_ i: Int) -> Int { i < n ? craft[i].terminals.count : 4 }
        func holdsOther(_ i: Int, _ except: Beam) -> Bool {
            beams.contains { $0 !== except && !$0.dying && $0.grow >= 1 && ($0.a == i || $0.b == i) }
        }
        for bm in beams {
            if gen(bm.a) != bm.ga || gen(bm.b) != bm.gb {          // an end went off screen or jumped upstream
                if bm.a < n && gen(bm.a) != bm.ga || bm.b < n && gen(bm.b) != bm.gb { bm.fade = 0 }
                if gen(bm.a) != bm.ga { bm.holdA = true }
                if gen(bm.b) != bm.gb { bm.holdB = true }
                bm.dying = true
            }
            let d = simd_distance(bm.holdA ? bm.lastA : center(bm.a), bm.holdB ? bm.lastB : center(bm.b))
            if !bm.dying {
                if !isReady(bm.a) || !isReady(bm.b) || d > hardR { bm.dying = true }
                else if d > breakR, holdsOther(bm.a, bm), holdsOther(bm.b, bm) { bm.dying = true }
            }
            bm.grow = min(1, bm.grow + dt / 0.35)
            if bm.dying { bm.fade -= dt / 0.45 }
        }
        beams.removeAll { b in
            if b.fade <= 0 { b.root.removeFromParentNode(); return true }
            return false
        }
        func used(_ i: Int) -> Set<Int> {
            var s = Set<Int>()
            for b in beams where !(b.dying && b.fade < 0.5) {
                if b.a == i { s.insert(b.ta) }
                if b.b == i { s.insert(b.tb) }
            }
            return s
        }
        // make up to two new links a frame: the closest pairs in range that aren't linked and have free terminals
        for _ in 0..<2 {
            var best: (i: Int, j: Int, d: Float)?
            for i in 0..<total where isReady(i) {
                for j in (i + 1)..<max(i + 1, total) where isReady(j) {
                    let d = simd_distance(center(i), center(j))
                    guard d < makeR, d < (best?.d ?? .infinity) else { continue }
                    if beams.contains(where: { !$0.dying && (($0.a == i && $0.b == j) || ($0.a == j && $0.b == i)) }) { continue }
                    if used(i).count >= cap(i) || used(j).count >= cap(j) { continue }
                    best = (i, j, d)
                }
            }
            guard let p = best else { break }
            func pick(_ i: Int, toward: SIMD3<Float>) -> Int {
                let free = (0..<cap(i)).filter { !used(i).contains($0) }
                if i >= n { return free[0] }
                return free.min { simd_distance(end(i, $0), toward) < simd_distance(end(i, $1), toward) }!
            }
            let ta = pick(p.i, toward: center(p.j)), tb = pick(p.j, toward: center(p.i))
            let bm = Beam(a: p.i, b: p.j, ta: ta, tb: tb, ga: gen(p.i), gb: gen(p.j),
                          line: lineT.clone(), endA: endT.clone(), endB: endT.clone())
            scene.rootNode.addChildNode(bm.root)
            beams.append(bm)
        }
        // draw
        let up = SIMD3<Float>(0, 1, 0)
        for bm in beams {
            let pa = bm.holdA ? bm.lastA : end(bm.a, bm.ta), pb = bm.holdB ? bm.lastB : end(bm.b, bm.tb)
            bm.lastA = pa; bm.lastB = pb
            let v = (pb - pa) * bm.grow
            let len = max(1e-3, simd_length(v))
            bm.line.simdPosition = pa
            bm.line.simdOrientation = simd_quatf(from: up, to: v / len)
            bm.line.simdScale = SIMD3(1, len, 1)
            bm.endA.simdPosition = pa
            bm.endA.isHidden = bm.a >= n
            bm.endB.simdPosition = pa + v
            bm.endB.isHidden = bm.grow < 1 || bm.b >= n
            bm.root.opacity = CGFloat(max(0, bm.fade))
        }
    }

    private func add(_ c: Craft) {
        spawn(c, initial: true)
        scene.rootNode.addChildNode(c.g)
        craft.append(c)
    }

    private let plumeLength: Float = 5.4

    // MARK: close encounter

    private var shipLength: Float = 11.3
    /// The depth at which a ship is about 90% as long as the view is wide.
    private var closeZ: Float { 52 - (shipLength * 0.55 / aspect) / tan(fov * .pi / 360) }
    /// Room past the view's edge for the whole ship and its plume to be out of sight.
    private var closeMargin: Float { shipLength * 0.5 + plumeLength + 1.5 }

    /// For the CI check: start the close pass now.
    func closeEncounterNow() { for c in craft where c.close { c.closeAt = clock } }

    private func beginClose(_ c: Craft) {
        c.z = closeZ
        let (w, h) = viewHalf(c.z)
        let p = upstreamPoint(w + closeMargin, h + closeMargin, spread: 0.12)     // through the middle of the view
        c.x = p.x; c.y = p.y
        c.d = dir
        c.speed = (4.6 + .random(in: 0...1)) * Float(cfg.speed)        // unhurried: about six seconds on screen
        c.phase = .random(in: 0...(2 * .pi))
        c.kx = 0; c.ky = 0; c.kz = 0; c.wob = 0; c.man = nil
        c.closeOn = true
        c.g.isHidden = false
    }

    private func endClose(_ c: Craft, _ t: TimeInterval) {
        c.closeOn = false
        c.g.isHidden = true
        c.y = 1000
        c.closeAt = t + .random(in: 90...240)       // rarely
    }

    /// The Raptor exhaust: a long, translucent plume behind the tail (local -z), drawn on four crossed planes so it
    /// reads from any side — blue-white at the nozzles, shock diamonds, then a hot orange tail fading out.
    private func exhaust(length: Float, width: Float) -> SCNNode {
        let w = 256, h = 64
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        var px = [UInt8](repeating: 0, count: w * h * 4)
        func smooth(_ a: Float, _ b: Float, _ x: Float) -> Float { let t = max(0, min(1, (x - a) / (b - a))); return t * t * (3 - 2 * t) }
        for y in 0..<h {
            let v = abs(Float(y) / Float(h - 1) * 2 - 1)           // 0 on the axis, 1 at the plane's edge
            for x in 0..<w {
                let u = Float(x) / Float(w - 1)                       // 0 at the nozzles, 1 at the far end
                let radius = 0.42 + 0.5 * pow(u, 0.7)                 // the plume widens as it expands
                let r = v / radius
                if r >= 1 { continue }
                let across = pow(1 - r * r, 1.6)
                let coreW = max(0, 1 - r / max(0.05, 0.55 - 0.5 * u))
                let diamonds = u < 0.45 ? 0.5 + 0.5 * cos(u * 52) : 0
                let fade = (1 - smooth(0.55, 1, u)) * smooth(0, 0.02, u)
                // colour: blue-white core → pale violet → orange tail
                let hot = coreW * (1 - smooth(0.05, 0.5, u)) * (0.75 + 0.25 * Float(diamonds))
                var R = 1.0 * hot + (0.55 + 0.45 * smooth(0.15, 0.6, u)) * (1 - hot)
                var G = 1.0 * hot + (0.55 - 0.15 * smooth(0.15, 0.6, u)) * (1 - hot)
                var B = 1.0 * hot + (0.95 - 0.8 * smooth(0.1, 0.5, u)) * (1 - hot)
                let a = min(1, across * fade * (0.42 + 0.58 * hot) + 0.12 * Float(diamonds) * coreW * fade)
                R *= a; G *= a; B *= a                                  // premultiplied
                let i = ((h - 1 - y) * w + x) * 4
                px[i] = UInt8(min(255, R * 255)); px[i + 1] = UInt8(min(255, G * 255))
                px[i + 2] = UInt8(min(255, B * 255)); px[i + 3] = UInt8(min(255, a * 255))
            }
        }
        let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let img = ctx.makeImage()!
        let m = SCNMaterial()
        m.lightingModel = .constant
        m.diffuse.contents = img
        m.blendMode = .add
        m.writesToDepthBuffer = false
        m.isDoubleSided = true
        let node = SCNNode()
        for k in 0..<4 {
            let p = SCNPlane(width: CGFloat(length), height: CGFloat(width))
            p.materials = [m]
            let n = SCNNode(geometry: p)
            // plane x → -z (nozzles at the tail, the image's left edge), spun around the plume's axis
            n.simdOrientation = simd_quatf(angle: Float(k) * .pi / 4, axis: SIMD3(0, 0, 1)) * simd_quatf(angle: .pi / 2, axis: SIMD3(0, 1, 0))
            n.simdPosition = SIMD3(0, 0, -length / 2)
            n.renderingOrder = 10
            node.addChildNode(n)
        }
        return node
    }

    /// Stainless hull: ring welds every ~1.8 m, slight panel-to-panel tint, brushed streaks around the barrel.
    private func stainless(_ m: SCNMaterial, y0: Float, y1: Float) {
        m.shaderModifiers = [
            .geometry: """
            #pragma varyings
            float3 stPos;
            #pragma body
            out.stPos = _geometry.position.xyz;
            """,
            .surface: """
            float stH(float2 p) { return fract(sin(dot(p, float2(41.7, 289.3))) * 23758.5453); }
            float stN(float2 p) {
              float2 i = floor(p);
              float2 f = fract(p);
              float2 u = f * f * (3.0 - 2.0 * f);
              return mix(mix(stH(i), stH(i + float2(1, 0)), u.x), mix(stH(i + float2(0, 1)), stH(i + float2(1, 1)), u.x), u.y);
            }
            #pragma arguments
            float uY0;
            float uY1;
            #pragma varyings
            float3 stPos;
            #pragma body
            float t = clamp((in.stPos.y - uY0) / (uY1 - uY0), 0.0, 1.0);
            float r = t * 27.0;
            float id = floor(r);
            float f = fract(r);
            float seam = smoothstep(0.0, 0.025, f) * smoothstep(1.0, 0.975, f);
            float ang = atan2(in.stPos.z, in.stPos.x);
            float brush = stN(float2(ang * 90.0, r * 1.5)) * 0.6 + stN(float2(ang * 260.0, r * 4.0)) * 0.4;
            float tint = 0.94 + 0.09 * stH(float2(id, 3.0));
            _surface.diffuse.rgb *= tint * mix(0.6, 1.0, seam) * (0.94 + 0.1 * brush);
            _surface.metalness = 0.95;
            _surface.roughness = 0.17 + 0.16 * brush + 0.3 * (1.0 - seam);
            """,
        ]
        m.setValue(NSNumber(value: y0), forKey: "uY0")
        m.setValue(NSNumber(value: y1), forKey: "uY1")
    }

    /// Studio-style reflection environment so the stainless steel has something to mirror.
    private func studioEnvironment() -> CGImage {
        let w = 512, h = 256
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let grad = CGGradient(colorsSpace: nil, colors: [
            CGColor(srgbRed: 0.02, green: 0.025, blue: 0.035, alpha: 1),      // below
            CGColor(srgbRed: 0.16, green: 0.17, blue: 0.19, alpha: 1),        // horizon
            CGColor(srgbRed: 0.42, green: 0.45, blue: 0.5, alpha: 1),         // sky
        ] as CFArray, locations: [0, 0.5, 1])!
        ctx.drawLinearGradient(grad, start: .zero, end: CGPoint(x: 0, y: h), options: [])
        // soft boxes: the sun side and a long top strip
        for (x, y, bw, bh, k) in [(90, 175, 120, 50, 0.95), (330, 205, 160, 22, 0.7), (420, 120, 40, 40, 0.5)] as [(Int, Int, Int, Int, CGFloat)] {
            ctx.setFillColor(CGColor(srgbRed: k, green: k, blue: k * 0.97, alpha: 1))
            ctx.fill(CGRect(x: x, y: y, width: bw, height: bh))
        }
        return ctx.makeImage()!
    }

    /// A camera-facing additive glow (the Raptors).
    private func glow(inner: NSColor, outer: NSColor, size: CGFloat) -> SCNNode {
        let px = 64
        let img = NSImage(size: NSSize(width: px, height: px), flipped: false) { r in
            NSGradient(colorsAndLocations: (inner, 0), (inner.withAlphaComponent(0.8), 0.12), (outer, 0.35), (outer.withAlphaComponent(0), 1))?
                .draw(in: NSBezierPath(ovalIn: r), relativeCenterPosition: .zero)
            return true
        }
        let p = SCNPlane(width: size, height: size)
        let m = SCNMaterial()
        m.lightingModel = .constant
        m.diffuse.contents = img
        m.blendMode = .add
        m.writesToDepthBuffer = false
        m.isDoubleSided = true
        p.materials = [m]
        let n = SCNNode(geometry: p)
        n.constraints = [SCNBillboardConstraint()]
        n.renderingOrder = 10
        return n
    }

    // MARK: oxidation (Starships)

    private func oxidise(_ m: SCNMaterial, y0: Float, y1: Float) {
        m.shaderModifiers = [
            .geometry: """
            #pragma varyings
            float3 oxPos;
            float4 vcol;
            #pragma body
            out.oxPos = _geometry.position.xyz;
            out.vcol = _geometry.color;
            """,
            .surface: Self.oxSurface,
        ]
        m.setValue(NSNumber(value: max(0, min(1, cfg.oxidation))), forKey: "uOx")
        m.setValue(NSNumber(value: y0), forKey: "uY0")
        m.setValue(NSNumber(value: y1), forKey: "uY1")
    }

    /// Frosty white-blue toward the nose, scorched dark tiles in the middle, rust-orange toward the rear, with streaks
    /// swept back from the windward centre line — the same recipe as the web version's GLSL.
    static let oxSurface = """
    float oxH(float2 p) { return fract(sin(dot(p, float2(127.1, 311.7))) * 43758.5453); }
    float oxN(float2 p) {
      float2 i = floor(p);
      float2 f = fract(p);
      float2 u = f * f * (3.0 - 2.0 * f);
      return mix(mix(oxH(i), oxH(i + float2(1, 0)), u.x), mix(oxH(i + float2(0, 1)), oxH(i + float2(1, 1)), u.x), u.y);
    }
    float oxF(float2 p) { float v = 0.0; float a = 0.5; for (int k = 0; k < 4; k++) { v += a * oxN(p); p *= 2.03; a *= 0.5; } return v; }

    #pragma arguments
    float uOx;
    float uY0;
    float uY1;
    #pragma varyings
    float3 oxPos;
    float4 vcol;
    #pragma body
    {
      float3 P = in.oxPos;
      float th = atan2(P.x, P.z);
      float at = abs(th);
      float yn = clamp((P.y - uY0) / (uY1 - uY0), 0.0, 1.0);
      float side = 1.0 - smoothstep(0.6, 1.5, at);
      float sweep = mix(0.9, 1.7, smoothstep(0.5, 0.9, yn));
      float u = at + sweep * yn;
      float wob = 0.06 * (oxN(float2(yn * 6.0, at * 4.0)) - 0.5);
      float streak = oxF(float2((u + wob) * 9.0, yn * 1.2));
      float thin = oxN(float2((u + wob) * 95.0, yn * 1.8)) * 0.7 + oxN(float2((u + wob) * 36.0, yn * 0.9)) * 0.3;
      float fine = oxN(float2(th * 70.0, yn * 6.0));
      float on = step(0.001, uOx);
      float rearW = 1.0 - smoothstep(0.38, 0.6, yn);
      float midW = smoothstep(0.38, 0.58, yn) * (1.0 - smoothstep(0.64, 0.78, yn));
      float frontW = smoothstep(0.62, 0.8, yn) * (1.0 - smoothstep(0.95, 1.0, yn));
      float m = side * (0.45 + 0.75 * streak) + 0.16 * (fine - 0.5);
      float cover = clamp((m - (1.0 - 1.15 * uOx)) * 2.6, 0.0, 1.0) * on;
      float patchy = smoothstep(0.32, 0.62, streak * 0.75 + thin * 0.35 + fine * 0.15);
      float keep = smoothstep(0.64, 0.82, oxN(float2(th * 24.0, yn * 9.0))) * (1.0 - 0.6 * uOx);
      float rustK = rearW * cover * mix(patchy, 1.0, smoothstep(0.55, 1.0, uOx) * 0.75) * (1.0 - keep);
      float glow = clamp(streak * 1.2 + thin * 0.4 - 0.3, 0.0, 1.0);
      float3 rust = mix(float3(0.30, 0.06, 0.012), float3(0.98, 0.42, 0.08), glow);
      rust = mix(rust, float3(0.10, 0.04, 0.02), smoothstep(0.8, 0.97, 1.0 - thin) * 0.5);
      float tongue = midW * side * on * smoothstep(0.62, 0.8, thin) * smoothstep(0.35, 0.8, uOx) * 0.8;
      rustK = max(rustK, tongue);
      float scorch = midW * side * uOx * (0.5 + 0.5 * streak);
      float3 c = _surface.diffuse.rgb * in.vcol.rgb;   // vertex colours: black tiles
      c = mix(c, float3(0.05, 0.06, 0.08), scorch * 0.6);
      float frostK = frontW * side * on * smoothstep(1.0 - 0.95 * uOx, 1.25 - 0.95 * uOx, 0.35 + 0.8 * streak + 0.25 * (thin - 0.5));
      float3 frost = mix(float3(0.36, 0.45, 0.58), float3(0.88, 0.91, 0.95), clamp(thin * 1.3 - 0.15, 0.0, 1.0));
      c = mix(c, rust, rustK);
      c = mix(c, frost, frostK);
      float oxK = max(rustK, frostK * 0.6);
      float fleck = step(0.993 - 0.02 * uOx, oxH(floor(float2(th * 90.0, yn * 260.0)))) * on * side * (rearW + 0.4 * midW) * smoothstep(0.1, 0.5, uOx);
      c = mix(c, float3(0.9, 0.9, 0.88), fleck);
      _surface.diffuse.rgb = c;
      _surface.roughness = mix(_surface.roughness, 0.5, oxK);
      _surface.metalness = mix(_surface.metalness, 0.22, oxK);
    }
    """

    // MARK: flight

    private func viewHalf(_ z: Float) -> (w: Float, h: Float) {
        let h = tan(fov * .pi / 360) * (52 - z)
        return (h * aspect, h)
    }

    /// Flight levels: depths spaced a craft's width apart (plus a little); a new arrival takes the emptiest level, so
    /// craft at different levels pass in front of and behind each other instead of colliding. Flying Cars and Starlink
    /// have 50% more depth than before 1.3.76; Starships keep theirs.
    private func levelZ(_ c: Craft) -> Float {
        if kind == .starships || c.roadster { return -40 + .random(in: 0...45) }
        let (lo, hi): (Float, Float) = kind == .starlink ? (c.inch.isEmpty ? (-45, 4) : (-71, -59)) : (-62.5, 5)
        let gap = 2 * (radius[kind] ?? 2) + 0.6
        let n = max(1, Int((hi - lo) / gap) + 1)
        var count = [Int](repeating: 0, count: n)
        for o in craft where o !== c && o.lvl >= 0 && o.lvl < n && o.inch.isEmpty == c.inch.isEmpty { count[o.lvl] += 1 }
        let least = count.min() ?? 0
        c.lvl = count.indices.filter { count[$0] == least }.randomElement() ?? 0
        let jitter = Float.random(in: -0.2...0.2)
        if n == 1 { return (lo + hi) / 2 + jitter }
        let step: Float = (hi - lo) / Float(n - 1)
        return lo + Float(c.lvl) * step + jitter
    }

    // MARK: Z-axis angle: flying toward or away from the viewer

    // With a Z-axis angle the craft fly straight lines through the whole view volume instead of across one depth: in
    // from far away (or from beside the camera, when flying away), through the usual flight levels, and out past the
    // edge of the screen. Far off they shrink to nothing, so nobody pops in or out.
    private let zFar: Float = -300
    private let zFade: Float = 60
    private let camZ: Float = 52
    /// There's a lot more sky to cross in depth.
    private var depthPace: Float { 1 + 1.5 * abs(sin(app)) }
    /// Inside the view (plus margins mx, my) and at least zn in front of the camera.
    private func inFlight(_ x: Float, _ y: Float, _ z: Float, _ mx: Float, _ my: Float, _ zn: Float) -> Bool {
        if z >= camZ - zn { return false }
        let (w, h) = viewHalf(z)
        return abs(x) <= w + mx && abs(y) <= h + my
    }

    private func spawnDepth(_ c: Craft, initial: Bool) {
        let v: SIMD3<Float> = vel
        let ships = kind == .starships
        let mx: Float = ships ? 13 : 8, my: Float = ships ? 10 : 6, step: Float = 2
        let lo: Float = ships || c.roadster ? -40 : -62.5, hi: Float = 5
        // room for the craft itself where its path passes the camera: its width, plus its length seen from the side
        let span: Float = ships && !c.roadster ? shipLength * 0.5 + plumeLength : 2.6
        let side: Float = cos(app)
        let miss: Float = (radius[kind] ?? 2) + span * side
        let zc: Float = camZ - 6
        let (cw, ch) = viewHalf(zc)
        // a point in view at the usual flight levels that the path goes through…
        var p0 = SIMD3<Float>(0, 0, lo)
        for _ in 0..<40 {
            let z0 = Float.random(in: lo...hi)
            let (w, h) = viewHalf(z0)
            p0 = SIMD3<Float>(Float.random(in: -1...1) * w, Float.random(in: -1...1) * h, z0)
            // …on a path that passes beside the camera, not through the lens
            let tc: Float = (zc - z0) / v.z
            let px: Float = p0.x + v.x * tc
            let py: Float = p0.y + v.y * tc
            if abs(px) > cw + miss || abs(py) > ch + miss { break }
        }
        // back along the path to where it comes into view (or to the far limit)
        var p = p0
        var back: Float = 0
        while back < 600, p.z > zFar, inFlight(p.x, p.y, p.z, mx, my, 2) { p -= v * step; back += step }
        if initial {
            // at the start they're spread along their paths, wherever those are in view
            var f = p0
            var fwd: Float = 0
            while fwd < 600, f.z > zFar, inFlight(f.x, f.y, f.z, 0, 0, 2) { f += v * step; fwd += step }
            let s = Float.random(in: 0...(back + fwd))
            p += v * s
        }
        c.x = p.x; c.y = p.y; c.z = p.z
        c.lvl = -1
        c.d = v
        c.speed = (6 + .random(in: 0...4)) * Float(cfg.speed) * depthPace
    }

    private func spawn(_ c: Craft, initial: Bool) {
        if deep, c.lane < 0 {
            spawnDepth(c, initial: initial)
        } else {
            if c.lane < 0 { c.d = dir }
            c.z = levelZ(c)
            let (w, h) = viewHalf(c.z)
            c.speed = (6 + .random(in: 0...4)) * Float(cfg.speed)
            let mY: Float = kind == .starlink ? 17 : kind == .starships ? 10 : 6
            let mX: Float = kind == .starlink ? 19 : kind == .starships ? 13 : 8
            if initial {
                c.x = .random(in: -1...1) * w * 1.1
                c.y = .random(in: -1...1) * h * 1.1
            } else {
                // come in just past the upstream edge, anywhere across the flock's path
                let p = upstreamPoint(w + mX, h + mY, spread: 1)
                c.x = p.x; c.y = p.y
            }
        }
        c.phase = .random(in: 0...(2 * .pi))
        c.dep = initial ? .random(in: 0...9) : 0      // new arrivals come in stowed
        c.depStarted = initial
        c.man = nil
        c.kx = 0; c.ky = 0; c.kz = 0; c.wob = 0
        c.next = clock + 2 + .random(in: 0...9)
        c.gen += 1
    }

    private func ease(_ x: Double) -> Double { x < 0 ? 0 : x > 1 ? 1 : x * x * (3 - 2 * x) }

    /// Offset, extra roll and pitch from the craft's current stunt (barrel roll, veer, climb/dive).
    private func stunt(_ c: Craft, _ t: TimeInterval) -> (off: SIMD3<Float>, roll: Float, pitch: Float)? {
        if c.man == nil, t >= c.next, !cfg.stunts { c.next = t + 5; return nil }
        if c.man == nil, t >= c.next {
            let r = Double.random(in: 0...1)
            let dirn: Float = Bool.random() ? -1 : 1
            if r < 0.3 {
                c.man = Stunt(type: .alt, t0: t, dur: 3 + .random(in: 0...2.5), dirn: dirn, amp: 1.2 + .random(in: 0...2.2)); return nil
            }
            c.man = r < 0.55
                ? Stunt(type: .roll, t0: t, dur: 1.5 + .random(in: 0...0.8), dirn: dirn, amp: 0.9 + .random(in: 0...0.6))
                : Stunt(type: .veer, t0: t, dur: 2.6 + .random(in: 0...1.6), dirn: dirn, amp: 2.5 + .random(in: 0...3))
        }
        guard let m = c.man else { return nil }
        let u = (t - m.t0) / m.dur
        if u >= 1 { c.man = nil; c.next = t + 4 + .random(in: 0...12); return nil }
        switch m.type {
        case .alt:
            let s = Float(sin(u * .pi)), vy = Float(cos(u * .pi) * sin(u * .pi) * 2)
            return (SIMD3(0, s * s * m.amp * m.dirn, 0), 0, vy * 0.22 * m.dirn * min(1, m.amp / 2))
        case .roll:
            let a = Float(ease(u)) * 2 * .pi * m.dirn
            return (perp * (sin(a) * m.amp * m.dirn) + SIMD3(0, 0, (1 - cos(a)) * m.amp), a, 0)
        case .veer:
            let s = Float(sin(u * .pi)), vel = Float(cos(u * .pi))
            return (lat * (s * s * m.amp * m.dirn), -vel * s * 0.55 * m.dirn, 0)
        }
    }

    /// three.js Object3D.lookAt for a non-camera: +z toward the target, up = +y.
    private func lookRotation(_ d: SIMD3<Float>) -> simd_quatf {
        let z = simd_normalize(d)
        var x = simd_cross(SIMD3<Float>(0, 1, 0), z)
        if simd_length(x) < 1e-5 { x = SIMD3(1, 0, 0) }
        x = simd_normalize(x)
        let y = simd_cross(z, x)
        return simd_quatf(simd_float3x3(columns: (x, y, z)))
    }

    private let radius: [Kind: Float] = [.starlink: 3.2, .starships: 2.8, .cars: 1.7]
    private var lastHit: [Int: TimeInterval] = [:]

    func renderer(_ renderer: SCNSceneRenderer, updateAtTime time: TimeInterval) {
        step(to: time)
    }

    static let inchScale: Float = 0.85

    /// The red roadster with its spacesuited driver: one, drifting through with the Starships and tumbling slowly.
    private func addRoadster(_ res: URL) throws {
        let m = try GLB.load(res.appendingPathComponent("Roadster.glb"))
        guard let car = m.root.childNode(withName: "roadster", recursively: true) else { throw GLBError.badFile("no roadster node") }
        car.removeFromParentNode()
        // the driver's Santa hat (December, or always): left out of the bounds, so the car tumbles about the same point with it on
        let hat = car.childNode(withName: "Santa", recursively: true), hatParent = hat?.parent
        hat?.removeFromParentNode()
        let b = car.deepBounds() ?? (SIMD3(0, 0, 0), SIMD3(0, 1, 0))
        car.simdPosition -= (b.min + b.max) / 2                  // tumble about its middle
        if cfg.santaOn, let hat { (hatParent ?? car).addChildNode(hat) }
        let pivot = SCNNode(); pivot.simdScale = SIMD3(repeating: 1.6); pivot.addChildNode(car)
        let c = Craft()
        let root = SCNNode(); root.addChildNode(pivot)
        c.g.addChildNode(root)
        car.enumerateHierarchy { o, _ in
            o.geometry?.materials.forEach { $0.isDoubleSided = true }
            if let name = o.name, m.extras[name]?["wheel"] != nil { c.wheels.append((o, o.simdOrientation)) }
        }
        c.roadster = true
        c.tumbleAxis = simd_normalize(SIMD3(.random(in: -1...1), .random(in: -1...1), .random(in: -0.4...0.4)))
        c.tumbleRate = .random(in: 0.22...0.4) * (Bool.random() ? 1 : -1)
        add(c)
    }

    /// Starlink shells: the V1.5s keep to their own altitude, a layer well behind the V2s and V3s, so the two never
    /// meet; everything else shares the nearer layer.
    /// With crossing orbits each leg of the X gets its own altitudes too, so nothing on one leg meets anything on the
    /// other: down-left leg V2/V3 −6…+2, up-left leg V2/V3 −26…−18, V1.5s −41…−39 and −48…−46.
    private func leg(_ c: Craft) -> Int? { c.lane >= 0 ? lanes[c.lane].leg : nil }
    private func layer(_ c: Craft) -> (Float, Float) {
        guard kind == .starlink else { return kind == .starships ? (-45, 8) : (-66, 8) }
        switch (c.inch.isEmpty, leg(c)) {
        case (true, 0?): return Self.legZ[0]
        case (true, 1?): return Self.legZ[1]
        case (true, nil): return (-46, 8)
        case (false, 0?): return (-55, -50.5)
        case (false, 1?): return (-66, -61.5)
        default: return (-72, -58)
        }
    }
    private func layerZ(_ c: Craft, _ z: Float) -> Float {
        guard kind == .starlink else { return z }
        let (lo, hi) = layer(c)
        if !c.inch.isEmpty { return .random(in: (lo + 0.5)...(hi - 0.5)) }
        return max(lo, min(min(hi, 5), z))
    }

    /// The V1.5 gait: the array arches up in the middle (its tail end drawing in toward the bus, which holds still),
    /// then stretches flat again (the tail holding still, so the bus is pushed forward by the stretch). Sets the
    /// segment joints and returns how far the bus moves this frame.
    private func inchworm(_ c: Craft, _ dt: Float) -> Float {
        let rate = 0.9 * Float(cfg.speed) * Float(max(0.3, cfg.flapSpeed).squareRoot())
        c.inchPh += dt * 2 * .pi * rate
        let A: Float = 1.15 * (1 - cos(c.inchPh)) / 2
        var length: Float = 0, prev: Float = 0
        for j in c.inch.sorted(by: { $0.i < $1.i }) {
            let a = A * cos(.pi * (Float(j.i) + 0.5) / Float(j.n))     // up at the root, down at the tail: one hump
            j.node.simdOrientation = j.q0 * simd_quatf(angle: a - prev, axis: SIMD3(1, 0, 0))
            prev = a
            length += cos(a)
        }
        defer { c.inchL = length }
        guard c.inchL >= 0 else { return 0 }
        return max(0, length - c.inchL) * 1.04 * Self.inchScale            // segment pitch 1.04 m
    }

    /// Advances the flock to `time` (seconds, any clock).
    func step(to time: TimeInterval) {
        defer { lastTime = time }
        guard let last = lastTime, !paused else { return }
        let dt = Float(max(0, min(0.05, time - last)))
        clock += Double(dt)
        let t = clock
        let damp = exp(-2.2 * dt)
        let marginX: Float = kind == .starlink ? 22 : kind == .starships ? 15 : 10
        let marginY: Float = kind == .starlink ? 20 : kind == .starships ? 12 : 8
        let yRot = simd_quatf(angle: 0.45, axis: SIMD3(0, 1, 0))
        for c in craft {
            if c.close, !c.closeOn {
                if t < c.closeAt { continue }
                beginClose(c)
            }
            // a deploying Starlink drifts at half speed until its arrays are out and flapping
            let pace: Float = c.deploys ? 0.5 + 0.5 * Float(ease(Double((c.dep - 7.8) / 1.5))) : 1
            var adv = c.speed * pace * dt
            if !c.inch.isEmpty { adv = inchworm(c, dt) }      // V1.5 only moves while it stretches out
            c.x += c.d.x * adv + c.kx * dt
            c.y += c.d.y * adv + c.ky * dt
            let (zLo, zHi) = layer(c)
            let deepC = deep && !c.close && c.lane < 0      // (the close-encounter ship keeps crossing sideways)
            if deepC { c.z += c.d.z * adv + c.kz * dt }
            else if !c.close { c.z = max(zLo, min(closeupZ ?? zHi, c.z + c.kz * dt)) }
            c.kx *= damp; c.ky *= damp; c.kz *= damp
            c.wob *= exp(-1.6 * dt)
            let (w, h) = viewHalf(c.z)
            if c.lane >= 0 {
                if simd_dot(SIMD2(c.x, c.y), SIMD2(c.d.x, c.d.y)) > laneLength(lanes[c.lane]) { relane(c) }
            } else if c.close {
                if offDownstream(c.x, c.y, w + closeMargin, h + closeMargin) { endClose(c, t); continue }
            } else if deepC {
                if c.z < zFar - 4 || !inFlight(c.x, c.y, c.z, marginX, marginY, 0.5) { spawn(c, initial: false) }
            } else if offDownstream(c.x, c.y, w + marginX, h + marginY) { spawn(c, initial: false) }
            let tf = Float(t)
            let tumbling = c.roadster && !cfg.roadsterStable
            let straight = !c.inch.isEmpty || tumbling           // V1.5 and the tumbling roadster: no bob, no stunts
            var bob = straight ? 0 : sin(tf * 1.3 + c.phase) * 0.35 + sin(tf * 0.23 + c.phase * 2.7) * 0.9
            if c.close { bob *= 0.4 }
            let stowed = (c.deploys && c.dep < 7.8) || straight || c.close
            if stowed { c.man = nil; c.next = max(c.next, t + 2) }      // no stunts until the arrays are out
            let st = stowed ? nil : stunt(c, t)
            var pos = SIMD3(c.x, c.y + bob, c.z) + (st?.off ?? .zero)
            let wobble = c.wob * sin(tf * 11 + c.phase) * 0.35
            var q = lookRotation(c.d)
            for w in c.wheels { w.node.simdOrientation = w.q0 * simd_quatf(angle: c.spin * 9, axis: SIMD3(1, 0, 0)) }
            if tumbling {
                q = q * simd_quatf(angle: tf * c.tumbleRate + c.phase, axis: c.tumbleAxis)   // a slow tumble, as in space
            } else if straight {
                q = q * simd_quatf(angle: tilt + wobble, axis: SIMD3(0, 0, 1))
            } else {
                if kind == .starlink { q = q * yRot }
                q = q * simd_quatf(angle: tilt + sin(tf * 0.9 + c.phase) * 0.05 + (st?.roll ?? 0) + wobble, axis: SIMD3(0, 0, 1))
                q = q * simd_quatf(angle: sin(tf * 1.3 + c.phase + 1) * 0.04 - (st?.pitch ?? 0) + wobble * 0.5, axis: SIMD3(1, 0, 0))
            }
            c.spin += dt * Float(max(0.05, cfg.flapSpeed))
            for f in c.fans {
                f.node.simdOrientation = f.q0 * simd_quatf(angle: f.sg * f.rate * c.spin, axis: SIMD3(0, 1, 0))
            }
            if !c.wings.isEmpty {
                let ph0 = c.spin * c.flapRate + c.phase
                // deployment: the linkage swings the stowed stack out from over the bus (link), u unfolds the
                // fan-fold stack straight up, v lays the arrays flat, amp fades the wingbeat in
                var u: Float = 1, v: Float = 1, amp: Float = 1, link: Float = 0
                if c.deploys {
                    if !c.depStarted, abs(c.x) < w * 0.85, abs(c.y) < h * 0.85 { c.depStarted = true }
                    if c.depStarted { c.dep += dt }
                    link = .pi * (1 - Float(ease(Double((c.dep - 0.8) / 1.8))))
                    u = Float(ease(Double((c.dep - 2.8) / 3.2)))
                    v = Float(ease(Double((c.dep - 6.0) / 1.8)))
                    amp = Float(ease(Double((c.dep - 7.8) / 1.5)))
                }
                for l in c.links { l.node.simdOrientation = l.q0 * simd_quatf(angle: l.s * link, axis: SIMD3(0, 0, 1)) }
                // a panel's angle up from flat (world): stowed they alternate d / 180°-d (a level stack), then all 90°, then 0°
                let swing: Float = (Float.pi / 2 - 0.044) * (1 - u)
                func fold(_ i: Int) -> Float {
                    let sign: Float = i % 2 == 0 ? 1 : -1
                    return (Float.pi / 2 - sign * swing) * (1 - v)
                }
                for j in c.wings {
                    let ph = ph0 - Float(j.i) * 0.42
                    let beat = sin(ph) + 0.28 * sin(2 * ph)
                    let flap: Float = j.i == 0 ? 0.05 + 0.34 * beat : 0.012 + (0.95 / Float(j.n)) * beat
                    let base: Float = j.i == 0 ? fold(0) - link : fold(j.i) - fold(j.i - 1)
                    let a: Float = base + amp * flap
                    j.node.simdOrientation = j.q0 * simd_quatf(angle: j.s * a, axis: SIMD3(0, 0, 1))
                }
                pos.y -= 0.35 * cos(ph0) * amp
            }
            if !c.flaps.isEmpty {
                for f in c.flaps {
                    let ph = c.spin * c.flapRate + c.phase - (f.fwd ? 0.6 : 0)
                    let deg = f.fwd ? 42 + 40 * sin(ph) : 50 + 45 * sin(ph)
                    f.node.simdOrientation = f.q0 * simd_quatf(angle: f.s * deg * .pi / 180, axis: SIMD3(0, 1, 0))
                }
                let fl = 0.85 + 0.15 * sin(tf * 37 + c.phase) + 0.08 * sin(tf * 61)
                c.plume?.simdScale = SIMD3(1 + 0.25 * (fl - 0.85), 1 + 0.25 * (fl - 0.85), fl)   // length flickers most
                c.core?.simdScale = SIMD3(repeating: 0.9 + 0.3 * (fl - 0.85))
            }
            c.g.simdPosition = pos
            if deepC {
                // shrinks away to nothing far off
                let far = Float(ease(Double((c.z - zFar) / zFade)))
                c.g.simdScale = SIMD3<Float>(repeating: max(0.001, far))
            }
            c.g.simdOrientation = q
        }
        bump(t)
        updateLasers(dt)
        if !clouds.isEmpty { driftClouds(dt) }
    }

    /// Craft that get too close bounce apart (and wobble) instead of flying through each other.
    private func bump(_ t: TimeInterval) {
        let R = radius[kind] ?? 2
        for i in 0..<craft.count {
            for j in (i + 1)..<max(i + 1, craft.count) {
                let a = craft[i], b = craft[j]
                if a.lane >= 0, b.lane >= 0, a.d != b.d { continue }   // crossing passes are at different altitudes
                if a.inch.isEmpty != b.inch.isEmpty { continue }        // V1.5s fly in a lower shell
                if a.close || b.close { continue }
                var n = a.g.simdPosition - b.g.simdPosition
                let d = simd_length(n)
                if d >= 2 * R || d < 1e-4 { continue }
                n /= d
                let push = (2 * R - d) / 2
                a.x += n.x * push; a.y += n.y * push; a.z += n.z * push
                b.x -= n.x * push; b.y -= n.y * push; b.z -= n.z * push
                a.g.simdPosition += n * push
                b.g.simdPosition -= n * push
                let key = i * 64 + j
                if t - (lastHit[key] ?? -10) > 0.8 {
                    lastHit[key] = t
                    let k = 3.2 + Float.random(in: 0...1.5)
                    a.kx += n.x * k; a.ky += n.y * k; a.kz += n.z * k
                    b.kx -= n.x * k; b.ky -= n.y * k; b.kz -= n.z * k
                    a.wob = min(1, a.wob + 0.8); b.wob = min(1, b.wob + 0.8)
                }
            }
        }
    }
}
