import 'dart:io';

import 'package:integration_test/integration_test_driver.dart';

Future<void> main() {
  final value = Platform.environment['SABLEEN_PLAYBACK_TIMEOUT_MINUTES'];
  final minutes = value == null ? 20 : int.tryParse(value);
  if (minutes == null || minutes <= 0) {
    throw ArgumentError.value(value, 'SABLEEN_PLAYBACK_TIMEOUT_MINUTES');
  }
  return integrationDriver(
    responseDataCallback: null,
    timeout: Duration(minutes: minutes),
  );
}
