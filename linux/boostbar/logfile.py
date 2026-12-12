"""Problems go to ~/.local/state/boostbar/boostbar.log, so a bug report can carry them. At 1 MB the log is renamed
to boostbar.old.log (replacing the one before), so the two together never pass 2 MB."""
import os
import sys
import time
import traceback

DIR = os.path.join(os.environ.get('XDG_STATE_HOME') or os.path.expanduser('~/.local/state'), 'boostbar')
PATH = os.path.join(DIR, 'boostbar.log')
LIMIT = 1024 * 1024


def log(message, path=None):
    path = path or PATH
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        if os.path.exists(path) and os.path.getsize(path) > LIMIT:
            os.replace(path, os.path.join(os.path.dirname(path), 'boostbar.old.log'))
        with open(path, 'a') as f:
            f.write('%s  %s\n' % (time.strftime('%Y-%m-%dT%H:%M:%S'), message.rstrip()))
    except OSError:
        pass


def install(version):
    """Uncaught errors are written to the log (and still printed)."""
    def hook(kind, value, tb):
        log('%s\n%s' % (version, ''.join(traceback.format_exception(kind, value, tb))))
        sys.__excepthook__(kind, value, tb)
    sys.excepthook = hook
    log('BoostBar %s started' % version)
