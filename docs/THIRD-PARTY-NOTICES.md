# Read Text licenses and third-party components

The [MIT license](../LICENSE) covers original Read Text code. The [application notice](../Resources/LocalSpeech/THIRD-PARTY-NOTICES.txt) contains the complete icon terms and third-party credits. The icon may accompany the software and source. Standalone use requires separate permission.

## Source and app contents

- The source includes the [Voicebox 0.7.2 patch](../Resources/LocalSpeech/voicebox-0.7.2.patch) and its MIT notice. The installer fetches the upstream backend separately. The patch changes streaming, readiness and model downloads.
- The [packaging script](../Scripts/build-python-security.sh) uses pinned [CPython 3.12 sources and license](https://github.com/python/cpython/tree/e79b33bf3427390b8b1532463d18001a08f23c39). The app carries the HTTP client, the compiled arm64 socket extension and the upstream license. The launcher installs these corrections into a separate copy of the downloaded runtime before creating its service environment.
- Packaging builds pyopenjtalk 0.4.1 for Apple silicon. The app includes this wheel and the Mei HTS voice from the MMDAgent Project Team, Nagoya Institute of Technology, Department of Computer Science, 2009–2013. See the [voice credit and CC BY 3.0 terms](../Resources/LocalSpeech/THIRD-PARTY-NOTICES.txt) and [native notices](../Resources/LocalSpeech/NATIVE-NOTICES.txt) for Open JTalk, HTS Engine, MeCab and related data.
- The source tree excludes compiled wheels, model weights, personal voice profiles and service databases.

## Downloads during setup

The [component register](COMPONENTS.csv) lists pinned Python inputs and file digests. License fields are a guide. Refer to each upstream distribution for its complete terms, including any bundled native libraries and datasets.

- The [Python bootstrap](../Resources/LocalSpeech/portable-python.sh) downloads a separate interpreter. The [service installer](../Resources/LocalSpeech/read-text-local.sh) verifies the backend archive and uses the [MLX Audio](../Resources/LocalSpeech/mlx-requirements.txt) and [Voicebox](../Resources/LocalSpeech/voicebox-requirements.txt) manifests.
- Read Text [defers the SciPy import in MLX Audio and adapts qwen-tts-compat](../Resources/LocalSpeech/defer-imports.py) for Transformers 5.27.0 in Voicebox. The latter changes cover nested tokenizer loading, generation caches and Mimi encoder weights. See the application notice for credits.
- The UniDic Lite 1.0.8 archive includes its Python wrapper and UniDic 2.1.2 dictionary under separate terms. Preserve the wrapper's MIT notice and the dictionary's BSD-3-Clause notice. The optional Open JTalk dictionary is a separate resource.
- Check the terms for eSpeak NG and its dictionaries separately from the loader. Retain applicable licenses and notices when redistributing components such as phonemizer-fork, num2words, Pedalboard and soxr.

## Models and voices

Read Text downloads models on request. Check the model source in **Manage Models…** before use. The [reviewed repository revisions](../Sources/LocalModelLibrary.swift) identify particular versions. Other revisions and search results may have different terms. Check any voice files and datasets separately before redistributing them.

[Return to Read Text](../README.md)
