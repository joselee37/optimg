import ipaddress
import os
import threading
import time
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path

from optimg import system
from optimg.identity import ServerIdentity
from optimg.protocol import BadFormat, PairingInfo
from optimg.server import PhotoServer
from optimg.store import PhotoStore, StoreMissing
from optimg.system import Address


class AlreadyRunning(Exception):
    pass


class SettingsDamaged(Exception):
    def __init__(self, path: Path):
        self.path = path


class SettingsNotWritten(Exception):
    pass


@dataclass(frozen=True)
class FolderMissing:
    folder: str


@dataclass(frozen=True)
class RecordsMissing:
    folder: str


@dataclass(frozen=True)
class FolderUnusable:
    folder: str
    cause: str


@dataclass(frozen=True)
class Broken:
    cause: str


@dataclass(frozen=True)
class Running:
    folder: str
    pairing: PairingInfo | None
    addresses: list[Address]
    advertised: bool | None
    saved_count: int
    last_file: str | None
    failure: str | None
    renewed_by_failure: int
    paired: tuple[str, ...]


State = FolderMissing | RecordsMissing | FolderUnusable | Broken | Running


class Host:
    def __init__(
        self,
        config_dir: Path,
        *,
        list_addresses: Callable[[], list[Address]] = system.addresses,
        advertise: Callable[[str, int, str, list[str]], Callable[[], None]] = system.advertise,
        keep_awake: Callable[[bool], None] = system.keep_awake,
        check_interval: float = 5,
        port: int = 41800,
    ):
        self.folder: str | None = None
        self.addresses: list[Address] = []
        self._config_dir = config_dir
        self._list_addresses = list_addresses
        self._advertise = advertise
        self._keep_awake = keep_awake
        self._check_interval = check_interval
        self._wanted_port = port

        self._lock_file = None
        self._thread: threading.Thread | None = None
        self._stopping = threading.Event()
        self._lock = threading.RLock()
        self._problem: FolderMissing | RecordsMissing | FolderUnusable | Broken | None = None
        self._running = False
        self._store: PhotoStore | None = None
        self._server: PhotoServer | None = None
        self._stop_advertising: Callable[[], None] | None = None
        self._advertised: bool | None = None
        self._wanted_ip: str | None = None
        self._address: Address | None = None
        self._pairing: PairingInfo | None = None
        self._paired: tuple[str, ...] = ()
        self._saved_count = 0
        self._last_file: str | None = None
        self._failure: str | None = None
        self._renewed_by_failure = 0
        self._request_failed = False
        self._requests = 0
        self._last_request = 0.0
        self._awake = False

    def start(self) -> None:
        self._config_dir.mkdir(parents=True, exist_ok=True)
        try:
            self._lock_file = system.lock(self._config_dir / "lock")
        except system.AlreadyLocked:
            raise AlreadyRunning from None
        try:
            self._identity = self._load_identity()
            self.folder = self._load_folder()
        except BaseException:
            self._lock_file.close()
            raise

    def leaves_photos_behind(self, folder: str) -> bool:
        return self.folder is not None and folder != self.folder and not PhotoStore.exists_at(Path(folder))

    def choose_folder(self, folder: str) -> None:
        name = folder.encode()
        PhotoStore.create(Path(folder)).close()
        tmp = self._folder_file.with_name("folder.txt.tmp")
        try:
            with open(tmp, "wb") as out:
                out.write(name)
                out.flush()
                os.fsync(out.fileno())
            os.replace(tmp, self._folder_file)
        except OSError as e:
            raise SettingsNotWritten(str(e)) from e
        self.folder = folder

    def choose_address(self, ip: str) -> bool:
        self._wanted_ip = ip
        self._find_addresses()
        return self._address is not None and self._address.ip == ip

    def open(self) -> None:
        self._thread = threading.Thread(target=self._run, daemon=True)
        self._thread.start()

    def stop(self) -> None:
        self._stopping.set()
        with self._lock:
            self._set_awake(False)
        if self._thread:
            self._thread.join()
        self._close()
        if self._lock_file:
            self._lock_file.close()

    @property
    def state(self) -> State | None:
        with self._lock:
            if self._stopping.is_set():
                return None
            if self._problem or not self._running:
                return self._problem
            return Running(
                folder=self.folder,
                pairing=self._pairing,
                addresses=self.addresses,
                advertised=self._advertised,
                saved_count=self._saved_count,
                last_file=self._last_file,
                failure=self._failure,
                renewed_by_failure=self._renewed_by_failure,
                paired=self._paired,
            )

    def renew_pairing(self) -> None:
        with self._lock:
            if self._server:
                self._pairing = self._server.new_pairing(self._address.ip) if self._address else None

    def request_started(self) -> None:
        with self._lock:
            self._requests += 1
            if not self._stopping.is_set():
                self._set_awake(True)

    def request_finished(self) -> None:
        with self._lock:
            self._requests -= 1
            self._last_request = time.monotonic()

    def paired(self, name: str) -> None:
        with self._lock:
            self._paired += (name,)
            self._failure = None
            self.renew_pairing()

    def saved(self, phone_name: str, name: str) -> None:
        with self._lock:
            self._saved_count += 1
            self._last_file = name
            self._failure = None

    def failed(self, message: str, while_pairing: bool) -> None:
        with self._lock:
            self._failure = message
            self._request_failed = True
            if while_pairing:
                self._renewed_by_failure += 1
                self.renew_pairing()

    @property
    def _folder_file(self) -> Path:
        return self._config_dir / "folder.txt"

    def _load_identity(self) -> ServerIdentity:
        try:
            return ServerIdentity.load(self._config_dir)
        except BadFormat:
            raise SettingsDamaged(self._config_dir / "server.json") from None

    def _load_folder(self) -> str | None:
        try:
            return self._folder_file.read_bytes().decode()
        except FileNotFoundError:
            return None
        except UnicodeDecodeError:
            raise SettingsDamaged(self._folder_file) from None

    def _run(self) -> None:
        try:
            self._open_folder()
            while not self._stopping.wait(self._check_interval):
                self._sleep_when_idle()
                self._check()
        except Exception as e:
            with self._lock:
                self._problem = Broken(f"{type(e).__name__}: {e}")

    def _open_folder(self, after_failure: bool = False) -> None:
        self._find_addresses()
        problem = None
        try:
            self._store = PhotoStore.open(Path(self.folder))
            server = PhotoServer(self._store, self._identity, system.pc_name(), self)
            self._port = server.start(self._wanted_port)
            with self._lock:
                self._server = server
                self.renew_pairing()
            self._advertise_again()
        except StoreMissing:
            problem = self._missing()
        except Exception as e:
            problem = FolderUnusable(self.folder, str(e) or type(e).__name__)
        if problem:
            self._close()
        with self._lock:
            self._problem = problem
            self._running = problem is None
            if self._running and after_failure:
                self._renewed_by_failure += 1
            if self._running and self._failure == StoreMissing.__name__:
                self._failure = None

    def _missing(self) -> FolderMissing | RecordsMissing:
        try:
            os.stat(Path(self.folder) / ".optimg")
        except FileNotFoundError:
            if os.path.isdir(self.folder):
                return RecordsMissing(self.folder)
        except OSError:
            pass
        return FolderMissing(self.folder)

    def _close(self) -> None:
        with self._lock:
            server, self._server = self._server, None
            self._running = False
        self._stop_bonjour()
        if server:
            server.stop()
        store, self._store = self._store, None
        if store:
            store.close()

    def _check(self) -> None:
        if not PhotoStore.exists_at(Path(self.folder)):
            problem = self._missing()
            with self._lock:
                self._problem = problem
            return
        with self._lock:
            stale = self._problem is not None
            failed, self._request_failed = self._request_failed, False
        if stale or (failed and not self._store.can_write()):
            self._close()
            self._open_folder(after_failure=not stale)
            return

        before = self.addresses
        self._find_addresses()
        if self.addresses != before or self._stop_advertising is None:
            self._advertise_again()

    def _find_addresses(self) -> None:
        try:
            found = [address for address in self._list_addresses() if _reachable_from_phone(address.ip)]
        except ImportError:
            raise
        except Exception:
            return
        wanted = next((address for address in found if address.ip == self._wanted_ip), None)
        with self._lock:
            before = self._address
            self.addresses = found
            if wanted:
                self._address = wanted
            elif self._address not in found:
                self._address = found[0] if found else None
            if self._address != before:
                self.renew_pairing()

    def _advertise_again(self) -> None:
        self._stop_bonjour()
        ips = [address.ip for address in self.addresses]
        if not ips:
            self._advertised = None
            return
        try:
            self._stop_advertising = self._advertise(system.pc_name(), self._port, self._identity.pc_id, ips)
        except Exception:
            pass
        self._advertised = self._stop_advertising is not None

    def _stop_bonjour(self) -> None:
        stop, self._stop_advertising = self._stop_advertising, None
        if stop:
            try:
                stop()
            except Exception:
                pass

    def _sleep_when_idle(self) -> None:
        an_hour = 3600
        with self._lock:
            if not self._requests and time.monotonic() - self._last_request >= an_hour:
                self._set_awake(False)

    def _set_awake(self, on: bool) -> None:
        if on == self._awake:
            return
        try:
            self._keep_awake(on)
            self._awake = on
        except OSError:
            pass


def _reachable_from_phone(ip: str) -> bool:
    address = ipaddress.IPv4Address(ip)
    return not (address.is_loopback or address.is_link_local or address in _TAILSCALE)


_TAILSCALE = ipaddress.IPv4Network("100.64.0.0/10")
