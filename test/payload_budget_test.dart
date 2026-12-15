import 'dart:convert';

import 'package:closeyourit/src/payload_budget.dart';
import 'package:flutter_test/flutter_test.dart';

const int kBudget = PayloadBudget.maxPayloadBytes;

/// Wire size of [payload]: UTF-8 bytes of its JSON, as the transport sends it.
int wireBytes(Object? payload) => utf8.encode(jsonEncode(payload)).length;

/// A message event padded through `extra.pad` to exactly [target] bytes.
Map<String, Object?> eventOfSize(int target) {
  Map<String, Object?> build(int pad) {
    return <String, Object?>{
      'event_id': 'e1',
      'level': 'error',
      'message': <String, Object?>{'formatted': 'boom'},
      'extra': <String, Object?>{'pad': 'x' * pad},
    };
  }

  final event = build(target - wireBytes(build(0)));
  expect(wireBytes(event), target);
  return event;
}

/// An error event with [crumbs] breadcrumbs of [crumbBytes] each, [frames]
/// stack frames, a custom context, request, extra and tags.
Map<String, Object?> errorEvent({
  int crumbs = 0,
  int crumbBytes = 100,
  int frames = 3,
  String value = 'boom',
}) {
  final stackFrames = <Object?>[
    for (var i = 0; i < frames; i++)
      <String, Object?>{'function': 'f$i', 'lineno': i},
  ];
  final breadcrumbs = <Object?>[
    for (var i = 0; i < crumbs; i++)
      <String, Object?>{'message': '$i:${'b' * crumbBytes}'},
  ];
  return <String, Object?>{
    'event_id': 'e1',
    'timestamp': '2026-11-12T00:00:00.000Z',
    'level': 'error',
    'environment': 'production',
    'exception': <String, Object?>{
      'values': <Object?>[
        <String, Object?>{
          'type': 'StateError',
          'value': value,
          'stacktrace': <String, Object?>{'frames': stackFrames},
          'mechanism': <String, Object?>{'type': 'dart', 'handled': false},
        },
      ],
    },
    'contexts': <String, Object?>{
      'runtime': <String, Object?>{'name': 'dart'},
      'checkout': <String, Object?>{'cart': 'c' * 100},
    },
    'request': <String, Object?>{'url': 'https://example.com/a'},
    'extra': <String, Object?>{'k': 'v'},
    'tags': <String, Object?>{'t': 'v'},
    if (crumbs > 0) 'breadcrumbs': <String, Object?>{'values': breadcrumbs},
  };
}

Map<String, Object?> exceptionValue(Map<String, Object?> event) {
  final exception = event['exception']! as Map<String, Object?>;
  final values = exception['values']! as List<Object?>;
  return values.single! as Map<String, Object?>;
}

List<Map<String, Object?>> framesOf(Map<String, Object?> event) {
  final stacktrace = exceptionValue(event)['stacktrace']! as Map;
  final frames = stacktrace['frames']! as List<Object?>;
  return frames.cast<Map<String, Object?>>();
}

List<Map<String, Object?>> breadcrumbsOf(Map<String, Object?> event) {
  final container = event['breadcrumbs']! as Map<String, Object?>;
  final values = container['values']! as List<Object?>;
  return values.cast<Map<String, Object?>>();
}

Map<String, Object?> contextsOf(Map<String, Object?> event) =>
    event['contexts']! as Map<String, Object?>;

void main() {
  group('utf8Bytes', () {
    test('counts UTF-8 bytes, not characters', () {
      for (final text in ['abc', 'è', '€', '😀', 'a😀è€\n"']) {
        final expected = utf8.encode(text).length;
        expect(PayloadBudget.utf8Bytes(text), expected, reason: text);
      }
      expect(PayloadBudget.utf8Bytes('😀'), 4);
    });
  });

  group('truncateUtf8Json', () {
    test('never splits a multi-byte character', () {
      final cut = PayloadBudget.truncateUtf8Json('😀' * 10, 10);
      expect(cut, '😀' * 2);
      expect(cut.runes.every((r) => r == 0x1F600), isTrue);
    });

    test('accounts for JSON escaping', () {
      // Every quote costs 2 bytes once escaped.
      expect(PayloadBudget.truncateUtf8Json('"' * 10, 5), '""');
    });

    test('returns the string untouched when it fits', () {
      expect(PayloadBudget.truncateUtf8Json('hello', 5), 'hello');
    });
  });

  group('capEvent at the 512 KB boundary', () {
    test('the budget is 512 KB', () {
      expect(kBudget, 512 * 1024);
    });

    test('one byte under the budget: identical, no truncation mark', () {
      final event = eventOfSize(kBudget - 1);
      final capped = PayloadBudget.capEvent(event);
      expect(identical(capped, event), isTrue);
      expect(capped.containsKey('truncated'), isFalse);
    });

    test('exactly at the budget: identical, no truncation mark', () {
      final event = eventOfSize(kBudget);
      final capped = PayloadBudget.capEvent(event);
      expect(identical(capped, event), isTrue);
      expect(capped.containsKey('truncated'), isFalse);
    });

    test('one byte over the budget: reduced under it and marked', () {
      final event = eventOfSize(kBudget + 1);
      final capped = PayloadBudget.capEvent(event);
      expect(wireBytes(capped), lessThanOrEqualTo(kBudget));
      expect(capped['truncated'], isTrue);
      expect(capped['event_id'], 'e1');
      expect(capped['level'], 'error');
      // The input is never mutated.
      expect(wireBytes(event), kBudget + 1);
    });
  });

  group('capEvent reduction order', () {
    test('drops the oldest breadcrumbs first and keeps the newest', () {
      final event = errorEvent(crumbs: 50);
      final budget = wireBytes(event) - 1000;
      final capped = PayloadBudget.capEvent(event, budget: budget);

      expect(wireBytes(capped), lessThanOrEqualTo(budget));
      expect(capped['truncated'], isTrue);
      final crumbs = breadcrumbsOf(capped);
      expect(crumbs, isNotEmpty);
      expect(crumbs.length, lessThan(50));
      expect(crumbs.last['message'], startsWith('49:'));
      // Nothing else was needed: request, contexts, extra and tags stay.
      expect(capped.containsKey('request'), isTrue);
      expect(contextsOf(capped).containsKey('checkout'), isTrue);
      expect(capped.containsKey('extra'), isTrue);
      expect(capped.containsKey('tags'), isTrue);
    });

    test('then request and custom contexts, keeping the core ones', () {
      final event = errorEvent();
      final budget = wireBytes(event) - 150;
      final capped = PayloadBudget.capEvent(event, budget: budget);

      expect(wireBytes(capped), lessThanOrEqualTo(budget));
      expect(capped.containsKey('request'), isFalse);
      expect(contextsOf(capped).containsKey('checkout'), isFalse);
      expect(contextsOf(capped).containsKey('runtime'), isTrue);
      expect(exceptionValue(capped)['value'], 'boom');
    });

    test('then the stack frames far from the crash', () {
      final event = errorEvent(frames: 200);
      final budget = wireBytes(event) - 2000;
      final capped = PayloadBudget.capEvent(event, budget: budget);

      expect(wireBytes(capped), lessThanOrEqualTo(budget));
      final frames = framesOf(capped);
      expect(frames, isNotEmpty);
      expect(frames.length, lessThan(200));
      // Oldest-first: the frame that threw is the last one, and it stays.
      expect(frames.last['function'], 'f199');
      expect(exceptionValue(capped)['value'], 'boom');
    });

    test('as a last resort truncates the error value, never the type', () {
      final event = errorEvent(value: 'v' * (3 * 1024 * 1024));
      final capped = PayloadBudget.capEvent(event);

      expect(wireBytes(capped), lessThanOrEqualTo(kBudget));
      expect(capped['truncated'], isTrue);
      expect(capped['event_id'], 'e1');
      expect(capped['level'], 'error');
      expect(exceptionValue(capped)['type'], 'StateError');
      final value = exceptionValue(capped)['value']! as String;
      expect(value, isNotEmpty);
      expect(value.length, lessThan(3 * 1024 * 1024));
    });

    test('a huge error text keeps the frames closest to the crash', () {
      final event = errorEvent(frames: 200, value: 'v' * (3 * 1024 * 1024));
      final capped = PayloadBudget.capEvent(event);

      expect(wireBytes(capped), lessThanOrEqualTo(kBudget));
      final frames = framesOf(capped);
      expect(frames.length, PayloadBudget.keptCrashFrames);
      expect(frames.last['function'], 'f199');
      expect(frames.first['function'], 'f190');
      expect(exceptionValue(capped)['type'], 'StateError');
      expect(exceptionValue(capped)['value'], isNotEmpty);
    });

    test('keeps every breadcrumb that fits: the byte count is exact', () {
      final event = errorEvent(crumbs: 50, crumbBytes: 37);
      final budget = wireBytes(event) - 500;
      final capped = PayloadBudget.capEvent(event, budget: budget);

      expect(wireBytes(capped), lessThanOrEqualTo(budget));
      // One more (the newest dropped) would not have fit.
      final crumbs = breadcrumbsOf(capped);
      final dropped = breadcrumbsOf(event)[50 - crumbs.length - 1];
      final withOneMore = <String, Object?>{
        ...capped,
        'breadcrumbs': <String, Object?>{
          'values': <Object?>[dropped, ...crumbs],
        },
      };
      expect(wireBytes(withOneMore), greaterThan(budget));
    });

    test('an emoji message just over the budget keeps whole characters', () {
      final event = <String, Object?>{
        'event_id': 'e1',
        'level': 'info',
        'message': <String, Object?>{'formatted': '😀' * (kBudget ~/ 4)},
      };
      expect(wireBytes(event), greaterThan(kBudget));
      expect(wireBytes(event), lessThan(kBudget + 100));
      final capped = PayloadBudget.capEvent(event);

      expect(wireBytes(capped), lessThanOrEqualTo(kBudget));
      expect(capped['truncated'], isTrue);
      final message = capped['message']! as Map<String, Object?>;
      final text = message['formatted']! as String;
      expect(text, isNotEmpty);
      expect(text.runes.every((r) => r == 0x1F600), isTrue);
    });

    test('fields injected by beforeSend go before the error text', () {
      final event = <String, Object?>{
        'event_id': 'e1',
        'level': 'error',
        'message': <String, Object?>{'formatted': 'boom'},
        'custom_blob': 'z' * 5000,
        'custom_map': <String, Object?>{'k': 'y' * 5000},
      };
      final capped = PayloadBudget.capEvent(event, budget: 1000);

      expect(wireBytes(capped), lessThanOrEqualTo(1000));
      final message = capped['message']! as Map<String, Object?>;
      expect(message['formatted'], 'boom');
    });
  });

  group('capEvent last resort: the bulk is in kept fields', () {
    test('a huge user and core context still fit, identity intact', () {
      final event = errorEvent(frames: 30);
      event['user'] = <String, Object?>{'id': 'u1', 'note': 'u' * (1 << 20)};
      event['contexts'] = <String, Object?>{
        'device': <String, Object?>{'model': '📱' * (1 << 18)},
      };
      final capped = PayloadBudget.capEvent(event);

      expect(wireBytes(capped), lessThanOrEqualTo(kBudget));
      expect(capped['truncated'], isTrue);
      expect(capped['event_id'], 'e1');
      expect(capped['level'], 'error');
      expect(capped['timestamp'], '2026-11-12T00:00:00.000Z');
      expect(exceptionValue(capped)['type'], 'StateError');
      // The error text is the last thing shortened: here it is untouched.
      expect(exceptionValue(capped)['value'], 'boom');
      expect(framesOf(capped).last['function'], 'f29');
      // Shortened, not cut through a character.
      final contexts = capped['contexts'] as Map<String, Object?>?;
      final device = contexts?['device'] as Map<String, Object?>?;
      final model = device?['model'] as String? ?? '';
      expect(model.runes.every((r) => r == 0x1F4F1), isTrue);
    });

    test('extra fields of a message event are shortened too', () {
      final event = <String, Object?>{
        'event_id': 'e1',
        'level': 'info',
        'message': <String, Object?>{
          'formatted': 'hello',
          'params': <Object?>['p' * (1 << 20), 'q' * (1 << 20)],
        },
      };
      final capped = PayloadBudget.capEvent(event);

      expect(wireBytes(capped), lessThanOrEqualTo(kBudget));
      final message = capped['message']! as Map<String, Object?>;
      expect(message['formatted'], 'hello');
    });

    test('a huge type alone cannot evict a short error message', () {
      final event = errorEvent();
      exceptionValue(event)['type'] = 'T' * (kBudget + 1);
      const message = 'cache miss';
      exceptionValue(event)['value'] = message;
      final capped = PayloadBudget.capEvent(event);

      expect(wireBytes(capped), lessThanOrEqualTo(kBudget));
      expect(exceptionValue(capped)['value'], message);
      expect(exceptionValue(capped)['type'], startsWith('TTT'));
      expect(capped['truncated'], isTrue);
    });

    test('a huge mechanism and error type still fit, type kept', () {
      final event = errorEvent();
      event['exception'] = <String, Object?>{
        'values': <Object?>[
          <String, Object?>{
            'type': 'T' * (1 << 20),
            'value': 'boom',
            'mechanism': <String, Object?>{'data': 'm' * (1 << 20)},
          },
        ],
      };
      final capped = PayloadBudget.capEvent(event);

      expect(wireBytes(capped), lessThanOrEqualTo(kBudget));
      final type = exceptionValue(capped)['type']! as String;
      expect(type, startsWith('TTT'));
      expect(exceptionValue(capped)['value'], 'boom');
    });

    test('many small strings in a kept field are shortened as well', () {
      final event = errorEvent();
      event['user'] = <String, Object?>{
        for (var i = 0; i < 20000; i++) 'k$i': 'v' * 40,
      };
      final capped = PayloadBudget.capEvent(event);

      expect(wireBytes(capped), lessThanOrEqualTo(kBudget));
      expect(capped['event_id'], 'e1');
      expect(exceptionValue(capped)['value'], 'boom');
    });

    test('a huge text and a huge user: the user shrinks before the text', () {
      final event = errorEvent(value: 'v' * (3 * 1024 * 1024));
      event['user'] = <String, Object?>{
        for (var i = 0; i < 20000; i++) 'k$i': 'u' * 40,
      };
      final capped = PayloadBudget.capEvent(event);

      expect(wireBytes(capped), lessThanOrEqualTo(kBudget));
      // The text keeps its first KB; the user strings paid for the rest.
      expect(exceptionValue(capped)['value'], 'v' * 1024);
      expect(exceptionValue(capped)['type'], 'StateError');
    });
  });

  group('capLogEvent', () {
    test('drops the attributes first', () {
      final log = <String, Object?>{
        'event_id': 'l1',
        'level': 'info',
        'message': 'hello',
        'attributes': <String, Object?>{'blob': 'a' * 5000},
      };
      final capped = PayloadBudget.capLogEvent(log, budget: 1000);

      expect(wireBytes(capped), lessThanOrEqualTo(1000));
      expect(capped.containsKey('attributes'), isFalse);
      expect(capped['message'], 'hello');
      expect(capped['truncated'], isTrue);
    });

    test('then truncates the message', () {
      final log = <String, Object?>{
        'event_id': 'l1',
        'level': 'info',
        'message': 'm' * (3 * 1024 * 1024),
      };
      final capped = PayloadBudget.capLogEvent(log);

      expect(wireBytes(capped), lessThanOrEqualTo(kBudget));
      expect(capped['truncated'], isTrue);
      expect(capped['level'], 'info');
      expect(capped['event_id'], 'l1');
    });

    test('a huge kept field still fits, identity intact', () {
      final log = <String, Object?>{
        'event_id': 'l1',
        'level': 'info',
        'message': 'hello',
        'sdk': <String, Object?>{'name': 'n' * (1 << 20)},
      };
      final capped = PayloadBudget.capLogEvent(log);

      expect(wireBytes(capped), lessThanOrEqualTo(kBudget));
      expect(capped['event_id'], 'l1');
      expect(capped['level'], 'info');
    });
  });

  group('chunkLogBatch', () {
    Map<String, Object?> log(int i, int bytes) {
      return <String, Object?>{
        'event_id': 'l$i',
        'level': 'info',
        'message': 'm' * bytes,
      };
    }

    test('splits a heavy batch by bytes without losing logs', () {
      final batch = [for (var i = 0; i < 500; i++) log(i, 10 * 1024)];
      final chunks = PayloadBudget.chunkLogBatch(batch);

      expect(chunks.length, greaterThan(1));
      for (final chunk in chunks) {
        expect(wireBytes(chunk), lessThanOrEqualTo(kBudget));
      }
      final ids = [
        for (final chunk in chunks)
          for (final entry in chunk) entry['event_id'],
      ];
      expect(ids, [for (var i = 0; i < 500; i++) 'l$i']);
    });

    test('respects the count cap too', () {
      final batch = [for (var i = 0; i < 25; i++) log(i, 1)];
      final chunks = PayloadBudget.chunkLogBatch(batch, maxCount: 10);
      expect(chunks.map((c) => c.length), [10, 10, 5]);
    });

    test('caps 2500 small logs at 1000 per send by default', () {
      final batch = [for (var i = 0; i < 2500; i++) log(i, 1)];
      final chunks = PayloadBudget.chunkLogBatch(batch);
      expect(chunks.map((c) => c.length), [1000, 1000, 500]);
    });

    test('fills a chunk up to exactly the budget', () {
      final one = wireBytes(log(0, 0));
      // Three logs + two commas + the brackets = the budget, exactly.
      final budget = 3 * one + 2 + 2;
      final batch = [for (var i = 0; i < 4; i++) log(i, 0)];
      final chunks = PayloadBudget.chunkLogBatch(batch, budget: budget);

      expect(chunks.map((c) => c.length), [3, 1]);
      expect(wireBytes(chunks.first), budget);
    });

    test('a 3 MB log is truncated, marked and sent with the others', () {
      final batch = [log(0, 10), log(1, 3 * 1024 * 1024), log(2, 10)];
      final chunks = PayloadBudget.chunkLogBatch(batch);
      final all = [for (final chunk in chunks) ...chunk];

      expect(all.map((entry) => entry['event_id']), ['l0', 'l1', 'l2']);
      expect(all[1]['truncated'], isTrue);
      expect(all[0].containsKey('truncated'), isFalse);
      for (final chunk in chunks) {
        expect(wireBytes(chunk), lessThanOrEqualTo(kBudget));
      }
    });

    test('an empty batch yields no chunk', () {
      expect(PayloadBudget.chunkLogBatch(const []), isEmpty);
    });
  });

  group('capGeneric', () {
    test('keeps the identity and trims the free-form fields', () {
      final metric = <String, Object?>{
        'kind': 'slow_method',
        'sample_id': 's1',
        'duration_ms': 12.5,
        'environment': 'production',
        'label': 'L' * 5000,
      };
      final capped = PayloadBudget.capGeneric(metric, budget: 1000);

      expect(wireBytes(capped), lessThanOrEqualTo(1000));
      expect(capped['kind'], 'slow_method');
      expect(capped['sample_id'], 's1');
      expect(capped['truncated'], isTrue);
    });

    test('a huge identity-like name is shortened, not left over budget', () {
      final metric = <String, Object?>{
        'kind': 'slow_method',
        'sample_id': 's1',
        'name': 'N' * (1 << 20),
      };
      final capped = PayloadBudget.capGeneric(metric);

      expect(wireBytes(capped), lessThanOrEqualTo(kBudget));
      expect(capped['kind'], 'slow_method');
      expect(capped['sample_id'], 's1');
    });

    test('a small payload is returned untouched', () {
      final metric = <String, Object?>{'kind': 'slow_method', 'label': 'x'};
      expect(identical(PayloadBudget.capGeneric(metric), metric), isTrue);
    });
  });
}
