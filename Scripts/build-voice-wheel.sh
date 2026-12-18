#!/bin/zsh -f
# Maintainer only. Build the single native dependency with no upstream arm64 wheel.
set -euo pipefail
cd "${0:A:h}/.."
[[ "$(uname -m)" == arm64 ]] || exit 1
resources="$PWD/Resources/LocalSpeech"
out="$resources/native"
work="$(mktemp -d /private/tmp/read-text-wheel.XXXXXXXX)"
trap 'rm -rf -- "$work"' EXIT
export TMPDIR="$work"
cd "$work"
python3.12 -I -m venv env
export PATH="$work/env/bin:$PATH"
function pip_locked {
  "$work/env/bin/python" -I -m pip --isolated --disable-pip-version-check "$1" --no-deps --require-hashes --no-build-isolation "${@:2}"
}
pip_locked install -r "$resources/build-requirements.txt"
pip_locked install -r "$resources/voicebox-build-requirements.txt"
grep '^pyopenjtalk==' "$resources/voicebox-requirements.txt" > native.txt
export CFLAGS="-g0 -ffile-prefix-map=$work=."
export CXXFLAGS="$CFLAGS"
export MACOSX_DEPLOYMENT_TARGET=26.0
pip_locked wheel --no-cache-dir -w wheels -r native.txt
wheels=(wheels/pyopenjtalk-*-cp312-cp312-macosx_*_arm64.whl)
[[ ${#wheels} == 1 ]]
mkdir -p "$out"
cp "$wheels[1]" "$out/"
cd "$out"
shasum -a 256 "${wheels[1]:t}" > SHA256SUMS
