import os
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
INCOMPLETE = '01:00 +0: Channel ranking uses real watch time across publishers - did not complete [E]'
LOADING = '00:00 +0 -1: loading /checkout/integration_test/playback_test.dart [E]'


class AndroidSmokeTest(unittest.TestCase):
    def run_smoke(self, log, *, connected, status=79, prebuilt=False, distribution_status=0):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            bin_dir = root / 'bin'
            bin_dir.mkdir()
            commands = {
                'adb': '''
case "$*" in
    'shell getprop sys.boot_completed') printf '1\\n' ;;
    'shell cmd package path android') printf 'package:/system/framework/framework-res.apk\\n' ;;
    'get-serialno') printf 'emulator-5554\\n' ;;
    'get-state') cat "$MOCK_STATE" ;;
    'shell pm path com.blue.sableen') printf 'package:/data/app/sableen/base.apk\\n' ;;
    'shell cmd locale set-app-locales com.blue.sableen --locales zh-CN')
        [[ -f "$MOCK_INSTALLED" ]] || exit 91
        touch "$MOCK_LOCALIZED" ;;
    'shell am start -W -n com.blue.sableen/.MainActivity')
        [[ -f "$MOCK_LOCALIZED" ]] || exit 92
        printf 'Status: ok\\n' ;;
    'install -r dist/Sableen-android-universal.apk') touch "$MOCK_INSTALLED" ;;
esac
''',
                'flutter': '''
if [[ -n "$SABLEEN_ANDROID_TEST_APK" ]]; then
    [[ "$1" == drive && " $* " == *" --use-application-binary=$SABLEEN_ANDROID_TEST_APK "* ]] || exit 90
fi
printf '%s\\n' "$MOCK_LOG"
printf '%s\\n' "$MOCK_AFTER_TEST" > "$MOCK_STATE"
exit "$MOCK_STATUS"
''',
                'sableen-ci': '''
[[ "$*" == android-catalog ]] || exit 93
if [[ "$MOCK_DISTRIBUTION_STATUS" != 0 ]]; then
    printf 'Distribution catalog failed\\n' >&2
fi
exit "$MOCK_DISTRIBUTION_STATUS"
''',
            }
            for name, body in commands.items():
                command = bin_dir / name
                command.write_text('#!/usr/bin/env bash\n' + body, encoding='utf-8', newline='\n')
                command.chmod(0o755)

            output = root / 'output'
            output.touch()
            state = root / 'state'
            state.write_text('device\n', encoding='utf-8')
            installed = root / 'installed'
            localized = root / 'localized'
            result = subprocess.run(
                ['bash', 'tool/ci/android-smoke.sh'],
                cwd=ROOT,
                env={
                    **os.environ,
                    'PATH': str(bin_dir) + os.pathsep + os.environ['PATH'],
                    'GITHUB_OUTPUT': output.as_posix(),
                    'RUNNER_TEMP': root.as_posix(),
                    'EMULATOR_PORT': '5554',
                    'ANDROID_SERIAL': 'emulator-5554',
                    'SABLEEN_CENC_TEST_FILE': 'base64:AA==',
                    'SABLEEN_VERIFY_PLAYBACK': 'false',
                    'SABLEEN_ANDROID_TEST_APK': 'prebuilt.apk' if prebuilt else '',
                    'MOCK_LOG': log,
                    'MOCK_STATE': state.as_posix(),
                    'MOCK_AFTER_TEST': 'device' if connected else 'offline',
                    'MOCK_STATUS': str(status),
                    'MOCK_INSTALLED': installed.as_posix(),
                    'MOCK_LOCALIZED': localized.as_posix(),
                    'MOCK_DISTRIBUTION_STATUS': str(distribution_status),
                },
                capture_output=True,
                text=True,
                timeout=10,
            )
            self.assertEqual(result.returncode, status or distribution_status, result.stdout + result.stderr)
            self.assertEqual(installed.exists(), status == 0)
            self.assertEqual(localized.exists(), status == 0)
            if status or distribution_status:
                diagnostic = (root / 'android-playback-5554.log').read_text().rstrip()
                expected = f'{log}\nDistribution catalog failed' if distribution_status else log
                self.assertEqual(diagnostic, expected.rstrip())
            return output.read_text(encoding='utf-8')

    def test_incomplete_suite_with_device_offline_requests_another_emulator(self):
        self.assertEqual(self.run_smoke(INCOMPLETE, connected=False), 'retry_emulator=true\n')

    def test_disconnect_report_survives_adb_reconnecting_during_cleanup(self):
        for disconnect in ('adb: device offline', 'adb.exe: device offline', "error: device 'emulator-5554' not found"):
            with self.subTest(disconnect=disconnect):
                log = f'{INCOMPLETE}\n{disconnect}'
                self.assertEqual(self.run_smoke(log, connected=True), 'retry_emulator=true\n')

    def test_dds_startup_failure_requests_another_emulator(self):
        log = f'{LOADING}\n  Failed to load "playback_test.dart": Failed to start Dart Development Service'
        self.assertEqual(self.run_smoke(log, connected=True), 'retry_emulator=true\n')

    def test_assertion_is_fatal_even_if_device_later_disconnects(self):
        log = f'00:42 +4 -1: Video width failed [E]\n  Expected: 48\n{INCOMPLETE}\nadb: device offline'
        self.assertEqual(self.run_smoke(log, connected=False), '')

    def test_incomplete_suite_on_connected_device_is_fatal(self):
        self.assertEqual(self.run_smoke(INCOMPLETE, connected=True), '')

    def test_drive_test_failure_takes_priority_over_later_transport_errors(self):
        log = ('Failure in method: CENC automatic run of 101 episodes\n'
               'first decoded episode timed out, sessions=0\n'
               'Connecting to the VM Service timed out.')
        self.assertEqual(self.run_smoke(log, connected=False, prebuilt=True), '')

    def test_gradle_failure_is_fatal_even_if_device_is_offline(self):
        log = f'{LOADING}\n  Failed to load "playback_test.dart": Gradle task assembleDebug failed with exit code 1'
        self.assertEqual(self.run_smoke(log, connected=False, status=1), '')

    def test_successful_playback_continues_with_the_distribution_apk(self):
        self.assertEqual(self.run_smoke('All tests passed!', connected=True, status=0, prebuilt=True), '')

    def test_distribution_failure_is_logged_without_requesting_another_emulator(self):
        self.assertEqual(self.run_smoke('All tests passed!', connected=True, status=0, distribution_status=1), '')

    def test_drive_vm_connection_timeout_requests_another_emulator(self):
        log = 'Connecting to the VM Service timed out.'
        self.assertEqual(self.run_smoke(log, connected=True, prebuilt=True), 'retry_emulator=true\n')
