"""Run with the isolated MLX helper interpreter."""
import json
from pathlib import Path
import runpy
import sys
import tempfile
from zipfile import ZipFile

with tempfile.TemporaryDirectory() as tmp:
    sys.argv = ["mlx-model-cache.py", tmp]
    module = runpy.run_path(str(Path(__file__).resolve().parents[1] / "Resources/mlx-model-cache.py"))
    def rejected(fn, *args):
        try:
            module[fn](*args)
        except ValueError:
            return
        raise AssertionError(fn + " accepted invalid metadata")
    for bad in (["a"], {"a":None}, {"x"*129:1}, {str(i):i for i in range(1025)}):
        rejected("qwen_voices", {"talker_config":{"spk_id":bad}})
    assert len(module["kokoro_voices"](["af_heart"]*2)) == 1
    assert len(module["kokoro_voices"](["a"+str(i) for i in range(1024)])) == 1024
    rejected("kokoro_voices",["a"+str(i) for i in range(1025)])
    root=Path(tmp)
    with ZipFile(root/"voices.npz", "w") as f:
        f.writestr("voice.npy", b"")
    assert module["kitten_voices"](root,{})[0]["id"]=="voice"
    rejected("kitten_voices",root,{"voices_path":"../voices.npz"})
    with ZipFile(root/"voices.npz", "w") as f:
        for i in range(1025):
            f.writestr(f"v{i}.npy",b"")
    rejected("kitten_voices",root,{})
    path=root/"index.json"
    path.write_bytes(b"{} ")
    assert module["read_json"](path,3)=={}
    rejected("read_json", path,2)
    print("PASS bounded model configs, speakers, voices and NPZ index")

    # The Hub can reuse content-addressed files even before it creates snapshot links.
    from types import SimpleNamespace
    from hashlib import sha256
    repo = "mlx-community/Qwen3-TTS"
    revision = "1"*40
    weights = {"config.json": b"{}", "model.safetensors": b"speech", "speech_tokenizer/model.safetensors": b"token"}
    siblings = [SimpleNamespace(rfilename=name, size=len(data), lfs=SimpleNamespace(sha256=sha256(data).hexdigest()))
                for name, data in weights.items()]
    class Fixture:
        def model_info(self, *args, **kwargs):
            return SimpleNamespace(id=repo, sha=revision, gated=False, private=False, tags=[], library_name="mlx", siblings=siblings)
    inspect = module["inspect_model"]
    config = dict(model_type="qwen3_tts", tts_model_type="custom_voice", talker_config={"spk_id":{"vivian":1}})
    inspect.__globals__.update(HfApi=Fixture, read_model_config=lambda *args: config)
    blobs = module["repo_folder"](repo)/"blobs"
    blobs.mkdir(parents=True)
    assert inspect(repo)["bytes"] == 13
    for item in siblings[1:]:
        (blobs/item.lfs.sha256).write_bytes(weights[item.rfilename])
    assert inspect(repo)["bytes"] == 2, inspect(repo)
    blob = blobs/siblings[0].lfs.sha256
    blob.write_bytes(b"[]")
    assert inspect(repo)["bytes"] == 2
    blob.write_bytes(b"{}")
    assert inspect(repo)["bytes"] == 0
    blob.unlink()
    blob.symlink_to(path)
    assert inspect(repo)["bytes"] == 2
    print("PASS pinned MLX estimate includes verified detached weights only")
