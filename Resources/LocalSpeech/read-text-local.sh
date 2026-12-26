#!/bin/zsh
set -euo pipefail

resources="${0:A:h}"
data_root="${READTEXT_LOCAL_ROOT:-$HOME/Library/Application Support/Read Text/Local Speech}"
action="${1:-}"
service="${2:-}"
version="$(<"$resources/runtime-version")"
[[ "$version" == <1-9999> && "$data_root" == /* ]] || exit 2
umask 077
system_path=/usr/bin:/bin:/usr/sbin:/sbin
export PATH="$system_path:/opt/homebrew/bin"
unset PYTHONPATH PYTHONHOME
cd "$resources"

case "$service" in
    mlx) default_port=8000 ;;
    voicebox) default_port=17494 ;;
    *) print -u2 'Usage: read-text-local.sh setup|prepare|repair|update|start mlx|voicebox [port]'; exit 2 ;;
esac
port="${3:-$default_port}"
if [[ "$port" != <1-65535> ]]; then
    print -u2 'Enter a port from 1 to 65535.'
    exit 2
fi
case "$action" in
    setup|prepare|repair|update|start) ;;
    *) print -u2 'Usage: read-text-local.sh setup|prepare|repair|update|start mlx|voicebox [port]'; exit 2 ;;
esac
if [[ "$(/usr/bin/uname -m)" != arm64 ]]; then
    print -u2 'This Read Text local setup requires an Apple Silicon Mac.'
    exit 1
fi

runtime="$data_root/$service/v$version"
python="$runtime/venv/bin/python"
stamp="$runtime/provisioned"
previous="$runtime/.repair-previous"
zmodload zsh/stat
# Never truncate or append to another file through a link, even before verification.
function check_install_file {
    local -a links
    [[ ! -L "$1" ]] || exit 13
    [[ -e "$1" ]] || return 0
    [[ -f "$1" ]] && zstat -A links +nlink "$1" && [[ "$links[1]" == 1 ]] || exit 13
}
if [[ "$action" != start || -e "$previous" ]]; then
    [[ ! -L "$data_root" && ! -L "$data_root/$service" && ! -L "$runtime" ]] || exit 13
fi
mkdir -p "$runtime"
cd "$runtime"
zmodload zsh/system
check_install_file install.lock
: >> install.lock
zsystem flock -e -t 0 -f lockfd install.lock || { print -u2 "Installation in progress."; exit 10; }

# Keep the original paths until the replacement passes all checks. The venv must
# be created at its final path because its scripts can include absolute paths.
directories=(venv)
component_files=(installed-version provisioned .preparing)
if [[ "$service" == voicebox ]]; then
    directories+=(streaming voicebox-0.7.2)
    component_files+=(dependencies.txt)
fi
components=("${directories[@]}" "${component_files[@]}")
function check_components {
    local item
    for item in "${directories[@]}"; do
        [[ ! -L "$1/$item" && ( ! -e "$1/$item" || -d "$1/$item" ) ]] || exit 13
    done
    for item in "${component_files[@]}"; do check_install_file "$1/$item"; done
}
function check_backup {
    local entry item
    [[ -d "$previous" && ! -L "$previous" && -f "$previous/.readtext-backup" && ! -s "$previous/.readtext-backup" ]] || exit 13
    check_install_file "$previous/.readtext-backup"
    for entry in "$previous"/*(DN); do
        item="${entry:t}"
        [[ "$item" == .readtext-backup || ${components[(Ie)$item]} -gt 0 ]] || exit 13
    done
    check_components "$previous"
}
function check_exports {
    # Save As can leave exports outside today's configured audio folder.
    # As in the installer, exempt only intact Gradio samples from older runtimes.
    local site="$1/venv/lib/python3.12/site-packages" file hash record
    find -x "$1" -type f -iname '*.mp3' -print0 | while IFS= read -r -d '' file; do
        if [[ "$service" == voicebox && "$file" == "$site/gradio/"* && "$file" != *$'\n'* && "$file" != *$'\r'* ]]; then
            hash="$(openssl dgst -sha256 -binary < "$file" | openssl base64 -A | tr '+/' '-_' | tr -d '=')" || exit 17
            record="${file#"$site/"},sha256=$hash,$(/usr/bin/stat -f %z "$file")"
            if grep -Fxq -e "$record" -e "$record"$'\r' /dev/null "$site"/gradio-*.dist-info/RECORD(N.); then continue; fi
        fi
        exit 17
    done || exit 13  # A failed scan must stop the update even if find returned no files.
}
function restore_runtime {
    local item saved='' had_stamp=0
    check_backup
    # Recovery itself may have stopped just after moving the stamp back.
    if [[ -f "$previous/provisioned" || -f "$stamp" ]]; then had_stamp=1; fi
    for item in "${components[@]}"; do
        # Keep both copies after an abrupt exit, including any new preparation marker.
        [[ -e "$previous/$item" || ( "$item" == .preparing && "$had_stamp" == 1 ) ]] || continue
        if [[ -e "$runtime/$item" || -L "$runtime/$item" ]]; then
            if [[ -z "$saved" ]]; then saved="$(mktemp -d "$runtime/incomplete.XXXXXXXX")" || exit 13; fi
            mv "$runtime/$item" "$saved/"
        fi
        if [[ -e "$previous/$item" ]]; then mv "$previous/$item" "$runtime/$item"; fi
    done
    rm -f "$previous/.readtext-backup"
    rmdir "$previous"
}
if [[ -e "$previous" || -L "$previous" ]]; then restore_runtime; fi
repair=0
updating=0
if [[ "$action" == update ]]; then
    [[ -x "$python" && -f "$stamp" && "$(<"$stamp")" == "$version" ]] || exit 13
    updating=1
    action=repair
fi
if [[ "$action" == repair ]]; then
    repair=1
    action=prepare
fi

# Progress records contain counters only. Keep URLs, headers and pip output out of the UI.
prepare_error=13
work=''
building=0
transfer=''
function archive_total {
    # Only the final response describes the payload, not an intermediate redirect.
    /usr/bin/awk '
        /^HTTP\// { code=$2; total=0; ranges=0 }
        tolower($1)=="content-length:" && code==200 { total=$2+0 }
        tolower($1)=="accept-ranges:" && tolower($2) ~ /^bytes/ { ranges=1 }
        tolower($1)=="content-range:" && code==206 { split($3,a,"/"); total=a[2]+0; ranges=1 }
        END { if (code==200 || code==206) printf "%.0f %d",total,ranges }
    ' "$work/headers"
}

function finish_install {
    # The old or partly installed venv may contain commands named find, mv, etc.
    local PATH="$system_path" partial='' item
    trap - ZERR EXIT
    trap '' TERM INT
    # Called under the service lock, after the active worker has exited.
    if [[ -n "$transfer" && -f "$transfer" ]]; then
        local -a info bytes
        info=( $(archive_total) )
        zstat -A bytes +size "$transfer"
        if [[ "${info[2]:-0}" != 1 || "$bytes[1]" -le 0 || "$bytes[1]" -ge "${info[1]:-0}" ]]; then
            rm -f -- "$transfer"
        fi
    fi
    if (( building )) && [[ ! -f "$stamp" ]]; then
        # Exports can also land in the replacement before a failed health check.
        # Move it out of the way first and keep it if the scan fails.
        partial="$(mktemp -d "$runtime/incomplete.XXXXXXXX")" || exit 13
        for item in "${directories[@]}"; do
            if [[ "$item" != streaming && -d "$runtime/$item" && ! -L "$runtime/$item" ]]; then
                mv "$runtime/$item" "$partial/"
            fi
        done
        rm -f -- "$runtime/.preparing"
        if [[ "$service" == voicebox ]]; then
            rm -f -- "$runtime/dependencies.txt"
        fi
    fi
    if [[ -d "$previous" ]]; then restore_runtime; fi
    if [[ -n "$partial" ]] && (check_exports "$partial"); then rm -rfx -- "$partial"; fi
    if [[ -n "$work" ]]; then rm -rf -- "$work"; fi
}

function prepare_step {
    local -a bytes info records
    local last=-1 total=0 rc=0
    if [[ -n "$transfer" ]]; then
        : > "$work/headers"
        print -r -- "$kind 0" >&3
    fi
    if [[ "${pip_install:-0}" == 1 ]]; then
        "$@" > >(/usr/bin/awk '
            /^Progress [0-9]+ of [0-9]+$/ {print "component",$2,$4; fflush()}
            /^Installing collected packages:/ {print "dependencies"; fflush()}
        ' >&3) &
    else
        "$@" &
    fi
    local worker=$!
    trap 'kill -TERM "$worker" 2>/dev/null || true; wait "$worker" 2>/dev/null || true; exit 130' TERM INT
    if [[ -n "$transfer" || "${pip_install:-0}" == 1 ]]; then
        while kill -0 "$worker" 2>/dev/null; do
            if [[ -n "$transfer" ]]; then
                if zstat -A bytes +size "$transfer" 2>/dev/null && [[ "$bytes[1]" != "$last" ]]; then
                    last="$bytes[1]"
                    if (( !total )); then
                        info=( $(archive_total) )
                        total=${info[1]:-0}
                    fi
                    if (( total >= last && total > 0 )); then
                        print -r -- "$kind $last $total" >&3
                    elif (( last > 0 )); then
                        print -r -- "$kind $last" >&3
                    fi
                fi
            else
                records=("$runtime"/venv/lib/python3.12/site-packages/*.dist-info/RECORD(N.))
                if (( $#records > last && $#records > 0 )); then
                    last=$#records
                    print -r -- "installed $last" >&3
                fi
            fi
            zselect -t 30 || true
        done
    fi
    wait "$worker" || rc=$?
    if [[ "$action" == prepare ]]; then
        trap 'exit 130' TERM INT
        # The archive helper needs curl's own status to distinguish a refused
        # Range request from an ordinary interruption.
        if (( rc )) && [[ -z "$transfer" ]]; then return "$prepare_error"; fi
    else
        trap - TERM INT
    fi
    return "$rc"
}

function fetch_archive {
    local kind=$1 url=$2 part=$3 sha=$4 rc
    local -a resume
    check_install_file "$part"
    if [[ -s "$part" ]]; then
        if [[ "$(shasum -a 256 < "$part")" == "$sha  -" ]]; then return; fi
        resume=(--continue-at -)
    fi
    while true; do
        transfer="$part"
        if prepare_step /usr/bin/curl -q --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
            --connect-timeout 20 --max-time 900 --retry 2 --dump-header "$work/headers" "${resume[@]}" "$url" -o "$part"; then
            transfer=''
            if [[ "$kind" == runtime ]]; then print -r -- verifying-runtime >&3; fi
            if [[ "$(shasum -a 256 < "$part")" == "$sha  -" ]]; then return; fi
            rm -f -- "$part"
            (( $#resume )) || exit 12
        else
            rc=$?
            (( $#resume )) || exit 11
            if (( rc != 33 )) && ! grep -Eq '^HTTP/[^ ]+ 416' "$work/headers"; then
                # No new response means the previously saved prefix is still reusable.
                if [[ ! -s "$work/headers" ]]; then transfer=''; fi
                exit 11
            fi
            rm -f -- "$part"
        fi
        resume=()
    done
}

if [[ "$action" != start && ( "$repair" == 1 || ! -x "$python" || ! -f "$stamp" || "$(<"$stamp")" != "$version" ) ]]; then
    # These installer files may be truncated, moved or removed during recovery.
    # Reject aliases and unexpected directories before touching the old runtime.
    check_components "$runtime"
    if [[ "$service" == voicebox ]]; then check_install_file "$runtime/voicebox-0.7.2.tar.gz"; fi
    if [[ "$action" == prepare ]]; then
        # A resumed interpreter download can replace or remove its partial archive.
        [[ ! -L "$data_root/tools" ]] || exit 13
        check_install_file "$data_root/tools/python.lock"
        exec 3>&1 1>/dev/null
        zmodload zsh/zselect
        work="$(mktemp -d "$runtime/.install.XXXXXXXX")"
        trap finish_install ZERR EXIT
        trap 'exit 130' TERM INT
        export TMPDIR="$work/"
        if (( updating )); then print -r -- updating >&3
        elif (( repair )); then print -r -- repairing >&3
        fi
        export PATH="$system_path"
        source "$resources/portable-python.sh"
        portable_python
    else
        python312=/opt/homebrew/bin/python3.12
        if [[ ! -x "$python312" ]]; then
            python312=/Library/Frameworks/Python.framework/Versions/3.12/bin/python3.12
            [[ -x "$python312" ]] || { print -u2 "Install Python 3.12 with brew install python@3.12"; exit 1; }
        fi
    fi
    # Without a valid stamp these paths may contain unrelated files.
    if [[ ! -f "$stamp" || "$(<"$stamp")" != "$version" ]]; then repair=0; fi
    if (( repair )); then
        mkdir "$previous"
        : > "$previous/.readtext-backup"
        for item in "${components[@]}"; do
            if [[ -e "$runtime/$item" || -L "$runtime/$item" ]]; then
                mv "$runtime/$item" "$previous/"
            fi
        done
        check_exports "$previous"
    fi
    # Keep unrecognized files alongside their directories, even after success.
    backup=''
    for item in "${components[@]}"; do
        if [[ -e "$runtime/$item" || -L "$runtime/$item" ]]; then
            if [[ -z "$backup" ]]; then backup="$(/usr/bin/mktemp -d "$runtime/incomplete.XXXXXXXX")" || exit 13; fi
            /bin/mv "$runtime/$item" "$backup/"
        fi
    done
    building=1
    : > "$runtime/.preparing"
    if [[ "$action" == prepare ]]; then print -r -- dependencies >&3; fi
    prepare_step "$python312" -I -m venv "$runtime/venv"
    export PATH="$runtime/venv/bin:$PATH"
    pip_flags=()
    if [[ "$action" == prepare ]]; then
        # Earlier portable interpreters may lack machine-readable byte counters.
        if "$python" -I -m pip install --help | grep -w raw >/dev/null; then
            pip_flags=(--progress-bar raw)
        fi
    fi
    function install_components {
        local pip_install=0
        if [[ "$action" == prepare ]]; then pip_install=1; fi
        prepare_step "$python" -I -m pip --isolated --disable-pip-version-check install "${pip_flags[@]}" "$@"
    }
    function install_locked {
        local manifest="$1"
        shift
        if [[ -n "${READTEXT_WHEELS:-}" ]]; then
            set -- --no-index --find-links "$READTEXT_WHEELS" "$@"
        fi
        install_components --no-deps \
            --no-build-isolation --require-hashes -r "$resources/$manifest-requirements.txt" "$@"
    }
    prepare_error=15
    install_locked build
    if [[ "$service" == voicebox && "$action" == prepare ]]; then
        # pyopenjtalk has no upstream macOS arm64 wheel. The release packager builds it once.
        native="$resources/native"
        [[ -f "$native/SHA256SUMS" ]] || exit 14
        (cd "$native" && shasum -a 256 -c SHA256SUMS) || exit 12
        wheels=("$native"/pyopenjtalk-*-cp312-cp312-macosx_*_arm64.whl)
        [[ ${#wheels} == 1 && "$(awk '{print $2}' "$native/SHA256SUMS")" == "${wheels[1]:t}" ]] || exit 14
        install_components --no-index --no-deps "$wheels[1]"
        grep -v '^pyopenjtalk==' "$resources/voicebox-requirements.txt" > "$runtime/dependencies.txt"
        install_components --no-deps \
            --no-build-isolation --require-hashes -r "$runtime/dependencies.txt"
    else
        if [[ "$service" == voicebox ]]; then install_locked voicebox-build; fi
        install_locked "$service"
    fi
    prepare_step "$python" -I "$resources/defer-imports.py" "$service"
    if [[ "$service" == voicebox ]]; then
        if [[ "$action" == prepare ]]; then print -r -- backend >&3; fi
        archive="$runtime/voicebox-0.7.2.tar.gz"
        checksum=652e04ba1c90b51fbb2e4e370936c5e4f304bdbf516f2d5506b07bd74fac60ce
        url=https://codeload.github.com/jamiepine/voicebox/tar.gz/refs/tags/v0.7.2
        if [[ ! -f "$archive" ]]; then
            prepare_error=11
            if [[ "$action" == prepare ]]; then
                fetch_archive backend "$url" "$archive.part" "$checksum"
                print -r -- backend >&3
            else
                check_install_file "$archive.part"
                prepare_step /usr/bin/curl -q --proto '=https' --proto-redir '=https' --max-time 900 --fail --show-error --silent --location --retry 2 "$url" -o "$archive.part"
            fi
            /bin/mv "$archive.part" "$archive"
        fi
        if [[ "$(/usr/bin/shasum -a 256 < "$archive")" != "$checksum  -" ]]; then
            print -u2 'The Voicebox source archive failed verification.'
            rm -f -- "$archive"
            exit 12
        fi
        if [[ "$(/usr/bin/shasum -a 256 < "$resources/voicebox-0.7.2.patch")" != "65acdf7d4ccdd318a992bf5438301c18a7c50d8fb74cf545793b7378cdac5f37  -" ]]; then
            print -u2 'The bundled Voicebox patch failed verification.'
            exit 12
        fi
        prepare_error=15
        prepare_step /usr/bin/tar -xzf "$archive" -C "$runtime" voicebox-0.7.2/backend
        /usr/bin/patch --batch --forward -d "$runtime/voicebox-0.7.2" -p1 < "$resources/voicebox-0.7.2.patch"
    fi
    prepare_step "$python" -I -m pip --isolated --disable-pip-version-check check
    if [[ "$action" == prepare ]]; then
        print -r -- checking >&3
        prepare_error=16
        if [[ "$service" == mlx ]]; then
            # Pay the first import cost here, without loading weights or starting a server.
            export HF_HUB_OFFLINE=1 TRANSFORMERS_OFFLINE=1 HF_HUB_DISABLE_IMPLICIT_TOKEN=1 HF_HUB_DISABLE_TELEMETRY=1
            export HF_HOME="$data_root/hugging-face" HF_HUB_CACHE="$data_root/models" GRADIO_ANALYTICS_ENABLED=False
            prepare_step "$python" -I -c 'import mlx.core, mlx_audio, uvicorn; from mlx_audio.server import app; from transformers import AutoTokenizer'
        else
            prepare_step "$python" -I -c 'import mlx.core, mlx_audio, uvicorn'
        fi
    fi
    if [[ "$action" == prepare ]]; then
        prepare_step "$python" -I -B "$resources/runtime-check.py" "$service" --managed
    else
        prepare_step "$python" -I -B "$resources/runtime-check.py" "$service"
    fi
    if (( updating )); then
        # Health-check a new process before giving up the working backup.
        # Port zero binds a temporary loopback listener with an empty cache and identity.
        mkdir -p "$work/home" "$work/models"
        prepare_step /usr/bin/env HOME="$work/home" HF_HOME="$work/home/hf" HF_HUB_CACHE="$work/models" \
            HF_HUB_OFFLINE=1 TRANSFORMERS_OFFLINE=1 HF_HUB_DISABLE_IMPLICIT_TOKEN=1 HF_HUB_DISABLE_TELEMETRY=1 \
            GRADIO_ANALYTICS_ENABLED=False "$python" -I -B "$resources/managed.py" "$service" 0
    fi
    if [[ "$action" == prepare ]]; then export PATH="$system_path"; fi
    if (( repair )); then
        # Installation can take minutes. Recheck before retiring the old copy.
        check_backup
        check_exports "$previous"
    fi
    # Once validation passes, publish the receipt and retire the backup as one commit.
    if [[ "$action" == prepare ]]; then trap '' TERM INT; fi
    # Never open or clean up a pre-existing staging name in the service directory.
    new_stamp="$(/usr/bin/mktemp "${work:-$runtime}/.provisioned.XXXXXXXX")"
    print -r -- "$version" > "$new_stamp"
    mv "$new_stamp" "$stamp"
    rm -f "$runtime/.preparing"
    if (( repair )); then
        retired="$(mktemp -d "$runtime/.retired.XXXXXXXX")"
        mv "$previous" "$retired/"
        rm -rfx -- "$retired"
    fi
fi

if [[ ! -x "$python" || ! -f "$stamp" || "$(<"$stamp")" != "$version" ]]; then
    print -u2 'Run the setup command for this Read Text local service first.'
    exit 1
fi

if [[ "$action" == prepare ]]; then exit 0; fi

mkdir -p "$data_root/models" "$data_root/hugging-face"
export HF_HOME="$data_root/hugging-face" HF_HUB_CACHE="$data_root/models"
export HF_HUB_DISABLE_IMPLICIT_TOKEN=1 HF_HUB_DISABLE_TELEMETRY=1 HF_HUB_DISABLE_XET=1
export GRADIO_ANALYTICS_ENABLED=False
if [[ "$service" == mlx ]]; then
    export HF_HUB_OFFLINE=1
    if espeak_path=$("$python" -I -c 'import espeakng_loader; print(espeakng_loader.get_library_path())' 2>/dev/null); then
        export PHONEMIZER_ESPEAK_LIBRARY="$espeak_path"
        export PHONEMIZER_ESPEAK_DATA_PATH="$("$python" -I -c 'import espeakng_loader; print(espeakng_loader.get_data_path())')"
    fi
else
    export HF_HUB_OFFLINE="${HF_HUB_OFFLINE:-0}" READTEXT_VOICEBOX_CANCELLABLE_DOWNLOADS=1
fi
exec "$python" -I "$resources/managed.py" "$service" "$port"
