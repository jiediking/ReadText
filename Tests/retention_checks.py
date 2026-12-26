"""Silent offline speech checks. Only use a disposable runtime and synthetic inputs."""
import http.client
import json
from pathlib import Path
import secrets
import signal
import ssl
import stat
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
from isolated_runtime import OWNER, check_installed, connect, offline_environment, pairing, service_command, test_root

marker = "Amber maple " + str(secrets.randbelow(900000)+100000)
inputs = [marker.encode(), marker.encode("utf-16-le")]

def scan(root, home):
    # No queries against the user's logs, browser, system log or other service databases.
    def fail(error):
        raise error
    for folder in [home, root/"voicebox/v2/data", root/"mlx/v2/data", root/"hugging-face"]:
        if folder.resolve() != folder or not folder.is_relative_to(root):
            raise ValueError("Aliased retention directory")
        if not folder.exists():
            continue
        for directory, _, files in folder.walk(on_error=fail):
            for name in files:
                check_file(root, directory/name)


def check_file(root, file):
    info = file.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or file.resolve(strict=True) != file:
        raise ValueError("Unexpected retention file")
    if file.suffix.lower() in (".wav",".mp3",".pcm",".flac",".m4a"):
        raise AssertionError("Unexpected retained audio in "+file.parent.name)
    with file.open("rb") as stream:
        overlap=b""
        while block := stream.read(262144):
            block=overlap+block
            if any(token in block for token in inputs):
                raise AssertionError("Marker in "+str(file.relative_to(root)))
            overlap=block[-64:]


def run(root, resources, home, name, mode):
    owned = mode != "manual"
    runtime = root/name/"v2"
    env = offline_environment(root, home, owned)
    port, prefix = service_command(root)
    with tempfile.NamedTemporaryFile(dir=home, suffix=".log", delete=False) as log:
        proc=subprocess.Popen([*prefix,"/bin/zsh","-f",resources/"read-text-local.sh","start",name,str(port)],
            stdin=subprocess.PIPE,stdout=log,stderr=log,env=env)
        def request(path, body=None, cancel=False):
            pair=pairing(runtime)
            key="manage" if path in ["/models/status","/readtext/stream"] else "speech"
            headers={"Authorization":"Bearer "+pair[key],"Content-Type":"application/json",
                     "Accept":"audio/wav","X-Read-Text-Stream":"1","X-Read-Text-Client":OWNER}
            c=connect(pair, port, 150 if body else 5)
            try:
                c.request("POST" if body else "GET",path,headers=headers,body=json.dumps(body) if body else None)
                r=c.getresponse()
                return r.status, r.read(64) if cancel else r.read()
            finally:
                c.close()
        try:
            deadline=time.monotonic()+130
            while time.monotonic()<deadline:
                if proc.poll() is not None:
                    raise RuntimeError("Test service exited before readiness")
                try:
                    path = "/" if name=="mlx" else "/health" if mode in ("manual","restart") else "/readtext/stream"
                    code,data=request(path)
                    if code in (401,403):
                        raise RuntimeError("Test service rejected the pairing")
                    if code==200 and (path!="/readtext/stream" or json.loads(data)["state"]=="ready"):
                        break
                except ssl.SSLError:
                    raise
                except (FileNotFoundError, ConnectionRefusedError, ConnectionResetError, TimeoutError,
                        http.client.RemoteDisconnected):
                    pass
                time.sleep(.4)
            else: raise TimeoutError("Test service readiness")
            if mode!="restart":
                spec=("mlx-community/Qwen3-TTS-12Hz-0.6B-CustomVoice-bf16","serena") if name=="mlx" else (
                      ("kokoro","kokoro:af_heart") if mode=="manual" else ("qwen-custom-voice-0.6B","qwen_custom_voice:Serena"))
                payload=dict(model=spec[0],voice=spec[1],input=marker+".",response_format="wav")
                if name=="mlx": payload.update(stream=True,streaming_interval=.5)
                code,data=request("/v1/audio/speech",payload)
                assert code==200 and data.startswith(b"RIFF") and data.endswith(b"RT-SPEECH-OK") and len(data)>4000,(name,mode,code,len(data))
                if name=="voicebox":
                    assert request("/v1/audio/speech",dict(payload,voice="fixture:absent"))[0] in (400,404,422)
                if mode=="interrupt":
                    code, prefix_data = request("/v1/audio/speech",payload,True)
                    assert code == 200 and prefix_data.startswith(b"RIFF"), "No audio before interruption"
                    proc.kill()
            if mode!="interrupt":
                if proc.poll() is not None:
                    raise RuntimeError("Test service exited unexpectedly")
                if owned:
                    proc.stdin.write(b"q")
                    proc.stdin.flush()
                else:
                    proc.terminate()
            code = proc.wait(timeout=30)
            expected = (-signal.SIGKILL,) if mode == "interrupt" else (0,) if owned else (0, -signal.SIGTERM)
            if code not in expected:
                raise RuntimeError(f"Test service failed to shut down ({code})")
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()
            proc.stdin.close()
    scan(root, home)
    print("PASS",name,mode,"isolated retained files and output",flush=True)

def main(raw, scripts, *cases):
    modes = {"normal", "auto", "managed", "manual", "interrupt", "restart"}
    pairs = [value.split(":") for value in cases]
    if not pairs or any(len(p) != 2 or p[0] not in ("mlx", "voicebox") or p[1] not in modes for p in pairs):
        raise ValueError("Specify provider:mode for each check")
    root = test_root(raw)
    resources = Path(scripts).resolve(strict=True)
    check_installed(root, {name for name, mode in pairs}, resources)
    with tempfile.TemporaryDirectory(dir=root) as home:
        for name, mode in pairs:
            run(root, resources, Path(home), name, mode)


if __name__=="__main__":
    main(*sys.argv[1:])
