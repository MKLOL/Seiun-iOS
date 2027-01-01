#!/bin/bash
# Local, development-signed "Designed for iPad" build for this Apple silicon Mac.
set -euo pipefail
cd "$(dirname "$0")/.."
derived="${SEIUN_MAC_DERIVED_DATA:-$PWD/build/MacDerivedData}"
packages="${SEIUN_MAC_PACKAGES:-$PWD/build/MacSourcePackages}"
mac_id="$(system_profiler SPHardwareDataType -json | plutil -extract SPHardwareDataType.0.provisioning_UDID raw -)"
[[ -n "$mac_id" ]] || { echo "Missing Mac provisioning identifier" >&2; exit 1; }

env CARGO_BUILD_JOBS=1 taskpolicy -b nice -n 17 xcodebuild \
    -project 'Hoshi Reader.xcodeproj' -scheme 'Hoshi Reader' -configuration Release \
    -destination "platform=macOS,id=$mac_id" -derivedDataPath "$derived" \
    -clonedSourcePackagesDirPath "$packages" -onlyUsePackageVersionsFromResolvedFile \
    -IDEPackageEnablePrebuilts=NO -jobs 1 SWIFT_USE_PARALLEL_WHOLE_MODULE_OPTIMIZATION=NO \
    'INFOPLIST_KEY_CFBundleDisplayName=Seiun Mac' 'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) SEIUN_MAC_BUILD' build

app="$derived/Build/Products/Release-iphoneos/Seiun.app"
codesign --verify --strict --deep "$app"
[[ "$(plutil -extract CFBundleDisplayName raw "$app/Info.plist")" == "Seiun Mac" ]]
mkdir -p build
stage_dir="$(mktemp -d "$PWD/build/Mac.XXXXXX")"
trap 'rm -rf -- "$stage_dir"' EXIT
stage="$stage_dir/Seiun Mac.app"
mkdir -p "$stage/Wrapper"
ditto --norsrc --noextattr --noacl "$app" "$stage/Wrapper/Seiun.app"
ln -s Wrapper/Seiun.app "$stage/WrappedBundle"
if [[ -n "${SEIUN_MAC_GRAMMAR:-}" ]]; then
    python3 tools/bundle_mac_grammar.py "$stage" "$SEIUN_MAC_GRAMMAR"
fi
codesign --verify --strict --deep "$stage/WrappedBundle"
trap - EXIT
printf 'Built %s\n' "$stage"
