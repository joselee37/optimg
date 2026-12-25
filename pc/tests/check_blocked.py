import hashlib
import os
import socket
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

COMPILED = (".pyd", ".dll", ".so", ".dylib")


def make_certificate(folder):
    from optimg.identity import ServerIdentity

    ServerIdentity.load(folder)


def connect_tls(folder):
    import ssl

    from optimg.identity import ServerIdentity

    identity = ServerIdentity.load(folder)
    client = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    client.check_hostname = False
    client.verify_mode = ssl.CERT_NONE
    with socket.create_server(("127.0.0.1", 0)) as listener, ThreadPoolExecutor(1) as pool:
        listener.settimeout(10)

        def serve():
            connection, _ = listener.accept()
            with connection:
                connection.settimeout(10)
                with identity.ssl_context().wrap_socket(connection, server_side=True) as tls:
                    tls.sendall(b"ok")

        def connect():
            with socket.create_connection(listener.getsockname(), timeout=10) as connection:
                with client.wrap_socket(connection) as tls:
                    fingerprint = hashlib.sha256(tls.getpeercert(binary_form=True)).hexdigest()
                    if fingerprint != identity.cert_sha256 or tls.recv(2) != b"ok":
                        raise OSError("what arrived is not what was sent")

        served = pool.submit(serve)
        errors = []
        for finish in (connect, served.result):
            try:
                finish()
            except Exception as error:
                errors.append(error)
        if errors:
            raise ExceptionGroup("errors of the client and the server", errors)


def write_database(folder):
    import sqlite3

    database = sqlite3.connect(folder / "check.db")
    try:
        with database:
            database.execute("CREATE TABLE t (x)")
            database.execute("INSERT INTO t VALUES (1)")
    finally:
        database.close()


def register_bonjour(folder):
    from zeroconf import ServiceInfo, Zeroconf

    kind = "_optimg-check._tcp.local."
    info = ServiceInfo(kind, "check-%d.%s" % (os.getpid(), kind), addresses=[socket.inet_aton("127.0.0.1")], port=9)
    zeroconf = Zeroconf(interfaces=["127.0.0.1"])
    try:
        zeroconf.register_service(info)
        zeroconf.unregister_service(info)
    finally:
        zeroconf.close()


def show_qr(folder):
    import segno

    segno.make("optimg").terminal()


def is_from_outside_python(file):
    path = Path(file).resolve()
    bases = [Path(p).resolve() for p in (sys.base_prefix, sys.base_exec_prefix)]
    return "site-packages" in path.parts or not any(path.is_relative_to(base) for base in bases)


def compiled_outside_python():
    files = [getattr(module, "__file__", None) for module in list(sys.modules.values())]
    return sorted(f for f in files if f and f.lower().endswith(COMPILED) and is_from_outside_python(f))


def main():
    sys.stdout.reconfigure(errors="replace")
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
    import optimg  # noqa: F401

    failed = False
    with tempfile.TemporaryDirectory() as folder:
        for name, check in (
            ("create a certificate", make_certificate),
            ("connect over TLS", connect_tls),
            ("write with SQLite", write_database),
            ("register with Bonjour", register_bonjour),
            ("print a QR code", show_qr),
        ):
            try:
                check(Path(folder))
                print("OK " + name, flush=True)
            except Exception as error:
                failed = True
                print("FAILED %s: %r" % (name, error), flush=True)
    outside = compiled_outside_python()
    for file in outside:
        print("Compiled file that isn't part of Python: " + file)
    if failed:
        print(
            "Result: something failed. If the error or a Windows notification says that something was blocked, Windows "
            "blocked it. Otherwise the cause is something else."
        )
    elif outside:
        print("Result: nothing is blocked here, but Windows can block the compiled files above on another PC.")
    else:
        print("Result: nothing is blocked. optimg works on this PC.")
    return 1 if failed or outside else 0


if __name__ == "__main__":
    sys.exit(main())
