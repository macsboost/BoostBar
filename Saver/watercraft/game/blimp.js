  /* ---------- the MACSBOOST blimp ----------
     A 52 m airship over the course with an LED screen down each side of the envelope. The screen runs a loop:
     MACSBOOST (the wordmark, in its own Sofachrome lettering) slides in from the right and a shine runs across it; it
     rolls up and away as ULTIMATE ENERGY rolls up from below and flashes; that burns out LED by LED in sparks; RACERS
     TO THE LINE scrolls through with running lights round the edge; a green bar wipes the screen and it starts again.
     At the start of a race the blimp sits broadside 105 m up the start straight, 34 m up, then cruises a slow circle
     of 80 m radius at 2.2 m/s. Two camera shots look at it: 'opening', the first part of the countdown, which goes
     from the riders on the line up to the screen and back down again; and 'marquee', from a helicopter off its side,
     which the TV director cuts to after the winner's celebration, and which the watch cameras can pick.
     The screen's LEDs are drawn into a 192 x 32 canvas; a shader turns each texel into one round LED. */
  const MQ = { t0: 0, q: [], cur: null, lead: -1, cool: {}, now: 0, st: null, idle: 0, race: null };
  /* the commentary: once the race is on, the scrolling line is GO <LEADER> GO (and <WINNER> WINS! at the end), and
     what happens in the race interrupts the loop with a line of its own: a rider thrown, a trick landed, a buoy
     missed or punted, hulls touching, a change of leader, the last lap. A short line rolls up, holds and burns out;
     a long one scrolls through. Each kind of line has a cool-down so the screen is not all one joke. */
  const MQ_LINES = {
    thrown: ['%s EJECTO SEATO!', '%s I BET THAT HURT', '%s GOES SWIMMING', 'MAN OVERBOARD: %s', '%s CHECKS THE WATER TEMP', '%s YARD SALE!', 'SOMEBODY THROW %s A TOWEL', '%s TESTS THE LIFE VEST'],
    trick: ['%s NAILS THE %k!', 'SEND IT %s!', '%s STYLE POINTS!', '%s SHOWING OFF', 'THE JUDGES LIKE %s'],
    miss: ['%s MISSED A BUOY!', 'BUOYS ARE NOT OPTIONAL %s', '%s WRONG SIDE!', '%s GO BACK FOR IT'],
    lead: ['%s TAKES THE LEAD!', 'NEW LEADER: %s', '%s TO THE FRONT!', '%s SAYS SEE YA'],
    rub: ['RUBBIN IS RACIN!', '%s AND %t TRADE PAINT', 'ELBOWS OUT!', '%s MEET %t'],
    buoy: ['%s PUNTS A BUOY!', '%s VS BUOY: BUOY WINS', 'THAT BUOY HAD A FAMILY %s'],
    close: ['%t IS ALL OVER %s', '%s CHECK YOUR MIRRORS', 'NOSE TO TAIL!', '%t WANTS IT'],
    away: ['%s HAS CHECKED OUT', '%s IS GONE', 'ANYBODY SEEN %s?'],
    last: ['FINAL LAP!', 'ONE TO GO!', 'LAST LAP: HOLD ON %s'],
    sand: ['%s EATS SAND!', '%s FOUND THE BEACH', 'FACE PLANT! %s', '%s HOW DOES THE SAND TASTE?', '%s TAKES A WALK'],
    barge: ['%s RAMS THE BILLBOARD!', '%s THAT BARGE WAS PARKED', '%s READ THE SIGN UP CLOSE', 'BARGE 1  %s 0'],
    win: ['%s WINS!', '%s TAKES THE CHECKERS!'],
  };
  const mqName = (i) => String(myName(i) || '').toUpperCase();
  MQ.say = (kind, i, j, col, cd, key, extra) => {
    key = key || kind; if ((MQ.cool[key] || 0) > MQ.now) return; if (MQ.q.length >= 2 && kind !== 'win') return;
    MQ.cool[key] = MQ.now + cd; const L = MQ_LINES[kind]; let t; do t = L[Math.floor(Math.random() * L.length)]; while (t === MQ.lastLine && L.length > 1); MQ.lastLine = t;
    t = t.replace('%s', i >= 0 ? mqName(i) : '').replace('%t', j >= 0 ? mqName(j) : '').replace('%k', extra || '').trim();
    if (kind === 'win') MQ.q.length = 0; MQ.q.push({ text: t, col });
  };
  MQ.event = (e) => {
    if (!race || race.phase === 'grid') return;
    const lead = leader();
    if (e.type === 'throw') MQ.say('thrown', e.i, -1, '#ff5a4a', 3.5, 'th' + e.i);
    else if (e.type === 'faceplant') { MQ.q.length = 0; MQ.cool.x = 0; MQ.say('sand', e.i, -1, '#ffe600', 2, 'sand' + e.i); }
    else if (e.type === 'barge' && e.f > 0.3) MQ.say('barge', e.i, -1, '#ff9a2a', 6);
    else if (e.type === 'stuck') MQ.say('trick', e.i, -1, '#ffe600', 7, 'trick', GAME.TRICKS[e.n - 1] ? GAME.TRICKS[e.n - 1].toUpperCase() : 'TRICK');
    else if (e.type === 'miss') MQ.say('miss', e.i, -1, '#ff9a2a', 6, 'ms' + e.i);
    else if (e.type === 'hit' && e.j !== undefined && e.f > 0.4) MQ.say('rub', e.i, e.j, '#ffffff', 10);
    else if (e.type === 'buoy' && e.f > 0.7) MQ.say('buoy', e.i, -1, '#ff9a2a', 9);
    else if (e.type === 'lap' && e.lap === race.laps && lead && lead.i === e.i) MQ.say('last', e.i, -1, '#ffffff', 30);
    else if (e.type === 'fin' && race.order[0] === race.skis[e.i] && !race.skis[e.i].dnf) MQ.say('win', e.i, -1, '#74fb4c', 60);
  };
  MQ.frame = (now, dt) => { // the leader changing hands, and something to say when nothing else is happening
    MQ.now = now;
    if (MQ.race !== race) { MQ.race = race; MQ.q.length = 0; MQ.cur = null; MQ.lead = -1; MQ.cool = {}; MQ.st = null; MQ.idle = 6; MQ.hold = null; }
    if (!race || race.phase !== 'race' || race.order.length) return;
    const L = leader(); if (!L) return;
    if (L.i !== MQ.lead) { if (MQ.lead >= 0 && race.raceT > 5) MQ.say('lead', L.i, MQ.lead, '#74fb4c', 4); MQ.lead = L.i; }
    MQ.idle -= dt;
    if (MQ.idle <= 0 && !MQ.cur && !MQ.q.length && race.skis.length > 1) { MQ.idle = 7 + Math.random() * 5; const rk = race.ranked(), gap = rk[0].s - rk[1].s;
      if (gap < 5 && race.raceT > 8) MQ.say('close', rk[0].i, rk[1].i, '#ffe600', 14); else if (gap > 70) MQ.say('away', rk[0].i, -1, '#74fb4c', 25); }
  };
  MQ.scroll = () => (!race || race.phase === 'grid' ? 'RACERS TO THE LINE' : race.order.length && !race.order[0].dnf ? mqName(race.order[0].i) + ' WINS!' : 'GO ' + mqName(leader().i) + ' GO'); // the screen's loop runs from MQ.t0 (render clock); before it, it idles with a few LEDs twinkling
  const BL = { A: 31, B: 7, ALT: 34, R: 80, V: 2.2, AHEAD: 105, PL: 13, PX: 6, SH: 4.5, SEQ: 9.2 }; // envelope semi-axes, height, circle, speed, panel half-length
  // the envelope's radius at a station x along it (nose at +A): a teardrop
  const RX = (x) => { const u = clamp((BL.A - x) / (2 * BL.A), 0, 1), w = u < 0.4 ? (0.4 - u) / 0.4 : (u - 0.4) / 0.6; return BL.B * Math.pow(Math.max(0, 1 - w * w), u < 0.4 ? 0.6 : 0.8); }; // long and slender, rounded at the nose and the tail
  const blimp = (() => {
    const g = new THREE.Group(); scene.add(g);
    const mat = (o) => new THREE.MeshStandardMaterial(Object.assign({ roughness: 0.45, envMapIntensity: 0.6 }, o));
    const silver = mat({ color: 0xdfe4e8, metalness: 0.3, roughness: 0.36 }), black = mat({ color: 0x15181d, roughness: 0.55 }), green = mat({ color: 0x74e000, roughness: 0.6, emissive: 0x1c4a00, envMapIntensity: 0.25 }), navyM = mat({ color: 0x0f1f4a, roughness: 0.45 });
    /* the envelope: a teardrop, fullest two fifths of the way back from the nose and drawn out to the tail. Its skin is
       painted with the gores it is sewn from, the seams round it, a green nose with its stiffening battens, a green
       keel stripe and a dark tail cone. */
    const yOf = (x, h) => h * (1 - Math.acos(clamp(-x / BL.A, -1, 1)) / Math.PI); // the skin's row for a station x (the profile is sampled closer at the ends)
    /* the paint: silver below, with a dark blue swoosh that covers the whole nose, runs back along the side round the
       screen (so the screen's black sits in it) and sweeps up and over the back ahead of the tail, edged in lime */
    const skin = canvasTex(512, 1024, (c, w, h) => {
      const im = c.createImageData(w, h), d = im.data, st = (a, b, x) => { const t = clamp((x - a) / (b - a), 0, 1); return t * t * (3 - 2 * t); };
      for (let y = 0; y < h; y++) {
        const x = -BL.A * Math.cos(Math.PI * (1 - (y + 0.5) / h)), sN = (x + BL.A) / (2 * BL.A), b = 0.95 - 1.85 * st(0.27, 0.385, sN) - 0.6 * st(0.84, 0.95, sN), tail = sN < 0.035;
        for (let i = 0; i < w; i++) { const e = -Math.sin((TAU * (i + 0.5)) / w), o = (y * w + i) * 4; // (e: -1 along the belly, +1 along the top)
          let r = 222, g2 = 227, bl = 231; if (e < -0.55) { const k = st(-0.55, -1, e) * 0.16; r *= 1 - k; g2 *= 1 - k; bl *= 1 - k; } // (a little darker under the belly)
          if (tail || e > b) { r = 15; g2 = 31; bl = 74; } else if (e > b - 0.075) { r = 156; g2 = 240; bl = 44; } else if (e > b - 0.1) { r = 15; g2 = 31; bl = 74; }
          d[o] = r; d[o + 1] = g2; d[o + 2] = bl; d[o + 3] = 255; }
      }
      c.putImageData(im, 0, 0);
      for (let i = 0; i < 24; i++) { c.fillStyle = 'rgba(40,52,70,.22)'; c.fillRect((i * w) / 24, 0, 1, h); }
      c.fillStyle = 'rgba(40,52,70,.16)'; for (let x = -28; x <= 28; x += 4) c.fillRect(0, yOf(x, h), w, 1);
    });
    { const pts = []; for (let i = 0; i <= 72; i++) { const x = -BL.A * Math.cos((Math.PI * i) / 72); pts.push(new THREE.Vector2(Math.max(RX(x), 0.001), x)); }
      const eg = new THREE.LatheGeometry(pts, 56); eg.rotateZ(-Math.PI / 2);
      g.add(new THREE.Mesh(eg, mat({ map: skin, metalness: 0.25, roughness: 0.42, side: THREE.DoubleSide }))); }
    const rod = (a, b, t, m) => { const d = b.clone().sub(a), L = d.length(), q = new THREE.Mesh(new THREE.CylinderGeometry(t, t, L, 6), m); q.position.copy(a).addScaledVector(d, 0.5); q.quaternion.setFromUnitVectors(new V3(0, 1, 0), d.normalize()); g.add(q); return q; };
    const wire = mat({ color: 0x2a2f36, roughness: 0.6 }), steel = mat({ color: 0x9aa3ab, metalness: 0.6, roughness: 0.35 });
    // two handling lines hanging from under the nose
    for (const sd of [1, -1]) rod(new V3(BL.A - 1.2, -RX(BL.A - 1.2), sd * 0.5), new V3(BL.A - 2.4, -RX(BL.A - 1.2) - 9, sd * 1.3), 0.035, wire);
    { // three fins 120 degrees apart (one straight up), each like a shark's dorsal: a curved leading edge, a straight trailing edge
      const X0 = -BL.A + 10.8, X1 = -BL.A + 1.6, TOP = 10.4;
      const sh = new THREE.Shape(); sh.moveTo(X0, 0.3); sh.quadraticCurveTo(X0 - 3.6, TOP - 0.9, X1, TOP); sh.lineTo(X1, 0.3); sh.closePath();
      const fg = new THREE.ExtrudeGeometry(sh, { depth: 0.36, bevelEnabled: false, curveSegments: 20 }); fg.translate(0, 0, -0.18);
      const eg = new THREE.BoxGeometry(0.5, TOP - 0.3, 0.4); eg.translate(X1 - 0.05, (TOP + 0.3) / 2, 0);
      for (let i = 0; i < 3; i++) { const a = (i * TAU) / 3, f = new THREE.Mesh(fg, green), e = new THREE.Mesh(eg, navyM); f.rotation.x = e.rotation.x = a; g.add(f, e);
        const at = (x, r, t) => new V3(x, r * Math.cos(a) - t * Math.sin(a), r * Math.sin(a) + t * Math.cos(a)); // (along, out along this fin, across it)
        for (const sd of [1, -1]) { const xw = X0 + 1.5, rw = RX(xw); rod(at(X1 + 1.6, TOP - 1.6, sd * 0.2), at(xw, rw * 0.74, sd * rw * 0.67), 0.03, wire); } } // a bracing wire each side
    }
    /* the gondola: a rounded car slung under the envelope on four cables, a glazed nose and a strip of windows, one
       landing wheel, and a ducted engine on an outrigger each side */
    const GY = -RX(1) - 1.25, glass = mat({ color: 0x16303e, roughness: 0.12, metalness: 0.4 }), white = mat({ color: 0xeef1f3, roughness: 0.4 });
    const box = (m, x, y, z, w, h, d) => { const b = new THREE.Mesh(new THREE.BoxGeometry(w, h, d), m); b.position.set(x, y, z); g.add(b); return b; };
    { const car = new THREE.Mesh(new THREE.CapsuleGeometry(1.45, 7.6, 8, 20), white); car.rotation.z = Math.PI / 2; car.scale.set(0.82, 1, 1); car.position.set(1, GY, 0); g.add(car);
      const belly = new THREE.Mesh(new THREE.CapsuleGeometry(1.47, 7.6, 8, 20, ), black); belly.rotation.z = Math.PI / 2; belly.scale.set(0.5, 1.003, 1.003); belly.position.set(1, GY - 0.48, 0); g.add(belly);
      const scr = new THREE.Mesh(new THREE.SphereGeometry(1.46, 20, 12, 0, TAU, 0, 1.05), glass); scr.rotation.z = -Math.PI / 2 - 0.25; scr.scale.set(1, 1, 0.97); scr.position.set(4.82, GY + 0.12, 0); g.add(scr); // the windscreen
      for (const sd of [1, -1]) { for (let i = 0; i < 5; i++) box(glass, -1.9 + i * 1.3, GY + 0.42, sd * 1.4, 1.0, 0.62, 0.14); box(green, 1, GY - 0.12, sd * 1.455, 8.6, 0.14, 0.06); }
      for (const [x, sd] of [[3.8, 1], [3.8, -1], [-1.8, 1], [-1.8, -1]]) rod(new V3(x, GY + 0.9, sd * 0.9), new V3(x + (x > 0 ? 1.6 : -1.6), -RX(x) * 0.93, sd * 2.6), 0.04, wire); // suspension cables
      rod(new V3(1.2, GY - 1.1, 0), new V3(0.9, GY - 2.0, 0), 0.09, steel); const wh = new THREE.Mesh(new THREE.CylinderGeometry(0.42, 0.42, 0.3, 16), black); wh.rotation.x = Math.PI / 2; wh.position.set(0.9, GY - 2.1, 0); g.add(wh); }
    const props = [];
    for (const sd of [1, -1]) {
      const ex = -2.2, ey = GY - 0.1, ez = sd * 3.6;
      rod(new V3(ex + 0.5, GY + 0.3, sd * 1.1), new V3(ex + 0.3, ey, ez), 0.1, steel); rod(new V3(ex - 0.6, GY - 0.5, sd * 1.1), new V3(ex - 0.2, ey, ez), 0.07, steel);
      const n = new THREE.Mesh(new THREE.CapsuleGeometry(0.42, 1.5, 6, 12), black); n.rotation.z = Math.PI / 2; n.position.set(ex + 0.2, ey, ez); g.add(n);
      const duct = new THREE.Mesh(new THREE.CylinderGeometry(1.25, 1.2, 0.7, 28, 1, true), mat({ color: 0xeef1f3, roughness: 0.4, side: THREE.DoubleSide })); duct.rotation.z = Math.PI / 2; duct.position.set(ex - 1.0, ey, ez); g.add(duct);
      const lip = new THREE.Mesh(new THREE.TorusGeometry(1.25, 0.07, 8, 28), green); lip.rotation.y = Math.PI / 2; lip.position.set(ex - 0.65, ey, ez); g.add(lip);
      const p = new THREE.Group(); p.position.set(ex - 1.0, ey, ez); g.add(p); props.push(p);
      for (let i = 0; i < 3; i++) { const bl = new THREE.Mesh(new THREE.BoxGeometry(0.05, 1.12, 0.2), steel); bl.geometry.translate(0, 0.6, 0); bl.rotation.x = (i * TAU) / 3; p.add(bl); }
      const disc = new THREE.Mesh(new THREE.CircleGeometry(1.15, 24), new THREE.MeshBasicMaterial({ color: 0xcfd6db, transparent: true, opacity: 0.16, side: THREE.DoubleSide, depthWrite: false })); disc.rotation.y = Math.PI / 2; disc.position.set(ex - 1.0, ey, ez); g.add(disc); // the blur of the blades
    }
    // lights: white on the tail, a red beacon under the car and a white strobe on top (the side lights sit forward of the screens)
    const lamp = (col, x, y, z, r) => { const m = new THREE.Mesh(new THREE.SphereGeometry(r || 0.16, 10, 8), new THREE.MeshBasicMaterial({ color: col })); m.position.set(x, y, z); g.add(m); return m; };
    { const NX = BL.PX + BL.PL + 3; lamp(0xff2a2a, NX, 0, -RX(NX) - 0.05); lamp(0x39ff5a, NX, 0, RX(NX) + 0.05); } // red to port, green to starboard, just ahead of the screens
    lamp(0xffffff, -BL.A + 0.1, 0, 0);
    const beacon = lamp(0xff3030, 1, GY - 1.25, 0, 0.2), strobe = lamp(0xffffff, 2, RX(2) + 0.1, 0, 0.2);

    /* the screens: a band 5 m tall and 30 m long on each side, laid on the envelope's surface 12 cm proud of it.
       On the +z side the text runs nose-ward (left to right as you face it); on the -z side the other way. */
    const LW = 192, LH = 32, cv = document.createElement('canvas'); cv.width = LW; cv.height = LH; const cx = cv.getContext('2d');
    const tex = new THREE.CanvasTexture(cv); tex.magFilter = tex.minFilter = THREE.NearestFilter; tex.generateMipmaps = false;
    const band = (xc, half, phC, tall, lift) => { // a strip lying on the envelope each side: centred xc along, its middle phC metres round the hull above the widest line, `tall` metres round it
      const pos = [], uv = [], idx = [], NS = 40, NQ = 6;
      for (const sd of [1, -1]) {
        const b = pos.length / 3;
        for (let i = 0; i <= NS; i++) for (let j = 0; j <= NQ; j++) {
          const u = i / NS, q = j / NQ, x = xc + (sd > 0 ? -1 : 1) * half * (1 - 2 * u), r = RX(x) + lift, ph = (phC + (q - 0.5) * tall) / r;
          pos.push(x, r * Math.sin(ph), sd * r * Math.cos(ph)); uv.push(u, q);
        }
        for (let i = 0; i < NS; i++) for (let j = 0; j < NQ; j++) { const a = b + i * (NQ + 1) + j, c = a + NQ + 1; idx.push(a, c, a + 1, a + 1, c, c + 1); } // (on both sides i runs left to right as you face it, so one winding does)
      }
      const pg = new THREE.BufferGeometry(); pg.setAttribute('position', new THREE.Float32BufferAttribute(pos, 3)); pg.setAttribute('uv', new THREE.Float32BufferAttribute(uv, 2)); pg.setIndex(idx); pg.computeVertexNormals(); return pg;
    };
    const pg = band(BL.PX, BL.PL, -BL.SH / 2, BL.SH, 0.14); // (its top edge on the widest line, the rest below it)
    { // the name, smaller, on the tail section behind each screen
      const draw = (c, w, h) => { c.clearRect(0, 0, w, h); const im = $('logoWord');
        if (im && im.complete && im.naturalWidth > 0) { c.drawImage(im, 8, 6, w - 16, h - 12); c.globalCompositeOperation = 'source-in'; c.fillStyle = '#0f1f4a'; c.fillRect(0, 0, w, h); c.globalCompositeOperation = 'source-over'; }
        else { c.fillStyle = '#15181d'; c.font = 'italic 900 100px Helvetica, Arial, sans-serif'; c.textAlign = 'center'; c.textBaseline = 'middle'; c.fillText('MACSBOOST', w / 2, h / 2, w - 20); } };
      const t = canvasTex(1024, 132, draw); { const im = $('logoWord'); if (im && im.addEventListener) im.addEventListener('load', () => { draw(t.image.getContext('2d'), 1024, 132); t.needsUpdate = true; }); }
      g.add(new THREE.Mesh(band(-19.2, 5.4, 0, 1.39, 0.06), new THREE.MeshStandardMaterial({ map: t, transparent: true, roughness: 0.5, envMapIntensity: 0.4, depthWrite: false })));
    }
    const ledM = new THREE.ShaderMaterial({
      uniforms: { map: { value: tex }, grid: { value: new THREE.Vector2(LW, LH) }, dis: { value: 0 }, gain: { value: 1 } },
      extensions: { derivatives: true },
      vertexShader: 'varying vec2 vUv; void main(){ vUv = uv; gl_Position = projectionMatrix * modelViewMatrix * vec4(position, 1.0); }',
      fragmentShader: `varying vec2 vUv; uniform sampler2D map; uniform vec2 grid; uniform float dis, gain;
        float hsh(vec2 p){ return fract(sin(dot(p, vec2(12.9898, 78.233))) * 43758.5453); }
        void main(){
          vec2 gp = vUv * grid, cell = floor(gp), f = fract(gp) - 0.5;
          vec3 led = texture2D(map, (cell + 0.5) / grid).rgb;
          float h = hsh(cell);
          if (h < dis) led = h > dis - 0.07 ? vec3(1.0, 1.0, 0.8) : vec3(0.0);   // burning out LED by LED, each with a spark
          float w = clamp(max(fwidth(gp.x), fwidth(gp.y)) * 1.3, 0.0, 1.0);    // far away, the dots blend into a glow instead of shimmering
          float spot = mix(smoothstep(0.47, 0.28, length(f)), 0.55, w);
          vec3 c = mix(vec3(0.012, 0.014, 0.016), vec3(0.05, 0.055, 0.06), spot) + led * gain * (spot * 1.5 + 0.12);
          gl_FragColor = vec4(c, 1.0);
        }`,
    });
    const screens = new THREE.Mesh(pg, ledM); g.add(screens);
    g.traverse((m) => { m.frustumCulled = false; });
    const blink = (now) => { beacon.visible = now % 1.5 < 0.18; strobe.visible = (now + 0.6) % 1.1 < 0.07; };

    /* what the screen shows at time t (seconds into the loop) */
    const FACE = '"Sofachrome", "Sofachrome Rg", "Michroma", "Arial Black", "Helvetica Neue", Arial, sans-serif', GREEN = '#74fb4c', YELLOW = '#ffe600';
    let wm = null; // the wordmark, silver, 21 LEDs tall
    const makeWord = () => {
      const im = $('logoWord'); if (!(im && im.complete && im.naturalWidth > 0)) return;
      const h = 21, w = Math.round((h * im.naturalWidth) / im.naturalHeight), k = document.createElement('canvas'); k.width = w; k.height = h; const x = k.getContext('2d');
      x.drawImage(im, 0, 0, w, h); x.globalCompositeOperation = 'source-in';
      const gr = x.createLinearGradient(0, 0, 0, h); gr.addColorStop(0, '#ffffff'); gr.addColorStop(0.45, '#dfe6ea'); gr.addColorStop(0.55, '#9fb0bb'); gr.addColorStop(1, '#ffffff'); x.fillStyle = gr; x.fillRect(0, 0, w, h);
      wm = k;
    };
    makeWord(); { const im = $('logoWord'); if (im && im.addEventListener) im.addEventListener('load', makeWord); }
    const say = (t, x, y, px, col, max, align) => { cx.font = 'italic 400 ' + px + 'px ' + FACE; cx.fillStyle = col; cx.textAlign = align || 'center'; cx.textBaseline = 'middle'; if (max) cx.fillText(t, x, y, max); else cx.fillText(t, x, y); };
    const word = (x, y) => { if (wm) { cx.save(); cx.shadowColor = 'rgba(116,251,76,.7)'; cx.shadowBlur = 1.5; cx.drawImage(wm, Math.round(x - wm.width / 2), Math.round(y - wm.height / 2)); cx.restore(); } else say('MACSBOOST', x, y, 19, '#ffffff', 176); };
    const ue = (y) => say('ULTIMATE ENERGY', LW / 2, y, 16, YELLOW, 184);
    let rtW = 0;
    const ease = (u) => { u = clamp(u, 0, 1); return u * u * (3 - 2 * u); };
    const tw = CORE.mulberry32(5150);
    const lights = (t, col) => { const ph = Math.floor(t * 14); cx.fillStyle = col;
      for (let i = 0; i < LW; i += 2) if (((i >> 1) + ph) % 4 === 0) { cx.fillRect(i, 0, 1, 1); cx.fillRect(LW - 1 - i, LH - 1, 1, 1); }
      for (let j = 0; j < LH; j += 2) if (((j >> 1) + ph) % 4 === 0) { cx.fillRect(0, LH - 1 - j, 1, 1); cx.fillRect(LW - 1, j, 1, 1); } };
    function paint(t, now) {
      cx.clearRect(0, 0, LW, LH); let dis = 0, gain = 1;
      if (MQ.hold) { // the winner's name, held on the screen after his celebration: it rolls up with a flash and stays, lights running round it (a long one scrolls through, over and over)
        const el = now - MQ.holdT; cx.font = 'italic 400 20px ' + FACE; const w = cx.measureText(MQ.hold).width;
        if (w <= LW - 12) { const e = ease(el / 0.3); say(MQ.hold, LW / 2, LH / 2 + 1 + (1 - e) * LH, 20, GREEN); const b = (el - 0.3) % 1.6; if (el > 0.3 && b < 0.3) gain = 1 + 1.3 * (1 - b / 0.3); }
        else say(MQ.hold, LW - ((el * 80) % (LW + w + 30)), LH / 2 + 1, 20, GREEN, 0, 'left');
        lights(now, YELLOW); ledM.uniforms.dis.value = 0; ledM.uniforms.gain.value = gain; tex.needsUpdate = true; return;
      }
      if (!MQ.cur && MQ.q.length) { MQ.cur = MQ.q.shift(); MQ.cur.t0 = now; cx.font = 'italic 400 20px ' + FACE; MQ.cur.w = cx.measureText(MQ.cur.text).width; }
      if (MQ.cur) { // a line of commentary
        const m = MQ.cur, el = now - m.t0, fits = m.w <= LW - 12; let done = false;
        if (fits) { const e = ease(el / 0.25); say(m.text, LW / 2, LH / 2 + 1 + (1 - e) * LH, 20, m.col); if (el < 0.5) gain = 1 + 1.2 * Math.max(0, 1 - (el - 0.25) / 0.25) * (el > 0.25 ? 1 : 0); if (el > 2.1) dis = ((el - 2.1) / 0.4) * 1.08; done = el > 2.5; }
        else { const x = LW - el * 80; say(m.text, x, LH / 2 + 1, 20, m.col, 0, 'left'); done = x < -m.w - 4; }
        lights(now, m.col);
        if (done) { MQ.cur = null; MQ.st = null; if (!MQ.q.length) MQ.t0 = now - 4.1; } // (back to the loop at its scrolling line)
        ledM.uniforms.dis.value = dis; ledM.uniforms.gain.value = gain; tex.needsUpdate = true; return;
      }
      if (t < 4.1 || !MQ.st) MQ.st = MQ.scroll();
      const RT = MQ.st;
      if (t < 0) { // waiting: a few LEDs twinkle green
        cx.fillStyle = GREEN; for (let i = 0; i < 26; i++) { const x = Math.floor(tw() * LW), y = Math.floor(tw() * LH); cx.globalAlpha = 0.25 + 0.5 * tw(); cx.fillRect(x, y, 1, 1); } cx.globalAlpha = 1;
      } else if (t < 2.0) { // MACSBOOST slides in from the right and settles, then a shine runs across it
        const e = 1 - Math.pow(1 - clamp(t / 0.7, 0, 1), 3); word(LW / 2 + (1 - e) * LW * 1.15, LH / 2);
        if (t > 0.85 && t < 1.55) { const u = (t - 0.85) / 0.7, x0 = -40 + u * (LW + 80); cx.save(); cx.globalCompositeOperation = 'source-atop'; const gr = cx.createLinearGradient(x0 - 14, 0, x0 + 14, 0); gr.addColorStop(0, 'rgba(255,255,255,0)'); gr.addColorStop(0.5, 'rgba(255,255,230,1)'); gr.addColorStop(1, 'rgba(255,255,255,0)'); cx.fillStyle = gr; cx.fillRect(0, 0, LW, LH); cx.restore(); }
      } else if (t < 2.4) { const e = ease((t - 2.0) / 0.4); word(LW / 2, LH / 2 - e * LH); ue(LH / 2 + (1 - e) * LH); } // roll up
      else if (t < 3.6) { ue(LH / 2); gain = 1 + 1.4 * Math.max(0, 1 - (t - 2.4) / 0.3); } // arrives with a flash
      else if (t < 4.1) { ue(LH / 2); dis = ((t - 3.6) / 0.5) * 1.08; } // burns out in sparks
      else if (t < 8.6) { // RACERS TO THE LINE scrolls through, with running lights round the edge
        cx.font = 'italic 400 20px ' + FACE; rtW = cx.measureText(RT).width;
        const x = LW - ((t - 4.1) / 4.5) * (LW + rtW + 8);
        say(RT, x, LH / 2 + 1, 20, GREEN, 0, 'left');
        lights(t, YELLOW);
      } else { // a green bar wipes across, leaving a fading trail
        const x = ((t - 8.6) / (BL.SEQ - 8.6)) * (LW + 40) - 20, gr = cx.createLinearGradient(x - 40, 0, x, 0);
        gr.addColorStop(0, 'rgba(116,251,76,0)'); gr.addColorStop(1, 'rgba(116,251,76,0.85)'); cx.fillStyle = gr; cx.fillRect(x - 40, 0, 40, LH); cx.fillStyle = '#e9ffd9'; cx.fillRect(x, 0, 3, LH);
      }
      ledM.uniforms.dis.value = dis; ledM.uniforms.gain.value = gain; tex.needsUpdate = true;
    }

    /* where it is: a circle that passes through the spot up the start straight, heading across it */
    const _o = {}, P0 = new V3(), C = new V3(), N = new V3(), D = new V3(), H = new V3(), S = new V3();
    let forRace = null, lastPaint = -1;
    function place(t) {
      if (forRace !== race) {
        forRace = race; const c = race.course; let x0 = 1e9, x1 = -1e9, y0 = 1e9, y1 = -1e9;
        for (let i = 0; i < c.n; i++) { x0 = Math.min(x0, c.X[i]); x1 = Math.max(x1, c.X[i]); y0 = Math.min(y0, c.Y[i]); y1 = Math.max(y1, c.Y[i]); }
        const mid = to3((x0 + x1) / 2, (y0 + y1) / 2, 0);
        P0.copy(gate.c).addScaledVector(gate.f, BL.AHEAD); P0.y = BL.ALT; D.copy(gate.l).setY(0).normalize();
        N.copy(gate.f).setY(0).normalize(); const a = P0.clone().addScaledVector(N, BL.R), b = P0.clone().addScaledVector(N, -BL.R);
        if (b.distanceToSquared(mid) < a.distanceToSquared(mid)) N.negate();
        C.copy(P0).addScaledVector(N, BL.R);
      }
      const th = (BL.V / BL.R) * t, cs = Math.cos(th), sn = Math.sin(th);
      g.position.copy(C).addScaledVector(N, -BL.R * cs).addScaledVector(D, BL.R * sn); g.position.y = BL.ALT + 0.6 * Math.sin(t * 0.21);
      H.copy(N).multiplyScalar(sn).addScaledVector(D, cs).normalize();
      g.rotation.set(0, Math.atan2(-H.z, H.x), 0.025 * Math.sin(t * 0.17), 'YXZ');
      S.set(-H.z, 0, H.x); // the +z side's outward normal
    }
    return {
      g, S, H,
      update(now, dt) {
        if (!race || !gate) return;
        place(race.t); MQ.frame(now, dt);
        for (const p of props) p.rotation.x += dt * 40; blink(now);
        if (now - lastPaint > 1 / 30 || now < lastPaint) { lastPaint = now; const t = now - MQ.t0; paint(t < 0 ? -1 : t % BL.SEQ, now); }
      },
      // the middle of whichever screen faces a point
      screenFacing(p, out) { const sd = (p.x - g.position.x) * S.x + (p.z - g.position.z) * S.z >= 0 ? 1 : -1; const r = RX(BL.PX) + 0.15, ph = -BL.SH / 2 / r; out.copy(g.position).addScaledVector(H, BL.PX).addScaledVector(S, sd * r * Math.cos(ph)); out.y += r * Math.sin(ph); return out; },
    };
  })();
  function updateBlimp(now, dt) { blimp.update(now, dt); }
  // the first part of the countdown is the blimp's (solo races and races watched, which have the longer count; not multiplayer)
  const isOpening = () => !!race && race.phase === 'grid' && race.gridDur >= 9 && race.t < race.gridDur - 2.8 && !SHORE_CAM;
  // the vertical field of view that makes the screen fill `share` of the picture's width from `dist` metres
  const fitFov = (dist, share) => { const hf = (2 * Math.atan(BL.PL / Math.max(dist, 1))) / share; return clamp((2 * Math.atan(Math.tan(hf / 2) / Math.max(camera.aspect, 0.3)) * 180) / Math.PI, 6, 60); };
  const _bp = new V3(), _bq = new V3(), _br = new V3(), _bs = new V3();
  /* 'opening': behind the riders on the line, up to the screen as MACSBOOST comes on, and back down as RACERS TO THE LINE starts */
  function openingShot(sh, now, el, des, dlook) {
    if (!sh.mq) { sh.mq = 1; MQ.t0 = now + 1.2; MQ.q.length = 0; MQ.cur = null; }
    const len = race.gridDur - 2.8, inn = ease3((el - 0.5) / 1.3), out = ease3((el - (len - 1.6)) / 1.4), z = inn * (1 - out);
    const wideC = _bp.copy(gate.c).addScaledVector(gate.f, -13).addScaledVector(gate.l, 1.8); wideC.y = 1.5;
    const tightC = _bq.copy(gate.c).addScaledVector(gate.f, -6); tightC.y = 3.5;
    des.copy(wideC).lerp(tightC, z);
    const scr = blimp.screenFacing(des, _br), skis = _bs.copy(gate.c).addScaledVector(gate.f, 2); skis.y = 0.8;
    const wideL = skis.clone().lerp(scr, 0.42);
    dlook.copy(wideL).lerp(scr, z);
    return lerp(50, fitFov(des.distanceTo(scr), 0.78), z);
  }
  /* 'marquee': from a helicopter off the blimp's side (the one toward the sea, so the beach is behind it), drifting along */
  function marqueeShot(sh, now, el, des, dlook) {
    if (!sh.mq) { sh.mq = 1; if (race.order.length && !race.order[0].dnf) { MQ.q.length = 0; MQ.cur = null; MQ.hold = mqName(race.order[0].i) + ' WINS!'; MQ.holdT = now + 0.5; } } // (after a race: the winner's name)
    const S = blimp.S, sd = S.z >= 0 ? 1 : -1, P = blimp.g.position;
    des.copy(P).addScaledVector(S, sd * 78).addScaledVector(blimp.H, 14 * Math.sin(el * 0.09) - 6); des.y = BL.ALT - 9;
    blimp.screenFacing(des, dlook);
    return fitFov(des.distanceTo(dlook), 0.74);
  }
  function ease3(u) { u = clamp(u, 0, 1); return u * u * (3 - 2 * u); }
  // the director stays with the winner over the line and through his whole celebration, then cuts to the blimp, which has his name up
  const marqueeAfter = () => 13; // (the celebration runs to 12 s; a beat on the winner, then the blimp)
