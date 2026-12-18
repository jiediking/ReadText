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
    [[ ! -L "$app/Contents" && ! -L "$app/Contents/MacOS" ]] || return 1
    [[ -f "$app/Contents/MacOS/Read Text" && ! -L "$app/Contents/MacOS/Read Text" ]] || return 1
    [[ "$(plutil -extract CFBundleIdentifier raw "$info")" == "$bundle_id" ]] || return 1
    [[ "$(plutil -extract CFBundleExecutable raw "$info")" == 'Read Text' ]] || return 1
    codesign --verify --deep --strict "$app" || return 1
}
# Match both the directory and the signed contents, even after a rename.
app_identity() {
    local app="$1"
    stat -f '%d:%i' "$app" "$app/Contents" "$app/Contents/Info.plist" "$app/Contents/MacOS/Read Text" &&
        cat "$app/Contents/Info.plist" "$app/Contents/MacOS/Read Text" | shasum -a 256
}
same_app() {
    local actual
    check_bundle "$1" && actual="$(app_identity "$1")" && [[ "$actual" == "$2" ]]
}
check_locations() {
    local path
    identity=''
    installed=''
    current=''
    for path in "$target" "$legacy"; do
        [[ ! -L "$path" ]] || fail 'Refusing a linked application.'
        [[ -e "$path" ]] || continue
        [[ -z "$installed" ]] || fail 'Resolve duplicate installations before continuing.'
        check_bundle "$path" || fail 'The destination is not a verified Read Text application.'
        identity="$(app_identity "$path")"
        current="$(plutil -extract CFBundleVersion raw "$path/Contents/Info.plist")"
        [[ "$current" =~ ^[1-9][0-9]{0,8}$ && "$current" -le "$build" ]] || fail 'Refusing a downgrade or unknown version.'
        installed="$path"
    done
}
# A second signed copy can have the same path and build after a prompt.
recheck_locations() {
    check_locations
    [[ "$installed" == "$original_app" && "$identity" == "$original_id" ]] ||
        fail 'Application changed. Stopping.'
}
# Rename into a private directory before removing anything. Never copy across
# volumes or move into an unexpected directory at the destination.
move_app() {
    /usr/bin/perl -e 'die "Destination occupied.\n" if -e $ARGV[1] || -l $ARGV[1];
        rename($ARGV[0], $ARGV[1]) or die "Cannot rename application: $!\n"' "$1" "$2"
}
stage_previous() {
    protect_exports "$installed"
    same_app "$installed" "$original_id" || fail 'Application changed. Stopping.'
    move_app "$installed" "$1"
    same_app "$1" "$original_id" || fail "Application changed. Check $1 for recovery."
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
    local file site relative hash record
    site="$data/voicebox/v2/venv/lib/python3.12/site-packages"
    find -x "$1" -type f -iname '*.mp3' -print0 | while IFS= read -r -d '' file; do
        if [[ "$file" == "$site/gradio/"* && "$file" != *$'\n'* && "$file" != *$'\r'* ]]; then
            relative="${file#"$site/"}"
            hash="$(openssl dgst -sha256 -binary < "$file" | openssl base64 -A | tr '+/' '-_' | tr -d '=')" || exit 1
            record="$relative,sha256=$hash,$(stat -f %z "$file")" || exit 1
            if grep -Fxq -e "$record" -e "$record"$'\r' "$site"/gradio-*.dist-info/RECORD; then
                continue
            fi
        fi
        fail "Move the exported MP3 out of this folder first: $file"
    done
}
data="$HOME/Library/Application Support/Read Text/Local Speech"
prefs="$HOME/Library/Preferences/$bundle_id.plist"
cache="$HOME/Library/Caches/$bundle_id"
tools="$data/tools"
# From the verified 20261211 archive in portable-python.sh. Preserve unknown
# versions and directories with extra files, even if their names look familiar.
python_layout=ef702a5931a117480261e70fceaced2a78faa9c09f8676bf965c207f38d1317b
python_binary=ad78d8327253065242acc3b21e6334cf21274426c8b445fb9c357deaf9f1089f
python_prefix=1f8b08000000000000ffecbd0b7854d5b538bece9c99c999c903924c32bc9309
managed_python() (
    local key="$2" file layout digest module=_socket.cpython-312-darwin.so
    cd -P "$1" || exit 1
    [[ -f bin/python3.12 && -x bin/python3.12 ]] || exit 1
    [[ "$(shasum -a 256 < bin/python3.12)" == "$python_binary  -" ]] || exit 1
    layout="$(LC_ALL=C find -s -x . ! -path './LICENSE-CPython-modules.txt' \
        ! -name __pycache__ ! -path '*/__pycache__/*.pyc' -print0 | shasum -a 256)" || exit 1
    [[ "$layout" == "$python_layout  -" ]] || exit 1
    if [[ -z "$key" ]]; then
        # The old interpreter has no patch record. Require a managed venv reference.
        [[ ! -e LICENSE-CPython-modules.txt && ! -L LICENSE-CPython-modules.txt ]] || exit 1
        for file in "$data"/{mlx,voicebox}/v2/venv/bin/python; do
            if [[ -L "$file" && "$file" -ef bin/python3.12 ]]; then exit 0; fi
        done
        exit 1
    fi
    # Reconstruct the exact SHA256SUMS used to name the patched interpreter.
    for file in lib lib/python3.12 lib/python3.12/{http,lib-dynload}; do
        [[ -d "$file" && ! -L "$file" ]] || exit 1
    done
    digest="$(
        for file in LICENSE-CPython-modules.txt lib/python3.12/http/client.py "lib/python3.12/lib-dynload/$module"; do
            [[ -f "$file" && ! -L "$file" ]] || exit 1
            shasum -a 256 < "$file" || exit 1
        done | awk -v module="$module" '{print $1 "  " (NR==1 ? "LICENSE" : NR==2 ? "client.py" : module)}' | shasum -a 256
    )" || exit 1
    [[ "${digest:0:12}" == "$key" ]]
)
collect_python() {
    local path name key prefix
    [[ -d "$tools" ]] || return 0
    [[ -r "$tools" && -x "$tools" ]] || fail "Cannot inspect $tools."
    for path in "$tools"/python-20261211* "$tools/20261211.tar.gz.part" "$tools/python.lock"; do
        name="${path##*/}"
        if [[ "$name" =~ ^python-20261211(-([0-9a-f]{12})(-(mlx|voicebox))?)?$ ]]; then
            key="${BASH_REMATCH[2]:-}"
            [[ ! -L "$path" && -O "$path" && -d "$path" ]] || fail "Unexpected Python directory: $path"
            [[ ! -L "$path/bin" && ! -L "$path/bin/python3.12" ]] || fail "Refusing a linked interpreter: $path"
            managed_python "$path" "$key" || continue
        elif [[ "$name" == python.lock || "$name" == 20261211.tar.gz.part ]]; then
            [[ -e "$path" || -L "$path" ]] || continue
            [[ ! -L "$path" && -O "$path" && -f "$path" ]] || fail "Unexpected Python file: $path"
            if [[ "$name" == python.lock ]]; then
                [[ ! -s "$path" ]] || continue
            else
                prefix="$(od -An -N32 -tx1 "$path" | tr -d ' \n')"
                [[ "$prefix" == "$python_prefix" ]] || continue
            fi
        else
            continue
        fi
        managed+=("$path")
    done
}
# A path and its size alone cannot distinguish a replacement. Record identities
# and metadata without reading model contents or following links. Only unlink
# entries in the reviewed inventory, never a fresh recursive glob after a prompt.
managed_tree() {
    /usr/bin/perl - "$1" "${2:-}" "$HOME" "$export_dir" "$prefs" "$installed" "${managed[@]-}" <<'PERL'
use strict;
use warnings;
use Digest::SHA;
use Time::HiRes qw(lstat);
my ($action, $expected, $home, $export, $prefs, $app, @roots) = @ARGV;
my $volume = (lstat $home)[0] // die "Cannot inspect home.\n";
my @export = length($export) ? stat($export) : ();
my $sha = Digest::SHA->new(256);
my @entries;
my $changed = "Removal list changed. Review it again.\n";
sub inspect {
    my ($path, $parent) = @_;
    my @s = lstat($path) or die $changed;
    my $dir = -d _;
    die "Refusing a mounted or unowned item: $path\n" if $s[0] != $volume || $s[4] != $<;
    die "Move your export folder outside the listed folders first.\n"
        if @export && $export[0] == $s[0] && $export[1] == $s[1];
    $sha->add(join("\0", $path, @s[0,1,2,7,9,10]), "\0");
    push @entries, [$path, $s[1], $parent, $dir] if $action eq 'remove';
    return unless $dir;
    opendir(my $dh, $path) or die "Cannot inspect $path: $!\n";
    my @children = sort grep { $_ ne '.' && $_ ne '..' } readdir($dh);
    closedir($dh) or die $changed;
    inspect("$path/$_", $s[1]) for @children;
}
for my $path ($prefs, $app) {
    next unless length($path) && -e $path;
    my @s = lstat($path) or die $changed;
    $sha->add(join("\0", $path, @s[0,1,2,7,9,10]), "\0");
}
for my $root (grep { length } @roots) {
    die $changed unless index($root, "$home/") == 0;
    my $parent = $root;
    $parent =~ s{/[^/]+$}{};
    my @p = lstat($parent);
    die $changed unless @p && -d _ && $p[0] == $volume;
    $sha->add("$parent\0$p[1]\0");
    inspect($root, $p[1]);
}
my $digest = $sha->hexdigest;
if ($action eq 'review') { print $digest; exit 0 }
die $changed unless $action eq 'remove' && $digest eq $expected;
for my $entry (reverse @entries) {
    my ($path, $inode, $parent, $dir) = @$entry;
    my ($folder, $name) = $path =~ m{^(.+)/([^/]+)$}s;
    chdir($folder) or die $changed;
    my @p = lstat('.');
    my @s = lstat($name);
    die $changed unless @p && @s && $p[0] == $volume && $p[1] == $parent &&
        $s[0] == $volume && $s[1] == $inode;
    ($dir ? rmdir($name) : unlink($name)) or die "Removal incomplete at $path: $!\n";
}
PERL
}

# Only remove recognized children. A user may keep other files alongside a
# service, and HF_HOME can contain credentials unrelated to Read Text.
collect_services() {
    local dir
    for dir in "$data"/{mlx,voicebox}/v2 "$data/models"/models--*--* \
        "$data/models/.locks" "$data/hugging-face"/{hub,xet,assets,modules} "$cache/fsCachedData"; do
        [[ ! -L "$dir" ]] || fail "Refusing a linked path: $dir"
        [[ -d "$dir" ]] || continue
        case "$dir" in
            "$data/mlx/v2"|"$data/voicebox/v2")
                [[ -f "$dir/install.lock" && ! -L "$dir/install.lock" ]] || continue ;;
            "$data/models"/models--*)
                [[ "${dir##*/}" =~ ^models--[a-zA-Z0-9._-]+--[a-zA-Z0-9._-]+$ ]] || continue
                [[ -d "$dir/blobs" || -d "$dir/snapshots" ]] || continue ;;
        esac
        managed+=("$dir")
    done
    for dir in "$cache"/{Cache.db,Cache.db-shm,Cache.db-wal}; do
        [[ ! -L "$dir" ]] || fail "Refusing a linked path: $dir"
        if [[ -f "$dir" ]]; then managed+=("$dir"); fi
    done
}
inspect_data() {
    local dir size total=0 volume
    volume="$(stat -f %d "$HOME")"
    for dir in "$HOME" "$HOME/Library" "$HOME/Library/Application Support" \
        "$HOME/Library/Application Support/Read Text" "$data" "$HOME/Library/Preferences" "$HOME/Library/Caches" \
        "$prefs" "$tools" "$data"/{mlx,voicebox,models,hugging-face} "$cache"; do
        [[ ! -L "$dir" ]] || fail "Refusing a linked path: $dir"
        [[ -e "$dir" ]] || continue
        [[ -O "$dir" && ( ( "$dir" != "$prefs" && -d "$dir" ) || ( "$dir" == "$prefs" && -f "$dir" ) ) ]] || fail "Unexpected owner or type: $dir"
        [[ "$(stat -f %d "$dir")" == "$volume" ]] || fail "Refusing a mounted path: $dir"
    done
    # Keep the exact set of existing paths for both the preview and deletion.
    managed=()
    collect_services
    collect_python
    if [[ -e "$prefs" ]]; then
        /usr/bin/defaults read "$bundle_id" >/dev/null 2>&1 || fail 'Cannot verify Read Text preferences.'
    fi
    export_dir="$(/usr/bin/defaults read "$bundle_id" audioFolder 2>/dev/null || true)"
    inventory="$(managed_tree review)"
    listing=''
    for dir in "${managed[@]-}" "$prefs" "$installed"; do
        [[ -e "$dir" ]] || continue
        protect_exports "$dir" || fail "Cannot safely remove $dir."
        size="$(du -skx "$dir" | awk '{print $1}')" || fail "Cannot measure $dir."
        printf -v listing '%s%10s KiB  %s\n' "$listing" "$size" "$dir"
        total=$((total + size))
    done
    printf -v listing '%sEstimated total: %s KiB' "$listing" "$total"
}
confirm_purge() {
    printf 'Permanently delete the listed items, your Read Text preferences and the OpenAI key stored by Read Text.\n'
    printf 'This removes all contents of the listed folders, including local voices and shared models. Back up personal files first. Cancel if another copy needs them.\n'
    inspect_data
    preview="$listing"
    approved="$inventory"
    printf '%s\n' "$preview"
    printf 'Type PURGE to continue: ' >&2
    local answer
    IFS= read -r answer </dev/tty && [[ "$answer" == PURGE ]] || fail 'Purge cancelled. Nothing was removed.'
}
recheck_purge() {
    recheck_locations
    inspect_data
    [[ "$listing" == "$preview" && "$inventory" == "$approved" ]] || fail 'Removal list changed. Review it again.'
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
    if /usr/bin/security delete-generic-password -s "$bundle_id" -a openai-project-key >/dev/null 2>&1; then
        printf 'Removed the local OpenAI key from Keychain.\n'
    else
        [[ $? == 44 ]] || fail 'Could not remove the Read Text key. Check Keychain access and retry.'
    fi
    # Keychain may have prompted for access. Recheck before touching any files.
    recheck_purge
    check_idle
    [[ "$(app_state check)" == stopped ]] || fail 'Read Text is running again. Quit it and retry.'
    managed_tree remove "$approved"
    if /usr/bin/defaults read "$bundle_id" >/dev/null 2>&1 || [[ -e "$prefs" ]]; then
        /usr/bin/defaults delete "$bundle_id" || fail 'Could not remove Read Text preferences.'
    fi
    for dir in "$tools" "$data"/{mlx,voicebox,models,hugging-face} "$cache" "$data" "$HOME/Library/Application Support/Read Text"; do
        if [[ -d "$dir" && ! "$dir" -ef "$export_dir" ]]; then rmdir "$dir" 2>/dev/null || true; fi
    done
    printf 'Removed the listed data for this account.\n'
    for dir in "$data" "$cache"; do
        if [[ -d "$dir" ]]; then printf 'Kept unlisted items in %s\n' "$dir"; fi
    done
}

check_locations
original_app="$installed"
original_id="$identity"
if [[ "$action" != install ]]; then
    if [[ "$action" == purge ]]; then
        confirm_purge
        recheck_purge
        stop_installed
        check_idle
        recheck_purge
        purge_data
    elif [[ -n "$installed" ]]; then
        stop_installed
    fi
    if [[ -n "$installed" ]]; then
        holding="$(mktemp -d "$(dirname "$installed")/.read-text-remove.XXXXXXXX")"
        trap 'rmdir "$holding" 2>/dev/null || true' EXIT
        stage_previous "$holding/previous.app"
        rm -rfx -- "$holding/previous.app"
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
tmp_id="$(stat -f '%d:%i' "$tmp")"
mount="$tmp/image"
mounted=0
completed=0
placed=0
cleanup() {
    if [[ "$(stat -f '%d:%i' "$tmp")" != "$tmp_id" ]]; then
        printf 'Staging folder changed. Check %s for recovery.\n' "$tmp" >&2
        return
    fi
    if [[ "$mounted" == 1 ]]; then
        hdiutil detach "$mount" -quiet || { printf 'Eject %s manually.\n' "$mount" >&2; return; }
    fi
    if [[ "$completed" == 0 ]]; then
        if [[ "$placed" == 1 && "$use_finder" == 0 && ( -e "$target" || -L "$target" ) ]]; then
            if ! same_app "$target" "$new_id" || ! move_app "$target" "$tmp/invalid.app" ||
               ! same_app "$tmp/invalid.app" "$new_id"; then
                printf 'Application changed. Check %s for recovery.\n' "$tmp" >&2
                return
            fi
        fi
        if [[ -e "$tmp/previous.app" || -L "$tmp/previous.app" ]]; then
            if ! same_app "$tmp/previous.app" "$original_id" || ! move_app "$tmp/previous.app" "$installed"; then
                printf 'Previous copy retained at %s\n' "$tmp/previous.app" >&2
                return
            fi
        fi
        if [[ "$was_running" == 1 ]] && same_app "$installed" "$original_id"; then /usr/bin/open "$installed" || true; fi
    elif [[ -n "$original_app" ]] && ! same_app "$tmp/previous.app" "$original_id"; then
        printf 'Backup changed. Check %s for recovery.\n' "$tmp" >&2
        return
    fi
    rm -rfx -- "$tmp"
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
recheck_locations
stop_installed
if [[ "$use_finder" == 1 ]]; then
    [[ ! -e "$target" && ! -L "$target" ]] || fail 'Update this installation in Finder.'
    /usr/bin/osascript - "$tmp/$name" "$parent" <<'APPLESCRIPT' || fail 'Finder did not install the app. The previous copy is unchanged.'
on run args
    set sourceApp to POSIX file (item 1 of args) as alias
    set destinationFolder to POSIX file (item 2 of args) as alias
    tell application "Finder" to duplicate sourceApp to destinationFolder without replacing
end run
APPLESCRIPT
else
    if [[ "$installed" == "$target" ]]; then
        stage_previous "$tmp/previous.app"
    fi
    [[ ! -e "$target" && ! -L "$target" ]] || fail 'Destination changed during installation.'
    new_id="$(app_identity "$tmp/$name")"
    move_app "$tmp/$name" "$target"
fi
placed=1
if [[ "$use_finder" == 1 ]]; then
    # Finder copies files to new inodes. Compare the signed executable first.
    check_bundle "$target" && cmp -s "$tmp/$name/Contents/MacOS/Read Text" "$target/Contents/MacOS/Read Text" ||
        fail 'Finder copy differs from the verified app.'
    new_id="$(app_identity "$target")"
fi
if ! same_app "$target" "$new_id" || [[ "$(plutil -extract CFBundleVersion raw "$target/Contents/Info.plist")" != "$build" ]]; then
    fail 'Final validation failed. Do not open the new copy.'
fi
if [[ "$installed" == "$legacy" ]]; then
    stage_previous "$tmp/previous.app"
    printf 'Migrated the personal application. Settings and models remain in your account.\n'
fi
if [[ "$was_running" == 1 ]]; then /usr/bin/open "$target" || fail 'Could not reopen Read Text.'; fi
same_app "$target" "$new_id" || fail 'Application changed after installation.'
completed=1
printf 'Installed Read Text %s at %s\nThis build is not notarized by Apple. Review macOS prompts.\n' "$version" "$target"
}
install_read_text "$@" </dev/null
