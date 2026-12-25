import os
import subprocess
import sys
import tempfile

if sys.version_info < (3, 11):
    raise SystemExit("optimg needs Python 3.11 or later. Get it at python.org.")

folder = os.path.dirname(os.path.abspath(__file__))


def install(*arguments, **environment):
    return subprocess.call(
        [sys.executable, "-m", "pip", "install", "--only-binary", ":all:"] + list(arguments),
        cwd=folder,
        env=dict(os.environ, **environment),
    )


with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as build_tools:
    open(os.path.join(build_tools, "Cython.py"), "w").close()
    code = install("--target", build_tools, "-r", "requirements-build.txt") or install(
        "--upgrade",
        "--target",
        "packages",
        "--no-cache-dir",
        "--no-build-isolation",
        "--no-binary",
        "zeroconf",
        "-r",
        "requirements.txt",
        SKIP_CYTHON="1",
        PYTHONPATH=build_tools,
    )
if code:
    sys.stderr.write("Couldn't install the packages. Check your internet connection and run this again.\n")
elif sys.platform == "win32":
    icacls = os.path.join(os.environ["SystemRoot"], "System32", "icacls.exe")
    code = subprocess.call([icacls, os.path.join("packages", "*"), "/reset", "/T", "/Q"], cwd=folder)
    if code:
        sys.stderr.write(
            "Installed the packages, but couldn't reset their permissions. "
            "If optimg doesn't start, run python install.py again as an administrator.\n"
        )
sys.exit(code)
