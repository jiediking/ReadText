"""Silent offline speech checks. Only use a disposable runtime and synthetic inputs."""
import http.client
import json
import os
from pathlib import Path
import secrets
import socket
import ssl
import subprocess
import sys
import time

root = Path(sys.argv[1]).resolve(strict=True)
resources = Path(sys.argv[2]).resolve(strict=True)
if not (root/".read-text-test").is_file() or root == Path.home() or (root/"models").is_symlink():
    sys.exit("Use a marked disposable runtime.")
home = root/"audit-home"
home.mkdir(mode=0o700, exist_ok=True)
env = dict(HOME=str(home), TMPDIR=str(home)+"/", PATH="/usr/bin:/bin:/usr/sbin:/sbin",
           LANG="en_US.UTF-8", READTEXT_LOCAL_ROOT=str(root), TRANSFORMERS_OFFLINE="1",
           HF_HUB_OFFLINE="1", HF_HUB_DISABLE_TELEMETRY="1", HF_HUB_DISABLE_IMPLICIT_TOKEN="1")
marker = "Amber maple " + str(secrets.randbelow(900000)+100000)
inputs = [marker.encode(), marker.encode("utf-16-le")]

def scan():
    # No queries against the user's logs, browser, system log or other service databases.
    for folder in [home, root/"voicebox/v2/data", root/"mlx/v2/data", root/"hugging-face"]:
        if not folder.exists():
            continue
        for file in folder.rglob("*"):
            if file.is_symlink() or not file.is_file():
                continue
            if not file.resolve().is_relative_to(root):
                sys.exit("Unexpected path outside test root")
            if file.suffix.lower() in (".wav",".mp3",".pcm",".flac",".m4a"):
                raise AssertionError("Unexpected retained audio in "+folder.name)
            with file.open("rb") as stream:
                overlap=b""
                while block := stream.read(262144):
                    block=overlap+block
                    if any(token in block for token in inputs):
                        raise AssertionError("Marker in "+str(file.relative_to(root)))
                    overlap=block[-64:]

def run(name, mode):
    owned = mode != "manual"
    runtime = root/name/"v2"
    client = {"READTEXT_CONTROL_OWNER":"isolated-check"} if owned else {}
    with socket.socket() as sock:
        sock.bind(("127.0.0.1",0))
        port=sock.getsockname()[1]
    with (home/(name+"-"+mode+".log")).open("wb") as log:
        proc=subprocess.Popen(["/bin/zsh","-f",resources/"read-text-local.sh","start",name,str(port)],
            stdin=subprocess.PIPE,stdout=log,stderr=log,env=env|client)
        def request(path, body=None, cancel=False):
            folder=runtime/"identity"
            pair=json.loads((folder/"pair.json").read_text())
            key="manage" if path in ["/models/status","/readtext/stream"] else "speech"
            headers={"Authorization":"Bearer "+pair[key],"Content-Type":"application/json",
                     "Accept":"audio/wav","X-Read-Text-Stream":"1","X-Read-Text-Client":"isolated-check"}
            c=http.client.HTTPSConnection("127.0.0.1",port,timeout=150,
                context=ssl.create_default_context(cafile=str(folder/"server.pem")))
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
                    if name=="mlx":
                        if request("/")[0]==200: break
                    else:
                        code,data=request("/readtext/stream")
                        if code==200 and json.loads(data)["state"]=="ready": break
                except (OSError,http.client.HTTPException):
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
                    assert request("/v1/audio/speech",payload,True)[0]==200
                    proc.kill()
            if proc.poll() is None and mode!="interrupt":
                if owned:
                    proc.stdin.write(b"q")
                    proc.stdin.flush()
                else:
                    proc.terminate()
            proc.wait(timeout=30)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()
    scan()
    print("PASS",name,mode,"isolated retained files and output",flush=True)

if __name__=="__main__":
    for value in sys.argv[3:]:
        run(*value.split(":"))
