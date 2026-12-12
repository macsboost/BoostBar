"""Looks for a newer BoostBar. Installed from the apt repository (the stable or the beta channel), it reads that channel's
package list and says which apt command brings it up to date. Installed from a downloaded .deb, it reads the latest
published GitHub release (drafts are never seen) and opens the download of the .deb. It never installs anything."""
import json
import os
import platform
import re
import threading
import urllib.error
import urllib.request

REPO = 'macsboost/BoostBar'
RELEASES = 'https://github.com/%s/releases' % REPO


def current_version():
    for p in (os.path.join(os.path.dirname(__file__), 'VERSION'), os.path.join(os.path.dirname(__file__), '..', '..', 'VERSION')):
        try:
            with open(p) as f:
                return f.read().strip()
        except OSError:
            pass
    return '0.0.0'


APT_URL = 'https://macsboost.github.io/BoostBar/apt'
APT_LIST = '/etc/apt/sources.list.d/boostbar.list'
APT_COMMAND = 'sudo apt update && sudo apt install boostbar'


def installed_version():
    """What apt calls the installed package (1.3.149~beta3); VERSION when run from the source tree."""
    try:
        with open(os.path.join(os.path.dirname(__file__), 'DEBVERSION')) as f:
            return f.read().strip()
    except OSError:
        return current_version()


def arch():
    """This PC, the way Debian names it."""
    return {'aarch64': 'arm64', 'arm64': 'arm64'}.get(platform.machine().lower(), 'amd64')


def from_apt(path=APT_LIST):
    """BoostBar's apt repository is set up on this computer, so apt is what updates it."""
    try:
        with open(path) as f:
            return 'BoostBar/apt' in f.read()
    except OSError:
        return False


def apt_channel(path=APT_LIST):
    """Which channel this computer's apt line follows: 'stable' or 'beta' (the line's suite, after the address)."""
    try:
        with open(path) as f:
            for line in f:
                parts = line.split('#', 1)[0].split()
                for i, p in enumerate(parts):
                    if 'BoostBar/apt' in p and i + 1 < len(parts):
                        return 'stable' if parts[i + 1] == 'stable' else 'beta'
    except OSError:
        pass
    return 'beta'


def deb_newer(a, b):
    """True if package version a is newer than b, the way apt orders them: 1.3.149~beta2 is newer than
    1.3.149~beta1 and older than 1.3.149."""
    def key(v):
        base, _, beta = v.partition('~beta')
        parts = [int(m.group()) if (m := re.match(r'\d+', x)) else 0 for x in base.split('.')]
        parts += [0] * (6 - len(parts))
        m = re.match(r'\d+', beta)
        return parts, (int(m.group()) if m else (float('inf') if '~' not in v else 0))
    return key(a) > key(b)


def newest_in_packages(text):
    """The newest boostbar Version in an apt Packages list, or None."""
    best = None
    name = None
    for line in text.splitlines():
        if line.startswith('Package:'):
            name = line.split(':', 1)[1].strip()
        elif line.startswith('Version:') and name == 'boostbar':
            v = line.split(':', 1)[1].strip()
            if best is None or deb_newer(v, best):
                best = v
    return best


def is_newer(a, b):
    """True if version a is newer than b ("1.3.148" > "1.3.147"; a "-beta" suffix is ignored)."""
    def parts(v):
        out = []
        for x in v.split('-')[0].split('.'):
            m = re.match(r'\d+', x)
            out.append(int(m.group()) if m else 0)
        return out
    pa, pb = parts(a), parts(b)
    n = max(len(pa), len(pb))
    pa += [0] * (n - len(pa))
    pb += [0] * (n - len(pb))
    return pa > pb


def plain_notes(body, limit=280):
    """The first paragraph with words in it, without headings, Markdown symbols or links."""
    if not body:
        return ''
    rules = [(r'!\[[^\]]*\]\([^)]*\)', ''), (r'\[([^\]]*)\]\([^)]*\)', r'\1'), (r'https?://\S+', ''),
             (r'(?m)^\s*([-*+]|\d+\.)\s+', ''), (r'(?m)^\s*>\s?', ''), (r'[*_`~]+', ''), (r'\s+', ' ')]
    for para in body.replace('\r', '').split('\n\n'):
        p = '\n'.join(l for l in para.split('\n') if not l.strip().startswith('#'))
        for pattern, repl in rules:
            p = re.sub(pattern, repl, p)
        p = p.strip()
        if not p or p.lower().startswith('full changelog'):
            continue
        return p if len(p) <= limit else p[:limit].strip() + '…'
    return ''


def pick_deb(assets, version, arch_='amd64'):
    """The download link of boostbar_<version>_<arch>.deb among a release's assets, or None. Only that exact name: a
    stray or oddly named .deb on the release is never offered."""
    want = 'boostbar_%s_%s.deb' % (version, arch_)
    for a in assets or []:
        if a.get('name') == want and a.get('browser_download_url'):
            return a['browser_download_url']
    return None


def friendly(e):
    if isinstance(e, urllib.error.HTTPError):
        if e.code in (403, 429):
            return 'GitHub is limiting how often this computer can check. Try again in an hour.'
        if e.code == 404:
            return 'No releases are published yet.'
        return 'GitHub answered with an error (HTTP %d). Try again later.' % e.code
    if isinstance(e, (urllib.error.URLError, OSError)):
        return "This computer seems to be offline, or GitHub can't be reached."
    return str(e)


def check(done):
    """Calls done(release_or_None, error_or_None) on a worker thread. release is a dict: version, notes, url."""
    def work():
        try:
            if from_apt():
                req = urllib.request.Request('%s/dists/%s/main/binary-%s/Packages' % (APT_URL, apt_channel(), arch()),
                                             headers={'User-Agent': 'BoostBar-Linux'})
                with urllib.request.urlopen(req, timeout=15) as r:
                    v = newest_in_packages(r.read().decode('utf-8', 'replace'))
                done({'version': v or installed_version(), 'notes': '', 'url': APT_URL, 'has_deb': False, 'apt': True}, None)
                return
            req = urllib.request.Request('https://api.github.com/repos/%s/releases/latest' % REPO,
                                         headers={'User-Agent': 'BoostBar-Linux', 'Accept': 'application/vnd.github+json'})
            with urllib.request.urlopen(req, timeout=15) as r:
                rel = json.loads(r.read().decode('utf-8'))
            version = (rel.get('tag_name') or '').lstrip('v')
            deb = pick_deb(rel.get('assets'), version, arch())
            done({'version': version, 'notes': plain_notes(rel.get('body')), 'url': deb or rel.get('html_url') or RELEASES,
                  'has_deb': deb is not None, 'apt': False}, None)
        except Exception as e:
            done(None, friendly(e))
    threading.Thread(target=work, daemon=True).start()
