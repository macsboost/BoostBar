// Runs the macOS saver's script (build/…/watercraft.js) the way JavaScriptCore will: a bare global, no page.
// node tools/watercraft_native_test.js <watercraft.js> [seconds] [configJSON] [dump.json]
const fs = require('fs'), vm = require('vm');
const [file, secs = '20', conf = '{}', dump] = process.argv.slice(2);
const ctx = vm.createContext({ __nativeIn: { w: 1280, h: 720, images: { fish: [512, 512], word: [1024, 256] } },
  __measureText: (font, text) => text.length * (parseFloat((font.match(/(\d+(?:\.\d+)?)px/) || [0, 10])[1]) * 0.58) });
const t0 = Date.now();
vm.runInContext(fs.readFileSync(file, 'utf8'), ctx, { filename: 'watercraft.js' });
const NX = ctx.NX; if (!NX) throw new Error('no NX');
console.log('loaded in', Date.now() - t0, 'ms; init', NX.init(conf));
const flush = () => new Promise((r) => setImmediate(r));
(async () => {
  for (let i = 0; i < 20 && !NX.ready && !NX.error; i++) { NX.frame(0); await flush(); }
  if (NX.error) throw new Error('init: ' + NX.error);
  const tally = { add: 0, rm: 0, bind: 0, geo: 0, gup: 0, mat: 0, tex: 0, tup: 0 }, all = { add: [], geo: [], mat: [], tex: [] };
  let bytes = 0, worst = 0, sum = 0, n = 0, first = '';
  for (let f = 0; f < +secs * 60; f++) {
    const a = Date.now(), d = NX.frame(1 / 60), ms = Date.now() - a; await flush();
    if (f > 2) { worst = Math.max(worst, ms); sum += ms; n++; }
    if (d) { bytes += d.length; const j = JSON.parse(d); if (!first) first = d; for (const k in tally) tally[k] += j[k].length; for (const k in all) all[k].push(...j[k]); }
  }
  console.log('frames', n, 'avg ms', (sum / n).toFixed(2), 'worst', worst, 'slots', NX.slots, 'delta bytes', bytes, 'first', first.length);
  console.log('tally', JSON.stringify(tally));
  console.log('kinds', JSON.stringify(all.add.reduce((m, r) => ((m[r.k] = (m[r.k] || 0) + 1), m), {})));
  console.log('tags', JSON.stringify(all.mat.reduce((m, r) => ((m[r.tag || r.type] = (m[r.tag || r.type] || 0) + 1), m), {})));
  console.log('textures', all.tex.map((t) => (t.cv ? 'cv' + t.cv : 'glb' + t.glb) + (t.srgb ? 's' : '')).join(' '));
  const cvs = new Set(all.tex.map((t) => t.cv).filter(Boolean)); let ops = 0;
  for (const c of cvs) { const j = JSON.parse(NX.canvas(c)); ops += j.ops.length; }
  console.log('canvases', cvs.size, 'ops', ops, 'state', NX.state(), 'hud', NX.hud().slice(0, 160));
  console.log('log', JSON.stringify(NX.log.slice(0, 10)));
  if (dump) fs.writeFileSync(dump, JSON.stringify(all));
})().catch((e) => { console.error('FAIL', e.stack || e); process.exit(1); });
