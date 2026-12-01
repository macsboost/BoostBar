/* ===== game core: free-running jet racer physics, AI riders, race rules (no rendering; runs in node for tests) =====
   Same 2D frame as the course generator: x east, y north, headings CCW from +x, positive steer / yaw = LEFT. */
const GAME = (() => {
  const TAU = Math.PI * 2;
  const clamp = (v, a, b) => (v < a ? a : v > b ? b : v);
  const wrap = (d) => { while (d > Math.PI) d -= TAU; while (d < -Math.PI) d += TAU; return d; };
  /* The drive, in real units. A 400 lb boat with a 200 lb rider (272 kg all up) and a 130 hp (97 kW) engine turning a
     jet pump directly: the throttle sets engine speed, and everything else follows from engine speed.
       n = rpm / 7500. The pump moves MDOT*n kg of water a second and throws it out at VJET*n m/s, so
       thrust = MDOT*n * (VJET*n - boat speed): strongest standing still, fading as the boat catches up with its own jet.
       At full revs the jet carries 54 kW, 56% of the engine's 97 kW, which is about what a pump and nozzle manage.
       When the boat is going faster than the jet (off the gas at speed) the same formula goes negative: the water is
       being forced through a pump that is turning too slowly, which drags on the boat and keeps the engine turning
       above idle. Standing start: 2720 N (610 lbf), held to 82% by the pump sucking air until the hull is moving.
     Steering is the jet turned sideways, so it goes with the jet's own force, n*n: no thrust, no steering.
     The hull: drag grows with how much of it is in the water (see `wet`), and is set so that full revs hold 60 mph. */
  const PH = { MASS: 272.2, HP: 130, RPM_MAX: 7500, RPM_IDLE: 1200, MDOT: 68, VJET: 40, VMAX: 26.8224, /* 60 mph */ D1: 0.03, GRIP: 4.6, ALAT: 14, WMAX: 2.1, YAWR: 7.5,
    WIND: 55,        // rpm the pump is spun up per m/s of boat speed when coasting (2700 rpm at 60 mph)
    REV_UP: 0.2, REV_DOWN: 0.45, // seconds for the engine to pick up, and to fall back when the throttle is let go
    WET_MIN: 0.28,
    JUMP: 6, JUMP_MAX: 1 }; // on the throttle before the band moves: the rope holds JUMP seconds for every second early, up to JUMP_MAX // share of the hull in the water flat out on the plane
  PH.T0 = PH.MDOT * PH.VJET;                              // standing thrust at full revs (N)
  PH.ACC = (PH.T0 * 0.82) / PH.MASS;                      // launch (m/s2)
  PH.D2 = ((PH.MDOT * (PH.VJET - PH.VMAX)) / PH.MASS - PH.D1 * PH.VMAX) / (PH.VMAX * PH.VMAX); // so thrust = drag at VMAX, planing
  const revOf = (rpm) => clamp((rpm - PH.RPM_IDLE) / (PH.RPM_MAX - PH.RPM_IDLE), 0, 1);          // 0 at idle, 1 flat out (what the sound and the spray follow)
  /* how much steering the jet gives at this engine speed: a trace at idle, all of it at full revs, none with the engine stopped */
  const steerOf = (rpm) => { const n = clamp(rpm / PH.RPM_MAX, 0, 1); return 1.05 * Math.pow(n * n, 0.75); };
  /* thrust (N) at this engine speed and boat speed; negative when the boat is outrunning its jet */
  const thrustOf = (rpm, v) => { const n = rpm / PH.RPM_MAX, t = PH.MDOT * n * (PH.VJET * n - Math.max(v, 0)); return t > 0 ? t * (0.82 + 0.18 * smooth(v / 8)) : Math.max(t, -0.5 * PH.MDOT * v * 0.35); };
  const dragOf = (v, wet) => PH.D1 * v + PH.D2 * v * Math.abs(v) * (wet / PH.WET_MIN); // hull drag as a deceleration (m/s2)
  /* the lever position that holds speed v on the plane (for the SI riders) */
  const holdThr = (v, pwr) => { const X = (dragOf(v, 1 - 0.72 * smooth((v - 3) / 13)) * PH.MASS) / (PH.MDOT * pwr * (0.82 + 0.18 * smooth(v / 8))), n = (v + Math.sqrt(v * v + 4 * PH.VJET * X)) / (2 * PH.VJET); return clamp((n * PH.RPM_MAX - PH.RPM_IDLE) / (PH.RPM_MAX - PH.RPM_IDLE), 0, 1); };
  const TARGET = 115, LANE_MAX = 2.5, OFF = 26, HULL = 0.75, RAD = 0.56;
  /* the hull as a buoy meets it: three circles along the centreline, a narrow bow, the beam amidships, the stern
     (distance ahead of the middle of the boat, radius). GYR is the hull's radius of gyration in yaw (m): how readily a
     knock off-centre spins it. */
  const HULL_C = [[1.05, 0.36], [0.15, 0.5], [-0.8, 0.5]], GYR2 = 0.9 * 0.9, BUOY_E = 0.45, BUOY_MU = 0.2, HULL_E = 0.3, HULL_MU = 0.25;
  const GATE_HALF = 11.5, FIN_HALF = 11; // the start band's poles and the checkered finish balls, metres either side of the middle: room for six abreast
  const BUOY_R = 0.9144, FIN_R = 0.84, THROW_V = 7.5; // 6 ft inflatable turn buoys; hit one harder than THROW_V (m/s) and the rider comes off
  const ZERO = { thr: 0, steer: 0 };
  const SURF_SLOPE = 1 / 60, SURF_WIDTH = 520, SURF_GAP = 26; // the surf fork's beach: a long shallow slope, so 5 ft waves break 150 m out and 12 ft waves 365 m out
  const DECK = 0.6, AIR_T = 0.06, KEEL = 0.06, SHOAL = 0.3, HOP_UP = 5, HOP_BIG = 8, LAND_THROW = 11.0; // water a hull needs to float (m); where sand starts to drag; the most a wave can kick it upward (m/s) in surf up to 5 ft, and at 12 ft; a landing this hard throws the rider
  /* In the air the rider stands up off the seat, further the longer the jump looks like lasting. A jump good for
     TRICK_AIR seconds or more gets a freestyle trick: out by a third of the way through, back on the seat by 85%. The hull
     keeps the attitude it left the water with: off the gas the bow drops (half a radian a second), on the gas it
     holds, and whatever yaw it had goes on turning it. Come down too hard, before he is back on the seat, bow-first
     or flat on the stern, or sideways, and he is thrown. */
  const TRICKS = ['No-Footer', 'Superman', 'Heelclicker', 'Nac-Nac', 'Cliffhanger', 'Lazy Boy'], TRICK_AIR = 1.1, TRICK_IN = 0.4, TRICK_OUT = 0.42, TRICK_SAFE = 0.2, NOSE_DIVE = 0.42, NOSE_HIGH = 0.75, SIDEWAYS = 0.8, SI_AHEAD = 0.15, BOW = 1.2, CLIMB = 6.5, STUFF = 4.5, RAMP = 0.3; // where the bow is sampled; how fast the bow can rise to a face before it stabs; how hard a stab throws him; how much harder a face met square on the gas can throw the hull up (m ahead); how fast a hull can be made to climb a face (m/s); punching in this much harder than that throws the rider // (rad) bow this far below the water it lands on, or above it; hull this far off the way it is travelling
  const WALK = 2.3, PLANT = 2.4, WADE = 1.1; // on the sand: walking speed (m/s); how long he lies where he fell and gets up (s); water he can still walk in (m)
  const FLY = 0.2, SWIM = 3.3; // share of the ski's speed the thrown rider keeps; his swimming speed (m/s)
  const AI_LOOK = [4, 8, 13, 19, 26, 34, 44], AI_DEC = 3.0, AI_CORNER = 0.9, AI_TURN_LO = 0.6, AI_TURN_HI = 0.8;
  const DIFF = [{ pace: 0.84, pwr: 0.86, rub: 1.6, read: 0.7 }, { pace: 0.93, pwr: 0.95, rub: 1.0, read: 0.85 }, { pace: 1.0, pwr: 1.02, rub: 0.5, read: 0.95 }]; // read: how much of his steering an SI rider gets onto a wave's shove in time (surf)
  /* the wake a ski leaves: two ridges spreading from its track with a flat, churned, aerated strip between them.
     wakeHalf: half-width of the whole wake at a given age (s); the ridges ride at 0.8 of it.
     wakeH: water height (m) at xn across it (-1..1), for a track point of that age laid down at strength str (0..1) */
  const WAKE_LIFE = 7;
  const wakeHalf = (age) => (0.3 + 3.4 * Math.sqrt(Math.max(age, 0) / 10)) / 0.8;
  const wakeH = (xn, age, str) => { const e = Math.exp(-age / 3.5) * Math.min(1, age / 0.35) * str, c = (Math.abs(xn) - 0.8) / 0.17; return 0.3 * e * Math.exp(-c * c) - 0.05 * e * Math.exp(-(xn / 0.3) * (xn / 0.3)); };
  const smooth = (u) => { u = clamp(u, 0, 1); return u * u * (3 - 2 * u); };
  const r2 = (v) => Math.round(v * 100) / 100, r3 = (v) => Math.round(v * 1000) / 1000;
  const num = (v, d) => (typeof v === 'number' && isFinite(v) ? v : d);

  class Race {
    /* opt: { ctrl: ['local'|'ai'|'remote' x3], diff: 0..2, laps, gridDur } */
    constructor(seed, ids, opt = {}) {
      this.seed = seed >>> 0;
      const rng = CORE.mulberry32(this.seed);
      this.rnd = CORE.mulberry32((this.seed ^ 0x9e3779b9) >>> 0); // local-only randomness (AI moods); never affects the course
      const c = (this.course = CORE.genCourse(rng));
      this.laps = opt.laps || clamp(Math.round((TARGET - 6) / (c.lapT * 1.2)), 1, 8);
      this.dist = c.finS + this.laps * c.L;
      this.gridDur = opt.gridDur || 6;
      this.diff = DIFF[clamp(opt.diff == null ? 1 : opt.diff, 0, 2)];
      this.t = 0; this.raceT = 0; this.phase = 'grid'; this.doneT = 0;
      this.order = []; this.holeshot = null; this.events = [];
      /* the line: everyone abreast behind the one band, 3.3 m apart, up to six of them (16.5 m from the outside ski to
         the other; the band's poles are GATE_HALF either side). Who gets which place is drawn by lot. */
      const N = ids.length, spots = [];
      for (let i = 0; i < N; i++) spots.push([(i - (N - 1) / 2) * 3.3, -2.05]);
      for (let i = N - 1; i > 0; i--) { const j = Math.floor(rng() * (i + 1)); [spots[i], spots[j]] = [spots[j], spots[i]]; }
      const lanes = spots.map((q) => q[0]);
      const R = this.rnd, o = {};
      this.skis = ids.map((id, i) => {
        c.at(spots[i][1], o);
        return {
          id, i, ctrl: (opt.ctrl && opt.ctrl[i]) || 'ai', in: { thr: 0, steer: 0, brk: 0 },
          x: o.x - Math.sin(o.th) * lanes[i], y: o.y + Math.cos(o.th) * lanes[i], th: o.th, vx: 0, vy: 0, w: 0,
          v: 0, acc: 0, pv: 0, k: 0, thr: 0, st: 0, s: spots[i][1], p: lanes[i], pathTh: o.th, off: false,
          lane: lanes[i] * 0.72, tp: lanes[i] * 0.72, laneT: 3 + R() * 3, skill: (R() - 0.5) * 0.014, react: 0.06 + R() * 0.3,
          ph: [R() * TAU, R() * TAU, R() * TAU], mist: 0, wob: 0, hits: 0, missed: 0, pen: 0, penLap: -99, owe: null, touch: ids.map(() => false), bt: 0,
          z: 0, vz: 0, zv: 0, dip: 0, dipV: 0, landT: 0, air: 0, airP: 0, hop: 0, pt: 0, rl: 0, foam: 0, shoal: 0, stand: 0, wy: 0, wyA: 0, wyC: 0, bury: 0, trick: 0, tside: 1, tu: 0, tq: 0, tricks: 0, brush: 0, brushSide: 0, brT: 0, bite: 0, wet: 1, rpm: PH.RPM_IDLE, rev: 0, early: 0, hold: 0, spun: 0, trail: [], aer: 0, ridge: 0, hz: 0, hv: 0, fall: null, thrown: 0, cel: -1, celSide: 1, fin: false, dnf: false, ft: 0, place: 0, lap: 1, net: null, stamp: 0,
        };
      });
      // everything a hull can run into: the turn buoys, then the two checkered finish balls (same order as they are drawn)
      this.solids = c.buoys.map((b) => ({ x: b.x, y: b.y, r: BUOY_R }));
      c.at(c.finS, o);
      for (const sg of [1, -1]) this.solids.push({ x: o.x - Math.sin(o.th) * FIN_HALF * sg, y: o.y + Math.cos(o.th) * FIN_HALF * sg, r: FIN_R });
      /* the two billboard barges moored off the seaward side of the course: 45 m outside it, either side of its middle,
         each turned a little toward it. They are solid: a hull that runs into one bounces off as it would off another
         ski (a far heavier one, that does not move), and hit hard enough the rider comes off. */
      { let x0 = 1e9, x1 = -1e9, y0 = 1e9; for (let i = 0; i < c.n; i++) { x0 = Math.min(x0, c.X[i]); x1 = Math.max(x1, c.X[i]); y0 = Math.min(y0, c.Y[i]); }
        const mid = (x0 + x1) / 2, w = Math.min(95, (x1 - x0) * 0.3);
        this.barges = [-1, 1].map((sd) => ({ x: mid + sd * w, y: y0 - 45, th: sd * 0.2, a0: -12, a1: 14.6, hw: 3.6 })); } // (a0..a1 along it, stern to bow; hw half its beam)
      this._o = {};
      /* surf (opt.surf: breaking height of the biggest waves in feet, 0 for flat water, up to 12). The beach is brought in to the
         course: the still-water line sits SURF_GAP metres beyond the part of the course nearest the shore, so the inside
         of the course is in knee-deep water and the breakers run across as much of it as their size allows. The same
         seed and height give every player the same sea; its clock is the race's own (this.t). */
      this.surf = null;
      if (opt.surf != null && typeof SURF !== 'undefined') {
        const ft = clamp(+opt.surf || 0, 0, SURF.MAX_FT); let top = -1e9;
        for (let i = 0; i < c.n; i++) if (c.Y[i] > top) top = c.Y[i];
        for (const b of c.buoys) if (b.y > top) top = b.y;
        this.surfFt = ft; this.hopUp = HOP_UP + (HOP_BIG - HOP_UP) * clamp((ft - 5) / 7, 0, 1); // bigger waves throw a hull higher
        this.surf = SURF.create({ height: ft * SURF.FT, chop: ft > 0 ? Math.min(0.025 + 0.008 * ft, 0.09) : 0, slope: SURF_SLOPE, width: SURF_WIDTH, peaks: 0.35, shoreY: top + SURF_GAP, seed: this.seed % 100003 });
        this._so = {}; this._sb = {}; this._sa = {}; this._sl = {};
        for (const k of this.skis) this._sea(k, 0, false);
      }
    }
    /* distance a ski still has to cover: each lap lost for a missed buoy adds one more lap to its race */
    left(k) { return this.dist + k.pen * this.course.L - k.s; }
    ranked() { return this.skis.slice().sort((a, b) => (a.fin && b.fin ? a.ft - b.ft : a.fin ? -1 : b.fin ? 1 : this.left(a) - this.left(b))); }

    /* where a ski is along the course: nearest point of the racing line close to where it already was */
    _project(k, keepS) {
      const c = this.course, n = c.n, base = Math.round((k.s + c.s0) / c.ds);
      let bd = 1e18, bi = 0;
      for (let d = -30; d <= 60; d++) {
        const i = (((base + d) % n) + n) % n, dx = k.x - c.X[i], dy = k.y - c.Y[i], q = dx * dx + dy * dy;
        if (q < bd) { bd = q; bi = d; }
      }
      const i = (((base + bi) % n) + n) % n, th = c.TH[i], dx = k.x - c.X[i], dy = k.y - c.Y[i];
      const along = dx * Math.cos(th) + dy * Math.sin(th);
      k.p = -dx * Math.sin(th) + dy * Math.cos(th); k.pathTh = th; k.off = Math.abs(k.p) > OFF;
      if (keepS) return;
      const s = (base + bi) * c.ds - c.s0 + along, lim = 2.2 * (Math.abs(k.v) * this._dt + 0.02);
      if (!k.off || s < k.s) k.s = clamp(s, k.s - lim, k.s + lim); // no progress while far off the course
    }

    /* the AI rider (also brings every finisher home): pure pursuit on the racing line, speed from its profile */
    _auto(k, T, dt, live) {
      const c = this.course, S = this.skis, R = this.rnd, D = this.diff, o = this._o, out = this._in;
      // on the line he blips the throttle, and is off it in good time before the band goes
      if (!live) { out.thr = this.t > this.gridDur - 1.3 ? 0 : 0.12 + 0.3 * Math.max(0, Math.sin(this.t * 2.3 + k.ph[0])) * (this.t > this.gridDur - 2.4 ? 1.6 : 0.5); out.steer = 0; return out; }
      // lane choice and traffic
      let blocked = null, cap = 1e9;
      for (const q of S) {
        if (q === k) continue;
        const gap = q.s - k.s, dp = q.p - k.p;
        if (gap > 0 && gap < 10 && Math.abs(dp) < 1.7) { if (!blocked || gap < blocked.s - k.s) blocked = q; if (gap < 4.4 && Math.abs(dp) < 1.3) cap = Math.min(cap, q.v * (gap < 3.2 ? 0.95 : 1)); }
      }
      k.laneT -= dt;
      if (blocked && k.laneT < 2.5) {
        const side = k.p >= blocked.p ? 1 : -1; let tp = blocked.p + side * 2.4;
        if (Math.abs(tp) > LANE_MAX) tp = blocked.p - side * 2.4;
        k.tp = clamp(tp, -LANE_MAX, LANE_MAX); k.laneT = 3 + R() * 2;
      } else if (k.laneT <= 0) { k.tp = (R() * 2 - 1) * LANE_MAX; k.laneT = 4 + R() * 6; }
      // pace
      let lead = S[0], second = null;
      for (const q of S) if (q.s > lead.s) lead = q;
      for (const q of S) if (q !== lead && (!second || q.s > second.s)) second = q;
      const form = 0.013 * Math.sin(T * 0.21 + k.ph[0]) + 0.011 * Math.sin(T * 0.083 + k.ph[1]) + 0.007 * Math.sin(T * 0.57 + k.ph[2]);
      let rub = 0.04 * clamp((lead.s - k.s) / 30, 0, 1);
      if (k === lead) rub = -0.02 * D.rub * clamp((lead.s - second.s) / 20, 0, 1);
      const v = Math.max(k.v, 0);
      // there is no brake: he lifts early enough for the hull's own drag to get the speed off before the turn
      let va = c.at(k.s + 0.12 * v + 0.5, o).v * AI_CORNER; const kHere = o.k;
      for (const d of AI_LOOK) { const vp = c.at(k.s + d, o).v * AI_CORNER; va = Math.min(va, Math.sqrt(vp * vp + 2 * AI_DEC * d)); }
      let vt = va * D.pace * (1 + k.skill + form + rub);
      if (!k.fin && k.mist <= 0 && T > 7 && R() < dt / 70) { k.mist = 0.8 + R() * 0.6; k.wob = 1; }
      vt = Math.min(vt, cap);
      // a wave about to shove the bow round: he comes down to a speed his steering can answer it at
      const shove = this.surf && !(k.air > 0) ? Math.abs(0.4 * k.wy + 0.6 * k.wyA) : 0;
      if (shove > 0.08) vt = Math.min(vt, Math.max(7, (D.read * PH.ALAT * (0.5 + 0.8 * k.wet)) / shove));
      if (k.fin) vt = Math.min(vt, k.place === 1 ? 9 : 6.5);
      if (k.fin && k.place === 1) { k.cel = T - k.ft; k.tp = k.celSide * 6.5; k.laneT = 99; if (k.cel > 0.9) vt = 0; }
      k.stop = k.fin && k.place === 1 && k.cel > 0.9;
      if (T < k.react && k.ctrl === 'ai') vt = 0;
      // keep clear of the inside of a turn, where the buoy is
      const maxIn = clamp(1.9 - Math.abs(kHere) * 75, -0.9, 1.9), sg = Math.sign(kHere) || 1;
      let tp = k.fin && k.place === 1 ? k.tp : (k.tp * sg > maxIn ? sg * maxIn : k.tp);
      k.lane += clamp(tp - k.lane, -2.2 * dt, 2.2 * dt);
      // steer at a point ahead on the line
      const Ld = clamp(3.2 + 0.36 * v, 4, 12);
      c.at(k.s + Ld, o);
      const tx = o.x - Math.sin(o.th) * k.lane, ty = o.y + Math.cos(o.th) * k.lane;
      const err = wrap(Math.atan2(ty - k.y, tx - k.x) - k.th), dd = Math.max(Math.hypot(tx - k.x, ty - k.y), 2);
      const wDes = (Math.max(v, 2.5) * 2 * Math.sin(err)) / dd;
      const e = vt - v, hold = holdThr(Math.min(vt, PH.VMAX), D.pwr);
      let thr = vt <= 0.01 || e < -1.0 ? 0 : clamp(hold + e * 0.3, 0, 1);
      const wCap = Math.min(PH.WMAX, (PH.ALAT * (0.5 + 0.8 * k.wet)) / Math.max(v, 1));
      // a jet only steers under power: where the line bends he keeps enough revs on to turn, even while slowing for it
      const need = clamp((Math.abs(wDes) + 0.5 * shove) / wCap, 0, 1); // (steering against a wave's shove needs revs as well)
      if (need > 0.25 && vt > 0.01) thr = Math.max(thr, (e < -1.0 ? AI_TURN_LO : AI_TURN_HI) * clamp((need - 0.25) / 0.45, 0, 1));
      out.thr = thr; out.steer = clamp(wDes / (wCap * Math.max(steerOf(k.rpm), 0.2)), -1, 1);
      return out;
    }

    _phys(k, inp, dt, live, pwr) {
      const thr0 = k.thr;
      k.thr += (clamp(inp.thr, 0, 1) - k.thr) * (1 - Math.exp(-12 * dt));
      k.st += (clamp(inp.steer, -1, 1) - k.st) * (1 - Math.exp(-11 * dt));
      k.wob = Math.max(0, k.wob - dt * 0.8);
      /* the engine: the throttle asks for a speed between idle and 7500. It picks up quickly; let go and it falls back
         over about half a second, so a quick blip only drops some revs, and a long lift goes all the way down: to idle
         standing still, higher while coasting, where the water forced through the pump keeps it turning. With the
         lanyard pulled (rider off) or the winner's engine cut, it stops. */
      const dead = !!(k.fall || k.stop), vfw = live ? Math.max(k.v, 0) : 0;
      const air = k.air > AIR_T, aer = Math.max(k.aer, 0.6 * k.foam); // off a wave the hull and the pump are out of the water; in foam and in the shallows the pump has less to bite on
      if (!dead && k.rpm < PH.RPM_IDLE) k.rpm = PH.RPM_IDLE; // back on the ski: it restarts at once
      const want = dead ? 0 : PH.RPM_IDLE + k.thr * (PH.RPM_MAX - PH.RPM_IDLE), floor = dead ? PH.WIND * vfw : PH.RPM_IDLE + PH.WIND * vfw;
      if (want > k.rpm) k.rpm += (want - k.rpm) * (1 - Math.exp(-dt / PH.REV_UP));
      else k.rpm += (Math.max(want, floor) - k.rpm) * (1 - Math.exp(-dt / PH.REV_DOWN));
      k.rev = revOf(k.rpm);
      // letting off drops the bow: for a moment the hull digs in and holds its line better (it does not steer by itself)
      k.bite = Math.max(0, k.bite - dt / 0.75);
      if (live && k.thr < thr0 && Math.abs(k.v) > 7) k.bite = Math.min(1, k.bite + (thr0 - k.thr) * 1.7);
      /* on the line: an unseen rope holds the stern until the band starts to move. Being on the throttle before that is a
         jumped start: the rope keeps hold for PH.JUMP seconds for every second he was early, up to PH.JUMP_MAX, so the best
         start is to hit the throttle as the band goes, or just after */
      if (!live) { if (inp.thr > 0.3) k.early += dt; else k.early = Math.max(0, k.early - 3 * dt); }
      if (!live || k.hold > 0) {
        if (live) k.hold -= dt;
        k.v = k.vx = k.vy = k.w = 0; k.acc = (0.25 * Math.max(thrustOf(k.rpm, 0), 0)) / PH.MASS; if (this.surf) this._sea(k, dt, false); return;
      }
      const pw = k.mist > 0 ? 0.42 : 1; if (k.mist > 0) k.mist -= dt;
      const v0 = Math.abs(k.v);
      /* how much of the hull is in the water: 1 sitting still, about a quarter flat out on the plane. Thrust carries the
         bow; come off the gas and it drops back in. Wet hull is what grips in a turn, and what drags. */
      // (the bow rides on the jet's push: all of it at full revs, none once the boat is outrunning its jet)
      const push = clamp(k.rpm / PH.RPM_MAX, 0, 1), carry = clamp(thrustOf(k.rpm, v0) / thrustOf(PH.RPM_MAX, v0), 0, 1);
      const lift = smooth((v0 - 3) / 13), wetOn = 1 - 0.72 * lift, wetT = 1 - 0.72 * lift * (0.35 + 0.65 * carry);
      k.wet += (wetT - k.wet) * (1 - Math.exp(-(wetT > k.wet ? 7 : 3) * dt));
      // in another ski's wake: over a ridge the hull goes light, and in the churned strip the water is half air.
      // Either way less hull is working, so there is less grip, and the pump has less to bite on
      const wetNow = air ? 0 : k.wet * (1 - 0.5 * aer) * (1 - 0.65 * k.ridge * Math.min(1, v0 / 8));
      const grip = 0.5 + 0.8 * wetNow; // share of the full cornering force available
      // steering is the jet's sideways push: it goes with engine speed, and with none there is none
      const auth = air ? 0 : steerOf(k.rpm) * pw * (1 - 0.3 * aer);
      const wT = k.st * auth * Math.min(PH.WMAX, (PH.ALAT * grip) / Math.max(v0, 1)) + (air ? 0 : k.wy - k.wyC); // (a wave met at an angle swings the bow round with it: it takes steering to hold a line)
      /* The SI riders cross waves too. One reads the wave he is on and the one just ahead and steers against the shove:
         he can cancel as much of it as his jet has steering for at this speed and these revs, times how well he reads
         it (DIFF.read: a Rookie gets 70% of his steering onto it in time, a Pro 95%). What is left over turns him, so a
         big wave met fast and at an angle still swings an SI rider round; and coasting, with no revs on, he has nothing
         to answer it with. In _auto he also comes down to a speed he can answer the next wave at. (His handlebars do
         not show this extra lock.) */
      if (k.ctrl === 'ai' && !air) {
        const cap = this.diff.read * auth * Math.min(PH.WMAX, (PH.ALAT * grip) / Math.max(v0, 1)), want = 0.4 * k.wy + 0.6 * k.wyA;
        k.wyC += (clamp(want, -cap, cap) - k.wyC) * (1 - Math.exp(-14 * dt));
      } else k.wyC = 0;
      if (k.spun > 0) k.spun -= dt;
      if (!air) k.w += (wT - k.w) * (1 - Math.exp(-PH.YAWR * (k.spun > 0 ? 0.3 : 1) * dt)); // just after a knock from a buoy the spin it gave dies away slowly
      k.th = wrap(k.th + k.w * dt);
      const c = Math.cos(k.th), s = Math.sin(k.th);
      let vf = k.vx * c + k.vy * s, vl = -k.vx * s + k.vy * c;
      const T = thrustOf(k.rpm, vf);
      let a = ((T > 0 ? T * pw * pwr * (1 - 0.2 * aer - 0.3 * k.ridge) : T) / PH.MASS) - dragOf(vf, k.wet) * (1 + 0.25 * k.bite);
      if (air) a = -0.0009 * vf * Math.abs(vf); // in the air: no thrust, no hull drag, only the wind
      else a -= 15 * Math.max(0, k.wet - wetOn) * Math.min(1, v0 / 9) * clamp(vf, -1, 1) + 1.9 * (1 - push) * clamp((Math.abs(vf) - 1) / 2, 0, 1) * Math.sign(vf); // off the gas the bow drops and the hull ploughs: it stops itself, there is no brake
      if (dead) a -= 3 * clamp(vf / 0.5, -1, 1); // engine stopped: the pump is a scoop
      vf += a * dt;
      if (!air) vl *= Math.exp(-PH.GRIP * (0.55 + 0.75 * wetNow) * (1 + 0.5 * k.bite) * dt);
      k.vx = c * vf - s * vl; k.vy = s * vf + c * vl;
      k.x += k.vx * dt; k.y += k.vy * dt;
      k.acc += ((vf - k.v) / dt - k.acc) * (1 - Math.exp(-30 * dt));
      k.v = vf; k.pv = -vl * 0.6; k.k = k.w / Math.max(Math.abs(vf), 3);
      // the beach and the edge of the lake
      if (this.surf) this._sea(k, dt, k.ctrl !== 'remote');
      else if (k.y > 140) { k.y = 140; if (k.vy > 11) this._throw(k); if (k.vy > 0) { if (k.vy > 2) { k.vx *= 0.7; k.wob = Math.max(k.wob, 0.6); } k.vy *= -0.25; } }
      if (k.y < -330) { k.y = -330; k.vy = Math.abs(k.vy) * 0.25; }
      if (Math.abs(k.x) > 460) { k.x = 460 * Math.sign(k.x); k.vx *= -0.25; }
    }

    /* the sea under a ski (surf mode). Ride height: the hull follows the water until the water drops away faster than it
       can fall, and then it flies. A crest can kick it up only so hard (HOP_UP): three metres of hull bridges and punches
       through a steep face, it does not follow it like a ramp. On the water the face tilts the hull, gravity runs it
       down the slope (so a wave can be surfed, and climbing one costs speed), broken water shoves it toward the beach,
       and foam and thin water starve the pump. `own` is false for boats this machine only draws: they get the height
       and attitude, not the forces. */
    _sea(k, dt, own) {
      const sf = this.surf, o = this._so, c = Math.cos(k.th), s = Math.sin(k.th);
      sf.surface(k.x, k.y, o);
      const first = k.zs0 === undefined || !(dt > 0), zs = o.eta, zv = first ? 0 : clamp((zs - k.zs0) / dt, -12, this.hopUp * (1 + RAMP * (k.sq || 0))); // (met square on the gas, the face is a ramp: the hull rides up it and leaves the top faster) // how fast the water under the hull is rising, as the hull meets it
      k.zs0 = zs;
      if (first) { k.z = zs; k.vz = 0; k.zv = 0; return; }
      const zf = k.z + k.vz * dt - 4.905 * dt * dt, fwd = o.sx * c + o.sy * s, side = -o.sx * s + o.sy * c; // (the slope ahead, and up to the left)
      if (this.phase !== 'grid' && !k.fall && zf > zs + 0.001 && (k.air > 0 || Math.abs(k.v) > 5)) { // flying
        if (!(k.air > 0)) { if (own && k.rv > 0) { const kick = Math.min(k.rv * 0.55, this.hopUp * (1 + RAMP)); if (kick > k.vz) { k.vz = kick; k.z = k.z + 0; } } k.rv = 0; // (off the top of a face met square on the gas, the hull leaves with the speed the bow was climbing at)
          k.airP = (k.vz + Math.sqrt(Math.max(k.vz * k.vz + 19.62 * Math.max(k.z - zs, 0), 0))) / 9.81; k.trick = 0; k.tu = 0; if (k.ctrl === 'ai') k.w *= 0.35; } // leaving the water: how long this jump should last (an SI rider squares the hull up as it goes)
        k.z = zf; k.vz -= 9.81 * dt; k.air += dt; k.hop = Math.max(k.hop, k.z - zs);
        if (own) { if (!k.trick && k.air > AIR_T && k.airP >= TRICK_AIR && Math.abs(k.v) > 8) { k.trick = 1 + Math.floor(this.rnd() * TRICKS.length) % TRICKS.length; k.tside = this.rnd() < 0.5 ? -1 : 1; this.events.push({ type: 'trick', i: k.i, n: k.trick }); } }
        else if (k.net && k.net.trick && !k.trick) { k.trick = Math.abs(k.net.trick); k.tside = k.net.trick < 0 ? -1 : 1; } // (another player's trick is the one he chose)
        /* how far out into the trick he is. He goes out over TRICK_IN seconds, holds it at full stretch for as long as
           the air lasts, and comes back over TRICK_OUT, starting when the time left to the water is only just enough
           to get back from where he is. The time left is worked out afresh every step from the hull's height and
           fall, so a jump that turns out longer (the wave drops away under it) is a longer hold. `tq` runs evenly
           0..1; `tu` is that eased at both ends, so he starts and stops moving gently. */
        if (k.trick) {
          const left = own ? (k.vz + Math.sqrt(Math.max(k.vz * k.vz + 19.62 * Math.max(k.z - zs, 0), 0))) / 9.81 : Math.max(k.airP - k.air, 0);
          if (k.air < 0.12) k.tq = 0;
          else if (left < TRICK_OUT * k.tq + TRICK_SAFE) k.tq = Math.max(0, k.tq - dt / TRICK_OUT);
          else if (k.tq > 0 || left > TRICK_IN * 0.5 + TRICK_OUT + TRICK_SAFE) k.tq = Math.min(1, k.tq + dt / TRICK_IN);
          k.tu = k.tq * k.tq * k.tq * (k.tq * (k.tq * 6 - 15) + 10);
        } else { k.tq = 0; k.tu = 0; }
      } else {
        if (k.air > 0) { // landing: how hard depends on how fast hull and water are closing
          const hit = Math.max(0, zv - k.vz);
          /* the hull goes on down into the water with the speed it met it at, and how it meets it matters: flat on its
             belly it slaps and stops short; stern first (nose high) it slices in deeper; bow first it digs in deepest
             and trips over its own nose, losing way. `dip` is how far under its floating line the hull is (see below). */
          { const att = k.pt - Math.atan(fwd), how = att > 0.12 ? 1 + 0.8 * Math.min(att - 0.12, 0.6) : att < -0.12 ? 1 + 1.4 * Math.min(-att - 0.12, 0.6) : 0.75;
            k.dipV += 0.75 * hit * how; if (hit > 1.5) k.landT = 0.6;
            if (own && att < -0.12 && k.air > 0.22) { const trip = 1 - Math.min(0.3, 0.9 * (-att - 0.12) * clamp(hit / 6, 0, 1)); k.vx *= trip; k.vy *= trip; } }
          if (own && k.air > 0.22) {
            const f = clamp(hit / 9, 0, 1), scrub = 1 - Math.min(0.22, 0.028 * hit);
            k.vx *= scrub; k.vy *= scrub; k.wob = Math.max(k.wob, 0.15 + 0.6 * f);
            this.events.push({ type: 'land', i: k.i, f, air: k.air, hop: k.hop });
            const off = k.pt - Math.atan(fwd), sp = Math.hypot(k.vx, k.vy), slip = sp > 8 ? Math.abs(wrap(Math.atan2(k.vy, k.vx) - k.th)) : 0;
            const clean = off > -0.15 && off < 0.35 && slip < 0.3; // (level or a touch nose-up and straight, his legs take a bigger hit)
            const why = hit > LAND_THROW * (clean ? 1.25 : 1) ? 1 : k.tu > 0.3 ? 2 : k.air > 0.5 && (off < -NOSE_DIVE || off > NOSE_HIGH) ? 3 : k.air > 0.5 && slip > SIDEWAYS ? 4 : 0; // too hard; still in the trick; bow-first or stern-first; sideways
            if (why) { // too hard or sideways: off the side he is sliding toward; bow-first: over the bars as the ski stops; stern-first or mid-trick: off the back
              const lat = -k.vx * s + k.vy * c, sd = Math.abs(lat) > 0.5 ? Math.sign(lat) : (this.rnd() < 0.5 ? -1 : 1), over = why === 3 && off < 0;
              this._throw(k, 0, 0, over ? 0 : why === 1 || why === 4 ? 1 : 2, sd);
              if (over) { k.vx *= 0.4; k.vy *= 0.4; }
              this.events.push({ type: 'crash', i: k.i, why, n: k.trick });
            }
            else if (k.trick) { k.tricks++; this.events.push({ type: 'stuck', i: k.i, n: k.trick }); }
          }
          k.air = 0; k.hop = 0; k.trick = 0; k.tu = 0; k.tq = 0;
        }
        k.z = zs; k.vz = zv;
      }
      k.zv = zv;
      /* after a landing the hull is under its floating line and comes back up like a boat does: the water pushes it up
         harder the deeper it is and the faster it is going (a hull with way on planes back out; a slow one wallows),
         it overshoots a little and settles. While it is down more of it is in the water: it drags, and it grips. */
      if (k.dip !== 0 || k.dipV !== 0) {
        const sp = Math.hypot(k.vx, k.vy), wn = 5 + 0.14 * sp;
        k.dipV += (-wn * wn * k.dip - 2 * 0.55 * wn * k.dipV) * dt; k.dip = clamp(k.dip + k.dipV * dt, -0.09, 0.6);
        if (k.dip >= 0.6 && k.dipV > 0) k.dipV = 0;
        if (Math.abs(k.dip) < 0.004 && Math.abs(k.dipV) < 0.03) k.dip = k.dipV = 0;
        if (own && k.dip > 0 && !(k.air > 0)) { const dr = Math.exp(-0.667 * k.dip * dt); k.vx *= dr; k.vy *= dr; k.wet = Math.max(k.wet, clamp(0.3 + 1.333 * k.dip, 0, 1)); }
      }
      if (k.landT > 0) k.landT -= dt;
      const air = k.air > AIR_T;
      k.stand += ((air ? Math.max(smooth((k.airP - 0.3) / 0.6), smooth((k.air - 0.3) / 0.5)) : 0) - k.stand) * (1 - Math.exp(-(air ? 9 : 6) * dt)); // up off the seat, more for more air; he sits back down as it lands
      const rate = 1 - Math.exp(-(air ? 1.6 : 13 * (1 - 0.65 * clamp(k.landT / 0.6, 0, 1))) * dt); // (just landed, the hull takes a moment to lie back on the water)
      if (air) { k.pt = clamp(k.pt + (0.55 * k.thr - 0.5) * dt, -1.1, 0.9); k.w *= Math.exp(-0.6 * dt); } // flying: the bow drops unless he stays on the gas, and the hull goes on turning as it was
      else k.pt += (Math.atan(fwd) + 0.6 * Math.max(k.dip, 0) - k.pt) * rate; // (sunk, it sits stern-down)
      k.rl += ((air ? 0 : Math.atan(side)) - k.rl) * rate;
      const g = o.wet < SHOAL ? (1 - Math.max(o.wet, 0) / SHOAL) : 0; // 0 afloat .. 1 on the sand
      k.shoal = g; k.foam = air ? 0 : Math.max(o.brk * (o.front ? 1 : Math.max(o.crest, 0)), 0.8 * g * g);
      if (!own || k.fall) { k.wy = 0; return; }
      if (!air) {
        const wet = 0.4 + 0.6 * k.wet;
        k.vx -= 9.81 * 0.7 * o.sx * dt; k.vy -= 9.81 * 0.7 * o.sy * dt;   // downhill on the face
        k.vy += o.push * 0.9 * wet * (1 + 0.8 * Math.abs(c)) * dt;         // carried by broken water, more when it catches the hull beam-on
        /* the bow. Sample the water a hull-length ahead: where it stands above the line of the keel the bow is in the
           wave (the hull pitches up to a face a moment late), and the wave has hold of it. */
        const ob = sf.sample(k.x + c * BOW, k.y + s * BOW, this._sb), ahead = (ob.eta - zs) / BOW; // (the slope the bow is meeting)
        k.bury = clamp((ob.eta - zs - BOW * Math.tan(k.pt)) / 0.25, 0, 1);
        // met at an angle, the wave shoves the bow the way the wave is going: down the face, and along with broken water.
        // Bigger, steeper waves shove harder. Square on there is nothing sideways in it, and it only costs speed.
        const latFace = o.sy < 0 ? -9.81 * (-o.sx * s + o.sy * c) : 0, latPush = Math.max(ob.push, 0) * c; // (it is the steep front of a wave that has hold of a bow, not its long back)
        k.wy = clamp((0.2 * latFace + 0.32 * latPush) * (0.3 + 0.7 * k.bury), -1.2, 1.2);
        if (k.ctrl === 'ai') { // what an SI rider reads: the same shove, where he will be in a moment
          const oa = sf.surface(k.x + k.vx * SI_AHEAD, k.y + k.vy * SI_AHEAD, this._sa), up = oa.sx * c + oa.sy * s;
          k.wyA = clamp((0.2 * (oa.sy < 0 ? -9.81 * (-oa.sx * s + oa.sy * c) : 0) + 0.32 * Math.max(oa.push, 0) * c) * (0.3 + 0.7 * Math.max(k.bury, clamp(up * 2.5, 0, 1))), -1.2, 1.2);
        }
        // driven hard into a face too steep to climb, the bow punches in and the hull loses its way. Hard enough, the
        // rider does not: he goes over the bars.
        /* how square to the face he is: heading straight up its slope, on the gas. The jet's thrust holds the bow up and
           drives the hull up the face rather than into it, so square on he rides up and launches; at an angle, or off
           the gas with the bow dropping, the face takes the bow and he stabs it. */
        { const ol = sf.sample(k.x + c * BOW - s * 0.8, k.y + s * BOW + c * 0.8, this._sl), lat = (ol.eta - ob.eta) / 0.8, gm = Math.hypot(ahead, lat), up = ahead > 0.06 ? ahead / gm : 0, u2 = up * up, u4 = u2 * u2; k.sq = u4 * u4 * clamp(k.thr, 0, 1); } // (the face's slope along the hull and across it, at the bow)
        const vf = k.vx * c + k.vy * s; k.rv = Math.max((k.rv || 0) * Math.exp(-5 * dt), k.sq > 0.3 ? vf * ahead * k.sq : 0); // (how fast the bow is being driven up the face, remembered for a moment)
        const stuff = Math.max(vf * ahead - CLIMB, 0) * k.bury * (1 - 0.8 * k.sq) * (k.ctrl === 'ai' ? 0.6 : 1); // (the SI riders ease the bow into a steep one)
        if (stuff > 0) {
          const dr = Math.exp(-0.5 * stuff * dt); k.vx *= dr; k.vy *= dr;
          if (stuff > STUFF && !k.fall) { this._throw(k, 0, 0, 0); k.vx *= 0.4; k.vy *= 0.4; this.events.push({ type: 'crash', i: k.i, why: 5, n: 0 }); }
        }
        if (g > 0) { const dr = Math.exp(-7 * g * g * dt); k.vx *= dr; k.vy *= dr; if (g > 0.6 && Math.abs(k.v) > 6) k.wob = Math.max(k.wob, 0.35 * g); } // the hull drags on the sand
      } else { k.wy = 0; k.wyA = 0; k.bury = 0; k.sq = 0; k.rv = 0; }
      // the beach itself: the hull stops where the still water is too thin to float it
      if (o.depth < KEEL) {
        k.y -= (KEEL - o.depth) / sf.p.slope;
        if (k.vy > 0) { if (k.vy > 6) this._throw(k, 0, Math.min(k.vy * 0.25, 4)); // run up the beach at any speed, he goes over the bars and on up the sand
           if (k.vy > 2) { k.vx *= 0.7; k.wob = Math.max(k.wob, 0.6); } k.vy *= -0.2; }
      }
    }

    /* another client's ski: glide along its last reported motion, easing onto where that puts it now */
    _remote(k, dt) {
      const n = k.net; if (!n) return;
      n.age += dt; const a = Math.min(n.age, 0.7), b = 1 - Math.exp(-9 * dt);
      const px = n.x + n.vx * a, py = n.y + n.vy * a, pth = n.th + n.w * a;
      if (Math.hypot(px - k.x, py - k.y) > 14) { k.x = px; k.y = py; k.th = pth; }
      else { k.x += n.vx * dt; k.y += n.vy * dt; k.x += (px - k.x) * b; k.y += (py - k.y) * b; k.th = wrap(k.th + n.w * dt); k.th = wrap(k.th + wrap(pth - k.th) * b); }
      k.vx = n.vx; k.vy = n.vy; k.w = n.w;
      const vf = n.vx * Math.cos(k.th) + n.vy * Math.sin(k.th), vl = -n.vx * Math.sin(k.th) + n.vy * Math.cos(k.th);
      k.acc += ((vf - k.v) / Math.max(dt, 1e-4) - k.acc) * (1 - Math.exp(-8 * dt));
      k.v = vf; k.pv = -vl * 0.6; k.k = k.w / Math.max(Math.abs(vf), 3);
      k.thr += (n.thr - k.thr) * b; k.st += (n.st - k.st) * b; k.rev = k.thr; k.rpm = PH.RPM_IDLE + k.rev * (PH.RPM_MAX - PH.RPM_IDLE); // (what is reported is the engine speed)
      k.wet += (1 - 0.72 * smooth((Math.abs(vf) - 3) / 13) * (0.35 + 0.65 * k.thr) - k.wet) * b * 0.5; k.s = n.s + vf * a; k.wob = Math.max(0, k.wob - dt * 0.8); if (k.mist > 0) k.mist -= dt;
      if (k.fall) k.fall.t += dt;
      if (this.surf) this._sea(k, dt, false);
    }
    /* network form of one ski */
    snapshot(k) {
      const f = k.fall;
      return [r2(k.x), r2(k.y), r3(k.th), r2(k.vx), r2(k.vy), r3(k.w), r2(k.rev), r2(k.st), r2(k.s), k.fin ? (k.dnf ? 2 : 1) : 0, r3(k.ft), r2(Math.max(k.mist, 0)), r2(k.wob), k.hits, k.missed, r2(this.raceT), f ? f.ph : 0, f ? r2(f.t) : 0, f ? r2(f.rx) : 0, f ? r2(f.ry) : 0, f ? r2(f.rz) : 0, f ? r3(f.dir) : 0, k.pen, k.air > 0 ? k.trick * k.tside : 0, f ? (f.land ? 8 * f.land : 0) + (f.mode || 0) + (f.side < 0 ? 4 : 0) : 0];
    }
    applySnapshot(k, a) {
      if (!Array.isArray(a) || a.length < 23) return false;
      const stamp = num(a[15], -1);
      if (stamp === k.stamp) return false;
      k.stamp = stamp;
      k.net = { x: clamp(num(a[0], k.x), -600, 600), y: clamp(num(a[1], k.y), -600, 600), th: num(a[2], k.th), vx: clamp(num(a[3], 0), -40, 40), vy: clamp(num(a[4], 0), -40, 40), w: clamp(num(a[5], 0), -4, 4),
        thr: clamp(num(a[6], 0), 0, 1), st: clamp(num(a[7], 0), -1, 1), s: num(a[8], k.s), age: 0, trick: clamp(num(a[23], 0) | 0, -TRICKS.length, TRICKS.length) };
      const fin = num(a[9], 0);
      if (fin && !k.fin) { k.fin = true; k.dnf = fin === 2; k.ft = num(a[10], this.raceT); this._classify(); this.events.push({ type: 'fin', i: k.i }); }
      k.mist = Math.max(k.mist, 0) < 0.05 ? clamp(num(a[11], 0), 0, 4) : k.mist;
      k.wob = Math.max(k.wob, clamp(num(a[12], 0), 0, 1));
      const hits = num(a[13], k.hits) | 0; if (hits > k.hits) this.events.push({ type: 'hit', i: k.i, f: 0.5 }); k.hits = hits;
      k.missed = num(a[14], 0) | 0; k.pen = clamp(num(a[22], 0) | 0, 0, 20);
      const ph = clamp(num(a[16], 0) | 0, 0, 5);
      if (!ph) k.fall = null;
      else {
        const fm = clamp(num(a[24], 0) | 0, 0, 31);
        if (!k.fall) { k.fall = { ph: 0, t: 0, mode: fm & 3, side: fm & 4 ? -1 : 1, rx: k.x, ry: k.y, rz: 0, vx: 0, vy: 0, vz: 0, dir: 0 }; this.events.push({ type: 'throw', i: k.i }); }
        const f = k.fall; if (ph === 2 && f.ph === 1) this.events.push({ type: 'splash', x: f.rx, y: f.ry });
        if (ph !== f.ph || Math.abs(num(a[17], 0) - f.t) > 0.4) f.t = clamp(num(a[17], 0), 0, 60);
        f.land = (fm >> 3) & 3; f.ph = ph; f.rx = clamp(num(a[18], k.x), -600, 600); f.ry = clamp(num(a[19], k.y), -600, 600); f.rz = clamp(num(a[20], 0), -2, 12); f.dir = num(a[21], 0);
      }
      return true;
    }
    _classify() {
      this.order = this.skis.filter((q) => q.fin).sort((a, b) => a.ft - b.ft);
      this.order.forEach((q, i) => { q.place = i + 1; });
      const w = this.order[0];
      if (w && w.cel < 0) { w.cel = 0; w.celSide = this.course.buoys[0].left ? -1 : 1; }
      this.skis.forEach((q) => { if (q.fin && q.place !== 1) q.cel = -1; });
      if (this.order.length === this.skis.length && this.phase !== 'done') { this.phase = 'done'; this.doneT = 0; }
    }
    /* the rider comes off: he flies on with the speed the ski had, swims back to the stern, climbs on over the transom,
       scoots up the seat and takes the bars again. phases: 1 in the air, 2 swimming, 3 climbing on, 4 scooting, 5 taking the bars */
    /* The rider comes off. sx, sy: a sideways shove (m/s), e.g. glancing off the buoy he hit. How he leaves the ski:
         mode 0  over the bars: the ski has been stopped or checked (a buoy, the beach, a bow buried in a wave, a nose-dive)
                 and he carries on forward, up and over it
         mode 1  off the side: a rough or sideways landing, or a knock from another hull; he flops into the water beside it
         mode 2  off the back: the ski goes on from under him (stern-first landing, caught mid-trick)
       He always leaves with enough speed relative to the hull to land clear of it. */
    _throw(k, sx, sy, mode, side) {
      if (k.fall || (k.fin && k.place === 1 && k.cel > 0.9)) return;
      mode = mode || 0; side = side < 0 ? -1 : 1;
      const c = Math.cos(k.th), s = Math.sin(k.th), sp = Math.hypot(k.vx, k.vy);
      let vx, vy, vz, rz = 1.1;
      if (mode === 1) { vx = k.vx * 0.7 - s * 3.2 * side; vy = k.vy * 0.7 + c * 3.2 * side; vz = 2.6; rz = 0.9; }
      else if (mode === 2) { vx = k.vx * 0.5 - c * 2.8; vy = k.vy * 0.5 - s * 2.8; vz = 2.4; rz = 0.9; }
      else { const keep = sp > 0.5 ? Math.max(0.45, 3.2 / sp) : 0; vx = k.vx * keep + (sp > 0.5 ? 0 : c * 3.2); vy = k.vy * keep + (sp > 0.5 ? 0 : s * 3.2); vz = 4.4; }
      k.fall = { ph: 1, t: 0, mode, side, rx: k.x, ry: k.y, rz, vx: vx + (sx || 0), vy: vy + (sy || 0), vz, dir: mode === 2 ? k.th : Math.atan2(vy, vx) };
      k.thrown++; k.wob = 1; this.events.push({ type: 'throw', i: k.i });
    }
    _fallStep(k, dt) {
      const f = k.fall; f.t += dt;
      const ch = Math.cos(k.th), sh = Math.sin(k.th), tx = k.x - ch * 1.6, ty = k.y - sh * 1.6; // the water just behind the transom
      if (f.ph === 1) {
        f.vz -= 9.81 * dt; f.rx += f.vx * dt; f.ry += f.vy * dt; f.rz += f.vz * dt;
        /* coming down on a ski, his own or anyone's: he hits the seat or the deck, bounces, and goes off the nearer side
           into the water. He never comes to rest on a hull. */
        if (f.vz < 0 && (f.hulls || 0) < 3) for (const q of this.skis) {
          const qc = Math.cos(q.th), qs = Math.sin(q.th), lx = (f.rx - q.x) * qc + (f.ry - q.y) * qs, ly = -(f.rx - q.x) * qs + (f.ry - q.y) * qc;
          const top = DECK + (q.air > 0 ? q.hop : 0); // (the hull's own height, if it is in the air too)
          if (lx < -1.5 || lx > 1.75 || Math.abs(ly) > 0.62 || f.rz > top || f.rz < top - 0.45) continue;
          const sg = Math.abs(ly) > 0.06 ? Math.sign(ly) : (f.side || 1), hit = -f.vz;
          f.rz = top; f.vz = Math.max(2.1, hit * 0.45); f.hulls = (f.hulls || 0) + 1;
          f.vx = q.vx * 0.6 - qs * sg * 2.7; f.vy = q.vy * 0.6 + qc * sg * 2.7; // off the side he landed nearer, carried a little way with the hull
          this.events.push({ type: 'thud', i: k.i, on: q.i, f: clamp(hit / 6, 0.2, 1) });
          break;
        }
        if (f.rz <= 0) { f.rz = 0; f.ph = 2; f.t = 0;
          // thrown up the beach: he comes down on his face on the sand (or in a few inches of water), and walks back
          if (this.surf && -this.surf.bed(f.rx, f.ry) < 0.3) { f.land = 1; this.events.push({ type: 'faceplant', i: k.i, x: f.rx, y: f.ry }); }
          else this.events.push({ type: 'splash', x: f.rx, y: f.ry }); }
      } else if (f.ph === 2) {
        const dx = tx - f.rx, dy = ty - f.ry, d = Math.hypot(dx, dy), dr = Math.exp(-3 * dt);
        f.vx *= dr; f.vy *= dr; f.rx += f.vx * dt; f.ry += f.vy * dt;
        { // never in the water where the hull is: wherever he comes down, he is beside it or astern of it
          const lx = (f.rx - k.x) * ch + (f.ry - k.y) * sh, ly = -(f.rx - k.x) * sh + (f.ry - k.y) * ch;
          if (lx > -1.35 && lx < 2.0 && Math.abs(ly) < 0.85) { const sg = ly >= 0 ? 1 : -1, out = Math.min(0.85 - Math.abs(ly), 6 * dt); f.rx -= sh * sg * out; f.ry += ch * sg * out; }
        }
        const dep = this.surf ? -this.surf.bed(f.rx, f.ry) : 9; // still water where he is (negative up the beach)
        if (f.land && dep > WADE + 0.25) { f.land = 0; f.t = Math.max(f.t, 0.6); } // walked out of his depth: he swims the rest
        else if (!f.land && f.t > 0.6 && dep < WADE - 0.35) f.land = 2;            // swum into the shallows: he stands up and walks
        if (f.land) { // on his feet (after lying where he fell, if he was thrown onto the sand): round to a point astern of the ski, then up to the transom
          if (f.land === 1 && f.t < PLANT) { const dg = Math.exp(-5 * dt); f.vx *= dg; f.vy *= dg; }
          else {
            f.vx = f.vy = 0;
            const bx = k.x - ch * 2.6, by = k.y - sh * 2.6;
            if (!f.lined && Math.hypot(bx - f.rx, by - f.ry) < 0.5) f.lined = true;
            const gx = f.lined ? tx : bx, gy = f.lined ? ty : by, gd = Math.hypot(gx - f.rx, gy - f.ry), u = f.lined ? [(gx - f.rx) / (gd || 1), (gy - f.ry) / (gd || 1)] : this._swimDir(k, f, gx, gy, gd);
            const err = wrap(Math.atan2(u[1], u[0]) - f.dir); f.dir = wrap(f.dir + clamp(err, -5 * dt, 5 * dt));
            const st = Math.min(gd, WALK * (dep > 0.5 ? 0.7 : 1) * Math.max(0.2, Math.cos(err)) * dt); f.rx += Math.cos(f.dir) * st; f.ry += Math.sin(f.dir) * st; // (slower wading)
            for (const b of this.solids) { const ox = f.rx - b.x, oy = f.ry - b.y, od = Math.hypot(ox, oy), m = b.r + 0.4; if (od < m) { f.rx = b.x + (ox / (od || 1)) * m; f.ry = b.y + (oy / (od || 1)) * m; } }
            if ((d < 0.3 && Math.abs(k.v) < 1.5) || f.t > 30) { f.ph = 3; f.t = 0; f.dir = k.th; }
          }
        } else if (f.t > 0.6) {
          // a shallow J: he swims to a point a little astern on the ski's centreline, turns in, and comes straight up to the transom
          const lx = (f.rx - k.x) * ch + (f.ry - k.y) * sh, ly = -(f.rx - k.x) * sh + (f.ry - k.y) * ch;
          const bx = k.x - ch * 1.91, by = k.y - sh * 1.91; // 2 ft astern of the transom
          if (!f.lined && !f.chk) { // a buoy sitting astern leaves no room for the J: then he just comes round to the centreline
            f.chk = true;
            for (const b of this.course.buoys) { const qx = (b.x - k.x) * ch + (b.y - k.y) * sh, qy = -(b.x - k.x) * sh + (b.y - k.y) * ch; if (qx < -1 && qx > -7 && Math.abs(qy) < BUOY_R + 1.3) f.lined = true; }
          }
          if (!f.lined && ((lx < -1.7 && Math.abs(ly) < 0.4 && Math.cos(f.dir - k.th) > 0.8) || Math.hypot(bx - f.rx, by - f.ry) < 0.4)) f.lined = true;
          if (f.lined && d < 0.9) { // the last stroke, square to the stern
            const st = Math.min(d, SWIM * 0.7 * dt); f.rx += (dx / (d || 1)) * st; f.ry += (dy / (d || 1)) * st;
            f.dir = wrap(f.dir + clamp(wrap(k.th - f.dir), -5 * dt, 5 * dt));
          } else {
            const ax = Math.min(lx + 1.4, -1.6), gx = f.lined ? k.x + ch * ax : bx, gy = f.lined ? k.y + sh * ax : by, u = this._swimDir(k, f, gx, gy, Math.hypot(gx - f.rx, gy - f.ry));
            const err = wrap(Math.atan2(u[1], u[0]) - f.dir);
            f.dir = wrap(f.dir + clamp(err, -4 * dt, 4 * dt)); // he swims the way he faces, and can only turn so fast
            const st = (f.lined ? SWIM * 0.8 : SWIM) * Math.max(0.3, Math.cos(err)) * dt;
            f.rx += Math.cos(f.dir) * st; f.ry += Math.sin(f.dir) * st;
          }
          for (const b of this.solids) { const ox = f.rx - b.x, oy = f.ry - b.y, od = Math.hypot(ox, oy), m = b.r + 0.4; if (od < m) { f.rx = b.x + (ox / (od || 1)) * m; f.ry = b.y + (oy / (od || 1)) * m; } } // never through a buoy
          if ((d < 0.3 && Math.abs(k.v) < 1.5) || f.t > 18) { f.ph = 3; f.t = 0; f.dir = k.th; }
        }
      } else {
        f.rx = tx; f.ry = ty; f.dir = k.th;
        if (f.ph === 3 && f.t > 2.3) { f.ph = 4; f.t = 0; } // hands to the rear handle, knees onto the rear deck, up onto the seat
        else if (f.ph === 4 && f.t > 0.7) { f.ph = 5; f.t = 0; }
        else if (f.ph === 5 && f.t > 0.4) { k.fall = null; this.events.push({ type: 'remount', i: k.i }); }
      }
    }
    /* lay this ski's wake track, and read the water under it from the other skis' wakes */
    _wake(k, T, dt) {
      const tr = k.trail, sx = k.x - Math.cos(k.th) * 1.25, sy = k.y - Math.sin(k.th) * 1.25, last = tr[tr.length - 1];
      if (Math.abs(k.v) > 3 && (!last || Math.hypot(sx - last.x, sy - last.y) > 0.8)) tr.push({ x: sx, y: sy, nx: -Math.sin(k.th), ny: Math.cos(k.th), t: T, str: clamp(Math.abs(k.v) / 20, 0, 1.1) });
      while (tr.length && T - tr[0].t > WAKE_LIFE) tr.shift();
      let hz = 0, aer = 0;
      for (const q of this.skis) {
        if (q === k) continue;
        let bd = 49, bs = null;
        for (const p of q.trail) { const dx = k.x - p.x, dy = k.y - p.y, d2 = dx * dx + dy * dy; if (d2 < bd) { bd = d2; bs = p; } }
        if (!bs) continue;
        const age = T - bs.t, dx = k.x - bs.x, dy = k.y - bs.y;
        if (age < 0.12 || Math.abs(dx * bs.ny - dy * bs.nx) > 1.6) continue; // (off the end of the track)
        const xn = (dx * bs.nx + dy * bs.ny) / wakeHalf(age);
        if (Math.abs(xn) > 1.15) continue;
        hz += wakeH(xn, age, bs.str); aer = Math.max(aer, bs.str * Math.exp(-age / 2.2) * Math.exp(-(xn / 0.35) * (xn / 0.35)));
      }
      const h0 = k.hz; k.hz += (hz - k.hz) * (1 - Math.exp(-28 * dt)); k.hv = (k.hz - h0) / Math.max(dt, 1e-4);
      const ridge = clamp(Math.max(hz, 0) / 0.2, 0, 1);
      if (ridge > 0.45 && k.ridge <= 0.45 && Math.abs(k.v) > 8 && k.ctrl !== 'remote') { k.wob = Math.max(k.wob, 0.22 * ridge); this.events.push({ type: 'wake', i: k.i, f: ridge }); }
      k.ridge = ridge; k.aer = aer;
    }
    /* which way to swim: straight for the transom unless something is in the way, his own hull (so he comes down its
       side and round the stern), a buoy, or another ski; then round the edge of whatever it is, keeping to one side of it */
    _swimDir(k, f, tx, ty, D) {
      const out = (this._sd = this._sd || [0, 0]), obs = (this._ob = this._ob || []); obs.length = 0;
      const ux = (tx - f.rx) / (D || 1), uy = (ty - f.ry) / (D || 1), ch = Math.cos(k.th), sh = Math.sin(k.th);
      for (const o of [-0.55, 0.35, 1.25]) obs.push(k.x + ch * o, k.y + sh * o, 0.95);
      for (const b of this.solids) if (Math.abs(b.x - f.rx) < 40 && Math.abs(b.y - f.ry) < 40) obs.push(b.x, b.y, b.r + 0.6);
      for (const q of this.skis) if (q !== k) obs.push(q.x, q.y, 1.8);
      let best = 1e9, bi = -1;
      for (let i = 0; i < obs.length; i += 3) {
        const px = obs[i] - f.rx, py = obs[i + 1] - f.ry, R = obs[i + 2], along = px * ux + py * uy;
        if (px * px + py * py < R * R) { bi = i; break; } // already against it
        if (along > 0 && along < D && Math.abs(px * uy - py * ux) < R && along < best) { best = along; bi = i; }
      }
      if (bi < 0) { f.side = 0; out[0] = ux; out[1] = uy; return out; }
      const px = obs[bi] - f.rx, py = obs[bi + 1] - f.ry, R = obs[bi + 2], dist = Math.hypot(px, py);
      if (!f.side) f.side = ux * py - uy * px > 0 ? -1 : 1; // it lies to his left: go round its right, and stay on that side
      const a = Math.atan2(py, px) + f.side * (dist <= R ? Math.PI / 2 + 0.4 : Math.asin(Math.min(1, R / dist)) + 0.1);
      out[0] = Math.cos(a); out[1] = Math.sin(a); return out;
    }
    _lose(k) { k.pen++; k.penLap = k.owe.lap; k.owe = null; this.events.push({ type: 'lost', i: k.i }); }
    /* put a ski back on the racing line where it last made progress */
    reset(k) {
      const o = this.course.at(k.s, this._o);
      k.x = o.x; k.y = o.y; k.th = o.th; k.vx = k.vy = k.w = k.v = 0; k.p = 0; k.off = false; k.wob = 0.5; k.fall = null;
    }

    step(dt) {
      this._dt = dt; this.t += dt;
      if (this.surf) this.surf.update(this.t);
      if (this.phase === 'grid' && this.t >= this.gridDur) {
        this.phase = 'race'; this.raceT = 0; this.events.push({ type: 'go' });
        for (const k of this.skis) { if (k.ctrl !== 'local') { k.early = 0; continue; } k.hold = Math.min(PH.JUMP_MAX, PH.JUMP * k.early); k.early = 0; if (k.hold > 0.02) this.events.push({ type: 'jump', i: k.i, hold: k.hold }); else k.hold = 0; }
      }
      const live = this.phase !== 'grid';
      if (!live) { this._in = this._in || {}; for (const k of this.skis) { if (k.ctrl === 'remote') { this._remote(k, dt); continue; } this._phys(k, k.ctrl === 'ai' ? this._auto(k, 0, dt, false) : k.in, dt, false, 1); } return; }
      if (this.phase === 'done') this.doneT += dt;
      this.raceT += dt;
      const T = this.raceT, c = this.course, S = this.skis;
      this._in = this._in || {};
      for (const k of S) {
        k.sPrev = k.s;
        if (k.ctrl === 'remote') { this._remote(k, dt); this._project(k, true); continue; }
        const auto = k.ctrl === 'ai' || k.fin;
        if (k.fall) this._fallStep(k, dt);
        this._phys(k, k.fall ? ZERO : auto ? this._auto(k, T, dt, true) : k.in, dt, true, k.ctrl === 'ai' ? this.diff.pwr : 1);
        if (k.fin && k.place === 1 && k.cel > 0.9 && Math.abs(k.v) < 0.4) { k.vx = k.vy = 0; k.v = 0; k.w *= 0.9; }
      }
      /* hull against hull. Each hull is the same three circles a buoy meets (narrow bow, beam, stern). Where they touch,
         the two are pushed apart along the line between the touching circles, and each is spun by how far off its own
         middle the push lands: a bow into another boat's stern quarter swings that boat round; a bow into the flank
         amidships shoves it sideways; side by side they rub and lean off each other; nose to tail the one in front is
         pushed on. Hulls are hard, so a little of the closing speed comes back, and they drag on each other where they
         slide. A remote rider's boat is simulated on his own machine, so here it is treated as immovable. */
      for (let i = 0; i < S.length; i++) for (let j = i + 1; j < S.length; j++) {
        const a = S[i], b = S[j];
        if (a.ctrl === 'remote' && b.ctrl === 'remote') continue;
        if (Math.abs(a.x - b.x) > 4.5 || Math.abs(a.y - b.y) > 4.5) { a.touch[j] = b.touch[i] = false; continue; }
        const ca = Math.cos(a.th), sa = Math.sin(a.th), cb = Math.cos(b.th), sb = Math.sin(b.th);
        let deep = -1e9, nx = 0, ny = 0, px = 0, py = 0;
        for (const [oa, ra] of HULL_C) for (const [ob, rb] of HULL_C) {
          const ax = a.x + ca * oa, ay = a.y + sa * oa, bx = b.x + cb * ob, by = b.y + sb * ob, dx = ax - bx, dy = ay - by, d = Math.hypot(dx, dy), pen = ra + rb - d;
          if (pen > deep) { deep = pen; nx = dx / (d || 1); ny = dy / (d || 1); px = bx + nx * (rb - pen / 2); py = by + ny * (rb - pen / 2); } // (n points from b to a; p is where they touch)
        }
        if (deep <= 0) { if (deep < -0.25) a.touch[j] = b.touch[i] = false; continue; }
        const ma = a.ctrl === 'remote' ? 0 : 1, mb = b.ctrl === 'remote' ? 0 : 1, mt = ma + mb;
        a.x += (nx * deep * ma) / mt; a.y += (ny * deep * ma) / mt; b.x -= (nx * deep * mb) / mt; b.y -= (ny * deep * mb) / mt;
        const rax = px - a.x, ray = py - a.y, rbx = px - b.x, rby = py - b.y;
        const pvx = a.vx - a.w * ray - (b.vx - b.w * rby), pvy = a.vy + a.w * rax - (b.vy + b.w * rbx); // how the touching points are closing
        const rel = pvx * nx + pvy * ny, closing = -((a.vx - b.vx) * nx + (a.vy - b.vy) * ny); // (of the touching points, and of the two boats)
        if (rel < 0) {
          const cra = rax * ny - ray * nx, crb = rbx * ny - rby * nx;
          const J = (-(1 + HULL_E) * rel) / (ma + mb + (ma * cra * cra + mb * crb * crb) / GYR2);
          const tx = -ny, ty = nx, cta = rax * ty - ray * tx, ctb = rbx * ty - rby * tx, vt = pvx * tx + pvy * ty;
          const Jt = clamp(-vt / (ma + mb + (ma * cta * cta + mb * ctb * ctb) / GYR2), -HULL_MU * J, HULL_MU * J);
          // two hulls leaning on each other at a walking pace hardly turn one another; a real knock does
          const hard = J > 0.8, yaw = smooth((-rel - 1) / 3.5) / GYR2;
          if (ma) { a.vx += J * nx + Jt * tx; a.vy += J * ny + Jt * ty; a.w = clamp(a.w + (J * cra + Jt * cta) * yaw, -3, 3); if (hard) a.spun = 0.25; }
          if (mb) { b.vx -= J * nx + Jt * tx; b.vy -= J * ny + Jt * ty; b.w = clamp(b.w - (J * crb + Jt * ctb) * yaw, -3, 3); if (hard) b.spun = 0.25; }
        }
        if (!a.touch[j] && T > 1.2) {
          a.touch[j] = b.touch[i] = true;
          const f = clamp(Math.abs(rel) / 5, 0.25, 1);
          for (const q of [a, b]) if (q.ctrl !== 'remote') { q.hits++; q.wob = Math.max(q.wob, 0.35 + 0.4 * f); q.vx *= 0.985; q.vy *= 0.985; }
          this.events.push({ type: 'hit', i: a.i, j: b.i, f });
          if (closing > 9) for (const q of [a, b]) if (q.ctrl !== 'remote') this._throw(q, 0, 0, 1, (q === a ? 1 : -1) * (nx * -Math.sin(q.th) + ny * Math.cos(q.th)) >= 0 ? 1 : -1); // knocked off the side away from the other hull
        }
      }
      for (const k of S) {
        if (k.ctrl === 'remote') { k.lap = clamp(Math.floor((k.s - c.finS) / c.L) + 1 - k.pen, 1, this.laps); continue; }
        this._project(k, false);
        for (const B of this.barges) { // the billboard barges
          if (Math.abs(k.x - B.x) > 19 || Math.abs(k.y - B.y) > 19) continue;
          const bc = Math.cos(B.th), bs = Math.sin(B.th), ch = Math.cos(k.th), sh = Math.sin(k.th);
          let deep = 0, nx = 0, ny = 0, rx = 0, ry = 0;
          for (const [off, rc] of HULL_C) {
            const cx = k.x + ch * off, cy = k.y + sh * off, lx = (cx - B.x) * bc + (cy - B.y) * bs, ly = -(cx - B.x) * bs + (cy - B.y) * bc;
            const qx = clamp(lx, B.a0, B.a1), qy = clamp(ly, -B.hw, B.hw); let ex = lx - qx, ey = ly - qy, e = Math.hypot(ex, ey), pen;
            if (e > 1e-6) pen = rc - e; // outside it: the nearest point of its side
            else { const dl = [lx - B.a0, B.a1 - lx, ly + B.hw, B.hw - ly], m = Math.min(dl[0], dl[1], dl[2], dl[3]); ex = m === dl[0] ? -1 : m === dl[1] ? 1 : 0; ey = m === dl[2] ? -1 : m === dl[3] ? 1 : 0; if (ex) ey = 0; e = 1; pen = rc + m; } // inside: out by the nearest side
            if (pen > deep) { deep = pen; const ux = ex / e, uy = ey / e; nx = ux * bc - uy * bs; ny = ux * bs + uy * bc; rx = cx - nx * rc - k.x; ry = cy - ny * rc - k.y; }
          }
          if (deep > 0) {
            k.x += nx * deep; k.y += ny * deep;
            const cr = rx * ny - ry * nx, vn = (k.vx - k.w * ry) * nx + (k.vy + k.w * rx) * ny;
            if (vn < 0) {
              if (-vn > THROW_V) { const tv = -ny * k.vx + nx * k.vy, sg = tv >= 0 ? 1 : -1; this._throw(k, nx * 1.5 - ny * sg * 1.5, ny * 1.5 + nx * sg * 1.5); }
              const J = (-(1 + HULL_E) * vn) / (1 + (cr * cr) / GYR2), tx = -ny, ty = nx, ct = rx * ty - ry * tx, vt = (k.vx - k.w * ry) * tx + (k.vy + k.w * rx) * ty;
              const Jt = clamp(-vt / (1 + (ct * ct) / GYR2), -HULL_MU * J, HULL_MU * J);
              k.vx += J * nx + Jt * tx; k.vy += J * ny + Jt * ty; k.w = clamp(k.w + (J * cr + Jt * ct) / GYR2, -3.5, 3.5); k.spun = 0.3;
              if (k.bt <= 0) { k.bt = 0.5; k.hits++; k.wob = Math.max(k.wob, 0.6); this.events.push({ type: 'barge', i: k.i, f: clamp(-vn / 9, 0.15, 1) }); }
            }
          }
        }
        // turn buoys: bump off them, and take each one on the outside
        k.bt -= dt;
        let brushNow = 0; k.brT -= dt;
        for (let bi = 0; bi < this.solids.length; bi++) {
          const b = this.solids[bi], dx = k.x - b.x, dy = k.y - b.y, reach = b.r + 1.0;
          if (Math.abs(dx) > reach + 1.5 || Math.abs(dy) > reach + 1.5) continue;
          const d = Math.hypot(dx, dy);
          const ux = dx / (d || 1), uy = dy / (d || 1), sp = (ux * k.vy - uy * k.vx) / b.r;
          /* the hull itself. Which part of it meets the buoy decides what happens, as with one ball striking another:
             the push comes along the line from the buoy's middle through the point of contact. Square on the bow it
             throws the boat straight back; on a bow quarter it knocks the bow aside and the boat spins away and goes
             off at an angle; along the flank it barely turns it. The buoy is soft, so less than half the speed comes back. */
          let deep = 0, nx = 0, ny = 0, rx = 0, ry = 0;
          const ch = Math.cos(k.th), sh = Math.sin(k.th);
          for (const [off, rc] of HULL_C) {
            const cx = k.x + ch * off, cy = k.y + sh * off, ex = cx - b.x, ey = cy - b.y, e = Math.hypot(ex, ey), pen = b.r + rc - e;
            if (pen > deep) { deep = pen; nx = ex / (e || 1); ny = ey / (e || 1); rx = cx - nx * rc - k.x; ry = cy - ny * rc - k.y; }
          }
          if (deep > 0) {
            k.x += nx * deep; k.y += ny * deep;
            const cr = rx * ny - ry * nx, vn = (k.vx - k.w * ry) * nx + (k.vy + k.w * rx) * ny; // speed of the touching point into the buoy
            if (vn < 0) {
              if (-vn > THROW_V) { const tv = -ny * k.vx + nx * k.vy, sg = tv >= 0 ? 1 : -1; this._throw(k, -ny * sg * 2.6, nx * sg * 2.6); } // he goes over the bars and off to the side of the buoy he is passing
              const J = (-(1 + BUOY_E) * vn) / (1 + (cr * cr) / GYR2);
              // the buoy's skin drags on the hull as it slides past: a pull along the surface, against the sliding
              const tx = -ny, ty = nx, ct = rx * ty - ry * tx, vt = (k.vx - k.w * ry) * tx + (k.vy + k.w * rx) * ty;
              const Jt = clamp(-vt / (1 + (ct * ct) / GYR2), -BUOY_MU * J, BUOY_MU * J);
              k.vx += J * nx + Jt * tx; k.vy += J * ny + Jt * ty;
              k.w = clamp(k.w + (J * cr + Jt * ct) / GYR2, -3.5, 3.5);
              k.vx *= 0.94; k.vy *= 0.94;
              k.spun = 0.3; // (for a moment the hull is skidding where the knock sent it, not answering the jet)
              if (k.bt <= 0) { k.bt = 0.5; k.hits++; k.wob = Math.max(k.wob, 0.5); this.events.push({ type: 'buoy', i: k.i, b: bi, f: clamp(-vn / 9, 0.15, 1), ux: nx, uy: ny, sp }); }
            }
          } else if (d < reach && !k.fall && Math.abs(k.v) > 3) {
            // the hull clears it but the rider does not: his shoulder and head drag down the side of the buoy. He hangs on;
            // it shoves him and the ski off a little, scrubs some speed, and gets shoved and spun itself
            const br = clamp((reach - d) / 0.4, 0, 1);
            if (br > brushNow) { brushNow = br; k.brushSide = Math.cos(k.th) * uy - Math.sin(k.th) * ux < 0 ? 1 : -1; } // +1: the buoy is on his left
            k.vx += ux * 5 * br * dt; k.vy += uy * 5 * br * dt;
            const sc = 1 - 0.35 * br * dt; k.vx *= sc; k.vy *= sc;
            if (k.brT <= 0 && br > 0.15) { k.brT = 0.7; k.wob = Math.max(k.wob, 0.2 * br); this.events.push({ type: 'brush', i: k.i, b: bi, f: br, ux, uy, sp }); }
          }
        }
        k.brush += (brushNow - k.brush) * (1 - Math.exp(-(brushNow > k.brush ? 30 : 9) * dt));
        for (let bi = 0; bi < c.buoys.length; bi++) {
          const b = c.buoys[bi], dx = k.x - b.x, dy = k.y - b.y;
          const m1 = Math.floor((k.s - b.s) / c.L), bsAbs = b.s + m1 * c.L;
          if (!k.fin && m1 > Math.floor((k.sPrev - b.s) / c.L) && bsAbs < this.dist + k.pen * c.L) { // going forward past this buoy
            if (k.owe && bsAbs > k.owe.bs + 1) this._lose(k); // reached the next buoy without going back for the missed one
            const lapNo = Math.floor((k.s - c.finS) / c.L);
            if (dx * b.nx + dy * b.ny > 0.1) { // inside it: missed
              const again = k.owe && Math.abs(bsAbs - k.owe.bs) < 1;
              if (!again) k.missed++;
              // a missed buoy can be picked up: go back and round it properly before the next buoy. Otherwise it costs a lap,
              // but only one however many are missed on the same lap
              if (!again && lapNo !== k.penLap) k.owe = { bi, bs: bsAbs, lap: lapNo };
              this.events.push({ type: 'miss', i: k.i, owe: !!k.owe });
            } else if (k.owe && Math.abs(bsAbs - k.owe.bs) < 1) { k.owe = null; k.missed--; this.events.push({ type: 'picked', i: k.i }); }
            else this.events.push({ type: 'pass', i: k.i, left: b.left });
          }
        }
        if (k.owe && !k.fin && k.s >= this.dist + k.pen * c.L) this._lose(k); // nor can he take the flag owing one
        const dist = this.dist + k.pen * c.L;
        if (!k.fin && k.s >= dist) {
          k.fin = true; k.ft = T - ((k.s - dist) / Math.max(k.s - k.sPrev, 1e-6)) * dt;
          this._classify(); this.events.push({ type: 'fin', i: k.i });
        }
        const lap = clamp(Math.floor((k.s - c.finS) / c.L) + 1 - k.pen, 1, this.laps);
        if (lap > k.lap && !k.fin) this.events.push({ type: 'lap', i: k.i, lap });
        k.lap = lap;
      }
      for (const k of S) this._wake(k, T, dt);
      // stragglers are classified where they are, half a minute after the winner
      if (this.order.length && this.phase !== 'done' && T - this.order[0].ft > 40) { // (long enough for someone a lap down to come home)
        let any = false;
        for (const k of S) if (!k.fin && k.ctrl !== 'remote') { k.fin = k.dnf = true; k.ft = 9000 + this.left(k) / 10; any = true; this.events.push({ type: 'fin', i: k.i }); }
        if (any) this._classify();
        if (T - this.order[0].ft > 46) { for (const k of S) if (!k.fin) { k.fin = k.dnf = true; k.ft = 9000 + this.left(k) / 10; } this._classify(); }
      }
      if (!this.holeshot) { let h = null; for (const k of S) if (k.s >= c.buoys[0].s && (!h || k.s > h.s)) h = k; if (h) this.holeshot = h; }
    }
  }
  return { Race, PH, OFF, PLANT, BUOY_R, GATE_HALF, FIN_HALF, TRICKS, wakeHalf, wakeH, WAKE_LIFE, steerOf, thrustOf, dragOf, revOf };
})();
if (typeof module !== 'undefined') module.exports = GAME;
