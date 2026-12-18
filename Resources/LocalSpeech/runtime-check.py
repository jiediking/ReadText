"""Validate a managed service environment without loading a model or making requests."""
import hashlib
import json
from pathlib import Path
import re
import runpy
import sys


def current_python():
    # Inspect the interpreter actually selected by this venv. Receipts only cover packages.
    from importlib.util import find_spec
    import platform
    if sys.version_info[:3] != (3, 12, 16) or platform.machine() != "arm64":
        return False
    payload = Path(__file__).parent/"native/python"
    stdlib = Path(sys.base_prefix).resolve()/"lib/python3.12"
    for module, relative in (("http.client", "http/client.py"),
                             ("_socket", "lib-dynload/_socket.cpython-312-darwin.so")):
        spec = find_spec(module)
        expected = stdlib/relative
        if not spec or not spec.origin or Path(spec.origin).resolve() != expected:
            return False
        if expected.read_bytes() != (payload/expected.name).read_bytes():
            return False
    return True


def normalize(name):
    return re.sub(r"[-_.]+", "-", name).lower()


def verify(runtime, resources, service, packages, *, install):
    receipt = runtime/"venv/readtext-receipt.json"
    legacy = not install and not receipt.exists()
    if legacy and service == "voicebox" and (runtime/"streaming").is_dir():
        # The old overlay can mask a different base package at import time.
        return False
    manifest = resources/f"{service}-requirements.txt"
    inputs = [manifest, resources/"defer-imports.py"]
    if service == "voicebox":
        inputs.append(resources/"voicebox-0.7.2.patch")
    expected = {p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in inputs}
    requirements = manifest.read_bytes()
    outdated = False
    if not install and not legacy:
        saved = json.loads(receipt.read_text())
        if service == "voicebox" and saved != expected:
            # Allow the previous dictionary pin only. Verify the whole old receipt
            # and installed versions before offering the normal runtime update.
            requirements = re.sub(
                rb"(?m)^unidic-lite==1\.0\.8 --hash=sha256:[0-9a-f]{64}$",
                b"unidic==1.1.0 --hash=sha256:0ab91c05de342c84d2a6314901fd3afb9061ecd7534dd4a0431dccbb87d921b7",
                requirements)
            expected[manifest.name] = hashlib.sha256(requirements).hexdigest()
            outdated = True
        if saved != expected:
            raise ValueError("Runtime configuration changed")
    for line in requirements.decode().splitlines():
        if not line or line.startswith("#"):
            continue
        name, _, version = line.split()[0].partition("==")
        if " @ " in line:
            # Direct wheel references pin the version in the filename.
            wheel = line.split()[2].rsplit("/", 1)[-1].split("-")
            if len(wheel) < 5 or normalize(wheel[0]) != normalize(name):
                raise ValueError("Unexpected wheel reference")
            version = wheel[1]
        if not version or packages.get(normalize(name)) != version:
            if legacy:
                return False
            raise ValueError("Missing or mismatched speech component")
    if install:
        receipt.write_text(json.dumps(expected, sort_keys=True))
    return not outdated


def check_japanese():
    # Exercise Kokoro's default converter once, before committing the new venv.
    runpy.run_path(str(Path(__file__).with_name("runtime_guards.py")))["install"]("voicebox")
    from misaki.ja import JAG2P
    phonemes, _ = JAG2P()("今日はいい天気です。")
    if not phonemes or "❓" in phonemes or "天気" in phonemes:
        raise ValueError("Japanese dictionary validation failed")


def check(service, install=False, inspect=False):
    from importlib.metadata import distributions
    from importlib.util import find_spec

    runtime = Path.cwd()
    if sys.prefix == sys.base_prefix or Path(sys.prefix).resolve() != (runtime/"venv").resolve():
        raise ValueError("Unexpected environment")
    if service == "voicebox":
        for file in ("main.py", "services/readtext_stream.py", "utils/readtext_model_downloads.py"):
            if not (runtime/"voicebox-0.7.2/backend"/file).is_file():
                raise ValueError("Missing Voicebox component")
        if install:
            check_japanese()
    if any(find_spec(name) is None for name in ("mlx_audio", "mlx", "uvicorn", "huggingface_hub")):
        raise ValueError("Missing speech library")
    if inspect or install or (runtime/"venv/readtext-receipt.json").exists():
        packages = {normalize(d.name): d.version for d in distributions() if d.name}
        return verify(runtime, Path(__file__).parent, service, packages, install=install)


if __name__ == "__main__":
    if sys.argv[1:] == ["--base"]:
        sys.exit(0 if current_python() else 3)
    if sys.argv[2:] == ["--status"]:
        sys.exit(0 if check(sys.argv[1], inspect=True) and current_python() else 3)
    if sys.argv[2:] == ["--managed"]:
        if not current_python():
            raise SystemExit("Managed Python verification failed")
        check(sys.argv[1], install=True)
        sys.exit(0)
    if len(sys.argv) != 2:
        sys.exit(2)
    check(sys.argv[1], install=True)
