import ctypes
import errno
import hashlib
import io
import os
import re
import shutil
import sqlite3
import stat
import statistics
import subprocess
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime
from pathlib import Path, PureWindowsPath
from types import SimpleNamespace

import pytest

from optimg import store as store_module
from optimg.protocol import FileInfo
from optimg.store import DiskFull, HashMismatch, PhotoStore, StoreMissing

WINDOWS = sys.platform == "win32"
not_on_windows = pytest.mark.skipif(WINDOWS, reason="Windows cannot move the folder of an open file")
only_on_windows = pytest.mark.skipif(not WINDOWS, reason="only Windows has drive letters")
only_on_macos = pytest.mark.skipif(sys.platform != "darwin", reason="only macOS has hdiutil")

TAKEN_AT = datetime(2026, 12, 23, 10)


def hash_of(content):
    return hashlib.sha256(content.encode()).hexdigest()


def info(content, name="IMG_1.HEIC", size=None, taken_at=TAKEN_AT):
    return FileInfo(hash_of(content), name, len(content.encode()) if size is None else size, taken_at)


def body(content):
    return iter([content.encode()])


def windows_error(code, number=errno.EINVAL):
    if WINDOWS:
        return OSError(0, "", None, code)
    error = OSError(number, "")
    error.winerror = code
    return error


class Photos:
    def __init__(self, temp):
        self.temp = temp
        self.root = temp / "photos"
        self.away = temp / "unplugged"
        self.store = PhotoStore.create(self.root)
        self.store.add_phone("p1", "iPhone")

    def reopen(self):
        self.store.close()
        self.store = PhotoStore.open(self.root)

    def save(self, content, name="IMG_1.HEIC", phone_id="p1", taken_at=TAKEN_AT):
        self.store.save(phone_id, info(content, name, taken_at=taken_at), body(content))

    def check(self, content):
        return self.store.check("p1", [hash_of(content)])[hash_of(content)]

    def verify(self, content):
        return self.store.verify("p1", hash_of(content))

    def saved(self):
        paths = ((path.relative_to(self.root).as_posix(), path) for path in self.root.rglob("*") if path.is_file())
        return {name: path.read_text("utf-8") for name, path in paths if not name.startswith(".optimg/")}

    def receiving(self):
        return [path.name for path in (self.root / ".optimg/tmp").iterdir()]

    def in_month(self, name):
        return self.root / "iPhone/2026/12" / name

    def index(self):
        return sqlite3.connect(self.root / ".optimg/index.db", isolation_level=None)

    def records(self):
        index = self.index()
        try:
            return index.execute("SELECT path FROM file").fetchall()
        finally:
            index.close()


@pytest.fixture
def photos(tmp_path):
    temp = tmp_path / "Café 写真"
    temp.mkdir()
    photos = Photos(temp)
    yield photos
    photos.store.close()


class _Apart(type(Path())):
    def __truediv__(self, other):
        return super().__truediv__(re.sub("[^ -~]", lambda match: f"%{ord(match[0]):06x}", str(other)))


@pytest.fixture
def apart(photos, monkeypatch):
    photos.root, photos.store._root = _Apart(photos.root), _Apart(photos.store._root)
    listdir = os.listdir

    def names(folder):
        return [re.sub("%([0-9a-f]{6})", lambda match: chr(int(match[1], 16)), name) for name in listdir(folder)]

    monkeypatch.setattr(os, "listdir", names)
    return photos


@pytest.fixture(params=["photos", "apart"], ids=["this disk", "disk that tells names apart"])
def any_disk(request):
    return request.getfixturevalue(request.param)


def expect_both(photos, first, second, name_of_first, name_of_second):
    for _ in range(2):
        assert sorted(photos.saved().values()) == sorted([first, second])
        records = [path for (path,) in photos.records()]
        assert len(records) == 2
        assert all((photos.root / path).is_file() for path in records)
        for content, name in ((first, name_of_first), (second, name_of_second)):
            assert photos.check(content) == "stored"
            assert photos.verify(content) is True
            photos.save(content, name)


def together(*actions):
    barrier = threading.Barrier(len(actions))

    def run(action):
        barrier.wait(10)
        try:
            return action()
        except Exception as e:
            return e

    with ThreadPoolExecutor(len(actions)) as pool:
        return list(pool.map(run, actions))


def in_thread(action):
    thread = threading.Thread(target=action, daemon=True)
    thread.start()
    return thread


def finish(thread):
    thread.join(10)
    assert not thread.is_alive()


class _ReadFile(io.FileIO):
    def __init__(self, path, read):
        super().__init__(path)
        self._chunks = read(self)

    def readinto(self, buffer):
        chunk = next(self._chunks, b"")
        buffer[: len(chunk)] = chunk
        return len(chunk)


@pytest.fixture
def verify_reading(monkeypatch):
    def verify(photos, content, read):
        def open_file(path, mode):
            return _ReadFile(path, read) if mode == "rb" else open(path, mode)

        with monkeypatch.context() as patch:
            patch.setattr(store_module, "open", open_file, raising=False)
            return photos.verify(content)

    return verify


def test_where_photos_are_saved(photos):
    photos.save("a")
    assert photos.saved() == {"iPhone/2026/12/IMG_1.HEIC": "a"}
    assert photos.check("a") == "stored"
    assert photos.verify("a") is True
    assert photos.receiving() == []


def test_the_month_folder_has_two_digits(photos):
    photos.save("a", "x.jpg", taken_at=datetime(2026, 1, 1, 0, 30))
    assert list(photos.saved()) == ["iPhone/2026/01/x.jpg"]


def test_the_date_of_the_file_is_when_the_photo_was_taken(photos):
    taken_at = datetime(2019, 7, 4, 21, 30, 58)
    photos.save("a", "x.jpg", taken_at=taken_at)
    assert datetime.fromtimestamp((photos.root / "iPhone/2019/07/x.jpg").stat().st_mtime) == taken_at


@pytest.mark.parametrize(
    "taken_at",
    [
        datetime(1979, 12, 31, 23, 59, 59),
        datetime(1970, 1, 1),
        datetime(1969, 12, 31, 23, 59, 59, 500000),
        datetime(1955, 11, 5, 6, 15),
        datetime(1601, 1, 1),
        datetime(1600, 2, 29),
        datetime(1, 1, 1),
        datetime(9999, 12, 31, 23, 59, 59, 999999),
    ],
    ids=str,
)
def test_saves_and_verifies_whenever_the_photo_was_taken(photos, taken_at):
    photos.save("a", taken_at=taken_at)
    path = f"iPhone/{taken_at.year:04}/{taken_at.month:02}/IMG_1.HEIC"
    assert photos.saved() == {path: "a"}
    assert photos.receiving() == []
    assert photos.check("a") == "stored"
    assert photos.verify("a") is True

    photos.reopen()
    assert photos.check("a") == "stored"
    assert photos.saved() == {path: "a"}


def test_saves_even_if_the_date_cannot_be_set(photos, monkeypatch):
    refused = []

    def utime(path, times):
        refused.append(path)
        raise OSError(errno.EINVAL, "cannot set the date")

    monkeypatch.setattr(os, "utime", utime)
    photos.save("a")
    assert len(refused) == 1
    assert photos.saved() == {"iPhone/2026/12/IMG_1.HEIC": "a"}
    assert photos.receiving() == []
    assert photos.verify("a") is True


@pytest.mark.parametrize("error", [OSError, OverflowError, ValueError])
def test_saves_even_if_the_time_cannot_be_converted(photos, error):
    class Unconvertible(datetime):
        def timestamp(self):
            raise error

    photos.save("a", taken_at=Unconvertible(1969, 7, 20))
    assert photos.saved() == {"iPhone/1969/07/IMG_1.HEIC": "a"}
    assert photos.verify("a") is True


def test_refuses_a_different_hash_and_leaves_nothing(photos):
    with pytest.raises(HashMismatch):
        photos.store.save("p1", info("a"), body("b"))
    assert photos.saved() == {}
    assert photos.receiving() == []
    assert photos.check("a") == "missing"


@pytest.mark.parametrize("size", [0, 2])
def test_refuses_a_size_other_than_announced_even_if_the_hash_matches(photos, size):
    with pytest.raises(HashMismatch):
        photos.store.save("p1", info("a", size=size), body("a"))
    assert photos.saved() == {}
    assert photos.receiving() == []


def test_stops_receiving_beyond_the_announced_size(photos):
    sent = []

    def endless():
        while len(sent) < 1000:
            sent.append(0)
            yield b"\0"

    with pytest.raises(HashMismatch):
        photos.store.save("p1", info("abc"), endless())
    assert len(sent) == 4
    assert photos.saved() == {}
    assert photos.receiving() == []


def test_passes_on_the_error_of_a_broken_transfer_and_leaves_nothing(photos):
    def broken():
        yield b"a"
        raise ConnectionResetError("hung up")

    with pytest.raises(ConnectionResetError, match="hung up"):
        photos.store.save("p1", info("ab"), broken())
    assert photos.saved() == {}
    assert photos.receiving() == []
    assert photos.check("ab") == "missing"


def test_saves_several_chunks_and_empty_files(photos):
    photos.store.save("p1", info("abc"), iter([b"a", b"", b"bc"]))
    photos.store.save("p1", info("", name="empty"), iter([]))
    assert photos.saved() == {"iPhone/2026/12/IMG_1.HEIC": "abc", "iPhone/2026/12/empty": ""}
    assert photos.verify("abc") is True
    assert photos.verify("") is True


def test_other_content_with_the_same_name_gets_a_number_and_the_first_file_stays(photos):
    photos.save("a")
    photos.save("b")
    photos.save("c", "img_1.heic")
    assert photos.saved() == {
        "iPhone/2026/12/IMG_1.HEIC": "a",
        "iPhone/2026/12/IMG_1 (2).HEIC": "b",
        "iPhone/2026/12/img_1 (3).heic": "c",
    }


@pytest.mark.parametrize(
    ("first", "second"), [("\uac00", "\u1100\u1161"), ("\u00c9", "\u00e9"), ("k", "\u212a")], ids=ascii
)
def test_names_that_are_the_same_file_on_another_OS_get_a_number(any_disk, first, second):
    photos = any_disk
    photos.save("a", f"{first}.jpg")
    photos.save("b", f"{second}.jpg")
    expect_both(photos, "a", "b", f"{first}.jpg", f"{second}.jpg")
    assert sum(path.endswith(" (2).jpg") for (path,) in photos.records()) == 1

    photos.store.add_phone("p2", first)
    photos.store.add_phone("p3", second)
    index = photos.index()
    folders = [folder for (folder,) in index.execute("SELECT folder FROM phone WHERE id IN ('p2', 'p3') ORDER BY id")]
    index.close()
    assert folders == [first, f"{second} (2)"]


class TestCanWrite:
    def test_really_writes_and_leaves_the_records_as_they_are(self, photos):
        photos.save("a")
        index = photos.root / ".optimg/index.db"
        before = index.read_bytes()
        assert photos.store.can_write() is True
        assert index.read_bytes() != before
        assert photos.check("a") == "stored"

    @not_on_windows
    def test_is_false_when_another_file_took_its_place(self, photos):
        copied = photos.temp / "copied"
        shutil.copytree(photos.root, copied)
        photos.root.rename(photos.away)
        copied.rename(photos.root)
        assert photos.store.can_write() is False

    def test_waits_for_a_write_that_started_earlier(self, photos, monkeypatch):
        listing, go_on = threading.Event(), threading.Event()
        listdir = os.listdir

        def slow(path):
            listing.set()
            assert go_on.wait(10)
            return listdir(path)

        monkeypatch.setattr(os, "listdir", slow)
        added = []

        def can_write():
            assert photos.store.can_write()
            index = photos.index()
            added.extend(index.execute("SELECT id FROM phone WHERE id = 'p2'"))
            index.close()

        adding = in_thread(lambda: photos.store.add_phone("p2", "iPad"))
        assert listing.wait(10)
        asking = in_thread(can_write)
        asking.join(0.2)
        go_on.set()
        finish(adding)
        finish(asking)
        assert added == [("p2",)]


def test_does_not_overwrite_files_the_user_put_there(photos):
    photos.in_month("").mkdir(parents=True)
    photos.in_month("img_1.heic").write_text("user", "utf-8")
    photos.save("a")
    assert photos.saved() == {"iPhone/2026/12/img_1.heic": "user", "iPhone/2026/12/IMG_1 (2).HEIC": "a"}


class TestRememberedNames:
    def test_does_not_overwrite_files_the_user_added_after_the_folder_was_read(self, photos):
        photos.save("a", "first.HEIC")
        photos.in_month("IMG_1.HEIC").write_text("user", "utf-8")
        photos.in_month("IMG_1 (2).HEIC").write_text("user 2", "utf-8")
        photos.save("b")
        photos.in_month("IMG_1 (4).HEIC").write_text("user 4", "utf-8")
        photos.save("c")
        assert photos.saved() == {
            "iPhone/2026/12/first.HEIC": "a",
            "iPhone/2026/12/IMG_1.HEIC": "user",
            "iPhone/2026/12/IMG_1 (2).HEIC": "user 2",
            "iPhone/2026/12/IMG_1 (3).HEIC": "b",
            "iPhone/2026/12/IMG_1 (4).HEIC": "user 4",
            "iPhone/2026/12/IMG_1 (5).HEIC": "c",
        }

    def test_names_start_again_when_the_month_folder_is_deleted(self, photos):
        photos.save("a")
        photos.save("b")
        shutil.rmtree(photos.in_month(""))
        photos.save("c")
        photos.save("d")
        assert photos.saved() == {"iPhone/2026/12/IMG_1.HEIC": "c", "iPhone/2026/12/IMG_1 (2).HEIC": "d"}

    @not_on_windows
    def test_follows_names_that_changed_while_the_disk_was_away(self, photos):
        photos.save("a")
        photos.save("b", "IMG_2.HEIC")
        photos.root.rename(photos.away)
        with pytest.raises(StoreMissing):
            photos.save("c")
        month = photos.away / "iPhone/2026/12"
        (month / "IMG_1.HEIC").rename(month / "IMG_3.HEIC")
        photos.away.rename(photos.root)
        photos.save("c")
        photos.save("d", "IMG_3.HEIC")
        assert photos.saved() == {
            "iPhone/2026/12/IMG_1.HEIC": "c",
            "iPhone/2026/12/IMG_2.HEIC": "b",
            "iPhone/2026/12/IMG_3.HEIC": "a",
            "iPhone/2026/12/IMG_3 (2).HEIC": "d",
        }


def test_saving_does_not_get_slower_in_a_month_with_many_photos(tmp_path, monkeypatch):
    monkeypatch.setattr(store_module, "_flush_folder", lambda folder: None)
    full, empty = Photos(tmp_path / "full"), Photos(tmp_path / "empty")
    for photos in (full, empty):
        photos.store._db.execute("PRAGMA fullfsync = OFF")
    full.in_month("").mkdir(parents=True)
    for i in range(5000):
        full.in_month(f"IMG_{i:04}.HEIC").touch()
    index = full.index()
    index.execute("BEGIN")
    index.executemany(
        "INSERT INTO file VALUES('p1', ?, ?, 0)",
        ((f"{i:064}", f"iPhone/2026/12/IMG_{i:04}.HEIC") for i in range(5000)),
    )
    index.execute("COMMIT")
    index.close()

    spent = {full: [], empty: []}
    for i in range(50):
        for photos in spent:
            started = time.perf_counter()
            photos.save(str(i), f"new{i}.HEIC")
            spent[photos].append(time.perf_counter() - started)
    full.store.close()
    empty.store.close()
    assert statistics.median(spent[full]) < statistics.median(spent[empty]) * 3


def test_saving_the_same_content_again_keeps_one_file_and_reads_the_whole_body(photos):
    photos.save("a")
    sent = []

    def again():
        for chunk in (b"a", b"b"):
            sent.append(chunk)
            yield chunk
        sent.append("end")

    photos.store.save("p1", info("a", "other.HEIC"), again())
    assert sent == [b"a", b"b", "end"]
    assert photos.saved() == {"iPhone/2026/12/IMG_1.HEIC": "a"}


class TestSeveralThreads:
    def test_different_contents_with_the_same_name_do_not_mix(self, photos):
        contents = [f"content {i}" for i in range(64)]

        def save(mine):
            for content in mine:
                photos.save(content)

        assert together(*(lambda mine=contents[i::16]: save(mine) for i in range(16))) == [None] * 16
        names = ["IMG_1.HEIC", *(f"IMG_1 ({n}).HEIC" for n in range(2, 65))]
        assert set(photos.saved()) == {f"iPhone/2026/12/{name}" for name in names}
        assert set(photos.saved().values()) == set(contents)
        assert len(photos.records()) == 64
        assert all(photos.verify(content) for content in contents)
        assert photos.receiving() == []

    def test_the_same_content_becomes_one_file_and_one_record(self, photos):
        started = threading.Barrier(16)

        def same():
            yield "same ".encode()
            started.wait(10)
            yield "content".encode()

        def save(i):
            photos.store.save("p1", info("same content", f"{i}.jpg"), same())

        assert together(*(lambda i=i: save(i) for i in range(16))) == [None] * 16
        assert list(photos.saved().values()) == ["same content"]
        assert len(photos.records()) == 1
        assert photos.verify("same content") is True
        assert photos.receiving() == []

    def test_two_stores_on_the_same_folder_do_not_overwrite_each_other(self, photos):
        other = PhotoStore.open(photos.root)
        try:
            for i in range(10):
                results = together(
                    lambda i=i: photos.save(f"a{i}"),
                    lambda i=i: other.save("p1", info(f"b{i}"), body(f"b{i}")),
                )
                assert results == [None, None]
        finally:
            other.close()
        assert set(photos.saved().values()) == {f"{who}{i}" for who in "ab" for i in range(10)}
        assert len(photos.saved()) == 20

    def test_phones_added_at_once_get_separate_folders(self, photos):
        added = together(*(lambda i=i: photos.store.add_phone(f"new{i}", "New phone") for i in range(8)))
        assert added == [None] * 8
        for i in range(8):
            photos.save("a", phone_id=f"new{i}")
        assert len(photos.saved()) == 8

    def test_a_slow_transfer_does_not_block_other_requests(self, photos):
        photos.save("a")
        receiving, go_on = threading.Event(), threading.Event()

        def slow():
            yield b"s"
            receiving.set()
            assert go_on.wait(10)
            yield b"low"

        saving = in_thread(lambda: photos.store.save("p1", info("slow"), slow()))
        try:
            assert receiving.wait(10)

            def others():
                photos.save("b")
                photos.store.add_phone("p2", "iPad")
                photos.store.register_copies("p1", [hash_of("c")])
                assert photos.check("a") == "stored"
                assert photos.verify("a") is True
                assert photos.store.can_write() is True

            finish(in_thread(others))
            assert photos.verify("b") is True
        finally:
            go_on.set()
        finish(saving)
        assert photos.verify("slow") is True

    def test_closing_while_saving_is_an_error_and_leaves_nothing(self, photos):
        def closing():
            yield b"a"
            finish(in_thread(photos.store.close))
            yield b"b"

        with pytest.raises(sqlite3.ProgrammingError):
            photos.store.save("p1", info("ab"), closing())
        assert photos.saved() == {}
        assert photos.receiving() == []
        photos.reopen()
        assert photos.check("ab") == "missing"

    def test_other_requests_do_not_see_the_empty_file_before_the_move(self, photos, monkeypatch):
        photos.save("abc")
        photos.save("", "empty")
        photos.in_month("IMG_1.HEIC").unlink()
        photos.in_month("empty").unlink()
        move = store_module._move
        answers = []

        def slow_move(source, target):
            asking = [
                in_thread(lambda: answers.append(photos.verify("abc"))),
                in_thread(lambda: answers.append(photos.check(""))),
            ]
            for thread in asking:
                thread.join(0.2)
            threads.extend(asking)
            move(source, target)

        threads = []
        monkeypatch.setattr(store_module, "_move", slow_move)
        photos.save("abc")
        for thread in threads:
            finish(thread)
        assert sorted(answers, key=str) == [True, "missing"]
        assert photos.check("abc") == "stored"

        threads, answers = [], []
        photos.save("b", "empty")
        for thread in threads:
            finish(thread)
        assert sorted(answers, key=str) == [True, "missing"]

    @not_on_windows
    def test_a_folder_lost_while_receiving_refuses_and_records_nothing(self, photos):
        photos.save("a")
        started, moved = threading.Barrier(9), threading.Event()

        def body_of(i):
            yield b"b"
            started.wait(10)
            assert moved.wait(10)
            yield str(i).encode()

        def unplug():
            started.wait(10)
            photos.root.rename(photos.away)
            moved.set()

        saves = [lambda i=i: photos.store.save("p1", info(f"b{i}"), body_of(i)) for i in range(8)]
        results = together(unplug, *saves)
        assert [type(result) for result in results[1:]] == [StoreMissing] * 8
        assert not photos.root.exists()

        photos.away.rename(photos.root)
        assert photos.records() == [("iPhone/2026/12/IMG_1.HEIC",)]
        assert photos.saved() == {"iPhone/2026/12/IMG_1.HEIC": "a"}
        photos.save("b0")
        assert photos.verify("b0") is True


def test_phones_with_the_same_name_get_separate_folders_and_a_phone_added_again_keeps_its_own(photos):
    photos.store.add_phone("p2", "iPhone")
    photos.store.add_phone("p3", "IPHONE")
    photos.store.add_phone("p1", "New name")
    for phone_id in ("p1", "p2", "p3"):
        photos.save("a", phone_id=phone_id)
    assert set(photos.saved()) == {
        "iPhone/2026/12/IMG_1.HEIC",
        "iPhone (2)/2026/12/IMG_1.HEIC",
        "IPHONE (3)/2026/12/IMG_1.HEIC",
    }


def test_every_phone_has_its_own_records(photos):
    photos.store.add_phone("p2", "iPhone")
    photos.save("a", phone_id="p2")
    assert photos.check("a") == "missing"
    assert photos.verify("a") is False


DANGEROUS = {
    "../x.jpg": ".._x.jpg",
    "..\\x.jpg": ".._x.jpg",
    "/etc/x.jpg": "_etc_x.jpg",
    "a:b.HEIC": "a_b.HEIC",
    'a\0\n<>"|?*.jpg': "a________.jpg",
    "CON.jpg": "_CON.jpg",
    "con": "_con",
    "Com1.tar.gz": "_Com1.tar.gz",
    "NUL .jpg": "_NUL .jpg",
    "CONTACT.jpg": "CONTACT.jpg",
    "._IMG_1.jpg": "_._IMG_1.jpg",
    "": "_",
    ".": "_",
    "..": "_",
    "   ": "_",
    "x.jpg.": "x.jpg",
    "x.jpg . ": "x.jpg",
    "\ud800x\udfff.jpg": "_x_.jpg",
}


class TestDangerousNames:
    @pytest.mark.parametrize(("name", "want"), DANGEROUS.items(), ids=map(ascii, DANGEROUS))
    def test_file(self, photos, name, want):
        photos.save("a", name)
        assert photos.saved() == {f"iPhone/2026/12/{want}": "a"}
        assert photos.verify("a") is True

    @pytest.mark.parametrize(("name", "want"), DANGEROUS.items(), ids=map(ascii, DANGEROUS))
    def test_phone(self, photos, name, want):
        photos.store.add_phone("p2", name)
        photos.save("a", phone_id="p2")
        assert photos.saved() == {f"{want}/2026/12/IMG_1.HEIC": "a"}

    def test_a_phone_named_like_the_records_folder_stays_separate(self, photos):
        photos.store.add_phone("p2", ".OPTIMG")
        photos.save("a", phone_id="p2")
        assert list(photos.saved()) == [".OPTIMG (2)/2026/12/IMG_1.HEIC"]

    def test_shortens_a_name_that_is_too_long_but_keeps_the_extension_and_the_number(self, photos):
        name = "가" * 200 + ".HEIC"
        photos.save("a", name)
        photos.save("b", name)
        first, second = sorted((path.split("/")[-1] for path in photos.saved()), key=len)
        assert re.fullmatch(r"\w+\.HEIC", first)
        assert re.fullmatch(r"\w+ \(2\)\.HEIC", second)
        assert len(second.encode()) <= 255
        assert photos.verify("a") is True
        assert photos.verify("b") is True

    def test_saves_a_name_with_a_very_long_part_that_looks_like_an_extension(self, photos):
        photos.save("a", "x." + "y" * 400)
        assert photos.verify("a") is True


def test_verify_is_false_for_a_file_damaged_after_saving(photos):
    photos.save("abc")
    photos.in_month("IMG_1.HEIC").write_text("abd")
    assert photos.verify("abc") is False


def test_verify_reads_the_file_to_the_end(photos):
    content = "a" * (3 << 20)
    photos.save(content)
    assert photos.verify(content) is True
    with photos.in_month("IMG_1.HEIC").open("r+b") as file:
        file.seek(-1, os.SEEK_END)
        file.write(b"b")
    assert photos.check(content) == "stored"
    assert photos.verify(content) is False


def test_a_file_deleted_after_saving_is_missing_in_check_and_false_in_verify(photos):
    photos.save("a")
    photos.in_month("IMG_1.HEIC").unlink()
    assert photos.check("a") == "missing"
    assert photos.verify("a") is False


SAME_ON_MACOS = [
    ("IMG_1.HEIC", "IMG_1.HEIC"),
    ("IMG_1.HEIC", "img_1.heic"),
    ("\u00c9.jpg", "\u00e9.jpg"),
    ("E\u0301.jpg", "\u00e9.jpg"),
    ("\uac00.jpg", "\u1100\u1161.jpg"),
    ("k.jpg", "\u212a.jpg"),
]


def replace_deleted(photos, first, second):
    photos.save("aaa", first)
    photos.in_month(first).unlink()
    photos.save("bbb", second)
    assert photos.check("aaa") == "missing"
    assert photos.check("bbb") == "stored"
    assert len(photos.records()) == 1

    photos.save("aaa", first)
    expect_both(photos, "aaa", "bbb", first, second)


@pytest.mark.parametrize(("first", "second"), SAME_ON_MACOS, ids=ascii)
def test_tells_apart_a_deleted_photo_and_another_one_of_the_same_size_in_its_place(any_disk, first, second):
    replace_deleted(any_disk, first, second)


def test_leaves_no_old_record_when_another_photo_takes_the_place_of_a_deleted_empty_file(photos):
    photos.save("")
    photos.in_month("IMG_1.HEIC").unlink()
    photos.save("a")
    assert len(photos.records()) == 1
    assert photos.check("a") == "stored"


class TestPhotosWithSimilarNames:
    OLD, NEW = "\u1100\u1161.jpg", "\uac00.jpg"

    def save_old(self, photos, content="bbb"):
        photos.save("first", "first.jpg")
        other = PhotoStore.open(photos.root)
        other._root = photos.store._root
        try:
            other.save("p1", info(content, self.OLD), body(content))
        finally:
            other.close()

    def stat_failing(self, photos, monkeypatch, error):
        old, stat_of = str(photos.store._root / f"iPhone/2026/12/{self.OLD}"), os.stat

        def failing(path, *arguments, **options):
            if str(path) == old:
                raise error
            return stat_of(path, *arguments, **options)

        monkeypatch.setattr(os, "stat", failing)

    def expect_kept(self, photos, content="bbb"):
        assert len(photos.records()) == 3
        assert photos.check(content) == "stored"
        assert photos.verify(content) is True
        assert photos.verify("aaa") is True

    @pytest.mark.parametrize("content", ["bbb", ""], ids=["photo", "empty file"])
    def test_keeps_the_record_of_a_file_that_is_still_there(self, any_disk, content):
        self.save_old(any_disk, content)
        any_disk.save("aaa", self.NEW)
        self.expect_kept(any_disk, content)

    @not_on_windows
    @pytest.mark.skipif(not WINDOWS and os.geteuid() == 0, reason="root reads folders without permission")
    def test_keeps_the_record_without_permission_to_look_into_the_folder(self, apart, monkeypatch):
        self.save_old(apart)
        forget_gone, month = apart.store._forget_gone, apart.in_month("")

        def forbidden(folder, path):
            month.chmod(0o000)
            try:
                forget_gone(folder, path)
            finally:
                month.chmod(0o700)

        monkeypatch.setattr(apart.store, "_forget_gone", forbidden)
        apart.save("aaa", self.NEW)
        self.expect_kept(apart)

    @pytest.mark.parametrize(
        "error",
        [
            OSError(errno.EIO, ""),
            OSError(errno.ETIMEDOUT, ""),
            windows_error(53, errno.ENOENT),
            windows_error(67, errno.ENOENT),
        ],
        ids=repr,
    )
    def test_keeps_the_record_when_it_cannot_tell_whether_the_file_is_there(self, apart, monkeypatch, error):
        self.save_old(apart)
        with monkeypatch.context() as patch:
            self.stat_failing(apart, patch, error)
            apart.save("aaa", self.NEW)
        self.expect_kept(apart)

    @pytest.mark.parametrize(
        "error",
        [
            windows_error(2, errno.ENOENT),
            windows_error(3, errno.ENOENT),
            *([] if WINDOWS else [OSError(errno.ENOENT, ""), OSError(errno.ENOTDIR, "")]),
        ],
        ids=repr,
    )
    def test_deletes_the_record_when_the_file_is_certainly_gone(self, apart, monkeypatch, error):
        self.save_old(apart)
        with monkeypatch.context() as patch:
            self.stat_failing(apart, patch, error)
            apart.save("aaa", self.NEW)
        assert len(apart.records()) == 2
        assert apart.check("bbb") == "missing"

    def test_keeps_the_record_on_a_disk_where_all_files_have_the_same_number(self, apart, monkeypatch):
        self.save_old(apart)
        with monkeypatch.context() as patch:
            patch.setattr(os.path, "samefile", lambda first, second: True)
            apart.save("aaa", self.NEW)
        self.expect_kept(apart)

    def test_keeps_the_record_of_an_edited_file(self, apart):
        self.save_old(apart)
        apart.in_month(self.OLD).write_text("edited photo", "utf-8")
        apart.save("aaa", self.NEW)
        assert len(apart.records()) == 3
        assert apart.verify("bbb") is False
        assert len(apart.records()) == 2


@pytest.mark.parametrize("broken", ["stat", "samefile"])
def test_a_deleted_photo_of_the_same_name_is_gone_even_if_the_disk_answers_wrongly(photos, monkeypatch, broken):
    photos.save("aaa")
    photos.in_month("IMG_1.HEIC").unlink()
    old, stat_of = str(photos.store._root / "iPhone/2026/12/IMG_1.HEIC"), os.stat

    def failing(path, *arguments, **options):
        if str(path) == old:
            raise OSError(errno.EIO, "")
        return stat_of(path, *arguments, **options)

    with monkeypatch.context() as patch:
        if broken == "stat":
            patch.setattr(os, "stat", failing)
        else:
            patch.setattr(os.path, "samefile", lambda first, second: False)
        photos.save("bbb")
    assert photos.saved() == {"iPhone/2026/12/IMG_1.HEIC": "bbb"}
    assert photos.check("aaa") == "missing"
    assert photos.verify("bbb") is True


def test_deletes_the_record_of_a_deleted_photo_before_the_move(photos):
    photos.save("aaa")
    photos.in_month("IMG_1.HEIC").unlink()
    index = photos.index()
    index.execute("CREATE TRIGGER stop BEFORE INSERT ON file BEGIN SELECT RAISE(ABORT, 'stopped'); END")
    index.close()
    with pytest.raises(sqlite3.Error, match="stopped"):
        photos.save("bbb")
    assert photos.saved() == {"iPhone/2026/12/IMG_1.HEIC": "bbb"}
    assert photos.check("aaa") == "missing"
    assert photos.records() == []


def test_damage_of_the_same_size_is_repaired_by_receiving_the_original_again_after_verify(photos):
    photos.save("abc")
    photos.in_month("IMG_1.HEIC").write_text("abd")
    assert photos.verify("abc") is False
    assert photos.check("abc") == "missing"
    photos.save("abc")
    assert photos.saved() == {"iPhone/2026/12/IMG_1.HEIC": "abd", "iPhone/2026/12/IMG_1 (2).HEIC": "abc"}
    assert photos.check("abc") == "stored"
    assert photos.verify("abc") is True


def _short_read(file):
    yield b"a"


def _whole_read(file):
    yield file.readall()


def test_a_file_that_cannot_be_opened_is_not_verified_and_keeps_its_record(photos, monkeypatch):
    photos.save("a")

    def refuse(path, mode):
        raise PermissionError(errno.EACCES, "cannot open")

    with monkeypatch.context() as patch:
        patch.setattr(store_module, "open", refuse, raising=False)
        with pytest.raises(PermissionError, match="cannot open"):
            photos.verify("a")
    assert photos.check("a") == "stored"
    assert photos.verify("a") is True


class TestWhileVerifyReads:
    def test_passes_on_a_read_error_and_keeps_the_record(self, photos, verify_reading):
        photos.save("abc")

        def broken(file):
            yield b"a"
            raise OSError(errno.EIO, "reading failed")

        with pytest.raises(OSError, match="reading failed"):
            verify_reading(photos, "abc", broken)
        assert photos.check("abc") == "stored"
        assert photos.verify("abc") is True

    @not_on_windows
    @pytest.mark.parametrize("read", [_whole_read, _short_read])
    def test_a_lost_storage_folder_is_StoreMissing_and_the_records_are_there_when_it_is_back(
        self, photos, verify_reading, read
    ):
        photos.save("abc")

        def unplugged(file):
            photos.root.rename(photos.away)
            yield from read(file)

        with pytest.raises(StoreMissing):
            verify_reading(photos, "abc", unplugged)
        assert not photos.root.exists()
        photos.away.rename(photos.root)
        assert photos.check("abc") == "stored"
        assert photos.verify("abc") is True

    @not_on_windows
    @pytest.mark.parametrize("before_opening", [True, False])
    def test_deletes_no_record_even_if_the_lost_record_file_can_still_be_written(
        self, photos, monkeypatch, before_opening
    ):
        photos.save("abc")
        photos.store._db.execute("PRAGMA journal_mode = MEMORY")

        def open_file(path, mode):
            file = None if before_opening else _ReadFile(path, _short_read)
            photos.root.rename(photos.away)
            return file or open(path, mode)

        with monkeypatch.context() as patch:
            patch.setattr(store_module, "open", open_file, raising=False)
            with pytest.raises(StoreMissing):
                photos.verify("abc")
        photos.away.rename(photos.root)
        assert photos.check("abc") == "stored"
        assert photos.verify("abc") is True

    def test_does_not_delete_the_new_record_of_a_file_saved_again_under_another_name(self, photos, verify_reading):
        photos.save("abc")
        photos.in_month("IMG_1.HEIC").write_text("ab")

        def saved_meanwhile(file):
            old = file.readall()
            finish(in_thread(lambda: photos.save("abc")))
            yield old

        assert verify_reading(photos, "abc", saved_meanwhile) is False
        assert len(photos.saved()) == 2
        assert photos.check("abc") == "stored"

    def test_does_not_delete_the_new_record_of_a_missing_file_saved_again_under_the_same_name(
        self, photos, monkeypatch
    ):
        photos.save("abc")
        photos.in_month("IMG_1.HEIC").unlink()
        saving = []

        def open_file(path, mode):
            try:
                return open(path, mode)
            except FileNotFoundError:
                saving.append(in_thread(lambda: photos.save("abc")))
                saving[0].join(0.2)
                raise

        monkeypatch.setattr(store_module, "open", open_file, raising=False)
        assert photos.verify("abc") is False
        finish(saving[0])
        assert photos.saved() == {"iPhone/2026/12/IMG_1.HEIC": "abc"}
        assert photos.check("abc") == "stored"


def test_records_a_deleted_file_again_when_it_is_received_again(photos):
    photos.save("a")
    photos.in_month("IMG_1.HEIC").unlink()
    photos.save("a")
    assert photos.saved() == {"iPhone/2026/12/IMG_1.HEIC": "a"}
    assert photos.verify("a") is True


def test_leaves_a_file_of_another_size_alone_and_records_the_newly_received_one(photos):
    photos.save("abc")
    photos.in_month("IMG_1.HEIC").write_text("ab")
    assert photos.check("abc") == "missing"
    photos.save("abc")
    assert photos.saved() == {"iPhone/2026/12/IMG_1.HEIC": "ab", "iPhone/2026/12/IMG_1 (2).HEIC": "abc"}
    assert photos.check("abc") == "stored"
    assert photos.verify("abc") is True


def test_failing_to_record_after_the_move_only_leads_to_a_second_file_next_time(photos):
    index = photos.index()
    index.execute("CREATE TRIGGER stop BEFORE INSERT ON file BEGIN SELECT RAISE(ABORT, 'stopped'); END")
    with pytest.raises(sqlite3.Error, match="stopped"):
        photos.save("a")
    assert photos.saved() == {"iPhone/2026/12/IMG_1.HEIC": "a"}
    assert photos.check("a") == "missing"

    index.execute("DROP TRIGGER stop")
    index.close()
    photos.save("a")
    assert photos.saved() == {"iPhone/2026/12/IMG_1.HEIC": "a", "iPhone/2026/12/IMG_1 (2).HEIC": "a"}
    assert photos.verify("a") is True


def test_failing_to_move_records_nothing_and_frees_the_reserved_name(photos, monkeypatch):
    def fail(source, target):
        raise PermissionError(errno.EACCES, "cannot move")

    with monkeypatch.context() as patch:
        patch.setattr(store_module, "_move", fail)
        with pytest.raises(PermissionError, match="cannot move"):
            photos.save("a")
    assert photos.saved() == {}
    assert photos.receiving() == []
    assert photos.records() == []
    photos.save("a")
    assert photos.saved() == {"iPhone/2026/12/IMG_1.HEIC": "a"}


@pytest.mark.parametrize("moved", [False, True])
def test_an_interrupted_move_removes_the_empty_file_but_never_the_moved_one(photos, monkeypatch, moved):
    move = store_module._move

    def interrupted(source, target):
        if moved:
            move(source, target)
        raise KeyboardInterrupt

    with monkeypatch.context() as patch:
        patch.setattr(store_module, "_move", interrupted)
        with pytest.raises(KeyboardInterrupt):
            photos.save("a")
    assert photos.saved() == ({"iPhone/2026/12/IMG_1.HEIC": "a"} if moved else {})
    assert photos.receiving() == []
    assert photos.check("a") == "missing"
    photos.save("a")
    assert photos.verify("a") is True


class TestSurvivesPowerLoss:
    @pytest.fixture
    def flushed(self, photos, monkeypatch):
        flush = store_module._flush_folder
        calls = []

        def record(folder):
            path = Path(os.path.relpath(folder, store_module._long_path(photos.root))).as_posix()
            calls.append((path, len(photos.saved()), len(photos.records())))
            flush(folder)

        monkeypatch.setattr(store_module, "_flush_folder", record)
        return calls

    def test_flushes_between_the_move_and_the_record_and_also_the_parents_of_new_folders(self, photos, flushed):
        new_month = [(".", 0, 0), ("iPhone", 0, 0), ("iPhone/2026", 0, 0)]
        photos.save("a")
        assert flushed == [*new_month, ("iPhone/2026/12", 1, 0), (".optimg", 1, 1)]

        flushed.clear()
        photos.save("b")
        assert flushed == [("iPhone/2026/12", 2, 1), (".optimg", 2, 2)]

        photos.in_month("IMG_1.HEIC").unlink()
        flushed.clear()
        photos.save("d")
        assert flushed == [(".optimg", 2, 1), ("iPhone/2026/12", 2, 1), (".optimg", 2, 2)]

        shutil.rmtree(photos.root / "iPhone")
        flushed.clear()
        photos.save("c", "new.HEIC")
        assert [path for path, *_ in flushed] == [".", "iPhone", "iPhone/2026", "iPhone/2026/12", ".optimg"]

    def test_flushes_new_folders_again_next_time_if_it_failed(self, photos, flushed, monkeypatch):
        def fail(folder):
            raise OSError(errno.EIO, "cannot flush")

        with monkeypatch.context() as patch:
            patch.setattr(store_module, "_flush_folder", fail)
            with pytest.raises(OSError, match="cannot flush"):
                photos.save("a")
        assert photos.saved() == {}
        photos.save("a")
        assert [path for path, *_ in flushed][:3] == [".", "iPhone", "iPhone/2026"]

    def test_flushes_the_parents_of_a_new_storage_folder(self, tmp_path, monkeypatch):
        calls = []
        monkeypatch.setattr(store_module, "_flush_folder", calls.append)
        PhotoStore.create(tmp_path / "a/b").close()
        assert set(calls) == {tmp_path / "a/b", tmp_path / "a", tmp_path}

    @not_on_windows
    @pytest.mark.parametrize(
        ("code", "refused"),
        [
            (errno.ENOTSUP, None),
            (errno.EINVAL, None),
            (errno.ENOTTY, None),
            (errno.EIO, OSError),
            (errno.ENOSPC, DiskFull),
        ],
        ids=lambda value: errno.errorcode.get(value) if isinstance(value, int) else "",
    )
    def test_saves_on_disks_that_cannot_flush_but_records_nothing_after_other_errors(
        self, photos, monkeypatch, code, refused
    ):
        import fcntl

        photos.save("a")
        fsync = os.fsync

        def flush(descriptor, *arguments):
            if stat.S_ISDIR(os.fstat(descriptor).st_mode):
                raise OSError(code, "folder")
            fsync(descriptor)

        with monkeypatch.context() as patch:
            patch.setattr(os, "fsync", flush)
            patch.setattr(fcntl, "fcntl", flush)
            if refused:
                with pytest.raises(refused):
                    photos.save("b")
            else:
                photos.save("b")
        assert photos.saved() == {"iPhone/2026/12/IMG_1.HEIC": "a", "iPhone/2026/12/IMG_1 (2).HEIC": "b"}
        assert photos.check("b") == ("missing" if refused else "stored")
        photos.save("b")
        assert photos.verify("b") is True


def test_moving_a_missing_file_is_the_same_error_on_every_OS(tmp_path):
    with pytest.raises(FileNotFoundError):
        store_module._move(tmp_path / "none", tmp_path / "target")


@only_on_windows
def test_moving_returns_after_reaching_the_disk_on_Windows(tmp_path, monkeypatch):
    real = ctypes.WinDLL("kernel32", use_last_error=True).MoveFileExW
    calls = []

    class MoveFileExW:
        def __call__(self, *arguments):
            calls.append(arguments)
            real.argtypes = self.argtypes
            return real(*arguments)

    monkeypatch.setattr(ctypes, "WinDLL", lambda *_, **__: SimpleNamespace(MoveFileExW=MoveFileExW()))
    source, target = tmp_path / "source", tmp_path / "target"
    source.write_text("a")
    target.touch()
    store_module._move(source, target)
    replace_existing, write_through = 0x1, 0x8
    assert calls == [(str(source), str(target), replace_existing | write_through)]
    assert target.read_text() == "a"
    assert not source.exists()


def test_deletes_a_partial_file_even_if_its_path_is_long(tmp_path):
    root = tmp_path / ("d" * (190 - len(str(tmp_path))))
    PhotoStore.create(root).close()
    left = store_module._long_path(root) / ".optimg/tmp" / f"{hash_of('a')}-1234567890"
    left.write_text("partial file", "utf-8")
    PhotoStore.open(root).close()
    assert not left.exists()


@pytest.mark.parametrize(
    ("path", "want"),
    [
        ("Z:\\", "\\\\?\\Z:\\x\\y"),
        ("D:\\photos", "\\\\?\\D:\\photos\\x\\y"),
        ("\\\\nas\\share\\photos", "\\\\?\\UNC\\nas\\share\\photos\\x\\y"),
        ("\\\\?\\D:\\photos", "\\\\?\\D:\\photos\\x\\y"),
    ],
)
def test_long_paths_on_Windows(path, want):
    assert str(PureWindowsPath(store_module._prefixed(path)) / "x/y") == want


def test_a_registered_smaller_copy_is_optimizedCopy_even_if_the_file_is_saved(photos):
    photos.save("a")
    photos.store.register_copies("p1", [hash_of("a"), hash_of("b")])
    photos.store.register_copies("p1", [hash_of("b")])
    assert photos.check("a") == "optimizedCopy"
    assert photos.check("b") == "optimizedCopy"
    assert photos.check("c") == "missing"


def test_an_unknown_phone_is_a_ValueError(photos):
    for action in (
        lambda: photos.store.check("x", []),
        lambda: photos.store.verify("x", hash_of("a")),
        lambda: photos.store.register_copies("x", []),
        lambda: photos.save("a", phone_id="x"),
    ):
        with pytest.raises(ValueError, match="unknown phone"):
            action()
    assert photos.saved() == {}


def all_refused(photos):
    for action in (
        lambda: photos.check("a"),
        lambda: photos.save("b"),
        lambda: photos.verify("a"),
        lambda: photos.store.register_copies("p1", [hash_of("a")]),
        lambda: photos.store.add_phone("p2", "iPhone"),
    ):
        with pytest.raises(StoreMissing):
            action()


class TestMissingFolder:
    def test_open_raises_StoreMissing_and_creates_no_folder(self, tmp_path):
        missing = tmp_path / "none"
        with pytest.raises(StoreMissing):
            PhotoStore.open(missing)
        assert not missing.exists()

        plain = tmp_path / "plain"
        plain.mkdir()
        with pytest.raises(StoreMissing):
            PhotoStore.open(plain)
        assert list(plain.iterdir()) == []

    @not_on_windows
    def test_a_folder_that_cannot_even_be_looked_at_is_missing_and_used_again_when_it_is_back(self, photos):
        photos.save("a")
        photos.root.chmod(0o000)
        try:
            all_refused(photos)
            with pytest.raises(StoreMissing):
                PhotoStore.open(photos.root)
            assert PhotoStore.exists_at(photos.root) is False
        finally:
            photos.root.chmod(0o700)
        assert PhotoStore.exists_at(photos.root) is True
        assert photos.check("a") == "stored"

    @not_on_windows
    def test_refuses_everything_when_the_storage_folder_is_lost_and_does_not_create_it_again(self, photos):
        photos.save("a")
        photos.root.rename(photos.away)
        all_refused(photos)
        assert not photos.root.exists()

    @not_on_windows
    def test_refuses_when_only_the_records_folder_is_lost(self, photos):
        photos.save("a")
        (photos.root / ".optimg").rename(photos.temp / "gone")
        all_refused(photos)
        assert not (photos.root / ".optimg").exists()

    @not_on_windows
    def test_refuses_when_the_folder_is_lost_while_receiving_and_does_not_create_it_again(self, photos):
        def unplugged():
            yield b"a"
            photos.root.rename(photos.away)
            yield b"b"

        with pytest.raises(StoreMissing):
            photos.store.save("p1", info("ab"), unplugged())
        assert not photos.root.exists()

    @not_on_windows
    def test_does_not_report_success_when_the_folder_is_lost_right_after_the_move(self, photos, monkeypatch):
        move = store_module._move

        def then_unplug(source, target):
            move(source, target)
            photos.root.rename(photos.away)

        with monkeypatch.context() as patch:
            patch.setattr(store_module, "_move", then_unplug)
            with pytest.raises(StoreMissing):
                photos.save("a")
        photos.away.rename(photos.root)
        photos.reopen()
        assert photos.check("a") == "missing" or photos.verify("a")
        photos.save("a")
        assert photos.verify("a") is True


def _subst(*arguments):
    return subprocess.run(["subst", *arguments], capture_output=True)


@only_on_windows
class TestDriveRemovedWhileRunning:
    @pytest.fixture(autouse=True)
    def drive(self, photos):
        photos.save("abc")
        photos.store.close()
        folder = photos.root
        self.drive = next(
            f"{letter}:"
            for letter in "ZYXWVUTSRQPONMLKJIHGFED"
            if not os.path.isdir(f"{letter}:\\") and _subst(f"{letter}:", str(folder)).returncode == 0
        )
        self.plug = lambda: _subst(self.drive, str(folder)).check_returncode()
        try:
            photos.root = Path(f"{self.drive}\\")
            photos.store = PhotoStore.open(photos.root)
            yield
        finally:
            _subst(self.drive, "/D")

    def unplug(self):
        _subst(self.drive, "/D")
        assert not os.path.isdir(f"{self.drive}\\")

    def expect_intact(self, photos):
        self.plug()
        assert photos.saved() == {"iPhone/2026/12/IMG_1.HEIC": "abc"}
        assert photos.check("abc") == "stored"
        assert photos.verify("abc") is True

    def test_refuses_everything_and_goes_on_when_the_drive_is_back(self, photos):
        self.unplug()
        all_refused(photos)
        with pytest.raises(StoreMissing):
            PhotoStore.open(photos.root)
        self.expect_intact(photos)
        photos.save("b")
        assert photos.verify("b") is True

    def test_refuses_the_file_being_received(self, photos):
        def unplugged():
            yield b"a"
            self.unplug()
            yield b"b"

        with pytest.raises(StoreMissing):
            photos.store.save("p1", info("ab"), unplugged())
        self.expect_intact(photos)
        assert photos.check("ab") == "missing"

    @pytest.mark.parametrize("read", [_whole_read, _short_read])
    def test_keeps_the_record_of_the_file_verify_was_reading(self, photos, verify_reading, read):
        def unplugged(file):
            self.unplug()
            yield from read(file)

        with pytest.raises(StoreMissing):
            verify_reading(photos, "abc", unplugged)
        self.expect_intact(photos)


def hdiutil(*arguments):
    subprocess.run(["hdiutil", *arguments], check=True, capture_output=True, timeout=30)


def attach(image, mount):
    mount.mkdir(exist_ok=True)
    hdiutil("attach", image, "-nobrowse", "-mountpoint", mount)


def detach(mount):
    hdiutil("detach", mount, "-force")


@only_on_macos
@pytest.mark.parametrize("file_system", ["APFS", "HFS+J"])
def test_a_photo_is_there_after_a_power_loss_right_after_saving(tmp_path, file_system):
    image, mount = tmp_path / "disk.dmg", tmp_path / "disk"
    hdiutil("create", "-size", "64m", "-fs", file_system, "-volname", "optimgtest", image)
    attach(image, mount)
    try:
        photos = Photos(mount)
        steps = [("a" * 200_000, TAKEN_AT), ("b" * 200_000, TAKEN_AT), ("c" * 200_000, datetime(2027, 1, 1))]
        for i, (content, taken_at) in enumerate(steps):
            photos.save(content, taken_at=taken_at)
            shutil.copyfile(image, tmp_path / f"cut{i}.dmg")
        photos.store.close()
    finally:
        detach(mount)

    for i in range(len(steps)):
        attach(tmp_path / f"cut{i}.dmg", mount)
        try:
            photos.store = PhotoStore.open(photos.root)
            for content, _ in steps[: i + 1]:
                assert photos.check(content) == "stored"
                assert photos.verify(content) is True
            photos.store.close()
        finally:
            detach(mount)


@only_on_macos
@pytest.mark.parametrize("file_system", ["APFS", "HFS+J"])
def test_a_power_loss_while_recording_does_not_damage_the_record_file(tmp_path, monkeypatch, file_system):
    image, cut, mount = tmp_path / "disk.dmg", tmp_path / "cut.dmg", tmp_path / "disk"
    hdiutil("create", "-size", "64m", "-fs", file_system, "-volname", "optimgtest", image)
    attach(image, mount)
    try:
        photos = Photos(mount)
        flush = store_module._flush_folder
        index = photos.root / ".optimg/index.db"
        photos.save("0")
        size = index.stat().st_size

        def cut_when_grown(folder):
            if folder.name == ".optimg" and index.stat().st_size > size and not cut.exists():
                shutil.copyfile(image, cut)
            flush(folder)

        monkeypatch.setattr(store_module, "_flush_folder", cut_when_grown)
        saved = ["0"]
        for i in range(1, 200):
            photos.save(str(i), "long name " * 20)
            saved.append(str(i))
            if cut.exists():
                break
        photos.store.close()
    finally:
        detach(mount)

    attach(cut, mount)
    try:
        photos.store = PhotoStore.open(photos.root)
        for content in saved[:-1]:
            assert photos.check(content) == "stored"
            assert photos.verify(content) is True
        photos.store.close()
    finally:
        detach(mount)


@only_on_macos
def test_tells_photos_apart_on_a_case_sensitive_disk(tmp_path):
    image, mount = tmp_path / "disk.dmg", tmp_path / "disk"
    hdiutil("create", "-size", "64m", "-fs", "Case-sensitive APFS", "-volname", "optimgtest", image)
    attach(image, mount)
    try:
        for i, (first, second) in enumerate(SAME_ON_MACOS):
            (mount / str(i)).mkdir()
            photos = Photos(mount / str(i))
            replace_deleted(photos, first, second)
            photos.store.close()
    finally:
        detach(mount)


@only_on_macos
class TestRealDisk:
    @pytest.fixture(autouse=True)
    def disk(self, tmp_path):
        image, self.mount = tmp_path / "disk.dmg", tmp_path / "disk"
        self.attach = lambda: attach(image, self.mount)
        self.detach = lambda: detach(self.mount)
        hdiutil("create", "-size", "4m", "-fs", "ExFAT", "-volname", "optimgtest", image)
        self.attach()
        try:
            self.photos = Photos(self.mount)
            yield
            self.photos.store.close()
        finally:
            if self.mount.is_mount():
                self.detach()

    def test_a_full_disk_is_DiskFull_and_leaves_nothing(self):
        photos = self.photos
        photos.save("a")
        big = "b" * (8 << 20)
        with pytest.raises(DiskFull):
            photos.save(big)
        assert photos.receiving() == []
        assert photos.check(big) == "missing"
        assert photos.check("a") == "stored"
        assert photos.verify("a") is True
        photos.save("c")
        assert photos.verify("c") is True

    def test_refuses_while_the_disk_is_away_and_goes_on_after_reopening(self):
        photos = self.photos
        photos.save("a")
        self.detach()
        all_refused(photos)
        with pytest.raises(StoreMissing):
            PhotoStore.open(photos.root)
        assert list(self.mount.iterdir()) == []

        self.attach()
        assert photos.store.can_write() is False
        photos.reopen()
        assert photos.check("a") == "stored"
        assert photos.verify("a") is True
        photos.save("b")
        assert photos.verify("b") is True

    def test_records_stay_when_the_disk_is_removed_while_receiving_or_verifying(self, verify_reading):
        photos = self.photos
        photos.save("a")

        def unplugged_body():
            yield b"b"
            self.detach()
            yield b"c"

        def unplugged_read(file):
            self.detach()
            yield file.readall()

        with pytest.raises(StoreMissing):
            photos.store.save("p1", info("bc"), unplugged_body())
        self.attach()
        photos.reopen()
        with pytest.raises(StoreMissing):
            verify_reading(photos, "a", unplugged_read)
        self.attach()
        photos.reopen()
        assert photos.receiving() == []
        assert photos.records() == [("iPhone/2026/12/IMG_1.HEIC",)]
        assert photos.check("a") == "stored"
        assert photos.verify("a") is True


@pytest.mark.skipif(not (WINDOWS or sys.platform == "darwin"), reason="cannot make a file that cannot be deleted")
def test_opens_despite_a_temporary_file_it_cannot_delete_and_deletes_it_next_time(photos):
    held = photos.root / ".optimg/tmp/held"
    held.write_text("being scanned", "utf-8")
    (photos.root / ".optimg/tmp/left").write_text("partial file", "utf-8")
    if WINDOWS:
        release = held.open().close
    else:
        subprocess.run(["chflags", "uchg", held], check=True)
        release = lambda: subprocess.run(["chflags", "nouchg", held], check=True)  # noqa: E731
    try:
        photos.reopen()
        assert photos.receiving() == ["held"]
        photos.save("a")
        assert photos.verify("a") is True
    finally:
        release()
    photos.reopen()
    assert photos.receiving() == []


@not_on_windows
@pytest.mark.skipif(shutil.which("lsof") is None, reason="lsof is missing")
def test_does_not_keep_hold_of_a_damaged_record_file_it_cannot_open(photos):
    other = photos.temp / "damaged"
    PhotoStore.create(other).close()
    (other / ".optimg/index.db").write_text("Not an SQLite file. " * 100, "utf-8")
    with pytest.raises(sqlite3.DatabaseError) as error:
        PhotoStore.open(other)
    opened = subprocess.run(["lsof", "-p", str(os.getpid())], capture_output=True, text=True).stdout
    assert error.value
    assert "photos/.optimg/index.db" in opened
    assert "damaged/.optimg/index.db" not in opened


def test_open_deletes_only_partial_files_and_keeps_the_records(photos):
    photos.save("a")
    (photos.root / ".optimg/tmp/left").write_text("partial file", "utf-8")
    mine = photos.root / "mine.txt"
    mine.write_text("user", "utf-8")
    photos.reopen()
    assert photos.receiving() == []
    assert mine.exists()
    assert photos.verify("a") is True


def test_create_on_a_used_folder_keeps_the_records(photos):
    photos.save("a")
    photos.store.close()
    photos.store = PhotoStore.create(photos.root)
    assert photos.check("a") == "stored"


def test_the_records_move_with_the_storage_folder(photos):
    photos.save("a")
    photos.store.close()
    photos.root = photos.root.rename(photos.temp / "moved")
    photos.store = PhotoStore.open(photos.root)
    assert photos.verify("a") is True


def test_goes_on_with_a_storage_folder_made_by_Dart(tmp_path):
    root = tmp_path / "store"
    shutil.copytree(Path(__file__).parent / "data/dart_store", root)
    store = PhotoStore.open(root)
    try:
        stored = [hash_of("first\n"), hash_of("second\r\n"), hash_of("한글 내용\n")]
        copy = hash_of("copy\n")
        assert store.check("phone-1", [*stored, copy, hash_of("none")]) == {
            **dict.fromkeys(stored, "stored"),
            copy: "optimizedCopy",
            hash_of("none"): "missing",
        }
        assert all(store.verify("phone-1", item) for item in stored)
        assert store.check("phone-2", stored) == dict(zip(stored, ["stored", "missing", "missing"], strict=True))

        store.add_phone("phone-1", "Other name")
        store.save("phone-1", info("third", "IMG_0001.HEIC"), body("third"))
        assert (root / "optimg/2026/12/IMG_0001 (3).HEIC").read_text() == "third"
    finally:
        store.close()


@pytest.mark.parametrize(
    ("error", "full"),
    [
        (windows_error(112), True),
        (windows_error(39), True),
        (windows_error(28), False),
        (OSError(errno.ENOSPC, ""), True),
        (OSError(errno.EIO, ""), False),
        (OSError(39, ""), False),
        (OSError(112, ""), False),
        (OSError(), False),
    ],
    ids=repr,
)
def test_only_errors_of_a_full_disk_become_DiskFull(photos, monkeypatch, error, full):
    def fail(descriptor):
        raise error

    monkeypatch.setattr(os, "fsync", fail)
    with pytest.raises(DiskFull if full else OSError) as raised:
        photos.save("a")
    assert full or raised.value is error
    assert photos.saved() == {}
    assert photos.receiving() == []


def test_a_record_file_that_cannot_grow_is_DiskFull_and_registers_nothing(photos):
    photos.save("a")
    hashes = [f"{i:064}" for i in range(500)]
    photos.store._db.execute("PRAGMA max_page_count = 1")
    with pytest.raises(DiskFull):
        photos.store.register_copies("p1", hashes)
    assert set(photos.store.check("p1", hashes).values()) == {"missing"}
    assert photos.verify("a") is True
