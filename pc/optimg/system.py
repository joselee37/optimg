import ctypes
import os
import re
import socket
import sys
from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import NamedTuple


class AlreadyLocked(Exception):
    pass


class Address(NamedTuple):
    ip: str
    network: str


def config_dir() -> Path:
    if sys.platform == "win32":
        return Path(os.environ["APPDATA"]) / "today.superb" / "optimg"
    if sys.platform == "darwin":
        return Path.home() / "Library/Application Support/optimg"
    return Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config") / "optimg"


def lock(path: Path):
    file = open(path, "ab")
    try:
        if sys.platform == "win32":
            import msvcrt

            file.seek(0)
            msvcrt.locking(file.fileno(), msvcrt.LK_NBLCK, 1)
        else:
            import fcntl

            fcntl.lockf(file, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except (BlockingIOError, PermissionError):
        file.close()
        raise AlreadyLocked from None
    except BaseException:
        file.close()
        raise
    return file


_awake_thread = ThreadPoolExecutor(1)


def keep_awake(on: bool) -> None:
    if sys.platform == "win32":
        _awake_thread.submit(_set_awake, on).result()


def _set_awake(on: bool) -> None:
    continuous, system_required = 0x80000000, 0x00000001
    state = continuous | system_required if on else continuous
    if not ctypes.WinDLL("kernel32").SetThreadExecutionState(ctypes.c_uint32(state)):
        raise OSError("SetThreadExecutionState")


def addresses() -> list[Address]:
    import ifaddr

    return [Address(ip.ip, ip.nice_name) for adapter in ifaddr.get_adapters() for ip in adapter.ips if ip.is_IPv4]


def pc_name() -> str:
    return socket.gethostname().split(".")[0]


def advertise(name: str, port: int, pc_id: str, ips: list[str]) -> Callable[[], None]:
    from zeroconf import ServiceInfo, Zeroconf

    errors = []
    for ip in ips:
        try:
            _send_nothing(ip)
        except OSError as e:
            errors.append(e)
    if len(errors) == len(ips):
        raise errors[0]

    name = name.encode()[:59].decode(errors="ignore")
    kind = "_optimg._tcp.local."
    info = ServiceInfo(
        kind,
        f"{name}.{kind}",
        parsed_addresses=ips,
        port=port,
        properties={"pcId": pc_id},
        server=f"optimg-{pc_id}.local.",
    )
    zeroconf = Zeroconf(interfaces=ips)
    try:
        zeroconf.register_service(info, allow_name_change=True)
    except BaseException:
        zeroconf.close()
        raise
    return zeroconf.close


def _send_nothing(ip: str) -> None:
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sender:
        sender.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_IF, socket.inet_aton(ip))
        sender.sendto(bytes(12), ("224.0.0.251", 5353))


def in_onedrive(folder: str) -> bool:
    return any(part.casefold().startswith("onedrive") for part in re.split(r"[\\/]", folder))
