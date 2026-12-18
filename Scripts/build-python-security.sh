#!/bin/zsh -f
# Build only on the packaging Mac. The target Mac never needs a compiler.
set -euo pipefail
cd "${0:A:h}/.."
project="$PWD"
resources="$project/Resources/LocalSpeech"
out="$resources/native/python"
[[ "$(uname -m)" == arm64 && ! -e "$out" ]]
work="$(mktemp -d /private/tmp/read-text-python.XXXXXXXX)"
trap 'rm -rf -- "$work"' EXIT
cd "$work"
source "$resources/portable-python.sh"
python_archive_info
revision=e79b33bf3427390b8b1532463d18001a08f23c39
function fetch_input {
    /usr/bin/curl -q --fail --silent --show-error --location --retry 2 --max-time 300 \
        --proto '=https' --proto-redir '=https' "$1" -o "$2"
    print -r -- "$3  $2" | /usr/bin/shasum -a 256 -c -
}
function upstream {
    fetch_input "https://raw.githubusercontent.com/python/cpython/$revision/$1" "$1" "$2"
}
mkdir -p Lib/http Modules/clinic payload
upstream Lib/http/client.py 49c6ad24d743d0c4b4535a639b96bea18310ee23e0f3f38bf24f3b28903525d0
upstream Modules/socketmodule.c 88d874b97250e66ec590c99ad3918de862e7e1561cb84dc79d4b8f7db20be236
upstream Modules/socketmodule.h d67c87f5e0c25d203a4691651f7f64044385013a29751351b3474ceb5d172c2a
upstream Modules/clinic/socketmodule.c.h 19f206d54c8d9f4c50d3342eaf2493523849539f4695879191f53950abe8888c
upstream Modules/addrinfo.h c531375ca773de8693d31b45ccb8d72a8582c94bd6161e8a9ddf2b38c06ad6be
upstream LICENSE 3b2f81fe21d181c499c59a256c8e1968455d6689d269aa85373bfb6af41da3bf
fetch_input "$archive_url" base.tar.gz "$archive_sha"
tar -xzf base.tar.gz
inc="$work/python/include/python3.12"
module=_socket.cpython-312-darwin.so
xcrun clang -arch arm64 -DNDEBUG -fno-strict-overflow -O2 -mmacosx-version-min=11.0 \
    -I"$inc" -I"$inc/internal" -bundle -undefined dynamic_lookup -o "payload/$module" Modules/socketmodule.c
codesign --verify --strict "payload/$module"
cp LICENSE Lib/http/client.py payload/
(cd payload && shasum -a 256 LICENSE client.py "$module" > SHA256SUMS)
install_python_modules "$work/python" "$work/payload"
python/bin/python3.12 -ISB "$project/Tests/python_security.py"
mkdir -p "${out:h}"
mv payload "$out"
