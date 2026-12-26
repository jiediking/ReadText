"""Apply compatibility changes only to known sources in a new speech venv."""
import hashlib
from pathlib import Path
import sys
import sysconfig


def checked_source(relative, expected):
    source = Path(sysconfig.get_path("purelib")) / relative
    if (sys.prefix == sys.base_prefix or not source.resolve().is_relative_to(Path(sys.prefix).resolve())
            or not source.is_file() or source.is_symlink() or source.stat().st_nlink != 1):
        raise SystemExit("Expected a dedicated virtual environment.")
    original = source.read_bytes()
    if hashlib.sha256(original).hexdigest() != expected:
        raise SystemExit(f"Unexpected {relative}. Check the pinned wheel.")
    return source, original.decode()


# MLX Audio 0.6.10 imports the codec package even for native-rate speech.
# Keep the original filters, including the separate streaming call site.
source, text = checked_source("mlx_audio/resample.py",
                              "7fcf04813bb8798f5f5882829caaa4e7e53fa030acc7517c58cd0c86eb87f638")
text = text.replace("from scipy import signal\n", "")
for line in ("    fir = signal.firwin(", "    up, down, fir = _polyphase_filter("):
    text = text.replace(line, "    from scipy import signal\n" + line)
source.write_text("# Read Text modification: defer SciPy until resampling is needed.\n" + text)

if sys.argv[1] == "voicebox":
    # qwen-tts-compat 0.1.1.post1 forwards the outer AutoModel flag to a
    # second AutoModel and expects the old cache name in both generation loops.
    source, text = checked_source("qwen_tts/core/models/modeling_qwen3_tts.py",
                                  "6c929eef3bfcdf0e43865512902adf032d6017fb84be17c2018e3e7ff582cdc5")
    loader = "        speech_tokenizer = Qwen3TTSTokenizer.from_pretrained("
    text = text.replace(loader, '        kwargs.pop("_from_auto", None)\n' + loader)
    text = text.replace("        # Prefill",
                        '        past_key_values = kwargs.pop("cache", past_key_values)\n        # Prefill')
    source.write_text("# Read Text modification: adapt nested loading and generation caches.\n" + text)

    # Transformers converts the original weight names by model class. Use MimiModel
    # directly so its encoder weights load. Its decoder now owns both upsampling
    # and the decoder transformer, and Qwen still supplies its own decoder.
    source, text = checked_source("qwen_tts/core/tokenizer_12hz/modeling_qwen3_tts_tokenizer_v2.py",
                                  "c9b6caf698a293b1f9db780877f8c07aedfc379efb0fe2ce3e0a41ae4cc56ad2")
    start = text.index("class Qwen3TTSTokenizerV2Encoder(MimiModel):")
    text = text[:start] + text[text.index("@auto_docstring", start):]
    text = text.replace("self.encoder = Qwen3TTSTokenizerV2Encoder._from_config(self.config.encoder_config)",
                        "self.encoder = MimiModel._from_config(self.config.encoder_config)\n"
                        "        self.encoder.decoder = None")
    source.write_text("# Read Text modification: use the native Mimi encoder weight conversion.\n" + text)
