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

# Keep auto-update versions above the original local builds (e.g. 202 -> 202.3).
base_build="$(xcrun agvtool what-version -terse | sort -n | tail -n 1)"
if [[ ! "$base_build" =~ ^[0-9]+$ ]]; then
    echo "The project must have an integer build version." >&2
    exit 1
fi
bundle_build_version="${base_build}.${build_number}"

make setup
xcodebuild -project VoiceInk.xcodeproj -scheme VoiceInk -configuration Release \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath "$derived_data" \
    -xcconfig LocalBuild.xcconfig \
    CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=YES \
    DEVELOPMENT_TEAM='' CODE_SIGN_ENTITLEMENTS="$repo_dir/VoiceInk/VoiceInk.local.entitlements" \
    SWIFT_ACTIVE_COMPILATION_CONDITIONS="\$(inherited) LOCAL_BUILD" \
    CURRENT_PROJECT_VERSION="$bundle_build_version" ARCHS=arm64 ONLY_ACTIVE_ARCH=YES build

app="$derived_data/Build/Products/Release/VoiceInk.app"
test -x "$app/Contents/MacOS/VoiceInk"
test "$(lipo -archs "$app/Contents/MacOS/VoiceInk")" = arm64
sparkle_bin="$derived_data/SourcePackages/artifacts/sparkle/Sparkle/bin"
public_key="$("$sparkle_bin/generate_keys" --account ivolkoff.VoiceInk -p)"
if [[ "$public_key" != "$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "$app/Contents/Info.plist")" ]]; then
    echo "The Sparkle signing key does not match the app's public key." >&2
    exit 1
fi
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

# Generate from only this archive: a reused output directory must not mix update channels.
mkdir "$staging/updates"
cp "$output_dir/$filename" "$staging/updates/$filename"
download_prefix="https://github.com/ivolkoff/VoiceInk/releases/download/fork-v${version}-${build_number}/"
feed="$staging/updates/appcast.xml"
"$sparkle_bin/generate_appcast" --account ivolkoff.VoiceInk --maximum-deltas 0 \
    --download-url-prefix "$download_prefix" --link https://github.com/ivolkoff/VoiceInk \
    -o "$feed" "$staging/updates"
"$sparkle_bin/sign_update" --account ivolkoff.VoiceInk --verify "$feed"
signature="$(python3 - "$feed" "$output_dir/$filename" "$bundle_build_version" "$download_prefix$filename" <<'PY_VERIFY'
import base64, pathlib, sys, xml.etree.ElementTree as ET
feed, archive, version, url = sys.argv[1:]
ns = '{http://www.andymatuschak.org/xml-namespaces/sparkle}'
items = ET.parse(feed).findall('./channel/item')
assert len(items) == 1, 'Expected exactly one current update'
item = items[0]
enclosure = item.find('enclosure')
assert item.findtext(ns + 'version') == version, 'Unexpected update build version'
assert enclosure is not None and enclosure.get('url') == url, 'Unexpected update download URL'
assert int(enclosure.get('length')) == pathlib.Path(archive).stat().st_size, 'Unexpected update file size'
signature = enclosure.get(ns + 'edSignature')
assert len(base64.b64decode(signature, validate=True)) == 64, 'Missing EdDSA signature'
print(signature)
PY_VERIFY
)"
"$sparkle_bin/sign_update" --account ivolkoff.VoiceInk --verify "$output_dir/$filename" "$signature"
cp "$feed" "$output_dir/appcast.xml"
(
    cd "$output_dir"
    shasum -a 256 "$filename" appcast.xml > SHA256SUMS
    shasum -a 256 -c SHA256SUMS
)

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    printf 'version=%s\nfilename=%s\n' "$version" "$filename" >> "$GITHUB_OUTPUT"
fi
printf 'Release ready: %s/%s\n' "$output_dir" "$filename"
