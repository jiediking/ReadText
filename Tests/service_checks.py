"""Checks for the managed service entry point. Uses no real model files."""
import asyncio
from contextlib import chdir
import csv
import hashlib
import os
import subprocess
import sys
import json
from pathlib import Path
import runpy
import shutil
import tempfile
import time
from types import SimpleNamespace
import unittest
from unittest.mock import AsyncMock, Mock, patch

ROOT = Path(__file__).resolve().parents[1]
LOCAL = ROOT / "Resources/LocalSpeech"
assess = runpy.run_path(str(ROOT / "Scripts/assess-desktop.py"))

class Checks(unittest.TestCase):
    def runtime_fixture(self, root):
        checks = runpy.run_path(str(LOCAL/"runtime-check.py"))
        # Use tiny, local stand-ins for the two patched files, never a live venv.
        core = root/"venv/lib/python3.12/site-packages/qwen_tts/core"
        for rel in checks["QWEN_PATCHES"]:
            file = core/rel
            file.parent.mkdir(parents=True, exist_ok=True)
            file.write_text("patched " + rel)
            checks["QWEN_PATCHES"][rel] = hashlib.sha256(file.read_bytes()).hexdigest()
        return checks

    def test_selection_logging(self):
        import logging
        protect = runpy.run_path(str(LOCAL/"managed.py"))["protect_backend_logs"]
        backend = logging.getLogger("backend.backends.mlx_backend")
        original = backend.filters.copy()
        self.addCleanup(setattr, backend, "filters", original)
        protect()
        with self.assertLogs(backend, level=logging.INFO) as messages:
            backend.info("Generating audio for text: %s", "readtext-private-test-marker")
            backend.warning("Model readiness changed")
        output = "".join(messages.output)
        self.assertNotIn("readtext-private-test-marker", output)
        self.assertIn("Model readiness changed", output)

    def test_runtime_progress(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            launcher = root / "read-text-local.sh"
            launcher.write_bytes((LOCAL / launcher.name).read_bytes())
            (root / "runtime-version").write_text("2")
            (root/"native/python").mkdir(parents=True)
            (root/"native/python/SHA256SUMS").touch()
            portable = LOCAL / "portable-python.sh"
            self.assertIn("fetch_archive runtime", portable.read_text())
            (root / portable.name).write_text(portable.read_text())
            launcher.write_text(launcher.read_text().replace("/usr/bin/curl", '"$data_root/fetch"'))
            fetch = root / "fetch"
            fetch.write_text("""#!/bin/zsh -f
for target in "$@"; do :; done
printf 1234 > "$target"
sleep 0.75
printf 5678 >> "$target"
sleep 0.75
""")
            fetch.chmod(0o700)
            command = ["/bin/zsh", "-f", launcher, "prepare", "mlx"]
            env = dict(HOME=folder, READTEXT_LOCAL_ROOT=folder)
            result = subprocess.run(command, env=env, capture_output=True, text=True, timeout=6)
            self.assertEqual(result.returncode, 12, result.stderr)  # fake archive must fail verification
            lines = result.stdout.splitlines()
            self.assertIn("runtime 4", lines)
            self.assertIn("runtime 8", lines)
            self.assertEqual(lines[-1], "verifying-runtime")
            with subprocess.Popen(command, env=env, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True) as child:
                self.assertEqual(child.stdout.readline().strip(), "runtime 0")
                self.assertEqual(child.stdout.readline().strip(), "runtime 4")
                child.terminate()
                self.assertEqual(child.wait(timeout=3), 130)
            self.assertFalse((root / "mlx/v2/provisioned").exists())
            self.assertFalse(list((root/"tools").glob("*.part")))

    def test_first_use_check_and_retry(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            launcher = root / "read-text-local.sh"
            launcher.write_bytes((LOCAL / launcher.name).read_bytes())
            (root / "runtime-version").write_text("2\n")
            (root / "portable-python.sh").write_text('function portable_python { python312="$data_root/fake-python"; }\n')
            python = root / "fake-python"
            python.write_text(r'''#!/bin/zsh -f
print -r -- "$*" >> "$READTEXT_LOCAL_ROOT/events"
case "$*" in
    *"-m venv"*) stage=runtime ;;
    *"--help"*) exit 0 ;;
    *"-m pip"*) stage=dependencies ;;
    *"import mlx.core"*) stage=checking ;;
    *) exit 0 ;;
esac
if [[ "$FAIL_STAGE" == "cancel-$stage" ]]; then
    print -r -- "$$" > "$READTEXT_LOCAL_ROOT/running"
    exec /bin/sleep 10
fi
if [[ "$FAIL_STAGE" == "$stage" ]]; then exit 2; fi
if [[ "$stage" == runtime ]]; then
    for target in "$@"; do :; done
    mkdir -p "$target/bin"
    cp "$0" "$target/bin/python"
elif [[ "$stage" == checking ]]; then
    [[ "$HF_HUB_OFFLINE" == 1 && "$*" == *"mlx_audio.server"* && "$*" == *"AutoTokenizer"* ]] || exit 3
fi
''')
            python.chmod(0o700)
            stamp = root / "mlx/v2/provisioned"
            command = ["/bin/zsh", "-f", launcher, "prepare", "mlx"]
            env = dict(HOME=folder, READTEXT_LOCAL_ROOT=folder)
            def prepare(fail=""):
                return subprocess.run(command, env=dict(env, FAIL_STAGE=fail),
                                      capture_output=True, text=True, timeout=10)
            for stage, code in [("runtime", 13), ("dependencies", 15), ("checking", 16)]:
                result = prepare(stage)
                self.assertEqual(result.returncode, code, (stage, result.stderr))
                self.assertFalse(stamp.exists())
                running = root / "running"
                with subprocess.Popen(command, env=dict(env, FAIL_STAGE="cancel-"+stage),
                                      stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) as installer:
                    for _ in range(250):
                        if running.exists() and running.read_text().strip():
                            break
                        time.sleep(.01)
                    self.assertTrue(running.exists(), stage)
                    self.assertEqual(prepare().returncode, 10)
                    installer.terminate()
                    self.assertEqual(installer.wait(timeout=3), 130)
                with self.assertRaises(ProcessLookupError):
                    os.kill(int(running.read_text()), 0)
                running.unlink()
                self.assertFalse(stamp.exists())
                self.assertFalse((stamp.parent/"venv").exists())
                self.assertFalse((stamp.parent/".preparing").exists())
                self.assertFalse(list(stamp.parent.glob(".install.*")))
            result = prepare()
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout.splitlines(), ["dependencies", "checking"])
            self.assertEqual(stamp.read_text().strip(), "2")
            events = (root / "events").read_bytes()
            self.assertEqual(prepare("checking").returncode, 0)
            self.assertEqual((root / "events").read_bytes(), events)

            # Only an explicit repair may replace a provisioned runtime.
            runtime = stamp.parent
            old = runtime/"venv/old"
            old.touch()
            preserved = [root/"models/weight", runtime/"data/voice.db", runtime/"identity/pair.json",
                         root/"voicebox/v2/venv/other"]
            for item in preserved:
                item.parent.mkdir(parents=True, exist_ok=True)
                item.write_bytes(b"keep")
            command[3] = "repair"
            with (runtime/"install.lock").open("a") as lock:
                import fcntl
                fcntl.lockf(lock, fcntl.LOCK_EX)
                self.assertEqual(prepare().returncode, 10)
            previous = runtime/".repair-previous"
            previous.mkdir()
            (previous/"venv").mkdir()
            self.assertEqual(prepare().returncode, 13)
            self.assertTrue(old.exists() and (previous/"venv").exists())
            (previous/"venv").rmdir()
            (previous/".readtext-backup").touch()
            (runtime/"venv").rename(previous/"venv")
            command[3] = "prepare"
            self.assertEqual(prepare().returncode, 0)
            self.assertTrue(old.exists() and not previous.exists())
            command[3] = "repair"
            self.assertEqual(prepare("checking").returncode, 16)
            self.assertTrue(old.exists() and stamp.exists())
            with subprocess.Popen(command, env=dict(env, FAIL_STAGE="cancel-dependencies"),
                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) as installer:
                for _ in range(250):
                    if running.exists():
                        break
                    time.sleep(.01)
                self.assertTrue(running.exists())
                installer.terminate()
                self.assertEqual(installer.wait(timeout=3), 130)
            self.assertTrue(old.exists() and stamp.exists())
            result = prepare()
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertFalse(old.exists())
            self.assertEqual(stamp.read_text().strip(), "2")
            self.assertTrue(all(p.read_bytes() == b"keep" for p in preserved))

    def test_broken_interpreter_is_not_replaced_in_place(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root/"native/python").mkdir(parents=True)
            (root/"native/python/SHA256SUMS").touch()
            common = root/"tools/python-20261211-e3b0c44298fc/bin/python3.12"
            other = root/"tools/python-20261211-e3b0c44298fc-mlx/bin/python3.12"
            for path, command in [(common, "false"), (other, "true")]:
                path.parent.mkdir(parents=True)
                path.symlink_to("/usr/bin/" + command)
            script = 'set -euo pipefail; data_root="$1"; resources="$1"; service=mlx; zmodload zsh/system; source "$2"; portable_python; print "$python312"'
            result = subprocess.run(["/bin/zsh", "-f", "-c", script, "test", tmp, LOCAL/"portable-python.sh"],
                                    text=True, capture_output=True, timeout=5)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout.strip(), str(other))
            self.assertEqual(common.readlink(), Path("/usr/bin/false"))

    def test_legacy_inventory(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root/"venv").mkdir()
            verify = self.runtime_fixture(root)["verify"]
            (root/"voicebox-requirements.txt").write_text("mlx-audio==0.6.10 --hash=sha256:a\nqwen-tts-compat==0.1.1.post1 --hash=sha256:b\n")
            (root/"defer-imports.py").touch()
            (root/"voicebox-0.7.2.patch").touch()
            def matches(pkgs):
                return verify(root, root, "voicebox", pkgs, install=False)
            good = {"mlx-audio":"0.6.10", "qwen-tts-compat":"0.1.1.post1"}
            self.assertTrue(matches(good))
            self.assertFalse(matches({"mlx-audio":"0.4.1"}))
            self.assertFalse(matches({**good, "mlx-audio":"0.4.1"}))
            (root/"streaming").mkdir()
            self.assertFalse(matches(good))
            self.assertFalse((root/"venv/readtext-receipt.json").exists())

    def test_voicebox_inventory_and_launch(self):
        with tempfile.TemporaryDirectory() as tmp, chdir(tmp):
            root = Path.cwd()
            checks = self.runtime_fixture(root)
            check = checks["check"]
            receipt = root/"venv/readtext-receipt.json"
            for name in ("main.py", "services/readtext_stream.py", "utils/readtext_model_downloads.py"):
                source = root/"voicebox-0.7.2/backend"/name
                source.parent.mkdir(parents=True, exist_ok=True)
                source.touch()
            pins = checks["pinned_versions"]((LOCAL/"voicebox-requirements.txt").read_bytes())
            def packages(items):
                return [SimpleNamespace(name=k, version=v) for k, v in items]
            with (patch.object(sys, "prefix", str(root/"venv")), patch("importlib.util.find_spec"),
                  patch("importlib.metadata.distributions") as inventory):
                # An unreceipted V2 service can still launch while an update is offered.
                overlay = root/"streaming"
                overlay.mkdir()
                inventory.return_value = packages([("Pillow", "12.3.0"), ("transformers", "4.57.3"),
                                                   ("gradio", "6.17.3"), ("qwen-tts", "0.1.1")])
                check("voicebox")
                inventory.assert_not_called()
                self.assertFalse(check("voicebox", inspect=True))
                self.assertFalse(receipt.exists())
                overlay.rmdir()

                # Change only Pillow, including conflicting metadata in either order.
                complete = packages(pins.items())
                missing = [dist for dist in complete if dist.name != "pillow"]
                wrong = packages([("Pillow", "12.3.0")])
                with self.assertRaises(ValueError):
                    checks["verify"](root, LOCAL, "voicebox", {**pins, "pillow":"12.3.0"}, install=True)
                self.assertFalse(receipt.exists())
                for recorded in (False, True):
                    if recorded:
                        checks["verify"](root, LOCAL, "voicebox", pins, install=True)
                    inventory.return_value = complete
                    self.assertTrue(check("voicebox", inspect=True))
                    for broken in (missing, missing + wrong, complete + wrong, wrong + complete):
                        inventory.return_value = broken
                        if recorded:
                            with self.assertRaises(ValueError):
                                check("voicebox")
                        else:
                            self.assertFalse(check("voicebox", inspect=True))
                            self.assertFalse(receipt.exists())

    def test_previous_runtime_receipts(self):
        previous = "cebe334e618a7c3f1ae229a69e784020c7433530ecf07699706cfe07028be91b"
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root/"venv").mkdir()
            checks = self.runtime_fixture(root)
            verify = checks["verify"]
            receipt = root/"venv/readtext-receipt.json"
            for service in ("mlx", "voicebox"):
                manifest = f"{service}-requirements.txt"
                current = checks["pinned_versions"]((LOCAL/manifest).read_bytes())
                self.assertEqual(current["transformers"], "5.27.0")
                self.assertEqual(current["kernels"], "0.19.1")
                verify(root, LOCAL, service, current, install=True)
                self.assertTrue(verify(root, LOCAL, service, current, install=False))
                saved = json.loads(receipt.read_text())
                older = {**saved, "defer-imports.py": previous}
                receipt.write_text(json.dumps(older))
                if service == "mlx":
                    self.assertNotIn("pillow", current)
                    self.assertTrue(verify(root, LOCAL, service, current, install=False))
                    with self.assertRaises(ValueError):
                        verify(root, LOCAL, service, {**current, "mlx-audio":"0"}, install=False)
                    shutil.copy(LOCAL/manifest, root)
                    (root/"defer-imports.py").write_text("# unexpected change")
                    with self.assertRaises(ValueError):
                        verify(root, root, service, current, install=False)
                    receipt.unlink()
                    continue
                # Never accept the old installer paired with the new Voicebox lock.
                with self.assertRaises(ValueError):
                    verify(root, LOCAL, service, current, install=False)
                # Both older Voicebox manifests predate the Qwen compatibility patches.
                for rel in checks["QWEN_PATCHES"]:
                    (root/"venv/lib/python3.12/site-packages/qwen_tts/core"/rel).write_text("unpatched")
                previous_pins = {**current, "transformers":"5.20.2", "pillow":"13.0.0"}
                del previous_pins["kernels"], previous_pins["unidic-lite"]
                for digest, dictionary in (
                    ("7daec4c85856863994cad50a51b3396407e7f58ad4996272ff47d89ff89a20d1", {"unidic-lite":"1.0.8"}),
                    ("ba8ec15f2f9b7f2e6bcceb1fc11980d3cd52a66114c600604a26ba2340f08b4f", {"unidic":"1.1.0"}),
                ):
                    old = previous_pins | dictionary
                    older[manifest] = digest
                    receipt.write_text(json.dumps(older))
                    before = receipt.read_bytes()
                    self.assertFalse(verify(root, LOCAL, service, old, install=False))
                    for wrong in (current, {**old, "fugashi":"0"}, {**old, "pillow":"12.3.0"},
                                  {k:v for k,v in old.items() if k != "pillow"}):
                        with self.assertRaises(ValueError):
                            verify(root, LOCAL, service, wrong, install=False)
                    with self.assertRaises(ValueError):
                        verify(root, LOCAL, service, old, install=True)
                    self.assertEqual(receipt.read_bytes(), before)
                    for key in older:
                        receipt.write_text(json.dumps({**older, key:"0"*64}))
                        with self.assertRaises(ValueError):
                            verify(root, LOCAL, service, old, install=False)
                    receipt.write_text(json.dumps({**saved, manifest:digest}))
                    with self.assertRaises(ValueError):
                        verify(root, LOCAL, service, old, install=False)

    def test_voicebox_patch_integrity(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            checks = self.runtime_fixture(root)
            current = checks["pinned_versions"]((LOCAL/"voicebox-requirements.txt").read_bytes())
            def verify(install=False):
                return checks["verify"](root, LOCAL, "voicebox", current, install=install)
            verify(install=True)
            (root/"streaming").mkdir()
            with self.assertRaises(ValueError):
                verify()
            (root/"streaming").rmdir()
            # The same wheel version can be reinstalled without either patch.
            core = root/"venv/lib/python3.12/site-packages/qwen_tts/core"
            self.assertEqual(len(checks["QWEN_PATCHES"]), 2)
            for rel in checks["QWEN_PATCHES"]:
                original = (core/rel).read_bytes()
                (core/rel).write_text("unpatched")
                with self.assertRaises(ValueError):
                    verify()
                (core/rel).write_bytes(original)
            self.assertTrue(verify())
            receipt = root/"venv/readtext-receipt.json"
            receipt.unlink()
            (core/"models/modeling_qwen3_tts.py").unlink()
            self.assertFalse(verify())
            with self.assertRaises(ValueError):
                verify(install=True)
            self.assertFalse(receipt.exists())

    def test_receipt_links(self):
        verify = runpy.run_path(str(LOCAL/"runtime-check.py"))["verify"]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root/"venv").mkdir()
            (root/"mlx-requirements.txt").write_text("mlx==1")
            (root/"defer-imports.py").touch()
            receipt = root/"venv/readtext-receipt.json"
            outside = root/"unrelated"
            outside.write_text("keep")
            receipt.symlink_to(outside)
            with self.assertRaises((ValueError, FileExistsError)):
                verify(root, root, "mlx", {"mlx":"1"}, install=True)
            self.assertEqual(outside.read_text(), "keep")
            outside.unlink()
            with self.assertRaises(ValueError):
                verify(root, root, "mlx", {"mlx":"1"}, install=False)
            receipt.unlink()
            outside.write_text("keep")
            receipt.hardlink_to(outside)
            with self.assertRaises((ValueError, FileExistsError)):
                verify(root, root, "mlx", {"mlx":"1"}, install=True)
            self.assertEqual(outside.read_text(), "keep")

    def test_runtime_receipt(self):
        verify = runpy.run_path(str(LOCAL/"runtime-check.py"))["verify"]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root/"venv").mkdir()
            (root/"mlx-requirements.txt").write_text("mlx-audio==1.0 --hash=sha256:abc\n")
            (root/"defer-imports.py").write_text("# fixture")
            receipt = root/"venv/readtext-receipt.json"
            packages = {"mlx-audio":"1.0"}
            with (root/"mlx-requirements.txt").open("a") as manifest:
                manifest.write("en_core_web_sm @ https://example.invalid/en_core_web_sm-3.9.1-py3-none-any.whl#sha256=abc\n")
            packages["en-core-web-sm"] = "3.9.1"
            self.assertTrue(verify(root, root, "mlx", packages, install=False))
            self.assertFalse(verify(root, root, "mlx", {}, install=False))
            self.assertFalse(receipt.exists())
            verify(root, root, "mlx", packages, install=True)
            self.assertTrue(receipt.is_file())
            for wrong in [{}, {**packages, "mlx-audio":"2.0"}, {**packages, "en-core-web-sm":"3.8.0"}]:
                with self.assertRaises(ValueError):
                    verify(root, root, "mlx", wrong, install=False)
            (root/"defer-imports.py").write_text("# changed")
            with self.assertRaises(ValueError):
                verify(root, root, "mlx", packages, install=False)

    def test_desktop(self):
        self.assertEqual(assess["BASELINES"]["voicebox"]["brave"], .623)
        self.assertEqual(assess["BASELINES"]["mlx"]["textedit"], .743)
        fixture = json.loads((ROOT/"Tests/Fixtures/desktop-trial.json").read_text())
        r, ref = fixture["record"], fixture["reference"]
        check = assess["assess_trial"]
        self.assertTrue(check(r,ref)["passed"])
        self.assertFalse(check(r,{})["passed"])
        for k,v in [("firstWordLagMs",-1),("firstWordLagMs",101),("backAfterHandoff",True),
                    ("paintedDuringQuiet",True),("keyToVoice",2)]:
            self.assertFalse(check(dict(r,**{k:v}),ref)["passed"])
        self.assertTrue(check(dict(r,firstWordLagMs=100),ref)["passed"])

    def test_group_limits(self):
        fixture = json.loads((ROOT/"Tests/Fixtures/desktop-trial.json").read_text())
        with tempfile.TemporaryDirectory() as folder:
            directory = Path(folder)
            references = []
            for app, limit in (("textedit",.809), ("brave",.723)):
                for i in range(1,4):
                    name = f"{app}-{i}"
                    rec = dict(fixture["record"], recording=name, keyToVoice=limit)
                    (directory/(name+".json")).write_text(json.dumps(rec))
                    references.append(json.dumps(dict(recording=name, wordOnsets=fixture["reference"])))
            (directory/"references.jsonl").write_text("\n".join(references))
            def passed():
                return subprocess.run([sys.executable, str(ROOT/"Scripts/assess-desktop.py"),
                    "--provider", "voicebox", folder], capture_output=True).returncode == 0
            self.assertTrue(passed())
            for i in (1,2):
                file = directory/f"brave-{i}.json"
                file.write_text(json.dumps(dict(json.loads(file.read_text()), keyToVoice=.724)))
            self.assertFalse(passed())
            file.write_text(json.dumps(dict(rec, recording="brave-1")))
            self.assertFalse(passed())
            file.unlink()
            self.assertFalse(passed())

    def test_completion(self):
        protect = runpy.run_path(str(LOCAL/"managed.py"))["protect"]
        async def check(service, status, streaming, interrupted):
            messages = []
            async def send(msg):
                messages.append(msg)
            async def synth(scope, receive, send):
                await send(dict(type="http.response.start", status=status, headers=[(b"content-length", b"4")]))
                await send(dict(type="http.response.body", body=b"RIFF", more_body=streaming))
                if streaming and not interrupted:
                    await send(dict(type="http.response.body", body=b""))
            app = protect(synth, service, {"speech":"fixture"})
            await app(dict(type="http", method="POST", path="/v1/audio/speech",
                           headers=[(b"authorization",b"Bearer fixture"),(b"x-read-text-stream",b"1")]),None,send)
            body = b"".join(msg.get("body",b"") for msg in messages)
            self.assertEqual(body, b"RIFFRT-SPEECH-OK" if status == 200 and not interrupted else b"RIFF")
            if status == 200:
                self.assertNotIn(b"content-length",dict(messages[0]["headers"]))
        for service in ("mlx","voicebox"):
            for args in [(200,True,False),(200,False,False),(200,True,True),(500,False,False)]:
                asyncio.run(check(service,*args))

    def test_purpose_separation(self):
        protect = runpy.run_path(str(LOCAL/"managed.py"))["protect"]
        async def check(name):
            calls = []
            async def endpoint(scope, receive, send):
                calls.append(scope["path"])
                self.assertNotIn(b"authorization", dict(scope["headers"]))
                await send({"status": 204})
            pair = {"speech":"read-only", "manage":"manage-only"}
            app = protect(endpoint, name, pair)
            management = ("DELETE","/v1/models") if name=="mlx" else ("GET","/models/status")
            for method,path,purpose in [("POST","/v1/audio/speech","speech"), (*management,"manage")]:
                for key, token in pair.items():
                    result = []
                    async def send(message):
                        result.append(message)
                    await app(dict(type="http", method=method, path=path,
                                   headers=[(b"authorization", b"Bearer "+token.encode())]), None, send)
                    self.assertEqual(result[0]["status"], 204 if key==purpose else 403)
            self.assertEqual(calls, ["/v1/audio/speech",management[1]])
        for name in ("mlx","voicebox"):
            asyncio.run(check(name))

    def test_guard(self):
        module = runpy.run_path(str(LOCAL/"managed.py"))
        with tempfile.TemporaryDirectory() as tmp:
            pair = module["identity"](Path(tmp))
            assert pair == module["identity"](Path(tmp))
            async def accepted(scope, receive, send):
                await send({"status": 204})
            app = module["protect"](accepted, "voicebox", pair)
            async def call(method, path, key, origin=False):
                headers = [(b"authorization", b"Bearer " + key.encode())]
                if origin:
                    headers.append((b"origin",b"null"))
                result = []
                async def send(x):
                    result.append(x)
                await app(dict(type="http", method=method, path=path, headers=headers),None,send)
                return result[0]["status"]
            for method,path,token,allowed in [
                ("GET","/health","speech",True), ("POST","/v1/audio/speech","speech",True),
                ("POST","/readtext/shared-qwen","manage",True),
                ("POST","/readtext/shared-qwen","speech",False),
                ("POST","/models/download","speech",False),("DELETE","/models/kokoro","speech",False),
                ("POST","/models/download/cancel","manage",True),("GET","/models/progress/kokoro","manage",True),
                ("DELETE","/models/kokoro","manage",False),
                ("DELETE","/readtext/loaded-models/kokoro","speech",False),
                ("DELETE","/readtext/loaded-models/kokoro","manage",True),("GET","/unknown","manage",False)]:
                self.assertEqual(asyncio.run(call(method,path,pair[token])), 204 if allowed else 403)
                self.assertEqual(asyncio.run(call(method,path,"")),403)
                self.assertEqual(asyncio.run(call(method,path,pair[token],True)),403)

            # Neither credential grants access to Voicebox image uploads or profile imports.
            backend = AsyncMock()
            app = module["protect"](backend, "voicebox", pair)
            for path in ("/profiles/test/avatar", "/profiles/import"):
                for token in ("speech", "manage"):
                    self.assertEqual(asyncio.run(call("POST", path, pair[token])), 403)
            backend.assert_not_called()

            app = module["protect"](accepted, "voicebox", pair, pending=lambda name: name == "kokoro")
            self.assertEqual(asyncio.run(call("DELETE","/readtext/loaded-models/kokoro",pair["manage"])),409)
            self.assertEqual(asyncio.run(call("DELETE","/readtext/loaded-models/other",pair["manage"])),204)
            app = module["protect"](accepted, "voicebox", pair, pending=lambda name: name == "qwen-custom-voice-0.6B")
            self.assertEqual(asyncio.run(call("POST","/readtext/shared-qwen",pair["manage"])),409)


    def test_voicebox_unload(self):
        # Capture the registered handler without importing a speech engine or binding a socket.
        main = runpy.run_path(str(LOCAL/"managed.py"))["main"]
        routes = {}
        def register(path):
            return lambda handler: routes.setdefault(path, handler)
        class Rejected(Exception):
            def __init__(self, status_code):
                self.status = status_code
        class Server:
            def __init__(self, config): pass
            def run(self): pass

        qwen = SimpleNamespace(hf_repo_id="test/model")
        kokoro = SimpleNamespace(hf_repo_id="test/kokoro")
        stream = SimpleNamespace(MODEL_NAME="qwen", state=Mock(return_value="warming"),
                                 prepare=Mock(), discard=AsyncMock())
        backend = SimpleNamespace(base=SimpleNamespace(), unload_model_by_config=Mock(),
                                  get_model_config={"qwen":qwen, "kokoro":kokoro}.get)
        modules = {"backend.backends": backend, "backend.services": SimpleNamespace(readtext_stream=stream),
                   "backend.main": SimpleNamespace(app=SimpleNamespace(delete=register, post=register),
                                                   config=Mock(), database=Mock()),
                   "backend.utils": SimpleNamespace(download_state=Mock()),
                   "fastapi": SimpleNamespace(HTTPException=Rejected),
                   "uvicorn": SimpleNamespace(Server=Server, Config=Mock())}
        with (tempfile.TemporaryDirectory() as tmp, chdir(tmp), patch.dict(sys.modules, modules),
              patch.dict(main.__globals__, configure_voicebox=Mock(), identity=Mock()),
              patch.dict(os.environ, {"HOME":tmp,"TMPDIR":tmp}, clear=True),
              patch.object(sys, "argv", ["managed.py","voicebox","28583"]),
              patch.object(runpy, "run_path", return_value={"check":Mock()})):
            main()
            unload = routes["/readtext/loaded-models/{model_name}"]
            for name, repo, code in [("absent","test/model",404), ("qwen","other/model",404),
                                     ("qwen","test/model",409)]:
                with self.assertRaises(Rejected) as error:
                    asyncio.run(unload(name, repo))
                self.assertEqual(error.exception.status, code)
            backend.unload_model_by_config.assert_not_called()
            stream.discard.assert_not_awaited()
            asyncio.run(unload("kokoro", "test/kokoro"))
            backend.unload_model_by_config.assert_called_once_with(kokoro)
            backend.unload_model_by_config.reset_mock()
            stream.discard.assert_not_awaited()
            stream.state.return_value = "ready"
            self.assertEqual(asyncio.run(unload("qwen", "test/model")), {"repository":"test/model"})
            stream.discard.assert_awaited_once()
            backend.unload_model_by_config.assert_called_once_with(qwen)
            self.assertEqual(list(Path(tmp).iterdir()), [])

    def test_lifetime(self):
        module = runpy.run_path(str(LOCAL/"managed.py"))
        owner = b"fixture"
        busy, stops, alarms = [], [], []

        class Alarm:
            def __init__(self, delay, action):
                self.delay = delay
                self.fire = action
                self.cancelled = False
                alarms.append(self)

            def cancel(self):
                self.cancelled = True

        def make():
            return module["Lifetime"](owner, lambda: bool(busy), lambda: stops.append(1), Alarm)

        def disconnect(life, commands=b""):
            # Drive the actual pipe callback without a wall-clock wait for the idle timeout.
            from unittest.mock import Mock
            reader, writer = os.pipe()
            with os.fdopen(reader, "rb"):
                with os.fdopen(writer, "wb") as app:
                    app.write(commands)
                loop = Mock()
                life.listen(loop, reader)
                receive = loop.add_reader.call_args.args[1]
                if commands:
                    receive()
                receive()  # EOF
                loop.remove_reader.assert_called_once_with(reader)

        async def check():
            life = make()
            life.command(b"i")
            timer = alarms[-1]
            self.assertEqual(timer.delay, 60)
            life.command(b"h")  # return just before the deadline
            self.assertTrue(timer.cancelled)
            life.command(b"i")
            life.begin(owner)
            self.assertTrue(alarms[-1].cancelled)
            life.end()
            self.assertEqual(alarms[-1].delay, 60)
            busy.append(1)
            alarms[-1].fire()
            self.assertFalse(stops)
            busy.clear()
            alarms[-1].fire()
            self.assertEqual(alarms[-1].delay, 60)
            alarms[-1].fire()
            self.assertEqual(stops, [1])
            self.assertFalse(life.begin(owner))

            life = make()
            life.begin(owner)
            disconnect(life, b"q")
            self.assertEqual(stops, [1])
            life.end()
            self.assertEqual(stops, [1,1])
            life = make()
            life.command(b"i")
            life.begin(None)
            life.end()
            life.command(b"q")
            self.assertEqual(stops, [1,1])
            self.assertTrue(alarms[-1].cancelled)

            life = make()
            life.begin(owner)
            disconnect(life)
            self.assertIsNone(life.timer)
            busy.append(1)  # download or warm-up outlives the request
            life.end()
            self.assertEqual(life.timer.delay, 1)
            busy.clear()
            life.timer.fire()
            self.assertEqual(life.timer.delay, 60)
            self.assertEqual(stops, [1,1])
            life.timer.fire()
            self.assertEqual(stops, [1,1,1])

            life = make()
            life.command(b"i")
            timer = life.timer
            disconnect(life)
            self.assertIs(life.timer, timer)  # preserve an existing deadline

            life = make()
            life.command(b"i")
            disconnect(life, b"m")  # manual mode cancels an existing idle timer
            self.assertIsNone(life.timer)
            for client in (None, b"other"):
                life = make()
                disconnect(life, b"mh")  # automatic management was re-enabled
                timer = life.timer
                self.assertEqual(timer.delay, 60)
                self.assertTrue(life.begin(client))
                life.end()
                self.assertTrue(timer.cancelled)
                self.assertIsNone(life.timer)
            self.assertEqual(stops, [1,1,1])
        asyncio.run(check())

    def test_control_pipe_and_shared_service(self):
        module = runpy.run_path(str(LOCAL/"managed.py"))

        async def check(shared, abrupt=False):
            loop = asyncio.get_running_loop()
            stopped, started, release = asyncio.Event(), asyncio.Event(), asyncio.Event()
            def schedule(delay, action):
                self.assertEqual(delay, 60)
                return loop.call_soon(action)
            received = asyncio.Event()
            class Listener(module["Lifetime"]):
                def command(self, mode):
                    super().command(mode)
                    received.set()
            life = Listener(b"app", lambda: False, stopped.set, schedule)

            async def synth(scope, receive, send):
                self.assertEqual(scope["headers"], [])
                started.set()
                await release.wait()
                await send(dict(type="http.response.start", status=200))
                await send(dict(type="http.response.body", body=b""))

            app = module["protect"](synth, "mlx", {"speech":"fixture", "manage":"manage"}, lifetime=life)

            async def request(client, key=b"fixture"):
                status = []
                async def send(message):
                    if "status" in message:
                        status.append(message["status"])
                headers = [(b"authorization", b"Bearer "+key), (b"x-read-text-client", client)]
                method, path = ("DELETE", "/v1/models") if key == b"manage" else ("POST", "/v1/audio/speech")
                await app(dict(type="http", method=method, path=path, headers=headers), None, send)
                return status

            self.assertEqual(await request(b"other", b"invalid"), [403])
            job = asyncio.create_task(request(b"other" if shared else b"app"))
            await asyncio.wait_for(started.wait(), 1)
            self.assertEqual(await request(b"app", b"manage"), [409])
            reader, writer = os.pipe()
            try:
                life.listen(loop, reader)
                if abrupt:
                    os.close(writer)
                    writer = None
                else:
                    os.write(writer, b"ihq")
                mode = b"i" if abrupt else b"q"
                await asyncio.wait_for(received.wait(), 3)
                self.assertEqual(life.mode, mode)
                self.assertFalse(stopped.is_set())
                release.set()
                self.assertEqual(await job, [200])
                if not shared:
                    await asyncio.wait_for(stopped.wait(), 1)
                else:
                    self.assertEqual(await request(b"app", b"manage"), [409])
                self.assertEqual(stopped.is_set(), not shared)
                self.assertEqual(await request(b"app"), [200 if shared else 503])
            finally:
                loop.remove_reader(reader)
                os.close(reader)
                if writer is not None:
                    os.close(writer)
        asyncio.run(check(False))
        asyncio.run(check(True))
        asyncio.run(check(False, abrupt=True))
        asyncio.run(check(True, abrupt=True))

    def test_resume_integrity(self):
        # Exercise the real prefix selection and verification with a memory-only transport.
        enable = runpy.run_path(str(LOCAL/"hub_transfer.py"))["enable_resume"]
        payload = b"synthetic weight"
        digest = hashlib.sha256(payload).hexdigest()
        with tempfile.TemporaryDirectory() as tmp:
            cache = Path(tmp).resolve()
            blobs = cache/"models--test--fixture/blobs"
            blobs.mkdir(parents=True)
            old = blobs/(digest+".aaaaaaaa.incomplete")
            new = blobs/(digest+".bbbbbbbb.incomplete")
            offsets = []
            def write(url, out, resume_size=0, **kwargs):
                offsets.append(resume_size)
                out.write(response[resume_size:])
            hub = SimpleNamespace(http_get=write)
            package = SimpleNamespace(__version__="2.6.0", file_download=hub)
            with patch.dict(sys.modules, {"huggingface_hub":package}):
                enable(cache)
            for prefix, response, expected in [(payload[:3], payload, [3]), (b"bad", payload, [3,0]),
                                                (b"bad", b"x"*len(payload), [3,0])]:
                offsets.clear()
                old.write_bytes(prefix)
                with new.open("wb") as out:
                    if response == payload:
                        hub.http_get("fixture", out, expected_size=len(payload))
                        self.assertEqual(new.read_bytes(), payload)
                    else:
                        with self.assertRaisesRegex(OSError, "verification"):
                            hub.http_get("fixture", out, expected_size=len(payload))
                self.assertEqual(offsets, expected)
                self.assertEqual(old.read_bytes(), prefix)

    def test_retried_weight_downloads(self):
        import fcntl
        import hashlib
        check = runpy.run_path(str(LOCAL/"managed.py"))["has_in_progress_download"]
        with tempfile.TemporaryDirectory() as tmp:
            cache = Path(tmp)
            repo = "models--mlx-community--Qwen"
            blobs = cache / repo / "blobs"
            blobs.mkdir(parents=True)
            self.assertFalse(check(blobs))
            data = b"complete model"
            digest = hashlib.sha256(data).hexdigest()
            completed = blobs / digest
            partial = blobs / (digest + ".6a2dbfdf.incomplete")
            partial.touch()
            self.assertTrue(check(blobs))
            completed.write_bytes(data)
            self.assertFalse(check(blobs))
            lock = cache / ".locks" / repo / (digest + ".lock")
            lock.parent.mkdir(parents=True)
            with lock.open("w") as writer:
                fcntl.flock(writer, fcntl.LOCK_EX)
                self.assertTrue(check(blobs))
            self.assertFalse(check(blobs))
            completed.write_bytes(b"damaged model!")
            self.assertTrue(check(blobs))
            completed.unlink()
            completed.symlink_to(partial)
            self.assertTrue(check(blobs))
            completed.unlink()
            completed.write_bytes(data)
            old = blobs / (digest + ".incomplete")
            old.write_bytes(b"partial")
            self.assertFalse(check(blobs))
            self.assertEqual(old.read_bytes(), b"partial")
            self.assertTrue(partial.exists())
            (blobs / "unknown.incomplete").touch()
            self.assertTrue(check(blobs))

    def test_cross_service_retry(self):
        import fcntl
        import hashlib
        from types import SimpleNamespace
        managed = runpy.run_path(str(LOCAL/"managed.py"))
        check = managed["check_shared_qwen"]
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)/"models--fixture"
            revision = "a"*40
            snapshot = repo/"snapshots"/revision
            marker = repo/".voicebox/downloading-main"
            marker.parent.mkdir(parents=True)
            marker.touch()
            (repo/"refs").mkdir()
            ref = repo/"refs/main"
            ref.write_text(revision)
            files = {"model.safetensors": b"weight", "speech_tokenizer/model.safetensors": b"token"}
            manifest = {k: (len(v), hashlib.sha256(v).hexdigest()) for k, v in files.items()}
            def publish(model):
                self.assertEqual(model, "fixture")
                marker.unlink()
                return True
            state = SimpleNamespace(repo_cache_dir=lambda _: repo, mark_download_verified=publish)
            def verify():
                return check(state, "fixture", revision, manifest)
            self.assertEqual(verify()["missing_bytes"], 11)
            snapshot.mkdir(parents=True)
            (snapshot/"model.safetensors").write_bytes(b"weight")
            self.assertEqual(verify()["missing_bytes"], 5)
            token = snapshot/"speech_tokenizer/model.safetensors"
            blobs = repo/"blobs"
            blobs.mkdir()
            digest = manifest["speech_tokenizer/model.safetensors"][1]
            detached = blobs/digest
            detached.write_bytes(b"wrong")
            self.assertEqual(verify()["missing_bytes"], 5)
            detached.write_bytes(b"token")
            self.assertEqual(verify(), {"repaired": False, "missing_bytes": 0, "cache_ready": True})
            self.assertTrue(marker.exists())
            writer_lock = repo.parent/".locks"/repo.name/(digest+".lock")
            writer_lock.parent.mkdir(parents=True, exist_ok=True)
            with writer_lock.open("w") as writer:
                fcntl.flock(writer, fcntl.LOCK_EX)
                self.assertTrue(verify().get("busy"))
            detached.unlink()
            token.parent.mkdir()
            token.write_bytes(b"wrong")
            self.assertFalse(verify()["repaired"])
            token.write_bytes(b"token")
            ref.write_text("b"*40)
            self.assertFalse(verify()["repaired"])
            ref.write_text(revision)
            lock = repo.parent/".locks"/repo.name/(manifest["model.safetensors"][1]+".lock")
            lock.parent.mkdir(parents=True, exist_ok=True)
            with lock.open("w") as writer:
                fcntl.flock(writer, fcntl.LOCK_EX)
                self.assertTrue(verify().get("busy"))
                self.assertFalse(verify()["repaired"])
            self.assertTrue(marker.exists())
            outside = Path(tmp)/"outside"
            token.rename(outside)
            token.symlink_to(outside)
            self.assertFalse(verify()["repaired"])
            token.unlink()
            outside.rename(token)
            self.assertFalse(check(state, "fixture", revision, manifest, resume=True)["repaired"])
            self.assertTrue(marker.exists())
            self.assertEqual(verify(), {"repaired": True, "missing_bytes": 0})
            self.assertFalse(marker.exists())
            self.assertFalse(verify()["repaired"])
            self.assertTrue(check(state, "fixture", revision, manifest, resume=True)["repaired"])
            token.write_bytes(b"wrong")
            self.assertFalse(check(state, "fixture", revision, manifest, resume=True)["repaired"])

            # Build 41 finished the pinned snapshot but left no default ref.
            marker.touch()
            ref.unlink()
            token.write_bytes(b"wrong")
            self.assertFalse(verify()["repaired"])
            self.assertFalse(ref.exists())
            token.write_bytes(b"token")
            with lock.open("w") as writer:
                fcntl.flock(writer, fcntl.LOCK_EX)
                self.assertTrue(verify().get("busy"))
                self.assertFalse(ref.exists())
            ref.symlink_to(outside)
            self.assertFalse(verify()["repaired"])
            self.assertFalse(outside.exists())
            ref.unlink()
            ref.parent.rmdir()
            self.assertEqual(verify(), {"repaired": True, "missing_bytes": 0})
            self.assertEqual(ref.read_text(), revision)
            self.assertFalse(marker.exists())

            # A failed backend confirmation must fail the worker, even at 100%.
            marker.touch()
            stream = SimpleNamespace(MODEL_ID="fixture", REVISION=revision)
            wrap = managed["require_qwen_verification"]
            wrap.__globals__.update(QWEN_FILES=manifest, QWEN_REVISION=revision)
            state.mark_download_verified = lambda _: False
            wrap(state, stream)
            with self.assertRaises(OSError):
                state.mark_download_verified("fixture")
            self.assertTrue(marker.exists())

    def test_locked(self):
        checks = runpy.run_path(str(LOCAL/"runtime-check.py"))
        pins = []
        for f in LOCAL.glob("*requirements.txt"):
            versions = checks["pinned_versions"](f.read_bytes())
            for line in f.read_text().splitlines():
                if line and not line.startswith("#"):
                    self.assertRegex(line, r'--hash=sha256:[a-f0-9]{64}$')
                    name = checks["normalize"](line.split()[0].partition("==")[0])
                    pins.append((f.name, name, versions[name], line[-64:]))
        with (ROOT/"docs/COMPONENTS.csv").open(newline="") as source:
            self.assertCountEqual(pins, [
                (file, checks["normalize"](row["Package"]), row["Version"], row["Pinned input SHA-256"])
                for row in csv.DictReader(source) for file in row["Input manifests"].split(" / ")
            ])

if __name__=="__main__":
    unittest.main()
