import Foundation

/// The Watercraft Racing scene's own shaders (sky, sea, seabed, wake water, wake foam, the blimp's LED screen), ported
/// from the game's GLSL (Saver/watercraft/game/renderer.js and surf.js) to SceneKit shader modifiers in Metal. They
/// work out the same things in the same way; only the language differs. Colour handling follows what three.js does
/// with them in the browser: shaders that tone-map end in jrFilm (ACES, as the page's renderer), and ones that write
/// their colour straight to the screen end in jrDec, so SceneKit's sRGB output shows the same value.
enum WaterShaders {
    /// For checks (WATER_DEBUG): "noeta" leaves the waves out of the wake ribbons, "nolift" their lift off the sea.
    static let debug = ProcessInfo.processInfo.environment["WATER_DEBUG"] ?? ""
    /// The surf model's constants, from the script (they are numbers in its GLSL).
    struct Surf { var BR = 0.4, BETA = 0.84, SKW = 0.6, RL = 30.0, RU = 0.5, SG = 0.1, NS = 7, NC = 4, NB = 3 }

    static let common = """
    float3 jrFit(float3 v) { float3 a = v * (v + 0.0245786) - 0.000090537; float3 b = v * (0.983729 * v + 0.4329510) + 0.238081; return a / b; }
    float3 jrFilm(float3 c) {
      float3x3 mi = float3x3(float3(0.59719, 0.07600, 0.02840), float3(0.35458, 0.90834, 0.13383), float3(0.04823, 0.01566, 0.83777));
      float3x3 mo = float3x3(float3(1.60475, -0.10208, -0.00327), float3(-0.53108, 1.10813, -0.07276), float3(-0.07367, -0.00605, 1.07602));
      c = mi * (c * (0.95 / 0.6));
      c = mo * jrFit(c);
      return clamp(c, 0.0, 1.0);
    }
    float3 jrDec(float3 v) { v = clamp(v, 0.0, 1.0); return select(pow((v + 0.055) / 1.055, float3(2.4)), v / 12.92, v <= 0.04045); }
    float3 jrEnc(float3 v) { v = clamp(v, 0.0, 1.0); return select(1.055 * pow(v, float3(1.0 / 2.4)) - 0.055, v * 12.92, v <= 0.0031308); }
    float wH(float2 p) { float3 p3 = fract(float3(p.x, p.y, p.x) * 0.1031); p3 += dot(p3, p3.yzx + 33.33); return fract((p3.x + p3.y) * p3.z); }
    float wN(float2 p) {
      float2 i = floor(p); float2 f = fract(p); f = f * f * (3.0 - 2.0 * f);
      return mix(mix(wH(i), wH(i + float2(1.0, 0.0)), f.x), mix(wH(i + float2(0.0, 1.0)), wH(i + float2(1.0, 1.0)), f.x), f.y);
    }
    float wRip(float2 p, float t, float4 ow, float2 ow2) {
      return wN(p * 0.11 + t * 0.09) * ow.x + wN(p * 0.27 - t * 0.13) * 0.55 * ow.y + wN(p * 0.73 + t * 0.25) * 0.28 * ow.z + wN(p * 1.9 - t * 0.42) * 0.13 * ow.w
           + wN(p * 4.7 + t * 0.8) * 0.06 * ow2.x + wN(p * 11.3 - t * 1.3) * 0.026 * ow2.y;
    }
    """

    /// surfEta / surfBed (surf.js's SURF.GLSL), with the wave field passed in a struct.
    static func surf(_ k: Surf) -> String {
        func f(_ v: Double) -> String { String(format: "%.4f", v) }
        return """
        struct SurfP { float4 sw[\(k.NS)]; float4 cw[\(k.NC)]; float4 bar[\(k.NB)]; float4 sA; float4 sB; float4 sC; float4 sD; float4 sE; };
        float surfSs(float a, float b, float x) { float k = clamp((x - a) / (b - a), 0.0, 1.0); return k * k * (3.0 - 2.0 * k); }
        float surfDe(float2 p, thread const SurfP& P) { float d = P.sA.x + p.y; for (int i = 0; i < \(k.NB); i++) d += P.bar[i].z * sin(P.bar[i].x * p.x + P.bar[i].y); return d; }
        float surfBed(float2 p, thread const SurfP& P) { float de = surfDe(p, P); if (de >= 0.0) return -P.sA.y * de; return 0.9 * (1.0 - exp(de / 18.0)) - 0.016 * de; }
        float surfEta(float2 p, thread const SurfP& P, thread float4& s, thread float2& r) {
          float d = P.sA.x + p.y, de = surfDe(p, P), h = P.sA.y * de, hc = max(h, 0.02), dp = max(de, 0.0);
          float tx = 1.0 - surfSs(P.sB.x - 50.0, P.sB.x, abs(p.x)), to = 1.0 - surfSs(P.sB.y * 0.72, P.sB.y, d);
          float md = 1.0 - P.sB.z * (0.5 + 0.5 * sin(P.sC.x * p.x + P.sC.y) * sin(P.sC.z * p.x + P.sC.w));
          float2 z = float2(0.0);
          for (int i = 0; i < \(k.NS); i++) {
            float u = min(P.sw[i].y * (dp + P.sE.y), 20.0), e = exp(-2.0 * u), rt = sqrt((1.0 - e) / (1.0 + e));
            float th = P.sw[i].w + (log(1.0 + rt) + u - 0.5 * log(2.0 / (1.0 + e)) + atan(rt)) / P.sA.y - P.sw[i].z * p.x;
            z += P.sw[i].x * float2(cos(th), sin(th));
          }
          float zl = length(z), z2 = zl * zl / (P.sE.x * P.sE.x), z8 = z2 * z2 * z2 * z2;
          float E = zl / sqrt(sqrt(sqrt(1.0 + z8))) * P.sA.w * md * tx, q = E * to * sqrt(sqrt(P.sA.z / hc)) / (\(f(k.BR)) * hc), q4 = q * q * q * q;
          float Ae = \(f(k.BR)) * hc * q / sqrt(sqrt(1.0 + q4)) * (0.62 + 0.38 / (1.0 + 0.4096 * q4)) * surfSs(-0.02, 0.06, h);
          float psi = atan2(z.y, z.x + 1e-9), be = \(f(k.BETA)) * surfSs(0.3, 1.0, q), sk = \(f(k.SKW)) * surfSs(0.05, 0.9, q);
          float p1 = psi - be * (1.0 - cos(psi));
          for (int n = 0; n < 3; n++) p1 -= (p1 + be * (1.0 - cos(p1)) - psi) / (1.0 + be * sin(p1));
          float p2 = p1 + sk * sin(p1), c2 = cos(p2), ru = max(1.0 - dp / \(f(k.RL)), 0.0);
          float eta = Ae * (c2 + 0.5 * sk);
          eta += ru * ru * ru * tx * (\(f(k.RU)) * E * (0.5 + 0.5 * cos(psi - 0.6)) + \(f(k.SG)) * P.sA.w * (sin(P.sD.x * p.x + P.sD.y) + sin(P.sD.z * p.x + P.sD.w)));
          float ch = 0.0;
          for (int j = 0; j < \(k.NC); j++) ch += P.cw[j].z * sin(P.cw[j].w - P.cw[j].x * p.x + P.cw[j].y * p.y);
          eta += ch * P.sB.w * tx * to * surfSs(0.0, 0.6, h);
          s = float4(c2, sin(p2), surfSs(0.8, 1.25, q), Ae); r = float2(q, h);
          return eta;
        }
        """
    }
    /// The wave field's arguments, and the struct built from them in a modifier's body.
    static func surfArgs(_ k: Surf) -> String {
        var a = ""
        for i in 0..<k.NS { a += "float4 uSw\(i);\n" }
        for i in 0..<k.NC { a += "float4 uCw\(i);\n" }
        for i in 0..<k.NB { a += "float4 uBar\(i);\n" }
        for n in ["A", "B", "C", "D", "E"] { a += "float4 uS\(n);\n" }
        return a
    }
    static func surfStruct(_ k: Surf) -> String {
        var b = "SurfP P;\n"
        for i in 0..<k.NS { b += "P.sw[\(i)] = uSw\(i);\n" }
        for i in 0..<k.NC { b += "P.cw[\(i)] = uCw\(i);\n" }
        for i in 0..<k.NB { b += "P.bar[\(i)] = uBar\(i);\n" }
        b += "P.sA = uSA; P.sB = uSB; P.sC = uSC; P.sD = uSD; P.sE = uSE;\n"
        return b
    }

    // MARK: sky

    static let skyGeometry = """
    #pragma varyings
    float3 vSky;
    #pragma body
    out.vSky = _geometry.position.xyz;
    """
    static let skyFragment = common + """

    float sH(float2 p) { return fract(sin(dot(p, float2(127.1, 311.7))) * 43758.5453); }
    float sN(float2 p) { float2 i = floor(p); float2 f = fract(p); f = f * f * (3.0 - 2.0 * f); return mix(mix(sH(i), sH(i + float2(1.0, 0.0)), f.x), mix(sH(i + float2(0.0, 1.0)), sH(i + float2(1.0, 1.0)), f.x), f.y); }
    float sF(float2 p) { float a = 0.5; float s = 0.0; for (int i = 0; i < 5; i++) { s += a * sN(p); p *= 2.03; a *= 0.5; } return s; }
    #pragma arguments
    float uSkyT;
    float uSkyTw;
    float3 uSun;
    #pragma varyings
    float3 vSky;
    #pragma body
    {
    float3 v = normalize(in.vSky); float3 sun = uSun; float tw = uSkyTw;
    float y = max(v.y, 0.0); float s = max(dot(v, sun), 0.0);
    float2 sh = normalize(sun.xz + 1e-5); float2 vh = v.xz / max(length(v.xz), 1e-4); float az = dot(vh, sh) * 0.5 + 0.5;
    float3 cd = mix(float3(0.80, 0.86, 0.90), float3(0.27, 0.50, 0.74), pow(y, 0.62)) + float3(1.0, 0.9, 0.72) * (pow(s, 600.0) * 6.0 + pow(s, 14.0) * 0.22);
    float3 hz = mix(float3(0.40, 0.36, 0.52), float3(1.0, 0.50, 0.22), pow(az, 3.0));
    float3 ct = mix(hz, mix(float3(0.55, 0.36, 0.50), float3(0.12, 0.17, 0.36), smoothstep(0.02, 0.35, y)), smoothstep(0.0, 0.16, y)); ct = mix(ct, float3(0.05, 0.08, 0.21), smoothstep(0.3, 0.95, y));
    ct += float3(1.0, 0.55, 0.22) * (pow(s, 900.0) * 5.0 + pow(s, 10.0) * 0.45);
    float3 c = mix(cd, ct, tw);
    if (v.y > 0.01) {
      float2 p = v.xz / (v.y + 0.14) * 1.5 + uSkyT * 0.004; float f = sF(p); float cl = smoothstep(0.47, 0.74, f) * smoothstep(0.01, 0.2, v.y);
      float3 kd = float3(0.97, 0.96, 0.94) - 0.05 * smoothstep(0.62, 0.85, f);
      float3 kt = mix(mix(float3(0.30, 0.26, 0.40), float3(0.92, 0.50, 0.40), pow(az, 2.0)), float3(0.18, 0.17, 0.28), smoothstep(0.15, 0.6, y)) - 0.06 * smoothstep(0.62, 0.85, f);
      c = mix(c, mix(kd, kt, tw), cl * 0.86);
    }
    c = mix(c, mix(float3(0.79, 0.84, 0.88), mix(float3(0.34, 0.29, 0.40), float3(0.80, 0.46, 0.28), pow(az, 4.0)), tw), smoothstep(0.09, 0.0, abs(v.y)) * 0.85);
    _output.color = float4(jrDec(pow(clamp(c, 0.0, 1.0), float3(2.2))), 1.0);
    }
    """

    // MARK: sea

    static let waterArgs = """
    float uT;
    float uWash;
    float uTw;
    float uNt;
    float3 uSun;
    float3 uCam;
    float3 uCraft;
    """
    static func seaGeometry(_ k: Surf) -> String {
        surf(k) + "\n#pragma arguments\n" + surfArgs(k) + """
        #pragma varyings
        float3 vW;
        float3 vNm;
        float4 vWv;
        float3 vWd;
        #pragma body
        {
        \(surfStruct(k))
        float4 p = scn_node.modelTransform * _geometry.position;
        float4 s; float4 s2; float2 r; float2 r2;
        float e = surfEta(p.xz, P, s, r);
        float ex = surfEta(p.xz + float2(0.6, 0.0), P, s2, r2), ez = surfEta(p.xz + float2(0.0, 0.4), P, s2, r2);
        out.vNm = normalize(float3(-(ex - e) / 0.6, 1.0, -(ez - e) / 0.4));
        p.y = e; out.vW = p.xyz; out.vWv = s; out.vWd = float3(e - surfBed(p.xz, P), r);
        _geometry.position.y = e;
        }
        """
    }
    static let seaFragment = common + """

    #pragma arguments
    \(waterArgs)
    #pragma varyings
    float3 vW;
    float3 vNm;
    float4 vWv;
    float3 vWd;
    #pragma body
    {
    float3 w = in.vW; float3 Nm = in.vNm; float4 wv = in.vWv; float3 wd = in.vWd;
    float t = uT, wash = uWash, tw = uTw, nt = uNt; float3 sun = uSun, cam = uCam, craft = uCraft;
    float D = wd.x; if (D < 0.004) discard_fragment();
    float3 v = cam - w; float dist = length(v); v /= dist; float2 q = w.xz;
    float2 fw = fwidth(q); float fp = max(fw.x, fw.y);
    float4 ow = float4(1.0) - smoothstep(float4(0.3), float4(0.75), fp * float4(0.11, 0.27, 0.73, 1.9)); float2 ow2 = float2(1.0) - smoothstep(float2(0.3), float2(0.75), fp * float2(4.7, 11.3));
    float e = max(mix(mix(0.045, 0.28, smoothstep(2.0, 40.0, dist)), 5.0, smoothstep(40.0, 1500.0, dist)), fp * 1.5);
    float d0 = wRip(q, t, ow, ow2), dx = wRip(q + float2(e, 0.0), t, ow, ow2) - d0, dz = wRip(q + float2(0.0, e), t, ow, ow2) - d0; float amp = mix(0.9, 0.1, smoothstep(60.0, 1100.0, dist));
    float3 N = normalize(float3(Nm.x / Nm.y - dx / e * amp, 1.0, Nm.z / Nm.y - dz / e * amp));
    float dc = length(q - craft.xz); float ring = wash * exp(-pow((dc - 13.0) / 9.0, 2.0)); N.xz += normalize(q - craft.xz + 0.001) * ring * 0.12 * sin(dc * 1.6 - t * 11.0); N = normalize(N);
    float F = 0.03 + 0.97 * pow(1.0 - max(dot(v, N), 0.0), 5.0); float3 R = reflect(-v, N); R.y = abs(R.y);
    float2 sh = normalize(sun.xz + 1e-5), rh = R.xz / max(length(R.xz), 1e-4); float az = dot(rh, sh) * 0.5 + 0.5; float lum = (1.0 - 0.6 * tw) * (1.0 - 0.8 * nt);
    float3 sk = mix(mix(float3(0.62, 0.70, 0.76), float3(0.20, 0.40, 0.60), pow(R.y, 0.55)), pow(mix(mix(float3(0.36, 0.35, 0.50), float3(1.0, 0.52, 0.24), pow(az, 4.0)), float3(0.12, 0.16, 0.34), pow(R.y, 0.5)), float3(2.2)) * 1.15, tw);
    float3 deep = float3(0.012, 0.085, 0.125) * lum, shal = float3(0.02, 0.19, 0.21) * lum; sk = mix(sk, float3(0.004, 0.008, 0.022) + float3(0.05, 0.032, 0.03) * pow(1.0 - R.y, 7.0), nt);
    float3 body = mix(float3(0.03, 0.27, 0.25) * lum, mix(shal, deep, clamp(d0 * 0.75, 0.0, 1.0)), smoothstep(0.5, 5.0, wd.z));
    body = mix(float3(0.30, 0.27, 0.17) * lum, body, 1.0 - exp(-D * 3.5));
    float crest = clamp(wv.x, 0.0, 1.0), steep = smoothstep(0.03, 0.28, 1.0 - Nm.y), back = 0.35 + 0.65 * pow(max(dot(normalize(-v.xz), normalize(sun.xz)), 0.0), 2.0);
    body += float3(0.012, 0.19, 0.14) * lum * crest * crest * steep * back * smoothstep(0.15, 0.7, wv.w);
    body *= 0.78 + 0.4 * max(dot(Nm, sun), 0.0);
    float3 c = mix(body, sk, F);
    c += mix(float3(1.0, 0.93, 0.8), float3(1.0, 0.5, 0.2), tw) * pow(max(dot(R, sun), 0.0), mix(320.0, 90.0, tw)) * mix(7.0, 4.0, tw) * mix(1.0, 0.12, smoothstep(150.0, 1400.0, dist)) * (1.0 - nt) + nt * float3(0.55, 0.62, 0.8) * pow(max(dot(R, sun), 0.0), 260.0) * 2.5;
    c += float3(0.5) * ring * ring * smoothstep(0.35, 0.9, wN(q * 3.1 + t * 5.0) * 0.6 + wN(q * 7.0 + t * 7.0) * 0.4);
    float ph = atan2(wv.y, wv.x + 1e-6), b = wv.z;
    float I = b * smoothstep(mix(-0.5, -2.6, b), -0.2, ph) * exp(-max(ph, 0.0) * 1.7);
    I = max(I, 0.2 * smoothstep(1.0, 2.5, wd.y) * smoothstep(0.05, 0.4, wd.z));
    I = clamp(max(I, 0.85 * (1.0 - smoothstep(0.0, 0.16, D))), 0.0, 1.0);
    float2 fq = q * float2(1.0, 0.6); float lod = 1.0 - smoothstep(0.25, 0.8, fp * 3.3);
    float fn = wN(fq * 1.1 + float2(t * 0.15, -t * 0.5)) * 0.45 + mix(0.5, wN(fq * 3.3 + float2(-t * 0.2, t * 0.35)), lod) * 0.33 + mix(0.5, wN(q * 8.1 + t * 0.3), lod * lod) * 0.22;
    float foam = smoothstep(1.0 - I * 1.2, 1.3 - I * 1.2, fn) * step(0.001, I);
    c = mix(c, float3(0.90, 0.93, 0.95) * (0.5 + 0.55 * max(dot(normalize(float3(Nm.x * 1.6, Nm.y, Nm.z * 1.6)), sun) + 0.1, 0.0)) * (0.86 + 0.14 * fn) * lum, foam * 0.96);
    float f = 1.0 - exp(-pow(dist / 5200.0, 2.0)); c = mix(c, mix(pow(mix(float3(0.79, 0.84, 0.88), float3(0.34, 0.29, 0.40), tw), float3(2.2)), float3(0.004, 0.006, 0.014), nt), f);
    _output.color = float4(jrFilm(c), 1.0);
    }
    """

    // MARK: sand (the seabed and the beach)

    static func sandGeometry(_ k: Surf) -> String {
        surf(k) + "\n#pragma arguments\n" + surfArgs(k) + """
        #pragma varyings
        float3 vW;
        float3 vNb;
        #pragma body
        {
        \(surfStruct(k))
        float4 p = scn_node.modelTransform * _geometry.position;
        p.y = surfBed(p.xz, P);
        float bx = surfBed(p.xz + float2(1.0, 0.0), P), bz = surfBed(p.xz + float2(0.0, 1.0), P);
        out.vNb = normalize(float3(p.y - bx, 1.0, p.y - bz)); out.vW = p.xyz;
        _geometry.position.y = p.y;
        }
        """
    }
    static let sandFragment = common + """

    #pragma arguments
    float3 uSun;
    float3 uCam;
    #pragma varyings
    float3 vW;
    float3 vNb;
    #pragma body
    {
    float3 w = in.vW; float3 sun = uSun, cam = uCam;
    float dist = length(cam - w); float wet = 1.0 - smoothstep(0.22, 0.5, w.y + 0.12 * wN(w.xz * 0.35));
    float3 a = pow(float3(0.847, 0.776, 0.604), float3(2.2)) * (0.9 + 0.2 * wN(w.xz * 2.3)) * (0.94 + 0.12 * wN(w.xz * 0.07)); a = mix(a, a * float3(0.46, 0.44, 0.42), wet);
    float3 c = a * (0.42 + 1.25 * max(dot(normalize(in.vNb), sun), 0.0));
    float3 v = normalize(cam - w); c += wet * float3(0.62, 0.70, 0.76) * (0.02 + 0.5 * pow(1.0 - max(v.y, 0.0), 5.0));
    float f = 1.0 - exp(-pow(dist / 5200.0, 2.0)); c = mix(c, pow(float3(0.79, 0.84, 0.88), float3(2.2)), f);
    _output.color = float4(jrFilm(c), 1.0);
    }
    """

    // MARK: wakes (two materials on one ribbon: the water lifted into the humps, and the foam over it)

    /// The ribbon's per-point data rides in two sets of texture coordinates: (where across, age) and (strength, how much
    /// of the wake body shows).
    static func foamGeometry(_ k: Surf) -> String {
        surf(k) + "\n#pragma arguments\n" + surfArgs(k) + "float4 uCamG;\n" + """
        #pragma varyings
        float4 vU;
        float2 vWp;
        #pragma body
        {
        \(surfStruct(k))
        out.vU = float4(_geometry.texcoords[0], _geometry.texcoords[1]); out.vWp = _geometry.position.xz;
        float4 sS; float2 sR;
        \(debug.contains("zeroamp") ? "P.sA.w = 0.0; P.sB.w = 0.0;" : "")
        float e = surfEta(\(debug.contains("worldp") ? "(scn_node.modelTransform * _geometry.position).xz" : "_geometry.position.xz"), P, sS, sR);
        \(debug.contains("nanguard") ? "if (isnan(e) || isinf(e)) e = 0.0;" : "")
        \(debug.contains("showsa") ? "e = (abs(P.sA.y) < 1e-6 ? 3.0 : 0.0) + (abs(P.sE.x) < 1e-6 ? 6.0 : 0.0) + (P.sA.w != 0.0 ? 12.0 : 0.0) + (P.sB.w != 0.0 ? 24.0 : 0.0);" : "")
        float lift = 0.012 + 0.0006 * length(uCamG.xyz - _geometry.position.xyz);   // (SceneKit has no polygon offset: the foam sits a hair above the sea instead)
        \(debug.contains("noeta") ? "e = 0.0;" : "")
        \(debug.contains("nolift") ? "lift = 0.0;" : "")
        _geometry.position.y += e + lift;
        }
        """
    }
    static let foamFragment = common + """

    #pragma transparent
    #pragma arguments
    float uT;
    #pragma varyings
    float4 vU;
    float2 vWp;
    #pragma body
    {
    float3 vu = in.vU.xyz; float2 wp = in.vWp; float t = uT;
    float a = clamp(vu.y, 0.0, 1.0), x = abs(vu.x);
    float edge = smoothstep(0.45, 0.85, x) * (1.0 - smoothstep(0.85, 1.0, x)); float core = (1.0 - smoothstep(0.0, 0.55, x)) * (1.0 - a) * (1.0 - a);
    float fp = max(fwidth(wp).x, fwidth(wp).y);
    float f = mix(wN(wp * 2.1 + t * 0.5), 0.5, smoothstep(0.3, 0.75, fp * 2.1)) * 0.6 + mix(wN(wp * 5.7 - t * 0.8), 0.5, smoothstep(0.3, 0.75, fp * 5.7)) * 0.4;
    float young = pow(1.0 - a, 3.0);
    float al = (edge * (0.5 + 0.25 * young) + core * (1.0 + 0.5 * young)) * smoothstep(0.3 - 0.14 * young, 0.72 - 0.2 * young, f + 0.42 * (1.0 - a)) * pow(1.0 - a, 1.4) * vu.z;
    al = clamp(min(al * (0.9 + 0.35 * young), 1.0), 0.0, 1.0);
    _output.color = float4(jrDec(mix(float3(0.90, 0.95, 0.96), float3(0.985, 0.995, 1.0), young)) * al, al);
    }
    """
    static func wakeGeometry(_ k: Surf) -> String {
        surf(k) + "\n#pragma arguments\n" + surfArgs(k) + "float4 uCamG;\n" + """
        #pragma varyings
        float3 vW;
        float3 vNm;
        float vA;
        float4 vWv;
        float2 vWr;
        #pragma body
        {
        \(surfStruct(k))
        float3 p = _geometry.position.xyz; float4 s; float4 s2; float2 r; float2 r2;
        float e = surfEta(p.xz, P, s, r), ex = surfEta(p.xz + float2(0.6, 0.0), P, s2, r2), ez = surfEta(p.xz + float2(0.0, 0.4), P, s2, r2);
        p.y += e; out.vWv = s; out.vWr = r;
        float3 n = normalize(_geometry.normal);
        out.vNm = normalize(float3(n.x / max(n.y, 0.2) - (ex - e) / 0.6, 1.0, n.z / max(n.y, 0.2) - (ez - e) / 0.4)); out.vW = p; out.vA = _geometry.texcoords[1].y;
        float lift = 0.008 + 0.0005 * length(uCamG.xyz - p);
        \(debug.contains("noeta") ? "p.y -= e;" : "")
        \(debug.contains("nolift") ? "lift = 0.0;" : "")
        _geometry.position.y = p.y + lift;
        }
        """
    }
    static let wakeFragment = common + """

    #pragma transparent
    #pragma arguments
    \(waterArgs)
    #pragma varyings
    float3 vW;
    float3 vNm;
    float vA;
    float4 vWv;
    float2 vWr;
    #pragma body
    {
    float3 w = in.vW; float3 Nm = in.vNm; float A = in.vA; float4 wv = in.vWv; float2 wr = in.vWr;
    float t = uT, tw = uTw, nt = uNt; float3 sun = uSun, cam = uCam;
    if (A < 0.004) discard_fragment();
    float3 v = cam - w; float dist = length(v); v /= dist; float2 q = w.xz; float2 fw = fwidth(q); float fp = max(fw.x, fw.y);
    float4 ow = float4(1.0) - smoothstep(float4(0.3), float4(0.75), fp * float4(0.11, 0.27, 0.73, 1.9)); float2 ow2 = float2(1.0) - smoothstep(float2(0.3), float2(0.75), fp * float2(4.7, 11.3));
    float e = max(mix(mix(0.045, 0.28, smoothstep(2.0, 40.0, dist)), 5.0, smoothstep(40.0, 1500.0, dist)), fp * 1.5);
    float d0 = wRip(q, t, ow, ow2), dx = wRip(q + float2(e, 0.0), t, ow, ow2) - d0, dz = wRip(q + float2(0.0, e), t, ow, ow2) - d0; float amp = mix(0.9, 0.1, smoothstep(60.0, 1100.0, dist));
    float3 N = normalize(float3(Nm.x / Nm.y - dx / e * amp, 1.0, Nm.z / Nm.y - dz / e * amp));
    float F = 0.03 + 0.97 * pow(1.0 - max(dot(v, N), 0.0), 5.0); float3 R = reflect(-v, N); R.y = abs(R.y);
    float2 sh = normalize(sun.xz + 1e-5), rh = R.xz / max(length(R.xz), 1e-4); float az = dot(rh, sh) * 0.5 + 0.5; float lum = (1.0 - 0.6 * tw) * (1.0 - 0.8 * nt);
    float3 sk = mix(mix(float3(0.62, 0.70, 0.76), float3(0.20, 0.40, 0.60), pow(R.y, 0.55)), pow(mix(mix(float3(0.36, 0.35, 0.50), float3(1.0, 0.52, 0.24), pow(az, 4.0)), float3(0.12, 0.16, 0.34), pow(R.y, 0.5)), float3(2.2)) * 1.15, tw);
    sk = mix(sk, float3(0.004, 0.008, 0.022) + float3(0.05, 0.032, 0.03) * pow(1.0 - R.y, 7.0), nt);
    float3 body = mix(float3(0.02, 0.19, 0.21), float3(0.012, 0.085, 0.125), clamp(d0 * 0.75, 0.0, 1.0)) * lum * (0.78 + 0.4 * max(dot(Nm, sun), 0.0));
    float3 c = mix(body, sk, F);
    c += mix(float3(1.0, 0.93, 0.8), float3(1.0, 0.5, 0.2), tw) * pow(max(dot(R, sun), 0.0), mix(320.0, 90.0, tw)) * mix(7.0, 4.0, tw) * mix(1.0, 0.12, smoothstep(150.0, 1400.0, dist)) * (1.0 - nt) + nt * float3(0.55, 0.62, 0.8) * pow(max(dot(R, sun), 0.0), 260.0) * 2.5;
    float f = 1.0 - exp(-pow(dist / 5200.0, 2.0)); c = mix(c, mix(pow(mix(float3(0.79, 0.84, 0.88), float3(0.34, 0.29, 0.40), tw), float3(2.2)), float3(0.004, 0.006, 0.014), nt), f);
    float ph = atan2(wv.y, wv.x + 1e-6), b = wv.z, I = b * smoothstep(mix(-0.5, -2.6, b), -0.2, ph) * exp(-max(ph, 0.0) * 1.7); I = max(I, 0.2 * smoothstep(1.0, 2.5, wr.x) * smoothstep(0.05, 0.4, wr.y));
    float wh = smoothstep(0.04, 0.45, I);
    float al = clamp(A * (1.0 - 0.85 * wh), 0.0, 1.0);
    _output.color = float4(jrFilm(mix(c, float3(0.9, 0.93, 0.95) * lum, wh * 0.6)) * al, al);
    }
    """

    // MARK: the blimp's LED screen

    static let ledGeometry = """
    #pragma varyings
    float2 vUv;
    #pragma body
    out.vUv = _geometry.texcoords[0];
    """
    static let ledFragment = common + """

    float lH(float2 p) { return fract(sin(dot(p, float2(12.9898, 78.233))) * 43758.5453); }
    #pragma arguments
    float2 uGrid;
    float uDis;
    float uGain;
    #pragma varyings
    float2 vUv;
    #pragma body
    {
    float2 gp = in.vUv * uGrid; float2 cell = floor(gp); float2 f = fract(gp) - 0.5;
    float3 led = _surface.diffuse.rgb;   // (the screen's picture is one texel an LED, sampled nearest: the LED's own colour)
    float h = lH(cell);
    if (h < uDis) led = h > uDis - 0.07 ? float3(1.0, 1.0, 0.8) : float3(0.0);
    float wd = clamp(max(fwidth(gp.x), fwidth(gp.y)) * 1.3, 0.0, 1.0);
    float spot = mix(smoothstep(0.47, 0.28, length(f)), 0.55, wd);
    float3 c = mix(float3(0.012, 0.014, 0.016), float3(0.05, 0.055, 0.06), spot) + led * uGain * (spot * 1.5 + 0.12);
    _output.color = float4(jrDec(c), 1.0);
    }
    """

    // MARK: everything else (three.js's standard and basic materials, lit by SceneKit)

    /// Passes the vertex colour through, for materials that use it.
    static let vertexColorGeometry = """
    #pragma varyings
    float4 vCol;
    #pragma body
    out.vCol = _geometry.color;
    """
    static let vertexColorSurface = """
    #pragma varyings
    float4 vCol;
    #pragma body
    _surface.diffuse *= in.vCol;   // (colour, and alpha where the colours have it, as three.js does)
    """
    /// The finish three.js gives its materials: the hemisphere light's fill (lit materials), ACES tone mapping, then
    /// the scene's haze over that, as the page's shaders do it (after tone mapping, in display colour).
    static func finish(lit: Bool, toneMapped: Bool, fog: (r: Double, g: Double, b: Double, near: Double, far: Double)?, alphaTest: Double) -> String {
        var b = "float a = _output.color.a;\n"
        if alphaTest > 0 { b += "if (a < \(String(format: "%.4f", alphaTest))) discard_fragment();\n" }
        b += "float3 c = a > 0.0001 ? _output.color.rgb / a : float3(0.0);\n"
        if lit {
            // three.js HemisphereLight(0xdcecff, 0x47606e, 0.85): sky colour from above, ground colour from below
            b += """
            float3 upV = normalize((scn_frame.viewTransform * float4(0.0, 1.0, 0.0, 0.0)).xyz);
            float hk = dot(normalize(_surface.normal), upV) * 0.5 + 0.5;
            c += mix(float3(0.278, 0.376, 0.431), float3(0.863, 0.925, 1.0), hk) * 0.85 * _surface.diffuse.rgb * (1.0 - _surface.metalness) * _surface.ambientOcclusion;

            """
        }
        if toneMapped { b += "c = jrFilm(c);\n" }
        if let f = fog {
            b += String(format: "float3 dc = jrEnc(c); dc = mix(dc, float3(%.5f, %.5f, %.5f), smoothstep(%.1f, %.1f, -_surface.position.z)); c = jrDec(dc);\n", f.r, f.g, f.b, f.near, f.far)
        }
        b += "_output.color = float4(c * a, a);\n"
        return common + "\n#pragma body\n{\n" + b + "}\n"
    }
}
