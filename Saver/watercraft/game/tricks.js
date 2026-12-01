  /* ---------- in the air: standing up off the seat, and the freestyle tricks ----------
     The core decides when (k.stand 0..1, k.trick 1..6, k.tu 0..1 how far into the trick, k.tside which way); this is
     how each looks. riderMass() already keeps the hands on the grips and the feet in the wells with two-bone IK from
     wherever the hips are, so standing up is only the hips rising, and a trick is: move and turn the hips, then give
     each limb somewhere else to reach for, or leave it holding on.
     Everything is in the seat's frame, metres: +X the rider's left, +Y up, +Z forward.
       hip   where the hips go, from their riding place          hipH  or: where they go, from the point between the grips
       rot   how the hips (the whole body) turn: pitch forward +, yaw left +, roll
       head  the head's own turn
       limbs left arm, right arm, left leg, right leg: null holds on; { rel: 'hips' | 'hands', p } reaches for a point
             measured from the hips or from between the grips     poles which way a knee or elbow bends, if not as usual */
  function trickSet(b) {
    const L = b.L;
    return [null,
      /* No-Footer: up off the seat on his arms, both legs kicked out wide. (The hull itself never turns for a trick:
         in the air it only carries on with whatever yaw it left the water with.) */
      { name: 'No-Footer', hip: [0, 0.3, 0.02], rot: [0.22, 0, 0], head: [-0.2, 0, 0], reach: true, limbs: [null, null, { rel: 'hips', p: [0.72, -0.22, -0.18] }, { rel: 'hips', p: [-0.72, -0.22, -0.18] }] },
      /* Superman: body straight out behind, flat, holding on by the grips */
      { name: 'Superman', hip: [0, 0.32, -0.45], rot: [1.15, 0, 0], head: [-0.8, 0, 0], reach: true, limbs: [null, null, { rel: 'hips', p: [0.13, 0.02, -L * 1.02] }, { rel: 'hips', p: [-0.13, 0.02, -L * 1.02] }] },
      /* Heelclicker: both legs up round the outside of his arms, heels clicked together over the bars */
      { name: 'Heelclicker', hip: [0, 0.24, -0.1], rot: [-0.38, 0, 0], head: [0.3, 0, 0], reach: true, click: true,
        limbs: [null, null, { rel: 'hands', p: [0.1, 0.3, 0.2] }, { rel: 'hands', p: [-0.1, 0.3, 0.2] }], poles: [null, null, [1, 0.3, 0.15], [1, 0.3, 0.15]] },
      /* Nac-Nac: one leg swung back over the seat and kicked out behind on the other side, looking back at it */
      { name: 'Nac-Nac', hip: [0.06, 0.24, -0.04], rot: [0.28, 0.5, 0], head: [-0.1, 0.75, 0], reach: true, limbs: [null, null, null, { rel: 'hips', p: [0.42, -0.12, -L * 0.9] }] },
      /* Cliffhanger: toes hooked under the bars, standing straight up off them, arms in the air */
      { name: 'Cliffhanger', hipH: [0, L * 0.96, -0.14], rot: [-0.22, 0, 0], head: [-0.3, 0, 0],
        limbs: [{ rel: 'hips', p: [0.3, 1.2, -0.1] }, { rel: 'hips', p: [-0.3, 1.2, -0.1] }, { rel: 'hands', p: [0.13, -0.07, -0.05] }, { rel: 'hands', p: [-0.13, -0.07, -0.05] }] },
      /* Lazy Boy: lying back along the seat, legs out over the bars, hands off and stretched behind his head */
      { name: 'Lazy Boy', hip: [0, 0.04, 0.12], rot: [-1.2, 0, 0], head: [0.4, 0, 0],
        limbs: [{ rel: 'hips', p: [0.22, 0.32, -1.15] }, { rel: 'hips', p: [-0.22, 0.32, -1.15] }, { rel: 'hands', p: [0.17, 0.1, 0.55] }, { rel: 'hands', p: [-0.17, 0.1, 0.55] }] },
    ];
  }
  /* for looking at a trick: add ?trick=3 to the address (1 to 6, negative for the other side) and every rider holds it */
  const TRICK_SHOW = (() => { try { return clamp(+((location.search || '').match(/[?&]trick=(-?\d)/) || [])[1] || 0, -6, 6); } catch (e) { return 0; } })();
  try { const m = (location.search || '').match(/[?&]cam=(\w+)/); if (m) S.camera = m[1]; } catch (e) {} // and &cam=orbit (or side, front, chase) picks the camera for WATCH A RACE
  const _tp = new V3(), _tm = new V3(), _th = new V3(), _tq = new QT();
  /* pose the body for trick `tk` at weight w (0 riding .. 1 fully out); T holds the four limb targets in the world and
     is rewritten for the limbs that let go. Returns the bend directions to use, or null. */
  function trickBody(b, id, sd, w, T, now) {
    const J = b.J, par = J.Hips.parent, tk = (b.tricks || (b.tricks = trickSet(b)))[id];
    if (!tk) return null;
    if (!b.trk) { b.trk = true; b.hq0 = J.Hips.quaternion.clone(); }
    par.updateWorldMatrix(true, false);
    _tm.copy(T[0]).add(T[1]).multiplyScalar(0.5); par.worldToLocal(_tm); // the point between the grips, in the seat's frame
    if (tk.hipH) _th.set(_tm.x + sd * tk.hipH[0], _tm.y + tk.hipH[1], _tm.z + tk.hipH[2]); else _th.set(b.hipsRest.x + sd * tk.hip[0], b.hipsRest.y + tk.hip[1], b.hipsRest.z + tk.hip[2]);
    /* the body does not move as one piece: the head goes first (he looks where he is going), the hips and trunk follow,
       and the arms and legs trail them out and are first back to the bars and the footwells. Held at full stretch he is
       not frozen: he floats a little, as a man hanging in the air does. */
    const wh = Math.pow(w, 0.7), wl = Math.pow(w, 1.45), fl = w * w * Math.sin(now * 2.3), fl2 = w * w * Math.sin(now * 1.7 + 1.1);
    J.Hips.position.lerp(_th, w); J.Hips.position.y += 0.012 * fl;
    J.Hips.quaternion.copy(b.hq0).multiply(_tq.setFromEuler(_e.set(tk.rot[0] * w + 0.03 * fl, sd * tk.rot[1] * w + 0.02 * fl2, sd * tk.rot[2] * w, 'YXZ')));
    J.Head.quaternion.multiply(_tq.setFromEuler(_e.set(tk.head[0] * wh, sd * tk.head[1] * wh, sd * tk.head[2] * wh, 'YXZ')));
    par.updateWorldMatrix(false, true);
    if (tk.reach) { // holding the grips: never further from them than his arms are long
      let worst = 0, wi = -1;
      for (let i = 0; i < 2; i++) {
        const U = J[LIMBS[i][0]], Lo = J[LIMBS[i][1]], E = J[LIMBS[i][2]];
        U.getWorldPosition(_s); Lo.getWorldPosition(_el); E.getWorldPosition(_h);
        const over = _s.distanceTo(T[i]) - 0.97 * (_el.distanceTo(_s) + _h.distanceTo(_el)); if (over > worst) { worst = over; wi = i; }
      }
      if (wi >= 0) {
        J[LIMBS[wi][0]].getWorldPosition(_s); _tp.copy(T[wi]).sub(_s).normalize().multiplyScalar(worst);
        J.Hips.getWorldPosition(_h).add(_tp); J.Hips.position.copy(par.worldToLocal(_h)); par.updateWorldMatrix(false, true);
      }
    }
    const click = tk.click ? 1 - 0.85 * Math.pow(Math.abs(Math.sin(now * 9)), 3) * w : 1; // heels together, apart, together
    for (let i = 0; i < 4; i++) {
      const j = sd < 0 ? i ^ 1 : i, sp = tk.limbs[j]; // (to the other side: the limbs swap, and left becomes right)
      if (!sp) continue;
      const base = sp.rel === 'hands' ? _tm : J.Hips.position;
      _tp.set(base.x + sd * sp.p[0] * (i > 1 ? click : 1), base.y + sp.p[1], base.z + sp.p[2]); par.localToWorld(_tp);
      T[i].lerp(_tp, wl);
    }
    if (!tk.poles) return null;
    return sd < 0 ? [tk.poles[1], tk.poles[0], tk.poles[3], tk.poles[2]] : tk.poles;
  }
