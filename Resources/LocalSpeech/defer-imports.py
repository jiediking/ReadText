"""Defer optional dependencies in a newly installed, pinned local speech venv."""
import hashlib
from pathlib import Path
import sys
import sysconfig


def checked_source(relative, expected):
    source = Path(sysconfig.get_path("purelib")) / relative
    if sys.prefix == sys.base_prefix or not source.resolve().is_relative_to(Path(sys.prefix).resolve()):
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
    # Transformers 5.20.2 uses this metric only in assisted text generation.
    source, text = checked_source("transformers/generation/candidate_generator.py",
                                  "9ea0ef9a0ebca5a0f26ad06ba0871f6a74fe9f5b05fbdde7b215d2f7fa25e61b")
    text = text.replace("if is_sklearn_available():\n    from sklearn.metrics import roc_curve\n", "")
    call = "                fpr, tpr, thresholds = roc_curve("
    text = text.replace(call, "                from sklearn.metrics import roc_curve\n" + call)
    source.write_text("# Read Text modification: defer metrics until scoring is needed.\n" + text)
