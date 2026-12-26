"""Run only against disposable paired services created for this check."""
import json
import os
from pathlib import Path
import ssl
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
from isolated_runtime import (BUILD, OWNER, check_installed, check_ports, connect, offline_environment,
                              pairing, sandbox_command, test_root)


def check_listener(runtime, port):
    # A custom port and even a copy of the real pairing files are insufficient.
    # The launcher runs each service from its own V2 directory.
    def pid(*args):
        return subprocess.check_output(["/usr/sbin/lsof", "-nP", "-a", "-t", *args], timeout=5).strip()
    try:
        listener = pid(f"-iTCP@127.0.0.1:{port}", "-sTCP:LISTEN")
        if listener.isdigit() and pid("-p", listener.decode(), "-d", "cwd", str(runtime)) == listener:
            return
    except (OSError, subprocess.SubprocessError):
        pass
    raise ValueError("Cannot confirm the listener belongs to the disposable runtime")


def check(root, name, port, pair, other):
    try:
        connect(other, port, 10).close()
    except ssl.SSLCertVerificationError:
        pass
    else:
        raise AssertionError("Mismatched service accepted")
    def request(path, method="GET", scope="speech", payload=None, status=200):
        c = connect(pair, port, 180)
        headers = {"Content-Type":"application/json","Accept":"audio/wav","X-Read-Text-Stream":"1"}
        if scope:
            headers["Authorization"] = "Bearer " + pair[scope]
            headers["X-Read-Text-Client"] = OWNER
        try:
            c.request(method,path,body=json.dumps(payload).encode() if payload else None,headers=headers)
            r = c.getresponse()
            if r.status not in (status if isinstance(status, tuple) else (status,)):
                raise AssertionError((path,r.status))
            return r.read()
        finally:
            c.close()
    mlx = name=="mlx"
    health = "/" if mlx else "/health"
    request(health,scope=None,status=403)
    request(health)
    if mlx:
        change = "/v1/models?model_name=readtext-absent"
    else:
        cache = json.loads(request("/models/cache-dir",scope="manage"))["path"]
        if Path(cache).resolve() != root/"models":
            raise ValueError("Unexpected service cache")
        change = "/readtext/loaded-models/readtext-absent?repository=test%2Fabsent"
        request("/models/status",scope="manage")
        request("/models/download/cancel","POST","speech",{"model_name":"readtext-absent"},403)
        request("/models/readtext-absent", "DELETE", "speech", status=403)
    request(change, "DELETE", "speech", status=403)
    request(change, "DELETE", "manage", status=(404,204) if mlx else 404)
    model="mlx-community/Qwen3-TTS-12Hz-0.6B-CustomVoice-bf16" if mlx else "qwen-custom-voice-0.6B"
    payload=dict(model=model,voice="serena" if mlx else "qwen_custom_voice:Serena",
                 input="今天早上，蓝色的邮车经过安静的河岸。",response_format="wav",stream=mlx)
    if mlx:
        payload.update(lang_code="chinese",streaming_interval=.5)
    else:
        # The HTTP server starts before the cached Qwen stream has warmed up.
        deadline = time.monotonic() + 90
        while True:
            status = json.loads(request("/readtext/stream", scope="manage"))
            assert status["model"] == model, status
            if status["state"] == "ready":
                break
            if status["state"] != "warming" or time.monotonic() >= deadline:
                raise AssertionError(status)
            time.sleep(.5)
    for i in range(2):
        data=request("/v1/audio/speech","POST","speech",payload)
        assert data.startswith(b"RIFF") and data.count(b"RIFF")>1 and data.endswith(b"RT-SPEECH-OK")
    print(name,"PASS private loopback, separate permissions, TLS mismatch, two streams",flush=True)

def main(raw, mlx_port, voicebox_port, *, swift_speech=None):
    check_ports(mlx_port, voicebox_port)
    ports = {"mlx": mlx_port, "voicebox": voicebox_port}
    provider = next((name for name in ports if swift_speech in
                     (name, name+"-ja", name+"-ja-timing", name+"-ja-sentences")), None)
    if provider in ports:
        # The other service need not be running or have a model loaded.
        ports = {provider: ports[provider]}
    elif swift_speech not in (None, "0", "1"):
        raise ValueError("Expected READTEXT_PAIRED_SPEECH 0, 1, mlx or voicebox with optional -ja, -ja-timing or -ja-sentences")
    root = test_root(raw)
    for name, port in ports.items():
        check_listener(root/name/"v2", port)
    pairs = {name: pairing(root/name/"v2") for name in ports}
    if len({pair["pin"] for pair in pairs.values()}) != len(ports):
        raise ValueError("Test services must have separate identities")
    if swift_speech is not None:
        check_installed(root, tuple(ports), BUILD.parent/"Resources/LocalSpeech")
        with tempfile.TemporaryDirectory(dir=root) as home:
            env = offline_environment(root, home, owned=False)
            # FileManager can otherwise pass the real user home to the MLX catalog helper.
            env.update(CFFIXED_USER_HOME=home, READTEXT_PAIRED_CHECK="1", READTEXT_SILENT_QA="1",
                       READTEXT_PAIRED_SPEECH=swift_speech)
            prefix = sandbox_command(root, *ports.values())
            # SpeechAnalyzer may stall after the service has already finished streaming.
            timeout = 300 if swift_speech.endswith(("-ja-timing", "-ja-sentences")) else None
            subprocess.run([*prefix, BUILD/"readtext-check", "--paired-client", *map(str, ports.values())],
                           cwd=BUILD.parent, env=env, stdin=subprocess.DEVNULL, check=True, timeout=timeout)
        return
    check(root, "voicebox", voicebox_port, pairs["voicebox"], pairs["mlx"])
    check(root, "mlx", mlx_port, pairs["mlx"], pairs["voicebox"])


if __name__=="__main__":
    if sys.argv[1:] == ["--swift"]:
        if os.environ.get("READTEXT_PAIRED_CHECK") != "1" or not os.environ.get("READTEXT_LOCAL_ROOT"):
            sys.exit("Swift paired checks require READTEXT_PAIRED_CHECK=1 and READTEXT_LOCAL_ROOT")
        main(os.environ["READTEXT_LOCAL_ROOT"], 28582, 28583,
             swift_speech=os.environ.get("READTEXT_PAIRED_SPEECH", "0"))
    elif os.environ.get("READTEXT_PAIRED_CHECK") == "1" or os.environ.get("READTEXT_PAIRED_SPEECH", "0") != "0":
        sys.exit("Use Scripts/check.sh for paired speech. The positional client exercises both services.")
    else:
        main(sys.argv[1], int(sys.argv[2]), int(sys.argv[3]))
