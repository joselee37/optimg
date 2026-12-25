import json
import os
import re
import shutil
import signal
import socket
import subprocess
import sys
import time
from contextlib import contextmanager
from dataclasses import replace
from pathlib import Path
from types import SimpleNamespace

import pytest
from phone import Phone, ask_pairing
from test_server import eventually, read_reply

from optimg import __main__ as cli
from optimg.__main__ import Screen
from optimg.host import Broken, FolderMissing, FolderUnusable, RecordsMissing, Running
from optimg.protocol import PairingInfo
from optimg.system import Address

PC = Path(__file__).resolve().parents[1]
WIFI = Address("192.168.0.5", "Wi-Fi")
CABLE = Address("10.0.0.7", "Ethernet")

START = 30

not_on_windows = pytest.mark.skipif(
    sys.platform == "win32", reason="needs chmod to take permissions away, or a start without standard input"
)

QUIET = """
import json, os, runpy
from optimg.host import Host
from optimg.system import Address
addresses = [Address(*address) for address in json.loads(os.environ["TEST_ADDRESSES"])]
Host.__init__.__kwdefaults__.update(
    port=0, check_interval=0.1, list_addresses=lambda: addresses, advertise=lambda *_: lambda: None
)
if "TEST_BREAK" in os.environ:
    from optimg.store import PhotoStore

    exists_at = PhotoStore.exists_at

    def breaking(root):
        if os.path.exists(os.environ["TEST_BREAK"]):
            raise ValueError("test")
        return exists_at(root)

    PhotoStore.exists_at = staticmethod(breaking)
runpy.run_module("optimg", run_name="__main__", alter_sys=True)
"""


class Program:
    def __init__(self, process, log, encoding):
        self.process = process
        self._log = log
        self._encoding = encoding

    @property
    def output(self):
        return self._log.read_bytes().decode(self._encoding, "replace").replace("\r\n", "\n")

    def wait_for(self, text):
        eventually(lambda: text in self.output or self.process.poll() is not None, START)
        assert text in self.output

    def codes(self):
        return re.findall(r"optimg://pair\?\S*&port=(\d+)\S*&code=(\S+)", self.output)

    def pairing(self, shown=1):
        eventually(lambda: len(self.codes()) >= shown or self.process.poll() is not None, START)
        port, code = self.codes()[shown - 1]
        return int(port), code

    def type(self, text):
        self.process.stdin.write(text.encode(self._encoding))
        self.process.stdin.flush()

    def press_ctrl_c(self):
        self.process.send_signal(signal.CTRL_BREAK_EVENT if sys.platform == "win32" else signal.SIGINT)

    def end(self, timeout=START):
        code = self.process.wait(timeout)
        assert "Traceback" not in self.output
        return code

    def kill(self):
        self.process.kill()
        self.process.wait()
        if self.process.stdin:
            self.process.stdin.close()


class Pc:
    def __init__(self, temp):
        self.temp = temp
        self.photos = temp / "photos"
        self.home = temp / "home"
        self.config = {
            "win32": self.home / "today.superb/optimg",
            "darwin": self.home / "Library/Application Support/optimg",
        }.get(sys.platform, self.home / "optimg")
        self.programs = []

    def run(self, *args, addresses=(WIFI,), encoding="cp949", quiet=True, env=None, **options):
        env = {
            **os.environ,
            "HOME": str(self.home),
            "USERPROFILE": str(self.home),
            "APPDATA": str(self.home),
            "XDG_CONFIG_HOME": str(self.home),
            "PYTHONIOENCODING": encoding,
            "PYTHONPATH": str(PC),
            "TEST_ADDRESSES": json.dumps(addresses),
            **(env or {}),
        }
        how = ["-c", QUIET] if quiet else ["-m", "optimg"]
        log = self.temp / f"output-{len(self.programs)}.txt"
        with open(log, "wb") as out:
            options = {"cwd": PC, "stdin": subprocess.PIPE, "stdout": out, "stderr": subprocess.STDOUT, **options}
            if sys.platform == "win32":
                options["creationflags"] = subprocess.CREATE_NEW_PROCESS_GROUP
            process = subprocess.Popen([sys.executable, *how, *map(str, args)], env=env, **options)
        self.programs.append(Program(process, log, encoding))
        return self.programs[-1]

    def remembered(self):
        return (self.config / "folder.txt").read_text(encoding="utf-8")

    def saved(self):
        return sorted(path.name for path in self.photos.glob("*/*/*/*"))

    def receiving(self):
        return os.listdir(self.photos / ".optimg/tmp")


@pytest.fixture
def pc(tmp_path):
    temp = tmp_path / "漢字 2026"
    temp.mkdir()
    pc = Pc(temp)
    yield pc
    for program in pc.programs:
        program.kill()


def test_first_start_without_a_folder_says_how_to_give_one_and_exits_with_2(pc):
    program = pc.run(quiet=False)
    assert program.end() == 2
    assert "Choose a storage folder for your originals:" in program.output
    assert "python -m optimg <storage folder>" in program.output


def test_unknown_arguments_show_the_usage_and_exit_with_2(pc):
    program = pc.run(pc.photos, "--port", "1", quiet=False)
    assert program.end() == 2
    assert program.output.startswith("usage: python -m optimg")
    assert not pc.home.exists() and not pc.photos.exists()


def test_shows_the_folder_and_the_QR_code_and_the_folder_can_be_left_out_next_time(pc):
    first = pc.run(pc.photos)
    port, code = first.pairing()
    assert "Keep this window open while your phone sends photos." in first.output
    assert f"Storage folder: {pc.photos}" in first.output
    phone = Phone(port, code)
    first.press_ctrl_c()
    assert first.end() == 0

    again = pc.run()
    phone.port, _ = again.pairing()
    assert f"Storage folder: {pc.photos}" in again.output
    assert phone.send("IMG_1.HEIC") == 204


def test_a_relative_path_means_the_same_folder_next_time_wherever_it_is_run(pc):
    pc.run("photos", cwd=pc.temp).pairing()
    assert os.path.isabs(pc.remembered())
    assert os.path.samefile(pc.remembered(), pc.photos)


def test_a_tilde_is_the_user_folder(pc):
    pc.run("~/Café", cwd=pc.temp).pairing()
    assert os.path.samefile(pc.remembered(), pc.home / "Café")


@pytest.mark.parametrize("folder", ["", " "])
def test_a_blank_folder_shows_the_usage_and_exits_with_2(pc, folder):
    program = pc.run(folder, cwd=pc.temp)
    assert program.end() == 2
    assert "usage: python -m optimg" in program.output
    assert not pc.home.exists() and not (pc.temp / ".optimg").exists()


@pytest.mark.skipif(sys.platform != "win32", reason="only Windows passes it on like this")
def test_a_quoted_folder_ending_in_a_backslash_is_that_folder_on_Windows(pc):
    pc.run(f'{pc.photos}"').pairing()
    assert os.path.samefile(pc.remembered(), pc.photos)


def test_a_trailing_quote_is_removed_only_on_Windows(monkeypatch, tmp_path):
    typed = f'{tmp_path}"'
    monkeypatch.setattr(sys, "platform", "win32")
    assert cli._folder_in(typed) == str(tmp_path)
    monkeypatch.setattr(sys, "platform", "linux")
    assert cli._folder_in(typed) == typed


def test_says_that_it_is_already_running_and_exits_with_1(pc):
    first = pc.run(pc.photos)
    port, code = first.pairing()
    second = pc.run(pc.photos)
    assert second.end() == 1
    assert "optimg is already running in another window." in second.output
    assert Phone(port, code).send("IMG_1.HEIC") == 204


@contextmanager
def locked_by_dart(folder, lock):
    dart = shutil.which("dart")
    if not dart:
        pytest.skip("dart is not in the PATH")
    script = folder / "lock.dart"
    script.write_text(
        """
import 'dart:io';
Future<void> main(List<String> args) async {
  final file = await File(args.single).open(mode: FileMode.append);
  await file.lock();
  stdout.writeln('locked');
  await stdin.drain<void>();
}
""",
        encoding="utf-8",
    )
    holder = subprocess.Popen([dart, script, lock], cwd=PC, stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    try:
        assert holder.stdout.readline().strip() == b"locked"
        yield
    finally:
        holder.communicate()


def test_exits_with_1_while_the_Flutter_program_is_running(pc):
    pc.config.mkdir(parents=True)
    with locked_by_dart(pc.temp, pc.config / "lock"):
        program = pc.run(pc.photos)
        assert program.end() == 1
        assert "optimg is already running in another window." in program.output
        assert not pc.photos.exists()
        assert os.listdir(pc.config) == ["lock"]


def test_a_damaged_server_json_is_named_with_what_to_do_and_left_as_it_is(pc):
    pc.config.mkdir(parents=True)
    file = pc.config / "server.json"
    file.write_text("{")
    program = pc.run(pc.photos)
    assert program.end() == 1
    assert "Can't read this settings file:" in program.output
    assert str(file) in program.output
    assert "You'll then have to connect your phone again." in program.output
    assert file.read_text() == "{"
    assert not pc.photos.exists()


def test_a_damaged_folder_txt_does_not_ask_to_connect_the_phone_again(pc):
    pc.config.mkdir(parents=True)
    (pc.config / "folder.txt").write_bytes(b"\xff")
    program = pc.run(pc.photos)
    assert program.end() == 1
    assert str(pc.config / "folder.txt") in program.output
    assert "run optimg again with the storage folder you used before." in program.output
    assert "connect your phone again" not in program.output


def test_a_settings_folder_that_cannot_be_written_is_not_called_damaged(pc):
    pc.config.parent.mkdir(parents=True)
    pc.config.touch()
    program = pc.run(pc.photos)
    assert program.end() == 1
    assert "Check that files can be saved there" in program.output
    assert str(pc.config) in program.output
    assert "Move it" not in program.output


def test_says_that_files_cannot_be_saved_in_the_folder_and_exits_with_1(pc):
    pc.photos.touch()
    program = pc.run(pc.photos)
    assert program.end() == 1
    assert "Can't save files in this folder. Choose another one." in program.output
    assert not (pc.config / "folder.txt").exists()


def test_names_the_settings_folder_when_the_storage_folder_cannot_be_remembered(pc):
    (pc.config / "folder.txt.tmp").mkdir(parents=True)
    program = pc.run(pc.photos)
    assert program.end() == 1
    assert str(pc.config) in program.output
    assert "Check that files can be saved there" in program.output
    assert "Can't save files in this folder" not in program.output


def test_warns_about_a_storage_folder_in_OneDrive_but_goes_on(pc):
    program = pc.run(pc.temp / "OneDrive - Company" / "photos")
    program.pairing()
    assert "can remove files from this PC" in program.output


@pytest.fixture
def used_pc(pc):
    program = pc.run(pc.photos)
    program.pairing()
    program.press_ctrl_c()
    assert program.end() == 0
    return pc


QUESTION = "Change the storage folder? [y/N]"


@pytest.mark.parametrize("answer", ["n\n", "ㅜ\n", "\n", None])
def test_asks_before_leaving_originals_behind_and_changes_nothing_after_a_no(used_pc, answer):
    other = used_pc.temp / "other"
    program = used_pc.run(other)
    program.wait_for(QUESTION)
    assert "has the only originals" in program.output
    assert str(used_pc.photos) in program.output
    if answer is None:
        program.process.stdin.close()
    else:
        program.type(answer)
    assert program.end() == 1
    assert "To keep using the old storage folder, run python -m optimg without a folder." in program.output
    assert not other.exists()
    assert used_pc.remembered() == str(used_pc.photos)


@pytest.mark.parametrize(("answer", "encoding"), [("y", "utf-8"), ("Y", "cp949"), ("ㅛ", "cp949"), ("ㅛ", "utf-8")])
def test_changes_the_folder_after_a_yes_even_if_originals_stay_behind(used_pc, answer, encoding):
    program = used_pc.run(used_pc.temp / "other", encoding=encoding)
    program.wait_for(QUESTION)
    program.type(answer + "\n")
    program.wait_for("To connect a new phone")
    assert used_pc.remembered() == str(used_pc.temp / "other")


def test_asks_again_after_an_unknown_answer(used_pc):
    program = used_pc.run(used_pc.temp / "other")
    program.wait_for(QUESTION)
    program.type("what?\n")
    program.wait_for("Type y or n and press Enter.")
    assert program.process.poll() is None
    assert used_pc.remembered() == str(used_pc.photos)
    program.type("y\n")
    program.pairing()
    assert used_pc.remembered() == str(used_pc.temp / "other")


def test_CtrlC_at_the_question_changes_nothing_and_exits_with_0(used_pc):
    program = used_pc.run(used_pc.temp / "other")
    program.wait_for(QUESTION)
    program.press_ctrl_c()
    assert program.end() == 0
    assert used_pc.remembered() == str(used_pc.photos)


def test_does_not_ask_when_changing_to_the_moved_folder(used_pc):
    moved = used_pc.temp / "moved"
    used_pc.photos.rename(moved)
    program = used_pc.run(moved)
    program.pairing()
    assert QUESTION not in program.output


def test_the_known_folder_given_again_is_not_created_when_missing_but_waited_for(used_pc):
    away = used_pc.photos.rename(used_pc.temp / "away")
    program = used_pc.run(used_pc.photos)
    program.wait_for("Can't find the storage folder.")
    assert "If it's on an external disk, connect the disk." in program.output
    assert not used_pc.photos.exists()
    away.rename(used_pc.photos)
    program.pairing()


def test_several_addresses_are_listed_with_how_to_choose_one(pc):
    program = pc.run(pc.photos, addresses=[WIFI, CABLE])
    program.wait_for("host=192.168.0.5&")
    program.wait_for("--address")
    assert "192.168.0.5 (Wi-Fi)" in program.output
    assert "10.0.0.7 (Ethernet)" in program.output


def test_the_chosen_address_is_in_the_QR_code(pc):
    program = pc.run(pc.photos, "--address", CABLE.ip, addresses=[WIFI, CABLE])
    program.wait_for("host=10.0.0.7&")


@pytest.mark.parametrize("addresses", [[WIFI, CABLE], []])
def test_an_address_this_PC_lacks_shows_the_list_changes_nothing_and_exits_with_2(pc, addresses):
    program = pc.run(pc.photos, "--address", "192.168.0.99", addresses=addresses)
    assert program.end() == 2
    assert "192.168.0.99" in program.output
    for address in addresses:
        assert f"{address.ip} ({address.network})" in program.output
    if not addresses:
        assert "Connect this PC to Wi-Fi or a wired network." in program.output
    assert not pc.photos.exists()
    assert not (pc.config / "folder.txt").exists()


def test_shows_the_connected_phone_and_a_new_QR_code(pc):
    program = pc.run(pc.photos)
    Phone(*program.pairing(), "거실 iPhone")
    program.wait_for("Phone connected: 거실 iPhone")
    Phone(*program.pairing(shown=2), "iPad")
    program.wait_for("Phone connected: iPad")


def test_Enter_shows_a_new_QR_code_and_the_old_code_is_refused(pc):
    program = pc.run(pc.photos)
    old = program.pairing()
    program.type("\n")
    new = program.pairing(shown=2)
    assert ask_pairing(*old)[0] == 403
    Phone(*new)


@not_on_windows
def test_a_failed_connection_shows_the_reason_and_a_new_QR_code(pc):
    program = pc.run(pc.photos)
    spent = program.pairing()
    pc.photos.chmod(0o300)
    try:
        assert ask_pairing(*spent)[0] == 500
    finally:
        pc.photos.chmod(0o700)
    new = program.pairing(shown=2)
    assert "A request from the phone failed." in program.output
    assert "PermissionError" in program.output
    Phone(*new)


def without_stdin(args):
    return ["sh", "-c", 'exec "$@" <&-', "sh", *args]


@pytest.mark.parametrize("closed", [False, pytest.param(True, marks=not_on_windows)])
def test_keeps_receiving_when_standard_input_is_closed(pc, monkeypatch, closed):
    if closed:
        start = subprocess.Popen
        monkeypatch.setattr(subprocess, "Popen", lambda args, **options: start(without_stdin(args), **options))
    program = pc.run(pc.photos, stdin=subprocess.DEVNULL)
    assert Phone(*program.pairing()).send("IMG_1.HEIC") == 204
    program.press_ctrl_c()
    assert program.end() == 0


def test_standard_input_closing_while_receiving_is_not_taken_for_Enter(pc):
    program = pc.run(pc.photos)
    pairing = program.pairing()
    program.process.stdin.close()
    time.sleep(0.5)
    assert len(program.codes()) == 1
    assert Phone(*pairing).send("IMG_1.HEIC") == 204


def test_output_to_a_cp949_file_does_not_stop_it(pc):
    program = pc.run(pc.photos, encoding="cp949")
    phone = Phone(*program.pairing(), "📱 iPhone")
    assert phone.send("📷\n.HEIC") == 204
    program.wait_for("last: ??.HEIC")
    assert "Phone connected: ? iPhone" in program.output
    program.press_ctrl_c()
    assert program.end() == 0


@pytest.mark.parametrize("encoding", ["utf-8", "ascii", "big5", "cp950", "gbk"])
def test_output_in_another_encoding_does_not_stop_it(pc, encoding):
    program = pc.run(pc.photos, encoding=encoding)
    program.wait_for("█" if encoding == "utf-8" else "optimg://pair?")
    program.press_ctrl_c()
    assert program.end() == 0


def test_keeps_receiving_when_the_reader_of_the_output_is_gone_and_exits_with_0(pc):
    program = pc.run(pc.photos, stdout=subprocess.PIPE)
    received = b""
    while b"code=" not in received:
        line = program.process.stdout.readline()
        assert line, "ended without showing a QR code"
        received += line
    port, code = re.search(rb"&port=(\d+)\S*&code=(\S+)", received).groups()
    program.process.stdout.close()
    phone = Phone(int(port), code.decode())
    assert phone.send("IMG_1.HEIC") == 204
    time.sleep(0.5)
    assert phone.send("IMG_2.HEIC") == 204
    program.press_ctrl_c()
    assert program.end() == 0


def test_CtrlC_finishes_the_current_file_refuses_new_requests_and_exits_with_0(pc):
    program = pc.run(pc.photos)
    phone = Phone(*program.pairing())
    with phone.sending(b"12") as upload:
        upload.sendall(b"1")
        eventually(pc.receiving)
        program.press_ctrl_c()
        eventually(lambda: not is_listening(phone.port))
        assert program.process.poll() is None
        upload.sendall(b"2")
        assert read_reply(upload) == 204
    assert program.end() == 0
    assert pc.saved() == ["IMG_1.HEIC"]
    assert pc.receiving() == []


def is_listening(port):
    try:
        socket.create_connection(("127.0.0.1", port), timeout=2).close()
        return True
    except OSError:
        return False


def test_a_stalled_transfer_gets_5_seconds_after_CtrlC_and_leaves_no_temporary_file(pc):
    program = pc.run(pc.photos)
    phone = Phone(*program.pairing())
    with phone.sending(b"12") as upload:
        upload.sendall(b"1")
        eventually(pc.receiving)
        started = time.monotonic()
        program.press_ctrl_c()
        assert program.end() == 0
        assert 4 < time.monotonic() - started < 10
    assert "Waiting a few seconds for files that are still arriving." in program.output
    assert pc.saved() == pc.receiving() == []


def test_a_second_CtrlC_ends_it_without_waiting(pc):
    program = pc.run(pc.photos)
    phone = Phone(*program.pairing())
    with phone.sending(b"12") as upload:
        upload.sendall(b"1")
        eventually(pc.receiving)
        program.press_ctrl_c()
        program.wait_for("Press Ctrl+C again to stop now.")
        program.press_ctrl_c()
        program.end(timeout=3)


def test_says_that_an_unexpected_error_stopped_it_and_exits_with_1(pc):
    program = pc.run(pc.photos, env={"TEST_BREAK": str(pc.temp / "break")})
    port, _ = program.pairing()
    (pc.temp / "break").touch()
    assert program.end() == 1
    assert "An unexpected error stopped optimg." in program.output
    assert "ValueError" in program.output
    assert not is_listening(port)


def test_loads_no_compiled_file_that_is_not_part_of_Python():
    code = (
        "import sys; sys.path.insert(0, 'tests'); import optimg.__main__, zeroconf, ifaddr, ecdsa;"
        "from check_blocked import compiled_outside_python; print(compiled_outside_python())"
    )
    result = subprocess.run([sys.executable, "-c", code], cwd=PC, capture_output=True, text=True)
    assert result.stdout.strip() == "[]", result.stderr


def pairing_with(code):
    return PairingInfo("p" * 22, "192.168.100.100", 41800, "a" * 64, code.ljust(22, "c"))


def running(**changes):
    return Running(
        **{
            "folder": "/Volumes/Photos/optimg",
            "pairing": pairing_with("first"),
            "addresses": [WIFI],
            "advertised": True,
            "saved_count": 0,
            "last_file": None,
            "failure": None,
            "renewed_by_failure": 0,
            "paired": (),
            **changes,
        }
    )


@pytest.fixture
def shown(capsys):
    screen = Screen()

    def show(*states):
        for state in states:
            capsys.readouterr()
            screen.show(state)
        return capsys.readouterr().out

    return show


def test_draws_the_QR_code_and_says_how_to_get_a_new_one_and_how_to_quit(shown):
    import io

    import segno

    drawn = io.StringIO()
    segno.make_qr(running().pairing.to_qr()).terminal(drawn, compact=True)
    text = shown(running())
    assert drawn.getvalue() in text
    assert "To connect a new phone, scan this QR code in the optimg app." in text
    assert "Enter" in text and "Ctrl+C" in text


def test_writes_nothing_when_nothing_changed(shown):
    assert shown(running(), running()) == ""
    assert shown(None) == ""


def test_does_not_ask_to_choose_when_there_is_one_address(shown):
    text = shown(running())
    assert WIFI.ip not in text and "--address" not in text and "This QR code uses" not in text


def test_without_an_address_asks_for_a_network_instead_of_showing_a_QR_code(shown):
    text = shown(running(pairing=None, addresses=[], advertised=False))
    assert "Connect this PC to Wi-Fi or a wired network to see the QR code." in text
    assert "█" not in text and "may not find" not in text


def test_says_so_when_announcing_fails_after_a_start_without_a_network(shown):
    offline = running(pairing=None, addresses=[], advertised=None)
    announcing = running(advertised=None)
    assert "may not find" not in shown(offline, announcing)
    assert "may not find" in shown(running(advertised=False))
    assert shown(running(advertised=False)) == ""


def test_a_changed_order_of_addresses_is_not_shown(shown):
    assert shown(running(addresses=[WIFI, CABLE]), running(addresses=[CABLE, WIFI])) == ""


def test_an_address_that_appears_later_is_listed_with_how_to_choose_one(shown):
    text = shown(running(), running(addresses=[WIFI, CABLE]))
    assert "--address" in text and "10.0.0.7 (Ethernet)" in text and "█" in text


def test_a_connection_failing_again_for_the_same_reason_shows_the_reason_again(shown):
    def failed(times):
        return running(failure="OSError: x", renewed_by_failure=times, pairing=pairing_with(f"code{times}"))

    text = shown(running(), failed(1), failed(2))
    assert "OSError: x" in text and "█" in text and "The reason is above" in text


@pytest.mark.parametrize(
    "changes",
    [
        {"pairing": pairing_with("second")},
        {"addresses": [WIFI, CABLE]},
        {"advertised": False},
        {"pairing": None, "addresses": [], "advertised": None},
    ],
    ids=["Enter", "address", "announcing failed", "no network"],
)
def test_a_failure_already_shown_is_not_repeated_with_the_next_QR_code(shown, changes):
    failed = running(failure="OSError: x")
    text = shown(failed, replace(failed, **changes))
    assert text and "request from the phone failed" not in text
    text = shown(FolderMissing("/Photos"), failed)
    assert "█" in text and "request from the phone failed" not in text


def test_does_not_point_to_the_reason_above_when_there_is_no_QR_code(shown):
    text = shown(running(), running(pairing=None, addresses=[], failure="OSError: x"))
    assert text.count("request from the phone failed") == 1 and "The reason is" not in text


def test_points_to_the_reason_correctly_when_the_QR_code_is_shown_as_text(terminal):
    terminal.encoding = "cp949"
    screen = Screen()
    screen.show(running())
    terminal.written = ""
    screen.show(running(failure="OSError: x", renewed_by_failure=1, pairing=pairing_with("second")))
    above, last = terminal.written.split("\r")
    assert "optimg://pair?" in above and "OSError: x" in above
    assert last == "A request from the phone failed. The reason is above."


@pytest.fixture
def terminal(monkeypatch):
    terminal = SimpleNamespace(
        written="", size=os.terminal_size((120, 30)), flush=lambda: None, isatty=lambda: True, encoding="utf-8"
    )

    def write(text):
        terminal.written += text

    terminal.write = write
    monkeypatch.setattr(cli, "sys", SimpleNamespace(stdout=terminal, platform=sys.platform))
    monkeypatch.setattr(shutil, "get_terminal_size", lambda: terminal.size)
    return terminal


ADDRESSES = [WIFI, CABLE, Address("172.20.0.1", "vEthernet")]


@pytest.mark.parametrize("addresses", [ADDRESSES[:1], ADDRESSES])
def test_the_QR_code_fits_in_a_window_of_30_lines(terminal, addresses):
    Screen().show(running(addresses=addresses, failure="OSError: x", advertised=False, paired=("iPhone",)))
    lines = terminal.written.split("\n")
    top = next(i for i, line in enumerate(lines) if "█" in line)
    assert len(lines) - top == 30
    assert "too small" not in terminal.written


@pytest.mark.parametrize("addresses", [ADDRESSES[:1], ADDRESSES])
def test_a_window_too_small_for_the_QR_code_is_mentioned_below_it(terminal, addresses):
    terminal.size = os.terminal_size((80, 24))
    Screen().show(running(addresses=addresses))
    below = terminal.written.rstrip("\n").split("\n")[-1]
    assert below == "This window is too small for the QR code. Make it larger and press Enter."


def test_connections_and_failures_are_also_shown_below_the_QR_code(terminal):
    screen = Screen()
    screen.show(running(paired=("iPhone",)))
    assert terminal.written.split("\r")[-1] == "Phone connected: iPhone"
    screen.show(running(paired=("iPhone",), pairing=pairing_with("second"), failure="OSError: x"))
    last = terminal.written.split("\r")[-1]
    assert last.rstrip(" ") == "A request from the phone failed. The reason is above."


@pytest.mark.parametrize(
    ("platform", "mine", "other"),
    [("darwin", "Local Network", "restart the PC"), ("win32", "restart the PC", "Local Network")],
)
def test_says_what_can_be_done_on_this_computer_when_announcing_fails(shown, monkeypatch, platform, mine, other):
    monkeypatch.setattr(sys, "platform", platform)
    assert "may not find" not in shown(running())
    text = shown(running(advertised=False))
    assert mine in text and other not in text
    assert text.index(mine) < text.index("█")


def test_shows_the_number_of_received_files_and_the_last_one(shown):
    assert shown(running(), running(saved_count=12, last_file="IMG_1.HEIC")) == "12 files received, last: IMG_1.HEIC\n"


def test_the_number_of_received_files_changes_in_place_in_a_terminal(terminal):
    terminal.size = os.terminal_size((40, 50))
    screen = Screen()
    screen.show(running())
    terminal.written = ""
    screen.show(running(saved_count=1, last_file="아주 긴 이름의 사진 파일.HEIC"))
    screen.show(running(saved_count=2, last_file="b.HEIC"))
    first, second = terminal.written.split("\r")[1:]
    assert first == "1 file received, last: 아주 긴 이름의 "
    assert second.rstrip(" ") == "2 files received, last: b.HEIC"
    assert len(second) - len(second.rstrip(" ")) >= 6
    terminal.written = ""
    screen.show(running(saved_count=2, last_file="b.HEIC", failure="OSError: x"))
    assert terminal.written.startswith("\n")


def test_shows_the_first_line_of_the_reason_without_blaming_a_file(shown):
    text = shown(running(), running(failure="Permission denied\nthe SQL that ran"))
    title = "A request from the phone failed. Check that files can be saved in the storage folder."
    assert text == f"\n{title}\nPermission denied\n"


def test_a_failure_is_shown_once_and_again_when_it_returns_after_a_saved_file(shown):
    failed = running(failure="OSError: x")
    shown(running(), failed)
    assert "request from the phone failed" not in shown(running(failure="OSError: x", saved_count=1, last_file="a"))
    assert "request from the phone failed" in shown(running(saved_count=2, last_file="b"), failed)


@pytest.mark.parametrize(
    ("failure", "expected"),
    [("DiskFull", "The disk is full."), ("StoreMissing", "Can't find the storage folder.")],
)
def test_errors_known_only_by_name_are_shown_as_sentences(shown, failure, expected):
    text = shown(running(failure=failure))
    assert expected in text and failure not in text


def test_shows_the_path_of_a_missing_folder_and_what_to_do(shown):
    text = shown(FolderMissing("/Volumes/External"))
    assert "/Volumes/External" in text and "external disk" in text and "run optimg again" in text


def test_a_folder_without_records_is_not_called_missing(shown):
    text = shown(RecordsMissing("/Photos"))
    assert "/Photos" in text and ".optimg folder" in text and "another folder" in text
    assert "Can't find" not in text


def test_shows_the_reason_of_an_error_that_stops_it(shown):
    text = shown(running(), Broken("ValueError: x"))
    assert "An unexpected error stopped optimg." in text and "ValueError: x" in text and "Run it again." in text


def test_shows_the_reason_why_a_folder_cannot_be_opened(shown):
    text = shown(FolderUnusable("/Volumes/External", "No permission\nthe SQL that ran"))
    assert "/Volumes/External" in text and "No permission" in text and "SQL" not in text
    assert ".optimg folder is damaged" in text and "keep this one" in text


def test_shows_that_it_receives_again_when_the_folder_is_back(shown):
    text = shown(running(), FolderMissing("/Volumes/Photos/optimg"), running())
    assert "Storage folder: /Volumes/Photos/optimg" in text and "█" in text


def test_names_sent_by_the_phone_cannot_control_the_screen(shown):
    text = shown(running(paired=("\x1b[2Jphone\r",), saved_count=1, last_file="a\nb"))
    assert "\x1b" not in text and "\r" not in text
    assert "?[2Jphone?" in text and "a?b" in text
