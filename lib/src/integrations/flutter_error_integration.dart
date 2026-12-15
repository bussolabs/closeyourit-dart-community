import 'package:flutter/foundation.dart';

import '../client.dart';

/// Installs the global handlers for unhandled errors, routing them to
/// [client]. Replaces the gem's Rack middlewares.
///
/// - [FlutterError.onError]: widget framework errors (build/layout/paint).
/// - [PlatformDispatcher.onError]: asynchronous/platform errors.
///
/// Both call the previous handler (chain preserved: the default behaviour,
/// e.g. printing to the console, stays) — **always**, even when the capture
/// fails: a broken SDK must never hide the crash from the app's own handler
/// (CYDA-36). Returns a disposer that restores the original handlers (used by
/// `CloseYourIt.close`).
void Function() installErrorHandlers(CloseYourItClient client) {
  final previousFlutterOnError = FlutterError.onError;
  final previousPlatformOnError = PlatformDispatcher.instance.onError;

  FlutterError.onError = (FlutterErrorDetails details) {
    try {
      client.captureException(
        details.exception,
        stackTrace: details.stack ?? StackTrace.current,
      );
    } on Object {
      // The capture failed: the previous handler still gets the crash.
    }
    previousFlutterOnError?.call(details);
  };

  PlatformDispatcher.instance.onError = (Object error, StackTrace stack) {
    try {
      client.captureException(error, stackTrace: stack);
    } on Object {
      // The capture failed: the previous handler still gets the crash.
    }
    return previousPlatformOnError?.call(error, stack) ?? true;
  };

  return () {
    FlutterError.onError = previousFlutterOnError;
    PlatformDispatcher.instance.onError = previousPlatformOnError;
  };
}
