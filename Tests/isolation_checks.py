"""Exercise the optional check clients without starting a service or using real credentials."""
import asyncio
import base64
import json
import os
from pathlib import Path
import runpy
import ssl
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

TESTS = Path(__file__).resolve().parent
sys.path.insert(0, str(TESTS))
import isolated_runtime as runtime
import managed_integration as integration
import retention_checks as retention


class Isolation(unittest.TestCase):
    def setUp(self):
        temp = self.enterContext(tempfile.TemporaryDirectory())
        self.base = Path(temp).resolve()
        self.build = self.base/".build"
        self.enterContext(patch.object(runtime, "BUILD", self.build))
        self.root = self.build/"temporary runtime"
        self.root.mkdir(parents=True)
        self.marker = self.root/".read-text-test"
        self.marker.touch()

    def test_scope_and_links(self):
        self.assertEqual(runtime.test_root(self.root), self.root)
        elsewhere = self.base/"elsewhere/.build/fixture"
        elsewhere.mkdir(parents=True)
        (elsewhere/self.marker.name).touch()
        alias = self.build/"alias"
        alias.symlink_to(self.root)
        for path in (self.build, elsewhere, alias, self.root/".."/self.root.name):
            with self.assertRaises(ValueError):
                runtime.test_root(path)
        sentinel = self.base/"untouched"
        sentinel.write_text("original")
        link = self.root/"models"
        link.symlink_to(self.base)
        with self.assertRaises(ValueError):
            runtime.test_root(self.root)
        link.unlink()
        link.mkdir()
        target = link/"blob"
        target.touch()
        (link/"snapshot").symlink_to(target)
        self.assertEqual(runtime.test_root(self.root), self.root)
        target.unlink()
        target.hardlink_to(sentinel)
        with self.assertRaises(ValueError):
            runtime.test_root(self.root)
        target.unlink()
        target.touch()
        self.marker.unlink()
        with self.assertRaises(ValueError):
            runtime.test_root(self.root)
        self.marker.symlink_to(target)
        with self.assertRaises(ValueError):
            runtime.test_root(self.root)
        self.assertEqual(sentinel.read_text(), "original")

    def test_validate_all_arguments_first(self):
        resources = TESTS.parent/"Resources/LocalSpeech"
        with patch.object(integration, "check") as connect, patch("subprocess.Popen") as launch:
            for port in (0, 443, 8000, 17494, 28582, 65536):
                with self.assertRaises(ValueError):
                    integration.main(self.root, 28582, port)
            for cases in ([], ["mlx:normal","voicebox:../invalid"], ["unknown:auto"]):
                with self.assertRaises(ValueError):
                    retention.main(self.root, resources, *cases)
            # MLX is prepared. An incomplete second service must prevent even the first launch.
            mlx = self.root/"mlx/v2"
            (mlx/"venv/bin").mkdir(parents=True)
            python = self.root/"tools/python"
            python.parent.mkdir()
            python.touch(mode=0o700)
            (mlx/"venv/bin/python").symlink_to(python)
            stamp = mlx/"provisioned"
            for invalid in (b" 2", b"2 ", b"2\r\n"):
                stamp.write_bytes(invalid)
                with self.assertRaises(ValueError):
                    retention.main(self.root, resources, "mlx:normal")
            stamp.write_bytes(b"2\n")
            runtime.check_installed(self.root, ["mlx"], resources)
            with patch.object(sys, "argv", ["portable_smoke.py", str(self.root), str(resources)]):
                with self.assertRaises(ValueError):
                    runpy.run_path(str(TESTS/"portable_smoke.py"))
            (mlx/".repair-previous").mkdir()
            with self.assertRaises(ValueError):
                retention.main(self.root, resources, "mlx:normal")
            connect.assert_not_called()
            launch.assert_not_called()

    def test_check_both_listeners_before_requests(self):
        # First listener matches. The second belongs to another runtime.
        with (patch("subprocess.check_output", side_effect=[b"10\n", b"10\n", b"11\n",
                                                           subprocess.CalledProcessError(1, "lsof")]),
              patch.object(integration, "check") as client):
            with self.assertRaises(ValueError):
                integration.main(self.root, 28582, 28583)
            client.assert_not_called()

    def test_child_environment(self):
        home = self.root/"scratch"
        with patch.dict(os.environ, HF_TOKEN="fixture", OPENAI_API_KEY="fixture", HF_HOME="elsewhere"):
            for owned in (True, False):
                env = runtime.offline_environment(self.root, home, owned)
                self.assertFalse({"HF_TOKEN", "OPENAI_API_KEY", "HF_HOME"}.intersection(env))
                self.assertEqual(Path(env["HOME"]), home)
                self.assertEqual(Path(env["TMPDIR"]), home)
                self.assertEqual(Path(env["READTEXT_LOCAL_ROOT"]), self.root)
                self.assertEqual((env["HF_HUB_OFFLINE"], env["TRANSFORMERS_OFFLINE"]), ("1", "1"))
                self.assertEqual(env.get("READTEXT_CONTROL_OWNER"), runtime.OWNER if owned else None)

    def test_retention(self):
        home = self.root/"home"
        home.mkdir()
        output = home/"log"
        output.write_bytes(b"x" * (262144 - 4) + retention.inputs[1])
        with self.assertRaisesRegex(AssertionError, "Marker"):
            retention.scan(self.root, home)
        output.unlink()
        (home/"unexpected.wav").touch()
        with self.assertRaisesRegex(AssertionError, "audio"):
            retention.scan(self.root, home)
        (home/"unexpected.wav").unlink()
        # A service may create links after preflight. Never follow them during the scan.
        output.hardlink_to(self.marker)
        with self.assertRaises(ValueError):
            retention.scan(self.root, home)
        output.unlink()
        (self.root/"hugging-face").symlink_to(self.base)
        with self.assertRaises(ValueError):
            retention.scan(self.root, home)

    def test_client_identity_and_permissions(self):
        managed = runpy.run_path(str(TESTS.parent/"Resources/LocalSpeech/managed.py"))
        pair = dict(speech="say", manage="admin")
        services = {}
        async def endpoint(scope, receive, send):
            path = scope["path"]
            data = {
                "/models/cache-dir": json.dumps({"path":str(self.root/"models")}).encode(),
                "/readtext/stream": b'{"state":"ready","model":"qwen-custom-voice-0.6B"}',
                "/v1/audio/speech": b"RIFFpacketRIFFpacket",
            }.get(path, b"")
            code = 404 if scope["method"] == "DELETE" else 200
            await send({"type":"http.response.start", "status":code})
            await send({"type":"http.response.body", "body":data})

        for provider in ("mlx", "voicebox"):
            folder = self.root/provider/"v2/identity"
            folder.mkdir(parents=True)
            (folder/"pair.json").write_text(json.dumps(dict(pair, pin=base64.b64encode(provider.encode()).decode())))
            life = managed["Lifetime"](b"isolated-check", lambda: False, None, None)
            services[provider] = managed["protect"](endpoint, provider, pair, lifetime=life)
        requests = []
        def connect(host, port, timeout, context):
            self.assertEqual(host, "127.0.0.1")
            provider = {28582:"mlx", 28583:"voicebox"}[port]
            conn = Mock()
            conn.sock.getpeercert.return_value = provider.encode()

            def request(method, path, body, headers):
                auth = headers.get("Authorization")
                if auth:
                    self.assertEqual(headers.get("X-Read-Text-Client"), "isolated-check")
                requests.append((provider, method, path, auth))
                scope = dict(type="http", method=method, path=path.partition("?")[0],
                             headers=[(k.lower().encode(), v.encode()) for k,v in headers.items()])
                async def send(event):
                    if "status" in event:
                        conn.getresponse.return_value.status = event["status"]
                    else:
                        conn.getresponse.return_value.read.return_value = event["body"]
                asyncio.run(services[provider](scope, None, send))
            conn.request.side_effect = request
            return conn

        with (patch.object(integration, "check_listener"),
              patch.object(ssl, "create_default_context", side_effect=lambda cadata: cadata),
              patch("http.client.HTTPSConnection", side_effect=connect), patch("builtins.print")):
            integration.main(self.root, 28582, 28583)
        for name, path in [("mlx", "/v1/models?model_name=readtext-absent"),
                           ("voicebox", "/readtext/loaded-models/readtext-absent?repository=test%2Fabsent")]:
            for key in ("Bearer say", "Bearer admin"):
                self.assertIn((name, "DELETE", path, key), requests)
            self.assertEqual(requests.count((name, "POST", "/v1/audio/speech", "Bearer say")), 2)


if __name__ == "__main__":
    unittest.main()
