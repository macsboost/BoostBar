  /* From the game's src/app.js (macsboost/watercraft-racing), unchanged: the logo on the riders' vests, a thrown rider's
     flight, swim and climb back on, and the hollow a landing hull pushes in the water. The rest of the game's app layer
     (input, sound, menus, multiplayer, sharing) is not part of the screen saver. */
  /* ---------- the MacsBoost fish and wordmark across the back of each rider's vest ----------
     A small patch of surface laid over the back of the vest: its points are dropped onto the vest by casting rays at it
     from behind, so it follows the vest's curve whatever the rider's size. It hangs off the vest, so it moves with him. */
  let jacketTex = null;
  function jacketTexture() {
    if (jacketTex) return jacketTex;
    const draw = (c, w, h) => {
      c.clearRect(0, 0, w, h);
      const fish = $('logoFish'), word = $('logoWord'), ok = (i) => i && i.complete && i.naturalWidth > 0;
      if (!ok(fish) || !ok(word)) return;
      const LW = w * 0.92, sc = LW / 1184, x = (w - LW) / 2, y = (h - 536 * sc) / 2;
      c.save(); c.shadowColor = 'rgba(0,0,0,.85)'; c.shadowBlur = 6;
      for (let n = 0; n < 2; n++) { c.drawImage(allWhite(fish), x, y, LW, 336 * sc); c.drawImage(word, x, y + 384 * sc, LW, 152 * sc); }
      c.restore();
    };
    jacketTex = canvasTex(512, 256, draw);
    buoyTexs.push(() => { draw(jacketTex.image.getContext('2d'), 512, 256); jacketTex.needsUpdate = true; });
    return jacketTex;
  }
  function backPatch(root) {
    try {
      let vest = null; root.traverse((o) => { if (o.isMesh && o.material && o.material.name === 'Vest') vest = o; });
      if (!vest) return;
      vest.geometry.computeBoundingBox();
      const bb = vest.geometry.boundingBox, VW = bb.max.x - bb.min.x, VH = bb.max.y - bb.min.y;
      const W = VW * 0.66, H = W / 2, cy = bb.min.y + VH * 0.6, NX = 8, NY = 4, pos = [], uv = [], idx = [];
      root.updateMatrixWorld(true);
      const rc = new THREE.Raycaster(), o = new V3(), d = new V3();
      for (let j = 0; j <= NY; j++) for (let i = 0; i <= NX; i++) {
        const x = W / 2 - (W * i) / NX, y = cy + H / 2 - (H * j) / NY; let z = bb.min.z; // +X is his left, so seen from behind the picture runs left to right
        o.set(x, y, bb.min.z - 0.5); vest.localToWorld(o); d.set(0, 0, 1).transformDirection(vest.matrixWorld);
        rc.set(o, d); const hit = rc.intersectObject(vest, false)[0];
        if (hit) z = vest.worldToLocal(hit.point.clone()).z;
        pos.push(x, y, z - 0.006); uv.push(i / NX, 1 - j / NY);
      }
      for (let j = 0; j < NY; j++) for (let i = 0; i < NX; i++) { const p = j * (NX + 1) + i; idx.push(p, p + 1, p + NX + 1, p + 1, p + NX + 2, p + NX + 1); }
      const g = new THREE.BufferGeometry();
      g.setAttribute('position', new THREE.Float32BufferAttribute(pos, 3)); g.setAttribute('uv', new THREE.Float32BufferAttribute(uv, 2)); g.setIndex(idx);
      const m = new THREE.Mesh(g, new THREE.MeshBasicMaterial({ map: jacketTexture(), color: 0xeeeeee, transparent: true, depthWrite: false, side: THREE.DoubleSide, polygonOffset: true, polygonOffsetFactor: -2, polygonOffsetUnits: -2 }));
      m.frustumCulled = false; m.renderOrder = 1; vest.add(m);
    } catch (e) { /* the game runs fine without the patch */ }
  }

  /* ---------- rider thrown off: flight, swim, climb back on ---------- */
  const YAX = new V3(0, 1, 0), _fq = new QT(), _fq2 = new QT(), _fw = new V3();
  const SIT_ARMS = { uaDL: [0.28, -0.92, 0.2], faDL: [0.1, -0.9, 0.42], uaDR: [-0.28, -0.92, 0.2], faDR: [-0.1, -0.9, 0.42] }; // hands on the seat beside him
  const SWIM_W = 5.8; // arm cycles at about one a second (rad/s)
  const SWIM_U = [[0.18, 0.98, 0.08], [0.3, 0.25, 0.92], [0.22, -0.95, 0.2], [0.62, 0.05, -0.78]]; // upper arm at entry, mid pull, finish, mid recovery (left arm)
  const SWIM_F = [[0.1, 0.99, 0.1], [-0.1, -0.35, 0.93], [0.18, -0.98, 0], [0.25, 0.75, 0.3]];     // forearm at the same four moments
  /* thrown up the beach: flat on his face with his arms out, then up onto his feet, then walking (the stride keeps time with the ground he covers) */
  const PRONE = () => poseQ(P({ ua: [0, 0, 1.9], fa: [-0.5, 0, 0.3], th: [0.05, 0, 0.16], sh: [0.05, 0, 0], head: [-0.25, 0, 0], spine: [-0.08, 0, 0] }));
  function walkPose(now, wade) {
    const a = now * 7.2, s1 = Math.sin(a), sw = wade ? 0.36 : 0.5;
    return poseQ(P({ spine: [0.12, 0.1 * s1, 0], head: [-0.05, 0, 0], th: [-sw * s1, 0, 0.03], thR: [sw * s1, 0, 0.03], sh: [0.75 * Math.max(0, Math.cos(a)) + 0.08, 0, 0], shR: [0.75 * Math.max(0, -Math.cos(a)) + 0.08, 0, 0],
      ua: [0.42 * s1, 0, 0.12], uaR: [-0.42 * s1, 0, 0.12], fa: [-0.45, 0, 0], ft: [0, 0.18, 0] }));
  }
  function fallPose(ph, now) {
    if (ph === 1) return poseQ(P({ ua: [0, 0, 2.1], fa: [0, 0, 0.4], th: [-0.6, 0, 0.3], sh: [1.0, 0, 0], spine: [0.2, 0, 0] })); // spread-eagled
    /* American crawl. One arm cycle (seen for the left arm; the right is half a cycle behind):
         0.00  the hand enters ahead of the shoulder, arm stretched forward
         0.25  the pull: elbow high, forearm pointing down, sweeping back under the body
         0.50  the push finishes with the arm back along the hip
         0.75  the recovery: the elbow lifts out of the water and leads, the forearm hanging relaxed
       The shoulders roll toward the pulling arm, so the recovering shoulder comes up out of the water. The face is down
       in the water and turns to the left to breathe as the left arm recovers. The legs flutter from the hips, three
       beats to each arm stroke, knees nearly straight. Directions are in the torso frame: +X his left, +Y toward his
       head (the way he is going), +Z his chest side (down into the water). */
    const cyc = (now * SWIM_W) / TAU, pL = cyc - Math.floor(cyc), pR = (pL + 0.5) % 1;
    const armAt = (p, K) => { const x = p * 4, i = Math.floor(x) % 4, u = x - Math.floor(x), A = K[i], B = K[(i + 1) % 4]; return [A[0] + (B[0] - A[0]) * u, A[1] + (B[1] - A[1]) * u, A[2] + (B[2] - A[2]) * u]; };
    const mirX = (d) => [-d[0], d[1], d[2]];
    const roll = 0.55 * Math.sin(TAU * (pL - 0.5)); // + lifts the left shoulder, at its highest in mid recovery; the hips follow part of the way
    const air = Math.pow(Math.max(0, Math.sin(TAU * (pL - 0.5))), 1.5); // the breath, on the left
    const kick = now * SWIM_W * 3, kl = Math.sin(kick), kr = -kl;
    return poseQ(P({ head: [-0.12 - 0.1 * air, 1.0 * air, 0], spine: [-0.06, 0.6 * roll, 0], hips: [0, 0.4 * roll, 0],
      uaDL: armAt(pL, SWIM_U), faDL: armAt(pL, SWIM_F), uaDR: mirX(armAt(pR, SWIM_U)), faDR: mirX(armAt(pR, SWIM_F)),
      th: [0.24 * kl, 0, 0.04], thR: [0.24 * kr, 0, 0.04], sh: [0.1 + 0.22 * Math.max(0, -kl), 0, 0], shR: [0.1 + 0.22 * Math.max(0, -kr), 0, 0], ft: [0.5, 0.18, 0] })); // (toes pointed)
  }
  function applyFall(r, k, now) {
    const f = k.fall, b = r.body, J = b.J, root = r.root;
    if (!b.sit) { const a = poseQ(P(SIT_ARMS)); b.sit = {}; for (const nm of JOINTS) b.sit[nm] = /Arm/.test(nm) ? a[nm] : b.rest[nm].clone(); }
    if (r.fellPh !== f.ph) { // entering a phase: remember how the body was, to move on from there
      r.fellPh = f.ph; const F = (r.fallFrom = { p: root.position.clone(), q: root.quaternion.clone(), h: J.Hips.position.clone(), j: {} });
      for (const nm of JOINTS) F.j[nm] = J[nm].quaternion.clone();
    }
    r.fell = true;
    const F = r.fallFrom;
    if (f.ph <= 2) { // in the air, then in the water: placed in the world, not on the ski
      const onLand = f.ph === 2 && f.land, lying = f.land === 1 && f.t < GAME.PLANT, bedY = race.surf ? race.surf.bed(f.rx, f.ry) : -9, hipH = 0.5 * b.L + 0.5 * b.L + 0.06;
      const pose = onLand ? (lying ? PRONE() : walkPose(now, bedY < -0.4)) : fallPose(f.ph, now);
      for (const nm of JOINTS) { if (pose[nm]) J[nm].quaternion.copy(pose[nm]); else J[nm].quaternion.identity(); }
      J.Hips.position.set(0, 0, 0);
      r.g.updateMatrixWorld(true);
      let y, tilt;
      let roll = 0; const md = f.mode || 0; // how he came off: 0 over the bars, 1 off the side, 2 off the back
      if (f.ph === 1) { y = f.rz + 0.25; if (md === 1) { tilt = 0.3; roll = (f.side < 0 ? -1 : 1) * (0.5 + f.t * 5); } else if (md === 2) tilt = -(0.5 + f.t * 4.2); else tilt = 0.4 + f.t * 6.5; } // tumbling forward; rolling off sideways; going over backwards
      else if (onLand) { const up = f.land === 1 ? sm((f.t - (GAME.PLANT - 0.7)) / 0.7) : sm(f.t / 0.5); // face down in the sand, then up onto his feet
        y = lerp(f.land === 1 ? 0.16 : -0.16 - bedY, hipH, up) + (up >= 1 ? 0.03 * Math.abs(Math.sin(now * 7.2)) : 0); tilt = lerp(f.land === 1 ? 1.5 : 1.3, 0.06, up); }
      else { const up = sm(f.t / 0.6); y = lerp(-0.75, -0.16, up) + 0.025 * Math.sin(now * SWIM_W * 2); tilt = lerp(0.5, 1.4, up); } // surfaces, then lies along the water
      _fw.set(f.rx, y + (onLand ? bedY : Math.max(seaY(f.rx, -f.ry), bedY)), -f.ry); r.seatN.worldToLocal(_fw); root.position.copy(_fw); // (he floats on the waves)
      _fq.setFromAxisAngle(YAX, f.dir + Math.PI / 2).multiply(_fq2.setFromAxisAngle(XAX, tilt)); if (roll) _fq.multiply(_fq2.setFromAxisAngle(ZAX, roll));
      r.seatN.getWorldQuaternion(_fq2); root.quaternion.copy(_fq2.invert()).multiply(_fq);
      return;
    }
    const BACK = -0.55; // where he lands on the seat, behind his riding position
    if (f.ph === 3) {
      /* climbing on, in the seat's frame (seat mount at the origin; the rear deck is 0.26 below it, the water about 0.45):
         A  0.0-0.6 s  in the water at the transom, both hands up to the grab handle behind the seat
         B  0.6-1.4 s  hauls himself up and gets his knees onto the rear deck, still holding the handle
         C  1.4-2.3 s  lets go, swings up astride the back of the seat */
      const thigh = b.L / 2, PA = _pa.set(0, -0.6, -1.45), PB = _pb.set(0, -0.26 + 0.97 * thigh, -1.04), PC = _pc.set(0, 0, BACK);
      let hold = 1; // how firmly the hands are on the handle
      const mix = (A, Bq, u) => { for (const nm of JOINTS) J[nm].quaternion.slerpQuaternions(A[nm] || _fq.identity(), Bq[nm] || _fq2.identity(), u); };
      if (f.t < 0.6) {
        const u = sm(f.t / 0.6); hold = u;
        root.position.lerpVectors(F.p, PA, u); root.quaternion.slerpQuaternions(F.q, _fq.identity(), u); J.Hips.position.lerpVectors(F.h, _fw.set(0, 0, 0), u);
        mix(F.j, CLIMB.hang, u);
      } else if (f.t < 1.4) {
        const u = sm((f.t - 0.6) / 0.8);
        root.position.lerpVectors(PA, PB, u); root.position.y += 0.1 * Math.sin(Math.PI * u); root.quaternion.identity(); J.Hips.position.set(0, 0, 0);
        mix(CLIMB.hang, CLIMB.kneel, u);
      } else {
        const u = sm((f.t - 1.4) / 0.9); hold = 1 - sm(u / 0.35);
        root.position.lerpVectors(PB, PC, u); root.position.y += 0.16 * Math.sin(Math.PI * u); root.quaternion.identity(); J.Hips.position.lerpVectors(_fw.set(0, 0, 0), b.hipsRest, u);
        mix(CLIMB.kneel, b.sit, u);
      }
      if (hold > 0.01) { // two-bone reach from each shoulder to its end of the handle
        r.g.updateMatrixWorld(true);
        r.seatN.getWorldQuaternion(_fq2);
        [['UpperArm_L', 'ForeArm_L', 'Hand_L', 1], ['UpperArm_R', 'ForeArm_R', 'Hand_R', -1]].forEach((L) => {
          const U = J[L[0]], Lo = J[L[1]], sx = L[3];
          _ika.copy(U.quaternion); _ikb.copy(Lo.quaternion);
          _fw.set(sx * 0.12, -0.015, -0.91).applyMatrix4(r.seatN.matrixWorld); // on the bar
          limbIK(J, L, _fw, _ikp.set(sx * 0.75, -0.6, -0.25).applyQuaternion(_fq2));
          U.quaternion.slerp(_ika, 1 - hold); Lo.quaternion.slerp(_ikb, 1 - hold); // (from the reach back toward the free pose as he lets go)
          U.updateWorldMatrix(false, true);
        });
      }
    } else if (f.ph === 4) { // two scoots forward
      const u = clamp(f.t / 0.7, 0, 1);
      root.position.set(0, 0.06 * Math.abs(Math.sin(TAU * u)), BACK * (1 - sm(u))); root.quaternion.identity(); J.Hips.position.copy(b.hipsRest);
      for (const nm of JOINTS) J[nm].quaternion.copy(b.sit[nm]);
      /* the torso hops forward; the feet stay down on the deck. Each hop carries the hips ahead of the feet, so the knees
         fold and come up, then the feet are nudged forward along the deck to catch up, ready for the next one */
      r.g.updateMatrixWorld(true); r.seatN.getWorldQuaternion(_fq2);
      const LEGS = [['Thigh_L', 'Shin_L', 'Foot_L'], ['Thigh_R', 'Shin_R', 'Foot_R']];
      if (!F.feet) { // where the feet end up (his riding position), and how they sit on the deck, in the seat's frame
        const z0 = root.position.z;
        F.feet = LEGS.map((L) => { const ft = J[L[2]]; ft.getWorldPosition(_fw); r.seatN.worldToLocal(_fw); ft.getWorldQuaternion(_fq); return { p: new V3(_fw.x, _fw.y, _fw.z - z0), q: _fq2.clone().invert().multiply(_fq) }; });
      }
      const nudged = 0.5 * sm((u - 0.3) / 0.2) + 0.5 * sm((u - 0.8) / 0.2); // the feet go in two short slides, each after its hop
      LEGS.forEach((L, n) => {
        const ft = F.feet[n], sx = ft.p.x < 0 ? -1 : 1;
        _fw.set(ft.p.x, ft.p.y, ft.p.z + BACK * (1 - nudged)).applyMatrix4(r.seatN.matrixWorld);
        limbIK(J, L, _fw, _ikp.set(sx * 0.35, 0.7, 0.7).applyQuaternion(_fq2)); // knees forward, up and a little out
        J[L[1]].updateWorldMatrix(false, false); J[L[1]].getWorldQuaternion(_fq);
        J[L[2]].quaternion.copy(_fq.invert()).multiply(_ika.copy(_fq2).multiply(ft.q)); // the sole stays flat on the deck
      });
    } else { // hands back to the bars
      const u = sm(f.t / 0.4);
      root.position.set(0, 0, 0); root.quaternion.identity(); J.Hips.position.copy(b.hipsRest);
      for (const nm of JOINTS) J[nm].quaternion.slerpQuaternions(b.sit[nm], b.rest[nm], u);
    }
  }
  const _pa = new V3(), _pb = new V3(), _pc = new V3(), _ikp = new V3(), _ika = new QT(), _ikb = new QT();
  const CLIMB = {
    hang: poseQ(P({ spine: [0.5, 0, 0], head: [-0.35, 0, 0], th: [0.2, 0, 0.1], sh: [0.35, 0, 0], ua: [-1.9, 0, 0.2], fa: [-0.3, 0, 0] })), // chest to the transom, legs trailing in the water
    kneel: poseQ(P({ spine: [0.7, 0, 0], head: [-0.4, 0, 0], th: [-0.12, 0, 0.14], sh: [1.6, 0, 0], ft: [0.5, 0.18, 0], ua: [-1.2, 0, 0.2], fa: [-0.4, 0, 0] })), // on his knees on the deck, leaning over the seat
  };
  function limbIK(J, L, target, pole) { // aim a two-bone limb (upper, lower, end) so its end reaches `target`; all in world space
    const U = J[L[0]], Lo = J[L[1]], E = J[L[2]];
    U.getWorldPosition(_s); Lo.getWorldPosition(_el); E.getWorldPosition(_h);
    const L1 = _el.distanceTo(_s), L2 = _h.distanceTo(_el);
    _dir.copy(target).sub(_s); const dist = Math.min(_dir.length(), L1 + L2 - 1e-3); _dir.normalize();
    const a = (L1 * L1 - L2 * L2 + dist * dist) / (2 * dist), h = Math.sqrt(Math.max(L1 * L1 - a * a, 0));
    _va.copy(_el).sub(_s);
    _pole.copy(pole).addScaledVector(_dir, -pole.dot(_dir));
    if (_pole.lengthSq() < 1e-8) return;
    _pole.normalize(); _vb.copy(_dir).multiplyScalar(a).addScaledVector(_pole, h).normalize();
    swing(U, _va.normalize(), _vb);
    Lo.getWorldPosition(_el); E.getWorldPosition(_h);
    _va.copy(_h).sub(_el).normalize(); _vb.copy(_s).addScaledVector(_dir, dist).sub(_el).normalize();
    swing(Lo, _va, _vb);
  }
  function endFall(r) { resetBody(r); r.root.position.set(0, 0, 0); r.root.quaternion.identity(); r.fell = false; r.fellPh = 0; }

  /* ---------- the water parts where a hull has come down ----------
     A hull that lands is driven under its floating line (k.dip), and it is moving: the water has no time to close over
     the deck and round the rider. So the sea's own surface is pushed down into a hollow in the hull's outline, trailing
     a way behind it, and rises again as the hull comes back up.
     How, after the sea has been drawn: (1) an unseen lid in the hull's outline, lying just on the water, marks the pixels
     where it can be seen (stencil). Where a wave nearer the camera stands in front of it, it cannot, and nothing is
     cut: the wave still hides the hull. (2) In the marked pixels the sea's depth is wiped, so what is under the lid
     can show. (3) A small dished patch is drawn there by the sea's own shader, level with the sea at its edge and sunk
     by the hull's depth in the middle; only its upper side is drawn, so from the side one looks in over the near edge
     at the far side of the hollow. The wake keeps out of the marked pixels. All of it rides the waves as the sea does. */
  const TROUGH = (() => {
    const OUT = [[-0.52, -1.5], [0, -1.7], [0.52, -1.5], [0.6, -0.3], [0.56, 0.5], [0.36, 1.2], [0, 1.72], [-0.36, 1.2], [-0.56, 0.5], [-0.6, -0.3]]; // (x to his left, z ahead); point 1 is the tip of the tail
    const N = OUT.length, RINGS = [[1.06, 0], [0.97, 0.3], [0.87, 0.78], [0.68, 1]], NR = RINGS.length; // (how far in from the outline, how much of the depth)
    for (const m of [wakeWater, foamMat]) { m.stencilWrite = true; m.stencilRef = 1; m.stencilFunc = THREE.NotEqualStencilFunc; m.stencilFail = m.stencilZFail = m.stencilZPass = THREE.KeepStencilOp; }
    const only = (m) => { m.stencilWrite = true; m.stencilRef = 1; m.stencilFunc = THREE.EqualStencilFunc; m.stencilFail = m.stencilZFail = m.stencilZPass = THREE.KeepStencilOp; return m; }; // draw in the marked pixels only
    const lidMat = new THREE.MeshBasicMaterial({ colorWrite: false, depthWrite: false, side: THREE.DoubleSide, polygonOffset: true, polygonOffsetFactor: -2, polygonOffsetUnits: -4 });
    lidMat.stencilWrite = true; lidMat.stencilRef = 1; lidMat.stencilFunc = THREE.AlwaysStencilFunc; lidMat.stencilZPass = THREE.ReplaceStencilOp; lidMat.stencilZFail = lidMat.stencilFail = THREE.KeepStencilOp; // (marks only where it passes the depth test: where no nearer water hides it)
    const wipeMat = only(new THREE.ShaderMaterial({ colorWrite: false, depthFunc: THREE.AlwaysDepth, side: THREE.DoubleSide,
      vertexShader: 'void main(){gl_Position=projectionMatrix*viewMatrix*vec4(position,1.);gl_Position.z=gl_Position.w*.99999;}', fragmentShader: 'void main(){gl_FragColor=vec4(0.);}' })); // the lid again, pushed to the far distance: it resets the depth there
    /* the dished patch is drawn by the sea's own shader, lit as the flat sea round it is (it is told the patch's depth
       only to place it), so its colour, ripples, foam and shallows are exactly the sea's and it cannot be told from it:
       the hollow shows only as the hull sitting lower in the water */
    const seaVS = water.material.vertexShader; if (seaVS.indexOf('p.y=e;') < 0) console.warn('TROUGH: the sea shader has changed; the landing hollow will not sink');
    const dishMat = only(new THREE.ShaderMaterial({ uniforms: waterU, side: THREE.FrontSide, extensions: { derivatives: true }, vertexShader: seaVS.replace('p.y=e;', 'p.y=e+position.y;'), fragmentShader: water.material.fragmentShader }));
    const made = [], LID_UP = 0.07; // (the lid rides a little above the water, so the sea between its corners does not poke through it)
    function make() {
      const nv = NR * N + 1, pos = new Float32Array(nv * 3), nor = new Float32Array(nv * 3), col = new Float32Array(nv * 4).fill(1), idx = [];
      // every triangle is wound so that its upper side is its front (seen from above, its corners run anticlockwise)
      const P = (v) => { if (v === NR * N) return [0, 0]; const q = Math.floor(v / N), o = OUT[v % N]; return [o[0] * RINGS[q][0], o[1] * RINGS[q][0]]; };
      const tri = (a, b2, c) => { const A = P(a), B = P(b2), C = P(c), ny = (B[1] - A[1]) * (C[0] - A[0]) - (B[0] - A[0]) * (C[1] - A[1]); if (ny >= 0) idx.push(a, b2, c); else idx.push(a, c, b2); };
      for (let q = 0; q < NR - 1; q++) for (let i = 0; i < N; i++) { const j = (i + 1) % N, a = q * N + i, b2 = q * N + j, c = (q + 1) * N + i, d = (q + 1) * N + j; tri(a, b2, c); tri(b2, d, c); }
      for (let i = 0; i < N; i++) tri((NR - 1) * N + i, (NR - 1) * N + (i + 1) % N, NR * N); // the floor
      const g = new THREE.BufferGeometry(); g.setAttribute('position', new THREE.BufferAttribute(pos, 3)); g.setAttribute('normal', new THREE.BufferAttribute(nor, 3)); g.setAttribute('color', new THREE.BufferAttribute(col, 4)); g.setIndex(idx);
      const lp = new Float32Array((N + 1) * 3), li = []; for (let i = 0; i < N; i++) li.push(N, i, (i + 1) % N);
      const gl = new THREE.BufferGeometry(); gl.setAttribute('position', new THREE.BufferAttribute(lp, 3)); gl.setIndex(li);
      const L = new THREE.Mesh(gl, lidMat), W = new THREE.Mesh(gl, wipeMat), B = new THREE.Mesh(g, dishMat);
      L.renderOrder = -1.98; W.renderOrder = -1.97; B.renderOrder = -1.96; // (the sea is -2, the wake -1.5 and later)
      for (const m of [L, W, B]) { m.frustumCulled = false; m.visible = false; scene.add(m); }
      return { L, W, B, pos, lp, g, gl };
    }
    return () => {
      for (let i = 0; i < racers.length; i++) {
        const r = racers[i], k = race.skis[i], d = k && !(k.air > 0) && race.surf ? k.dip || 0 : 0;
        if (!(d > 0.015)) { if (made[i]) made[i].L.visible = made[i].W.visible = made[i].B.visible = false; continue; }
        const t = made[i] || (made[i] = make()), fx = r.fwd.x, fz = r.fwd.z, lx = r.left.x, lz = r.left.z, x0 = r.pos.x, z0 = r.pos.z;
        // the hollow trails behind a hull with way on: further the faster it is going and the deeper it is
        const tail = -1.55 - clamp(Math.abs(k.v) * 0.07, 0.15, 1.9) * clamp(d / 0.1, 0, 1);
        for (let p = 0; p < N; p++) {
          const ox = OUT[p][0], oz = p === 1 ? tail : OUT[p][1];
          for (let q = 0; q < NR; q++) { const sc = RINGS[q][0], o = (q * N + p) * 3; t.pos[o] = x0 + lx * ox * sc + fx * oz * sc; t.pos[o + 1] = -d * RINGS[q][1]; t.pos[o + 2] = z0 + lz * ox * sc + fz * oz * sc; } // (heights are below the sea's surface: the shader adds the waves)
          const wx = x0 + lx * ox + fx * oz, wz = z0 + lz * ox + fz * oz; t.lp[p * 3] = wx; t.lp[p * 3 + 1] = seaY(wx, wz) + LID_UP; t.lp[p * 3 + 2] = wz;
        }
        const c = NR * N * 3; t.pos[c] = x0; t.pos[c + 1] = -d; t.pos[c + 2] = z0; t.lp[N * 3] = x0; t.lp[N * 3 + 1] = seaY(x0, z0) + LID_UP; t.lp[N * 3 + 2] = z0;
        t.g.attributes.position.needsUpdate = true; t.gl.attributes.position.needsUpdate = true;
        t.L.visible = t.W.visible = t.B.visible = true;
      }
    };
  })();
