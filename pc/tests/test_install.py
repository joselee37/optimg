import importlib.util
import os
import shutil
import subprocess
import sys
import types
import venv
from pathlib import Path
from types import SimpleNamespace

import pytest

PC = Path(__file__).resolve().parents[1]
COMPILED = {".pyd", ".dll", ".so", ".dylib"}
OLD_PYTHON = "optimg needs Python 3.11 or later. Get it at python.org."
NOT_INSTALLED = "Couldn't install the packages. Check your internet connection and run this again."
NO_PACKAGES = "Can't load the packages optimg needs. Run python install.py in the pc folder."

RECORD = """
import os, sys

def record(event, args):
    if event == "import" and args[1]:
        with open(os.environ["TEST_LOADED"], "a", encoding="utf-8") as out:
            out.write(args[1] + "\\n")

if "TEST_LOADED" in os.environ:
    open(os.environ["TEST_LOADED"], "a").close()
    sys.addaudithook(record)
"""


def run(*args, python=sys.executable, **env):
    return subprocess.run(
        [str(python), *map(str, args)],
        env=dict(os.environ, **env),
        capture_output=True,
        encoding="utf-8",
        errors="replace",
        timeout=600,
    )


def copy_pc(to):
    for name in ("install.py", "requirements.txt", "requirements-build.txt"):
        shutil.copy(PC / name, to)
    for name in ("optimg", "tests"):
        shutil.copytree(PC / name, to / name, ignore=shutil.ignore_patterns("__pycache__"))


def load_check_blocked():
    spec = importlib.util.spec_from_file_location("check_blocked", PC / "tests" / "check_blocked.py")
    check_blocked = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(check_blocked)
    return check_blocked


@pytest.fixture(scope="module")
def installation(tmp_path_factory):
    temp = tmp_path_factory.mktemp("설치 시험")
    pc = temp / "내 pc"
    pc.mkdir()
    copy_pc(pc)
    venv.create(temp / "python", with_pip=True)
    python = temp / "python" / ("Scripts/python.exe" if sys.platform == "win32" else "bin/python")
    found = run("-c", "import sysconfig; print(sysconfig.get_path('purelib'))", python=python, PYTHONIOENCODING="utf-8")
    site_packages = Path(found.stdout.strip())
    (site_packages / "record_loaded.py").write_text(RECORD, encoding="utf-8")
    (site_packages / "record_loaded.pth").write_text("import record_loaded\n")
    cython_used = temp / "cython-used"
    (site_packages / "Cython" / "Distutils").mkdir(parents=True)
    (site_packages / "Cython" / "__init__.py").write_text(f"open({ascii(str(cython_used))}, 'w').close()\n")
    (site_packages / "Cython" / "Distutils" / "__init__.py").touch()
    (site_packages / "Cython" / "Distutils" / "build_ext.py").write_text("build_ext = None\n")

    env = {"PIP_CACHE_DIR": str(temp / "pip-cache")}
    before = run(
        *("-m", "pip", "install", "--target", temp / "before", "--no-binary", "zeroconf", "zeroconf==0.154.1"),
        python=python,
        **env,
    )
    assert before.returncode == 0, before.stderr
    cython_used.unlink(missing_ok=True)
    loaded = temp / "loaded.txt"
    for _ in range(2):
        result = run(pc / "install.py", python=python, TEST_LOADED=str(loaded), **env)
        assert result.returncode == 0, result.stdout + result.stderr
    return SimpleNamespace(pc=pc, python=python, loaded=loaded, cython_used=cython_used)


@pytest.fixture
def installed(installation):
    return installation.pc


def test_installing_loads_neither_Cython_nor_compiled_files_that_are_not_part_of_Python(installation):
    loaded = installation.loaded.read_text(encoding="utf-8").splitlines()
    is_from_outside = load_check_blocked().is_from_outside_python
    assert [file for file in loaded if is_from_outside(file)] == []
    assert not installation.cython_used.exists()


def test_the_installed_packages_contain_no_compiled_files(installed):
    files = [p for p in (installed / "packages").rglob("*") if p.suffix in COMPILED]
    assert files == []


def test_installs_only_the_packages_used_to_run(installed):
    names = {p.name.split("-")[0] for p in (installed / "packages").glob("*.dist-info")}
    assert names == {"zeroconf", "segno", "ecdsa", "ifaddr", "six"}


def test_says_what_to_do_when_there_is_no_network_to_install_from(tmp_path):
    copy_pc(tmp_path)
    result = run(tmp_path / "install.py", PIP_NO_INDEX="1", PYTHONIOENCODING="utf-8")
    assert result.returncode == 1
    assert result.stderr.splitlines()[-1] == NOT_INSTALLED
    assert not (tmp_path / "packages").exists()


def test_installs_even_if_pip_is_configured_to_build_everything_from_source(tmp_path):
    copy_pc(tmp_path)
    result = run(tmp_path / "install.py", PIP_NO_BINARY=":all:")
    assert result.returncode == 0, result.stdout + result.stderr
    assert (tmp_path / "packages" / "zeroconf").exists()


@pytest.mark.parametrize("failing", ["requirements-build.txt", "requirements.txt"])
def test_a_failure_in_either_step_ends_with_the_exit_code_of_pip(tmp_path, failing):
    copy_pc(tmp_path)
    (tmp_path / "pip.py").write_text(f"import sys; sys.exit(3 if {failing!r} in sys.argv else 0)")
    result = run(tmp_path / "install.py", PYTHONIOENCODING="utf-8")
    assert result.returncode == 3
    assert result.stderr.strip() == NOT_INSTALLED


@pytest.mark.skipif(sys.platform != "win32", reason="only on Windows a moved folder keeps its old permissions")
def test_installed_files_inherit_the_permissions_of_the_pc_folder(tmp_path):
    icacls = os.path.join(os.environ["SystemRoot"], "System32", "icacls.exe")
    packages = tmp_path / "packages"
    package = packages / "zeroconf"

    def change(path, *arguments):
        subprocess.run([icacls, path, *arguments], capture_output=True, check=True)

    def are_inherited(path):
        output = subprocess.run([icacls, path], capture_output=True, check=True).stdout
        entries = [line for line in output.splitlines() if b":(" in line]
        assert entries
        return [b"(I)" in entry for entry in entries]

    copy_pc(tmp_path)
    package.mkdir(parents=True)
    (package / "__init__.py").touch()
    change(packages, "/grant", "*S-1-1-0:(OI)(CI)F")
    change(package, "/inheritance:r", "/grant:r", "*S-1-3-4:(OI)(CI)F")
    assert not all(are_inherited(package))

    (tmp_path / "pip.py").touch()
    result = run(tmp_path / "install.py", PYTHONIOENCODING="utf-8")
    assert result.returncode == 0, result.stdout + result.stderr
    assert all(are_inherited(package))
    assert all(are_inherited(package / "__init__.py"))
    assert not all(are_inherited(packages))


def test_failing_to_reset_the_permissions_is_reported_with_its_exit_code(tmp_path):
    copy_pc(tmp_path)
    code = (
        "import os, runpy, subprocess, sys, tempfile\n"
        "os.environ.setdefault('SystemRoot', 'C:/Windows')\n"
        "subprocess.call = lambda command, **options: 5 if 'icacls' in command[0] else 0\n"
        "sys.platform = 'win32'\n"
        "runpy.run_path(sys.argv[1], run_name='__main__')\n"
    )
    result = run("-c", code, tmp_path / "install.py", PYTHONIOENCODING="utf-8")
    assert result.returncode == 5
    assert result.stderr.strip() == (
        "Installed the packages, but couldn't reset their permissions. "
        "If optimg doesn't start, run python install.py again as an administrator."
    )


def test_importing_optimg_puts_the_packages_folder_first(installed):
    code = (
        "import sys; sys.path.append(sys.argv[1])\n"
        "import optimg\n"
        "print(sys.path[0])\n"
        "import zeroconf, segno, ecdsa, ifaddr, six\n"
        "for m in (zeroconf, segno, ecdsa, ifaddr, six): print(m.__file__)\n"
    )
    result = run("-I", "-X", "utf8", "-c", code, installed)
    assert result.returncode == 0, result.stderr
    first, *files = result.stdout.splitlines()
    packages = (installed / "packages").resolve()
    assert Path(first).resolve() == packages
    assert len(files) == 5
    assert all(Path(f).resolve().is_relative_to(packages) for f in files)


@pytest.mark.parametrize("missing", ["*", "zeroconf", "segno", "ecdsa", "ifaddr", "six.py"])
def test_a_missing_package_stops_the_start_with_how_to_install(tmp_path, installed, missing):
    pc = tmp_path / "pc"
    pc.mkdir()
    copy_pc(pc)
    shutil.copytree(installed / "packages", pc / "packages", ignore=shutil.ignore_patterns(missing))
    home = tmp_path / "home"
    result = subprocess.run(
        [sys.executable, "-m", "optimg"],
        cwd=pc,
        env={
            **os.environ,
            **dict.fromkeys(("HOME", "USERPROFILE", "APPDATA", "XDG_CONFIG_HOME"), str(home)),
            "PYTHONPATH": str(installed / "packages"),
            "PYTHONIOENCODING": "utf-8",
        },
        capture_output=True,
        encoding="utf-8",
        timeout=60,
    )
    assert (result.returncode, result.stdout, result.stderr.strip()) == (1, "", NO_PACKAGES)
    assert not home.exists()


@pytest.mark.parametrize("script", ["install.py", "optimg/__init__.py"])
def test_an_old_Python_is_reported_and_exits_with_1(tmp_path, script):
    copy_pc(tmp_path)
    code = "import runpy, sys; sys.version_info = (3, 10, 14); runpy.run_path(sys.argv[1], run_name='__main__')"
    result = run("-c", code, tmp_path / script, PYTHONIOENCODING="utf-8")
    assert result.returncode == 1
    assert result.stderr.strip() == OLD_PYTHON
    assert not (tmp_path / "packages").exists()


@pytest.mark.parametrize("encoding", ["cp949", "cp1252"])
def test_the_check_script_passes_after_installing(installed, encoding):
    result = run(installed / "tests" / "check_blocked.py", PYTHONIOENCODING=encoding)
    assert result.returncode == 0, result.stdout + result.stderr
    assert sum(line.startswith("OK ") for line in result.stdout.splitlines()) == 5
    assert result.stderr == ""
    assert "optimg" in result.stdout.splitlines()[-1]


@pytest.mark.parametrize("server_is_blocked", [True, False])
def test_the_check_script_shows_the_reason_whichever_side_is_blocked_and_exits_with_1(installed, server_is_blocked):
    code = (
        "import runpy, ssl, sys\n"
        "real = ssl.SSLContext.wrap_socket\n"
        "def wrap_socket(self, sock, server_side=False, **options):\n"
        f"    if server_side == {server_is_blocked}: raise OSError('blocked by policy')\n"
        "    return real(self, sock, server_side, **options)\n"
        "ssl.SSLContext.wrap_socket = wrap_socket\n"
        "runpy.run_path(sys.argv[1], run_name='__main__')\n"
    )
    result = run("-c", code, installed / "tests" / "check_blocked.py", PYTHONIOENCODING="utf-8")
    assert result.returncode == 1
    [error] = [line for line in result.stdout.splitlines() if line.startswith("FAILED connect over TLS: ")]
    assert "OSError('blocked by policy')" in error
    *_, last = result.stdout.splitlines()
    assert last.startswith("Result: something failed.") and "Windows blocked it" in last
    assert result.stderr == ""


def test_finds_compiled_files_that_are_not_part_of_Python(tmp_path, monkeypatch):
    check_blocked = load_check_blocked()
    base = Path(sys.base_prefix)
    paths = {
        "outside": tmp_path / "a.pyd",
        "installed_by_others": base / "Lib" / "site-packages" / "b.pyd",
        "own": base / "DLLs" / "c.pyd",
        "source": tmp_path / "d.py",
    }
    for name, path in paths.items():
        module = types.ModuleType(name)
        module.__file__ = str(path)
        monkeypatch.setitem(sys.modules, "fake_" + name, module)
    found = check_blocked.compiled_outside_python()
    assert str(paths["outside"]) in found
    assert str(paths["installed_by_others"]) in found
    assert str(paths["own"]) not in found
    assert str(paths["source"]) not in found
