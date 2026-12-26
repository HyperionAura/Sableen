import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sableen/design.dart';
import 'package:sableen/updates/about.dart';
import 'package:sableen/updates/controller.dart';
import 'package:sableen/updates/platform.dart';
import 'package:sableen/updates/platform_native.dart';
import 'package:sableen/updates/release.dart';

const _bytes = [0, 17, 34, 255];
const _file = 'Sableen-windows-x64-setup.exe';

Map<String, Object?> _asset({String name = _file}) => {
  'name': name,
  'state': 'uploaded',
  'size': _bytes.length,
  'digest': 'sha256:${sha256.convert(_bytes)}',
  'browser_download_url': '$repository/releases/download/v1.0.7%2B10/$name',
};

Map<String, Object?> _release({List<Object?>? assets}) => {
  'tag_name': 'v1.0.7+10',
  'draft': false,
  'prerelease': false,
  'body': '更新说明',
  'assets': assets ?? [_asset()],
};

class _LiveNetwork extends HttpOverrides {}

class _Platform implements UpdatePlatform {
  _Platform({this.target = UpdateTarget.windows});
  @override
  final UpdateTarget target;
  int requests = 0;
  int status = 200;
  int refreshes = 0;
  Map<String, Object?> response = _release();
  final package = _Package();
  Completer<void>? pending;

  @override
  http.Client client() => MockClient((request) async {
    expect(request.url, GitHubReleases.latest);
    expect(request.followRedirects, isFalse);
    requests++;
    return http.Response.bytes(utf8.encode(jsonEncode(response)), status);
  });

  @override
  Future<PreparedUpdate> prepare(
    GitHubReleases source,
    ReleaseAsset asset,
    void Function(int) progress,
  ) async {
    progress(1);
    await pending?.future;
    progress(4);
    return package;
  }

  @override
  Future<void> refresh() async {
    refreshes++;
  }
}

class _Package implements PreparedUpdate {
  int opens = 0;
  bool discarded = false;
  UpdateFailure? failure;

  @override
  Future<void> open() async {
    opens++;
    if (failure case final error?) throw error;
  }

  @override
  Future<void> discard() async => discarded = true;
}

void main() {
  if (const bool.fromEnvironment('SABLEEN_VERIFY_GITHUB')) {
    test(
      'published Windows installer matches GitHub release metadata',
      () async {
        final dir = await Directory.systemTemp.createTemp('sableen-release');
        addTearDown(() => dir.delete(recursive: true));
        final platform = NativeUpdates(directory: () async => dir);
        // flutter_tester has no platform channel for system proxy discovery.
        final client = IOClient(
          _LiveNetwork().createHttpClient(null)
            ..findProxy = HttpClient.findProxyFromEnvironment,
        );
        addTearDown(client.close);
        final source = GitHubReleases(client);
        final release = await source.fetch(UpdateTarget.windows);
        final asset = release.asset!;
        final package = await platform.prepare(source, asset, (_) {});
        expect(asset.name, _file);
        await package.discard();
      },
      timeout: const Timeout(Duration(minutes: 5)),
    );
  }

  test(
    'HarmonyOS checks AppGallery independently from GitHub assets',
    () async {
      final platform = _Platform(target: UpdateTarget.harmony);
      final state = UpdateController(platform, current: '1.0.7+9');
      addTearDown(state.dispose);
      await state.check();
      expect(state.stage, UpdateStage.available);
      expect(state.release?.asset, isNull);
      await state.download();
      await state.install();
      expect(platform.refreshes, 1);
      expect(platform.package.opens, 0);
      expect(state.stage, UpdateStage.available);
      expect(state.error, isNull);
    },
  );

  test(
    'Flutter injects the complete version, matching the Harmony package',
    () {
      final manifest = File('pubspec.yaml').readAsStringSync();
      expect(
        manifest.split(RegExp(r'\r?\n')),
        contains('version: $installedVersion'),
      );
      final app = jsonDecode(
        File('ohos/AppScope/app.json5').readAsStringSync(),
      )['app'];
      expect(app['versionName'], installedVersion.split('+').first);
      expect(app['versionCode'], versionCode(installedVersion));
    },
  );

  testWidgets('AppGallery stays available when GitHub is offline', (
    tester,
  ) async {
    final platform = _Platform(target: UpdateTarget.harmony)..status = 503;
    final state = UpdateController(platform, current: '1.0.7+10');
    addTearDown(state.dispose);
    await state.check();
    await tester.pumpWidget(
      MaterialApp(
        locale: hans,
        supportedLocales: appLocales,
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        home: AboutPage(updates: state),
      ),
    );
    expect(find.textContaining('无法连接 GitHub'), findsOneWidget);
    await tester.tap(find.text('检查应用市场'));
    await tester.pumpAndSettle();
    expect(platform.refreshes, 1);
    platform.status = 200;
    await tester.tap(find.text('检查 GitHub'));
    await tester.pumpAndSettle();
    expect(find.text('GitHub 暂无新版本'), findsOneWidget);
    expect(find.text('检查应用市场'), findsOneWidget);
    expect(find.text('下载更新'), findsNothing);
  });

  test('release order matches CI, including build resets and bounds', () {
    expect(versionCode('1.0.7+10'), 1000710);
    expect(versionCode('1.0.7+9'), lessThan(versionCode('1.0.7+10')));
    expect(versionCode('1.0.7+99'), lessThan(versionCode('1.0.8+1')));
    expect(versionCode('20.99.99+99'), 20999999);
    for (final invalid in [
      '1.0.7',
      '1.0.7+0',
      '1.0.7+100',
      '1.01.7+1',
      '1.0.7+02',
      '1.0.7-rc+1',
      '1.0.7+1\n',
      '21.0.0+1',
      '1.100.0+1',
      '1.0.0+1/file',
    ]) {
      expect(
        () => versionCode(invalid),
        throwsFormatException,
        reason: invalid,
      );
    }
  });

  test('only the matching uploaded package in a stable release is usable', () {
    final assets = [
      for (final target in UpdateTarget.values)
        if (target.filename != null) _asset(name: target.filename!),
    ];
    for (final target in UpdateTarget.values) {
      final parsed = Release.parse(_release(assets: assets), target);
      expect(parsed.asset?.name, target.filename);
      expect(parsed.version, '1.0.7+10');
      expect(parsed.notes, '更新说明');
    }
    expect(Release.parse(_release(), UpdateTarget.android).asset, isNull);
    for (final bad in [
      _release()..['draft'] = true,
      _release()..['prerelease'] = true,
      _release()..['tag_name'] = '1.0.7+10',
      _release(assets: [_asset(), _asset()]),
      for (final change in <String, Object?>{
        'digest': null,
        'size': 0,
        'state': 'new',
        'browser_download_url': 'https://example.com/$_file',
      }.entries)
        _release(assets: [_asset()..[change.key] = change.value]),
    ]) {
      expect(
        () => Release.parse(bad, UpdateTarget.windows),
        throwsFormatException,
      );
    }
  });

  test(
    'automatic checks coalesce, manual checks retry and never downgrade',
    () async {
      final platform = _Platform();
      final state = UpdateController(platform, current: '1.0.7+11');
      addTearDown(state.dispose);
      await Future.wait([state.check(), state.check()]);
      await state.check(automatic: true);
      expect(state.stage, UpdateStage.current);
      expect(state.release, isNull);
      expect(platform.requests, 1);
      platform.status = 429;
      await state.check();
      expect(state.error, UpdateFailure.rateLimited);
      platform.status = 200;
      await state.check();
      expect(state.error, isNull);
      expect(platform.requests, 3);
    },
  );

  test(
    'cancel and dispose ignore late progress and discard unused packages',
    () async {
      for (final dispose in [true, false]) {
        final platform = _Platform()..pending = Completer<void>();
        final state = UpdateController(platform, current: '1.0.7+9');
        await state.check();
        final task = state.download();
        expect(state.progress, .25);
        if (dispose) {
          state.dispose();
        } else {
          state.cancel();
          expect(state.stage, UpdateStage.available);
        }
        platform.pending!.complete();
        await task;
        expect(platform.package.discarded, isTrue);
        expect(platform.package.opens, 0);
        expect(state.progress, .25);
        if (!dispose) state.dispose();
      }
    },
  );

  test(
    'failed rechecks retain a verified package, withdrawn assets invalidate it',
    () async {
      final platform = _Platform();
      final state = UpdateController(platform, current: '1.0.7+9');
      addTearDown(state.dispose);
      await state.check();
      await state.download();
      platform.status = 503;
      await state.check();
      expect(state.error, UpdateFailure.network);
      expect(state.stage, UpdateStage.ready);
      expect(platform.package.discarded, isFalse);
      platform.status = 200;
      platform.response = _release(assets: []);
      await state.check();
      expect(state.stage, UpdateStage.available);
      expect(state.release!.asset, isNull);
      expect(platform.package.discarded, isTrue);
      await state.install();
      expect(platform.package.opens, 0);
    },
  );

  test(
    'permission denial allows retry, incompatible packages are discarded',
    () async {
      final platform = _Platform();
      final state = UpdateController(platform, current: '1.0.7+9');
      addTearDown(state.dispose);
      await state.check();
      await state.download();
      expect(state.stage, UpdateStage.ready);
      expect(platform.package.opens, 0);
      platform.package.failure = UpdateFailure.permission;
      await state.install();
      expect(state.stage, UpdateStage.ready);
      expect(state.error, UpdateFailure.permission);
      platform.package.failure = UpdateFailure.signature;
      await state.install();
      expect(platform.package.discarded, isTrue);
      expect(state.stage, UpdateStage.available);
      expect(state.error, UpdateFailure.signature);
    },
  );

  test(
    'metadata size is bounded and redirect authority is checked on each hop',
    () async {
      final large = GitHubReleases(
        MockClient((_) async => http.Response('x' * 524289, 200)),
      );
      await expectLater(
        large.fetch(UpdateTarget.windows),
        throwsA(UpdateFailure.invalidRelease),
      );
      final asset = Release.parse(_release(), UpdateTarget.windows).asset!;
      for (final url in [
        'http://release-assets.githubusercontent.com/asset',
        'https://release-assets.githubusercontent.com.evil.test/a',
        'https://user@objects.githubusercontent.com/a',
        'https://objects.githubusercontent.com:444/a',
        'file:///tmp/a',
      ]) {
        var hits = 0;
        final source = GitHubReleases(
          MockClient((req) async {
            hits++;
            return http.Response('', 302, headers: {'location': url});
          }),
        );
        await expectLater(
          source.download(asset),
          throwsA(UpdateFailure.invalidRelease),
        );
        expect(hits, 1);
      }
    },
  );

  test(
    'streamed packages must pass size and hash checks, including at open',
    () async {
      final dir = await Directory.systemTemp.createTemp('sableen-updates');
      addTearDown(() => dir.delete(recursive: true));
      final platform = NativeUpdates(directory: () async => dir);
      final asset = Release.parse(_release(), UpdateTarget.windows).asset!;
      Future<PreparedUpdate> download(List<int> bytes) {
        final source = GitHubReleases(
          MockClient((req) async {
            expect(req.followRedirects, isFalse);
            if (req.url == asset.url) {
              return http.Response(
                '',
                302,
                headers: {
                  'location': 'https://release-assets.githubusercontent.com/a',
                },
              );
            }
            return http.Response.bytes(bytes, 200);
          }),
        );
        return platform.prepare(source, asset, (_) {});
      }

      for (final bytes in [
        [1, 2],
        [1, 2, 3, 4],
        [..._bytes, 5],
      ]) {
        await expectLater(download(bytes), throwsA(UpdateFailure.integrity));
        expect(Directory('${dir.path}/updates').listSync(), isEmpty);
      }
      final package = await download(_bytes);
      final file = dir.listSync(recursive: true).whereType<File>().single;
      expect(file.uri.pathSegments.last, _file);
      await file.writeAsBytes([1, 2, 3, 4]);
      await expectLater(package.open(), throwsA(UpdateFailure.integrity));
      await package.discard();
      expect(file.existsSync(), isFalse);
    },
  );

  for (final locale in appLocales) {
    testWidgets('About stays readable at 320dp and 2x scale in $locale', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 720);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final state = UpdateController(_Platform(), current: '1.0.7+1');
      addTearDown(state.dispose);
      await state.check();
      await tester.pumpWidget(
        MaterialApp(
          locale: locale,
          supportedLocales: appLocales,
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(2)),
            child: child!,
          ),
          home: AboutPage(updates: state),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('1.0.7+10'), findsOneWidget);
      await tester.scrollUntilVisible(
        find.text('PolyForm Noncommercial 1.0.0'),
        240,
      );
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('About shows a build-only update and requires explicit install', (
    tester,
  ) async {
    final platform = _Platform();
    final state = UpdateController(platform, current: '1.0.7+9');
    addTearDown(state.dispose);
    await tester.pumpWidget(
      MaterialApp(
        locale: hans,
        supportedLocales: appLocales,
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        home: UpdateScope(
          notifier: state,
          child: const Scaffold(body: AboutEntry()),
        ),
      ),
    );
    await tester.tap(find.text('关于软件'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('检查更新'));
    await tester.pumpAndSettle();
    expect(find.textContaining('1.0.7+10'), findsOneWidget);
    await tester.tap(find.text('下载更新'));
    await tester.pumpAndSettle();
    expect(platform.package.opens, 0);
    await tester.tap(find.text('安装更新'));
    await tester.pumpAndSettle();
    expect(platform.package.opens, 1);
    expect(find.text('请在系统安装器中完成更新'), findsOneWidget);
  });
}
