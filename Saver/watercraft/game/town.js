  /* ---------- the shore: a beach town, a sky wheel, a fishing pier, and people on the sand ----------
     All of it is scenery, built to cost almost nothing: every repeated thing (houses, roofs, hotels, pilings, people,
     umbrellas, the wheel's cars) is one instanced mesh, so the whole town is about twenty draw calls and nothing in it
     is recomputed in a frame except the wheel's 24 cars. Nothing here can be run into.
     Laid out in the shore's own frame: x along the beach, `db` metres back from the water line (z = -150 - db), and
     the group is slid to wherever this course's beach is, like the trees and hills. */
  const townG = new THREE.Group(); scene.add(townG);
  /* for looking at the shore: ?look=x,y,z,tx,ty,tz fixes the camera at a point looking at another, in the shore's frame (z = -150 is the water line, more negative is inland) */
  const SHORE_CAM = (() => { try { const m = (location.search || '').match(/[?&]look=([-\d.,]+)/), v = m ? m[1].split(',').map(Number) : []; return v.length === 6 && v.every(isFinite) ? v : null; } catch (e) { return null; } })();
  let townSpin = () => {};
  let townBoats = () => {}; // (course): moors the two billboard boats out beyond this course, on the sea side
  let townStart = () => {}; // (x): moves the group of spectators to stand abeam of the start line
  (function town() {
    const rnd = CORE.mulberry32(7117), TZ = (db) => -150 - db, sandY = (db) => (db > 0 ? 0.9 * (1 - Math.exp(-db / 18)) + 0.016 * db : (db / 60)); // the beach's height db metres back (the seabed, in front of it)
    const _m = new THREE.Matrix4(), _q = new THREE.Quaternion(), _p = new V3(), _s = new V3(), _c = new THREE.Color(), _e2 = new THREE.Euler();
    const put = (mesh, i, x, y, z, sx, sy, sz, ry, col) => { _m.compose(_p.set(x, y, z), _q.setFromEuler(_e2.set(0, ry || 0, 0)), _s.set(sx, sy, sz)); mesh.setMatrixAt(i, _m); if (col !== undefined) mesh.setColorAt(i, _c.set(col)); };
    const inst = (geo, mat, n) => { const m = new THREE.InstancedMesh(geo, mat, n); m.frustumCulled = false; townG.add(m); return m; };
    const std = (o) => new THREE.MeshStandardMaterial(Object.assign({ roughness: 0.9, envMapIntensity: 0.3 }, o));
    const beam = (a, b, t, mat) => { // a square bar from a to b
      const m = new THREE.Mesh(BOX, mat), d = _p.copy(b).sub(a), L = d.length();
      m.position.copy(a).addScaledVector(d, 0.5); m.quaternion.setFromUnitVectors(_s.set(0, 1, 0), d.normalize()); m.scale.set(t, L, t); townG.add(m); return m;
    };
    const BOX = new THREE.BoxGeometry(1, 1, 1);
    const windows = (cols, rows, wall, glass) => canvasTex(64, 64, (c, w, h) => {
      c.fillStyle = wall; c.fillRect(0, 0, w, h); c.fillStyle = glass;
      for (let i = 0; i < cols; i++) for (let j = 0; j < rows; j++) c.fillRect(((i + 0.25) * w) / cols, ((j + 0.22) * h) / rows, (0.5 * w) / cols, (0.5 * h) / rows);
    });

    /* the village: two rows of houses behind the beach, and a line of hotels behind them */
    const PASTEL = [0xf4e3c1, 0xf7c9a8, 0xbfe3e0, 0xf2f2ee, 0xf6d7de, 0xcfe0f5, 0xe9f0c9, 0xf9e79f];
    const lots = [];
    for (const [db0, step] of [[78, 17], [112, 21]]) for (let x = -500; x <= 500; x += step * (0.8 + 0.5 * rnd())) if (!(x > 130 && x < 196)) lots.push([x, db0 + rnd() * 10]); // (the gap is the wheel's plot)
    const houses = inst(BOX, std({ map: windows(3, 2, '#ffffff', '#51616d') }), lots.length), roofs = inst(new THREE.ConeGeometry(0.72, 1, 4).rotateY(Math.PI / 4), std({ roughness: 0.8 }), lots.length);
    const ROOF = [0xb5523b, 0x7d8a96, 0x4f6d7a, 0xa9744f, 0x8c3f3f];
    lots.forEach(([x, db], i) => {
      const w = 8 + rnd() * 6, d = 8 + rnd() * 4, h = 5 + rnd() * 4, y = sandY(db) - 0.3, ry = (rnd() - 0.5) * 0.25;
      put(houses, i, x, y + h / 2, TZ(db), w, h, d, ry, PASTEL[Math.floor(rnd() * PASTEL.length)]);
      put(roofs, i, x, y + h + 1.5, TZ(db), w * 1.12, 3, d * 1.12, ry, ROOF[Math.floor(rnd() * ROOF.length)]);
    });
    const hl = []; for (let x = -540; x <= 540; x += 34 + rnd() * 40) hl.push(x);
    const hotels = inst(BOX, std({ map: windows(5, 9, '#ffffff', '#3d5568') }), hl.length), caps = inst(BOX, std({ color: 0xdfe3e6 }), hl.length);
    hl.forEach((x, i) => {
      const w = 16 + rnd() * 12, d = 14 + rnd() * 5, h = 18 + rnd() * rnd() * 34, db = 152 + rnd() * 30, y = sandY(db) - 0.5;
      put(hotels, i, x, y + h / 2, TZ(db), w, h, d, 0, [0xf1ece2, 0xe6eef2, 0xf6e6d2, 0xdfe9e2][Math.floor(rnd() * 4)]);
      put(caps, i, x, y + h + 0.6, TZ(db), w * 1.04, 1.2, d * 1.04, 0);
    });
    // a boardwalk between the sand and the houses
    { const b = new THREE.Mesh(BOX, std({ color: 0x9a7b56, roughness: 1 })); b.scale.set(1060, 0.5, 7); b.position.set(0, sandY(58) + 0.35, TZ(58)); townG.add(b); }

    /* the sky wheel: a rim, cable spokes, a hub on two A-frames, and 24 cars that hang level as it turns */
    const WX = 152, WDB = 96, WR = 27, WY = sandY(WDB) + WR + 4.5, WZ = TZ(WDB), steel = std({ color: 0xf2f4f6, roughness: 0.5 });
    // (the wheel stands end-on to the sea, its axle along the beach: everything of it is built in `site`, which is turned a quarter turn)
    const site = new THREE.Group(); site.position.set(WX, 0, WZ); site.rotation.y = Math.PI / 2; townG.add(site);
    const wheel = new THREE.Group(); wheel.position.set(0, WY, 0); site.add(wheel);
    for (const z of [-1.3, 1.3]) { const rim = new THREE.Mesh(new THREE.TorusGeometry(WR, 0.28, 5, 48), steel); rim.position.z = z; wheel.add(rim); }
    { const pts = []; for (let i = 0; i < 24; i++) { const a = (i / 24) * TAU; for (const z of [-1.3, 1.3]) pts.push(0, 0, z * 0.4, Math.cos(a) * WR, Math.sin(a) * WR, z); }
      const g = new THREE.BufferGeometry(); g.setAttribute('position', new THREE.Float32BufferAttribute(pts, 3)); wheel.add(new THREE.LineSegments(g, new THREE.LineBasicMaterial({ color: 0xe6eaee })));
      const hub = new THREE.Mesh(new THREE.CylinderGeometry(1.5, 1.5, 4.4, 12).rotateX(Math.PI / 2), steel); wheel.add(hub); }
    for (const z of [-2.6, 2.6]) for (const sx of [-1, 1]) site.add(beam(new V3(sx * 13, sandY(WDB) - 0.5, z * 2.2), new V3(0, WY, z), 0.9, steel));
    { const base = new THREE.Mesh(BOX, std({ color: 0xcfd6dc })); base.scale.set(34, 1.8, 16); base.position.set(0, sandY(WDB) + 0.3, 0); site.add(base); }
    const cars = inst(new THREE.BoxGeometry(2.3, 2.5, 2.0), std({ roughness: 0.6 }), 24); cars.position.copy(wheel.position); townG.remove(cars); site.add(cars);
    for (let i = 0; i < 24; i++) cars.setColorAt(i, _c.set(i % 6 === 0 ? 0xff7a1a : 0xf7f9fb));
    townSpin = (t) => { // one turn in two minutes
      const a0 = (t * TAU) / 120; wheel.rotation.z = a0;
      for (let i = 0; i < 24; i++) { const a = a0 + (i / 24) * TAU; _m.makeTranslation(Math.cos(a) * WR, Math.sin(a) * WR - 1.9, 0); cars.setMatrixAt(i, _m); }
      cars.instanceMatrix.needsUpdate = true;
    };
    townSpin(0);

    /* the fishing pier, well off to one side of the courses: a timber deck on pilings from the sand out past the break,
       a rail each side, a wider head with a bait shack */
    const PX = -300, P0 = 24, P1 = -175, DECK = 4.8, wood = std({ color: 0x6b4e33, roughness: 1, envMapIntensity: 0.1 }), dark = std({ color: 0x47362a, roughness: 1, envMapIntensity: 0.1 }); // (dark timber: the sun here is strong and washes pale colours out)
    const L = P0 - P1, zc = TZ((P0 + P1) / 2);
    { const d = new THREE.Mesh(BOX, wood); d.scale.set(6.4, 0.45, L); d.position.set(PX, DECK, zc); townG.add(d);
      for (const sx of [-1, 1]) for (const [yy, t] of [[1.15, 0.14], [0.6, 0.09]]) { const r = new THREE.Mesh(BOX, dark); r.scale.set(t, t, L); r.position.set(PX + sx * 3.1, DECK + yy, zc); townG.add(r); }
      const head = new THREE.Mesh(BOX, wood); head.scale.set(22, 0.45, 13); head.position.set(PX, DECK, TZ(P1) + 6.5); townG.add(head);
      const shack = new THREE.Mesh(BOX, std({ color: 0xe9e2d0 })); shack.scale.set(6, 3, 4.5); shack.position.set(PX - 6, DECK + 1.7, TZ(P1) + 5); townG.add(shack);
      const sroof = new THREE.Mesh(new THREE.ConeGeometry(0.72, 1, 4).rotateY(Math.PI / 4), std({ color: 0x2a6fd6 })); sroof.scale.set(7.4, 1.6, 5.6); sroof.position.set(PX - 6, DECK + 4, TZ(P1) + 5); townG.add(sroof); }
    const bents = []; for (let db = P0 - 4; db >= P1 + 2; db -= 13) bents.push(db);
    const posts = bents.length * 4 + 6, piles = inst(new THREE.CylinderGeometry(0.27, 0.3, 1, 7), dark, posts);
    let pi = 0;
    for (const db of bents) {
      const y0 = Math.min(sandY(db), 0) - 1.5; // (down into the sand)
      for (const sx of [-1, 1]) { put(piles, pi++, PX + sx * 2.5, (DECK + y0) / 2, TZ(db), 1, DECK - y0, 1, 0); put(piles, pi++, PX + sx * 3.1, DECK + 0.6, TZ(db), 0.5, 1.3, 0.5, 0); } // a piling, and the rail post above it
    }
    for (const [dx, dz] of [[-10, 1], [10, 1], [-10, 12], [10, 12], [0, 1], [0, 12]]) put(piles, pi++, PX + dx, (DECK - 5) / 2, TZ(P1) + dz, 1, DECK + 5, 1, 0);

    /* ---------- MACSBOOST ENERGY: the sponsor's colours, after the banner on BoostBar's About window ----------
       Black, electric green and yellow, the silver MACSBOOST wordmark with a green glow, blue lightning. Everything
       printed is painted once onto two canvases (one sheet of signs, one umbrella canopy), so all the billboards and
       banners together are one mesh and one draw call. The wordmark is the logo artwork; until that has decoded (and
       if it never does) the name is set in type, and the sheets are repainted when it arrives. */
    const GREEN = '#74fb4c', YELLOW = '#ffe600', BOLT = '#48b4ff';
    const wordImg = $('logoWord'), haveWord = () => wordImg && wordImg.complete && wordImg.naturalWidth > 0, repaint = [];
    const wordmark = (c, x, y, w, fill, glow) => { // the MACSBOOST wordmark centred on (x, y), w wide, in a colour or gradient
      const h = w * 0.13;
      c.save(); if (glow) { c.shadowColor = glow; c.shadowBlur = h * 0.5; }
      if (haveWord()) {
        const t = document.createElement('canvas'); t.width = Math.ceil(w); t.height = Math.ceil(h); const k = t.getContext('2d');
        k.drawImage(wordImg, 0, 0, t.width, t.height); k.globalCompositeOperation = 'source-in';
        if (fill === 'silver') { const g = k.createLinearGradient(0, 0, 0, t.height); g.addColorStop(0, '#ffffff'); g.addColorStop(0.5, '#c9d2d8'); g.addColorStop(0.55, '#8d99a3'); g.addColorStop(1, '#eef2f4'); k.fillStyle = g; } else k.fillStyle = fill;
        k.fillRect(0, 0, t.width, t.height); c.drawImage(t, x - w / 2, y - h / 2);
      } else { c.fillStyle = fill === 'silver' ? '#e6ecef' : fill; c.font = 'italic 900 ' + Math.round(h * 1.05) + 'px Helvetica, Arial, sans-serif'; c.textAlign = 'center'; c.textBaseline = 'middle'; c.fillText('MACSBOOST', x, y, w); }
      c.restore();
    };
    const label = (c, t, x, y, px, col, sp) => { c.save(); c.fillStyle = col; c.font = 'italic 900 ' + px + 'px Helvetica, Arial, sans-serif'; c.textAlign = 'center'; c.textBaseline = 'middle'; if (sp && 'letterSpacing' in c) c.letterSpacing = sp + 'px'; c.fillText(t, x, y); c.restore(); };
    const splash = (c, x0, y0, w, h, seed) => { // green and yellow streaks bursting from the middle, and two forks of lightning
      const r = CORE.mulberry32(seed); c.save(); c.beginPath(); c.rect(x0, y0, w, h); c.clip();
      for (let i = 0; i < 46; i++) { const a = r() * TAU, d0 = (0.1 + r() * 0.25) * w, d1 = d0 + (0.12 + r() * 0.5) * w, cx = x0 + w / 2, cy = y0 + h / 2;
        c.strokeStyle = r() < 0.72 ? GREEN : YELLOW; c.globalAlpha = 0.25 + r() * 0.5; c.lineWidth = 1 + r() * h * 0.03; c.lineCap = 'round';
        c.beginPath(); c.moveTo(cx + Math.cos(a) * d0, cy + Math.sin(a) * d0 * 0.5); c.lineTo(cx + Math.cos(a) * d1, cy + Math.sin(a) * d1 * 0.5); c.stroke(); }
      c.globalAlpha = 0.9; c.strokeStyle = BOLT; c.lineWidth = Math.max(2, h * 0.012); c.shadowColor = BOLT; c.shadowBlur = h * 0.05; c.lineJoin = 'miter';
      for (const sx of [0.04, 0.96]) { let x = x0 + w * sx, y = y0; c.beginPath(); c.moveTo(x, y); while (y < y0 + h) { x += (r() - 0.5) * w * 0.07 + (sx < 0.5 ? 1 : -1) * w * 0.012; y += h * (0.08 + r() * 0.1); c.lineTo(x, y); } c.stroke(); }
      c.restore();
    };
    /* the sheet of signs, 1024 x 1024: [0] the big board (black), [1] the second board (green), [2] the long race banner */
    const SIGN = [[0, 0, 1024, 448], [0, 448, 1024, 448], [0, 896, 1024, 128]].map(([x, y, w, h]) => ({ x, y, w, h, u0: x / 1024, u1: (x + w) / 1024, v0: 1 - (y + h) / 1024, v1: 1 - y / 1024 }));
    const signs = canvasTex(1024, 1024, () => {});
    repaint.push(() => { const c = signs.image.getContext('2d'); c.clearRect(0, 0, 1024, 1024);
      { const b = SIGN[0]; c.fillStyle = '#05070a'; c.fillRect(b.x, b.y, b.w, b.h); splash(c, b.x, b.y, b.w, b.h, 11);
        c.fillStyle = 'rgba(5,7,10,.72)'; c.fillRect(b.x + 70, b.y + 96, b.w - 140, 250);
        wordmark(c, b.x + b.w / 2, b.y + 180, 800, 'silver', GREEN); label(c, 'ULTIMATE ENERGY', b.x + b.w / 2, b.y + 290, 62, YELLOW, 8); label(c, 'MACSBOOST.COM', b.x + b.w / 2, b.y + 400, 30, '#ffffff', 6); }
      { const b = SIGN[1]; const g = c.createLinearGradient(0, b.y, 0, b.y + b.h); g.addColorStop(0, '#8cff5e'); g.addColorStop(1, '#2fb41f'); c.fillStyle = g; c.fillRect(b.x, b.y, b.w, b.h);
        c.fillStyle = '#05070a'; c.beginPath(); c.moveTo(b.x, b.y + 150); c.lineTo(b.x + b.w, b.y + 90); c.lineTo(b.x + b.w, b.y + 300); c.lineTo(b.x, b.y + 360); c.closePath(); c.fill(); // a black slash across it
        c.strokeStyle = YELLOW; c.lineWidth = 10; c.beginPath(); c.moveTo(b.x, b.y + 372); c.lineTo(b.x + b.w, b.y + 312); c.stroke();
        c.save(); c.translate(b.x + b.w / 2, b.y + 225); c.rotate(-0.0585); wordmark(c, 0, -12, 760, 'silver', GREEN); label(c, 'ENERGY', 250, 62, 58, YELLOW, 10); c.restore();
        label(c, 'FUEL THE BOOST', b.x + 250, b.y + 60, 44, '#05070a', 4); label(c, 'OFFICIAL ENERGY OF WATERCRAFT RACING', b.x + b.w / 2, b.y + 412, 32, '#05070a', 2); }
      { const b = SIGN[2]; c.fillStyle = '#05070a'; c.fillRect(b.x, b.y, b.w, b.h); c.fillStyle = GREEN; c.fillRect(b.x, b.y, b.w, 10); c.fillRect(b.x, b.y + b.h - 10, b.w, 10);
        wordmark(c, b.x + 250, b.y + 64, 440, 'silver', GREEN); label(c, 'ENERGY', b.x + 590, b.y + 66, 58, YELLOW, 6);
        c.fillStyle = GREEN; c.beginPath(); c.moveTo(b.x + 742, b.y + 22); c.lineTo(b.x + 716, b.y + 70); c.lineTo(b.x + 736, b.y + 70); c.lineTo(b.x + 722, b.y + 108); c.lineTo(b.x + 762, b.y + 56); c.lineTo(b.x + 742, b.y + 56); c.closePath(); c.fill(); // a bolt
        label(c, 'RACING', b.x + 890, b.y + 66, 54, '#ffffff', 4); }
      signs.needsUpdate = true; });
    /* the umbrella canopy, 512 x 128, wrapped once round: black, a green and a yellow band at the rim, the name twice round */
    function energyCanopy() {
      const t = canvasTex(512, 128, () => {});
      repaint.push(() => { const c = t.image.getContext('2d'); c.fillStyle = '#07090c'; c.fillRect(0, 0, 512, 128);
        c.fillStyle = GREEN; for (let i = 0; i < 8; i++) c.fillRect(i * 64 - 2, 0, 4, 106); // (a green seam down each of the eight ribs)
        c.fillStyle = YELLOW; c.fillRect(0, 102, 512, 4); c.fillStyle = GREEN; c.fillRect(0, 106, 512, 22);
        for (const x of [128, 384]) { c.fillStyle = '#07090c'; c.fillRect(x - 124, 52, 248, 46); wordmark(c, x, 76, 240, '#ffffff', GREEN); label(c, 'ENERGY', x, 118, 19, '#05070a', 6); } // the name low on the canopy, where the cloth is widest
        t.needsUpdate = true; });
      repaint[repaint.length - 1](); // (the umbrellas are made after the signs were first painted)
      return t;
    }
    /* every board and banner: four corners and a place on the sheet, all into one mesh */
    const sv = [], su = [], si = [];
    const sign = (a, b, c2, d, k) => { const n = sv.length / 3, S = SIGN[k]; sv.push(a.x, a.y, a.z, b.x, b.y, b.z, c2.x, c2.y, c2.z, d.x, d.y, d.z); su.push(S.u0, S.v0, S.u1, S.v0, S.u1, S.v1, S.u0, S.v1); si.push(n, n + 1, n + 2, n, n + 2, n + 3); }; // (bottom left, bottom right, top right, top left, as read)
    const P = (x, y, z) => new V3(x, y, z), frames = [], legs = [];
    // billboards along the back of the boardwalk, facing the water: two legs, a dark frame, one of the two boards
    [-455, -372, -215, -105, 28, 232, 318, 425].forEach((x, i) => {
      const db = 66 + rnd() * 3, w = 17, h = 7.4, y0 = sandY(db) + 4.6, z = TZ(db), yaw = (rnd() - 0.5) * 0.16, cx = Math.cos(yaw), sx = Math.sin(yaw), at = (u, y, o) => P(x + u * cx + o * sx, y, z - u * sx + o * cx);
      sign(at(-w / 2, y0, 0.2), at(w / 2, y0, 0.2), at(w / 2, y0 + h, 0.2), at(-w / 2, y0 + h, 0.2), i % 2);
      frames.push([x, y0 + h / 2, z, w + 0.7, h + 0.7, 0.3, yaw]);
      for (const u of [-w * 0.3, w * 0.3]) { const q = at(u, 0, -0.25); legs.push([q.x, (y0 + sandY(db) - 0.6) / 2, q.z, y0 - sandY(db) + 0.6]); }
    });
    // one on the bait shack's roof, and a big one beside the wheel
    { const z = TZ(P1) + 5, y0 = DECK + 4.2; sign(P(PX + 4.5, y0, z - 4), P(PX + 4.5, y0, z + 4), P(PX + 4.5, y0 + 3.4, z + 4), P(PX + 4.5, y0 + 3.4, z - 4), 0); frames.push([PX + 4.3, y0 + 1.7, z, 0.3, 3.7, 8.3, 0]); for (const dz of [-2.6, 2.6]) legs.push([PX + 4.2, DECK + 2.3, z + dz, 4.2]); }
    { const WX = 178, db = 70, z = TZ(db), y0 = sandY(db) + 3.4; sign(P(WX - 13, y0, z), P(WX + 13, y0, z), P(WX + 13, y0 + 11.4, z), P(WX - 13, y0 + 11.4, z), 1); frames.push([WX, y0 + 5.7, z - 0.2, 26.8, 12.2, 0.3, 0]); for (const u of [-9, 9]) legs.push([WX + u, (y0 + sandY(db)) / 2, z - 0.45, y0 - sandY(db) + 1]); }
    // race banners along the pier's rails, bay by bay, readable from the water on both sides and from the deck
    for (let j = 0; j + 1 < bents.length; j++) {
      const za = TZ(bents[j]) - 0.6, zb = TZ(bents[j + 1]) + 0.6, y0 = DECK + 0.16, y1 = DECK + 1.22;
      for (const sd of [-1, 1]) { const xo = PX + sd * 3.2, xi = PX + sd * 3.02;
        if (sd > 0) { sign(P(xo, y0, za), P(xo, y0, zb), P(xo, y1, zb), P(xo, y1, za), 2); sign(P(xi, y0, zb), P(xi, y0, za), P(xi, y1, za), P(xi, y1, zb), 2); }
        else { sign(P(xo, y0, zb), P(xo, y0, za), P(xo, y1, za), P(xo, y1, zb), 2); sign(P(xi, y0, za), P(xi, y0, zb), P(xi, y1, zb), P(xi, y1, za), 2); } }
    }
    // an arch over the foot of the pier, and a banner across the end of it facing out to sea and back down the deck
    { const z = TZ(P0) - 0.2, y0 = DECK + 3.4; sign(P(PX - 3.6, y0, z), P(PX + 3.6, y0, z), P(PX + 3.6, y0 + 0.92, z), P(PX - 3.6, y0 + 0.92, z), 2); sign(P(PX + 3.6, y0, z - 0.06), P(PX - 3.6, y0, z - 0.06), P(PX - 3.6, y0 + 0.92, z - 0.06), P(PX + 3.6, y0 + 0.92, z - 0.06), 2);
      for (const u of [-3.6, 3.6]) legs.push([PX + u, DECK + 2.2, z - 0.03, 4.4]);
      const ze = TZ(P1) + 12.8, ye = DECK + 0.16; sign(P(PX - 10.5, ye, ze), P(PX + 10.5, ye, ze), P(PX + 10.5, ye + 1.4, ze), P(PX - 10.5, ye + 1.4, ze), 2); sign(P(PX + 10.5, ye, ze - 0.06), P(PX - 10.5, ye, ze - 0.06), P(PX - 10.5, ye + 1.4, ze - 0.06), P(PX + 10.5, ye + 1.4, ze - 0.06), 2); }
    { const g = new THREE.BufferGeometry(); g.setAttribute('position', new THREE.Float32BufferAttribute(sv, 3)); g.setAttribute('uv', new THREE.Float32BufferAttribute(su, 2)); g.setIndex(si); g.computeVertexNormals();
      const m = new THREE.Mesh(g, new THREE.MeshStandardMaterial({ map: signs, emissiveMap: signs, emissive: 0xffffff, emissiveIntensity: 0.38, roughness: 0.8, envMapIntensity: 0.1 })); m.frustumCulled = false; townG.add(m);
      const fr = inst(BOX, std({ color: 0x15181d, roughness: 0.7 }), frames.length), lg = inst(new THREE.CylinderGeometry(0.22, 0.22, 1, 7), std({ color: 0x3a4048, roughness: 0.6 }), legs.length);
      frames.forEach(([x, y, z, w, h, d, yaw], i) => put(fr, i, x, y, z, w, h, d, yaw)); legs.forEach(([x, y, z, h], i) => put(lg, i, x, y, z, 1, h, 1, 0)); }
    /* two billboard boats moored out past the course, in the smooth water beyond the break: a flat barge each, a
       wheelhouse aft, and a board down the middle that reads from both sides. They are not part of the town (they stay
       when the shore is switched off to save frames), ride the swell, and are far enough out that nothing reaches them. */
    { const boatG = new THREE.Group(); scene.add(boatG);
      const signM = new THREE.MeshStandardMaterial({ map: signs, emissiveMap: signs, emissive: 0xffffff, emissiveIntensity: 0.38, roughness: 0.8, envMapIntensity: 0.1 });
      const hullM = std({ color: 0x15181d, roughness: 0.6 }), deckM = std({ color: 0x8a9096, roughness: 0.85 }), trimM = std({ color: 0x62d84a, roughness: 0.6 }), whiteM = std({ color: 0xf2f4f5, roughness: 0.6 }), glassM = std({ color: 0x1d3a4a, roughness: 0.25 });
      const box = (g, m, x, y, z, w, h, d) => { const b = new THREE.Mesh(BOX, m); b.position.set(x, y, z); b.scale.set(w, h, d); g.add(b); return b; };
      const BW = 18, BH = 7.4, B0 = 2.5, boats = [0, 1].map((k) => {
        const g = new THREE.Group(); boatG.add(g);
        box(g, hullM, 0, 0.35, 0, 24, 1.5, 7.2); box(g, trimM, 0, 0.92, 0, 24.1, 0.22, 7.3); box(g, deckM, 0, 1.13, 0, 23.6, 0.08, 6.8);
        { const bow = new THREE.Mesh(new THREE.CylinderGeometry(3.6, 3.6, 1.5, 3), hullM); bow.rotation.y = -Math.PI / 2; bow.scale.set(1, 1, 0.8); bow.position.set(13.2, 0.35, 0); g.add(bow); } // a blunt bow
        box(g, whiteM, -10.2, 2.3, 0, 2.6, 2.3, 3.4); box(g, glassM, -10.2, 2.75, 0, 2.66, 0.7, 3.1); box(g, hullM, -10.2, 3.5, 0, 3, 0.12, 3.8); // the wheelhouse
        const v = [], u = [], S = SIGN[k], x0 = -7.5, x1 = x0 + BW;
        for (const sd of [1, -1]) { const z = sd * 0.2, xa = sd > 0 ? x0 : x1, xb = sd > 0 ? x1 : x0; v.push(xa, B0, z, xb, B0, z, xb, B0 + BH, z, xa, B0 + BH, z); u.push(S.u0, S.v0, S.u1, S.v0, S.u1, S.v1, S.u0, S.v1); }
        const bg = new THREE.BufferGeometry(); bg.setAttribute('position', new THREE.Float32BufferAttribute(v, 3)); bg.setAttribute('uv', new THREE.Float32BufferAttribute(u, 2)); bg.setIndex([0, 1, 2, 0, 2, 3, 4, 5, 6, 4, 6, 7]); bg.computeVertexNormals();
        g.add(new THREE.Mesh(bg, signM)); box(g, hullM, x0 + BW / 2, B0 + BH / 2, 0, BW + 0.6, BH + 0.6, 0.3);
        for (const x of [x0 + 2.5, x0 + BW - 2.5]) { box(g, hullM, x, (B0 + 1.1) / 2 + 0.5, 0, 0.35, B0 - 0.6, 0.35); for (const sd of [1, -1]) { const st = box(g, hullM, x, 3.6, sd * 1.5, 0.16, 5.6, 0.16); st.rotation.x = -sd * 0.52; } } // legs and stays
        g.traverse((m) => { m.frustumCulled = false; }); g.userData = { ph: k * 2.1, yaw: 0 };
        return g;
      });
      townBoats = (R) => { R.barges.forEach((B, k) => { const g = boats[k]; g.position.set(B.x, 0, -B.y); g.userData.yaw = B.th; }); }; // (where the race has them: they are solid there)
      const spin0 = townSpin;
      townSpin = (t) => { spin0(t);
        for (const g of boats) { const p = g.position, d = g.userData, cy = Math.cos(d.yaw), sy = Math.sin(d.yaw), fx = cy * 9, fz = -sy * 9, lx = sy * 3, lz = cy * 3; // (bow and stern, port and starboard on the water)
          const hb = seaY(p.x + fx, p.z + fz), hs = seaY(p.x - fx, p.z - fz), hp = seaY(p.x + lx, p.z + lz), hq = seaY(p.x - lx, p.z - lz);
          p.y = (hb + hs + hp + hq) / 4 * 0.8 + 0.03 * Math.sin(t * 0.9 + d.ph);
          g.rotation.set((hp - hq) / 6 * 0.6 + 0.012 * Math.sin(t * 0.7 + d.ph), d.yaw, (hb - hs) / 18 * 0.6, 'YXZ'); }
      };
    }
    for (const f of repaint) f();
    if (wordImg && wordImg.addEventListener) wordImg.addEventListener('load', () => repaint.forEach((f) => f())); // (the artwork decoded after the town was built)

    /* people: low-poly figures, instanced. Clothes take each one's own colour; skin is a second mesh in a few tones.
       Everyone on the sand is in a lounge chair under an umbrella, one or two chairs to an umbrella, facing the water:
       thickest in front of the banner and at the foot of the pier. People stand only on the boardwalk, by the wheel, on
       the pier, and in one group at the water's edge abeam of the start line, which moves to wherever the course starts. */
    const join = (parts) => { // boxes and balls into one geometry; a fifth value leans a part back about the x axis
      const pos = [], nor = [];
      for (const [g, x, y, z, rx] of parts) { const n = g.toNonIndexed(); if (rx) n.rotateX(rx); n.translate(x, y, z); pos.push(...n.attributes.position.array); nor.push(...n.attributes.normal.array); }
      const o = new THREE.BufferGeometry(); o.setAttribute('position', new THREE.Float32BufferAttribute(pos, 3)); o.setAttribute('normal', new THREE.Float32BufferAttribute(nor, 3)); return o;
    };
    const bx = (w, h, d) => new THREE.BoxGeometry(w, h, d);
    const clothesG = join([[bx(0.44, 0.62, 0.25), 0, 1.16, 0], [bx(0.4, 0.42, 0.24), 0, 0.72, 0]]); // shirt, shorts
    const skinG = join([[new THREE.SphereGeometry(0.13, 7, 5), 0, 1.62, 0], [bx(0.13, 0.55, 0.14), -0.11, 0.27, 0], [bx(0.13, 0.55, 0.14), 0.11, 0.27, 0], [bx(0.1, 0.58, 0.11), -0.28, 1.14, 0], [bx(0.1, 0.58, 0.11), 0.28, 1.14, 0]]);
    /* the same figure lying back in a lounge chair: feet toward +z (the water), back raised about 45 degrees.
       LB is the lean; the back's line runs from the hips at (0.44, -0.18) up and back along (cos, -sin). */
    const LB = -0.8, LC = Math.cos(LB), LS = Math.sin(LB), along = (d, off) => [0.44 + d * LC + (off || 0) * LS, -0.18 + d * LS - (off || 0) * LC];
    const [ty, tz] = along(0.33), [hy, hz] = along(0.8), [ay, az] = along(0.3), [cy, cz] = along(0.36, 0.17);
    const loungeClothesG = join([[bx(0.44, 0.62, 0.22), 0, ty, tz, LB], [bx(0.4, 0.2, 0.44), 0, 0.45, 0.04]]);
    const loungeSkinG = join([[new THREE.SphereGeometry(0.13, 7, 5), 0, hy, hz], [bx(0.13, 0.13, 0.62), -0.11, 0.43, 0.55], [bx(0.13, 0.13, 0.62), 0.11, 0.43, 0.55], [bx(0.1, 0.56, 0.11), -0.28, ay, az, LB], [bx(0.1, 0.56, 0.11), 0.28, ay, az, LB]]);
    const chairG = join([[bx(0.62, 0.05, 1.32), 0, 0.33, 0.28], [bx(0.62, 0.84, 0.05), 0, cy, cz, LB],
      [bx(0.05, 0.31, 0.05), -0.27, 0.155, -0.3], [bx(0.05, 0.31, 0.05), 0.27, 0.155, -0.3], [bx(0.05, 0.31, 0.05), -0.27, 0.155, 0.86], [bx(0.05, 0.31, 0.05), 0.27, 0.155, 0.86]]);
    const SHIRT = [0xe8432e, 0x2a6fd6, 0xf2c230, 0xffffff, 0x1c9c62, 0xff7a1a, 0x9b59b6, 0x1f2a36, 0x4fc3f7, 0xf06292], SKIN = [0xf1c9a5, 0xd9a47a, 0xb07a52, 0x7a5236, 0xffdbb8];
    const pick = (L) => L[Math.floor(rnd() * L.length)];
    const figMat = () => [std({ color: 0xb4b4b4, envMapIntensity: 0.1 }), std({ color: 0xb8b0a8, roughness: 0.8, envMapIntensity: 0.1 })];

    // umbrellas on the sand, each with one or two lounge chairs under it
    const camps = [];
    const camp = (n, x0, spread, db0, db1) => { for (let i = 0; i < n; i++) for (let tries = 0; tries < 30; tries++) {
      const g = (rnd() + rnd() + rnd() - 1.5) / 1.5, x = x0 + g * spread, db = db0 + rnd() * (db1 - db0);
      if (camps.every((c) => Math.abs(c[0] - x) > 4.4 || Math.abs(c[1] - db) > 3.6)) { camps.push([x, db, rnd() < 0.72 ? 2 : 1]); break; }
    } };
    camp(40, 0, 430, 22, 47); camp(18, 0, 70, 22, 40); camp(12, PX, 46, 22, 42);
    const OWN = camps.length; // (people's own umbrellas up to here; the ones after are the sponsor's, handed out along the beach)
    camp(34, 0, 330, 22, 47); camp(12, 0, 60, 24, 44); camp(8, PX, 40, 22, 42); camp(8, WX, 50, 22, 46);
    const NL = camps.reduce((a, c) => a + c[2], 0), [lm0, lm1] = figMat();
    const lClothes = inst(loungeClothesG, lm0, NL), lSkins = inst(loungeSkinG, lm1, NL), chairs = inst(chairG, std({ roughness: 0.8, envMapIntensity: 0.15 }), NL);
    const CHAIR = [0xffffff, 0xf4f1e8, 0x2f6fb4, 0xf2c230, 0x1c9c8a, 0xe8573f];
    // more than half of the umbrellas are MACSBOOST ENERGY ones: black and green, the name printed round them (thickest in front of the banner)
    const brand = camps.map(([x], i) => i >= OWN || rnd() < (Math.abs(x) < 80 ? 0.5 : 0.26)), nBrand = brand.filter(Boolean).length;
    const tops = inst(new THREE.ConeGeometry(1.5, 0.55, 8), std({ roughness: 0.7 }), camps.length - nBrand), poles = inst(new THREE.CylinderGeometry(0.03, 0.03, 1, 5), std({ color: 0xdddddd }), camps.length);
    const canopy = energyCanopy(), btops = inst(new THREE.ConeGeometry(1.5, 0.55, 24, 1, true), new THREE.MeshStandardMaterial({ map: canopy, emissiveMap: canopy, emissive: 0xffffff, emissiveIntensity: 0.3, roughness: 0.75, envMapIntensity: 0.1, side: THREE.DoubleSide }), Math.max(nBrand, 1));
    let li = 0, ti = 0, bi = 0;
    camps.forEach(([x, db, n], i) => {
      const y = sandY(db), col = pick(SHIRT.slice(0, 6)), cc = brand[i] ? pick([0x15181d, 0xffffff, 0x62d84a]) : pick(CHAIR), face = (rnd() - 0.5) * 0.3;
      if (brand[i]) put(btops, bi++, x, y + 2.15, TZ(db), 1.3, 1, 1.3, rnd() * TAU); else put(tops, ti++, x, y + 2.15, TZ(db), 1.3, 1, 1.3, rnd() * TAU, col);
      put(poles, i, x, y + 1.08, TZ(db), 1, 2.16, 1, 0);
      for (let j = 0; j < n; j++, li++) {
        const cx = x + (n === 1 ? (rnd() < 0.5 ? -0.75 : 0.75) : j ? 0.95 : -0.95), cz = TZ(db) + 0.25 + (rnd() - 0.5) * 0.3, ry = face + (rnd() - 0.5) * 0.14, sc = 0.9 + rnd() * 0.2;
        put(chairs, li, cx, y - 0.02, cz, 1, 1, 1, ry, cc);
        put(lClothes, li, cx, y - 0.02, cz, sc, sc, sc, ry, pick(SHIRT)); put(lSkins, li, cx, y - 0.02, cz, sc, sc, sc, ry, pick(SKIN));
      }
    });

    // standing: along the boardwalk, on the plaza by the wheel, and fishing from the pier
    const spots = [];
    const crowd = (n, x0, spread, db0, db1) => { for (let i = 0; i < n; i++) { const g = (rnd() + rnd() + rnd() - 1.5) / 1.5; spots.push([x0 + g * spread, db0 + rnd() * (db1 - db0), 0]); } };
    crowd(22, WX, 40, 56.5, 60.5); crowd(40, 0, 480, 56.5, 59.5);
    for (let i = 0; i < 16; i++) spots.push([PX + (rnd() < 0.5 ? -2.6 : 2.6), 14 - rnd() * 178, 1]); // along the pier's rails
    for (let i = 0; i < 6; i++) spots.push([PX - 9 + rnd() * 18, P1 + 1 + rnd() * 10, 1]);
    const [sm0, sm1] = figMat(), clothes = inst(clothesG, sm0, spots.length), skins = inst(skinG, sm1, spots.length);
    spots.forEach(([x, db, onPier], i) => {
      const y = onPier ? DECK + 0.22 : sandY(58) + 0.6, sc = 0.88 + rnd() * 0.26;
      const ry = onPier ? (x < PX ? -Math.PI / 2 : Math.PI / 2) + (rnd() - 0.5) * 0.5 : (rnd() - 0.5) * 1.6; // (the boardwalk mostly faces the water; on the pier they face over the rail)
      put(clothes, i, x, y, TZ(db), sc, sc, sc, ry, pick(SHIRT)); put(skins, i, x, y, TZ(db), sc, sc, sc, ry, pick(SKIN));
    });

    // the group at the water's edge abeam of the start line: its own two meshes in a group that slides along the beach
    {
      const startG = new THREE.Group(), NS = 38, [gm0, gm1] = figMat();
      const gc = new THREE.InstancedMesh(clothesG, gm0, NS), gs = new THREE.InstancedMesh(skinG, gm1, NS); gc.frustumCulled = gs.frustumCulled = false;
      for (let i = 0; i < NS; i++) {
        const g = (rnd() + rnd() + rnd() - 1.5) / 1.5, x = g * 15, db = 14.5 + rnd() * 6, sc = 0.88 + rnd() * 0.26, ry = (rnd() - 0.5) * 0.9;
        put(gc, i, x, sandY(db) - 0.03, TZ(db), sc, sc, sc, ry, pick(SHIRT)); put(gs, i, x, sandY(db) - 0.03, TZ(db), sc, sc, sc, ry, pick(SKIN));
      }
      for (const m of [gc, gs]) { m.instanceMatrix.needsUpdate = true; if (m.instanceColor) m.instanceColor.needsUpdate = true; startG.add(m); }
      townG.add(startG);
      townStart = (x) => { startG.position.x = x; };
    }
    for (const m of townG.children) if (m.isInstancedMesh) { m.instanceMatrix.needsUpdate = true; if (m.instanceColor) m.instanceColor.needsUpdate = true; }
  })();
