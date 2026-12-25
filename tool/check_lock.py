#!/usr/bin/env python3
"""Fails when app/pubspec.lock is not what was committed.

    flutter pub get, in app/, and then
    tool/check_lock.py [the flutter program; the one on PATH by default]

The committed file is the one that the Flutter in tool/flutter.pin writes, and
with that one it has to be the same. The app for Intel Macs is built with an
older Flutter (tool/flutter-intel-mac.pin), which cannot take the file as it
is: it asks for another version of a test package, and has no use for a package
that only the newer one needs. That much may differ there, and no more: what
goes into the app is the same on both.
"""

import json
import pathlib
import re
import shutil
import subprocess
import sys

root = pathlib.Path(__file__).resolve().parent.parent
program = shutil.which(sys.argv[1] if len(sys.argv) > 1 else "flutter")
if program is None:
    sys.exit("Flutter not found: put it on PATH, or name its flutter program.")
sdk = pathlib.Path(program).resolve().parent.parent


def packages(lock):
    """Each package of a lock file, with its version and its SHA-256."""
    found = {}
    for block in re.split(r"^  (?=\S+:$)", lock.replace("\r\n", "\n"), flags=re.M)[1:]:
        name = block.split(":", 1)[0]
        kept = re.findall(r"^\s+(?:version|sha256|resolved-ref): (.+)$", block.split("\nsdks:")[0], re.M)
        found[name] = [value.strip('"') for value in kept]
    return found


def chosen_by_flutter():
    """The packages for which this Flutter takes one version and no other."""
    found = {}
    for part in ("flutter", "flutter_test"):
        text = (sdk / "packages" / part / "pubspec.yaml").read_text(encoding="utf-8")
        found.update(re.findall(r"^  (\w+): (\d[\w.+-]*)", text, re.M))
    return found


committed = packages(
    subprocess.run(
        ["git", "show", "HEAD:app/pubspec.lock"], cwd=root, check=True, capture_output=True, text=True, encoding="utf-8"
    ).stdout
)
now = packages((root / "app" / "pubspec.lock").read_text(encoding="utf-8"))
if not committed or not now:
    sys.exit("app/pubspec.lock names no packages.")
version = json.loads((sdk / "bin" / "cache" / "flutter.version.json").read_text(encoding="utf-8"))["frameworkVersion"]
pinned = re.search(r"^version=(.+)$", (root / "tool" / "flutter.pin").read_text(encoding="utf-8"), re.M)[1]
wrong = []
allowed = chosen_by_flutter() if version != pinned else {}
for name in sorted(committed.keys() | now.keys()):
    was, new = committed.get(name), now.get(name)
    if was == new or (new and allowed.get(name) in new) or (new is None and version != pinned):
        continue
    wrong.append(f"  {name}: {' '.join(was or ['not there'])} -> {' '.join(new or ['gone'])}")
if wrong:
    print("\n".join([f"With Flutter {version}, app/pubspec.lock is not what was committed:", *wrong]), file=sys.stderr)
    sys.exit(1)
print(f"Packages as locked (Flutter {version}).")
