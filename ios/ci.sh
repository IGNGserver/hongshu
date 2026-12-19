#!/usr/bin/env bash
# Run the Apple checks in a throw-away build copy. No provisioning or upload.
set -euo pipefail
cd "$(dirname "$0")/.."

DEVELOPER_DIR="${DEVELOPER_DIR:-$(xcode-select -p)}"
export DEVELOPER_DIR
os=$(sw_vers -productVersion)
machine=$(uname -m)
echo "macOS $os $machine • $DEVELOPER_DIR"
[[ "$machine" == arm64 && ( "$os" == 27.* || "$os" =~ ^26\.([6-9]|[1-9][0-9]+)($|\.) ) ]]
toolchain=$(xcodebuild -version)
compiler=$(xcrun swift --version 2>&1)
echo "$toolchain"
echo "$compiler"
grep -Eq '^Xcode 27([.]|$)' <<< "$toolchain"
grep -Eq 'Swift version 6\.([4-9]|[1-9][0-9]+)(\.| )' <<< "$compiler"
device_sdk=$(xcrun --sdk iphoneos --show-sdk-version)
sim_sdk=$(xcrun --sdk iphonesimulator --show-sdk-version)
echo "iPhoneOS SDK $device_sdk • simulator SDK $sim_sdk"
[[ "$device_sdk" == 27.* && "$sim_sdk" == 27.* ]]
xcrun simctl list runtimes
selection=$(xcrun simctl list devices available -j | python3 ios/tools/project.py devices "$sim_sdk")
read -r runtime phone pad <<< "$selection"

out=${IOS_BUILD_DIR:-"${BUILD_SCRATCH_ROOT:-$HOME/.build}/hongshu/ios"}
mkdir -p "$out"
out=$(cd "$out" && pwd -P)
work=$(mktemp -d "$out/build.XXXXXXXX")
simulator=''
hub=''
cleanup_devices() {
  if [[ -n "$hub" ]]; then
    kill "$hub" 2>/dev/null || true
    wait "$hub" 2>/dev/null || true
    hub=''
  fi
  rm -f "$work/ios/HongshuTests/Loopback.json" "$work/ios/HongshuUITests/Loopback.json"
  if [[ -n "$simulator" ]]; then
    xcrun simctl shutdown "$simulator" 2>/dev/null || true
    xcrun simctl delete "$simulator" || return 1
    simulator=''
  fi
}
cleanup() {
  cleanup_devices || echo "Could not remove temporary simulator $simulator" >&2
  rm -rf "$work"
}
trap cleanup EXIT
python3 ios/tools/project.py prepare "$work"
plutil -lint "$work/ios/"{App.plist,Simulator.plist,Hongshu.xcodeproj/project.pbxproj,Hongshu/PrivacyInfo.xcprivacy}
common=(-project "$work/ios/Hongshu.xcodeproj" -scheme Hongshu -derivedDataPath "$work/DerivedData")
for type in "$phone" "$pad"; do
  # Do not log into or erase an existing simulator's app or Keychain.
  created=$(xcrun simctl create "Hongshu-$type-$$" "$type" "$runtime")
  [[ "$created" =~ ^[A-Fa-f0-9]{8}(-[A-Fa-f0-9]{4}){3}-[A-Fa-f0-9]{12}$ ]]
  simulator=$created
  echo "Testing $type on $runtime ($simulator)"
  xcrun simctl bootstatus "$simulator" -b
  marker="$work/$simulator"
  python3 ios/tools/fixture.py "$work/ios" "$marker" &
  hub=$!
  for _ in {1..50}; do
    [[ ! -s "$marker.ready" ]] || break
    kill -0 "$hub"
    sleep 0.2
  done
  test -s "$marker.ready"
  xcodebuild "${common[@]}" -configuration Debug -destination "platform=iOS Simulator,id=$simulator" \
    -parallel-testing-enabled NO -test-timeouts-enabled YES -default-test-execution-time-allowance 180 test
  test -s "$marker.roundtrip" || { echo "Missing authenticated WebSocket/sync/logout test"; exit 1; }
  test -s "$marker.ui" || { echo "Missing connected UI test"; exit 1; }
  cleanup_devices
done

archive="$work/Hongshu.xcarchive"
xcodebuild "${common[@]}" -configuration Release -destination 'generic/platform=iOS' \
  -archivePath "$archive" CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO archive
mkdir -p "$work/Payload" "$out/dist"
app="$work/Payload/Hongshu.app"
ditto "$archive/Products/Applications/Hongshu.app" "$app"
python3 ios/tools/project.py verify "$app"
version=$(plutil -extract HongshuVersion raw "$app/Info.plist")
ipa="Hongshu-iOS-$version.ipa"
(cd "$work" && ditto -c -k --norsrc --keepParent Payload "$ipa")
unzip -tq "$work/$ipa"
cp "$work/$ipa" "$out/dist/"
(cd "$out/dist" && shasum -a 256 "$ipa" > SHA256SUMS && shasum -a 256 -c SHA256SUMS)
echo "Unsigned archive: $out/dist/$ipa"
