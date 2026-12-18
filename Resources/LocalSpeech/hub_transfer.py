"""Shared model cache checks and worker-only Hub transfer support."""
from pathlib import Path
from functools import lru_cache
from contextlib import ExitStack
import fcntl
import hashlib
import os
import re
import stat
import tempfile


def _file_identity(info):
    return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns


@lru_cache(maxsize=64)
def _verified_blob(path, identity, expected):
    with path.open("rb") as stream:
        if len(expected) == 40:  # Git blob identifier for ordinary Hub files
            digest = hashlib.sha1(f"blob {identity[2]}\0".encode())
            hashlib.file_digest(stream, lambda: digest)
        else:
            digest = hashlib.file_digest(stream, "sha256")
        return digest.hexdigest() == expected and _file_identity(os.fstat(stream.fileno())) == identity


def cached_blob(repo, digest, size):
    """Check a detached blob. This can reduce an estimate, never publish a model."""
    if not re.fullmatch(r"[a-f0-9]{40}|[a-f0-9]{64}", digest or ""):
        return False
    blob = repo/"blobs"/digest
    lock = repo.parent/".locks"/repo.name/(digest+".lock")
    if not blob.is_file() or blob.resolve() != blob:
        return False
    with ExitStack() as stack:
        if lock.exists() or lock.is_symlink():
            if not lock.is_file() or lock.resolve() != lock:
                return False
            handle = stack.enter_context(lock.open("rb"))
            fcntl.flock(handle, fcntl.LOCK_SH | fcntl.LOCK_NB)
        info = blob.stat()
        return (info.st_size == size and info.st_uid == os.getuid()
                and _verified_blob(blob, _file_identity(info), digest))


def has_in_progress_download(blobs_dir):
    if not blobs_dir.exists():
        return False
    repo = blobs_dir.parent
    try:
        for partial in blobs_dir.glob("*.incomplete"):
            match = re.fullmatch(r"([a-f0-9]{64}|[a-f0-9]{40})(?:\.[a-f0-9]{8})?\.incomplete", partial.name)
            if not match or blobs_dir.is_symlink() or repo.is_symlink() or partial.is_symlink():
                return True
            blob = blobs_dir / match[1]
            lock = repo.parent / ".locks" / repo.name / (blob.name + ".lock")
            if blob.is_symlink() or not blob.is_file() or lock.is_symlink():
                return True
            # Hub uses a per-blob flock. A busy writer or an unverifiable file
            # keeps the model out of the catalog. Cache by file identity.
            with ExitStack() as stack:
                if lock.exists():
                    if not lock.is_file():
                        return True
                    handle = stack.enter_context(lock.open("rb"))
                    fcntl.flock(handle, fcntl.LOCK_SH | fcntl.LOCK_NB)
                if not _verified_blob(blob, _file_identity(blob.stat()), blob.name):
                    return True
    except OSError:
        return True
    return False


# Voicebox streams this fixed revision only. Use Hub blob IDs (Git for
# ordinary files, SHA-256 for LFS) so verification needs no Hub request.
QWEN_ID = "mlx-community/Qwen3-TTS-12Hz-0.6B-CustomVoice-bf16"
QWEN_REVISION = "6415d95f88be018ff9e46813119dc3bc12261328"
QWEN_FILES = {
    "config.json": (5853, "206c9bcefaa7f177857e1166247a04a41f9dbec8"),
    "generation_config.json": (245, "1872b16d4535564abf2db5d6debe6cddd82b7f2e"),
    "merges.txt": (1671839, "20024bfe7c83998e9aeaf98a0cd6a2ce6306c2f0"),
    "model.safetensors": (1811626550, "e6eb20e645c5a28ee66bf8434edb5b67a5f151530dab63afe22787d71bcf5382"),
    "model.safetensors.index.json": (32289, "eb503ec4fd11fa48815736f51b27667cd6a77106"),
    "preprocessor_config.json": (127, "0525dd953bb9241912f7147666f0d535165d5d4f"),
    "speech_tokenizer/config.json": (2336, "06cc8dc4c5ec8a1929086b71b98c313020d9268b"),
    "speech_tokenizer/configuration.json": (76, "ab58e2eaf53cd14a1a2a7527d9261ceea93a24cd"),
    "speech_tokenizer/model.safetensors": (682293092, "836b7b357f5ea43e889936a3709af68dfe3751881acefe4ecf0dbd30ba571258"),
    "speech_tokenizer/preprocessor_config.json": (234, "ba40914f4f49ab98a8ca545d4892ef7291a39592"),
    "tokenizer_config.json": (7344, "6ff9fd60cc623bb54bbd603cbd418c97a11528d7"),
    "vocab.json": (2776833, "4783fe10ac3adce15ac8f358ef5462739852c569"),
}


def publish_qwen(repo, revision, manifest, confirm=None):
    """Publish a pinned snapshot only while its files and any Voicebox marker are stable."""
    snapshot = repo/"snapshots"/revision
    ref = repo/"refs"/"main"
    marker = repo/".voicebox"/"downloading-main"
    if (repo.is_symlink() or snapshot.resolve() != snapshot or ref.parent.is_symlink()
            or ref.is_symlink() or (ref.exists() and ref.read_text().strip() != revision)):
        return False
    if confirm:
        if (marker.parent.is_symlink() or marker.is_symlink() or not marker.is_file()
                or (marker.parent/"verified-main.json").is_symlink()):
            return False
        generation = _file_identity(marker.stat())

    with ExitStack() as stack:
        checked = {}
        for name, (size, digest) in manifest.items():
            lock = repo.parent/".locks"/repo.name/(digest+".lock")
            if lock.exists() or lock.is_symlink():
                if not lock.is_file() or lock.resolve() != lock:
                    return False
                writer = stack.enter_context(lock.open("rb"))
                fcntl.flock(writer, fcntl.LOCK_SH | fcntl.LOCK_NB)
            path = (snapshot/name).resolve(strict=True)
            if path not in (snapshot/name, repo/"blobs"/digest) or not path.is_file():
                return False
            identity = _file_identity(path.stat())
            if identity[2] != size or not _verified_blob(path, identity, digest):
                return False
            checked[snapshot/name] = identity
        if (has_in_progress_download(repo/"blobs") or ref.parent.is_symlink()
                or (confirm and _file_identity(marker.stat()) != generation)
                or any(_file_identity(file.stat()) != ident for file, ident in checked.items())):
            return False
        # Fixed-commit Hub downloads never publish main. Link a complete ref
        # without overwriting a different revision selected by another worker.
        if not ref.exists():
            ref.parent.mkdir(exist_ok=True)
            with tempfile.NamedTemporaryFile(mode="w", dir=ref.parent) as temp:
                temp.write(revision)
                temp.flush()
                try:
                    os.link(temp.name, ref)
                except FileExistsError:
                    pass
        if ref.is_symlink() or ref.read_text().strip() != revision:
            return False
        return confirm() if confirm else True


def _prefix(out, cache, size):
    if not isinstance(getattr(out, "name", None), str) or not size or out.tell():
        return None
    dest = Path(out.name)
    blobs = dest.parent
    match = re.fullmatch(r"([a-f0-9]{64})\.[a-f0-9]{8}\.incomplete", dest.name)
    if (not match or blobs.name != "blobs" or not blobs.parent.name.startswith("models--")
            or blobs.parent.parent != cache or blobs.resolve() != blobs):
        return None
    digest = match[1]
    candidates = []
    for path in blobs.glob(digest + ".*.incomplete"):
        if path == dest or not re.fullmatch(r"[a-f0-9]{64}\.[a-f0-9]{8}\.incomplete", path.name):
            continue
        try:
            info = path.lstat()
        except OSError:
            continue
        if (stat.S_ISREG(info.st_mode) and info.st_uid == os.getuid() and info.st_nlink == 1
                and 0 < info.st_size < size):
            candidates.append((info.st_size, path, info))
    if not candidates:
        return None
    length, path, info = max(candidates)
    # The Hub holds the blob writer lock. Never append to or rename its old temporary files.
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except OSError:
        return None
    with os.fdopen(fd, "rb") as source:
        if os.fstat(fd) != info:
            return None
        remaining = length
        while remaining:
            chunk = source.read(min(remaining, 1024*1024))
            if not chunk:
                out.seek(0)
                out.truncate()
                return None
            out.write(chunk)
            remaining -= len(chunk)
    return digest


def enable_resume(cache, progress_bar=None):
    from huggingface_hub import __version__, file_download as hub
    if __version__ != "2.6.0" and not (__version__ == "0.36.2" and progress_bar):
        return
    cache = Path(cache).resolve()
    http_get = hub.http_get

    def download(url, temp_file, **kwargs):
        # Observe the actual offset after prefix selection, including a clean
        # restart after a bad prefix. Hub reuses this bar on transport retries.
        if progress_bar and kwargs.get("_tqdm_bar") is None:
            kwargs["_tqdm_bar"] = progress_bar(temp_file)
        return http_get(url, temp_file, **kwargs)

    def fetch(url, temp_file, **kwargs):
        # Recursive transport retries are already positioned by the Hub.
        if __version__ != "2.6.0" or "resume_size" in kwargs:
            return download(url, temp_file, **kwargs)
        size = kwargs.get("expected_size")
        digest = _prefix(temp_file, cache, size)
        if not digest:
            return download(url, temp_file, **kwargs)

        def valid():
            temp_file.flush()
            with open(temp_file.name, "rb") as result:
                return (os.fstat(result.fileno()).st_size == size
                        and hashlib.file_digest(result, "sha256").hexdigest() == digest)

        try:
            download(url, temp_file, resume_size=temp_file.tell(), **kwargs)
            if valid():
                return
        except Exception as error:
            if getattr(getattr(error, "response", None), "status_code", None) != 416:
                raise
        # A bad prefix or rejected range gets one clean attempt before publication.
        temp_file.seek(0)
        temp_file.truncate()
        download(url, temp_file, **kwargs)
        if not valid():
            raise OSError("Model download failed verification.")

    hub.http_get = fetch
