import argparse
import os
import signal
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parents[1]))

from optimg.identity import ServerIdentity
from optimg.server import PhotoServer
from optimg.store import PhotoStore

NAME = "optimg test PC"


class Events:
    def __init__(self, paired):
        self._paired = paired

    def request_started(self):
        pass

    def request_finished(self):
        pass

    def paired(self, name):
        self._paired()

    def saved(self, phone_name, name):
        pass

    def failed(self, message, while_pairing):
        print(message, file=sys.stderr, flush=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("folder", type=Path)
    parser.add_argument("--parent", type=int, required=True, help="exit when this process is gone")
    parser.add_argument(
        "--simulator",
        action="store_true",
        help="announce over Bonjour, and write the text of a new QR code when a phone connects",
    )
    args = parser.parse_args()
    signal.signal(signal.SIGTERM, lambda *_: sys.exit())

    def write_qr():
        tmp = args.folder / "qr.tmp"
        tmp.write_text(server.new_pairing("127.0.0.1").to_qr(), encoding="utf-8")
        tmp.replace(args.folder / "qr.txt")

    identity = ServerIdentity.load(args.folder / "config")
    store = PhotoStore.create(args.folder / "photos")
    server = PhotoServer(store, identity, NAME, Events(write_qr if args.simulator else lambda: None))
    advertising = None
    try:
        port = server.start(port=0)
        if args.simulator:
            advertising = subprocess.Popen(
                ["dns-sd", "-R", NAME, "_optimg._tcp", "local", str(port), f"pcId={identity.pc_id}"],
                stdout=subprocess.DEVNULL,
            )
        write_qr()
        while os.name == "nt" or os.getppid() == args.parent:
            time.sleep(0.5)
    finally:
        if advertising:
            advertising.terminate()
        server.stop()
        store.close()


if __name__ == "__main__":
    main()
