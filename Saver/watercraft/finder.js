/* The macOS saver's background search for races the chosen rider wins (Saver/native/WaterRace.swift runs this in a
   JavaScriptCore context of its own, on a thread of its own). It is saver.js's findWinner() over the same race code,
   with the same race set-up, so a seed found here gives the same race there: JavaScriptCore runs both, and its maths
   is the same on one Mac. tools/build_watercraft.py puts the race code (surf.js, core.js) in front of this. */
(function (G) {
  'use strict';
  const IDS = [16, 8, 3], OPEN_GRID = 11;
  const raceOpts = (ft) => ({ ctrl: ['ai', 'ai', 'ai'], diff: 2, gridDur: OPEN_GRID, surf: ft }); // (as saver.js has it)
  const STEP = 1 / 120;
  let f = null;
  /* Runs candidate races for up to budgetMs: the seed of one `want` wins on `ft` feet of surf, or -1 (call again) */
  G.__findSeed = function (want, ft, budgetMs) {
    if (!f || f.want !== want || f.ft !== ft) f = { want, ft, seed: 0, race: null };
    const t0 = Date.now();
    while (Date.now() - t0 < budgetMs) {
      if (!f.race) { f.seed = (Math.random() * 4294967296) >>> 0; f.race = new GAME.Race(f.seed, IDS, raceOpts(ft)); f.race.events = []; }
      for (let i = 0; i < 120 && !f.race.order.length && f.race.t < 900; i++) { f.race.step(STEP); f.race.events.length = 0; }
      if (f.race.order.length || f.race.t >= 900) {
        const w = f.race.order[0], seed = f.seed;
        f.race = null;
        if (w && !w.dnf && w.id === want) return seed;
      }
    }
    return -1;
  };
})(this);
