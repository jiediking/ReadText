"""Run only against disposable paired services created for this check."""
import json
from pathlib import Path
import ssl
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
from isolated_runtime import OWNER, check_ports, connect, pairing, test_root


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

def main(raw, mlx_port, voicebox_port):
    check_ports(mlx_port, voicebox_port)
    root = test_root(raw)
    check_listener(root/"mlx/v2", mlx_port)
    check_listener(root/"voicebox/v2", voicebox_port)
    mlx = pairing(root/"mlx/v2")
    voicebox = pairing(root/"voicebox/v2")
    if mlx["pin"] == voicebox["pin"]:
        raise ValueError("Test services must have separate identities")
    check(root, "voicebox", voicebox_port, voicebox, mlx)
    check(root, "mlx", mlx_port, mlx, voicebox)


if __name__=="__main__":
    main(sys.argv[1], int(sys.argv[2]), int(sys.argv[3]))
