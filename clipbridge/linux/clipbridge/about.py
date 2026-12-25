"""The standalone app's own things, which BoostBar has its own versions of: About, and looking for a newer ClipBridge.

ClipBridge's releases are tags named clipbridge-v<version> in BoostBar's repository. GitHub's "latest release" there is
always BoostBar's, so this reads the tags. It asks at start and once a day, sends nothing but the request, and never
installs by itself: a newer version shows in the menu and opens its download page."""
import json
import os
import re
import urllib.request

TAGS = "https://api.github.com/repos/macsboost/BoostBar/git/matching-refs/tags/clipbridge-v"


def version():
    """The package writes VERSION beside this file; run from the repository, it is clipbridge/VERSION."""
    here = os.path.dirname(os.path.abspath(__file__))
    for p in (os.path.join(here, "VERSION"), os.path.join(here, "..", "..", "VERSION")):
        try:
            with open(p) as f:
                return f.read().strip()
        except OSError:
            pass
    return "0.0.0"


def about_url():
    """MacsBoost's About page: Shop at Amazon, and Buy Mac an Energy Drink."""
    return "https://biz-cord.com/boostbar/about.html?ref=clipbridge&app=ClipBridge&from=app&platform=linux&v=" + version()


def download_url(v):
    return "https://github.com/macsboost/BoostBar/releases/tag/clipbridge-v" + v


def _key(v):
    return tuple(int(x) for x in v.split("."))


def newest(answer):
    """The highest clipbridge-v version in GitHub's answer, or None."""
    vs = [m.group(1) for r in json.loads(answer) if (m := re.fullmatch(r"refs/tags/clipbridge-v(\d+(?:\.\d+)*)", r.get("ref", "")))]
    return max(vs, key=_key) if vs else None


def newer():
    """A newer version's number, or None when this is the newest. Raises when GitHub can't be reached."""
    r = urllib.request.Request(TAGS, headers={"Accept": "application/vnd.github+json", "User-Agent": "ClipBridge/" + version()})
    with urllib.request.urlopen(r, timeout=15) as f:
        v = newest(f.read())
    return v if v and _key(v) > _key(version()) else None
