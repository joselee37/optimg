import importlib.util
import os
import sys

if sys.version_info < (3, 11):
    raise SystemExit("optimg needs Python 3.11 or later. Get it at python.org.")

_packages = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "packages")
sys.path.insert(0, _packages)

for _name in ("zeroconf", "segno", "ecdsa", "ifaddr", "six"):
    _found = importlib.util.find_spec(_name)
    if not (_found and _found.origin and _found.origin.startswith(_packages + os.sep)):
        raise SystemExit("Can't load the packages optimg needs. Run python install.py in the pc folder.")
