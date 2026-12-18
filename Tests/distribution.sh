#!/bin/bash
# Exercise the packaged installer in an isolated home. Never update an existing system install.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ -e '/Applications/Read Text.app' || -L '/Applications/Read Text.app' ]]; then
    echo 'Use a test Mac without a system-wide Read Text install.' >&2
    exit 1
fi
out="$PWD/.build/distribution"
if [[ "${1:-}" == --candidate ]]; then out="$PWD/.build/private-candidate"; shift; fi
(cd "$out" && shasum -a 256 -c SHA256SUMS.txt)
stage="$(mktemp -d "$PWD/.build/installer.XXXXXXXX")"
trap 'rm -rf -- "$stage"' EXIT
export HOME="$stage/Fresh Account"
mkdir -p "$HOME/System Applications" "$HOME/Applications"
target="$HOME/System Applications/Read Text.app"
legacy="$HOME/Applications/Read Text.app"
script="$stage/install.sh"
source="$out/install.sh"
if [[ "${1:-}" == --source ]]; then source=install.sh; shift; fi
# The shipped installer must have no environment override for /Applications.
grep -qx 'parent=/Applications' "$source" || exit 1
sed 's|^parent=/Applications$|parent="$HOME/System Applications"|' "$source" > "$script"
grep -q '^parent="[$]HOME/System Applications"$' "$script" || exit 1
if grep -F '/Applications' "$script" | grep -vF '$HOME/Applications'; then exit 1; fi
version=$(plutil -extract CFBundleShortVersionString raw Info.plist)
build=$(plutil -extract CFBundleVersion raw Info.plist)
dmg="$out/Read-Text-$version-macOS-arm64.dmg"
run() {
    [[ ! -e '/Applications/Read Text.app' && ! -L '/Applications/Read Text.app' ]] || exit 1
    /bin/bash "$script" --dmg "$1"
}
run "$dmg"
[[ "$(plutil -extract CFBundleVersion raw "$target/Contents/Info.plist")" == "$build" ]]
/bin/zsh -f Scripts/verify-release.sh "$target"
python3.12 -B Tests/distribution_notices.py "$target/Contents/Resources/LocalSpeech"
[[ ! -e "$legacy" ]] || exit 1
echo 'PASS clean system install'
if [[ $# -gt 0 ]]; then
    mv "$target" "$stage/new.app"
    ditto "$1" "$legacy"
else
    mv "$target" "$legacy"
fi
old_build=$(plutil -extract CFBundleVersion raw "$legacy/Contents/Info.plist")
mkdir -p "$HOME/Library/Application Support/Read Text"
touch "$HOME/Library/Application Support/Read Text/preserve"
# Simulate the protected destination. Never invoke Finder or prompt during tests.
sed -e 's/^use_finder=0$/use_finder=1/' -e 's|/usr/bin/osascript - |/bin/false |' "$script" > "$stage/cancel"
grep -q '^use_finder=1$' "$stage/cancel" || exit 1
if grep -q osascript "$stage/cancel"; then exit 1; fi
if /bin/bash "$stage/cancel" --dmg "$dmg" >"$stage/test.log" 2>&1; then exit 1; fi
grep -q 'Finder did not install' "$stage/test.log"
[[ -d "$legacy" && ! -e "$target" ]] || exit 1
echo 'PASS declined system installation preserves personal copy'
run "$dmg"
[[ -d "$target" && ! -e "$legacy" && -f "$HOME/Library/Application Support/Read Text/preserve" ]] || exit 1
[[ "$(plutil -extract CFBundleVersion raw "$target/Contents/Info.plist")" == "$build" ]] || exit 1
echo "PASS migrated personal build $old_build to system build $build without moving data"
ditto "$target" "$legacy"
if run "$dmg" >"$stage/test.log" 2>&1; then exit 1; fi
grep -q 'duplicate installations' "$stage/test.log"
mv "$legacy" "$stage/duplicate.app"
echo 'PASS refused duplicate copies'
if [[ $# -gt 0 ]]; then
    mv "$target" "$stage/fresh.app"
    ditto "$1" "$target"
fi
run "$dmg"
[[ "$(plutil -extract CFBundleVersion raw "$target/Contents/Info.plist")" == "$build" ]]
echo 'PASS update'
before=$(stat -f '%i' "$target")
cp "$dmg" "$stage/damaged.dmg"
printf X >> "$stage/damaged.dmg"
if run "$stage/damaged.dmg" >"$stage/test.log" 2>&1; then exit 1; fi
grep -q 'Checksum mismatch' "$stage/test.log"
[[ "$(stat -f '%i' "$target")" == "$before" ]]
codesign --verify --deep --strict "$target"
echo 'PASS damaged image leaves installed copy unchanged'
mv "$target" "$stage/installed.app"
ln -s "$stage/installed.app" "$target"
if run "$dmg" >"$stage/test.log" 2>&1; then exit 1; fi
grep -q 'linked application' "$stage/test.log"
echo 'PASS refused linked application'
