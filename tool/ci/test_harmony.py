import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
from zipfile import ZipFile

from tool import build_harmony


class HarmonyPackageTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.web = self.root / 'web'
        self.web.mkdir()
        self.project = self.root / 'ohos'
        (self.project / 'AppScope').mkdir(parents=True)
        self.app = {'bundleName': 'com.blue.sableen', 'versionName': '1.0.7', 'versionCode': 1000710}
        (self.project / 'AppScope/app.json5').write_text(json.dumps({'app': self.app}), encoding='utf-8')
        (self.root / 'pubspec.yaml').write_text('version: 1.0.7+10\n', encoding='utf-8')
        patches = patch.multiple(build_harmony, ROOT=self.root, WEB=self.web, PROJECT=self.project)
        patches.start()
        self.addCleanup(patches.stop)

    def test_reusing_web_requires_the_same_complete_version(self):
        def version(build):
            info = {'app_name': 'sableen', 'version': '1.0.7', 'build_number': build}
            (self.web / 'version.json').write_text(json.dumps(info), encoding='utf-8')

        version('10')
        self.assertEqual(build_harmony.manifest(), self.app)
        version('9')
        with self.assertRaisesRegex(ValueError, 'pubspec'):
            build_harmony.manifest()
        (self.root / 'pubspec.yaml').write_text('version: 1.0.7+9\n', encoding='utf-8')
        with self.assertRaisesRegex(ValueError, 'versions differ'):
            build_harmony.manifest()

    def test_hap_checks_build_mode_version_file_inventory_and_bytes(self):
        (self.web / 'index.html').write_bytes(b'index')
        hap = self.root / 'entry.hap'

        def verify(*, data=b'index', extra=False, debug=False, code=1000710):
            app = {**self.app, 'debug': debug, 'versionCode': code}
            with ZipFile(hap, 'w') as archive:
                archive.writestr('module.json', json.dumps({'app': app, 'module': {'name': 'entry'}}))
                if data:
                    archive.writestr('resources/rawfile/web/index.html', data)
                if extra:
                    archive.writestr('resources/rawfile/web/old.js', b'old')
            build_harmony.verify(hap, self.web, self.app, False)

        verify()
        for change in [{'data': b''}, {'data': b'other'}, {'extra': True}, {'debug': True}, {'code': 1000709}]:
            with self.subTest(change=change), self.assertRaises(ValueError):
                verify(**change)
