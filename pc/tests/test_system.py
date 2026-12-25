import ctypes
import socket
import subprocess
import sys
import threading
from pathlib import Path
from types import SimpleNamespace

import pytest
from test_server import eventually

from optimg import system

PC = Path(__file__).resolve().parents[1]


@pytest.mark.parametrize(
    ("platform", "env", "expected"),
    [
        ("win32", {"APPDATA": "/roaming"}, "/roaming/today.superb/optimg"),
        ("darwin", {}, "/home/me/Library/Application Support/optimg"),
        ("linux", {"XDG_CONFIG_HOME": "/xdg"}, "/xdg/optimg"),
        ("linux", {}, "/home/me/.config/optimg"),
        ("linux", {"XDG_CONFIG_HOME": ""}, "/home/me/.config/optimg"),
    ],
)
def test_every_OS_has_its_settings_folder(monkeypatch, platform, env, expected):
    monkeypatch.setattr(sys, "platform", platform)
    monkeypatch.setattr(Path, "home", lambda: Path("/home/me"))
    monkeypatch.delenv("XDG_CONFIG_HOME", raising=False)
    for name, value in env.items():
        monkeypatch.setenv(name, value)
    assert system.config_dir() == Path(expected)


def hold_lock(file):
    code = (
        "import sys; from optimg import system; lock = system.lock(sys.argv[1]);"
        "print('locked', flush=True); sys.stdin.read()"
    )
    process = subprocess.Popen(
        [sys.executable, "-c", code, str(file)], cwd=PC, stdin=subprocess.PIPE, stdout=subprocess.PIPE
    )
    assert process.stdout.readline().strip() == b"locked"
    return process


def test_a_lock_held_by_another_program_is_free_only_after_that_program_dies(tmp_path):
    file = tmp_path / "lock"
    with hold_lock(file) as other:
        try:
            with pytest.raises(system.AlreadyLocked):
                system.lock(file)
        finally:
            other.kill()

    def is_free():
        try:
            system.lock(file).close()
            return True
        except system.AlreadyLocked:
            return False

    eventually(is_free)


def test_failing_to_create_the_lock_file_differs_from_already_running(tmp_path):
    with pytest.raises(OSError):
        system.lock(tmp_path / "missing folder" / "lock")


def test_finds_the_IPv4_addresses_of_this_PC_with_the_names_of_their_networks(monkeypatch):
    assert "127.0.0.1" in [address.ip for address in system.addresses()]

    import ifaddr

    def adapter(name, *ips):
        return ifaddr.Adapter("{846EE342}", "Intel(R) Wi-Fi 6", [ifaddr.IP(ip, 24, name) for ip in ips])

    adapters = [adapter("Wi-Fi", ("fe80::1", 0, 1), "192.168.0.5"), adapter("Ethernet", "10.0.0.7")]
    monkeypatch.setattr(ifaddr, "get_adapters", lambda: adapters)
    assert system.addresses() == [("192.168.0.5", "Wi-Fi"), ("10.0.0.7", "Ethernet")]


@pytest.fixture
def windows(monkeypatch):
    windows = SimpleNamespace(calls=[], result=0x80000000)

    def set_thread_execution_state(state):
        windows.calls.append((threading.current_thread(), state.value))
        return windows.result

    kernel32 = SimpleNamespace(SetThreadExecutionState=set_thread_execution_state)
    monkeypatch.setattr(sys, "platform", "win32")
    monkeypatch.setattr(ctypes, "WinDLL", lambda name: kernel32, raising=False)
    return windows


def test_keeps_Windows_awake_from_one_thread_that_never_ends(windows):
    for on in (True, False):
        caller = threading.Thread(target=system.keep_awake, args=(on,))
        caller.start()
        caller.join()
    (first, on), (second, off) = windows.calls
    assert (on, off) == (0x80000001, 0x80000000)
    assert first is second and first.is_alive()


def test_reports_when_Windows_cannot_be_kept_awake(windows):
    windows.result = 0
    with pytest.raises(OSError):
        system.keep_awake(True)


@pytest.mark.skipif(sys.platform != "win32", reason="only Windows has this")
def test_keeps_real_Windows_awake_and_lets_it_sleep():
    system.keep_awake(True)
    system.keep_awake(False)


class FakeZeroconf:
    fails = False

    def __init__(self, **options):
        self.options = options
        self.services = []
        self.closed = False
        FakeZeroconf.last = self

    def register_service(self, info, **options):
        if self.fails:
            raise OSError("no network")
        self.services.append((info, options))

    def close(self):
        self.closed = True


@pytest.fixture
def zeroconf(monkeypatch):
    import zeroconf

    monkeypatch.setattr(zeroconf, "Zeroconf", FakeZeroconf)
    monkeypatch.setattr(system, "_send_nothing", lambda ip: None)
    return FakeZeroconf


def test_announces_the_name_port_PC_id_and_addresses_over_Bonjour(zeroconf):
    stop = system.advertise("Café PC", 41800, "pc_ID-1", ["192.168.0.5", "10.0.0.7"])
    sent = zeroconf.last
    [(info, options)] = sent.services
    assert info.type == "_optimg._tcp.local."
    assert info.name == "Café PC._optimg._tcp.local."
    assert info.port == 41800
    assert info.properties == {b"pcId": b"pc_ID-1"}
    assert info.parsed_addresses() == ["192.168.0.5", "10.0.0.7"]
    assert options == {"allow_name_change": True}
    assert sent.options == {"interfaces": ["192.168.0.5", "10.0.0.7"]}

    assert not sent.closed
    stop()
    assert sent.closed


def test_does_not_announce_the_name_the_OS_uses_for_this_PC(zeroconf):
    system.advertise("Café PC", 41800, "pc_ID-1", ["192.168.0.5"])
    [(info, _)] = zeroconf.last.services
    assert info.server == "optimg-pc_ID-1.local."


@pytest.mark.parametrize("name", ["가" * 22, "a" * 64, "a" + "가" * 21, "😀" * 16])
def test_shortens_a_long_PC_name_without_cutting_a_letter(zeroconf, name):
    from zeroconf import service_type_name

    system.advertise(name, 41800, "pc", ["192.168.0.5"])
    [(info, _)] = zeroconf.last.services
    sent = info.name.removesuffix("._optimg._tcp.local.")
    assert name.startswith(sent) and len(sent.encode()) > 50
    service_type_name(f"{sent}-99._optimg._tcp.local.")


def test_closes_what_it_opened_when_announcing_fails(zeroconf, monkeypatch):
    monkeypatch.setattr(zeroconf, "fails", True)
    with pytest.raises(OSError):
        system.advertise("Café PC", 41800, "pc", ["192.168.0.5"])
    assert zeroconf.last.closed


def test_announcing_fails_when_everything_sent_is_refused(zeroconf, monkeypatch):
    refused = {"10.0.0.7"}

    def send_nothing(ip):
        if ip in refused:
            raise OSError(65, "No route to host")

    monkeypatch.setattr(system, "_send_nothing", send_nothing)
    ips = ["10.0.0.7", "192.168.0.5"]
    system.advertise("Café PC", 41800, "pc", ips)()
    refused.update(ips)
    zeroconf.last = None
    with pytest.raises(OSError, match="No route"):
        system.advertise("Café PC", 41800, "pc", ips)
    assert zeroconf.last is None


def test_the_probe_goes_out_to_the_given_network(monkeypatch):
    sent = []

    class Unsent(socket.socket):
        def sendto(self, data, address):
            network = self.getsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_IF, 4)
            sent.append((socket.inet_ntoa(network), data, address))

    monkeypatch.setattr(socket, "socket", Unsent)
    system._send_nothing("127.0.0.1")
    assert sent == [("127.0.0.1", bytes(12), ("224.0.0.251", 5353))]
    with pytest.raises(OSError):
        system._send_nothing("192.0.2.1")


@pytest.mark.parametrize("host", ["Den-PC", "Den-PC.local", "Den-PC.lan", "Den-PC.corp.example.com"])
def test_the_PC_name_ends_at_the_first_dot(monkeypatch, host):
    monkeypatch.setattr(socket, "gethostname", lambda: host)
    assert system.pc_name() == "Den-PC"


@pytest.mark.parametrize(
    ("folder", "inside"),
    [
        ("C:/Users/me/OneDrive/Photos", True),
        ("C:/Users/me/OneDrive - Company/optimg", True),
        ("/Users/me/Library/CloudStorage/OneDrive-Personal/optimg", True),
        ("c:/users/me/onedrive", True),
        ("D:/photos", False),
        ("D:/Photos/My OneDrive copy", False),
    ],
)
def test_knows_whether_a_storage_folder_is_in_OneDrive(folder, inside):
    assert system.in_onedrive(folder) is inside
