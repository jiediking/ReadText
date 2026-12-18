"""Check independent evidence without building a wheel or running Xcode."""
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

project = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    resources = root/"Resources/LocalSpeech"
    shutil.copytree(project/"Resources/LocalSpeech", resources, ignore=shutil.ignore_patterns("native"))
    shutil.copy(project/"Resources/mlx-model-cache.py", root/"Resources")
    shutil.copytree(project/"Scripts", root/"Scripts")
    shutil.copy(project/"Info.plist", root)
    (root/"Tests").mkdir()
    shutil.copy(project/"Tests/python_security.py", root/"Tests")
    native = resources/"native"
    native.mkdir()
    (native/"python").mkdir()
    for f in ("LICENSE", "client.py", "_socket.cpython-312-darwin.so", "SHA256SUMS"):
        (native/"python"/f).write_bytes(b"fixture")
    wheel = native/"pyopenjtalk-0.4.1-cp312-cp312-macosx_26_0_arm64.whl"
    wheel.write_bytes(b"original")
    record = root/"record.json"
    def call(ok, *args):
        result = subprocess.run([sys.executable, "-IB", "Scripts/provenance.py", *args],
                                cwd=root, capture_output=True, text=True)
        assert (result.returncode == 0) == ok, (args, result.stderr)
    call(False, "verify", record)
    call(True, "record", record, "a"*40, "candidate", "b"*64)
    call(True, "verify", record)
    for filename in ("runtime_guards.py", "runtime-check.py", "native/python/client.py",
                     "native/python/_socket.cpython-312-darwin.so"):
        guard = resources/filename
        original = guard.read_bytes()
        guard.write_bytes(b"changed")
        call(False, "verify", record)
        guard.write_bytes(original)
    call(True, "verify", record)
    wheel.write_bytes(b"different")
    import hashlib
    (native/"SHA256SUMS").write_text(hashlib.sha256(wheel.read_bytes()).hexdigest()+"  "+wheel.name+"\n")
    call(False, "verify", record)
    wheel.write_bytes(b"original")
    previous = (root/"Info.plist").read_bytes()
    (root/"Info.plist").write_bytes(previous.replace(b"0.1.", b"0.2."))
    call(False, "verify", record)
    (root/"Info.plist").write_bytes(previous)
    (resources/"voicebox-build-requirements.txt").write_text("changed")
    call(False, "verify", record)
print("PASS native provenance rejects absent evidence, changed wheel, version and build locks")
