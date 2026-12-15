import 'dart:convert';

const handoffQueryKey = 'sableen_handoff';

class PlaybackHandoff {
  const PlaybackHandoff._(
    this.drama,
    this.episode,
    this.positionMs,
    this.durationMs,
  );

  static const _maxDurationMs = 24 * 60 * 60 * 1000;
  static final _dramaId = RegExp(r'^(?:[0-9]{4,30}|fr-[0-9]{1,20})$');
  static final _episodeId = RegExp(
    r'^(?:[0-9]{4,30}|fr-[0-9]{1,20}-[0-9]{1,6})$',
  );
  static final _decimal = RegExp(r'^(?:0|[1-9][0-9]{0,7})$');
  static final _webToken = RegExp(r'^[A-Za-z0-9_-]{1,320}$');

  final String drama;
  final String episode;
  final int positionMs;
  final int durationMs;

  static PlaybackHandoff? create(
    String drama,
    String episode,
    int positionMs,
    int durationMs,
  ) {
    if (!_dramaId.hasMatch(drama) ||
        !_episodeId.hasMatch(episode) ||
        durationMs <= 0 ||
        durationMs > _maxDurationMs ||
        positionMs < 0 ||
        positionMs >= durationMs) {
      return null;
    }
    return PlaybackHandoff._(drama, episode, positionMs, durationMs);
  }

  Uri get uri => Uri(
    scheme: 'sableen',
    host: 'handoff',
    path: '/v1',
    queryParameters: {
      'd': drama,
      'e': episode,
      'p': '$positionMs',
      't': '$durationMs',
    },
  );

  Uri webLink(Uri app) => app.replace(
    queryParameters: {
      handoffQueryKey: base64Url
          .encode(utf8.encode(uri.toString()))
          .replaceAll('=', ''),
    },
    fragment: '',
  );

  static PlaybackHandoff? parse(String raw) {
    if (raw.length > 2048) return null;
    try {
      final link = Uri.parse(raw);
      if (link.isScheme('https') || link.isScheme('http')) {
        if (!link.hasAuthority ||
            link.userInfo.isNotEmpty ||
            (link.isScheme('http') &&
                !const {'localhost', '127.0.0.1', '::1'}.contains(link.host))) {
          return null;
        }
        final token = link.queryParametersAll[handoffQueryKey]?.singleOrNull;
        if (token == null || !_webToken.hasMatch(token)) return null;
        final payload = utf8.decode(
          base64Url.decode(base64Url.normalize(token)),
        );
        return _parseAppUri(Uri.parse(payload));
      }
      return _parseAppUri(link);
    } on FormatException {
      return null;
    } on ArgumentError {
      return null;
    }
  }

  static PlaybackHandoff? _parseAppUri(Uri link) {
    if (!link.isScheme('sableen') ||
        link.authority != 'handoff' ||
        link.path != '/v1' ||
        link.hasFragment) {
      return null;
    }
    final fields = link.queryParametersAll;
    if (fields.length != 4) return null;
    final drama = fields['d']?.singleOrNull;
    final episode = fields['e']?.singleOrNull;
    final position = fields['p']?.singleOrNull;
    final duration = fields['t']?.singleOrNull;
    if (drama == null ||
        episode == null ||
        position == null ||
        duration == null ||
        !_decimal.hasMatch(position) ||
        !_decimal.hasMatch(duration)) {
      return null;
    }
    return create(drama, episode, int.parse(position), int.parse(duration));
  }
}
