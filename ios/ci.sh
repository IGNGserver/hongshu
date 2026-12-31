#!/usr/bin/env bash
# Run the Apple checks in a throw-away build copy. No provisioning or upload.
set -euo pipefail
cd "$(dirname "$0")/.."

DEVELOPER_DIR="${DEVELOPER_DIR:-$(xcode-select -p)}"
export DEVELOPER_DIR
os=$(sw_vers -productVersion)
machine=$(uname -m)
echo "macOS $os $machine • $DEVELOPER_DIR"
allow_x86_archive_only=${HONGSHU_ALLOW_X86_ARCHIVE_ONLY:-0}
archive_only=${HONGSHU_ARCHIVE_ONLY:-$allow_x86_archive_only}
if [[ "$allow_x86_archive_only" != "1" ]]; then
  [[ "$machine" == arm64 && ( "$os" == 27.* || "$os" =~ ^26\.([6-9]|[1-9][0-9]+)($|\.) ) ]]
fi
if [[ "$archive_only" == "1" ]]; then
  echo "Archive-only mode enabled (skipping simulator re-tests)"
fi
toolchain=$(xcodebuild -version)
compiler=$(xcrun swift --version 2>&1)
echo "$toolchain"
echo "$compiler"
if [[ "$allow_x86_archive_only" != "1" ]]; then
  grep -Eq '^Xcode 27([.]|$)' <<< "$toolchain"
fi
grep -Eq 'Swift version 6\.([4-9]|[1-9][0-9]+)(\.| )' <<< "$compiler"
device_sdk=$(xcrun --sdk "${IOS_DEVICE_SDK:-iphoneos}" --show-sdk-version)
sim_sdk=$(xcrun --sdk iphonesimulator --show-sdk-version)
echo "iPhoneOS SDK $device_sdk • simulator SDK $sim_sdk"
[[ "$device_sdk" == 27.* ]]
if [[ "$archive_only" != "1" ]]; then
  [[ "$sim_sdk" == 27.* ]]
  xcrun simctl list runtimes
  selection=$(xcrun simctl list devices available -j | python3 ios/tools/project.py devices "$sim_sdk")
  read -r runtime phone pad <<< "$selection"
fi

out=${IOS_BUILD_DIR:-"${BUILD_SCRATCH_ROOT:-$HOME/.build}/hongshu/ios"}
mkdir -p "$out"
out=$(cd "$out" && pwd -P)
work=$(mktemp -d "$out/build.XXXXXXXX")
simulator=''
cleanup_devices() {
  if [[ -n "$simulator" ]]; then
    xcrun simctl shutdown "$simulator" 2>/dev/null || true
    xcrun simctl delete "$simulator" || return 1
    simulator=''
  fi
}
cleanup() {
  cleanup_devices || echo "Could not remove temporary simulator $simulator" >&2
  rm -r "$work"
}
trap cleanup EXIT
trap 'echo "iOS validation failed at line $LINENO (status $?)" >&2' ERR
python3 ios/tools/project.py prepare "$work"
plutil -lint "$work/ios/"{App.plist,Simulator.plist,Hongshu.xcodeproj/project.pbxproj,Hongshu/PrivacyInfo.xcprivacy}
common=(-project "$work/ios/Hongshu.xcodeproj" -scheme Hongshu -jobs 2 -derivedDataPath "$work/DerivedData")
if [[ "$archive_only" != "1" ]]; then
for type in "$phone" "$pad"; do
  # Do not log into or erase an existing simulator's app or Keychain.
  created=$(xcrun simctl create "Hongshu-$type-$$" "$type" "$runtime")
  [[ "$created" =~ ^[A-Fa-f0-9]{8}(-[A-Fa-f0-9]{4}){3}-[A-Fa-f0-9]{12}$ ]]
  simulator=$created
  echo "Testing $type on $runtime ($simulator)"
  # Let test-without-building boot this device after Swift compilation finishes.
  marker="$work/$simulator"
  python3 ios/tools/fixture.py "$work/ios" "$marker" \
    xcodebuild "${common[@]}" -configuration Debug -destination "platform=iOS Simulator,id=$simulator"
  test -s "$marker.roundtrip" || { echo "Missing authenticated WebSocket/sync/logout test"; exit 1; }
  test -s "$marker.ui" || { echo "Missing connected UI test"; exit 1; }
  cleanup_devices
done
fi

archive="$work/Hongshu.xcarchive"
xcodebuild "${common[@]}" -configuration Release -destination 'generic/platform=iOS' \
  -archivePath "$archive" CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO archive
mkdir -p "$work/Payload" "$out/dist"
app="$work/Payload/Hongshu.app"
ditto "$archive/Products/Applications/Hongshu.app" "$app"
python3 ios/tools/project.py verify "$app"
version=$(plutil -extract HongshuVersion raw "$app/Info.plist")
ipa="hongshu-ios-v$version.ipa"
(cd "$work" && ditto -c -k --norsrc --keepParent Payload "$ipa")
unzip -tq "$work/$ipa"
cp "$work/$ipa" "$out/dist/"
(cd "$out/dist" && shasum -a 256 "$ipa" > SHA256SUMS && shasum -a 256 -c SHA256SUMS)
echo "Unsigned archive: $out/dist/$ipa"
