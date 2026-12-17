#!/usr/bin/env bash
set -Eeuo pipefail

playback_log=$(mktemp)
verify_playback=${SABLEEN_VERIFY_PLAYBACK:-false}
fixture=${SABLEEN_CENC_TEST_FILE:-}
trap 'rm -f "$playback_log"' EXIT

on_failure() {
    timeout 5s adb devices -l || true
    if [[ -n "${RUNNER_TEMP:-}" && ! -s "$RUNNER_TEMP/android-playback.png" ]]; then
        timeout 12s adb exec-out screencap -p > "$RUNNER_TEMP/android-playback.png" || true
    fi
    timeout 12s adb logcat -d -s flutter:I AndroidRuntime:E MediaCodec:E | tail -n 80 || true
}
trap 'on_failure' ERR

wait_for_android() {
    local deadline=$((SECONDS + 60))
    until [[ $(timeout 5s adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r') == 1 ]] &&
        timeout 5s adb shell cmd package path android 2>/dev/null | grep -q '^package:'; do
        if (( SECONDS >= deadline )); then
            printf 'Android did not restore its ADB connection and package manager within 60 seconds.\n' >&2
            return 1
        fi
        sleep 2
    done
}

flutter_playback() {
    flutter test --reporter expanded "--dart-define=SABLEEN_CENC_TEST_FILE=$fixture" \
        "--dart-define=SABLEEN_VERIFY_PLAYBACK=$verify_playback" \
        integration_test/playback_test.dart -d "$ANDROID_SERIAL" 2>&1 | tee "$playback_log"
}

run_playback_tests() {
    local status
    local vm_startup='Failed to start Dart Development Service|The VM Service is not available on the test device\.|Connecting to the VM Service timed out\.'
    if flutter_playback; then
        return 0
    else
        status=$?
    fi
    if grep -Eq "Failed to load .+: .*($vm_startup)" "$playback_log" ||
        { grep -Eq 'Failed to load .+: .*Unable to start the app on the device\.' "$playback_log" &&
            [[ $(timeout 5s adb get-state 2>/dev/null | tr -d '\r') != device ]]; }; then
        printf 'Flutter could not connect to the test device during startup. Waiting for Android before one retry.\n'
        wait_for_android
        timeout 10s adb shell am force-stop com.blue.sableen
        flutter_playback
    else
        return "$status"
    fi
}

if [[ -z "$fixture" ]]; then
    fixture=base64:$(base64 -w 0 rust/tests/data/cenc-av.mp4)
fi
wait_for_android
ANDROID_SERIAL=$(timeout 5s adb get-serialno | tr -d '\r')
export ANDROID_SERIAL
run_playback_tests
wait_for_android
# The ephemeral emulator next installs the independently signed distribution.
if adb shell pm path com.blue.sableen | grep -q '^package:'; then
    adb uninstall com.blue.sableen
fi
adb install -r dist/Sableen-android-universal.apk
adb shell settings put secure immersive_mode_confirmations confirmed
adb shell am start -W -n com.blue.sableen/.MainActivity | grep -F 'Status: ok'
if [[ "$verify_playback" == true ]]; then
    sableen-ci android-offline
else
    sableen-ci android-catalog
fi
