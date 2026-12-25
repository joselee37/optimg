import base64
import errno
import hashlib
import http.client
import json
import os
import re
import socket
import socketserver
import ssl
import subprocess
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from datetime import datetime
from pathlib import Path

import pytest

from optimg import server as server_module
from optimg.identity import ServerIdentity
from optimg.protocol import FileInfo
from optimg.server import PhotoServer
from optimg.store import DiskFull, HashMismatch, PhotoStore, StoreMissing

only_on_windows = pytest.mark.skipif(
    sys.platform != "win32", reason="only SO_REUSEADDR on Windows lets programs share a port"
)

PHOTO = b"photo"
LARGE = bytes(20 << 20)


def hash_of(content):
    return hashlib.sha256(content).hexdigest()


def info_of(content, name="IMG_1.HEIC", **changes):
    return {
        "sha256": hash_of(content),
        "name": name,
        "size": len(content),
        "takenAt": "2026-12-23T10:00:00.000",
        **changes,
    }


def header(info):
    return base64.urlsafe_b64encode(json.dumps(info).encode()).decode()


def eventually(condition, seconds=5):
    end = time.monotonic() + seconds
    while not condition():
        assert time.monotonic() < end, "what was awaited did not happen"
        time.sleep(0.01)


class Store:
    def __init__(self, real):
        self.real = real
        self.on_add_phone = self.on_save = self.on_verify = None

    def add_phone(self, phone_id, name):
        if self.on_add_phone:
            self.on_add_phone()
        self.real.add_phone(phone_id, name)

    def check(self, phone_id, hashes):
        return self.real.check(phone_id, hashes)

    def save(self, phone_id, info, chunks):
        (self.on_save or (lambda body: self.real.save(phone_id, info, body)))(chunks)

    def verify(self, phone_id, sha256):
        return self.on_verify(sha256) if self.on_verify else self.real.verify(phone_id, sha256)

    def register_copies(self, phone_id, hashes):
        self.real.register_copies(phone_id, hashes)


class Events:
    def __init__(self):
        self.all = []

    def request_started(self):
        self.all.append(("request_started",))

    def request_finished(self):
        self.all.append(("request_finished",))

    def paired(self, name):
        self.all.append(("paired", name))

    def saved(self, phone_name, name):
        self.all.append(("saved", phone_name, name))

    def failed(self, message, while_pairing):
        self.all.append(("failed", message, while_pairing))

    def of(self, kind):
        return [event[1:] for event in self.all if event[0] == kind]


class Pc:
    def __init__(self, temp):
        temp = temp / "Café 写真"
        self.config = temp / "config"
        self.identity = ServerIdentity.load(self.config)
        self.events = Events()
        self.servers = []
        self.listeners = []
        self.open_store(temp / "photos")

    def open_store(self, root):
        self.root = root
        self.store = Store(PhotoStore.create(root))

    def start(self, port=0, silence_limit=60):
        self.server = PhotoServer(self.store, self.identity, "Café PC", self.events, silence_limit)
        self.servers.append(self.server)
        self.port = self.server.start(port)
        self.listeners.append(self.server._server)

    def close(self):
        for server in self.servers:
            server.stop()
        self.store.real.close()

    @contextmanager
    def connect(self):
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        context.check_hostname = False
        context.verify_mode = ssl.CERT_NONE
        with socket.create_connection(("127.0.0.1", self.port), timeout=10) as plain:
            with context.wrap_socket(plain) as tls:
                assert hash_of(tls.getpeercert(binary_form=True)) == self.identity.cert_sha256
                yield tls

    @contextmanager
    def sending(self, content, token):
        with self.connect() as tls:
            tls.sendall(head("GET", "/", "content-length: 0"))
            assert read_reply(tls) == 404
            tls.sendall(put_head(content, token))
            yield tls

    @contextmanager
    def http(self):
        with self.connect() as tls:
            connection = http.client.HTTPConnection("127.0.0.1", self.port)
            connection.sock = tls
            connection.auto_open = False
            yield connection

    def request(self, method, path, body=None, token=None, headers=()):
        with self.http() as connection:
            return ask(connection, method, path, body, token, headers)

    def post(self, path, value, token=None):
        body = value if isinstance(value, bytes) else json.dumps(value).encode()
        return self.request("POST", path, body, token)

    def put(self, content, token=None, info=None, path=None, info_header=None):
        info = info or info_of(content)
        headers = {"x-optimg-info": info_header or header(info)}
        return self.request("PUT", path or f"/files/{info['sha256']}", content, token, headers)[0]

    def connections(self):
        return self.server._server.connections.total()

    def code(self):
        return self.server.new_pairing("192.168.0.5").code

    def ask_pairing(self, code, phone_id="p1", phone_name="iPhone"):
        return self.post("/pair", {"code": code, "phoneId": phone_id, "phoneName": phone_name})

    def pair(self, phone_id="p1", phone_name="iPhone"):
        status, text = self.ask_pairing(self.code(), phone_id, phone_name)
        assert status == 200
        return json.loads(text)["token"]

    def check(self, hashes, token):
        status, text = self.post("/check", {"hashes": hashes}, token)
        return status, json.loads(text) if status == 200 else None

    def verify(self, hashes, token):
        status, text = self.post("/verify", {"hashes": hashes}, token)
        return status, json.loads(text) if status == 200 else None

    def saved(self):
        paths = (path.relative_to(self.root).as_posix() for path in self.root.rglob("*") if path.is_file())
        return [path for path in paths if not path.startswith(".optimg/")]

    def receiving(self):
        return os.listdir(self.root / ".optimg/tmp")


def ask(connection, method, path, body=None, token=None, headers=()):
    headers = dict(headers)
    if token is not None:
        headers["authorization"] = f"Bearer {token}"
    connection.request(method, path, body, headers)
    reply = connection.getresponse()
    text = reply.read().decode()
    if reply.status >= 400:
        assert text == ""
    assert "server" not in reply.headers
    return reply.status, text


def head(method, path, *headers, token=None):
    lines = [f"{method} {path} HTTP/1.1", "host: pc", *headers]
    if token is not None:
        lines.append(f"authorization: Bearer {token}")
    return ("\r\n".join(lines) + "\r\n\r\n").encode()


def put_head(content, token):
    return head(
        "PUT",
        f"/files/{hash_of(content)}",
        f"x-optimg-info: {header(info_of(content))}",
        f"content-length: {len(content)}",
        token=token,
    )


def read_reply(tls):
    reply = http.client.HTTPResponse(tls)
    reply.begin()
    reply.read()
    return reply.status


def read_to_end(tls):
    received = b""
    try:
        while piece := tls.recv(4096):
            received += piece
    except ConnectionError:
        pass
    return received


def is_refused(port):
    with socket.create_connection(("127.0.0.1", port), timeout=2) as plain:
        return read_to_end(plain) == b""


def request_threads():
    return [thread for thread in threading.enumerate() if "process_request_thread" in thread.name]


@pytest.fixture
def stopped_pc(tmp_path, capfd, monkeypatch):
    monkeypatch.setattr(server_module, "_TICK", 0.02)
    pc = Pc(tmp_path)
    yield pc
    pc.close()
    eventually(lambda: not request_threads())
    assert [listener.connections for listener in pc.listeners] == [{}] * len(pc.listeners)
    assert capfd.readouterr() == ("", "")


@pytest.fixture
def pc(stopped_pc):
    stopped_pc.start()
    return stopped_pc


@pytest.fixture
def run():
    with ThreadPoolExecutor(16) as pool:
        yield pool.submit


def test_connecting_returns_the_PC_information_and_a_token(pc):
    pairing = pc.server.new_pairing("192.168.0.5")
    assert (pairing.host, pairing.port) == ("192.168.0.5", pc.port)
    assert (pairing.pc_id, pairing.cert_sha256) == (pc.identity.pc_id, pc.identity.cert_sha256)
    assert len(base64.urlsafe_b64decode(pairing.code + "==")) == 16

    status, text = pc.ask_pairing(pairing.code)
    assert status == 200
    reply = json.loads(text)
    assert len(base64.urlsafe_b64decode(reply.pop("token") + "=")) == 32
    assert reply == {"pcId": pc.identity.pc_id, "pcName": "Café PC", "certSha256": pc.identity.cert_sha256}
    assert pc.events.all == [("paired", "iPhone")]


def test_a_code_works_only_once(pc):
    code = pc.code()
    assert pc.ask_pairing(code)[0] == 200
    assert pc.ask_pairing(code, "p2")[0] == 403


def test_only_one_of_several_simultaneous_requests_with_the_same_code_connects(pc, run, monkeypatch):
    original = server_module.hmac.compare_digest

    def slow_compare(a, b):
        same = original(a, b)
        time.sleep(0.05)
        return same

    code = pc.code()
    monkeypatch.setattr(server_module.hmac, "compare_digest", slow_compare)
    replies = [run(pc.ask_pairing, code, f"p{n}") for n in range(4)]
    assert sorted(reply.result()[0] for reply in replies) == [200, 403, 403, 403]


def test_refuses_the_same_code_arriving_again_while_connecting(pc, run):
    adding, finish = threading.Event(), threading.Event()

    def wait():
        adding.set()
        finish.wait(5)

    code = pc.code()
    pc.store.on_add_phone = wait
    first = run(pc.ask_pairing, code)
    assert adding.wait(5)
    pc.store.on_add_phone = None
    assert pc.ask_pairing(code, "p2")[0] == 403
    finish.set()
    assert first.result()[0] == 200


def test_many_wrong_codes_leave_the_code_on_the_screen_valid(pc):
    code = pc.code()
    for _ in range(20):
        assert pc.ask_pairing("wrong")[0] == 403
    assert pc.ask_pairing(code)[0] == 200


def test_stopping_the_server_makes_an_unused_code_invalid(pc):
    code = pc.code()
    pc.server.stop()
    pc.port = pc.server.start(0)
    assert pc.ask_pairing(code)[0] == 403


def test_nobody_can_connect_before_a_code_is_made(pc):
    assert pc.ask_pairing("")[0] == 403


def test_a_new_code_makes_the_old_one_invalid(pc):
    old, code = pc.code(), pc.code()
    assert pc.ask_pairing(old)[0] == 403
    assert pc.ask_pairing(code)[0] == 200


def test_a_malformed_connection_request_is_400_and_does_not_use_up_the_code(pc):
    code = pc.code()
    good = {"code": code, "phoneId": "p1", "phoneName": "iPhone"}
    for bad in (
        {"code": code},
        {**good, "phoneId": ""},
        {**good, "phoneId": 1},
        {**good, "phoneName": None},
        {**good, "code": 1},
        {**good, "phoneId": "\ud800"},
        {**good, "code": "\ud800"},
        [],
    ):
        assert pc.post("/pair", bad)[0] == 400, bad
    assert pc.ask_pairing(code, phone_name="\ud800")[0] == 200


def test_connecting_again_makes_the_old_token_invalid(pc):
    old, token = pc.pair(), pc.pair()
    assert pc.check([], old)[0] == 401
    assert pc.check([], token)[0] == 200


def test_a_missing_or_wrong_token_is_401_everywhere_and_nothing_is_saved(pc):
    pc.pair()
    hashes = {"hashes": [hash_of(PHOTO)]}
    for token in (None, "", "wrong", "\xff"):
        assert pc.post("/check", hashes, token)[0] == 401
        assert pc.put(PHOTO, token) == 401
        assert pc.post("/verify", hashes, token)[0] == 401
        assert pc.post("/copies", hashes, token)[0] == 401
    assert pc.saved() == []
    assert pc.receiving() == []


def test_a_photo_of_another_phone_is_missing(pc):
    first, second = pc.pair(), pc.pair("p2", "iPad")
    assert pc.put(PHOTO, first) == 204
    sha256 = hash_of(PHOTO)
    assert pc.check([sha256], first) == (200, {sha256: "stored"})
    assert pc.check([sha256], second) == (200, {sha256: "missing"})
    assert pc.verify([sha256], second) == (200, {sha256: False})


def test_the_fingerprint_and_the_tokens_survive_a_new_server(pc):
    token = pc.pair()
    before = (pc.identity.pc_id, pc.identity.cert_sha256)
    pc.server.stop()
    pc.identity = ServerIdentity.load(pc.config)
    pc.start()
    assert (pc.identity.pc_id, pc.identity.cert_sha256) == before
    assert pc.check([], token)[0] == 200


def test_accepts_photos_of_connected_phones_in_a_newly_chosen_storage_folder(pc, tmp_path):
    token = pc.pair()
    pc.server.stop()
    pc.store.real.close()
    pc.open_store(tmp_path / "new")
    pc.start()
    assert pc.put(PHOTO, token) == 204
    assert pc.saved() == ["iPhone/2026/12/IMG_1.HEIC"]


def test_saves_verifies_and_registers_a_smaller_copy(pc):
    token = pc.pair()
    sha256, other = hash_of(PHOTO), "a" * 64
    name = "Café 1.HEIC"
    assert pc.put(PHOTO, token, info_of(PHOTO, name)) == 204
    assert pc.saved() == [f"iPhone/2026/12/{name}"]
    assert (pc.root / pc.saved()[0]).read_bytes() == PHOTO
    assert pc.events.of("saved") == [("iPhone", name)]

    assert pc.verify([sha256, other], token) == (200, {sha256: True, other: False})
    assert pc.post("/copies", {"hashes": [other]}, token) == (204, "")
    assert pc.check([other], token) == (200, {other: "optimizedCopy"})


def test_a_saved_photo_sent_again_is_204_and_stays_a_single_file(pc):
    token = pc.pair()
    assert pc.put(LARGE, token) == 204
    assert pc.put(LARGE, token) == 204
    assert len(pc.saved()) == 1


def test_accepts_an_empty_file(pc):
    token = pc.pair()
    assert pc.put(b"", token) == 204
    assert pc.saved() == ["iPhone/2026/12/IMG_1.HEIC"]


def test_answers_204_only_after_saving(pc, run):
    token = pc.pair()
    received, finish = threading.Event(), threading.Event()

    def save(body):
        list(body)
        received.set()
        assert finish.wait(5)

    pc.store.on_save = save
    with pc.connect() as tls:
        tls.sendall(put_head(PHOTO, token) + PHOTO)
        assert received.wait(5)
        tls.settimeout(0.3)
        with pytest.raises(TimeoutError):
            tls.recv(1)
        assert pc.events.of("saved") == []
        finish.set()
        tls.settimeout(5)
        assert tls.recv(4096).startswith(b"HTTP/1.1 204 ")


def test_a_different_hash_is_422(pc):
    token = pc.pair()
    other = info_of(b"other")
    assert pc.put(PHOTO, token, other) == 422
    assert pc.saved() == []
    assert pc.events.of("saved") == []


def test_a_length_other_than_announced_is_422_without_starting_to_save(pc):
    token = pc.pair()
    pc.store.on_save = lambda body: pytest.fail("must not start to save")
    assert pc.put(PHOTO, token, info_of(PHOTO, size=len(PHOTO) + 1)) == 422
    assert pc.events.of("failed") == []


def test_malformed_requests_are_400(pc):
    token = pc.pair()
    assert pc.put(PHOTO, token, path=f"/files/{'a' * 64}") == 400
    assert pc.put(PHOTO, token, path="/files/x") == 400
    assert pc.put(PHOTO, token, info_header="%%%") == 400
    assert pc.put(PHOTO, token, info_header=header([])) == 400
    assert pc.request("PUT", f"/files/{hash_of(PHOTO)}", b"", token)[0] == 400
    assert pc.saved() == []


def test_the_phone_gets_the_status_even_if_it_fails_before_the_body_is_read(pc):
    token = pc.pair()
    for error, status in ((DiskFull(), 507), (StoreMissing(), 503), (HashMismatch(), 422), (OSError(5, ""), 500)):

        def fail_at_once(body, error=error):
            raise error

        def fail_midway(body, error=error):
            next(body)
            raise error

        for pc.store.on_save in (fail_at_once, fail_midway):
            assert pc.put(LARGE, token) == status
    assert pc.put(LARGE) == 401
    assert pc.put(LARGE, token, info_header="%%%") == 400


def test_a_phone_hanging_up_midway_leaves_no_temporary_file_and_is_not_reported(pc):
    token = pc.pair()
    with pc.sending(LARGE, token) as tls:
        tls.sendall(bytes(1 << 20))
        eventually(pc.receiving)
    eventually(lambda: not pc.receiving())
    eventually(lambda: not request_threads())
    assert pc.events.of("failed") == pc.events.of("saved") == []
    assert pc.saved() == []


def test_reports_the_start_and_always_the_end_of_requests_with_a_valid_token(pc):
    token = pc.pair()
    pc.events.all.clear()
    with pc.sending(LARGE, token) as tls:
        tls.sendall(bytes(1 << 20))
        eventually(pc.receiving)
        assert pc.events.all == [("request_started",)]
    eventually(lambda: pc.events.all == [("request_started",), ("request_finished",)])

    def fail(body):
        raise RuntimeError("failed")

    pc.events.all.clear()
    pc.store.on_save = fail
    assert pc.put(PHOTO, token) == 500
    assert pc.events.all == [
        ("request_started",),
        ("failed", "RuntimeError: failed", False),
        ("request_finished",),
    ]


def test_does_not_report_connecting_or_requests_without_a_valid_token(pc):
    pc.pair()
    assert pc.ask_pairing("wrong code")[0] == 403
    assert pc.check([], None)[0] == 401
    assert pc.check([], "wrong")[0] == 401
    assert pc.put(PHOTO, "wrong") == 401
    assert pc.events.all == [("paired", "iPhone")]


def test_receives_photos_even_if_the_listener_for_events_fails(pc, monkeypatch):
    def fail(*args):
        raise RuntimeError("screen error")

    for name in ("request_started", "request_finished", "paired", "saved", "failed"):
        monkeypatch.setattr(pc.events, name, fail)
    token = pc.pair()
    assert pc.put(PHOTO, token) == 204

    def broken(body):
        raise OSError("write error")

    pc.store.on_save = broken
    assert pc.put(b"other", token) == 500
    assert pc.check([hash_of(PHOTO)], token) == (200, {hash_of(PHOTO): "stored"})


@pytest.fixture
def impatient(stopped_pc):
    stopped_pc.start(silence_limit=0.5)
    return stopped_pc


def test_drops_a_silent_phone_without_a_temporary_file_and_without_reporting_a_failure(impatient):
    token = impatient.pair()
    with impatient.connect() as tls:
        tls.sendall(put_head(PHOTO, token) + b"ph")
        eventually(impatient.receiving)
        assert read_to_end(tls) == b""
    eventually(lambda: not impatient.receiving())
    assert impatient.events.of("failed") == impatient.events.of("saved") == []


def test_drops_a_silent_phone_even_while_discarding_the_body_of_a_refused_request(impatient):
    with impatient.connect() as tls:
        tls.sendall(put_head(PHOTO, "wrong") + b"ph")
        assert read_to_end(tls) == b""


def test_does_not_drop_a_slow_phone_that_keeps_sending(impatient):
    token = impatient.pair()
    with impatient.connect() as tls:
        start = time.monotonic()
        tls.sendall(put_head(PHOTO, token))
        for byte in PHOTO:
            time.sleep(0.15)
            tls.sendall(bytes([byte]))
        assert time.monotonic() - start > 0.5
        assert read_reply(tls) == 204


def test_the_time_spent_saving_does_not_count(impatient):
    token = impatient.pair()
    writing = threading.Event()

    def save(body):
        for _ in body:
            writing.set()
            time.sleep(0.8)

    impatient.store.on_save = save
    with impatient.connect() as tls:
        tls.sendall(put_head(PHOTO, token) + PHOTO[:2])
        assert writing.wait(5)
        time.sleep(0.7)
        tls.sendall(PHOTO[2:])
        assert read_reply(tls) == 204


def test_the_time_spent_verifying_does_not_count(impatient):
    token = impatient.pair()

    def verify(sha256):
        time.sleep(0.8)
        return True

    impatient.store.on_verify = verify
    assert impatient.verify([hash_of(PHOTO)], token) == (200, {hash_of(PHOTO): True})


def test_devices_that_send_nothing_do_not_keep_a_phone_waiting(pc):
    token = pc.pair()
    silent = [socket.create_connection(("127.0.0.1", pc.port)) for _ in range(20)]
    try:
        for connection in silent[:5]:
            connection.sendall(b"\x16\x03\x01")
        with pc.connect(), pc.connect() as in_line, pc.connect() as in_headers, pc.connect() as in_body:
            in_line.sendall(b"POST /che")
            in_headers.sendall(b"POST /check HTTP/1.1\r\nhost: pc\r\ncont")
            in_body.sendall(put_head(PHOTO, token) + b"ph")
            start = time.monotonic()
            assert pc.check([], token)[0] == 200
            assert time.monotonic() - start < 1
    finally:
        for connection in silent:
            connection.close()


def test_drops_devices_that_never_start_or_never_finish_a_request(impatient, monkeypatch):
    monkeypatch.setattr(server_module, "_IDLE_LIMIT", 0.5)
    with socket.create_connection(("127.0.0.1", impatient.port), timeout=5) as plain:
        assert plain.recv(1) == b""
    for start in (b"", b"POST /che", b"POST /check HTTP/1.1\r\nhost: pc\r\ncont"):
        with impatient.connect() as tls:
            tls.sendall(start)
            assert read_to_end(tls) == b""
    eventually(lambda: not request_threads())


def test_a_header_sent_byte_by_byte_cannot_hold_a_connection(impatient):
    with impatient.connect() as tls:
        start = time.monotonic()
        with pytest.raises(OSError):
            while time.monotonic() - start < 5:
                tls.sendall(b"P")
                time.sleep(0.05)
    assert time.monotonic() - start < 3


def test_an_idle_connection_can_be_used_again_for_a_while_and_is_dropped_in_the_end(impatient, monkeypatch):
    monkeypatch.setattr(server_module, "_IDLE_LIMIT", 1.2)
    token = impatient.pair()
    with impatient.http() as connection:
        assert ask(connection, "POST", "/check", b'{"hashes":[]}', token)[0] == 200
        time.sleep(0.8)
        assert ask(connection, "POST", "/check", b'{"hashes":[]}', token)[0] == 200
        assert read_to_end(connection.sock) == b""


def test_keeps_idle_connections_until_the_HttpClient_of_the_phone_closes_them():
    assert server_module._IDLE_LIMIT > 2 * 15


@pytest.mark.parametrize(
    ("path", "length", "token"),
    [("/check", 100, None), ("/check", 100, "wrong"), ("/x", 1 << 50, None), ("/pair", 2 << 20, None)],
)
def test_an_unknown_device_cannot_hold_a_connection_by_sending_a_body_slowly(impatient, path, length, token):
    with impatient.connect() as tls:
        tls.sendall(head("POST", path, f"content-length: {length}", token=token))
        start = time.monotonic()
        with pytest.raises(OSError):
            while time.monotonic() - start < 5:
                tls.sendall(b" ")
                time.sleep(0.05)
    assert time.monotonic() - start < 3


def test_does_not_drop_a_slow_connection_request_that_keeps_sending(impatient):
    body = json.dumps({"code": impatient.code(), "phoneId": "p1", "phoneName": "iPhone"}).encode()
    with impatient.connect() as tls:
        tls.sendall(head("POST", "/pair", f"content-length: {len(body)}"))
        for n in range(0, len(body), 20):
            time.sleep(0.15)
            tls.sendall(body[n : n + 20])
        assert read_reply(tls) == 200


@pytest.fixture
def from_address(monkeypatch):
    original = socketserver.TCPServer.get_request
    address = ["10.0.0.1"]

    def get_request(self):
        connection, (_, port) = original(self)
        return connection, (address[0], port)

    monkeypatch.setattr(socketserver.TCPServer, "get_request", get_request)
    return lambda value: address.__setitem__(0, value)


@contextmanager
def silent(pc, count):
    before = pc.connections()
    held = [socket.create_connection(("127.0.0.1", pc.port)) for _ in range(count)]
    try:
        eventually(lambda: pc.connections() == before + count)
        yield
    finally:
        for connection in held:
            connection.close()


def test_a_device_using_all_its_connections_blocks_neither_open_connections_nor_other_devices(
    pc, from_address, monkeypatch
):
    monkeypatch.setattr(server_module, "_MAX_PER_ADDRESS", 4)
    token = pc.pair()
    eventually(lambda: not pc.connections())
    with pc.http() as opened, silent(pc, 3):
        threads = len(request_threads())
        for _ in range(3):
            assert is_refused(pc.port)
        assert len(request_threads()) == threads
        headers = {"x-optimg-info": header(info_of(PHOTO))}
        assert ask(opened, "PUT", f"/files/{hash_of(PHOTO)}", PHOTO, token, headers)[0] == 204

        from_address("10.0.0.2")
        assert pc.check([hash_of(PHOTO)], token) == (200, {hash_of(PHOTO): "stored"})
    eventually(lambda: not pc.connections())
    from_address("10.0.0.1")
    assert pc.check([], token)[0] == 200


def test_the_number_of_connections_of_all_devices_together_is_limited(pc, from_address, monkeypatch):
    monkeypatch.setattr(server_module, "_MAX_CONNECTIONS", 4)
    token = pc.pair()
    eventually(lambda: not pc.connections())
    with silent(pc, 2):
        from_address("10.0.0.2")
        with silent(pc, 2):
            from_address("10.0.0.3")
            assert is_refused(pc.port)
        eventually(lambda: pc.connections() == 2)
        assert pc.check([], token)[0] == 200


def test_connections_without_TLS_or_without_a_thread_are_no_longer_counted(pc, monkeypatch):
    with socket.create_connection(("127.0.0.1", pc.port), timeout=5) as plain:
        plain.sendall(b"GET / HTTP/1.1\r\n\r\n")
        assert not read_to_end(plain).startswith(b"HTTP")
    eventually(lambda: not pc.connections())

    original = threading.Thread.start

    def start(self):
        if "process_request_thread" in self.name:
            raise RuntimeError("can't start new thread")
        original(self)

    with monkeypatch.context() as patch:
        patch.setattr(threading.Thread, "start", start)
        assert is_refused(pc.port)
        assert pc.connections() == 0
    assert pc.check([], None)[0] == 401


def test_does_not_spin_when_no_more_files_can_be_opened_and_accepts_connections_later(pc, monkeypatch):
    monkeypatch.setattr(server_module, "_TICK", 0.1)
    failed = []

    def get_request(self):
        failed.append(1)
        raise OSError(errno.EMFILE, "Too many open files")

    with monkeypatch.context() as patch:
        patch.setattr(socketserver.TCPServer, "get_request", get_request)
        with socket.create_connection(("127.0.0.1", pc.port)):
            time.sleep(0.5)
    assert 1 <= len(failed) <= 10
    assert pc.check([], None)[0] == 401


def test_many_devices_hanging_up_early_do_not_delay_the_next_connection(pc, monkeypatch):
    monkeypatch.setattr(server_module, "_TICK", 0.1)
    original = socketserver.TCPServer.get_request
    aborted = iter(range(50))

    def get_request(self):
        if next(aborted, None) is not None:
            raise ConnectionAbortedError
        return original(self)

    monkeypatch.setattr(socketserver.TCPServer, "get_request", get_request)
    start = time.monotonic()
    assert pc.check([], None)[0] == 401
    assert time.monotonic() - start < 2


def test_verifies_one_by_one_and_goes_on_after_a_file_that_cannot_be_read(pc):
    token = pc.pair()
    hashes = [letter * 64 for letter in "abcd"]
    asked = []

    def verify(sha256):
        asked.append(sha256)
        if sha256 == hashes[1]:
            raise OSError(5, "read error", "/secret")
        if sha256 == hashes[2]:
            raise DiskFull
        return True

    pc.store.on_verify = verify
    assert pc.verify(hashes, token) == (200, dict(zip(hashes, (True, False, False, True), strict=True)))
    assert asked == hashes
    assert pc.events.of("failed") == []


def test_an_unexpected_error_while_verifying_is_false_and_reported_to_the_PC(pc):
    token = pc.pair()
    hashes = ["a" * 64, "b" * 64]

    def verify(sha256):
        if sha256 == hashes[0]:
            raise RuntimeError("cannot write the record file")
        return True

    pc.store.on_verify = verify
    assert pc.verify(hashes, token) == (200, {hashes[0]: False, hashes[1]: True})
    assert pc.events.of("failed") == [("RuntimeError: cannot write the record file", False)]


def test_damaged_and_deleted_photos_are_false(pc):
    token = pc.pair()
    contents = [b"one", b"two", b"three"]
    for n, content in enumerate(contents):
        assert pc.put(content, token, info_of(content, f"{n}.HEIC")) == 204
    folder = pc.root / "iPhone/2026/12"
    (folder / "0.HEIC").write_bytes(b"eno")
    (folder / "1.HEIC").unlink()
    hashes = [hash_of(content) for content in contents]
    assert pc.verify(hashes, token) == (200, dict(zip(hashes, (False, False, True), strict=True)))
    assert pc.check(hashes, token)[1] == dict(zip(hashes, ("missing", "missing", "stored"), strict=True))


def test_stopping_answers_false_for_the_remaining_files_without_reading_them(pc, run):
    token = pc.pair()
    hashes = ["a" * 64, "b" * 64]
    reading, finish = threading.Event(), threading.Event()
    asked = []

    def verify(sha256):
        asked.append(sha256)
        reading.set()
        return finish.wait(5)

    pc.store.on_verify = verify
    reply = run(pc.verify, hashes, token)
    assert reading.wait(5)
    stopped = run(pc.server.stop)
    eventually(lambda: not accepts(pc.port))
    finish.set()
    assert reply.result() == (200, {hashes[0]: True, hashes[1]: False})
    stopped.result()
    assert asked == [hashes[0]]


def accepts(port):
    try:
        socket.create_connection(("127.0.0.1", port), timeout=5).close()
        return True
    except OSError:
        return False


def test_a_missing_storage_folder_while_verifying_is_503(pc):
    token = pc.pair()

    def verify(sha256):
        raise StoreMissing

    pc.store.on_verify = verify
    assert pc.verify([hash_of(PHOTO)], token)[0] == 503


def test_a_list_has_up_to_500_hashes(pc):
    token = pc.pair()
    hashes = [hash_of(str(n).encode()) for n in range(501)]
    for path in ("/check", "/verify", "/copies"):
        assert pc.post(path, {"hashes": hashes[1:]}, token)[0] < 300
        assert pc.post(path, {"hashes": hashes}, token)[0] == 400


def test_a_hash_is_64_lowercase_hexadecimal_digits(pc):
    token = pc.pair()
    for bad in ("A" * 64, "a" * 63, "a" * 65, "a" * 64 + "\n", 1):
        assert pc.check([bad], token)[0] == 400, bad


def test_a_body_that_is_not_the_expected_JSON_is_400(pc):
    token = pc.pair()
    for body in (b"", b"{", b"[]", b"{}", b'{"hashes":1}', b"\xff"):
        assert pc.post("/check", body, token)[0] == 400, body


def test_a_JSON_body_has_up_to_1_MB(pc):
    token = pc.pair()
    body = b'{"hashes":[]}'.ljust(1 << 20)
    assert pc.post("/check", body, token)[0] == 200
    assert pc.post("/check", body + b" ", token)[0] == 413
    assert pc.post("/pair", LARGE)[0] == 413


def test_an_unknown_path_is_404_and_a_wrong_method_is_405(pc):
    for path in ("/", "/files", "/files/a/b", "/check/", "/x"):
        assert pc.request("POST", path)[0] == 404, path
    for path in ("/pair", "/check", "/verify", "/copies"):
        for method in ("GET", "HEAD", "PUT", "DELETE", "SPAM"):
            assert pc.request(method, path)[0] == 405, (method, path)
    assert pc.request("GET", f"/files/{'a' * 64}")[0] == 405


def test_an_unexpected_error_is_500_and_its_details_are_only_told_to_the_PC(pc):
    token = pc.pair()

    def save(body):
        raise OSError(5, "write error", "/secret")

    pc.store.on_save = save
    assert pc.put(LARGE, token) == 500
    ((message, while_pairing),) = pc.events.of("failed")
    assert "/secret" in message
    assert not while_pairing


@pytest.mark.parametrize(
    "headers",
    [
        [],
        ["content-length:"],
        ["content-length: -5"],
        ["content-length: +5"],
        ["content-length: 5x"],
        ["content-length: 0x5"],
        ["content-length: 5.0"],
        ["content-length: 5, 5"],
        ["content-length: \xb2"],
        ["content-length: 5", "content-length: 5"],
        ["content-length: 5", "content-length: 500"],
        ["content-length : 5"],
        ["content-length: 5", " 5"],
        ["transfer-encoding: chunked"],
        ["transfer-encoding: chunked", "content-length: 5"],
        ["content-length: 5", "transfer-encoding: identity"],
        ["transfer-encoding : chunked", "content-length: 5"],
        ["content-length: 5", "a line without a name", "transfer-encoding: chunked"],
    ],
    ids=repr,
)
def test_an_uncertain_body_length_saves_nothing_answers_400_and_closes(pc, headers):
    token = pc.pair()
    copy = "c" * 64
    registering = json.dumps({"hashes": [copy]}).encode()
    hidden = head("POST", "/copies", f"content-length: {len(registering)}", token=token) + registering
    info = f"x-optimg-info: {header(info_of(PHOTO))}"
    request = "\r\n".join(
        [f"PUT /files/{hash_of(PHOTO)} HTTP/1.1", f"authorization: Bearer {token}", info, *headers, "", ""]
    )
    with pc.connect() as tls:
        tls.sendall(request.encode("latin-1" if "\xb2" in request else "utf-8") + PHOTO + hidden)
        received = read_to_end(tls)
    assert received.startswith(b"HTTP/1.1 400 ")
    assert received.count(b"HTTP/1.1") == 1
    assert pc.saved() == []
    assert pc.check([copy], token) == (200, {copy: "missing"})


def test_a_phone_sending_a_large_body_of_unknown_length_gets_the_status(pc):
    token = pc.pair()
    with pc.connect() as tls:
        tls.sendall(head("PUT", f"/files/{hash_of(LARGE)}", "transfer-encoding: chunked", token=token))
        tls.sendall(LARGE)
        assert read_reply(tls) == 400


@pytest.mark.parametrize(
    "request_head",
    [
        b"\r\n",
        b"hello\r\n\r\n",
        b"GET /check\r\n",
        b"GET /check HTTP/0.9\r\n\r\n",
        b"PRI * HTTP/2.0\r\n\r\n",
        b"CONNECT pc:443 HTTP/1.1\r\n\r\n",
        b"POST /check HTTP/1.1 x\r\n\r\n",
        b"POST /" + b"a" * 100_000 + b" HTTP/1.1\r\n\r\n",
        b"POST /check HTTP/1.1\r\nx: " + b"a" * 100_000 + b"\r\n\r\n",
        b"POST /check HTTP/1.1\r\n" + b"x: a\r\n" * 1000 + b"\r\n",
    ],
    ids=lambda request: repr(request[:30]),
)
def test_answers_4xx_and_closes_when_it_is_not_HTTP_or_far_too_long(pc, request_head):
    with pc.connect() as tls:
        tls.sendall(request_head)
        received = read_to_end(tls)
    assert received.startswith(b"HTTP/1.1 4")
    assert received.endswith(b"content-length: 0\r\nconnection: close\r\n\r\n")


def test_accepts_headers_of_up_to_64_KB_in_total(pc):
    start, end = b"GET / HTTP/1.1\r\n", b"\r\n\r\n"

    def ask_with(length):
        lines = start + (b"x: " + b"a" * 1000 + b"\r\n") * 60 + b"x: "
        with pc.connect() as tls:
            tls.sendall(lines.ljust(length - len(end), b"a") + end)
            return read_reply(tls)

    assert ask_with(64 << 10) == 404
    assert ask_with((64 << 10) + 1) == 400


def test_headers_that_are_too_large_are_400_and_closed_without_reading_on(pc):
    with pc.connect() as tls:
        tls.sendall(b"GET / HTTP/1.1\r\n" + (b"x: " + b"a" * 60_000 + b"\r\n") * 3)
        received = read_to_end(tls)
    assert received == b"HTTP/1.1 400 Bad Request\r\ncontent-length: 0\r\nconnection: close\r\n\r\n"


def test_the_body_of_a_failed_request_does_not_run_into_the_next_request(pc):
    token = pc.pair()
    copy = "c" * 64
    registering = json.dumps({"hashes": [copy]}).encode()
    hidden = head("POST", "/copies", f"content-length: {len(registering)}", token=token) + registering
    info = {"x-optimg-info": header(info_of(hidden))}
    wrong = {"x-optimg-info": header(info_of(PHOTO, size=len(hidden)))}
    file = f"/files/{hash_of(hidden)}"

    def fail(body):
        raise DiskFull

    with pc.http() as connection:
        for method, path, body, headers, phone, on_save, status in (
            ("POST", "/x", hidden, {}, token, None, 404),
            ("GET", "/check", hidden, {}, token, None, 405),
            ("POST", "/check", hidden, {}, "wrong", None, 401),
            ("POST", "/check", hidden, {}, token, None, 400),
            ("POST", "/check", hidden.ljust(3 << 20), {}, token, None, 413),
            ("POST", "/pair", hidden, {}, None, None, 400),
            ("PUT", file, hidden, {}, token, None, 400),
            ("PUT", file, hidden + b"x", info, token, None, 422),
            ("PUT", f"/files/{hash_of(PHOTO)}", hidden, wrong, token, None, 422),
            ("PUT", file, hidden, info, token, fail, 507),
            ("PUT", file, hidden, info, token, None, 204),
        ):
            pc.store.on_save = on_save
            assert ask(connection, method, path, body, phone, headers)[0] == status
            reply = ask(connection, "POST", "/check", json.dumps({"hashes": [copy]}).encode(), token)
            assert (reply[0], json.loads(reply[1])) == (200, {copy: "missing"})


def test_answers_requests_sent_without_waiting_in_order(pc):
    token = pc.pair()
    body = b'{"hashes":[]}'
    check = head("POST", "/check", f"content-length: {len(body)}", token=token) + body
    with pc.connect() as tls:
        tls.sendall(check + put_head(PHOTO, token) + PHOTO + check)
        received = b""
        while received.count(b"\r\n\r\n{}") < 2:
            received += tls.recv(4096)
    assert re.findall(rb"HTTP/1.1 (\d+)", received) == [b"200", b"204", b"200"]


def test_sends_the_whole_answer_to_a_phone_that_reads_late(pc):
    name = "PC" * (4 << 20)
    pc.server._pc_name = name
    body = json.dumps({"code": pc.code(), "phoneId": "p1", "phoneName": "iPhone"}).encode()
    with pc.connect() as tls:
        tls.sendall(head("POST", "/pair", f"content-length: {len(body)}") + body)
        time.sleep(0.3)
        reply = http.client.HTTPResponse(tls)
        reply.begin()
        assert json.loads(reply.read())["pcName"] == name


def test_does_not_handle_a_request_whose_headers_are_incomplete(pc):
    token = pc.pair()
    with pc.connect() as tls:
        tls.sendall(put_head(b"", token).removesuffix(b"\r\n"))
        tls.shutdown(socket.SHUT_WR)
        read_to_end(tls)
    assert pc.saved() == []


def test_answers_a_request_that_asks_whether_to_send_the_body(pc):
    token = pc.pair()
    with pc.connect() as tls:
        tls.sendall(put_head(PHOTO, token).replace(b"host: pc", b"host: pc\r\nexpect: 100-continue"))
        assert tls.recv(4096) == b"HTTP/1.1 100 Continue\r\n\r\n"
        tls.sendall(PHOTO)
        assert read_reply(tls) == 204


def test_answers_and_closes_when_asked_to_close(pc):
    token = pc.pair()
    with pc.connect() as tls:
        tls.sendall(head("POST", "/check", "content-length: 13", "connection: close", token=token) + b'{"hashes":[]}')
        received = read_to_end(tls)
    assert received.startswith(b"HTTP/1.1 200 ")
    assert received.endswith(b"\r\n\r\n{}")


def test_answers_and_headers_contain_no_secrets_and_no_paths(pc):
    code = pc.code()
    token = pc.pair()
    code = pc.code()
    secrets = [token, code, str(pc.root), str(pc.config), "Python", "Traceback"]

    def save(body):
        raise OSError(5, "write error", str(pc.root))

    pc.store.on_save = save
    wrong = json.dumps({"code": code, "phoneId": ""}).encode()
    for request in (
        put_head(PHOTO, token) + PHOTO,
        head("POST", "/pair", f"content-length: {len(wrong)}") + wrong,
        head("POST", f"/{token}", "content-length: 0", token=token),
        head(token, "/check", token=token),
        head("POST", "/check", f"content-length: {token}", token=token),
        f"{token} {code}\r\n\r\n".encode(),
    ):
        with pc.connect() as tls:
            tls.sendall(request)
            received = tls.recv(4096).decode()
        assert received.startswith("HTTP/1.1 ")
        assert [secret for secret in secrets if secret in received] == []


def test_starts_on_a_free_port_when_the_wanted_one_is_taken(pc):
    port = pc.port
    pc.start(port)
    assert pc.port != port
    assert pc.check([], None)[0] == 401


@only_on_windows
def test_another_program_cannot_share_the_port(pc):
    with socket.socket() as other:
        other.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        with pytest.raises(OSError):
            other.bind(("0.0.0.0", pc.port))


def test_starts_on_the_wanted_port_when_it_is_free(pc):
    port = pc.port
    assert pc.check([], None)[0] == 401
    pc.server.stop()
    pc.start(port)
    assert pc.port == port


def test_listens_on_the_addresses_other_devices_use(pc):
    import ifaddr

    addresses = [ip.ip for adapter in ifaddr.get_adapters() for ip in adapter.ips if ip.is_IPv4]
    others = [address for address in addresses if not address.startswith("127.")]
    if not others:
        pytest.skip("no network")
    with socket.socket() as other, pytest.raises(OSError):
        other.bind((others[0], pc.port))


def test_stopping_refuses_new_requests_and_finishes_saving_the_current_photo(pc, run):
    token = pc.pair()
    with pc.connect() as tls, pc.http() as idle:
        assert ask(idle, "POST", "/check", b'{"hashes":[]}', token)[0] == 200
        tls.sendall(put_head(PHOTO, token) + PHOTO[:2])
        eventually(pc.receiving)

        stopped = run(pc.server.stop)
        eventually(lambda: not accepts(pc.port))
        with pytest.raises((OSError, http.client.HTTPException)):
            ask(idle, "POST", "/check", b'{"hashes":[]}', token)
        tls.sendall(PHOTO[2:])
        assert read_reply(tls) == 204
        stopped.result()
    assert pc.store.check("p1", [hash_of(PHOTO)]) == {hash_of(PHOTO): "stored"}


def test_does_not_wait_long_for_a_stalled_transfer(pc, monkeypatch):
    monkeypatch.setattr(server_module, "_STOP_LIMIT", 0.5)
    token = pc.pair()
    with pc.connect() as tls:
        tls.sendall(put_head(PHOTO, token) + PHOTO[:2])
        eventually(pc.receiving)
        start = time.monotonic()
        pc.server.stop()
        assert time.monotonic() - start < 2
        assert pc.receiving() == []
        assert read_to_end(tls) == b""
    assert pc.events.of("failed") == []


def test_stops_even_if_verifying_never_ends(pc, run, monkeypatch):
    monkeypatch.setattr(server_module, "_STOP_LIMIT", 0.3)
    token = pc.pair()
    reading, finish = threading.Event(), threading.Event()

    def verify(sha256):
        reading.set()
        return finish.wait(5)

    pc.store.on_verify = verify
    reply = run(pc.verify, ["a" * 64], token)
    assert reading.wait(5)
    start = time.monotonic()
    pc.server.stop()
    assert time.monotonic() - start < 3
    finish.set()
    with pytest.raises((OSError, http.client.HTTPException)):
        reply.result()


def test_stops_soon_despite_connections_that_send_nothing(pc):
    with socket.create_connection(("127.0.0.1", pc.port)), pc.connect():
        eventually(lambda: len(request_threads()) == 2)
        start = time.monotonic()
        pc.server.stop()
        eventually(lambda: not request_threads())
        assert time.monotonic() - start < 2


@pytest.mark.parametrize("path", ["/check", "/pair"])
def test_stops_without_waiting_for_the_body_of_an_unknown_device(pc, path):
    with pc.connect() as tls:
        tls.sendall(head("POST", path, "content-length: 100") + b"{")
        eventually(lambda: pc.server._server._running)
        start = time.monotonic()
        pc.server.stop()
        assert time.monotonic() - start < 2


def test_does_not_wait_for_a_device_that_gave_up_connecting(pc, run):
    accepting = run(pc.server._server._handle_request_noblock)
    try:
        accepting.result(timeout=2)
    finally:
        while not accepting.done():
            accepts(pc.port)


def test_finishes_saving_a_photo_even_if_the_program_ends(tmp_path):
    result = subprocess.run(
        [sys.executable, "-c", EXIT_WHILE_SAVING, str(tmp_path)],
        env={**os.environ, "PYTHONPATH": os.pathsep.join([str(Path(__file__).parents[1]), str(Path(__file__).parent)])},
        capture_output=True,
        timeout=30,
    )
    assert (result.returncode, result.stderr) == (0, b"")
    assert (tmp_path / "saved").exists()


EXIT_WHILE_SAVING = """
import sys, threading, time
from pathlib import Path
from test_server import PHOTO, Pc, put_head, server_module

temp = Path(sys.argv[1])
pc = Pc(temp)
pc.start()
token = pc.pair()
saving = threading.Event()
server_module._STOP_LIMIT = 0.1

def save(body):
    list(body)
    saving.set()
    time.sleep(0.5)
    (temp / "saved").touch()

pc.store.on_save = save
connection = pc.connect()
connection.__enter__().sendall(put_head(PHOTO, token) + PHOTO)
assert saving.wait(5)
pc.server.stop()
assert not (temp / "saved").exists()
"""


def test_does_not_connect_when_it_cannot_write_and_the_old_token_still_works(pc):
    token = pc.pair()
    (pc.config / "server.json.tmp").mkdir()
    assert pc.ask_pairing(pc.code())[0] == 500
    ((_, while_pairing),) = pc.events.of("failed")
    assert while_pairing
    assert pc.check([], token)[0] == 200


@pytest.mark.parametrize(("error", "status"), [(DiskFull(), 507), (StoreMissing(), 503), (OSError(5, ""), 500)])
def test_a_failure_after_using_the_code_is_always_reported_to_the_PC(pc, error, status):
    def fail():
        raise error

    code = pc.code()
    pc.store.on_add_phone = fail
    assert pc.ask_pairing(code)[0] == status
    ((message, while_pairing),) = pc.events.of("failed")
    assert message.startswith(type(error).__name__)
    assert while_pairing
    pc.store.on_add_phone = None
    assert pc.ask_pairing(code)[0] == 403


def test_passes_the_information_from_the_phone_to_the_store_unchanged(pc, monkeypatch):
    token = pc.pair()
    seen = []
    monkeypatch.setattr(pc.store, "save", lambda phone_id, info, body: seen.append((phone_id, info, b"".join(body))))
    assert pc.put(PHOTO, token) == 204
    info = FileInfo(hash_of(PHOTO), "IMG_1.HEIC", len(PHOTO), datetime(2026, 12, 23, 10))
    assert seen == [("p1", info, PHOTO)]
