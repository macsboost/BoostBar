#!/usr/bin/env python3
"""Builds the Watercraft Racing screen saver from the game's code in Saver/watercraft/.

  python3 tools/build_watercraft.py <three.min.js> <GLTFLoader.js> <out dir>

Writes into <out dir>:
  jetrace.html    the saver as one self-contained page (three.js, the models, the logo artwork inlined): the Windows
                  saver, BoostBar's Preview window and a browser run this
  watercraft.js   the same script for the macOS saver, which runs it in JavaScriptCore with no page (three.js is loaded
                  before it; Saver/watercraft/native.js stands in for the page and hands the scene to SceneKit)

The game's renderer is the BoostBar Jet Racer screen saver demo's (game/renderer.js) with the game's own patches
(game/patches.py, unchanged from the game's build.py), joined to the race core (game/core.js), the surf (game/surf.js),
the parts of the game's app layer a watched race needs (game/app_parts.js) and the screen saver's own layer (saver.js).
"""
import base64, json, os, re, sys

R = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
W = os.path.join(R, "Saver", "watercraft")
GAME = os.path.join(W, "game")
three, gltf, out = sys.argv[1:4]
os.makedirs(out, exist_ok=True)

def read(p): return open(p, encoding="utf-8").read()

# ---- the game's renderer: the demo's script with the game's patches ----
js = read(os.path.join(GAME, "renderer.js"))
js = js[js.index("/* ===== race core:"):]
GAME_FILES = {"src/sea.js": "sea.js", "src/town.js": "town.js", "src/blimp.js": "blimp.js", "src/tricks.js": "tricks.js", "src/santa.js": "santa.js"}
def game_open(p, *a, **k):
    return open(os.path.join(GAME, GAME_FILES.get(p, p)), *a, encoding="utf-8", **k)
env = {"js": js, "open": game_open, "re": re}
exec(compile(read(os.path.join(GAME, "patches.py")), "patches.py", "exec"), env)
course, r = env["course"], env["r"]

# ---- the screen saver's changes to it ----
def rep(a, b, n=1):
    global r
    assert r.count(a) == n, (a[:70], r.count(a))
    r = r.replace(a, b)
# three racers only (the game has three more for six-rider multiplayer)
rep("  const ALL_IDS = [16, 8, 3, 27, 44, 71], BASE_IDS = [16, 8, 3];", "  const ALL_IDS = [16, 8, 3], BASE_IDS = [16, 8, 3];")
# no page: the native renderer has the models, so here each one is built from its rig (Saver/watercraft/native.js)
rep("  const loadGLB = (id) => new Promise((res, rej) => {", "  const loadGLB = window.__nativeGLB || ((id) => new Promise((res, rej) => {")
rep("    finally { try { window.createImageBitmap = cib; } catch (e) {} }\n  });", "    finally { try { window.createImageBitmap = cib; } catch (e) {} }\n  }));")
# the game's settings panel is BoostBar's: the saver keeps its own options (saver.js)
rep("  const S = { camera: 'director', follow: 'leader', celeb: 'random', board: true, caption: false };",
    "  const S = { camera: 'director', follow: 'leader', celeb: 'random', board: true, caption: false, winner: 'random', water: 'mayhem', santa: 'auto' };")
# the cameras a screen saver can hold: the demo's, plus the game's high chase, helmet, blimp cam and blimp screen
rep("['blimp', 'Overhead'], ['buoy', 'Buoy cam'], ['orbit', 'Drone orbit'], ['finish', 'Finish line']];",
    "['blimp', 'Overhead'], ['buoy', 'Buoy cam'], ['orbit', 'Drone orbit'], ['finish', 'Finish line'], ['far', 'High chase'], ['helmet', 'Helmet cam'], ['top', 'MACSBOOST Blimp Cam'], ['marquee', 'MACSBOOST blimp screen']];")
rep("winner: 'WINNER', opening: 'MACSBOOST BLIMP', marquee: 'MACSBOOST BLIMP' };",
    "winner: 'WINNER', opening: 'MACSBOOST BLIMP', marquee: 'MACSBOOST BLIMP', far: 'HIGH CHASE', helmet: 'HELMET CAM', top: 'BLIMP CAM' };")
# the marquee camera on its own (the game reaches it only after a win): it needs the blimp's shot, which takes a winner
rep("    if (type === 'buoy') sh.buoy = nextBuoy(subject(sh), -14).b;\n    return sh;",
    "    if (type === 'buoy') sh.buoy = nextBuoy(subject(sh), -14).b;\n    if (type === 'marquee') sh.who = race.order.length ? idxOf(race.order[0]) : idxOf(leader());\n    return sh;")

renderer = r + read(os.path.join(GAME, "app_parts.js")) + read(os.path.join(W, "saver.js"))
script = ("/* BoostBar Watercraft Racing screen saver. Built by tools/build_watercraft.py from Saver/watercraft/: the race and the\n"
          "   renderer are MACSBOOST Watercraft Racing's (PolyForm Noncommercial 1.0.0, see Saver/watercraft/LICENSE.md). */\n"
          + course + "if (typeof module !== 'undefined') module.exports = CORE;\n"
          + read(os.path.join(GAME, "surf.js")) + "\n" + read(os.path.join(GAME, "core.js")) + "\n" + renderer)
assert "Sea-Doo" not in script and "seadoo" not in script.lower()
# the Mac saver's background search for races a chosen rider wins: the same race code and set-up (Saver/watercraft/finder.js)
finder = read(os.path.join(W, "finder.js"))
for same in ("const raceOpts = (ft) => ({ ctrl: ['ai', 'ai', 'ai'], diff: 2, gridDur: OPEN_GRID, surf: ft });", "for (let i = 0; i < 120 && !f.race.order.length && f.race.t < 900; i++) { f.race.step(STEP); f.race.events.length = 0; }"):
    assert same in finder and same in script, "finder.js and saver.js must set races up the same way: " + same
assert "const IDS = [16, 8, 3]" in finder and "const IDS = [16, 8, 3];" in script and "OPEN_GRID = 11" in finder and "OPEN_GRID = 11" in script
finder_js = course + "if (typeof module !== 'undefined') module.exports = CORE;\n" + read(os.path.join(GAME, "surf.js")) + "\n" + read(os.path.join(GAME, "core.js")) + "\n" + finder

# ---- the page ----
page = read(os.path.join(W, "page.html"))
models = "\n".join('<script type="application/octet-stream" id="%s">%s</script>' % (n, base64.b64encode(open(os.path.join(GAME, "models", n + ".glb"), "rb").read()).decode())
                   for n in ("ski16", "ski8", "ski3", "riderTall", "rider8", "rider3"))
parts = {
    "/*MODELS*/": models,
    "/*FISH*/": "data:image/png;base64," + base64.b64encode(open(os.path.join(GAME, "assets", "fish.png"), "rb").read()).decode(),
    "/*WORD*/": "data:image/png;base64," + base64.b64encode(open(os.path.join(GAME, "assets", "word.png"), "rb").read()).decode(),
    "/*THREE*/": read(three), "/*GLTFLOADER*/": read(gltf), "/*SAVER*/": script,
}
for k, v in parts.items():
    assert page.count(k) == 1, k
    if k != "/*MODELS*/": v = v.replace("</script", "<\\/script")
    page = page.replace(k, v)
open(os.path.join(out, "jetrace.html"), "w", encoding="utf-8").write(page)

# ---- the script for JavaScriptCore ----
native = read(os.path.join(W, "native.js"))
for k in ("/*@@THREE@@*/", "/*@@SAVER@@*/"): assert native.count(k) == 1, k
glbs = "this.__GLB = " + json.dumps({n: base64.b64encode(open(os.path.join(GAME, "models", n + ".glb"), "rb").read()).decode() for n in ("ski16", "ski8", "ski3", "riderTall", "rider8", "rider3")}) + ";\n"
native = native.replace("/*@@THREE@@*/", glbs + read(three)).replace("/*@@SAVER@@*/", script)
open(os.path.join(out, "watercraft.js"), "w", encoding="utf-8").write(native)
open(os.path.join(out, "watercraft-finder.js"), "w", encoding="utf-8").write(finder_js)
print("wrote %s (%.1f MB) and watercraft.js (%.0f KB)" % (os.path.join(out, "jetrace.html"), os.path.getsize(os.path.join(out, "jetrace.html")) / 1e6,
                                                          os.path.getsize(os.path.join(out, "watercraft.js")) / 1e3))
