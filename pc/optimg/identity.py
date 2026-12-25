import base64
import hashlib
import hmac
import json
import os
import secrets
import ssl
import tempfile
import threading
from contextlib import suppress
from dataclasses import dataclass
from datetime import UTC, datetime, timedelta
from pathlib import Path

from optimg.protocol import BadFormat


_KEY_FILE = "server-key-"


@dataclass(frozen=True)
class PairedPhone:
    id: str
    name: str
    token_hash: bytes


class ServerIdentity:
    def __init__(self, file: Path, pc_id: str, certificate: str, private_key: str, phones: list[PairedPhone]):
        self.pc_id = pc_id
        self.cert_sha256 = hashlib.sha256(ssl.PEM_cert_to_DER_cert(certificate)).hexdigest()
        self.phones = phones
        self._file = file
        self._certificate = certificate
        self._private_key = private_key
        self._context = _context(file.parent, certificate, private_key)
        self._lock = threading.Lock()

    @classmethod
    def load(cls, config_dir: Path) -> "ServerIdentity":
        for left in config_dir.glob(_KEY_FILE + "*"):
            with suppress(OSError):
                left.unlink()
        file = config_dir / "server.json"
        try:
            data = file.read_bytes()
        except FileNotFoundError:
            config_dir.mkdir(parents=True, exist_ok=True)
            identity = cls(file, secrets.token_urlsafe(16), *_new_certificate(), [])
            identity._write([])
            return identity
        try:
            return cls(file, *_parse(data))
        except (ValueError, RecursionError, ssl.SSLError):
            pass
        raise BadFormat(f"damaged file: {file}")

    def add_phone(self, phone_id: str, name: str) -> str:
        token = secrets.token_urlsafe(32)
        with self._lock:
            others = [phone for phone in self.phones if phone.id != phone_id]
            phones = [*others, PairedPhone(phone_id, name, hash_of(token))]
            self._write(phones)
            self.phones = phones
        return token

    def phone_of(self, token: str) -> PairedPhone | None:
        token_hash = hash_of(token)
        return next((phone for phone in self.phones if hmac.compare_digest(phone.token_hash, token_hash)), None)

    def ssl_context(self) -> ssl.SSLContext:
        return self._context

    def _write(self, phones: list[PairedPhone]) -> None:
        text = json.dumps(
            {
                "pcId": self.pc_id,
                "certificate": self._certificate,
                "privateKey": self._private_key,
                "phones": [
                    {"id": phone.id, "name": phone.name, "tokenSha256": base64.b64encode(phone.token_hash).decode()}
                    for phone in phones
                ],
            }
        )
        tmp = self._file.with_name(self._file.name + ".tmp")
        with open(tmp, "w", encoding="utf-8", opener=lambda path, flags: os.open(path, flags, 0o600)) as out:
            os.chmod(tmp, 0o600)
            out.write(text)
            out.flush()
            os.fsync(out.fileno())
        os.replace(tmp, self._file)


def _parse(data: bytes) -> tuple[str, str, str, list[PairedPhone]]:
    match json.loads(data.decode("utf-8")):
        case {
            "pcId": str(pc_id),
            "certificate": str(certificate),
            "privateKey": str(private_key),
            "phones": [*phones],
        }:
            return pc_id, certificate, private_key, [_parse_phone(phone) for phone in phones]
    raise ValueError


def _parse_phone(phone: object) -> PairedPhone:
    match phone:
        case {"id": str(phone_id), "name": str(name), "tokenSha256": str(token_hash)}:
            return PairedPhone(phone_id, name, base64.b64decode(token_hash, validate=True))
    raise ValueError


def hash_of(secret: str) -> bytes:
    return hashlib.sha256(secret.encode()).digest()


def _context(folder: Path, certificate: str, private_key: str) -> ssl.SSLContext:
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    descriptor, path = tempfile.mkstemp(dir=folder, prefix=_KEY_FILE)
    try:
        with open(descriptor, "w", encoding="utf-8") as out:
            out.write(f"{certificate}\n{private_key}\n")
        context.load_cert_chain(path, password="")
    finally:
        os.unlink(path)
    return context


def _new_certificate() -> tuple[str, str]:
    from ecdsa import NIST256p, SigningKey, der, util

    def tagged(tag: int, body: bytes) -> bytes:
        return bytes([tag]) + der.encode_length(len(body)) + body

    def date(value: datetime) -> bytes:
        text = value.strftime("%Y%m%d%H%M%SZ").encode()
        return tagged(0x17, text[2:]) if value.year < 2050 else tagged(0x18, text)

    key = SigningKey.generate(curve=NIST256p)
    ecdsa_with_sha256 = der.encode_sequence(der.encode_oid(1, 2, 840, 10045, 4, 3, 2))
    common_name = der.encode_sequence(der.encode_oid(2, 5, 4, 3), tagged(0x0C, b"optimg"))
    name = der.encode_sequence(tagged(0x31, common_name))
    start = datetime.now(UTC) - timedelta(days=1)
    twenty_years = timedelta(days=20 * 365 + 5)
    body = der.encode_sequence(
        der.encode_integer(1),
        ecdsa_with_sha256,
        name,
        der.encode_sequence(date(start), date(start + twenty_years)),
        name,
        key.get_verifying_key().to_der(),
    )
    signature = key.sign_deterministic(body, hashfunc=hashlib.sha256, sigencode=util.sigencode_der)
    certificate = der.encode_sequence(body, ecdsa_with_sha256, der.encode_bitstring(signature, 0))
    ec_public_key = der.encode_sequence(der.encode_oid(1, 2, 840, 10045, 2, 1), NIST256p.encoded_oid)
    private_key = der.encode_sequence(der.encode_integer(0), ec_public_key, der.encode_octet_string(key.to_der()))
    return ssl.DER_cert_to_PEM_cert(certificate), der.topem(private_key, "PRIVATE KEY").decode()
