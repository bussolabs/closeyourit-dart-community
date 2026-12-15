import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart' show parseString;
import 'package:analyzer/dart/ast/ast.dart' as ast;
import 'package:closeyourit/closeyourit.dart';
import 'package:closeyourit/src/background_worker.dart';
import 'package:closeyourit/src/events/log_event.dart';
import 'package:closeyourit/src/integrations/flutter_error_integration.dart';
import 'package:closeyourit/src/integrations/frame_timing_observer.dart';
import 'package:closeyourit/src/integrations/isolate_error.dart';
import 'package:closeyourit/src/integrations/lifecycle_observer.dart';
import 'package:closeyourit/src/jank_coalescer.dart';
import 'package:closeyourit/src/log_buffer.dart';
import 'package:closeyourit/src/scrubber.dart';
import 'package:closeyourit/src/stats.dart';
import 'package:closeyourit/src/transport.dart';
import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart'
    show
        AppLifecycleState,
        PageRouteBuilder,
        SizedBox,
        GestureDetector,
        HitTestBehavior;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// No public function of the SDK lets an error reach the app (CYDA-36).
///
/// Every public member of `CloseYourIt`, `CloseYourItClient` and
/// `CloseYourItLogger` is called with hostile values — values that contain
/// themselves, dates, sets, records, objects nothing can read — while the
/// SDK's internal parts fail on purpose: send, worker, disk, scope, buffer,
/// diagnostics, the app's `beforeSend` and `filterParameters`. A member that
/// is not guarded throws here even with plain values. The list of members is
/// read from the source, so a new public member that is not exercised fails
/// the suite by name.

/// Every broken part throws this. Its text carries a fake secret: a debug
/// warning must never print it (R-2).
Never _fail(String part) => throw StateError('$part down: token=secret-123');

typedef _Exercise<T> = Future<void> Function(T target);

void main() {
  tearDown(CloseYourIt.close);

  group('hostile values and broken parts (AC-2)', () {
    final scenarios = <String, CloseYourItClient Function()>{
      'every internal part fails': _brokenClient,
      'sends and disk fail later': _failingSendsClient,
      'malformed endpoint': _malformedEndpointClient,
    };
    for (final scenario in scenarios.entries) {
      test('client: ${scenario.key}', () {
        final h = _Hostile();
        final escaped = <String>[];
        final stray = _strayErrors((async) {
          final client = scenario.value();
          escaped
            ..addAll(_settle(async, _run(_clientExercises(h), client)))
            ..addAll(_settle(async, _run(_loggerExercises(h), client.logger)));
        });
        expect(escaped, isEmpty, reason: 'these public members threw');
        expect(stray, isEmpty, reason: 'errors escaped later, in a callback');
      });
    }

    test('façade: failed start, then a client that always throws', () {
      final h = _Hostile();
      final escaped = <String>[];
      final stray = _strayErrors((async) {
        escaped.addAll(_settle(async, _run(_facadeExercises(h), null)));
      });
      expect(escaped, isEmpty, reason: 'these public members threw');
      expect(stray, isEmpty, reason: 'errors escaped later, in a callback');
    });

    test('logger: a client that always throws, or none at all', () {
      final h = _Hostile();
      final escaped = <String>[];
      final stray = _strayErrors((async) {
        final exploding = CloseYourItLogger(_ExplodingClient(_options()));
        escaped
          ..addAll(_settle(async, _run(_loggerExercises(h), exploding)))
          ..addAll(
            _settle(async, _run(_loggerExercises(h), CloseYourItLogger(null))),
          );
      });
      expect(escaped, isEmpty, reason: 'these public members threw');
      expect(stray, isEmpty, reason: 'errors escaped later, in a callback');
    });

    test('a value that contains itself is sent as [Circular]', () async {
      final bodies = <String>[];
      final stats = Stats();
      final client = CloseYourItClient(
        _options(),
        stats: stats,
        worker: BackgroundWorker(stats: stats),
        transport: Transport(
          token: 'cyi_t',
          stats: stats,
          client: MockClient((request) async {
            bodies.add(request.body);
            return http.Response('{}', 202);
          }),
        ),
      );
      client.setExtra('cycle', _Hostile().cyclic);
      client.captureMessage('cycle');
      await client.flush();
      await client.close();

      expect(bodies.single, contains(Scrubber.circular));
      expect(bodies.single, isNot(contains('hunter2')));
    });

    test('in debug the warning names only the error type (R-2)', () {
      final original = debugPrint;
      final printed = <String>[];
      addTearDown(() => debugPrint = original);
      debugPrint = (String? message, {int? wrapWidth}) {
        printed.add(message ?? '');
      };
      final client = _brokenClient();
      client.captureMessage('m');
      client.setTag('k', 'v');

      expect(
        printed,
        containsAll(<String>[
          '[closeyourit] captureMessage failed (StateError): error absorbed',
          '[closeyourit] setTag failed (StateError): error absorbed',
        ]),
      );
      expect(printed.where((line) => line.contains('secret-123')), isEmpty);
    });
  });

  group('timers and callbacks with broken parts (AC-3)', () {
    test('log, usage and jank timers fire while every send fails', () {
      final worker = _BrokenWorker();
      late int beforeTimers;
      late int afterTimers;
      final errors = _strayErrors((async) {
        final stats = Stats(onEvent: (_) => _fail('onDiagnostic'));
        final client = CloseYourItClient(
          _options(),
          stats: stats,
          worker: worker,
          transport: _BrokenTransport(),
          store: _BrokenStore(),
        );
        client
          ..log(LogLevel.info, 'periodic')
          ..recordUsage('checkout.open')
          ..recordJank(frameMs: 100);
        beforeTimers = worker.performed;
        // The log and usage intervals and the jank window are all 5 ms.
        async.elapse(const Duration(milliseconds: 5));
        afterTimers = worker.performed;
        _settle(async, client.close());
      });
      expect(
        afterTimers - beforeTimers,
        greaterThanOrEqualTo(3),
        reason: 'the log, usage and jank timers must each try a send',
      );
      expect(errors, isEmpty);
    });

    test('the log buffer timer keeps a failing flush inside', () {
      var flushes = 0;
      final errors = _strayErrors((async) {
        void failingFlush(List<LogEvent> _) {
          flushes += 1;
          _fail('send');
        }

        LogEvent event() =>
            LogEvent(message: 'm', level: LogLevel.info, environment: 'test');
        final buffer = LogBuffer(
          onFlush: failingFlush,
          flushInterval: const Duration(milliseconds: 5),
        );
        buffer.add(event());
        async.elapse(const Duration(milliseconds: 5));
        // The failure did not kill the periodic timer: it fires again.
        buffer.add(event());
        async.elapse(const Duration(milliseconds: 5));
        buffer.dispose();
      });
      expect(flushes, 2);
      expect(errors, isEmpty);
    });

    test('the jank window timer keeps a failing flush inside', () {
      var flushes = 0;
      final errors = _strayErrors((async) {
        void failingFlush(JankRollup _) {
          flushes += 1;
          _fail('send');
        }

        final coalescer = JankCoalescer(windowMs: 5, onFlush: failingFlush);
        coalescer.record(100, 'Checkout');
        async.elapse(const Duration(milliseconds: 5));
      });
      expect(flushes, 1);
      expect(errors, isEmpty);
    });

    test('connectivity: stream and window timer, failing client', () async {
      final flaky = _FlakyBreadcrumbs(_options());
      final first = _FakeConnectivity();
      final second = _FakeConnectivity();
      final observer =
          CloseYourItConnectivityObserver(client: flaky, source: first);
      final exploding = CloseYourItConnectivityObserver(
        client: _ExplodingClient(_options()),
        source: second,
      );
      final errors = _strayErrors((async) {
        observer.install();
        first.changes.add(CloseYourItConnectivity.wifi);
        async.flushMicrotasks();
        first.changes.add(CloseYourItConnectivity.cellular);
        async.flushMicrotasks();
        async.elapse(const Duration(milliseconds: 5));
        exploding.install();
        second.changes.add(CloseYourItConnectivity.none);
        async.flushMicrotasks();
      });
      // Stream cancellation can return a cached future from the real zone.
      await observer.dispose();
      await exploding.dispose();
      await first.changes.close();
      await second.changes.close();
      expect(flaky.breadcrumbs, 2,
          reason: 'the trailing change reached the client');
      expect(errors, isEmpty);
    });

    test('frame timings reach a client that always throws', () {
      final observer = CloseYourItFrameTimingObserver(
        _ExplodingClient(_options()),
      );
      expect(() => observer.handleFrame(100), returnsNormally);
    });
  });

  test('a broken debug getter cannot block a network request or logging',
      () async {
    final client = _UnreadableOptionsClient(_options())..failReads = true;
    final adapter = _RecordingAdapter(200);
    final dio = Dio()
      ..httpClientAdapter = adapter
      ..interceptors.add(CloseYourItDioInterceptor(client: client));
    addTearDown(dio.close);
    final response = await dio.get<dynamic>('https://example.invalid/path');
    expect(response.statusCode, 200);
    expect(adapter.requests, hasLength(1));
    expect(() => CloseYourItLogger(client).info('log'), returnsNormally);
    expect(await client.measure<int>('broken', () => 7), 7);
    final appError = StateError('application failure');
    await expectLater(client.measure<int>('broken', () => throw appError),
        throwsA(same(appError)));
  });

  test('a lifecycle flush failure never escapes a callback', () {
    final errors = _strayErrors((async) {
      final observer =
          CloseYourItLifecycleObserver(_ExplodingClient(_options()));
      observer.didChangeAppLifecycleState(AppLifecycleState.paused);
      async.flushMicrotasks();
    });
    expect(errors, isEmpty);
  });

  test('an unreadable isolate message and failed capture never escape', () {
    final client = _ExplodingClient(_options());
    for (final value in <Object>['crash', _Unreadable()]) {
      expect(() => handleIsolateError(client, [value, null]), returnsNormally);
    }
  });

  test('a failed zone capture does not replace the error with an SDK failure',
      () async {
    var starts = 0;
    final original = StateError('application crash');
    final escaped = <Object>[];
    await runZonedGuarded(
      () => CloseYourIt.init(
        _options(),
        installIntegrations: false,
        client: _ExplodingClient(_options()),
        appRunner: () {
          starts++;
          throw original;
        },
      ),
      (error, stack) => escaped.add(error),
    );
    expect(starts, 1);
    expect(escaped.single, same(original));
  });

  test('navigation proceeds when breadcrumb and trace tracking fail', () {
    final observer =
        CloseYourItNavigatorObserver(client: _ExplodingClient(_options()));
    final route =
        PageRouteBuilder<void>(pageBuilder: (_, __, ___) => const SizedBox());
    observer.didPush(route, null);
    observer.didReplace(newRoute: route);
    observer.didRemove(route, null);
    observer.didPop(route, null);
  });

  testWidgets('a broken telemetry client cannot prevent building or tapping',
      (tester) async {
    final client = _UnreadableOptionsClient(_options())..failReads = true;
    var taps = 0;
    await tester.pumpWidget(CloseYourItRebuildProbe(
      label: 'screen',
      client: client,
      child: CloseYourItUserInteraction(
        client: client,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => taps++,
          child: const SizedBox.expand(),
        ),
      ),
    ));
    expect(tester.takeException(), isNull);
    await tester.tap(find.byType(GestureDetector));
    expect(taps, 1);
    expect(tester.takeException(), isNull);
  });

  test('a direct scope and breadcrumbs tolerate unreadable input', () async {
    final scope = Scope(traceIdGenerator: () => _fail('trace'));
    expect(await _run(_scopeExercises(_Hostile()), scope), isEmpty);
    final crumb = Breadcrumb(message: 'step', data: _ExplodingMap<Object?>());
    expect(crumb.toJson()['message'], 'step');
    expect(crumb.toJson().containsKey('data'), isFalse);
  });

  test('connectivity installation failure does not escape', () async {
    final client = _UnreadableOptionsClient(_options())..failReads = true;
    final observer = CloseYourItConnectivityObserver(
        client: client, source: _FakeConnectivity());
    expect(observer.install, returnsNormally);
    await observer.dispose();
  });

  group('crash handlers (AC-5)', () {
    test('a failing capture still reaches the previous handlers', () {
      final previousFlutter = FlutterError.onError;
      addTearDown(() => FlutterError.onError = previousFlutter);
      final previousPlatform = PlatformDispatcher.instance.onError;
      addTearDown(() => PlatformDispatcher.instance.onError = previousPlatform);
      final flutterCrashes = <FlutterErrorDetails>[];
      final platformCrashes = <Object>[];
      FlutterError.onError = flutterCrashes.add;
      PlatformDispatcher.instance.onError = (error, stack) {
        platformCrashes.add(error);
        return false;
      };

      final dispose = installErrorHandlers(_ExplodingClient(_options()));
      final details = FlutterErrorDetails(exception: StateError('ui crash'));
      FlutterError.onError!(details);
      final crash = StateError('async crash');
      final handled = PlatformDispatcher.instance.onError!(
        crash,
        StackTrace.empty,
      );
      dispose();

      expect(flutterCrashes.single, same(details));
      expect(platformCrashes.single, same(crash));
      expect(handled, isFalse);
    });
  });

  group('network calls with a client that always throws (AC-6)', () {
    for (final status in <int>[200, 404, 500]) {
      test('status $status: the request reaches the network', () async {
        final adapter = _RecordingAdapter(status);
        final interceptor = CloseYourItDioInterceptor(
          client: _ExplodingClient(_options()),
        );
        final dio = Dio()
          ..httpClientAdapter = adapter
          ..interceptors.add(interceptor);

        Response<dynamic>? response;
        DioException? failure;
        try {
          response = await dio.get<dynamic>('https://api.x.it/orders/123');
        } on DioException catch (error) {
          failure = error;
        }

        expect(adapter.requests, hasLength(1));
        if (status == 200) {
          expect(response?.statusCode, 200);
        } else {
          expect(failure?.type, DioExceptionType.badResponse);
          expect(failure?.response?.statusCode, status);
        }
      });
    }
  });

  group('the app code keeps its own errors (AC-4)', () {
    final appError = StateError('app bug');

    test('client: measure and configureScope rethrow it', () async {
      final clients = <CloseYourItClient>[
        _brokenClient(),
        _failingSendsClient(),
        _malformedEndpointClient(),
      ];
      for (final client in clients) {
        await expectLater(
          client.measure<int>('m', () => throw appError),
          throwsA(same(appError)),
        );
        await expectLater(
          client.measure<int>('m', () async => throw appError),
          throwsA(same(appError)),
        );
        expect(await client.measure<int>('m', () => 7), 7);
        expect(
          () => client.configureScope((_) => throw appError),
          throwsA(same(appError)),
        );
      }
    });

    test('façade: measure and configureScope rethrow it', () async {
      await CloseYourIt.init(
        _options(),
        client: _brokenClient(),
        installIntegrations: false,
      );
      await expectLater(
        CloseYourIt.measure<int>('m', () => throw appError),
        throwsA(same(appError)),
      );
      expect(await CloseYourIt.measure<int>('m', () async => 7), 7);
      expect(
        () => CloseYourIt.configureScope((_) => throw appError),
        throwsA(same(appError)),
      );

      await CloseYourIt.close();
      await expectLater(
        CloseYourIt.measure<int>('m', () => throw appError),
        throwsA(same(appError)),
      );
    });
  });

  group('no public member is left out (AC-1)', () {
    test('new methods are visible even with complex types, but locals are not',
        () {
      expect(_publicMembers('''
class Surface {
  static (int, String) inspect<T extends Object>(
    T input,
  ) {
    final local = input.toString();
    return (1, local);
  }
  late int value, other;
  void _helper() {}
}
'''), {'inspect', 'value', 'other'});
    });
    final h = _Hostile();
    final covered = <String, Set<String>>{
      'lib/src/close_your_it.dart': _facadeExercises(h).keys.toSet(),
      'lib/src/client.dart': _clientExercises(h).keys.toSet(),
      'lib/src/logger.dart': _loggerExercises(h).keys.toSet(),
      'lib/src/scope.dart': _scopeExercises(h).keys.toSet(),
    };
    for (final path in covered.keys) {
      test('$path: every public member is exercised', () {
        final declared = _publicMembers(File(path).readAsStringSync());
        expect(
          declared,
          containsAll(_knownMembers[path]!),
          reason: 'the member scan no longer finds the members it knew: the '
              'check below would pass vacuously (R-3)',
        );
        final missing = declared.difference(covered[path]!);
        expect(
          missing,
          isEmpty,
          reason: 'public members of $path never called with hostile values: '
              '${missing.join(', ')}. Add them to the exercises in '
              'test/public_surface_guard_test.dart and run their SDK work '
              'through SdkGuard',
        );
        final stale = covered[path]!.difference(declared);
        expect(
          stale,
          isEmpty,
          reason: 'exercises for members $path no longer declares: '
              '${stale.join(', ')}',
        );
      });
    }
  });
}

// ------------------------------------------------------------ public surface

/// Members the scan must keep finding: if it stops, the coverage check would
/// pass vacuously (R-3).
const _knownMembers = <String, List<String>>{
  'lib/src/close_your_it.dart': ['init', 'log', 'flush', 'close', 'stats'],
  'lib/src/client.dart': ['captureException', 'measure', 'flush', 'close'],
  'lib/src/scope.dart': ['setTags', 'toEventHash', 'ensureTraceId'],
  'lib/src/logger.dart': ['debug', 'info', 'warn', 'error', 'fatal'],
};

/// Parse actual declarations: indentation also matches locals and misses
/// multiline signatures, function types and record return types.
Set<String> _publicMembers(String source) {
  final unit = parseString(content: source).unit;
  final names = <String>{};
  for (final type in unit.declarations.whereType<ast.ClassDeclaration>()) {
    if (type.name.lexeme.startsWith('_')) continue;
    for (final member in type.members) {
      if (member is ast.MethodDeclaration) {
        names.add(member.name.lexeme);
      } else if (member is ast.FieldDeclaration) {
        names.addAll(member.fields.variables.map((field) => field.name.lexeme));
      }
    }
  }
  return names.where((name) => !name.startsWith('_')).toSet();
}

/// Calls every exercise on [target]; returns the names of those that let an
/// error out, thrown or through their future.
Future<List<String>> _run<T>(
  Map<String, _Exercise<T>> exercises,
  T target,
) async {
  final escaped = <String>[];
  for (final entry in exercises.entries) {
    try {
      await entry.value(target);
    } on Object catch (error) {
      escaped.add('${entry.key} (${error.runtimeType})');
    }
  }
  return escaped;
}

/// Runs [body] on a simulated clock, in a zone that records every error
/// escaping it later — from a timer, a stream or an unawaited future — and
/// returns them. Once [body] is done the clock is advanced until every
/// one-shot timer it armed has fired: nothing waits for real time.
List<Object> _strayErrors(void Function(FakeAsync async) body) {
  final errors = <Object>[];
  fakeAsync((async) {
    runZonedGuarded(() => body(async), (error, _) => errors.add(error));
    async.flushTimers(flushPeriodicTimers: false);
  });
  return errors;
}

/// Drives [future] to completion on the simulated clock — microtasks first,
/// then the timers it waits on — and returns its value or rethrows its error.
T _settle<T>(FakeAsync async, Future<T> future) {
  late T value;
  Object? error;
  var done = false;
  future.then<void>(
    (result) {
      value = result;
      done = true;
    },
    onError: (Object e, StackTrace _) {
      error = e;
      done = true;
    },
  );
  async.flushMicrotasks();
  if (!done) async.flushTimers(flushPeriodicTimers: false);
  if (!done) throw StateError('the future never completed');
  if (error != null) throw error!;
  return value;
}

// ----------------------------------------------------------------- exercises

Map<String, _Exercise<Scope>> _scopeExercises(_Hostile h) => {
      'breadcrumbs': (s) async {
        s.breadcrumbs.toJson();
      },
      'request': (s) async {
        s.request = h.map();
      },
      'traceId': (s) async {
        s.traceId = null;
      },
      'setUser': (s) async {
        s.setUser(email: h.texts[2]);
      },
      'setTag': (s) async {
        s.setTag('', h.texts[2]);
      },
      'setTags': (s) async {
        s.setTags(_ExplodingMap<String>());
      },
      'setExtra': (s) async {
        s.setExtra('broken', _ExplodingMap<Object?>());
      },
      'setContext': (s) async {
        s.setContext('testing', h.map());
      },
      'setTraceId': (s) async {
        s.setTraceId(null);
      },
      'ensureTraceId': (s) async {
        s.ensureTraceId();
      },
      'rotateTraceId': (s) async {
        s.rotateTraceId();
      },
      'setRequest': (s) async {
        s.setRequest(_ExplodingMap<Object?>());
      },
      'addBreadcrumb': (s) async {
        s.addBreadcrumb(
            Breadcrumb(message: '', data: _ExplodingMap<Object?>()));
      },
      'toEventHash': (s) async {
        s.toEventHash(sendPii: false);
      },
      'clear': (s) async {
        s.clear();
      },
    };

Map<String, _Exercise<CloseYourItClient>> _clientExercises(_Hostile h) {
  return <String, _Exercise<CloseYourItClient>>{
    'options': (c) async {
      c.options.isEnabled;
    },
    'releaseOverride': (c) async {
      c.releaseOverride = h.texts[3];
    },
    'effectiveRelease': (c) async {
      c.effectiveRelease;
    },
    'stats': (c) async {
      c.stats;
    },
    'scope': (c) async {
      c.scope;
    },
    'currentRoute': (c) async {
      c.currentRoute = h.texts[3];
    },
    'hasOfflineStore': (c) async {
      c.hasOfflineStore;
    },
    'logger': (c) async {
      _logAll(c.logger, h);
    },
    'captureException': (c) async {
      for (final error in h.errors()) {
        for (final stack in h.stackTraces()) {
          c.captureException(
            error,
            stackTrace: stack,
            handled: true,
            level: h.texts[2],
            request: h.map(),
            contexts: h.map(),
            inAppPackages: _ExplodingList(),
          );
        }
      }
    },
    'captureMessage': (c) async {
      for (final text in h.texts) {
        c.captureMessage(text, level: text);
      }
    },
    'measure': (c) async {
      for (final text in h.texts) {
        await c.measure(text, () => text);
        await c.measure(text, () async => h.values());
      }
    },
    'recordExternalHttp': (c) async {
      for (final text in h.texts) {
        for (final number in h.numbers) {
          c.recordExternalHttp(host: text, path: text, durationMs: number);
        }
      }
    },
    'recordRepeatedHttp': (c) async {
      for (final text in h.texts) {
        for (final count in h.counts) {
          c.recordRepeatedHttp(host: text, path: text, count: count);
        }
      }
    },
    'recordJank': (c) async {
      for (final number in h.numbers) {
        c
          ..recordJank(frameMs: number)
          ..recordJank(frameMs: number, route: h.texts[3]);
      }
    },
    'recordRebuildStorm': (c) async {
      for (final number in h.numbers) {
        for (final count in h.counts) {
          c.recordRebuildStorm(widget: h.texts[2], count: count, windowMs: 1);
          c.recordRebuildStorm(widget: '', count: 1, windowMs: number);
        }
      }
    },
    'log': (c) async {
      for (final level in LogLevel.values) {
        c
          ..log(level, h.texts[4], logger: h.texts[3], attributes: h.map())
          ..log(level, '', attributes: _ExplodingMap<Object?>());
      }
    },
    'recordUsage': (c) async {
      for (final text in h.texts) {
        for (final kind in <String>[...h.texts, 'custom', 'route', 'job']) {
          c.recordUsage(text, kind: kind);
        }
      }
    },
    'setUser': (c) async {
      for (final text in h.texts) {
        c.setUser(id: text, email: text, ipAddress: text, username: text);
      }
    },
    'setTag': (c) async {
      for (final text in h.texts) {
        c.setTag(text, text);
      }
    },
    'setTags': (c) async {
      c
        ..setTags(<String, String>{for (final text in h.texts) text: text})
        ..setTags(_ExplodingMap<String>());
    },
    'setExtra': (c) async {
      for (final value in h.values()) {
        c.setExtra('extra', value);
      }
    },
    'setContext': (c) async {
      c
        ..setContext(h.texts[3], h.map())
        ..setContext('exploding', _ExplodingMap<Object?>());
    },
    'setTraceId': (c) async {
      for (final text in <String?>[...h.texts, null]) {
        c.setTraceId(text);
      }
    },
    'rotateTraceId': (c) async {
      c.rotateTraceId();
    },
    'configureScope': (c) async {
      c.configureScope((scope) {});
    },
    'clearScope': (c) async {
      c.clearScope();
    },
    'addBreadcrumb': (c) async {
      for (final text in h.texts) {
        c.addBreadcrumb(
          message: text,
          category: text,
          type: text,
          level: text,
          data: h.map(),
        );
        c.addBreadcrumb(message: text, data: _ExplodingMap<Object?>());
      }
    },
    'replayPending': (c) async {
      c.replayPending();
    },
    'flush': (c) async {
      await c.flush();
    },
    'close': (c) async {
      await c.close();
    },
  };
}

Map<String, _Exercise<Object?>> _facadeExercises(_Hostile h) {
  return <String, _Exercise<Object?>>{
    'init': (_) async {
      // A malformed endpoint with a failing disk, then every integration on
      // with a failing device and disk, then a client that always throws:
      // the calls below meet that last one.
      await CloseYourIt.init(
        _options(endpointUrl: 'https://[not-a-host'),
        installIntegrations: false,
        offlineStore: _BrokenStore(),
      );
      await CloseYourIt.init(
        _options(connectivity: false),
        offlineStore: _BrokenStore(),
        deviceContextProvider: _BrokenDevice(),
      );
      await CloseYourIt.init(
        _options(),
        client: _ExplodingClient(_options()),
        installIntegrations: false,
      );
    },
    'client': (_) async {
      CloseYourIt.client;
    },
    'isolateErrorPort': (_) async {
      CloseYourIt.isolateErrorPort;
    },
    'isEnabled': (_) async {
      CloseYourIt.isEnabled;
    },
    'captureException': (_) async {
      for (final error in h.errors()) {
        for (final stack in h.stackTraces()) {
          CloseYourIt.captureException(
            error,
            stackTrace: stack,
            level: h.texts[2],
            contexts: h.map(),
            inAppPackages: _ExplodingList(),
          );
        }
      }
    },
    'captureMessage': (_) async {
      for (final text in h.texts) {
        CloseYourIt.captureMessage(text, level: text);
      }
    },
    'log': (_) async {
      for (final level in LogLevel.values) {
        CloseYourIt.log(
          level,
          h.texts[4],
          logger: h.texts[3],
          attributes: h.map(),
        );
      }
    },
    'logger': (_) async {
      _logAll(CloseYourIt.logger, h);
    },
    'used': (_) async {
      for (final text in h.texts) {
        CloseYourIt.used(text);
      }
    },
    'usedRoute': (_) async {
      for (final text in h.texts) {
        CloseYourIt.usedRoute(text);
      }
    },
    'measure': (_) async {
      for (final text in h.texts) {
        await CloseYourIt.measure(text, () => text);
      }
    },
    'setUser': (_) async {
      for (final text in h.texts) {
        CloseYourIt.setUser(
          id: text,
          email: text,
          ipAddress: text,
          username: text,
        );
      }
    },
    'setTag': (_) async {
      for (final text in h.texts) {
        CloseYourIt.setTag(text, text);
      }
    },
    'setTags': (_) async {
      CloseYourIt.setTags(<String, String>{for (final t in h.texts) t: t});
      CloseYourIt.setTags(_ExplodingMap<String>());
    },
    'setExtra': (_) async {
      for (final value in h.values()) {
        CloseYourIt.setExtra('extra', value);
      }
    },
    'setContext': (_) async {
      CloseYourIt.setContext(h.texts[3], h.map());
      CloseYourIt.setContext('exploding', _ExplodingMap<Object?>());
    },
    'setTraceId': (_) async {
      for (final text in <String?>[...h.texts, null]) {
        CloseYourIt.setTraceId(text);
      }
    },
    'configureScope': (_) async {
      CloseYourIt.configureScope((scope) {});
    },
    'clearScope': (_) async {
      CloseYourIt.clearScope();
    },
    'addBreadcrumb': (_) async {
      for (final text in h.texts) {
        CloseYourIt.addBreadcrumb(message: text, category: text, data: h.map());
        CloseYourIt.addBreadcrumb(
          message: text,
          data: _ExplodingMap<Object?>(),
        );
      }
    },
    'stats': (_) async {
      CloseYourIt.stats;
    },
    'diagnostics': (_) async {
      CloseYourIt.diagnostics;
    },
    'flush': (_) async {
      await CloseYourIt.flush();
    },
    'close': (_) async {
      await CloseYourIt.close();
    },
  };
}

Map<String, _Exercise<CloseYourItLogger>> _loggerExercises(_Hostile h) {
  return <String, _Exercise<CloseYourItLogger>>{
    'debug': (log) async {
      for (final text in h.texts) {
        log.debug(text, logger: text, attributes: h.map());
      }
    },
    'info': (log) async {
      for (final text in h.texts) {
        log.info(text, logger: text, attributes: _ExplodingMap<Object?>());
      }
    },
    'warn': (log) async {
      for (final text in h.texts) {
        log.warn(text, logger: text, attributes: h.map());
      }
    },
    'error': (log) async {
      for (final text in h.texts) {
        log.error(text, logger: text, attributes: h.map());
      }
    },
    'fatal': (log) async {
      for (final text in h.texts) {
        log.fatal(text, logger: text, attributes: h.map());
      }
    },
  };
}

void _logAll(CloseYourItLogger logger, _Hostile h) {
  for (final text in h.texts) {
    logger
      ..debug(text, logger: text, attributes: h.map())
      ..info(text, attributes: _ExplodingMap<Object?>())
      ..warn(text)
      ..error(text, logger: text)
      ..fatal(text, attributes: h.map());
  }
}

// ------------------------------------------------------------------- clients

/// Options that switch every feature on, so every code path runs.
CloseYourItOptions _options({
  String endpointUrl = 'https://www.closeyour.it',
  bool connectivity = true,
  BeforeSend? beforeSend,
  DiagnosticCallback? onDiagnostic,
  List<Pattern> filterParameters = const [],
  bool debug = false,
}) {
  return CloseYourItOptions(
    endpointUrl: endpointUrl,
    token: 'cyi_t',
    projectId: 'p1',
    slowMethodThresholdMs: 0,
    detectPerformanceIssues: true,
    slowExternalThresholdMs: 0,
    jankFrameBudgetMs: 1,
    jankWindowMs: 5,
    logsMinLevel: LogLevel.debug,
    logsFlushInterval: const Duration(milliseconds: 5),
    usageEnabled: true,
    usageFlushInterval: const Duration(milliseconds: 5),
    captureConnectivityBreadcrumbs: connectivity,
    breadcrumbThrottleMs: 5,
    propagateTraceContext: true,
    tracePropagationAllowlist: const ['api.x.it'],
    filterParameters: filterParameters,
    beforeSend: beforeSend,
    onDiagnostic: onDiagnostic,
    debug: debug,
  );
}

/// Every internal part fails, always: send, worker, disk, scope, log buffer,
/// diagnostics, the app's `beforeSend` and its `filterParameters`.
CloseYourItClient _brokenClient() {
  return CloseYourItClient(
    _options(
      beforeSend: (_) => _fail('beforeSend'),
      onDiagnostic: (_) => _fail('onDiagnostic'),
      filterParameters: <Pattern>[_BrokenPattern()],
      debug: true,
    ),
    transport: _BrokenTransport(),
    worker: _BrokenWorker(),
    stats: _BrokenStats(),
    scope: _BrokenScope(),
    logBuffer: _BrokenLogBuffer(),
    store: _BrokenStore(),
  );
}

/// Real worker, scope and buffers: the failure comes later, from the disk,
/// the transport, the diagnostic callback and a `beforeSend` that adds a
/// value nothing can encode.
CloseYourItClient _failingSendsClient() {
  final stats = Stats(onEvent: (_) => _fail('onDiagnostic'));
  return CloseYourItClient(
    _options(
      beforeSend: (payload) => {...payload, 'hostile': _Unreadable()},
      filterParameters: <Pattern>[_BrokenPattern(), 'secret'],
    ),
    transport: _BrokenTransport(),
    worker: BackgroundWorker(stats: stats),
    stats: stats,
    store: _BrokenStore(),
  );
}

/// An endpoint that is accepted by the configuration but cannot be parsed
/// into the ingest URIs: building one throws.
CloseYourItClient _malformedEndpointClient() {
  final stats = Stats();
  return CloseYourItClient(
    _options(endpointUrl: 'https://[not-a-host'),
    worker: BackgroundWorker(stats: stats),
    stats: stats,
    transport: Transport(
      token: 'cyi_t',
      stats: stats,
      client: MockClient((_) async => http.Response('{}', 202)),
    ),
  );
}

/// A client whose every public method throws: what an unguarded caller
/// would let through to the app.
class _ExplodingClient extends CloseYourItClient {
  _ExplodingClient(super.options)
      : super(transport: _BrokenTransport(), worker: _BrokenWorker());

  @override
  Stats get stats => _fail('client');

  @override
  void captureException(
    Object error, {
    StackTrace? stackTrace,
    bool handled = false,
    String level = 'error',
    Map<String, Object?>? request,
    Map<String, Object?>? contexts,
    List<String> inAppPackages = const [],
  }) {
    _fail('client');
  }

  @override
  void captureMessage(String message, {String level = 'info'}) {
    _fail('client');
  }

  @override
  void recordExternalHttp({
    required String host,
    required String path,
    required double durationMs,
  }) {
    _fail('client');
  }

  @override
  void recordRepeatedHttp({
    required String host,
    required String path,
    required int count,
  }) {
    _fail('client');
  }

  @override
  void recordJank({required double frameMs, String? route}) => _fail('client');

  @override
  void recordRebuildStorm({
    required String widget,
    required int count,
    required double windowMs,
  }) {
    _fail('client');
  }

  @override
  void log(
    LogLevel level,
    String message, {
    String? logger,
    Map<String, Object?>? attributes,
  }) {
    _fail('client');
  }

  @override
  void recordUsage(String symbol, {String kind = 'custom'}) {
    _fail('client');
  }

  @override
  void setUser(
      {String? id, String? email, String? ipAddress, String? username}) {
    _fail('client');
  }

  @override
  void setTag(String key, String value) => _fail('client');

  @override
  void setTags(Map<String, String> tags) => _fail('client');

  @override
  void setExtra(String key, Object? value) => _fail('client');

  @override
  void setContext(String key, Map<String, Object?> value) => _fail('client');

  @override
  void setTraceId(String? id) => _fail('client');

  @override
  String rotateTraceId() => _fail('client');

  @override
  void clearScope() => _fail('client');

  @override
  void addBreadcrumb({
    required String message,
    String? category,
    String type = 'default',
    String level = 'info',
    Map<String, Object?>? data,
  }) {
    _fail('client');
  }

  @override
  void replayPending() => _fail('client');

  @override
  Future<void> flush() => _fail('client');

  @override
  Future<void> close() => _fail('client');
}

class _UnreadableOptionsClient extends _ExplodingClient {
  _UnreadableOptionsClient(super.options);

  bool failReads = false;

  @override
  CloseYourItOptions get options =>
      failReads ? _fail('options') : super.options;
}

/// A client that records the first breadcrumb and throws on every later one.
class _FlakyBreadcrumbs extends CloseYourItClient {
  _FlakyBreadcrumbs(super.options);

  int breadcrumbs = 0;

  @override
  void addBreadcrumb({
    required String message,
    String? category,
    String type = 'default',
    String level = 'info',
    Map<String, Object?>? data,
  }) {
    breadcrumbs += 1;
    if (breadcrumbs > 1) _fail('breadcrumb');
  }
}

// ------------------------------------------------------------- broken parts

class _BrokenTransport extends Transport {
  _BrokenTransport() : super(stats: Stats());

  @override
  Future<int?> send(Object payload, {required Uri uri}) => _fail('transport');

  @override
  void close() => _fail('transport');
}

class _BrokenWorker extends BackgroundWorker {
  _BrokenWorker() : super(stats: Stats());

  /// Sends attempted: every one failed.
  int performed = 0;

  @override
  bool perform(Future<void> Function() task) {
    performed += 1;
    _fail('worker');
  }

  @override
  Future<void> flush() => _fail('worker');
}

class _BrokenStore implements OfflineStore {
  @override
  void add(String id,
      {required Uri uri, required Map<String, Object?> payload}) {
    _fail('disk');
  }

  @override
  bool remove(String id) => _fail('disk');

  @override
  bool recordFailure(String id) => _fail('disk');

  @override
  List<PendingEvent> readAll() => _fail('disk');
}

class _BrokenStats extends Stats {
  @override
  void increment(StatKey key) => _fail('diagnostics');

  @override
  void recordDrop(DropReason reason) => _fail('diagnostics');

  @override
  int operator [](StatKey key) => _fail('diagnostics');

  @override
  int drops(DropReason reason) => _fail('diagnostics');

  @override
  DiagnosticsSnapshot snapshot() => _fail('diagnostics');

  @override
  Map<String, int> toMap() => _fail('diagnostics');
}

class _BrokenScope extends Scope {
  @override
  String? get traceId => _fail('scope');

  @override
  set traceId(String? value) => _fail('scope');

  @override
  void setUser(
      {String? id, String? email, String? ipAddress, String? username}) {
    _fail('scope');
  }

  @override
  void setTag(String key, String value) => _fail('scope');

  @override
  void setTags(Map<String, String> tags) => _fail('scope');

  @override
  void setExtra(String key, Object? value) => _fail('scope');

  @override
  void setContext(String key, Map<String, Object?> value) => _fail('scope');

  @override
  void setTraceId(String? id) => _fail('scope');

  @override
  String ensureTraceId() => _fail('scope');

  @override
  String rotateTraceId() => _fail('scope');

  @override
  void setRequest(Map<String, Object?>? value) => _fail('scope');

  @override
  void addBreadcrumb(Breadcrumb crumb) => _fail('scope');

  @override
  void clear() => _fail('scope');

  @override
  Map<String, Object?> toEventHash({
    required bool sendPii,
    KeyFilter filter = KeyFilter.none,
  }) {
    _fail('scope');
  }
}

class _BrokenLogBuffer extends LogBuffer {
  _BrokenLogBuffer() : super(onFlush: (_) {});

  @override
  void add(LogEvent event) => _fail('log buffer');

  @override
  void flush() => _fail('log buffer');

  @override
  void dispose() => _fail('log buffer');
}

class _BrokenDevice implements DeviceContextProvider {
  @override
  Future<DeviceContexts> load() => _fail('device');
}

/// A `filterParameters` entry that throws on every match.
class _BrokenPattern implements Pattern {
  @override
  Iterable<Match> allMatches(String string, [int start = 0]) =>
      _fail('pattern');

  @override
  Match? matchAsPrefix(String string, [int start = 0]) => _fail('pattern');
}

/// A connectivity source whose current state cannot be read.
class _FakeConnectivity implements ConnectivitySource {
  final changes = StreamController<CloseYourItConnectivity>.broadcast();

  @override
  Stream<CloseYourItConnectivity> get onChange => changes.stream;

  @override
  Future<CloseYourItConnectivity> current() => _fail('connectivity');
}

/// Answers every request with [status] and records it.
class _RecordingAdapter implements HttpClientAdapter {
  _RecordingAdapter(this.status);

  final int status;
  final List<RequestOptions> requests = <RequestOptions>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    return ResponseBody.fromString('{}', status);
  }

  @override
  void close({bool force = false}) {}
}

// ------------------------------------------------------------ hostile values

/// Unusual or malformed values for every parameter type of the public API:
/// values that contain themselves, dates, sets, records, objects nothing can
/// read, maps and lists that throw on access, odd strings and numbers.
class _Hostile {
  _Hostile() {
    cyclic['self'] = cyclic;
    cyclicList.add(cyclicList);
  }

  final Map<String, Object?> cyclic = <String, Object?>{'password': 'hunter2'};
  final List<Object?> cyclicList = <Object?>['item'];

  /// Empty, blank, control characters, a lone surrogate, huge, format codes.
  final List<String> texts = <String>[
    '',
    ' ',
    '\u0000\n\t',
    '\uD800',
    'x' * 100000,
    r'%s%n${}',
    '../../etc/passwd',
  ];

  /// Durations no measurement should produce.
  final List<double> numbers = <double>[
    double.nan,
    double.infinity,
    double.negativeInfinity,
    -1,
    1e308,
  ];

  final List<int> counts = <int>[-1, 0, 1 << 62];

  /// Every hostile value, `null` included.
  List<Object?> values() {
    return <Object?>[
      null,
      cyclic,
      cyclicList,
      DateTime.utc(2026, 11, 22),
      <Object?>{1, 'a', null},
      (404, 'not found'),
      (code: 1, cause: _Unreadable()),
      _Unreadable(),
      _NoType(),
      double.nan,
      double.infinity,
      BigInt.two.pow(100),
      Uri.parse('https://user:pass@x.it/?token=1'),
      const Duration(days: 1),
      <Object?, Object?>{1: 'a', null: 'b', (1, 2): 'c'},
      _ExplodingMap<Object?>(),
      _ExplodingList(),
    ];
  }

  /// Every hostile value that can be thrown as an error.
  List<Object> errors() {
    return <Object>[
      ...values().whereType<Object>(),
      StateError('x'),
      'a thrown string',
      42,
    ];
  }

  /// A map holding every hostile value, under plain and sensitive keys.
  Map<String, Object?> map() {
    final all = values();
    return <String, Object?>{
      for (var i = 0; i < all.length; i++) 'value$i': all[i],
      'token': all,
      'nested': <String, Object?>{'list': all},
    };
  }

  List<StackTrace?> stackTraces() {
    return <StackTrace?>[
      null,
      StackTrace.empty,
      StackTrace.fromString('not a stack trace'),
      _UnreadableStackTrace(),
    ];
  }
}

/// An object nothing can read: `toString`, `toJson`, `==` and `hashCode`
/// all throw.
class _Unreadable {
  Object? toJson() => _fail('toJson');

  @override
  String toString() => _fail('toString');

  @override
  bool operator ==(Object other) => _fail('equality');

  @override
  int get hashCode => _fail('hashCode');
}

/// An object whose runtime type cannot even be asked.
class _NoType {
  @override
  Type get runtimeType => _fail('runtimeType');
}

class _UnreadableStackTrace implements StackTrace {
  @override
  String toString() => _fail('stack');
}

/// A map whose every read and write throws.
class _ExplodingMap<V> extends MapBase<String, V> {
  @override
  V? operator [](Object? key) => _fail('map');

  @override
  void operator []=(String key, V value) => _fail('map');

  @override
  void clear() => _fail('map');

  @override
  Iterable<String> get keys => _fail('map');

  @override
  V? remove(Object? key) => _fail('map');
}

/// A list whose every read and write throws.
class _ExplodingList extends ListBase<String> {
  @override
  int get length => _fail('list');

  @override
  set length(int newLength) => _fail('list');

  @override
  String operator [](int index) => _fail('list');

  @override
  void operator []=(int index, String value) => _fail('list');
}
