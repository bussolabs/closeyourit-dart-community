import 'client.dart';
import 'guard.dart';
import 'log_level.dart';

/// Compatible (`Logger`-style) logger that forwards every message to the
/// CloseYourIt logs domain. Mirrors `CloseYourIt::LogDevice`.
///
/// If [_client] is `null` (client not initialized) every method is a no-op.
/// Every method goes through the single guard ([SdkGuard]): none of them throws.
class CloseYourItLogger {
  CloseYourItLogger(this._client);

  final CloseYourItClient? _client;

  /// `debug` level log.
  void debug(String message,
          {String? logger, Map<String, Object?>? attributes}) =>
      _log(LogLevel.debug, message, logger: logger, attributes: attributes);

  /// `info` level log.
  void info(String message,
          {String? logger, Map<String, Object?>? attributes}) =>
      _log(LogLevel.info, message, logger: logger, attributes: attributes);

  /// `warning` level log (`warn` → `warning`).
  void warn(String message,
          {String? logger, Map<String, Object?>? attributes}) =>
      _log(LogLevel.warning, message, logger: logger, attributes: attributes);

  /// `error` level log.
  void error(String message,
          {String? logger, Map<String, Object?>? attributes}) =>
      _log(LogLevel.error, message, logger: logger, attributes: attributes);

  /// `fatal` level log.
  void fatal(String message,
          {String? logger, Map<String, Object?>? attributes}) =>
      _log(LogLevel.fatal, message, logger: logger, attributes: attributes);

  void _log(LogLevel level, String message,
      {String? logger, Map<String, Object?>? attributes}) {
    final client = _client;
    if (client == null) return;
    SdkGuard.run(
      'logger',
      () => client.log(level, message, logger: logger, attributes: attributes),
      debug: () => client.options.debug,
    );
  }
}
