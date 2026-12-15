import 'package:flutter/foundation.dart';

/// The single guard of the SDK's public surface (CYDA-36).
///
/// Every public method of `CloseYourIt`, `CloseYourItClient` and
/// `CloseYourItLogger` runs the SDK's own work through here, so an internal
/// error (a failing disk, transport, `beforeSend` or diagnostic callback, a
/// malformed value) is absorbed instead of reaching the host app.
///
/// It wraps **only** the SDK's work, never code the app hands over to run: the
/// body measured by `measure` and the `configureScope` callback stay outside,
/// so their errors keep reaching the app unchanged.
///
/// With `debug` a warning names the operation and only the error **type**: the
/// error text may carry the very data the SDK must not print.
abstract final class SdkGuard {
  /// Runs [body], absorbing any error it throws.
  static void run(String operation, void Function() body,
      {bool Function()? debug}) {
    try {
      body();
    } on Object catch (error) {
      _warn(operation, error, debug);
    }
  }

  /// Runs [body] and returns its value; if it throws, returns [fallback]'s.
  static T value<T>(String operation, T Function() body, T Function() fallback,
      {bool Function()? debug}) {
    try {
      return body();
    } on Object catch (error) {
      _warn(operation, error, debug);
      return fallback();
    }
  }

  /// Runs the asynchronous [body], absorbing any error it throws or completes
  /// with: the returned future always completes normally.
  static Future<void> runAsync(String operation, Future<void> Function() body,
      {bool Function()? debug}) async {
    try {
      await body();
    } on Object catch (error) {
      _warn(operation, error, debug);
    }
  }

  static void _warn(String operation, Object error, bool Function()? debug) {
    try {
      if (debug?.call() != true) return;
      debugPrint('[closeyourit] $operation failed '
          '(${error.runtimeType}): error absorbed');
    } on Object {
      // Even the warning must never reach the app.
    }
  }
}
