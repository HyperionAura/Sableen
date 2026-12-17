import 'package:flutter/foundation.dart';

import 'hongguo_session.dart';
import 'native_stream.dart';
import 'src/rust/api/discovery.dart';
import 'src/rust/api/hongguo.dart';

Future<PublicSearch> searchHongguoApp(String query) async {
  if (kIsWeb) throw UnsupportedError('App search is native only');
  final route = await systemMediaRoute(hongguoOrigin);
  const limit = Duration(seconds: 15);
  final clock = Stopwatch()..start();
  final profile = await loadHongguoProfile(route).timeout(limit);
  return searchHongguo(
    profileJson: profile,
    query: query,
    proxyRoute: route,
  ).timeout(limit - clock.elapsed);
}
