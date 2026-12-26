"""Read Text's loopback-only entry point for the two managed ASGI services."""
import base64
import hmac
import json
import asyncio
import http.client
import os
import runpy
from pathlib import Path
import re
import secrets
import ssl
import subprocess
import sys
import tempfile

def identity(runtime):
    directory = runtime / "identity"
    cert = directory / "server.pem"
    if directory.exists() and (not cert.is_file() or not (directory/"pair.json").is_file() or
            not (directory/"key.pem").is_file() or subprocess.run(
                ["/usr/bin/openssl", "x509", "-checkend", "86400", "-noout", "-in", str(cert)],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode):
        directory.rename(runtime / ("expired-" + secrets.token_hex(6)))
    if not directory.exists():
        # Publish the public pin and the per-purpose bearer secrets together.
        with tempfile.TemporaryDirectory(dir=runtime) as stage:
            tmp = Path(stage) / "identity"
            tmp.mkdir(mode=0o700)
            config = tmp / "request.cnf"
            config.write_text("[req]\ndistinguished_name=dn\n[dn]\n[server]\n"
                              "subjectAltName=IP:127.0.0.1\nextendedKeyUsage=serverAuth\n")
            subprocess.run(["/usr/bin/openssl","req","-x509","-newkey","rsa:2048",
                            "-sha256","-nodes","-days","365","-subj","/CN=127.0.0.1",
                            "-config",str(config),"-extensions","server","-keyout",str(tmp/"key.pem"),
                            "-out",str(tmp/"server.pem")], check=True, stderr=subprocess.PIPE)
            der = ssl.PEM_cert_to_DER_cert((tmp/"server.pem").read_text())
            pair = dict(pin=base64.b64encode(der).decode(), speech=secrets.token_hex(32),
                        manage=secrets.token_hex(32))
            (tmp/"pair.json").write_text(json.dumps(pair))
            (tmp/"pair.json").chmod(0o600)
            tmp.rename(directory)
    return json.loads((directory/"pair.json").read_text())


def speech_sender(send):
    """Only a successful final ASGI body can complete the sequence of WAVs."""
    complete = False

    async def forward(message):
        nonlocal complete
        if message["type"] == "http.response.start":
            complete = message["status"] == 200
            if complete:
                headers = [(k, v) for k, v in message.get("headers", ()) if k.lower() != b"content-length"]
                message = dict(message, headers=headers)
        elif complete and message["type"] == "http.response.body" and not message.get("more_body"):
            message = dict(message, body=message.get("body", b"") + b"RT-SPEECH-OK")
        await send(message)
    return forward


class Lifetime:
    """Only the launching app owns the control pipe. All admission runs on the ASGI loop."""
    def __init__(self, owner, busy, stop, schedule):
        self.owner = owner
        self.busy = busy
        self.stop = stop
        self.schedule = schedule
        self.mode = b"h"
        self.timer = None
        self.active = 0
        self.shared = False
        self.closing = False

    def command(self, mode):
        self.mode = mode
        self.update()

    def begin(self, client):
        if self.closing:
            return False
        if client != self.owner:
            # An older client can pause between segments. Never infer it has left.
            self.shared = True
        self.active += 1
        self.update()
        return True

    def end(self):
        self.active -= 1
        self.update()

    def update(self, expired=False):
        if self.timer:
            self.timer.cancel()
            self.timer = None
        if self.mode in (b"h", b"m") or self.shared or self.active or self.closing:
            return
        # A download or warm-up can outlive the request that started it.
        if self.busy():
            self.timer = self.schedule(1, self.update)
        elif self.mode == b"q" or expired:
            self.closing = True
            self.stop()
        elif self.mode == b"i":
            self.timer = self.schedule(60, lambda: self.update(expired=True))

    def listen(self, loop, fd):
        def receive():
            data = os.read(fd, 4096)
            if not data:
                loop.remove_reader(fd)
                # Only an automatically held service lost its owner unexpectedly.
                # Keep any existing idle deadline, manual handoff or explicit quit.
                if self.mode == b"h":
                    self.command(b"i")
                return
            # h = keep, i = retire when idle, m = manual, q = normal app exit.
            self.command(data[-1:])
        loop.add_reader(fd, receive)


def protect(app, service, pair, pending=lambda _: False, lifetime=None):
    speaking = 0
    deleting = False
    verifying = False
    speech = {("GET","/" if service == "mlx" else "/health"), ("POST","/v1/audio/speech")}
    management = {("DELETE","/v1/models")} if service=="mlx" else {
        ("GET",p) for p in ("/models/status","/models/cache-dir","/system/readiness",
                           "/v1/audio/voices","/readtext/stream")
    } | {("POST","/readtext/shared-qwen"), ("POST","/models/download"), ("POST","/models/download/cancel")}

    async def guarded(scope, receive, send):
        nonlocal speaking, deleting, verifying
        if scope["type"] == "lifespan":
            return await app(scope, receive, send)
        if scope["type"] != "http":
            return await send({"type":"websocket.close","code":1008})
        method, path = scope["method"], scope["path"]
        headers = dict(scope["headers"])
        key = None
        if (method,path) in speech:
            key = "speech"
        elif (method,path) in management or (service=="voicebox" and (
            (method=="GET" and re.fullmatch(r"/models/progress/[\w.-]+",path))
            or (method=="DELETE" and re.fullmatch(r"/readtext/loaded-models/[\w.-]+",path)))):
            key = "manage"
        if key and b"origin" not in headers and hmac.compare_digest(
                headers.get(b"authorization",b""), ("Bearer "+pair[key]).encode()):
            clean = [item for item in scope["headers"] if item[0] not in (b"authorization", b"x-read-text-client")]
            # Check again on the service event loop, including work started
            # between the confirmation and this request.
            reading = path == "/v1/audio/speech"
            changing = method == "DELETE"
            checking = path == "/readtext/shared-qwen"
            client = headers.get(b"x-read-text-client")
            # Another reader may pause between segments even with no active HTTP request.
            shared = lifetime and (lifetime.shared or client != lifetime.owner)
            if (checking and (deleting or verifying or pending("qwen-custom-voice-0.6B"))) or (
                    verifying and (changing or path == "/models/download")) or (
                    deleting and (reading or changing or path == "/models/download")) or (
                    changing and (speaking or shared or pending(path.rsplit("/", 1)[-1]))):
                await send({"type":"http.response.start","status":409,"headers":[]})
                return await send({"type":"http.response.body","body":b""})
            if lifetime and not lifetime.begin(client):
                await send({"type":"http.response.start","status":503,"headers":[]})
                return await send({"type":"http.response.body","body":b""})
            if reading:
                speaking += 1
                if headers.get(b"x-read-text-stream") == b"1":
                    send = speech_sender(send)
            if checking:
                verifying = True
            if changing:
                deleting = True
            try:
                return await app(dict(scope, headers=clean), receive, send)
            finally:
                if reading:
                    speaking -= 1
                if checking:
                    verifying = False
                if changing:
                    deleting = False
                if lifetime:
                    lifetime.end()
        await send({"type":"http.response.start","status":403,"headers":[]})
        await send({"type":"http.response.body","body":b""})
    return guarded


# Voicebox 0.7.2 expects <etag>.incomplete. Hub 2.6 also leaves
# <etag>.<nonce>.incomplete after cancellation. Never remove files here.
transfer = runpy.run_path(str(Path(__file__).with_name("hub_transfer.py")))
has_in_progress_download = transfer["has_in_progress_download"]
QWEN_REVISION = transfer["QWEN_REVISION"]
QWEN_FILES = transfer["QWEN_FILES"]


def check_shared_qwen(state, model, revision, manifest, resume=False):
    """Recover a completed shared snapshot, including Voicebox downloads without a ref."""
    directory = state.repo_cache_dir(model)
    repo = directory.parent.resolve()/directory.name
    snapshot = repo/"snapshots"/revision
    unknown = {"repaired": False, "missing_bytes": None}
    try:
        if repo.is_symlink() or snapshot.resolve() != snapshot or (repo/".voicebox").is_symlink():
            return unknown
        if resume:
            # A failed move can leave a previously loaded snapshot intact. Verify
            # it before warming again, without clearing a new download marker.
            marker = repo/".voicebox/downloading-main"
            if marker.exists() or marker.is_symlink() or not (repo/"refs/main").is_file():
                return unknown
            return {"repaired": transfer["publish_qwen"](repo, revision, manifest), "missing_bytes": None}
        missing = [(size, digest) for name, (size, digest) in manifest.items()
                   if not (snapshot/name).is_file() or (snapshot/name).stat().st_size != size]
        if missing:
            remaining = sum(size for size, digest in missing if not transfer["cached_blob"](repo, digest, size))
            if remaining == 0:
                return {"repaired": False, "missing_bytes": 0, "cache_ready": True}
            return {"repaired": False, "missing_bytes": remaining}
        if transfer["publish_qwen"](repo, revision, manifest, lambda: state.mark_download_verified(model)):
            return {"repaired": True, "missing_bytes": 0}
    except BlockingIOError:
        return {**unknown, "busy": True}
    except (OSError, ValueError, RuntimeError):
        pass
    return unknown


def require_qwen_verification(state, stream):
    # Voicebox 0.7.2 ignores a failed default-ref lookup. Only override its
    # finalizer in this disposable Qwen worker, before track_model_download imports it.
    confirm = state.mark_download_verified

    def verify(model, revision="main"):
        if model != stream.MODEL_ID or revision != "main":
            return confirm(model, revision)
        directory = state.repo_cache_dir(model)
        repo = directory.parent.resolve()/directory.name
        if stream.REVISION != QWEN_REVISION or not transfer["publish_qwen"](
                repo, QWEN_REVISION, QWEN_FILES, lambda: confirm(model)):
            raise OSError("The shared Qwen model could not be verified.")
        return True

    state.mark_download_verified = verify


def qwen_progress(cache, stream, manager):
    """Report whole-model bytes for this worker, independent of Hub's console bars."""
    import threading

    if stream.REVISION != QWEN_REVISION:
        return None
    repo = Path(cache).resolve()/("models--" + stream.MODEL_ID.replace("/", "--"))
    blobs = repo/"blobs"
    snapshot = repo/"snapshots"/stream.REVISION
    sizes = {digest: size for size, digest in QWEN_FILES.values()}
    total = sum(sizes.values())
    positions = {}
    lock = threading.Lock()
    # For display only. Completion still requires Voicebox's snapshot checks.
    for name, (size, digest) in QWEN_FILES.items():
        for path in (snapshot/name, blobs/digest):
            try:
                if path.is_file() and path.stat().st_size == size:
                    positions[digest] = size
                    break
            except OSError:
                pass

    class FileProgress:
        def __init__(self, digest, offset):
            self.digest = digest
            self.position = offset
            self.update(0)

        def update(self, n):
            # The Hub sends a negative delta if the server ignores a range.
            with lock:
                self.position += n
                positions[self.digest] = min(sizes[self.digest], max(0, self.position))
                manager.update_progress(stream.MODEL_NAME, sum(positions.values()), total, "Qwen")

    def bar(file):
        if not isinstance(getattr(file, "name", None), str):
            return None
        path = Path(file.name)
        digest = path.name.partition(".")[0]
        if path.parent.resolve() == blobs and digest in sizes:
            return FileProgress(digest, file.tell())

    return bar


def protect_backend_logs():
    # Voicebox 0.7.2 logs the entire selection on the optional MLX backend.
    # Suppress it at the logger before console and file handlers, including manual starts.
    import logging
    logging.getLogger("backend.backends.mlx_backend").addFilter(
        lambda record: not str(record.msg).startswith("Generating audio for text:"))


def configure_voicebox(runtime):
    protect_backend_logs()
    sys.path.insert(0, str(runtime / "voicebox-0.7.2"))
    # Previously provisioned v2 installations still need their MLX overlay.
    overlay = runtime / "streaming"
    if overlay.is_dir():
        sys.path.insert(0, str(overlay))

    # eSpeak NG falls back to this path when its 160-byte native buffer
    # cannot hold the absolute path. The launcher keeps cwd at the runtime.
    import espeakng_loader
    os.environ["ESPEAK_DATA_PATH"] = os.path.relpath(Path(espeakng_loader.get_data_path()).resolve())

def main():
    service, port = sys.argv[1:]
    owner = os.environ.pop("READTEXT_CONTROL_OWNER", None)
    runtime = Path.cwd()
    validating = port == "0" and service in ("mlx", "voicebox")
    state = Path.home() if validating else runtime
    if service in ("voicebox","worker"):
        configure_voicebox(runtime)
    if service != "worker":
        runpy.run_path(str(Path(__file__).with_name("runtime-check.py")))["check"](service)
    if service in ("voicebox","worker"):
        # Apply the same compatibility rule to fresh and already installed V2
        # runtimes. The upstream snapshot and download-marker checks still run.
        from backend.backends import base
        base.has_in_progress_download = has_in_progress_download
        if service == "worker":
            cache = os.environ["HF_HUB_CACHE"]
            progress_bar = None
            model_name = port  # The worker's second argument identifies the download.
            if model_name == "qwen-custom-voice-0.6B":
                from backend.services import readtext_stream
                from backend.utils import download_state
                from backend.utils.progress import get_progress_manager
                require_qwen_verification(download_state, readtext_stream)
                progress_bar = qwen_progress(cache, readtext_stream, get_progress_manager())
            transfer["enable_resume"](cache, progress_bar)
            sys.argv = [sys.argv[0], model_name]
            runpy.run_module("backend.utils.readtext_model_downloads",run_name="__main__")
            return
        from backend.main import app, config, database
        config.set_data_dir(state/"data")
        database.init_db()

        from backend.services import readtext_stream
        from backend.utils import download_state

        # The startup hook would otherwise warm a cancelled snapshot before
        # the catalog can verify it. This also covers existing V2 installations.
        prepare = readtext_stream.prepare
        def prepare_verified():
            if not download_state.is_download_in_progress(readtext_stream.MODEL_ID):
                prepare()
        readtext_stream.prepare = prepare_verified

        # The upstream DELETE removes entire repositories, including auxiliary
        # models. Only release memory here. The app reviews and trashes one folder.
        @app.delete("/readtext/loaded-models/{model_name}")
        async def unload(model_name: str, repository: str):
            from backend.backends import get_model_config, unload_model_by_config
            from fastapi import HTTPException
            model = get_model_config(model_name)
            if not model or model.hf_repo_id != repository:
                raise HTTPException(status_code=404)
            streaming = model_name == readtext_stream.MODEL_NAME
            if streaming and readtext_stream.state() == "warming":
                raise HTTPException(status_code=409)
            unload_model_by_config(model)
            if streaming:
                await readtext_stream.discard()
            return {"repository": model.hf_repo_id}

        @app.post("/readtext/shared-qwen")
        async def shared_qwen(resume: bool = False):
            if readtext_stream.REVISION != QWEN_REVISION:
                return {"repaired": False, "missing_bytes": None}
            result = await asyncio.to_thread(check_shared_qwen, download_state,
                                             readtext_stream.MODEL_ID, QWEN_REVISION, QWEN_FILES, resume)
            if result["repaired"]:
                readtext_stream.prepare()
            return result
    else:
        from mlx_audio.server import app, setup_cors
        setup_cors(app, [])
    import uvicorn
    directory = state/"identity"
    pair = identity(state)
    def validate(bound_port):
        # The service must be usable without a downloaded voice on a fresh installation.
        context = ssl.create_default_context(cafile=str(directory/"server.pem"))
        endpoint = "/" if service == "mlx" else "/models/status"
        token = pair["speech" if service == "mlx" else "manage"]
        conn = http.client.HTTPSConnection("127.0.0.1",bound_port,context=context,timeout=30)
        try:
            headers = {"Authorization":"Bearer "+token}
            if owner:
                headers["X-Read-Text-Client"] = owner
            conn.request("GET",endpoint,headers=headers)
            response = conn.getresponse()
            if response.status != 200:
                raise RuntimeError("Service startup check failed")
            data = json.loads(response.read(4_194_305))
            if (service == "voicebox" and not isinstance(data.get("models"),list)) or (
                    service == "mlx" and "MLX Audio" not in data.get("message","")):
                raise RuntimeError("Unexpected service response")
        finally:
            conn.close()

    class Server(uvicorn.Server):
        async def startup(self, sockets=None):
            await super().startup(sockets)
            if self.started and validating:
                await asyncio.to_thread(validate, self.servers[0].sockets[0].getsockname()[1])
                self.verified = True
                self.should_exit = True
                return
            if self.started and not (runtime/"installed-version").exists():
                await asyncio.to_thread(validate, int(port))
                with tempfile.NamedTemporaryFile(dir=runtime, delete=False) as stamp:
                    stamp.write((runtime/"provisioned").read_bytes())
                Path(stamp.name).replace(runtime/"installed-version")
            if self.started and lifetime:
                lifetime.listen(asyncio.get_running_loop(), 0)

    def pending(name=None):
        if service == "mlx":
            return False
        # Voicebox 0.7.2 can finish a worker call after the HTTP client disconnects.
        from backend.backends import _active_calls
        from backend.utils.tasks import get_task_manager
        from backend.utils.readtext_model_downloads import downloads
        tasks = get_task_manager().get_pending_downloads()
        if name is None:
            return bool(_active_calls or downloads or tasks)
        return bool(_active_calls or name in downloads or any(t.model_name == name for t in tasks))

    def background_busy():
        if service == "mlx":
            return False
        from backend.services import readtext_stream
        return pending() or readtext_stream.state() == "warming"

    def stop():
        server.should_exit = True

    lifetime = None
    if owner:
        lifetime = Lifetime(owner.encode(), background_busy, stop,
                            lambda delay, action: asyncio.get_running_loop().call_later(delay, action))
    server = Server(uvicorn.Config(protect(app, service, pair, pending, lifetime), host="127.0.0.1", port=int(port),
                          access_log=False, proxy_headers=False, loop="asyncio", ws="none",
                          ssl_keyfile=str(directory/"key.pem"),ssl_certfile=str(directory/"server.pem")))
    server.run()
    if validating and not getattr(server, "verified", False):
        raise RuntimeError("Service update was not verified")

if __name__ == "__main__":
    runpy.run_path(str(Path(__file__).with_name("runtime_guards.py")))["install"](sys.argv[1])
    main()
