"""Sample Sableen's PSS and active Android video decoders without changing the app."""

import argparse
import csv
import math
import re
import subprocess
import sys
import time


PACKAGE = 'com.blue.sableen'


def memory_kib(report, pid):
    if f'MEMINFO in pid {pid} [{PACKAGE}]' not in report:
        raise ValueError('Unexpected process in dumpsys meminfo')
    values = []
    for label in ('TOTAL PSS', 'Native Heap', 'Graphics'):
        match = re.search(rf'^\s*{label}:\s+(\d+)\b', report, re.MULTILINE)
        if not match:
            raise ValueError(f'Missing {label} in dumpsys meminfo')
        values.append(int(match[1]))
    return values


def video_decoders(report, pid):
    # Event history can contain many decoders that have already been released.
    _, start, processes = report.partition('Processes:')
    processes, end, _ = processes.partition('Process Pid override:')
    if not start or not end:
        raise ValueError('Unsupported media.resource_manager dump format')
    decoders = []
    for process in re.split(r'^\s*Pid:\s*', processes, flags=re.MULTILINE)[1:]:
        if process.split('\n', 1)[0].strip() != str(pid):
            continue
        for client in re.split(r'^\s*Client:', process, flags=re.MULTILINE)[1:]:
            if 'video-codec:' not in client:
                continue
            name = re.search(r'^\s*Name:\s*(\S+)', client, re.MULTILINE)
            if not name:
                raise ValueError('Missing video codec name')
            if 'encoder' in name[1].lower():
                continue
            size = re.search(r'Config:\s*(\d+)\s*x\s*(\d+)', client)
            decoders.append(f'{name[1]}@{size[1]}x{size[2]}' if size else name[1])
    return decoders


def sample(shell, pid):
    memory = memory_kib(shell('dumpsys', 'meminfo', pid), pid)
    decoders = video_decoders(shell('dumpsys', 'media.resource_manager'), pid)
    if shell('pidof', '-s', PACKAGE).strip() != pid:
        raise ValueError('Sableen restarted during sampling')
    return [*memory, len(decoders), ','.join(decoders)]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('-s', '--serial', help='ADB device serial')
    parser.add_argument('--count', type=int, default=1, help='Number of samples')
    parser.add_argument('--interval', type=float, default=5, help='Seconds between samples')
    args = parser.parse_args()
    if args.count < 1 or not math.isfinite(args.interval) or args.interval < 1:
        parser.error('Count and interval must each be at least one')
    adb = ['adb'] + (['-s', args.serial] if args.serial else [])

    def shell(*command):
        return subprocess.check_output(
            [*adb, 'shell', *command], timeout=15, encoding='utf-8', errors='replace'
        ).replace('\r', '')

    pid = shell('pidof', '-s', PACKAGE).strip()
    if not pid.isdecimal():
        raise ValueError('Start Sableen before sampling')
    writer = csv.writer(sys.stdout, delimiter='\t', lineterminator='\n')
    writer.writerow(['seconds', 'pid', 'pssKiB', 'nativeKiB', 'graphicsKiB', 'count', 'decoders'])
    started = time.monotonic()
    for index in range(args.count):
        if index:
            time.sleep(max(0, started + index * args.interval - time.monotonic()))
        elapsed = time.monotonic() - started
        writer.writerow([f'{elapsed:.2f}', pid, *sample(shell, pid)])
        sys.stdout.flush()


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(f'Android memory sampling failed: {error}')
