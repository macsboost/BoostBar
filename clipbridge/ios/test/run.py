#!/usr/bin/env python3
"""The iPhone tests, on a Mac with Xcode. From the repository's folder:

    python3 -m pip install cryptography
    python3 clipbridge/ios/test/run.py                               iPhone 17 Pro Max, everything
    python3 clipbridge/ios/test/run.py --device "iPhone SE (3rd generation)" --steps 300 --seed 7

Quit BoostBar and ClipBridge on this Mac first, and in Simulator turn off Edit, Automatically Sync Pasteboard:
otherwise this Mac's clipboard leaks into the phone and tests pass for the wrong reason.

1 builds the app; 2 its self-test (shared test messages, the core, what a press does); 3 a person copying and pasting
in random order (human.py) on the real app; 4 the screens, by touch; 5 what iOS allows from Shortcuts. The results go to
clipbridge/ios/test/results/<device>: results.csv, the person's story, screenshots and logs."""
import argparse
import base64
import csv
import http.server
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse

HERE = os.path.dirname(os.path.abspath(__file__))
IOS = os.path.dirname(HERE)
APP = "com.macsboost.clipbridge"
RESULTS = []


def sh(*a, **k): return subprocess.run([str(x) for x in a], text=True, capture_output=True, **k)


def result(test, ok, note=""):
    RESULTS.append((test, "PASS" if ok else "FAIL", note))
    print(f"{'PASS' if ok else 'FAIL'}  {test}" + (f": {note}" if note else ""), flush=True)


def simulator(name, ios=None):
    """The device's id, on the newest iOS here or the one asked for; made if there is none."""
    runtimes = [r for r in json.loads(sh("xcrun", "simctl", "list", "-j", "runtimes").stdout)["runtimes"] if r["isAvailable"] and "iOS" in r["name"] and (not ios or r["version"].startswith(ios))]
    if not runtimes: raise SystemExit("No iOS simulator is installed: Xcode, Settings, Components.")
    # (a version can be there twice, once for a single newer model only)
    runtimes = [r for r in runtimes if not r.get("supportedDeviceTypes") or any(t["name"] == name for t in r["supportedDeviceTypes"])] or runtimes
    rt = max(runtimes, key=lambda r: [int(x) for x in r["version"].split(".")])
    for d in json.loads(sh("xcrun", "simctl", "list", "-j", "devices").stdout)["devices"].get(rt["identifier"], []):
        if d["name"] == name and d["isAvailable"]: return d["udid"], rt["version"]
    r = sh("xcrun", "simctl", "create", name, name, rt["identifier"])
    if r.returncode: raise SystemExit(f"No {name} on iOS {rt['version']}: {r.stderr.strip()}")
    return r.stdout.strip(), rt["version"]


def let_paste(udid, ios):
    """The iOS 27 simulators can't show "Allow Paste": every read is refused without a question (Apple's bug, not on phones).
    So there the answer is written where iOS keeps it, as if the person had set Paste from Other Apps to Allow."""
    if int(ios.split(".")[0]) < 27: return False
    data = next((d.get("dataPath") for ds in json.loads(sh("xcrun", "simctl", "list", "-j", "devices").stdout)["devices"].values() for d in ds if d["udid"] == udid), None)
    r = sh("sqlite3", "-cmd", ".timeout 5000", os.path.join(data, "Library/TCC/TCC.db"),
           "INSERT OR REPLACE INTO access (service, client, client_type, auth_value, auth_reason, auth_version, flags) "
           f"VALUES ('kTCCServicePasteboard', '{APP}', 0, 2, 4, 2, 0);")
    print("This simulator can't ask \"Allow Paste\", so pasting was allowed for ClipBridge beforehand." if not r.returncode else f"Pasting could not be allowed: {r.stderr.strip()}", flush=True)
    return not r.returncode


def pcs_server(udid, port):
    """The two pretend PCs, worked over HTTP by the on-screen tests."""
    from pcs import two_pcs
    pair = {p.name: p for p in two_pcs(tempfile.mkdtemp(prefix="cb-screen-"))}
    office = pair["Office PC"]

    def phone_id(pc): return next((m["id"] for m in pc.engine.members() if m["platform"] == "ios"), None)

    class H(http.server.BaseHTTPRequestHandler):
        def log_message(self, *a): pass
        def do_GET(self):
            u = urllib.parse.urlparse(self.path)
            q = {k: v[0] for k, v in urllib.parse.parse_qs(u.query).items()}
            pc = pair.get(q.get("pc", ""), office)
            out = "ok"
            if u.path == "/copy": pc.copy_text(q["text"])
            elif u.path == "/file": pc.copy_file(q["name"], int(q["size"]), tempfile.mkdtemp(prefix="cb-file-"))
            elif u.path == "/kind": out = (pc.paste() or ("", ""))[0]
            elif u.path == "/paste": out = str((pc.paste() or ("", ""))[1])
            elif u.path == "/code":
                office.ui.sas = None
                out = f"{office.engine.start_invite()} 127.0.0.1:{office.lan.tcp_port}"
            elif u.path == "/members": out = ", ".join(m["name"] for m in office.engine.members())
            elif u.path == "/linked": out = "yes" if office.engine.sessions.get(phone_id(office)) else "no"
            elif u.path == "/number": out = office.ui.sas or ""
            elif u.path == "/yes": office.ui.respond(True)
            elif u.path == "/no": office.ui.respond(False)
            elif u.path == "/phone": out = sh("xcrun", "simctl", "pbpaste", udid).stdout
            b = out.encode()
            self.send_response(200); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    s = http.server.ThreadingHTTPServer(("127.0.0.1", port), H)
    threading.Thread(target=s.serve_forever, daemon=True).start()


def show(folder, log):
    """For GitHub: small pictures and the steps in the job's log, as the other workflows here do."""
    print("\n".join(l[:300] for l in log.splitlines() if re.search(r"error:|GATE", l))[-9000:])
    try: names = {f["exportedFileName"]: f["suggestedHumanReadableName"] for t in json.load(open(os.path.join(folder, "manifest.json"))) for f in t["attachments"]}
    except OSError: return
    for f, name in sorted(names.items(), key=lambda x: x[1]):
        p, name = os.path.join(folder, f), re.sub(r"_\d+_[0-9A-F-]{36}", "", name)
        if f.endswith(".png"):
            sh("sips", "-Z", "700", "-s", "format", "jpeg", "-s", "formatOptions", "45", p, "--out", p + ".jpg")
            b = base64.b64encode(open(p + ".jpg", "rb").read()).decode()
            print(f"IMG_BEGIN {name}\n" + "\n".join(b[i:i + 4000] for i in range(0, len(b), 4000)) + "\nIMG_END")
        elif "tree" in name:
            print(f"TREE {name}\n" + "\n".join(l[:180] for l in open(p, errors="replace").read().splitlines() if "label:" in l or "identifier:" in l)[:7000] + "\nTREE_END")


REPORTS = os.path.expanduser("~/Library/Logs/DiagnosticReports")


def crashes(since):
    """What macOS wrote down about ClipBridge crashing in the simulator: a crash must not pass for a slow phone."""
    out = []
    for f in sorted(os.listdir(REPORTS) if os.path.isdir(REPORTS) else []):
        p = os.path.join(REPORTS, f)
        if not (f.startswith("ClipBridge") and f.endswith(".ips") and os.path.getmtime(p) >= since): continue
        try:
            d = json.loads(open(p, errors="replace").read().split("\n", 1)[1])
            if "Simulator" not in d.get("procPath", ""): continue   # the Mac's own ClipBridge
            t = next((t for t in d["threads"] if t.get("triggered")), {})
            im = d.get("usedImages", [])
            fr = [f"{x.get('symbol', hex(x.get('imageOffset', 0)))} ({im[x['imageIndex']].get('name', '?')}{', ' + x['sourceFile'] + ':' + str(x.get('sourceLine')) if x.get('sourceFile') else ''})" for x in t.get("frames", [])[:14]]
            out.append((p, f"{d.get('captureTime', '')} {d.get('exception', {})} {d.get('termination', {})} {d.get('asi', '')} thread {t.get('name', t.get('queue', '?'))}: " + " < ".join(fr)))
        except Exception as e: out.append((p, f"{f}: could not be read ({e!r})"))
    return out


def main():
    a = argparse.ArgumentParser()
    a.add_argument("--device", default="iPhone 17 Pro Max"); a.add_argument("--steps", type=int, default=150); a.add_argument("--seed", type=int)
    a.add_argument("--show", action="store_true", help="print the pictures into the output, for GitHub")
    a.add_argument("--ios", help="the iOS version, for example 26.4 (Shortcuts can't run app actions in the 26.5 simulator)")
    a.add_argument("--skip-screens", action="store_true")
    o = a.parse_args()
    out = os.path.join(HERE, "results", re.sub(r"[^A-Za-z0-9]+", "-", o.device).strip("-"))
    shutil.rmtree(out, ignore_errors=True); os.makedirs(out)
    began = time.time()
    udid, ios = simulator(o.device, o.ios)
    print(sh("xcodebuild", "-version").stdout.replace("\n", " "), f"| {o.device}, iOS {ios}, {udid}", flush=True)
    sh("xcrun", "simctl", "boot", udid); sh("xcrun", "simctl", "bootstatus", udid, "-b")
    build = os.path.join(IOS, "build")
    base = ["xcodebuild", "-project", os.path.join(IOS, "ClipBridge.xcodeproj"), "-scheme", "ClipBridge", "-destination", f"id={udid}", "-derivedDataPath", build]
    r = sh(*base, "build-for-testing")
    open(os.path.join(out, "build.log"), "w").write(r.stdout + r.stderr)
    errs = sorted(set(l for l in (r.stdout + r.stderr).splitlines() if "error:" in l))
    result("builds", r.returncode == 0, " | ".join(errs[:40]))
    if r.returncode == 0:
        sh("xcrun", "simctl", "install", udid, os.path.join(build, "Build/Products/Debug-iphonesimulator/ClipBridge.app"))
        allowed = let_paste(udid, ios)
        try: r = sh("xcrun", "simctl", "launch", "--console-pty", "--terminate-running-process", udid, APP, "--selftest", timeout=240); t = r.stdout
        except subprocess.TimeoutExpired as e: t = (e.stdout or b"").decode() + "\ntimed out"
        open(os.path.join(out, "selftest.txt"), "w").write(t)
        result("self-test on the phone", "SELFTEST PASSED" in t, " | ".join(l.strip() for l in t.splitlines() if l.startswith(("PASS", "FAIL", "timed", "one key"))) or t[-300:])

        cmd = [sys.executable, os.path.join(HERE, "human.py"), "--drive", "47911", "--device", udid, "--steps", str(o.steps), "--story", os.path.join(out, "person.txt")]
        for extra, label in (([], "a person copying and pasting in random order"), (["--apple"], "the same with a MacBook and Universal Clipboard")):
            for _ in range(3):
                sh("xcrun", "simctl", "launch", "--terminate-running-process", udid, APP, "--fresh", "--drive", "47911")
                r = sh(*cmd, *extra, *(["--seed", str(o.seed)] if o.seed is not None else []))
                if r.returncode != 3: break
                print("started over: " + next((l for l in r.stdout.splitlines() if l.startswith("STOOD STILL")), "?"), flush=True)
            open(os.path.join(out, "human.log"), "a").write(r.stdout + r.stderr)
            result(label, r.returncode == 0, (r.stdout.strip().splitlines() or [""])[-1] if r.returncode == 0 else (r.stdout + r.stderr)[-6000:])
        sh("xcrun", "simctl", "terminate", udid, APP)

        if not o.skip_screens:
            pcs_server(udid, 47912)
            for name, label, must in (("test1_pairAndCopyBothWays", "pairing and copying by touch", True), ("test2_gate", "what iOS allows from Shortcuts", False),
                                      ("test4_files", "files from a computer, and opening the app sends", True), ("test5_share", "Send to ClipBridge in the share sheet", False),
                                      ("test3_controlCenter", "the paperclip in Control Center", False), ("test6_forget", "removing a machine, forgetting all, pairing again", True)):
                bundle = os.path.join(out, name + ".xcresult")
                again = ""
                for _ in range(2):
                    at = time.time()
                    r = sh(*base, "test-without-building", "-resultBundlePath", bundle, f"-only-testing:UITests/OnScreenTests/{name}",
                           env={**os.environ, "TEST_RUNNER_CB_PCS": "http://127.0.0.1:47912", "TEST_RUNNER_CB_ALLOWED": "1" if allowed else "0"})
                    log = r.stdout + r.stderr
                    # Apple's test tool sometimes loses sight of the app. Once more, but never if the app crashed.
                    if again or r.returncode == 0 or "Lost connection to the application" not in log: break
                    time.sleep(5)
                    if crashes(at): break
                    again = "second try, Xcode lost the app in the first and it had not crashed"
                    shutil.rmtree(bundle, ignore_errors=True)
                open(os.path.join(out, name + ".log"), "w").write(log)
                sh("xcrun", "xcresulttool", "export", "attachments", "--path", bundle, "--output-path", os.path.join(out, name))
                if o.show: show(os.path.join(out, name), log)
                found = [l.strip() for l in log.splitlines() if l.strip().startswith("GATE") or "error:" in l]
                result(label + ("" if must else " (a report)"), r.returncode == 0, " | ".join(([again] if again else []) + found)[:3000])
        time.sleep(5)                               # (macOS takes a moment to write them)
        c = crashes(began)
        for p, _ in c: shutil.copy(p, out)
        result("ClipBridge never crashed", not c, " || ".join(t for _, t in c)[:6000])
    # (the app's own account of the last things it did, for the Shortcuts part)
    data = sh("xcrun", "simctl", "get_app_container", udid, APP, "data").stdout.strip()
    log = os.path.join(data, "Library/Application Support/ClipBridge/log.jsonl")
    if data and os.path.exists(log):
        shutil.copy(log, os.path.join(out, "phone-log.jsonl"))
        print("The phone's log, the end of it:")
        for l in open(log, errors="replace").read().splitlines()[-45:]:
            try: l = json.loads(l)
            except ValueError: print("   (a broken line)", l[:120]); continue
            print("  ", l.get("time", "")[11:], l.get("what"), l.get("peer_name", ""), l.get("src", ""), l.get("note", ""), l.get("kind", ""))
    with open(os.path.join(out, "results.csv"), "w", newline="") as f:
        csv.writer(f).writerows([("test", "result", "note"), *RESULTS])
    bad = [t for t, r, _ in RESULTS if r == "FAIL"]
    print(f"{len(RESULTS) - len(bad)} passed, {len(bad)} failed. Results: {out}")
    raise SystemExit(1 if bad else 0)


if __name__ == "__main__":
    main()
