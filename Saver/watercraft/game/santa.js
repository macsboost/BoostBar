  /* ---------- Santa hats ----------
     Every rider wears one in December. ?santa=on puts them on at any time of year, ?santa=off takes them off.
     The hat sits on the helmet: a white fur brim, a red crown, and a red tail that ends in a white pom. The tail is
     three stiff pieces on a chain, and the pom on the end of it has weight: it hangs when he sits still, streams
     back in the wind at speed, is left behind when he launches, floats up in the air and whips round in a turn.
     hatChainStep() is the physics, in plain numbers (tests/t_santa.js runs it); the rest places the pieces. */
  const SANTA = { mode: 'auto', on: false, at: -1e9 };
  try { const m = String(window.location.search || '').match(/[?&]santa(?:=([a-z0-9]*))?(?=&|$)/i); if (m) { const v = (m[1] || 'on').toLowerCase(); SANTA.mode = v === 'off' || v === '0' || v === 'no' ? 'off' : v === 'auto' ? 'auto' : 'on'; } } catch (e) {}
  const santaOn = () => SANTA.mode === 'on' || (SANTA.mode === 'auto' && new Date().getMonth() === 11);
  const HAT_SEG = [0.08, 0.08, 0.075];      // the tail's three pieces, metres (for a rider of ordinary size)
  const HAT_R = [0.046, 0.036, 0.027, 0.021]; // its thickness at each joint
  const HAT_INV = [0, 1, 1, 0.3];           // 1 / mass at each joint: the crown is fixed, the pom is the heavy end
  const HAT_DRAG = [0, 1.6, 1.5, 1.0];      // how hard the air slows each (1/s): the heavy pom gives way least
  const HAT_POM = 0.047;
  /* One step of the tail. c = { p, q, live }: the four joints now and a step ago (x, y, z each; joint 0 is the top of
     the crown). a: where the top of the crown is now; u: the way the crown points; side: the rider's left; hc, hr: the
     helmet, as a ball the tail cannot pass through; s: the rider's size (1 is ordinary). World metres, +Y up. */
  function hatChainStep(c, a, u, side, s, hc, hr, dt, now) {
    const p = c.p, q = c.q;
    const jump = Math.hypot(a[0] - p[0], a[1] - p[1], a[2] - p[2]);
    if (!c.live || !(jump < 2.5)) { // new, or he has been put somewhere else: hang it afresh, at rest
      for (let k = 0; k < 3; k++) {
        p[k] = a[k];
        p[3 + k] = a[k] + u[k] * HAT_SEG[0] * s;
        p[6 + k] = p[3 + k] + side[k] * HAT_SEG[1] * s;
        p[9 + k] = p[6 + k] + (k === 1 ? -1 : 0) * HAT_SEG[2] * s;
      }
      q.set(p); c.live = true; c.ph = c.ph || 0; return;
    }
    dt = Math.min(Math.max(dt, 1 / 400), 1 / 15);
    const N = 4, h = dt / N, a0 = [p[0], p[1], p[2]], wind = Math.min(jump / dt, 40);
    for (let n = 1; n <= N; n++) {
      const f = n / N, ax = a0[0] + (a[0] - a0[0]) * f, ay = a0[1] + (a[1] - a0[1]) * f, az = a0[2] + (a[2] - a0[2]) * f;
      for (let i = 1; i < 4; i++) {
        const o = i * 3, d = Math.exp(-HAT_DRAG[i] * h);
        // flutter: the wind shakes it, more the faster he goes (the pom most, across and up and down)
        const fl = (i === 3 ? 0.3 : 0.12) * wind * h * h, w1 = Math.sin(now * 23 + c.ph + i * 1.9), w2 = Math.sin(now * 17.3 + c.ph * 1.7 + i);
        for (let k = 0; k < 3; k++) {
          const v = (p[o + k] - q[o + k]) * d; q[o + k] = p[o + k];
          p[o + k] += v + (k === 1 ? -9.81 * h * h : 0) + fl * (w1 * side[k] + (k === 1 ? w2 * 0.6 : 0));
        }
      }
      // the first piece is the stiff end of the crown: it tries to stand up on the hat, and is laid back by the wind
      { const st = 1 - Math.exp(-9 * h); p[3] += (ax + u[0] * HAT_SEG[0] * s - p[3]) * st; p[4] += (ay + u[1] * HAT_SEG[0] * s - p[4]) * st; p[5] += (az + u[2] * HAT_SEG[0] * s - p[5]) * st; }
      for (let it = 0; it < 5; it++) {
        p[0] = ax; p[1] = ay; p[2] = az;
        for (let i = 0; i < 3; i++) { // each piece keeps its length; the lighter end gives
          const o = i * 3, dx = p[o + 3] - p[o], dy = p[o + 4] - p[o + 1], dz = p[o + 5] - p[o + 2], len = Math.hypot(dx, dy, dz) || 1e-9;
          const e = (len - HAT_SEG[i] * s) / len, w0 = HAT_INV[i], w1 = HAT_INV[i + 1], k0 = e * w0 / (w0 + w1), k1 = e * w1 / (w0 + w1);
          p[o] += dx * k0; p[o + 1] += dy * k0; p[o + 2] += dz * k0; p[o + 3] -= dx * k1; p[o + 4] -= dy * k1; p[o + 5] -= dz * k1;
        }
        for (let i = 2; i < 4; i++) { // and it lies on the helmet, not in it
          const o = i * 3, dx = p[o] - hc[0], dy = p[o + 1] - hc[1], dz = p[o + 2] - hc[2], len = Math.hypot(dx, dy, dz) || 1e-9, R = hr + (i === 3 ? HAT_POM : HAT_R[i]) * s;
          if (len < R) { const e = R / len; p[o] = hc[0] + dx * e; p[o + 1] = hc[1] + dy * e; p[o + 2] = hc[2] + dz * e; }
        }
      }
    }
    p[0] = a[0]; p[1] = a[1]; p[2] = a[2];
    for (let i = 0; i < 3; i++) { // last, from the crown outward: no piece is ever drawn stretched
      const o = i * 3, dx = p[o + 3] - p[o], dy = p[o + 4] - p[o + 1], dz = p[o + 5] - p[o + 2], e = HAT_SEG[i] * s / (Math.hypot(dx, dy, dz) || 1e-9);
      p[o + 3] = p[o] + dx * e; p[o + 4] = p[o + 1] + dy * e; p[o + 5] = p[o + 2] + dz * e;
    }
  }
  const HAT_TOP = [0, 0.19, -0.05], HAT_AXIS = (() => { const v = [0.3, 0.92, -0.25], n = Math.hypot(v[0], v[1], v[2]); return v.map((x) => x / n); })(); // the top of the crown, and the way it points (up, a little back and to his left), in the hat's own frame
  const HAT_HEAD = [0, -0.055, 0.02], HAT_HEAD_R = 0.15; // the helmet, in the hat's frame
  let hatMats = null;
  function santaHat(body) {
    const k = body.k || 1, head = body.J.Head;
    if (!hatMats) hatMats = { red: new THREE.MeshStandardMaterial({ color: 0xb30d17, roughness: 0.85 }), fur: new THREE.MeshStandardMaterial({ color: 0xf6f6f1, roughness: 0.95 }) };
    const g = new THREE.Group(); g.name = 'SantaHat';
    g.position.set(0, 0.172 * k, 0.004 * k); g.rotation.x = -0.2; g.scale.setScalar(k); // tipped back so the brim clears the visor peak
    const fluff = (geo, amp) => { // fur: a lumpy outline (the shading stays smooth)
      const P = geo.attributes.position, Nn = geo.attributes.normal;
      for (let i = 0; i < P.count; i++) {
        const x = P.getX(i), y = P.getY(i), z = P.getZ(i), b = amp * (Math.sin(x * 97 + y * 61) * Math.sin(z * 83 - y * 47) + 0.5 * Math.sin(x * 211 + z * 173 + y * 139));
        P.setXYZ(i, x + Nn.getX(i) * b, y + Nn.getY(i) * b, z + Nn.getZ(i) * b);
      }
      return geo;
    };
    const mesh = (geo, mat) => { const m = new THREE.Mesh(geo, mat); m.frustumCulled = false; g.add(m); return m; };
    // the brim: a fat ring round the helmet (the opening is 22 cm across and 26 cm long)
    { const geo = new THREE.TorusGeometry(0.132, 0.037, 10, 28); geo.rotateX(Math.PI / 2); geo.scale(0.94, 1.12, 1.06); geo.translate(0, 0.012, 0); mesh(fluff(geo, 0.004), hatMats.fur); }
    // the crown: wide at the brim, narrowing to the tail, leaning back
    { const geo = new THREE.CylinderGeometry(HAT_R[0], 0.114, HAT_TOP[1], 18, 3, true); geo.translate(0, HAT_TOP[1] / 2, 0); geo.scale(1, 1, 1.14);
      const P = geo.attributes.position; for (let i = 0; i < P.count; i++) P.setZ(i, P.getZ(i) + HAT_TOP[2] / HAT_TOP[1] * P.getY(i));
      geo.computeVertexNormals(); mesh(geo, hatMats.red); }
    const segs = [], joints = [];
    for (let i = 0; i < 3; i++) {
      const geo = new THREE.CylinderGeometry(HAT_R[i + 1], HAT_R[i], 1, 10, 1, true); geo.translate(0, 0.5, 0); segs.push(mesh(geo, hatMats.red));
      joints.push(mesh(new THREE.SphereGeometry(HAT_R[i], 10, 8), hatMats.red));
    }
    const pom = mesh(fluff(new THREE.SphereGeometry(HAT_POM, 12, 9), 0.005), hatMats.fur);
    g.visible = false; head.add(g);
    body.hat = { g, segs, joints, pom, c: { p: new Float64Array(12), q: new Float64Array(12), live: false, ph: Math.random() * 6.28 }, l: new Float64Array(12) };
  }
  const _hy = new THREE.Vector3(0, 1, 0), _hd = new THREE.Vector3();
  function santaStep(r, now, dt) {
    const hat = r.body.hat; if (!hat) return;
    if (!(Math.abs(now - SANTA.at) < 5)) { SANTA.at = now; SANTA.on = santaOn(); }
    if (hat.g.visible !== SANTA.on) { hat.g.visible = SANTA.on; hat.c.live = false; }
    if (!SANTA.on || !r.g.visible) { hat.c.live = false; return; }
    const g = hat.g; g.updateWorldMatrix(true, false);
    const e = g.matrixWorld.elements, s2 = e[0] * e[0] + e[1] * e[1] + e[2] * e[2], s = Math.sqrt(s2);
    if (!(s > 1e-6)) return;
    const pt = (v) => [e[0] * v[0] + e[4] * v[1] + e[8] * v[2] + e[12], e[1] * v[0] + e[5] * v[1] + e[9] * v[2] + e[13], e[2] * v[0] + e[6] * v[1] + e[10] * v[2] + e[14]];
    const dir = (v) => [(e[0] * v[0] + e[4] * v[1] + e[8] * v[2]) / s, (e[1] * v[0] + e[5] * v[1] + e[9] * v[2]) / s, (e[2] * v[0] + e[6] * v[1] + e[10] * v[2]) / s];
    hatChainStep(hat.c, pt(HAT_TOP), dir(HAT_AXIS), dir([1, 0, 0]), s, pt(HAT_HEAD), HAT_HEAD_R * s, dt, now);
    // back into the hat's own frame, and the pieces laid along the chain
    const p = hat.c.p, l = hat.l;
    for (let i = 0; i < 4; i++) {
      const o = i * 3, x = p[o] - e[12], y = p[o + 1] - e[13], z = p[o + 2] - e[14];
      l[o] = (x * e[0] + y * e[1] + z * e[2]) / s2; l[o + 1] = (x * e[4] + y * e[5] + z * e[6]) / s2; l[o + 2] = (x * e[8] + y * e[9] + z * e[10]) / s2;
    }
    for (let i = 0; i < 3; i++) {
      const o = i * 3, m = hat.segs[i];
      _hd.set(l[o + 3] - l[o], l[o + 4] - l[o + 1], l[o + 5] - l[o + 2]); const len = _hd.length() || 1e-6;
      m.position.set(l[o], l[o + 1], l[o + 2]); m.scale.set(1, len, 1); m.quaternion.setFromUnitVectors(_hy, _hd.multiplyScalar(1 / len));
      hat.joints[i].position.set(l[o], l[o + 1], l[o + 2]);
    }
    hat.pom.position.set(l[9], l[10], l[11]);
  }
