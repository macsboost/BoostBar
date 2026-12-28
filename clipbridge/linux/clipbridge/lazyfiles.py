"""Dec 28, 2026: large copies on Linux, fetched only when they are pasted.

GTK can't say when something is pasted, so the offered files are put on the clipboard as files that exist in name only:
a small private read-only folder (FUSE, as GNOME's remote desktop does it) lists them with their real names, sizes and
dates, and the first read of one starts the transfer. A read waits until its bytes have arrived, so the file manager
copies them as they come, with its own progress. Listing names, sizes and dates moves nothing.

This speaks the kernel's FUSE protocol itself; only `fusermount3` (package fuse3) or `fusermount` is needed, to mount as
an ordinary user. Without it `available()` is False, and the shell offers Get Files instead."""
import array
import errno
import os
import shutil
import socket
import stat
import struct
import subprocess
import threading
import time

LOOKUP, FORGET, GETATTR, OPEN, READ, STATFS, RELEASE, INIT, OPENDIR, READDIR, RELEASEDIR, ACCESS, INTERRUPT, DESTROY, BATCH_FORGET = \
    1, 2, 3, 14, 15, 17, 18, 26, 27, 28, 29, 34, 36, 38, 42
HEAD = struct.Struct("<IIQQIIII")                  # length, opcode, unique, node, uid, gid, pid, padding
MAX_READ = 128 * 1024
GONE = 12.0                                        # every file closed for this long, half-way: the paste was canceled

# Programs that open files to index them or draw thumbnails, not to paste them (as /proc/<pid>/comm shows them: 15 letters).
NOT_A_PASTE = ("tracker-", "localsearch", "tinysparql", "baloo_", "tumblerd", "recoll", "updatedb", "gdk-pixbuf-thum",
               "ffmpegthumb", "totem-video-thu", "evince-thumbnai", "gnome-thumbnail", "thumbnail", "kio_thumbnail",
               "clamscan", "clamd", "xclip", "wl-copy", "wl-paste", "copyq", "klipper", "gpaste-daemon", "parcellite", "clipit")


def _tool():
    return shutil.which("fusermount3") or shutil.which("fusermount")


def available():
    return bool(_tool()) and os.path.exists("/dev/fuse")


def fits(files, dirs):
    """Whether a folder can list these under their exact names (each part at most 255 bytes)."""
    return all(len(p.encode("utf-8", "surrogatepass")) <= 255 for n in [f[0] for f in files] + list(dirs) for p in n.split("/"))


def unmount(path):
    t = _tool()
    if t:
        subprocess.run([t, "-u", "-z", "-q", path], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=10)


class _Node:
    __slots__ = ("ino", "name", "kids", "index", "size", "mtime", "parent")

    def __init__(self, ino, name, parent, index=None, size=0, mtime=0):
        self.ino, self.name, self.parent = ino, name, parent
        self.kids = None if index is not None else {}
        self.index, self.size, self.mtime = index, size, mtime


class LazyFiles:
    """files: [(relative name, size, mtime_ms)], dirs: [relative name], as in a manifest.
    `data(index, offset, length, canceled)` returns the bytes, waiting for them if need be (called on a thread of its
    own), or raises OSError. `opened()` is called as a file is opened, `closed()` when every file has been closed for 12 s."""

    def __init__(self, mount, files, dirs, data, closed=None, opened=None):
        self.mount, self.data, self.closed, self.opened = mount, data, closed, opened
        self.files = files
        self.root = _Node(1, "", None)
        self.nodes = {1: self.root}
        for d in dirs:
            self._dir(d)
        for i, (rel, size, mtime) in enumerate(files):
            parent, _, name = rel.rpartition("/")
            self._add(self._dir(parent), name, i, size, mtime)
        self.open_count, self.touched = 0, 0.0
        self.waits = {}                            # request -> an event set when the reader gave up
        self.lock = threading.Lock()
        self.fd = self._mount()
        self.alive = True
        threading.Thread(target=self._serve, name="clipbridge-fuse", daemon=True).start()
        threading.Thread(target=self._watch, daemon=True).start()

    def _add(self, parent, name, index=None, size=0, mtime=0):
        n = _Node(len(self.nodes) + 1, name, parent, index, size, mtime)
        self.nodes[n.ino] = n
        parent.kids[name] = n
        return n

    def _dir(self, rel):
        n = self.root
        for p in (rel.split("/") if rel else []):
            n = n.kids.get(p) or self._add(n, p)
        return n

    # ---- mounting: fusermount opens /dev/fuse, mounts it, and hands the open file back over a socket ----
    def _mount(self):
        os.makedirs(self.mount, exist_ok=True)
        a, b = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            env = dict(os.environ, _FUSE_COMMFD=str(b.fileno()))
            r = subprocess.run([_tool(), "-o", "ro,nosuid,nodev,noexec,fsname=clipbridge,subtype=clipbridge", "--", self.mount],
                               env=env, pass_fds=[b.fileno()], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, timeout=10)
            if r.returncode:
                raise OSError(errno.EIO, r.stderr.decode(errors="replace").strip() or "could not mount")
            a.settimeout(5)
            fds = array.array("i")
            _, anc, _, _ = a.recvmsg(1, socket.CMSG_LEN(fds.itemsize))
            for level, kind, d in anc:
                if level == socket.SOL_SOCKET and kind == socket.SCM_RIGHTS:
                    fds.frombytes(d[:len(d) - len(d) % fds.itemsize])
            if not fds:
                raise OSError(errno.EIO, "no FUSE connection was handed over")
            os.set_inheritable(fds[0], False)
            return fds[0]
        finally:
            a.close()
            b.close()

    def close(self):
        if not self.alive:
            return
        self.alive = False
        with self.lock:
            for ev in self.waits.values():
                ev.set()
        try:
            unmount(self.mount)
        except Exception:
            pass
        try:
            os.rmdir(self.mount)
        except OSError:
            pass

    # ---- the kernel's requests ----
    def _reply(self, unique, data=b"", err=0):
        try:
            os.write(self.fd, struct.pack("<IiQ", 16 + len(data), -err, unique) + data)
        except OSError:
            pass                                   # the reader has gone

    def _attr(self, n):
        t = n.mtime // 1000 if n.mtime else int(time.time())
        mode = (stat.S_IFDIR | 0o500) if n.kids is not None else (stat.S_IFREG | 0o400)
        return struct.pack("<QQQQQQIIIIIIIIII", n.ino, n.size, (n.size + 511) // 512, t, t, t, 0, (n.mtime % 1000) * 1000000, 0,
                           mode, 2 if n.kids is not None else 1, os.getuid(), os.getgid(), 0, 4096, 0)

    def _serve(self):
        while True:
            try:
                req = os.read(self.fd, MAX_READ + 65536)
            except InterruptedError:
                continue
            except OSError as ex:
                if ex.errno in (errno.ENOENT, errno.EAGAIN):
                    continue
                break                              # unmounted
            if len(req) < HEAD.size:
                break
            _, op, unique, ino, _, _, pid, _ = HEAD.unpack_from(req)
            try:
                if self._one(op, unique, ino, pid, req[HEAD.size:]) is False:
                    break
            except Exception:
                self._reply(unique, err=errno.EIO)
        self.alive = False
        try:
            os.close(self.fd)
        except OSError:
            pass

    def _one(self, op, unique, ino, pid, body):
        if op in (FORGET, BATCH_FORGET):
            return None                            # no answer is expected
        if op == INTERRUPT:
            ev = self.waits.get(struct.unpack_from("<Q", body)[0])
            if ev:
                ev.set()
            return None
        if op == INIT:
            major, minor, ahead, _ = struct.unpack_from("<IIII", body)
            # protocol 7.31 at most; asynchronous reads and big reads
            self._reply(unique, struct.pack("<IIIIHHIIHH", 7, min(minor, 31), min(ahead, MAX_READ), 1, 16, 12, 4096, 1, 0, 0) + b"\0" * 32)
            return None
        if op == DESTROY:
            self._reply(unique)
            return False
        n = self.nodes.get(ino)
        if n is None:
            return self._reply(unique, err=errno.ENOENT)
        if op == LOOKUP:
            kid = (n.kids or {}).get(body.split(b"\0", 1)[0].decode("utf-8", "surrogateescape"))
            if kid is None:
                return self._reply(unique, err=errno.ENOENT)
            return self._reply(unique, struct.pack("<QQQQII", kid.ino, 0, 3600, 3600, 0, 0) + self._attr(kid))
        if op == GETATTR:
            return self._reply(unique, struct.pack("<QII", 3600, 0, 0) + self._attr(n))
        if op == ACCESS:
            return self._reply(unique, err=errno.EROFS if struct.unpack_from("<I", body)[0] & os.W_OK else 0)
        if op == STATFS:
            return self._reply(unique, struct.pack("<QQQQQIIII", 0, 0, 0, len(self.nodes), 0, 4096, 255, 4096, 0) + b"\0" * 24)
        if op in (OPENDIR, OPEN):
            if op == OPEN:
                if struct.unpack_from("<I", body)[0] & os.O_ACCMODE != os.O_RDONLY:
                    return self._reply(unique, err=errno.EROFS)
                if self.opened:
                    self.opened()
                with self.lock:
                    self.open_count += 1
            return self._reply(unique, struct.pack("<QII", 0, 0, 0))
        if op in (RELEASEDIR, RELEASE):
            if op == RELEASE:
                with self.lock:
                    self.open_count -= 1
                    self.touched = time.monotonic()
            return self._reply(unique)
        if op == READDIR:
            _, off, size = struct.unpack_from("<QQI", body)
            rows = [(n.ino, "."), ((n.parent or n).ino, "..")] + [(k.ino, k.name) for k in n.kids.values()]
            out = b""
            for i in range(off, len(rows)):
                name = rows[i][1].encode("utf-8", "surrogateescape")
                k = self.nodes[rows[i][0]]
                e = struct.pack("<QQII", rows[i][0], i + 1, len(name), 4 if k.kids is not None else 8) + name
                e += b"\0" * (-len(e) % 8)
                if len(out) + len(e) > size:
                    break
                out += e
            return self._reply(unique, out)
        if op == READ:
            _, off, size = struct.unpack_from("<QQI", body)
            size = max(0, min(size, n.size - off))
            if size == 0:
                return self._reply(unique)
            if self.not_a_paste(pid):
                return self._reply(unique, err=errno.EACCES)
            ev = threading.Event()
            with self.lock:
                self.waits[unique] = ev
            threading.Thread(target=self._read, args=(unique, n.index, off, size, ev), daemon=True).start()
            return None
        self._reply(unique, err=errno.ENOSYS)

    @staticmethod
    def not_a_paste(pid):
        try:
            with open(f"/proc/{pid}/comm") as f:
                name = f.read().strip()
        except OSError:
            return False                           # read ahead by the kernel, or in another container
        return name.startswith(NOT_A_PASTE)

    def _read(self, unique, index, off, size, ev):
        data, err = b"", 0
        try:
            data = self.data(index, off, size, ev)
        except OSError as ex:
            err = ex.errno or errno.EIO
        except Exception:
            err = errno.EIO
        with self.lock:
            self.waits.pop(unique, None)
        self._reply(unique, data, err)

    def _watch(self):
        """Tells the owner once every file has been closed for a while: a paste that ended, or was canceled."""
        while self.alive:
            time.sleep(1)
            with self.lock:
                idle = self.open_count <= 0 and self.touched and time.monotonic() - self.touched > GONE
                if idle:
                    self.touched = 0.0
            if idle and self.closed:
                self.closed()


class LazyOffer:
    """An offer of files on the clipboard: the folder that lists them, and the fetch its first read starts.
    `fetch(started)` runs the engine's fetch_offer; `paths(index)` are the places a file's bytes can be."""

    def __init__(self, engine, meta, manifest, files, dirs, folder, started=None, ended=None):
        self.e, self.meta, self.manifest, self.files = engine, meta, manifest, files
        self.folder = folder
        self.dest = os.path.join(folder, "data")
        self.mount = os.path.join(folder, "files")
        os.makedirs(self.dest, exist_ok=True)
        self.on_started, self.on_ended = started, ended
        self.lock = threading.Lock()
        self.job, self.state = None, "waiting"     # waiting -> fetching -> done | failed (a new paste tries again)
        self.note, self.round = None, 0
        self.last = time.time()
        self.fs = LazyFiles(self.mount, files, dirs, self._data, self._closed, self._opened)

    def paths(self, tops):
        return [os.path.join(self.mount, t) for t in tops]

    def _start(self):
        with self.lock:
            if self.state != "waiting":
                return
            self.state, self.job, self.note = "fetching", None, None
            self.round += 1
            dest = self.dest = os.path.join(self.folder, "data" if self.round == 1 else f"data-{self.round}")
        os.makedirs(dest, exist_ok=True)

        def run():
            def begun(tr):
                self.job = self.e.fetch_job(tr.id)
                if self.on_started:
                    self.on_started(tr)
            try:
                got, note = self.e.fetch_offer(self.meta, self.manifest, dest, started=begun)
            except Exception as ex:
                got, note = None, str(ex)
            with self.lock:
                self.state, self.note, self.last = ("done" if got is not None else "failed"), note, time.time()
            if self.on_ended:
                self.on_ended(got is not None, note)
        threading.Thread(target=run, daemon=True).start()

    def _data(self, i, off, size, canceled):
        self.last = time.time()
        self._start()
        rel, total, _ = self.files[i]
        end = off + size
        while True:
            job, state = self.job, self.state
            if job is not None:
                st, have = job["state"][i], job["have"][i]
                # the last bytes are handed over only once the whole file has been checked against its hash
                if st == "done" or (st == "todo" and have >= end and end < total):
                    for p in (os.path.join(self.dest, *rel.split("/")), job["pl"].staging(i)):
                        try:
                            with open(p, "rb") as f:
                                f.seek(off)
                                d = f.read(size)
                            if len(d) == size:
                                return d
                        except FileNotFoundError:
                            pass
                if st == "skip":
                    raise OSError(errno.EIO, "did not arrive")
            if state == "failed":
                raise OSError(errno.EIO, self.note or "the files could not be fetched")
            if canceled.wait(0.03):
                raise OSError(errno.EINTR, "canceled")

    def _opened(self):
        """A paste that failed or was canceled fails whole: its other files don't start the fetch again. A file opened
        later, after a pause, is a new paste, and goes on where the last one stopped."""
        t = time.time()
        if self.state == "failed" and t - self.last > 2:
            self.state = "waiting"
        self.last = t

    def _closed(self):
        """Every file closed and nothing opened since: if the files are only partly here, the paste was canceled."""
        job = self.job
        if self.state == "fetching" and job is not None:
            job["tr"].cancelled = True

    def close(self):
        self.fs.close()
