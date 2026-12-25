import hmac
import io
import json
import os
import re
import secrets
import socket
import ssl
import threading
import time
from collections import Counter
from collections.abc import Callable
from contextlib import contextmanager
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from socketserver import TCPServer
from typing import Protocol

from optimg.identity import PairedPhone, ServerIdentity, hash_of
from optimg.protocol import MAX_JSON_BYTES, BadFormat, FileInfo, PairingInfo, hashes_in, pairing_in
from optimg.store import DiskFull, HashMismatch, PhotoStore, StoreMissing

_IDLE_LIMIT = 120
_STOP_LIMIT = 5
_TICK = 0.2
_MAX_PER_ADDRESS = 32
_MAX_CONNECTIONS = 128
_PIECE = 64 << 10
_MAX_HEAD = 64 << 10

_REQUEST_LINE = re.compile(rb"[A-Z]+ /[!-~]* HTTP/1\.[01]\r\n")
_LENGTH = re.compile("[0-9]{1,18}")

_Reply = tuple[int, dict | None]


class Events(Protocol):
    def request_started(self) -> None: ...

    def request_finished(self) -> None: ...

    def paired(self, name: str) -> None: ...

    def saved(self, phone_name: str, name: str) -> None: ...

    def failed(self, message: str, while_pairing: bool) -> None: ...


class _PhoneGone(Exception):
    pass


class _Refused(Exception):
    def __init__(self, status: int):
        self.status = status


class PhotoServer:
    def __init__(
        self, store: PhotoStore, identity: ServerIdentity, pc_name: str, events: Events, silence_limit: float = 60
    ):
        self._store = store
        self._identity = identity
        self._pc_name = pc_name
        self._events = events
        self._silence_limit = silence_limit
        self._server: _Server | None = None
        self._code_hash: bytes | None = None
        self._code_lock = threading.Lock()

    def start(self, port: int = 41800) -> int:
        for phone in self._identity.phones:
            self._store.add_phone(phone.id, phone.name)
        context = self._identity.ssl_context()
        try:
            server = _Server(port, self._answer, context, self._silence_limit)
        except OSError:
            server = _Server(0, self._answer, context, self._silence_limit)
        threading.Thread(target=server.serve_forever, args=(_TICK,), daemon=True).start()
        self._server = server
        return server.server_address[1]

    def new_pairing(self, host: str) -> PairingInfo:
        code = secrets.token_urlsafe(16)
        pairing = PairingInfo(
            self._identity.pc_id, host, self._server.server_address[1], self._identity.cert_sha256, code
        )
        with self._code_lock:
            self._code_hash = hash_of(code)
        return pairing

    def stop(self) -> None:
        server = self._server
        if server is None:
            return
        self._server = None
        with self._code_lock:
            self._code_hash = None
        server.stop()

    def _answer(self, request: "_Request", body: "_Body") -> _Reply:
        phone = self._phone_of(request)
        path = request.path.split("?")[0]
        if phone:
            self._tell(self._events.request_started)
            body.wait_for_each_piece(request.server.cut)
        elif path == "/pair" and body.length <= MAX_JSON_BYTES:
            body.wait_for_each_piece(request.server.closing)
        try:
            reply = self._try_route(request, path, phone, body)
            for _ in body:
                pass
            return reply
        finally:
            if phone:
                self._tell(self._events.request_finished)

    def _try_route(self, request: "_Request", path: str, phone: PairedPhone | None, body: "_Body") -> _Reply:
        try:
            return self._route(request, path, phone, body)
        except _PhoneGone:
            raise
        except _Refused as e:
            return e.status, None
        except BadFormat:
            return 400, None
        except HashMismatch:
            return 422, None
        except DiskFull:
            return 507, None
        except StoreMissing:
            return 503, None
        except Exception as e:
            self._report(e, while_pairing=path == "/pair")
            return 500, None

    def _route(self, request: "_Request", path: str, phone: PairedPhone | None, body: "_Body") -> _Reply:
        match path.split("/")[1:]:
            case ["pair" | "check" | "verify" | "copies"]:
                method = "POST"
            case ["files", _]:
                method = "PUT"
            case _:
                raise _Refused(404)
        if request.command != method:
            raise _Refused(405)
        if path == "/pair":
            return self._pair(*pairing_in(_read_json(body)))

        if phone is None:
            raise _Refused(401)
        if method == "PUT":
            return self._receive(phone, path.removeprefix("/files/"), request, body)
        hashes = hashes_in(_read_json(body))
        if path == "/check":
            return 200, self._store.check(phone.id, hashes)
        if path == "/verify":
            return 200, self._verify(phone, hashes, request.server.closing)
        self._store.register_copies(phone.id, hashes)
        return 204, None

    def _pair(self, code: str, phone_id: str, phone_name: str) -> _Reply:
        code_hash = hash_of(code)
        with self._code_lock:
            if self._code_hash is None or not hmac.compare_digest(self._code_hash, code_hash):
                raise _Refused(403)
            self._code_hash = None
        try:
            self._store.add_phone(phone_id, phone_name)
            token = self._identity.add_phone(phone_id, phone_name)
        except (DiskFull, StoreMissing) as e:
            self._report(e, while_pairing=True)
            raise
        self._tell(self._events.paired, phone_name)
        return 200, {
            "pcId": self._identity.pc_id,
            "pcName": self._pc_name,
            "certSha256": self._identity.cert_sha256,
            "token": token,
        }

    def _phone_of(self, request: "_Request") -> PairedPhone | None:
        scheme, _, token = request.headers.get("authorization", "").partition(" ")
        return self._identity.phone_of(token) if scheme == "Bearer" else None

    def _receive(self, phone: PairedPhone, sha256: str, request: "_Request", body: "_Body") -> _Reply:
        info = FileInfo.from_header(request.headers.get("x-optimg-info", ""))
        if info.sha256 != sha256:
            raise _Refused(400)
        if body.length != info.size:
            raise _Refused(422)
        self._store.save(phone.id, info, body)
        self._tell(self._events.saved, phone.name, info.name)
        return 204, None

    def _verify(self, phone: PairedPhone, hashes: list[str], closing: threading.Event) -> dict[str, bool]:
        verified = dict.fromkeys(hashes, False)
        unexpected = None
        for sha256 in verified:
            if closing.is_set():
                break
            try:
                verified[sha256] = self._store.verify(phone.id, sha256)
            except StoreMissing:
                raise
            except (OSError, DiskFull):
                pass
            except Exception as e:
                unexpected = e
        if unexpected:
            self._report(unexpected, while_pairing=False)
        return verified

    def _report(self, error: Exception, while_pairing: bool) -> None:
        self._tell(self._events.failed, f"{type(error).__name__}: {error}".removesuffix(": "), while_pairing)

    def _tell(self, event: Callable[..., None], *args) -> None:
        try:
            event(*args)
        except Exception:
            pass


class _Server(ThreadingHTTPServer):
    daemon_threads = False
    block_on_close = False
    allow_reuse_address = os.name != "nt"
    request_queue_size = 128

    def __init__(
        self,
        port: int,
        answer: Callable[["_Request", "_Body"], _Reply],
        context: ssl.SSLContext,
        silence_limit: float,
    ):
        self.answer = answer
        self.silence_limit = silence_limit
        self.closing = threading.Event()
        self.cut = threading.Event()
        self._context = context
        self._context.sslsocket_class = _Connection
        self.connections: Counter[str] = Counter()
        self._running = 0
        self._changed = threading.Condition()
        super().__init__(("0.0.0.0", port), _Request)

    def server_bind(self) -> None:
        if os.name == "nt":
            self.socket.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
        self.socket.settimeout(_TICK)
        TCPServer.server_bind(self)

    def get_request(self) -> tuple[socket.socket, tuple[str, int]]:
        try:
            return super().get_request()
        except (TimeoutError, ConnectionError):
            raise
        except OSError:
            self.closing.wait(_TICK)
            raise

    def verify_request(self, request: socket.socket, client_address: tuple[str, int]) -> bool:
        with self._changed:
            if self.connections.total() >= _MAX_CONNECTIONS or self.connections[client_address[0]] >= _MAX_PER_ADDRESS:
                return False
            self.connections[client_address[0]] += 1
            return True

    def process_request(self, request: socket.socket, client_address: tuple[str, int]) -> None:
        try:
            super().process_request(request, client_address)
        except BaseException:
            self._forget(client_address)
            raise

    def process_request_thread(self, request: socket.socket, client_address: tuple[str, int]) -> None:
        try:
            super().process_request_thread(request, client_address)
        finally:
            self._forget(client_address)

    def _forget(self, client_address: tuple[str, int]) -> None:
        with self._changed:
            self.connections[client_address[0]] -= 1
            if not self.connections[client_address[0]]:
                del self.connections[client_address[0]]

    def finish_request(self, request: socket.socket, client_address) -> None:
        with self._context.wrap_socket(request, server_side=True, do_handshake_on_connect=False) as connection:
            connection.wait_at_most(self.silence_limit, self.closing)
            connection.do_handshake()
            super().finish_request(connection, client_address)

    def handle_error(self, request, client_address) -> None:
        pass

    @contextmanager
    def running(self):
        with self._changed:
            if self.closing.is_set():
                raise _PhoneGone
            self._running += 1
        try:
            yield
        finally:
            with self._changed:
                self._running -= 1
                self._changed.notify_all()

    def stop(self) -> None:
        with self._changed:
            self.closing.set()
        self.shutdown()
        self.server_close()
        self._finish_running()
        self.cut.set()
        self._finish_running()

    def _finish_running(self) -> None:
        with self._changed:
            self._changed.wait_for(lambda: not self._running, _STOP_LIMIT)


class _Connection(ssl.SSLSocket):
    def wait_at_most(self, seconds: float, until: threading.Event) -> None:
        self._deadline = time.monotonic() + seconds
        self._until = until

    def do_handshake(self, block: bool = False) -> None:
        self._patiently(super().do_handshake, block)

    def recv_into(self, *args) -> int:
        received = self._patiently(super().recv_into, *args)
        if not received:
            raise _PhoneGone
        return received

    def send(self, *args) -> int:
        return self._patiently(super().send, *args)

    def _patiently(self, step: Callable, *args):
        self.settimeout(_TICK)
        while not self._until.is_set() and time.monotonic() < self._deadline:
            try:
                return step(*args)
            except TimeoutError:
                pass
            except OSError:
                break
        raise _PhoneGone


class _Request(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def handle(self) -> None:
        super().handle()
        self.connection.shutdown(socket.SHUT_WR)
        self.connection.wait_at_most(self.server.silence_limit, self.server.closing)
        rest = bytearray(_PIECE)
        while True:
            self.connection.recv_into(rest)

    def handle_one_request(self) -> None:
        server = self.server
        self.connection.wait_at_most(_IDLE_LIMIT, server.closing)
        self.rfile.peek(1)
        self.connection.wait_at_most(server.silence_limit, server.closing)
        self.raw_requestline = self.rfile.readline(_MAX_HEAD)
        if not _REQUEST_LINE.fullmatch(self.raw_requestline):
            self.send_error(400)
            return
        if not self._parse_head():
            return
        length = self._body_length()
        if length is None:
            self.send_error(400)
            return
        with server.running():
            self._reply(*server.answer(self, _Body(self, length)))

    def _parse_head(self) -> bool:
        left = _MAX_HEAD - len(self.raw_requestline)
        fields = bytearray()
        line = b""
        while line not in (b"\r\n", b"\n"):
            line = self.rfile.readline(left)
            if not line:
                self.send_error(400)
                return False
            left -= len(line)
            fields += line
        connection, self.rfile = self.rfile, io.BytesIO(fields)
        try:
            return self.parse_request()
        finally:
            self.rfile = connection

    def send_error(self, code: int, message=None, explain=None) -> None:
        self.close_connection = True
        self._reply(code, None)

    def _body_length(self) -> int | None:
        if self.headers.defects or "transfer-encoding" in self.headers:
            return None
        lengths = self.headers.get_all("content-length", [])
        if not lengths and self.command not in ("POST", "PUT"):
            self.close_connection = True
            return 0
        if len(lengths) != 1 or not _LENGTH.fullmatch(lengths[0]):
            return None
        return int(lengths[0])

    def _reply(self, status: int, json_body: dict | None) -> None:
        lines = [f"HTTP/1.1 {status} {HTTPStatus(status).phrase}"]
        body = b""
        if json_body is not None:
            body = json.dumps(json_body).encode()
            lines.append("content-type: application/json")
        if status != 204:
            lines.append(f"content-length: {len(body)}")
        if self.close_connection:
            lines.append("connection: close")
        self.connection.wait_at_most(self.server.silence_limit, self.server.cut)
        self.connection.sendall("\r\n".join([*lines, "", ""]).encode() + body)


class _Body:
    def __init__(self, request: _Request, length: int):
        self.length = length
        self._left = length
        self._request = request
        self._until: threading.Event | None = None
        request.connection.wait_at_most(request.server.silence_limit, request.server.closing)

    def wait_for_each_piece(self, until: threading.Event) -> None:
        self._until = until

    def __iter__(self) -> "_Body":
        return self

    def __next__(self) -> bytes:
        if not self._left:
            raise StopIteration
        if self._until:
            self._request.connection.wait_at_most(self._request.server.silence_limit, self._until)
        piece = self._request.rfile.read1(min(self._left, _PIECE))
        self._left -= len(piece)
        return piece


def _read_json(body: _Body) -> bytes:
    read = bytearray()
    for piece in body:
        read += piece
        if len(read) > MAX_JSON_BYTES:
            raise _Refused(413)
    return bytes(read)
