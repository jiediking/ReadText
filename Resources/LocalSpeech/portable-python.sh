# Shared by the packaging Mac and the installation launcher.
function python_archive_info {
    release=20261211
    local asset=cpython-3.12.16%2B20261211-aarch64-apple-darwin-install_only_stripped.tar.gz
    archive_sha=3bd0bed8be496ce15ab7cd4e6d0426a43d72c238c3e101a618f078b8204ce937
    archive_url="https://github.com/astral-sh/python-build-standalone/releases/download/$release/$asset"
}

function install_python_modules {
    local lib="$1/lib/python3.12" payload="$2"
    local module=_socket.cpython-312-darwin.so
    (cd "$payload" && shasum -a 256 -c SHA256SUMS) || return 12
    cp "$payload/client.py" "$lib/http/client.py" || return 13
    cp "$payload/$module" "$lib/lib-dynload/$module" || return 13
    cp "$payload/LICENSE" "$1/LICENSE-CPython-modules.txt"
}

# Sourced by read-text-local.sh with the service installation lock held.
function portable_python {
    local release archive_sha archive_url
    python_archive_info
    local tools="$data_root/tools" key
    key="$(shasum -a 256 < "$resources/native/python/SHA256SUMS")" || exit 12
    local dir="$tools/python-$release-${key[1,12]}"
    python312="$dir/bin/python3.12"
    mkdir -p "$tools"
    : >> "$tools/python.lock"
    zsystem flock -e -t 0 -f pythonLock "$tools/python.lock" || exit 10
    # Never patch a shared interpreter or the service's rollback target in place.
    local check="$resources/runtime-check.py"
    if [[ -e "$dir" || -L "$dir" ]] && ! "$python312" -ISB "$check" --base 2>/dev/null; then
        dir="$dir-$service"
        python312="$dir/bin/python3.12"
    fi
    if [[ ! -x "$python312" ]]; then
        local archive="$tools/$release.tar.gz.part"
        fetch_archive runtime "$archive_url" "$archive" "$archive_sha"
        local stage="$work/extract"
        mkdir "$stage"
        prepare_step tar -xzf "$archive" -C "$stage"
        [[ ! -e "$dir" && ! -L "$dir" && -x "$stage/python/bin/python3.12" ]] || exit 13
        install_python_modules "$stage/python" "$resources/native/python" || exit 12
        "$stage/python/bin/python3.12" -ISB "$check" --base || exit 13
        mv "$stage/python" "$dir"
        rmdir "$stage"
        rm -f "$archive"
    fi
    zsystem flock -u "$pythonLock"
    "$python312" -ISB "$check" --base || exit 13
}
