#!/usr/bin/env python3
"""The published ClipBridge for Linux, as installed from its .deb, with one thing done for the person: an invite is opened
at the start and the phone that types its code is approved (pairing is done before the recording starts)."""
import faulthandler
import sys
faulthandler.dump_traceback_later(25)
sys.path.insert(0, "/usr/lib/clipbridge")
from gi.repository import GLib                       # noqa: E402
from clipbridge import app, __main__ as m            # noqa: E402


class Shell(app.Shell):
    def __init__(self, *a):
        super().__init__(*a)
        GLib.timeout_add_seconds(2, self._invite)

    def _invite(self):
        if len(self.e.members()) < 1:
            if not self.e.invite_open():
                open(sys.argv[1], "w").write(self.e.start_invite())
            return True
        return False

    def join_request(self, peer, sas, respond):
        print("approving", peer.get("name"), sas, flush=True)
        respond(True)


app.Shell = Shell
m.main()
