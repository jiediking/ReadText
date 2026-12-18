"""Use the preview server's Hugging Face cache for local speech models."""

from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import re
import runpy
import shutil
import sys
import tempfile
from threading import Lock
from time import monotonic
from urllib.error import HTTPError
from urllib.request import urlopen
from zipfile import BadZipFile, ZipFile
from itertools import islice
import struct

if __name__ == "__main__":
    runpy.run_path(str(Path(__file__).parent / "LocalSpeech/runtime_guards.py"))["install"]("models")

from huggingface_hub import HfApi, get_cached_repo_tree, hf_hub_url, snapshot_download
from huggingface_hub.errors import CachedRepoTreeNotFoundError, GatedRepoError, RepositoryNotFoundError
from huggingface_hub.utils import filter_repo_objects, tqdm, validate_repo_id
from mlx_audio.registry import classify_model, model_type_from_config


transfer = runpy.run_path(str(Path(__file__).parent / "LocalSpeech/hub_transfer.py"))
DEDICATED_CACHE = Path(sys.argv[1]).resolve()
MAX_CONFIG_SIZE = 1_048_576
FILE_PATTERNS = ["*.json", "*.safetensors", "*.model", "*.tiktoken", "*.txt", "*.jinja", "*.yaml", "*.npz"]
KOKORO_LANGUAGES = {
    "a": "a", "b": "b", "z": "z", "j": "j", "e": "e", "f": "f", "h": "h", "i": "i", "p": "p",
}
QWEN_LANGUAGES = {
    "vivian": "chinese", "serena": "chinese", "uncle_fu": "chinese", "dylan": "chinese", "eric": "chinese",
    "ryan": "english", "aiden": "english", "ono_anna": "japanese", "sohee": "korean",
}


class ModelUnavailable(ValueError):
    pass


def emit(**event):
    print(json.dumps(event, ensure_ascii=False), flush=True)


def repo_folder(repo):
    validate_repo_id(repo)
    if repo.count("/") != 1:
        raise ValueError("Enter a model ID in the form owner/model.")
    folder = DEDICATED_CACHE / ("models--" + repo.replace("/", "--"))
    if folder.is_symlink() or folder.resolve().parent != DEDICATED_CACHE:
        raise ValueError("This model is outside the preview cache.")
    return folder


# Per model, not per library. Current Qwen and Kokoro have 9 and 54 presets.
MAX_VOICES = 1024
MAX_INDEX_SIZE = 8 * MAX_CONFIG_SIZE

def read_json(path, limit):
    with path.open("rb") as source:
        raw = source.read(limit + 1)
    if len(raw) > limit:
        raise ModelUnavailable("missingFiles")
    value = json.loads(raw)
    if not isinstance(value, dict):
        raise ModelUnavailable("missingFiles")
    return value


def checked_names(items):
    names = list(islice(items, MAX_VOICES + 1))
    if len(names) > MAX_VOICES or any(not isinstance(v, str) or not 0 < len(v) <= 128 or
                                       "/" in v or not v.isprintable() for v in names):
        raise ModelUnavailable("missingFiles")
    return list(dict.fromkeys(names))


def voice_archive(config):
    path = config.get("voices_path", "voices.npz")
    if not isinstance(path, str) or not path.endswith(".npz") or Path(path).is_absolute() or ".." in Path(path).parts:
        raise ModelUnavailable("missingFiles")
    return path


def speech_kind(repo, config):
    if not isinstance(config.get("talker_config", {}), dict):
        raise ModelUnavailable("missingFiles")
    kind = model_type_from_config(config) or ""
    if classify_model(kind, repo) != "tts":
        raise ModelUnavailable("unsupportedSpeech")
    if not kind and "kokoro" in re.split(r"[/_.-]+", repo.lower()):
        kind = "kokoro"
    if kind == "qwen3_tts" and (
        config.get("tts_model_type") != "custom_voice" or not config.get("talker_config", {}).get("spk_id")
    ):
        raise ModelUnavailable("needsCustomVoice")
    return kind


def kokoro_voices(packs):
    packs = checked_names(packs)
    available = set(packs)
    return [
        {"id": voice, "language": KOKORO_LANGUAGES.get(voice[:1])}
        for voice in dict.fromkeys(["zf_xiaobei", "af_heart", *packs])
        if voice in available and voice[:1] in "abzefhip"
    ]


def qwen_voices(config):
    speakers = config["talker_config"]["spk_id"]
    if not isinstance(speakers, dict) or not speakers or len(speakers) > MAX_VOICES or any(
            type(v) is not int or v < 0 for v in speakers.values()):
        raise ModelUnavailable("missingFiles")
    order = ["vivian", "ryan", *checked_names(speakers)]
    return [
        {"id": voice, "language": QWEN_LANGUAGES.get(voice.lower())}
        for voice in dict.fromkeys(order) if voice in speakers
    ]


def kitten_voices(snapshot, config):
    try:
        path = snapshot / voice_archive(config)
        # A plain numpy pack has a single central directory, no zip64 index or comment.
        with path.open("rb") as source:
            source.seek(-22, 2)
            magic, disk, base, count, total, size, offset, comment = struct.unpack("<4s4H2IH", source.read(22))
            if (magic != b"PK\x05\x06" or disk or base or count != total or total > MAX_VOICES or
                    size > MAX_CONFIG_SIZE or comment or offset + size + 22 != source.tell()):
                raise ModelUnavailable("missingFiles")
        with ZipFile(path) as archive:
            packs = [name.removesuffix(".npy") for name in archive.namelist() if name.endswith(".npy")]
    except (OSError, BadZipFile) as error:
        raise ModelUnavailable("missingFiles") from error
    packs = checked_names(packs)
    available = set(packs)
    if not packs:
        raise ModelUnavailable("missingFiles")
    return [
        {"id": voice, "language": "english"}
        for voice in dict.fromkeys(["expr-voice-5-m", *packs]) if voice in available
    ]


def describe(repo, snapshot, config, size):
    kind = speech_kind(repo, config)
    if kind == "qwen3_tts":
        voices = qwen_voices(config)
    elif kind == "kitten_tts":
        voices = kitten_voices(snapshot, config)
    else:
        packs = sorted(checked_names(file.stem for file in (snapshot / "voices").glob("*.safetensors") if file.is_file()))
        if kind == "kokoro":
            voices = kokoro_voices(packs)
            if not voices:
                raise ModelUnavailable("missingFiles")
        else:
            voices = [{"id": voice, "language": None} for voice in packs] or [{"id": "", "language": None}]
    return {"id": repo, "kind": kind, "bytes": size, "voices": voices}


def from_cache(repo, revision=None):
    folder = repo_folder(repo)
    if revision is None:
        with (folder / "refs" / "main").open() as source:
            revision = source.read(64).strip()
    if not re.fullmatch(r"[0-9a-f]{40}", revision):
        raise ValueError("Invalid cached model revision.")
    snapshot = folder / "snapshots" / revision
    config = read_json(snapshot / "config.json", MAX_CONFIG_SIZE)
    # Community MLX weights from previous previews have no managed download marker.
    if not repo.startswith("mlx-community/") and not (snapshot / ".readtext-mlx").is_file():
        if "quantization" not in config:
            raise ValueError("This cache entry is not an MLX model.")
    if not any(file.is_file() for file in snapshot.glob("*.safetensors")):
        raise ValueError("The model weights are incomplete.")
    shards = snapshot / "model.safetensors.index.json"
    if shards.exists():
        weight_map = read_json(shards, MAX_INDEX_SIZE).get("weight_map")
        if not isinstance(weight_map, dict) or not weight_map or not all(
                isinstance(name, str) and Path(name).name == name for name in weight_map.values()):
            raise ModelUnavailable("missingFiles")
        if not all((snapshot / name).is_file() for name in set(weight_map.values())):
            raise ValueError("The model weights are incomplete.")
    if config.get("model_type") == "qwen3_tts" and not (snapshot / "speech_tokenizer" / "model.safetensors").is_file():
        raise ValueError("The speech tokenizer is incomplete.")
    try:
        tree = get_cached_repo_tree(repo, revision=revision, cache_dir=DEDICATED_CACHE)
    except CachedRepoTreeNotFoundError:
        tree = []
    file_sizes = {item.path: item.size for item in tree}
    for name in filter_repo_objects(file_sizes, allow_patterns=FILE_PATTERNS):
        file = snapshot / name
        if not file.is_file() or file.stat().st_size != file_sizes[name]:
            raise ValueError("The download is incomplete.")
    size = sum(file.stat().st_size for file in snapshot.rglob("*") if file.is_file())
    return describe(repo, snapshot, config, size)


def finish_shared_qwen():
    # Only an explicit download or a missing-ref recovery needs a full hash pass.
    repo, revision = transfer["QWEN_ID"], transfer["QWEN_REVISION"]
    model = from_cache(repo, revision)
    if not transfer["publish_qwen"](repo_folder(repo), revision, transfer["QWEN_FILES"]):
        raise ModelUnavailable("missingFiles")
    return model


def installed(reuse=None):
    incomplete = []
    models = []
    for folder in sorted(DEDICATED_CACHE.glob("models--*--*")):
        repo = folder.name.removeprefix("models--").replace("--", "/", 1)
        try:
            if reuse and reuse["id"] == repo:
                models.append(reuse)
            elif repo == transfer["QWEN_ID"] and not (folder/"refs/main").exists():
                models.append(finish_shared_qwen())
            else:
                models.append(from_cache(repo))
        except (OSError, ValueError, TypeError, AttributeError, KeyError, RecursionError):
            if (repo.startswith("mlx-community/") or any(folder.glob("snapshots/*/.readtext-mlx"))) and not folder.is_symlink():
                incomplete.append(repo)
    return {"models": models, "incompleteModels": incomplete}


def read_model_config(repo, revision):
    url = hf_hub_url(repo, "config.json", revision=revision)
    try:
        with urlopen(url, timeout=8) as response:
            data = response.read(MAX_CONFIG_SIZE + 1)
    except HTTPError as error:
        if error.code in (401, 403):
            raise ModelUnavailable("notPublic") from error
        if error.code == 404:
            raise ModelUnavailable("missingFiles") from error
        raise
    if len(data) > MAX_CONFIG_SIZE:
        raise ModelUnavailable("missingFiles")
    config = json.loads(data)
    if not isinstance(config, dict):
        raise ModelUnavailable("missingFiles")
    return config


def inspect_model(repo, revision=None):
    repo_folder(repo)
    config = None
    if revision is not None:
        if not re.fullmatch(r"[0-9a-f]{40}", revision):
            raise ValueError("The model revision could not be verified.")
        config = read_model_config(repo, revision)
        # Search already knows the exact revision. Reject unsupported configs before fetching file sizes.
        kind = speech_kind(repo, config)
    try:
        info = HfApi().model_info(repo, revision=revision, files_metadata=True, timeout=12, token=False)
    except GatedRepoError as error:
        raise ModelUnavailable("notPublic") from error
    except RepositoryNotFoundError as error:
        raise ModelUnavailable("notFound") from error
    repo = info.id
    folder = repo_folder(repo)
    if info.gated or info.private:
        raise ModelUnavailable("notPublic")
    if (info.library_name not in {"mlx", "mlx-audio"}
            and "mlx" not in (info.tags or []) and not repo.startswith("mlx-community/")):
        raise ModelUnavailable("notMLX")
    if not re.fullmatch(r"[0-9a-f]{40}", info.sha or "") or (revision is not None and revision != info.sha):
        raise ValueError("The model revision could not be verified.")
    siblings = {item.rfilename: item for item in info.siblings or []}
    file_sizes = {name: item.size for name, item in siblings.items()}
    files = list(filter_repo_objects(file_sizes, allow_patterns=FILE_PATTERNS))
    if not any(name.endswith(".safetensors") and "/" not in name for name in files):
        raise ModelUnavailable("missingFiles")
    config_size = file_sizes.get("config.json")
    if config_size is None or not (0 < config_size <= MAX_CONFIG_SIZE):
        raise ModelUnavailable("missingFiles")
    if config is None:
        config = read_model_config(repo, info.sha)
        kind = speech_kind(repo, config)
    voice_codes = []
    if kind == "qwen3_tts":
        if "speech_tokenizer/model.safetensors" not in files:
            raise ModelUnavailable("missingFiles")
        voice_codes = [voice["language"] for voice in qwen_voices(config)]
    elif kind == "kitten_tts":
        if voice_archive(config) not in files:
            raise ModelUnavailable("missingFiles")
        voice_codes = ["english"]
    elif kind == "kokoro":
        packs = [path.stem for path in map(Path, files)
                 if path.parent == Path("voices") and path.suffix == ".safetensors"]
        voices = kokoro_voices(packs)
        if not voices:
            raise ModelUnavailable("missingFiles")
        voice_codes = [voice["language"] for voice in voices]
    if any(file_sizes[name] is None or file_sizes[name] < 0 for name in files):
        raise ModelUnavailable("unknownSize")
    # The installer uses the same file filter at the revision checked here.
    snapshot = folder / "snapshots" / info.sha
    size = 0
    for name in files:
        item = siblings[name]
        digest = item.lfs.sha256 if item.lfs else item.blob_id
        path = snapshot / name
        if Path(name).is_absolute() or ".." in Path(name).parts:
            raise ModelUnavailable("missingFiles")
        if path.is_file() and path.stat().st_size == item.size and (
                path.resolve() == path or (digest and path.resolve() == folder / "blobs" / digest)):
            continue
        try:
            if not transfer["cached_blob"](folder, digest, item.size):
                size += item.size
        except BlockingIOError:
            raise ModelUnavailable("busy")
    result = {"id": repo, "revision": info.sha, "bytes": size}
    codes = list(dict.fromkeys(code for code in voice_codes if code))
    if codes:
        result["voiceLanguages"] = {"kind": kind, "codes": codes}
    return result


def search_models(query):
    matches = HfApi().list_models(
        search=query, pipeline_tag="text-to-speech", filter="mlx", gated=False,
        expand=["sha"], sort="downloads", limit=24, token=False,
    )
    revisions = {model.id: model.sha for model in matches}
    results = {}
    incomplete = False
    with ThreadPoolExecutor(max_workers=6) as pool:
        checks = [pool.submit(inspect_model, repo, revision) for repo, revision in revisions.items()]
        for check in checks:
            try:
                model = check.result()
            except ModelUnavailable:
                continue
            except Exception:
                # One failed request must not hide the other confirmed matches.
                incomplete = True
                continue
            results.setdefault(model["id"], model)
    return {"results": list(results.values()), "incomplete": incomplete}


def download_progress_bar(total_bytes):
    lock = Lock()

    class SnapshotProgress(tqdm):
        def __init__(self, *args, name=None, **kwargs):
            # Hugging Face reports file counts, transfer bytes and reconstructed bytes separately.
            self.reports_bytes = name == "huggingface_hub.snapshot_download"
            self.last_report = float("-inf")
            kwargs["disable"] = True
            super().__init__(*args, name=name, **kwargs)

        def update(self, n=1):
            if not self.reports_bytes or total_bytes == 0:
                return
            with lock:
                # Keep retry corrections from Hugging Face. Its own total grows as each file starts.
                self.n += int(n or 0)
                now = monotonic()
                if now - self.last_report >= 0.2 or self.n >= total_bytes:
                    emit(downloadProgress={
                        "stage": "transferring",
                        "receivedBytes": min(max(0, self.n), total_bytes),
                        "totalBytes": total_bytes,
                    })
                    self.last_report = now

    return SnapshotProgress


def download(repo, revision):
    if not re.fullmatch(r"[0-9a-f]{40}", revision):
        raise ValueError("A checked model revision is required to download.")
    checked = inspect_model(repo, revision=revision)
    repo, total_bytes = checked["id"], checked["bytes"]
    folder = repo_folder(repo)
    emit(downloadProgress={"stage": "transferring", "receivedBytes": 0, "totalBytes": total_bytes})
    transfer["enable_resume"](DEDICATED_CACHE)
    snapshot = Path(snapshot_download(
        repo, revision=revision, cache_dir=DEDICATED_CACHE, allow_patterns=FILE_PATTERNS,
        token=False, tqdm_class=download_progress_bar(total_bytes),
    ))
    emit(downloadProgress={"stage": "verifying", "receivedBytes": total_bytes, "totalBytes": total_bytes})
    if repo == transfer["QWEN_ID"] and revision == transfer["QWEN_REVISION"]:
        return finish_shared_qwen()
    (snapshot / ".readtext-mlx").touch()
    checked = from_cache(repo, revision=revision)
    refs = folder / "refs"
    refs.mkdir(exist_ok=True)
    # Publish the reference only after the complete snapshot and voice files arrive.
    with tempfile.NamedTemporaryFile(mode="w", dir=refs, delete=False) as reference:
        reference.write(revision)
    os.replace(reference.name, refs / "main")
    return checked


def main():
    DEDICATED_CACHE.mkdir(parents=True, exist_ok=True)
    action = sys.argv[2]
    if action == "search":
        emit(search=search_models(sys.argv[3]))
        return
    if action == "inspect":
        repo = sys.argv[3]
        try:
            result = inspect_model(repo)
        except ModelUnavailable as error:
            result = {"id": repo, "issue": str(error)}
        emit(inspection=result)
        return
    if action == "download":
        emit(**installed(download(sys.argv[3], sys.argv[4])))
        return
    elif action == "delete":
        repo = sys.argv[3]
        from_cache(repo)
        shutil.rmtree(repo_folder(repo))
    elif action != "list":
        raise ValueError("Unknown model operation.")
    emit(**installed())


if __name__ == "__main__":
    try:
        main()
    except ModelUnavailable as error:
        emit(issue=str(error))
        sys.exit(1)
    except Exception as error:
        emit(error=str(error).strip().replace("\n", " ")[:420])
        sys.exit(1)
