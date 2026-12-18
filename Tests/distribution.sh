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
# Never use the desktop, system preferences or Keychain in lifecycle tests.
sed -e 's|^parent=/Applications$|parent="$HOME/System Applications"|' \
    -e '/^app_state() {$/,/^JS$/c\
app_state() { echo stopped;
' -e 's|/usr/bin/security |"$HOME/security" |g' \
    -e 's|/usr/bin/defaults |"$HOME/defaults" |g' \
    -e 's|/usr/bin/open |/bin/false |g' \
    -e 's|/dev/tty|"$HOME/answer"|g' "$source" > "$script"
if grep -E '/usr/bin/(security|defaults|open)|/dev/tty|NSRunningApplication' "$script"; then exit 1; fi
grep -q '^parent="[$]HOME/System Applications"$' "$script" || exit 1
if grep -F '/Applications' "$script" | grep -vF '$HOME/Applications'; then exit 1; fi
/bin/bash -n "$script"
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
if [[ "$out" != */private-candidate ]]; then
    before=$(stat -f '%i' "$target")
    /bin/bash "$script" | grep 'up to date'
    [[ "$(stat -f '%i' "$target")" == "$before" ]]
    echo 'PASS current build skipped'
fi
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
# Simulate failure after the replacement was moved into position.
sed 's/^if ! check_bundle "$target" ||/if true ||/' "$script" > "$stage/failed-check"
if /bin/bash "$stage/failed-check" --dmg "$dmg" >"$stage/test.log" 2>&1; then exit 1; fi
grep -q 'Final validation failed' "$stage/test.log"
[[ "$(stat -f '%i' "$target")" == "$before" ]]
echo 'PASS rollback after failed final verification'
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

if [[ "$out" == */private-candidate ]]; then
    if /bin/bash "$script" purge; then exit 1; fi
    exit 0
fi
rm "$target"
mv "$stage/installed.app" "$target"
data="$HOME/Library/Application Support/Read Text/Local Speech"
mkdir -p "$data"/{mlx,voicebox,models,hugging-face} "$HOME/External"
touch "$HOME/External/shared" "$HOME/keep.mp3" "$data/models/weight" "$HOME/prefs" "$HOME/key"
ln -s "$HOME/External/shared" "$data/models/link"
cat > "$HOME/security" <<'SH'
#!/bin/bash
[[ "$*" == 'delete-generic-password -s local.readtext.mac -a openai-project-key' ]] || exit 1
[[ ! -f "$HOME/deny" ]] || exit 1
[[ -e "$HOME/key" ]] || exit 44
rm "$HOME/key"
SH
cat > "$HOME/defaults" <<'SH'
#!/bin/bash
[[ "$2" == local.readtext.mac ]] || exit 1
case "$1" in
    read) test -f "$HOME/prefs" ;;
    delete) rm "$HOME/prefs" ;;
    *) exit 1 ;;
esac
SH
chmod 700 "$HOME/security" "$HOME/defaults"
rejected() {
    if /bin/bash "$script" "$@" >"$stage/test.log" 2>&1; then exit 1; fi
    [[ -f "$data/models/weight" && -f "$HOME/key" && -f "$HOME/prefs" ]]
}
rejected uninstall --force
echo no > "$HOME/answer"
rejected purge
grep -Fq "$data/models" "$stage/test.log"
echo PURGE > "$HOME/answer"
touch "$data/voicebox/export.mp3"
rejected purge
[[ -e "$data/voicebox/export.mp3" ]]
rm "$data/voicebox/export.mp3"
rmdir "$data/mlx"
ln -s "$HOME/External" "$data/mlx"
rejected purge
[[ -d "$target" ]]
rm "$data/mlx"
site="$data/voicebox/v2/venv/lib/python3.12/site-packages"
mkdir -p "$site/gradio" "$site/gradio-test.dist-info"
printf abc > "$site/gradio/sample.mp3"
rejected purge
printf 'gradio/sample.mp3,sha256=ungWv48Bz-pBQUDeXa4iI7ADYaOWF3qctBD_YfIAFa0,3\r\n' > "$site/gradio-test.dist-info/RECORD"
exec 9< "$data/models/weight"
rejected purge
grep -Eq 'busy|open files' "$stage/test.log"
exec 9<&-
touch "$HOME/deny"
rejected purge
grep -q 'Keychain access' "$stage/test.log"
rm "$HOME/deny"
[[ -d "$target" ]]
echo 'PASS busy models and denied Keychain access prevent purge'
echo 'PASS declined purge, protected MP3, linked data and unexpected arguments'
/bin/bash "$script" uninstall
[[ ! -e "$target" && -f "$data/models/weight" && -f "$HOME/key" && -f "$HOME/prefs" ]]
/bin/bash "$script" uninstall
echo 'PASS app-only removal retains models, settings and credentials'
/bin/bash "$script" purge
[[ ! -e "$data/models" && ! -e "$data/voicebox" && ! -e "$data/hugging-face" ]]
[[ ! -e "$HOME/key" && ! -e "$HOME/prefs" && -e "$HOME/External/shared" && -e "$HOME/keep.mp3" ]]
[[ -e "$HOME/Library/Application Support/Read Text/preserve" ]]
/bin/bash "$script" purge
echo 'PASS confirmed purge after uninstall, external files retained, repeat safe'
