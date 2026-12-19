#!/usr/bin/env bash
set -euo pipefail

emulator_dir="$ANDROID_HOME/emulator"
qemu="$emulator_dir/qemu/linux-x86_64/qemu-system-x86_64"
# Check with the SDK's own libraries available, as they are at launch.
runtime="$emulator_dir/lib64:$emulator_dir/lib64/qt/lib"
libraries=$(LD_LIBRARY_PATH="$runtime${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" ldd "$qemu")
if grep -F 'not found' <<< "$libraries"; then
    printf 'Android emulator cannot start. Install the missing Linux libraries listed above.\n' >&2
    exit 1
fi
