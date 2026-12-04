#!/usr/bin/env python3
"""Puts Santa in the screen savers' models, as a node named "Santa" that the savers show in December (or when their
Santa option is set to Always) and hide the rest of the year:

  the X1 SkyRacer (Saver/src/X1_SkyRacer.glb and the baked Saver/native/X1_*.glb)
      Santa himself in the left seat, under the canopy: red suit, belt, beard, hat, one hand on the stick
  the roadster (Saver/src/Roadster.glb)
      a Santa hat on the driver's helmet

Everything is built from code here (no downloaded art). The node is appended to the file: its meshes, materials
(Santa_Red, Santa_Fur, Santa_Skin, Santa_Black, Santa_Gold) and buffer data go after what is already there, and
nothing else in the file changes. A file that already has a "Santa" node is left alone, so to rebuild one, restore
the file first (git, tools/roadster_glb.py or tools/bake_liveries.py) and run this again.

  python3 tools/santa_glb.py                      # all five files
  python3 tools/santa_glb.py car <file.glb> ...   # Santa in the seat
  python3 tools/santa_glb.py hat <file.glb> ...   # the roadster driver's hat

Frames: metres, +y up, +z forward, +x to the left (both models).
"""
import json, math, os, struct, sys
import numpy as np

R = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

MATS = {  # name: (sRGB colour, metallic, roughness)
    "Santa_Red": ((0.78, 0.05, 0.08), 0.0, 0.8),
    "Santa_Fur": ((0.96, 0.96, 0.94), 0.0, 0.95),
    "Santa_Skin": ((0.93, 0.72, 0.62), 0.0, 0.7),
    "Santa_Black": ((0.04, 0.04, 0.045), 0.0, 0.5),
    "Santa_Gold": ((0.85, 0.65, 0.20), 0.8, 0.35),
}


# ---------------------------------------------------------------- geometry: lists of (vertices, normals, triangles)
class Parts:
    def __init__(self):
        self.m = {}

    def add(self, mat, V, N, F):
        self.m.setdefault(mat, []).append((np.asarray(V, float), np.asarray(N, float), np.asarray(F, int)))

    def merge(self, other, M=None, t=(0, 0, 0)):
        """Add another set of parts, turned by the 3x3 matrix M (a mirror is allowed) and moved by t."""
        M = np.eye(3) if M is None else np.asarray(M, float)
        flip = np.linalg.det(M) < 0
        Mn = np.linalg.inv(M).T
        for mat, lst in other.m.items():
            for V, N, F in lst:
                N2 = N @ Mn.T
                N2 /= np.maximum(np.linalg.norm(N2, axis=1), 1e-12)[:, None]
                self.add(mat, V @ M.T + np.asarray(t, float), N2, F[:, ::-1] if flip else F)
        return self

    def flat(self):
        out = {}
        for mat, lst in self.m.items():
            Vs, Ns, Fs, o = [], [], [], 0
            for V, N, F in lst:
                Vs.append(V); Ns.append(N); Fs.append(F + o); o += len(V)
            out[mat] = (np.concatenate(Vs), np.concatenate(Ns), np.concatenate(Fs))
        return out


def grid_faces(nu, nv, wrap_v=True):
    F = []
    for i in range(nu - 1):
        for j in range(nv if wrap_v else nv - 1):
            a, b = i * nv + j, i * nv + (j + 1) % nv
            c, d = a + nv, b + nv
            F += [(a, c, d), (a, d, b)]
    return np.array(F)


def orient(V, F):
    """Triangles of a closed surface wound to face outward."""
    vol = np.einsum('ij,ij->i', V[F[:, 0]], np.cross(V[F[:, 1]], V[F[:, 2]])).sum()
    return F if vol > 0 else F[:, ::-1]


def ball(P, mat, c, r, seg=16, rings=10, lump=0.0, seed=1):
    """An ellipsoid (r may be one radius or three). lump: a fur-like bumpy outline."""
    r = np.ones(3) * r
    th = np.linspace(0, math.pi, rings)[:, None]; ph = np.linspace(0, 2 * math.pi, seg, endpoint=False)[None, :]
    U = np.stack([np.sin(th) * np.cos(ph), np.cos(th) * np.ones_like(ph), np.sin(th) * np.sin(ph)], -1).reshape(-1, 3)
    k = 1.0
    if lump:
        k = 1 + lump * (np.sin(U[:, 0] * 9 + seed) * np.sin(U[:, 2] * 8 - U[:, 1] * 7 + seed) + 0.5 * np.sin(U[:, 0] * 17 + U[:, 1] * 13 + U[:, 2] * 15))[:, None]
    V = U * r * k
    N = U / r; N /= np.linalg.norm(N, axis=1)[:, None]
    P.add(mat, V + np.asarray(c, float), N, orient(V, grid_faces(rings, seg)))


def tube(P, mat, path, radii, seg=12, ell=None, u0=(1, 0, 0), caps=True):
    """A round (or, with ell, oval) tube along a path, its width given at each point; rounded off at the ends."""
    path = np.asarray(path, float); m = len(path)
    rr = np.ones(m) * radii
    ell = np.ones(m) if ell is None else np.asarray(ell, float)
    tang = np.gradient(path, axis=0); tang /= np.linalg.norm(tang, axis=1)[:, None]
    u = np.asarray(u0, float)
    ang = np.linspace(0, 2 * math.pi, seg, endpoint=False)
    V, N = [], []
    for i in range(m):
        u = u - tang[i] * (u @ tang[i]); u /= np.linalg.norm(u)
        v = np.cross(tang[i], u)
        d = np.cos(ang)[:, None] * u + ell[i] * np.sin(ang)[:, None] * v
        n = np.cos(ang)[:, None] * u + np.sin(ang)[:, None] * v / ell[i]
        V.append(path[i] + rr[i] * d); N.append(n / np.linalg.norm(n, axis=1)[:, None])
    V = np.concatenate(V); N = np.concatenate(N)
    F = grid_faces(m, seg)
    n0 = np.cross(V[F[0, 1]] - V[F[0, 0]], V[F[0, 2]] - V[F[0, 0]])   # (an open tube: wound by its own outward normals)
    if n0 @ N[F[0, 0]] < 0: F = F[:, ::-1]
    P.add(mat, V, N, F)
    if caps:
        ball(P, mat, path[0], rr[0], seg, 8)
        ball(P, mat, path[-1], rr[-1], seg, 8)


def ring(P, mat, c, a, b, r, seg=28, tube_seg=10, squash=1.0, lump=0.0):
    """A torus lying flat (axis +y), oval: half-width a along x, b along z; the tube's radius r."""
    th = np.linspace(0, 2 * math.pi, seg, endpoint=False); ph = np.linspace(0, 2 * math.pi, tube_seg, endpoint=False)
    V, N = [], []
    for t in th:
        cen = np.array([a * math.cos(t), 0, b * math.sin(t)])
        out = np.array([b * math.cos(t), 0, a * math.sin(t)]); out /= np.linalg.norm(out)
        for p in ph:
            n = math.cos(p) * out + math.sin(p) * np.array([0, 1, 0])
            k = 1 + lump * (math.sin(t * 7 + p * 3) * math.sin(t * 11 - p * 2) + 0.5 * math.sin(t * 17 + p * 5))
            V.append(cen + r * k * (math.cos(p) * out + squash * math.sin(p) * np.array([0, 1, 0]))); N.append(n)
    V = np.array(V); N = np.array(N)
    F = []
    for i in range(seg):
        for j in range(tube_seg):
            p0, p1 = i * tube_seg + j, i * tube_seg + (j + 1) % tube_seg
            q0, q1 = ((i + 1) % seg) * tube_seg + j, ((i + 1) % seg) * tube_seg + (j + 1) % tube_seg
            F += [(p0, q0, q1), (p0, q1, p1)]
    F = np.array(F)
    n0 = np.cross(V[F[0, 1]] - V[F[0, 0]], V[F[0, 2]] - V[F[0, 0]])
    if n0 @ N[F[0, 0]] < 0: F = F[:, ::-1]
    P.add(mat, V + np.asarray(c, float), N, F)


def box(P, mat, c, size):
    s = np.asarray(size, float) / 2
    for ax in range(3):
        for sg in (-1, 1):
            n = np.zeros(3); n[ax] = sg
            a, b = [k for k in range(3) if k != ax]
            q = []
            for da, db in ((-1, -1), (1, -1), (1, 1), (-1, 1)):
                v = np.zeros(3); v[ax] = sg * s[ax]; v[a] = da * s[a]; v[b] = db * s[b]; q.append(v)
            q = np.array(q)
            F = np.array([(0, 1, 2), (0, 2, 3)])
            if np.cross(q[1] - q[0], q[2] - q[0]) @ n < 0: F = F[:, ::-1]
            P.add(mat, q + np.asarray(c, float), np.tile(n, (4, 1)), F)


def spline(pts, n):
    """n points along a smooth curve through pts (Catmull-Rom)."""
    pts = np.asarray(pts, float); m = len(pts)
    out = []
    for s in np.linspace(0, m - 1, n):
        i = min(int(s), m - 2); t = s - i
        p0, p1, p2, p3 = pts[max(i - 1, 0)], pts[i], pts[i + 1], pts[min(i + 2, m - 1)]
        out.append(0.5 * ((2 * p1) + (-p0 + p2) * t + (2 * p0 - 5 * p1 + 4 * p2 - p3) * t * t + (-p0 + 3 * p1 - 3 * p2 + p3) * t ** 3))
    return np.array(out)


def rot(axis, a):
    c, s = math.cos(a), math.sin(a)
    return {'x': np.array([[1, 0, 0], [0, c, -s], [0, s, c]]), 'y': np.array([[c, 0, s], [0, 1, 0], [-s, 0, c]]),
            'z': np.array([[c, -s, 0], [s, c, 0], [0, 0, 1]])}[axis]


# ---------------------------------------------------------------- the hat
def hat(a=0.112, b=0.128, height=1.0):
    """A Santa hat: fur brim round an opening a wide (half) and b long (half), a red crown that folds over to the
    left (+x) and hangs behind, and a fur pom. The origin is the middle of the opening. The same shape as the game's
    riders wear (macsboost/jetski-models build/make_hat.py)."""
    P = Parts()
    k = a / 0.112
    spine = np.array([[0, 0, 0], [0, .10, -.012], [.012, .19, -.04], [.055, .25, -.085], [.115, .262, -.135],
                      [.165, .218, -.17], [.186, .145, -.188], [.192, .085, -.195]]) * k * np.array([1, height, 1])
    radius = np.array([1.0, .86, .66, .49, .37, .28, .21, .16]) * a
    n = 26
    path = spline(spine, n); rr = spline(radius[:, None], n)[:, 0]
    ell = 1 + (b / a - 1) * (1 - np.clip(np.linspace(0, 1, n) / 0.4, 0, 1)) ** 2   # oval at the brim, round above
    tube(P, "Santa_Red", path, rr, seg=18, ell=ell, caps=False)
    ball(P, "Santa_Red", path[-1], rr[-1], 12, 8)
    ring(P, "Santa_Fur", (0, 0.012 * k, 0), a + 0.012 * k, b + 0.012 * k, 0.036 * k, squash=1.15, lump=0.10)
    ball(P, "Santa_Fur", path[-1] + np.array([.004, -.03, -.004]) * k, 0.047 * k, 14, 9, lump=0.08)
    return P


# ---------------------------------------------------------------- Santa, seated in the X1 SkyRacer's left seat
def santa_pilot():
    """In the car's frame. The left seat's cushion is at y 0.31, its back runs from (z 0.55, y 0.9) up to (0.45, 1.2),
    the pilot's eye point is (0.30, 1.065, 0.73), the stick's pivot (0, 0.62, 1.10), the canopy 1.26 to 1.33 above."""
    P = Parts(); sx = 0.30
    RED, FUR, SKIN, BLACK, GOLD = "Santa_Red", "Santa_Fur", "Santa_Skin", "Santa_Black", "Santa_Gold"
    # body: a round belly and a chest, leaning back into the seat
    ball(P, RED, (sx, 0.58, 0.745), (0.185, 0.21, 0.185), 20, 14)
    ball(P, RED, (sx, 0.80, 0.685), (0.165, 0.17, 0.15), 18, 12)
    ring(P, BLACK, (sx, 0.565, 0.745), 0.185, 0.185, 0.026, seg=24, tube_seg=8)          # belt
    box(P, GOLD, (sx, 0.565, 0.948), (0.075, 0.07, 0.02))                                # buckle
    tube(P, FUR, [(sx, 0.86, 0.815), (sx, 0.72, 0.89), (sx, 0.61, 0.925)], 0.028, seg=8)  # fur down the front
    ring(P, FUR, (sx, 0.925, 0.685), 0.085, 0.085, 0.034, seg=18, tube_seg=8)            # collar
    # head, beard, hat
    hc = np.array([sx, 1.04, 0.70])
    ball(P, SKIN, hc, 0.105, 18, 12)
    ball(P, FUR, hc + (0, -0.075, 0.07), (0.088, 0.095, 0.06), 16, 10, lump=0.07)        # beard
    for s in (-1, 1):
        ball(P, FUR, hc + (s * 0.03, -0.022, 0.098), (0.034, 0.016, 0.018), 10, 6)       # moustache
        ball(P, BLACK, hc + (s * 0.036, 0.022, 0.095), 0.012, 8, 6)                      # eyes
        ball(P, FUR, hc + (s * 0.036, 0.047, 0.09), (0.022, 0.008, 0.012), 8, 5)         # brows
    ball(P, "Santa_Red", hc + (0, -0.004, 0.106), 0.018, 8, 6)                           # a red nose
    # the hat: low enough to clear the canopy, its tail over toward the middle of the car (mirrored)
    h = hat(a=0.098, b=0.104, height=0.62)
    M = rot('x', -0.22) @ np.diag([-1.0, 1, 1])
    P.merge(h, M, hc + (0, 0.066, -0.012))
    # arms: his right hand (the car's middle) on the stick, his left on his knee
    def arm(sh, el, hand):
        tube(P, RED, [sh, el], 0.058, seg=10); tube(P, RED, [el, hand], [0.055, 0.05], seg=10)
        d = (np.array(hand) - el); d /= np.linalg.norm(d)
        ball(P, FUR, np.array(hand) - d * 0.01, 0.062, 10, 7, lump=0.06)                 # cuff
        ball(P, BLACK, np.array(hand) + d * 0.045, 0.05, 10, 7)                          # mitten
    arm((sx - 0.165, 0.86, 0.69), (0.105, 0.70, 0.87), (0.04, 0.80, 1.045))
    arm((sx + 0.165, 0.86, 0.69), (sx + 0.185, 0.66, 0.86), (sx + 0.115, 0.56, 1.06))
    # legs along the cushion, boots on the floor under the dash
    for s in (-1, 1):
        hip, knee, ankle, toe = (sx + s * 0.085, 0.43, 0.80), (sx + s * 0.10, 0.50, 1.20), (sx + s * 0.10, 0.39, 1.50), (sx + s * 0.10, 0.37, 1.66)
        tube(P, RED, [hip, knee], [0.09, 0.075], seg=10); tube(P, RED, [knee, ankle], [0.072, 0.06], seg=10)
        ball(P, FUR, np.array(knee) * 0.2 + np.array(ankle) * 0.8, 0.07, 10, 7, lump=0.06)   # boot tops
        tube(P, BLACK, [ankle, toe], [0.058, 0.05], seg=10)
    return P


def roadster_hat():
    """On the roadster driver's helmet: a ball of radius 0.175 at (0.37, 1.27, -0.14). Tail over toward the passenger."""
    P = Parts()
    M = rot('x', -0.18) @ np.diag([-1.0, 1, 1])
    return P.merge(hat(a=0.148, b=0.148, height=0.9), M, (0.37, 1.27 + 0.105, -0.14 - 0.02))


# ---------------------------------------------------------------- GLB: read, append a node, write
def read_glb(path):
    raw = open(path, 'rb').read()
    assert raw[:4] == b'glTF', path
    n = struct.unpack('<I', raw[12:16])[0]
    J = json.loads(raw[20:20 + n])
    m = struct.unpack('<I', raw[20 + n:24 + n])[0]
    return J, bytearray(raw[28 + n:28 + n + m])


def write_glb(path, J, BIN):
    while len(BIN) % 4: BIN.append(0)
    J['buffers'][0]['byteLength'] = len(BIN)
    js = json.dumps(J, separators=(',', ':')).encode(); js += b' ' * ((4 - len(js) % 4) % 4)
    body = struct.pack('<II', len(js), 0x4E4F534A) + js + struct.pack('<II', len(BIN), 0x004E4942) + bytes(BIN)
    open(path, 'wb').write(struct.pack('<III', 0x46546C67, 2, 12 + len(body)) + body)


def srgb2lin(c):
    c = np.asarray(c, float)
    return np.where(c <= 0.04045, c / 12.92, ((c + 0.055) / 1.055) ** 2.4)


def inject(path, parts, parent):
    """Append `parts` to the GLB as a node named Santa under the node named `parent`. False if it is already there."""
    J, BIN = read_glb(path)
    if any(n.get('name') == 'Santa' for n in J['nodes']): return False
    assert len(J['buffers']) == 1

    def view(data, target):
        while len(BIN) % 4: BIN.append(0)
        J['bufferViews'].append({'buffer': 0, 'byteOffset': len(BIN), 'byteLength': len(data), 'target': target})
        BIN.extend(data); return len(J['bufferViews']) - 1

    def accessor(arr, ctype, typ, target, minmax=False):
        a = {'bufferView': view(arr.tobytes(), target), 'componentType': ctype, 'count': int(len(arr)), 'type': typ}
        if minmax: a['min'] = [float(x) for x in arr.min(axis=0)]; a['max'] = [float(x) for x in arr.max(axis=0)]
        J['accessors'].append(a); return len(J['accessors']) - 1

    prims = []
    for mat, (V, N, F) in parts.flat().items():
        names = [m.get('name') for m in J['materials']]
        if mat not in names:
            col, metal, rough = MATS[mat]
            J['materials'].append({'name': mat, 'pbrMetallicRoughness': {'baseColorFactor': [round(float(x), 5) for x in srgb2lin(col)] + [1.0],
                                                                         'metallicFactor': metal, 'roughnessFactor': rough}})
            names.append(mat)
        assert len(V) < 65535, (mat, len(V))
        prims.append({'attributes': {'POSITION': accessor(V.astype('<f4'), 5126, 'VEC3', 34962, True), 'NORMAL': accessor(N.astype('<f4'), 5126, 'VEC3', 34962)},
                      'indices': accessor(F.astype('<u2').reshape(-1), 5123, 'SCALAR', 34963), 'material': names.index(mat)})
    J['meshes'].append({'name': 'Santa', 'primitives': prims})
    J['nodes'].append({'name': 'Santa', 'mesh': len(J['meshes']) - 1})
    p = next(n for n in J['nodes'] if n.get('name') == parent)
    p.setdefault('children', []).append(len(J['nodes']) - 1)
    write_glb(path, J, BIN)
    return True


JOBS = {"car": (santa_pilot, "X1_SkyRacer"), "hat": (roadster_hat, "roadster")}

if __name__ == "__main__":
    args = sys.argv[1:]
    if args:
        todo = [(args[0], f) for f in args[1:]]
    else:
        todo = [("car", os.path.join(R, "Saver", "src", "X1_SkyRacer.glb"))] + \
               [("car", os.path.join(R, "Saver", "native", f"X1_{l}.glb")) for l in ("macsboost", "yonder", "xxone")] + \
               [("hat", os.path.join(R, "Saver", "src", "Roadster.glb"))]
    for kind, f in todo:
        build, parent = JOBS[kind]
        before = os.path.getsize(f)
        ok = inject(f, build(), parent)
        print(f"{os.path.relpath(f, R)}: " + (f"Santa added ({(os.path.getsize(f) - before) / 1024:.0f} KB)" if ok else "already has Santa, left alone"))
