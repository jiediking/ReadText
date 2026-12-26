"""Exercise the non-MLX loader offline with a local Qwen CustomVoice 0.6B snapshot."""
import os
from pathlib import Path
import sys

snapshot = Path(sys.argv[1]).resolve(strict=True)
if not (snapshot / "speech_tokenizer/model.safetensors").is_file():
    raise SystemExit("Provide a complete local CustomVoice snapshot.")
os.environ.update(HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1", HF_HUB_DISABLE_TELEMETRY="1")

import numpy as np
from qwen_tts import Qwen3TTSModel
from safetensors import safe_open
import torch

torch.manual_seed(423)
model = Qwen3TTSModel.from_pretrained(
    str(snapshot), device_map="cpu", dtype=torch.float32, attn_implementation="eager"
)
# Transformers can silently leave the projection biases at their initial values.
state = model.model.state_dict()
with safe_open(snapshot / "model.safetensors", framework="pt") as weights:
    for name in weights.keys():
        assert list(state[name].shape) == weights.get_slice(name).get_shape(), name
    for layer in ("linear_fc1", "linear_fc2"):
        key = f"talker.text_projection.{layer}.bias"
        assert torch.equal(state[key], weights.get_tensor(key).float()), key

# Synthesis only needs the decoder. It can succeed with a randomly initialized
# Mimi encoder if Transformers misses the checkpoint's original flat names.
tokenizer = model.model.speech_tokenizer.model.state_dict()
with safe_open(snapshot / "speech_tokenizer/model.safetensors", framework="pt") as weights:
    loaded = set()
    for name in weights.keys():
        key = name
        if key not in tokenizer:  # Transformers split Mimi's encoder and decoder.
            key = key.replace("encoder.encoder.layers.", "encoder.encoder.encoder_seanet.layers.")
            key = key.replace("encoder.encoder_transformer.", "encoder.encoder.encoder_transformer.")
            key = key.replace("encoder.downsample.", "encoder.encoder.downsample.")
        assert torch.equal(tokenizer[key].float(), weights.get_tensor(name).float()), name
        loaded.add(key)
    assert loaded == tokenizer.keys()

wavs, rate = model.generate_custom_voice(
    text="Good afternoon.", language="English", speaker="Serena",
    max_new_tokens=96, do_sample=False, subtalker_dosample=False,
)
samples = np.asarray(wavs[0])
assert rate == 24000 and samples.size > rate * .2
assert np.isfinite(samples).all() and samples.std() > .001
print("PASS Qwen CPU loader, projection biases, tokenizer weights and non-silent synthesis")
