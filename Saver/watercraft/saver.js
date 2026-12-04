  /* =====================================================================================================
     BOOSTBAR WATERCRAFT RACING SCREEN SAVER: its options, the race, the scoreboard and the main loop.
     In place of the game's app layer: three SI riders race, nobody steers, there is no sound, menu or network.
     It runs two ways. In a page (Windows, BoostBar's Preview window, a browser) three.js draws it. In the macOS screen
     saver it runs in JavaScriptCore with no page: Saver/watercraft/native.js stands in for the page, and SceneKit draws
     the scene this builds (Saver/native/WaterRace.swift).
     ===================================================================================================== */
  const NATIVE = !!window.__NATIVE;
  // what the renderer and the game's app parts ask of the game's own state: here nobody is racing, everyone watches
  const G = { me: -1, mode: 'attract', names: [null, null, null] };
  const playCam = () => false;
  const myName = (i) => RACERS[IDS[i]].name;
  const FALL_SHOW = 0;
  let fallShown = -99;

  /* ---------- options ----------
     A screen saver host sets SAVER_CONFIG = { winner, celebration, camera, follow, water, santa, board, captions } from
     BoostBar's settings (the macOS saver passes the same to JR.init). On its own in a browser the page keeps its own,
     edited in the gear panel. */
  const HOSTED = !!window.SAVER_CONFIG || NATIVE;
  const WATERS = [['mayhem', 'Mayhem (12 ft surf)'], ['surf', 'Surf (5 ft)'], ['flat', 'Flat'], ['random', 'Random']];
  const WATER_FT = { flat: 0, surf: 5, mayhem: 12 };
  const SANTAS = [['auto', 'Auto (in December)'], ['on', 'On']]; // the riders' Santa hats (game/santa.js)
  const WINNERS = [['random', 'Random (a fair race)'], ['16', 'Skeeter (#16) always wins'], ['8', 'Skison (#8) always wins'], ['3', 'Jorge (#3) always wins']];
  const CELEB_NAMES = [['random', 'Random'], ['shake', 'Stand and shake arms'], ['bow', 'Take a bow'], ['bow2', 'Formal bow, one arm up'], ['backflip', 'Backflip off the seat'], ['dab', 'Dab'],
    ['cart', 'Shopping cart dance'], ['mower', 'Lawn mower'], ['sprinkler', 'Sprinkler'], ['crane', 'Crane kick']];
  const FOLLOWS = [['leader', 'Race leader'], ['16', 'Skeeter (#16)'], ['8', 'Skison (#8)'], ['3', 'Jorge (#3)']];
  function configure(c) {
    if (!c) return;
    for (const [k, f] of [['camera', 'camera'], ['follow', 'follow'], ['winner', 'winner'], ['celebration', 'celeb'], ['water', 'water'], ['santa', 'santa']]) if (c[k] != null) S[f] = String(c[k]);
    if (c.board != null) S.board = !!c.board;
    if (c.captions != null) S.caption = !!c.captions;
  }
  function sanitize() { // anything unknown falls back to its default
    if (!CAMS.some((c) => c[0] === S.camera)) S.camera = 'director';
    S.follow = String(S.follow); S.winner = String(S.winner);
    if (S.follow !== 'leader' && !IDS.includes(+S.follow)) S.follow = 'leader';
    if (S.winner !== 'random' && !IDS.includes(+S.winner)) S.winner = 'random';
    if (S.celeb !== 'random' && !CELEBS.includes(S.celeb)) S.celeb = 'random';
    if (!WATERS.some((w) => w[0] === S.water)) S.water = 'mayhem';
    if (S.santa !== 'on') S.santa = 'auto';
    if (HOSTED || !/[?&]santa\b/.test(String(window.location.search || ''))) SANTA.mode = S.santa; // (in a browser, ?santa=on or off still decides)
    SANTA.at = -1e9;
  }
  if (window.SAVER_CONFIG) configure(window.SAVER_CONFIG);
  else if (!NATIVE) try { Object.assign(S, JSON.parse(localStorage.getItem('boostbar-watercraft') || '{}')); } catch (e) {}
  sanitize();
  const saveS = () => { if (HOSTED) return; try { localStorage.setItem('boostbar-watercraft', JSON.stringify(S)); } catch (e) {} };

  /* ---------- what happens in the race, drawn: buoys shoved, water thrown up, the blimp's commentary ---------- */
  function shoveBuoy(e, w) { // squash it, rock it and push it away from the ski (e.ux, e.uy point from the buoy to the ski), and spin it the way the ski is passing
    const m = buoyMeshes[e.b]; if (!m) return; const u = m.userData;
    u.sv = (u.sv || 0) + 5.5 * e.f * w; u.tz = e.ux * 0.55; u.tx = e.uy * 0.55;
    u.ovx = (u.ovx || 0) - e.ux * 2.6 * e.f * w; u.ovz = (u.ovz || 0) + e.uy * 2.6 * e.f * w;
    if (u.sp !== undefined) u.sp = clamp(u.sp + e.sp * 0.3 * (w < 1 ? 0.6 : 1), -7, 7);
  }
  function handleEvents() {
    for (const e of race.events) {
      MQ.event(e);
      if (e.type === 'buoy') shoveBuoy(e, 1);
      else if (e.type === 'brush') shoveBuoy(e, 0.45);
      else if (e.type === 'faceplant') for (let n = 0; n < 50; n++) { const a = Math.random() * TAU, o = 0.6 + Math.random() * 1.6; emit(e.x + Math.cos(a) * 0.3, (race.surf ? race.surf.bed(e.x, e.y) : 0) + 0.1, -e.y + Math.sin(a) * 0.3, Math.cos(a) * o, 1 + Math.random() * 2, Math.sin(a) * o, 0.5 + Math.random() * 0.5, 0.06 + Math.random() * 0.08); }
      else if (e.type === 'splash') for (let n = 0; n < 160; n++) { const a = Math.random() * TAU, o = 1 + Math.random() * 3.5; emit(e.x + Math.cos(a) * 0.3, 0.1, -e.y + Math.sin(a) * 0.3, Math.cos(a) * o, 2 + Math.random() * 5, Math.sin(a) * o, 0.6 + Math.random() * 0.8, 0.06 + Math.random() * 0.1); }
      else if (e.type === 'land' && racers[e.i] && e.f > 0.1) { // the hull comes down: water thrown out from both sides along its length, more for a harder landing
        const r = racers[e.i], n = Math.round(30 + 260 * e.f);
        for (let q = 0; q < n; q++) {
          const sd = Math.random() < 0.5 ? -1 : 1, fz = (Math.random() - 0.5) * 2.6, o = (1.5 + Math.random() * 4.5) * (0.4 + e.f), fw = (Math.random() - 0.3) * 2;
          emit(r.pos.x + r.fwd.x * fz + r.left.x * sd * 0.45, 0.1, r.pos.z + r.fwd.z * fz + r.left.z * sd * 0.45,
            r.vel.x * 0.5 + r.left.x * sd * o + r.fwd.x * fw, (1.5 + Math.random() * 5) * (0.4 + e.f), r.vel.z * 0.5 + r.left.z * sd * o + r.fwd.z * fw, 0.45 + Math.random() * 0.7, 0.05 + Math.random() * 0.1);
        }
      }
    }
    race.events.length = 0;
  }

  /* ---------- scoreboard ---------- */
  const fmt = (t) => { const m = Math.floor(t / 60), s = t - m * 60; return m + ':' + (s < 10 ? '0' : '') + s.toFixed(1); };
  const hud = { board: true, lap: '', clock: '', rows: [], win: null, cap: '', capOn: false, water: '' }; // what the scoreboard shows, whoever draws it
  let hudT = 0, hudSerial = 0, hudKey = '';
  function updateHud(dt) {
    hudT -= dt; if (hudT > 0) return; hudT = 0.12;
    const R = race, rk = R.ranked(), lead = rk[0], last = R.order[R.order.length - 1];
    hud.board = S.board; hud.capOn = S.caption; hud.cap = $('cap').textContent || '';
    hud.lap = R.phase === 'grid' ? 'ON THE LINE' : R.phase === 'done' ? 'FINAL' : 'LAP ' + leader().lap + ' / ' + R.laps;
    hud.clock = R.phase === 'grid' ? fmt(0) : fmt(R.phase === 'done' && last && !last.dnf ? last.ft : R.raceT);
    hud.rows = rk.map((k, i) => {
      const behind = R.left(k) - (lead.fin ? 0 : R.left(lead));
      return { id: k.id, name: RACERS[k.id].name.toUpperCase(), chip: RACERS[k.id].chip, hs: R.holeshot === k,
        gap: R.phase === 'grid' ? '' : k.fin ? (k.dnf ? 'DNF' : fmt(k.ft)) : i === 0 ? 'LEADER' : behind > R.course.L * 0.9 ? '+' + Math.round(behind / R.course.L) + ' LAP' : '+' + (behind / Math.max(k.v, 9)).toFixed(1) };
    });
    const w1 = R.order[0];
    hud.win = w1 && !w1.dnf ? { id: w1.id, name: RACERS[w1.id].name.toUpperCase(), chip: RACERS[w1.id].chip, sub: `${fmt(w1.ft)} · ${R.course.nB} buoys · ${R.laps} laps` } : null;
    if (NATIVE) { const key = JSON.stringify(hud); if (key !== hudKey) { hudKey = key; hudSerial++; } return; }
    $('board').style.display = hud.board ? 'block' : 'none'; $('cap').style.display = hud.capOn ? 'block' : 'none';
    $('lap').textContent = hud.lap; $('clock').textContent = hud.clock;
    $('rows').innerHTML = hud.rows.map((r, i) =>
      `<div class="row"><span class="pos">${i + 1}</span><span class="chip" style="background:${r.chip[0]};color:${r.chip[1]}">${r.id}</span><span class="nm">${r.name}${r.hs ? ' <b class="hs" title="Holeshot">HS</b>' : ''}</span><span class="gap">${r.gap}</span></div>`).join('');
    const w = $('win');
    if (hud.win) { const c = hud.win.chip; w.innerHTML = `<span class="chip big" style="background:${c[0]};color:${c[1]}">${hud.win.id}</span> ${hud.win.name} WINS <small>${hud.win.sub}</small>`; w.classList.add('on'); }
    else w.classList.remove('on');
  }

  /* ---------- race lifecycle ----------
     A race is decided by its seed and its water alone, because it always moves on in fixed 1/120 s steps. So for
     "always wins", races are run to the flag ahead of time, a slice per frame during the race before, until one turns
     up that the chosen rider wins; that seed is the next race. */
  const STEP = 1 / 120, OPEN_GRID = 11; // (the countdown: 11 s, the first 8 of them on the blimp)
  const rand32 = () => (Math.random() * 4294967296) >>> 0;
  const raceOpts = (ft) => ({ ctrl: ['ai', 'ai', 'ai'], diff: 2, gridDur: OPEN_GRID, surf: ft });
  const pickWater = () => (S.water === 'random' ? [0, 5, 12][Math.floor(Math.random() * 3)] : WATER_FT[S.water]);
  const now_ms = () => (typeof performance !== 'undefined' && performance.now ? performance.now() : Date.now());
  let finder = null; // { want, ft, seed, race, found }
  function findWinner(budgetMs) { // run candidate races; true once one the chosen rider wins is in hand
    const f = finder; if (!f || f.found !== null) return true;
    const t0 = now_ms();
    while (now_ms() - t0 < budgetMs) {
      if (!f.race) { f.seed = rand32(); f.race = new GAME.Race(f.seed, IDS, raceOpts(f.ft)); f.race.events = []; }
      for (let i = 0; i < 120 && !f.race.order.length && f.race.t < 900; i++) { f.race.step(STEP); f.race.events.length = 0; }
      if (f.race.order.length || f.race.t >= 900) {
        const w = f.race.order[0];
        if (w && !w.dnf && w.id === f.want) { f.found = f.seed; f.race = null; return true; }
        f.race = null;
      }
    }
    return false;
  }
  function wantFinder() { // a finder for the current choices, made when needed
    if (S.winner === 'random') { finder = null; return; }
    const want = +S.winner, ft = S.water === 'random' ? (finder && finder.want === want ? finder.ft : pickWater()) : WATER_FT[S.water];
    if (!finder || finder.want !== want || finder.ft !== ft) finder = { want, ft, seed: 0, race: null, found: null };
  }
  /* the Mac saver searches on a thread of its own (WaterRace.swift's seed finder runs finder.js) and keeps seeds in hand */
  const nativeSeed = (want, ft, peek) => (NATIVE && typeof window.__nativeSeed === 'function' ? window.__nativeSeed(want, ft, !!peek) : -1);
  const nativeWaters = () => (S.water === 'random' ? [0, 5, 12].sort(() => Math.random() - 0.5) : [WATER_FT[S.water]]); // (random water: whichever has a race in hand)
  function nextRace() { // the seed and water for the next race
    if (S.winner === 'random') return { seed: rand32(), ft: pickWater() };
    if (NATIVE) { // none in hand yet (the first run with this choice): line up on any course and hold the start until one is
      const want = +S.winner, fts = nativeWaters();
      for (const ft of fts) { const seed = nativeSeed(want, ft); if (seed >= 0) return { seed, ft }; }
      return { seed: rand32(), ft: fts[0], hold: { want } };
    }
    wantFinder();
    for (let i = 0; i < 200 && !findWinner(50); i++); // normally found already, during the race before
    const o = { seed: finder.found === null ? rand32() : finder.found, ft: finder.ft };
    finder = null;
    return o;
  }
  let fading = 0, fadeV = 1, ff = false, lastCeleb = '', racesRun = 0;
  function newRace(o) {
    o = o || nextRace();
    useRacers(3);
    race = new GAME.Race(o.seed, IDS, raceOpts(o.ft));
    race.hold = o.hold || null;
    for (const k of race.skis) { k.px = k.x; k.py = k.y; k.pth = k.th; k.pz = k.z; }
    let cb; do cb = CELEBS[Math.floor(Math.random() * CELEBS.length)]; while (cb === lastCeleb && Math.random() < 0.8);
    race.celeb = lastCeleb = cb; racers.forEach(endFall);
    buildCourse();
    racers.forEach((r) => { r.trail.length = 0; r.lean = r.pitch = r.steer = 0; r.look = null; r.lookCool = 0; });
    pLife.fill(0); ff = false; shot = null; lastTypes = []; hudT = 0;
    if (!NATIVE && racesRun++) betweenRaces();
  }
  function restart() { if (!fading) fading = 0.0001; }
  function stepRace() {
    if (race.hold && race.phase === 'grid' && race.t >= race.gridDur - 2.6) return; // (held on the line, before the engines rev)
    for (const k of race.skis) { k.px = k.x; k.py = k.y; k.pth = k.th; k.pz = k.z; }
    race.step(STEP);
    handleEvents();
  }

  /* Each ski is drawn part-way between its last two steps, by however much of a step the frame has left over: drawn
     as stepped, the skis would lurch fore and aft against the smoothly moving camera on anything but an even 60 Hz. */
  const drawn = [];
  function toDrawn(part) {
    race.skis.forEach((k, i) => {
      const d = drawn[i] || (drawn[i] = {}); d.x = k.x; d.y = k.y; d.th = k.th; d.z = k.z;
      let dth = k.th - k.pth; while (dth > Math.PI) dth -= TAU; while (dth < -Math.PI) dth += TAU;
      k.x = k.px + (k.x - k.px) * part; k.y = k.py + (k.y - k.py) * part; k.th = k.pth + dth * part;
      if (k.z !== undefined && k.pz !== undefined) k.z = k.pz + (k.z - k.pz) * part;
    });
  }
  function fromDrawn() { race.skis.forEach((k, i) => { const d = drawn[i]; k.x = d.x; k.y = d.y; k.th = d.th; k.z = d.z; }); }

  let now = 0, accT = 0;
  function tick(dt) {
    now += dt;
    accT += dt * (ff ? 8 : 1); while (accT >= STEP) { stepRace(); accT -= STEP; }
    if (race.phase === 'done' && race.order[0].cel > 13 + 5.5 && !fading) restart(); // the winner's celebration, then the blimp with his name up
    if (fading) { // fade to black, swap in the next race, fade back
      const was = fading; fading += dt;
      fadeV = fading < 0.5 ? fading / 0.5 : Math.max(0, 1 - (fading - 0.7) / 0.6);
      if (was < 0.6 && fading >= 0.6) newRace();
      if (fading > 1.3) { fading = 0; fadeV = 0; }
    }
    if (NATIVE) { // a race this winner takes came in while the riders were held on the line: fade, and start again on it
      if (race.hold && !fading && nativeWaters().some((ft) => nativeSeed(race.hold.want, ft, true) >= 0)) restart();
    } else if (S.winner !== 'random' && race.phase !== 'grid') { wantFinder(); findWinner(2.5); } // line up the next race this winner takes, a little each frame
    else if (S.winner === 'random') finder = null;
    toDrawn(accT / STEP);
    updateBand(); updateRacers(dt, now); updateBlimp(now, dt); stepParticles(dt); updateCamera(now, dt); updateHud(dt);
    waterU.t.value = skyMat.uniforms.t.value = now; waterU.cam.value.copy(camera.position); seaFrame();
    sky.position.copy(camera.position);
    fromDrawn();
  }
  function start() { newRace(); fading = 0.7; fadeV = 1; } // fades in from black

  /* ---------- the gear panel (a browser on its own; hosted, BoostBar's settings hold the options) ---------- */
  let idleT = 0;
  if (!NATIVE) {
    if (HOSTED) { $('gear').style.display = 'none'; $('panel').style.display = 'none'; }
    else {
      const fill = (id, list) => { const s = $(id); list.forEach(([v, n]) => s.add(new Option(n, v))); return s; };
      const selCam = fill('selCam', CAMS), selFol = fill('selFol', FOLLOWS), selWin = fill('selWin', WINNERS), selCel = fill('selCel', CELEB_NAMES), selWat = fill('selWat', WATERS), selSan = fill('selSan', SANTAS);
      const syncUI = () => { selCam.value = S.camera; selFol.value = S.follow; selWin.value = S.winner; selCel.value = S.celeb; selWat.value = S.water; selSan.value = S.santa; $('chkBoard').checked = S.board; $('chkCap').checked = S.caption; };
      syncUI();
      selCam.onchange = () => { S.camera = selCam.value; saveS(); };
      selFol.onchange = () => { S.follow = selFol.value; saveS(); };
      selWin.onchange = () => { S.winner = selWin.value; saveS(); };
      selCel.onchange = () => { S.celeb = selCel.value; saveS(); };
      selWat.onchange = () => { S.water = selWat.value; saveS(); restart(); };
      selSan.onchange = () => { S.santa = selSan.value; saveS(); SANTA.mode = S.santa; SANTA.at = -1e9; };
      $('chkBoard').onchange = () => { S.board = $('chkBoard').checked; saveS(); hudT = 0; };
      $('chkCap').onchange = () => { S.caption = $('chkCap').checked; saveS(); hudT = 0; };
      $('btnNew').onclick = () => restart();
      $('gear').onclick = () => $('panel').classList.toggle('open');
      window.addEventListener('keydown', (e) => {
        const k = e.key.toLowerCase(), next = (list, v) => list[(list.findIndex((c) => c[0] === v) + 1) % list.length][0];
        if (k === 'c') S.camera = next(CAMS, S.camera);
        else if (k === 'd') S.camera = 'director';
        else if (k === 'l') S.follow = 'leader';
        else if (k === '1') S.follow = '16'; else if (k === '2') S.follow = '8'; else if (k === '3') S.follow = '3';
        else if (k === 'b') S.board = !S.board; else if (k === 'n') restart(); else if (k === 'f') { ff = !ff; return; }
        else if (k === 'p') { if (race.phase === 'race' && !race.order.length) race.dist = Math.min(race.dist, leader().s + 14); return; }
        else if (k === 'v') S.celeb = next(CELEB_NAMES, S.celeb); else if (k === 'w') S.winner = next(WINNERS, S.winner);
        else if (k === 'h') { S.water = next(WATERS, S.water); restart(); } else return;
        saveS(); syncUI(); hudT = 0;
      });
      const wake = () => { idleT = 0; document.body.classList.add('active'); };
      ['mousemove', 'pointerdown', 'keydown', 'touchstart'].forEach((e) => window.addEventListener(e, wake, { passive: true }));
    }
  }

  /* ---------- the macOS saver: no page, the scene is handed to SceneKit (native.js) ---------- */
  if (NATIVE) {
    window.__saver = {
      S, configure, sanitize, start, tick, scene, camera, waterU, SEA, skyMat, water, seaSand, foamMat, wakeWater, pMat, racers, buildRacers, makeTrail, makeJet, allRacers,
      pPos, pA, pS, NP, get race() { return race; }, get now() { return now; }, get fade() { return fadeV; }, get shot() { return shot; },
      hud: () => hudKey, get hudSerial() { return hudSerial; },
      state: () => JSON.stringify({ held: !!race.hold, phase: race.phase, t: race.raceT, seed: race.seed, surf: race.surf ? race.surf.p.height : 0, laps: race.laps, order: race.order.map((k) => k.id),
        celeb: CELEBS.includes(S.celeb) ? S.celeb : race.celeb, shot: shot && shot.type, fallen: race.skis.filter((k) => k.fall).length, S }),
      skip(sec) { for (let i = 0; i < sec * 120; i++) stepRace(); },
      finish() { if (race.phase === 'race' && !race.order.length) race.dist = Math.min(race.dist, leader().s + 14); },
    };
    return;
  }

  /* ---------- the page ---------- */
  function resize() {
    const w = window.innerWidth, h = window.innerHeight;
    renderer.setSize(w, h, false); camera.aspect = w / h; camera.updateProjectionMatrix();
  }
  window.addEventListener('resize', resize);
  const clock = new THREE.Clock();
  /* Keeping up. The water is worked out for every pixel, so a big window on modest graphics can drop frames, most of
     all in the close, low shots. When the frame rate sags the picture is drawn at a lower resolution (and stretched to
     fit). Each change of resolution is itself a small hitch, so it only ever goes back up between races, while the
     screen is black, and only after a race that never sagged. If a step down buys nothing, the slowness isn't the
     pixels (a 30 Hz display, a throttled window): the resolution is put back and left alone. */
  const PR_MAX = Math.min(devicePixelRatio || 1, 1.75), PR_MIN = 0.5;
  const pace = { pr: PR_MAX, ceil: PR_MAX, fps: 0, low: 99, t: 0, n: 0, warm: 3, before: null, noGain: 0, on: true };
  function setPR(v) { pace.pr = v; renderer.setPixelRatio(v); resize(); }
  function keepUp(raw) { // raw: the real time since the last frame
    if (raw > 0.5) { pace.t = pace.n = 0; return; } // a hitch or a hidden window says nothing about the pace
    pace.t += raw; pace.n++;
    if (pace.t < 1) return;
    const fps = (pace.fps = pace.n / pace.t); pace.t = pace.n = 0;
    if (pace.warm > 0) { pace.warm--; return; } // the first seconds include loading
    if (fading) return;
    pace.low = Math.min(pace.low, fps);
    if (!pace.on) return;
    if (pace.before) { // the second after a step down: did it help?
      const b = pace.before; pace.before = null;
      if (fps < b.fps * 1.06) { if (++pace.noGain >= 2) { pace.on = false; setPR(PR_MAX); return; } } else pace.noGain = 0;
    }
    if (fps < 48 && pace.pr > PR_MIN) {
      pace.before = { fps }; pace.ceil = pace.pr * 0.96;
      setPR(Math.max(PR_MIN, pace.pr * clamp(Math.sqrt(fps / 58), 0.7, 0.9)));
    }
  }
  function betweenRaces() { // called while the screen is black
    if (pace.on && pace.low >= 57 && pace.pr < pace.ceil - 0.01) setPR(Math.min(pace.ceil, pace.pr * 1.1));
    pace.low = 99;
  }
  function frame() {
    requestAnimationFrame(frame);
    const raw = clock.getDelta(), dt = Math.min(raw, 0.05);
    keepUp(raw);
    tick(dt);
    $('fade').style.opacity = fadeV;
    pMat.uniforms.sc.value = renderer.domElement.height / (2 * Math.tan((camera.fov * Math.PI) / 360));
    toDrawn(accT / STEP); TROUGH(); fromDrawn();
    if (!HOSTED) { idleT += dt; if (idleT > 3 && !$('panel').classList.contains('open')) document.body.classList.remove('active'); }
    renderer.render(scene, camera);
  }
  buildRacers().then(() => {
    allRacers.forEach(makeTrail); allRacers.forEach(makeJet); useRacers(3); resize(); start();
    const ld = $('loading'); if (ld) ld.remove();
    frame();
    window.__jr = { get race() { return race; }, S, racers, GAME, pace, get shot() { return shot; }, skip(sec) { for (let i = 0; i < sec * 120; i++) stepRace(); }, restart };
  }).catch((e) => fail(e.message || String(e)));
})();
