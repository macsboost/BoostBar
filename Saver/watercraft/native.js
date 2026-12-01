/* BoostBar Watercraft Racing, as the macOS screen saver runs it: in JavaScriptCore inside the .saver, with no page.
   Saver/watercraft/native.js; tools/build_watercraft.py puts three.js and the saver's script into it (watercraft.js).

   The saver's script is the same one the Windows saver and BoostBar's Preview window run in a page. Here this file
   stands in for the page round it (a few elements, timers, a 2D canvas that records what is drawn on it), builds the
   ski and rider models from their .glb files the way three.js's loader would, and hands the scene the script builds
   to SceneKit (Saver/native/WaterRace.swift) through `NX`: every object's place each frame, and whenever something is
   new or has changed, its geometry, material, texture or canvas drawing. Swift supplies, before this runs:
     __nativeIn = { w, h, images: { fish: [w, h], word: [w, h] } }  the view size, and the logo artwork's sizes
     __measureText(font, text, letterSpacing)                      the width CoreText gives a line of text */
(function (G) {
  'use strict';
  G.window = G; G.self = G; G.globalThis = G; G.__NATIVE = true;
  const IN = G.__nativeIn || { w: 1280, h: 720, images: {} };
  const log = (G.__nativeLog = []);
  const say = (k) => (...a) => { if (log.length < 200) log.push(k + ': ' + a.map(String).join(' ')); };
  G.console = { log: say('log'), info: say('log'), warn: say('warn'), error: say('error'), debug: () => {} };
  const t0 = Date.now();
  G.performance = { now: () => Date.now() - t0 };
  G.innerWidth = IN.w; G.innerHeight = IN.h; G.devicePixelRatio = 1;
  G.location = { search: '', hash: '', href: 'boostbar-saver:', protocol: 'boostbar-saver:', hostname: '' };
  G.navigator = { userAgent: 'BoostBar screen saver', maxTouchPoints: 0, language: 'en' };
  G.addEventListener = G.removeEventListener = () => {};
  G.matchMedia = () => ({ matches: false, addEventListener() {}, removeEventListener() {}, addListener() {} });
  // timers: run by NX.frame, by the clock of the frames
  const timers = []; let timerSeq = 0, clockMs = 0;
  G.setTimeout = (fn, ms) => { const id = ++timerSeq; timers.push({ id, fn, at: clockMs + (+ms || 0) }); return id; };
  G.clearTimeout = (id) => { const i = timers.findIndex((t) => t.id === id); if (i >= 0) timers.splice(i, 1); };
  G.setInterval = (fn, ms) => { const id = ++timerSeq; const t = { id, fn, at: clockMs + (+ms || 0), every: Math.max(+ms || 0, 1) }; timers.push(t); return id; };
  G.clearInterval = G.clearTimeout;
  G.requestAnimationFrame = () => 0; G.cancelAnimationFrame = () => {};
  G.__runTimers = (dtMs) => {
    clockMs += dtMs;
    for (const t of timers.filter((x) => x.at <= clockMs)) {
      if (t.every) t.at += t.every; else timers.splice(timers.indexOf(t), 1);
      try { t.fn(); } catch (e) { log.push('timer: ' + e); }
    }
  };

  /* ---------- a 2D canvas that records its drawing ----------
     Each canvas keeps a list of what has been drawn on it since it was last wiped clean; WaterRace.swift replays the
     list into a CoreGraphics bitmap when a texture made from it changes. State changes are in the list too, and a
     wipe of the whole canvas starts the list again from a snapshot of the state. */
  const canvases = [null], blobs = [null];
  const STATE = { fillStyle: '#000000', strokeStyle: '#000000', lineWidth: 1, lineJoin: 'miter', lineCap: 'butt', miterLimit: 10, font: '10px sans-serif', textAlign: 'start',
    textBaseline: 'alphabetic', globalAlpha: 1, globalCompositeOperation: 'source-over', shadowColor: 'rgba(0,0,0,0)', shadowBlur: 0, shadowOffsetX: 0, shadowOffsetY: 0,
    imageSmoothingEnabled: true, letterSpacing: '0px', filter: 'none', direction: 'ltr' };
  class Gradient {
    constructor(kind, c) { this.g = kind; this.c = c; this.s = []; }
    addColorStop(o, col) { this.s.push([+o, String(col)]); }
  }
  const styleOut = (v) => (v instanceof Gradient ? { g: v.g, c: v.c.slice(), s: v.s.map((x) => x.slice()) } : typeof v === 'object' && v ? { pattern: true } : typeof v === 'number' || typeof v === 'boolean' ? v : String(v));
  const mul = (m, n) => [m[0] * n[0] + m[2] * n[1], m[1] * n[0] + m[3] * n[1], m[0] * n[2] + m[2] * n[3], m[1] * n[2] + m[3] * n[3], m[0] * n[4] + m[2] * n[5] + m[4], m[1] * n[4] + m[3] * n[5] + m[5]];
  class Ctx {
    constructor(cv) { this.canvas = cv; this.s = Object.assign({}, STATE); this.m = [1, 0, 0, 1, 0, 0]; this.stack = []; this.ops = []; }
    _op(...a) { this.ops.push(a); this.canvas.__ver++; }
    _restart() { // the canvas is wiped: drop what came before, keeping the state it left
      const st = {}; for (const k in this.s) st[k] = styleOut(this.s[k]);
      this.ops = [['state', st, this.m.slice()]];
    }
    _whole(x, y, w, h) { const m = this.m; return this.stack.length === 0 && m[0] === 1 && m[1] === 0 && m[2] === 0 && m[3] === 1 && m[4] === 0 && m[5] === 0 && x <= 0 && y <= 0 && x + w >= this.canvas.width && y + h >= this.canvas.height; }
    save() { this.stack.push([Object.assign({}, this.s), this.m.slice()]); this._op('save'); }
    restore() { const p = this.stack.pop(); if (p) { this.s = p[0]; this.m = p[1]; } this._op('restore'); }
    translate(x, y) { this.m = mul(this.m, [1, 0, 0, 1, x, y]); this._op('transform', 1, 0, 0, 1, x, y); }
    scale(x, y) { this.m = mul(this.m, [x, 0, 0, y, 0, 0]); this._op('transform', x, 0, 0, y, 0, 0); }
    rotate(a) { const c = Math.cos(a), s = Math.sin(a); this.m = mul(this.m, [c, s, -s, c, 0, 0]); this._op('transform', c, s, -s, c, 0, 0); }
    transform(a, b, c, d, e, f) { this.m = mul(this.m, [a, b, c, d, e, f]); this._op('transform', a, b, c, d, e, f); }
    setTransform(a, b, c, d, e, f) { if (typeof a === 'object' && a) ({ a, b, c, d, e, f } = a); if (a === undefined) [a, b, c, d, e, f] = [1, 0, 0, 1, 0, 0]; this.m = [a, b, c, d, e, f]; this._op('setTransform', a, b, c, d, e, f); }
    resetTransform() { this.setTransform(1, 0, 0, 1, 0, 0); }
    getTransform() { const m = this.m; return { a: m[0], b: m[1], c: m[2], d: m[3], e: m[4], f: m[5] }; }
    clearRect(x, y, w, h) { if (this._whole(x, y, w, h)) this._restart(); this._op('clearRect', x, y, w, h); }
    fillRect(x, y, w, h) {
      const s = this.s, solid = typeof s.fillStyle === 'string' && /^#[0-9a-f]{6}$/i.test(s.fillStyle) && s.globalAlpha >= 1 && s.globalCompositeOperation === 'source-over' && !(s.shadowBlur > 0);
      if (solid && this._whole(x, y, w, h)) this._restart();
      this._op('fillRect', x, y, w, h);
    }
    strokeRect(x, y, w, h) { this._op('strokeRect', x, y, w, h); }
    beginPath() { this._op('beginPath'); } closePath() { this._op('closePath'); }
    moveTo(x, y) { this._op('moveTo', x, y); } lineTo(x, y) { this._op('lineTo', x, y); }
    rect(x, y, w, h) { this._op('rect', x, y, w, h); }
    roundRect(x, y, w, h, r) { this._op('roundRect', x, y, w, h, typeof r === 'number' ? r : Array.isArray(r) ? +r[0] || 0 : 0); }
    arc(x, y, r, a0, a1, ccw) { this._op('arc', x, y, r, a0, a1, !!ccw); }
    arcTo(x1, y1, x2, y2, r) { this._op('arcTo', x1, y1, x2, y2, r); }
    ellipse(x, y, rx, ry, rot, a0, a1, ccw) { this._op('ellipse', x, y, rx, ry, rot, a0, a1, !!ccw); }
    quadraticCurveTo(a, b, c, d) { this._op('quadraticCurveTo', a, b, c, d); }
    bezierCurveTo(a, b, c, d, e, f) { this._op('bezierCurveTo', a, b, c, d, e, f); }
    fill(rule) { this._op('fill', rule === 'evenodd' ? 'evenodd' : 'nonzero'); }
    stroke() { this._op('stroke'); }
    clip(rule) { this._op('clip', rule === 'evenodd' ? 'evenodd' : 'nonzero'); }
    setLineDash(a) { this._op('setLineDash', (a || []).slice()); }
    fillText(t, x, y, max) { this._op('fillText', String(t), x, y, max === undefined ? -1 : +max); }
    strokeText(t, x, y, max) { this._op('strokeText', String(t), x, y, max === undefined ? -1 : +max); }
    measureText(t) {
      const w = G.__measureText ? G.__measureText(String(this.s.font), String(t), String(this.s.letterSpacing)) : String(t).length * (parseFloat((String(this.s.font).match(/(\d+(?:\.\d+)?)px/) || [0, 10])[1]) * 0.6);
      return { width: w, actualBoundingBoxAscent: 0, actualBoundingBoxDescent: 0 };
    }
    drawImage(img, ...a) {
      let src;
      if (img && img.__id && img instanceof Canvas) src = { canvas: img.__id };
      else if (img && img.__img) src = { img: img.__img };
      else return;
      this._op('drawImage', src, ...a);
    }
    createLinearGradient(x0, y0, x1, y1) { return new Gradient('lin', [x0, y0, x1, y1]); }
    createRadialGradient(x0, y0, r0, x1, y1, r1) { return new Gradient('rad', [x0, y0, r0, x1, y1, r1]); }
    createPattern() { return null; }
    createImageData(w, h) { if (typeof w === 'object') ({ width: w, height: h } = w); return { width: w, height: h, data: new Uint8ClampedArray(w * h * 4) }; }
    getImageData(x, y, w, h) { return { width: w, height: h, data: new Uint8ClampedArray(w * h * 4) }; } // (the scene never reads a canvas back)
    putImageData(im, x, y) { const id = blobs.push(new Uint8Array(im.data.buffer.slice(0))) - 1; this._op('putImageData', { blob: id, w: im.width, h: im.height }, x, y); }
  }
  for (const k in STATE) Object.defineProperty(Ctx.prototype, k, { get() { return this.s[k]; }, set(v) { if (this.s[k] === v) return; this.s[k] = v; this._op('set', k, styleOut(v)); }, configurable: true });
  class Canvas {
    constructor() { this.__id = canvases.push(this) - 1; this._w = 300; this._h = 150; this._ctx = null; this.__ver = 1; this.style = {}; this.tagName = 'CANVAS'; this.nodeName = 'CANVAS'; }
    get width() { return this._w; } set width(v) { this._w = Math.max(0, v | 0); this._wipe(); }
    get height() { return this._h; } set height(v) { this._h = Math.max(0, v | 0); this._wipe(); }
    _wipe() { this.__ver++; if (this._ctx) { this._ctx.s = Object.assign({}, STATE); this._ctx.m = [1, 0, 0, 1, 0, 0]; this._ctx.stack = []; this._ctx.ops = []; } }
    getContext(kind) { return kind === '2d' ? this._ctx || (this._ctx = new Ctx(this)) : null; }
    addEventListener() {} removeEventListener() {} toDataURL() { return ''; } getBoundingClientRect() { return { left: 0, top: 0, width: this._w, height: this._h }; }
  }
  G.__canvases = canvases; G.__blobs = blobs;

  /* ---------- elements ---------- */
  const classList = () => { const set = new Set(); return { add: (...c) => c.forEach((x) => set.add(x)), remove: (...c) => c.forEach((x) => set.delete(x)), toggle: (c, on) => { const v = on === undefined ? !set.has(c) : !!on; if (v) set.add(c); else set.delete(c); return v; }, contains: (c) => set.has(c) }; };
  class El {
    constructor(tag, id) { this.tagName = String(tag || 'div').toUpperCase(); this.id = id || ''; this.style = {}; this.classList = classList(); this.dataset = {}; this.children = []; this.textContent = ''; this.innerHTML = ''; this.hidden = false; this.value = ''; this.className = ''; }
    addEventListener() {} removeEventListener() {} appendChild(c) { this.children.push(c); return c; } removeChild(c) { return c; } remove() {} setAttribute() {} getAttribute() { return null; }
    querySelectorAll() { return []; } querySelector() { return null; } getBoundingClientRect() { return { left: 0, top: 0, width: IN.w, height: IN.h }; } focus() {} blur() {} click() {}
    get options() { return []; } add() {}
  }
  class Img extends El { // the logo artwork: Swift has the pixels; here it is a name and a size
    constructor(name) { super('img', ''); const s = (IN.images || {})[name] || [1, 1]; this.__img = name; this.complete = true; this.naturalWidth = this.width = s[0]; this.naturalHeight = this.height = s[1]; this.src = name + '.png'; }
  }
  const byId = { logoFish: new Img('fish'), logoWord: new Img('word') };
  G.Image = class extends Img { constructor() { super('?'); this.complete = false; this.naturalWidth = 0; } };
  G.HTMLCanvasElement = Canvas; G.HTMLImageElement = Img; G.OffscreenCanvas = undefined;
  G.document = {
    getElementById: (id) => byId[id] || (byId[id] = id === 'view' ? new Canvas() : new El('div', id)),
    createElement: (tag) => (String(tag).toLowerCase() === 'canvas' ? new Canvas() : new El(tag)),
    createElementNS: (ns, tag) => G.document.createElement(tag),
    body: new El('body'), documentElement: new El('html'), head: new El('head'),
    fonts: { load: () => Promise.resolve([]), add() {}, ready: Promise.resolve(), check: () => true },
    addEventListener() {}, removeEventListener() {}, querySelectorAll: () => [], querySelector: () => null, hidden: false, visibilityState: 'visible', referrer: '',
  };
})(this);
/*@@THREE@@*/
(function (G) {
  'use strict';
  const THREE = G.THREE;
  /* nothing draws here: SceneKit does */
  THREE.WebGLRenderer = class {
    constructor(o) { this.domElement = (o && o.canvas) || G.document.createElement('canvas'); this.xr = { enabled: false }; this.shadowMap = {}; this.capabilities = { isWebGL2: true }; this.info = { render: {}, memory: {} }; this.outputEncoding = 3000; this.toneMapping = 0; this.toneMappingExposure = 1; }
    setPixelRatio() {} getPixelRatio() { return 1; } setSize() {} getSize(v) { return v ? v.set(G.innerWidth, G.innerHeight) : null; } render() {} getContext() { return null; } dispose() {} compile() {} setClearColor() {} clear() {} setAnimationLoop() {}
  };
  THREE.PMREMGenerator = class { constructor() {} fromScene() { return { texture: new THREE.Texture(), dispose() {} }; } fromEquirectangular() { return this.fromScene(); } compileEquirectangularShader() {} dispose() {} };

  /* ---------- the ski and rider models, built as three.js's GLTFLoader builds them ----------
     The .glb files are in the script as base64 (__GLB). A node with a one-part mesh is a Mesh, with a mesh of several
     parts a Group of Meshes; materials are MeshStandardMaterials; the packed livery image is a texture whose pixels
     Swift decodes (NX.texBytes); the Steer animation is an AnimationClip of quaternion tracks. */
  const B64 = (() => { const t = new Uint8Array(256); 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'.split('').forEach((c, i) => (t[c.charCodeAt(0)] = i)); return t; })();
  function unb64(s) {
    s = s.replace(/[^A-Za-z0-9+/]/g, ''); const n = Math.floor((s.length * 3) / 4), out = new Uint8Array(n); let o = 0;
    for (let i = 0; i < s.length; i += 4) {
      const a = B64[s.charCodeAt(i)], b = B64[s.charCodeAt(i + 1)], c = B64[s.charCodeAt(i + 2)], d = B64[s.charCodeAt(i + 3)];
      const v = (a << 18) | (b << 12) | ((c || 0) << 6) | (d || 0);
      if (o < n) out[o++] = (v >> 16) & 255; if (o < n && i + 2 < s.length) out[o++] = (v >> 8) & 255; if (o < n && i + 3 < s.length) out[o++] = v & 255;
    }
    return out;
  }
  const utf8 = (u) => { let s = ''; for (let i = 0; i < u.length; i++) s += String.fromCharCode(u[i]); try { return decodeURIComponent(escape(s)); } catch (e) { return s; } };
  const glbImages = (G.__glbImages = []); // [{ bytes, mime }]
  function parseGLB(key) {
    const bytes = unb64(G.__GLB[key]), dv = new DataView(bytes.buffer);
    if (dv.getUint32(0, true) !== 0x46546c67) throw new Error(key + ' is not a .glb');
    const jl = dv.getUint32(12, true), J = JSON.parse(utf8(bytes.subarray(20, 20 + jl))), bs = 20 + jl, bl = dv.getUint32(bs, true), bin = bytes.buffer.slice(bs + 8, bs + 8 + bl);
    const COMP = { 5120: Int8Array, 5121: Uint8Array, 5122: Int16Array, 5123: Uint16Array, 5125: Uint32Array, 5126: Float32Array }, SIZE = { SCALAR: 1, VEC2: 2, VEC3: 3, VEC4: 4, MAT4: 16 };
    const acc = (i) => {
      const a = J.accessors[i], v = J.bufferViews[a.bufferView], T = COMP[a.componentType], n = a.count * SIZE[a.type], off = (v.byteOffset || 0) + (a.byteOffset || 0);
      if (v.byteStride && v.byteStride !== SIZE[a.type] * T.BYTES_PER_ELEMENT) throw new Error(key + ': interleaved data');
      return { array: new T(bin.slice(off, off + n * T.BYTES_PER_ELEMENT)), size: SIZE[a.type] };
    };
    const texOf = (ti) => {
      const t = J.textures[ti], im = J.images[t.source], v = J.bufferViews[im.bufferView], o = v.byteOffset || 0;
      const id = glbImages.push({ bytes: new Uint8Array(bin.slice(o, o + v.byteLength)), mime: im.mimeType }) - 1;
      const tex = new THREE.Texture(); tex.userData.glbImage = id; tex.flipY = false; tex.encoding = THREE.sRGBEncoding;
      const s = (J.samplers || [])[t.sampler] || {}; tex.wrapS = s.wrapS || THREE.RepeatWrapping; tex.wrapT = s.wrapT || THREE.RepeatWrapping; tex.needsUpdate = true;
      return tex;
    };
    const mats = (J.materials || []).map((m) => {
      const p = m.pbrMetallicRoughness || {}, o = { name: m.name || '', roughness: p.roughnessFactor === undefined ? 1 : p.roughnessFactor, metalness: p.metallicFactor === undefined ? 1 : p.metallicFactor };
      const mat = new THREE.MeshStandardMaterial(o);
      if (p.baseColorFactor) { mat.color.fromArray(p.baseColorFactor); mat.opacity = p.baseColorFactor[3]; }
      if (p.baseColorTexture) mat.map = texOf(p.baseColorTexture.index);
      if (m.emissiveFactor) mat.emissive.fromArray(m.emissiveFactor);
      if (m.doubleSided) mat.side = THREE.DoubleSide;
      if (m.alphaMode === 'BLEND') { mat.transparent = true; mat.depthWrite = false; }
      return mat;
    });
    const meshes = (J.meshes || []).map((m) => m.primitives.map((pr, i) => {
      const g = new THREE.BufferGeometry();
      for (const [name, a] of [['POSITION', 'position'], ['NORMAL', 'normal'], ['TEXCOORD_0', 'uv'], ['COLOR_0', 'color']]) if (pr.attributes[name] !== undefined) { const d = acc(pr.attributes[name]); g.setAttribute(a, new THREE.BufferAttribute(d.array, d.size)); }
      if (pr.indices !== undefined) g.setIndex(new THREE.BufferAttribute(acc(pr.indices).array, 1));
      const mesh = new THREE.Mesh(g, pr.material === undefined ? new THREE.MeshStandardMaterial() : mats[pr.material]);
      mesh.name = m.primitives.length > 1 ? (m.name || 'mesh') + '_' + i : m.name || '';
      return mesh;
    }));
    const nodes = J.nodes.map((n) => {
      let o;
      if (n.mesh !== undefined) { const parts = meshes[n.mesh]; if (parts.length === 1) o = parts[0].clone(); else { o = new THREE.Group(); parts.forEach((p) => o.add(p.clone())); } }
      else o = new THREE.Object3D();
      o.name = THREE.PropertyBinding.sanitizeNodeName(n.name || '');
      if (n.matrix) new THREE.Matrix4().fromArray(n.matrix).decompose(o.position, o.quaternion, o.scale);
      else { if (n.translation) o.position.fromArray(n.translation); if (n.rotation) o.quaternion.fromArray(n.rotation); if (n.scale) o.scale.fromArray(n.scale); }
      return o;
    });
    J.nodes.forEach((n, i) => (n.children || []).forEach((c) => nodes[i].add(nodes[c])));
    const sc = J.scenes[J.scene || 0], scene = new THREE.Group(); scene.name = sc.name || '';
    sc.nodes.forEach((i) => scene.add(nodes[i]));
    const animations = (J.animations || []).map((a) => new THREE.AnimationClip(a.name, -1, a.channels.map((c) => {
      const s = a.samplers[c.sampler], path = { rotation: 'quaternion', translation: 'position', scale: 'scale' }[c.target.path], T = path === 'quaternion' ? THREE.QuaternionKeyframeTrack : THREE.VectorKeyframeTrack;
      return new T(nodes[c.target.node].name + '.' + path, Array.from(acc(s.input).array), Array.from(acc(s.output).array), s.interpolation === 'STEP' ? THREE.InterpolateDiscrete : THREE.InterpolateLinear);
    })));
    return { scene, scenes: [scene], animations, asset: J.asset };
  }
  G.__nativeGLB = (id) => new Promise((res, rej) => { try { res(parseGLB(id)); } catch (e) { rej(e); } });
})(this);
/*@@SAVER@@*/
/* ---------- the hand-over to SceneKit ---------- */
(function (G) {
  'use strict';
  const W = G.__saver, THREE = G.THREE;
  if (!W) return;
  /* SceneKit's own versions of the scene's shader materials (WaterRace.swift): which is which */
  const NATIVE_MAT = new Map([[W.skyMat, 'sky'], [W.water.material, 'sea'], [W.seaSand.material, 'sand'], [W.foamMat, 'foam'], [W.wakeWater, 'wake'], [W.pMat, 'spray']]);
  const nativeTag = (m) => NATIVE_MAT.get(m) || (m.isShaderMaterial && m.uniforms && m.uniforms.grid && m.uniforms.dis ? 'led' : m.isShaderMaterial ? 'shader' : '');
  const PER = 11; // per object: position (3), rotation (4), scale (3), shown (1)
  const slots = [], free = []; // slot -> object
  const geoIds = new Map(), matIds = new Map(), texIds = new Map(); // object -> id
  const geoList = [null], matList = [null], texList = [null];
  let xf = new Float32Array(1024 * PER);
  const cam = new Float32Array(12), uni = new Float32Array(128);
  let frameNo = 0, seen = 0;
  const C3 = (c) => [c.r, c.g, c.b];
  function geoId(g) {
    let id = geoIds.get(g); if (id) return id;
    id = geoList.push(g) - 1; geoIds.set(g, id); g.__nxVer = -1; return id;
  }
  function texId(t) {
    if (!t) return 0;
    let id = texIds.get(t); if (id) return id;
    id = texList.push(t) - 1; texIds.set(t, id); t.__nxVer = -1; return id;
  }
  const attrUid = new WeakMap(); let nextUid = 1;
  const av = (at) => { let u = attrUid.get(at); if (!u) attrUid.set(at, (u = nextUid++)); return u * 1e7 + at.version; }; // (an attribute's identity and version: a new one counts as changed)
  function geoVer(g) { let v = (g.index ? av(g.index) * 7 : 0) + g.drawRange.start * 3 + Math.min(g.drawRange.count, 1e9) + g.groups.length * 11; for (const k in g.attributes) v += av(g.attributes[k]) * 13; return v; }
  function geoRec(id) {
    const g = geoList[id], a = {};
    for (const k in g.attributes) { const at = g.attributes[k]; if (at.isInterleavedBufferAttribute) continue; a[k] = [at.itemSize, at.count, !!at.normalized, av(at)]; }
    return { id, a, idx: g.index ? g.index.count : 0, iv: g.index ? av(g.index) : 0, dr: [g.drawRange.start, Math.min(g.drawRange.count, 2147483647)], gr: g.groups.map((x) => [x.start, x.count, x.materialIndex || 0]) };
  }
  function texRec(id) {
    const t = texList[id], im = t.image;
    return { id, cv: im && im.__id && im instanceof G.HTMLCanvasElement ? im.__id : 0, glb: t.userData && t.userData.glbImage !== undefined ? t.userData.glbImage : -1,
      srgb: t.encoding === THREE.sRGBEncoding, near: t.magFilter === THREE.NearestFilter, flipY: t.flipY !== false, wrap: [t.wrapS === THREE.RepeatWrapping ? 1 : t.wrapS === THREE.MirroredRepeatWrapping ? 2 : 0, t.wrapT === THREE.RepeatWrapping ? 1 : t.wrapT === THREE.MirroredRepeatWrapping ? 2 : 0],
      rep: [t.repeat.x, t.repeat.y], off: [t.offset.x, t.offset.y] };
  }
  function matRec(id) {
    const m = matList[id], tag = nativeTag(m), r = { id, tag, type: m.type, name: m.name || '', op: m.opacity, tr: !!m.transparent, side: m.side, vc: !!m.vertexColors, dw: !!m.depthWrite, dt: m.depthTest !== false,
      cw: m.colorWrite !== false, vis: m.visible !== false, fog: m.fog !== false, blend: m.blending, at: m.alphaTest || 0, po: m.polygonOffset ? [m.polygonOffsetFactor, m.polygonOffsetUnits] : null, tm: m.toneMapped !== false };
    if (m.color) r.c = C3(m.color);
    if (m.emissive) { r.em = C3(m.emissive); r.ei = m.emissiveIntensity; }
    if (m.roughness !== undefined) r.rough = m.roughness;
    if (m.metalness !== undefined) r.metal = m.metalness;
    if (m.envMapIntensity !== undefined) r.env = m.envMapIntensity;
    if (m.flatShading) r.flat = true;
    for (const k of ['map', 'emissiveMap', 'alphaMap']) if (m[k]) r[k] = texId(m[k]);
    if (tag === 'led') { r.map = texId(m.uniforms.map.value); r.grid = [m.uniforms.grid.value.x, m.uniforms.grid.value.y]; r.dis = m.uniforms.dis.value; r.gain = m.uniforms.gain.value; }
    return r;
  }
  const matSig = (m) => { // (a number that changes when anything SceneKit is told about the material does)
    let v = m.opacity * 1.37 + (m.transparent ? 101 : 0) + (m.visible ? 211 : 0) + m.version * 1009 + m.side * 3.3 + (m.depthWrite ? 401 : 0) + (m.map ? m.map.id * 0.0137 : 0);
    if (m.color) v += m.color.r * 7.1 + m.color.g * 13.3 + m.color.b * 17.7;
    if (m.emissive) v += (m.emissive.r * 5.3 + m.emissive.g * 11.9 + m.emissive.b * 19.1) * (m.emissiveIntensity + 0.31);
    if (m.uniforms && m.uniforms.dis) v += m.uniforms.dis.value * 23.7 + m.uniforms.gain.value * 29.3;
    return v;
  };
  function matId(m) {
    let id = matIds.get(m); if (id) return id;
    id = matList.push(m) - 1; matIds.set(m, id); m.__nxSig = null; return id;
  }
  const kindOf = (o) => (o.isInstancedMesh ? 'i' : o.isMesh ? 'm' : o.isPoints ? 'p' : o.isLineSegments ? 's' : o.isLine ? 'l' : o.isLight ? 'L' : o.isCamera ? 'c' : 'g');

  /* One frame: run the saver, then report. Returns '' when nothing but places changed (they are in NX.xf), otherwise
     a JSON list of what did: { add: [...], rm: [...], bind: [...], geo: [...], gup: [...], mat: [...], tex: [...], tup: [...] } */
  /* The wake ribbons ride the waves. In the browser their shaders work out the wave height at every point; SceneKit's
     Metal versions of that gave wild heights on these ribbons (and not on the sea, from the same code), so here the
     height, and how much white water there is, are worked out once a row from the race's own surf model and handed
     over with the ribbon as an extra attribute ('nxw': wave height, white water). */
  const WAKE_C = 15, ss = (a, b, x) => { const t = Math.min(Math.max((x - a) / (b - a), 0), 1); return t * t * (3 - 2 * t); }, so = {};
  function wakeWaves() {
    const race = W.race, surf = race && race.surf;
    for (const r of W.allRacers) {
      const g = r.tm && r.tm.geometry; if (!g || !r.tp) continue;
      const rows = Math.min(Math.floor(g.drawRange.count / ((WAKE_C - 1) * 6)) + 1, r.tp.length / (WAKE_C * 3));
      let a = g.attributes.nxw;
      if (!a) { a = new THREE.BufferAttribute(new Float32Array(r.tp.length / 3 * 2), 2); g.setAttribute('nxw', a); }
      const w = a.array, at = (i) => { // the surf at row i's middle: [height, white water]
        const m = (i * WAKE_C + 7) * 3, x = r.tp[m], z = r.tp[m + 2];
        if (!surf) return [0, 0];
        surf.sample(x, -z, so);
        const s2 = (so.front ? -1 : 1) * Math.sqrt(Math.max(0, 1 - so.crest * so.crest)), ph = Math.atan2(s2, so.crest + 1e-6), b = so.brk; // (as the wake shader has it)
        const I = b * ss(-0.5 + (-2.6 + 0.5) * b, -0.2, ph) * Math.exp(-Math.max(ph, 0) * 1.7);
        return [so.eta, Math.max(I, 0.2 * ss(1, 2.5, so.q) * ss(0.05, 0.4, so.depth))];
      };
      // every third row (a metre or so apart; the waves are tens of metres long), and in between in proportion
      let i0 = 0, v0 = at(0);
      while (i0 < rows) {
        const i1 = Math.min(i0 + 3, rows - 1), v1 = i1 > i0 ? at(i1) : v0;
        for (let i = i0; i <= i1; i++) {
          const f = i1 > i0 ? (i - i0) / (i1 - i0) : 0, eta = v0[0] + (v1[0] - v0[0]) * f, I = v0[1] + (v1[1] - v0[1]) * f;
          for (let j = 0, o = i * WAKE_C * 2; j < WAKE_C; j++, o += 2) { w[o] = eta; w[o + 1] = I; }
        }
        if (i1 === i0) break;
        i0 = i1; v0 = v1;
      }
      a.needsUpdate = true;
    }
  }
  const geoUsed = [], matUsed = [], texUsed = [], instSlots = new Set(); // (ids drawn by anything, in the order first seen)
  function report() {
    frameNo++;
    wakeWaves();
    const d = { add: [], rm: [], bind: [], geo: [], gup: [], mat: [], tex: [], tup: [] };
    const visit = (o, parentSlot) => {
      let s = o.__nxSlot;
      if (s === undefined) {
        s = free.length ? free.pop() : slots.length; o.__nxSlot = s; slots[s] = o; o.__nxG = o.__nxM = null; o.__nxPar = parentSlot;
        const rec = { s, p: parentSlot, k: kindOf(o), n: o.name || '', ro: o.renderOrder || 0 };
        if (o.isInstancedMesh) { rec.cnt = o.count; instSlots.add(o); }
        if (o.isLight) { rec.lc = C3(o.color); rec.li = o.intensity; if (o.groundColor) rec.lg = C3(o.groundColor); rec.lt = o.type; }
        d.add.push(rec);
      } else if (o.__nxPar !== parentSlot) { o.__nxPar = parentSlot; d.add.push({ s, p: parentSlot, re: 1 }); }
      o.__nxSeen = frameNo;
      if (s * PER + PER > xf.length) { const n = new Float32Array(xf.length * 2); n.set(xf); xf = n; }
      const b = s * PER, P = o.position, Q = o.quaternion, S = o.scale;
      xf[b] = P.x; xf[b + 1] = P.y; xf[b + 2] = P.z; xf[b + 3] = Q.x; xf[b + 4] = Q.y; xf[b + 5] = Q.z; xf[b + 6] = Q.w;
      xf[b + 7] = S.x; xf[b + 8] = S.y; xf[b + 9] = S.z; xf[b + 10] = o.visible ? 1 : 0;
      const G0 = o.geometry, M0 = o.material;
      if (G0 && M0 && (o.isMesh || o.isPoints || o.isLine) && (G0 !== o.__nxG || M0 !== o.__nxM || (o.isInstancedMesh && o.count !== o.__nxC) || (Array.isArray(M0) && M0.some((m, i) => m !== o.__nxMs[i])))) {
        o.__nxG = G0; o.__nxM = M0; o.__nxC = o.count; o.__nxMs = Array.isArray(M0) ? M0.slice() : null;
        const fresh = !geoIds.has(G0), gid = geoId(G0); if (fresh) geoUsed.push(gid);
        const mids = [].concat(M0).map((m) => { const f = !matIds.has(m), id = matId(m); if (f) matUsed.push(id); return id; });
        d.bind.push([s, gid, mids, o.isInstancedMesh ? o.count : -1, o.renderOrder || 0]);
      }
      if (o.renderOrder !== o.__nxRo) { if (o.__nxRo !== undefined) d.bind.push([s, -1, [], -1, o.renderOrder || 0]); o.__nxRo = o.renderOrder; }
      const ch = o.children; for (let i = 0; i < ch.length; i++) visit(ch[i], s);
    };
    const top = W.scene.children; for (let i = 0; i < top.length; i++) visit(top[i], -1);
    seen = slots.length;
    for (let s = 0; s < slots.length; s++) { const o = slots[s]; if (o && o.__nxSeen !== frameNo) { d.rm.push(s); slots[s] = null; free.push(s); o.__nxSlot = undefined; instSlots.delete(o); xf[s * PER + 10] = 0; } }
    for (const gid of geoUsed) {
      const g = geoList[gid], v = geoVer(g);
      if (g.__nxVer === -1) { d.geo.push(geoRec(gid)); g.__nxVer = v; }
      else if (g.__nxVer !== v) { g.__nxVer = v; d.gup.push(geoRec(gid)); }
    }
    // instanced meshes: their per-copy matrices and colours count as their geometry changing
    for (const o of instSlots) {
      const v = o.instanceMatrix.version * 3 + (o.instanceColor ? o.instanceColor.version : 0) + o.count * 7;
      if (o.__nxIV !== v) { o.__nxIV = v; d.gup.push({ inst: o.__nxSlot }); }
    }
    for (const mid of matUsed) {
      const m = matList[mid], sig = matSig(m);
      if (m.__nxSig !== sig) {
        m.__nxSig = sig;
        for (const k of ['map', 'emissiveMap', 'alphaMap']) if (m[k]) { const f = !texIds.has(m[k]), id = texId(m[k]); if (f) texUsed.push(id); }
        const um = m.uniforms && m.uniforms.map && m.uniforms.map.value; if (um) { const f = !texIds.has(um), id = texId(um); if (f) texUsed.push(id); }
        d.mat.push(matRec(mid));
      }
    }
    for (const tid of texUsed) { // (three.js uploads a texture again only when told to: so does this)
      const t = texList[tid];
      if (t.__nxVer === -1) { d.tex.push(texRec(tid)); t.__nxVer = t.version; }
      else if (t.__nxVer !== t.version) { t.__nxVer = t.version; d.tup.push(tid); }
    }
    // the camera, the light, and the native shaders' numbers
    const c = W.camera; c.updateMatrixWorld(true);
    const p = new THREE.Vector3(), q = new THREE.Quaternion(), sc = new THREE.Vector3(); c.matrixWorld.decompose(p, q, sc);
    cam[0] = p.x; cam[1] = p.y; cam[2] = p.z; cam[3] = q.x; cam[4] = q.y; cam[5] = q.z; cam[6] = q.w; cam[7] = c.fov; cam[8] = c.near; cam[9] = c.far; cam[10] = W.fade; cam[11] = W.hudSerial;
    const U = W.SEA.uniforms; let o = 0;
    uni[o++] = W.now; uni[o++] = W.waterU.sun.value.x; uni[o++] = W.waterU.sun.value.y; uni[o++] = W.waterU.sun.value.z; // 0 t, 1 sun
    for (const v of U.sw.value) uni[o++] = v; // 4: sw (7 x vec4)
    for (const v of U.cw.value) uni[o++] = v; // 32: cw (4 x vec4)
    for (const v of U.bar.value) uni[o++] = v; // 48: bar (3 x vec3)
    for (const k of ['sA', 'sB', 'sC', 'sD', 'sE']) for (const v of U[k].value) uni[o++] = v; // 57: sA..sE (5 x vec4) -> 77
    uni[77] = W.pMat.uniforms.sc.value; uni[78] = W.waterU.tw.value; uni[79] = W.waterU.nt.value; uni[80] = W.waterU.wash.value; // 77 spray size, 78 twilight, 79 night, 80 wash
    uni[81] = W.waterU.craft.value.x; uni[82] = W.waterU.craft.value.y; uni[83] = W.waterU.craft.value.z; // 81 where the wash rings are
    uni[84] = W.skyMat.uniforms.t.value; uni[85] = W.skyMat.uniforms.tw.value; // 84 the sky's clock, 85 its twilight
    const empty = !d.add.length && !d.rm.length && !d.bind.length && !d.geo.length && !d.gup.length && !d.mat.length && !d.tex.length && !d.tup.length;
    return empty ? '' : JSON.stringify(d);
  }

  const NX = (G.NX = {
    ready: false, error: '', prof: { tick: 0, report: 0, n: 0 },
    get xf() { return xf; }, cam, uni, get slots() { return seen; }, PER,
    get log() { return G.__nativeLog; },
    init(config) {
      try {
        const c = typeof config === 'string' ? JSON.parse(config || '{}') : config;
        if (c.testSeed) { let a = c.testSeed >>> 0; Math.random = () => { a = (a + 0x6d2b79f5) >>> 0; let t = a; t = Math.imul(t ^ (t >>> 15), t | 1); t ^= t + Math.imul(t ^ (t >>> 7), t | 61); return ((t ^ (t >>> 14)) >>> 0) / 4294967296; }; } // (checks: the same races and shots every run)
        W.configure(c); W.sanitize();
        W.buildRacers().then(() => {
          W.allRacers.forEach(W.makeTrail); W.allRacers.forEach(W.makeJet); W.start(); NX.ready = true;
        }).catch((e) => { NX.error = (e && e.message) || String(e); });
      } catch (e) { NX.error = (e && e.message) || String(e); }
      const fog = W.scene.fog, num = (re) => { const m = SURF.GLSL.match(re); if (!m) throw new Error('the surf shader has changed: ' + re); return +m[1]; };
      let surf = null;
      try { surf = { BR: num(/sqrt\(sqrt\(sA\.z\/hc\)\)\/\(([\d.]+)\*hc\)/), BETA: num(/be=([\d.]+)\*surfSs/), SKW: num(/sk=([\d.]+)\*surfSs/), RL: num(/ru=max\(1\.-dp\/([\d.]+),/),
        RU: num(/tx\*\(([\d.]+)\*E\*/), SG: num(/\)\+([\d.]+)\*sA\.w\*\(sin/), NS: SURF.NS, NC: SURF.NC, NB: num(/uniform vec3 bar\[(\d+)\]/) }; } catch (e) { NX.error = e.message; }
      return JSON.stringify({ surf, fog: fog ? { c: C3(fog.color), near: fog.near, far: fog.far } : null, sun: W.waterU.sun.value.toArray(), np: W.NP });
    },
    frame(dt) { // the saver's frame, then the report
      dt = Math.min(Math.max(+dt || 0, 0), 0.05);
      G.__runTimers(dt * 1000);
      if (!NX.ready) return '';
      const t0 = G.performance.now(); W.tick(dt); const t1 = G.performance.now(); const d = report();
      NX.prof.tick += t1 - t0; NX.prof.report += G.performance.now() - t1; NX.prof.n++;
      return d;
    },
    attr(gid, name) {
      const g = geoList[gid], a = g && g.attributes[name]; if (!a) return null;
      if (a.array instanceof Float32Array && !a.normalized) return a.array;
      const f = new Float32Array(a.array), k = !a.normalized ? 1 : a.array instanceof Uint8Array || a.array instanceof Uint8ClampedArray ? 1 / 255 : a.array instanceof Uint16Array ? 1 / 65535 : a.array instanceof Int8Array ? 1 / 127 : a.array instanceof Int16Array ? 1 / 32767 : 1;
      if (k !== 1) for (let i = 0; i < f.length; i++) f[i] *= k;
      return f;
    },
    index(gid) { const g = geoList[gid]; return g && g.index ? (g.index.array instanceof Uint32Array ? g.index.array : new Uint32Array(g.index.array)) : null; },
    inst(slot) { const o = slots[slot]; return o && o.isInstancedMesh ? o.instanceMatrix.array : null; },
    instColor(slot) { const o = slots[slot]; return o && o.isInstancedMesh && o.instanceColor ? o.instanceColor.array : null; },
    canvas(id) { const c = G.__canvases[id]; return c ? JSON.stringify({ w: c.width, h: c.height, ver: c.__ver, ops: c._ctx ? c._ctx.ops : [] }) : ''; },
    blob(id) { return G.__blobs[id] || null; },
    texBytes(id) { const t = texList[id]; const i = t && t.userData && t.userData.glbImage; return i !== undefined && G.__glbImages[i] ? G.__glbImages[i].bytes : null; },
    spray() { return { pos: W.pPos, a: W.pA, s: W.pS, n: W.NP }; },
    hud() { return W.hud(); },
    profJSON() { return JSON.stringify(NX.prof); },
    state() { return W.state(); },
    skip(sec) { W.skip(sec); },
    finish() { W.finish(); },
  });
})(this);
