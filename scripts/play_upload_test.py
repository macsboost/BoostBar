#!/usr/bin/env python3
"""play_upload.py against a pretend Google Play: what it sends, what it refuses, and that a failure changes nothing."""
import contextlib, hashlib, http.server, io, json, os, tempfile, threading, unittest
from pathlib import Path

import play_upload as pu

BUNDLE = b"a bundle"


class FakePlay(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass

    def answer(self, status, body=None):
        data = json.dumps(body).encode() if body is not None else b""
        self.send_response(status)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def refuse(self, status, message): self.answer(status, {"error": {"message": message}})

    def handle_any(self):
        s = self.server
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        path = self.path.replace("/androidpublisher/v3/applications/com.macsboost.boostbar", "")
        s.calls.append((self.command, path))
        if self.headers.get("Authorization") != "Bearer t": return self.refuse(401, "Not signed in")
        if (self.command, path) == ("POST", "/edits"): return self.answer(200, {"id": "e1"})
        if (self.command, path) == ("DELETE", "/edits/e1"): return self.answer(204)
        if path == "/edits/e1/bundles" and self.command == "GET": return self.answer(200, {"bundles": s.bundles} if s.bundles else {})
        if path == "/upload/edits/e1/bundles?uploadType=media":
            s.uploaded = body
            return self.answer(200, {"versionCode": s.code})
        if path == "/edits/e1/tracks/production":
            if self.command == "GET": return self.answer(200, {"track": "production", "releases": s.releases})
            s.track = json.loads(body)
            return self.answer(200, s.track)
        if path.startswith("/edits/e1:commit?"):
            if s.commit_error and "changesNotSentForReview" not in path: return self.refuse(*s.commit_error)
            s.committed = path.split("?")[1]
            return self.answer(200, {"id": "e1"})
        self.refuse(404, "No such thing")

    do_GET = do_POST = do_PUT = do_DELETE = handle_any


class Tests(unittest.TestCase):
    def setUp(self):
        self.s = s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), FakePlay)
        s.calls, s.bundles, s.uploaded, s.track, s.committed, s.commit_error = [], [], None, None, None, None
        s.code, s.releases = 609, [{"versionCodes": ["607"], "status": "completed"}]
        threading.Thread(target=s.serve_forever, daemon=True).start()
        self.addCleanup(s.server_close); self.addCleanup(s.shutdown)
        pu.API = f"http://127.0.0.1:{s.server_port}"
        self.dir = tempfile.TemporaryDirectory(); self.addCleanup(self.dir.cleanup)
        self.bundle = Path(self.dir.name) / "a.aab"; self.bundle.write_bytes(BUNDLE)
        os.environ["PLAY_TOKEN"] = "t"
        os.environ.pop("GITHUB_STEP_SUMMARY", None)

    def run_it(self, *args):
        out = io.StringIO()
        with contextlib.redirect_stdout(out): status = pu.main(list(args))
        return status, out.getvalue()

    def upload(self): return self.run_it("upload", "--app", "boostbar", "--version", "0.6.9", "--bundle", str(self.bundle))

    def assertNothingChanged(self):
        self.assertIsNone(self.s.committed)
        self.assertEqual(self.s.calls[-1], ("DELETE", "/edits/e1"))

    def test_upload(self):
        status, out = self.upload()
        self.assertEqual(status, 0, out)
        self.assertIn("sent to Google Play for review", out)
        self.assertEqual(self.s.uploaded, BUNDLE)
        r, = self.s.track["releases"]
        self.assertEqual((r["versionCodes"], r["status"]), (["609"], "completed"))
        self.assertEqual(r["releaseNotes"], [{"language": "en-US", "text": pu.read_notes("boostbar", "0.6.9")}])
        self.assertEqual(self.s.committed, "changesInReviewBehavior=CANCEL_IN_REVIEW_AND_SUBMIT")
        self.assertNotIn(("DELETE", "/edits/e1"), self.s.calls)

    def test_already_there(self):
        for code in ("609", "610"):
            self.s.releases = [{"versionCodes": [code], "status": "completed"}]
            status, out = self.upload()
            self.assertEqual(status, 0); self.assertIn("Nothing to send", out)
            self.assertIsNone(self.s.uploaded); self.assertNothingChanged()

    def test_wrong_bundle(self):
        self.s.code = 608
        status, out = self.upload()
        self.assertEqual(status, 1); self.assertIn("608, not 609", out); self.assertNothingChanged()

    def test_left_by_an_earlier_try(self):
        self.s.bundles = [{"versionCode": 609, "sha256": hashlib.sha256(BUNDLE).hexdigest()}]
        status, out = self.upload()
        self.assertEqual(status, 0, out); self.assertIsNone(self.s.uploaded); self.assertIsNotNone(self.s.committed)

    def test_different_bundle_there(self):
        self.s.bundles = [{"versionCode": 609, "sha256": "00"}]
        status, out = self.upload()
        self.assertEqual(status, 1); self.assertIn("different bundle", out); self.assertNothingChanged()

    def test_google_refuses(self):
        self.s.commit_error = (403, "The caller does not have permission")
        status, out = self.upload()
        self.assertEqual(status, 1); self.assertIn("does not have permission", out); self.assertNothingChanged()

    def test_review_by_hand(self):
        self.s.commit_error = (400, "Changes cannot be sent for review automatically. Please set the query parameter changesNotSentForReview to true.")
        status, out = self.upload()
        self.assertEqual(status, 0); self.assertIn("::warning::", out)
        self.assertEqual(self.s.committed, "changesNotSentForReview=true")

    def test_access_changes_nothing(self):
        status, out = self.run_it("access", "--app", "boostbar")
        self.assertEqual(status, 0); self.assertIn("607", out)
        self.assertIsNone(self.s.track); self.assertNothingChanged()

    def test_notes(self):
        self.assertEqual(self.run_it("notes")[0], 0)
        root = Path(self.dir.name); (root / "docs/play/notes").mkdir(parents=True)
        f = root / "docs/play/notes/boostbar-1.0.0.txt"
        for text in (None, " \n", "x" * 501):
            if text is not None: f.write_text(text)
            with self.assertRaises(pu.Stop): pu.read_notes("boostbar", "1.0.0", root)
        f.write_text("é" * 500); self.assertEqual(len(pu.read_notes("boostbar", "1.0.0", root)), 500)

    def test_version_code(self):
        self.assertEqual((pu.version_code("0.6.9"), pu.version_code("0.5.4"), pu.version_code("1.2.3")), (609, 504, 10203))
        for bad in ("0.6", "0.6.100", "v0.6.9", ""):
            with self.assertRaises(pu.Stop): pu.version_code(bad)


if __name__ == "__main__":
    unittest.main()
