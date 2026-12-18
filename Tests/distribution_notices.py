"""Check the source notices or the exact resources in a staged application."""
from pathlib import Path
import hashlib
import sys
import zipfile

root = Path(__file__).resolve().parents[1]
local = Path(sys.argv[1]) if len(sys.argv) > 1 else root / "Resources/LocalSpeech"
native = local / "NATIVE-NOTICES.txt"
if not native.is_file() or hashlib.sha256(native.read_bytes()).hexdigest() != "0ad0f7deecf96871153c24e660c71a55dc4f930a6fb4af2b666bcf479b99c155":
    sys.exit("Missing or changed pyopenjtalk 0.4.1 component notices. Review upstream COPYING files.")
if not (root / "LICENSE").is_file() or "Copyright (c) 2026 jiediking" not in (root / "LICENSE").read_text():
    sys.exit("Check Read Text license and attribution.")
if (local / "Read-Text-LICENSE.txt").read_bytes() != (root / "LICENSE").read_bytes():
    sys.exit("The bundled license differs from LICENSE.")
third = (local / "THIRD-PARTY-NOTICES.txt").read_text()
icon = (
    "The Read Text app icon is excluded from the MIT license for the code. "
    "To the extent of the rights held by the project owner, the icon may be redistributed "
    "with Read Text software and its source code, including as part of its app bundle, "
    "installation media or source tree. Standalone use requires separate permission from "
    "the rights holder, jiediking. Other rights in the artwork are reserved."
)
if icon not in " ".join(third.split()):
    sys.exit("Missing or changed Read Text icon redistribution notice.")
if "CPython 3.12 managed runtime changes" not in third or "native/python/LICENSE" not in third:
    sys.exit("Missing CPython changes or license reference")
for text in ("qwen-tts-compat 0.1.1.post1", "Voicebox Contributors", "Ryuichi Yamamoto", "Nagoya Institute of Technology",
             "https://creativecommons.org/licenses/by/3.0/", "NATIVE-NOTICES.txt",
             "unidic-lite 1.0.8", "The UniDic Consortium", "LICENSE.unidic"):
    if text not in third:
        sys.exit("Missing third-party attribution: " + text)
if len(sys.argv) > 1:
    license_file = local / "native/python/LICENSE"
    if (not license_file.is_file() or hashlib.sha256(license_file.read_bytes()).hexdigest()
            != "3b2f81fe21d181c499c59a256c8e1968455d6689d269aa85373bfb6af41da3bf"):
        sys.exit("Missing or changed CPython license")
    wheels = list((local / "native").glob("*.whl"))
    if len(wheels) != 1 or not wheels[0].name.startswith("pyopenjtalk-0.4.1-"):
        sys.exit("Update the attribution check before packaging different native components.")
    with zipfile.ZipFile(wheels[0]) as wheel:
        for name in ("pyopenjtalk-0.4.1.dist-info/licenses/LICENSE.md", "pyopenjtalk/htsvoice/LICENSE_mei_normal.htsvoice"):
            if not wheel.read(name).strip():
                sys.exit("Empty third-party license: " + name)
print("PASS Read Text license, icon terms, dictionary, native components and voice attribution")
