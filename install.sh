#!/bin/bash
# Scripts/package.sh pins this template. Parse the whole function before a pipe can run it.
install_read_text() {
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077
version=''
build=''
digest=''
bundle_id='local.readtext.mac'
fail() { printf 'Read Text: %s\n' "$*" >&2; exit 1; }
[[ "$(uname -s)" == Darwin && "$(uname -m)" == arm64 ]] || fail 'Requires an Apple silicon Mac.'
[[ "$(sw_vers -productVersion | cut -d. -f1)" -ge 27 ]] || fail 'Requires macOS 27 or newer.'
[[ "$EUID" -ne 0 && "$HOME" == /* && "$HOME" != / ]] || fail 'Run as your regular Mac user, without sudo.'
[[ "$digest" =~ ^[0-9a-f]{64}$ && "$build" =~ ^[1-9][0-9]{0,8}$ ]] || fail 'This installer is not pinned to a release.'
action=install
image=''
case "$#" in
    0) ;;
    1) case "$1" in
        install|uninstall|purge) action="$1" ;;
        *) fail 'Use install, uninstall, purge or --dmg FILE.' ;;
       esac ;;
    2) [[ "$1" == --dmg && -f "$2" ]] || fail 'Use --dmg FILE.'; image="$2" ;;
    *) fail 'Unexpected arguments.' ;;
esac
[[ "$bundle_id" == local.readtext.mac || -n "$image" ]] || fail 'Use the candidate DMG with --dmg.'
name='Read Text.app'
parent=/Applications
personal="$HOME/Applications"
target="$parent/$name"
legacy="$personal/$name"
[[ -d "$parent" && ! -L "$parent" && ! -L "$personal" ]] || fail 'Applications must be a real folder.'
use_finder=0
if [[ ! -w "$parent" ]]; then use_finder=1; fi
check_bundle() {
    local app="$1" info="$1/Contents/Info.plist"
    [[ -d "$app" && ! -L "$app" && -f "$info" && ! -L "$info" ]] || return 1
    [[ "$(plutil -extract CFBundleIdentifier raw "$info")" == "$bundle_id" ]] || return 1
    [[ "$(plutil -extract CFBundleExecutable raw "$info")" == 'Read Text' ]] || return 1
    codesign --verify --deep --strict "$app" || return 1
}
check_locations() {
    local path
    installed=''
    current=''
    for path in "$target" "$legacy"; do
        [[ ! -L "$path" ]] || fail 'Refusing a linked application.'
        [[ -e "$path" ]] || continue
        [[ -z "$installed" ]] || fail 'Resolve duplicate installations before continuing.'
        check_bundle "$path" || fail 'The destination is not a verified Read Text application.'
        current="$(plutil -extract CFBundleVersion raw "$path/Contents/Info.plist")"
        [[ "$current" =~ ^[1-9][0-9]{0,8}$ && "$current" -le "$build" ]] || fail 'Refusing a downgrade or unknown version.'
        installed="$path"
    done
}

# Match the running bundle by path. Never quit a development copy or another user's app.
app_state() {
    /usr/bin/osascript -l JavaScript - "$bundle_id" "$installed" "$1" <<'JS'
ObjC.import('AppKit')
function run(args) {
    const apps = $.NSRunningApplication.runningApplicationsWithBundleIdentifier(args[0])
    const count = Number(apps.count)
    if (count === 0) return 'stopped'
    const app = apps.objectAtIndex(0)
    if (count !== 1 || ObjC.unwrap(app.bundleURL.path) !== args[1]) return 'other'
    if (args[2] === 'quit' && !app.terminate) throw Error('Quit Read Text manually.')
    return 'running'
}
JS
}
was_running=0
stop_installed() {
    local state i
    if [[ -n "$installed" ]]; then
        [[ -w "$installed" && -w "$(dirname "$installed")" ]] || fail 'Use Finder to manage this protected installation.'
        protect_exports "$installed"
    fi
    state="$(app_state quit)"
    [[ "$state" == stopped || "$state" == running ]] || fail 'Quit the other copy of Read Text first. No other copy will be removed.'
    if [[ "$state" == running ]]; then
        for ((i=0; i<40; i++)); do
            sleep 0.2
            state="$(app_state check)"
            [[ "$state" == stopped ]] && break
        done
        [[ "$state" == stopped ]] || fail 'Quit Read Text and retry.'
        was_running=1
    fi
    if [[ -n "$installed" ]] && /usr/sbin/lsof -t "$installed/Contents/MacOS/Read Text" >/dev/null; then
        fail 'The installed app is still in use.'
    fi
}
protect_exports() {
    # Voicebox ships MP3 samples. Only exempt unmodified package files in its inventory.
    local file site relative hash
    site="$data/voicebox/v2/venv/lib/python3.12/site-packages"
    find -x "$1" -type f -iname '*.mp3' -print0 | while IFS= read -r -d '' file; do
        if [[ "$file" == "$site/gradio/"* ]]; then
            relative="${file#"$site/"}"
            hash="$(openssl dgst -sha256 -binary < "$file" | openssl base64 -A | tr '+/' '-_' | tr -d '=')"
            if grep -Fq "$relative,sha256=$hash," "$site"/gradio-*.dist-info/RECORD; then
                continue
            fi
        fi
        fail "Move the exported MP3 out of this folder first: $file"
    done
}
data="$HOME/Library/Application Support/Read Text/Local Speech"
prefs="$HOME/Library/Preferences/$bundle_id.plist"
cache="$HOME/Library/Caches/$bundle_id"
# Enumerate only known roots. Never follow model links into a shared external cache.
inspect_data() {
    local dir size total=0
    for dir in "$HOME" "$HOME/Library" "$HOME/Library/Application Support" \
        "$HOME/Library/Application Support/Read Text" "$data" "$HOME/Library/Preferences" "$HOME/Library/Caches" \
        "$prefs" "$data"/{mlx,voicebox,models,hugging-face} "$cache"; do
        [[ ! -L "$dir" ]] || fail "Refusing a linked path: $dir"
        [[ -e "$dir" ]] || continue
        [[ -O "$dir" && ( ( "$dir" != "$prefs" && -d "$dir" ) || ( "$dir" == "$prefs" && -f "$dir" ) ) ]] || fail "Unexpected owner or type: $dir"
    done
    for dir in "$data"/{mlx,voicebox,models,hugging-face} "$cache" "$prefs" "$installed"; do
        [[ -e "$dir" ]] || continue
        protect_exports "$dir" || fail "Cannot safely remove $dir."
        size="$(du -skx "$dir" | awk '{print $1}')" || fail "Cannot measure $dir."
        printf '%10s KiB  %s\n' "$size" "$dir"
        total=$((total + size))
    done
    printf 'Estimated total: %s KiB\n' "$total"
}
confirm_purge() {
    printf 'Permanently delete the listed items, your Read Text preferences and the OpenAI key stored by Read Text.\n'
    printf 'This includes local voices and models shared by MLX Audio and Voicebox in this account. Cancel if another copy needs them.\n'
    preview="$(inspect_data)"
    printf '%s\n' "$preview"
    printf 'Type PURGE to continue: ' >&2
    local answer
    IFS= read -r answer </dev/tty && [[ "$answer" == PURGE ]] || fail 'Purge cancelled. Nothing was removed.'
}
check_idle() {
    local dir result status
    for dir in "$data" "$cache"; do
        [[ -d "$dir" ]] || continue
        if result="$(/usr/sbin/lsof -nP -t +D "$dir" 2>&1)"; then
            fail "Files are busy. Stop local services using $dir first."
        else
            status=$?
            [[ -z "$result" ]] || fail "Check for open files or services using $dir."
            [[ "$status" == 1 ]] || fail "Cannot check for open files in $dir."
        fi
    done
}
purge_data() {
    local dir
    /usr/bin/security delete-generic-password -s "$bundle_id" -a openai-project-key >/dev/null 2>&1 || \
        [[ $? == 44 ]] || fail 'Could not remove the Read Text key. Check Keychain access and retry.'
    if /usr/bin/defaults read "$bundle_id" >/dev/null 2>&1 || [[ -e "$prefs" ]]; then
        /usr/bin/defaults delete "$bundle_id" || fail 'Could not remove Read Text preferences.'
    fi
    for dir in "$data"/{mlx,voicebox,models,hugging-face} "$cache"; do
        [[ -d "$dir" ]] || continue
        find -x "$dir" -depth -delete || fail "Data removal incomplete. Check $dir and retry."
    done
    rmdir "$data" "$HOME/Library/Application Support/Read Text" 2>/dev/null || true
    printf 'Removed managed data for this account. Exported MP3s and external model folders are untouched.\n'
}

check_locations
if [[ "$action" != install ]]; then
    if [[ "$action" == purge ]]; then
        confirm_purge
        check_locations
        reviewed="$(inspect_data)"
        [[ "$reviewed" == "$preview" ]] || fail 'Removal list changed. Review it again.'
        stop_installed
        inspect_data >/dev/null
        check_idle
        purge_data
    elif [[ -n "$installed" ]]; then
        stop_installed
    fi
    if [[ -n "$installed" ]]; then
        check_bundle "$installed" || fail 'Application changed. Stopping.'
        rm -rf -- "$installed"
        printf 'Removed %s\n' "$installed"
    else
        printf 'No installed app found in the Applications folders.\n'
    fi
    if [[ "$action" == uninstall ]]; then printf 'Kept settings, key, runtimes, models and voices.\n'; fi
    return 0
fi
if [[ -z "$image" && "$installed" == "$target" && "$current" == "$build" ]]; then
    printf 'Read Text %s (build %s) is up to date.\n' "$version" "$build"
    return 0
fi
stage="$parent"
if [[ "$use_finder" == 1 ]]; then stage=/private/tmp; fi
tmp="$(mktemp -d "$stage/.read-text-install.XXXXXXXX")"
mount="$tmp/image"
mounted=0
completed=0
placed=0
cleanup() {
    if [[ "$mounted" == 1 ]]; then
        hdiutil detach "$mount" -quiet || { printf 'Eject %s manually.\n' "$mount" >&2; return; }
    fi
    if [[ "$completed" == 0 ]]; then
        if [[ "$placed" == 1 && "$use_finder" == 0 ]]; then
            mv "$target" "$tmp/invalid.app" || { printf 'Check %s for recovery.\n' "$tmp" >&2; return; }
        fi
        if [[ -d "$tmp/previous" ]]; then
            if [[ ! -e "$installed" && ! -L "$installed" ]]; then mv "$tmp/previous" "$installed"; fi
            if [[ -d "$tmp/previous" ]]; then printf 'Previous copy retained at %s\n' "$tmp/previous" >&2; return; fi
        fi
        if [[ "$was_running" == 1 && -d "$installed" ]]; then /usr/bin/open "$installed" || true; fi
    fi
    rm -rf -- "$tmp"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP
if [[ -n "$image" ]]; then
    cp -- "$image" "$tmp/read.dmg"
else
    printf 'Downloading Read Text %s for Apple silicon...\n' "$version"
    /usr/bin/curl -q --fail --location --show-error --progress-bar \
        --proto '=https' --proto-redir '=https' --max-redirs 6 \
        --retry 2 --connect-timeout 15 --max-time 300 --max-filesize 134217728 \
        --output "$tmp/read.dmg" \
        "https://github.com/jiediking/ReadText/releases/download/v$version/Read-Text-$version-macOS-arm64.dmg" \
        || fail 'Download failed. Nothing was installed.'
fi
[[ "$(shasum -a 256 < "$tmp/read.dmg" | awk '{print $1}')" == "$digest" ]] || fail 'Checksum mismatch. Nothing was installed.'
mkdir "$mount"
hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$mount" "$tmp/read.dmg" -quiet
mounted=1
check_bundle "$mount/$name" || fail 'The disk image did not contain a valid app.'
ditto "$mount/$name" "$tmp/$name"
hdiutil detach "$mount" -quiet
mounted=0
check_bundle "$tmp/$name" || fail 'Copy failed verification.'
info="$tmp/$name/Contents/Info.plist"
[[ "$(plutil -extract CFBundleVersion raw "$info")" == "$build" && "$(plutil -extract CFBundleShortVersionString raw "$info")" == "$version" ]] || fail 'Wrong version.'
check_locations
stop_installed
if [[ "$use_finder" == 1 ]]; then
    [[ ! -e "$target" ]] || fail 'Update this installation in Finder.'
    /usr/bin/osascript - "$tmp/$name" "$parent" <<'APPLESCRIPT' || fail 'Finder did not install the app. The previous copy is unchanged.'
on run args
    set sourceApp to POSIX file (item 1 of args) as alias
    set destinationFolder to POSIX file (item 2 of args) as alias
    tell application "Finder" to duplicate sourceApp to destinationFolder without replacing
end run
APPLESCRIPT
else
    if [[ -d "$target" ]]; then mv "$target" "$tmp/previous"; fi
    [[ ! -e "$target" && ! -L "$target" ]] || fail 'Destination changed during installation.'
    mv "$tmp/$name" "$target"
fi
placed=1
if ! check_bundle "$target" || [[ "$(plutil -extract CFBundleVersion raw "$target/Contents/Info.plist")" != "$build" ]]; then
    fail 'Final validation failed. Do not open the new copy.'
fi
if [[ "$installed" == "$legacy" ]]; then
    mv "$legacy" "$tmp/previous"
    printf 'Migrated the personal application. Settings and models remain in your account.\n'
fi
if [[ "$was_running" == 1 ]]; then /usr/bin/open "$target" || fail 'Could not reopen Read Text.'; fi
completed=1
printf 'Installed Read Text %s at %s\nThis build is not notarized by Apple. Review macOS prompts.\n' "$version" "$target"
}
install_read_text "$@" </dev/null
