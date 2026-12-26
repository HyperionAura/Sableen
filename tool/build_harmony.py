"""Bundle the Flutter player and the Rust Wasm module into a HarmonyOS HAP."""

import argparse
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
from zipfile import ZipFile


ROOT = Path(__file__).resolve().parents[1]
PROJECT = ROOT / 'ohos'
WEB = ROOT / 'build/harmony-web'


def manifest():
    app = json.loads((PROJECT / 'AppScope/app.json5').read_text(encoding='utf-8'))['app']
    web = json.loads((WEB / 'version.json').read_text(encoding='utf-8'))
    versions = re.findall(r'^version: (\S+)$', (ROOT / 'pubspec.yaml').read_text(encoding='utf-8'), re.M)
    if versions != [f"{web['version']}+{web['build_number']}"] or web['app_name'] != 'sableen':
        raise ValueError('Rebuild the HarmonyOS Web resources from the current pubspec.yaml')
    fields = [*web['version'].split('.'), web['build_number']]
    if len(fields) != 4 or any(not re.fullmatch(r'0|[1-9][0-9]?', part) for part in fields):
        raise ValueError('Expected major.minor.patch+build with two digits per component at most')
    major, minor, patch, build = map(int, fields)
    if major > 20 or build == 0:
        raise ValueError('Invalid major version or build number')
    code = major * 1000000 + minor * 10000 + patch * 100 + build
    if app['versionName'] != web['version'] or app['versionCode'] != code:
        raise ValueError('HarmonyOS and Flutter versions differ')
    return app


def stage():
    for entry in ('index.html', 'flutter_bootstrap.js', 'main.dart.js', 'pkg/rust_lib_sableen_bg.wasm',
                  'canvaskit/canvaskit.wasm', 'sableen-stream.js', 'assets/LICENSE'):
        if (WEB / entry).stat().st_size == 0:
            raise ValueError(f'Empty application resource: {entry}')
    target = PROJECT / 'entry/src/main/resources/rawfile/web'
    if target.exists():
        shutil.rmtree(target)
    shutil.copytree(WEB, target, ignore=shutil.ignore_patterns('.*', '*.map', '*.symbols', 'skwasm*'))
    icon = PROJECT / 'AppScope/resources/base/media/app_icon.png'
    icon.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(ROOT / 'assets/brand/sableen.png', icon)
    return target


def verify(hap, assets, app, debug):
    with ZipFile(hap) as archive:
        module = json.loads(archive.read('module.json'))
        if module['module']['name'] != 'entry' or module['app']['debug'] != debug:
            raise ValueError('Unexpected HAP module or build mode')
        for field in ('bundleName', 'versionName', 'versionCode'):
            if module['app'][field] != app[field]:
                raise ValueError(f'Packaged {field} differs from AppScope/app.json5')
        prefix = 'resources/rawfile/web/'
        packaged = [name for name in archive.namelist() if name.startswith(prefix) and not name.endswith('/')]
        expected = {prefix + file.relative_to(assets).as_posix(): file
                    for file in assets.rglob('*') if file.is_file()}
        if not expected or len(packaged) != len(expected) or set(packaged) != expected.keys():
            raise ValueError('HAP has missing, unexpected or duplicate Web resources')
        for name, file in expected.items():
            if archive.read(name) != file.read_bytes():
                raise ValueError(f'Packaged file mismatch: {name}')
    print(f'Verified {len(expected)} Web resources and package metadata in {hap}')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--studio', type=Path, default=os.getenv('DEVECO_STUDIO_HOME'))
    parser.add_argument('--reuse-web', action='store_true', help='Use the existing build/harmony-web')
    parser.add_argument('--debug', action='store_true')
    args = parser.parse_args()
    if not args.studio or not (args.studio / 'sdk/default').is_dir():
        parser.error('Specify the DevEco Studio installation with --studio')
    if not args.reuse_web:
        flutter = shutil.which('flutter') or 'flutter'
        subprocess.run([flutter, 'pub', 'get', '--enforce-lockfile'], cwd=ROOT, check=True)
        subprocess.run(['flutter_rust_bridge_codegen', 'build-web', '--release',
                        '--wasm-pack-rustup-toolchain', 'nightly-2026-11-08'], cwd=ROOT, check=True)
        subprocess.run([flutter, 'build', 'web', '--no-pub', '--release', '--no-web-resources-cdn',
                        '--dart-define=SABLEEN_HARMONY=true', '--output=build/harmony-web'], cwd=ROOT, check=True)
    app = manifest()
    assets = stage()
    home = args.studio.resolve()
    tools = home / 'tools'
    env = dict(os.environ, JAVA_HOME=str(home / 'jbr'), DEVECO_SDK_HOME=str(home / 'sdk'),
               PATH=os.pathsep.join([str(tools / 'node'), str(tools / 'ohpm/bin'), os.environ['PATH']]))
    suffix = '.bat' if os.name == 'nt' else ''
    subprocess.run([tools / 'ohpm/bin' / ('ohpm' + suffix), 'install'], cwd=PROJECT, env=env, check=True)
    mode = 'debug' if args.debug else 'release'
    subprocess.run([tools / 'hvigor/bin' / ('hvigorw' + suffix), '--mode', 'module', '-p',
                    'module=entry@default', '-p', f'buildMode={mode}', 'assembleHap', '--no-daemon'],
                   cwd=PROJECT, env=env, check=True)
    output = PROJECT / 'entry/build/default/outputs/default'
    hap = max(output.glob('entry-default-*.hap'), key=lambda path: path.stat().st_mtime_ns)
    verify(hap, assets, app, args.debug)


if __name__ == '__main__':
    main()
