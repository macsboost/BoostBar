/* MACSBOOST Watercraft Racing: ocean surf model.

   One closed-form wave field, evaluated two ways from the same numbers:
     - SURF.GLSL        a shader chunk (surfEta, surfBed) that displaces the water mesh on the GPU
     - surf.sample()    the same arithmetic in JavaScript, for the physics (hull height, slope, push, foam)
   There is no FFT, no simulation grid and no texture: a wave at (x, y, t) costs seven sin/cos pairs.

   What it models
     - An irregular swell: seven long-crested components around the peak period, a few degrees apart in direction.
       They beat against each other, which is what makes sets and lulls.
     - A planar beach with optional alongshore sandbars. Each component's phase is the exact integral of its
       wavenumber over that slope (Eckart's dispersion), so the waves slow down, bunch up and bend to the beach.
     - Shoaling (Green's law), then depth-limited breaking: a wave breaks where its height reaches about 0.6 of the
       depth and runs in as a bore of about half the depth. Bigger waves of a set break further out.
     - Wave shape from the local height-to-depth ratio: peaked crests, flat troughs, a steep front face.
     - Run-up on the beach face, slow surf beat, and short wind chop on top.

   Coordinates are the game's: x along the beach, y toward the beach (the world is x, up, -y), metres and seconds.
   The still-water line is y = shoreY. `height` is the breaking height of the biggest set wave, up to 12 ft; 0 is flat water. */
const SURF = (() => {
  'use strict';
  const G = 9.81, TAU = Math.PI * 2, FT = 0.3048;
  const NS = 7, NC = 4, NB = 3, MAX_FT = 12; // the tallest breakers the model is tuned for
  const BR = 0.4;     // amplitude over depth where the breaking law takes over
  const BETA = 0.84;  // how hard a breaking wave's front face is squeezed up (0 is symmetric, 1 would be a vertical wall)
  const SKW = 0.6;    // how peaked the crests get in shallow water
  const RU = 0.5, RL = 30, SG = 0.1; // run-up: share of the offshore amplitude, its reach offshore (m), surf beat
  const clamp = (v, a, b) => (v < a ? a : v > b ? b : v);
  const sst = (a, b, x) => { const t = clamp((x - a) / (b - a), 0, 1); return t * t * (3 - 2 * t); };
  function mulberry32(a) {
    return () => { a |= 0; a = (a + 0x6d2b79f5) | 0; let t = Math.imul(a ^ (a >>> 15), 1 | a); t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t; return ((t ^ (t >>> 14)) >>> 0) / 4294967296; };
  }
  const DEF = {
    height: 5 * FT,  // m, breaking height of the biggest set wave (0 to 12 ft, 3.658)
    period: 9,       // s, peak period
    angle: 0,        // degrees, swell direction off straight-in
    sets: 0.6,       // 0 regular waves .. 1 very irregular
    peaks: 0.5,      // 0 straight beach and crests .. 1 strong sandbars and peaky crests
    chop: 0.04,      // m, wind chop amplitude
    slope: 1 / 35,   // seabed slope
    width: 235,      // m, how far offshore the surf zone reaches (half the course)
    halfLen: 460,    // m, half its length along the beach (the course is 920 m long)
    shoreY: 150,     // game y of the still-water line
    seed: 7,
  };
  // breaking law: wave amplitude over (BR * depth) as a function of the unbroken value q
  const sat = (q) => { const q4 = q * q * q * q; return (q / Math.sqrt(Math.sqrt(1 + q4))) * (0.62 + 0.38 / (1 + 0.4096 * q4)); };

  class Surf {
    constructor(p) {
      this.p = Object.assign({}, DEF, p || {});
      this.sw = new Float32Array(NS * 4); this.cw = new Float32Array(NC * 4); this.bar = new Float32Array(NB * 3);
      this.sA = new Float32Array(4); this.sB = new Float32Array(4); this.sC = new Float32Array(4); this.sD = new Float32Array(4); this.sE = new Float32Array(4);
      this.uniforms = { sw: { value: this.sw }, cw: { value: this.cw }, bar: { value: this.bar }, sA: { value: this.sA }, sB: { value: this.sB }, sC: { value: this.sC }, sD: { value: this.sD }, sE: { value: this.sE } };
      this._om = new Float64Array(NS); this._ph = new Float64Array(NS); this._com = new Float64Array(NC); this._cph = new Float64Array(NC);
      this._o = {}; this.t = 0;
      this.rebuild();
    }
    set(p) { Object.assign(this.p, p); this.rebuild(); return this; }

    /* turn the settings into wave components; call after changing this.p */
    rebuild() {
      const p = this.p, rng = mulberry32((p.seed | 0) * 7919 + 13), sw = this.sw, cw = this.cw, bar = this.bar;
      p.height = clamp(p.height, 0, MAX_FT * FT); p.sets = clamp(p.sets, 0, 1); p.peaks = clamp(p.peaks, 0, 1);
      const h0 = (this.h0 = p.slope * p.width), fp = 1 / p.period, ph0 = rng() * TAU;
      let sum = 0;
      for (let i = 0; i < NS; i++) {
        const u = (i / (NS - 1)) * 2 - 1 + (rng() - 0.5) * 0.25, a = Math.exp(-(u / 0.75) * (u / 0.75)) * (0.75 + 0.5 * rng());
        const om = TAU * fp * (1 + 0.15 * p.sets * u), k0 = (om * om) / G, ang = ((p.angle + p.sets * 7 * (rng() * 2 - 1)) * Math.PI) / 180;
        sw[i * 4] = a; sw[i * 4 + 1] = k0 * p.slope; sw[i * 4 + 2] = (k0 / Math.sqrt(Math.tanh(k0 * h0))) * Math.sin(ang);
        this._om[i] = om; this._ph[i] = ph0 + Math.min(1, p.sets * 8) * rng() * TAU; sum += a;
      }
      for (let i = 0; i < NS; i++) sw[i * 4] /= sum;
      const BL = [380, 170, 95], BA = [9, 4, 1.6]; // sandbars: alongshore wavelength and how far they move the depth contours (m)
      for (let j = 0; j < NB; j++) { bar[j * 3] = TAU / (BL[j] * (0.8 + 0.4 * rng())); bar[j * 3 + 1] = rng() * TAU; bar[j * 3 + 2] = p.peaks * BA[j]; }
      this.sC[0] = TAU / (260 * (0.8 + 0.4 * rng())); this.sC[2] = TAU / (97 * (0.8 + 0.4 * rng()));
      this.sD[0] = TAU / 310; this.sD[2] = -TAU / 190;
      this._mp = [rng() * TAU, rng() * TAU, rng() * TAU, rng() * TAU];
      sum = 0;
      for (let j = 0; j < NC; j++) { // wind chop: 2 to 3.4 s, mostly onshore
        const T = 2 + 1.4 * rng(), om = TAU / T, k = (om * om) / G, a = (rng() * 2 - 1) * 0.9, amp = 0.6 + 0.8 * rng();
        cw[j * 4] = k * Math.sin(a); cw[j * 4 + 1] = k * Math.cos(a); cw[j * 4 + 2] = amp; this._com[j] = om; this._cph[j] = rng() * TAU; sum += amp;
      }
      for (let j = 0; j < NC; j++) cw[j * 4 + 2] /= sum;
      this.sA[0] = p.shoreY; this.sA[1] = p.slope; this.sA[2] = h0; this.sA[3] = 0;
      this.sB[0] = p.halfLen; this.sB[1] = p.width; this.sB[2] = 0.35 * p.peaks; this.sB[3] = p.chop;
      // calibration: the largest envelope the components reach in 20 minutes breaks at exactly `height`
      let zmax = 0;
      for (let n = 0; n < 2400; n++) {
        const t = n * 0.5; let zr = 0, zi = 0;
        for (let i = 0; i < NS; i++) { const th = this._om[i] * t + this._ph[i] + i * i * 1.7; zr += sw[i * 4] * Math.cos(th); zi += sw[i * 4] * Math.sin(th); }
        const z = Math.hypot(zr, zi); if (z > zmax) zmax = z;
      }
      const faceOf = (aOff) => { // breaking height of a wave whose offshore amplitude is aOff
        let best = 0;
        for (let d = 0.5; d < p.width; d += 0.5) {
          const h = p.slope * d, q = (aOff * (1 - sst(p.width * 0.72, p.width, d)) * Math.sqrt(Math.sqrt(h0 / h))) / (BR * h), H = 2 * BR * h * sat(q);
          if (H > best) best = H;
        }
        return best;
      };
      let lo = 0, hi = 8;
      for (let n = 0; n < 40; n++) { const mid = (lo + hi) / 2; if (faceOf(mid) < p.height) lo = mid; else hi = mid; }
      this.aOff = p.height > 0 ? (lo + hi) / 2 : 0;   // offshore amplitude of the biggest set wave
      this.face = faceOf(this.aOff);                   // what it breaks at (less than `height` only if the zone is too shallow to hold it)
      this.sE[1] = 0.3 / p.slope;                    // bores run up the last of the beach at the speed of 0.3 m of water, not ever slower
      this.sE[0] = 0.9 * zmax;                       // the envelope is held to this, so no freak wave is ever taller than `height`
      this.sA[3] = this.A0 = this.aOff / this.sE[0];
      // breaker type from the surf similarity (Iribarren) number
      const L0 = (G * p.period * p.period) / TAU;
      this.iribarren = this.face > 0.01 ? p.slope / Math.sqrt(this.face / L0) : 0;
      this.update(this.t);
    }

    /* set the clock; everything time-dependent is a handful of phases */
    update(t) {
      this.t = t; const sw = this.sw, cw = this.cw, m = this._mp;
      for (let i = 0; i < NS; i++) sw[i * 4 + 3] = (this._om[i] * t + this._ph[i]) % TAU;
      for (let j = 0; j < NC; j++) cw[j * 4 + 3] = (this._com[j] * t + this._cph[j]) % TAU;
      this.sC[1] = ((TAU / 47) * t + m[0]) % TAU; this.sC[3] = ((TAU / 31) * t + m[1]) % TAU;
      this.sD[1] = ((TAU / 23) * t + m[2]) % TAU; this.sD[3] = ((TAU / 37) * t + m[3]) % TAU;
    }

    /* distance offshore along the seabed's own contours (the sandbars shift them), and the seabed height */
    _de(x, y) { const b = this.bar; return this.p.shoreY - y + b[2] * Math.sin(b[0] * x + b[1]) + b[5] * Math.sin(b[3] * x + b[4]) + b[8] * Math.sin(b[6] * x + b[7]); }
    bed(x, y) { const de = this._de(x, y); return de >= 0 ? -this.p.slope * de : 0.9 * (1 - Math.exp(de / 18)) - 0.016 * de; }

    /* the water at (x, y) at the current time. Fills o:
       eta   surface height (m)            depth  still-water depth (m, negative on the beach)
       wet   water over the bed (m)        H      local wave height, trough to crest (m)
       brk   0 unbroken .. 1 breaking      crest  1 on the crest .. -1 in the trough
       front true on the shoreward face    push   shoreward water speed (m/s): the shove of a bore */
    sample(x, y, o) {
      o = o || this._o;
      const p = this.p, sw = this.sw, cw = this.cw, sA = this.sA, sB = this.sB, sC = this.sC, sD = this.sD, zc = this.sE[0], ds = this.sE[1];
      const d = p.shoreY - y, de = this._de(x, y), h = p.slope * de, hc = h > 0.02 ? h : 0.02, dp = de > 0 ? de : 0, ax = Math.abs(x);
      const tx = 1 - sst(sB[0] - 50, sB[0], ax), to = 1 - sst(sB[1] * 0.72, sB[1], d);
      let eta = 0, q = 0, Ae = 0, c2 = 1, s2 = 0, E = 0, psi = 0;
      if (tx > 0 && sA[3] > 0) {
        const m = 1 - sB[2] * (0.5 + 0.5 * Math.sin(sC[0] * x + sC[1]) * Math.sin(sC[2] * x + sC[3])), inv = 1 / p.slope;
        let zr = 0, zi = 0;
        for (let i = 0; i < NS; i++) {
          const j = i * 4, u = Math.min(sw[j + 1] * (dp + ds), 20), e = Math.exp(-2 * u), w = Math.sqrt((1 - e) / (1 + e));
          const th = sw[j + 3] + (Math.log(1 + w) + u - 0.5 * Math.log(2 / (1 + e)) + Math.atan(w)) * inv - sw[j + 2] * x;
          zr += sw[j] * Math.cos(th); zi += sw[j] * Math.sin(th);
        }
        const zl = Math.sqrt(zr * zr + zi * zi), z2 = (zl / zc) * (zl / zc), z8 = z2 * z2 * z2 * z2;
        E = (zl / Math.sqrt(Math.sqrt(Math.sqrt(1 + z8)))) * sA[3] * m * tx;
        q = (E * to * Math.sqrt(Math.sqrt(sA[2] / hc))) / (BR * hc);
        Ae = BR * hc * sat(q) * sst(-0.02, 0.06, h);
        psi = Math.atan2(zi, zr + 1e-9);
        const be = BETA * sst(0.3, 1, q), sk = SKW * sst(0.05, 0.9, q);
        // steep front, long back: the shape phase p1 solves psi = p1 + be (1 - cos p1). Three Newton steps, the same three in the shader.
        let p1 = psi - be * (1 - Math.cos(psi));
        for (let n = 0; n < 3; n++) p1 -= (p1 + be * (1 - Math.cos(p1)) - psi) / (1 + be * Math.sin(p1));
        const p2 = p1 + sk * Math.sin(p1); // peaked crest, flat trough
        c2 = Math.cos(p2); s2 = Math.sin(p2);
        eta = Ae * (c2 + 0.5 * sk);
        const ru = dp < RL ? 1 - dp / RL : 0;
        eta += ru * ru * ru * tx * (RU * E * (0.5 + 0.5 * Math.cos(psi - 0.6)) + SG * sA[3] * (Math.sin(sD[0] * x + sD[1]) + Math.sin(sD[2] * x + sD[3])));
      }
      if (sB[3] > 0 && tx > 0 && to > 0 && h > 0) {
        let ch = 0;
        for (let j = 0; j < NC * 4; j += 4) ch += cw[j + 2] * Math.sin(cw[j + 3] - cw[j] * x - cw[j + 1] * y);
        eta += ch * sB[3] * tx * to * sst(0, 0.6, h);
      }
      const brk = sst(0.8, 1.25, q), c = Math.sqrt(G * hc);
      o.eta = eta; o.depth = h; o.wet = eta - this.bed(x, y); o.H = 2 * Ae; o.brk = brk; o.crest = c2; o.front = s2 < 0; o.q = q;
      // water moves shoreward under a crest (long-wave orbital speed); in a bore's roller it travels with the wave
      const orb = clamp((Ae * c2 * c) / hc, -c, c), roll = brk * (s2 < 0 ? sst(-1, 0.2, c2) : Math.max(c2, 0));
      o.push = orb + (c - orb) * roll * (Ae > 0.02 ? 1 : 0);
      return o;
    }
    height(x, y) { return this.sample(x, y, this._o).eta; }

    /* surface height and slope together: o.eta, o.sx (d eta / dx), o.sy (d eta / dy), plus everything sample() gives at the point */
    surface(x, y, o) {
      o = o || {};
      const ex = this.sample(x + 0.5, y, this._o).eta, ey = this.sample(x, y + 0.4, this._o).eta;
      this.sample(x, y, o); o.sx = (ex - o.eta) / 0.5; o.sy = (ey - o.eta) / 0.4; return o;
    }
  }

  /* The same field for a shader. p is world (x, z); z is -y. surfEta returns the height and fills
     s = (cos, sin of the wave's shape phase, breaking 0..1, wave amplitude) and r = (unbroken height ratio, still depth). */
  const GLSL = `
#define SURF_NS ${NS}
#define SURF_NC ${NC}
uniform vec4 sw[SURF_NS];uniform vec4 cw[SURF_NC];uniform vec3 bar[${NB}];uniform vec4 sA,sB,sC,sD,sE;
float surfSs(float a,float b,float x){float k=clamp((x-a)/(b-a),0.,1.);return k*k*(3.-2.*k);}
float surfDe(vec2 p){return sA.x+p.y+bar[0].z*sin(bar[0].x*p.x+bar[0].y)+bar[1].z*sin(bar[1].x*p.x+bar[1].y)+bar[2].z*sin(bar[2].x*p.x+bar[2].y);}
float surfBed(vec2 p){float de=surfDe(p);if(de>=0.)return -sA.y*de;return .9*(1.-exp(de/18.))-.016*de;}
float surfEta(vec2 p,out vec4 s,out vec2 r){
 float d=sA.x+p.y,de=surfDe(p),h=sA.y*de,hc=max(h,.02),dp=max(de,0.);
 float tx=1.-surfSs(sB.x-50.,sB.x,abs(p.x)),to=1.-surfSs(sB.y*.72,sB.y,d);
 float md=1.-sB.z*(.5+.5*sin(sC.x*p.x+sC.y)*sin(sC.z*p.x+sC.w));
 vec2 z=vec2(0.);
 for(int i=0;i<SURF_NS;i++){float u=min(sw[i].y*(dp+sE.y),20.),e=exp(-2.*u),rt=sqrt((1.-e)/(1.+e));
  float th=sw[i].w+(log(1.+rt)+u-.5*log(2./(1.+e))+atan(rt))/sA.y-sw[i].z*p.x;z+=sw[i].x*vec2(cos(th),sin(th));}
 float zl=length(z),z2=zl*zl/(sE.x*sE.x),z8=z2*z2*z2*z2;
 float E=zl/sqrt(sqrt(sqrt(1.+z8)))*sA.w*md*tx,q=E*to*sqrt(sqrt(sA.z/hc))/(${BR.toFixed(3)}*hc),q4=q*q*q*q;
 float Ae=${BR.toFixed(3)}*hc*q/sqrt(sqrt(1.+q4))*(.62+.38/(1.+.4096*q4))*surfSs(-.02,.06,h);
 float psi=atan(z.y,z.x+1e-9),be=${BETA.toFixed(3)}*surfSs(.3,1.,q),sk=${SKW.toFixed(3)}*surfSs(.05,.9,q);
 float p1=psi-be*(1.-cos(psi));for(int n=0;n<3;n++)p1-=(p1+be*(1.-cos(p1))-psi)/(1.+be*sin(p1));
 float p2=p1+sk*sin(p1),c2=cos(p2),ru=max(1.-dp/${RL.toFixed(1)},0.);
 float eta=Ae*(c2+.5*sk);
 eta+=ru*ru*ru*tx*(${RU.toFixed(3)}*E*(.5+.5*cos(psi-.6))+${SG.toFixed(3)}*sA.w*(sin(sD.x*p.x+sD.y)+sin(sD.z*p.x+sD.w)));
 float ch=0.;for(int j=0;j<SURF_NC;j++)ch+=cw[j].z*sin(cw[j].w-cw[j].x*p.x+cw[j].y*p.y);
 eta+=ch*sB.w*tx*to*surfSs(0.,.6,h);
 s=vec4(c2,sin(p2),surfSs(.8,1.25,q),Ae);r=vec2(q,h);return eta;}
`;
  return { Surf, GLSL, DEF, FT, MAX_FT, NS, NC, mulberry32, create: (p) => new Surf(p) };
})();
if (typeof module !== 'undefined') module.exports = SURF;
