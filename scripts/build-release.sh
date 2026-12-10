#!/bin/bash
# Build a downloadable local release without installing or launching VoiceInk.
set -euo pipefail

output_dir="${1:?Usage: scripts/build-release.sh OUTPUT_DIRECTORY}"
build_number="${GITHUB_RUN_NUMBER:-1}"
if [[ ! "$build_number" =~ ^[0-9]+$ ]]; then
    echo "Build number must be numeric." >&2
    exit 1
fi
if [[ "$(uname -sm)" != "Darwin arm64" ]]; then
    echo "This release is built on an Apple silicon Mac." >&2
    exit 1
fi

repo_dir="$(cd "$(dirname "$0")/.." && pwd)"
cd "$repo_dir"
mkdir -p "$output_dir"
output_dir="$(cd "$output_dir" && pwd)"
derived_data="$HOME/Library/Caches/VoiceInk-Release/DerivedData"

if ! security find-identity -p codesigning | grep -Fq '"VoiceInk Local"'; then
    echo "The VoiceInk Local signing identity is missing from this user's keychain." >&2
    exit 1
fi

make setup
xcodebuild -project VoiceInk.xcodeproj -scheme VoiceInk -configuration Release \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath "$derived_data" \
    -xcconfig LocalBuild.xcconfig \
    CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=YES \
    DEVELOPMENT_TEAM='' CODE_SIGN_ENTITLEMENTS="$repo_dir/VoiceInk/VoiceInk.local.entitlements" \
    SWIFT_ACTIVE_COMPILATION_CONDITIONS="\$(inherited) LOCAL_BUILD" \
    CURRENT_PROJECT_VERSION="$build_number" ARCHS=arm64 ONLY_ACTIVE_ARCH=YES build

app="$derived_data/Build/Products/Release/VoiceInk.app"
test -x "$app/Contents/MacOS/VoiceInk"
test "$(lipo -archs "$app/Contents/MacOS/VoiceInk")" = arm64
bash scripts/resign-local.sh "$app" "$repo_dir/VoiceInk/VoiceInk.local.entitlements" 'VoiceInk Local'

version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")"
if [[ ! "$version" =~ ^[0-9]+(\.[0-9]+)*$ ]]; then
    echo "Unexpected app version: $version" >&2
    exit 1
fi
filename="VoiceInk-${version}-fork.${build_number}-arm64.dmg"
staging="$(mktemp -d "${TMPDIR:-/tmp}/voiceink-release.XXXXXX")"
# mktemp creates this directory; never follow a replaced staging root during cleanup.
trap 'if [[ -d "$staging" && ! -L "$staging" ]]; then rm -rf "$staging"; fi' EXIT
mkdir "$staging/contents"
ditto "$app" "$staging/contents/VoiceInk.app"
codesign --verify --deep --strict "$staging/contents/VoiceInk.app"
ln -s /Applications "$staging/contents/Applications"
hdiutil create -volname VoiceInk -srcfolder "$staging/contents" -format UDZO -ov "$output_dir/$filename"
hdiutil verify "$output_dir/$filename"
(
    cd "$output_dir"
    shasum -a 256 "$filename" > SHA256SUMS
    shasum -a 256 -c SHA256SUMS
)

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    printf 'version=%s\nfilename=%s\n' "$version" "$filename" >> "$GITHUB_OUTPUT"
fi
printf 'Release ready: %s/%s\n' "$output_dir" "$filename"
