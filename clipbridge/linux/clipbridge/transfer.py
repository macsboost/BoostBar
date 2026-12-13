"""0.4.16: putting received files on disk under their exact names, with a .zip in place of anything the disk
refuses, and the small zip writer that makes those. Mirrored in the Mac (Files.swift) and Windows (Files.cs) apps;
see PROTOCOL.md section 12."""
import os
import struct
import time
import unicodedata
import zlib

STAGING = ".cb-staging"
ZIP_NAME_BYTES = 240          # a zip's own name, in UTF-8 bytes, before ".zip" and any " (2)"
_BAD = set('<>:"/\\|?*')
_RESERVED = {"CON", "PRN", "AUX", "NUL"} | {f"COM{i}" for i in range(1, 10)} | {f"LPT{i}" for i in range(1, 10)}


def zip_name(name):
    """A name for the .zip that stands in for `name`: valid on all three systems, the original otherwise kept,
    shortened only when it is very long."""
    n = "".join("_" if c in _BAD or ord(c) < 32 else c for c in name).rstrip(". ")
    if not n:
        n = "_"
    if n.split(".")[0].upper() in _RESERVED:
        n = "_" + n
    if len(n.encode("utf-8")) > ZIP_NAME_BYTES:
        out, size = "", 0
        for ch in n:                            # whole characters only, then a sign that it was shortened
            b = len(ch.encode("utf-8"))
            if size + b > ZIP_NAME_BYTES - 3:
                break
            out += ch
            size += b
        while out and unicodedata.combining(out[-1]):
            out = out[:-1]
        n = out + "…"
    return n + ".zip"


def _dos_time(mtime_ms):
    t = time.localtime(max(315532800, mtime_ms / 1000) if mtime_ms else time.time())
    y = min(max(t.tm_year, 1980), 2107)
    return (t.tm_hour << 11) | (t.tm_min << 5) | (t.tm_sec // 2), ((y - 1980) << 9) | (t.tm_mon << 5) | t.tm_mday


class ZipWriter:
    """A .zip with no compression (any size, fast), UTF-8 names, and ZIP64 when it needs it."""
    def __init__(self, path):
        self.f = open(path, "xb")
        self.entries = []

    def _entry(self, name, crc, size, mtime_ms, is_dir):
        n = name.encode("utf-8")
        tm, dt = _dos_time(mtime_ms)
        off = self.f.tell()
        big = size >= 0xFFFFFFFF
        extra = struct.pack("<HHQQ", 1, 16, size, size) if big else b""
        sz = 0xFFFFFFFF if big else size
        self.f.write(struct.pack("<IHHHHHIIIHH", 0x04034B50, 45 if big else 20, 0x0800, 0, tm, dt, crc, sz, sz,
                                 len(n), len(extra)) + n + extra)
        self.entries.append((n, crc, size, tm, dt, off, is_dir))

    def add_dir(self, name, mtime_ms=0):
        self._entry(name.rstrip("/") + "/", 0, 0, mtime_ms, True)

    def add_file(self, name, src, mtime_ms=0):
        crc, size = 0, 0
        with open(src, "rb") as f:
            while True:
                b = f.read(1 << 20)
                if not b:
                    break
                crc, size = zlib.crc32(b, crc), size + len(b)
        self._entry(name, crc & 0xFFFFFFFF, size, mtime_ms, False)
        with open(src, "rb") as f:
            while True:
                b = f.read(1 << 20)
                if not b:
                    break
                self.f.write(b)

    def close(self):
        cd_start = self.f.tell()
        for n, crc, size, tm, dt, off, is_dir in self.entries:
            big_size, big_off = size >= 0xFFFFFFFF, off >= 0xFFFFFFFF
            extra = b""
            if big_size or big_off:
                vals = ([size, size] if big_size else []) + ([off] if big_off else [])
                extra = struct.pack("<HH", 1, 8 * len(vals)) + b"".join(struct.pack("<Q", v) for v in vals)
            sz = 0xFFFFFFFF if big_size else size
            self.f.write(struct.pack("<IHHHHHHIIIHHHHHII", 0x02014B50, 45, 45 if extra else 20, 0x0800, 0, tm, dt,
                                     crc, sz, sz, len(n), len(extra), 0, 0, 0, 0x10 if is_dir else 0,
                                     0xFFFFFFFF if big_off else off) + n + extra)
        cd_end = self.f.tell()
        count, cd_size = len(self.entries), cd_end - cd_start
        if count >= 0xFFFF or cd_start >= 0xFFFFFFFF or cd_size >= 0xFFFFFFFF:
            self.f.write(struct.pack("<IQHHIIQQQQ", 0x06064B50, 44, 45, 45, 0, 0, count, count, cd_size, cd_start))
            self.f.write(struct.pack("<IIQI", 0x07064B50, 0, cd_end, 1))
            self.f.write(struct.pack("<IHHHHIIH", 0x06054B50, 0, 0, 0xFFFF, 0xFFFF, 0xFFFFFFFF, 0xFFFFFFFF, 0))
        else:
            self.f.write(struct.pack("<IHHHHIIH", 0x06054B50, 0, 0, count, count, cd_size, cd_start, 0))
        self.f.close()


class Placer:
    """Puts received folders and files into `dest` under their exact names. Anything the disk refuses (a name it
    can't hold, one too long, or two names it treats as the same) goes into a .zip in the same place instead, with
    the exact name inside. Files arrive as finished temporary files and are moved into place."""

    def __init__(self, dest):
        self.dest = dest
        self.created = set()          # relative paths made here under their exact names
        self.roots = {}               # relative folder -> (ZipWriter, zip path) holding it and everything inside
        self.zipped = []              # (original relative path, zip path) for the log
        self.tops = []                # what ended up at the top of dest, in order
        os.makedirs(os.path.join(dest, STAGING), exist_ok=True)

    def staging(self, i):
        return os.path.join(self.dest, STAGING, f"{i}.part")

    def _abs(self, rel):
        return os.path.join(self.dest, *rel.split("/"))

    def _top(self, p):
        if p not in self.tops:
            self.tops.append(p)

    def _root_of(self, rel):
        parts = rel.split("/")
        for k in range(len(parts) - 1, 0, -1):
            r = "/".join(parts[:k])
            if r in self.roots:
                return r
        return None

    def _free_zip(self, parent_rel, name):
        folder = self._abs(parent_rel) if parent_rel else self.dest
        z = zip_name(name)
        stem, n = z[:-4], 2
        while os.path.lexists(os.path.join(folder, z)):
            z = f"{stem} ({n}).zip"
            n += 1
        return os.path.join(folder, z)

    def _make_root(self, rel, mtime=0):
        parent, _, name = rel.rpartition("/")
        zp = self._free_zip(parent, name)
        try:
            zw = ZipWriter(zp)
        except OSError:                          # even the zip's name won't do: a plain one
            zp = os.path.join(self._abs(parent) if parent else self.dest, f"clipbridge-{len(self.zipped) + 1}.zip")
            zw = ZipWriter(zp)
        zw.add_dir(name, mtime)
        self.roots[rel] = (zw, zp)
        self.zipped.append((rel, zp))
        if not parent:
            self._top(zp)

    def _ensure_dir(self, rel):
        """Makes a folder under its exact name (and its parents); False if the disk refused it."""
        if not rel or rel in self.created:
            return True
        parent = rel.rpartition("/")[0]
        if not self._ensure_dir(parent):
            return False
        p = self._abs(rel)
        try:
            if os.path.lexists(p):               # something made here under another case or form of the name
                raise FileExistsError(p)
            os.mkdir(p)
            self.created.add(rel)
            if "/" not in rel:
                self._top(p)
            return True
        except OSError:
            self._make_root(rel)
            return False

    def _arc(self, root, rel):
        base = root.rpartition("/")[0]
        return rel[len(base) + 1:] if base else rel

    def add_dir(self, rel, mtime=0):
        if self._root_of(rel + "/x") is None:
            self._ensure_dir(rel)                # may turn this folder or a parent into a zip
        root = self._root_of(rel + "/x")
        if root is not None and root != rel:
            self.roots[root][0].add_dir(self._arc(root, rel), mtime)

    def add_file(self, rel, temp, mtime=0):
        """Moves a finished temporary file into place. Returns the zip it went into, or None."""
        parent, _, name = rel.rpartition("/")
        if parent and self._root_of(rel) is None:
            self._ensure_dir(parent)             # may turn the folder into a zip
        root = self._root_of(rel)
        if root is not None:
            zw, zp = self.roots[root]
            zw.add_file(self._arc(root, rel), temp, mtime)
            os.remove(temp)
            return zp
        p = self._abs(rel)
        try:
            if os.path.lexists(p):
                raise FileExistsError(p)
            if mtime:
                os.utime(temp, (mtime / 1000, mtime / 1000))
            os.rename(temp, p)
            if os.path.lexists(temp) or not os.path.lexists(p):
                raise OSError("rename did not take")
            self.created.add(rel)
            if not parent:
                self._top(p)
            return None
        except OSError:
            zp = self._free_zip(parent, name)
            zw = ZipWriter(zp)
            zw.add_file(name, temp, mtime)
            zw.close()
            os.remove(temp)
            self.zipped.append((rel, zp))
            if not parent:
                self._top(zp)
            return zp

    def close(self):
        for zw, _ in self.roots.values():
            zw.close()
        self.roots = {}
        try:
            os.rmdir(os.path.join(self.dest, STAGING))
        except OSError:
            pass
        return self.tops


def place_bundle(dest, files, dirs):
    """Writes a received files bundle into `dest`: (top-level paths, [(original, zip path)])."""
    pl = Placer(dest)
    for d in dirs:
        pl.add_dir(d)
    for i, (name, data, mtime) in enumerate(files):
        t = pl.staging(i)
        with open(t, "wb") as f:
            f.write(data)
        pl.add_file(name, t, mtime)
    return pl.close(), pl.zipped
