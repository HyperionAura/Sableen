#!/usr/bin/env bash
set -Eeuo pipefail

playback_log=$(mktemp)
verify_playback=${SABLEEN_VERIFY_PLAYBACK:-false}
fixture=${SABLEEN_CENC_TEST_FILE:-}
trap 'rm -f "$playback_log"' EXIT

device_connected() {
    [[ $(timeout 5s adb get-state 2>/dev/null | tr -d '\r') == device ]]
}

on_failure() {
    timeout 5s adb devices -l || true
    if [[ -n "${RUNNER_TEMP:-}" ]]; then
        local diagnostic="$RUNNER_TEMP/android-playback-${EMULATOR_PORT:-local}"
        cp "$playback_log" "$diagnostic.log" || true
        if device_connected; then
            timeout 12s adb exec-out screencap -p > "$diagnostic.png" || rm -f "$diagnostic.png"
        fi
    fi
    if device_connected; then
        timeout 12s adb logcat -d -s flutter:I AndroidRuntime:E MediaCodec:E | tail -n 80 || true
    fi
}
trap 'on_failure' ERR

request_fresh_emulator() {
    printf 'Android test transport failed. A fresh emulator is required to run the smoke test again.\n' >&2
    if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
        printf 'retry_emulator=true\n' >> "$GITHUB_OUTPUT"
    fi
}

wait_for_android() {
    local deadline=$((SECONDS + 60))
    until [[ $(timeout 5s adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r') == 1 ]] &&
        timeout 5s adb shell cmd package path android 2>/dev/null | grep -q '^package:'; do
        if (( SECONDS >= deadline )); then
            printf 'Android did not restore its ADB connection and package manager within 60 seconds.\n' >&2
            request_fresh_emulator
            return 1
        fi
        sleep 2
    done
}

flutter_playback() {
    if [[ -n "${SABLEEN_ANDROID_TEST_APK:-}" ]]; then
        flutter drive --debug --no-pub --driver=test_driver/playback.dart \
            --target=integration_test/playback_test.dart \
            "--use-application-binary=$SABLEEN_ANDROID_TEST_APK" -d "$ANDROID_SERIAL" 2>&1 | tee "$playback_log"
        return
    fi
    flutter test --reporter expanded "--dart-define=SABLEEN_CENC_TEST_FILE=$fixture" \
        "--dart-define=SABLEEN_VERIFY_PLAYBACK=$verify_playback" \
        integration_test/playback_test.dart -d "$ANDROID_SERIAL" 2>&1 | tee "$playback_log"
}

playback_transport_failed() {
    local loading=': loading .+playback_test\.dart \[E\][[:space:]]*$'
    local incomplete=' - did not complete \[E\][[:space:]]*$'
    local vm_startup='Failed to start Dart Development Service|The VM Service is not available on the test device\.|Connecting to the VM Service timed out\.'
    local disconnect='(adb(\.exe)?: |error: )(device offline|device .+ not found|no devices/emulators found)'
    if grep -Eq 'Failure in method:|EXCEPTION CAUGHT BY FLUTTER TEST FRAMEWORK|The following TestFailure' "$playback_log" ||
        grep -E '\[E\][[:space:]]*$' "$playback_log" | grep -Ev "$loading|$incomplete" > /dev/null; then
        return 1
    fi
    if grep -Eq "Failed to load .+: .*($vm_startup)|^($vm_startup)" "$playback_log"; then
        return 0
    fi
    grep -Eq "$incomplete|Failed to load .+: .*Unable to start the app on the device\." "$playback_log" &&
        { ! device_connected || grep -Eq "$disconnect" "$playback_log"; }
}

run_playback_tests() {
    local status
    if flutter_playback; then
        return 0
    else
        status=$?
    fi
    if playback_transport_failed; then
        request_fresh_emulator
    fi
    return "$status"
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
# Both distribution checks match the installed app's Simplified Chinese labels.
adb shell cmd locale set-app-locales com.blue.sableen --locales zh-CN
adb shell settings put secure immersive_mode_confirmations confirmed
adb shell am start -W -n com.blue.sableen/.MainActivity | grep -F 'Status: ok'
distribution_check=android-catalog
if [[ "$verify_playback" == true ]]; then
    distribution_check=android-offline
fi
sableen-ci "$distribution_check" 2>&1 | tee -a "$playback_log"
