import argparse
import io
import os
import queue
import shutil
import signal
import sys
import threading
import unicodedata
from pathlib import Path

import segno

from optimg import system
from optimg.host import (
    AlreadyRunning,
    Broken,
    FolderMissing,
    FolderUnusable,
    Host,
    RecordsMissing,
    Running,
    SettingsDamaged,
    SettingsNotWritten,
    State,
)
from optimg.protocol import PairingInfo
from optimg.system import Address

_CONNECT_PC = "Connect this PC to Wi-Fi or a wired network"

_TICK = 0.2

_KNOWN_CAUSES = {
    "DiskFull": "The disk is full.",
    "StoreMissing": "Can't find the storage folder.",
}


def main() -> int:
    for stream in (sys.stdout, sys.stderr):
        if stream:
            stream.reconfigure(errors="replace")
    arguments = argparse.ArgumentParser(prog="python -m optimg")
    arguments.add_argument("folder", nargs="?", help="storage folder for your originals (default: the last one used)")
    arguments.add_argument("--address", metavar="IP", help="address of this PC for the phone to connect to")
    args = arguments.parse_args()
    if args.folder is not None and not args.folder.strip():
        arguments.error("argument folder: expected a path")

    keyboard = _Keyboard()
    config_dir = system.config_dir()
    host = Host(config_dir)
    try:
        host.start()
    except AlreadyRunning:
        return _fail("optimg is already running in another window.")
    except SettingsDamaged as e:
        lines = ["Can't read this settings file:", str(e.path)]
        if e.path.name == "server.json":
            lines += [
                "Move it to another folder and run optimg again.",
                "You'll then have to connect your phone again.",
            ]
        else:
            lines += ["Move it to another folder and run optimg again with the storage folder you used before."]
        return _fail(*lines)
    except OSError as e:
        return _settings_failed(config_dir, e)
    try:
        return _run(host, keyboard, args.folder, args.address)
    except SettingsNotWritten as e:
        return _settings_failed(config_dir, e)
    finally:
        host.stop()


def _settings_failed(config_dir: Path, error: Exception) -> int:
    return _fail(
        "Can't read or write the settings in this folder:",
        str(config_dir),
        "Check that files can be saved there and that the disk isn't full.",
        str(error),
    )


def _run(host: Host, keyboard: "_Keyboard", folder: str | None, address: str | None) -> int:
    if address is not None and not host.choose_address(address):
        choices = (
            ["Choose one of these addresses:", *_listed(host.addresses)] if host.addresses else [_CONNECT_PC + "."]
        )
        return _fail(f"The phone can't reach this PC at {address}.", *choices, code=2)
    if folder is None and host.folder is None:
        return _fail("Choose a storage folder for your originals:", "python -m optimg <storage folder>", code=2)
    screen = Screen()
    if folder is not None:
        folder = _folder_in(folder)
        if os.path.normcase(folder) != os.path.normcase(host.folder or ""):
            if host.leaves_photos_behind(folder) and not _confirm_leaving(screen, keyboard, host.folder):
                screen.say("To keep using the old storage folder, run python -m optimg without a folder.")
                return 0 if keyboard.stopped else 1
            try:
                host.choose_folder(folder)
            except SettingsNotWritten:
                raise
            except Exception as e:
                return _fail(
                    "Can't save files in this folder. Choose another one.", folder, _cause(str(e) or type(e).__name__)
                )
    host.open()
    while not keyboard.stopped:
        state = host.state
        screen.show(state)
        if isinstance(state, Broken):
            return 1
        if keyboard.line():
            host.renew_pairing()
    screen.say(
        "Waiting a few seconds for files that are still arriving. Press Ctrl+C again to stop now.",
    )
    return 0


def _folder_in(argument: str) -> str:
    if sys.platform == "win32" and argument.endswith('"'):
        argument = argument[:-1] + os.sep
    return os.path.abspath(os.path.expanduser(argument))


def _confirm_leaving(screen: "Screen", keyboard: "_Keyboard", folder: str) -> bool:
    screen.say(
        "The old storage folder has the only originals of photos you replaced with smaller copies. To bring them along, "
        "copy the whole folder and run optimg with the copy.",
        f"Old storage folder: {folder}",
        "Change the storage folder? [y/N]",
    )
    while not keyboard.stopped:
        line = keyboard.line()
        if line is None:
            continue
        match line.strip().lower():
            case "y" | "\N{HANGUL LETTER YO}":
                return True
            case "n" | "\N{HANGUL LETTER U}" | "":
                return False
        screen.say("Type y or n and press Enter.")
    return False


class _Keyboard:
    def __init__(self):
        self.stopped = False
        self._lines: queue.SimpleQueue[str] = queue.SimpleQueue()
        signal.signal(signal.SIGINT, self._stop)
        if sys.platform == "win32":
            signal.signal(signal.SIGBREAK, self._stop)
        threading.Thread(target=self._read, daemon=True).start()

    def line(self) -> str | None:
        try:
            return self._lines.get(timeout=_TICK)
        except queue.Empty:
            return None

    def _stop(self, number, frame) -> None:
        self.stopped = True
        signal.signal(number, signal.SIG_DFL)

    def _read(self) -> None:
        try:
            if sys.stdin:
                while typed := sys.stdin.buffer.raw.read(1024):
                    for line in typed.decode(sys.stdin.encoding, "replace").splitlines(keepends=True):
                        self._lines.put(line)
        except OSError:
            pass
        self._lines.put("")


class Screen:
    def __init__(self):
        self._shown: State | None = None
        self._paired = 0
        self._failure: str | None = None
        self._renewed_by_failure = 0
        self._empty = True
        self._status_width = 0

    def show(self, state: State | None) -> None:
        if state is None or state == self._shown:
            return
        match state:
            case FolderMissing(folder):
                self.say(
                    "Can't find the storage folder.",
                    folder,
                    "If it's on an external disk, connect the disk. If you moved the folder, run optimg again with its new "
                    "path.",
                )
            case RecordsMissing(folder):
                self.say(
                    "The .optimg folder is missing from the storage folder.",
                    folder,
                    "If it's on an external disk, connect the disk. If you deleted .optimg, restore it or run optimg again "
                    "with another folder. The other folder won't have the originals from this one.",
                )
            case FolderUnusable(folder, cause):
                self.say(
                    "Can't open the storage folder.",
                    folder,
                    "Check that files can be saved in it. If they can, its .optimg folder is damaged: run optimg again with "
                    "another folder and keep this one, because the other folder won't have its originals.",
                    _cause(cause),
                )
            case Broken(cause):
                self.say("An unexpected error stopped optimg. Run it again.", _cause(cause))
            case Running():
                self._show_running(state, self._shown if isinstance(self._shown, Running) else None)
        self._shown = state

    def say(self, *lines: str) -> None:
        start = "\n" * bool(self._status_width) + "\n" * (not self._empty)
        self._status_width = 0
        self._empty = False
        _write(start + "\n".join(lines) + "\n", sys.stdout)

    def _show_running(self, state: Running, before: Running | None) -> None:
        if before is None:
            self.say("Keep this window open while your phone sends photos.", f"Storage folder: {state.folder}")
            if system.in_onedrive(state.folder):
                self.say(
                    "The storage folder is in OneDrive, which can remove files from this PC. Use a folder outside OneDrive."
                )
        hidden = state.pairing is not None and state.advertised is False
        renewed = (
            before is None
            or state.pairing != before.pairing
            or set(state.addresses) != set(before.addresses)
            or (hidden and before.advertised is not False)
        )
        failed = state.failure is not None and (
            state.failure != self._failure
            or (state.pairing is not None and state.renewed_by_failure != self._renewed_by_failure)
        )
        self._failure, self._renewed_by_failure = state.failure, state.renewed_by_failure
        if failed:
            self.say(*_failure_lines(state.failure))
        if hidden and renewed:
            self.say(_NOT_FOUND + _what_to_do())
        if renewed:
            self.say(*_pairing_lines(state))
        paired, self._paired = state.paired[self._paired :], len(state.paired)
        note = None
        if paired:
            note = f"Phone connected: {_printable(', '.join(paired))}"
        elif failed and renewed and state.pairing:
            note = "A request from the phone failed. The reason is above."
        if note:
            self._show_status(note)
        saved_before = before.saved_count if before else 0
        if state.last_file and (state.saved_count != saved_before or (renewed and not note)):
            files = "file" if state.saved_count == 1 else "files"
            self._show_status(f"{state.saved_count} {files} received, last: {_printable(state.last_file)}")

    def _show_status(self, text: str) -> None:
        if not (sys.stdout and sys.stdout.isatty()):
            _write(text + "\n", sys.stdout)
            return
        text, width = _cut(text, shutil.get_terminal_size().columns - 1)
        _write("\r" + text + " " * (self._status_width - width), sys.stdout)
        self._status_width = width


_NOT_FOUND = "Your phone may not find this PC. "


def _what_to_do() -> str:
    if sys.platform == "darwin":
        return "Allow your terminal app in System Settings > Privacy & Security > Local Network."
    return "If you keep seeing this, restart the PC."


def _pairing_lines(state: Running) -> list[str]:
    if state.pairing is None:
        return [_CONNECT_PC + " to see the QR code."]
    lines = []
    if len(state.addresses) > 1:
        lines += [
            f"This QR code uses {state.pairing.host}. If the phone can't connect, run optimg again with --address and "
            "another address:",
            *_listed(state.addresses),
        ]
    return [
        *lines,
        "Press Enter for a new QR code or Ctrl+C to quit.",
        "To connect a new phone, scan this QR code in the optimg app.",
        *_qr_lines(state.pairing),
    ]


def _qr_lines(pairing: PairingInfo) -> list[str]:
    text = pairing.to_qr()
    out = io.StringIO()
    segno.make_qr(text).terminal(out, compact=True)
    drawn = out.getvalue().splitlines()
    try:
        "".join(drawn).encode(sys.stdout.encoding if sys.stdout else "ascii")
    except UnicodeEncodeError:
        return ["This terminal can't show the QR code. The code contains this text:", text]
    if sys.stdout.isatty() and len(drawn) + 1 > shutil.get_terminal_size().lines:
        drawn.append("This window is too small for the QR code. Make it larger and press Enter.")
    return drawn


def _listed(addresses: list[Address]) -> list[str]:
    return [f"  {address.ip} ({address.network})" for address in addresses]


def _failure_lines(failure: str) -> list[str]:
    title = "A request from the phone failed. "
    if failure in _KNOWN_CAUSES:
        return [title + _KNOWN_CAUSES[failure]]
    return [title + "Check that files can be saved in the storage folder.", _cause(failure)]


def _cause(text: str) -> str:
    return _KNOWN_CAUSES.get(text) or _printable(text.split("\n")[0])


def _printable(text: str) -> str:
    return "".join(letter if letter.isprintable() else "?" for letter in text)


def _cut(text: str, columns: int) -> tuple[str, int]:
    width = 0
    for i, letter in enumerate(text):
        size = 2 if unicodedata.east_asian_width(letter) in "WF" else 1
        if width + size > columns:
            return text[:i], width
        width += size
    return text, width


def _fail(*lines: str, code: int = 1) -> int:
    _write("\n".join(lines) + "\n", sys.stderr)
    return code


def _write(text: str, stream) -> None:
    if stream is None:
        return
    try:
        stream.write(text)
        stream.flush()
    except OSError:
        os.dup2(os.open(os.devnull, os.O_WRONLY), stream.fileno())


if __name__ == "__main__":
    sys.exit(main())
