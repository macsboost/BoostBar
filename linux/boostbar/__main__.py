import sys

from . import selftest
from .updater import current_version


def main():
    argv = sys.argv
    if '--version' in argv:
        print('BoostBar', current_version())
        return 0
    r = selftest.run(argv)
    if r is not None:
        return r
    from .app import main as app_main
    return app_main()


if __name__ == '__main__':
    sys.exit(main())
