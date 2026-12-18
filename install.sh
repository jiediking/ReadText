#!/bin/bash
# An optional installer for the exact image pinned by the maintainer.
# Running a local copy with --dmg is supported before the release is public.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077
version=''
build=''
digest=''
fail() { printf 'Read Text: %s\n' "$*" >&2; exit 1; }
[[ "$(uname -s)" == Darwin && "$(uname -m)" == arm64 ]] || fail 'Requires an Apple silicon Mac.'
[[ "$(sw_vers -productVersion | cut -d. -f1)" -ge 27 ]] || fail 'Requires macOS 27 or newer.'
[[ "$EUID" -ne 0 && "$HOME" == /* ]] || fail 'Run as your regular Mac user, without sudo.'
[[ "$digest" =~ ^[0-9a-f]{64}$ ]] || fail 'This installer is not pinned to a release.'
[[ "$#" == 2 && "$1" == --dmg && -f "$2" ]] || fail 'Use --dmg FILE.'
image="$2"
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
    [[ "$(plutil -extract CFBundleIdentifier raw "$info")" == local.readtext.mac ]] || return 1
    [[ "$(plutil -extract CFBundleExecutable raw "$info")" == 'Read Text' ]] || return 1
    codesign --verify --deep --strict "$app" || return 1
}
check_current() {
    local target="$1"
    [[ ! -L "$target" ]] || fail 'Refusing a linked application.'
    if [[ -e "$target" ]]; then
        check_bundle "$target" || fail 'The destination is not a verified Read Text application.'
        local current
        current="$(plutil -extract CFBundleVersion raw "$target/Contents/Info.plist")"
        [[ "$current" =~ ^[1-9][0-9]{0,8}$ && "$current" -le "$build" ]] || fail 'Refusing a downgrade or unknown version.'
        if /usr/sbin/lsof -t "$target/Contents/MacOS/Read Text" >/dev/null; then fail 'Quit Read Text before updating.'; fi
        [[ -w "$target" && -w "$(dirname "$target")" ]] || fail 'Update this installation in Finder.'
    fi
}
check_locations() {
    check_current "$target"
    check_current "$legacy"
    [[ ! -e "$target" || ! -e "$legacy" ]] || fail 'Resolve duplicate installations before updating.'
}
check_locations
stage="$parent"
if [[ "$use_finder" == 1 ]]; then stage=/private/tmp; fi
tmp="$(mktemp -d "$stage/.read-text-install.XXXXXXXX")"
mount="$tmp/image"
mounted=0
completed=0
cleanup() {
    if [[ "$mounted" == 1 ]]; then
        hdiutil detach "$mount" -quiet || { printf 'Eject %s manually.\n' "$mount" >&2; return; }
    fi
    if [[ "$completed" == 0 && -d "$tmp/previous" ]]; then
        if [[ ! -e "$target" && ! -L "$target" ]]; then mv "$tmp/previous" "$target"; fi
        if [[ -d "$tmp/previous" ]]; then printf 'Previous copy retained at %s\n' "$tmp/previous" >&2; return; fi
    fi
    rm -rf -- "$tmp"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP
cp -- "$image" "$tmp/read.dmg"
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
if [[ "$use_finder" == 1 ]]; then
    # Let Finder handle the copy and any macOS permission prompt. Never elevate this script.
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
    mv "$tmp/$name" "$target"
fi
if ! check_bundle "$target" || [[ "$(plutil -extract CFBundleVersion raw "$target/Contents/Info.plist")" != "$build" ]]; then
    if [[ "$use_finder" == 0 ]]; then mv "$target" "$tmp/invalid.app"; fi
    fail 'Final validation failed. Do not open the new copy.'
fi
completed=1
if [[ -d "$legacy" ]]; then
    check_current "$legacy"
    mv "$legacy" "$tmp/previous"
    printf 'Migrated the personal application. Settings and models remain in your account.\n'
fi
printf 'Installed Read Text %s at %s\nThis local build is not Apple-notarized. Open it in Finder and review macOS prompts.\n' "$version" "$target"
