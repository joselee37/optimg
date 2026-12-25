import base64
import json
import re
from dataclasses import dataclass
from datetime import datetime
from urllib.parse import urlencode

MAX_HASHES = 500
MAX_JSON_BYTES = 1 << 20

_SHA256 = re.compile("[0-9a-f]{64}")


class BadFormat(Exception):
    pass


def is_sha256(text: str) -> bool:
    return _SHA256.fullmatch(text) is not None


@dataclass(frozen=True)
class FileInfo:
    sha256: str
    name: str
    size: int
    taken_at: datetime

    @classmethod
    def from_header(cls, value: str) -> "FileInfo":
        try:
            data = base64.b64decode(value + "=" * (-len(value) % 4), altchars=b"-_", validate=True)
        except ValueError:
            raise BadFormat from None
        info = _object(data)
        sha256, name, size, taken_at = (info.get(key) for key in ("sha256", "name", "size", "takenAt"))
        if not (
            isinstance(sha256, str)
            and is_sha256(sha256)
            and isinstance(name, str)
            and type(size) is int
            and size >= 0
            and isinstance(taken_at, str)
        ):
            raise BadFormat
        year_zero = taken_at.startswith("0000-")
        try:
            taken = datetime.fromisoformat("2000" + taken_at[4:] if year_zero else taken_at)
        except ValueError:
            raise BadFormat from None
        if taken.tzinfo is not None:
            raise BadFormat
        return cls(sha256, name, size, datetime(1, 1, 1) if year_zero else taken)


@dataclass(frozen=True)
class PairingInfo:
    pc_id: str
    host: str
    port: int
    cert_sha256: str
    code: str

    def to_qr(self) -> str:
        return "optimg://pair?" + urlencode(
            {
                "pcId": self.pc_id,
                "host": self.host,
                "port": self.port,
                "certSha256": self.cert_sha256,
                "code": self.code,
            }
        )


def pairing_in(body: bytes) -> tuple[str, str, str]:
    request = _object(body)
    code, phone_id, phone_name = (request.get(key) for key in ("code", "phoneId", "phoneName"))
    if not (isinstance(code, str) and isinstance(phone_id, str) and phone_id and isinstance(phone_name, str)):
        raise BadFormat
    try:
        (code + phone_id).encode()
    except UnicodeEncodeError:
        raise BadFormat from None
    return code, phone_id, phone_name


def hashes_in(body: bytes) -> list[str]:
    hashes = _object(body).get("hashes")
    if not (
        isinstance(hashes, list)
        and len(hashes) <= MAX_HASHES
        and all(isinstance(item, str) and is_sha256(item) for item in hashes)
    ):
        raise BadFormat
    return hashes


def _object(data: bytes) -> dict:
    try:
        value = json.loads(data.decode("utf-8"), parse_constant=_refuse)
    except (ValueError, RecursionError):
        raise BadFormat from None
    if not isinstance(value, dict):
        raise BadFormat
    return value


def _refuse(constant: str):
    raise BadFormat
