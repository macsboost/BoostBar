"""What the paperclip's hover says about a copy from another machine: a picture, the beginning of a text, or facts about
files, shown in the radar's place for 2 minutes and never bigger than it (Dec 28, 2026; the Mac's Preview.swift and
Windows' Preview.cs show the same). Kept in memory only, never logged or saved. The drawing is in preview_draw.py."""
import hashlib
import shutil
import time
from urllib.parse import urlsplit

SECONDS = 120                         # how long after it arrived a copy is shown
FIRST_MAX = 10 * 1024 * 1024          # the biggest first picture fetched only to show it


def size_text(n):
    """1.4 GB, 3.2 MB, 640 KB, 12 bytes."""
    if n < 1024:
        return f"{n} {'byte' if n == 1 else 'bytes'}"
    if n < 1024 ** 2:
        return f"{n / 1024:.1f} KB" if n < 10240 else f"{n / 1024:.0f} KB"
    return f"{n / 1024 ** 2:.1f} MB" if n < 1024 ** 3 else f"{n / 1024 ** 3:.1f} GB"


def some(n, one, many):
    return f"{n:,} {one if n == 1 else many}"


_KINDS = {}
for _names, _one, _many in (("jpg jpeg png heic heif gif webp tif tiff bmp dng avif", "photo", "photos"),
                            ("mov mp4 m4v avi mkv webm", "video", "videos"), ("pdf", "PDF", "PDFs"),
                            ("mp3 m4a wav aac flac aif aiff ogg", "audio file", "audio files"),
                            ("doc docx pages rtf txt md odt", "document", "documents"),
                            ("xls xlsx csv numbers ods", "spreadsheet", "spreadsheets"),
                            ("ppt pptx key odp", "presentation", "presentations"),
                            ("zip 7z rar gz tar dmg iso", "archive", "archives")):
    for _e in _names.split():
        _KINDS[_e] = (_one, _many)


def ending(name):
    last = name.rsplit("/", 1)[-1]
    dot = last.rfind(".")
    return last[dot + 1:].lower() if dot > 0 else ""


def kind(name):
    return _KINDS.get(ending(name))


def is_picture(name):
    return (kind(name) or ("",))[0] == "photo"


def kind_name(name):
    """PDF, HEIC photo, ZIP archive, XYZ file, file."""
    e, k = ending(name).upper(), kind(name)
    return (f"{e} file" if e else "file") if k is None else "PDF" if k[0] == "PDF" else f"{e} {k[0]}"


class TextFacts:
    """The beginning of a text, and how much there is."""

    def __init__(self, s):
        t = s.replace("\r\n", "\n").replace("\r", "\n")
        self.chars = len(t)
        trimmed = t.strip("\n")
        self.lines = trimmed.count("\n") + 1 if trimmed else 0
        self.head = "\n".join(trimmed[:1500].split("\n")[:30]).replace("\t", "    ")
        self.site = self.rest = None                      # a link: its site name, and the rest of the address
        one = t.strip()
        if len(one) < 4000 and one.lower().startswith(("http://", "https://")) and not any(c.isspace() for c in one):
            try:
                host = urlsplit(one).hostname
            except ValueError:
                host = None
            if host:
                self.site = host[4:] if host.startswith("www.") else host
                rest = one[one.lower().index(host) + len(host):] if host in one.lower() else ""
                self.rest = "" if rest == "/" else rest

    @property
    def count(self):
        """1,240 characters, 18 lines"""
        return some(self.chars, "character", "characters") + (f", {self.lines:,} lines" if self.lines > 1 else "")


class FileFacts:
    """Files and folders of a copy: what to show of them. files: [(relative name, size, mtime_ms)], dirs: [name]."""

    def __init__(self, files, dirs):
        size, folder, order = {}, set(), []
        for d in dirs:
            t = d.split("/")[0]
            folder.add(t)
            if t not in size:
                size[t] = 0
                order.append(t)
        for n, z, _ in files:
            t = n.split("/")[0]
            if "/" in n:
                folder.add(t)
            if t not in size:
                size[t] = 0
                order.append(t)
            size[t] += z
        every = sorted(((n, size[n], n in folder) for n in order), key=lambda r: -r[1])
        self.rows, self.more = every[:5], max(0, len(every) - 5)      # the five biggest, and how many aren't shown
        self.files, self.folders, self.size = len(files), len(folder), sum(z for _, z, _ in files)
        pics = [i for i, f in enumerate(files) if is_picture(f[0])]
        self.pictures, self.first_picture = len(pics), pics[0] if pics else None
        self.others = self.files - self.pictures
        count = some(self.files, "file", "files")
        self.line = ""
        if len(every) == 1:
            self.title = every[0][0]
            if every[0][2]:
                self.line = f"{count}, {size_text(self.size)}" + self._kinds(files)
            else:
                m = files[0][2]
                self.line = f"{kind_name(self.title)}, {size_text(self.size)}" + (
                    ", changed " + time.strftime("%b %-d, %Y", time.localtime(m / 1000)) if m else "")
        else:
            self.title = count + (", " + some(self.folders, "folder", "folders") if self.folders else "") + ", " + size_text(self.size)

    @staticmethod
    def _kinds(files):
        n, other = {}, 0
        for f in files:
            k = kind(f[0])
            if k is None:
                other += 1
            else:
                n[k] = n.get(k, 0) + 1
        top = sorted(n.items(), key=lambda x: (-x[1], x[0][0]))
        other += sum(c for _, c in top[3:])
        out = [some(c, *k) for k, c in top[:3]]
        if other and out:
            out.append(f"{other:,} other")
        return "\n" + ", ".join(out) if out else ""


def status(here, size, who, linked, rate, free, on_paste=True):
    """The useful line under files: whether a paste gets them, and how long it takes."""
    if here:
        return "Ready to paste"
    if not linked:
        return f"{who or 'The other machine'} isn't connected"
    if free is not None and free < size + 64 * 1024 ** 2:
        return f"Not enough room on this disk: needs {size_text(size)}"
    say = "Sent when you paste" if on_paste else "Press Get Files in ClipBridge's window"
    if not rate:
        return say
    s = max(1, size / rate)
    return say + ", about " + (f"{s:.0f} s" if s < 90 else f"{s / 60:.0f} min" if s < 5400 else f"{s / 3600:.0f} h")


class CopyPreview:
    """One copy from another machine, ready to be shown."""

    def __init__(self, who, text=None, files=None, image=None, width=0, height=0):
        self.who, self.text, self.files = who, text, files
        self.image, self.width, self.height = image, width, height    # a picture, or the first picture among files
        self.at = time.time()
        self.here = True                                              # False: files that are sent when pasted
        self.on_paste = True                                          # False: this machine needs Get Files
        self.origin, self.meta, self.manifest, self.asked = "", None, None, False
        self.sent = None                # Dec 2026: a copy made here: the tag says where it went ("Sent · 3 machines")

    @property
    def tag(self):
        return self.sent or "ClipBridge \u00b7 " + (self.who or "another machine")

    @property
    def picture_tag(self):
        """1 of 6 images, 2 other files"""
        f = self.files
        if f is None or self.image is None or not f.pictures or f.files < 2:
            return None
        return ("1 image" if f.pictures == 1 else f"1 of {f.pictures:,} images") + (
            ", " + some(f.others, "other file", "other files") if f.others else "")

    def status(self, engine):
        if self.here or engine is None:
            return status(self.here, 0, self.who, True, 0, None, self.on_paste)
        try:
            free = shutil.disk_usage(__import__("os").path.expanduser("~")).free
        except OSError:
            free = None
        past = [t for t in list(engine.transfers.values()) if t.state == "done" and t.done_bytes > 262144
                and (t.peers.get(self.origin) or {}).get("path") == "network"]
        rate = max(past, key=lambda t: t.finished or 0).avg_rate() if past else 0
        return status(False, self.files.size, self.who, engine.session_for(self.origin, "network") is not None, rate, free, self.on_paste)


# What a copy is, for telling whether the same copy is still on the clipboard after a clipboard manager put it back.

def text_mark(s):
    return ("text", hashlib.sha256(s.replace("\r\n", "\n").strip("\n").encode("utf-8", "replace")).digest())


def names_mark(names):
    return ("files", tuple(sorted(names)))


def picture_mark(width, height, grey):
    """`grey`: 256 bytes, the picture as 16 by 16 greys, so another format of the same picture is recognised."""
    return ("picture", max(width, height), min(width, height), bytes(grey))


def same(a, b):
    if a is None or b is None or a[0] != b[0]:
        return False
    if a[0] != "picture":
        return a == b
    d = [abs(x - y) for x, y in zip(a[3], b[3])]
    return a[1:3] == b[1:3] and sum(d) <= 256 * 4 and max(d) <= 32


class CopyLook:
    """The copy that keeps the paperclip green, and its preview. The clipboard tells it what happens."""

    def __init__(self, log=None):
        self.mark = self.preview = None
        self.incoming = None                      # (mark, preview, when): the last copy ClipBridge brought, written or not
        self.mine = None                          # Dec 2026: the preview of what was copied here, shown once it was sent
        self.said, self.log = False, log

    def _say(self, on, why):
        if on != self.said:
            self.said = on
            if self.log:
                self.log(what="green on" if on else "green off", note=why)

    def coming(self, mark, preview):
        self.incoming = (mark, preview, time.time())

    def made(self, preview):
        """Something copied here (never a secret): shown too once it was sent, with where it went."""
        self.mine = preview
        if preview:
            preview.at = time.time()

    def again(self):
        """The copy on the clipboard was made again on its machine: its 2 minutes start afresh."""
        for p in (self.preview, self.mine):
            if p:
                p.at = time.time()

    def landed(self):
        self.mine = None
        self.mark, self.preview, _ = self.incoming
        if self.preview:
            self.preview.at = time.time()
        self._say(True, f"a copy from {self.preview.who if self.preview else 'another machine'}")

    def wants(self, was):
        return was or bool(self.incoming and time.time() - self.incoming[2] < 120)

    def kept(self, mark, was):
        """The clipboard changed here. True: it is the copy that was green, or one another machine made: it stays green."""
        if was and same(mark, self.mark):
            return True
        if self.incoming and time.time() - self.incoming[2] < 120 and same(mark, self.incoming[0]):
            self.mark, self.preview, _ = self.incoming
            self._say(True, "the same copy, put back by another program")
            return True
        self.gone("something else was copied here")
        return False

    def gone(self, why):
        self.mark = self.preview = None
        self._say(False, why)

    def shown(self, green, last=None, name_of=None):
        """What the hover shows: for 2 minutes after a copy arrived, while it is still there; or a copy made here,
        once it was sent (`last`: the engine's last copy; December 2026)."""
        p = self.preview
        if p and (green or not p.on_paste) and time.time() - p.at < SECONDS:
            return p
        m = self.mine
        if m and last and time.time() - m.at < SECONDS and last.get("direction") == "sent" and last.get("peers") \
                and last.get("at", 0) >= m.at - 1:
            n = len(last["peers"])
            m.sent = "Sent \u00b7 " + ((name_of(last["peers"][0]) if name_of else "1 machine") if n == 1 else f"{n} machines")
            return m
        return None
