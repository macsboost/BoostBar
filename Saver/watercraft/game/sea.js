  /* ---------- the sea (surf fork): the water is a mesh moved by surf/surf.js, and the beach is the seabed the waves break on ----------
     Each race owns its sea (race.surf: same seed and wave height on every machine). SEA is the copy the shaders read;
     seaFrame() fills it from the race in view, and seaY() is the water height anything drawn can ask for. */
  const SEA = SURF.create({ height: 0, chop: 0 });
  const waterU = Object.assign({ t: { value: 0 }, sun: { value: SUN }, cam: { value: new V3() }, craft: { value: new V3(0, 0, 1e5) }, wash: { value: 0 }, tw: { value: 0 }, nt: { value: 0 } }, SEA.uniforms);
  const seaY = (x, z) => (race && race.surf ? race.surf.height(x, -z) : 0);
  function gridGeo(xs, zs) {
    const nx = xs.length, nz = zs.length, pos = new Float32Array(nx * nz * 3), idx = new Uint32Array((nx - 1) * (nz - 1) * 6);
    let k = 0; for (let j = 0; j < nz; j++) for (let i = 0; i < nx; i++) { pos[k++] = xs[i]; pos[k++] = 0; pos[k++] = zs[j]; }
    k = 0; for (let j = 0; j < nz - 1; j++) for (let i = 0; i < nx - 1; i++) { const a = j * nx + i, b = a + 1, c = a + nx, d = c + 1; idx[k++] = a; idx[k++] = c; idx[k++] = b; idx[k++] = b; idx[k++] = c; idx[k++] = d; }
    const g = new THREE.BufferGeometry(); g.setAttribute('position', new THREE.BufferAttribute(pos, 3)); g.setIndex(new THREE.BufferAttribute(idx, 1)); return g;
  }
  const SEA_Q = { low: [5, 1.0, 2.6], med: [3, 0.6, 1.6] }; // metres between vertices: along the beach, across the breakers, across the outer zone
  const seaGeo = (() => { // dense over the surf zone (the course is inside it), a few huge rings beyond; z is measured from the shore line and the mesh is slid to it
    const [dx, da, db] = SEA_Q[typeof matchMedia === 'function' && matchMedia('(pointer: coarse)').matches ? 'low' : 'med'], xs = [], ds = [], out = [520, 600, 800, 1500, 4000, 13000];
    for (let i = out.length - 1; i >= 0; i--) xs.push(-out[i]);
    for (let x = -480; x <= 480.01; x += dx) xs.push(x);
    for (const o of out) xs.push(o);
    for (let d = -16; d < 170; d += da) ds.push(d);
    for (let d = 170; d <= 540.01; d += db) ds.push(d);
    for (const o of [580, 660, 800, 1200, 3000, 13000]) ds.push(o);
    return gridGeo(xs, ds);
  })();
  const water = new THREE.Mesh(seaGeo, new THREE.ShaderMaterial({
    uniforms: waterU, extensions: { derivatives: true }, side: THREE.DoubleSide,
    vertexShader: SURF.GLSL + `
 varying vec3 w,Nm;varying vec4 wv;varying vec3 wd;
 void main(){vec4 p=modelMatrix*vec4(position,1.);vec4 s,s2;vec2 r,r2;float e=surfEta(p.xz,s,r);
 float ex=surfEta(p.xz+vec2(.6,0.),s2,r2),ez=surfEta(p.xz+vec2(0.,.4),s2,r2);
 Nm=normalize(vec3(-(ex-e)/.6,1.,-(ez-e)/.4));p.y=e;w=p.xyz;wv=s;wd=vec3(e-surfBed(p.xz),r);gl_Position=projectionMatrix*viewMatrix*p;}`,
    /* the game's water shading (the X1 SkyRacer sim's), plus: the swell's own slope under the ripples, shallow-water colour,
       light through the wave face, and foam */
    fragmentShader: `varying vec3 w,Nm;varying vec4 wv;varying vec3 wd;uniform float t,wash,tw,nt;uniform vec3 sun,cam,craft;
 float h(vec2 p){vec3 p3=fract(vec3(p.xyx)*.1031);p3+=dot(p3,p3.yzx+33.33);return fract((p3.x+p3.y)*p3.z);}
 float n(vec2 p){vec2 i=floor(p),f=fract(p);f=f*f*(3.-2.*f);return mix(mix(h(i),h(i+vec2(1,0)),f.x),mix(h(i+vec2(0,1)),h(i+vec2(1,1)),f.x),f.y);}
 vec4 ow;vec2 ow2;
 float H(vec2 p){return n(p*.11+t*.09)*ow.x+n(p*.27-t*.13)*.55*ow.y+n(p*.73+t*.25)*.28*ow.z+n(p*1.9-t*.42)*.13*ow.w+n(p*4.7+t*.8)*.06*ow2.x+n(p*11.3-t*1.3)*.026*ow2.y;}
 void main(){float D=wd.x;if(D<.004)discard;
 vec3 v=cam-w;float dist=length(v);v/=dist;vec2 q=w.xz;
 vec2 fw=fwidth(q);float fp=max(fw.x,fw.y);
 ow=vec4(1.)-smoothstep(vec4(.3),vec4(.75),fp*vec4(.11,.27,.73,1.9));ow2=vec2(1.)-smoothstep(vec2(.3),vec2(.75),fp*vec2(4.7,11.3));
 float e=max(mix(mix(.045,.28,smoothstep(2.,40.,dist)),5.,smoothstep(40.,1500.,dist)),fp*1.5);
 float d0=H(q),dx=H(q+vec2(e,0))-d0,dz=H(q+vec2(0,e))-d0;float amp=mix(.9,.1,smoothstep(60.,1100.,dist));
 vec3 N=normalize(vec3(Nm.x/Nm.y-dx/e*amp,1.,Nm.z/Nm.y-dz/e*amp));
 float dc=length(q-craft.xz);float ring=wash*exp(-pow((dc-13.)/9.,2.));N.xz+=normalize(q-craft.xz+.001)*ring*.12*sin(dc*1.6-t*11.);N=normalize(N);
 float F=.03+.97*pow(1.-max(dot(v,N),0.),5.);vec3 R=reflect(-v,N);R.y=abs(R.y);
 vec2 sh=normalize(sun.xz+1e-5),rh=R.xz/max(length(R.xz),1e-4);float az=dot(rh,sh)*.5+.5;float lum=(1.-.6*tw)*(1.-.8*nt);
 vec3 sk=mix(mix(vec3(.62,.70,.76),vec3(.20,.40,.60),pow(R.y,.55)),pow(mix(mix(vec3(.36,.35,.50),vec3(1.,.52,.24),pow(az,4.)),vec3(.12,.16,.34),pow(R.y,.5)),vec3(2.2))*1.15,tw);vec3 deep=vec3(.012,.085,.125)*lum,shal=vec3(.02,.19,.21)*lum;sk=mix(sk,vec3(.004,.008,.022)+vec3(.05,.032,.03)*pow(1.-R.y,7.),nt);
 vec3 body=mix(vec3(.03,.27,.25)*lum,mix(shal,deep,clamp(d0*.75,0.,1.)),smoothstep(.5,5.,wd.z)); // green over the sand, the open-water blue by 5 m of depth
 body=mix(vec3(.30,.27,.17)*lum,body,1.-exp(-D*3.5));                                           // the bottom shows through the last foot
 float crest=clamp(wv.x,0.,1.),steep=smoothstep(.03,.28,1.-Nm.y),back=.35+.65*pow(max(dot(normalize(-v.xz),normalize(sun.xz)),0.),2.);
 body+=vec3(.012,.19,.14)*lum*crest*crest*steep*back*smoothstep(.15,.7,wv.w);                    // sunlight through the thin top of a steep face
 body*=.78+.4*max(dot(Nm,sun),0.);
 vec3 c=mix(body,sk,F);c+=mix(vec3(1.,.93,.8),vec3(1.,.5,.2),tw)*pow(max(dot(R,sun),0.),mix(320.,90.,tw))*mix(7.,4.,tw)*mix(1.,.12,smoothstep(150.,1400.,dist))*(1.-nt)+nt*vec3(.55,.62,.8)*pow(max(dot(R,sun),0.),260.)*2.5;
 c+=vec3(.5)*ring*ring*smoothstep(.35,.9,n(q*3.1+t*5.)*.6+n(q*7.+t*7.)*.4);
 float ph=atan(wv.y,wv.x+1e-6),b=wv.z;
 float I=b*smoothstep(mix(-.5,-2.6,b),-.2,ph)*exp(-max(ph,0.)*1.7);          // the roller on the face, thinning out behind the crest
 I=max(I,.2*smoothstep(1.,2.5,wd.y)*smoothstep(.05,.4,wd.z));                // streaks left in the surf zone
 I=clamp(max(I,.85*(1.-smoothstep(0.,.16,D))),0.,1.);                        // lace at the water's edge
 vec2 fq=q*vec2(1.,.6);float lod=1.-smoothstep(.25,.8,fp*3.3);
 float fn=n(fq*1.1+vec2(t*.15,-t*.5))*.45+mix(.5,n(fq*3.3+vec2(-t*.2,t*.35)),lod)*.33+mix(.5,n(q*8.1+t*.3),lod*lod)*.22;
 float foam=smoothstep(1.-I*1.2,1.3-I*1.2,fn)*step(.001,I);
 c=mix(c,vec3(.90,.93,.95)*(.5+.55*max(dot(normalize(vec3(Nm.x*1.6,Nm.y,Nm.z*1.6)),sun)+.1,0.))*(.86+.14*fn)*lum,foam*.96);
 float f=1.-exp(-pow(dist/5200.,2.));c=mix(c,mix(pow(mix(vec3(.79,.84,.88),vec3(.34,.29,.40),tw),vec3(2.2)),vec3(.004,.006,.014),nt),f);
 gl_FragColor=vec4(c,1.);
 #include <tonemapping_fragment>
 #include <encodings_fragment>
 }`,
  }));
  water.frustumCulled = false; water.renderOrder = -2; scene.add(water);
  const seaSand = (() => {
    const xs = [], ds = [];
    for (let x = -2600; x < -560; x += 170) xs.push(x); for (let x = -560; x <= 560; x += 8) xs.push(x); for (let x = 730; x <= 2600; x += 170) xs.push(x);
    for (let d = 90; d > -40; d -= 1) ds.push(d); for (let d = -40; d >= -380; d -= 20) ds.push(d);
    const m = new THREE.Mesh(gridGeo(xs, ds), new THREE.ShaderMaterial({
      uniforms: Object.assign({ sun: { value: SUN }, cam: waterU.cam }, SEA.uniforms), side: THREE.DoubleSide,
      vertexShader: SURF.GLSL + `varying vec3 w;varying vec3 nb;void main(){vec4 p=modelMatrix*vec4(position,1.);p.y=surfBed(p.xz);
 float bx=surfBed(p.xz+vec2(1.,0.)),bz=surfBed(p.xz+vec2(0.,1.));nb=normalize(vec3(p.y-bx,1.,p.y-bz));w=p.xyz;gl_Position=projectionMatrix*viewMatrix*p;}`,
      fragmentShader: `varying vec3 w;varying vec3 nb;uniform vec3 sun,cam;
 float h(vec2 p){vec3 p3=fract(vec3(p.xyx)*.1031);p3+=dot(p3,p3.yzx+33.33);return fract((p3.x+p3.y)*p3.z);}
 float n(vec2 p){vec2 i=floor(p),f=fract(p);f=f*f*(3.-2.*f);return mix(mix(h(i),h(i+vec2(1,0)),f.x),mix(h(i+vec2(0,1)),h(i+vec2(1,1)),f.x),f.y);}
 void main(){float dist=length(cam-w);float wet=1.-smoothstep(.22,.5,w.y+.12*n(w.xz*.35));
 vec3 a=pow(vec3(.847,.776,.604),vec3(2.2))*(.9+.2*n(w.xz*2.3))*(.94+.12*n(w.xz*.07));a=mix(a,a*vec3(.46,.44,.42),wet);
 vec3 c=a*(.42+1.25*max(dot(normalize(nb),sun),0.));
 vec3 v=normalize(cam-w);c+=wet*vec3(.62,.70,.76)*(.02+.5*pow(1.-max(v.y,0.),5.));
 float f=1.-exp(-pow(dist/5200.,2.));c=mix(c,pow(vec3(.79,.84,.88),vec3(2.2)),f);gl_FragColor=vec4(c,1.);
 #include <tonemapping_fragment>
 #include <encodings_fragment>
 }`,
    }));
    m.frustumCulled = false; scene.add(m); return m;
  })();
  let shoreG = null; // the trees, hills and banner behind the beach: moved with the shore line
  function seaFrame() {
    const s = race && race.surf; if (!s) return;
    for (const k in SEA.uniforms) SEA.uniforms[k].value.set(s.uniforms[k].value);
    const z = -s.p.shoreY; water.position.z = z; seaSand.position.z = z;
    if (shoreG) { shoreG.position.set(0, 1.1, 150 - s.p.shoreY); }
    townG.position.z = 150 - s.p.shoreY; townSpin(waterU.t.value);
    if (seaFrame.forRace !== race) { seaFrame.forRace = race; const o = {}; race.course.at(0, o); townStart(o.x); townBoats(race); } // the spectators stand abeam of this course's start line
  }
