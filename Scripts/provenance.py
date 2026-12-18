"""Independent local evidence for one clean native build. Never shipped in the app."""
from pathlib import Path
import hashlib
import json
import platform
import plistlib
import re
import subprocess
import sys

resources = Path("Resources/LocalSpeech")
native = resources/"native"

def digest(file):
    return hashlib.sha256(file.read_bytes()).hexdigest()

def inventory(commit, mode, snapshot):
    if not re.fullmatch("[a-f0-9]{40}", commit) or not re.fullmatch("[a-f0-9]{64}", snapshot):
        raise ValueError("Invalid source identity")
    if mode not in ("release", "candidate"):
        raise ValueError("Unknown build scope")
    info = plistlib.loads(Path("Info.plist").read_bytes())
    manifest = (resources/"voicebox-requirements.txt").read_text()
    version, source = re.search(r"^pyopenjtalk==([^ ]+) --hash=sha256:([0-9a-f]{64})$", manifest, re.M).groups()
    wheel, = native.glob("*.whl")
    if wheel.is_symlink() or not wheel.match(f"pyopenjtalk-{version}-cp312-cp312-macosx_*_arm64.whl"):
        raise ValueError("Unexpected native dependency")
    inputs = [*sorted(resources.glob("*requirements.txt")), resources/"voicebox-0.7.2.patch",
              resources/"read-text-local.sh", resources/"portable-python.sh", resources/"defer-imports.py",
              resources/"runtime-check.py", resources/"runtime_guards.py", resources/"managed.py",
              Path("Resources/mlx-model-cache.py"),
              Path("Scripts/build-python-security.sh"), Path("Tests/python_security.py"),
              Path("Scripts/build-voice-wheel.sh"), Path("Scripts/package.sh"), Path("Scripts/provenance.py")]
    return dict(commit=commit, mode=mode, snapshotSHA256=snapshot, version=info["CFBundleShortVersionString"],
                build=info["CFBundleVersion"], python=platform.python_version(),
                xcode=subprocess.check_output(["/usr/bin/xcodebuild", "-version"], text=True).strip(),
                inputs={str(p):digest(p) for p in inputs}, nativeSourceSHA256=source,
                voiceboxSourceSHA256=re.search(r"checksum=([a-f0-9]{64})", (resources/"read-text-local.sh").read_text())[1],
                pythonModules={name: digest(native/"python"/name) for name in
                               ("LICENSE", "client.py", "_socket.cpython-312-darwin.so", "SHA256SUMS")},
                wheel=wheel.name, wheelSHA256=digest(wheel))

action, name, *args = sys.argv[1:]
record = Path(name)
if record.resolve().is_relative_to(native.resolve()) or record.is_symlink():
    sys.exit("Keep provenance outside the native directory.")
if action == "record":
    with record.open("x") as output:
        json.dump(inventory(*args), output, sort_keys=True, indent=2)
        output.write("\n")
elif action == "verify":
    saved = json.loads(record.read_text())
    if saved != inventory(saved["commit"], saved["mode"], saved["snapshotSHA256"]):
        sys.exit("Native build record mismatch.")
    print("PASS native wheel, source pins, tool versions and build inputs")
else:
    sys.exit("Expected record or verify.")
