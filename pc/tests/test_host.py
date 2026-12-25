import shutil
import socket
import sys
import threading
import time
from contextlib import contextmanager
from types import SimpleNamespace

import pytest
from phone import Phone, ask_pairing
from test_server import eventually, read_reply

from optimg import host as host_module
from optimg import server as server_module
from optimg.host import (
    AlreadyRunning,
    Broken,
    FolderMissing,
    FolderUnusable,
    Host,
    RecordsMissing,
    Running,
    SettingsDamaged,
    SettingsNotWritten,
)
from optimg.identity import ServerIdentity
from optimg.store import DiskFull, PhotoStore, StoreMissing
from optimg.system import Address

WIFI = Address("192.168.0.5", "Wi-Fi")
CABLE = Address("10.0.0.7", "Ethernet")
HOUR = 3600

not_on_windows = pytest.mark.skipif(
    sys.platform == "win32", reason="Windows does not let a folder in use be taken away"
)


class Bonjour:
    def __init__(self):
        self.active = []
        self.started = 0
        self.fails = False
        self.on_stop = None

    def advertise(self, name, port, pc_id, ips):
        if self.fails:
            raise OSError("no network")
        service = SimpleNamespace(name=name, port=port, pc_id=pc_id, ips=ips)
        self.active.append(service)
        self.started += 1

        def stop():
            self.active.remove(service)
            on_stop, self.on_stop = self.on_stop, None
            if on_stop:
                on_stop()

        return stop


class Awake:
    def __init__(self):
        self.calls = []
        self.fails = False

    def keep(self, on):
        self.calls.append(on)
        if self.fails:
            raise OSError("failed")


class Pc:
    def __init__(self, temp):
        self.temp = temp
        self.config = temp / "config"
        self.photos = temp / "photos"
        self.addresses = [WIFI]
        self.lookups = 0
        self.before_lookup = lambda: None
        self.bonjour = Bonjour()
        self.awake = Awake()
        self.hosts = []

    def _list_addresses(self):
        self.lookups += 1
        self.before_lookup()
        return list(self.addresses)

    def new_host(self, **options):
        host = Host(
            self.config,
            **{
                "list_addresses": self._list_addresses,
                "advertise": self.bonjour.advertise,
                "keep_awake": self.awake.keep,
                "check_interval": 0.02,
                "port": 0,
                **options,
            },
        )
        self.hosts.append(host)
        return host

    def running(self, folder=None, **options):
        host = self.new_host(**options)
        host.start()
        if folder or not host.folder:
            host.choose_folder(str(folder or self.photos))
        host.open()
        until(host, Running)
        return host

    def some_checks(self):
        target = self.lookups + 3
        eventually(lambda: self.lookups >= target)

    def copy_folder(self):
        shutil.copytree(self.photos, self.temp / "copy")

    def swap_folder(self):
        holding, swapped = threading.Event(), threading.Event()

        def hold():
            holding.set()
            swapped.wait(5)

        before, self.before_lookup = self.before_lookup, hold
        assert holding.wait(5)
        self.photos.rename(self.temp / "unplugged")
        (self.temp / "copy").rename(self.photos)
        self.before_lookup = before
        swapped.set()


def until(host, kind, test=lambda state: True):
    found = []

    def look():
        state = host.state
        if isinstance(state, kind) and test(state):
            found.append(state)
        return found

    eventually(look)
    return found[0]


def pair(host, name="iPhone"):
    pairing = host.state.pairing
    return Phone(pairing.port, pairing.code, name)


@contextmanager
def permissions(path, mode):
    path.chmod(mode)
    try:
        yield
    finally:
        path.chmod(0o700)


@pytest.fixture
def pc(tmp_path, monkeypatch):
    monkeypatch.setattr(server_module, "_TICK", 0.02)
    temp = tmp_path / "Café 写真"
    temp.mkdir()
    pc = Pc(temp)
    yield pc
    for host in pc.hosts:
        host.stop()


@pytest.fixture
def clock(monkeypatch):
    clock = SimpleNamespace(now=time.monotonic())
    monkeypatch.setattr(host_module, "time", SimpleNamespace(monotonic=lambda: clock.now))
    return clock


def test_starts_receiving_once_a_folder_is_chosen_and_uses_it_again_next_time(pc):
    first = pc.new_host()
    first.start()
    assert first.folder is None
    first.choose_folder(str(pc.photos))
    first.open()
    assert until(first, Running).folder == str(pc.photos)
    first.stop()
    assert (pc.config / "folder.txt").read_bytes() == str(pc.photos).encode()

    assert pc.running().state.folder == str(pc.photos)


def test_a_missing_remembered_folder_is_reported_not_created_and_used_when_it_is_back(pc):
    first = pc.running()
    phone = pair(first)
    first.stop()
    pc.photos.rename(pc.temp / "away")

    host = pc.new_host()
    host.start()
    host.open()
    assert until(host, FolderMissing).folder == str(pc.photos)
    time.sleep(0.1)
    assert not pc.photos.exists()

    (pc.temp / "away").rename(pc.photos)
    phone.port = until(host, Running).pairing.port
    assert phone.send("IMG_1.HEIC") == 204


@not_on_windows
def test_a_folder_lost_while_receiving_is_told_to_the_phone_and_used_when_it_is_back(pc):
    host = pc.running()
    phone = pair(host)
    pc.copy_folder()
    shutil.rmtree(pc.photos)

    assert until(host, FolderMissing).folder == str(pc.photos)
    assert phone.send("IMG_1.HEIC") == 503
    pairing = host._pairing
    assert ask_pairing(pairing.port, pairing.code)[0] == 503
    assert not pc.photos.exists()

    (pc.temp / "copy").rename(pc.photos)
    state = until(host, Running)
    assert state.failure is None
    phone.port = state.pairing.port
    assert phone.send("IMG_2.HEIC", b"photo") == 204
    host.stop()
    phone.port = pc.running().state.pairing.port
    assert phone.check(b"photo") == "stored"


@not_on_windows
def test_reopens_after_the_disk_was_away_only_between_two_checks(pc):
    host = pc.running()
    phone = pair(host)
    pc.copy_folder()
    pressing = threading.Event()

    def press():
        while not pressing.wait(0.001):
            host.renew_pairing()

    presser = threading.Thread(target=press)
    presser.start()
    try:
        pc.swap_folder()
        assert phone.send("IMG_1.HEIC") == 500
        eventually(lambda: pc.bonjour.started == 2)
        phone.port = until(host, Running).pairing.port
        assert phone.send("IMG_2.HEIC", b"photo") == 204
        assert phone.check(b"photo") == "stored"
    finally:
        pressing.set()
        presser.join()


@not_on_windows
def test_a_store_still_unusable_after_reopening_keeps_its_reason_and_is_not_reopened_without_a_request(pc):
    host = pc.running()
    phone = pair(host)
    pc.copy_folder()
    (pc.temp / "copy/.optimg/index.db").chmod(0o400)
    pc.swap_folder()
    for opened in (2, 3):
        phone.port = until(host, Running).pairing.port
        assert phone.send("IMG_1.HEIC") == 500
        eventually(lambda opened=opened: pc.bonjour.started == opened)
        until(host, Running)
        pc.some_checks()
        pc.some_checks()
        assert pc.bonjour.started == opened
        assert host.state.failure
        assert host.state.renewed_by_failure == opened - 1


@not_on_windows
def test_failing_files_of_one_phone_leave_the_long_transfer_of_another_and_the_QR_code_alone(pc):
    host = pc.running()
    failing = pair(host, "Failing phone")
    sending = pair(host)
    before = host.state.pairing
    locked = pc.photos / "Failing phone"
    locked.mkdir()
    with permissions(locked, 0o500):
        content = bytes([7]) * 1000
        with sending.sending(content) as video:
            for start in range(0, 1000, 200):
                video.sendall(content[start : start + 200])
                assert failing.send("IMG_2.HEIC") == 500
                pc.some_checks()
            assert read_reply(video) == 204
    assert sending.check(content) == "stored"
    assert pc.bonjour.started == 1
    assert host.state.pairing == before


@not_on_windows
def test_a_folder_that_cannot_even_be_looked_at_counts_as_missing(pc):
    host = pc.running()
    phone = pair(host)
    with permissions(pc.photos, 0o000):
        until(host, FolderMissing)
        assert phone.send("IMG_1.HEIC") == 503
    phone.port = until(host, Running).pairing.port
    assert phone.send("IMG_1.HEIC") == 204


@pytest.mark.parametrize("folder", ["photos", "other"])
def test_connected_phones_keep_sending_after_a_restart(pc, folder):
    first = pc.running()
    phone = pair(first)
    assert phone.send("IMG_1.HEIC", b"first") == 204
    first.stop()

    again = pc.running(pc.temp / folder)
    phone.port = again.state.pairing.port
    assert phone.send("IMG_2.HEIC") == 204
    assert (pc.temp / folder / "iPhone/2026/12/IMG_2.HEIC").exists()
    again.stop()

    phone.port = pc.running(pc.photos).state.pairing.port
    assert phone.check(b"first") == "stored"


def test_originals_stay_behind_only_when_changing_to_a_folder_that_is_not_a_storage_folder(pc):
    host = pc.new_host()
    host.start()
    other = pc.temp / "other"
    assert not host.leaves_photos_behind(str(other))

    host.choose_folder(str(pc.photos))
    assert host.leaves_photos_behind(str(other))
    assert not host.leaves_photos_behind(str(pc.photos))
    (other / ".optimg").mkdir(parents=True)
    assert not host.leaves_photos_behind(str(other))


def test_originals_stay_behind_even_if_the_known_folder_is_missing(pc):
    host = pc.new_host()
    host.start()
    host.choose_folder(str(pc.photos))
    shutil.rmtree(pc.photos)
    assert not host.leaves_photos_behind(str(pc.photos))
    assert host.leaves_photos_behind(str(pc.temp / "new"))


def test_an_unusable_folder_is_an_error_and_the_known_one_is_remembered(pc):
    file = pc.temp / "file"
    file.touch()
    host = pc.new_host()
    host.start()
    with pytest.raises(OSError):
        host.choose_folder(str(file))
    assert not (pc.config / "folder.txt").exists()

    host.choose_folder(str(pc.photos))
    with pytest.raises(OSError):
        host.choose_folder(str(file))
    assert host.folder == str(pc.photos)
    host.stop()
    assert pc.running().state.folder == str(pc.photos)


def test_a_folder_without_records_differs_from_a_missing_one_and_gets_no_new_records(pc):
    pc.running().stop()
    records = (pc.photos / ".optimg").rename(pc.temp / "records")
    host = pc.new_host()
    host.start()
    host.open()
    assert until(host, RecordsMissing).folder == str(pc.photos)
    time.sleep(0.1)
    assert not (pc.photos / ".optimg").exists()
    records.rename(pc.photos / ".optimg")
    until(host, Running)


def test_failing_to_remember_the_folder_is_not_blamed_on_the_storage_folder(pc):
    host = pc.new_host()
    host.start()
    (pc.config / "folder.txt.tmp").mkdir()
    with pytest.raises(SettingsNotWritten):
        host.choose_folder(str(pc.photos))
    assert host.folder is None


def test_is_not_shown_as_running_after_an_unexpected_error_while_checking(pc, monkeypatch):
    host = pc.running()

    def fail(folder):
        raise ValueError("unexpected")

    with monkeypatch.context() as patched:
        patched.setattr(PhotoStore, "exists_at", staticmethod(fail))
        assert until(host, Broken).cause == "ValueError: unexpected"
    time.sleep(0.1)
    assert isinstance(host.state, Broken)


def test_a_folder_that_cannot_be_opened_differs_from_a_missing_one_and_is_used_once_repaired(pc):
    pc.running().stop()
    index = pc.photos / ".optimg/index.db"
    good = index.read_bytes()
    index.write_text("Not an SQLite file. " * 100, encoding="utf-8")

    host = pc.new_host()
    host.start()
    host.open()
    state = until(host, FolderUnusable)
    assert state.folder == str(pc.photos)
    assert state.cause

    index.write_bytes(good)
    until(host, Running)


def test_does_not_choose_addresses_the_phone_cannot_reach(pc):
    pc.addresses = [
        Address("127.0.0.1", "lo0"),
        Address("169.254.10.1", "en5"),
        Address("100.64.0.1", "utun4"),
        Address("100.127.255.254", "utun5"),
        Address("100.63.0.1", "en1"),
        Address("100.128.0.1", "en2"),
        WIFI,
    ]
    state = pc.running().state
    assert [address.ip for address in state.addresses] == ["100.63.0.1", "100.128.0.1", "192.168.0.5"]
    assert state.pairing.host == "100.63.0.1"
    assert pc.bonjour.active[0].ips == ["100.63.0.1", "100.128.0.1", "192.168.0.5"]


def test_keeps_the_chosen_one_of_several_addresses(pc):
    pc.addresses = [WIFI, CABLE]
    first = pc.running()
    assert first.state.pairing.host == WIFI.ip
    first.stop()

    host = pc.new_host()
    host.start()
    assert host.choose_address(CABLE.ip)
    host.open()
    assert until(host, Running).pairing.host == CABLE.ip
    pc.some_checks()
    assert host.state.pairing.host == CABLE.ip


def test_uses_the_chosen_address_again_when_it_is_back(pc):
    virtual = Address("172.20.0.1", "vEthernet")
    pc.addresses = [virtual, WIFI]
    host = pc.new_host()
    host.start()
    host.choose_folder(str(pc.photos))
    assert host.choose_address(WIFI.ip)
    host.open()
    assert until(host, Running).pairing.host == WIFI.ip
    pc.addresses = [virtual]
    until(host, Running, lambda state: state.pairing.host == virtual.ip)
    pc.addresses = [virtual, Address(WIFI.ip, "Wi-Fi 2")]
    until(host, Running, lambda state: state.pairing.host == WIFI.ip)


def test_without_a_choice_keeps_the_current_address_when_the_first_one_is_back(pc):
    pc.addresses = [WIFI, CABLE]
    host = pc.running()
    pc.addresses = [CABLE]
    until(host, Running, lambda state: state.pairing.host == CABLE.ip)
    pc.addresses = [WIFI, CABLE]
    pc.some_checks()
    assert host.state.pairing.host == CABLE.ip


def test_a_missing_address_cannot_be_chosen_and_the_usable_ones_are_known(pc):
    pc.addresses = [WIFI, CABLE, Address("127.0.0.1", "lo0")]
    host = pc.new_host()
    host.start()
    for ip in ("192.168.0.99", "127.0.0.1", "address"):
        assert not host.choose_address(ip)
    assert host.addresses == [WIFI, CABLE]


def test_waits_without_a_QR_code_until_there_is_an_address(pc):
    pc.addresses = []
    host = pc.running()
    assert host.state.pairing is None
    assert pc.bonjour.active == []
    assert host.state.advertised is None

    pc.addresses = [CABLE]
    assert until(host, Running, lambda state: state.pairing).pairing.host == CABLE.ip
    pair(host)


def test_changes_to_a_remaining_address_when_the_current_one_is_gone(pc):
    pc.addresses = [WIFI, CABLE]
    host = pc.running()
    pc.addresses = [CABLE]
    until(host, Running, lambda state: state.pairing.host == CABLE.ip)


def test_tries_again_when_the_addresses_cannot_be_found_at_the_start(pc):
    def fail():
        raise OSError("failed")

    pc.before_lookup = fail
    host = pc.running()
    assert host.state.pairing is None
    pc.before_lookup = lambda: None
    until(host, Running, lambda state: state.pairing)


@not_on_windows
def test_reopens_even_if_the_addresses_cannot_be_found_meanwhile(pc):
    host = pc.running()
    phone = pair(host)
    pc.copy_folder()
    pc.swap_folder()

    def fail():
        raise OSError("failed")

    pc.before_lookup = fail
    assert phone.send("IMG_1.HEIC") == 500
    pc.some_checks()
    pc.before_lookup = lambda: None
    phone.port = until(host, Running, lambda state: state.pairing).pairing.port
    assert phone.send("IMG_1.HEIC") == 204


def test_failing_to_load_the_address_lookup_is_not_taken_for_a_missing_network(pc):
    def fail():
        raise ImportError("ifaddr")

    pc.before_lookup = fail
    host = pc.new_host()
    host.start()
    host.choose_folder(str(pc.photos))
    with pytest.raises(ImportError):
        host.choose_address(WIFI.ip)
    host.open()
    assert until(host, Broken).cause == "ImportError: ifaddr"


def test_checks_do_not_change_the_QR_code_while_the_address_stays(pc):
    host = pc.running()
    before = host.state.pairing
    pc.some_checks()
    assert host.state.pairing == before
    pair(host)


def test_a_connected_phone_is_shown_and_the_new_QR_code_works_for_the_next_one(pc):
    host = pc.running()
    first = host.state.pairing
    pair(host)
    assert host.state.paired == ("iPhone",)
    assert host.state.pairing.code != first.code
    pair(host, "iPad")
    assert host.state.paired == ("iPhone", "iPad")


def test_a_new_QR_code_makes_the_old_code_invalid(pc):
    host = pc.running()
    old = host.state.pairing
    host.renew_pairing()
    assert ask_pairing(old.port, old.code)[0] == 403
    pair(host)


def test_makes_a_new_QR_code_at_once_even_during_a_slow_check(pc):
    host = pc.running()
    hanging, slow = threading.Event(), threading.Event()

    def hang():
        hanging.set()
        slow.wait(5)

    pc.before_lookup = hang
    try:
        assert hanging.wait(5)
        old = host.state.pairing
        host.renew_pairing()
        assert host.state.pairing.code != old.code
        pair(host)
    finally:
        slow.set()


def test_makes_no_new_QR_code_while_stopping(pc):
    host = pc.running()
    pc.bonjour.on_stop = host.renew_pairing
    host.stop()
    host.renew_pairing()
    assert host.state is None


def test_keeps_the_PC_awake_from_the_first_request_until_an_hour_without_any(pc, clock):
    host = pc.running()
    phone = pair(host)
    assert pc.awake.calls == []

    for n in range(4):
        assert phone.send(f"IMG_{n}.HEIC") == 204
        clock.now += HOUR / 2
        pc.some_checks()
    clock.now += HOUR / 2 - 1
    pc.some_checks()
    assert pc.awake.calls == [True]
    clock.now += 2
    eventually(lambda: pc.awake.calls == [True, False])

    assert phone.send("IMG_9.HEIC") == 204
    assert pc.awake.calls == [True, False, True]


def test_stays_awake_until_a_long_transfer_ends_even_if_other_requests_end(pc, clock):
    host = pc.running()
    phone = pair(host)
    with phone.sending(b"12") as video:
        video.sendall(b"1")
        eventually(lambda: pc.awake.calls)
        assert phone.send("IMG_2.HEIC") == 204
        clock.now += HOUR * 2
        pc.some_checks()
        assert pc.awake.calls == [True]
        video.sendall(b"2")
        assert read_reply(video) == 204
    clock.now += HOUR - 1
    pc.some_checks()
    assert pc.awake.calls == [True]
    clock.now += 2
    eventually(lambda: pc.awake.calls == [True, False])


@not_on_windows
def test_stays_awake_while_the_storage_folder_is_away_and_comes_back(pc, clock):
    host = pc.running()
    phone = pair(host)
    assert phone.send("IMG_1.HEIC") == 204
    pc.photos.rename(pc.temp / "away")
    until(host, FolderMissing)
    (pc.temp / "away").rename(pc.photos)
    until(host, Running)
    assert pc.awake.calls == [True]
    clock.now += HOUR + 1
    eventually(lambda: pc.awake.calls == [True, False])


def test_lets_the_PC_sleep_after_an_hour_even_while_the_folder_is_missing(pc, clock):
    host = pc.running()
    phone = pair(host)
    assert phone.send("IMG_1.HEIC") == 204
    host.folder = str(pc.temp / "missing folder")
    until(host, FolderMissing)
    clock.now += HOUR + 1
    eventually(lambda: pc.awake.calls == [True, False])


def test_stopping_lets_the_PC_sleep_at_once_and_a_transfer_ending_then_does_not_wake_it(pc):
    host = pc.running()
    phone = pair(host)
    with phone.sending(b"12") as video:
        video.sendall(b"1")
        eventually(lambda: pc.awake.calls)
        stopping = threading.Thread(target=host.stop)
        stopping.start()
        eventually(lambda: pc.awake.calls == [True, False])
        assert stopping.is_alive()
        video.sendall(b"2")
        assert read_reply(video) == 204
        stopping.join()
    assert pc.awake.calls == [True, False]


def test_a_request_arriving_while_stopping_does_not_keep_the_PC_awake(pc):
    host = pc.running()
    phone = pair(host)
    replies = []
    pc.bonjour.on_stop = lambda: replies.append(phone.send("IMG_1.HEIC"))
    host.stop()
    assert replies == [204]
    assert pc.awake.calls == []


def test_connecting_and_requests_with_a_wrong_token_do_not_keep_the_PC_awake(pc):
    phone = pair(pc.running())
    phone.token = "wrong"
    assert phone.send("IMG_1.HEIC") == 401
    assert pc.awake.calls == []


def test_receives_photos_even_if_the_PC_cannot_be_kept_awake_and_tries_again(pc):
    phone = pair(pc.running())
    pc.awake.fails = True
    assert phone.send("IMG_1.HEIC", b"photo") == 204
    assert phone.check(b"photo") == "stored"
    assert pc.awake.calls == [True, True]


def test_announces_the_port_really_opened_and_the_PC_id(pc):
    with socket.create_server(("0.0.0.0", 0)) as busy:
        taken = busy.getsockname()[1]
        host = pc.running(port=taken)
    pairing = host.state.pairing
    assert pairing.port != taken
    [service] = pc.bonjour.active
    assert (service.port, service.pc_id, service.ips) == (pairing.port, pairing.pc_id, [WIFI.ip])
    assert not service.name.endswith(".local")


def is_listening(port):
    try:
        socket.create_connection(("127.0.0.1", port), timeout=2).close()
        return True
    except OSError:
        return False


def test_stops_announcing_when_the_server_stops(pc):
    host = pc.running()
    port = host.state.pairing.port
    assert is_listening(port)
    host.stop()
    assert pc.bonjour.active == []
    assert not is_listening(port)


def test_the_server_stops_even_if_the_announcement_cannot_be_ended(pc):
    host = pc.running()
    port = host.state.pairing.port

    def fail():
        raise OSError("no network")

    pc.bonjour.on_stop = fail
    host.stop()
    assert not is_listening(port)


def test_receives_photos_without_the_announcement_and_retries_until_it_works(pc):
    pc.bonjour.fails = True
    host = pc.running()
    assert not host.state.advertised
    assert pair(host).send("IMG_1.HEIC") == 204

    pc.bonjour.fails = False
    until(host, Running, lambda state: state.advertised)
    pc.some_checks()
    assert len(pc.bonjour.active) == 1


def test_the_first_announcement_after_a_start_without_a_network_is_not_called_failed_too_early(pc):
    pc.addresses = []
    seen = []
    host = pc.new_host()

    def advertise(*args):
        seen.append(host.state)
        raise OSError("no network")

    host._advertise = advertise
    host.start()
    host.choose_folder(str(pc.photos))
    host.open()
    until(host, Running)
    pc.addresses = [WIFI]
    until(host, Running, lambda state: state.advertised is False)
    assert seen[0].pairing
    assert seen[0].advertised is None


def test_announces_the_new_addresses_when_they_change(pc):
    host = pc.running()
    before = host.state.pairing
    pc.addresses = [WIFI, CABLE]
    eventually(lambda: [service.ips for service in pc.bonjour.active] == [[WIFI.ip, CABLE.ip]])
    assert host.state.pairing == before


def test_does_not_say_the_PC_cannot_be_found_while_announcing_again(pc):
    host = pc.running()
    seen = []
    pc.bonjour.on_stop = lambda: seen.append(host.state.advertised)
    pc.addresses = [CABLE]
    eventually(lambda: seen)
    assert seen == [True]


def test_leaves_the_server_and_the_store_alone_when_it_is_already_running(pc, monkeypatch):
    pc.running().stop()
    started = pc.bonjour.started
    receiving = pc.photos / ".optimg/tmp/receiving"
    key = pc.config / "server-key-other"
    for file in (receiving, key):
        file.touch()
    (pc.config / "server.json").unlink()

    def locked(path):
        raise host_module.system.AlreadyLocked

    monkeypatch.setattr(host_module.system, "lock", locked)
    with pytest.raises(AlreadyRunning):
        pc.new_host().start()
    assert receiving.exists() and key.exists()
    assert not (pc.config / "server.json").exists()
    assert pc.bonjour.started == started


def test_a_damaged_settings_file_is_named_and_left_as_it_is(pc):
    pc.running().stop()
    for name, damaged in (("folder.txt", b"\xff"), ("server.json", b"{")):
        file = pc.config / name
        file.write_bytes(damaged)
        with pytest.raises(SettingsDamaged) as error:
            pc.new_host().start()
        assert error.value.path == file
        assert file.read_bytes() == damaged


def test_failing_to_write_the_settings_folder_is_not_taken_for_damage(pc, monkeypatch):
    pc.running().stop()

    def full(config_dir):
        raise OSError(28, "No space left on device")

    monkeypatch.setattr(ServerIdentity, "load", full)
    with pytest.raises(OSError):
        pc.new_host().start()


def test_releases_the_lock_when_it_cannot_start(pc, monkeypatch):
    locks = []
    lock = host_module.system.lock
    monkeypatch.setattr(host_module.system, "lock", lambda path: locks.append(lock(path)) or locks[-1])
    pc.config.mkdir()
    (pc.config / "server.json").write_text("{")
    with pytest.raises(SettingsDamaged):
        pc.new_host().start()
    assert [file.closed for file in locks] == [True]


def test_counts_the_files_received_since_the_start(pc):
    host = pc.running()
    phone = pair(host)
    assert (host.state.saved_count, host.state.last_file) == (0, None)
    phone.send("IMG_1.HEIC")
    phone.send("IMG_2.HEIC")
    assert (host.state.saved_count, host.state.last_file) == (2, "IMG_2.HEIC")
    host.stop()
    assert pc.running().state.saved_count == 0


@not_on_windows
def test_shows_the_reason_until_the_next_file_is_saved(pc):
    host = pc.running()
    phone = pair(host)
    with permissions(pc.photos, 0o500):
        assert phone.send("IMG_1.HEIC") == 500
        assert "PermissionError" in host.state.failure
    pc.some_checks()
    phone.port = until(host, Running).pairing.port
    assert phone.send("IMG_1.HEIC") == 204
    assert host.state.failure is None


@pytest.mark.parametrize(
    ("error", "status", "failure"),
    [
        (OSError("cannot read"), 500, "OSError: cannot read"),
        (DiskFull(), 507, "DiskFull"),
        (StoreMissing(), 503, "StoreMissing"),
    ],
)
def test_a_failed_connection_has_used_up_the_code_and_gets_a_new_QR_code(pc, monkeypatch, error, status, failure):
    host = pc.running(check_interval=HOUR)
    spent = host.state.pairing

    def fail(store, phone_id, name):
        raise error

    with monkeypatch.context() as patched:
        patched.setattr(PhotoStore, "add_phone", fail)
        assert ask_pairing(spent.port, spent.code)[0] == status
    assert host.state.pairing.code != spent.code
    assert (host.state.failure, host.state.renewed_by_failure) == (failure, 1)
    pair(host)
    assert host.state.failure is None
