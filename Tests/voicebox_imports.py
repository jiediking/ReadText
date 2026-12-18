"""Offline checks for a fresh Voicebox venv. No model download or playback."""
import importlib.util
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import sys
import tempfile

os.environ.update(HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1", HF_HUB_DISABLE_TELEMETRY="1")
runtime = Path(sys.prefix).parent
if (runtime / "streaming").exists() or not (runtime / "voicebox-0.7.2").is_dir():
    raise SystemExit("Use a fresh Voicebox venv without a streaming overlay.")
subprocess.run([sys.executable, "-I", "-B", "-m", "pip", "--isolated",
                "--disable-pip-version-check", "check"], check=True)
resources = (Path(sys.argv[1]).resolve() if len(sys.argv) > 1
             else Path(__file__).resolve().parents[1] / "Resources/LocalSpeech")
managed = runpy.run_path(str(resources / "managed.py"))

# Run against a real copy of the loader in a long path even on short CI checkouts.
with tempfile.TemporaryDirectory() as scratch:
    base = Path(scratch) / ("Long path 音声 " * 10)
    site = base / "venv/lib/python3.12/site-packages"
    loader = Path(importlib.util.find_spec("espeakng_loader").origin).parent
    shutil.copytree(loader, site / "espeakng_loader")
    os.chdir(base)
    sys.path.insert(0, str(site))
    try:
        managed["configure_voicebox"](base)
        import espeakng_loader
        data = Path(espeakng_loader.get_data_path()).resolve()
        assert len(os.fsencode(data)) >= 160
        assert Path(os.environ["ESPEAK_DATA_PATH"]).resolve() == data
        from misaki.espeak import EspeakFallback
        phonemes = EspeakFallback(british=False).backend.phonemize(["reading"])
        assert phonemes and phonemes[0].strip()
    finally:
        sys.path.remove(str(site))
        os.chdir(runtime)

# Loading the tokenizer must not pull an entire statistics stack into startup.
from types import SimpleNamespace
from transformers.generation.candidate_generator import AssistedCandidateGenerator
assert "sklearn.metrics" not in sys.modules
scorer = object.__new__(AssistedCandidateGenerator)
scorer.assistant_generation_config = SimpleNamespace(
    num_assistant_tokens_schedule="constant", assistant_confidence_threshold=0.5)
scorer.generation_config = SimpleNamespace()
scorer.matches = [1, 0, 1, 0, 1]
scorer.probs = [0.9, 0.2, 0.8, 0.1, 0.7, 0.3]
scorer.update_candidate_strategy(None, None, 0)
assert scorer.generation_config.assistant_confidence_threshold == 0.7
print("PASS Voicebox defers classification metrics and preserves scoring")

# A working MLX stream alone would miss failures in the ordinary Qwen import path.
from qwen_tts import Qwen3TTSModel
from mlx_audio.tts import load
from kokoro import KPipeline, KModel
from huggingface_hub import constants
from transformers.utils.hub import is_offline_mode

guard = runpy.run_path(str(runtime / "voicebox-0.7.2/backend/utils/hf_offline_patch.py"))
with guard["force_offline_if_cached"](True):
    assert constants.HF_HUB_OFFLINE and is_offline_mode()

print("PASS Voicebox Qwen, MLX, Kokoro imports and long-path English phonemes")
