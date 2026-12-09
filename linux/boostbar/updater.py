"""Looks for a newer BoostBar on GitHub (the latest published release; drafts are never seen). The beta doesn't
install updates itself: it says what's new and opens the download of the .deb."""
import json
import os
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


def pick_deb(assets, version):
    """The download link of boostbar_<version>_amd64.deb among a release's assets, or None. Only that exact name: a
    stray or oddly named .deb on the release is never offered."""
    want = 'boostbar_%s_amd64.deb' % version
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
            req = urllib.request.Request('https://api.github.com/repos/%s/releases/latest' % REPO,
                                         headers={'User-Agent': 'BoostBar-Linux', 'Accept': 'application/vnd.github+json'})
            with urllib.request.urlopen(req, timeout=15) as r:
                rel = json.loads(r.read().decode('utf-8'))
            version = (rel.get('tag_name') or '').lstrip('v')
            deb = pick_deb(rel.get('assets'), version)
            done({'version': version, 'notes': plain_notes(rel.get('body')), 'url': deb or rel.get('html_url') or RELEASES,
                  'has_deb': deb is not None}, None)
        except Exception as e:
            done(None, friendly(e))
    threading.Thread(target=work, daemon=True).start()
