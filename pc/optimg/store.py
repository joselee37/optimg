import ctypes
import errno
import hashlib
import json
import os
import re
import secrets
import sqlite3
import stat
import sys
import threading
import unicodedata
from collections.abc import Iterator
from contextlib import contextmanager
from itertools import count
from pathlib import Path

from optimg.protocol import FileInfo


class StoreMissing(Exception):
    pass


class HashMismatch(Exception):
    pass


class DiskFull(Exception):
    pass


class PhotoStore:
    def __init__(self, root: Path, db: sqlite3.Connection):
        self._root = _long_path(root)
        self._db = db
        self._lock = threading.Lock()
        self._names: dict[str, set[str]] = {}

    @staticmethod
    def exists_at(root: Path) -> bool:
        return os.path.isdir(root / ".optimg")

    @classmethod
    def create(cls, root: Path) -> "PhotoStore":
        meta = root / ".optimg"
        made = [folder for folder in (meta, *meta.parents) if not os.path.exists(folder)]
        meta.mkdir(parents=True, exist_ok=True)
        for folder in made:
            _flush_folder(folder.parent)
        return cls.open(root)

    @classmethod
    def open(cls, root: Path) -> "PhotoStore":
        if not cls.exists_at(root):
            raise StoreMissing
        tmp = _long_path(root) / ".optimg/tmp"
        tmp.mkdir(exist_ok=True)
        for entry in list(os.scandir(tmp)):
            try:
                if entry.is_file(follow_symlinks=False):
                    os.unlink(entry)
            except OSError:
                pass
        db = sqlite3.connect(root / ".optimg/index.db", check_same_thread=False, isolation_level=None)
        try:
            db.execute("PRAGMA fullfsync = ON")
            db.executescript("""
                CREATE TABLE IF NOT EXISTS phone(
                  id TEXT PRIMARY KEY, folder TEXT NOT NULL UNIQUE);
                CREATE TABLE IF NOT EXISTS file(
                  phone_id TEXT, sha256 TEXT, path TEXT NOT NULL, size INTEGER NOT NULL,
                  PRIMARY KEY(phone_id, sha256));
                CREATE TABLE IF NOT EXISTS copy(
                  phone_id TEXT, sha256 TEXT, PRIMARY KEY(phone_id, sha256));
            """)
        except sqlite3.Error:
            db.close()
            raise
        return cls(root, db)

    def add_phone(self, phone_id: str, name: str) -> None:
        with self._guard(), self._lock:
            if self._folder_of(phone_id) is not None:
                return
            name = _safe_name(name)
            taken = _names_in(self._root)
            taken.update(_folded(folder) for (folder,) in self._db.execute("SELECT folder FROM phone"))
            candidates = (_numbered(name, "", n) for n in count(1))
            folder = next(c for c in candidates if _folded(c) not in taken)
            self._db.execute("INSERT INTO phone VALUES(?, ?)", (phone_id, folder))

    def check(self, phone_id: str, hashes: list[str]) -> dict[str, str]:
        with self._guard():
            with self._lock:
                self._require_folder(phone_id)
            return {sha256: self._status(phone_id, sha256) for sha256 in hashes}

    def save(self, phone_id: str, info: FileInfo, chunks: Iterator[bytes]) -> None:
        with self._guard():
            with self._lock:
                self._require_folder(phone_id)
                stored = self._is_stored(phone_id, info.sha256)
            if stored:
                for _ in chunks:
                    pass
                return

            tmp = self._root / ".optimg/tmp" / f"{info.sha256}-{secrets.randbelow(1 << 32)}"
            out = open(tmp, "xb")
            try:
                with out:
                    _receive(info, chunks, out)
                _set_date(tmp, info)
                with self._lock:
                    self._place(phone_id, info, tmp)
            finally:
                tmp.unlink(missing_ok=True)

    def verify(self, phone_id: str, sha256: str) -> bool:
        with self._guard():
            with self._lock:
                self._require_folder(phone_id)
                record = self._record_of(phone_id, sha256)
                if record is None:
                    return False
                path, _ = record
                try:
                    file = open(self._root / path, "rb")
                except FileNotFoundError:
                    self._forget(phone_id, sha256, path)
                    return False
            with file:
                actual = hashlib.file_digest(file, "sha256").hexdigest()
            if actual == sha256:
                return True
            with self._lock:
                self._forget(phone_id, sha256, path)
            return False

    def register_copies(self, phone_id: str, hashes: list[str]) -> None:
        with self._guard(), self._lock:
            self._require_folder(phone_id)
            self._db.execute(
                "INSERT OR IGNORE INTO copy SELECT ?, value FROM json_each(?)", (phone_id, json.dumps(hashes))
            )

    def can_write(self) -> bool:
        try:
            with self._lock:
                self._db.execute("PRAGMA user_version = 0")
            return True
        except sqlite3.Error:
            return False

    def close(self) -> None:
        with self._lock:
            self._db.close()

    @contextmanager
    def _guard(self):
        self._require_meta()
        try:
            yield
        except (OSError, sqlite3.Error) as e:
            self._require_meta()
            if _is_disk_full(e):
                raise DiskFull from e
            raise
        self._require_meta()

    def _require_meta(self) -> None:
        if not self.exists_at(self._root):
            raise StoreMissing

    def _status(self, phone_id: str, sha256: str) -> str:
        with self._lock:
            copy = self._db.execute("SELECT 1 FROM copy WHERE phone_id = ? AND sha256 = ?", (phone_id, sha256))
            if copy.fetchone():
                return "optimizedCopy"
            return "stored" if self._is_stored(phone_id, sha256) else "missing"

    def _folder_of(self, phone_id: str) -> str | None:
        row = self._db.execute("SELECT folder FROM phone WHERE id = ?", (phone_id,)).fetchone()
        return row and row[0]

    def _require_folder(self, phone_id: str) -> str:
        folder = self._folder_of(phone_id)
        if folder is None:
            raise ValueError(f"unknown phone: {phone_id}")
        return folder

    def _record_of(self, phone_id: str, sha256: str) -> tuple[str, int] | None:
        return self._db.execute(
            "SELECT path, size FROM file WHERE phone_id = ? AND sha256 = ?", (phone_id, sha256)
        ).fetchone()

    def _is_stored(self, phone_id: str, sha256: str) -> bool:
        record = self._record_of(phone_id, sha256)
        if record is None:
            return False
        path, size = record
        try:
            found = os.stat(self._root / path)
        except OSError:
            return False
        return stat.S_ISREG(found.st_mode) and found.st_size == size

    def _forget(self, phone_id: str, sha256: str, path: str) -> None:
        self._require_meta()
        self._db.execute("DELETE FROM file WHERE phone_id = ? AND sha256 = ? AND path = ?", (phone_id, sha256, path))

    def _place(self, phone_id: str, info: FileInfo, tmp: Path) -> None:
        if self._is_stored(phone_id, info.sha256):
            return
        self._require_meta()

        folder = self._require_folder(phone_id)
        year = f"{folder}/{info.taken_at.year:04}"
        month = f"{year}/{info.taken_at.month:02}"
        for path in (folder, year, month):
            if not os.path.isdir(self._root / path):
                (self._root / path).mkdir(exist_ok=True)
                self._names.pop(month, None)
        if month not in self._names:
            for path in ("", folder, year):
                _flush_folder(self._root / path)

        path = self._reserve(month, info.name)
        try:
            self._forget_gone(month, path)
            _move(tmp, self._root / path)
        except BaseException:
            if os.path.exists(tmp):
                os.unlink(self._root / path)
            raise
        _flush_folder(self._root / month)
        self._record(phone_id, info, path)

    def _forget_gone(self, folder: str, path: str) -> None:
        rows = self._db.execute(
            "SELECT phone_id, sha256, path FROM file WHERE path = ? COLLATE NOCASE"
            " OR (path > ? AND path < ? AND length(CAST(path AS BLOB)) - length(path) <> ?)",
            (
                folder + _folded(path[len(folder) :]),
                folder + "/",
                folder + "0",
                len(folder.encode()) - len(folder),
            ),
        ).fetchall()
        gone = [
            (phone_id, sha256, old)
            for phone_id, sha256, old in rows
            if old == path or (_folded(old) == _folded(path) and _is_gone(self._root / old, self._root / path))
        ]
        if gone:
            self._require_meta()
            self._db.executemany("DELETE FROM file WHERE phone_id = ? AND sha256 = ? AND path = ?", gone)
            _flush_folder(self._root / ".optimg")

    def _record(self, phone_id: str, info: FileInfo, path: str) -> None:
        self._db.execute("INSERT OR REPLACE INTO file VALUES(?, ?, ?, ?)", (phone_id, info.sha256, path, info.size))
        _flush_folder(self._root / ".optimg")

    def _reserve(self, folder: str, name: str) -> str:
        name = _safe_name(name)
        taken = self._names.get(folder)
        if taken is None or _folded(name) in taken or not self._occupy(folder, name):
            taken = self._names[folder] = _names_in(self._root / folder)
            stem, extension = _split(name)
            candidates = (_numbered(stem, extension, n) for n in count(1))
            name = next(c for c in candidates if _folded(c) not in taken and self._occupy(folder, c))
        taken.add(_folded(name))
        return f"{folder}/{name}"

    def _occupy(self, folder: str, name: str) -> bool:
        try:
            open(self._root / folder / name, "xb").close()
            return True
        except FileExistsError:
            return False


def _is_gone(old: Path, reserved: Path) -> bool:
    try:
        size = os.stat(old).st_size
    except OSError as e:
        winerror = getattr(e, "winerror", None)
        return e.errno in (errno.ENOENT, errno.ENOTDIR) if winerror is None else winerror in (2, 3)
    return size == 0 and os.path.samefile(old, reserved)


def _receive(info: FileInfo, chunks: Iterator[bytes], out) -> None:
    digest = hashlib.sha256()
    size = 0
    for chunk in chunks:
        size += len(chunk)
        if size > info.size:
            raise HashMismatch
        digest.update(chunk)
        out.write(chunk)
    if size != info.size or digest.hexdigest() != info.sha256:
        raise HashMismatch
    out.flush()
    os.fsync(out.fileno())


def _move(source: Path, target: Path) -> None:
    if os.name != "nt":
        os.replace(source, target)
        return
    replace_existing, write_through = 0x1, 0x8
    move = ctypes.WinDLL("kernel32", use_last_error=True).MoveFileExW
    move.argtypes = (ctypes.c_wchar_p, ctypes.c_wchar_p, ctypes.c_ulong)
    if not move(str(source), str(target), replace_existing | write_through):
        raise ctypes.WinError(ctypes.get_last_error())


_UNSUPPORTED = {errno.EINVAL, errno.ENOTSUP, errno.EOPNOTSUPP, errno.ENOTTY, errno.ENOSYS}


def _flush_folder(folder: Path) -> None:
    if os.name == "nt":
        return
    descriptor = os.open(folder, os.O_RDONLY)
    try:
        if sys.platform == "darwin":
            import fcntl

            try:
                fcntl.fcntl(descriptor, fcntl.F_FULLFSYNC)
                return
            except OSError as e:
                if e.errno not in _UNSUPPORTED:
                    raise
        try:
            os.fsync(descriptor)
        except OSError as e:
            if e.errno not in _UNSUPPORTED:
                raise
    finally:
        os.close(descriptor)


def _set_date(tmp: Path, info: FileInfo) -> None:
    try:
        taken_at = info.taken_at.timestamp()
        os.utime(tmp, (taken_at, taken_at))
    except (OSError, OverflowError, ValueError):
        pass


def _is_disk_full(e: OSError | sqlite3.Error) -> bool:
    if isinstance(e, sqlite3.Error):
        return getattr(e, "sqlite_errorcode", None) == sqlite3.SQLITE_FULL
    return getattr(e, "winerror", None) in (112, 39) or e.errno == errno.ENOSPC


def _long_path(path: Path) -> Path:
    full = os.path.abspath(path)
    return Path(_prefixed(full) if os.name == "nt" else full)


def _prefixed(full: str) -> str:
    if full.startswith("\\\\?\\"):
        return full
    return "\\\\?\\UNC" + full[1:] if full.startswith("\\\\") else "\\\\?\\" + full


def _folded(path: str) -> str:
    return unicodedata.normalize("NFD", unicodedata.normalize("NFD", path).casefold())


def _names_in(folder: Path) -> set[str]:
    return {_folded(name) for name in os.listdir(folder)}


def _numbered(stem: str, extension: str, n: int) -> str:
    return stem + extension if n == 1 else f"{stem} ({n}){extension}"


def _split(name: str) -> tuple[str, str]:
    dot = name.rfind(".")
    return (name[:dot], name[dot:]) if dot > 0 and len(name) - dot <= 16 else (name, "")


_FORBIDDEN = re.compile(r'[\x00-\x1f\x7f<>:"/\\|?*\ud800-\udfff]')
_RESERVED = re.compile(r"(con|prn|aux|nul|conin\$|conout\$|(com|lpt)[0-9¹²³]) *(\.|$)", re.IGNORECASE)


def _safe_name(name: str) -> str:
    stem, extension = _split(_FORBIDDEN.sub("_", name))
    stem = stem.encode()[: 240 - len(extension.encode())].decode(errors="ignore")
    safe = (stem + extension).rstrip(". ")
    if not safe:
        return "_"
    return "_" + safe if _RESERVED.match(safe) or safe.startswith("._") else safe
