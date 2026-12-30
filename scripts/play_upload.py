#!/usr/bin/env python3
"""Puts a released Android bundle into production on Google Play and sends it for review.

Used by .github/workflows/google-play.yml; how it is set up is in docs/google-play.md. Standard library only.

  play_upload.py notes                              every app's version has release notes Google Play will take
  play_upload.py access  --app boostbar             sign-in and permissions work; changes nothing
  play_upload.py upload  --app boostbar --version 0.6.9 --bundle BoostBar-Android.aab

Everything goes into one "edit", which Google applies all at once when it is committed. Until then nothing changes on
Google Play, and an edit that fails part way is thrown away. The access token is read from PLAY_TOKEN.
"""
import argparse, hashlib, json, os, re, sys, urllib.error, urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
APPS = {
    "boostbar": ("com.macsboost.boostbar", "android/VERSION"),
    "clipbridge": ("com.macsboost.clipbridge", "clipbridge/android/VERSION"),
}
NOTES_LIMIT = 500   # Google Play's limit for one language
API = os.environ.get("PLAY_API", "https://androidpublisher.googleapis.com")


class Refused(Exception):
    def __init__(self, status, text):
        self.status, self.text = status, text
        try:
            self.message = json.loads(text)["error"]["message"]
        except (ValueError, KeyError, TypeError):
            self.message = text[:300]
        super().__init__(f"Google Play said no ({status}): {self.message}")


class Stop(Exception):
    """Something is wrong; nothing was changed on Google Play."""


def version_code(version):
    """The same sum as versionCode in the two app/build.gradle.kts files."""
    if not re.fullmatch(r"\d+\.\d{1,2}\.\d{1,2}", version):
        raise Stop(f"Not a version like 0.6.9: {version!r}")
    a, b, c = map(int, version.split("."))
    return a * 10000 + b * 100 + c


def read_notes(app, version, root=ROOT):
    path = root / "docs/play/notes" / f"{app}-{version}.txt"
    name = path.relative_to(root)
    if not path.is_file():
        raise Stop(f"{name} is missing: write what's new in {version} for people on Google Play.")
    text = path.read_text(encoding="utf-8").strip()
    if not text:
        raise Stop(f"{name} is empty.")
    if len(text) > NOTES_LIMIT:
        raise Stop(f"{name} is {len(text)} characters; Google Play takes {NOTES_LIMIT}.")
    return text


class Play:
    def __init__(self, package, token):
        self.package, self.token = package, token

    def call(self, method, path, body=None, data=None, upload=False):
        url = f"{API}{'/upload' if upload else ''}/androidpublisher/v3/applications/{self.package}{path}"
        headers = {"Authorization": f"Bearer {self.token}"}
        if body is not None:
            data, headers["Content-Type"] = json.dumps(body).encode(), "application/json"
        elif upload:
            headers["Content-Type"] = "application/octet-stream"
        elif method == "POST":
            data = b""
        request = urllib.request.Request(url, data=data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(request, timeout=300) as r:
                text = r.read()
        except urllib.error.HTTPError as e:
            raise Refused(e.code, e.read().decode("utf-8", "replace")) from None
        return json.loads(text) if text else {}

    def production_codes(self, edit):
        track = self.call("GET", f"/edits/{edit}/tracks/production")
        return [int(c) for r in track.get("releases", []) for c in r.get("versionCodes", [])]

    def drop(self, edit):
        try:
            self.call("DELETE", f"/edits/{edit}")
        except (Refused, OSError):
            pass   # an edit nobody commits expires by itself


def access(play):
    edit = play.call("POST", "/edits")["id"]
    try:
        codes = play.production_codes(edit)
    finally:
        play.drop(edit)
    return f"Signed in to Google Play for {play.package}. In production: {max(codes, default='nothing')}. Nothing was changed."


def upload(play, app, version, bundle, notes):
    code = version_code(version)
    data = Path(bundle).read_bytes()
    edit = play.call("POST", "/edits")["id"]
    committed = False
    try:
        newest = max(play.production_codes(edit), default=0)
        if newest >= code:
            return f"{app} {version} ({code}) is not newer than what Google Play has ({newest}). Nothing to send."
        # a bundle left by an earlier try can't be uploaded twice: use it if it is this very file
        sha = hashlib.sha256(data).hexdigest()
        there = {int(b["versionCode"]): b.get("sha256", "").lower()
                 for b in play.call("GET", f"/edits/{edit}/bundles").get("bundles", [])}
        if code not in there:
            got = int(play.call("POST", f"/edits/{edit}/bundles?uploadType=media", data=data, upload=True)["versionCode"])
            if got != code:
                raise Stop(f"The bundle is version code {got}, not {code} ({version}).")
        elif there[code] != sha:
            raise Stop(f"Google Play already holds a different bundle as {version} ({code}). Give the app a new version.")
        play.call("PUT", f"/edits/{edit}/tracks/production", {"track": "production", "releases": [{
            "name": f"{code} ({version})", "versionCodes": [str(code)], "status": "completed",
            "releaseNotes": [{"language": "en-US", "text": notes}]}]})
        # a version still in review gives way to this newer one
        commit = f"/edits/{edit}:commit?changesInReviewBehavior=CANCEL_IN_REVIEW_AND_SUBMIT"
        try:
            play.call("POST", commit)
            result = f"{app} {version} ({code}) was sent to Google Play for review, for production at 100%."
        except Refused as e:
            # after a rejection Google wants a person to press the button
            if e.status != 400 or "changesNotSentForReview" not in e.message:
                raise
            play.call("POST", f"/edits/{edit}:commit?changesNotSentForReview=true")
            result = (f"{app} {version} ({code}) is on Google Play but NOT sent for review: Google wants that done by hand. "
                      "Open Play Console > Publishing overview and press Send for review.")
            print(f"::warning::{result}")
        committed = True
        return result
    finally:
        if not committed:
            play.drop(edit)


def main(argv=None):
    p = argparse.ArgumentParser()
    p.add_argument("what", choices=["notes", "access", "upload"])
    p.add_argument("--app", choices=APPS)
    p.add_argument("--version")
    p.add_argument("--bundle")
    a = p.parse_args(argv)
    try:
        if a.what == "notes":
            for app, (_, file) in APPS.items():
                version = (ROOT / file).read_text().strip()
                version_code(version)
                print(f"{app} {version}: {len(read_notes(app, version))} characters of release notes")
            return 0
        if not a.app or (a.what == "upload" and not (a.version and a.bundle)):
            p.error("--app is needed, and --version and --bundle to upload")
        token = os.environ.get("PLAY_TOKEN")
        if not token:
            raise Stop("PLAY_TOKEN is empty.")
        play = Play(APPS[a.app][0], token)
        if a.what == "access":
            result = access(play)
        else:
            result = upload(play, a.app, a.version, a.bundle, read_notes(a.app, a.version))
    except (Stop, Refused, OSError) as e:
        print(f"::error::{e}")
        return 1
    print(result)
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as f:
            f.write(f"{result}\n\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
