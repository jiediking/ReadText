#!/bin/zsh -f
# Local packaging only. This script never uploads, tags, publishes or changes visibility.
set -euo pipefail
cd "${0:A:h}/.."
mode=release
out="$PWD/.build/distribution"
if [[ $# == 1 && "$1" == --candidate ]]; then
  mode=candidate
  out="$PWD/.build/private-candidate"
elif [[ $# != 0 ]]; then
  print -u2 "Use package.sh [--candidate]"
  exit 2
fi
commit=$(git rev-parse HEAD)
if [[ "$mode" == release ]]; then
  changes=$(git status --porcelain --untracked-files=normal)
  [[ -z "$changes" ]] || { print -u2 "A release requires a clean commit."; exit 1; }
fi
mkdir -p "$out"
stage=$(mktemp -d "$out/stage.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT
mkdir "$stage/src"
if [[ "$mode" == release ]]; then
  git archive --format=tar HEAD > "$stage/source.tar"
else
  # Include candidate edits, never cached binaries, runtime data or ignored files.
  git ls-files -z --cached --others --exclude-standard -- Info.plist LICENSE ReadText.xcodeproj \
    Sources Resources Scripts Tests install.sh > "$stage/files"
  /usr/bin/tar --no-mac-metadata -cf "$stage/source.tar" --null -T "$stage/files"
fi
snapshot=$(shasum -a 256 < "$stage/source.tar" | awk '{print $1}')
tar -xf "$stage/source.tar" -C "$stage/src"
cd "$stage/src"
version=$(plutil -extract CFBundleShortVersionString raw Info.plist)
build=$(plutil -extract CFBundleVersion raw Info.plist)
[[ "$version" == <->.<->.<-> && "$build" == <-> ]]
name="Read-Text-$version-macOS-arm64.dmg"
flags=()
if [[ "$mode" == candidate ]]; then
  plutil -replace CFBundleDisplayName -string 'Read Text Candidate' Info.plist
  plutil -replace CFBundleName -string 'Read Text Candidate' Info.plist
  flags=("PRODUCT_BUNDLE_IDENTIFIER=local.readtext.mac.candidate$build" "SWIFT_ACTIVE_COMPILATION_CONDITIONS=READTEXT_CANDIDATE")
fi
native=Resources/LocalSpeech/native
[[ ! -e "$native" && ! -L "$native" ]] || exit 1
/bin/zsh -f Scripts/build-voice-wheel.sh
/bin/zsh -f Scripts/build-python-security.sh
record="$stage/build-record.json"
python3.12 -IB Scripts/provenance.py record "$record" "$commit" "$mode" "$snapshot"
(cd "$native" && shasum -a 256 -c SHA256SUMS)
python3.12 -IB Tests/distribution_notices.py Resources/LocalSpeech
python3.12 -IB Scripts/provenance.py verify "$record"
# Keep the verified extension byte-identical while stripping the main executable.
xcodebuild -quiet "${flags[@]}" -project ReadText.xcodeproj -scheme 'Read Text' -configuration Release \
  -destination platform=macOS -derivedDataPath "$PWD/.build/ReleaseData" \
  DEPLOYMENT_POSTPROCESSING=YES COPY_PHASE_STRIP=NO STRIP_INSTALLED_PRODUCT=YES STRIP_STYLE=all GENERATE_MASTER_OBJECT_FILE=NO \
  CONFIGURATION_BUILD_DIR="$stage/Products" CLANG_MODULE_CACHE_PATH="$PWD/.build/ModuleCache" build
app="$stage/Products/Read Text.app"
/bin/zsh -f Scripts/verify-release.sh "$app"
[[ "$(plutil -extract CFBundleVersion raw "$app/Contents/Info.plist")" == "$build" ]]
if LC_ALL=C /usr/bin/grep -aFrl '/Users/' "$app"; then
  print -u2 'Unexpected user path in application'
  exit 1
fi
python3.12 -IB Scripts/provenance.py verify "$record"
diff -rq Resources/LocalSpeech "$app/Contents/Resources/LocalSpeech"
mkdir "$stage/volume"
ditto "$app" "$stage/volume/Read Text.app"
ln -s /Applications "$stage/volume/Applications"
hdiutil create -quiet -volname "Read Text $version" -fs HFS+ -srcfolder "$stage/volume" \
  -format UDZO -o "$stage/$name"
hdiutil verify "$stage/$name" -quiet
sha=$(shasum -a 256 < "$stage/$name" | awk '{print $1}')
sed -e "s/^digest=.*/digest='$sha'/" -e "s/^version=.*/version='$version'/" -e "s/^build=.*/build='$build'/" install.sh > "$stage/install.sh"
chmod 755 "$stage/install.sh"
if [[ "$mode" == candidate ]]; then
  # Only the local DMG fixture may install this test identity.
  sed -i '' -e "s/== local.readtext.mac ]]/== local.readtext.mac.candidate$build ]]/" \
    -e 's/^    0) ;;$/    0) fail "Use the candidate DMG with --dmg." ;;/' "$stage/install.sh"
fi
mv "$stage/$name" "$stage/install.sh" "$record" "$out/"
cd "$out"
shasum -a 256 "$name" install.sh > SHA256SUMS.txt
shasum -a 256 -c SHA256SUMS.txt
shasum -a 256 build-record.json "$name" install.sh > build-record.sha256
