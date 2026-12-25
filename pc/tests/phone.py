import http.client
import json
import socket
import ssl
from contextlib import contextmanager

from test_server import ask, hash_of, head, header, info_of, put_head


@contextmanager
def connect(port):
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    context.check_hostname = False
    context.verify_mode = ssl.CERT_NONE
    with socket.create_connection(("127.0.0.1", port), timeout=10) as plain:
        with context.wrap_socket(plain) as tls:
            yield tls


def request(port, method, path, body, token=None, headers=()):
    with connect(port) as tls:
        connection = http.client.HTTPConnection("127.0.0.1", port)
        connection.sock = tls
        return ask(connection, method, path, body, token, headers)


def ask_pairing(port, code, name="iPhone"):
    body = json.dumps({"code": code, "phoneId": f"id-{name}", "phoneName": name}).encode()
    return request(port, "POST", "/pair", body)


class Phone:
    def __init__(self, port, code, name="iPhone"):
        status, text = ask_pairing(port, code, name)
        assert status == 200
        self.port = port
        self.token = json.loads(text)["token"]

    def send(self, name, content=None):
        content = f"content of {name}".encode() if content is None else content
        headers = {"x-optimg-info": header(info_of(content, name))}
        return request(self.port, "PUT", f"/files/{hash_of(content)}", content, self.token, headers)[0]

    def check(self, content):
        body = json.dumps({"hashes": [hash_of(content)]}).encode()
        status, text = request(self.port, "POST", "/check", body, self.token)
        assert status == 200
        return json.loads(text)[hash_of(content)]

    @contextmanager
    def sending(self, content):
        with connect(self.port) as tls:
            tls.sendall(head("GET", "/", "content-length: 0"))
            reply = http.client.HTTPResponse(tls)
            reply.begin()
            reply.read()
            tls.sendall(put_head(content, self.token))
            yield tls
