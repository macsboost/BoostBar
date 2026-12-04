import AppKit
import CoreText
import ImageIO
import JavaScriptCore
import SceneKit
import simd

/// Options for the Watercraft Racing screen saver (BoostBar ▸ Settings ▸ Screen Saver, or the saver's own Options
/// sheet). The values are the ones Saver/watercraft/saver.js understands.
struct WaterRaceConfig {
    /// "random" for a fair race, or the number of the racer who always wins: "16", "8" or "3".
    var winner = "random"
    /// "random", or one of the winner's celebrations.
    var celebration = "random"
    var camera = "director"
    var follow = "leader"
    /// "mayhem" (12 ft surf), "surf" (5 ft), "flat" or "random".
    var water = "mayhem"
    /// The riders' Santa hats: "auto" (in December) or "on" (all year).
    var santa = "auto"
    var board = true
    var captions = false
    /// For checks: the same races and camera shots every run.
    var testSeed: Int?

    static let winners: [(id: String, name: String)] = [
        ("random", "Random (a fair race)"), ("16", "Skeeter (#16) always wins"), ("8", "Skison (#8) always wins"), ("3", "Jorge (#3) always wins"),
    ]
    static let celebrations: [(id: String, name: String)] = [
        ("random", "Random"), ("shake", "Stand and shake arms"), ("bow", "Take a bow"), ("bow2", "Formal bow, one arm up"),
        ("backflip", "Backflip off the seat"), ("dab", "Dab"), ("cart", "Shopping cart dance"), ("mower", "Lawn mower"),
        ("sprinkler", "Sprinkler"), ("crane", "Crane kick"),
    ]
    static let cameras: [(id: String, name: String)] = [
        ("director", "Director (cinematic)"), ("chase", "Chase"), ("onboard", "Onboard"), ("side", "Trackside boat"), ("front", "Lead boat"),
        ("heli", "Helicopter"), ("blimp", "Overhead"), ("buoy", "Buoy cam"), ("orbit", "Drone orbit"), ("finish", "Finish line"),
        ("far", "High chase"), ("helmet", "Helmet cam"), ("top", "MACSBOOST Blimp Cam"), ("marquee", "MACSBOOST blimp screen"),
    ]
    static let follows: [(id: String, name: String)] = [
        ("leader", "Race leader"), ("16", "Skeeter (#16)"), ("8", "Skison (#8)"), ("3", "Jorge (#3)"),
    ]
    static let waters: [(id: String, name: String)] = [
        ("mayhem", "Mayhem (12 ft surf)"), ("surf", "Surf (5 ft)"), ("flat", "Flat"), ("random", "Random"),
    ]

    static let santas: [(id: String, name: String)] = [
        ("auto", "Auto (in December)"), ("on", "On"),
    ]

    var json: String {
        var d: [String: Any] = ["winner": winner, "celebration": celebration, "camera": camera, "follow": follow, "water": water, "santa": santa, "board": board, "captions": captions]
        if let testSeed { d["testSeed"] = testSeed }
        return (try? JSONSerialization.data(withJSONObject: d)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }
}

/// Finds races a chosen rider wins, on a thread of its own, and keeps a few in hand (and on disk, so the next start has
/// one straight away). The race is deterministic: a seed is a whole race, and this runs the same race code
/// (Saver/watercraft/finder.js, with the game's surf.js and core.js) in JavaScriptCore just as the saver does.
final class SeedFinder {
    private let lock = NSLock()
    private var stock: [String: [Double]] = [:]
    private let wants: [(want: Int, ft: Int)]
    private let store: UserDefaults?
    private let version: String
    private var stopped = false
    private(set) var found = 0
    static let keep = 3

    init(script: String, wants: [(want: Int, ft: Int)], store: UserDefaults?) {
        self.wants = wants
        self.store = store
        var h: UInt64 = 0xcbf29ce484222325
        for b in script.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        version = String(h, radix: 16)
        if let store, store.string(forKey: "seedsFor") == version, let s = store.dictionary(forKey: "seeds") as? [String: [Double]] { stock = s }
        guard !wants.isEmpty else { return }
        let t = Thread { [weak self] in self?.run(script) }
        t.qualityOfService = .utility
        t.stackSize = 4 << 20
        t.start()
    }
    deinit { stop() }
    func stop() { lock.lock(); stopped = true; lock.unlock() }

    private static func key(_ want: Int, _ ft: Int) -> String { "\(want)/\(ft)" }

    /// A seed of a race `want` wins on `ft` feet of surf (taken from the stock unless `peek`), or -1.
    func take(want: Int, ft: Int, peek: Bool) -> Double {
        lock.lock(); defer { lock.unlock() }
        let k = Self.key(want, ft)
        guard var list = stock[k], !list.isEmpty else { return -1 }
        let s = list[0]
        if !peek { list.removeFirst(); stock[k] = list; save() }
        return s
    }
    private func save() { store?.set(stock, forKey: "seeds"); store?.set(version, forKey: "seedsFor") }

    private func run(_ script: String) {
        guard let vm = JSVirtualMachine(), let c = JSContext(virtualMachine: vm) else { return }
        c.evaluateScript(script)
        guard let find = c.objectForKeyedSubscript("__findSeed"), find.isObject else { return }
        while true {
            lock.lock()
            if stopped { lock.unlock(); return }
            let next = wants.min { (stock[Self.key($0.want, $0.ft)]?.count ?? 0) < (stock[Self.key($1.want, $1.ft)]?.count ?? 0) }
            let have = next.map { stock[Self.key($0.want, $0.ft)]?.count ?? 0 } ?? Self.keep
            lock.unlock()
            guard let w = next, have < Self.keep else { Thread.sleep(forTimeInterval: 0.5); continue }
            let seed = find.call(withArguments: [w.want, w.ft, 250])?.toDouble() ?? -1
            if seed >= 0 {
                lock.lock(); stock[Self.key(w.want, w.ft), default: []].append(seed); found += 1; save(); lock.unlock()
            }
        }
    }
}

/// The Watercraft Racing screen saver, drawn natively with SceneKit (Metal).
///
/// The whole scene — the race, the surf, the beach town, the blimp and its screen, the cameras, the scoreboard — is the
/// MACSBOOST Watercraft Racing game's renderer (Saver/watercraft), the same script the Windows saver and BoostBar's
/// Preview window run in a web page. Here it runs in JavaScriptCore with no page (Saver/watercraft/native.js stands in
/// for one), and builds its three.js scene as it would in a browser. Every frame this class mirrors that scene in
/// SceneKit: each object's place, and whenever something is new or has changed, its geometry, material or texture.
/// three.js's own materials become SceneKit's physically based or constant ones; the scene's own shaders (sky, surf,
/// sand, wakes, the LED screen) are ported in WaterShaders.swift.
final class WaterRace: NSObject, SCNSceneRendererDelegate {
    let scene = SCNScene()
    let camera = SCNNode()
    private(set) var error: String?
    var paused = false

    private let ctx: JSContext = JSContext()
    private var nx: JSValue?
    private var pending = ""
    private var lastTime: TimeInterval?
    private var viewSize = CGSize(width: 1280, height: 720)
    private var pixelScale: CGFloat = 1
    private var per = 11
    private let canvas2D = Canvas2D()
    private var logo: [String: CGImage] = [:]
    private var surfK = WaterShaders.Surf()
    private var fog: (r: Double, g: Double, b: Double, near: Double, far: Double)?
    private var sun = SIMD3<Float>(-0.47, 0.56, -0.69)

    // the mirror: three.js objects by slot, geometries, materials and textures by id
    private final class Obj {
        let node = SCNNode(); var kind = "g"; var bind: (gid: Int, mids: [Int], count: Int)? ; var light: String?
        var last = [Float](repeating: .nan, count: 11)
    }
    private var objs: [Int: Obj] = [:]
    private struct Geo {
        var vers: [String: Int] = [:]   // (each attribute's and the index's version when fetched: unchanged ones are kept, not fetched again)
        var pos: [Float] = [], nor: [Float]? = nil, uv: [Float]? = nil, uv2: [Float]? = nil, uv3: [Float]? = nil, col: [Float]? = nil, colN = 4
        var idx: [UInt32] = [], hasIndex = false
        var groups: [(start: Int, count: Int, mat: Int)] = [], range = (start: 0, count: Int.max)
        var count: Int { pos.count / 3 }
    }
    private var geos: [Int: Geo] = [:]
    private var geoUsers: [Int: Set<Int>] = [:]   // geometry id -> slots drawing it
    private struct Mat { var rec: [String: Any]; let m: SCNMaterial; var tag: String; var vc = false; var finishKey = "" }
    private var mats: [Int: Mat] = [:]
    private struct Tex { var rec: [String: Any]; var image: CGImage? }
    private var texs: [Int: Tex] = [:]
    private var canvasImages: [Int: (ver: Int, img: CGImage)] = [:]
    private var instColors: Set<Int> = []        // slots of instanced meshes with per-copy colours
    private var sourceCache: [String: [SCNGeometrySource]] = [:]   // (this frame's: objects drawing the same geometry share its data)

    // the native shader materials, for their per-frame numbers
    private var shaderMats: [String: [SCNMaterial]] = [:]
    private let spray = SCNNode()
    private let sprayMat = SCNMaterial()

    // scoreboard
    private var hudSerial: Float = -1
    private let boardNode = SCNNode(), winNode = SCNNode(), capNode = SCNNode(), fadeNode = SCNNode()
    private var boardSize = CGSize.zero, winSize = CGSize.zero, capSize = CGSize.zero
    private var winShown: Float = 0, winWanted = false

    private var finder: SeedFinder?

    /// `store` keeps races the chosen winner wins between runs (the saver's own defaults).
    init(cfg: WaterRaceConfig, resources: URL, store: UserDefaults? = nil) {
        super.init()
        setUpStage()
        if let want = Int(cfg.winner), let script = try? String(contentsOf: resources.appendingPathComponent("watercraft-finder.js"), encoding: .utf8) {
            let feet: [String: Int] = ["flat": 0, "surf": 5, "mayhem": 12]
            let fts = feet[cfg.water].map { [$0] } ?? [0, 5, 12]
            finder = SeedFinder(script: script, wants: fts.map { (want, $0) }, store: store)
        }
        do { try start(cfg, resources) } catch { self.error = "\(error)" }
    }
    deinit { finder?.stop() }
    /// How many winning races the background search has found (for checks).
    var seedsFound: Int { finder?.found ?? 0 }

    /// The size the scene is shown at, in points, and how many pixels a point is: the scoreboard and spray are sized from it.
    func setView(size: CGSize, scale: CGFloat) {
        guard size.width > 1, size.height > 1 else { return }
        if size != viewSize || scale != pixelScale { viewSize = size; pixelScale = max(scale, 1); hudSerial = -1 }
    }

    // MARK: JavaScript

    private struct Failure: Error, CustomStringConvertible { let description: String }

    private func start(_ cfg: WaterRaceConfig, _ res: URL) throws {
        var thrown: String?
        ctx.exceptionHandler = { _, e in
            let line = e?.objectForKeyedSubscript("line")?.toString() ?? "?"
            if thrown == nil { thrown = (e?.toString() ?? "JavaScript error") + " (line \(line))" }
        }
        for name in ["fish", "word"] {
            if let src = CGImageSourceCreateWithURL(res.appendingPathComponent(name + ".png") as CFURL, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil) { logo[name] = img }
        }
        var images: [String: [Int]] = [:]
        for (k, v) in logo { images[k] = [v.width, v.height] }
        ctx.setObject(["w": Int(viewSize.width), "h": Int(viewSize.height), "images": images] as [String: Any], forKeyedSubscript: "__nativeIn" as NSString)
        let measure: @convention(block) (String, String, String) -> Double = { font, text, spacing in Canvas2D.measure(font: font, text: text, spacing: spacing) }
        ctx.setObject(measure, forKeyedSubscript: "__measureText" as NSString)
        let seed: @convention(block) (Int, Int, Bool) -> Double = { [weak self] want, ft, peek in self?.finder?.take(want: want, ft: ft, peek: peek) ?? -1 }
        ctx.setObject(seed, forKeyedSubscript: "__nativeSeed" as NSString)
        canvas2D.image = { [weak self] n in self?.logo[n] }
        canvas2D.canvas = { [weak self] id in self?.canvasImage(id, linear: false) }
        canvas2D.blob = { [weak self] id in self?.bytes(self?.nx?.invokeMethod("blob", withArguments: [id])) }

        let url = res.appendingPathComponent("watercraft.js")
        guard let src = try? String(contentsOf: url, encoding: .utf8) else { throw Failure(description: "watercraft.js is missing") }
        ctx.evaluateScript(src, withSourceURL: url)
        if let t = thrown { throw Failure(description: "watercraft.js: \(t)") }
        guard let nx = ctx.objectForKeyedSubscript("NX"), nx.isObject else { throw Failure(description: "the race script did not start") }
        let info = nx.invokeMethod("init", withArguments: [cfg.json])?.toString() ?? ""
        if let t = thrown { throw Failure(description: t) }
        if let e = nx.objectForKeyedSubscript("error")?.toString(), !e.isEmpty { throw Failure(description: e) }
        guard let J = (try? JSONSerialization.jsonObject(with: Data(info.utf8))) as? [String: Any] else { throw Failure(description: "the race did not start") }
        self.nx = nx
        per = Int(nx.objectForKeyedSubscript("PER")?.toInt32() ?? 11)
        if let s = J["surf"] as? [String: NSNumber] {
            surfK = .init(BR: s["BR"]?.doubleValue ?? 0.4, BETA: s["BETA"]?.doubleValue ?? 0.84, SKW: s["SKW"]?.doubleValue ?? 0.6, RL: s["RL"]?.doubleValue ?? 30,
                          RU: s["RU"]?.doubleValue ?? 0.5, SG: s["SG"]?.doubleValue ?? 0.1, NS: s["NS"]?.intValue ?? 7, NC: s["NC"]?.intValue ?? 4, NB: s["NB"]?.intValue ?? 3)
        }
        if let f = J["fog"] as? [String: Any], let c = f["c"] as? [NSNumber], c.count == 3 {
            fog = (c[0].doubleValue, c[1].doubleValue, c[2].doubleValue, (f["near"] as? NSNumber)?.doubleValue ?? 900, (f["far"] as? NSNumber)?.doubleValue ?? 6200)
        }
        if let s = J["sun"] as? [NSNumber], s.count == 3 { sun = SIMD3(s[0].floatValue, s[1].floatValue, s[2].floatValue) }
        scene.lightingEnvironment.contents = skyEnvironment()
        // the racers load (a promise): let the script settle
        for _ in 0..<20 where nx.objectForKeyedSubscript("ready")?.toBool() != true {
            let d = nx.invokeMethod("frame", withArguments: [0])?.toString() ?? ""
            if !d.isEmpty { pending = d }   // (the whole scene, the first time: kept for the first frame)
        }
        if let t = thrown { throw Failure(description: t) }
        if let e = nx.objectForKeyedSubscript("error")?.toString(), !e.isEmpty { throw Failure(description: e) }
        guard nx.objectForKeyedSubscript("ready")?.toBool() == true else { throw Failure(description: "the racers did not load") }
    }

    /// A copy of a typed array's bytes. A copy, because the array's memory is only promised to stay put until the
    /// next call into JavaScriptCore.
    private func bytes(_ v: JSValue?) -> [UInt8]? {
        guard let v, !v.isNull, !v.isUndefined, let c = ctx.jsGlobalContextRef, let ref = v.jsValueRef else { return nil }
        var ex: JSValueRef?
        guard let obj = JSValueToObject(c, ref, &ex), ex == nil, let p = JSObjectGetTypedArrayBytesPtr(c, obj, &ex), ex == nil else { return nil }
        let off = JSObjectGetTypedArrayByteOffset(c, obj, &ex), n = JSObjectGetTypedArrayByteLength(c, obj, &ex)
        guard n > 0 else { return [] }
        return Array(UnsafeBufferPointer(start: (p + off).assumingMemoryBound(to: UInt8.self), count: n))
    }
    private func typed<T>(_ v: JSValue?, _: T.Type, limit: Int = .max) -> [T]? {
        guard let v, !v.isNull, !v.isUndefined, let c = ctx.jsGlobalContextRef, let ref = v.jsValueRef else { return nil }
        var ex: JSValueRef?
        guard let obj = JSValueToObject(c, ref, &ex), ex == nil, let p = JSObjectGetTypedArrayBytesPtr(c, obj, &ex), ex == nil else { return nil }
        let off = JSObjectGetTypedArrayByteOffset(c, obj, &ex), n = min(JSObjectGetTypedArrayByteLength(c, obj, &ex) / MemoryLayout<T>.stride, limit)
        guard n > 0 else { return [] }
        return Array(UnsafeBufferPointer(start: (p + off).assumingMemoryBound(to: T.self), count: n))
    }
    private func call(_ name: String, _ args: [Any] = []) -> JSValue? { nx?.invokeMethod(name, withArguments: args) }

    /// What the race is doing, as JSON (for checks): phase, finishing order, the celebration, the camera shot.
    var state: String { call("state")?.toString() ?? "{}" }
    /// Runs the race ahead without drawing it (for checks and recordings).
    func skip(seconds: Double) { _ = call("skip", [seconds]) }
    /// Time spent in the script's own frame and in its report, for checks.
    var scriptProfile: String { call("profJSON")?.toString() ?? "" }
    /// A count of what the mirror holds, for checks.
    var summary: String {
        var withGeo = 0, hidden = 0, inRoot = 0, effHidden = 0
        for (_, o) in objs {
            if o.node.geometry != nil { withGeo += 1 }
            if o.node.isHidden { hidden += 1 }
            if o.node.parent == nil { inRoot += 1 }
            var n: SCNNode? = o.node, h = false
            while let x = n { if x.isHidden { h = true }; n = x.parent }
            if h && o.node.geometry != nil { effHidden += 1 }
        }
        var tags: [String: Int] = [:]
        for (_, m) in mats { tags[m.tag.isEmpty ? (m.rec["type"] as? String ?? "?") : m.tag, default: 0] += 1 }
        let sky = objs.values.first { o in o.bind.map { b in b.mids.contains { mats[$0]?.tag == "sky" } } ?? false }
        return "objects \(objs.count), with geometry \(withGeo), hidden \(hidden), drawn-but-hidden-by-a-parent \(effHidden), detached \(inRoot), geometries \(geos.count), materials \(tags), textures \(texs.count) (\(texs.values.filter { $0.image != nil }.count) with pictures)"
            + "; sky: \(sky.map { "pos \($0.node.simdWorldPosition) hidden \($0.node.isHidden) geo \($0.node.geometry?.elements.first?.primitiveCount ?? -1) order \($0.node.renderingOrder)" } ?? "none")"
            + "; camera \(camera.simdWorldPosition) fov \(camera.camera?.fieldOfView ?? 0)"
    }
    private let plain = ProcessInfo.processInfo.environment["WATER_PLAIN"] != nil
    /// For checks: leave out what is drawn with these materials ("wake", "foam", "vc" for vertex-coloured ones).
    var hide: Set<String> = Set((ProcessInfo.processInfo.environment["WATER_HIDE"] ?? "").split(separator: ",").map(String.init))

    /// What the script logged (for checks).
    var log: [String] { nx?.objectForKeyedSubscript("log")?.toArray() as? [String] ?? [] }

    // MARK: Stage

    private func setUpStage() {
        scene.background.contents = NSColor.black
        let cam = SCNCamera()
        cam.fieldOfView = 50
        cam.projectionDirection = .vertical
        cam.zNear = 0.25
        cam.zFar = 16000
        camera.camera = cam
        scene.rootNode.addChildNode(camera)
        scene.lightingEnvironment.intensity = 1

        // spray: soft round flecks that face the camera (the script's points)
        sprayMat.lightingModel = .constant
        sprayMat.diffuse.contents = NSColor.white
        sprayMat.isDoubleSided = true
        sprayMat.blendMode = .alpha
        sprayMat.writesToDepthBuffer = false
        sprayMat.shaderModifiers = [.geometry: """
        #pragma varyings
        float4 vDat;
        #pragma body
        out.vDat = _geometry.color;
        """, .fragment: """
        #pragma transparent
        #pragma varyings
        float4 vDat;
        #pragma body
        {
        float d = length(in.vDat.xy - float2(0.5, 0.5));
        float al = in.vDat.z * (1.0 - smoothstep(0.12, 0.5, d));
        _output.color = float4(float3(0.8632, 0.9130, 0.9560) * al, al);
        }
        """]
        spray.renderingOrder = 20030
        scene.rootNode.addChildNode(spray)

        // scoreboard, winner banner, camera caption and the fade between races: flat cards right in front of the lens
        for (n, order) in [(boardNode, 30900), (winNode, 30901), (capNode, 30902), (fadeNode, 30950)] {
            let g = SCNPlane(width: 1, height: 1)
            let m = SCNMaterial()
            m.lightingModel = .constant
            m.diffuse.contents = NSColor.black
            m.blendMode = .alpha
            m.readsFromDepthBuffer = false
            m.writesToDepthBuffer = false
            m.isDoubleSided = true
            g.materials = [m]
            n.geometry = g
            n.renderingOrder = order
            n.isHidden = n !== fadeNode
            n.castsShadow = false
            camera.addChildNode(n)
        }
    }

    /// What everything reflects and is lit by from all round: the page's daytime sky (the same formula, without its
    /// clouds), which three.js turns into the scene's environment the same way.
    private func skyEnvironment() -> CGImage {
        let w = 256, h = 128
        var px = [Float](repeating: 1, count: w * h * 4)
        func mix(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ t: Float) -> SIMD3<Float> { a + (b - a) * t }
        func sstep(_ a: Float, _ b: Float, _ x: Float) -> Float { let t = max(0, min(1, (x - a) / (b - a))); return t * t * (3 - 2 * t) }
        for j in 0..<h {
            let lat = Float.pi / 2 - (Float(j) + 0.5) / Float(h) * .pi
            for i in 0..<w {
                let lon = (Float(i) + 0.5) / Float(w) * 2 * .pi
                let v = SIMD3<Float>(cos(lat) * sin(lon), sin(lat), cos(lat) * cos(lon))
                let y = max(v.y, 0), s = max(simd_dot(v, sun), 0)
                var c = mix(SIMD3(0.80, 0.86, 0.90), SIMD3(0.27, 0.50, 0.74), pow(y, 0.62)) + SIMD3<Float>(1, 0.9, 0.72) * (pow(s, 600) * 6 + pow(s, 14) * 0.22)
                c = mix(c, SIMD3(0.79, 0.84, 0.88), sstep(0.09, 0, abs(v.y)) * 0.85)
                let o = (j * w + i) * 4
                px[o] = pow(min(c.x, 4), 2.2); px[o + 1] = pow(min(c.y, 4), 2.2); px[o + 2] = pow(min(c.z, 4), 2.2)
            }
        }
        let data = px.withUnsafeBufferPointer { Data(buffer: $0) }
        let img = CGImage(width: w, height: h, bitsPerComponent: 32, bitsPerPixel: 128, bytesPerRow: w * 16, space: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
                          bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                          provider: CGDataProvider(data: data as CFData)!, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        return img!
    }

    // MARK: Frame

    func renderer(_ renderer: SCNSceneRenderer, updateAtTime time: TimeInterval) {
        step(to: time)
    }

    /// Where the time goes, for checks: milliseconds spent in each part of a frame, summed.
    private(set) var profile: [String: Double] = [:]
    private var clock = CFAbsoluteTimeGetCurrent()
    private func lap(_ k: String) { let t = CFAbsoluteTimeGetCurrent(); profile[k, default: 0] += (t - clock) * 1000; clock = t }

    func step(to time: TimeInterval) {
        let dt = lastTime.map { min(max(time - $0, 0), 0.05) } ?? 0
        lastTime = time
        guard !paused, error == nil, let nx else { return }
        clock = CFAbsoluteTimeGetCurrent()
        if !pending.isEmpty, let J = (try? JSONSerialization.jsonObject(with: Data(pending.utf8))) as? [String: Any] { pending = ""; apply(J) }
        let d = nx.invokeMethod("frame", withArguments: [dt])?.toString() ?? ""
        lap("script")
        if !d.isEmpty, let J = (try? JSONSerialization.jsonObject(with: Data(d.utf8))) as? [String: Any] { apply(J) }
        lap("changes")
        let n = Int(nx.objectForKeyedSubscript("slots")?.toInt32() ?? 0)
        if let xf = typed(nx.objectForKeyedSubscript("xf"), Float.self, limit: n * per) { place(xf) }
        lap("places")
        guard let cam = typed(nx.objectForKeyedSubscript("cam"), Float.self), cam.count >= 12,
              let u = typed(nx.objectForKeyedSubscript("uni"), Float.self), u.count >= 86 else { return }
        let camPos = SIMD3(cam[0], cam[1], cam[2]), camQ = simd_quatf(ix: cam[3], iy: cam[4], iz: cam[5], r: cam[6])
        camera.simdPosition = camPos
        camera.simdOrientation = camQ
        let fov = cam[7], near = cam[8]
        if let c = camera.camera { c.fieldOfView = CGFloat(fov); c.zNear = Double(near); c.zFar = Double(max(cam[9], 1000)) }
        uniforms(u, camPos: camPos)
        lap("uniforms")
        buildSpray(camPos: camPos, camQ: camQ, fov: fov)
        lap("spray")
        if cam[11] != hudSerial { hudSerial = cam[11]; drawHud() }
        layoutHud(fov: fov, near: near, fade: cam[10], dt: Float(dt))
        lap("hud")
    }

    private func num(_ v: Any?) -> Double { (v as? NSNumber)?.doubleValue ?? 0 }
    private func int(_ v: Any?) -> Int { (v as? NSNumber)?.intValue ?? 0 }

    /// What changed in the scene this frame.
    private func apply(_ J: [String: Any]) {
        sourceCache.removeAll(keepingCapacity: true)
        for r in J["add"] as? [[String: Any]] ?? [] {
            let s = int(r["s"]), p = int(r["p"])
            if r["re"] != nil {   // moved to another parent
                guard let o = objs[s] else { continue }
                o.node.removeFromParentNode(); (p < 0 ? scene.rootNode : objs[p]?.node ?? scene.rootNode).addChildNode(o.node)
                continue
            }
            let o = Obj(); o.kind = r["k"] as? String ?? "g"
            o.node.name = r["n"] as? String
            o.node.renderingOrder = Int(num(r["ro"]) * 10)
            if o.kind == "L" { addLight(o, r) }
            if o.kind == "p" { o.node.isHidden = true }   // (the spray is drawn by its own node)
            objs[s]?.node.removeFromParentNode()
            objs[s] = o
            (p < 0 ? scene.rootNode : objs[p]?.node ?? scene.rootNode).addChildNode(o.node)
        }
        for r in J["geo"] as? [[String: Any]] ?? [] { loadGeo(r) }
        for r in J["tex"] as? [[String: Any]] ?? [] { let id = int(r["id"]); texs[id] = Tex(rec: r, image: nil); loadTex(id) }
        var touched = Set<Int>()   // materials whose textures changed
        lap("changes")
        for v in J["tup"] as? [NSNumber] ?? [] { let id = v.intValue; loadTex(id); for (mid, m) in mats where usesTex(m.rec, id) { touched.insert(mid) } }
        for r in J["mat"] as? [[String: Any]] ?? [] { let id = int(r["id"]); updateMat(id, r); touched.remove(id) }
        for mid in touched { if let m = mats[mid] { updateMat(mid, m.rec) } }
        lap("textures")
        for b in J["bind"] as? [[Any]] ?? [] where b.count >= 5 {
            let s = int(b[0]); guard let o = objs[s] else { continue }
            let gid = int(b[1])
            o.node.renderingOrder = Int(num(b[4]) * 10)
            if gid < 0 { order(o); continue }
            if let old = o.bind { geoUsers[old.gid]?.remove(s) }
            o.bind = (gid, (b[2] as? [NSNumber] ?? []).map(\.intValue), int(b[3]))
            geoUsers[gid, default: []].insert(s)
            if o.kind != "i" { build(s) }
        }
        for r in J["gup"] as? [[String: Any]] ?? [] {
            if let slot = r["inst"] as? NSNumber { build(slot.intValue); continue }
            loadGeo(r)
            for s in geoUsers[int(r["id"])] ?? [] { build(s) }
        }
        lap("geometry")
        for v in J["rm"] as? [NSNumber] ?? [] {
            let s = v.intValue
            guard let o = objs.removeValue(forKey: s) else { continue }
            if let b = o.bind { geoUsers[b.gid]?.remove(s) }
            o.node.removeFromParentNode()
        }
    }

    private func usesTex(_ rec: [String: Any], _ id: Int) -> Bool { ["map", "emissiveMap", "alphaMap"].contains { int(rec[$0]) == id && rec[$0] != nil } }

    private func addLight(_ o: Obj, _ r: [String: Any]) {
        let t = r["lt"] as? String ?? ""
        let c = (r["lc"] as? [NSNumber] ?? [1, 1, 1]).map(\.doubleValue), k = num(r["li"])
        guard t == "DirectionalLight" else { return }   // (the hemisphere light is in every lit material's finish: SceneKit has none)
        let l = SCNLight(); l.type = .directional
        l.intensity = CGFloat(k * 1000)
        l.color = CGColor(colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!, components: [CGFloat(c[0]), CGFloat(c[1]), CGFloat(c[2]), 1])!
        o.node.light = l
        o.light = t
    }

    /// Each object's place, scale and whether it shows: 11 numbers a slot.
    private func place(_ xf: [Float]) {
        for (s, o) in objs {
            let b = s * per
            guard b + 11 <= xf.count else { continue }
            var same = true
            for k in 0..<11 where xf[b + k] != o.last[k] { same = false; break }
            if same { continue }
            for k in 0..<11 { o.last[k] = xf[b + k] }
            o.node.simdPosition = SIMD3(xf[b], xf[b + 1], xf[b + 2])
            o.node.simdOrientation = simd_quatf(ix: xf[b + 3], iy: xf[b + 4], iz: xf[b + 5], r: xf[b + 6])
            o.node.simdScale = SIMD3(xf[b + 7], xf[b + 8], xf[b + 9])
            if o.kind != "p" { o.node.isHidden = xf[b + 10] < 0.5 }
            if o.light != nil { o.node.simdLook(at: .zero, up: SIMD3(0, 1, 0), localFront: SIMD3(0, 0, -1)) }   // (a three.js directional light shines from where it is towards its target, the origin)
        }
    }

    // MARK: geometry

    private func loadGeo(_ r: [String: Any]) {
        let id = int(r["id"])
        let old = geos[id]
        var g = Geo()
        let attrs = r["a"] as? [String: [Any]] ?? [:]
        for (k, a) in attrs where a.count > 3 { g.vers[k] = int(a[3]) }
        g.vers["@index"] = int(r["iv"])
        func same(_ name: String) -> Bool { old != nil && old?.vers[name] == g.vers[name] && attrs[name] != nil }
        func get(_ name: String) -> [Float]? { attrs[name] == nil ? nil : typed(call("attr", [id, name]), Float.self) }
        g.pos = same("position") ? old!.pos : get("position") ?? []
        g.nor = same("normal") ? old!.nor : get("normal")
        g.uv = same("uv") ? old!.uv : get("uv")
        g.uv3 = attrs["nxw"] == nil ? nil : same("nxw") ? old!.uv3 : get("nxw")   // (the wake ribbon's wave height and white water)
        if attrs["u"] != nil, same("u"), same("color") || attrs["color"] == nil, let o = old { g.uv = o.uv; g.uv2 = o.uv2 }
        else if let u = get("u") {   // the wake ribbon's own data — (across, age) and (strength, how much of the body shows) — as texture coordinates, which nothing colour-manages
            let n = g.count, c = get("color"), cn = int(attrs["color"]?.first)
            var a = [Float](repeating: 0, count: n * 2), b = [Float](repeating: 1, count: n * 2)
            for i in 0..<n where i * 3 + 2 < u.count {
                a[i * 2] = u[i * 3]; a[i * 2 + 1] = u[i * 3 + 1]; b[i * 2] = u[i * 3 + 2]
                if let c, cn == 4, i * 4 + 3 < c.count { b[i * 2 + 1] = c[i * 4 + 3] }
            }
            g.uv = a; g.uv2 = b
        } else if same("color"), let o = old { g.col = o.col; g.colN = o.colN }
        else if let c = get("color") { g.col = c; g.colN = max(3, int(attrs["color"]?.first)) }
        if int(r["idx"]) > 0, let o = old, o.hasIndex, o.vers["@index"] == g.vers["@index"], o.idx.count == int(r["idx"]) { g.idx = o.idx; g.hasIndex = true }
        else if int(r["idx"]) > 0, let i = typed(call("index", [id]), UInt32.self) { g.idx = i; g.hasIndex = true }
        else { g.idx = (0..<UInt32(g.count)).map { $0 } }
        for gr in r["gr"] as? [[NSNumber]] ?? [] where gr.count == 3 { g.groups.append((gr[0].intValue, gr[1].intValue, gr[2].intValue)) }
        if let dr = r["dr"] as? [NSNumber], dr.count == 2 { g.range = (dr[0].intValue, dr[1].intValue) }
        geos[id] = g
    }

    private static func source(_ a: [Float], _ sem: SCNGeometrySource.Semantic, _ comps: Int) -> SCNGeometrySource {
        SCNGeometrySource(data: a.withUnsafeBufferPointer { Data(buffer: $0) }, semantic: sem, vectorCount: a.count / comps, usesFloatComponents: true,
                          componentsPerVector: comps, bytesPerComponent: 4, dataOffset: 0, dataStride: comps * 4)
    }

    /// (Re)builds the SceneKit geometry an object draws: its geometry with its materials, one element per group.
    private func build(_ s: Int) {
        guard let o = objs[s], let b = o.bind, var g = geos[b.gid] else { return }
        if o.kind == "p" { return }
        let ms = b.mids.compactMap { mats[$0] }
        guard !ms.isEmpty, g.count > 0 else { o.node.geometry = nil; return }
        if !hide.isEmpty, ms.contains(where: { hide.contains($0.tag) || ($0.vc && hide.contains("vc")) || hide.contains($0.rec["type"] as? String ?? "") }) { o.node.geometry = nil; return }
        if o.kind == "i" {   // an instanced mesh: its copies baked into one geometry
            guard let inst = typed(call("inst", [s]), Float.self) else { return }
            let colors = typed(call("instColor", [s]), Float.self)
            let n = min(b.count, inst.count / 16), vc = g.count
            var pos = [Float](), nor = [Float](), uv = [Float](), col = [Float](), idx = [UInt32]()
            pos.reserveCapacity(n * vc * 3); idx.reserveCapacity(n * g.idx.count)
            for i in 0..<n {
                let m = inst[(i * 16)..<(i * 16 + 16)].map { $0 }
                let M = simd_float4x4(SIMD4(m[0], m[1], m[2], m[3]), SIMD4(m[4], m[5], m[6], m[7]), SIMD4(m[8], m[9], m[10], m[11]), SIMD4(m[12], m[13], m[14], m[15]))
                let N = simd_float3x3(SIMD3(m[0], m[1], m[2]), SIMD3(m[4], m[5], m[6]), SIMD3(m[8], m[9], m[10])).inverse.transpose
                for v in 0..<vc {
                    let p = M * SIMD4(g.pos[v * 3], g.pos[v * 3 + 1], g.pos[v * 3 + 2], 1)
                    pos += [p.x, p.y, p.z]
                    if let gn = g.nor { let q = simd_normalize(N * SIMD3(gn[v * 3], gn[v * 3 + 1], gn[v * 3 + 2])); nor += [q.x, q.y, q.z] }
                    if let gu = g.uv { uv += [gu[v * 2], gu[v * 2 + 1]] }
                    if let colors, i * 3 + 2 < colors.count { col += [colors[i * 3], colors[i * 3 + 1], colors[i * 3 + 2], 1] }
                }
                let base = UInt32(i * vc)
                idx += g.idx.map { $0 + base }
            }
            g = Geo(pos: pos, nor: g.nor == nil ? nil : nor, uv: g.uv == nil ? nil : uv, uv2: nil, uv3: nil, col: col.isEmpty ? nil : col, colN: 4, idx: idx, hasIndex: true, groups: [], range: (0, Int.max))
            if !col.isEmpty, !instColors.contains(s) { instColors.insert(s); for mid in b.mids { if var m = mats[mid], !m.vc { m.vc = true; mats[mid] = m; finish(mid) } } }
        }
        let wantsColor = ms.contains { $0.vc }
        let key = "\(b.gid)/\(wantsColor)"
        var src = o.kind == "i" ? [] : sourceCache[key] ?? []
        if src.isEmpty {
            src = [Self.source(g.pos, .vertex, 3)]
            if let n = g.nor, n.count == g.pos.count { src.append(Self.source(n, .normal, 3)) }
            if let u = g.uv, u.count / 2 == g.count { src.append(Self.source(u, .texcoord, 2)) }
            if let u = g.uv2, u.count / 2 == g.count { src.append(Self.source(u, .texcoord, 2)) }
            if let u = g.uv3, u.count / 2 == g.count { src.append(Self.source(u, .texcoord, 2)) }
            if wantsColor, let c = g.col, c.count / g.colN == g.count {
                var c4 = c
                if g.colN == 3 { c4 = []; c4.reserveCapacity(g.count * 4); for i in 0..<g.count { c4 += [c[i * 3], c[i * 3 + 1], c[i * 3 + 2], 1] } }
                src.append(Self.source(c4, .color, 4))
            }
            if o.kind != "i" { sourceCache[key] = src }
        }
        let lines = o.kind == "l" || o.kind == "s"
        var idx = g.idx
        if o.kind == "l" { var seg = [UInt32](); for i in 0..<max(idx.count - 1, 0) { seg += [idx[i], idx[i + 1]] }; idx = seg }
        let lo = max(g.range.start, 0), hi = g.range.count >= Int.max / 2 ? idx.count : min(idx.count, lo + g.range.count)
        var els: [SCNGeometryElement] = [], elMats: [SCNMaterial] = []
        func element(_ a: Int, _ z: Int) -> SCNGeometryElement? {
            let a = max(a, lo), z = min(z, hi), per = lines ? 2 : 3
            let n = (z - a) / per * per
            guard n > 0 else { return nil }
            let sub = Array(idx[a..<(a + n)])
            return SCNGeometryElement(data: sub.withUnsafeBufferPointer { Data(buffer: $0) }, primitiveType: lines ? .line : .triangles, primitiveCount: n / per, bytesPerIndex: 4)
        }
        if g.groups.isEmpty || ms.count == 1 && b.mids.count == 1 {
            if let e = element(0, idx.count) { els.append(e); elMats.append(ms[0].m) }
        } else {
            for gr in g.groups {
                guard let e = element(gr.start, gr.count >= Int.max / 2 ? idx.count : gr.start + gr.count) else { continue }
                let mid = gr.mat < b.mids.count ? b.mids[gr.mat] : b.mids[0]
                guard let m = mats[mid] else { continue }
                els.append(e); elMats.append(m.m)
            }
        }
        guard !els.isEmpty else { o.node.geometry = nil; return }
        let geo = SCNGeometry(sources: src, elements: els)
        geo.materials = elMats
        if ms.contains(where: { ["sea", "sand", "foam", "wake"].contains($0.tag) }) {   // (moved on the GPU: don't let SceneKit cull it by where its vertices start)
            let (mn, mx) = geo.boundingBox
            geo.boundingBox = (SCNVector3(mn.x, mn.y - 8, mn.z), SCNVector3(mx.x, mx.y + 8, mx.z))
        }
        o.node.geometry = geo
        order(o)
    }

    /// Draw order, as three.js has it: everything solid first, then everything see-through, each in its render order.
    private func order(_ o: Obj) {
        guard let b = o.bind else { return }
        let ms = b.mids.compactMap { mats[$0] }
        var base = o.node.renderingOrder
        if base >= 5000 { base -= 10000 }
        if ms.contains(where: { $0.tag == "sky" }) { o.node.renderingOrder = -1000; return }
        let see = ms.contains { ($0.rec["tr"] as? Bool ?? false) || $0.tag == "foam" || $0.tag == "wake" }
        o.node.renderingOrder = see ? 10000 + base : base
    }

    // MARK: materials

    private func linear(_ c: [NSNumber]?, _ k: Double = 1) -> CGColor {
        let v = (c ?? [1, 1, 1]).map { CGFloat($0.doubleValue * k) }
        return CGColor(colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!, components: [v.count > 0 ? v[0] : 1, v.count > 1 ? v[1] : 1, v.count > 2 ? v[2] : 1, 1])!
    }

    private func updateMat(_ id: Int, _ r: [String: Any]) {
        let tag = r["tag"] as? String ?? ""
        let m: SCNMaterial
        if let old = mats[id] { m = old.m; mats[id]?.rec = r } else {
            m = SCNMaterial()
            mats[id] = Mat(rec: r, m: m, tag: tag, vc: r["vc"] as? Bool ?? false)
            switch tag {
            case "sky":
                m.lightingModel = .constant; m.cullMode = .front; m.writesToDepthBuffer = false; m.readsFromDepthBuffer = false
                m.shaderModifiers = [.geometry: WaterShaders.skyGeometry, .fragment: WaterShaders.skyFragment]
            case "sea":
                m.lightingModel = .constant; m.isDoubleSided = true
                m.shaderModifiers = [.geometry: WaterShaders.seaGeometry(surfK), .fragment: WaterShaders.seaFragment]
            case "sand":
                m.lightingModel = .constant; m.isDoubleSided = true
                m.shaderModifiers = [.geometry: WaterShaders.sandGeometry(surfK), .fragment: WaterShaders.sandFragment]
            case "foam":
                m.lightingModel = .constant; m.isDoubleSided = true; m.blendMode = .alpha; m.writesToDepthBuffer = false
                m.shaderModifiers = [.geometry: WaterShaders.foamGeometry(surfK), .fragment: WaterShaders.foamFragment]
            case "wake":
                m.lightingModel = .constant; m.isDoubleSided = true; m.blendMode = .alpha; m.writesToDepthBuffer = false
                m.shaderModifiers = [.geometry: WaterShaders.wakeGeometry(surfK), .fragment: WaterShaders.wakeFragment]
            case "led":
                m.lightingModel = .constant
                m.shaderModifiers = [.geometry: WaterShaders.ledGeometry, .fragment: WaterShaders.ledFragment]
            default: break
            }
            if !tag.isEmpty { shaderMats[tag, default: []].append(m) }
            if plain { m.shaderModifiers = nil; m.lightingModel = .constant; m.diffuse.contents = NSColor.magenta }
        }
        if plain && !tag.isEmpty { return }
        if tag != "led" { m.diffuse.contents = NSColor.white }
        if tag == "led" {
            if let g = r["grid"] as? [NSNumber], g.count == 2 { m.setValue(NSValue(point: NSPoint(x: g[0].doubleValue, y: g[1].doubleValue)), forKey: "uGrid") }
            m.setValue(NSNumber(value: num(r["dis"])), forKey: "uDis"); m.setValue(NSNumber(value: num(r["gain"])), forKey: "uGain")
            if let t = texs[int(r["map"])], let img = t.image {
                m.diffuse.contents = img; texture(m.diffuse, t.rec)
                m.diffuse.magnificationFilter = .nearest; m.diffuse.minificationFilter = .nearest; m.diffuse.mipFilter = .none
            }
            return
        }
        if !tag.isEmpty {
            if tag == "spray" || tag == "shader" { m.colorBufferWriteMask = []; m.writesToDepthBuffer = false }
            return
        }
        // three.js's MeshStandardMaterial / MeshBasicMaterial / LineBasicMaterial
        let type = r["type"] as? String ?? ""
        let lit = type == "MeshStandardMaterial" || type == "MeshPhysicalMaterial" || type == "MeshLambertMaterial" || type == "MeshPhongMaterial"
        m.lightingModel = lit ? .physicallyBased : .constant
        let color = linear(r["c"] as? [NSNumber])
        let map = r["map"] != nil ? texs[int(r["map"])] : nil
        if let map, let img = map.image {
            m.diffuse.contents = img
            texture(m.diffuse, map.rec)
            let c = (r["c"] as? [NSNumber] ?? [1, 1, 1]).map(\.doubleValue)
            m.multiply.contents = c.allSatisfy({ $0 >= 0.999 }) ? NSColor.white : color
        } else { m.diffuse.contents = color; m.multiply.contents = NSColor.white }
        if lit {
            m.roughness.contents = NSNumber(value: num(r["rough"] ?? 1))
            m.metalness.contents = NSNumber(value: num(r["metal"] ?? 0))
            let ei = num(r["ei"] ?? 1)
            if let em = r["emissiveMap"], let t = texs[int(em)], let img = t.image { m.emission.contents = img; texture(m.emission, t.rec); m.emission.intensity = CGFloat(ei) }
            else if let e = r["em"] as? [NSNumber], e.contains(where: { $0.doubleValue > 0 }) { m.emission.contents = linear(e, ei); m.emission.intensity = 1 }
            else { m.emission.contents = NSColor.black }
        }
        let side = int(r["side"])
        m.isDoubleSided = side == 2
        m.cullMode = side == 1 ? .front : .back
        let tr = r["tr"] as? Bool ?? false
        m.blendMode = tr ? .alpha : .replace
        m.transparency = CGFloat(tr ? num(r["op"] ?? 1) : 1)
        m.transparencyMode = .aOne
        m.writesToDepthBuffer = r["dw"] as? Bool ?? true
        m.readsFromDepthBuffer = r["dt"] as? Bool ?? true
        let shown = (r["cw"] as? Bool ?? true) && (r["vis"] as? Bool ?? true)
        m.colorBufferWriteMask = shown ? .all : []
        if !shown { m.writesToDepthBuffer = false }
        finish(id)
    }

    /// The shader modifiers a three.js material gets: vertex colours where it uses them, and the finish (hemisphere
    /// fill, tone mapping, haze).
    private func finish(_ id: Int) {
        guard let mm = mats[id], mm.tag.isEmpty, !plain else { return }
        let r = mm.rec, type = r["type"] as? String ?? ""
        let lit = type == "MeshStandardMaterial" || type == "MeshPhysicalMaterial" || type == "MeshLambertMaterial" || type == "MeshPhongMaterial"
        let at = num(r["at"]), tm = r["tm"] as? Bool ?? true, fg = r["fog"] as? Bool ?? true
        let key = "\(lit)\(tm)\(fg)\(at)\(mm.vc)"
        guard key != mm.finishKey else { return }
        mats[id]?.finishKey = key
        var mods: [SCNShaderModifierEntryPoint: String] = [.fragment: WaterShaders.finish(lit: lit, toneMapped: tm, fog: fg ? fog : nil, alphaTest: at)]
        if mm.vc { mods[.geometry] = WaterShaders.vertexColorGeometry; mods[.surface] = WaterShaders.vertexColorSurface }
        mm.m.shaderModifiers = mods
    }

    /// A texture's sampling: wrapping, and how its picture sits on the model's texture coordinates.
    private func texture(_ p: SCNMaterialProperty, _ t: [String: Any]) {
        let w = (t["wrap"] as? [NSNumber] ?? [0, 0]).map(\.intValue)
        func mode(_ v: Int) -> SCNWrapMode { v == 1 ? .repeat : v == 2 ? .mirror : .clamp }
        p.wrapS = mode(w.first ?? 0); p.wrapT = mode(w.count > 1 ? w[1] : 0)
        p.magnificationFilter = (t["near"] as? Bool ?? false) ? .nearest : .linear
        p.minificationFilter = .linear
        p.mipFilter = .linear
        p.maxAnisotropy = 8
        let rep = (t["rep"] as? [NSNumber] ?? [1, 1]).map { Float($0.doubleValue) }, off = (t["off"] as? [NSNumber] ?? [0, 0]).map { Float($0.doubleValue) }
        let flip = t["flipY"] as? Bool ?? true
        var m = SCNMatrix4Identity
        m.m11 = CGFloat(rep[0]); m.m41 = CGFloat(off[0])
        // three.js turns a picture upside down on upload unless told not to; SceneKit's texture coordinates start at the top
        if flip { m.m22 = CGFloat(-rep[1]); m.m42 = CGFloat(1 - off[1]) } else { m.m22 = CGFloat(rep[1]); m.m42 = CGFloat(off[1]) }
        p.contentsTransform = m
    }

    // MARK: textures

    private func loadTex(_ id: Int) {
        guard var t = texs[id] else { return }
        let srgb = t.rec["srgb"] as? Bool ?? true
        if let cv = t.rec["cv"] as? NSNumber, cv.intValue > 0 { canvasImages[cv.intValue] = nil; t.image = canvasImage(cv.intValue, linear: !srgb) }
        else if int(t.rec["glb"]) >= 0, t.rec["glb"] != nil, let b = bytes(call("texBytes", [id])), let src = CGImageSourceCreateWithData(Data(b) as CFData, nil) {
            t.image = CGImageSourceCreateImageAtIndex(src, 0, nil)
        }
        texs[id] = t
    }

    /// A canvas's picture, replayed from what the script drew on it (cached until it is drawn on again).
    private func canvasImage(_ id: Int, linear: Bool) -> CGImage? {
        guard let s = call("canvas", [id])?.toString(), !s.isEmpty, let J = (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] else { return nil }
        let ver = int(J["ver"])
        if let c = canvasImages[id], c.ver == ver { return c.img }
        guard let img = canvas2D.render(width: int(J["w"]), height: int(J["h"]), ops: J["ops"] as? [[Any]] ?? [], linear: linear) else { return nil }
        canvasImages[id] = (ver, img)
        return img
    }

    // MARK: per-frame shader numbers

    private func uniforms(_ u: [Float], camPos: SIMD3<Float>) {
        func v3(_ a: Float, _ b: Float, _ c: Float) -> NSValue { NSValue(scnVector3: SCNVector3(CGFloat(a), CGFloat(b), CGFloat(c))) }
        func v4(_ i: Int) -> NSValue { NSValue(scnVector4: SCNVector4(CGFloat(u[i]), CGFloat(u[i + 1]), CGFloat(u[i + 2]), CGFloat(u[i + 3]))) }
        let t = NSNumber(value: u[0]), sunV = v3(u[1], u[2], u[3]), camV = v3(camPos.x, camPos.y, camPos.z)
        let camV4 = NSValue(scnVector4: SCNVector4(CGFloat(camPos.x), CGFloat(camPos.y), CGFloat(camPos.z), 1))
        var surf: [(String, NSValue)] = []
        var k = 4
        for i in 0..<surfK.NS { surf.append(("uSw\(i)", v4(k))); k += 4 }
        k = 32
        for i in 0..<surfK.NC { surf.append(("uCw\(i)", v4(k))); k += 4 }
        k = 48
        for i in 0..<surfK.NB { surf.append(("uBar\(i)", NSValue(scnVector4: SCNVector4(CGFloat(u[k]), CGFloat(u[k + 1]), CGFloat(u[k + 2]), 0)))); k += 3 }   // (every argument a geometry modifier has is a float4: SceneKit lays them out without surprises then)
        k = 57
        for n in ["A", "B", "C", "D", "E"] { surf.append(("uS\(n)", v4(k))); k += 4 }
        for (tag, list) in shaderMats {
            for m in list {
                switch tag {
                case "sky":
                    m.setValue(NSNumber(value: u[84]), forKey: "uSkyT"); m.setValue(NSNumber(value: u[85]), forKey: "uSkyTw"); m.setValue(sunV, forKey: "uSun")
                case "sea", "wake":
                    if tag == "sea" { for (key, v) in surf { m.setValue(v, forKey: key) } }
                    m.setValue(t, forKey: "uT"); m.setValue(NSNumber(value: u[80]), forKey: "uWash"); m.setValue(NSNumber(value: u[78]), forKey: "uTw"); m.setValue(NSNumber(value: u[79]), forKey: "uNt")
                    m.setValue(sunV, forKey: "uSun"); m.setValue(camV, forKey: "uCam"); m.setValue(v3(u[81], u[82], u[83]), forKey: "uCraft")
                    if tag == "wake" { m.setValue(camV4, forKey: "uCamG") }
                case "sand":
                    for (key, v) in surf { m.setValue(v, forKey: key) }
                    m.setValue(sunV, forKey: "uSun"); m.setValue(camV, forKey: "uCam")
                case "foam":
                    m.setValue(t, forKey: "uT"); m.setValue(camV4, forKey: "uCamG")
                default: break
                }
            }
        }
    }

    // MARK: spray

    private func buildSpray(camPos: SIMD3<Float>, camQ: simd_quatf, fov: Float) {
        guard let sp = call("spray"), let pos = typed(sp.objectForKeyedSubscript("pos"), Float.self), let alpha = typed(sp.objectForKeyedSubscript("a"), Float.self),
              let size = typed(sp.objectForKeyedSubscript("s"), Float.self) else { spray.geometry = nil; return }
        let np = min(alpha.count, size.count, pos.count / 3)
        let right = camQ.act(SIMD3<Float>(1, 0, 0)), up = camQ.act(SIMD3<Float>(0, 1, 0)), fwd = camQ.act(SIMD3<Float>(0, 0, -1))
        let sc = Float(viewSize.height * min(pixelScale, 1.75)) / (2 * tan(fov * .pi / 360))   // pixels per metre, one metre away
        var v = [Float](), d = [Float](), idx = [UInt32]()
        v.reserveCapacity(4096 * 3); d.reserveCapacity(4096 * 4); idx.reserveCapacity(4096 * 2)
        let corners: [(Float, Float)] = [(-1, -1), (1, -1), (1, 1), (-1, 1)]
        var n: UInt32 = 0
        for i in 0..<np where alpha[i] > 0.004 {
            let p = SIMD3<Float>(pos[i * 3], pos[i * 3 + 1], pos[i * 3 + 2])
            let depth = simd_dot(p - camPos, fwd)
            guard depth > 0.3 else { continue }
            let px = size[i] * sc / depth                      // how many pixels across the fleck would be
            let shown = min(max(px, 1.6), 48)
            let a = alpha[i] * smooth(1.2, 4.5, depth) * min(max(px * 0.6, 0), 1)
            guard a > 0.01 else { continue }
            let half = shown * depth / sc * 0.5
            for (cx, cy) in corners {
                let q = p + right * (cx * half) + up * (cy * half)
                v.append(q.x); v.append(q.y); v.append(q.z)
                d.append(cx * 0.5 + 0.5); d.append(cy * 0.5 + 0.5); d.append(a); d.append(1)
            }
            idx += [n, n + 1, n + 2, n, n + 2, n + 3]
            n += 4
        }
        guard n > 0 else { spray.geometry = nil; return }
        let g = SCNGeometry(sources: [Self.source(v, .vertex, 3), Self.source(d, .color, 4)],
                            elements: [SCNGeometryElement(data: idx.withUnsafeBufferPointer { Data(buffer: $0) }, primitiveType: .triangles, primitiveCount: idx.count / 3, bytesPerIndex: 4)])
        g.materials = [sprayMat]
        spray.geometry = g
    }

    private func smooth(_ a: Float, _ b: Float, _ x: Float) -> Float { let t = max(0, min(1, (x - a) / (b - a))); return t * t * (3 - 2 * t) }

    // MARK: Scoreboard

    private static func srgb(_ hex: Int, _ a: CGFloat = 1) -> CGColor {
        CGColor(srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: a)
    }
    private static func font(_ name: String, _ size: CGFloat) -> CTFont { CTFontCreateWithName(name as CFString, size, nil) }
    private static func line(_ s: String, _ font: CTFont, _ color: CGColor, kern: CGFloat = 0) -> (line: CTLine, width: CGFloat) {
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
            NSAttributedString.Key(kCTKernAttributeName as String): kern,
        ]
        let l = CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: attrs))
        return (l, CGFloat(CTLineGetTypographicBounds(l, nil, nil, nil)) - (s.isEmpty ? 0 : kern))
    }
    private static func hex(_ s: String?) -> CGColor {
        guard let s, s.hasPrefix("#"), let v = Int(s.dropFirst(), radix: 16) else { return srgb(0xffffff) }
        return srgb(v)
    }

    /// A card drawn top-down in points, at the screen's pixel density.
    private func card(_ size: CGSize, _ draw: (CGContext) -> Void) -> CGImage? {
        let k = max(1, min(pixelScale, 3))
        let W = Int((size.width * k).rounded(.up)), H = Int((size.height * k).rounded(.up))
        guard W > 0, H > 0, let c = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        c.scaleBy(x: k, y: k)
        c.translateBy(x: 0, y: size.height); c.scaleBy(x: 1, y: -1)      // y runs down the card, like the web page's layout
        c.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        draw(c)
        return c.makeImage()
    }
    private func text(_ c: CGContext, _ l: (line: CTLine, width: CGFloat), x: CGFloat, baseline: CGFloat) {
        c.textPosition = CGPoint(x: x, y: baseline)
        CTLineDraw(l.line, c)
    }
    private func fill(_ c: CGContext, _ r: CGRect, _ color: CGColor, radius: CGFloat = 0) {
        c.setFillColor(color)
        if radius > 0 { c.addPath(CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)); c.fillPath() } else { c.fill(r) }
    }
    private func show(_ node: SCNNode, _ img: CGImage?) {
        guard let img else { node.isHidden = true; return }
        node.geometry?.firstMaterial?.diffuse.contents = img
        node.isHidden = false
    }

    /// How much bigger than the web page's fixed sizes to draw, so the board stays readable on a big display.
    private var hudScale: CGFloat { max(1, viewSize.height / 900) }

    /// Redraws the leaderboard, the winner banner and the camera caption from the script's scoreboard.
    private func drawHud() {
        guard let s = call("hud")?.toString(), let H = (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] else { return }
        let z = hudScale
        let orange = Self.srgb(0xff7a1a), ink = Self.srgb(0x0b0b0c), white = Self.srgb(0xffffff)
        let bold = "HelveticaNeue-Bold", heavyItalic = "HelveticaNeue-BoldItalic", medium = "HelveticaNeue-Medium"

        let rows = H["rows"] as? [[String: Any]] ?? []
        if H["board"] as? Bool ?? true, !rows.isEmpty {
            let head: CGFloat = 30 * z, rowH: CGFloat = 32 * z
            var w: CGFloat = 214 * z   // wider if a row needs it: number, chip, name, holeshot badge, gap
            for r in rows {
                let name = Self.line(r["name"] as? String ?? "", Self.font(bold, 11 * z), white, kern: 1.1 * z)
                let gap = Self.line(r["gap"] as? String ?? "", Self.font(medium, 12 * z), white)
                let badge: CGFloat = (r["hs"] as? Bool ?? false) ? 30 * z : 0
                w = max(w, 78 * z + name.width + badge + 12 * z + gap.width + 12 * z)
            }
            boardSize = CGSize(width: w, height: head + rowH * CGFloat(rows.count))
            show(boardNode, card(boardSize) { c in
                c.addPath(CGPath(roundedRect: CGRect(origin: .zero, size: self.boardSize), cornerWidth: 8 * z, cornerHeight: 8 * z, transform: nil)); c.clip()
                self.fill(c, CGRect(origin: .zero, size: self.boardSize), Self.srgb(0x080a0e, 0.62))
                self.fill(c, CGRect(x: 0, y: 0, width: w, height: head), orange)
                let hf = Self.font(bold, 12 * z)
                self.text(c, Self.line(H["lap"] as? String ?? "", hf, ink, kern: 1 * z), x: 12 * z, baseline: 20 * z)
                let clock = Self.line(H["clock"] as? String ?? "", hf, ink, kern: 1 * z)
                self.text(c, clock, x: w - 12 * z - clock.width, baseline: 20 * z)
                for (i, r) in rows.enumerated() {
                    let y = head + rowH * CGFloat(i), base = y + 21 * z
                    if i > 0 { self.fill(c, CGRect(x: 0, y: y, width: w, height: max(1, z)), Self.srgb(0xffffff, 0.07)) }
                    self.text(c, Self.line("\(i + 1)", Self.font(bold, 13 * z), Self.srgb(0xffffff, 0.85)), x: 12 * z, baseline: base)
                    let chip = r["chip"] as? [String] ?? []
                    let num = Self.line("\((r["id"] as? NSNumber)?.intValue ?? 0)", Self.font(heavyItalic, 13 * z), Self.hex(chip.count > 1 ? chip[1] : nil))
                    let cw = max(36 * z, num.width + 12 * z), chipR = CGRect(x: 33 * z, y: y + 6 * z, width: cw, height: 20 * z)
                    self.fill(c, chipR.insetBy(dx: -z, dy: -z), Self.srgb(0xffffff, 0.25), radius: 5 * z)
                    self.fill(c, chipR, Self.hex(chip.first), radius: 4 * z)
                    self.text(c, num, x: chipR.midX - num.width / 2, baseline: base - 0.5 * z)
                    let name = Self.line(r["name"] as? String ?? "", Self.font(bold, 11 * z), Self.srgb(0xffffff, 0.9), kern: 1.1 * z)
                    let nx = chipR.maxX + 9 * z
                    self.text(c, name, x: nx, baseline: base - 0.5 * z)
                    if r["hs"] as? Bool ?? false {
                        let hs = Self.line("HS", Self.font(bold, 9 * z), ink, kern: 0.4 * z)
                        let br = CGRect(x: nx + name.width + 7 * z, y: y + 9.5 * z, width: hs.width + 8 * z, height: 13 * z)
                        self.fill(c, br, orange, radius: 3 * z)
                        self.text(c, hs, x: br.minX + 4 * z, baseline: br.maxY - 3.2 * z)
                    }
                    let gap = Self.line(r["gap"] as? String ?? "", Self.font(medium, 12 * z), white)
                    self.text(c, gap, x: w - 12 * z - gap.width, baseline: base)
                }
            })
        } else { boardNode.isHidden = true }

        if let win = H["win"] as? [String: Any] {
            let chip = win["chip"] as? [String] ?? []
            let title = Self.line("\(win["name"] as? String ?? "") WINS", Self.font(heavyItalic, 34 * z), white, kern: 1.4 * z)
            let num = Self.line("\((win["id"] as? NSNumber)?.intValue ?? 0)", Self.font(heavyItalic, 30 * z), Self.hex(chip.count > 1 ? chip[1] : nil))
            let sub = Self.line(win["sub"] as? String ?? "", Self.font(medium, 12 * z), Self.srgb(0xffffff, 0.75), kern: 1.7 * z)
            let chipW = max(52 * z, num.width + 24 * z)
            let inner: CGFloat = max(chipW + 14 * z + title.width, sub.width)
            let w: CGFloat = 52 * z + inner, h: CGFloat = 90 * z
            winSize = CGSize(width: w, height: h)
            show(winNode, card(winSize) { c in
                c.addPath(CGPath(roundedRect: CGRect(origin: .zero, size: self.winSize), cornerWidth: 6 * z, cornerHeight: 6 * z, transform: nil)); c.clip()
                self.fill(c, CGRect(origin: .zero, size: self.winSize), Self.srgb(0x10202c, 0.82))
                self.fill(c, CGRect(x: 0, y: 0, width: 6 * z, height: h), orange)
                let chipR = CGRect(x: 26 * z, y: 15 * z, width: chipW, height: 42 * z)
                self.fill(c, chipR.insetBy(dx: -z, dy: -z), Self.srgb(0xffffff, 0.25), radius: 5 * z)
                self.fill(c, chipR, Self.hex(chip.first), radius: 4 * z)
                self.text(c, num, x: chipR.midX - num.width / 2, baseline: chipR.maxY - 10.5 * z)
                self.text(c, title, x: chipR.maxX + 14 * z, baseline: 48 * z)
                self.text(c, sub, x: 26 * z, baseline: 74 * z)
            })
            winWanted = true
        } else { winWanted = false }

        let cap = H["cap"] as? String ?? ""
        if H["capOn"] as? Bool ?? false, !cap.isEmpty {
            let l = Self.line(cap, Self.font(bold, 11 * z), Self.srgb(0xffffff, 0.8), kern: 2.4 * z)
            capSize = CGSize(width: l.width + 8 * z, height: 18 * z)
            show(capNode, card(capSize) { c in
                c.setShadow(offset: CGSize(width: 0, height: -1 * z), blur: 3 * z, color: Self.srgb(0x000000, 0.9))
                self.text(c, l, x: 3 * z, baseline: 13 * z)
            })
        } else { capNode.isHidden = true }
    }

    /// Puts the cards where the web page has them: board top left, caption bottom left, winner bottom centre.
    private func layoutHud(fov: Float, near: Float, fade: Float, dt: Float) {
        let d = near * 2 + 0.05                                   // just beyond the near plane, in front of everything
        let halfH = d * tan(fov * .pi / 360), k = 2 * halfH / Float(viewSize.height)   // metres per point
        let W = Float(viewSize.width), H = Float(viewSize.height), z = Float(hudScale)
        func place(_ n: SCNNode, _ size: CGSize, left: Float, top: Float, alpha: Float = 1) {
            let w = Float(size.width), h = Float(size.height)
            n.simdPosition = SIMD3((left + w / 2 - W / 2) * k, (H / 2 - top - h / 2) * k, -d)
            n.simdScale = SIMD3(w * k, h * k, 1)
            n.opacity = CGFloat(alpha)
        }
        if !boardNode.isHidden { place(boardNode, boardSize, left: 22 * z, top: 22 * z) }
        if !capNode.isHidden { place(capNode, capSize, left: 21 * z, top: H - 22 * z - Float(capSize.height)) }
        winShown += ((winWanted ? 1 : 0) - winShown) * min(1, dt * 5)   // slides up and fades in, like the page's banner
        if winShown < 0.01 && !winWanted { winNode.isHidden = true }
        if !winNode.isHidden {
            place(winNode, winSize, left: (W - Float(winSize.width)) / 2, top: H * 0.96 - Float(winSize.height) + 24 * z * (1 - winShown), alpha: winShown)
        }
        fadeNode.simdPosition = SIMD3(0, 0, -d * 0.999)
        fadeNode.simdScale = SIMD3(W * k * 1.2, H * k * 1.2, 1)
        fadeNode.opacity = CGFloat(max(0, min(1, fade)))
        fadeNode.isHidden = fade <= 0.001
    }
}
