"""Managed installer tests. Temporary services, no external downloads."""
import base64
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import os
import re
import select
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
from isolated_runtime import sandbox_command

RESOURCES = Path(__file__).resolve().parents[1] / "Resources/LocalSpeech"
PIP_PROGRESS = "component 2048 4096"


class Installation(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = root = Path(temp.name).resolve() / "测试 account"
        self.resources = root / "scripts"
        self.resources.mkdir(parents=True)
        for name in ("read-text-local.sh", "portable-python.sh", "runtime-version"):
            shutil.copyfile(RESOURCES/name, self.resources/name)
        (self.resources/"mlx-requirements.txt").write_text("fixture\n")
        self.launcher = self.resources/"read-text-local.sh"
        self.env = dict(HOME=str(root), TMPDIR=str(root)+"/", READTEXT_LOCAL_ROOT=str(root),
                        LANG="en_US.UTF-8", PATH="/bin:/usr/bin")
        payload = self.resources/"native/python"
        payload.mkdir(parents=True)
        hashes = []
        for name in ("client.py", "_socket.cpython-312-darwin.so", "LICENSE"):
            (payload/name).write_bytes(b"patched")
            hashes.append(hashlib.sha256(b"patched").hexdigest()+"  "+name+"\n")
        checksums = "".join(hashes).encode()
        (payload/"SHA256SUMS").write_bytes(checksums)
        key = hashlib.sha256(checksums).hexdigest()[:12]
        self.python = root/f"tools/python-20261211-{key}/bin/python3.12"
        self.python.parent.mkdir(parents=True)
        self.python.write_text(r'''#!/bin/zsh -f
case "$*" in
    *"defer-imports.py voicebox"*) [[ "$FAIL_PATCH" == 1 ]] && exit 9 ;;
    *"runtime-check.py "*" --managed")
        [[ "$FAIL_CHECK" == 1 ]] && exit 9
        print 'fixture receipt' > venv/readtext-receipt.json || exit 9 ;;
    *"managed.py mlx 0"*|*"managed.py voicebox 0"*)
        [[ "$TMPDIR" == "$PWD"/.install.*/ && "$HOME" == "$TMPDIR"home && "$HF_HOME" == "$HOME/hf" &&
           "$HF_HUB_CACHE" == "$TMPDIR"models && "$HF_HUB_OFFLINE" == 1 && "$TRANSFORMERS_OFFLINE" == 1 ]] || exit 7
        [[ -d .repair-previous && ! -e provisioned ]] || exit 8
        if [[ "$NEW_EXPORT" == 1 ]]; then
            print audio > venv/export.MP3
            print recording > voicebox-0.7.2/backend/saved.mp3
        fi
        [[ "$FAIL_HEALTH" == 1 ]] && exit 9
        if [[ "$LATE_EXPORT" == 1 ]]; then print audio > .repair-previous/venv/late.mp3; fi
        touch verified ;;
    *"-m venv"*) dir="${@[-1]}"; mkdir -p "$dir/bin"; cp "$0" "$dir/bin/python" ;;
    *"--help"*) echo 'off, raw]' ;;
    *"-m pip"*"install"*)
        # Record which service pins would be installed, without contacting PyPI.
        case "${@[-1]}" in
            */mlx-requirements.txt|*/dependencies.txt) cp "${@[-1]}" venv/installed-pins || exit 9 ;;
        esac
        if [[ "$HOLD" == pip ]]; then touch "$TMPDIR/unpacked"; fi
        print 'sensitive installer output'
        print 'Progress 2048 of 4096'
        if [[ "$HOLD" == pip ]]; then exec sleep 12; fi ;;
esac
exit 0
''')
        self.python.chmod(0o700)
        for name in ("models/shared", "voicebox/v2/data/voice.db", "mlx/v2/identity/pair.json"):
            path = root/name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"keep")

    def run_install(self, provider, *, action="prepare", cancel_on=None, ports=(), **kwargs):
        # Only explicitly listed loopback test listeners may be contacted.
        command = sandbox_command(self.root, *ports) + ["/bin/zsh", "-f", self.launcher, action, provider, "28583"]
        with subprocess.Popen(command, cwd=self.root, env=dict(self.env, **kwargs), stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, text=True) as child:
            progress = ""
            if cancel_on:
                deadline = time.monotonic() + 8
                while cancel_on + "\n" not in progress:
                    remaining = deadline - time.monotonic()
                    if remaining <= 0 or not select.select([child.stdout], [], [], remaining)[0]:
                        break
                    chunk = os.read(child.stdout.fileno(), 4096)
                    if not chunk:
                        break
                    progress += chunk.decode()
                child.terminate()
            try:
                out, err = child.communicate(timeout=12)
            except subprocess.TimeoutExpired:
                child.kill()
                raise
            if cancel_on:
                self.assertIn(cancel_on, progress.splitlines(), err)
                self.assertEqual(child.returncode, 130, err)
            return child.returncode, (progress + out).splitlines(), err

    def test_installer_sandbox(self):
        # Both the out-of-bounds sentinel and the listener belong to this test.
        outside = self.root.parent/"sentinel"
        outside.write_bytes(b"keep")
        self.launcher.write_text(r'''
[[ "$HOME" == "$PWD" && "$READTEXT_LOCAL_ROOT" == "$PWD" && "$TMPDIR" == "$PWD/" ]] || exit 1
if (print changed > ../sentinel); then exit 2; fi
zmodload zsh/net/tcp || exit 3
if ztcp 127.0.0.1 "$TEST_PORT"; then print connected; else print blocked; fi
''')
        with socket.socket() as listener:
            listener.bind(("127.0.0.1", 0))
            listener.listen()
            port = listener.getsockname()[1]
            for ports, expected in (((), "blocked"), ((port,), "connected")):
                code, lines, err = self.run_install("mlx", ports=ports, TEST_PORT=str(port))
                self.assertEqual(code, 0, err)
                self.assertEqual(lines, [expected])
                self.assertEqual(outside.read_bytes(), b"keep")

    def test_offline_start(self):
        for name in ("mlx", "voicebox"):
            runtime = self.root/name/"v2"
            python = runtime/"venv/bin/python"
            python.parent.mkdir(parents=True)
            python.write_text('#!/bin/zsh -f\n[[ "$2" != -c ]] || exit 1\nprint -r -- "$HF_HUB_OFFLINE"\n')
            python.chmod(0o700)
            (runtime/"provisioned").write_text("2")
            for env, expected in [({}, "1" if name == "mlx" else "0"), ({"HF_HUB_OFFLINE":"1"}, "1")]:
                code, lines, error = self.run_install(name, action="start", **env)
                self.assertEqual(code, 0, error)
                self.assertEqual(lines, [expected], (name, env))

    def test_bad_module_keeps_old_interpreter_and_service(self):
        runtime = self.root/"mlx/v2"
        old = self.root/"tools/python-20261211/bin/python3.12"
        old.parent.mkdir(parents=True)
        self.python.rename(old)
        self.python.parent.rmdir()
        self.python.parents[1].rmdir()
        (runtime/"venv/bin").mkdir(parents=True)
        (runtime/"venv/bin/python").symlink_to(old)
        (runtime/"provisioned").write_text("2")
        part = self.root/"tools/20261211.tar.gz.part"
        with tarfile.open(part, "w:gz") as bundle:
            bundle.add(old, arcname="python/bin/python3.12")
        script = self.resources/"portable-python.sh"
        script.write_text(re.sub(r'archive_sha=[a-f0-9]+', 'archive_sha='+hashlib.sha256(
            part.read_bytes()).hexdigest(), script.read_text()))
        (self.resources/"native/python/client.py").write_bytes(b"changed")
        self.assertEqual(self.run_install("mlx", action="update")[0], 12)
        self.assertTrue(old.is_file())
        link = runtime/"venv/bin/python"
        self.assertTrue(link.is_symlink())
        self.assertEqual(link.resolve(strict=True), old.resolve(strict=True))
        self.assertFalse(self.python.exists())
        self.assertFalse((runtime/".repair-previous").exists())

    def check_repair_after_update(self, provider):
        # An older app brings its own dependency list. A failed repair must
        # restore the updated runtime, and neither outcome may revert user data.
        runtime = self.root/provider/"v2"
        installed = runtime/"venv/installed-pins"
        self.assertEqual(installed.read_text(), "fixture\n")
        manifest = self.resources/f"{provider}-requirements.txt"
        manifest.write_text("previous\n")
        keep = [self.root/"models/shared", runtime/"identity/pair.json", self.root/"voicebox/v2/data/voice.db"]
        for path in keep:
            path.write_bytes(b"changed after update")
        for failed in (True, False):
            status, steps, error = self.run_install(provider, action="repair", FAIL_CHECK="1" if failed else "")
            self.assertEqual(status, 16 if failed else 0, error)
            self.assertIn("repairing", steps)
            self.assertEqual(installed.read_text(), "fixture\n" if failed else "previous\n")
            self.assertEqual((runtime/"provisioned").read_text().strip(), "2")
            self.assertFalse((runtime/".repair-previous").exists())
            for path in keep:
                self.assertEqual(path.read_bytes(), b"changed after update")

    def test_update_rollback_and_commit(self):
        runtime = self.root/"mlx/v2"
        unrelated = runtime/"voicebox-0.7.2/recording.mp3"
        unrelated.parent.mkdir()
        unrelated.write_bytes(b"keep")
        (runtime/"venv/bin").mkdir(parents=True)
        shutil.copy(self.python, runtime/"venv/bin/python")
        (runtime/"venv/original").touch()
        (runtime/"provisioned").write_text("2")
        (runtime/"installed-version").write_text("2")
        for cancel in (False, True):
            code, _, _ = self.run_install("mlx", cancel_on=PIP_PROGRESS if cancel else None, action="update",
                                           FAIL_HEALTH="1", HOLD="pip" if cancel else "")
            self.assertEqual(code, 130 if cancel else 16)
            self.assertTrue((runtime/"venv/original").exists())
            self.assertTrue((runtime/"installed-version").exists())
            self.assertFalse((runtime/".repair-previous").exists())
        code, steps, error = self.run_install("mlx", action="update")
        self.assertEqual(code, 0, error)
        self.assertIn("updating", steps)
        self.assertNotIn("repairing", steps)
        self.assertTrue((runtime/"verified").exists())
        self.assertFalse((runtime/"venv/original").exists())
        self.assertFalse((runtime/".repair-previous").exists())
        self.assertTrue((runtime/"provisioned").exists())
        for path in ("models/shared", "voicebox/v2/data/voice.db", "mlx/v2/identity/pair.json"):
            self.assertEqual((self.root/path).read_bytes(), b"keep")
        self.check_repair_after_update("mlx")
        self.assertEqual(unrelated.read_bytes(), b"keep")

    def test_interrupted_repair_preserves_both_copies(self):
        runtime = self.root/"mlx/v2"
        previous = runtime/".repair-previous"
        (previous/"venv/bin").mkdir(parents=True)
        shutil.copy(self.python, previous/"venv/bin/python")
        (previous/"provisioned").write_text("2")
        marker = previous/".readtext-backup"
        current = runtime/"venv/notes"
        current.parent.mkdir()
        current.write_text("keep")
        marker.symlink_to(runtime/"identity/pair.json")
        self.assertEqual(self.run_install("mlx")[0], 13)
        self.assertEqual(current.read_text(), "keep")
        marker.unlink()
        marker.touch()
        (previous/"personal").touch()
        self.assertEqual(self.run_install("mlx")[0], 13)
        self.assertEqual(current.read_text(), "keep")
        (previous/"personal").unlink()
        (runtime/".preparing").touch()
        self.assertEqual(self.run_install("mlx")[0], 0)
        self.assertTrue((runtime/"venv/bin/python").is_file())
        self.assertFalse(previous.exists())
        self.assertFalse((runtime/".preparing").exists())
        saved, = runtime.glob("incomplete.*/venv/notes")
        self.assertEqual(saved.read_text(), "keep")

        # An older rollback could itself be interrupted just after restoring the stamp.
        previous.mkdir()
        marker.touch()
        (runtime/".preparing").write_bytes(b"interrupted")
        self.assertEqual(self.run_install("mlx")[0], 0)
        self.assertFalse((runtime/".preparing").exists())
        self.assertIn(b"interrupted", [p.read_bytes() for p in runtime.glob("incomplete.*/.preparing")])

    def test_redirected_runtime(self):
        runtime = self.root/"mlx/v2"
        outside = self.root/"outside"
        runtime.rename(outside)
        runtime.symlink_to(outside)
        self.assertEqual(self.run_install("mlx", action="repair")[0], 13)
        self.assertEqual(list(outside.iterdir()), [outside/"identity"])

    def test_redirected_tools(self):
        runtime = self.root/"mlx/v2"
        (runtime/"venv/bin").mkdir(parents=True)
        shutil.copy(self.python, runtime/"venv/bin/python")
        (runtime/"provisioned").write_text("2")
        tools = self.root/"tools"
        outside = self.root/"outside"
        self.python.unlink()
        tools.rename(outside)
        tools.symlink_to(outside)
        part = outside/"20261211.tar.gz.part"
        part.write_bytes(b"keep")
        # A rejected resume normally removes the partial download before a retry.
        fetch = self.root/"fetch"
        fetch.write_text("#!/bin/zsh -f\nexit 33\n")
        fetch.chmod(0o700)
        self.launcher.write_text(self.launcher.read_text().replace("/usr/bin/curl", '"$data_root/fetch"'))
        self.assertEqual(self.run_install("mlx", action="update")[0], 13)
        self.assertEqual(part.read_bytes(), b"keep")
        self.assertFalse((outside/"python.lock").exists())
        tools.unlink()
        outside.rename(tools)
        (tools/"python.lock").hardlink_to(runtime/"identity/pair.json")
        self.assertEqual(self.run_install("mlx", action="update")[0], 13)
        self.assertEqual((runtime/"identity/pair.json").read_bytes(), b"keep")

    def test_repair_keeps_unrecognized_folder_and_old_exports(self):
        runtime = self.root/"mlx/v2"
        personal = runtime/"venv/notes"
        personal.parent.mkdir()
        personal.write_bytes(b"keep")
        self.assertEqual(self.run_install("mlx", action="repair")[0], 0)
        saved, = runtime.glob("incomplete.*/venv/notes")
        self.assertEqual(saved.read_bytes(), b"keep")
        exported = runtime/"venv/.old export.MP3"
        exported.write_bytes(b"audio")
        self.assertEqual(self.run_install("mlx", action="update")[0], 17)
        self.assertEqual(exported.read_bytes(), b"audio")
        self.assertTrue((runtime/"provisioned").exists())
        self.assertFalse((runtime/".repair-previous").exists())
        exported.unlink()
        self.assertEqual(self.run_install("mlx", action="update", LATE_EXPORT="1")[0], 17)
        self.assertEqual((runtime/"venv/late.mp3").read_text(), "audio\n")

    def test_repair_keeps_unrecognized_files(self):
        self.voicebox_update_fixture()
        runtime = self.root/"voicebox/v2"
        names = ("dependencies.txt", "installed-version", ".preparing", "provisioned")
        for name in names:
            (runtime/name).write_text("keep " + name)
        self.assertEqual(self.run_install("voicebox", action="repair", FAIL_PATCH="1")[0], 15)
        for name in names:
            self.assertEqual([p.read_text() for p in runtime.glob("incomplete.*/" + name)], ["keep " + name])

    def test_failed_export_scan_stops_update(self):
        runtime = self.root/"mlx/v2"
        (runtime/"venv/bin").mkdir(parents=True)
        shutil.copy(self.python, runtime/"venv/bin/python")
        (runtime/"provisioned").write_text("2")
        # Simulate a failed traversal with no results, independent of the runner's permissions.
        script = self.launcher.read_text()
        self.launcher.write_text(script.replace('find -x "$1"', '/usr/bin/false "$1"'))
        status, steps, error = self.run_install("mlx", action="update")
        self.assertEqual(status, 13, error)
        self.assertNotIn("dependencies", steps)
        self.assertTrue((runtime/"venv/bin/python").is_file())
        self.assertEqual((runtime/"provisioned").read_text(), "2")
        self.assertFalse((runtime/".repair-previous").exists())

    def test_unexpected_installer_files(self):
        self.voicebox_components()
        # A resumed download must not append to a linked file, even before hash verification.
        fetch = self.root/"fetch"
        fetch.write_text('#!/bin/zsh -f\nprint extra >> "${@[-1]}"\n')
        fetch.chmod(0o700)
        self.launcher.write_text(self.launcher.read_text().replace("/usr/bin/curl", '"$data_root/fetch"'))
        runtime = self.root/"voicebox/v2"
        keep = runtime/"data/voice.db"
        for name in (".preparing", "dependencies.txt", "installed-version", "provisioned", "voicebox-0.7.2.tar.gz.part"):
            path = runtime/name
            for link in (path.symlink_to, path.hardlink_to):
                link(keep)
                result = self.run_install("voicebox")[0]
                self.assertEqual(keep.read_bytes(), b"keep")
                self.assertEqual(result, 13, name)
                path.unlink()
            path.mkdir()
            (path/"other").write_bytes(b"keep")
            self.assertEqual(self.run_install("voicebox")[0], 13)
            self.assertEqual((path/"other").read_bytes(), b"keep")
            (path/"other").unlink()
            path.rmdir()

    def test_cancel_install_components(self):
        for provider in ["mlx", "voicebox"]:
            runtime = self.root/provider/"v2"
            _, lines, _ = self.run_install(provider, cancel_on=PIP_PROGRESS, HOLD="pip")
            self.assertNotIn("sensitive installer output", lines)
            for name in ["venv", ".preparing", "provisioned", "dependencies.txt", "voicebox-0.7.2"]:
                self.assertFalse((runtime/name).exists(), name)
            self.assertFalse(list(runtime.glob(".install.*")))
            self.assertTrue(self.python.exists())
            for name in ("models/shared", "voicebox/v2/data/voice.db", "mlx/v2/identity/pair.json"):
                self.assertEqual((self.root/name).read_bytes(), b"keep")

    def voicebox_components(self):
        native = self.resources/"native"
        native.mkdir(exist_ok=True)
        wheel = native/"pyopenjtalk-0-cp312-cp312-macosx_26_0_arm64.whl"
        wheel.write_bytes(b"fixture")
        (native/"SHA256SUMS").write_text(hashlib.sha256(wheel.read_bytes()).hexdigest()+"  "+wheel.name+"\n")
        (self.resources/"voicebox-requirements.txt").write_text("fixture\n")

    def voicebox_update_fixture(self):
        self.voicebox_components()
        archive = self.root/"voicebox/v2/voicebox-0.7.2.tar.gz"
        source = self.root/"main.py"
        source.write_text("old\n")
        with tarfile.open(archive, "w:gz") as bundle:
            bundle.add(source, arcname="voicebox-0.7.2/backend/main.py")
        patch = self.resources/"voicebox-0.7.2.patch"
        patch.write_text("--- a/backend/main.py\n+++ b/backend/main.py\n@@ -1 +1 @@\n-old\n+new\n")
        launcher = re.sub(r"checksum=[0-9a-f]{64}", "checksum="+hashlib.sha256(archive.read_bytes()).hexdigest(),
                          self.launcher.read_text())
        self.launcher.write_text(re.sub(r'[0-9a-f]{64}  -', hashlib.sha256(patch.read_bytes()).hexdigest()+"  -", launcher))

    def test_legacy_voicebox_update(self):
        self.voicebox_update_fixture()
        # The fake pip records the actual lock input without installing anything.
        manifest = RESOURCES/"voicebox-requirements.txt"
        shutil.copyfile(manifest, self.resources/manifest.name)
        runtime = self.root/"voicebox/v2"
        receipt = runtime/"venv/readtext-receipt.json"
        # Simulate a working V2 installation from before package receipts.
        original = {"provisioned": b"2", "installed-version": b"2", "streaming/original": b"overlay",
                    "dependencies.txt": b"pillow==12.3.0\ngradio==6.17.3\n",
                    "voicebox-0.7.2/backend/main.py": b"legacy", "venv/installed-pins": b"legacy"}
        preserved = ("identity/pair.json", "identity/key.pem", "data/voice.db", "data/reference.wav",
                     "exports/reading.mp3")
        for name, data in (original | dict.fromkeys(preserved, b"keep")).items():
            path = runtime/name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)
        python = runtime/"venv/bin/python"
        python.parent.mkdir()
        python.write_text('#!/bin/zsh -f\n[[ "$*" == *"managed.py voicebox 28583" ]] || exit 1\nprint legacy\n')
        python.chmod(0o700)
        # Restoring the old venv must not let its commands mask the export scan.
        collision = python.with_name("find")
        collision.write_text("#!/bin/zsh -f\nexit 0\n")
        collision.chmod(0o700)
        # A routine prepare must reuse it. Exercise rollback before and after receipt creation.
        for action, expected, options in (("prepare", 0, {}), ("update", 130, {"cancel_on":PIP_PROGRESS, "HOLD":"pip"}),
                                          ("update", 16, {"FAIL_CHECK":"1"}),
                                          ("update", 16, {"FAIL_HEALTH":"1", "NEW_EXPORT":"1"}),
                                          ("update", 0, {})):
            status, steps, error = self.run_install("voicebox", action=action, **options)
            self.assertEqual(status, expected, (action, options, error))
            if action == "prepare":
                self.assertEqual(steps, [])
            if action == "prepare" or expected:
                self.assertFalse(receipt.exists())
                for name, data in original.items():
                    self.assertEqual((runtime/name).read_bytes(), data, name)
                self.assertEqual(self.run_install("voicebox", action="start")[:2], (0, ["legacy"]))
                if "NEW_EXPORT" not in options:
                    self.assertFalse(list(runtime.glob("incomplete.*")))
            self.assertFalse((runtime/".repair-previous").exists())
            self.assertFalse((runtime/".preparing").exists())
            self.assertFalse(list(runtime.glob(".install.*")))
            for name in preserved:
                self.assertEqual((runtime/name).read_bytes(), b"keep", name)
            for name in ("models/shared", "mlx/v2/identity/pair.json"):
                self.assertEqual((self.root/name).read_bytes(), b"keep", name)
        self.assertEqual(receipt.read_bytes(), b"fixture receipt\n")
        installed = (runtime/"venv/installed-pins").read_bytes().splitlines()
        self.assertEqual(installed, [line for line in manifest.read_bytes().splitlines()
                                     if not line.startswith(b"pyopenjtalk==")])
        self.assertFalse((runtime/"streaming").exists())
        self.assertFalse((runtime/"installed-version").exists())
        self.assertTrue((runtime/"verified").exists())
        for path, content in (("venv/export.MP3", b"audio\n"), ("voicebox-0.7.2/backend/saved.mp3", b"recording\n")):
            self.assertEqual([p.read_bytes() for p in runtime.glob("incomplete.*/" + path)], [content])

    def test_voicebox_update(self):
        self.voicebox_update_fixture()
        runtime = self.root/"voicebox/v2"
        (runtime/"identity").mkdir()
        (runtime/"identity/pair.json").write_bytes(b"pair")
        (runtime/"venv/bin").mkdir(parents=True)
        shutil.copy(self.python, runtime/"venv/bin/python")
        (runtime/"streaming").mkdir()
        (runtime/"streaming/original").touch()
        (runtime/"venv/readtext-receipt.json").write_bytes(b"old receipt")
        (runtime/"provisioned").write_text("2")
        site = runtime/"venv/lib/python3.12/site-packages"
        sample = site/"gradio/sample.mp3"
        record = site/"gradio-1.dist-info/RECORD"
        sample.parent.mkdir(parents=True)
        record.parent.mkdir()
        digest = base64.urlsafe_b64encode(hashlib.sha256(b"sample").digest()).decode().rstrip("=")
        record.write_bytes(f"gradio/sample.mp3,sha256={digest},6\r\n".encode())
        sample.write_bytes(b"custom")
        self.assertEqual(self.run_install("voicebox", action="update")[0], 17)
        self.assertEqual(sample.read_bytes(), b"custom")
        sample.write_bytes(b"sample")
        # A leftover staging name must not redirect the new version stamp.
        (runtime/"provisioned.part").symlink_to(runtime/"data/voice.db")
        for expected, failure in ((15, {"FAIL_PATCH":"1"}), (16, {"FAIL_HEALTH":"1"}), (0, {})):
            code, _, error = self.run_install("voicebox", action="update", **failure)
            self.assertEqual(code, expected, error)
            self.assertEqual((runtime/"streaming/original").exists(), bool(failure))
            if failure:
                self.assertEqual((runtime/"venv/readtext-receipt.json").read_bytes(), b"old receipt")
            self.assertEqual((runtime/"identity/pair.json").read_bytes(), b"pair")
            self.assertEqual((self.root/"models/shared").read_bytes(), b"keep")
            self.assertEqual((runtime/"data/voice.db").read_bytes(), b"keep")
            self.assertTrue((runtime/"provisioned.part").is_symlink())
            self.assertFalse((runtime/"provisioned").is_symlink())
            self.assertFalse((runtime/".repair-previous").exists())
        self.assertTrue((runtime/"verified").exists())
        self.assertEqual((runtime/"voicebox-0.7.2/backend/main.py").read_text(), "new\n")
        self.check_repair_after_update("voicebox")

    def test_voicebox_backend_cancel_and_repair(self):
        self.voicebox_components()
        fetch = self.root/"fetch"
        fetch.write_text(r'''#!/bin/zsh -f
for arg in "$@"; do
    if [[ "$last" == --dump-header ]]; then headers="$arg"; fi
    last="$arg"
done
printf 'HTTP/2 200\r\nContent-Length: 16\r\n\r\n' > "$headers"
printf 12345678 > "$last"
exec sleep 12
''')
        fetch.chmod(0o700)
        self.launcher.write_text(self.launcher.read_text().replace("/usr/bin/curl", '"$data_root/fetch"'))
        runtime = self.root/"voicebox/v2"
        for repair in (False, True):
            if repair:
                (runtime/"venv").mkdir()
                (runtime/"venv/original").touch()
                (runtime/"provisioned").write_text("2")
            self.run_install("voicebox", cancel_on="backend 8 16", action="repair" if repair else "prepare")
            self.assertFalse((runtime/"voicebox-0.7.2.tar.gz.part").exists())
            self.assertFalse((runtime/"dependencies.txt").exists())
            self.assertFalse((runtime/".repair-previous").exists())
            self.assertEqual((runtime/"venv/original").exists(), repair)
            self.assertEqual((runtime/"provisioned").exists(), repair)
            self.assertEqual((runtime/"data/voice.db").read_bytes(), b"keep")

    def test_real_range_retry(self):
        # Use real curl on loopback with a synthetic interpreter archive.
        archive = self.root/"payload.tar.gz"
        pad = self.root/"payload"
        pad.write_bytes(os.urandom(1024 * 1024))
        with tarfile.open(archive, "w:gz") as bundle:
            bundle.add(self.python, arcname="python/bin/python3.12")
            bundle.add(pad, arcname="python/data")
            for directory in ("http", "lib-dynload"):
                bundle.add(pad, arcname=f"python/lib/python3.12/{directory}/fixture")
        data = archive.read_bytes()
        self.python.unlink()
        self.python.parent.rmdir()
        self.python.parent.parent.rmdir()
        requests = []
        release = threading.Event()

        class Server(BaseHTTPRequestHandler):
            def log_message(self, *_):
                pass

            def do_GET(self):
                header = self.headers.get("Range")
                requests.append(header)
                start = int(header[6:-1]) if header else 0
                self.send_response(206 if header else 200)
                self.send_header("Accept-Ranges", "bytes")
                if header:
                    self.send_header("Content-Range", f"bytes {start}-{len(data)-1}/{len(data)}")
                self.send_header("Content-Length", str(len(data)-start))
                self.end_headers()
                if len(requests) == 1:
                    self.wfile.write(data[:262144])
                    release.wait(12)
                else:
                    self.wfile.write(data[start:])

        with ThreadingHTTPServer(("127.0.0.1", 0), Server) as http:
            threading.Thread(target=http.serve_forever, daemon=True).start()
            try:
                portable = self.resources/"portable-python.sh"
                script = re.sub(r'    archive_sha=[a-f0-9]+', '    archive_sha='+hashlib.sha256(data).hexdigest(), portable.read_text())
                script = re.sub(r'https://github.com/[^"]+', f'http://127.0.0.1:{http.server_port}/test', script)
                portable.write_text(script)
                # Flush the fixture's final curl buffer and cancel only after the launcher
                # has actually reported the full prefix, even on a busy CI runner.
                launcher = self.launcher.read_text().replace("'=https'", "'=http'")
                self.launcher.write_text(launcher.replace("/usr/bin/curl -q", "/usr/bin/curl -q --no-buffer"))
                expected = f"runtime 262144 {len(data)}"
                _, lines, _ = self.run_install("mlx", cancel_on=expected, ports=(http.server_port,))
                release.set()
                self.assertIn(expected, lines)
                part = self.root/"tools/20261211.tar.gz.part"
                self.assertEqual(part.read_bytes(), data[:262144])
                status, _, err = self.run_install("mlx", ports=(http.server_port,))
                self.assertEqual(status, 0, err)
                self.assertEqual(requests, [None, "bytes=262144-"])
                self.assertFalse(part.exists())
                lib = self.python.parents[1]/"lib/python3.12"
                self.assertEqual((lib/"http/client.py").read_bytes(), b"patched")
                self.assertEqual((lib/"lib-dynload/_socket.cpython-312-darwin.so").read_bytes(), b"patched")
                self.assertTrue((self.root/"mlx/v2/provisioned").exists())
            finally:
                release.set()
                http.shutdown()

    def test_resume_and_fallback(self):
        # Fake only curl and the digest. A non-tar payload must not get through extraction.
        self.python.unlink()
        fetch = self.root/"fetch"
        fetch.write_text(r'''#!/bin/zsh -f
for arg in "$@"; do
    if [[ "$last" == --dump-header ]]; then headers="$arg"; fi
    last="$arg"
done
if [[ "$*" == *"--continue-at"* ]]; then
    echo resume >> "$HOME/log"
    [[ "$REJECT" != 1 ]] || exit 33
    [[ "$REJECT" != offline ]] || exit 7
    printf 'HTTP/2 206\r\nContent-Range: bytes 4-7/8\r\n\r\n' > "$headers"
    printf 5678 >> "$last"
else
    echo full >> "$HOME/log"
    printf 'HTTP/2 302\r\nContent-Length: 1\r\n\r\nHTTP/2 200\r\nAccept-Ranges: bytes\r\nContent-Length: 8\r\n\r\n' > "$headers"
    printf 1234 > "$last"
    if [[ "$HOLD" == fetch ]]; then exec sleep 12; fi
    printf 5678 >> "$last"
fi
''')
        fetch.chmod(0o700)
        for path in (self.launcher, self.resources/"portable-python.sh"):
            path.write_text(path.read_text().replace("/usr/bin/curl", '"$data_root/fetch"'))
        part = self.root/"tools/20261211.tar.gz.part"
        for reject in ("0", "1"):
            self.run_install("voicebox", cancel_on="runtime 4 8", HOLD="fetch")
            self.assertEqual(part.read_bytes(), b"1234")
            status, _, _ = self.run_install("mlx", REJECT="offline")
            self.assertEqual(status, 11)
            self.assertEqual(part.read_bytes(), b"1234")
            status, _, _ = self.run_install("mlx", REJECT=reject)
            self.assertEqual(status, 12)  # Intentionally wrong final SHA-256.
            self.assertFalse(part.exists())
            self.assertFalse(list((self.root/"mlx/v2").glob(".install.*")))
            self.assertEqual((self.root/"log").read_text().splitlines(), ["full", "resume", "resume", "full"])
            (self.root/"log").unlink()


if __name__ == "__main__":
    unittest.main()
