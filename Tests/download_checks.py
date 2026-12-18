"""Exercise the pinned Hub transfer with a loopback-only fixture. No model files."""
import hashlib
import json
import os
from unittest.mock import patch
from types import SimpleNamespace
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
import threading
import time
import unittest

from huggingface_hub import __version__, file_download as hub

LEGACY = __version__ == "0.36.2"

RESOURCES = Path(__file__).resolve().parents[1] / "Resources"
HELPER = RESOURCES / "LocalSpeech/hub_transfer.py"
PAYLOAD = bytes(range(256)) * 1024
DIGEST = hashlib.sha256(PAYLOAD).hexdigest()


def transfer(cache, url):
    runpy.run_path(str(HELPER))["enable_resume"](cache)
    # An interrupted fixture has no shared progress console or multiprocessing peers.
    from tqdm import tqdm
    tqdm.set_lock(threading.RLock())
    hub.constants.DOWNLOAD_CHUNK_SIZE = 4096
    dest = cache / "models--test--fixture/blobs" / DIGEST
    dest.parent.mkdir(parents=True, exist_ok=True)
    hub._download_to_tmp_and_move(dest.with_suffix(".incomplete"), dest, url, headers={}, expected_size=len(PAYLOAD),
                                  filename="model.safetensors", force_download=False, etag=DIGEST, xet_file_data=None,
                                  **({"proxies": None} if LEGACY else {}))
    return dest


class Response(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        header = self.headers.get("Range")
        self.server.requests.append(header)
        start = int(header[6:-1]) if header and self.path != "/ignore" else 0
        if start and self.path == "/reject":
            self.send_error(416)
            return
        self.send_response(206 if start else 200)
        if start:
            self.send_header("Content-Range", f"bytes {start}-{len(PAYLOAD)-1}/{len(PAYLOAD)}")
        self.send_header("Content-Length", str(len(PAYLOAD)-start))
        self.end_headers()
        if self.path == "/interrupt":
            self.wfile.write(PAYLOAD[:65536])
            self.server.release.wait(8)
        else:
            self.wfile.write(b"x"*(len(PAYLOAD)-start) if self.path == "/invalid" else PAYLOAD[start:])


class Transfers(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.cache = Path(tmp.name).resolve()
        self.blobs = self.cache / "models--test--fixture/blobs"
        self.blobs.mkdir(parents=True)
        server = self.server = ThreadingHTTPServer(("127.0.0.1", 0), Response)
        server.requests = []
        server.release = threading.Event()
        self.url = "http://127.0.0.1:%d" % server.server_port
        threading.Thread(target=server.serve_forever, args=(.05,), daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        self.addCleanup(server.release.set)

    def fetch(self, path="/"):
        result = subprocess.run([sys.executable, "-I", "-B", __file__, "fetch", self.cache, self.url+path],
                                timeout=15, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr[-600:])
        self.assertEqual((self.blobs / DIGEST).read_bytes(), PAYLOAD)

    def test_cancel_and_resume(self):
        child = subprocess.Popen([sys.executable, "-I", "-B", __file__, "fetch", self.cache, self.url+"/interrupt"])
        try:
            for _ in range(200):
                files = list(self.blobs.glob("*.incomplete"))
                if files and files[0].stat().st_size >= 32768:
                    break
                time.sleep(.025)
        finally:
            child.terminate()
            child.wait(timeout=4)
            self.server.release.set()
        partial, = self.blobs.glob("*.incomplete")
        prefix = partial.read_bytes()
        self.assertGreater(len(prefix), 0)
        (self.blobs / (DIGEST + ".aaaaaaaa.incomplete")).write_bytes(PAYLOAD[:16])
        self.fetch()
        self.assertEqual(self.server.requests, [None, f"bytes={len(prefix)}-"])
        if not LEGACY:
            self.assertEqual(partial.read_bytes(), prefix)

    @unittest.skipIf(LEGACY, "Pinned Voicebox worker only")
    def test_voicebox_worker(self):
        # Stub the Voicebox backend, exercise its real worker dispatch and the Hub writer lock.
        managed = runpy.run_path(str(RESOURCES / "LocalSpeech/managed.py"))
        managed["main"].__globals__["configure_voicebox"] = lambda runtime: None
        revision = "a"*40
        (self.blobs/(DIGEST+".12345678.incomplete")).write_bytes(PAYLOAD[:4096])
        def worker(name, run_name):
            self.assertEqual(name, "backend.utils.readtext_model_downloads")
            result = hub.hf_hub_download("test/fixture", "model.safetensors", revision=revision,
                                         cache_dir=self.cache, token=False)
            self.assertEqual(Path(result).read_bytes(), PAYLOAD)
        metadata = (self.url+"/", DIGEST, revision, len(PAYLOAD), None, None)
        with (patch.dict(sys.modules, {"backend.backends": SimpleNamespace(base=SimpleNamespace())}),
              patch.dict(os.environ, HF_HUB_CACHE=str(self.cache)),
              patch.object(sys, "argv", ["managed.py", "worker", "fixture"]),
              patch.object(runpy, "run_module", side_effect=worker),
              patch.object(hub, "_get_metadata_or_catch_error", return_value=metadata),
              patch.object(hub, "http_get", hub.http_get)):
            managed["main"]()
        self.assertEqual(self.server.requests, ["bytes=4096-"])

    def test_voicebox_qwen_progress(self):
        self.voicebox_qwen(len(PAYLOAD)//4)

    def test_voicebox_qwen_fresh(self):
        self.voicebox_qwen(0)

    def voicebox_qwen(self, prefix):
        # One cached file and two abandoned prefixes for the same weight. Only
        # the prefix actually reused by the worker should appear in progress.
        managed = runpy.run_path(str(RESOURCES / "LocalSpeech/managed.py"))
        name = "qwen-custom-voice-0.6B"
        stream = SimpleNamespace(MODEL_NAME=name, MODEL_ID="test/fixture", REVISION=managed["QWEN_REVISION"])
        cached = b"model config"
        key = hashlib.sha256(cached).hexdigest()
        (self.blobs/key).write_bytes(cached)
        manifest = {"config.json": (len(cached), key), "model.safetensors": (len(PAYLOAD), DIGEST)}
        managed["main"].__globals__.update(configure_voicebox=lambda runtime: None, QWEN_FILES=manifest)
        events = []
        def report(model_name, current, total, filename, **kwargs):
            self.assertEqual(model_name, name)
            events.append((current, total))
        manager = SimpleNamespace(update_progress=report)
        repo = self.blobs.parent
        marker = repo/".voicebox/downloading-main"
        ref = repo/"refs/main"
        def confirm(model):
            # Voicebox 0.7.2 resolves the default revision even for a pinned download.
            if not ref.is_file() or ref.read_text() != stream.REVISION:
                return False
            marker.unlink()
            return True
        state = SimpleNamespace(repo_cache_dir=lambda model: repo, mark_download_verified=confirm)
        modules = {"backend.backends": SimpleNamespace(base=SimpleNamespace()),
                   "backend.services": SimpleNamespace(readtext_stream=stream),
                   "backend.utils": SimpleNamespace(download_state=state),
                   "backend.utils.progress": SimpleNamespace(get_progress_manager=lambda: manager)}
        def worker(module, run_name):
            self.assertEqual(module, "backend.utils.readtext_model_downloads")
            marker.parent.mkdir()
            marker.touch()
            if LEGACY:
                result = hub.hf_hub_download(stream.MODEL_ID, "model.safetensors",
                    revision=stream.REVISION, cache_dir=self.cache, token=False)
            else:
                # Voicebox uses a multi-file snapshot. Its aggregate Hub bar
                # normally bypasses the backend's console progress tracker.
                from huggingface_hub import HfApi, RepoFile, snapshot_download
                weight = RepoFile(path="model.safetensors", oid="b"*40, size=len(PAYLOAD),
                                  lfs=dict(size=len(PAYLOAD), oid=DIGEST, pointerSize=100))
                info = SimpleNamespace(id=stream.MODEL_ID, sha=stream.REVISION, siblings=[
                    SimpleNamespace(rfilename=weight.path, size=weight.size, lfs=weight.lfs)])
                with patch.object(HfApi, "model_info", return_value=info), \
                     patch.object(HfApi, "list_repo_tree", return_value=[weight]):
                    snapshot = snapshot_download(stream.MODEL_ID, revision=stream.REVISION,
                                                 cache_dir=self.cache, token=False)
                result = Path(snapshot)/weight.path
            self.assertEqual(Path(result).read_bytes(), PAYLOAD)
            (Path(result).parent/"config.json").symlink_to(self.blobs/key)
            self.assertTrue(state.mark_download_verified(stream.MODEL_ID))
        suffix = ".incomplete" if LEGACY else ".12345678.incomplete"
        if prefix:
            (self.blobs/(DIGEST+suffix)).write_bytes(PAYLOAD[:prefix])
            (self.blobs/(DIGEST+".aaaaaaaa.incomplete")).write_bytes(PAYLOAD[:32])
        metadata = (self.url+"/", DIGEST, stream.REVISION, len(PAYLOAD), None, None)
        with (patch.dict(sys.modules, modules), patch.dict(os.environ, HF_HUB_CACHE=str(self.cache)),
              patch.object(sys, "argv", ["managed.py", "worker", name]),
              patch.object(runpy, "run_module", side_effect=worker),
              patch.object(hub, "_get_metadata_or_catch_error", return_value=metadata),
              patch.object(hub.constants, "DOWNLOAD_CHUNK_SIZE", 16384),
              patch.object(hub, "http_get", hub.http_get)):
            managed["main"]()
        self.assertFalse(marker.exists())
        self.assertEqual(ref.read_text(), stream.REVISION)
        self.assertEqual(self.server.requests, [f"bytes={prefix}-" if prefix else None])
        total = len(PAYLOAD)+len(cached)
        self.assertIn((len(cached)+prefix, total), events)
        self.assertTrue(any(len(cached)+prefix < n < total for n, _ in events))
        self.assertEqual(events[-1], (total, total))
        self.assertTrue(all(0 <= n <= total == size for n, size in events))

    def test_qwen_progress_restarts_and_parallel_files(self):
        managed = runpy.run_path(str(RESOURCES / "LocalSpeech/managed.py"))
        stream = SimpleNamespace(MODEL_NAME="qwen", MODEL_ID="test/fixture", REVISION=managed["QWEN_REVISION"])
        other = "a"*64
        factory = managed["qwen_progress"]
        factory.__globals__["QWEN_FILES"] = {"main": (100, DIGEST), "tokenizer": (50, other)}
        events = []
        manager = SimpleNamespace(update_progress=lambda _, n, size, label: events.append((n, size)))
        bar = factory(self.cache, stream, manager)
        def open_file(key, offset):
            return bar(SimpleNamespace(name=str(self.blobs/(key+".incomplete")), tell=lambda: offset))
        a = open_file(DIGEST, 40)
        b = open_file(other, 0)
        b.update(20)
        a.update(-40)  # Server ignored Range.
        a.update(100)
        a = open_file(DIGEST, 0)  # Integrity failure requires a clean retry.
        b.update(30)
        a.update(100)
        self.assertEqual([n for n, _ in events], [40, 40, 60, 20, 120, 20, 50, 150])
        self.assertEqual({size for _, size in events}, {150})
        self.assertIsNone(open_file("unknown", 1))
        stream.REVISION = "b"*40
        self.assertIsNone(factory(self.cache, stream, manager))

    @unittest.skipIf(LEGACY, "MLX uses the pinned Hub")
    def test_mlx_snapshot(self):
        self.mlx_snapshot(shared=False)

    @unittest.skipIf(LEGACY, "MLX uses the pinned Hub")
    def test_mlx_finishes_voicebox_qwen(self):
        self.mlx_snapshot(shared=True)

    def mlx_snapshot(self, shared):
        from huggingface_hub import HfApi, RepoFile
        with patch.object(sys, "argv", ["mlx-model-cache", str(self.cache)]):
            module = runpy.run_path(str(RESOURCES/"mlx-model-cache.py"))
        repo = module["transfer"]["QWEN_ID"] if shared else "test/fixture"
        revision = module["transfer"]["QWEN_REVISION"] if shared else "a"*40
        folder = module["repo_folder"](repo)
        blobs = folder/"blobs"
        blobs.mkdir(parents=True, exist_ok=True)
        config = dict(model_type="qwen3_tts", tts_model_type="custom_voice", talker_config={"spk_id": {"vivian": 1}})
        files = {"config.json": json.dumps(config).encode(), "model.safetensors": PAYLOAD,
                 "speech_tokenizer/model.safetensors": b"token"}
        tree = {}
        for name, data in files.items():
            digest = hashlib.sha256(data).hexdigest()
            tree[name] = RepoFile(path=name, oid="b"*40, size=len(data),
                                  lfs=dict(size=len(data), oid=digest, pointerSize=100))
            if name != "model.safetensors":
                (blobs/digest).write_bytes(data)
        (blobs/(DIGEST+".12345678.incomplete")).write_bytes(PAYLOAD[:4096])
        def metadata(filename, **kwargs):
            item = tree[filename]
            return (self.url+"/", item.lfs.sha256, revision, item.size, None, None)
        marker = folder/".voicebox/downloading-main"
        if shared:
            marker.parent.mkdir()
            marker.touch()
            manifest = {n: (len(b), hashlib.sha256(b).hexdigest()) for n, b in files.items()}
            module["transfer"]["QWEN_FILES"] = manifest
        siblings = [SimpleNamespace(rfilename=f.path, size=f.size, lfs=f.lfs) for f in tree.values()]
        info = SimpleNamespace(id=repo, sha=revision, gated=False, private=False, tags=[], library_name="mlx", siblings=siblings)
        progress = []
        module["download"].__globals__.update(read_model_config=lambda *args: config,
                                               emit=lambda **event: progress.append(event["downloadProgress"]))
        with patch.object(HfApi, "model_info", return_value=info), patch.object(HfApi, "list_repo_tree", return_value=tree.values()), \
             patch.object(hub, "_get_metadata_or_catch_error", side_effect=metadata), patch.object(hub, "http_get", hub.http_get):
            result = module["installed"](module["download"](repo, revision))
            self.assertEqual(module["inspect_model"](repo)["bytes"], 0)
        self.assertEqual(self.server.requests, ["bytes=4096-"])
        self.assertEqual(result["models"][0]["voices"][0]["id"], "vivian")
        self.assertEqual(progress[0]["totalBytes"], len(PAYLOAD))
        self.assertEqual(progress[-1]["stage"], "verifying")
        if shared:
            self.assertEqual((folder/"refs/main").read_text(), revision)
            self.assertTrue(marker.exists())
            def confirm(model):
                marker.unlink()
                return True
            state = SimpleNamespace(repo_cache_dir=lambda _: folder, mark_download_verified=confirm)
            managed = runpy.run_path(str(RESOURCES/"LocalSpeech/managed.py"))
            self.assertTrue(managed["check_shared_qwen"](state, repo, revision, manifest)["repaired"])
            self.assertFalse(marker.exists())
            self.assertEqual(self.server.requests, ["bytes=4096-"])

    @unittest.skipIf(LEGACY, "MLX uses the pinned Hub")
    def test_mlx_recovers_pinned_qwen_offline(self):
        repo = "mlx-community/Qwen3-TTS-12Hz-0.6B-CustomVoice-bf16"
        with patch.object(sys, "argv", ["mlx-model-cache", str(self.cache)]):
            module = runpy.run_path(str(RESOURCES/"mlx-model-cache.py"))
        revision = runpy.run_path(str(RESOURCES/"LocalSpeech/managed.py"))["QWEN_REVISION"]
        folder = module["repo_folder"](repo)
        snapshot = folder/"snapshots"/revision
        (snapshot/"speech_tokenizer").mkdir(parents=True)
        config = dict(model_type="qwen3_tts", tts_model_type="custom_voice", talker_config={"spk_id": {"vivian": 1}})
        files = {"config.json": json.dumps(config).encode(), "model.safetensors": PAYLOAD,
                 "speech_tokenizer/model.safetensors": b"token"}
        for name, data in files.items():
            (snapshot/name).write_bytes(data)
        module["transfer"]["QWEN_FILES"] = {n: (len(b), hashlib.sha256(b).hexdigest()) for n, b in files.items()}
        ref = folder/"refs/main"
        token = snapshot/"speech_tokenizer/model.safetensors"
        token.write_bytes(b"wrong")
        self.assertFalse(module["installed"]()["models"])
        self.assertFalse(ref.exists())
        token.write_bytes(b"token")
        self.assertEqual([m["id"] for m in module["installed"]()["models"]], [repo])
        self.assertEqual(ref.read_text(), revision)
        with patch.dict(module["transfer"], publish_qwen=lambda *args: self.fail("Repeated hash pass")):
            self.assertEqual(module["installed"]()["models"][0]["id"], repo)
        self.assertEqual(self.server.requests, [])

    @unittest.skipIf(LEGACY, "Legacy Hub keeps its own partial")
    def test_range_rejected(self):
        (self.blobs / (DIGEST + ".aaaaaaaa.incomplete")).write_bytes(PAYLOAD[:12])
        self.fetch("/reject")
        self.assertEqual(self.server.requests, ["bytes=12-", None])

    @unittest.skipIf(LEGACY, "Legacy Hub keeps its own partial")
    def test_never_publish_invalid_result(self):
        (self.blobs / (DIGEST + ".aaaaaaaa.incomplete")).write_bytes(PAYLOAD[:12])
        result = subprocess.run([sys.executable, "-I", "-B", __file__, "fetch", self.cache, self.url+"/invalid"],
                                timeout=15, capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.server.requests, ["bytes=12-", None])
        self.assertFalse((self.blobs / DIGEST).exists())

    @unittest.skipIf(LEGACY, "Legacy Hub keeps its own partial")
    def test_wrong_prefix(self):
        (self.blobs / (DIGEST + ".aaaaaaaa.incomplete")).write_bytes(b"wrong")
        self.fetch()
        self.assertEqual(self.server.requests, ["bytes=5-", None])

    @unittest.skipIf(LEGACY, "Legacy Hub keeps its own partial")
    def test_range_ignored(self):
        (self.blobs / (DIGEST + ".aaaaaaaa.incomplete")).write_bytes(PAYLOAD[:100])
        self.fetch("/ignore")
        self.assertEqual(self.server.requests, ["bytes=100-"])

    def test_unrelated(self):
        other = self.cache / "other"
        other.write_bytes(PAYLOAD[:12])
        (self.blobs / (DIGEST + ".aaaaaaaa.incomplete")).symlink_to(other)
        (self.blobs / (DIGEST + ".bbbbbbbb.incomplete")).hardlink_to(other)
        (self.blobs / (DIGEST + ".unknown.incomplete")).write_bytes(PAYLOAD[:20])
        (self.blobs / ("1"*64 + ".aaaaaaaa.incomplete")).write_bytes(PAYLOAD[:25])
        self.fetch()
        self.assertEqual(self.server.requests, [None])


if __name__ == "__main__":
    if sys.argv[1:2] == ["fetch"]:
        transfer(Path(sys.argv[2]), sys.argv[3])
    else:
        unittest.main()
