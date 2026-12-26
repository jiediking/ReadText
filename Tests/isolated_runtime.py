"""Shared preflight for optional checks against a disposable, already prepared runtime."""
import base64
import http.client
import json
import os
from pathlib import Path
import socket
import ssl
import stat

BUILD = Path(__file__).resolve().parents[1]/".build"
OWNER = "isolated-check"


def test_root(raw):
    if not __debug__:
        raise ValueError("Run these checks with assertions enabled")
    root = Path(raw).absolute()
    marker = root/".read-text-test"
    if (root == BUILD or not root.is_relative_to(BUILD) or root.resolve(strict=True) != root
            or marker.is_symlink() or not marker.is_file()):
        raise ValueError("Use a marked disposable runtime under this checkout's .build")

    # A writable hard link can also modify a file outside the sandbox. Allow
    # snapshot links and portable venv interpreters only within this test tree.
    def fail(error):
        raise error
    for directory, folders, files in os.walk(root, onerror=fail):
        for name in folders + files:
            path = Path(directory)/name
            info = path.lstat()
            if stat.S_ISLNK(info.st_mode):
                if not path.resolve(strict=True).is_relative_to(root):
                    raise ValueError("Link outside disposable runtime")
            elif not stat.S_ISDIR(info.st_mode) and (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1):
                raise ValueError("Unexpected file or hard link in disposable runtime")
    for name in ("models", "hugging-face", "tools", "mlx", "voicebox"):
        if (root/name).is_symlink():
            raise ValueError("Aliased runtime directory")
    for provider in ("mlx", "voicebox"):
        runtime = root/provider/"v2"
        for name in (".", "data", "identity", "identity/server.pem", "identity/key.pem", "identity/pair.json"):
            if (runtime/name).is_symlink():
                raise ValueError("Aliased service state")
    return root


def check_installed(root, providers, resources):
    # Match the launcher's command substitution. Treating spaces or CR as
    # insignificant can turn the reuse check into an installation.
    if (resources/"runtime-version").read_bytes().rstrip(b"\n") != b"2":
        raise ValueError("Expected V2 service resources")
    for provider in providers:
        runtime = root/provider/"v2"
        python = runtime/"venv/bin/python"
        if ((runtime/"venv").is_symlink() or not python.is_file() or not os.access(python, os.X_OK)
                or not python.resolve(strict=True).is_relative_to(root/"tools")
                or (runtime/"provisioned").is_symlink() or (runtime/"provisioned").read_bytes().rstrip(b"\n") != b"2"
                or (runtime/".repair-previous").exists() or (runtime/".preparing").exists()):
            raise ValueError("Expected an already prepared, disposable portable runtime")


def check_ports(*ports):
    if len(set(ports)) != len(ports) or any(p in (8000, 17494) or not 1024 <= p <= 65535 for p in ports):
        raise ValueError("Use distinct temporary service ports")


def pairing(runtime):
    # Match LocalTrust's pin source. Never follow a replacement link after startup.
    path = runtime/"identity/pair.json"
    info = path.lstat()
    if (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_size >= 16384
            or path.resolve(strict=True) != path):
        raise ValueError("Invalid test pairing file")
    pair = json.loads(path.read_bytes())
    pair["pin"] = base64.b64decode(pair["pin"], validate=True)
    if not pair["pin"] or not pair["speech"] or not pair["manage"] or pair["speech"] == pair["manage"]:
        raise ValueError("Invalid test identity")
    return pair


def connect(pair, port, timeout):
    context = ssl.create_default_context(cadata=pair["pin"])
    conn = http.client.HTTPSConnection("127.0.0.1", port, timeout=timeout, context=context)
    try:
        conn.connect()
        if conn.sock.getpeercert(binary_form=True) != pair["pin"]:
            raise ssl.SSLCertVerificationError("Unexpected service certificate")
        return conn
    except Exception:
        conn.close()
        raise


def offline_environment(root, home, owned=True):
    # Pass only the test environment. No user credentials or cache overrides.
    env = dict(HOME=str(home), TMPDIR=str(home)+"/", PATH="/usr/bin:/bin:/usr/sbin:/sbin",
               LANG="en_US.UTF-8", READTEXT_LOCAL_ROOT=str(root), TRANSFORMERS_OFFLINE="1",
               HF_HUB_OFFLINE="1", HF_HUB_DISABLE_TELEMETRY="1", HF_HUB_DISABLE_IMPLICIT_TOKEN="1")
    if owned:
        env["READTEXT_CONTROL_OWNER"] = OWNER
    return env


def service_command(root):
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    return port, sandbox_command(root, port)


def sandbox_command(root, *ports):
    check_ports(*ports)
    allowed = " ".join(f'(remote ip "localhost:{port}")' for port in ports)
    profile = f'''(version 1)
        (allow default)
        (deny file-write*)
        (allow file-write* (subpath (param "ROOT")) (literal "/dev/null") (subpath "/dev/fd"))
        (deny network-outbound (remote ip))'''
    if allowed:
        profile += f'\n(allow network-outbound {allowed})'
    return ["/usr/bin/sandbox-exec", "-D", f"ROOT={root}", "-p", profile]
