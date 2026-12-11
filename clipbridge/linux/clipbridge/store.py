"""What a member keeps on disk: its two keys, the group, and a few settings. One JSON file, readable only by
the login that owns it. (Beta: the Mac and Windows apps keep the keys in the Keychain and DPAPI; the Linux beta
keeps them in this 0600 file until it moves to the Secret Service.)"""
import json
import os
import threading
import time

from . import crypto as C


class Store:
    def __init__(self, path: str, name: str, platform: str):
        self.path = path
        self._lock = threading.RLock()
        self.d = {}
        if os.path.exists(path):
            with open(path) as f:
                self.d = json.load(f)
        if "sign" not in self.d:
            self.d.update(sign=C.b64(C.Key().raw), agree=C.b64(C.Key().raw), added=int(time.time() * 1000))
        self.d.setdefault("name", name)
        self.d.setdefault("platform", platform)
        self.d.setdefault("enabled", True)
        self.d.setdefault("paused", False)
        self.d.setdefault("display_level", 2)
        self.d.setdefault("keep_seconds", 900)
        self.d.setdefault("route_mode", "auto")
        self.d.setdefault("network_limit_mb", 128)
        self.d.setdefault("relay_url", "https://biz-cord.com/api/clipbridge/v1")
        self.d.setdefault("linked", False)
        self.d.setdefault("group", None)
        self.sign = C.Key(C.unb64(self.d["sign"]))
        self.agree = C.Key(C.unb64(self.d["agree"]))
        self.save()

    @property
    def me(self) -> dict:
        return {"id": C.member_id(self.sign.pub, self.agree.pub), "sign_pub": C.b64(self.sign.pub),
                "agree_pub": C.b64(self.agree.pub), "name": self.d["name"], "platform": self.d["platform"],
                "added": self.d["added"]}

    def save(self):
        with self._lock:
            os.makedirs(os.path.dirname(self.path) or ".", exist_ok=True)
            tmp = self.path + ".tmp"
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, "w") as f:
                json.dump(self.d, f, indent=1)
            os.replace(tmp, self.path)

    def get(self, k, default=None):
        return self.d.get(k, default)

    def set(self, k, v):
        with self._lock:
            self.d[k] = v
            self.save()
