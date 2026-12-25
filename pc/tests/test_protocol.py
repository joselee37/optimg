import base64
import json
from datetime import datetime
from urllib.parse import parse_qs, urlsplit

import pytest

from optimg.protocol import MAX_HASHES, BadFormat, FileInfo, PairingInfo, hashes_in, is_sha256

HASH = "a" * 64


def header(json_text):
    if isinstance(json_text, str):
        json_text = json_text.encode()
    return base64.urlsafe_b64encode(json_text).decode()


def file(**changes):
    return {"sha256": HASH, "name": "IMG_1.HEIC", "size": 1, "takenAt": "2026-12-23T10:00:00.000", **changes}


def read(**changes):
    return FileInfo.from_header(header(json.dumps(file(**changes))))


def test_reads_file_information_and_keeps_the_time_taken_without_a_time_zone():
    info = read(name="é 😀.HEIC", takenAt="2026-01-01T00:30:00.000")
    assert info == FileInfo(HASH, "é 😀.HEIC", 1, datetime(2026, 1, 1, 0, 30))
    assert info.taken_at.tzinfo is None


def test_reads_a_time_sent_with_microseconds():
    assert read(takenAt="2026-12-23T10:20:30.123456").taken_at == datetime(2026, 12, 23, 10, 20, 30, 123456)


def test_reads_a_header_without_padding():
    assert FileInfo.from_header(header(json.dumps(file())).rstrip("=")) == read()


@pytest.mark.parametrize("taken_at", ["0000-12-31T15:00:00.000", "0000-12-31T19:03:58.000000", "0000-02-29T00:00:00"])
def test_a_photo_from_the_year_0_is_read_as_the_first_day_of_the_year_1(taken_at):
    assert read(takenAt=taken_at).taken_at == datetime(1, 1, 1)


@pytest.mark.parametrize(
    "taken_at",
    ["0000-13-01T00:00:00", "0000-12-31T15:00:00Z", "0000-12-31T15:00:00\n", "0000-", "-000001-12-31T00:00:00"],
)
def test_refuses_a_malformed_time_in_the_year_0(taken_at):
    with pytest.raises(BadFormat):
        read(takenAt=taken_at)


@pytest.mark.parametrize("taken_at", ["2026-12-23T10:00:00Z", "2026-12-23T10:00:00+09:00"])
def test_refuses_a_time_taken_with_a_time_zone(taken_at):
    with pytest.raises(BadFormat):
        read(takenAt=taken_at)


@pytest.mark.parametrize("taken_at", ["", "yesterday", "2026-13-01T00:00:00", "2026-12-23T10:00:00\n", 1, None])
def test_refuses_values_that_are_not_a_time(taken_at):
    with pytest.raises(BadFormat):
        read(takenAt=taken_at)


@pytest.mark.parametrize("sha256", ["../x", "A" * 64, "a" * 63, "a" * 65, HASH + "\n", "", 1, None])
def test_refuses_what_is_not_a_SHA_256(sha256):
    with pytest.raises(BadFormat):
        read(sha256=sha256)


def test_a_SHA_256_is_64_lowercase_hexadecimal_digits():
    assert is_sha256("0123456789abcdef" * 4)
    assert not is_sha256(HASH + "\n")
    assert not is_sha256("g" * 64)


@pytest.mark.parametrize("changes", [{"size": -1}, {"size": "1"}, {"size": 1.0}, {"size": True}, {"name": 1}])
def test_refuses_a_negative_size_and_values_of_another_type(changes):
    with pytest.raises(BadFormat):
        read(**changes)


def test_accepts_a_size_of_0():
    assert read(size=0).size == 0


@pytest.mark.parametrize("key", ["sha256", "name", "size", "takenAt"])
def test_refuses_a_missing_value(key):
    info = file()
    del info[key]
    with pytest.raises(BadFormat):
        FileInfo.from_header(header(json.dumps(info)))


BROKEN = [
    b"",
    b"{",
    b"\xff\xfe",
    b'{"hashes": ["\xc3"]}',
    json.dumps({"hashes": []}).encode("utf-16"),
    b"null",
    b"1",
    b'"a"',
    b"[]",
    b'{"hashes": [], "x": NaN}',
    b'{"hashes": [], "x": -Infinity}',
    b"[" * 100_000 + b"]" * 100_000,
    b'{"a":' * 100_000 + b"1" + b"}" * 100_000,
    b'{"hashes": [], "x": ' + b"1" * 5000 + b"}",
]


@pytest.mark.parametrize("body", BROKEN, ids=range(len(BROKEN)))
def test_a_broken_body_is_a_BadFormat(body):
    with pytest.raises(BadFormat):
        hashes_in(body)
    with pytest.raises(BadFormat):
        FileInfo.from_header(header(body))


@pytest.mark.parametrize("damage", [lambda h: "*" + h, lambda h: h + "\n", lambda h: h[:-3], lambda h: "é"])
def test_a_header_that_is_not_base64_is_a_BadFormat(damage):
    good = header(json.dumps(file()))
    with pytest.raises(BadFormat):
        FileInfo.from_header(damage(good))


def test_reads_a_list_of_hashes():
    hashes = [HASH, "b" * 64]
    assert hashes_in(json.dumps({"hashes": hashes}).encode()) == hashes
    assert hashes_in(b'{"hashes": []}') == []


def test_accepts_up_to_500_hashes_at_once():
    assert MAX_HASHES == 500
    assert len(hashes_in(json.dumps({"hashes": [HASH] * 500}).encode())) == 500
    with pytest.raises(BadFormat):
        hashes_in(json.dumps({"hashes": [HASH] * 501}).encode())


@pytest.mark.parametrize("hashes", [None, HASH, {HASH: 1}, [1], [None], [[HASH]], [HASH, "A" * 64], [HASH + "\n"]])
def test_refuses_what_is_not_a_list_of_hashes(hashes):
    with pytest.raises(BadFormat):
        hashes_in(json.dumps({"hashes": hashes}).encode())


def test_the_text_of_the_QR_code_holds_the_values_unchanged():
    pairing = PairingInfo(pc_id="a+b&c=d e", host="Café PC", port=41800, cert_sha256="f" * 64, code="X7K2")
    text = pairing.to_qr()
    assert text.startswith("optimg://pair?")
    assert text.isascii() and " " not in text
    assert parse_qs(urlsplit(text).query, strict_parsing=True) == {
        "pcId": ["a+b&c=d e"],
        "host": ["Café PC"],
        "port": ["41800"],
        "certSha256": ["f" * 64],
        "code": ["X7K2"],
    }
