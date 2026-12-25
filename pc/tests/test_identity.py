import base64
import hashlib
import json
import shutil
import socket
import ssl
import stat
import subprocess
import sys
import threading
from concurrent.futures import ThreadPoolExecutor
from contextlib import suppress
from datetime import UTC, datetime, timedelta
from pathlib import Path

import pytest

from optimg.identity import ServerIdentity
from optimg.protocol import BadFormat

pytestmark = pytest.mark.filterwarnings("error::pytest.PytestUnhandledThreadExceptionWarning")

not_on_windows = pytest.mark.skipif(sys.platform == "win32", reason="Windows uses the permissions of the user folder")

FLUTTER_FILE = Path(__file__).parent / "data/test_key_flutter_server.json"
FLUTTER_PC_ID = "9eBi0q855k75KkFuP9iAgg"
FLUTTER_CERT_SHA256 = "baa2430fd8ee0c73dcd11b76db511cb6a593daafe1003accebe30a356178efdb"
FLUTTER_TOKEN = "huBvY06EYr3HhN_0PpH3voNwL7370lhvmMG0_gd7qcg"


@pytest.fixture
def config(tmp_path):
    temp = tmp_path / "Café 写真"
    temp.mkdir()
    return temp / "config"


def stored(config):
    return json.loads((config / "server.json").read_text("utf-8"))


def decoded(text):
    return base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))


def certificate_seen_by_phone(identity):
    client = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    client.check_hostname = False
    client.load_verify_locations(cadata=stored(identity.config)["certificate"])
    with socket.create_server(("127.0.0.1", 0)) as listener:

        def serve():
            connection, _ = listener.accept()
            connection.settimeout(10)
            with suppress(OSError), identity.ssl_context().wrap_socket(connection, server_side=True) as tls:
                tls.recv(1)

        thread = threading.Thread(target=serve)
        thread.start()
        try:
            with socket.create_connection(listener.getsockname(), timeout=10) as connection:
                with client.wrap_socket(connection) as tls:
                    return tls.getpeercert(), tls.getpeercert(binary_form=True)
        finally:
            thread.join()


def load(config):
    identity = ServerIdentity.load(config)
    identity.config = config
    return identity


def test_the_certificate_is_P256_and_valid_for_20_years_from_yesterday(config):
    from ecdsa import NIST256p, SigningKey
    from ecdsa import der as asn1

    identity = load(config)
    certificate, der = certificate_seen_by_phone(identity)

    assert hashlib.sha256(der).hexdigest() == identity.cert_sha256
    assert certificate["subject"] == certificate["issuer"] == ((("commonName", "optimg"),),)
    start, end = (
        datetime.fromtimestamp(ssl.cert_time_to_seconds(certificate[key]), UTC) for key in ("notBefore", "notAfter")
    )
    assert abs(datetime.now(UTC) - timedelta(days=1) - start) < timedelta(minutes=1)
    assert (end - start).days / 365.25 == 20
    private_key = stored(config)["privateKey"]
    version, _ = asn1.remove_integer(asn1.remove_sequence(asn1.unpem(private_key))[0])
    assert version == 0
    key = SigningKey.from_pem(private_key)
    assert key.curve == NIST256p
    assert key.get_verifying_key().to_der() in der


def test_a_certificate_ending_after_2050_works(config, monkeypatch):
    from optimg import identity as module

    class Later(datetime):
        @classmethod
        def now(cls, tz=None):
            return datetime(2049, 12, 31, tzinfo=tz)

    monkeypatch.setattr(module, "datetime", Later)
    ServerIdentity.load(config)
    client = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    client.load_verify_locations(cadata=stored(config)["certificate"])
    (certificate,) = client.get_ca_certs()
    assert certificate["notBefore"] == "Dec 30 00:00:00 2049 GMT"
    assert certificate["notAfter"] == "Dec 30 00:00:00 2069 GMT"


def test_the_identity_and_the_connected_phones_are_the_same_when_read_again(config):
    first = ServerIdentity.load(config)
    token = first.add_phone("p1", "Zoë's iPhone")
    second = ServerIdentity.load(config)
    assert (second.pc_id, second.cert_sha256) == (first.pc_id, first.cert_sha256)
    assert len(decoded(first.pc_id)) == 16
    assert second.phones == first.phones
    phone = second.phone_of(token)
    assert (phone.id, phone.name) == ("p1", "Zoë's iPhone")


def test_every_new_PC_has_its_own_identity(tmp_path):
    one, other = (ServerIdentity.load(tmp_path / name) for name in "ab")
    assert one.pc_id != other.pc_id
    assert one.cert_sha256 != other.cert_sha256


def test_uses_the_RSA_file_of_the_Flutter_program_as_it_is(config):
    config.mkdir()
    shutil.copy(FLUTTER_FILE, config / "server.json")
    identity = load(config)
    assert identity.pc_id == FLUTTER_PC_ID
    assert identity.cert_sha256 == FLUTTER_CERT_SHA256
    assert identity.phone_of(FLUTTER_TOKEN).name == "거실 iPhone"
    _, der = certificate_seen_by_phone(identity)
    assert hashlib.sha256(der).hexdigest() == FLUTTER_CERT_SHA256

    before = stored(config)
    identity.add_phone("p2", "iPad")
    after = stored(config)
    assert after["phones"][0] == before["phones"][0]
    assert {**after, "phones": None} == {**before, "phones": None}


def test_stores_only_the_hash_of_a_token(config):
    identity = ServerIdentity.load(config)
    token = identity.add_phone("p1", "iPhone")
    assert len(decoded(token)) == 32
    assert token not in (config / "server.json").read_text("utf-8")
    digest = base64.b64encode(hashlib.sha256(token.encode()).digest()).decode()
    assert stored(config)["phones"] == [{"id": "p1", "name": "iPhone", "tokenSha256": digest}]


def test_connecting_the_same_phone_again_makes_its_old_token_invalid(config):
    identity = ServerIdentity.load(config)
    old = identity.add_phone("p1", "iPhone")
    token = identity.add_phone("p1", "New iPhone")
    assert identity.phone_of(old) is None
    assert identity.phone_of(token).name == "New iPhone"
    assert len(identity.phones) == 1


def test_an_unknown_token_belongs_to_no_phone(config):
    identity = ServerIdentity.load(config)
    identity.add_phone("p1", "iPhone")
    for token in ("", "wrong", "tökén"):
        assert identity.phone_of(token) is None


def test_loses_no_phone_when_several_connect_at_once(config):
    identity = ServerIdentity.load(config)
    ids = [f"p{n}" for n in range(16)]
    start = threading.Barrier(len(ids))

    def add(phone_id):
        start.wait()
        return identity.add_phone(phone_id, phone_id)

    with ThreadPoolExecutor(len(ids)) as pool:
        tokens = list(pool.map(add, ids))
    again = ServerIdentity.load(config)
    assert [again.phone_of(token).id for token in tokens] == ids


@not_on_windows
def test_other_users_cannot_read_the_private_key(config, monkeypatch):
    seen = []
    original = ssl.SSLContext.load_cert_chain

    def load_cert_chain(self, path, *args, **kwargs):
        seen.append(stat.S_IMODE(Path(path).stat().st_mode))
        return original(self, path, *args, **kwargs)

    monkeypatch.setattr(ssl.SSLContext, "load_cert_chain", load_cert_chain)
    config.mkdir()
    (config / "server.json.tmp").touch(0o644)
    identity = ServerIdentity.load(config)
    assert stat.S_IMODE((config / "server.json").stat().st_mode) == 0o600
    identity.add_phone("p1", "iPhone")
    assert stat.S_IMODE((config / "server.json").stat().st_mode) == 0o600
    assert seen == [0o600]
    assert [path.name for path in config.iterdir()] == ["server.json"]


def test_a_damaged_file_is_an_error_and_stays_as_it_is(config):
    ServerIdentity.load(config).add_phone("p1", "iPhone")
    file = config / "server.json"
    good = file.read_text("utf-8")
    data = json.loads(good)
    key = data["privateKey"]
    other = config.parent / "other"
    ServerIdentity.load(other)
    for bad in (
        b"",
        b"{}",
        b"[]",
        b"\xff",
        good[: len(good) // 2].encode(),
        json.dumps({name: value for name, value in data.items() if name != "phones"}).encode(),
        json.dumps({**data, "phones": [1]}).encode(),
        json.dumps({**data, "phones": {"id": "p1"}}).encode(),
        json.dumps({**data, "phones": [{**data["phones"][0], "tokenSha256": "%"}]}).encode(),
        json.dumps({**data, "phones": [{**data["phones"][0], "name": 1}]}).encode(),
        json.dumps({**data, "pcId": 1}).encode(),
        json.dumps({**data, "certificate": "x"}).encode(),
        json.dumps({**data, "certificate": "é"}).encode(),
        json.dumps({**data, "privateKey": key[:40] + key[80:]}).encode(),
        json.dumps({**data, "privateKey": stored(other)["privateKey"]}).encode(),
    ):
        file.write_bytes(bad)
        with pytest.raises(BadFormat) as caught:
            ServerIdentity.load(config)
        assert str(caught.value) == f"damaged file: {file}"
        assert caught.value.__cause__ is None
        assert caught.value.__context__ is None
        assert file.read_bytes() == bad
        assert [path.name for path in config.iterdir()] == ["server.json"]


def test_deletes_a_private_key_left_by_a_crash_while_loading_the_certificate(config):
    ServerIdentity.load(config)
    subprocess.run([sys.executable, "-c", DIE_WHILE_LOADING, str(config)], cwd=Path(__file__).parents[1])
    (left,) = (path for path in config.iterdir() if path.name != "server.json")
    assert "PRIVATE KEY" in left.read_text("utf-8")
    ServerIdentity.load(config)
    assert [path.name for path in config.iterdir()] == ["server.json"]


DIE_WHILE_LOADING = """
import os, ssl, sys
from pathlib import Path
from optimg.identity import ServerIdentity

ssl.SSLContext.load_cert_chain = lambda *args, **kwargs: os._exit(1)
ServerIdentity.load(Path(sys.argv[1]))
"""


def test_does_not_replace_a_file_it_cannot_read(config):
    (config / "server.json").mkdir(parents=True)
    with pytest.raises(OSError):
        ServerIdentity.load(config)
    assert (config / "server.json").is_dir()


def test_does_not_connect_and_keeps_the_old_content_when_it_cannot_write(config):
    identity = ServerIdentity.load(config)
    token = identity.add_phone("p1", "iPhone")
    before = (config / "server.json").read_bytes()
    (config / "server.json.tmp").mkdir()
    with pytest.raises(OSError):
        identity.add_phone("p1", "iPhone")
    assert (config / "server.json").read_bytes() == before
    assert identity.phone_of(token).id == "p1"
