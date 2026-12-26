"""Validate a managed service environment without loading a model or making requests."""
import hashlib
import json
from pathlib import Path
import re
import runpy
import sys

# A reinstall of the same wheel keeps its version but loses these two fixes.
QWEN_PATCHES = {
    "models/modeling_qwen3_tts.py": "c6737eb93ef11d372db68c2bb3d6af0345cf0b254a1c412c6737b4dab2074f03",
    "tokenizer_12hz/modeling_qwen3_tts_tokenizer_v2.py": "1ffd71a2951ec1ce9874fe6b4af6ee436fd37012a9084fd3dc5602dd9ffa2941",
}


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


def pinned_versions(requirements):
    versions = {}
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
        name = normalize(name)
        if not version or name in versions:
            raise ValueError("Invalid speech component pin")
        versions[name] = version
    return versions


def verify(runtime, resources, service, packages, *, install):
    receipt = runtime/"venv/readtext-receipt.json"
    if receipt.is_symlink() or (receipt.exists() and not receipt.is_file()):
        raise ValueError("Unexpected runtime receipt")
    legacy = not install and not receipt.exists()
    manifest = f"{service}-requirements.txt"
    requirements = (resources/manifest).read_bytes()
    versions = pinned_versions(requirements)
    expected = {manifest: hashlib.sha256(requirements).hexdigest(),
                "defer-imports.py": hashlib.sha256((resources/"defer-imports.py").read_bytes()).hexdigest()}
    if service == "voicebox":
        patch = "voicebox-0.7.2.patch"
        expected[patch] = hashlib.sha256((resources/patch).read_bytes()).hexdigest()

    outdated = False
    if not install and not legacy:
        saved = json.loads(receipt.read_text())
        # Only this patcher transition leaves MLX unchanged. Voicebox also
        # needs its previous package pins, including either dictionary release.
        if saved != expected and expected["defer-imports.py"] == (
                "fb97c3b21ac3a3cc04f14669ba42ccd734d4101325644c0d4b0793f75518d044"):
            expected["defer-imports.py"] = "cebe334e618a7c3f1ae229a69e784020c7433530ecf07699706cfe07028be91b"
            if service == "voicebox":
                if expected[manifest] != "3b50cd07e0512aa2ff23d0d4f4f2a9e15bd106356511c7157c5bedd73c98bf2a":
                    raise ValueError("Unexpected Voicebox lock")
                expected[manifest] = "7daec4c85856863994cad50a51b3396407e7f58ad4996272ff47d89ff89a20d1"
                del versions["kernels"]
                versions["transformers"] = "5.20.2"
                if saved != expected:
                    expected[manifest] = "ba8ec15f2f9b7f2e6bcceb1fc11980d3cd52a66114c600604a26ba2340f08b4f"
                    del versions["unidic-lite"]
                    versions["unidic"] = "1.1.0"
                outdated = True
        if saved != expected:
            raise ValueError("Runtime configuration changed")

    if any(packages.get(name) != version for name, version in versions.items()):
        if legacy:
            return False
        raise ValueError("Missing or mismatched speech component")
    if service == "voicebox" and not outdated:
        # A legacy overlay can mask the packages checked below.
        if (runtime/"streaming").is_dir():
            if legacy:
                return False
            raise ValueError("Unexpected Voicebox overlay")
        core = (runtime/"venv").resolve()/"lib/python3.12/site-packages/qwen_tts/core"
        for relative, digest in QWEN_PATCHES.items():
            source = core/relative
            if (source.resolve() != source or not source.is_file()
                    or hashlib.sha256(source.read_bytes()).hexdigest() != digest):
                if legacy:
                    return False
                raise ValueError("Missing or changed Qwen compatibility patch")
    if install:
        # Only a fresh venv needs a receipt. Never truncate an existing file or link.
        with receipt.open("x") as output:
            json.dump(expected, output, sort_keys=True)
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
    receipt = runtime/"venv/readtext-receipt.json"
    if inspect or install or receipt.exists() or receipt.is_symlink():
        packages = {}
        for dist in distributions():
            name, version = dist.name, dist.version
            if name and packages.setdefault(normalize(name), version) != version:
                # Conflicting pins must fail regardless of discovery order.
                packages[normalize(name)] = None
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
