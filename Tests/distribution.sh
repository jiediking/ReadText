#!/bin/bash
# Exercise the packaged installer in an isolated home. Never update an existing system install.
set -euo pipefail
cd "$(dirname "$0")/.."
# Apple's Bash 3.2 does not apply errexit to a failed [[ ... ]] condition.
failed() { echo "Distribution check failed at line $1" >&2; exit 1; }
purge_only=0
if [[ $# == 1 && "$1" == --purge-only ]]; then
    # No DMG needed. Use a signed stub before testing removal without an app.
    purge_only=1
    mkdir -p .build
else
    out="$PWD/.build/distribution"
    if [[ "${1:-}" == --candidate ]]; then out="$PWD/.build/private-candidate"; shift; fi
    (cd "$out" && shasum -a 256 -c SHA256SUMS.txt)
fi
stage="$(mktemp -d "$PWD/.build/installer.XXXXXXXX")"
trap 'rm -rfx -- "$stage"' EXIT
export HOME="$stage/Fresh Account"
mkdir -p "$HOME/System Applications" "$HOME/Applications"
data="$HOME/Library/Application Support/Read Text/Local Speech"
repo="$data/models/models--example--test"
target="$HOME/System Applications/Read Text.app"
legacy="$HOME/Applications/Read Text.app"
script="$stage/install.sh"
if [[ "$purge_only" == 1 ]]; then
    source="$stage/template.sh"
    sed -e "s/^build=''/build='1'/" -e "s/^digest=''/digest='$(printf '%064d' 0)'/" install.sh > "$source"
else
    source="$out/install.sh"
    if [[ "${1:-}" == --source ]]; then source=install.sh; shift; fi
fi
# The shipped installer must have no environment override for /Applications.
grep -qx 'parent=/Applications' "$source" || exit 1
# macOS Bash stages here-documents in /private/tmp even with TMPDIR set.
# Feed the same inventory program from the test directory instead.
sed -n "/<<'PERL'$/,/^PERL$/p" "$source" | sed '1d;$d' > "$HOME/inventory.pl"
[[ -s "$HOME/inventory.pl" ]] || exit 1
# Never use the desktop, system preferences or Keychain in lifecycle tests.
sed -e 's|^parent=/Applications$|parent="$HOME/System Applications"|' \
    -e 's|stage=/private/tmp|stage="$HOME"|' \
    -e '/<<.PERL.$/,/^PERL$/ {
        /<<.PERL.$/!d
        s|<<.PERL.$|< "$HOME/inventory.pl"|
    }' \
    -e '/^app_state() {$/,/^JS$/c\
app_state() { "$HOME/app-state";
' -e 's|/usr/bin/security |"$HOME/security" |g' \
    -e 's|/usr/bin/defaults |"$HOME/defaults" |g' \
    -e 's|/usr/bin/open |/bin/false |g' \
    -e '/<<.APPLESCRIPT./,/^APPLESCRIPT$/ {
        /<<.APPLESCRIPT./!d
        s|/usr/bin/osascript .*<<.APPLESCRIPT.|/bin/false|
    }' \
    -e 's|/usr/bin/curl |/bin/false |g' \
    -e 's|/dev/tty|"$HOME/answer"|g' \
    -e 's/^python_layout=.*/python_layout=784a999fcdc2887a974692cd1c90da2a6f04470be67e34abd1e51c72398f20e9/' \
    -e 's/^python_binary=.*/python_binary=27ecf4a6835cb2fdf5207078d77fbe88e63c2e81c12a24c77b26c75f769ba242/' \
    "$source" > "$script"
if grep -E '/usr/bin/(security|defaults|open|osascript|curl)|/dev/tty|NSRunningApplication' "$script"; then exit 1; fi
grep -q '^parent="[$]HOME/System Applications"$' "$script" || exit 1
grep -q '^personal="[$]HOME/Applications"$' "$script" || exit 1
if grep -F '/Applications' "$script" | grep -vF '$HOME/Applications'; then exit 1; fi
/bin/bash -n "$script"
# Constrain every installer variant, including rollback and removal, to the
# fresh test directory even if a future installer misses a substitution above.
run_installer() {
    /usr/bin/env -i HOME="$HOME" TMPDIR="$stage" PATH=/usr/bin:/bin:/usr/sbin:/sbin \
        /usr/bin/sandbox-exec -D STAGE="$stage" -p '
        (version 1)
        (allow default)
        (deny file-write*)
        (deny network-outbound (remote ip))
        (allow file-write* (subpath (param "STAGE")) (literal "/dev/null") (subpath "/dev/fd"))
        (deny process-exec (literal "/usr/bin/security" "/usr/bin/defaults" "/usr/bin/osascript" "/usr/bin/open" "/usr/bin/curl"))
        ' /bin/bash "$@"
}
cat > "$HOME/app-state" <<'SH'
#!/bin/bash
set -eu
app="$HOME/System Applications/Read Text.app"
if [[ -f "$HOME/swap-contents" ]]; then
    mv "$app/Contents" "$HOME/old-contents"
    mv "$HOME/replacement.app/Contents" "$app/Contents"
fi
if [[ -f "$HOME/swap" ]]; then
    mv "$app" "$HOME/original.app"
    mv "$HOME/replacement.app" "$app"
fi
if [[ -f "$HOME/change" ]]; then
    models="$HOME/Library/Application Support/Read Text/Local Speech/models"
    mv "$models" "$HOME/old"
    ditto "$HOME/old" "$models"
fi
if [[ -f "$HOME/reopened" ]]; then echo other; else echo stopped; fi
SH
chmod 700 "$HOME/app-state"

if [[ "$purge_only" == 0 ]]; then
version=$(plutil -extract CFBundleShortVersionString raw Info.plist)
build=$(plutil -extract CFBundleVersion raw Info.plist)
dmg="$out/Read-Text-$version-macOS-arm64.dmg"
run() {
    run_installer "$script" --dmg "$1"
}
run "$dmg"
[[ "$(plutil -extract CFBundleVersion raw "$target/Contents/Info.plist")" == "$build" ]] || failed "$LINENO"
/bin/zsh -f Scripts/verify-release.sh "$target"
python3.12 -B Tests/distribution_notices.py "$target/Contents/Resources/LocalSpeech"
[[ ! -e "$legacy" ]] || exit 1
echo 'PASS clean system install'
if [[ "$out" != */private-candidate ]]; then
    before=$(stat -f '%i' "$target")
    run_installer "$script" | grep 'up to date'
    [[ "$(stat -f '%i' "$target")" == "$before" ]] || failed "$LINENO"
    echo 'PASS current build skipped'
fi
if [[ $# -gt 0 ]]; then
    mv "$target" "$stage/new.app"
    ditto "$1" "$legacy"
else
    mv "$target" "$legacy"
fi
old_build=$(plutil -extract CFBundleVersion raw "$legacy/Contents/Info.plist")
mkdir -p "$repo/blobs"
preserved=("$repo/blobs/weight" "$data/models/personal.pdf" "$HOME/keep.mp3" "$HOME/key" "$HOME/prefs")
for file in "${preserved[@]}"; do printf 'test %s\n' "${file##*/}" > "$file"; done
shasum -a 256 "${preserved[@]}" > "$stage/preserved.sha256"
check_preserved() {
    shasum -a 256 -c "$stage/preserved.sha256" >/dev/null
}
# Simulate the protected destination. Never invoke Finder or prompt during tests.
sed 's/^use_finder=0$/use_finder=1/' "$script" > "$stage/cancel"
grep -q '^use_finder=1$' "$stage/cancel" || exit 1
if run_installer "$stage/cancel" --dmg "$dmg" >"$stage/test.log" 2>&1; then exit 1; fi
grep -q 'Finder did not install' "$stage/test.log"
[[ -d "$legacy" && ! -e "$target" ]] || exit 1
echo 'PASS declined system installation preserves personal copy'
run "$dmg"
[[ -d "$target" && ! -e "$legacy" ]] || exit 1
check_preserved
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
before=$(stat -f '%i' "$target")
# Fail the first upgrade after replacement, while the backup is still the old build.
sed 's/^if ! same_app "$target" "$new_id" ||/if true ||/' "$script" > "$stage/failed-check"
if run_installer "$stage/failed-check" --dmg "$dmg" >"$stage/test.log" 2>&1; then exit 1; fi
grep -q 'Final validation failed' "$stage/test.log"
[[ "$(stat -f '%i' "$target")" == "$before" ]] || failed "$LINENO"
[[ "$(plutil -extract CFBundleVersion raw "$target/Contents/Info.plist")" == "$old_build" ]] || failed "$LINENO"
check_preserved
echo "PASS rollback to build $old_build after failed final verification"
run "$dmg"
[[ "$(plutil -extract CFBundleVersion raw "$target/Contents/Info.plist")" == "$build" ]] || failed "$LINENO"
check_preserved
echo "PASS update from build $old_build to $build"
before=$(stat -f '%i' "$target")
cp "$dmg" "$stage/damaged.dmg"
printf X >> "$stage/damaged.dmg"
if run "$stage/damaged.dmg" >"$stage/test.log" 2>&1; then exit 1; fi
grep -q 'Checksum mismatch' "$stage/test.log"
[[ "$(stat -f '%i' "$target")" == "$before" ]] || failed "$LINENO"
codesign --verify --deep --strict "$target"
echo 'PASS damaged image leaves installed copy unchanged'
mv "$target" "$stage/installed.app"
ln -s "$stage/installed.app" "$target"
if run "$dmg" >"$stage/test.log" 2>&1; then exit 1; fi
grep -q 'linked application' "$stage/test.log"
echo 'PASS refused linked application'

if [[ "$out" == */private-candidate ]]; then
    if run_installer "$script" purge; then exit 1; fi
    exit 0
fi
rm "$target"
mv "$stage/installed.app" "$target"
fi

mkdir -p "$data"/{mlx,voicebox}/v2 "$repo/blobs" "$data/hugging-face/hub" "$HOME/External"
touch "$data"/{mlx,voicebox}/v2/install.lock "$data/hugging-face/hub/cached"
touch "$data/mlx/notes.txt" "$data/models/personal.pdf" "$data/hugging-face/token"
touch "$HOME/Library/Application Support/Read Text/preserve"
tools="$data/tools"
# Small stand-in for the pinned archive. Use the real three-file patch checksum format.
runtime="$tools/python-20261211-f2ff196b956b"
for dir in "$tools/python-20261211" "$runtime" "$runtime-mlx" "$runtime-voicebox"; do
    mkdir -p "$dir/bin" "$dir/lib/python3.12"/{http,lib-dynload}
    echo python > "$dir/bin/python3.12"
    chmod 700 "$dir/bin/python3.12"
    echo fixture > "$dir/lib/python3.12/http/client.py"
    echo fixture > "$dir/lib/python3.12/lib-dynload/_socket.cpython-312-darwin.so"
    if [[ "$dir" != "$tools/python-20261211" ]]; then
        echo fixture > "$dir/LICENSE-CPython-modules.txt"
    fi
done
touch "$tools/python.lock" "$tools/keep" "$tools/python-custom" "$tools/20250101.tar.gz.part"
printf '1f8b08000000000000ffecbd0b7854d5b538bece9c99c999c903924c32bc9309' | xxd -r -p > "$tools/20261211.tar.gz.part"
mkdir -p "$tools/python-20250101/bin" "$data/mlx/v2/venv/bin"
ln -s "$tools/python-20261211/bin/python3.12" "$data/mlx/v2/venv/bin/python"
cp "$runtime/bin/python3.12" "$tools/python-20250101/bin/python3.12"
touch "$tools/python-20250101/unrelated"
ditto "$runtime" "$tools/python-20261211-aaaaaaaaaaaa"
ditto "$runtime" "$tools/python-20261211-f2ff196b956b-mlx-backup"
touch "$HOME/External/shared" "$HOME/keep.mp3" "$repo/blobs/weight" "$HOME/prefs" "$HOME/key"
ln -s "$HOME/External/shared" "$repo/link"
cat > "$HOME/security" <<'SH'
#!/bin/bash
[[ "$*" == 'delete-generic-password -s local.readtext.mac -a openai-project-key' ]] || exit 1
[[ ! -f "$HOME/deny" ]] || exit 1
if [[ -f "$HOME/late-export" ]]; then
    touch "$HOME/Library/Application Support/Read Text/Local Speech/models/models--example--test/new.mp3"
fi
if [[ -f "$HOME/reopen" ]]; then touch "$HOME/reopened"; fi
[[ -e "$HOME/key" ]] || exit 44
rm "$HOME/key"
SH
cat > "$HOME/defaults" <<'SH'
#!/bin/bash
[[ "$2" == local.readtext.mac ]] || exit 1
case "$1" in
    read)
        if [[ "${3:-}" == audioFolder ]]; then cat "$HOME/folder"; else test -f "$HOME/prefs"; fi ;;
    delete) rm "$HOME/prefs" ;;
    *) exit 1 ;;
esac
SH
chmod 700 "$HOME/security" "$HOME/defaults"
rejected() {
    if run_installer "$script" "$@" >"$stage/test.log" 2>&1; then
        echo "Unexpected success: $*" >&2
        cat "$stage/test.log" >&2
        exit 1
    fi
    [[ -f "$repo/blobs/weight" && -f "$HOME/key" && -f "$HOME/prefs" ]] || failed "$LINENO"
    [[ -f "$runtime/bin/python3.12" && -f "$tools/python.lock" ]] || failed "$LINENO"
}
if [[ "$purge_only" == 1 ]]; then
    mkdir -p "$target/Contents/MacOS"
    printf 'int main(void) { return 0; }' | xcrun clang -x c - -o "$target/Contents/MacOS/Read Text"
    info="$target/Contents/Info.plist"
    cp Info.plist "$info"
    plutil -replace CFBundleIdentifier -string local.readtext.mac "$info"
    plutil -replace CFBundleExecutable -string 'Read Text' "$info"
    plutil -replace CFBundleShortVersionString -string 1.0.0 "$info"
    plutil -replace CFBundleVersion -string 2 "$info"
    codesign -fs - "$target"
    touch "$stage/unused.dmg"
    rejected --dmg "$stage/unused.dmg"
    grep -q 'Refusing a downgrade' "$stage/test.log"
    plutil -replace CFBundleVersion -string 1 "$info"
    codesign -fs - "$target"
    touch "$HOME/reopened"
    rejected uninstall
    grep -q 'Quit the other copy' "$stage/test.log"
    rm "$HOME/reopened"
    ditto "$target" "$HOME/replacement.app"
    # Stage the signed stub instead of mounting an image. Exercise the real exit trap.
    sed -e "s/^version=''/version='1.0.0'/" \
        -e '/^if \[\[ -n "$image" \]\]; then$/,/^mounted=0$/c\
ditto "$HOME/replacement.app" "$tmp/$name"
' "$script" > "$stage/update"
    if grep -q 'hdiutil attach' "$stage/update"; then exit 1; fi
    sed '/^placed=1$/a\
if [[ -f "$HOME/replace-final" ]]; then mv "$target" "$HOME/placed.app"; mkdir "$target"; touch "$target/personal"; fi\
fail "Simulated final failure"
' "$stage/update" > "$stage/rollback"
    before=$(stat -f '%i' "$target")
    for mode in normal changed; do
        if [[ "$mode" == changed ]]; then touch "$HOME/replace-final"; fi
        if run_installer "$stage/rollback" --dmg "$stage/unused.dmg" >"$stage/test.log" 2>&1; then exit 1; fi
        grep -q 'Simulated final failure' "$stage/test.log" || { cat "$stage/test.log"; exit 1; }
        if [[ "$mode" == changed ]]; then
            [[ -f "$target/personal" ]] || failed "$LINENO"
            mv "$target" "$HOME/kept"
            mv "$HOME/System Applications"/.read-text-install.*/previous.app "$target"
        fi
        [[ "$(stat -f '%i' "$target")" == "$before" ]] || failed "$LINENO"
    done
    echo 'PASS rollback restores the original or retains both unexpected and previous files'
    run_installer "$stage/update" --dmg "$stage/unused.dmg"
    [[ -f "$info" && "$(stat -f '%i' "$target")" != "$before" ]] || failed "$LINENO"
    mv "$target" "$legacy"
    run_installer "$stage/update" --dmg "$stage/unused.dmg"
    [[ -f "$info" && ! -e "$legacy" && -f "$HOME/kept/personal" ]] || failed "$LINENO"
    echo 'PASS isolated update and migration'
    touch "$HOME/swap-contents"
    rejected uninstall
    grep -q 'Application changed' "$stage/test.log"
    [[ -f "$info" ]] || failed "$LINENO"
    rm "$HOME/swap-contents"
    mv "$HOME/old-contents" "$HOME/replacement.app/Contents"
    touch "$HOME/swap"
    rejected uninstall
    grep -q 'Application changed' "$stage/test.log"
    [[ -d "$target" && -d "$HOME/original.app" ]] || failed "$LINENO"
    mv "$HOME/original.app" "$HOME/replacement.app"
    echo PURGE > "$HOME/answer"
    rejected purge
    grep -q 'Application changed' "$stage/test.log"
    [[ -d "$target" && -d "$HOME/original.app" ]] || failed "$LINENO"
    rm "$HOME/swap"
    run_installer "$script" uninstall
    [[ ! -e "$target" ]] || failed "$LINENO"
    echo 'PASS refused newer build, another running copy and a swapped app'
fi
rejected uninstall --force
echo no > "$HOME/answer"
rejected purge
grep -Fq "$data/models" "$stage/test.log"
for item in "$runtime" "$runtime-mlx" "$runtime-voicebox" "$tools/python-20261211" "$tools/python.lock" "$tools/20261211.tar.gz.part"; do
    size="$(du -skx "$item" | awk '{print $1}')"
    grep -Fqx "$(printf '%10s KiB  %s' "$size" "$item")" "$stage/test.log" ||
        { echo "Missing or incorrect purge estimate: $item"; exit 1; }
done
if grep -Eq '/tools/(keep|python-20250101|20250101.tar.gz.part|python-20261211-aaaaaaaaaaaa)' "$stage/test.log"; then
    echo 'Unrelated Python files included in preview' >&2
    exit 1
fi
echo PURGE > "$HOME/answer"
touch "$HOME/change"
rejected purge
grep -q 'Removal list changed' "$stage/test.log"
rm "$HOME/change"
mv "$data/models" "$HOME/replacement"
mv "$HOME/old" "$data/models"
echo 'PASS replacing a directory with the same size requires another review'
mv "$tools/20261211.tar.gz.part" "$HOME/download"
ln -s "$HOME/External/shared" "$tools/20261211.tar.gz.part"
rejected purge
rm "$tools/20261211.tar.gz.part"
mv "$HOME/download" "$tools/20261211.tar.gz.part"
mkdir "$repo/Exports"
touch "$repo/Exports/renamed-recording"
ln -s "$repo/Exports" "$HOME/alias"
echo "$HOME/alias" > "$HOME/folder"
rejected purge
grep -q 'export folder' "$stage/test.log"
[[ -f "$repo/Exports/renamed-recording" ]] || failed "$LINENO"
rm "$HOME/folder" "$HOME/alias" "$repo/Exports/renamed-recording"
rmdir "$repo/Exports"
echo 'PASS configured export folder protected through alias'
touch "$runtime/notes.txt"
echo no > "$HOME/answer"
rejected purge
grep -Fq 'Purge cancelled' "$stage/test.log"
if grep -q '/python-20261211-f2ff196b956b$' "$stage/test.log"; then exit 1; fi
rm "$runtime/notes.txt"
echo PURGE > "$HOME/answer"
mv "$tools" "$data/saved-tools"
ln -s "$data/saved-tools" "$tools"
rejected purge
rm "$tools"
mv "$data/saved-tools" "$tools"
ln -s "$HOME/External" "$tools/python-20261211-111111111111"
rejected purge
rm "$tools/python-20261211-111111111111"
mv "$runtime-mlx/bin" "$HOME/saved-bin"
ln -s "$HOME/External" "$runtime-mlx/bin"
rejected purge
rm "$runtime-mlx/bin"
mv "$HOME/saved-bin" "$runtime-mlx/bin"
exec 9< "$runtime/bin/python3.12"
rejected purge
grep -Eq 'busy|open files' "$stage/test.log"
exec 9<&-
echo 'PASS Python preview, protected MP3, linked tools, linked interpreter and open runtime'
touch "$data/voicebox/v2/export.mp3"
rejected purge
[[ -e "$data/voicebox/v2/export.mp3" ]] || failed "$LINENO"
rm "$data/voicebox/v2/export.mp3"
mv "$data/mlx" "$HOME/saved-mlx"
ln -s "$HOME/External" "$data/mlx"
rejected purge
[[ "$purge_only" == 1 || -d "$target" ]] || failed "$LINENO"
rm "$data/mlx"
mv "$HOME/saved-mlx" "$data/mlx"
site="$data/voicebox/v2/venv/lib/python3.12/site-packages"
mkdir -p "$site/gradio" "$site/gradio-test.dist-info"
printf abc > "$site/gradio/sample.mp3"
rejected purge
printf 'other/gradio/sample.mp3,sha256=ungWv48Bz-pBQUDeXa4iI7ADYaOWF3qctBD_YfIAFa0,3\r\n' > "$site/gradio-test.dist-info/RECORD"
rejected purge
grep -q 'exported MP3' "$stage/test.log"
printf 'gradio/sample.mp3,sha256=ungWv48Bz-pBQUDeXa4iI7ADYaOWF3qctBD_YfIAFa0,3\r\n' > "$site/gradio-test.dist-info/RECORD"
exec 9< "$repo/blobs/weight"
rejected purge
grep -Eq 'busy|open files' "$stage/test.log"
exec 9<&-
touch "$HOME/deny"
rejected purge
grep -q 'Keychain access' "$stage/test.log"
rm "$HOME/deny"
[[ "$purge_only" == 1 || -d "$target" ]] || failed "$LINENO"
echo 'PASS busy models and denied Keychain access prevent purge'
echo 'PASS declined purge, protected MP3, linked data and unexpected arguments'
run_installer "$script" uninstall
[[ ! -e "$target" && -f "$repo/blobs/weight" && -f "$HOME/key" && -f "$HOME/prefs" ]] || failed "$LINENO"
if [[ "$purge_only" == 0 ]]; then check_preserved; fi
[[ -f "$runtime/bin/python3.12" && -f "$tools/20261211.tar.gz.part" && -f "$tools/python.lock" ]] || failed "$LINENO"
run_installer "$script" uninstall
echo 'PASS app-only removal retains models, settings and credentials'
touch "$HOME/late-export"
if run_installer "$script" purge >"$stage/test.log" 2>&1; then exit 1; fi
[[ -f "$repo/new.mp3" && -f "$repo/blobs/weight" && -f "$HOME/prefs" ]] || failed "$LINENO"
[[ ! -e "$HOME/key" ]] || failed "$LINENO"
grep -q 'Removed the local OpenAI key' "$stage/test.log"
grep -q 'exported MP3' "$stage/test.log"
rm "$HOME/late-export" "$repo/new.mp3"
echo 'PASS files saved during Keychain confirmation are preserved'
touch "$HOME/reopen"
if run_installer "$script" purge >"$stage/test.log" 2>&1; then failed "$LINENO"; fi
grep -q 'running again' "$stage/test.log"
[[ -f "$repo/blobs/weight" && -f "$HOME/prefs" && -f "$runtime/bin/python3.12" ]] || failed "$LINENO"
rm "$HOME/reopen" "$HOME/reopened"
echo 'PASS restarting the app stops removal after Keychain access'
if [[ "$purge_only" == 0 ]]; then
    # Also exercise confirmed removal with a real signed bundle still present.
    ditto "$stage/duplicate.app" "$target"
fi
run_installer "$script" purge
[[ ! -e "$target" && ! -L "$target" ]] || failed "$LINENO"
[[ ! -e "$repo" && ! -e "$data/voicebox" && ! -e "$data/hugging-face/hub" && ! -e "$data/mlx/v2" ]] || failed "$LINENO"
[[ -f "$data/mlx/notes.txt" && -f "$data/models/personal.pdf" && -f "$data/hugging-face/token" ]] || failed "$LINENO"
echo 'PASS personal files next to service and model caches retained'
[[ ! -e "$HOME/key" && ! -e "$HOME/prefs" && -e "$HOME/External/shared" && -e "$HOME/keep.mp3" ]] || failed "$LINENO"
[[ -e "$HOME/Library/Application Support/Read Text/preserve" ]] || failed "$LINENO"
[[ ! -e "$runtime" && ! -e "$runtime-mlx" && ! -e "$runtime-voicebox" && ! -e "$tools/python-20261211" ]] || failed "$LINENO"
[[ ! -e "$tools/20261211.tar.gz.part" && ! -e "$tools/python.lock" ]] || failed "$LINENO"
[[ -f "$tools/keep" && -f "$tools/python-custom" ]] || failed "$LINENO"
echo 'PASS managed Python and partial downloads removed, unrelated tools retained'
run_installer "$script" purge
[[ -f "$tools/keep" && -f "$tools/python-custom" ]] || failed "$LINENO"
[[ -f "$tools/python-20250101/unrelated" && -f "$tools/20250101.tar.gz.part" ]] || failed "$LINENO"
[[ -d "$tools/python-20261211-aaaaaaaaaaaa" && -d "$tools/python-20261211-f2ff196b956b-mlx-backup" ]] || failed "$LINENO"
mv "$data"/{mlx,models,hugging-face} "$HOME/"
mv "$tools" "$HOME/preserved"
mkdir "$tools"
touch "$tools/python.lock"
run_installer "$script" purge
[[ ! -e "$tools" && ! -e "$data" ]] || failed "$LINENO"
run_installer "$script" purge
[[ ! -e "$data" && -e "$HOME/External/shared" ]] || failed "$LINENO"
echo 'PASS confirmed purge after uninstall, external files retained, repeat safe'
