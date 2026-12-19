// Host-only fixture server for integration_test/playback_checks.dart. Encode
// one file at a time so a 101-episode run needs only one clip of host storage.
import 'dart:io';

Future<void> main() async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 37846);
  stdout.writeln('Serving test clips at http://127.0.0.1:${server.port}');
  final series = RegExp(r'^/series/([1-9][0-9]{0,2})\.mp4$');
  await for (final request in server) {
    final path = request.uri.path;
    final id = series.firstMatch(path)?.group(1);
    final response = request.response;
    Directory? temp;
    try {
      if (request.method != 'GET' ||
          (id == null &&
              path != '/portrait.mp4' &&
              path != '/portrait-low.mp4' &&
              path != '/cenc-av.mp4')) {
        response.statusCode = HttpStatus.notFound;
        continue;
      }
      var file = File('rust/tests/data/cenc-av.mp4');
      if (path != '/cenc-av.mp4') {
        temp = await Directory.systemTemp.createTemp('sableen-portrait-');
        file = File('${temp.path}/clip.mp4');
        await _encode(file, path == '/portrait-low.mp4', int.parse(id ?? '0'));
      }
      response.headers.contentType = ContentType('video', 'mp4');
      response.contentLength = await file.length();
      await response.addStream(file.openRead());
    } on SocketException {
      // The device left the test while the fixture was being sent.
    } finally {
      await temp?.delete(recursive: true);
      await response.close();
    }
  }
}

Future<void> _encode(File file, bool low, int episode) async {
  final size = low ? '360x640' : '720x1280';
  final seconds = episode == 0 ? 25 : 2;
  final ffmpeg = Platform.environment['SABLEEN_FFMPEG'] ?? 'ffmpeg';
  final result = await Process.run(ffmpeg, [
    '-v',
    'error',
    '-nostdin',
    '-f',
    'lavfi',
    '-i',
    'testsrc2=size=$size:rate=24:duration=$seconds',
    '-f',
    'lavfi',
    '-i',
    'sine=frequency=${220 + episode * 4}:sample_rate=48000:duration=$seconds',
    '-vf',
    'hue=h=${episode * 11}',
    '-c:v',
    'libx264',
    '-preset',
    'ultrafast',
    '-crf',
    '27',
    '-pix_fmt',
    'yuv420p',
    '-threads',
    '3',
    '-g',
    '24',
    '-c:a',
    'aac',
    '-b:a',
    '64k',
    '-movflags',
    '+faststart',
    '-encryption_scheme',
    'cenc-aes-ctr',
    '-encryption_key',
    '000102030405060708090a0b0c0d0e0f',
    '-encryption_kid',
    '101112131415161718191a1b1c1d1e1f',
    file.path,
  ]);
  if (result.exitCode != 0) throw StateError(result.stderr.toString());
}
