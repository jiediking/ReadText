"""Run only against disposable paired services created for this check."""
import http.client
import json
from pathlib import Path
import ssl
import sys

def check(root, name, port, other):
    def identity(provider):
        return root / provider / "v2/identity"
    pair = json.loads((identity(name)/"pair.json").read_text())
    def connect(provider):
        context = ssl.create_default_context(cafile=str(identity(provider)/"server.pem"))
        conn = http.client.HTTPSConnection("127.0.0.1",port,timeout=180,context=context)
        conn.connect()
        return conn
    try:
        connect(other)
    except ssl.SSLCertVerificationError:
        pass
    else:
        raise AssertionError("Mismatched service accepted")
    def request(path, method="GET", scope="speech", payload=None, status=200):
        c = connect(name)
        headers = {"Content-Type":"application/json","Accept":"audio/wav","X-Read-Text-Stream":"1"}
        if scope:
            headers["Authorization"] = "Bearer " + pair[scope]
        c.request(method,path,body=json.dumps(payload).encode() if payload else None,headers=headers)
        r = c.getresponse()
        assert r.status == status, (path,r.status)
        result = r.read()
        c.close()
        return result
    mlx = name=="mlx"
    health = "/" if mlx else "/health"
    request(health,scope=None,status=403)
    request(health)
    change = "/v1/models?model_name=readtext-absent" if mlx else "/models/readtext-absent"
    request(change,method="DELETE",status=403)
    if mlx:
        c=connect(name)
        c.request("DELETE",change,headers={"Authorization":"Bearer "+pair["manage"]})
        assert c.getresponse().status in (404,204)
        c.close()
    else:
        request("/models/status",scope="manage")
        request("/models/download/cancel","POST","speech",{"model_name":"readtext-absent"},403)
        assert Path(json.loads(request("/models/cache-dir",scope="manage"))["path"]).resolve()==root/"models"
    model="mlx-community/Qwen3-TTS-12Hz-0.6B-CustomVoice-bf16" if mlx else "qwen-custom-voice-0.6B"
    payload=dict(model=model,voice="serena" if mlx else "qwen_custom_voice:Serena",
                 input="今天早上，蓝色的邮车经过安静的河岸。",response_format="wav",stream=mlx)
    if mlx:
        payload.update(lang_code="chinese",streaming_interval=.5)
    for i in range(2):
        data=request("/v1/audio/speech","POST","speech",payload)
        assert data.startswith(b"RIFF") and data.count(b"RIFF")>1 and data.endswith(b"RT-SPEECH-OK")
    print(name,"PASS private loopback, separate permissions, TLS mismatch, two streams",flush=True)

if __name__=="__main__":
    directory=Path(sys.argv[1]).resolve()
    assert directory.is_relative_to(Path(".build").resolve()) and not (directory/"models").is_symlink()
    check(directory,"mlx",int(sys.argv[2]),"voicebox")
    check(directory,"voicebox",int(sys.argv[3]),"mlx")
