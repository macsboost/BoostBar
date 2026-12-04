"""The game's renderer patches, from build.py in macsboost/watercraft-racing (unchanged but for where the files are read
from). tools/build_watercraft.py runs this with `js` (the demo's script, game/renderer.js) and `open` pointed at game/;
it leaves `course` (the demo's course generator) and `r` (the patched renderer) behind.
"""
import re
assert js.count('const TR_N = 150, TR_LIFE = 10;')==1
js=js.replace('const TR_N = 150, TR_LIFE = 10;','const TR_N = 180, TR_LIFE = 6.5;')   # the wake is seen for 6.3 s: 170 m at 60 mph, one sample a metre
assert js.count('const V_TOP = 23.5,')==1
js=js.replace('const V_TOP = 23.5,','const V_TOP = 25.73,')   # the racing line's top speed, raised with the skis' (60 mph flat out)
course=js[js.index('const CORE = (() => {'):js.index("if (typeof module !== 'undefined') module.exports = CORE;")]
rs=js.index('/* ===== BoostBar Jet Racer screen saver: rendering'); re_=js.index('  /* ---------- HUD + settings ---------- */')
r=js[rs:re_]
def rep(a,b):
    global r
    assert r.count(a)==1,(a[:60],r.count(a)); r=r.replace(a,b)
rep("localStorage.getItem('boostbar-jetrace')","null")
rep("localStorage.setItem('boostbar-jetrace', JSON.stringify(S))","void 0")
rep("  function subject(sh) {\n","  function subject(sh) {\n    if (playCam()) return race.skis[G.me];\n")
rep("    switch (sh.type) {\n","""    switch (sh.type) {
      case 'play': case 'far': { // the player's chase cameras: behind the hull, swung a little toward where it is actually going
        const far = sh.type === 'far', vf = clamp(k.v / CORE.V_TOP, 0, 1), sp = Math.hypot(k.vx, k.vy);
        tmp.copy(f); if (sp > 3) tmp.multiplyScalar(0.72).add(_d.set(k.vx / sp, 0, -k.vy / sp).multiplyScalar(0.28)).normalize();
        des.copy(P).addScaledVector(tmp, -(far ? 11.5 : 6.4) - 1.5 * vf); des.y = (far ? 5.2 : 2.45) + 0.4 * vf;
        dlook.copy(P).addScaledVector(tmp, far ? 7 : 5.5); dlook.y = 0.95; fov = (far ? 54 : 58) + 12 * vf; rate = 7; break; }
      case 'top': des.set(P.x, 62, P.z + 20); dlook.copy(P); fov = 50; rate = 5; break; // the MACSBOOST Blimp Cam
      case 'helmet': { // inside the rider's helmet, looking out through his goggles: his arms and the bars below, the water ahead
        const H = r.body.J.Head; H.getWorldPosition(_hp); H.getWorldQuaternion(_hq);
        _hf.set(0, 0, 1).applyQuaternion(_hq); _hu.set(0, 1, 0).applyQuaternion(_hq);
        des.copy(_hp).addScaledVector(_hf, 0.03).addScaledVector(_hu, 0.07);      // at his eyes
        // riding, he looks where the ski is going, with only a share of what his head and shoulders do; thrown, the view is his head's own
        if (k.fall) { _hs.copy(_hf); roll = 0; } else { _hs.copy(f).multiplyScalar(0.7).addScaledVector(_hf, 0.3).normalize(); roll = -r.lean * 0.6 + (k.rl || 0) * 0.6; }
        dlook.copy(des).addScaledVector(_hs, 10); dlook.y -= k.fall ? 0 : 6.2;      // eyes down the course, low enough to have his arms and the bars in view
        fov = 100; rate = 1e3; helm = true; break; }
""")
rep("const stT = spinning ? dir * STEER_MAX : clamp(k.k * 7.5 + k.pv * 0.14 + wob, -STEER_MAX, STEER_MAX);","const stT = spinning ? dir * STEER_MAX : clamp(k.st * STEER_MAX + wob, -STEER_MAX, STEER_MAX);")
rep("const thr = k.v > 0.3 || k.acc > 0.5 ? clamp(0.2 + 0.55 * vf + 0.45 * clamp(k.acc / 6.5, 0, 1), 0, 1) : 0; // throttle","const thr = k.rev > 0.04 || k.v > 0.5 ? clamp(0.12 + 0.88 * k.rev, 0, 1) : 0; // how hard the pump is working (engine speed)")
rep("/* ===== BoostBar Jet Racer screen saver: rendering, cameras, HUD ===== */","/* ===== rendering and cameras (from the BoostBar Jet Racer screen saver) ===== */")

rep("""    const ban = new THREE.Mesh(new THREE.PlaneGeometry(34, 5), new THREE.MeshBasicMaterial({ map: canvasTex(1024, 152, (c, w, h) => {
      c.fillStyle = '#0b0b0c'; c.fillRect(0, 0, w, h); c.fillStyle = '#ff7a1a'; c.fillRect(0, h - 14, w, 14); c.fillRect(0, 0, w, 14);
      c.fillStyle = '#fff'; c.font = 'italic 900 84px Helvetica, Arial, sans-serif'; c.textAlign = 'center'; c.textBaseline = 'middle'; c.fillText('BOOSTBAR  JET RACER  GRAND PRIX', w / 2, h / 2 + 4, w - 40);
    }) }));""","""    // the banner over the beach, in the logo's own lettering: MACSBOOST is the wordmark artwork itself, and WATERCRAFT RACING
    // is set to match it (Sofachrome where the viewer has it, otherwise Michroma, as on the buoys). Drawn again when the
    // artwork and the face have arrived.
    const banDraw = (c, w, h) => {
      c.fillStyle = '#0b0b0c'; c.fillRect(0, 0, w, h); c.fillStyle = '#ff7a1a'; c.fillRect(0, h - 14, w, 14); c.fillRect(0, 0, w, 14);
      const word = $('logoWord'), FACE = '"Sofachrome", "Sofachrome Rg", "Michroma", "Arial Black", "Helvetica Neue", Arial, sans-serif', WH = 44, WW = (WH * 1184) / 152, x0 = 26, gap = 30;
      c.fillStyle = '#fff'; c.textBaseline = 'middle'; c.font = 'italic 400 ' + Math.round(WH * 0.98) + 'px ' + FACE;
      let x = x0;
      if (word && word.complete && word.naturalWidth > 0) { c.drawImage(word, x0, h / 2 + 2 - WH / 2, WW, WH); x += WW + gap; }
      else { c.textAlign = 'left'; c.fillText('MACSBOOST', x0, h / 2 + 4, WW); x += WW + gap; }
      const room = w - x0 - x, tw = c.measureText('WATERCRAFT RACING').width;
      c.save(); c.translate(x, h / 2 + 4); c.scale(room / tw, 1); c.textAlign = 'left'; c.strokeStyle = '#fff'; c.lineWidth = 2.2; c.lineJoin = 'round'; c.strokeText('WATERCRAFT RACING', 0, 0); c.fillText('WATERCRAFT RACING', 0, 0); c.restore(); // (spaced out to fill the cloth, as RACING is on the buoys)
    };
    const banTex = canvasTex(1024, 152, banDraw), banAgain = () => { banDraw(banTex.image.getContext('2d'), 1024, 152); banTex.needsUpdate = true; };
    try { if (document.fonts && document.fonts.load) Promise.all([document.fonts.load('italic 400 100px "Michroma"', 'WATERCRAFT RACING'), document.fonts.load('italic 400 100px "Sofachrome"', 'WATERCRAFT RACING')]).then(banAgain, () => {}); } catch (e) {}
    { const im = $('logoWord'); if (im && im.addEventListener) im.addEventListener('load', banAgain); }
    const ban = new THREE.Mesh(new THREE.PlaneGeometry(34, 5), new THREE.MeshBasicMaterial({ map: banTex }));""")
rep("const BALL = new THREE.SphereGeometry(0.3048, 24, 16); // 24 inch ball buoys",
"""const BALL = (() => { // 6 ft inflatable turn buoy: an upright cylinder with rolled edges, panel seams and creases where the skin folds
    const R = GAME.BUOY_R, H = 1.8288, e = 0.24, pts = [new THREE.Vector2(0.001, 0)];
    for (let i = 0; i <= 8; i++) { const a = -Math.PI / 2 + (i / 8) * (Math.PI / 2); pts.push(new THREE.Vector2(R - e + Math.cos(a) * e, e + Math.sin(a) * e)); }
    for (let i = 1; i < 14; i++) pts.push(new THREE.Vector2(R, e + ((H - 2 * e) * i) / 14));
    for (let i = 0; i <= 8; i++) { const a = (i / 8) * (Math.PI / 2); pts.push(new THREE.Vector2(R - e + Math.cos(a) * e, H - e + Math.sin(a) * e)); }
    pts.push(new THREE.Vector2(0.001, H + 0.03));
    const g = new THREE.LatheGeometry(pts, 64), p = g.attributes.position, G = (x, c, w) => Math.exp(-((x - c) / w) * ((x - c) / w));
    for (let i = 0; i < p.count; i++) {
      const x = p.getX(i), y = p.getY(i), z = p.getZ(i), th = Math.atan2(z, x), rr = Math.hypot(x, z);
      if (rr < 0.05) continue;
      const seam = ((th / (Math.PI / 4)) % 1 + 1) % 1, ds = Math.min(seam, 1 - seam) * (Math.PI / 4);
      let f = 1 - 0.045 * G(ds, 0, 0.05) - 0.035 * G(y, 0.62, 0.04) - 0.035 * G(y, 1.22, 0.04); // eight vertical seams, two hoop seams
      f += 0.012 * Math.sin(th * 19 + y * 13) * Math.sin(y * 9 + th * 3) + 0.03 * G(y, 0.92, 0.24) * Math.cos(th * 8) * 0.3; // slack skin between them
      f -= 0.05 * G(y, 0.34, 0.07) * Math.max(0, Math.sin(th * 3 + 1)); // a fold low down, where it has been leaned on
      p.setXYZ(i, x * f, y, z * f);
    }
    g.computeVertexNormals(); return g;
  })();""")
rep("m.position.copy(to3(b.x, b.y, 0.15)); m.userData.ph","m.position.copy(to3(b.x, b.y, -0.14)); m.rotation.order = 'ZXY'; m.rotation.y = Math.random() * TAU; m.userData.sp = m.userData.sp0 = (Math.random() < 0.5 ? -1 : 1) * (0.09 + 0.05 * Math.random()); m.userData.ph")
rep("for (const m of buoyMeshes) { m.position.y = (m.geometry === BALL ? 0.15 : 0.2) + 0.035 * Math.sin(now * 1.9 + m.userData.ph); m.rotation.z = 0.06 * Math.sin(now * 1.3 + m.userData.ph); }",
"""for (const m of buoyMeshes) { // the buoys bob, and squash and rock when a hull runs into them
      const u = m.userData, big = m.geometry === BALL;
      u.sv = (u.sv || 0) + (-70 * (u.sq || 0) - 6 * (u.sv || 0)) * dt; u.sq = clamp((u.sq || 0) + u.sv * dt, -0.6, 0.9);
      m.position.y = (big ? -0.14 : 0.4) + 0.035 * Math.sin(now * 1.9 + u.ph);
      m.rotation.z = (big ? 0.035 : 0.06) * Math.sin(now * 1.3 + u.ph) + (u.tz || 0) * u.sq; m.rotation.x = (u.tx || 0) * u.sq;
      if (big) { m.scale.set(1 + 0.14 * u.sq, 1 - 0.2 * u.sq, 1 + 0.14 * u.sq); u.sp += (u.sp0 - u.sp) * (1 - Math.exp(-dt / 4)); m.rotation.y += u.sp * dt; } // each turns slowly in place; a hull brushing past spins it up, and it winds back down
    }""")
rep("racers.push({ id, g, inner, body, noz,","racers.push({ id, g, inner, body, noz, root: rider.scene, seatN: seat,")
rep("""if (k.cel > 2.9) applyCelebration(r, k.cel - 2.9, now); else r.mxR.setTime(t);
      riderMass(r, k, Math.min(vf, 1), now, dt, !(k.cel > 2.9));""",
"""if (k.fall) applyFall(r, k, now);
      else { if (r.fell) endFall(r); if (k.cel > 2.9) applyCelebration(r, k.cel - 2.9, now); else r.mxR.setTime(t); }
      riderMass(r, k, Math.min(vf, 1), now, dt, !(k.cel > 2.9) && !k.fall);""")
rep("(1 - 0.5 * Math.min(vf, 1))) + chop * 0.5;","(1 - 0.5 * Math.min(vf, 1))) + chop * 0.5 + 0.08 * (k.bite || 0);")

rep("""b.bv += (-acc * BOUNCE - 80 * b.bo - 10 * b.bv) * dt; // free both ways: up off the seat and down into it
    b.bo += b.bv * dt;
    if (Math.abs(b.bo) > 0.16) { b.bo = 0.16 * Math.sign(b.bo); b.bv = 0; }""",
"""// up, he floats free off the seat on a soft spring. Down, the cushion is stiff: he sinks less far into it, it sheds
    // little energy while it is throwing him back, and bottoms out with a kick
    const dn = b.bo < 0;
    b.bv += (-acc * BOUNCE - (dn ? 230 : 80) * b.bo - (dn ? (b.bv > 0 ? 5 : 9) : 16) * b.bv) * dt; // 16 up: holds his rise off the seat where it was, now that the cushion throws him harder
    b.bo += b.bv * dt;
    if (b.bo > 0.16) { b.bo = 0.16; b.bv = 0; }
    else if (b.bo < -0.075) { b.bo = -0.075; b.bv = Math.abs(b.bv) * 0.6; }""")

rep("const redM = new THREE.MeshStandardMaterial({ color: 0xcc0408, roughness: 0.55, envMapIntensity: 0.25 }), greenM = new THREE.MeshStandardMaterial({ color: 0x008a2a, roughness: 0.55, envMapIntensity: 0.25 });",
"""// buoy skin: MACSBOOST over RACING, lettered twice round, each copy wrapping 170 degrees. The texture runs once round the
  // buoy (left to right as you face it) and bottom to top along the profile; the straight side is rows 288..736 of 1024.
  // Lettering face: Sofachrome if the viewer has it installed (its free licence does not allow shipping the font file
  // with a web page), otherwise Michroma, a similar wide squared face, slanted the same way.
  const BUOY_FONT = '"Sofachrome", "Sofachrome Rg", "Michroma", "Arial Black", "Helvetica Neue", Arial, sans-serif', buoyTexs = [];
  const allWhite = (im) => { // the fish artwork keeps its red for the loading screen; the buoys carry it in white
    if (im._w) return im._w;
    const k = document.createElement('canvas'); k.width = im.naturalWidth || 1; k.height = im.naturalHeight || 1; const x = k.getContext('2d');
    x.drawImage(im, 0, 0); x.globalCompositeOperation = 'source-in'; x.fillStyle = '#fff'; x.fillRect(0, 0, k.width, k.height);
    try { im._w = k; } catch (e) {} return k;
  };
  const buoyTex = (base) => {
    const draw = (c, w, h) => {
      c.fillStyle = base; c.fillRect(0, 0, w, h);
      // MacsBoost's own mark: the fish over the MACSBOOST wordmark, cut from the logo artwork and kept in proportion,
      // with a dark edge so its red reads on a red buoy. RACING sits under it, spaced out to the same width.
      const fish = $('logoFish'), word = $('logoWord'), ok = (i) => i && i.complete && i.naturalWidth > 0;
      const LW = 700, sc = LW / 1184, halo = (fn) => { c.save(); c.shadowColor = 'rgba(0,0,0,.9)'; c.shadowBlur = 9; fn(); fn(); c.shadowBlur = 3; fn(); c.restore(); };
      for (const cx of [w * 0.25, w * 0.75]) {
        if (ok(fish) && ok(word)) halo(() => { c.drawImage(allWhite(fish), cx - LW / 2, 304, LW, 336 * sc); c.drawImage(word, cx - LW / 2, 304 + 384 * sc, LW, 152 * sc); }); // all white, with a dark edge
        c.font = 'italic 400 78px ' + BUOY_FONT; c.textAlign = 'center'; c.textBaseline = 'middle';
        const tw = c.measureText('RACING').width;
        c.save(); c.translate(cx, 680); c.scale((LW * 0.98) / tw, 1); halo(() => { c.fillStyle = '#ffffff'; c.fillText('RACING', 0, 0); }); c.restore();
      }
      const g = c.createLinearGradient(0, 700, 0, 1024); g.addColorStop(0, 'rgba(0,0,0,0)'); g.addColorStop(1, 'rgba(0,0,0,.35)'); c.fillStyle = g; c.fillRect(0, 700, w, 324); // darker toward the waterline
    };
    const t = canvasTex(2048, 1024, draw); buoyTexs.push(() => { draw(t.image.getContext('2d'), 2048, 1024); t.needsUpdate = true; }); return t;
  };
  try { if (document.fonts && document.fonts.load) Promise.all([document.fonts.load('italic 400 100px "Michroma"', 'MACSBOOSTRING'), document.fonts.load('italic 400 100px "Sofachrome"', 'MACSBOOSTRING')]).then(() => buoyTexs.forEach((f) => f()), () => {}); } catch (e) {} // letter the buoys again once the face has arrived
  for (const id of ['logoFish', 'logoWord']) { const im = $(id); if (im && im.addEventListener) im.addEventListener('load', () => buoyTexs.forEach((f) => f())); } // and once the logo artwork has decoded
  const redM = new THREE.MeshStandardMaterial({ map: buoyTex('#cc0408'), roughness: 0.5, envMapIntensity: 0.25 }), greenM = new THREE.MeshStandardMaterial({ map: buoyTex('#008a2a'), roughness: 0.5, envMapIntensity: 0.25 });""")

rep("      seat.add(rider.scene); // rider root on the seat mount, identity transform",
"""      seat.add(rider.scene); // rider root on the seat mount, identity transform
      backPatch(rider.scene);
      { // the black grab handle across the back of the seat: what he hauls himself aboard by
        const hm = new THREE.MeshStandardMaterial({ color: 0x0c0c0d, roughness: 0.6 }), bar = new THREE.Mesh(new THREE.CylinderGeometry(0.019, 0.019, 0.3, 10), hm);
        bar.rotation.z = Math.PI / 2; bar.position.set(0, 0.685, -1.06); ski.scene.add(bar);
        for (const sx of [-0.14, 0.14]) { const leg = new THREE.Mesh(new THREE.CylinderGeometry(0.017, 0.017, 0.11, 8), hm); leg.rotation.x = Math.PI / 2; leg.position.set(sx, 0.685, -1.01); ski.scene.add(leg); }
      }""")

rep("SphereGeometry(0.42, 28, 18), checkM); m.position.copy(F.c).addScaledVector(F.l, sg * 7); m.position.y = 0.2;","SphereGeometry(0.84, 32, 20), checkM); m.position.copy(F.c).addScaledVector(F.l, sg * GAME.FIN_HALF); m.position.y = 0.4;")
rep("A: G.c.clone().addScaledVector(G.l, 8.5), B: G.c.clone().addScaledVector(G.l, -8.5)","A: G.c.clone().addScaledVector(G.l, GAME.GATE_HALF), B: G.c.clone().addScaledVector(G.l, -GAME.GATE_HALF)")

rep("const lead = leader(), eta = (R.dist - lead.s) / Math.max(lead.v, 8);","const lead = leader(), eta = R.left(lead) / Math.max(lead.v, 8);")
rep("(race.dist - leader().s) / Math.max(leader().v, 8) < 6","race.left(leader()) / Math.max(leader().v, 8) < 6")

# ---- 3D wake: the flat foam ribbon becomes a raised surface (two ridges), lit like the water, with the foam laid over it
i0=r.index("  function makeTrail(r) {"); i1=r.index("  /* ---------- course objects (rebuilt for each race) ---------- */")
r=r[:i0]+"""  /* the wake as a surface: WAKE_C points across each track sample, raised to GAME.wakeH, the same heights the following
     skis ride over. Two meshes share it: a body shaded like the water (sky reflection from the scene's environment), seen
     only where the surface stands up out of the lake, and the foam over the top. */
  const WAKE_X = [-1, -0.93, -0.86, -0.8, -0.74, -0.66, -0.45, 0, 0.45, 0.66, 0.74, 0.8, 0.86, 0.93, 1], WAKE_C = WAKE_X.length;
  // GAME.wakeH is (how strong the wake still is at this age) x (its shape across), so the shape is worked out once here
  // and each track sample costs one call, not one for every point across it
  const WAKE_HP = WAKE_X.map((xn) => Math.max(GAME.wakeH(xn, 3.5, 1), 0)), WAKE_H1 = GAME.wakeH(0.8, 3.5, 1), WAKE_SEEN = 6.3;
  const wakeMat = new THREE.MeshStandardMaterial({ color: 0x0a3f4a, roughness: 0.16, metalness: 0, envMapIntensity: 1.15, transparent: true, depthWrite: false, vertexColors: true,
    polygonOffset: true, polygonOffsetFactor: -2, polygonOffsetUnits: -6 });
  function makeTrail(r) {
    const geo = new THREE.BufferGeometry();
    r.tp = new Float32Array(TR_N * WAKE_C * 3); r.tu = new Float32Array(TR_N * WAKE_C * 3); r.tc = new Float32Array(TR_N * WAKE_C * 4).fill(1); r.tn = new Float32Array(TR_N * WAKE_C * 3);
    geo.setAttribute('position', new THREE.BufferAttribute(r.tp, 3)); geo.setAttribute('u', new THREE.BufferAttribute(r.tu, 3)); geo.setAttribute('color', new THREE.BufferAttribute(r.tc, 4)); geo.setAttribute('normal', new THREE.BufferAttribute(r.tn, 3));
    for (const a of Object.values(geo.attributes)) a.setUsage(THREE.DynamicDrawUsage);
    const idx = [];
    for (let i = 0; i < TR_N - 1; i++) for (let j = 0; j < WAKE_C - 1; j++) { const a = i * WAKE_C + j, b2 = a + 1, c = a + WAKE_C, d = c + 1; idx.push(a, b2, c, b2, d, c); }
    geo.setIndex(idx);
    r.tb = new THREE.Mesh(geo, wakeWater); r.tb.frustumCulled = false; r.tb.renderOrder = -1.5; scene.add(r.tb);
    r.tm = new THREE.Mesh(geo, foamMat); r.tm.frustumCulled = false; r.tm.renderOrder = -1; scene.add(r.tm);
  }
  function updateTrail(r, now, vf, k) {
    const sx = r.pos.x - r.fwd.x * 1.25, sz = r.pos.z - r.fwd.z * 1.25, T = r.trail, tp = r.tp, tu = r.tu, tc = r.tc, tn = r.tn;
    const head = r.thead || (r.thead = {});
    head.x = sx; head.z = sz; head.lx = r.left.x; head.lz = r.left.z; head.t = now; head.k = clamp(vf * 1.6, 0, 1); head.s = clamp(vf * 1.22, 0, 1.1);
    // a hull out of the water makes no wake: the trail it lays down fades out as it lifts off and back in as it lands
    const inW = k && (k.fall || !(k.air > 0.06)) ? 1 : 0; r.twet = r.twet === undefined ? inW : r.twet + (inW - r.twet) * Math.min(1, (inW > r.twet ? 14 : 22) / 60);
    head.wt = r.twet; head.s *= head.wt; head.k *= head.wt;
    if (!T.length || Math.hypot(T[0].x - sx, T[0].z - sz) > 1) { T.unshift(Object.assign({}, head)); if (T.length > TR_N - 1) T.pop(); }
    while (T.length && now - T[T.length - 1].t > TR_LIFE) T.pop(); // (nothing older than this can be seen)
    const n = Math.min(T.length + 1, TR_N);
    for (let i = 0; i < n; i++) {
      const p = i ? T[i - 1] : head, sec = now - p.t, W = GAME.wakeHalf(sec), e = GAME.wakeH(0.8, sec, p.s) / WAKE_H1;
      const vis = sm(1 - sec / WAKE_SEEN) * sm((n - 1 - i) / 21) * (p.wt === undefined ? 1 : p.wt); // seen for about six seconds, easing out, and never ending on a hard edge
      const uy = 1 - vis, uz = p.k * 0.6, px = p.lx * W, pz = p.lz * W;
      for (let j = 0, o = i * WAKE_C * 3, q = i * WAKE_C * 4; j < WAKE_C; j++, o += 3, q += 4) {
        const xn = WAKE_X[j], h = e * WAKE_HP[j];
        tp[o] = p.x + px * xn; tp[o + 1] = 0.03 + h; tp[o + 2] = p.z + pz * xn;
        tu[o] = xn; tu[o + 1] = uy; tu[o + 2] = uz;
        tc[q + 3] = Math.min(h / 0.05, 1) * 0.5 * vis; // the body shows only where it stands above the lake, and thins out with the foam
      }
    }
    // which way the surface faces at each point, from its neighbours along and across the wake (live rows only)
    for (let i = 0; i < n; i++) {
      const ia = (i ? i - 1 : 0) * WAKE_C, ib = (i < n - 1 ? i + 1 : i) * WAKE_C;
      for (let j = 0; j < WAKE_C; j++) {
        const a = (ia + j) * 3, b = (ib + j) * 3, c = (i * WAKE_C + (j ? j - 1 : 0)) * 3, d = (i * WAKE_C + (j < WAKE_C - 1 ? j + 1 : j)) * 3, o = (i * WAKE_C + j) * 3;
        const ax = tp[b] - tp[a], ay = tp[b + 1] - tp[a + 1], az = tp[b + 2] - tp[a + 2], bx = tp[d] - tp[c], by = tp[d + 1] - tp[c + 1], bz = tp[d + 2] - tp[c + 2];
        let nx = ay * bz - az * by, ny = az * bx - ax * bz, nz = ax * by - ay * bx;
        if (ny < 0) { nx = -nx; ny = -ny; nz = -nz; }
        const l = Math.hypot(nx, ny, nz);
        if (l > 1e-9) { tn[o] = nx / l; tn[o + 1] = ny / l; tn[o + 2] = nz / l; } else { tn[o] = 0; tn[o + 1] = 1; tn[o + 2] = 0; }
      }
    }
    const g = r.tm.geometry, A = g.attributes;
    g.setDrawRange(0, Math.max(0, (n - 1) * (WAKE_C - 1) * 6));
    for (const a of [A.position, A.u, A.color, A.normal]) { a.updateRange.offset = 0; a.updateRange.count = n * WAKE_C * a.itemSize; a.needsUpdate = true; } // send only the rows in use
  }

"""+r[i1:]
rep("const y = -0.25 + 0.12 * plane + chop + idle * 0.03 * Math.sin(now * 1.7 + r.ph);","const y = -0.25 + 0.12 * plane + chop + idle * 0.03 * Math.sin(now * 1.7 + r.ph) + (k.hz || 0) * 0.9; // (rides up over other skis' wakes)")
rep("const acc = -vf * (0.035 * 121 * Math.sin(now * 11 + r.ph) + 0.025 * 299 * Math.sin(now * 17.3 + r.ph * 2)); // hull's vertical acceleration over the chop",
    "const hv = k.hv || 0, wakeAcc = idt ? clamp((hv - (b.hv0 || 0)) * idt, -45, 45) : 0; b.hv0 = hv; // a wake ridge kicks the hull up under him\n    const acc = -vf * (0.035 * 121 * Math.sin(now * 11 + r.ph) + 0.025 * 299 * Math.sin(now * 17.3 + r.ph * 2)) + wakeAcc; // hull's vertical acceleration over the chop")

rep("if (!window.THREE) { fail('3D library did not load (needs network access to cdn.jsdelivr.net)'); return; }","if (!window.THREE) { fail('3D library did not load (needs network access to cdn.jsdelivr.net)'); if (window.__ld) window.__ld(0, 'The 3D library did not load. Check your connection and reload the page.'); return; }\n  if (window.__ld) window.__ld(0.72);")

# ---- rider brushing a buoy: torso and head are pushed over, away from it, while he hangs on
rep("b.phv += ((-aLat / TORSO_H) * TORSO_M - TORSO_K * b.ph - TORSO_C * b.phv) * dt; b.ph += b.phv * dt;",
    "const brush = (k.brush || 0) * (k.brushSide || 0); // +: a buoy is leaning on his left side\n    b.phv += ((-aLat / TORSO_H) * TORSO_M - TORSO_K * (b.ph + 0.42 * brush) - TORSO_C * b.phv) * dt; b.ph += b.phv * dt; // it bends his torso over, away from it")
rep("J.Head.quaternion.multiply(_dq.setFromEuler(_e.set(-0.55 * b.th - (0.08 + LOOK_PITCH) * tw, lk.head, 0.55 * b.ph, 'XYZ')));",
    "J.Head.quaternion.multiply(_dq.setFromEuler(_e.set(-0.55 * b.th - (0.08 + LOOK_PITCH) * tw + 0.12 * Math.abs(brush), lk.head, 0.55 * b.ph + 0.5 * brush, 'XYZ'))); // and his head is pushed over with it, ducked a little")
rep("      u.sv = (u.sv || 0) + (-70 * (u.sq || 0) - 6 * (u.sv || 0)) * dt; u.sq = clamp((u.sq || 0) + u.sv * dt, -0.6, 0.9);",
    """      u.sv = (u.sv || 0) + (-70 * (u.sq || 0) - 6 * (u.sv || 0)) * dt; u.sq = clamp((u.sq || 0) + u.sv * dt, -0.6, 0.9);
      // shoved off its mooring by a hull or a rider, it swings back on a spring
      if (u.bx === undefined) { u.bx = m.position.x; u.bz = m.position.z; u.ox = u.oz = u.ovx = u.ovz = 0; }
      u.ovx += (-26 * u.ox - 3.2 * u.ovx) * dt; u.ovz += (-26 * u.oz - 3.2 * u.ovz) * dt; u.ox += u.ovx * dt; u.oz += u.ovz * dt;
      m.position.x = u.bx + u.ox; m.position.z = u.bz + u.oz;""")
rep("      if (big) { m.scale.set(1 + 0.14 * u.sq, 1 - 0.2 * u.sq, 1 + 0.14 * u.sq); u.sp +=","      m.scale.set(1 + 0.14 * u.sq, 1 - 0.2 * u.sq, 1 + 0.14 * u.sq);\n      if (big) { u.sp +=")

# ---- model textures: some viewers (the Claude apps among them) refuse the temporary blob: addresses the glTF loader
# makes for images packed inside a .glb, and its bitmap loader fetches them, which a strict page policy also blocks.
# So each packed image is rewritten as a data: address before parsing, and the loader is made to use plain <img> loading.
rep("const loadGLB = (id) => new Promise((res, rej) => new THREE.GLTFLoader().parse(b64buf(id), '', res, (e) => rej(new Error('model ' + id + ': ' + (e && e.message ? e.message : e)))));",
"""function inlineImages(buf) { // a .glb with its packed images turned into data: URIs (the geometry is untouched)
    try {
      const dv = new DataView(buf); if (dv.getUint32(0, true) !== 0x46546c67) return buf; // 'glTF'
      const jl = dv.getUint32(12, true), json = JSON.parse(new TextDecoder().decode(new Uint8Array(buf, 20, jl)));
      if (!json.images || !json.images.some((im) => im.bufferView !== undefined)) return buf;
      const bs = 20 + jl; if (bs + 8 > buf.byteLength) return buf;
      const bl = dv.getUint32(bs, true), bin = new Uint8Array(buf, bs + 8, bl);
      for (const im of json.images) {
        if (im.bufferView === undefined) continue;
        const bv = json.bufferViews[im.bufferView], o = bv.byteOffset || 0, bytes = bin.subarray(o, o + bv.byteLength);
        let s = ''; for (let i = 0; i < bytes.length; i += 0x8000) s += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
        im.uri = 'data:' + (im.mimeType || 'image/png') + ';base64,' + btoa(s); delete im.bufferView;
      }
      const enc = new TextEncoder().encode(JSON.stringify(json)), pad = (4 - (enc.length % 4)) % 4, jl2 = enc.length + pad;
      const out = new Uint8Array(28 + jl2 + bl), ov = new DataView(out.buffer);
      ov.setUint32(0, 0x46546c67, true); ov.setUint32(4, 2, true); ov.setUint32(8, out.length, true);
      ov.setUint32(12, jl2, true); ov.setUint32(16, 0x4e4f534a, true); out.set(enc, 20); out.fill(0x20, 20 + enc.length, 20 + jl2); // JSON chunk, space-padded
      ov.setUint32(20 + jl2, bl, true); ov.setUint32(24 + jl2, 0x004e4942, true); out.set(bin, 28 + jl2); // BIN chunk, as it was
      return out.buffer;
    } catch (e) { return buf; }
  }
  const loadGLB = (id) => new Promise((res, rej) => {
    const fail2 = (e) => rej(new Error('model ' + id + ': ' + (e && e.message ? e.message : e)));
    const cib = window.createImageBitmap; // without it the loader falls back to <img>, which may load data: images anywhere
    try { try { window.createImageBitmap = undefined; } catch (e) {} new THREE.GLTFLoader().parse(inlineImages(b64buf(id)), '', res, fail2); }
    catch (e) { fail2(e); }
    finally { try { window.createImageBitmap = cib; } catch (e) {} }
  });""")
# ---- surf fork: the sea is surf/surf.js. The flat water plane becomes a mesh the waves move, the sand becomes the seabed
# they break on, and everything that sat at y = 0 (hulls, buoys, spray, wakes, cameras, a rider in the water) rides it.
i0=r.index("  const waterU = { t: { value: 0 }"); i1=r.index("  water.frustumCulled = false; water.renderOrder = -2; scene.add(water);\n")+len("  water.frustumCulled = false; water.renderOrder = -2; scene.add(water);\n")
r=r[:i0]+open('src/sea.js').read()+r[i1:]
# the beach town, sky wheel, pier and people (src/town.js) go in once the shore's own helpers exist
rep("    scene.add(g);\n  })();","    g.children[0].visible = false; shoreG = g; // (the flat sand: the seabed mesh is the beach now)\n    scene.add(g);\n  })();\n" + open('src/town.js').read() + open('src/blimp.js').read())
rep("uniforms: { t: waterU.t },\n    polygonOffset: true, polygonOffsetFactor: -2, polygonOffsetUnits: -8,","uniforms: Object.assign({ t: waterU.t }, SEA.uniforms),\n    polygonOffset: true, polygonOffsetFactor: -2, polygonOffsetUnits: -8,")
rep("vertexShader: `attribute vec3 u;varying vec3 vu;varying vec2 wp;void main(){vu=u;wp=position.xz;gl_Position=projectionMatrix*viewMatrix*vec4(position,1.);}`,",
    "vertexShader: SURF.GLSL + `attribute vec3 u;varying vec3 vu;varying vec2 wp;void main(){vu=u;wp=position.xz;vec4 sS;vec2 sR;vec3 pw=position;pw.y+=surfEta(pw.xz,sS,sR);gl_Position=projectionMatrix*viewMatrix*vec4(pw,1.);}`, // (the foam lies on the waves)")
rep("  function makeTrail(r) {\n    const geo = new THREE.BufferGeometry();\n    r.tp = new Float32Array(TR_N * WAKE_C * 3);",
    "  /* the body of the wake: the lake's own water lifted into the humps. The same ripples in the same place (so they run on\n     from the lake without a seam), the same sky in it and the same sun glint, tilted by the slope of the hump and of the\n     swell under it, drawn at up to half strength where the hump stands up. The white trail is drawn over it. */\n  const wakeWater = new THREE.ShaderMaterial({ uniforms: waterU, transparent: true, depthWrite: false, extensions: { derivatives: true },\n    polygonOffset: true, polygonOffsetFactor: -2, polygonOffsetUnits: -6,\n    vertexShader: SURF.GLSL + `attribute vec4 color;varying vec3 w,Nm;varying float A;varying vec4 wv;varying vec2 wr;\n void main(){vec3 p=position;vec4 s,s2;vec2 r,r2;float e=surfEta(p.xz,s,r),ex=surfEta(p.xz+vec2(.6,0.),s2,r2),ez=surfEta(p.xz+vec2(0.,.4),s2,r2);p.y+=e;wv=s;wr=r;\n vec3 n=normalize(normal);Nm=normalize(vec3(n.x/max(n.y,.2)-(ex-e)/.6,1.,n.z/max(n.y,.2)-(ez-e)/.4));w=p;A=color.a;gl_Position=projectionMatrix*viewMatrix*vec4(p,1.);}`,\n    fragmentShader: `varying vec3 w,Nm;varying float A;varying vec4 wv;varying vec2 wr;uniform float t,tw,nt;uniform vec3 sun,cam;\n float h(vec2 p){vec3 p3=fract(vec3(p.xyx)*.1031);p3+=dot(p3,p3.yzx+33.33);return fract((p3.x+p3.y)*p3.z);}\n float n(vec2 p){vec2 i=floor(p),f=fract(p);f=f*f*(3.-2.*f);return mix(mix(h(i),h(i+vec2(1,0)),f.x),mix(h(i+vec2(0,1)),h(i+vec2(1,1)),f.x),f.y);}\n vec4 ow;vec2 ow2;\n float H(vec2 p){return n(p*.11+t*.09)*ow.x+n(p*.27-t*.13)*.55*ow.y+n(p*.73+t*.25)*.28*ow.z+n(p*1.9-t*.42)*.13*ow.w+n(p*4.7+t*.8)*.06*ow2.x+n(p*11.3-t*1.3)*.026*ow2.y;}\n void main(){if(A<.004)discard;vec3 v=cam-w;float dist=length(v);v/=dist;vec2 q=w.xz;vec2 fw=fwidth(q);float fp=max(fw.x,fw.y);\n ow=vec4(1.)-smoothstep(vec4(.3),vec4(.75),fp*vec4(.11,.27,.73,1.9));ow2=vec2(1.)-smoothstep(vec2(.3),vec2(.75),fp*vec2(4.7,11.3));\n float e=max(mix(mix(.045,.28,smoothstep(2.,40.,dist)),5.,smoothstep(40.,1500.,dist)),fp*1.5);\n float d0=H(q),dx=H(q+vec2(e,0))-d0,dz=H(q+vec2(0,e))-d0;float amp=mix(.9,.1,smoothstep(60.,1100.,dist));\n vec3 N=normalize(vec3(Nm.x/Nm.y-dx/e*amp,1.,Nm.z/Nm.y-dz/e*amp));\n float F=.03+.97*pow(1.-max(dot(v,N),0.),5.);vec3 R=reflect(-v,N);R.y=abs(R.y);\n vec2 sh=normalize(sun.xz+1e-5),rh=R.xz/max(length(R.xz),1e-4);float az=dot(rh,sh)*.5+.5;float lum=(1.-.6*tw)*(1.-.8*nt);\n vec3 sk=mix(mix(vec3(.62,.70,.76),vec3(.20,.40,.60),pow(R.y,.55)),pow(mix(mix(vec3(.36,.35,.50),vec3(1.,.52,.24),pow(az,4.)),vec3(.12,.16,.34),pow(R.y,.5)),vec3(2.2))*1.15,tw);sk=mix(sk,vec3(.004,.008,.022)+vec3(.05,.032,.03)*pow(1.-R.y,7.),nt);\n vec3 body=mix(vec3(.02,.19,.21),vec3(.012,.085,.125),clamp(d0*.75,0.,1.))*lum*(.78+.4*max(dot(Nm,sun),0.));\n vec3 c=mix(body,sk,F);c+=mix(vec3(1.,.93,.8),vec3(1.,.5,.2),tw)*pow(max(dot(R,sun),0.),mix(320.,90.,tw))*mix(7.,4.,tw)*mix(1.,.12,smoothstep(150.,1400.,dist))*(1.-nt)+nt*vec3(.55,.62,.8)*pow(max(dot(R,sun),0.),260.)*2.5;\n float f=1.-exp(-pow(dist/5200.,2.));c=mix(c,mix(pow(mix(vec3(.79,.84,.88),vec3(.34,.29,.40),tw),vec3(2.2)),vec3(.004,.006,.014),nt),f);\n float ph=atan(wv.y,wv.x+1e-6),b=wv.z,I=b*smoothstep(mix(-.5,-2.6,b),-.2,ph)*exp(-max(ph,0.)*1.7);I=max(I,.2*smoothstep(1.,2.5,wr.x)*smoothstep(.05,.4,wr.y));\n float wh=smoothstep(.04,.45,I); // in white water the hump is foam like everything round it: the clear water fades out and the white shows through\n gl_FragColor=vec4(mix(c,vec3(.9,.93,.95)*lum,wh*.6),A*(1.-.85*wh));\n #include <tonemapping_fragment>\n #include <encodings_fragment>\n }`,\n  });\n  function makeTrail(r) {\n    const geo = new THREE.BufferGeometry();\n    r.tp = new Float32Array(TR_N * WAKE_C * 3);")
rep("      r.g.position.set(k.x, y + 1.31 * Math.sin(Math.max(0, -r.pitch)), -k.y);","      r.sea = (k.z || 0) - (k.air > 0 ? 0 : k.dip || 0); // (riding height: the water, less how far a landing has driven the hull under)\n      r.g.position.set(k.x, r.sea + y + 1.31 * Math.sin(Math.max(0, -r.pitch)), -k.y);")
rep("      r.inner.rotation.set(r.pitch, 0, -r.lean, 'YXZ');","      r.inner.rotation.set(r.pitch - (k.pt || 0), 0, -r.lean + (k.rl || 0), 'YXZ'); // (and lies on the face of the wave under it)")
# spray off the hull comes from where the hull meets the water at the front, and there is none with the hull in the air
rep("      let nB = (k.v > 5 ? 200 * vf + Math.abs(r.lean) * 600 : 0) * dt; nB = Math.floor(nB) + (Math.random() < nB % 1 ? 1 : 0);",
    """      /* the sheets of spray off the hull start where the hull meets the water at the front. Flat out on the plane only
         the back third or so of the hull is in the water, so they come from about under the rider's feet; slower, or with
         the bow down, or buried in a wave, the hull is wet further forward and so are they. A hull in the air throws none. */
      const wetLen = clamp((k.wet === undefined ? 0.4 : k.wet) + 0.5 * (k.bury || 0), 0.25, 1), meet = -1.3 + 2.8 * wetLen, beam = 0.45 - 0.3 * clamp((meet - 0.4) / 1.1, 0, 1);
      let nB = (k.v > 5 && !(k.air > 0.06) ? 200 * vf + Math.abs(r.lean) * 600 : 0) * dt; nB = Math.floor(nB) + (Math.random() < nB % 1 ? 1 : 0);""")
rep("        const sd = Math.random() < 0.5 + r.lean * 0.9 ? -1 : 1, fz = 0.1 + Math.random() * 0.8 - Math.random() * k.v * dt, o = 1.2 + Math.random() * 2.4;\n        emit(r.pos.x + r.fwd.x * fz + r.left.x * sd * 0.42, 0.1, r.pos.z + r.fwd.z * fz + r.left.z * sd * 0.42,",
    "        const sd = Math.random() < 0.5 + r.lean * 0.9 ? -1 : 1, fz = meet - Math.random() * 0.45 - Math.random() * k.v * dt, o = 1.2 + Math.random() * 2.4;\n        emit(r.pos.x + r.fwd.x * fz + r.left.x * sd * beam, 0.1, r.pos.z + r.fwd.z * fz + r.left.z * sd * beam,")
# and a second, lighter spray further up, off the bow, at speed: half as much as the one behind it
rep("          r.vel.x * 0.55 + r.left.x * sd * o, 0.9 + Math.random() * 2.4 * vf, r.vel.z * 0.55 + r.left.z * sd * o, 0.3 + Math.random() * 0.4, 0.04 + Math.random() * 0.07);\n      }\n",
    """          r.vel.x * 0.55 + r.left.x * sd * o, 0.9 + Math.random() * 2.4 * vf, r.vel.z * 0.55 + r.left.z * sd * o, 0.3 + Math.random() * 0.4, 0.04 + Math.random() * 0.07);
      }
      // the bow's own spray at speed: thrown up and out from the forefoot, ahead of the main sheets, half as much of it
      const bowAt = Math.min(meet + 1.15, 1.3), bowBeam = 0.42 - 0.3 * clamp((bowAt - 0.4) / 1.1, 0, 1);
      let nF = 0.5 * (k.v > 5 && !(k.air > 0.06) ? (200 * vf + Math.abs(r.lean) * 600) * clamp((vf - 0.3) / 0.3, 0, 1) : 0) * dt; nF = Math.floor(nF) + (Math.random() < nF % 1 ? 1 : 0);
      for (let e = 0; e < nF; e++) {
        const sd = Math.random() < 0.5 + r.lean * 0.9 ? -1 : 1, fz = bowAt - Math.random() * 0.35 - Math.random() * k.v * dt, o = 1.5 + Math.random() * 2.2;
        emit(r.pos.x + r.fwd.x * fz + r.left.x * sd * bowBeam, 0.12, r.pos.z + r.fwd.z * fz + r.left.z * sd * bowBeam,
          r.vel.x * 0.6 + r.left.x * sd * o, 1.1 + Math.random() * 2.2 * vf, r.vel.z * 0.6 + r.left.z * sd * o, 0.28 + Math.random() * 0.35, 0.035 + Math.random() * 0.06);
      }
""")
# the white of the wake: whiter and more solid close behind the ski
rep(" float al=(edge*.5+core)*smoothstep(.3,.72,f+.42*(1.-a))*pow(1.-a,1.4)*vu.z;\n gl_FragColor=vec4(.90,.95,.96,al*.9);}`,",
    " float young=pow(1.-a,3.); // (1 right behind the ski, gone by about a third of the wake's life)\n float al=(edge*(.5+.25*young)+core*(1.+.5*young))*smoothstep(.3-.14*young,.72-.2*young,f+.42*(1.-a))*pow(1.-a,1.4)*vu.z;\n gl_FragColor=vec4(mix(vec3(.90,.95,.96),vec3(.985,.995,1.),young),min(al*(.9+.35*young),1.));}`,")
# ---- up to six riders: three more skis (the white ski in three other colours), and only the race's own set drawn ----
rep("  const IDS = [16, 8, 3];\n", "  const ALL_IDS = [16, 8, 3, 27, 44, 71], BASE_IDS = [16, 8, 3];\n  const IDS = [16, 8, 3]; // the riders in the race being run now (two to six of ALL_IDS, in order)\n")
rep("    3: { ski: 'ski3', rider: 'rider3', chip: ['#0e1222', '#d0d4da'], name: 'Jorge' },\n",
    "    3: { ski: 'ski3', rider: 'rider3', chip: ['#0e1222', '#d0d4da'], name: 'Jorge' },\n    27: { ski: 'ski16', rider: 'riderTall', chip: ['#f2c21a', '#15181d'], name: 'Rip', tint: 0xffd21f },\n    44: { ski: 'ski16', rider: 'riderTall', chip: ['#1fa55a', '#ffffff'], name: 'Dash', tint: 0x35c46c },\n    71: { ski: 'ski16', rider: 'riderTall', chip: ['#7a3fd0', '#ffffff'], name: 'Zane', tint: 0x9a5cff },\n")
rep("    for (const id of IDS) {\n      const R = RACERS[id];\n      const [ski, rider] = await Promise.all([loadGLB(R.ski), loadGLB(R.rider)]);\n",
    "    for (const id of ALL_IDS) {\n      const R = RACERS[id];\n      const [ski, rider] = await Promise.all([loadGLB(R.ski), loadGLB(R.rider)]);\n      if (R.tint) { const tc = new THREE.Color(R.tint); ski.scene.traverse((o) => { if (o.isMesh && o.material && o.material.color) { o.material = o.material.clone(); o.material.color.multiply(tc); } }); } // the same hull in another colour\n")
rep("      racers.push({ id, g, inner, body, noz,", "      allRacers.push({ id, g, inner, body, noz,")
rep("  const racers = []; // visual state per ski, index-aligned with race.skis\n", "  const racers = []; // visual state per ski, index-aligned with race.skis: the first so-many of allRacers\n  const allRacers = [];\n  /* a race of n riders: its skis are drawn, the others put away */\n  function useRacers(n) {\n    n = clamp(n | 0, 2, allRacers.length || 6); IDS.length = 0; racers.length = 0;\n    allRacers.forEach((r, i) => { const on = i < n; if (on) { IDS.push(r.id); racers.push(r); } r.g.visible = on; if (r.tb) r.tb.visible = on; if (r.tm) r.tm.visible = on; if (!on) r.trail.length = 0; });\n  }\n")
# the wake is laid down only where the hull is in the water
rep('      updateTrail(r, now, vf);\n', '      updateTrail(r, now, vf, k);\n')
# ---- races of two: the renderer came from a three-ski screen saver and looked for a third rider
rep("for (let pos = 0; pos < 2; pos++) {\n      const k = rk[pos], q = rk[pos + 1], r = racers[idxOf(k)], gap = k.s - q.s;","for (let pos = 0; pos < Math.min(2, rk.length - 1); pos++) {\n      const k = rk[pos], q = rk[pos + 1], r = racers[idxOf(k)], gap = k.s - q.s;")
rep("const g12 = rk[0].s - rk[1].s, g23 = rk[1].s - rk[2].s;\n    if (g23 < g12 && g23 < 9 && rnd() < 0.55) who = idxOf(rk[1]); else if (rnd() < 0.12) who = idxOf(rk[2]);","const g12 = rk[0].s - rk[1].s, g23 = rk.length > 2 ? rk[1].s - rk[2].s : 1e9;\n    if (g23 < g12 && g23 < 9 && rnd() < 0.55) who = idxOf(rk[1]); else if (rnd() < 0.12) who = idxOf(rk[rk.length > 2 ? 2 : 1]);")
# ---- the MACSBOOST blimp's camera shots (src/blimp.js): the opening of the countdown, and after the winner's celebration
rep("    const key = S.camera + '|' + S.follow + '|' + (S.camera === 'director' ? '' : race.phase);","    const opening = isOpening(), key = opening ? 'opening' : S.camera + '|' + S.follow + '|' + (S.camera === 'director' ? '' : race.phase);")
rep("camKey = key; shot = S.camera === 'director' ? pickShot() : manualShot();","camKey = key; shot = opening ? { type: 'opening', dur: 1e9 } : S.camera === 'director' ? pickShot() : manualShot();")
rep("if (race.order.length && shot.type !== 'winner' && race.order[0].cel > 1.0) need = true;","if (race.order.length && shot.type !== 'winner' && shot.type !== 'marquee' && race.order[0].cel > 1.0) need = true;\n      if (shot.type === 'winner' && race.order.length && race.order[0].cel > marqueeAfter()) need = true;")
rep("    if (R.phase === 'done' || (R.order.length && R.order[0].cel > 1.0)) return { type: 'winner'","    if (R.order.length && R.order[0].cel > marqueeAfter()) return { type: 'marquee', dur: 1e9, who: idxOf(R.order[0]) };\n    if (R.phase === 'done' || (R.order.length && R.order[0].cel > 1.0)) return { type: 'winner'")
rep("winner: 'WINNER' };","winner: 'WINNER', opening: 'MACSBOOST BLIMP', marquee: 'MACSBOOST BLIMP' };")
rep("      case 'gridBehind': default:","      case 'opening': fov = openingShot(sh, now, el, des, dlook); rate = 1e3; break;\n      case 'marquee': fov = marqueeShot(sh, now, el, des, dlook); rate = 1e3; break;\n      case 'gridBehind': default:")
# ---- Santa hats on the riders in December, or with ?santa=on (src/santa.js)
rep("  async function buildRacers() {", open('src/santa.js').read() + "  async function buildRacers() {")
rep("hipDrop: Math.abs(J.Thigh_L.position.y), seat: null };", "hipDrop: Math.abs(J.Thigh_L.position.y), seat: null }; santaHat(body);")
rep("      riderMass(r, k, Math.min(vf, 1), now, dt, !(k.cel > 2.9) && !k.fall);\n", "      riderMass(r, k, Math.min(vf, 1), now, dt, !(k.cel > 2.9) && !k.fall);\n      santaStep(r, now, dt);\n")
# ---- in the air: the rider stands up off the seat, and does tricks (src/tricks.js)
rep("  function riderMass(r, k, vf, now, dt, riding) {", open('src/tricks.js').read() + "  function riderMass(r, k, vf, now, dt, riding) {")
rep("    J.Hips.position.y = b.hipsRest.y;\n    const lk = lookAngles(r, k), tw = Math.abs(lk.spine) / TWIST;\n    if (Math.abs(b.bo) < 0.002 && Math.abs(b.th) < 0.003 && Math.abs(b.ph) < 0.003 && !lk.head) return;",
    "    J.Hips.position.copy(b.hipsRest); if (b.trk) { J.Hips.quaternion.copy(b.hq0); b.trk = false; }\n    const lk = lookAngles(r, k), tw = Math.abs(lk.spine) / TWIST;\n    const trId = TRICK_SHOW ? Math.abs(TRICK_SHOW) : k.trick, trSd = (TRICK_SHOW || k.tside) < 0 ? -1 : 1, trW = TRICK_SHOW ? 1 : k.trick && k.air > 0 ? k.tu || 0 : 0, stand = (k.stand || 0) * (1 - trW); // how far into a trick; how far up off the seat\n    if (Math.abs(b.bo) < 0.002 && Math.abs(b.th) < 0.003 && Math.abs(b.ph) < 0.003 && !lk.head && stand < 0.004 && !trW) return;")
rep("    J.Hips.position.y = b.hipsRest.y + b.bo;\n    J.Spine.quaternion.multiply(_dq.setFromEuler(_e.set(b.th + LOOK_PITCH * tw,",
    "    J.Hips.position.y = b.hipsRest.y + b.bo + 0.27 * b.k * stand; J.Hips.position.z = b.hipsRest.z + 0.07 * stand; // standing on the pegs, weight forward over the bars\n    const poles = trW > 0 ? trickBody(b, trId, trSd, trW, T, now) : null;\n    J.Spine.quaternion.multiply(_dq.setFromEuler(_e.set(b.th + 0.24 * stand + LOOK_PITCH * tw,")
rep("const sx = i % 2 ? -1 : 1; if (i < 2) _pole.set(sx * 0.75, -0.6, -0.25); else _pole.set(sx * 0.35, 0.75, 0.65);",
    "const sx = i % 2 ? -1 : 1; if (poles && poles[i]) _pole.set(sx * poles[i][0], poles[i][1], poles[i][2]); else if (i < 2) _pole.set(sx * 0.75, -0.6, -0.25); else _pole.set(sx * 0.35, 0.75, 0.65);")
rep("    const hv = k.hv || 0, wakeAcc","    const hv = (k.hv || 0) + 0.6 * (k.air > 0 ? k.vz || 0 : k.zv || 0), wakeAcc")
rep("      m.position.y = (big ? -0.14 : 0.4) + 0.035 * Math.sin(now * 1.9 + u.ph);","      m.position.y = (big ? -0.14 : 0.4) + 0.035 * Math.sin(now * 1.9 + u.ph) + seaY(m.position.x, m.position.z);")
rep("  function emit(x, y, z, vx, vy, vz, life, size) {\n    const i = pNext; pNext = (pNext + 1) % NP;\n    pPos[i * 3] = x; pPos[i * 3 + 1] = y;",
    "  const pB = new Float32Array(NP); // the water level where each drop was thrown up\n  function emit(x, y, z, vx, vy, vz, life, size) {\n    const i = pNext; pNext = (pNext + 1) % NP; y += pB[i] = seaY(x, z);\n    pPos[i * 3] = x; pPos[i * 3 + 1] = y;")
rep("      if (pPos[i * 3 + 1] < 0) pLife[i] = 0;","      if (pPos[i * 3 + 1] < pB[i]) pLife[i] = 0;")
rep("    const te = _jp.y > 0.012 && thr > 0 ? Math.min((by + Math.sqrt(by * by + 19.62 * _jp.y)) / 9.81, 0.7) : 0;","    const jy = _jp.y - seaY(_jp.x, _jp.z), te = jy > 0.012 && thr > 0 ? Math.min((by + Math.sqrt(by * by + 19.62 * jy)) / 9.81, 0.7) : 0;")
rep("    if (des.y < 0.45) des.y = 0.45;","    if (SHORE_CAM) { des.set(SHORE_CAM[0], SHORE_CAM[1], SHORE_CAM[2] + townG.position.z); dlook.set(SHORE_CAM[3], SHORE_CAM[4], SHORE_CAM[5] + townG.position.z); fov = 55; roll = 0; helm = true; sh.cut = true; }\n    if (!helm) { const base = r.sea || 0, fl = seaY(des.x, des.z) + 0.45; des.y += base; dlook.y += base; if (des.y < fl) des.y = fl; } // cameras ride the sea with their subject, and stay out of the water\n    cam.near = helm ? 0.07 : 0; // (the helmet camera has to see the hands in front of it)")
rep("    let rate = 5, fov = 50, roll = 0;\n    switch (sh.type) {","    let rate = 5, fov = 50, roll = 0, helm = false;\n    switch (sh.type) {")
rep("  function evalShot(sh, now, dt) {","  const _hp = new V3(), _hf = new V3(), _hu = new V3(), _hs = new V3(), _hq = new THREE.Quaternion(), YUP = new V3(0, 1, 0);\n  function evalShot(sh, now, dt) {")
rep("    const near = clamp(cam.pos.y * 0.08, 0.25, 6);","    const near = cam.near || clamp(cam.pos.y * 0.08, 0.25, 6);")
rep("case 'onboard': des.copy(P).addScaledVector(f, -1.25).addScaledVector(l, 0.34); des.y = 1.72;","case 'onboard': des.copy(P).addScaledVector(f, -1.3); des.y = 1.9; // centred behind the rider, looking over his helmet\n        ")
# ---- the jet of water from the pump: it spreads and thins with distance from the nozzle, and dies away the longer the
# ski has been in the air (a pump out of the water has nothing to throw)
rep("const jetMat = new THREE.MeshBasicMaterial({ color: 0xeef8fb, transparent: true, opacity: 0.86, depthWrite: false });","const jetMat = new THREE.MeshBasicMaterial({ color: 0xeef8fb, transparent: true, opacity: 1, depthWrite: false, vertexColors: true, side: THREE.DoubleSide }); // (how solid it is at each point along it is in the vertex colours)")
rep("    geo.setAttribute('position', new THREE.BufferAttribute(r.jp, 3));\n    const idx = [];\n    for (let i = 0; i < JET_N - 1; i++) for (let j = 0; j < JET_M; j++) { const a = i * JET_M + j, b = i * JET_M + ((j + 1) % JET_M);",
    "    geo.setAttribute('position', new THREE.BufferAttribute(r.jp, 3));\n    r.jc = new Float32Array(JET_N * JET_M * 4).fill(1); geo.setAttribute('color', new THREE.BufferAttribute(r.jc, 4)); r.jetA = 1;\n    const idx = [];\n    for (let i = 0; i < JET_N - 1; i++) for (let j = 0; j < JET_M; j++) { const a = i * JET_M + j, b = i * JET_M + ((j + 1) % JET_M);")
rep("    const u = 5 + 17 * thr, by = _jd.y * u;",
    "    // out of the water the pump loses its prime: the stream thins to nothing over about half a second of air, and comes back as the hull lands\n    const dry = k.air > 0 ? Math.exp(-k.air / 0.22) : 1; r.jetA += (dry - r.jetA) * (dry < r.jetA ? 0.5 : 0.25);\n    const u = (5 + 17 * thr) * (0.45 + 0.55 * r.jetA), by = _jd.y * u;")
rep("    r.jetOn = te > 0.02 ? 1 : 0;","    r.jetOn = te > 0.02 && r.jetA > 0.03 ? 1 : 0;")
rep("      const rad = (0.05 + 0.03 * w) * (1 + 0.06 * Math.sin(now * 40 + i * 1.7 + r.ph)); // 5 cm at the nozzle, 8 cm where it lands, with a shimmer",
    "      const far = u * t; // metres from the nozzle\n      const rad = (0.05 + 0.045 * far) * (1 + 0.06 * Math.sin(now * 40 + i * 1.7 + r.ph)); // 5 cm at the nozzle, opening out by 4.5 cm a metre as it breaks up, with a shimmer\n      const al = 0.86 * r.jetA * Math.exp(-far / 2.6) * (i === JET_N - 1 ? 0.5 : 1); // and thinning out the further it has gone\n      for (let j = 0, q = i * JET_M * 4 + 3; j < JET_M; j++, q += 4) r.jc[q] = al;")
rep("    r.jet.geometry.attributes.position.needsUpdate = true;\n  }","    r.jet.geometry.attributes.position.needsUpdate = true; r.jet.geometry.attributes.color.needsUpdate = true;\n  }")
rep("      const rate = (k.v > 0.6 ? 90 + 520 * vf : 0) + (k.acc > 3 ? 380 : 0) + k.wob * 400;","      const rate = ((k.v > 0.6 ? 90 + 520 * vf : 0) + (k.acc > 3 ? 380 : 0) + k.wob * 400) * (k.air > 0.06 ? 0.7 * r.jetA : 1); // (in the air the hull throws no spray, and the jet's dies away with it)")
