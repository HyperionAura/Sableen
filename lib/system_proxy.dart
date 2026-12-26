import 'dart:io';

import 'package:native_proxy_resolver/native_proxy_resolver.dart';

final _routes = <Uri, Future<String>>{};

Future<String> systemMediaRoute(Uri uri) => _routes.putIfAbsent(
  uri,
  () => _resolveRoute(uri).whenComplete(() {
    _routes.remove(uri);
  }),
);

Future<String> _resolveRoute(Uri uri) async {
  final result = await SystemProxy.resolveDetailed(uri)
      .timeout(const Duration(seconds: 12));
  if (result.error != null &&
      result.entries.every((e) => e.isDirect) &&
      (result.source == ProxySource.unknown ||
          result.source == ProxySource.pac ||
          result.pacUrl != null && result.source != ProxySource.manual)) {
    throw HttpException('System proxy unavailable (${result.source.name})');
  }
  if (!result.entries.any((e) => e.isSupportedByDartIo)) {
    throw const HttpException('Unsupported system proxy');
  }
  return result.toFindProxyString();
}
