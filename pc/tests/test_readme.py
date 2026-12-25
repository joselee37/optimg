import re
import shlex
import sys
from pathlib import Path

import pytest

from optimg import __main__ as cli

PC = Path(__file__).resolve().parents[1]
README = (PC.parent / "README.md").read_text(encoding="utf-8")
COMMANDS = sorted(set(re.findall(r"(?:^\s*|`)(python3? [^`\n]+)", README, re.MULTILINE)))


class Accepted(Exception):
    pass


def test_the_README_has_the_commands_to_install_and_to_start():
    assert any(command.startswith("python install.py") for command in COMMANDS)
    assert any(command.startswith("python -m optimg") for command in COMMANDS)


@pytest.mark.parametrize("command", COMMANDS)
def test_the_commands_of_the_README_work_in_the_pc_folder(command, monkeypatch, tmp_path):
    _, *arguments = shlex.split(command, posix=False)
    if arguments[0] != "-m":
        assert (PC / arguments[0]).is_file()
        assert arguments[1:] == []
        return
    _, module, *arguments = arguments
    assert (PC / module / "__main__.py").is_file()

    def stop():
        raise Accepted

    monkeypatch.setattr(cli, "_Keyboard", stop)
    monkeypatch.setattr(cli.system, "config_dir", lambda: tmp_path)
    monkeypatch.setattr(sys, "argv", [module, *arguments])
    with pytest.raises(Accepted):
        cli.main()
