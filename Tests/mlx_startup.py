"""Run offline in a newly provisioned Read Text MLX environment."""
import os
import sys

os.environ["HF_HUB_OFFLINE"] = "1"
import numpy as np
from mlx_audio.tts.models.qwen3_tts import Model
from mlx_audio.resample import resample_audio_array, resample_audio_chunks

samples = np.sin(np.arange(4800, dtype=np.float32) * 0.05)
assert np.array_equal(resample_audio_array(samples, 24000, 24000), samples)
assert "scipy.signal" not in sys.modules, "Qwen imported an unused resampling dependency"

from scipy import signal

fir = signal.firwin(385, 0.9475937167399596 / 3, window=("kaiser", 14.769656459379492))
reference = signal.resample_poly(samples, 2, 3, window=fir, padtype="edge").astype(np.float32)
whole = resample_audio_array(samples, 24000, 16000)
chunks = resample_audio_chunks(np.array_split(samples, 4), 24000, 16000, len(samples),
                               chunk_duration_seconds=0.05)
np.testing.assert_array_equal(whole, reference)
np.testing.assert_allclose(chunks, reference, rtol=1e-6, atol=1e-6)
print("PASS MLX Qwen deferred SciPy, equal-rate bypass, batch and streaming resampling")
