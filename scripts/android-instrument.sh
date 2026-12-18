#!/usr/bin/env bash
set -euo pipefail

: "${ANDROID_TEST_APK_DIR:?set ANDROID_TEST_APK_DIR to the downloaded APK directory}"
apk="$ANDROID_TEST_APK_DIR/app-debug.apk"
test_apk="$ANDROID_TEST_APK_DIR/app-debug-androidTest.apk"
test -s "$apk"
test -s "$test_apk"

adb wait-for-device
adb install -r -t "$apk"
adb install -r -t "$test_apk"

status=0
output=$(adb shell am instrument -w io.hongshu.app.test/androidx.test.runner.AndroidJUnitRunner 2>&1) || status=$?
printf '%s\n' "$output"
if [[ "$status" -ne 0 ]] \
    || grep -q 'FAILURES!!!' <<<"$output" \
    || ! grep -Eq 'OK \([1-9][0-9]* tests?\)' <<<"$output"; then
    echo 'Android instrumentation tests did not pass' >&2
    exit 1
fi
