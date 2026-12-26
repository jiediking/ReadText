"""Managed installer tests. Temporary services, no external downloads."""
import base64
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import os
import re
import select
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import threading
import time
import unittest

RESOURCES = Path(__file__).resolve().parents[1] / "Resources/LocalSpeech"


class Installation(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = root = Path(temp.name) / "测试 account"
        self.resources = root / "scripts"
        self.resources.mkdir(parents=True)
        for name in ("read-text-local.sh", "portable-python.sh", "runtime-version"):
            shutil.copyfile(RESOURCES/name, self.resources/name)
        (self.resources/"mlx-requirements.txt").write_text("fixture\n")
        self.launcher = self.resources/"read-text-local.sh"
        self.env = dict(HOME=str(root), READTEXT_LOCAL_ROOT=str(root), PATH="/bin:/usr/bin")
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
    *"runtime-check.py "*" --managed") [[ "$FAIL_CHECK" == 1 ]] && exit 9 ;;
    *"managed.py mlx 0"*|*"managed.py voicebox 0"*)
        [[ "$HOME" == "$TMPDIR"* && "$HF_HUB_CACHE" == "$TMPDIR"* && "$HF_HUB_OFFLINE" == 1 ]] || exit 7
        [[ -d .repair-previous && ! -e provisioned ]] || exit 8
        [[ "$FAIL_HEALTH" == 1 ]] && exit 9
        if [[ "$LATE_EXPORT" == 1 ]]; then print audio > .repair-previous/venv/late.mp3; fi
        touch verified ;;
    *"-m venv"*) dir="${@[-1]}"; mkdir -p "$dir/bin"; cp "$0" "$dir/bin/python" ;;
    *"--help"*) echo 'off, raw]' ;;
    *"-m pip"*"install"*)
        print 'Progress 2048 of 4096'
        print 'sensitive installer output'
        # Record which service pins would be installed, without contacting PyPI.
        case "${@[-1]}" in
            */mlx-requirements.txt|*/dependencies.txt) cp "${@[-1]}" venv/installed-pins || exit 9 ;;
        esac
        if [[ "$HOLD" == pip ]]; then
            touch "$TMPDIR/unpacked" "$HOME/running"
            exec sleep 12
        fi ;;
esac
exit 0
''')
        self.python.chmod(0o700)
        for name in ("models/shared", "voicebox/v2/data/voice.db", "mlx/v2/identity/pair.json"):
            path = root/name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"keep")

    def run_install(self, provider, cancel=False, action="prepare", cancel_on=None, **kwargs):
        with subprocess.Popen(["/bin/zsh", "-f", self.launcher, action, provider],
                              env=dict(self.env, **kwargs), stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, text=True) as child:
            progress = ""
            if cancel_on:
                deadline = time.monotonic() + 8
                while cancel_on not in progress.splitlines():
                    remaining = deadline - time.monotonic()
                    if remaining <= 0 or not select.select([child.stdout], [], [], remaining)[0]:
                        break
                    chunk = os.read(child.stdout.fileno(), 4096)
                    if not chunk:
                        break
                    progress += chunk.decode()
                child.terminate()
            elif cancel:
                for _ in range(400):
                    if (self.root/"running").exists() or child.poll() is not None:
                        break
                    time.sleep(.01)
                child.terminate()
            out, err = child.communicate(timeout=8)
            if cancel or cancel_on:
                self.assertEqual(child.returncode, 130, err)
            if cancel:
                (self.root/"running").unlink()
            return child.returncode, (progress + out).splitlines(), err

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
            code, _, _ = self.run_install("mlx", cancel=cancel, action="update",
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
        self.assertEqual(self.run_install("mlx")[0], 0)
        self.assertTrue((runtime/"venv/bin/python").is_file())
        self.assertFalse(previous.exists())
        saved, = runtime.glob("incomplete.*/venv/notes")
        self.assertEqual(saved.read_text(), "keep")

    def test_redirected_runtime(self):
        runtime = self.root/"mlx/v2"
        outside = self.root/"outside"
        runtime.rename(outside)
        runtime.symlink_to(outside)
        self.assertEqual(self.run_install("mlx", action="repair")[0], 13)
        self.assertEqual(list(outside.iterdir()), [outside/"identity"])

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
            _, lines, _ = self.run_install(provider, True, HOLD="pip")
            self.assertIn("component 2048 4096", lines)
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

    def test_voicebox_update(self):
        self.voicebox_components()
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
        archive = runtime/"voicebox-0.7.2.tar.gz"
        source = self.root/"main.py"
        source.write_text("old\n")
        with tarfile.open(archive, "w:gz") as bundle:
            bundle.add(source, arcname="voicebox-0.7.2/backend/main.py")
        patch = self.resources/"voicebox-0.7.2.patch"
        patch.write_text("--- a/backend/main.py\n+++ b/backend/main.py\n@@ -1 +1 @@\n-old\n+new\n")
        launcher = re.sub(r"checksum=[0-9a-f]{64}", "checksum="+hashlib.sha256(archive.read_bytes()).hexdigest(),
                          self.launcher.read_text())
        self.launcher.write_text(re.sub(r'[0-9a-f]{64}  -', hashlib.sha256(patch.read_bytes()).hexdigest()+"  -", launcher))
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
sleep .65
touch "$HOME/running"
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
            _, lines, _ = self.run_install("voicebox", True, action="repair" if repair else "prepare")
            self.assertIn("backend 8 16", lines)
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
                _, lines, _ = self.run_install("mlx", cancel_on=expected)
                release.set()
                self.assertIn(expected, lines)
                part = self.root/"tools/20261211.tar.gz.part"
                self.assertEqual(part.read_bytes(), data[:262144])
                status, _, err = self.run_install("mlx")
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
    if [[ "$HOLD" == fetch ]]; then
        sleep 0.65
        touch "$HOME/running"
        exec sleep 12
    fi
    printf 5678 >> "$last"
fi
''')
        fetch.chmod(0o700)
        for path in (self.launcher, self.resources/"portable-python.sh"):
            path.write_text(path.read_text().replace("/usr/bin/curl", '"$data_root/fetch"'))
        part = self.root/"tools/20261211.tar.gz.part"
        for reject in ("0", "1"):
            _, lines, _ = self.run_install("voicebox", True, HOLD="fetch")
            self.assertIn("runtime 4 8", lines)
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
