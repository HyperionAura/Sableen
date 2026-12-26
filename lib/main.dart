import 'dart:async';

import 'package:app_links/app_links.dart';
import 'package:dynamic_color/dynamic_color.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'design.dart';
import 'home.dart';
import 'library.dart';
import 'playback.dart';
import 'playback_handoff.dart';
import 'preferences.dart';
import 'src/rust/frb_generated.dart';
import 'updates/about.dart';
import 'updates/controller.dart';
import 'updates/platform.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  LicenseRegistry.addLicense(() async* {
    yield LicenseEntryWithLineBreaks([
      'Sableen',
    ], await rootBundle.loadString('LICENSE'));
  });
  final mobile =
      defaultTargetPlatform == TargetPlatform.android ||
      defaultTargetPlatform == TargetPlatform.iOS;
  PaintingBinding.instance.imageCache
    ..maximumSize = mobile ? 24 : 64
    ..maximumSizeBytes = (mobile ? 6 : 16) << 20;
  runApp(const Sableen());
}

class Sableen extends StatefulWidget {
  const Sableen({super.key});
  @override
  State<Sableen> createState() => _SableenState();
}

class _SableenState extends State<Sableen> with WidgetsBindingObserver {
  late final disk = SharedPreferencesAsync();
  late final prefs = Preferences(disk);
  late final library = Library(disk);
  final updates = UpdateController(createUpdatePlatform());
  final handoffs = ValueNotifier<PlaybackHandoff?>(null);
  StreamSubscription<String>? _links;
  Timer? _maintenanceTimer;
  late final Future<void> _initialLink;
  String? _lastLink;
  DateTime? _lastLinkAt;
  (Palette, AppTypography, ColorScheme?, ColorScheme?)? _themeInputs;
  late (ThemeData, ThemeData) _themes;
  bool ready = false, failed = false, bridge = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _initialLink = _listenForHandoffs();
    _maintenanceTimer = Timer.periodic(
      const Duration(hours: 1),
      (_) => _maintain(),
    );
    unawaited(_load());
  }

  Future<void> _maintainCache() async {
    try {
      if (await library.clearExpiredCache()) {
        PaintingBinding.instance.imageCache.clear();
      }
    } catch (_) {
      // A storage failure must not block playback or application startup.
    }
  }

  void _maintain() {
    if (!ready) return;
    unawaited(_maintainCache());
    if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
      unawaited(updates.check(automatic: true));
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _maintain();
  }

  @override
  void didHaveMemoryPressure() {
    // PaintingBinding already evicts unused images. Keep live image keys so
    // the visible posters don't get decoded twice during memory pressure.
    library.trimMemory();
  }

  Future<void> _listenForHandoffs() async {
    if (kIsWeb) {
      handoffs.value = PlaybackHandoff.parse(Uri.base.toString());
      return;
    }
    if (!const {
      TargetPlatform.android,
      TargetPlatform.iOS,
    }.contains(defaultTargetPlatform)) {
      return;
    }
    final links = AppLinks();
    _links = links.stringLinkStream.listen(
      _acceptLink,
      onError: (Object error) {
        if (kDebugMode) {
          debugPrint('Handoff link stream unavailable: ${error.runtimeType}');
        }
      },
    );
    try {
      final link = await links.getInitialLinkString().timeout(
        const Duration(seconds: 1),
      );
      if (mounted && link != null && handoffs.value == null) _acceptLink(link);
    } on PlatformException {
      // Scanning and pasting remain available independently of system URL delivery.
    } on MissingPluginException {
      // The Flutter test host does not register platform plugins.
    } on TimeoutException {
      // The stream can still deliver the link once the platform responds.
    }
  }

  void _acceptLink(String raw) {
    final handoff = PlaybackHandoff.parse(raw);
    if (handoff == null) return;
    final now = DateTime.now();
    final link = handoff.uri.toString();
    if (_lastLink == link &&
        now.difference(_lastLinkAt!) < const Duration(seconds: 2)) {
      return;
    }
    _lastLink = link;
    _lastLinkAt = now;
    handoffs.value = handoff;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _maintenanceTimer?.cancel();
    unawaited(_links?.cancel());
    handoffs.dispose();
    updates.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      await Future.wait([
        initializePlayback(),
        prefs.restore(),
        _loadLibrary(),
        _initialLink,
      ]);
      if (mounted) {
        setState(() => ready = true);
        unawaited(updates.check(automatic: true));
      }
    } catch (_) {
      if (mounted) setState(() => failed = true);
    }
  }

  Future<void> _loadLibrary() async {
    if (!bridge) {
      await RustLib.init();
      bridge = true;
    }
    await library.restore();
    await _maintainCache();
  }

  (ThemeData, ThemeData) _appThemes(ColorScheme? light, ColorScheme? dark) {
    final inputs = (prefs.palette, prefs.typography, light, dark);
    if (_themeInputs != inputs) {
      _themes = (
        theaterTheme(
          Brightness.light,
          light,
          prefs.palette,
          typography: prefs.typography,
        ),
        theaterTheme(
          Brightness.dark,
          dark,
          prefs.palette,
          typography: prefs.typography,
        ),
      );
      _themeInputs = inputs;
    }
    return _themes;
  }

  @override
  Widget build(BuildContext context) => DynamicColorBuilder(
    builder: (light, dark) => ListenableBuilder(
      listenable: prefs,
      builder: (context, _) {
        final (theme, darkTheme) = _appThemes(light, dark);
        return MaterialApp(
          title: 'Sableen',
          builder: (_, child) => UpdateScope(notifier: updates, child: child!),
          debugShowCheckedModeBanner: false,
          supportedLocales: appLocales,
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          locale: prefs.language.locale,
          localeListResolutionCallback: (locales, _) =>
              resolveAppLocale(locales),
          theme: theme,
          darkTheme: darkTheme,
          themeMode: prefs.palette == Palette.amoled
              ? ThemeMode.dark
              : ThemeMode.system,
          home: ready
              ? Home(
                  library: library,
                  preferences: prefs,
                  autoPlayRecommendations: true,
                  handoffs: handoffs,
                )
              : failed
              ? Builder(
                  builder: (context) {
                    final colors = Theme.of(context).colorScheme;
                    return Scaffold(
                      backgroundColor: colors.surface,
                      body: Center(
                        child: FilledButton.icon(
                          onPressed: () {
                            setState(() => failed = false);
                            _load();
                          },
                          icon: const Icon(Icons.refresh_rounded),
                          label: Text(
                            context.tr(
                              '初始化失败，重试',
                              '初始化失敗，重試',
                              'Startup failed. Try again.',
                            ),
                          ),
                        ),
                      ),
                    );
                  },
                )
              : const PlaybackStartup(),
        );
      },
    ),
  );
}
